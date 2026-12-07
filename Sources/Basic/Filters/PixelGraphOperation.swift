//
//  PixelGraphOperation.swift
//  Harbeth
//
//  Created by Condy on 2026/11/1.
//

import CoreGraphics
import Metal
import simd

/// Numeric RGBA operations. Inputs and outputs use the same premultiplied representation.
public struct PixelGraphOperation: C7FilterProtocol {
    public enum Operation: Int {
        case matrix, clamp, maskRed, maskAlpha, multiply, unpremultiply
        case opaque, interpolate, preserveAlpha, constant, multiplyCoverage
    }
    public let operation: Operation
    public let background: MTLTexture
    public let mask: MTLTexture
    public let rows: [SIMD4<Float>]
    public let bias: SIMD4<Float>
    public let maximum: SIMD4<Float>

    public init(_ operation: Operation,
                background: MTLTexture,
                mask: MTLTexture? = nil,
                rows: [SIMD4<Float>] = [],
                bias: SIMD4<Float> = .zero,
                maximum: SIMD4<Float> = .one) {
        self.operation = operation
        self.background = background
        self.mask = mask ?? background
        self.rows = rows.count == 4 ? rows : [SIMD4(1, 0, 0, 0), SIMD4(0, 1, 0, 0), SIMD4(0, 0, 1, 0), SIMD4(0, 0, 0, 1)]
        self.bias = bias
        self.maximum = maximum
    }

    public func combinationBegin(for buffer: MTLCommandBuffer, source texture: MTLTexture, dest texture2: MTLTexture) throws -> MTLTexture {
        guard [background, mask].allSatisfy({ $0.width == texture.width && $0.height == texture.height }) else {
            throw HarbethError.textureSizeMismatch
        }
        return texture
    }
    public var modifier: ModifierEnum {
        .compute(kernel: background.pixelFormat == .rgba32Float ? "PixelGraphOperationFloat32" : "PixelGraphOperation")
    }
    public var otherInputTextures: C7InputTextures { [background, mask] }
    public var memoryAccessPattern: MemoryAccessPattern { .multiTexture }
    public var kernelParameterBindings: [KernelParameterBinding] {
        [
            KernelParameterBinding(name: "operation", index: 0, stage: .compute, value: .int(operation.rawValue))
        ] + rows.enumerated().map {
            KernelParameterBinding(name: "row\($0.offset)", index: $0.offset + 1, stage: .compute, value: .float4($0.element))
        } + [
            KernelParameterBinding(name: "bias", index: 5, stage: .compute, value: .float4(bias)),
            KernelParameterBinding(name: "maximum", index: 6, stage: .compute, value: .float4(maximum))
        ]
    }
}

/// Samples a finite source region using an inverse projective mapping in pixel coordinates.
public struct ImageRegionTransform: C7FilterProtocol, GeometryParameterValidating {
    public enum Interpolation: Sendable { case linear, lanczos }
    public let sourceRegion: CGRect
    public let outputRegion: CGRect
    public let inverse: simd_float3x3
    public let edgeClamped: Bool
    public let outputSize: CGSize?
    public let interpolation: Interpolation
    public let usesFloat32: Bool

    public init(sourceRegion: CGRect,
                outputRegion: CGRect,
                inverse: simd_float3x3,
                edgeClamped: Bool = false,
                outputSize: CGSize? = nil,
                interpolation: Interpolation = .linear,
                usesFloat32: Bool = false) {
        self.sourceRegion = sourceRegion
        self.outputRegion = outputRegion
        self.inverse = inverse
        self.edgeClamped = edgeClamped
        self.outputSize = outputSize
        self.interpolation = interpolation
        self.usesFloat32 = usesFloat32
    }
    func validateGeometryParameters() throws {
        let values = [
            sourceRegion.minX, sourceRegion.minY, sourceRegion.width, sourceRegion.height,
            outputRegion.minX, outputRegion.minY, outputRegion.width, outputRegion.height
        ]
        guard !usesFloat32 || interpolation == .linear else {
            throw HarbethError.configurationInvalid("Float32 区域变换当前需要线性插值。")
        }
        guard values.allSatisfy({ $0.isFinite && abs($0) < 1e7 }),
              sourceRegion.width > 0, sourceRegion.height > 0, outputRegion.width > 0, outputRegion.height > 0,
              (0..<3).allSatisfy({ inverse[$0].x.isFinite && inverse[$0].y.isFinite && inverse[$0].z.isFinite }) else {
            throw HarbethError.configurationInvalid("区域变换需要有限矩阵、有效范围和正尺寸。")
        }
        if let outputSize {
            guard outputSize.width.isFinite, outputSize.height.isFinite,
                  outputSize.width >= 1, outputSize.height >= 1,
                  outputSize.width < 1e7, outputSize.height < 1e7 else {
                throw HarbethError.configurationInvalid("区域变换输出尺寸必须能表示为正整数。")
            }
        }
    }
    public func resize(input size: C7Size) -> C7Size {
        guard let outputSize, (try? validateGeometryParameters()) != nil else { return size }
        return C7Size(width: Int(outputSize.width), height: Int(outputSize.height))
    }
    public var modifier: ModifierEnum {
        if interpolation == .lanczos { return .compute(kernel: "ImageRegionLanczosTransform") }
        return .compute(kernel: usesFloat32 ? "ImageRegionTransformFloat32" : "ImageRegionTransform")
    }
    public var kernelParameterBindings: [KernelParameterBinding] {
        let rows = (0..<3).map { SIMD4<Float>(inverse[0][$0], inverse[1][$0], inverse[2][$0], 0) }
        return [
            KernelParameterBinding(name: "sourceRegion", index: 0, stage: .compute, value: .float4(sourceRegion.c7.toSIMD4())),
            KernelParameterBinding(name: "outputRegion", index: 1, stage: .compute, value: .float4(outputRegion.c7.toSIMD4()))
        ] + rows.enumerated().map {
            KernelParameterBinding(name: "row\($0.offset)", index: $0.offset + 2, stage: .compute, value: .float4($0.element))
        } + [
            KernelParameterBinding(name: "clamped", index: 5, stage: .compute, value: .bool(edgeClamped))
        ]
    }
}
