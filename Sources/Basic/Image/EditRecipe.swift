//
//  EditRecipe.swift
//  Harbeth
//
//  Created by Condy on 2026/6/21.
//

import Foundation
import Metal

public enum EditRecipeMode: String, Sendable, Codable, Equatable, Hashable {
    case preview
    case final
}

struct EditRecipeContract: Sendable, Equatable {
    let mode: EditRecipeMode
    let profile: RenderProfile
    let renderIntent: RenderIntent
    let derivative: ImageDerivativeSpec
    let sourceTier: ImageSourceTier
}

public struct EditRecipe {
    public var sourceLoadingOptions: ImageLoadingOptions
    public var optics: OpticsRecipe?
    public var geometry: ImageTransformRecipe
    public var localEffects: [LocalEffectRecipe]
    public var previewProfile: RenderProfile
    public var finalProfile: RenderProfile
    public var previewDerivative: ImageDerivativeSpec
    public var finalDerivative: ImageDerivativeSpec

    public init(sourceLoadingOptions: ImageLoadingOptions = .default,
                optics: OpticsRecipe? = nil,
                geometry: ImageTransformRecipe = ImageTransformRecipe(),
                localEffects: [LocalEffectRecipe] = [],
                previewProfile: RenderProfile = .stablePreview,
                finalProfile: RenderProfile = .exportQuality,
                previewDerivative: ImageDerivativeSpec? = nil,
                finalDerivative: ImageDerivativeSpec? = nil) {
        self.sourceLoadingOptions = sourceLoadingOptions
        self.optics = optics
        self.geometry = geometry
        self.localEffects = localEffects
        self.previewProfile = previewProfile
        self.finalProfile = finalProfile
        self.previewDerivative = previewDerivative ?? previewProfile.defaultDerivativeSpec
        self.finalDerivative = finalDerivative ?? finalProfile.defaultDerivativeSpec
    }

    func contract(for mode: EditRecipeMode) -> EditRecipeContract {
        switch mode {
        case .preview:
            return EditRecipeContract(
                mode: mode,
                profile: previewProfile,
                renderIntent: previewProfile.defaultRenderIntent,
                derivative: previewDerivative,
                sourceTier: previewDerivative.sourceTier
            )
        case .final:
            return EditRecipeContract(
                mode: mode,
                profile: finalProfile,
                renderIntent: finalProfile.defaultRenderIntent,
                derivative: finalDerivative,
                sourceTier: finalDerivative.sourceTier
            )
        }
    }

    public func makeFilterChain(inputSize: C7Size, prefersQualityResize: Bool = true) -> [C7FilterProtocol] {
        makeBaseFilterChain(inputSize: inputSize, prefersQualityResize: prefersQualityResize)
    }

    public func makeNode(source: ImageSource, mode: EditRecipeMode = .preview) -> ImageNode {
        .recipe(source: source, recipe: self, mode: mode)
    }

    func planningDescriptor(for mode: EditRecipeMode) -> EditRecipePlanningDescriptor {
        let baseFilters = makeBaseFilterChain(inputSize: C7Size(width: 1, height: 1))
        let localEffectDescriptors = localEffects.map(\.recipeDescriptor)
        let localEffectCount = localEffects.reduce(0) { partial, effect in
            partial + effect.filters.count + 1 + (effect.foregroundBlendType == nil ? 0 : 1)
        }
        return EditRecipePlanningDescriptor(
            sourceLoadingOptions: sourceLoadingOptions,
            contract: contract(for: mode),
            baseFilterChain: FilterChainRecipe(filters: baseFilters.map(\.recipeDescriptor)),
            geometryFingerprint: geometry.isIdentity ? nil : geometry.fingerprint,
            localEffects: localEffectDescriptors,
            filterCount: baseFilters.count + localEffectCount
        )
    }

    func makeRenderPlan(source: ImageSource,
                        mode: EditRecipeMode = .preview,
                        extraFilters: [C7FilterProtocol] = [],
                        derivative: ImageDerivativeSpec? = nil,
                        samplerDescriptor: ImageSamplerDescriptor = .default,
                        inputSize: C7Size? = nil) throws -> RenderPlan {
        let source = resolvedSource(source)
        let size = try inputSize ?? source.resolvedSizeHint ?? C7Size(texture: source.makeTexture())
        let contract = contract(for: mode)
        let derivative = derivative ?? contract.derivative
        // 规划仅使用已声明的 mask。参数化 mask 在实际执行时才解析，避免诊断触发 GPU 工作。
        let filters = makeExecutionPreviewChain(
            inputSize: size, mode: mode, derivative: derivative,
            resolvedLocalEffects: declaredLocalEffects, appending: extraFilters
        )
        let preparation = localEffects.reduce(into: (bytes: 0, count: 0)) { cost, effect in
            let mask = effect.maskPreparationCost
            cost.bytes += mask.bytes
            cost.count += mask.count
        }
        return RenderExecutionCompiler.compile(
            filters: filters,
            inputSize: size,
            profile: contract.profile,
            derivative: derivative,
            compilationSource: .editRecipe,
            samplerDescriptor: samplerDescriptor,
            sourceDescriptor: source.descriptor,
            preparationCost: preparation
        ).plan
    }

