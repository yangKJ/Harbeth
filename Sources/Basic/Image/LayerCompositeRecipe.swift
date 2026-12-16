//
//  LayerCompositeRecipe.swift
//  Harbeth
//
//  Created by Condy on 2026/6/21.
//

import Foundation
import CoreGraphics
import Metal

public enum LayerBlendMode: Int, Sendable, Codable, Equatable, Hashable {
    case normal = 0
    case sourceOver = 1
    case add = 2
    case multiply = 3
    case screen = 4
    case overlay = 5
    case darken = 6
    case lighten = 7
    case difference = 8
    case subtract = 9
    case colorDodge = 10
    case colorBurn = 11
    case softLight = 12
    case hardLight = 13
    case exclusion = 14
    case linearBurn = 15
    case divide = 16
    case vividLight = 17
    case linearLight = 18
    case pinLight = 19
    case hardMix = 20
    case hue = 21
    case saturation = 22
    case color = 23
    case luminosity = 24
}

public enum LayerLayoutUnit: String, Sendable, Codable, Equatable, Hashable {
    case normalized
    case pixel
}

public enum LayerCornerCurve: String, Sendable, Codable, Equatable, Hashable {
    case circular
    case continuous
}

public struct LayerFlipOptions: Sendable, Codable, Equatable, Hashable {
    public var horizontal: Bool
    public var vertical: Bool

    public init(horizontal: Bool = false, vertical: Bool = false) {
        self.horizontal = horizontal
        self.vertical = vertical
    }

    public var fingerprint: String {
        "h=\(horizontal ? 1 : 0)|v=\(vertical ? 1 : 0)"
    }
}

public struct LayerProgrammableBlend: Sendable, Codable, Equatable, Hashable {
    public let functionName: String
    public let intensity: Float
    public let librarySource: KernelLibrarySource
    public let functionConstants: [KernelFunctionConstantDescriptor]

    public init(functionName: String,
                intensity: Float = 1.0,
                librarySource: KernelLibrarySource = .automatic,
                functionConstants: [KernelFunctionConstantDescriptor] = []) {
        self.functionName = functionName
        self.intensity = min(max(intensity, 0), 1)
        self.librarySource = librarySource
        self.functionConstants = functionConstants
    }

    public var fingerprint: String {
        let constantsFingerprint = functionConstants.map(\.fingerprint).joined(separator: "||")
        let identity = KernelFunctionIdentity(
            kind: .compute,
            primaryName: functionName,
            librarySource: librarySource,
            functionConstants: functionConstants
        )
        return [
            "function=\(functionName)",
            "intensity=\(intensity.bitPattern)",
            identity.librarySource.fingerprint,
            "constants=\(constantsFingerprint.isEmpty ? "none" : constantsFingerprint)"
        ].joined(separator: "|")
    }
}

public struct ImageLayer {
    public var content: ImageSource
    public var filters: [C7FilterProtocol]
    public var normalizedFrame: CGRect
    public var contentRegion: CGRect
    public var layoutUnit: LayerLayoutUnit
    public var opacity: Float
    public var blendMode: LayerBlendMode
    public var transform: ImageTransformRecipe
    public var flipOptions: LayerFlipOptions
    public var rotation: Float
    public var tintColor: SIMD4<Float>?
    public var mask: MaskDescriptor?
    public var maskRecipe: MaskCompositeRecipe?
    var maskSource: AnyMaskRecipe?
    public var compositingMask: MaskDescriptor?
    public var compositingMaskRecipe: MaskCompositeRecipe?
    var compositingMaskSource: AnyMaskRecipe?
    public var programmableBlend: LayerProgrammableBlend?
    public var cornerRadius: Float
    public var cornerCurve: LayerCornerCurve
    public var rasterSampleCount: Int

