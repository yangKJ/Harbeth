//
//  C7Canny.swift
//  Harbeth
//
//  Created by Condy on 2026/2/7.
//

import Foundation
@preconcurrency import Metal

/// 统一灰度输入，执行完整的 Canny 滞后连接，输出灰度 RGB 与不透明 alpha。
public struct C7Canny: C7FilterPipelineProtocol {
    @ZeroOneRange public var threshold1: Float = 0.2
    @ZeroOneRange public var threshold2: Float = 0.4

    public var pipelineFilters: [C7FilterProtocol] {
        [C7Grayed(with: .luminosity), MPSCanny(lowThreshold: threshold1, highThreshold: threshold2)]
    }

    public var kernelPixelContract: KernelPixelContract {
        KernelPixelContract(
            inputAlphaExpectation: .premultiplied, outputAlpha: .opaque,
            precision: .float16, samplingFootprint: .global,
            coordinateDependency: .fullImage, fusionPolicy: .disabled
        )
    }

    public var kernelOutputContract: RenderOutputContract { RenderOutputContract(alpha: .opaque) }

    public init(threshold1: Float = 0.2, threshold2: Float = 0.4) {
        self.threshold1 = max(0.01, min(0.99, threshold1))
        self.threshold2 = max(self.threshold1 + 0.01, min(1.0, threshold2))
    }

    public func makeFinalFilter(otherInputTextures: C7InputTextures?) -> C7FilterProtocol? {
        PipelineLeafFilter(modifier: .compute(kernel: "C7CannyFinal"), otherInputTextures: otherInputTextures ?? [])
    }
}

enum CannyDirectEncoding {
    static func encode(
        _ context: MetalCommandEncodingContext,
        sigma: Float,
        transform: SIMD3<Float>,
        thresholds: SIMD2<Float>
    ) throws {
        let source = context.sourceTexture
        let destination = context.destinationTexture
        guard source.textureType == .type2D, destination.textureType == .type2D,
              source.sampleCount == 1, destination.sampleCount == 1 else {
            throw HarbethError.textureFormatNotSupported
        }

        let (pixelCount, overflow) = source.width.multipliedReportingOverflow(by: source.height)
        let indexLimit = 0x3fff_ffff
        guard !overflow, pixelCount < indexLimit,
              pixelCount <= context.device.maxBufferLength / MemoryLayout<UInt32>.stride,
              let parents = context.device.makeBuffer(length: pixelCount * MemoryLayout<UInt32>.stride, options: .storageModePrivate) else {
            throw HarbethError.bufferCreationFailed
        }

        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .r32Float,
            width: source.width,
            height: source.height,
            mipmapped: false
        )
        descriptor.storageMode = .private
        descriptor.usage = [.shaderRead, .shaderWrite]
        guard let horizontal = context.device.makeTexture(descriptor: descriptor),
              let smoothed = context.device.makeTexture(descriptor: descriptor) else {
            throw HarbethError.textureCreateFailed
        }
        let weights = try gaussianWeights(sigma: sigma, device: context.device)
        if !context.commandBuffer.retainedReferences {
            context.commandBuffer.addCompletedHandler { [parents, horizontal, smoothed, weights] _ in
                withExtendedLifetime((parents, horizontal, smoothed, weights)) {}
            }
        }

        var colorTransform = SIMD4(transform.x, transform.y, transform.z, 0)
        var tapCount = UInt32(weights.length / MemoryLayout<Float>.stride)
        var cutoffs = thresholds
        var size = SIMD2(UInt32(source.width), UInt32(source.height))

        func dispatch(_ name: String, bind: (MTLComputeCommandEncoder) -> Void) throws {
            let identity = KernelFunctionIdentity(kind: .compute, primaryName: name, librarySource: .harbethFramework)
            let pipeline = try context.environment.makeComputePipelineState(identity)
            guard let encoder = context.commandBuffer.makeComputeCommandEncoder() else {
                throw HarbethError.makeComputeCommandEncoder
            }

            encoder.label = name
            encoder.setComputePipelineState(pipeline)
            bind(encoder)
            let threads = MTLSize(width: pipeline.threadExecutionWidth, height: 1, depth: 1)
            let groups = MTLSize(
                width: (source.width + threads.width - 1) / threads.width,
                height: source.height,
                depth: 1
            )
            encoder.dispatchThreadgroups(groups, threadsPerThreadgroup: threads)
            encoder.endEncoding()
        }

        try dispatch("CannyHorizontalBlur") { encoder in
            encoder.setTexture(source, index: 0)
            encoder.setTexture(horizontal, index: 1)
            encoder.setBuffer(weights, offset: 0, index: 0)
            encoder.setBytes(&tapCount, length: MemoryLayout<UInt32>.stride, index: 1)
            encoder.setBytes(&colorTransform, length: MemoryLayout<SIMD4<Float>>.stride, index: 2)
        }
        try dispatch("CannyVerticalBlur") { encoder in
            encoder.setTexture(horizontal, index: 0)
            encoder.setTexture(smoothed, index: 1)
            encoder.setBuffer(weights, offset: 0, index: 0)
            encoder.setBytes(&tapCount, length: MemoryLayout<UInt32>.stride, index: 1)
        }
        try dispatch("CannyClassifyEdges") { encoder in
            encoder.setTexture(smoothed, index: 0)
            encoder.setBuffer(parents, offset: 0, index: 0)
            encoder.setBytes(&cutoffs, length: MemoryLayout<SIMD2<Float>>.stride, index: 1)
        }
        try dispatch("CannyJoinEdges") { encoder in
            encoder.setBuffer(parents, offset: 0, index: 0)
            encoder.setBytes(&size, length: MemoryLayout<SIMD2<UInt32>>.stride, index: 1)
        }
        try dispatch("CannyMarkStrongComponents") { encoder in
            encoder.setBuffer(parents, offset: 0, index: 0)
            encoder.setBytes(&size, length: MemoryLayout<SIMD2<UInt32>>.stride, index: 1)
        }
        try dispatch("CannyWriteEdges") { encoder in
            encoder.setTexture(destination, index: 0)
            encoder.setBuffer(parents, offset: 0, index: 0)
        }
    }

    private static func gaussianWeights(sigma: Float, device: MTLDevice) throws -> MTLBuffer {
        // 与 MPS Canny 的公开高斯半径一致，在中心权重的约 1% 截断。
        let radius = ceil(Double(sigma) * 3.7)
        guard radius < Double(UInt32.max / 2),
              radius < Double(device.maxBufferLength / MemoryLayout<Float>.stride) else {
            throw HarbethError.filterParameterInvalid("Canny Gaussian radius exceeds the available Metal buffer range.")
        }
        let weights = (0...Int(radius)).map { offset in
            let distance = Double(offset) / Double(sigma)
            return Float(exp(-0.5 * distance * distance))
        }
        let normalization = weights[0] + 2 * weights.dropFirst().reduce(0, +)
        let normalized = weights.map { $0 / normalization }
        guard let buffer = normalized.withUnsafeBytes({ bytes in
            device.makeBuffer(bytes: bytes.baseAddress!, length: bytes.count)
        }) else {
            throw HarbethError.bufferCreationFailed
        }
        return buffer
    }
}