    func makeRenderRecipe(source: ImageSource,
                          mode: EditRecipeMode = .preview,
                          extraFilters: [C7FilterProtocol] = [],
                          derivative: ImageDerivativeSpec? = nil,
                          samplerDescriptor: ImageSamplerDescriptor = .default,
                          sourceDescriptorOverride: ImageSourceDescriptor? = nil,
                          alphaTypeOverride: AlphaType? = nil,
                          orientationOverride: FrameOrientation? = nil,
                          inputSize: C7Size? = nil,
                          preparedPlan: RenderPlan? = nil) throws -> RenderRecipe {
        let source = resolvedSource(source)
        let plan = try preparedPlan ?? makeRenderPlan(
            source: source, mode: mode, extraFilters: extraFilters,
            derivative: derivative, samplerDescriptor: samplerDescriptor, inputSize: inputSize
        )
        let derivative = plan.diagnostics.derivative
        let outputCachePolicy: ImageCachePolicy =
            (geometry.isIdentity && (optics?.isIdentity ?? true) && localEffects.isEmpty && extraFilters.isEmpty)
            ? source.cachePolicy : .transient
        var processingNodes = plan.diagnostics.nodes.filter { $0.name != "DerivativeResize" }
        if derivative.outputSizePolicy != .source, processingNodes.isEmpty == false,
           plan.graph.nodes.last?.isResizeFilter == true {
            let processingFilters = makeExecutionPreviewChain(
                inputSize: plan.diagnostics.inputSize,
                mode: mode,
                derivative: derivative,
                resolvedLocalEffects: declaredLocalEffects,
                appending: extraFilters,
                includeDerivativeResize: false
            )
            let processingSize = processingFilters.reduce(plan.diagnostics.inputSize) { $1.resize(input: $0) }
            // 只移除配方在末尾追加的交付 resize，用户 geometry/extraFilters 中的 resize 仍保留。
            if derivative.resolvedOutputSize(for: processingSize) != processingSize {
                processingNodes.removeLast()
            }
        }
        let filters = processingNodes.map { diagnostic in
            FilterRecipeDescriptor(
                stableTypeID: diagnostic.name,
                modifier: diagnostic.kind.rawValue,
                parameterValues: diagnostic.parameterSummary.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" },
                resourceIdentity: nil,
                otherInputTextureCount: 0,
                pipelineFilterFingerprints: [],
                finalFilterFingerprint: nil
            ).withSamplerContract(plan.diagnostics.samplerDescriptor)
        }
        return RenderRecipe(
            renderProfile: String(describing: plan.profile),
            renderIntent: derivative.renderIntent,
            source: sourceDescriptorOverride ?? source.descriptor,
            outputDerivative: derivative,
            outputCachePolicy: outputCachePolicy,
            outputSemantic: derivative.semantic,
            alphaType: alphaTypeOverride ?? source.alphaType,
            orientation: orientationOverride ?? source.orientation,
            filters: filters,
            localEffects: localEffects.isEmpty ? nil : localEffects.map(\.recipeDescriptor),
            layerMasks: nil
        )
    }

    private var declaredLocalEffects: [ResolvedLocalEffect] {
        localEffects.map {
            ResolvedLocalEffect(
                filters: $0.filters,
                mask: $0.planningMask,
                foregroundBlendType: $0.foregroundBlendType,
                foregroundBlendOpacity: $0.foregroundBlendOpacity
            )
        }
    }

    func resolvedSource(_ source: ImageSource) -> ImageSource {
        switch source {
        case .asset(let asset):
            return .asset(
                ImageAsset(
                    storage: asset.storage,
                    loadingOptions: sourceLoadingOptions,
                    sourceTier: asset.sourceTier
                )
            )
        default:
            return source
        }
    }

    func makeBaseFilterChain(inputSize: C7Size,
                             prefersQualityResize: Bool = true,
                             appending extraFilters: [C7FilterProtocol] = []) -> [C7FilterProtocol] {
        var filters: [C7FilterProtocol] = []
        if let optics, optics.isIdentity == false {
            filters.append(contentsOf: optics.makeFilters())
        }
        filters.append(contentsOf: geometry.makeFilters(inputSize: inputSize, prefersQualityResize: prefersQualityResize))
        filters.append(contentsOf: extraFilters)
        return filters
    }