    public init(content: ImageSource,
                filters: [C7FilterProtocol] = [],
                normalizedFrame: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1),
                contentRegion: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1),
                layoutUnit: LayerLayoutUnit = .normalized,
                opacity: Float = 1,
                blendMode: LayerBlendMode = .sourceOver,
                transform: ImageTransformRecipe = ImageTransformRecipe(),
                flipOptions: LayerFlipOptions = LayerFlipOptions(),
                rotation: Float = 0,
                tintColor: SIMD4<Float>? = nil,
                mask: MaskDescriptor? = nil,
                maskRecipe: MaskCompositeRecipe? = nil,
                compositingMask: MaskDescriptor? = nil,
                compositingMaskRecipe: MaskCompositeRecipe? = nil,
                programmableBlend: LayerProgrammableBlend? = nil,
                cornerRadius: Float = 0,
                cornerCurve: LayerCornerCurve = .circular,
                rasterSampleCount: Int = 1) {
        self.init(
            content: content,
            filters: filters,
            normalizedFrame: normalizedFrame,
            contentRegion: contentRegion,
            layoutUnit: layoutUnit,
            opacity: opacity,
            blendMode: blendMode,
            transform: transform,
            flipOptions: flipOptions,
            rotation: rotation,
            tintColor: tintColor,
            mask: mask,
            maskRecipe: maskRecipe,
            maskSource: nil,
            compositingMask: compositingMask,
            compositingMaskRecipe: compositingMaskRecipe,
            compositingMaskSource: nil,
            programmableBlend: programmableBlend,
            cornerRadius: cornerRadius,
            cornerCurve: cornerCurve,
            rasterSampleCount: rasterSampleCount
        )
    }

    init(content: ImageSource,
         filters: [C7FilterProtocol] = [],
         normalizedFrame: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1),
         contentRegion: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1),
         layoutUnit: LayerLayoutUnit = .normalized,
         opacity: Float = 1,
         blendMode: LayerBlendMode = .sourceOver,
         transform: ImageTransformRecipe = ImageTransformRecipe(),
         flipOptions: LayerFlipOptions = LayerFlipOptions(),
         rotation: Float = 0,
         tintColor: SIMD4<Float>? = nil,
         mask: MaskDescriptor? = nil,
         maskRecipe: MaskCompositeRecipe? = nil,
         maskSource: AnyMaskRecipe? = nil,
         compositingMask: MaskDescriptor? = nil,
         compositingMaskRecipe: MaskCompositeRecipe? = nil,
         compositingMaskSource: AnyMaskRecipe? = nil,
         programmableBlend: LayerProgrammableBlend? = nil,
         cornerRadius: Float = 0,
         cornerCurve: LayerCornerCurve = .circular,
         rasterSampleCount: Int = 1) {
        self.content = content
        self.filters = filters
        self.normalizedFrame = ImageLayer.clampedNormalizedFrame(normalizedFrame)
        self.contentRegion = ImageLayer.clampedNormalizedFrame(contentRegion)
        self.layoutUnit = layoutUnit
        self.opacity = min(max(opacity, 0), 1)
        self.blendMode = blendMode
        self.transform = transform
        self.flipOptions = flipOptions
        self.rotation = rotation
        self.tintColor = tintColor
        self.mask = mask
        self.maskRecipe = maskRecipe
        self.maskSource = maskSource ?? maskRecipe.map(AnyMaskRecipe.init)
        self.compositingMask = compositingMask
        self.compositingMaskRecipe = compositingMaskRecipe
        self.compositingMaskSource = compositingMaskSource ?? compositingMaskRecipe.map(AnyMaskRecipe.init)
        self.programmableBlend = programmableBlend
        self.cornerRadius = max(cornerRadius, 0)
        self.cornerCurve = cornerCurve
        self.rasterSampleCount = max(rasterSampleCount, 1)
    }

    public init<R: MaskRecipe>(content: ImageSource,
                               filters: [C7FilterProtocol] = [],
                               normalizedFrame: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1),
                               contentRegion: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1),
                               layoutUnit: LayerLayoutUnit = .normalized,
                               opacity: Float = 1,
                               blendMode: LayerBlendMode = .sourceOver,
                               transform: ImageTransformRecipe = ImageTransformRecipe(),
                               flipOptions: LayerFlipOptions = LayerFlipOptions(),
                               rotation: Float = 0,
                               tintColor: SIMD4<Float>? = nil,
                               mask recipe: R,
                               programmableBlend: LayerProgrammableBlend? = nil,
                               cornerRadius: Float = 0,
                               cornerCurve: LayerCornerCurve = .circular,
                               rasterSampleCount: Int = 1) {
        self.init(
            content: content,
            filters: filters,
            normalizedFrame: normalizedFrame,
            contentRegion: contentRegion,
            layoutUnit: layoutUnit,
            opacity: opacity,
            blendMode: blendMode,
            transform: transform,
            flipOptions: flipOptions,
            rotation: rotation,
            tintColor: tintColor,
            mask: nil,
            maskRecipe: recipe as? MaskCompositeRecipe,
            maskSource: AnyMaskRecipe(recipe),
            compositingMask: nil,
            compositingMaskRecipe: nil,
            compositingMaskSource: nil,
            programmableBlend: programmableBlend,
            cornerRadius: cornerRadius,
            cornerCurve: cornerCurve,
            rasterSampleCount: rasterSampleCount
        )
    }

    public init<R: MaskRecipe, C: MaskRecipe>(content: ImageSource,
                                              filters: [C7FilterProtocol] = [],
                                              normalizedFrame: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1),
                                              contentRegion: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1),
                                              layoutUnit: LayerLayoutUnit = .normalized,
                                              opacity: Float = 1,
                                              blendMode: LayerBlendMode = .sourceOver,
                                              transform: ImageTransformRecipe = ImageTransformRecipe(),
                                              flipOptions: LayerFlipOptions = LayerFlipOptions(),
                                              rotation: Float = 0,
                                              tintColor: SIMD4<Float>? = nil,
                                              mask recipe: R,
                                              compositingMask compositingRecipe: C,
                                              programmableBlend: LayerProgrammableBlend? = nil,
                                              cornerRadius: Float = 0,
                                              cornerCurve: LayerCornerCurve = .circular,
                                              rasterSampleCount: Int = 1) {
        self.init(
            content: content,
            filters: filters,
            normalizedFrame: normalizedFrame,
            contentRegion: contentRegion,
            layoutUnit: layoutUnit,
            opacity: opacity,
            blendMode: blendMode,
            transform: transform,
            flipOptions: flipOptions,
            rotation: rotation,
            tintColor: tintColor,
            mask: nil,
            maskRecipe: recipe as? MaskCompositeRecipe,
            maskSource: AnyMaskRecipe(recipe),
            compositingMask: nil,
            compositingMaskRecipe: compositingRecipe as? MaskCompositeRecipe,
            compositingMaskSource: AnyMaskRecipe(compositingRecipe),
            programmableBlend: programmableBlend,
            cornerRadius: cornerRadius,
            cornerCurve: cornerCurve,
            rasterSampleCount: rasterSampleCount
        )
    }

    public var hasMask: Bool {
        mask != nil
        || maskRecipe != nil
        || maskSource != nil
        || compositingMask != nil
        || compositingMaskRecipe != nil
        || compositingMaskSource != nil
    }

    public var fingerprint: String {
        let frameFingerprint = Self.rectFingerprint(label: "frame", rect: normalizedFrame)
        let contentRegionFingerprint = Self.rectFingerprint(label: "contentRegion", rect: contentRegion)
        let tintFingerprint = tintColor.map { "\($0.x),\($0.y),\($0.z),\($0.w)" } ?? "none"
        let filterFingerprint = filters.isEmpty ? "none" : filters.chainRecipe.fingerprint
        let maskFingerprint: String
        if let maskSource {
            maskFingerprint = MaskSource.recipe(maskSource).fingerprintLabel
        } else if let mask {
            maskFingerprint = mask.graphDescriptor.fingerprint
        } else {
            maskFingerprint = "none"
        }

        let compositingMaskFingerprint: String
        if let compositingMaskSource {
            compositingMaskFingerprint = MaskSource.recipe(compositingMaskSource).fingerprintLabel
        } else if let compositingMask {
            compositingMaskFingerprint = compositingMask.graphDescriptor.fingerprint
        } else {
            compositingMaskFingerprint = "none"
        }

        return [
            frameFingerprint,
            contentRegionFingerprint,
            "layout=\(layoutUnit.rawValue)",
            "opacity=\(opacity.bitPattern)",
            "blend=\(blendMode.rawValue)",
            "transform=\(transform.fingerprint)",
            "flip=\(flipOptions.fingerprint)",
            "rotation=\(String(format: "%.4f", locale: Locale(identifier: "en_US_POSIX"), rotation))#\(rotation.bitPattern)",
            "tint=\(tintFingerprint)",
            "filters=\(filterFingerprint)",
            "mask=\(maskFingerprint)",
            "compositingMask=\(compositingMaskFingerprint)",
            "programmableBlend=\(programmableBlend?.fingerprint ?? "none")",
            "corner=\(cornerRadius.bitPattern)",
            "cornerCurve=\(cornerCurve.rawValue)",
            "samples=\(rasterSampleCount)"
        ].joined(separator: "|")
    }

    private static func rectFingerprint(label: String, rect: CGRect) -> String {
        [
            "\(label)=\(stableFloatDescription(Double(rect.origin.x))),\(stableFloatDescription(Double(rect.origin.y))),\(stableFloatDescription(Double(rect.width))),\(stableFloatDescription(Double(rect.height)))"
        ].joined(separator: "|")
    }

    private static func stableFloatDescription(_ value: Double) -> String {
        "f64:\(value.bitPattern)"
    }

    func preparationFilters(inputSize: C7Size) -> [C7FilterProtocol] {
        var value = transform
        if rotation.truncatingRemainder(dividingBy: 360) != 0 { value.rotationDegrees += rotation }
        if flipOptions.horizontal { value.mirrorsHorizontally.toggle() }
        if flipOptions.vertical { value.flipsVertically.toggle() }
        return value.makeFilters(inputSize: inputSize) + filters
    }

    func resolvedMaskDescriptor() throws -> MaskDescriptor? {
        if let maskRecipe {
            return try maskRecipe.makeMaskDescriptor()
        }
        if let maskSource {
            return try maskSource.makeMaskDescriptor(
                component: .red,
                blendMode: .mix,
                invert: false,
                featherPolicy: .none,
                opacity: 1.0
            )
        }
        return mask
    }

    func resolvedCompositingMaskDescriptor() throws -> MaskDescriptor? {
        if let compositingMaskRecipe {
            return try compositingMaskRecipe.makeMaskDescriptor()
        }
        if let compositingMaskSource {
            return try compositingMaskSource.makeMaskDescriptor(
                component: .red,
                blendMode: .mix,
                invert: false,
                featherPolicy: .none,
                opacity: 1.0
            )
        }
        return compositingMask
    }

    var maskGraphDescriptor: MaskGraphDescriptor? {
        maskSource?.graphDescriptor ?? maskRecipe?.graphDescriptor ?? mask?.graphDescriptor
    }

    var compositingMaskGraphDescriptor: MaskGraphDescriptor? {
        compositingMaskSource?.graphDescriptor ?? compositingMaskRecipe?.graphDescriptor ?? compositingMask?.graphDescriptor
    }

    private static func clampedNormalizedFrame(_ rect: CGRect) -> CGRect {
        let standardized = rect.standardized
        let x = min(max(standardized.origin.x, 0), 1)
        let y = min(max(standardized.origin.y, 0), 1)
        let width = min(max(standardized.width, 0), 1 - x)
        let height = min(max(standardized.height, 0), 1 - y)
        return CGRect(x: x, y: y, width: width, height: height)
    }
}

