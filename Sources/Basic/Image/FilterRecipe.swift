//
//  FilterRecipe.swift
//  Harbeth
//
//  Created by Condy on 2026/6/20.
//
import Foundation

/// 有界缓存既有 POSIX 格式的纯数值映射，保留舍入、正负零与非有限值的完整字节。
final class RecipeFloatDescriptionCache: @unchecked Sendable {
    static let shared = RecipeFloatDescriptionCache()
    private let lock = NSLock()
    private var descriptions: [UInt32: String] = [:]

    func description(for value: Float) -> String {
        let key = value.bitPattern
        if let cached = lock.withLock({ descriptions[key] }) { return cached }
        let description = String(format: "%.6f", locale: Locale(identifier: "en_US_POSIX"), value)
        return lock.withLock {
            if let cached = descriptions[key] { return cached }
            if descriptions.count >= 1024 { descriptions.removeAll(keepingCapacity: true) }
            descriptions[key] = description
            return description
        }
    }
}

struct FilterRecipeDescriptor: Sendable, Hashable, Codable {
    let stableTypeID: String
    let modifier: String
    fileprivate(set) var parameterValues: [String]
    let resourceIdentity: String?
    let otherInputTextureCount: Int
    let pipelineFilterFingerprints: [String]
    let finalFilterFingerprint: String?
    let executionContractFingerprint: String

    init(
        stableTypeID: String,
        modifier: String,
        parameterValues: [String],
        resourceIdentity: String?,
        otherInputTextureCount: Int,
        pipelineFilterFingerprints: [String],
        finalFilterFingerprint: String?,
        executionContractFingerprint: String = "none"
    ) {
        self.stableTypeID = stableTypeID
        self.modifier = modifier
        self.parameterValues = parameterValues
        self.resourceIdentity = resourceIdentity
        self.otherInputTextureCount = otherInputTextureCount
        self.pipelineFilterFingerprints = pipelineFilterFingerprints
        self.finalFilterFingerprint = finalFilterFingerprint
        self.executionContractFingerprint = executionContractFingerprint
    }

    var fingerprint: String {
        fingerprint(resourceIdentity: resourceIdentity)
    }

    func fingerprint(resourceIdentity: String?) -> String {
        var components = [
            stableTypeID,
            modifier,
            parameterValues.joined(separator: ","),
            "resource=\(resourceIdentity ?? "none")",
            "inputs=\(otherInputTextureCount)",
            "execution=\(executionContractFingerprint)"
        ]
        if pipelineFilterFingerprints.isEmpty == false {
            components.append("pipeline=\(pipelineFilterFingerprints.joined(separator: " -> "))")
        }
        if let finalFilterFingerprint {
            components.append("final=\(finalFilterFingerprint)")
        }
        return components.joined(separator: "|")
    }

    /// 记录该步骤收到的请求采样合同；是否完全消费仍由 sampler coverage 说明。
    func withSamplerContract(_ descriptor: ImageSamplerDescriptor) -> FilterRecipeDescriptor {
        guard descriptor != .default else { return self }
        return FilterRecipeDescriptor(
            stableTypeID: stableTypeID,
            modifier: modifier,
            parameterValues: parameterValues,
            resourceIdentity: resourceIdentity,
            otherInputTextureCount: otherInputTextureCount,
            pipelineFilterFingerprints: pipelineFilterFingerprints,
            finalFilterFingerprint: finalFilterFingerprint,
            executionContractFingerprint: executionContractFingerprint + "|sampler={\(descriptor.fingerprint)}"
        )
    }
}

struct FilterChainRecipe: Sendable, Hashable, Codable {
    let filters: [FilterRecipeDescriptor]

    init(filters: [FilterRecipeDescriptor]) {
        self.filters = filters
    }

    var fingerprint: String {
        filters.map(\.fingerprint).joined(separator: " -> ")
    }
}

struct RenderRecipe: Sendable, Hashable, Codable {
    let renderProfile: String
    let renderIntent: RenderIntent
    let source: ImageSourceDescriptor
    let outputDerivative: ImageDerivativeSpec
    let outputCachePolicy: ImageCachePolicy
    let outputSemantic: ImageSemanticDescriptor
    let alphaType: AlphaType
    let orientation: FrameOrientation
    let filters: [FilterRecipeDescriptor]
    let localEffects: [LocalEffectRecipeDescriptor]?
    let layerMasks: [LayerMaskRecipeDescriptor]?
    /// edit 输入已执行的处理；不包含 profile、derivative 或缓存策略，旧配方缺省为 nil。
    var upstreamProcessingFingerprint: String? = nil

    var fingerprint: String {
        let localEffectPart = localEffects?.map { descriptor in
            let blend = descriptor.foregroundBlendMode ?? "none"
            return "\(descriptor.mask.fingerprint):blend=\(blend):opacity=\(String(format: "%.4f", descriptor.foregroundBlendOpacity))"
        }.joined(separator: "||") ?? "none"
        let layerMaskPart = layerMasks?.map { descriptor in
            "layer=\(descriptor.layerIndex):mask=\(descriptor.mask?.fingerprint ?? "none"):compositing=\(descriptor.compositingMask?.fingerprint ?? "none")"
        }.joined(separator: "||") ?? "none"
        let localFingerprint = [
            "profile=\(renderProfile)",
            "intent=\(renderIntent.rawValue)",
            source.fingerprint,
            outputDerivative.fingerprint,
            "outputCache=\(outputCachePolicy.rawValue)",
            outputSemantic.fingerprint,
            "alpha=\(alphaType.rawValue)",
            "orientation=\(orientation.rawValue)",
            filters.map(\.fingerprint).joined(separator: " -> "),
            "localEffects=\(localEffectPart)",
            "layerMasks=\(layerMaskPart)"
        ].joined(separator: " || ")
        guard let upstreamProcessingFingerprint else { return localFingerprint }
        return localFingerprint + " || upstreamProcessing={\(upstreamProcessingFingerprint)}"
    }

