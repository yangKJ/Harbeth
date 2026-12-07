//
//  MPSMorphology.swift
//  Harbeth
//
//  Created by Condy on 2026/8/5.
//

import Foundation
import MetalPerformanceShaders

/// 基于 MPS 的有界矩形或圆形形态学原子。
///
/// 内部使用全零 probe，因此与 MPS 的 area max/min 行为一致。kernel 统一收敛到
/// `1...9` 的奇数，保持与现有 mask morphology 的边界一致。
public struct MPSMorphology: MPSKernelProtocol {

    public enum Operation: Sendable {
        case dilate
        case erode
    }

    public static let kernelSizeRange = 1...9

    public let operation: Operation
    public let kernelSize: Int
    private let usesDisk: Bool

    public var modifier: ModifierEnum {
        .mps(performance: morphology)
    }

    public var factors: [Float] {
        let fields: [Float] = [operation == .dilate ? 1 : 0, Float(kernelSize)]
        return usesDisk ? fields + [1] : fields
    }

    public var memoryAccessPattern: MemoryAccessPattern {
        .neighborhood
    }

    public var samplingFootprint: SamplingFootprint {
        .neighborhood(radius: kernelSize / 2)
    }

    public var kernelPixelContract: KernelPixelContract {
        .init(samplingFootprint: samplingFootprint)
    }

    public init(operation: Operation, kernelSize: Int = 3) {
        self.init(operation: operation, kernelSize: kernelSize, device: HarbethContext.shared.device)
    }

    /// 圆形 probe 仅用于归一化覆盖率，圆外样本对极值无贡献。
    public init(operation: Operation, coverageDiskRadius radius: Int) throws {
        guard (1...24).contains(radius) else {
            throw HarbethError.filterParameterInvalid("覆盖率圆形半径必须在 1...24 像素之间。")
        }
        let width = radius * 2 + 1
        let values: [Float] = (0..<(width * width)).map { index in
            let x = index % width - radius
            let y = index / width - radius
            return x * x + y * y <= radius * radius ? 0 : 2
        }
        self.init(operation: operation, width: width, values: values, disk: true, device: HarbethContext.shared.device)
    }

    init(operation: Operation, kernelSize: Int, device: MTLDevice) {
        let width = Self.normalize(kernelSize)
        self.init(operation: operation, width: width,
                  values: [Float](repeating: 0, count: width * width), disk: false, device: device)
    }

    private init(operation: Operation, width: Int, values: [Float], disk: Bool, device: MTLDevice) {
        self.operation = operation
        self.kernelSize = width
        self.usesDisk = disk
        self.morphology = values.withUnsafeBufferPointer { buffer in
            switch operation {
            case .dilate:
                MPSImageDilate(
                    device: device,
                    kernelWidth: width,
                    kernelHeight: width,
                    values: buffer.baseAddress!
                )
            case .erode:
                MPSImageErode(
                    device: device,
                    kernelWidth: width,
                    kernelHeight: width,
                    values: buffer.baseAddress!
                )
            }
        }
    }

    public func encode(commandBuffer: MTLCommandBuffer, textures: [MTLTexture]) throws -> MTLTexture {
        let (destination, source) = try mpsTexturePair(from: textures)
        guard destination.width == source.width, destination.height == source.height else {
            throw HarbethError.textureSizeMismatch
        }
        morphology.encode(commandBuffer: commandBuffer, sourceTexture: source, destinationTexture: destination)
        return destination
    }

    static func normalize(_ value: Int) -> Int {
        let clamped = min(max(value, kernelSizeRange.lowerBound), kernelSizeRange.upperBound)
        return clamped.isMultiple(of: 2) ? min(clamped + 1, kernelSizeRange.upperBound) : clamped
    }

    private let morphology: MPSUnaryImageKernel
}
