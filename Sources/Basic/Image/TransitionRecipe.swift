//
//  TransitionRecipe.swift
//  Harbeth
//
//  Created by Condy on 2026/6/21.
//

import Foundation
import Metal

public enum TransitionKernelDescriptor {
    case custom(TransitionKernel)
    case dissolve
    case directionalWipe(angleDegrees: Float = 0, softness: Float = 0.02)
    case lumaWipe(lumaSource: ImageSource, softness: Float = 0.1)
    case displacement(displacementSource: ImageSource, scale: Float = 0.05)
    case pageCurl(
        angleDegrees: Float = 0,
        radius: Float = 0.22,
        shadowStrength: Float = 0.7,
        shadowRadius: Float = 0.06,
        backsideSource: ImageSource? = nil
    )

    var fingerprint: String {
        switch self {
        case .custom(let filter):
            return "custom|\(filter.identifier)"
        case .dissolve:
            return "dissolve"
        case .directionalWipe(let angleDegrees, let softness):
            return [
                "directionalWipe",
                "angle=\(stableTransitionFloatDescription(angleDegrees.isFinite ? angleDegrees.truncatingRemainder(dividingBy: 360) : 0))",
                "softness=\(stableTransitionFloatDescription(sanitizedTransitionFloat(softness, fallback: 0.02, range: 0.0001...(Float.greatestFiniteMagnitude / 4))))"
            ].joined(separator: "|")
        case .lumaWipe(let lumaSource, let softness):
            return [
                "lumaWipe",
                lumaSource.resolutionFingerprint,
                "softness=\(stableTransitionFloatDescription(sanitizedTransitionFloat(softness, fallback: 0.1, range: 0.0001...(Float.greatestFiniteMagnitude / 4))))"
            ].joined(separator: "|")
        case .displacement(let displacementSource, let scale):
            return [
                "displacement",
                displacementSource.resolutionFingerprint,
                "scale=\(stableTransitionFloatDescription((scale.isFinite ? scale : 0.05)))"
            ].joined(separator: "|")
        case .pageCurl(let angleDegrees, let radius, let shadowStrength, let shadowRadius, let backsideSource):
            let effectiveAngle = angleDegrees.isFinite ? angleDegrees.truncatingRemainder(dividingBy: 360) : 0
            let effectiveRadius = sanitizedTransitionFloat(radius, fallback: 0.22, range: 0.001...0.5)
            let effectiveShadowStrength = sanitizedTransitionFloat(shadowStrength, fallback: 0.7, range: 0...1)
            let effectiveShadowRadius = sanitizedTransitionFloat(shadowRadius, fallback: 0.06, range: 0.001...0.5)
            return [
                "pageCurl",
                "angle=\(stableTransitionFloatDescription(effectiveAngle))",
                "radius=\(stableTransitionFloatDescription(effectiveRadius))",
                "shadowStrength=\(stableTransitionFloatDescription(effectiveShadowStrength))",
                "shadowRadius=\(stableTransitionFloatDescription(effectiveShadowRadius))",
                backsideSource.map { "backside={\($0.resolutionFingerprint)}" } ?? "backside=fallback"
            ].joined(separator: "|")
        }
    }

    func makeFilter(toTexture: MTLTexture?, progress: Float) throws -> C7FilterProtocol {
        switch self {
        case .custom(var filter):
            // Refresh per-frame source texture and progress; preserve user-provided auxiliary textures.
            guard let toTexture else { throw HarbethError.configurationInvalid("自定义转场需要完整的目标纹理") }
            filter.toTexture = toTexture
            filter.progress = progress
            return filter
        case .dissolve:
            return DissolveTransition(toTexture: toTexture, progress: progress)
        case .directionalWipe(let angleDegrees, let softness):
            return DirectionalWipeTransition(
                toTexture: toTexture,
                progress: progress,
                angleDegrees: angleDegrees,
                softness: softness
            )
        case .lumaWipe(let lumaSource, let softness):
            return LumaWipeTransition(
                toTexture: toTexture,
                lumaTexture: toTexture == nil ? nil : try lumaSource.makeTexture(),
                progress: progress,
                softness: softness
            )
        case .displacement(let displacementSource, let scale):
            return DisplacementTransition(
                toTexture: toTexture,
                displacementTexture: toTexture == nil ? nil : try displacementSource.makeTexture(),
                progress: progress,
                scale: scale
            )
        case .pageCurl(let angleDegrees, let radius, let shadowStrength, let shadowRadius, let backsideSource):
            return PageCurlTransition(
                toTexture: toTexture,
                backsideTexture: toTexture == nil ? nil : try backsideSource.map { try transitionColorTexture($0) },
                plansBackside: backsideSource != nil,
                progress: progress,
                angleDegrees: angleDegrees,
                radius: radius,
                shadowStrength: shadowStrength,
                shadowRadius: shadowRadius
            )
        }
    }
}