    /// 只描述会改变画面内容的配方部分。profile、derivative、缓存和交付语义
    /// 由 render parity 的 delivery 维度单独比较，避免把合法的预览/导出差异
    /// 误报为编辑内容漂移。
    var processingFingerprint: String {
        // 空 edit 只改变交付描述时，继续沿用输入处理身份。
        if let upstreamProcessingFingerprint, hasLocalProcessing == false {
            return upstreamProcessingFingerprint
        }
        let localEffectPart = localEffects?.map(\.fingerprint).joined(separator: "||") ?? "none"
        let layerMaskPart = layerMasks?.map { descriptor in
            "layer=\(descriptor.layerIndex):mask=\(descriptor.mask?.fingerprint ?? "none"):compositing=\(descriptor.compositingMask?.fingerprint ?? "none")"
        }.joined(separator: "||") ?? "none"
        let localFingerprint = [
            "sourceKind=\(source.kind)",
            "alpha=\(alphaType.rawValue)",
            "orientation=\(orientation.rawValue)",
            filters.map(\.fingerprint).joined(separator: " -> "),
            "localEffects=\(localEffectPart)",
            "layerMasks=\(layerMaskPart)"
        ].joined(separator: " || ")
        guard let upstreamProcessingFingerprint else { return localFingerprint }
        return "upstreamProcessing={\(upstreamProcessingFingerprint)} || current={\(localFingerprint)}"
    }

    func withUpstreamProcessing(from upstream: RenderRecipe) -> RenderRecipe {
        var result = self
        result.upstreamProcessingFingerprint = upstream.hasLocalProcessing || upstream.upstreamProcessingFingerprint != nil
            ? upstream.processingFingerprint : nil
        return result
    }

    private var hasLocalProcessing: Bool {
        !filters.isEmpty || localEffects?.isEmpty == false || layerMasks?.isEmpty == false
    }
}

extension C7FilterProtocol {
    var recipeDescriptor: FilterRecipeDescriptor {
        guard var template = PointwiseFusionPlanner.recipeTemplate(for: self) else { return uncachedRecipeDescriptor }
        template.parameterValues = factors.map { "floatBits:\($0.bitPattern)" }
        return template
    }

    var uncachedRecipeDescriptor: FilterRecipeDescriptor {
        if let pipelineFilter = self as? C7FilterPipelineProtocol {
            let pipelineDescriptors = pipelineFilter.pipelineFilters.map(\.recipeDescriptor)
            let finalDescriptor = pipelineFilter.makeFinalFilter(otherInputTextures: nil)?.recipeDescriptor
            return FilterRecipeDescriptor(
                stableTypeID: stableTypeID,
                modifier: "pipeline(\(pipelineFilter.pipelineExecutionStyle.rawValue))",
                parameterValues: pipelineDescriptors.map(\.fingerprint),
                resourceIdentity: pipelineFilter.kernelResourceIdentity,
                otherInputTextureCount: pipelineFilter.pipelineOtherInputCount,
                pipelineFilterFingerprints: pipelineDescriptors.map(\.fingerprint),
                finalFilterFingerprint: finalDescriptor?.fingerprint,
                executionContractFingerprint: executionContractFingerprint
            )
        }
        let bindings = kernelParameterBindings
        return FilterRecipeDescriptor(
            stableTypeID: stableTypeID,
            modifier: resolvedModifierDescription.recipeName,
            parameterValues: bindings.isEmpty ? factors.map { "floatBits:\($0.bitPattern)" } : bindings.map(\.fingerprint),
            resourceIdentity: kernelResourceIdentity,
            otherInputTextureCount: otherInputTextures.count,
            pipelineFilterFingerprints: [],
            finalFilterFingerprint: nil,
            executionContractFingerprint: executionContractFingerprint
        )
    }

    private var executionContractFingerprint: String {
        let constants = computeKernelFunctionConstants
            .sorted { lhs, rhs in
                if lhs.name == rhs.name {
                    return (lhs.index ?? -1) < (rhs.index ?? -1)
                }
                return lhs.name < rhs.name
            }
            .map(\.fingerprint)
            .joined(separator: "||")
        let capabilities = (self as? C7MetalCommandEncodingProtocol)?
            .requiredMetalCapabilities
            .map(\.rawValue)
            .sorted()
            .joined(separator: ",") ?? "none"
        return [
            computeKernelLibrarySource.fingerprint,
            "constants=\(constants.isEmpty ? "none" : constants)",
            destinationTextureContract.fingerprint,
            resolvedOutputContract.fingerprint,
            "capabilities=\(capabilities)",
            "configuration=\(kernelConfigurationIdentity ?? "none")",
            "pixel=\(kernelPixelContract.fingerprint)"
        ].joined(separator: "|")
    }

    static func stableFloatDescription(_ value: Float) -> String {
        RecipeFloatDescriptionCache.shared.description(for: value)
    }
}

extension Array where Element == C7FilterProtocol {
    var chainRecipe: FilterChainRecipe {
        FilterChainRecipe(filters: map(\.recipeDescriptor))
    }
}