public struct LayerCompositeRecipe {
    public var background: ImageSource
    public var layers: [ImageLayer]
    public var profile: RenderProfile
    public var derivative: ImageDerivativeSpec
    public var outputContract: RenderOutputContract

    public init(background: ImageSource,
                layers: [ImageLayer],
                profile: RenderProfile = .stablePreview,
                derivative: ImageDerivativeSpec? = nil,
                outputContract: RenderOutputContract = .preserveInput) {
        self.background = background
        self.layers = layers
        self.profile = profile
        self.derivative = derivative ?? profile.defaultDerivativeSpec
        self.outputContract = outputContract
    }

    public var layerCount: Int {
        layers.count
    }

    public var fingerprint: String {
        [
            "layers=\(layers.map(\.fingerprint).joined(separator: "||"))",
            "profile=\(profile)",
            "derivative=\(derivative.fingerprint)",
            outputContract.fingerprint
        ].joined(separator: "|")
    }

    public func makeNode() -> ImageNode {
        .layerComposite(self)
    }

    func makeRenderRecipe(profile: RenderProfile? = nil,
                          derivative: ImageDerivativeSpec? = nil,
                          samplerDescriptor: ImageSamplerDescriptor = .default,
                          preparedPlan: RenderPlan? = nil) throws -> RenderRecipe {
        let plan = try preparedPlan ?? makeRenderPlan(
            profile: profile,
            derivative: derivative,
            samplerDescriptor: samplerDescriptor
        )
        let filters = plan.diagnostics.nodes
            .filter { $0.name != "DerivativeResize" }
            .map { diagnostic in
                FilterRecipeDescriptor(
                    stableTypeID: diagnostic.name,
                    modifier: diagnostic.kind.rawValue,
                    parameterValues: diagnostic.parameterSummary
                        .sorted { $0.key < $1.key }
                        .map { "\($0.key)=\($0.value)" },
                    resourceIdentity: nil,
                    otherInputTextureCount: 0,
                    pipelineFilterFingerprints: [],
                    finalFilterFingerprint: nil
                ).withSamplerContract(plan.diagnostics.samplerDescriptor)
            }
        return RenderRecipe(
            renderProfile: String(describing: plan.profile),
            renderIntent: plan.diagnostics.derivative.renderIntent,
            source: background.descriptor,
            outputDerivative: plan.diagnostics.derivative,
            outputCachePolicy: .transient,
            outputSemantic: plan.diagnostics.derivative.semantic,
            alphaType: background.alphaType,
            orientation: background.orientation,
            filters: filters,
            localEffects: nil,
            layerMasks: layerMaskDescriptors
        )
    }