private func stableTransitionFloatDescription(_ value: Float) -> String {
    String(format: "%.6f", locale: Locale(identifier: "en_US_POSIX"), value) + "#\(value.bitPattern)"
}

func sanitizedTransitionFloat(_ value: Float, fallback: Float, range: ClosedRange<Float>) -> Float {
    guard value.isFinite else { return fallback }
    return min(max(value, range.lowerBound), range.upperBound)
}

public struct TransitionRecipe {
    public var from: ImageSource
    public var to: ImageSource
    public var kernel: TransitionKernelDescriptor
    public var progress: Float
    public var profile: RenderProfile
    public var derivative: ImageDerivativeSpec

    public init(from: ImageSource,
                to: ImageSource,
                kernel: TransitionKernelDescriptor,
                progress: Float,
                profile: RenderProfile = .stablePreview,
                derivative: ImageDerivativeSpec? = nil) {
        self.from = from
        self.to = to
        self.kernel = kernel
        self.progress = progress.isFinite ? min(max(progress, 0), 1) : 0
        self.profile = profile
        self.derivative = derivative ?? profile.defaultDerivativeSpec
    }

    public func makeNode() -> ImageNode {
        .transition(self)
    }

    /// 内置转场的尺寸取决于起始画面。仅在执行时解码目标、亮度、位移或背面素材。
    /// 自定义转场可能依据目标纹理计算尺寸，保留原有绑定时机。
    func planningFilter() throws -> C7FilterProtocol {
        if case .custom = kernel { return try makeFilter() }
        return try kernel.makeFilter(toTexture: nil, progress: progress)
    }

    /// 只统计规格已知、需要创建独立纹理的输入。裸纹理归宿主持有。
    var preparationCost: (bytes: Int, count: Int) {
        var cost = (bytes: 0, count: 0)
        func include(_ source: ImageSource, color: Bool) {
            guard let size = source.resolvedSizeHint else { return }
            let descriptor = source.descriptor
            let format = descriptor.texturePixelFormat?.metalPixelFormat
                ?? descriptor.yCbCrDecodeContract?.destinationPixelFormat
            guard let format else { return }
            let copies: Int
            switch source {
            case .texture: copies = 0
            case .pixelBuffer, .sampleBuffer: copies = descriptor.yCbCrDecodeContract == nil ? 0 : 1
            default: copies = 1
            }
            let count = copies + (color && source.alphaType == .nonPremultiplied ? 1 : 0)
            cost.bytes += size.width * size.height * format.renderBytesPerPixel * count
            cost.count += count
        }
        switch kernel {
        case .custom: return (0, 0)
        case .lumaWipe(let source, _), .displacement(let source, _): include(source, color: false)
        case .pageCurl(_, _, _, _, let backside): if let backside { include(backside, color: true) }
        case .dissolve, .directionalWipe: break
        }
        include(to, color: true)
        return cost
    }

    func makeFilter() throws -> C7FilterProtocol {
        let texture: MTLTexture
        if case .custom = kernel { texture = try to.makeTexture() }
        else { texture = try transitionColorTexture(to) }
        return try kernel.makeFilter(toTexture: texture, progress: progress)
    }
}

extension ImageNode {
    public static func transition(_ recipe: TransitionRecipe) -> ImageNode {
        ImageNode(storage: .transition(recipe))
    }

    public static func transition(from: ImageSource,
                                  to: ImageSource,
                                  kernel: TransitionKernelDescriptor,
                                  progress: Float,
                                  profile: RenderProfile = .stablePreview,
                                  derivative: ImageDerivativeSpec? = nil) -> ImageNode {
        transition(
            TransitionRecipe(
                from: from,
                to: to,
                kernel: kernel,
                progress: progress,
                profile: profile,
                derivative: derivative
            )
        )
    }
}

// 辅助亮度/位移是数据，只有目标与背面颜色来源需要正规化关联。
private func transitionColorTexture(_ source: ImageSource) throws -> MTLTexture {
    let texture = try source.makeTexture()
    guard source.alphaType == .nonPremultiplied else { return texture }
    return try HarbethIO(element: texture, filter: C7PremultiplyAlpha()).output()
}
