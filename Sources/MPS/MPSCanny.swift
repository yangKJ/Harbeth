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
        let runtime = HarbethContext.shared.runtimeDevice
        if Self.supportsFullMPSCanny(in: runtime) {
            return .mps(performance: makeCanny(device: runtime.device))
        }
        return .metalCommand(label: "MPSCanny")
    }

    private static func supportsFullMPSCanny(in runtime: Device) -> Bool {
        runtime.supportsIndirectComputeDispatch && runtime.supportsMPS
    }

    private static func supportsFullMPSCanny(on device: MTLDevice) -> Bool {
        let runtime = HarbethContext.shared.runtimeDevice
        if device === runtime.device {
            return supportsFullMPSCanny(in: runtime)
        }
        return Device.supportsIndirectComputeDispatch(on: device) && MPSSupportsMTLDevice(device)
    }

    public func encode(commandBuffer: MTLCommandBuffer, textures: [MTLTexture]) throws -> MTLTexture {
        let context = try MetalCommandEncodingContext(commandBuffer: commandBuffer, textures: textures)
        return try encode(context, useMPS: Self.supportsFullMPSCanny(in: HarbethContext.shared.runtimeDevice))
    }

    public func metalCommandExecutionRoute(in environment: MetalCommandEnvironment) -> MetalCommandExecutionRoute {
        Self.supportsFullMPSCanny(on: environment.device) ? .preferred : .fallback
    }

    public func encodeMetalCommands(context: MetalCommandEncodingContext, route: MetalCommandExecutionRoute) throws -> MTLTexture {
        let useMPS = route == .preferred && Self.supportsFullMPSCanny(in: HarbethContext.shared.runtimeDevice)
        return try encode(context, useMPS: useMPS)
    }

    private func encode(_ context: MetalCommandEncodingContext, useMPS: Bool) throws -> MTLTexture {
        let source = context.sourceTexture
        let destination = context.destinationTexture
        guard source !== destination else {
            throw HarbethError.configurationInvalid("Canny requires distinct source and destination textures.")
        }
        guard source.width == destination.width, source.height == destination.height else {
            throw HarbethError.textureSizeMismatch
        }
        if useMPS {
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

extension MPSCanny: FilterModifierDescribing {
    var modifierDescription: FilterModifierDescription {
        if Self.supportsFullMPSCanny(in: HarbethContext.shared.runtimeDevice) {
            return .mps(name: String(describing: MPSImageCanny.self))
        }
        return .metalCommand(label: "MPSCanny")
    }
}
