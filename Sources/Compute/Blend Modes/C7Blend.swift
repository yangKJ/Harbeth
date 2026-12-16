//
//  C7Blend.swift
//  Harbeth
//
//  Created by Condy on 2022/2/13.
//

import Foundation
import MetalKit

public struct C7Blend: C7FilterProtocol, BlitProtocol {
    
    public enum BlendType {
        case add
        case alpha
        case colorBurn
        case colorDodge
        case darken
        case darkerColor
        case difference
        case dissolve
        case divide
        case exclusion
        case hardLight
        case hardMix
        case hue
        case lighten
        case lighterColor
        case linearBurn
        case linearLight
        case luminosity
        case mask
        case multiply
        case normal
        case overlay
        case pinLight
        case saturation
        case screen
        case softLight
        case sourceOver
        case subtract
        case vividLight
        case color
    }
    
    /// Intensity range, used to adjust the mixing ratio of filters and sources.
    @ZeroOneRange public var intensity: Float = R.intensityRange.value
    
    public var modifier: ModifierEnum {
        return isBypassed ? .blit : .compute(kernel: blendType.kernel)
    }
    
    public var factors: [Float] {
        return [intensity.isFinite ? intensity : 0]
    }
    
    public var otherInputTextures: C7InputTextures {
        return isBypassed ? [] : [blendTexture!]
    }
    
    public var memoryAccessPattern: MemoryAccessPattern {
        .dualTexture
    }
    
    private var isBypassed: Bool { blendTexture == nil || !intensity.isFinite || intensity <= 0 }
    public var kernelPixelContract: KernelPixelContract {
        .init(inputAlphaExpectation: isBypassed ? .preserveInput : .premultiplied,
              outputAlpha: isBypassed ? .preserveInput : .premultiplied, precision: .float32,
              samplingFootprint: isBypassed ? .point : .dynamic,
              coordinateDependency: isBypassed ? .local : .fullImage,
              globalDependency: isBypassed ? .none : .imageDimensions)
    }
    public var kernelOutputContract: RenderOutputContract { isBypassed ? .preserveInput : .premultipliedColorOutput }

    /// 等尺寸的两路输入需使用返回的同一矩形分别裁切后再混合。
    /// 仅裁切主图会让前景按整图重新采样。旁路不读取前景，尺寸不一致时拒绝推导。
    public func inputReadContexts(for output: TextureRegionContext) throws -> (
        primary: TextureRegionContext, blend: TextureRegionContext?
    ) {
        let primary = try output.inputReadContext(forInputLogicalExtent: output.logicalExtent, footprint: .point)
        guard !isBypassed, let blendTexture else { return (primary, nil) }
        let extent = CGRect(x: 0, y: 0, width: blendTexture.width, height: blendTexture.height)
        return (primary, try output.inputReadContext(forInputLogicalExtent: extent, footprint: .point))
    }

    public func encode(commandBuffer: MTLCommandBuffer, textures: [MTLTexture]) throws -> MTLTexture {
        guard textures.count >= 2 else { throw HarbethError.filterParameterInvalid("混合旁路缺少来源或目标") }
        let output = textures[0], input = textures[1]
        guard input.width == output.width, input.height == output.height else { throw HarbethError.textureSizeMismatch }
        if input === output { return output }
        if input.pixelFormat != output.pixelFormat {
            return try C7PixelFormatChange().applyAtTexture(form: input, to: output, for: commandBuffer)
        }
        guard let encoder = commandBuffer.makeBlitCommandEncoder() else { throw HarbethError.makeBlitCommandEncoder }
        encoder.copy(
            from: input,
            sourceSlice: 0,
            sourceLevel: 0,
            sourceOrigin: .init(x: 0, y: 0, z: 0),
            sourceSize: .init(width: input.width, height: input.height, depth: 1),
            to: output,
            destinationSlice: 0,
            destinationLevel: 0,
            destinationOrigin: .init(x: 0, y: 0, z: 0)
        )
        encoder.endEncoding()
        return output
    }

