//
//  MPSCanny.swift
//  Harbeth
//
//  Created by Condy on 2026/2/11.
//

import Foundation
import MetalPerformanceShaders

/// Canny边缘检测
@available(iOS 14.0, macOS 11.0, tvOS 14.0, *)
public struct MPSCanny: MPSKernelProtocol, C7MetalCommandEncodingProtocol {
    
    public static let range: ParameterRange<Float, Self> = .init(min: 0, max: 1, value: 0.1)
    
    /// 低阈值
    @Clamping(range.min...range.max)
    public var lowThreshold: Float = range.value
    
    /// 高阈值
    @Clamping(range.min...range.max)
    public var highThreshold: Float = range.value * 3

    /// MPSImageCanny 的灰度变换始终是独立的 RGB 三元组；阈值和 sigma 不复用这块内存。
    public let linearToGrayScaleTransform: SIMD3<Float>

    /// MPS 内核对象是引用类型。每次按值构造独立实例，避免 struct 复制后共享可变阈值状态。
    private func makeCanny(device: MTLDevice) -> MPSImageCanny {
        var transform = [linearToGrayScaleTransform.x, linearToGrayScaleTransform.y, linearToGrayScaleTransform.z]
        let kernel = transform.withUnsafeMutableBufferPointer { values in
            MPSImageCanny(
                device: device,
                linearToGrayScaleTransform: values.baseAddress!,
                sigma: sigma
            )
        }
        let thresholds = resolvedThresholds
        kernel.lowThreshold = thresholds.x
        kernel.highThreshold = thresholds.y
        kernel.edgeMode = .clamp
        kernel.useFastMode = false
        return kernel
    }

    /// sigma 是高斯预平滑参数，不再错误地取自 highThreshold。
    public let sigma: Float
    
    public var factors: [Float] {
        [
            lowThreshold, highThreshold, sigma,
            linearToGrayScaleTransform.x, linearToGrayScaleTransform.y, linearToGrayScaleTransform.z
        ]
    }

    public var samplingFootprint: SamplingFootprint { .global }

    public var destinationTextureContract: FilterDestinationTextureContract {
        .init(aliasingPolicy: .requiredDistinct)
    }

    public var modifier: ModifierEnum {
        let device = HarbethContext.shared.device
        if Self.supportsFullMPSCanny(on: device) {
            return .mps(performance: makeCanny(device: device))
        }
        return .metalCommand(label: "MPSCanny")
    }

    static func supportsFullMPSCanny(on device: MTLDevice) -> Bool {
        #if targetEnvironment(simulator)
        // 模拟器的间接调度受其转换层限制，不能沿用宿主 GPU 的能力。
        return false
        #elseif os(macOS) || targetEnvironment(macCatalyst)
        return MPSSupportsMTLDevice(device)
        #else
        return device.supportsFamily(.apple3) && MPSSupportsMTLDevice(device)
        #endif
    }

    public func encode(commandBuffer: MTLCommandBuffer, textures: [MTLTexture]) throws -> MTLTexture {
        let context = try MetalCommandEncodingContext(commandBuffer: commandBuffer, textures: textures)
        return try encodeMetalCommands(context: context, route: metalCommandExecutionRoute(in: context.environment))
    }

    public func metalCommandExecutionRoute(in environment: MetalCommandEnvironment) -> MetalCommandExecutionRoute {
        Self.supportsFullMPSCanny(on: environment.device) ? .preferred : .fallback
    }

    public func encodeMetalCommands(context: MetalCommandEncodingContext, route: MetalCommandExecutionRoute) throws -> MTLTexture {
        let source = context.sourceTexture
        let destination = context.destinationTexture
        guard source !== destination else {
            throw HarbethError.configurationInvalid("Canny requires distinct source and destination textures.")
        }
        guard source.width == destination.width, source.height == destination.height else {
            throw HarbethError.textureSizeMismatch
        }
        if route == .preferred, Self.supportsFullMPSCanny(on: context.device) {
            makeCanny(device: context.device).encode(
                commandBuffer: context.commandBuffer,
                sourceTexture: source,
                destinationTexture: destination
            )
        } else {
            try CannyDirectEncoding.encode(context, sigma: sigma, transform: linearToGrayScaleTransform, thresholds: resolvedThresholds)
        }
        return destination
    }

    private var resolvedThresholds: SIMD2<Float> {
        let low = lowThreshold.isFinite ? lowThreshold : Self.range.value
        let high = highThreshold.isFinite ? highThreshold : Self.range.value * 3
        return SIMD2(min(low, high), max(low, high))
    }

    public init(
        lowThreshold: Float = range.value,
        highThreshold: Float = range.value * 3,
        sigma: Float = 1.4142135,
        linearToGrayScaleTransform: SIMD3<Float> = SIMD3(0.299, 0.587, 0.114)
    ) {
        self.lowThreshold = min(lowThreshold, highThreshold)
        self.highThreshold = max(lowThreshold, highThreshold)
        self.sigma = sigma.isFinite && sigma > 0 ? sigma : 1.4142135
        self.linearToGrayScaleTransform = [
            linearToGrayScaleTransform.x, linearToGrayScaleTransform.y, linearToGrayScaleTransform.z
        ].allSatisfy(\.isFinite) ? linearToGrayScaleTransform : SIMD3(0.299, 0.587, 0.114)
    }
}