    func makeRenderRequest(profile: RenderProfile? = nil,
                           derivative: ImageDerivativeSpec? = nil,
                           samplerDescriptor: ImageSamplerDescriptor = .default) throws -> RenderRequest {
        let effectiveProfile = profile ?? self.profile
        let effectiveDerivative = derivative ?? self.derivative
        return try makeNode()
            .withSamplerDescriptor(samplerDescriptor)
            .makeRenderRequest(profile: effectiveProfile, derivative: effectiveDerivative)
    }

    var layerMaskDescriptors: [LayerMaskRecipeDescriptor]? {
        let descriptors = layers.enumerated().compactMap { index, layer -> LayerMaskRecipeDescriptor? in
            let mask = layer.maskGraphDescriptor
            let compositingMask = layer.compositingMaskGraphDescriptor
            guard mask != nil || compositingMask != nil else {
                return nil
            }
            return LayerMaskRecipeDescriptor(
                layerIndex: index,
                mask: mask,
                compositingMask: compositingMask
            )
        }
        return descriptors.isEmpty ? nil : descriptors
    }
}

extension LayerCompositeRecipe {
    func makeRenderPlan(profile: RenderProfile? = nil,
                        derivative: ImageDerivativeSpec? = nil,
                        samplerDescriptor: ImageSamplerDescriptor = .default,
                        sources: ImageNodeSourcePreparation = ImageNodeSourcePreparation()) throws -> RenderPlan {
        let effectiveProfile = profile ?? self.profile
        let placeholderTexture = try sources.texture(for: background)
        let backgroundSize = background.resolvedSizeHint ?? C7Size(texture: placeholderTexture)
        var layerPreparationFilters: [C7FilterProtocol] = []
        var preparationBytes = 0
        var preparationCount = 0
        for layer in layers {
            let needsPreparation = !layer.transform.isIdentity || !layer.filters.isEmpty
                || layer.rotation != 0 || layer.flipOptions.horizontal || layer.flipOptions.vertical
            guard needsPreparation || layer.programmableBlend != nil else { continue }
            let size = try layer.content.resolvedSizeHint ?? C7Size(texture: sources.texture(for: layer.content))
            let preparation = layer.preparationFilters(inputSize: size)
            if !preparation.isEmpty {
                layerPreparationFilters += preparation
                let program = RenderExecutionCompiler.compile(
                    filters: preparation, inputSize: size, profile: effectiveProfile,
                    samplerDescriptor: samplerDescriptor, sourceDescriptor: layer.content.descriptor
                )
                let cost = program.diagnostics.optimizationPlan
                preparationBytes += cost.estimatedTransientByteCount + cost.estimatedPersistentByteCount
                preparationCount += program.diagnostics.physicalTextureCount
            }
            if layer.programmableBlend != nil {
                preparationBytes += backgroundSize.width * backgroundSize.height * placeholderTexture.pixelFormat.renderBytesPerPixel
                preparationCount += 1
            }
        }
        let filters = try layers.flatMap { layer -> [C7FilterProtocol] in
            let resolvedMask = try layer.resolvedMaskDescriptor()
            let resolvedCompositingMask = try layer.resolvedCompositingMaskDescriptor()
            let composite = LayerComposite(
                layerTexture: placeholderTexture,
                mask: resolvedMask,
                compositingMask: resolvedCompositingMask,
                normalizedFrame: layer.normalizedFrame,
                contentRegion: layer.contentRegion,
                opacity: layer.opacity,
                blendMode: layer.programmableBlend == nil ? layer.blendMode : .sourceOver,
                cornerRadius: layer.cornerRadius,
                cornerCurve: layer.cornerCurve,
                tintColor: layer.tintColor
            )
            guard let programmableBlend = layer.programmableBlend else {
                return [composite]
            }
            return [
                composite,
                C7ProgrammableBlend(
                    functionName: programmableBlend.functionName,
                    blendTexture: placeholderTexture,
                    intensity: programmableBlend.intensity,
                    librarySource: programmableBlend.librarySource,
                    functionConstants: programmableBlend.functionConstants
                )
            ]
        }
        let plan = RenderExecutionCompiler.compile(
            filters: filters,
            inputSize: backgroundSize,
            profile: effectiveProfile,
            derivative: derivative ?? self.derivative,
            compilationSource: .layerComposite,
            outputContract: outputContract,
            samplerDescriptor: samplerDescriptor,
            sourceDescriptor: background.descriptor,
            preparationCost: (preparationBytes, preparationCount)
        ).plan
        let preparationCoverage = SamplerExecutionAdapter.coverage(
            for: layerPreparationFilters,
            samplerDescriptor: samplerDescriptor
        )
        return plan.withSamplerExecutionCoverage(
            SamplerExecutionAdapter.merge(plan.diagnostics.samplerExecutionCoverage, preparationCoverage)
        )
    }