    func makeExecutionPreviewChain(inputSize: C7Size,
                                   mode: EditRecipeMode,
                                   derivative: ImageDerivativeSpec,
                                   resolvedLocalEffects: [ResolvedLocalEffect],
                                   appending extraFilters: [C7FilterProtocol] = [],
                                   includeDerivativeResize: Bool = true) -> [C7FilterProtocol] {
        var compiled = makeBaseFilterChain(inputSize: inputSize, appending: extraFilters)
        resolvedLocalEffects.forEach { effect in
            compiled.append(contentsOf: effect.filters)
            let placeholderMask = effect.mask
            compiled.append(MaskRegionBlend(effectTexture: placeholderMask.texture, mask: placeholderMask))
        }
        guard includeDerivativeResize else {
            return compiled
        }
        let baseOutputSize = compiled.reduce(inputSize) { size, filter in
            filter.resize(input: size)
        }
        let derivativeOutputSize = derivative.resolvedOutputSize(for: baseOutputSize)
        guard derivativeOutputSize != baseOutputSize else {
            return compiled
        }
        compiled.append(
            C7Resize(
                width: Float(derivativeOutputSize.width),
                height: Float(derivativeOutputSize.height)
            )
        )
        return compiled
    }

    func compileExecution(source: ImageSource,
                          mode: EditRecipeMode,
                          extraFilters: [C7FilterProtocol] = [],
                          derivative: ImageDerivativeSpec? = nil) throws -> CompiledEditRecipeExecution {
        let resolvedSource = resolvedSource(source)
        let input = try resolvedSource.makeTexture()
        let inputSize = C7Size(texture: input)
        let contract = contract(for: mode)
        let effectiveDerivative = derivative ?? contract.derivative
        let baseFilters = makeBaseFilterChain(inputSize: inputSize, appending: extraFilters)
        let resolvedLocalEffects = try localEffects.map { effect in
            try ResolvedLocalEffect(
                filters: effect.filters,
                mask: effect.resolvedMaskDescriptor(),
                foregroundBlendType: effect.foregroundBlendType,
                foregroundBlendOpacity: effect.foregroundBlendOpacity
            )
        }
        let diagnosticFilters = makeExecutionPreviewChain(
            inputSize: inputSize,
            mode: mode,
            derivative: effectiveDerivative,
            resolvedLocalEffects: resolvedLocalEffects,
            appending: extraFilters
        )
        let outputCachePolicy: ImageCachePolicy =
            (geometry.isIdentity && (optics?.isIdentity ?? true) && localEffects.isEmpty && extraFilters.isEmpty)
            ? resolvedSource.cachePolicy
            : .transient
        return CompiledEditRecipeExecution(
            source: resolvedSource,
            contract: contract,
            derivative: effectiveDerivative,
            inputTexture: input,
            inputSize: inputSize,
            baseFilters: baseFilters,
            localEffects: resolvedLocalEffects,
            diagnosticFilters: diagnosticFilters,
            outputCachePolicy: outputCachePolicy
        )
    }
}

struct ResolvedLocalEffect {
    let filters: [C7FilterProtocol]
    let mask: MaskDescriptor
    let foregroundBlendType: C7Blend.BlendType?
    let foregroundBlendOpacity: Float
}

struct EditRecipePlanningDescriptor {
    let sourceLoadingOptions: ImageLoadingOptions
    let contract: EditRecipeContract
    let baseFilterChain: FilterChainRecipe
    let geometryFingerprint: String?
    let localEffects: [LocalEffectRecipeDescriptor]
    let filterCount: Int

    var fingerprint: String {
        let baseFingerprint = baseFilterChain.filters.isEmpty ? "none" : baseFilterChain.fingerprint
        let localEffectsFingerprint = localEffects.isEmpty ? "none" : localEffects.map(\.fingerprint).joined(separator: "||")
        var components = [
            "loading=\(sourceLoadingOptions.fingerprint)",
            "profile=\(contract.profile)",
            contract.derivative.fingerprint,
            "base=\(baseFingerprint)",
            "localEffects=\(localEffectsFingerprint)"
        ]
        // 1×1 占位输入可能消除实际几何差异，计划身份还需保留声明的几何参数。
        if let geometryFingerprint { components.append("geometry={\(geometryFingerprint)}") }
        return components.joined(separator: "|")
    }
}

struct CompiledEditRecipeExecution {
    let source: ImageSource
    let contract: EditRecipeContract
    let derivative: ImageDerivativeSpec
    let inputTexture: MTLTexture
    let inputSize: C7Size
    let baseFilters: [C7FilterProtocol]
    let localEffects: [ResolvedLocalEffect]
    let diagnosticFilters: [C7FilterProtocol]
    let outputCachePolicy: ImageCachePolicy

    var profile: RenderProfile {
        contract.profile
    }

    var resolvedOutputSize: C7Size {
        diagnosticFilters.reduce(inputSize) { size, filter in
            filter.resize(input: size)
        }
    }
}