    private var blendTexture: MTLTexture?
    /// 将混合模式与当前是否旁路分开，配方可以在未绑定纹理时保存模式。
    public private(set) var blendType: C7Blend.BlendType
    
    public init(with type: C7Blend.BlendType, image: C7Image, intensity: Float = 1.0) {
        let overTexture = image.cgImage?.c7.toTexture()
        self.init(with: type, blendTexture: overTexture, intensity: intensity)
    }
    
    public init(with type: C7Blend.BlendType, blendTexture: MTLTexture?, intensity: Float = 1.0) {
        self.blendType = type
        self.blendTexture = blendTexture
        self.intensity = intensity
    }
    
    public func updateBlend(_ type: C7Blend.BlendType) -> Self {
        var copy = self
        copy.blendType = type
        return copy
    }
    
    public func updateBlendImage(_ image: C7Image) -> Self {
        var copy = self
        copy.blendTexture = image.cgImage?.c7.toTexture()
        return copy
    }
    
    public func updateIntensity(_ intensity: CGFloat) -> Self {
        var copy = self
        copy.intensity = Float(intensity)
        return copy
    }
}

extension C7Blend.BlendType: Hashable, Identifiable, Sendable, Codable {
    
    public var id: String {
        kernel
    }
    
    public var kernel: String {
        switch self {
        case .add:
            return "C7BlendColorAdd"
        case .alpha:
            return "C7BlendColorAlpha"
        case .colorBurn:
            return "C7BlendColorBurn"
        case .colorDodge:
            return "C7BlendColorDodge"
        case .darken:
            return "C7BlendDarken"
        case .darkerColor:
            return "C7BlendDarkerColor"
        case .difference:
            return "C7BlendDifference"
        case .dissolve:
            return "C7BlendDissolve"
        case .divide:
            return "C7BlendDivide"
        case .exclusion:
            return "C7BlendExclusion"
        case .hardLight:
            return "C7BlendHardLight"
        case .hardMix:
            return "C7BlendHardMix"
        case .hue:
            return "C7BlendHue"
        case .lighten:
            return "C7BlendLighten"
        case .lighterColor:
            return "C7BlendLighterColor"
        case .linearBurn:
            return "C7BlendLinearBurn"
        case .linearLight:
            return "C7BlendLinearLight"
        case .luminosity:
            return "C7BlendLuminosity"
        case .mask:
            return "C7BlendMask"
        case .multiply:
            return "C7BlendMultiply"
        case .normal:
            return "C7BlendNormal"
        case .overlay:
            return "C7BlendOverlay"
        case .pinLight:
            return "C7BlendPinLight"
        case .saturation:
            return "C7BlendSaturation"
        case .screen:
            return "C7BlendScreen"
        case .softLight:
            return "C7BlendSoftLight"
        case .sourceOver:
            return "C7BlendSourceOver"
        case .subtract:
            return "C7BlendSubtract"
        case .vividLight:
            return "C7BlendVividLight"
        case .color:
            return "C7BlendColor"
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let kernel = try container.decode(String.self)
        guard let value = Self.allCases.first(where: { $0.kernel == kernel }) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported blend kernel: \(kernel)")
        }
        self = value
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(kernel)
    }
}

private extension C7Blend.BlendType {
    static var allCases: [C7Blend.BlendType] {
        [
            .add, .alpha, .colorBurn, .colorDodge, .darken, .darkerColor,
            .difference, .dissolve, .divide, .exclusion, .hardLight, .hardMix,
            .hue, .lighten, .lighterColor, .linearBurn, .linearLight, .luminosity,
            .mask, .multiply, .normal, .overlay, .pinLight, .saturation, .screen,
            .softLight, .sourceOver, .subtract, .vividLight, .color
        ]
    }
}