    func makeTexture(profile: RenderProfile? = nil,
                     derivative: ImageDerivativeSpec? = nil,
                     samplerDescriptor: ImageSamplerDescriptor = .default,
                     executionIdentifier: String? = nil,
                     sources: ImageNodeSourcePreparation = ImageNodeSourcePreparation()) throws -> MTLTexture {
        let effectiveProfile = profile ?? self.profile
        var current = try sources.texture(for: background)
        guard layers.isEmpty == false else {
            return try resizeTextureIfNeeded(
                current,
                derivative: derivative ?? self.derivative,
                profile: effectiveProfile,
                executionIdentifier: executionIdentifier
            )
        }

        guard let commandBuffer = HarbethContext.shared.makeCommandBuffer() else {
            throw HarbethError.commandBuffer
        }
        let identifier = executionIdentifier ?? "ImageNode.LayerComposite"
        var allocatedTextures: [MTLTexture] = []

        func encode(_ input: MTLTexture, filters: [C7FilterProtocol]) throws -> MTLTexture {
            guard filters.isEmpty == false else { return input }
            let io = HarbethIO(element: input, filters: filters, identifier: identifier)
                .configured(for: effectiveProfile)
            let program = io.makeRenderProgram(input: input)
            let encoded = try io.encodeRenderProgram(program, commandBuffer: commandBuffer)
            allocatedTextures.append(contentsOf: encoded.allocatedTextures)
            return encoded.output
        }

        do {
            // 连续普通图层使用同一线性程序，按实际相邻读写交替使用两张目标纹理。
            var pending: [C7FilterProtocol] = []
            func flushLayers() throws {
                guard !pending.isEmpty else { return }
                current = try encode(current, filters: pending)
                pending.removeAll(keepingCapacity: true)
            }
            for layer in layers {
                var layerTexture = try sources.texture(for: layer.content)
                let resolvedMask = try layer.resolvedMaskDescriptor()
                let resolvedCompositingMask = try layer.resolvedCompositingMaskDescriptor()
                let layerFilters = layer.preparationFilters(inputSize: C7Size(texture: layerTexture))
                if !layerFilters.isEmpty || layer.programmableBlend != nil { try flushLayers() }
                let adaptedLayerFilters = SamplerExecutionAdapter.adapt(filters: layerFilters, samplerDescriptor: samplerDescriptor)
                layerTexture = try encode(layerTexture, filters: adaptedLayerFilters)
                if let programmableBlend = layer.programmableBlend {
                    let preparedLayer = try makeTransparentCanvas(matching: current)
                    allocatedTextures.append(preparedLayer)
                    let canvasComposite = LayerComposite(
                        layerTexture: layerTexture,
                        mask: resolvedMask,
                        compositingMask: resolvedCompositingMask,
                        normalizedFrame: layer.normalizedFrame,
                        contentRegion: layer.contentRegion,
                        opacity: layer.opacity,
                        blendMode: .sourceOver,
                        cornerRadius: layer.cornerRadius,
                        cornerCurve: layer.cornerCurve,
                        tintColor: layer.tintColor
                    )
                    let layerCanvas = try encode(preparedLayer, filters: [canvasComposite])
                    let blend = C7ProgrammableBlend(
                        functionName: programmableBlend.functionName,
                        blendTexture: layerCanvas,
                        intensity: programmableBlend.intensity,
                        librarySource: programmableBlend.librarySource,
                        functionConstants: programmableBlend.functionConstants
                    )
                    current = try encode(current, filters: [blend])
                    continue
                }
                let composite = LayerComposite(
                    layerTexture: layerTexture,
                    mask: resolvedMask,
                    compositingMask: resolvedCompositingMask,
                    normalizedFrame: layer.normalizedFrame,
                    contentRegion: layer.contentRegion,
                    opacity: layer.opacity,
                    blendMode: layer.blendMode,
                    cornerRadius: layer.cornerRadius,
                    cornerCurve: layer.cornerCurve,
                    tintColor: layer.tintColor
                )
                pending.append(composite)
            }
            try flushLayers()
            // 输出合同无需另做转换时，末步缩放可与图层共用提交，保持原来的先合成后缩放顺序。
            if outputContract == .preserveInput {
                let size = C7Size(texture: current)
                let target = (derivative ?? self.derivative).resolvedOutputSize(for: size)
                if target != size {
                    current = try encode(current, filters: [C7Resize(width: Float(target.width), height: Float(target.height))])
                }
            }
            try commandBuffer.commitAndWaitUntilCompleted(identifier: identifier)
        } catch {
            recycleEncodedTextures(allocatedTextures)
            HarbethContext.shared.recycleCommandBuffer(commandBuffer)
            throw error
        }
        recycleEncodedTextures(allocatedTextures.filter { $0 !== current })
        HarbethContext.shared.recycleCommandBuffer(commandBuffer)
        if outputContract == .preserveInput { return current }
        var postProcessingTextures = [current]
        do {
            let contracted = try ImageNode.applyOutputContractIfNeeded(
                outputContract,
                to: current,
                sourceAlphaType: outputContract.inputAlphaExpectation.expectedAlphaType,
                profile: effectiveProfile,
                identifier: executionIdentifier ?? "ImageNode.LayerComposite"
            )
            if contracted !== current { postProcessingTextures.append(contracted) }
            let resized = try resizeTextureIfNeeded(
                contracted,
                derivative: derivative ?? self.derivative,
                profile: effectiveProfile,
                executionIdentifier: executionIdentifier
            )
            if resized !== contracted { postProcessingTextures.append(resized) }
            recycleEncodedTextures(postProcessingTextures.filter { $0 !== resized })
            return resized
        } catch {
            recycleEncodedTextures(postProcessingTextures)
            throw error
        }
    }

    private func recycleEncodedTextures(_ textures: [MTLTexture]) {
        var seen = Set<ObjectIdentifier>()
        let unique = textures.filter { seen.insert(ObjectIdentifier($0)).inserted }
        HarbethContext.shared.texturePool.enqueueTexturesSync(unique)
    }

    func makeDiagnostics(profile: RenderProfile? = nil, derivative: ImageDerivativeSpec? = nil) throws -> RenderPlanDiagnostics {
        try makeRenderPlan(profile: profile, derivative: derivative).diagnostics
    }

    private func resizeTextureIfNeeded(_ texture: MTLTexture,
                                       derivative: ImageDerivativeSpec,
                                       profile: RenderProfile,
                                       executionIdentifier: String? = nil) throws -> MTLTexture {
        try ImageNode.applyDerivativeResize(
            texture,
            derivative: derivative,
            profile: profile,
            identifier: executionIdentifier ?? "ImageNode.LayerComposite"
        )
    }

    private func makeTransparentCanvas(matching texture: MTLTexture) throws -> MTLTexture {
        let canvas = try TextureLoader.makeTexture(width: texture.width, height: texture.height, options: [
            .texturePixelFormat: texture.pixelFormat,
            .textureUsage: texture.usage,
            .textureSampleCount: texture.sampleCount
        ], identifier: "LayerCompositeRecipe.TransparentCanvas")

        let bytesPerPixel: Int
        switch texture.pixelFormat {
        case .rgba8Unorm, .bgra8Unorm, .rgba8Snorm, .rgba8Unorm_srgb, .bgra8Unorm_srgb:
            bytesPerPixel = 4
        case .rgba16Float:
            bytesPerPixel = 8
        default:
            throw HarbethError.filterParameterInvalid("Unsupported programmable layer canvas pixel format: \(texture.pixelFormat)")
        }
        let bytesPerRow = texture.width * bytesPerPixel
        let zeroBytes = [UInt8](repeating: 0, count: texture.height * bytesPerRow)
        canvas.replace(
            region: MTLRegionMake2D(0, 0, texture.width, texture.height),
            mipmapLevel: 0,
            withBytes: zeroBytes,
            bytesPerRow: bytesPerRow
        )
        return canvas
    }
}
