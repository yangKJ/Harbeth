//
//  RenderGraph.swift
//  Harbeth
//
//  Created by Condy on 2026/6/20.
//

import Foundation
import Metal

enum RenderNodeKind: String, Sendable, Codable, Equatable, Hashable {
    case compute
    case render
    case blit
    case mps
    case metalCommand
    case combination
    case boundary
}

struct RenderNode {
    let kind: RenderNodeKind
    let filter: C7FilterProtocol?
    let boundary: PluginBoundaryAdapter?
    let outputSize: C7Size?
    let breaksFusion: Bool
}

struct RenderGraph {
    let nodes: [RenderNode]

    init(nodes: [RenderNode]) {
        self.nodes = nodes
    }
}

/// 编译后的节点只保留规划所需数据。滤镜和插件由当前请求持有。
struct RenderPlanGraph: Sendable {
    struct Node: Sendable {
        let kind: RenderNodeKind
        let outputSize: C7Size?
        let breaksFusion: Bool
        let hasFilter: Bool
        let isResizeFilter: Bool
    }

    let nodes: [Node]
    let stages: [RenderStage]
    fileprivate(set) var filterFingerprint: String
    let modifiesAlpha: Bool

    init(graph: RenderGraph, nodeDiagnostics: [RenderNodeDiagnostic], profile: RenderProfile,
         preparationCost: (bytes: Int, count: Int) = (0, 0)) {
        nodes = graph.nodes.map {
            Node(
                kind: $0.kind,
                outputSize: $0.outputSize,
                breaksFusion: $0.breaksFusion,
                hasFilter: $0.filter != nil,
                isResizeFilter: $0.filter is C7Resize
            )
        }
        var compiled = GraphOptimizer.optimize(graph: graph, nodeDiagnostics: nodeDiagnostics, profile: profile)
        if !compiled.isEmpty, preparationCost.count > 0 {
            compiled[0].temporaryTextureBytes += preparationCost.bytes
            compiled[0].temporaryTextureCount += preparationCost.count
        }
        stages = compiled
        filterFingerprint = graph.nodes.compactMap(\.filter).planningFingerprint
        modifiesAlpha = graph.nodes.contains { $0.filter?.defaultAlphaBehavior == .modifiesAlpha }
    }
}

enum RenderStageKind: String, Sendable, Codable, Equatable, Hashable {
    case compute
    case render
    case blit
    case boundary
}

enum RenderStageBoundaryReason: String, Sendable, Codable, Equatable, Hashable {
    case externalBoundary
    case fusionBoundary
    case readbackReady
}

public enum RenderCompilationSource: String, Sendable, Codable, Equatable, Hashable {
    case filtersPrimitive
    case editRecipe
    case transition
    case nodeGraph
    case layerComposite
}

public enum RenderTextureLifecycleAction: String, Sendable, Codable, Equatable, Hashable {
    case allocatePersistentOutput
    case allocateTransient
    case reuseTransient
    case preserveForReadback
}

public enum RenderTextureReservationReason: String, Sendable, Codable, Equatable, Hashable {
    case transientReuse
    case persistentOutput
    case readbackOutput
}

public struct RenderTextureReservation: Sendable, Codable, Equatable, Hashable {
    public let stageIndices: [Int]
    public let size: C7Size
    public let pixelFormat: PixelFormatContract
    public let reason: RenderTextureReservationReason
    public let count: Int

    public init(stageIndices: [Int], size: C7Size, pixelFormat: PixelFormatContract, reason: RenderTextureReservationReason, count: Int = 1) {
        self.stageIndices = stageIndices
        self.size = size
        self.pixelFormat = pixelFormat
        self.reason = reason
        self.count = count
    }
}

public struct RenderTextureLifecycleDecision: Sendable, Codable, Equatable, Hashable {
    public let stageIndex: Int
    public let action: RenderTextureLifecycleAction
    public let size: C7Size
    public let reason: String

    public init(stageIndex: Int, action: RenderTextureLifecycleAction, size: C7Size, reason: String) {
        self.stageIndex = stageIndex
        self.action = action
        self.size = size
        self.reason = reason
    }
}

public struct RenderOptimizationPlan: Sendable, Codable, Equatable, Hashable {
    public let intermediateTextureCount: Int
    public let reusableTextureCount: Int
    public let persistentOutputCount: Int
    public let mergedStageCount: Int
    public let fusionEligibleNodeCount: Int
    public let transientStageCount: Int
    public let renderStageCount: Int
    public let estimatedTransientByteCount: Int
    public let estimatedPersistentByteCount: Int
    public let readbackBoundaryCount: Int
    public let formatConversionCount: Int
    public let destinationTextureCreationCount: Int
    public let allocationStrategy: TextureAllocationStrategy
    public let requestedAllocationStrategy: TextureAllocationStrategy?
    public let allocationFallbackReason: String?
    public let textureRequestCount: Int
    public let textureReuseHitCount: Int
    public let heapBackedAllocationCount: Int
    public let heapCount: Int
    public let heapReservedMemory: Int
    public let heapUsedMemory: Int
    public let heapAllocationFallbackCount: Int
    public let prewarmReservations: [RenderTextureReservation]
    public let lifecycleDecisions: [RenderTextureLifecycleDecision]
    public let decisions: [String]
    public let allocatorDecisions: [String]

    public init(intermediateTextureCount: Int,
                reusableTextureCount: Int,
                persistentOutputCount: Int,
                mergedStageCount: Int,
                fusionEligibleNodeCount: Int,
                transientStageCount: Int,
                renderStageCount: Int,
                estimatedTransientByteCount: Int,
                estimatedPersistentByteCount: Int,
                readbackBoundaryCount: Int,
                formatConversionCount: Int,
                destinationTextureCreationCount: Int,
                allocationStrategy: TextureAllocationStrategy,
                requestedAllocationStrategy: TextureAllocationStrategy? = nil,
                allocationFallbackReason: String? = nil,
                textureRequestCount: Int,
                textureReuseHitCount: Int,
                heapBackedAllocationCount: Int,
                heapCount: Int = 0,
                heapReservedMemory: Int = 0,
                heapUsedMemory: Int = 0,
                heapAllocationFallbackCount: Int = 0,
                prewarmReservations: [RenderTextureReservation],
                lifecycleDecisions: [RenderTextureLifecycleDecision],
                decisions: [String],
                allocatorDecisions: [String]) {
        self.intermediateTextureCount = intermediateTextureCount
        self.reusableTextureCount = reusableTextureCount
        self.persistentOutputCount = persistentOutputCount
        self.mergedStageCount = mergedStageCount
        self.fusionEligibleNodeCount = fusionEligibleNodeCount
        self.transientStageCount = transientStageCount
        self.renderStageCount = renderStageCount
        self.estimatedTransientByteCount = estimatedTransientByteCount
        self.estimatedPersistentByteCount = estimatedPersistentByteCount
        self.readbackBoundaryCount = readbackBoundaryCount
        self.formatConversionCount = formatConversionCount
        self.destinationTextureCreationCount = destinationTextureCreationCount
        self.allocationStrategy = allocationStrategy
        self.requestedAllocationStrategy = requestedAllocationStrategy
        self.allocationFallbackReason = allocationFallbackReason
        self.textureRequestCount = textureRequestCount
        self.textureReuseHitCount = textureReuseHitCount
        self.heapBackedAllocationCount = heapBackedAllocationCount
        self.heapCount = heapCount
        self.heapReservedMemory = heapReservedMemory
        self.heapUsedMemory = heapUsedMemory
        self.heapAllocationFallbackCount = heapAllocationFallbackCount
        self.prewarmReservations = prewarmReservations
        self.lifecycleDecisions = lifecycleDecisions
        self.decisions = decisions
        self.allocatorDecisions = allocatorDecisions
    }

    public var textureReuseHitRatio: Double {
        TextureAllocatorSnapshot(
            allocationStrategy: allocationStrategy,
            requestedAllocationStrategy: requestedAllocationStrategy,
            allocationFallbackReason: allocationFallbackReason,
            textureRequestCount: textureRequestCount,
            textureReuseHitCount: textureReuseHitCount,
            heapBackedAllocationCount: heapBackedAllocationCount,
            heapCount: heapCount,
            heapReservedMemory: heapReservedMemory,
            heapUsedMemory: heapUsedMemory,
            heapAllocationFallbackCount: heapAllocationFallbackCount,
            allocatorDecisions: allocatorDecisions
        ).textureReuseHitRatio
    }

    public var allocationResolution: TextureAllocationResolution {
        TextureAllocationResolution(
            requested: requestedAllocationStrategy ?? allocationStrategy,
            resolved: allocationStrategy,
            fallbackReason: allocationFallbackReason
        )
    }
}

enum RenderStageMergeClass: String, Sendable, Codable, Equatable, Hashable {
    case pointCompute
    case renderPipeline
    case blitPass
}

struct RenderStage: Sendable, Codable, Equatable, Hashable {
    let index: Int
    let stageKind: RenderStageKind
    let mergeClass: RenderStageMergeClass?
    let nodeIndices: [Int]
    let kinds: [RenderNodeKind]
    let filterCount: Int
    let pixelContracts: [KernelPixelContract]
    let breaksFusion: Bool
    let inputSize: C7Size
    let outputSize: C7Size
    let boundaryReason: RenderStageBoundaryReason?
    let containsReadbackBoundary: Bool
    let createsDestinationTexture: Bool
    let containsLocalEffectComposite: Bool
    let containsTransitionKernel: Bool
    let containsDerivativeResize: Bool
    var temporaryTextureBytes: Int = 0
    var temporaryTextureCount: Int = 0
}

struct RenderNodeDiagnostic: Sendable, Codable, Equatable, Hashable {
    let index: Int
    let name: String
    let kind: RenderNodeKind
    let inputSize: C7Size
    let outputSize: C7Size
    let breaksFusion: Bool
    fileprivate(set) var parameterSummary: [String: String]
    // 旧快照没有逐步目标信息，缺省时沿用阶段估算。
    var writtenPixelFormat: PixelFormatContract?
    var sharesLaterTarget: Bool?
}

public struct RenderPlanDiagnostics: Sendable, Codable, Equatable, Hashable {
    public let profile: RenderProfile
    public let derivative: ImageDerivativeSpec
    public let graphFingerprint: String
    public let sourceKind: String?
    public let graphNodeCount: Int
    public let graphEdgeCount: Int
    public let optimizedGraphNodeCount: Int
    public let graphOptimizationDecisions: [String]
    public let persistentBoundaryCount: Int
    public let transientReuseCandidateCount: Int
    public let sharedDependencyNodeCount: Int
    public let inputSize: C7Size
    public let outputSize: C7Size
    public let containsBoundary: Bool
    public let requiresCompletedGPUWork: Bool
    public let stageCount: Int
    public let compilationSource: RenderCompilationSource
    public let imageCachePolicy: ImageCachePolicy
    public let samplerDescriptor: ImageSamplerDescriptor
    public let samplerExecutionCoverage: SamplerExecutionCoverage
    public let containsLocalEffectComposite: Bool
    public let containsTransitionKernel: Bool
    public let containsDerivativeResize: Bool
    public let optimizationPlan: RenderOptimizationPlan
    public let outputContract: RenderOutputContract
    public let inputColorSpace: ImageColorSpaceContract
    public let outputColorSpace: ImageColorSpaceContract
    public let inputAlphaType: AlphaType?
    public let outputAlphaType: AlphaType?
    public let inputPixelFormat: PixelFormatContract
    public let inputBridgePolicy: PixelBufferBridgePolicy?
    public let inputYCbCrDecodeContract: YCbCrDecodeContract?
    public let outputPixelFormat: PixelFormatContract
    public let inputColorConversionCount: Int
    public let inputPixelFormatConversionCount: Int
    public let inputAlphaConversionCount: Int
    public let inputDirectPlaneBridgeCount: Int
    public let inputFrameHostDescriptor: FrameHostSourceDescriptor?
    public let alphaConversionCount: Int
    public let colorConversionCount: Int
    public let pixelFormatConversionCount: Int
    public let lossyConversionCount: Int
    fileprivate(set) var nodes: [RenderNodeDiagnostic]
    let stages: [RenderStage]

    init(profile: RenderProfile,
         derivative: ImageDerivativeSpec,
         graphFingerprint: String,
         sourceKind: String?,
         graphNodeCount: Int,
         graphEdgeCount: Int,
         optimizedGraphNodeCount: Int,
         graphOptimizationDecisions: [String],
         persistentBoundaryCount: Int,
         transientReuseCandidateCount: Int,
         sharedDependencyNodeCount: Int,
         inputSize: C7Size,
         outputSize: C7Size,
         containsBoundary: Bool,
         requiresCompletedGPUWork: Bool,
         stageCount: Int,
         compilationSource: RenderCompilationSource,
         imageCachePolicy: ImageCachePolicy,
         samplerDescriptor: ImageSamplerDescriptor,
         samplerExecutionCoverage: SamplerExecutionCoverage,
         containsLocalEffectComposite: Bool,
         containsTransitionKernel: Bool,
         containsDerivativeResize: Bool,
         optimizationPlan: RenderOptimizationPlan,
         outputContract: RenderOutputContract,
         inputColorSpace: ImageColorSpaceContract,
         outputColorSpace: ImageColorSpaceContract,
         inputAlphaType: AlphaType?,
         outputAlphaType: AlphaType?,
         inputPixelFormat: PixelFormatContract,
         inputBridgePolicy: PixelBufferBridgePolicy? = nil,
         inputYCbCrDecodeContract: YCbCrDecodeContract? = nil,
         outputPixelFormat: PixelFormatContract,
         inputColorConversionCount: Int,
         inputPixelFormatConversionCount: Int,
         inputAlphaConversionCount: Int,
         inputDirectPlaneBridgeCount: Int = 0,
         inputFrameHostDescriptor: FrameHostSourceDescriptor? = nil,
         alphaConversionCount: Int,
         colorConversionCount: Int,
         pixelFormatConversionCount: Int,
         lossyConversionCount: Int,
         nodes: [RenderNodeDiagnostic],
         stages: [RenderStage]) {
        self.profile = profile
        self.derivative = derivative
        self.graphFingerprint = graphFingerprint
        self.sourceKind = sourceKind
        self.graphNodeCount = graphNodeCount
        self.graphEdgeCount = graphEdgeCount
        self.optimizedGraphNodeCount = optimizedGraphNodeCount
        self.graphOptimizationDecisions = graphOptimizationDecisions
        self.persistentBoundaryCount = persistentBoundaryCount
        self.transientReuseCandidateCount = transientReuseCandidateCount
        self.sharedDependencyNodeCount = sharedDependencyNodeCount
        self.inputSize = inputSize
        self.outputSize = outputSize
        self.containsBoundary = containsBoundary
        self.requiresCompletedGPUWork = requiresCompletedGPUWork
        self.stageCount = stageCount
        self.compilationSource = compilationSource
        self.imageCachePolicy = imageCachePolicy
        self.samplerDescriptor = samplerDescriptor
        self.samplerExecutionCoverage = samplerExecutionCoverage
        self.containsLocalEffectComposite = containsLocalEffectComposite
        self.containsTransitionKernel = containsTransitionKernel
        self.containsDerivativeResize = containsDerivativeResize
        self.optimizationPlan = optimizationPlan
        self.outputContract = outputContract
        self.inputColorSpace = inputColorSpace
        self.outputColorSpace = outputColorSpace
        self.inputAlphaType = inputAlphaType
        self.outputAlphaType = outputAlphaType
        self.inputPixelFormat = inputPixelFormat
        self.inputBridgePolicy = inputBridgePolicy
        self.inputYCbCrDecodeContract = inputYCbCrDecodeContract
        self.outputPixelFormat = outputPixelFormat
        self.inputColorConversionCount = inputColorConversionCount
        self.inputPixelFormatConversionCount = inputPixelFormatConversionCount
        self.inputAlphaConversionCount = inputAlphaConversionCount
        self.inputDirectPlaneBridgeCount = inputDirectPlaneBridgeCount
        self.inputFrameHostDescriptor = inputFrameHostDescriptor
        self.alphaConversionCount = alphaConversionCount
        self.colorConversionCount = colorConversionCount
        self.pixelFormatConversionCount = pixelFormatConversionCount
        self.lossyConversionCount = lossyConversionCount
        self.nodes = nodes
        self.stages = stages
    }

    public var summary: String {
        let stageSummary = stages.map { stage in
            let kinds = stage.kinds.map(\.rawValue).joined(separator: ",")
            return "s\(stage.index)[\(kinds)]x\(stage.filterCount)\(stage.breaksFusion ? "*" : "")"
        }.joined(separator: " -> ")
        return [
            "profile=\(String(describing: profile))", "derivative=\(derivative.name)",
            "input=\(inputSize.width)x\(inputSize.height)", "output=\(outputSize.width)x\(outputSize.height)",
            "graph=\(graphFingerprint)", "graphNodes=\(graphNodeCount)", "graphEdges=\(graphEdgeCount)",
            "optimizedGraphNodes=\(optimizedGraphNodeCount)", "persistentBoundaries=\(persistentBoundaryCount)",
            "reuseCandidates=\(transientReuseCandidateCount)", "sharedDependencies=\(sharedDependencyNodeCount)",
            "nodes=\(nodes.count)", "stages=\(stageCount)", "boundary=\(containsBoundary ? 1 : 0)",
            "readback=\(requiresCompletedGPUWork ? 1 : 0)", "source=\(compilationSource.rawValue)",
            "origin=\(sourceKind ?? "unknown")", "cachePolicy=\(imageCachePolicy.rawValue)",
            "sampler=\(samplerDescriptor.fingerprint)", "samplerCoverage=\(samplerExecutionCoverage.mode.rawValue)",
            "samplerCoveredFilters=\(samplerExecutionCoverage.coveredFilterTypes.joined(separator: ","))",
            "samplerMetadataOnlyFilters=\(samplerExecutionCoverage.metadataOnlyFilterTypes.joined(separator: ","))",
            "kernelPixelContracts=\(kernelPixelContractCount)",
            "kernelDynamicRangeUnknown=\(unknownDynamicRangeKernelCount)",
            "kernelExtendedRangeSafe=\(extendedRangeSafeKernelCount)",
            "kernelAutoTileEligible=\(autoTileEligibleKernelCount)",
            "kernelCPUReadback=\(cpuReadbackKernelCount)",
            "kernelGlobalDependency=\(globalDependencyKernelCount)",
            "kernelNonDeterministic=\(nonDeterministicKernelCount)",
            "kernelFallbackContracts=\(fallbackKernelPixelContractCount)",
            "externalBoundaries=\(externalBoundaryCount)",
            "intermediateTextures=\(optimizationPlan.intermediateTextureCount)",
            "reusableTextures=\(optimizationPlan.reusableTextureCount)",
            "mergedStages=\(optimizationPlan.mergedStageCount)",
            "fusionEligibleNodes=\(optimizationPlan.fusionEligibleNodeCount)",
            "transientStages=\(optimizationPlan.transientStageCount)",
            "renderStages=\(optimizationPlan.renderStageCount)",
            "transientBytes=\(optimizationPlan.estimatedTransientByteCount)",
            "prewarm=\(optimizationPlan.prewarmReservations.count)",
            "lifecycle=\(optimizationPlan.lifecycleDecisions.count)",
            "formatConversions=\(optimizationPlan.formatConversionCount)",
            "allocator=\(optimizationPlan.allocationStrategy.rawValue)",
            optimizationPlan.requestedAllocationStrategy.map { "requestedAllocator=\($0.rawValue)" } ?? "requestedAllocator=none",
            "allocatorFallback=\(optimizationPlan.allocationFallbackReason ?? "none")",
            "textureRequests=\(optimizationPlan.textureRequestCount)",
            "textureReuseHits=\(optimizationPlan.textureReuseHitCount)",
            "textureReuseRatio=\(String(format: "%.3f", optimizationPlan.textureReuseHitRatio))",
            "heapBacked=\(optimizationPlan.heapBackedAllocationCount)",
            "heaps=\(optimizationPlan.heapCount)",
            "heapReserved=\(optimizationPlan.heapReservedMemory)",
            "heapUsed=\(optimizationPlan.heapUsedMemory)",
            "heapFallbacks=\(optimizationPlan.heapAllocationFallbackCount)",
            "inputColorConversions=\(inputColorConversionCount)",
            "inputPixelFormatConversions=\(inputPixelFormatConversionCount)",
            "inputAlphaConversions=\(inputAlphaConversionCount)", "inputDirectPlanes=\(inputDirectPlaneBridgeCount)",
            "hostDecision=\(frameHostRuntimeHint.decision.rawValue)",
            "hostTiming=\(frameHostRuntimeHint.timingPolicy.rawValue)",
            "hostRealtime=\(frameHostRuntimeHint.isRealtimePreviewEligible ? 1 : 0)",
            "hostVisibilityPause=\(frameHostRuntimeHint.supportsVisibilityPause ? 1 : 0)",
            "hostPlaneAwareDecode=\(frameHostRuntimeHint.requiresPlaneAwareDecode ? 1 : 0)",
            "hostMetadata=\(frameHostRuntimeHint.metadataCompleteness.fingerprint)",
            "previewHostStrategy=\(resolvedPreviewHostStrategy)",
            "sampleBufferHostEligible=\(sampleBufferHostEligible ? 1 : 0)",
            "sampleBufferHostPayload=\(sampleBufferHostPayloadAvailable ? 1 : 0)",
            "sampleBufferHostRematerialize=\(sampleBufferHostRequiresRematerialization ? 1 : 0)",
            "hostRecoveryPolicy=\(hostRecoveryPolicy)", "hostRecoveredByFlush=\(hostRecoveredByFlush ? 1 : 0)",
            "hostFellBackToMetal=\(hostFellBackToMetal ? 1 : 0)", "inputColor=\(inputColorSpace.name)",
            "outputColor=\(outputColorSpace.name)", "inputAlpha=\(inputAlphaType?.rawValue ?? "none")",
            "outputAlpha=\(outputAlphaType?.rawValue ?? "none")", "inputPixel=\(inputPixelFormat.name)",
            "inputBridgePolicy=\(inputBridgePolicy?.rawValue ?? "none")",
            "inputYCbCrDecode=\(inputYCbCrDecodeContract?.fingerprint ?? "none")",
            "inputPixelPrecision=\(inputPixelPrecision.rawValue)", "inputHDRFriendly=\(inputIsHDRFriendly ? 1 : 0)",
            "inputDynamicRange=\(inputDynamicRange.rawValue)", "outputPixel=\(outputPixelFormat.name)",
            "outputDynamicRange=\(outputDynamicRange.rawValue)",
            "toneMapping=\(outputContract.toneMappingPolicy.rawValue)", "alphaContract=\(outputContract.alpha)",
            "quantizationBits=\(outputContract.quantization.bitDepth)",
            "dither=\(outputContract.quantization.ditherPattern.rawValue)",
            "colorGamut=\(outputContract.colorSpace.gamut.rawValue)",
            "transfer=\(outputContract.colorSpace.transferFunction.rawValue)",
            "pixelPrecision=\(outputContract.pixelFormat.precision.rawValue)",
            "outputAttachments=\(outputAttachmentCount)",
            "outputAttachmentIndices=\(outputContract.attachments.map { String($0.index) }.joined(separator: ","))",
            "outputAttachmentSemantics=\(outputContract.attachments.map { $0.semantic.rawValue }.joined(separator: ","))",
            "outputAttachmentPixels=\(outputContract.attachments.map { $0.pixelFormat.name }.joined(separator: ","))",
            "outputAttachmentHDR=\(outputContract.attachments.map { $0.isHDRFriendlyOutput ? "1" : "0" }.joined(separator: ","))",
            "outputAttachmentDebugLabels=\(outputContract.attachmentDebugPolicies.map(\.label).joined(separator: ","))",
            "outputAttachmentDebugViews=\(outputContract.attachmentDebugPolicies.map { $0.interpretation.rawValue }.joined(separator: ","))",
            "outputAttachmentReadbackPixels=\(outputContract.attachmentDebugPolicies.map { $0.preferredReadbackPixelFormat.name }.joined(separator: ","))",
            "outputAttachmentMonochromePreview=\(outputContract.attachmentDebugPolicies.map { $0.prefersMonochromePreview ? "1" : "0" }.joined(separator: ","))",
            "lossyConversions=\(lossyConversionCount)",
            "hdrFriendly=\(outputContract.hasHDRFriendlyAttachment ? 1 : 0)", "plan=\(stageSummary)",
        ].joined(separator: " ")
    }

    public var inputPixelPrecision: PixelPrecision {
        inputPixelFormat.precision
    }

    public var kernelPixelContractCount: Int {
        stages.reduce(0) { $0 + $1.pixelContracts.count }
    }

    public var unknownDynamicRangeKernelCount: Int {
        stages.reduce(0) { count, stage in
            count + stage.pixelContracts.filter { $0.dynamicRangeBehavior == .unspecified }.count
        }
    }

    public var extendedRangeSafeKernelCount: Int {
        stages.reduce(0) { count, stage in
            count + stage.pixelContracts.filter { $0.dynamicRangeBehavior.isExtendedRangeSafe }.count
        }
    }

    public var autoTileEligibleKernelCount: Int {
        stages.reduce(0) { count, stage in
            count + stage.pixelContracts.filter(\.canAutoTile).count
        }
    }

    public var cpuReadbackKernelCount: Int {
        stages.reduce(0) { count, stage in
            count + stage.pixelContracts.filter(\.requiresCPUReadback).count
        }
    }

    public var globalDependencyKernelCount: Int {
        stages.reduce(0) { count, stage in
            count + stage.pixelContracts.filter { $0.globalDependency != .none }.count
        }
    }

    public var nonDeterministicKernelCount: Int {
        stages.reduce(0) { count, stage in
            count + stage.pixelContracts.filter { $0.isDeterministic == false }.count
        }
    }

    public var fallbackKernelPixelContractCount: Int {
        stages.reduce(0) { count, stage in
            count + stage.pixelContracts.filter { $0.evidence == .conservativeFallback }.count
        }
    }

    public var externalBoundaryCount: Int {
        stages.filter { $0.boundaryReason == .externalBoundary }.count
    }

    public var frameHostSourceDescriptor: FrameHostSourceDescriptor? {
        inputFrameHostDescriptor
    }

    public var frameHostRuntimeHint: FrameHostRuntimeHint {
        let source = inputFrameHostDescriptor ?? FrameHostSourceDescriptor(
            frameSize: inputSize,
            orientation: .up,
            directPlaneBridgeCount: inputDirectPlaneBridgeCount,
            bridgePolicy: inputBridgePolicy,
            yCbCrDecodeContract: inputYCbCrDecodeContract,
            metadataCompleteness: FrameHostMetadataCompleteness(
                hasFrameSize: inputSize.width > 0 && inputSize.height > 0,
                hasOrientation: false,
                hasMirror: false,
                hasDeviceOrientation: false,
                hasTiming: false,
                hasSampleAttachments: false
            )
        )
        return FrameHostRuntimeHint(source: source, profile: profile)
    }

    public var sampleBufferHostEligible: Bool {
        sourceKind == "sampleBuffer" && frameHostRuntimeHint.isRealtimePreviewEligible
    }

    public var sampleBufferPassthroughPossible: Bool {
        sampleBufferHostEligible && stageCount == 0 && containsBoundary == false
        && containsLocalEffectComposite == false && containsTransitionKernel == false
        && containsDerivativeResize == false && inputSize == outputSize && inputColorConversionCount == 0
        && inputPixelFormatConversionCount == 0 && inputAlphaConversionCount == 0 && alphaConversionCount == 0
        && colorConversionCount == 0 && pixelFormatConversionCount == 0 && lossyConversionCount == 0
    }

    public var resolvedPreviewHostStrategy: String {
        if sampleBufferHostEligible == false {
            return PreviewHostStrategy.metalTextureHost.rawValue
        }
        if sampleBufferPassthroughPossible {
            return PreviewHostStrategy.sampleBufferPassthroughHost.rawValue
        }
        return PreviewHostStrategy.sampleBufferRematerializedHost.rawValue
    }

    public var sampleBufferHostPayloadAvailable: Bool {
        sampleBufferHostEligible
    }

    public var sampleBufferHostRequiresRematerialization: Bool {
        resolvedPreviewHostStrategy == PreviewHostStrategy.sampleBufferRematerializedHost.rawValue
    }

    public var hostRecoveryPolicy: String {
        PreviewHostRecoveryPolicy.flushThenFallbackToMetal.rawValue
    }

    public var hostRecoveredByFlush: Bool {
        false
    }

    public var hostFellBackToMetal: Bool {
        false
    }

    public var inputIsHighPrecision: Bool {
        inputPixelFormat.isHighPrecision
    }

    public var inputIsHDRFriendly: Bool {
        inputPixelFormat.isHighPrecision || inputColorSpace.isWideGamut || inputColorSpace.isHDRTransfer
    }

    public var inputDynamicRange: ImageDynamicRangeContract {
        if inputColorSpace.dynamicRange != .preserveInput {
            return inputColorSpace.dynamicRange
        }
        return inputPixelFormat.dynamicRange
    }

    public var outputDynamicRange: ImageDynamicRangeContract {
        outputContract.dynamicRange
    }

    public var outputToneMappingPolicy: ImageToneMappingPolicy {
        outputContract.toneMappingPolicy
    }

    public var outputAttachmentCount: Int {
        outputContract.attachmentCount
    }

    public var outputHasMultipleAttachments: Bool {
        outputContract.hasMultipleAttachments
    }

    public var outputAttachmentDebugPolicies: [RenderOutputAttachmentDebugPolicy] {
        outputContract.attachmentDebugPolicies
    }

    public func withImageCachePolicy(_ policy: ImageCachePolicy) -> RenderPlanDiagnostics {
        let plan = GraphOptimizer.makeOptimizationPlan(
            stages: stages,
            nodeDiagnostics: nodes,
            outputContract: outputContract,
            imageCachePolicy: policy,
            inputPixelFormat: inputPixelFormat
        )
        return RenderPlanDiagnostics(
            profile: profile,
            derivative: derivative,
            graphFingerprint: graphFingerprint,
            sourceKind: sourceKind,
            graphNodeCount: graphNodeCount,
            graphEdgeCount: graphEdgeCount,
            optimizedGraphNodeCount: optimizedGraphNodeCount,
            graphOptimizationDecisions: graphOptimizationDecisions,
            persistentBoundaryCount: persistentBoundaryCount,
            transientReuseCandidateCount: transientReuseCandidateCount,
            sharedDependencyNodeCount: sharedDependencyNodeCount,
            inputSize: inputSize,
            outputSize: outputSize,
            containsBoundary: containsBoundary,
            requiresCompletedGPUWork: requiresCompletedGPUWork,
            stageCount: stageCount,
            compilationSource: compilationSource,
            imageCachePolicy: policy,
            samplerDescriptor: samplerDescriptor,
            samplerExecutionCoverage: samplerExecutionCoverage,
            containsLocalEffectComposite: containsLocalEffectComposite,
            containsTransitionKernel: containsTransitionKernel,
            containsDerivativeResize: containsDerivativeResize,
            optimizationPlan: plan,
            outputContract: outputContract,
            inputColorSpace: inputColorSpace,
            outputColorSpace: outputColorSpace,
            inputAlphaType: inputAlphaType,
            outputAlphaType: outputAlphaType,
            inputPixelFormat: inputPixelFormat,
            inputBridgePolicy: inputBridgePolicy,
            inputYCbCrDecodeContract: inputYCbCrDecodeContract,
            outputPixelFormat: outputPixelFormat,
            inputColorConversionCount: inputColorConversionCount,
            inputPixelFormatConversionCount: inputPixelFormatConversionCount,
            inputAlphaConversionCount: inputAlphaConversionCount,
            inputDirectPlaneBridgeCount: inputDirectPlaneBridgeCount,
            inputFrameHostDescriptor: inputFrameHostDescriptor,
            alphaConversionCount: alphaConversionCount,
            colorConversionCount: colorConversionCount,
            pixelFormatConversionCount: pixelFormatConversionCount,
            lossyConversionCount: lossyConversionCount,
            nodes: nodes,
            stages: stages
        )
    }

    public func withSamplerDescriptor(_ descriptor: ImageSamplerDescriptor) -> RenderPlanDiagnostics {
        RenderPlanDiagnostics(
            profile: profile,
            derivative: derivative,
            graphFingerprint: graphFingerprint,
            sourceKind: sourceKind,
            graphNodeCount: graphNodeCount,
            graphEdgeCount: graphEdgeCount,
            optimizedGraphNodeCount: optimizedGraphNodeCount,
            graphOptimizationDecisions: graphOptimizationDecisions,
            persistentBoundaryCount: persistentBoundaryCount,
            transientReuseCandidateCount: transientReuseCandidateCount,
            sharedDependencyNodeCount: sharedDependencyNodeCount,
            inputSize: inputSize,
            outputSize: outputSize,
            containsBoundary: containsBoundary,
            requiresCompletedGPUWork: requiresCompletedGPUWork,
            stageCount: stageCount,
            compilationSource: compilationSource,
            imageCachePolicy: imageCachePolicy,
            samplerDescriptor: descriptor,
            samplerExecutionCoverage: samplerExecutionCoverage,
            containsLocalEffectComposite: containsLocalEffectComposite,
            containsTransitionKernel: containsTransitionKernel,
            containsDerivativeResize: containsDerivativeResize,
            optimizationPlan: optimizationPlan,
            outputContract: outputContract,
            inputColorSpace: inputColorSpace,
            outputColorSpace: outputColorSpace,
            inputAlphaType: inputAlphaType,
            outputAlphaType: outputAlphaType,
            inputPixelFormat: inputPixelFormat,
            inputBridgePolicy: inputBridgePolicy,
            inputYCbCrDecodeContract: inputYCbCrDecodeContract,
            outputPixelFormat: outputPixelFormat,
            inputColorConversionCount: inputColorConversionCount,
            inputPixelFormatConversionCount: inputPixelFormatConversionCount,
            inputAlphaConversionCount: inputAlphaConversionCount,
            inputDirectPlaneBridgeCount: inputDirectPlaneBridgeCount,
            inputFrameHostDescriptor: inputFrameHostDescriptor,
            alphaConversionCount: alphaConversionCount,
            colorConversionCount: colorConversionCount,
            pixelFormatConversionCount: pixelFormatConversionCount,
            lossyConversionCount: lossyConversionCount,
            nodes: nodes,
            stages: stages
        )
    }

    public func withSamplerExecutionCoverage(_ coverage: SamplerExecutionCoverage) -> RenderPlanDiagnostics {
        RenderPlanDiagnostics(
            profile: profile,
            derivative: derivative,
            graphFingerprint: graphFingerprint,
            sourceKind: sourceKind,
            graphNodeCount: graphNodeCount,
            graphEdgeCount: graphEdgeCount,
            optimizedGraphNodeCount: optimizedGraphNodeCount,
            graphOptimizationDecisions: graphOptimizationDecisions,
            persistentBoundaryCount: persistentBoundaryCount,
            transientReuseCandidateCount: transientReuseCandidateCount,
            sharedDependencyNodeCount: sharedDependencyNodeCount,
            inputSize: inputSize,
            outputSize: outputSize,
            containsBoundary: containsBoundary,
            requiresCompletedGPUWork: requiresCompletedGPUWork,
            stageCount: stageCount,
            compilationSource: compilationSource,
            imageCachePolicy: imageCachePolicy,
            samplerDescriptor: samplerDescriptor,
            samplerExecutionCoverage: coverage,
            containsLocalEffectComposite: containsLocalEffectComposite,
            containsTransitionKernel: containsTransitionKernel,
            containsDerivativeResize: containsDerivativeResize,
            optimizationPlan: optimizationPlan,
            outputContract: outputContract,
            inputColorSpace: inputColorSpace,
            outputColorSpace: outputColorSpace,
            inputAlphaType: inputAlphaType,
            outputAlphaType: outputAlphaType,
            inputPixelFormat: inputPixelFormat,
            inputBridgePolicy: inputBridgePolicy,
            inputYCbCrDecodeContract: inputYCbCrDecodeContract,
            outputPixelFormat: outputPixelFormat,
            inputColorConversionCount: inputColorConversionCount,
            inputPixelFormatConversionCount: inputPixelFormatConversionCount,
            inputAlphaConversionCount: inputAlphaConversionCount,
            inputDirectPlaneBridgeCount: inputDirectPlaneBridgeCount,
            inputFrameHostDescriptor: inputFrameHostDescriptor,
            alphaConversionCount: alphaConversionCount,
            colorConversionCount: colorConversionCount,
            pixelFormatConversionCount: pixelFormatConversionCount,
            lossyConversionCount: lossyConversionCount,
            nodes: nodes,
            stages: stages
        )
    }

    public func jsonData(prettyPrinted: Bool = false, sortedKeys: Bool = true) throws -> Data {
        let encoder = JSONEncoder()
        if prettyPrinted {
            encoder.outputFormatting.insert(.prettyPrinted)
        }
        if sortedKeys {
            encoder.outputFormatting.insert(.sortedKeys)
        }
        return try encoder.encode(self)
    }

    public func jsonString(prettyPrinted: Bool = false, sortedKeys: Bool = true) throws -> String {
        let data = try jsonData(prettyPrinted: prettyPrinted, sortedKeys: sortedKeys)
        guard let string = String(data: data, encoding: .utf8) else {
            throw HarbethError.configurationInvalid("RenderPlanDiagnostics JSON encoding is not valid UTF-8.")
        }
        return string
    }
}

struct RenderPlan: Sendable {
    private(set) var graph: RenderPlanGraph
    private(set) var imageGraph: ImageGraph?
    let profile: RenderProfile
    let requiresCompletedGPUWork: Bool
    let containsBoundary: Bool
    let optimizedStages: [RenderStage]
    private(set) var diagnostics: RenderPlanDiagnostics
    let executionSlots: [RenderExecutionSlot]

    private init(graph: RenderPlanGraph,
                 imageGraph: ImageGraph? = nil,
                 profile: RenderProfile,
                 requiresCompletedGPUWork: Bool,
                 containsBoundary: Bool,
                 optimizedStages: [RenderStage],
                 diagnostics: RenderPlanDiagnostics) {
        self.graph = graph
        self.imageGraph = imageGraph
        self.profile = profile
        self.requiresCompletedGPUWork = requiresCompletedGPUWork
        self.containsBoundary = containsBoundary
        self.optimizedStages = optimizedStages
        self.diagnostics = diagnostics
        self.executionSlots = RenderExecutionCompiler.makeExecutionSlots(graph: graph, stages: optimizedStages, diagnostics: diagnostics)
    }

    init(graph: RenderPlanGraph,
         profile: RenderProfile,
         derivative: ImageDerivativeSpec,
         inputSize: C7Size,
         outputSize: C7Size,
         nodeDiagnostics: [RenderNodeDiagnostic],
         compilationSource: RenderCompilationSource,
         outputContract: RenderOutputContract = .preserveInput,
         imageCachePolicy: ImageCachePolicy = .transient,
         samplerDescriptor: ImageSamplerDescriptor = .default,
         samplerExecutionCoverage: SamplerExecutionCoverage = SamplerExecutionCoverage(mode: .notApplicable),
         sourceDescriptor: ImageSourceDescriptor? = nil,
         auxiliaryInputDescriptor: ImageSourceDescriptor? = nil,
         inputColorConversionCount: Int? = nil,
         inputPixelFormatConversionCount: Int? = nil,
         inputAlphaConversionCount: Int? = nil,
         imageGraph: ImageGraph? = nil,
         graphOptimizationDecisions: [String] = []) {
        self.graph = graph
        self.imageGraph = imageGraph
        self.profile = profile
        let requiresCompletedGPUWork = profile.requiresCompletedGPUWorkBeforeReadback
        let containsBoundary = graph.nodes.contains(where: { $0.kind == .boundary || $0.breaksFusion })
        self.requiresCompletedGPUWork = requiresCompletedGPUWork
        self.containsBoundary = containsBoundary
        self.optimizedStages = graph.stages
        let sourceDerivedInputColorConversions = RenderPlan.resolveInputColorConversionCount(from: sourceDescriptor)
        let sourceDerivedInputPixelFormatConversions = RenderPlan.resolveInputPixelFormatConversionCount(from: sourceDescriptor)
        let sourceDirectPlaneBridgeCount = RenderPlan.resolveInputDirectPlaneBridgeCount(from: sourceDescriptor)
        let auxiliaryInputColorConversions = RenderPlan.resolveInputColorConversionCount(from: auxiliaryInputDescriptor)
        let auxiliaryInputPixelFormatConversions = RenderPlan.resolveInputPixelFormatConversionCount(from: auxiliaryInputDescriptor)
        let auxiliaryDirectPlaneBridgeCount = RenderPlan.resolveInputDirectPlaneBridgeCount(from: auxiliaryInputDescriptor)
        let resolvedInputColorConversionCount = inputColorConversionCount ?? (sourceDerivedInputColorConversions + auxiliaryInputColorConversions)
        let resolvedInputPixelFormatConversionCount = inputPixelFormatConversionCount ?? (sourceDerivedInputPixelFormatConversions + auxiliaryInputPixelFormatConversions)
        let resolvedInputAlphaConversionCount = inputAlphaConversionCount ?? 0
        let resolvedInputDirectPlaneBridgeCount = sourceDirectPlaneBridgeCount + auxiliaryDirectPlaneBridgeCount
        let resolvedInputBridgePolicy = sourceDescriptor?.pixelBufferBridgePolicy ?? auxiliaryInputDescriptor?.pixelBufferBridgePolicy
        let resolvedInputYCbCrDecodeContract = sourceDescriptor?.yCbCrDecodeContract ?? auxiliaryInputDescriptor?.yCbCrDecodeContract
        let resolvedInputFrameHostDescriptor = sourceDescriptor?.frameHostSourceDescriptor ?? auxiliaryInputDescriptor?.frameHostSourceDescriptor
        let resolvedInputColorSpace = RenderPlan.resolveInputColorSpace(primary: sourceDescriptor, auxiliary: auxiliaryInputDescriptor)
        let resolvedInputPixelFormat = RenderPlan.resolveInputPixelFormat(from: sourceDescriptor)
        let optimizationPlan = GraphOptimizer.makeOptimizationPlan(
            stages: optimizedStages,
            nodeDiagnostics: nodeDiagnostics,
            outputContract: outputContract,
            imageCachePolicy: imageCachePolicy,
            inputPixelFormat: resolvedInputPixelFormat
        )
        let resolvedOutputPixelFormat = outputContract.pixelFormat.preservesInput ? (resolvedInputPixelFormat.preservesInput ? .rgba8Unorm : resolvedInputPixelFormat) : outputContract.pixelFormat
        let resolvedOutputColorSpace = outputContract.colorSpace
        let normalizedInputAlpha: AlphaType? = sourceDescriptor?.alphaType == .nonPremultiplied && outputContract.inputAlphaExpectation == .premultiplied
            ? .premultiplied : sourceDescriptor?.alphaType
        let modifiesOpaqueCoverage = normalizedInputAlpha == .alphaIsOne && outputContract.alpha == .preserveInput && graph.modifiesAlpha
        let resolvedOutputAlphaType = outputContract.alpha.expectedAlphaType ?? (modifiesOpaqueCoverage ? .premultiplied : normalizedInputAlpha)
        let resolvedLossyConversionCount = outputContract.allowsLossyConversion ? 1 : 0
        let resolvedGraphNodeCount = imageGraph?.nodeCount ?? max(nodeDiagnostics.count, graph.nodes.count)
        let resolvedGraphEdgeCount = imageGraph?.edgeCount ?? max(resolvedGraphNodeCount - 1, 0)
        let resolvedOptimizedGraphNodeCount = imageGraph?.nodeCount ?? resolvedGraphNodeCount
        let resolvedPersistentBoundaryCount = imageGraph?.persistentBoundaryCount ?? (containsBoundary ? 1 : 0)
        let resolvedTransientReuseCandidateCount = imageGraph?.transientReuseCandidateCount ?? max(nodeDiagnostics.count - 1, 0)
        let resolvedSharedDependencyNodeCount = imageGraph?.sharedDependencyNodeCount ?? 0
        let pixelFormatConversionCount = outputContract.requiresPixelFormatConversion ? max(optimizationPlan.formatConversionCount, 1) : optimizationPlan.formatConversionCount
        let graphFingerprint = RenderPlanDiagnostics.makeGraphFingerprint(nodes: nodeDiagnostics, stages: optimizedStages, compilationSource: compilationSource)
        self.diagnostics = RenderPlanDiagnostics(
            profile: profile,
            derivative: derivative,
            graphFingerprint: graphFingerprint,
            sourceKind: sourceDescriptor?.kind,
            graphNodeCount: resolvedGraphNodeCount,
            graphEdgeCount: resolvedGraphEdgeCount,
            optimizedGraphNodeCount: resolvedOptimizedGraphNodeCount,
            graphOptimizationDecisions: graphOptimizationDecisions,
            persistentBoundaryCount: resolvedPersistentBoundaryCount,
            transientReuseCandidateCount: resolvedTransientReuseCandidateCount,
            sharedDependencyNodeCount: resolvedSharedDependencyNodeCount,
            inputSize: inputSize,
            outputSize: outputSize,
            containsBoundary: containsBoundary,
            requiresCompletedGPUWork: requiresCompletedGPUWork,
            stageCount: optimizedStages.count,
            compilationSource: compilationSource,
            imageCachePolicy: imageCachePolicy,
            samplerDescriptor: samplerDescriptor,
            samplerExecutionCoverage: samplerExecutionCoverage,
            containsLocalEffectComposite: optimizedStages.contains(where: \.containsLocalEffectComposite),
            containsTransitionKernel: optimizedStages.contains(where: \.containsTransitionKernel),
            containsDerivativeResize: optimizedStages.contains(where: \.containsDerivativeResize),
            optimizationPlan: optimizationPlan,
            outputContract: outputContract,
            inputColorSpace: resolvedInputColorSpace,
            outputColorSpace: resolvedOutputColorSpace,
            inputAlphaType: sourceDescriptor?.alphaType,
            outputAlphaType: resolvedOutputAlphaType,
            inputPixelFormat: resolvedInputPixelFormat,
            inputBridgePolicy: resolvedInputBridgePolicy,
            inputYCbCrDecodeContract: resolvedInputYCbCrDecodeContract,
            outputPixelFormat: resolvedOutputPixelFormat,
            inputColorConversionCount: resolvedInputColorConversionCount,
            inputPixelFormatConversionCount: resolvedInputPixelFormatConversionCount,
            inputAlphaConversionCount: resolvedInputAlphaConversionCount,
            inputDirectPlaneBridgeCount: resolvedInputDirectPlaneBridgeCount,
            inputFrameHostDescriptor: resolvedInputFrameHostDescriptor,
            alphaConversionCount: outputContract.requiresAlphaConversion ? 1 : 0,
            colorConversionCount: outputContract.requiresColorSpaceConversion ? 1 : 0,
            pixelFormatConversionCount: pixelFormatConversionCount,
            lossyConversionCount: resolvedLossyConversionCount,
            nodes: nodeDiagnostics,
            stages: optimizedStages
        )
        self.executionSlots = RenderExecutionCompiler.makeExecutionSlots(graph: graph, stages: optimizedStages, diagnostics: diagnostics)
    }

    public var debugSummary: String {
        diagnostics.summary
    }

    /// 命中同结构的内置点运算计划后，仅刷新本次参数。缓存中的值和其他在途请求不受影响。
    func bindingPointwiseValues(_ filters: [C7FilterProtocol]) -> RenderPlan {
        let fingerprint = filters.planningFingerprint
        guard fingerprint != graph.filterFingerprint else { return self }
        var copy = self
        copy.graph.filterFingerprint = fingerprint
        for slot in executionSlots {
            guard let index = slot.filterIndex, filters.indices.contains(index),
                  copy.diagnostics.nodes.indices.contains(slot.nodeIndex) else { continue }
            copy.diagnostics.nodes[slot.nodeIndex].parameterSummary = GraphCompiler.parameterSummary(for: filters[index])
        }
        return copy
    }

    func withoutImageGraph() -> RenderPlan {
        var plan = self
        plan.imageGraph = nil
        return plan
    }

    func withSamplerExecutionCoverage(_ coverage: SamplerExecutionCoverage) -> RenderPlan {
        RenderPlan(
            graph: graph,
            imageGraph: imageGraph,
            profile: profile,
            requiresCompletedGPUWork: requiresCompletedGPUWork,
            containsBoundary: containsBoundary,
            optimizedStages: optimizedStages,
            diagnostics: diagnostics.withSamplerExecutionCoverage(coverage)
        )
    }
}

private extension RenderPlan {
    static func resolveInputColorSpace(primary descriptor: ImageSourceDescriptor?, auxiliary auxiliaryDescriptor: ImageSourceDescriptor?) -> ImageColorSpaceContract {
        if let colorSpace = descriptor?.colorProfile?.colorSpace ?? auxiliaryDescriptor?.colorProfile?.colorSpace {
            return colorSpace
        }
        if let colorSpace = resolveAttachmentColorSpace(from: descriptor) ?? resolveAttachmentColorSpace(from: auxiliaryDescriptor) {
            return colorSpace
        }
        return .preserveInput
    }

    static func resolveAttachmentColorSpace(from descriptor: ImageSourceDescriptor?) -> ImageColorSpaceContract? {
        descriptor?.pixelBufferContract?.attachmentColorSpace
        ?? descriptor?.sampleBufferContract?.pixelBufferContract?.attachmentColorSpace
    }

    static func sourceRequiresYCbCrConversion(_ descriptor: ImageSourceDescriptor?) -> Bool {
        descriptor?.pixelBufferBridgePlan?.requiresColorConversion == true
        || descriptor?.sampleBufferContract?.pixelBufferContract?.requiresYCbCrConversion == true
    }

    static func resolveInputColorConversionCount(from descriptor: ImageSourceDescriptor?) -> Int {
        guard let descriptor else { return 0 }
        if let bridgePlan = descriptor.pixelBufferBridgePlan, bridgePlan.requiresColorConversion {
            return 1
        }
        if descriptor.sampleBufferContract?.pixelBufferContract?.requiresYCbCrConversion == true {
            return 1
        }
        return 0
    }

    static func resolveInputPixelFormatConversionCount(from descriptor: ImageSourceDescriptor?) -> Int {
        guard let descriptor else { return 0 }
        if let bridgePlan = descriptor.pixelBufferBridgePlan, bridgePlan.loadStrategy != .directMetalTexture {
            return 1
        }
        if descriptor.sampleBufferContract?.pixelBufferContract?.colorModel == .yCbCrBiPlanar
            || descriptor.sampleBufferContract?.pixelBufferContract?.colorModel == .yCbCrTriPlanar {
            return 1
        }
        return 0
    }

    static func resolveInputDirectPlaneBridgeCount(from descriptor: ImageSourceDescriptor?) -> Int {
        guard let descriptor else { return 0 }
        if let bridgePlan = descriptor.pixelBufferBridgePlan {
            return bridgePlan.directPlaneBridgeCount
        }
        return descriptor.sampleBufferContract?.frameContract.directPlaneBridgeCount ?? 0
    }

    static func resolveInputPixelFormat(from descriptor: ImageSourceDescriptor?) -> PixelFormatContract {
        if let pixelFormat = descriptor?.yCbCrDecodeContract?.destinationPixelFormat {
            return PixelFormatContract(pixelFormat: pixelFormat, preservesInput: false)
        }
        if let pixelFormat = descriptor?.texturePixelFormat?.metalPixelFormat {
            return PixelFormatContract(pixelFormat: pixelFormat, preservesInput: false)
        }
        if let pixelFormat = descriptor?.pixelBufferBridgePlan?.contract.preferredMetalPixelFormat {
            return PixelFormatContract(pixelFormat: pixelFormat, preservesInput: false)
        }
        return .preserveInput
    }
}

enum GraphOptimizer {
    static func makeOptimizationPlan(
        stages: [RenderStage],
        nodeDiagnostics: [RenderNodeDiagnostic],
        outputContract: RenderOutputContract = .preserveInput,
        imageCachePolicy: ImageCachePolicy = .transient,
        inputPixelFormat: PixelFormatContract = .preserveInput
    ) -> RenderOptimizationPlan {
        let intermediateTextureCount = max(nodeDiagnostics.count - 1, 0) + stages.reduce(0) { $0 + $1.temporaryTextureCount }
        let formatConversionCount = outputContract.requiresPixelFormatConversion ? 1 : 0
        var readbackBoundaryCount = 0
        var destinationTextureCreationCount = 0
        var mergedStageCount = 0
        var fusionEligibleNodeCount = 0
        var transientStageCount = 0
        var renderStageCount = 0
        var containsDerivativeResize = false
        for stage in stages {
            if stage.containsReadbackBoundary { readbackBoundaryCount += 1 }
            if stage.createsDestinationTexture {
                destinationTextureCreationCount += 1
                if stage.index < stages.count - 1 { transientStageCount += 1 }
            }
            if stage.mergeClass != nil {
                fusionEligibleNodeCount += stage.filterCount
                if stage.filterCount > 1 { mergedStageCount += 1 }
            }
            if stage.stageKind == .render { renderStageCount += 1 }
            containsDerivativeResize = containsDerivativeResize || stage.containsDerivativeResize
        }
        let lifecycleDecisions = makeLifecycleDecisions(stages: stages)
        let prewarmReservations = makePrewarmReservations(
            stages: stages,
            nodeDiagnostics: nodeDiagnostics,
            lifecycleDecisions: lifecycleDecisions,
            outputContract: outputContract,
            inputPixelFormat: inputPixelFormat
        )
        var reusableTextureCount = 0
        var estimatedTransientByteCount = stages.reduce(0) { $0 + $1.temporaryTextureBytes }
        // 同一阶段仍可能执行多次写入。真正融合的算子只保留一个节点。
        var estimatedPersistentByteCount = 0
        for (stage, decision) in zip(stages, lifecycleDecisions) {
            for index in stage.nodeIndices.dropLast() where nodeDiagnostics.indices.contains(index) {
                let node = nodeDiagnostics[index]
                if node.sharesLaterTarget != true {
                    estimatedTransientByteCount += estimatedByteCount(for: node.outputSize, pixelFormat: node.writtenPixelFormat ?? inputPixelFormat)
                }
            }
            if decision.action == .reuseTransient { reusableTextureCount += 1 }
            let terminal = stage.nodeIndices.last.flatMap { nodeDiagnostics.indices.contains($0) ? nodeDiagnostics[$0] : nil }
            if terminal?.sharesLaterTarget == true { continue }
            let format = pixelFormat(for: decision, outputContract: outputContract, inputPixelFormat: inputPixelFormat)
            let targetFormat = decision.action.isTransient ? terminal?.writtenPixelFormat ?? format : format
            let bytes = estimatedByteCount(for: decision.size, pixelFormat: targetFormat)
            switch decision.action {
            case .reuseTransient, .allocateTransient:
                estimatedTransientByteCount += bytes
            case .allocatePersistentOutput, .preserveForReadback:
                estimatedPersistentByteCount += bytes
            }
        }
        var decisions: [String] = []
        if intermediateTextureCount > 0 {
            decisions.append("reuseTransientIntermediateTextures")
        }
        if reusableTextureCount > 0 {
            decisions.append("planTransientTextureReuse")
        }
        if mergedStageCount > 0 {
            decisions.append("mergeCompatibleStages")
        }
        if containsDerivativeResize {
            decisions.append("keepDerivativeResizeAtTerminalStage")
        }
        if readbackBoundaryCount > 0 {
            decisions.append("preserveReadbackBoundary")
        }
        if formatConversionCount > 0 {
            decisions.append("recordPixelFormatConversion")
        }
        if imageCachePolicy == .persistent {
            decisions.append("preservePersistentImageNode")
        }
        if inputPixelFormat.isHighPrecision, prewarmReservations.contains(where: {
            resolvedReservationPixelFormat(preferred: $0.pixelFormat, fallback: inputPixelFormat)
                .metalPixelFormat == inputPixelFormat.metalPixelFormat
        }) {
            decisions.append("preserveInputPixelFormatForReservations")
        }
        if prewarmReservations.contains(where: { $0.reason == .transientReuse && $0.stageIndices.count > $0.count }) {
            decisions.append("capTransientReusePrewarmToDoubleBuffer")
        }
        if decisions.isEmpty { decisions.append("singleStageNoOptimizationNeeded") }
        let allocatorSnapshot = HarbethContext.shared.textureAllocator.makeSnapshot()
        return RenderOptimizationPlan(
            intermediateTextureCount: intermediateTextureCount,
            reusableTextureCount: reusableTextureCount,
            persistentOutputCount: 1,
            mergedStageCount: mergedStageCount,
            fusionEligibleNodeCount: fusionEligibleNodeCount,
            transientStageCount: transientStageCount,
            renderStageCount: renderStageCount,
            estimatedTransientByteCount: estimatedTransientByteCount,
            estimatedPersistentByteCount: estimatedPersistentByteCount,
            readbackBoundaryCount: readbackBoundaryCount,
            formatConversionCount: formatConversionCount,
            destinationTextureCreationCount: destinationTextureCreationCount,
            allocationStrategy: allocatorSnapshot.allocationStrategy,
            requestedAllocationStrategy: allocatorSnapshot.requestedAllocationStrategy,
            allocationFallbackReason: allocatorSnapshot.allocationFallbackReason,
            textureRequestCount: allocatorSnapshot.textureRequestCount,
            textureReuseHitCount: allocatorSnapshot.textureReuseHitCount,
            heapBackedAllocationCount: allocatorSnapshot.heapBackedAllocationCount,
            heapCount: allocatorSnapshot.heapCount,
            heapReservedMemory: allocatorSnapshot.heapReservedMemory,
            heapUsedMemory: allocatorSnapshot.heapUsedMemory,
            heapAllocationFallbackCount: allocatorSnapshot.heapAllocationFallbackCount,
            prewarmReservations: prewarmReservations,
            lifecycleDecisions: lifecycleDecisions,
            decisions: decisions,
            allocatorDecisions: allocatorSnapshot.allocatorDecisions
        )
    }

    private static func makeLifecycleDecisions(stages: [RenderStage]) -> [RenderTextureLifecycleDecision] {
        guard stages.isEmpty == false else { return [] }
        return stages.map { stage in
            let isLast = stage.index == stages.count - 1
            if isLast {
                return RenderTextureLifecycleDecision(
                    stageIndex: stage.index,
                    action: stage.containsReadbackBoundary ? .preserveForReadback : .allocatePersistentOutput,
                    size: stage.outputSize,
                    reason: stage.containsReadbackBoundary ? "terminalReadbackBoundary" : "terminalOutput"
                )
            }
            if stage.containsReadbackBoundary {
                return RenderTextureLifecycleDecision(
                    stageIndex: stage.index,
                    action: .preserveForReadback,
                    size: stage.outputSize,
                    reason: "readbackBoundary"
                )
            }
            if stage.createsDestinationTexture {
                return RenderTextureLifecycleDecision(
                    stageIndex: stage.index,
                    action: .reuseTransient,
                    size: stage.outputSize,
                    reason: "safeTransientAfterStage"
                )
            }
            return RenderTextureLifecycleDecision(
                stageIndex: stage.index,
                action: .allocateTransient,
                size: stage.outputSize,
                reason: "nonWritingStage"
            )
        }
    }

    private static func estimatedByteCount(for size: C7Size, pixelFormat: PixelFormatContract) -> Int {
        max(size.width, 0) * max(size.height, 0) * bytesPerPixel(for: pixelFormat)
    }

    private static func makePrewarmReservations(
        stages: [RenderStage],
        nodeDiagnostics: [RenderNodeDiagnostic],
        lifecycleDecisions: [RenderTextureLifecycleDecision],
        outputContract: RenderOutputContract,
        inputPixelFormat: PixelFormatContract
    ) -> [RenderTextureReservation] {
        var grouped: [String: (
            stageIndices: [Int],
            size: C7Size,
            pixelFormat: PixelFormatContract,
            reason: RenderTextureReservationReason
        )] = [:]
        for (stage, decision) in zip(stages, lifecycleDecisions) {
            let reason: RenderTextureReservationReason
            switch decision.action {
            case .reuseTransient: reason = .transientReuse
            case .allocatePersistentOutput: reason = .persistentOutput
            case .preserveForReadback: reason = .readbackOutput
            case .allocateTransient: continue
            }
            let terminal = stage.nodeIndices.last.flatMap { nodeDiagnostics.indices.contains($0) ? nodeDiagnostics[$0] : nil }
            let pixelFormat = terminal?.writtenPixelFormat
                ?? Self.pixelFormat(for: decision, outputContract: outputContract, inputPixelFormat: inputPixelFormat)
            let key = [reason.rawValue, "\(decision.size.width)x\(decision.size.height)", pixelFormat.fingerprint]
                .joined(separator: "|")
            // 通过字典的可变访问原地追加，避免每次重建已有的阶段数组。
            grouped[key, default: ([], decision.size, pixelFormat, reason)].stageIndices.append(decision.stageIndex)
        }
        return grouped.values.map { group in
            RenderTextureReservation(
                stageIndices: group.stageIndices,
                size: group.size,
                pixelFormat: group.pixelFormat,
                reason: group.reason,
                count: group.reason == .transientReuse ? min(group.stageIndices.count, 2) : group.stageIndices.count
            )
        }.sorted { lhs, rhs in
            if lhs.reason != rhs.reason {
                return lhs.reason.rawValue < rhs.reason.rawValue
            }
            if lhs.size.width != rhs.size.width {
                return lhs.size.width < rhs.size.width
            }
            return lhs.size.height < rhs.size.height
        }
    }

    private static func pixelFormat(for decision: RenderTextureLifecycleDecision, outputContract: RenderOutputContract, inputPixelFormat: PixelFormatContract) -> PixelFormatContract {
        switch decision.action {
        case .reuseTransient, .allocateTransient:
            return resolvedReservationPixelFormat(preferred: .preserveInput, fallback: inputPixelFormat)
        case .allocatePersistentOutput, .preserveForReadback:
            return resolvedReservationPixelFormat(preferred: outputContract.pixelFormat, fallback: inputPixelFormat)
        }
    }

    private static func resolvedReservationPixelFormat(preferred: PixelFormatContract, fallback: PixelFormatContract) -> PixelFormatContract {
        guard preferred.preservesInput else { return preferred }
        return concreteReservationPixelFormat(from: fallback) ?? fallback
    }

    private static func concreteReservationPixelFormat(from contract: PixelFormatContract) -> PixelFormatContract? {
        guard let metalPixelFormat = contract.metalPixelFormat else { return nil }
        return PixelFormatContract(pixelFormat: metalPixelFormat, preservesInput: false)
    }

    private static func bytesPerPixel(for pixelFormat: PixelFormatContract) -> Int {
        if let format = pixelFormat.metalPixelFormat { return format.renderBytesPerPixel }
        switch pixelFormat.precision {
        case .float32: return 16
        case .float16: return 8
        default: return 4
        }
    }

    static func optimize(graph: RenderGraph, nodeDiagnostics: [RenderNodeDiagnostic], profile: RenderProfile) -> [RenderStage] {
        guard graph.nodes.isEmpty == false else { return [] }

        var stages: [RenderStage] = []
        var currentNodeIndices: [Int] = []

        func stageKind(for kinds: [RenderNodeKind]) -> RenderStageKind {
            if kinds.contains(.boundary) { return .boundary }
            if kinds.contains(.render) { return .render }
            if kinds.contains(.blit) { return .blit }
            return .compute
        }

        func mergeClass(for node: RenderNode) -> RenderStageMergeClass? {
            guard node.breaksFusion == false, let filter = node.filter else {
                return nil
            }
            switch node.kind {
            case .compute:
                return filter.kernelPixelContract.isPointwiseFusionEligible && filter.otherInputTextures.isEmpty
                    ? .pointCompute
                    : nil
            case .render:
                return .renderPipeline
            case .blit:
                return .blitPass
            case .mps, .metalCommand, .combination, .boundary:
                return nil
            }
        }

        func boundaryReason(for stageNodes: [RenderNode], diagnostics: [RenderNodeDiagnostic]) -> RenderStageBoundaryReason? {
            if stageNodes.contains(where: { $0.kind == .boundary }) {
                return .externalBoundary
            }
            if diagnostics.contains(where: \.breaksFusion) {
                return .fusionBoundary
            }
            if profile.requiresCompletedGPUWorkBeforeReadback,
               currentNodeIndices.last == graph.nodes.indices.last,
               diagnostics.isEmpty == false {
                return .readbackReady
            }
            return nil
        }

        func flushStage() {
            guard currentNodeIndices.isEmpty == false else { return }
            let stageNodes = currentNodeIndices.map { graph.nodes[$0] }
            let diagnostics = currentNodeIndices.compactMap { index in
                nodeDiagnostics.indices.contains(index) ? nodeDiagnostics[index] : nil
            }
            let inputSize = diagnostics.first?.inputSize ?? C7Size(width: 0, height: 0)
            let outputSize = diagnostics.last?.outputSize ?? inputSize
            let kinds = stageNodes.map(\.kind)
            let mergeClasses = Set(stageNodes.compactMap(mergeClass(for:)))
            let temporary = stageNodes.reduce((bytes: 0, count: 0)) { sum, node in
                let requirement = (node.filter as? TemporaryTextureRequirementProviding)?.temporaryTextureRequirement(inputSize: inputSize) ?? (0, 0)
                return (sum.bytes + requirement.0, sum.count + requirement.1)
            }
            stages.append(
                RenderStage(
                    index: stages.count,
                    stageKind: stageKind(for: kinds),
                    mergeClass: mergeClasses.count == 1 ? mergeClasses.first : nil,
                    nodeIndices: currentNodeIndices,
                    kinds: kinds,
                    filterCount: stageNodes.reduce(0) { count, node in
                        count + ((node.filter as? FusedKernelProtocol)?.fusedOperationCount ?? (node.filter == nil ? 0 : 1))
                    },
                    pixelContracts: stageNodes.compactMap { $0.filter?.kernelPixelContract },
                    breaksFusion: stageNodes.contains(where: \.breaksFusion),
                    inputSize: inputSize,
                    outputSize: outputSize,
                    boundaryReason: boundaryReason(for: stageNodes, diagnostics: diagnostics),
                    containsReadbackBoundary: profile.requiresCompletedGPUWorkBeforeReadback && currentNodeIndices.last == graph.nodes.indices.last,
                    createsDestinationTexture: stageNodes.contains { node in
                        guard let filter = node.filter else { return false }
                        return filter.kernelDescriptor(inputSize: node.outputSize).resources.requiresDestinationTexture
                    },
                    containsLocalEffectComposite: stageNodes.contains(where: { $0.filter is MaskRegionBlend }),
                    containsTransitionKernel: stageNodes.contains(where: { $0.filter is TransitionKernel || $0.filter is BuiltinTransitionKernel }),
                    containsDerivativeResize: diagnostics.contains(where: { $0.name == "DerivativeResize" }),
                    temporaryTextureBytes: temporary.bytes,
                    temporaryTextureCount: temporary.count
                )
            )
            currentNodeIndices.removeAll(keepingCapacity: true)
        }

        func canMerge(_ current: RenderNode, _ next: RenderNode) -> Bool {
            guard let currentClass = mergeClass(for: current), let nextClass = mergeClass(for: next) else {
                return false
            }
            return currentClass == nextClass
        }

        for index in graph.nodes.indices {
            let node = graph.nodes[index]
            let previousNode = currentNodeIndices.last.flatMap { graph.nodes[$0] }
            let previousBreaksFusion = previousNode?.breaksFusion ?? false
            let kindMismatch = previousNode.map { canMerge($0, node) == false } ?? false
            let startsNewStage = currentNodeIndices.isEmpty == false && (previousBreaksFusion || node.breaksFusion || kindMismatch)
            if startsNewStage {
                flushStage()
            }
            currentNodeIndices.append(index)
            if node.breaksFusion || node.kind == .boundary {
                flushStage()
            }
        }

        flushStage()
        return stages
    }
}

private extension RenderPlanDiagnostics {
    static func makeGraphFingerprint(nodes: [RenderNodeDiagnostic], stages: [RenderStage], compilationSource: RenderCompilationSource) -> String {
        let nodePart = nodes
            .map { "\($0.index):\($0.name):\($0.kind.rawValue):\($0.outputSize.width)x\($0.outputSize.height)" }
            .joined(separator: "|")
        let stagePart = stages
            .map { stage in
                "s\(stage.index):\(stage.stageKind.rawValue):\(stage.nodeIndices.map(String.init).joined(separator: ",")):\(stage.outputSize.width)x\(stage.outputSize.height)"
            }
            .joined(separator: "|")
        return "source=\(compilationSource.rawValue)#nodes[\(nodePart)]#stages[\(stagePart)]"
    }
}

enum GraphCompiler {
    static func compile(filters: [C7FilterProtocol],
                        inputSize: C7Size,
                        profile: RenderProfile = .stablePreview,
                        derivative: ImageDerivativeSpec? = nil,
                        compilationSource: RenderCompilationSource = .filtersPrimitive,
                        outputContract: RenderOutputContract = .preserveInput,
                        imageCachePolicy: ImageCachePolicy = .transient,
                        samplerDescriptor: ImageSamplerDescriptor = .default,
                        samplerExecutionCoverage: SamplerExecutionCoverage? = nil,
                        sourceDescriptor: ImageSourceDescriptor? = nil,
                        auxiliaryInputDescriptor: ImageSourceDescriptor? = nil,
                        imageGraph: ImageGraph? = nil,
                        graphOptimizationDecisions: [String] = [],
                        preparationCost: (bytes: Int, count: Int) = (0, 0)) -> RenderPlan {
        var currentSize = inputSize
        var nodeDiagnostics: [RenderNodeDiagnostic] = []
        var inferredOutputContract = RenderOutputContract.preserveInput
        var writtenFormat: PixelFormatContract?
        let nodes = filters.enumerated().map { index, filter -> RenderNode in
            let input = currentSize
            let outputSize = filter.resize(input: currentSize)
            let descriptor = filter.kernelDescriptor(inputSize: input)
            inferredOutputContract = resolveOutputContract(descriptor.outputContract, preserving: inferredOutputContract)
            if let format = descriptor.outputContract.pixelFormat.metalPixelFormat {
                writtenFormat = PixelFormatContract(pixelFormat: format, preservesInput: false)
            }
            let resizes = outputSize.width != currentSize.width || outputSize.height != currentSize.height
            currentSize = outputSize
            let kind = nodeKind(for: filter)
            let breaksFusion = resizes || kind == .combination || kind == .metalCommand
            nodeDiagnostics.append(
                RenderNodeDiagnostic(
                    index: index,
                    name: nodeName(for: filter),
                    kind: kind,
                    inputSize: input,
                    outputSize: outputSize,
                    breaksFusion: breaksFusion,
                    parameterSummary: parameterSummary(for: filter),
                    writtenPixelFormat: writtenFormat
                )
            )
            return RenderNode(
                kind: kind,
                filter: filter,
                boundary: nil,
                outputSize: outputSize,
                breaksFusion: breaksFusion
            )
        }
        let resolvedOutputContract: RenderOutputContract
        if outputContract == .preserveInput {
            resolvedOutputContract = inferredOutputContract
        } else {
            resolvedOutputContract = outputContract
        }
        let resolvedDerivative = derivative ?? profile.defaultDerivativeSpec
        let derivativeOutputSize = resolvedDerivative.resolvedOutputSize(for: currentSize)
        let finalNodes: [RenderNode]
        if derivativeOutputSize != currentSize {
            nodeDiagnostics.append(
                RenderNodeDiagnostic(
                    index: nodeDiagnostics.count,
                    name: "DerivativeResize",
                    kind: .compute,
                    inputSize: currentSize,
                    outputSize: derivativeOutputSize,
                    breaksFusion: true,
                    parameterSummary: [
                        "derivative": resolvedDerivative.name,
                        "policy": resolvedDerivative.outputSizePolicy.fingerprint,
                    ],
                    writtenPixelFormat: writtenFormat
                )
            )
            finalNodes = nodes + [
                RenderNode(
                    kind: .compute,
                    filter: nil,
                    boundary: nil,
                    outputSize: derivativeOutputSize,
                    breaksFusion: true
                )
            ]
            currentSize = derivativeOutputSize
        } else {
            finalNodes = nodes
        }
        if profile.enablesDoubleBuffer, nodes.count > 2 {
            let plainLayers = compilationSource == .layerComposite && preparationCost.count == 0
                && filters.allSatisfy { $0 is LayerComposite }
            if plainLayers || compilationSource == .nodeGraph || compilationSource == .filtersPrimitive {
                markPairedTargets(nodes: nodes, hasDerivative: finalNodes.count != nodes.count, diagnostics: &nodeDiagnostics)
            }
        }
        return RenderPlan(
            graph: RenderPlanGraph(graph: RenderGraph(nodes: finalNodes), nodeDiagnostics: nodeDiagnostics,
                                   profile: profile, preparationCost: preparationCost),
            profile: profile,
            derivative: resolvedDerivative,
            inputSize: inputSize,
            outputSize: currentSize,
            nodeDiagnostics: nodeDiagnostics,
            compilationSource: compilationSource,
            outputContract: resolvedOutputContract,
            imageCachePolicy: imageCachePolicy,
            samplerDescriptor: samplerDescriptor,
            samplerExecutionCoverage: samplerExecutionCoverage
            ?? SamplerExecutionAdapter.coverage(for: filters, samplerDescriptor: samplerDescriptor),
            sourceDescriptor: sourceDescriptor,
            auxiliaryInputDescriptor: auxiliaryInputDescriptor,
            imageGraph: imageGraph,
            graphOptimizationDecisions: graphOptimizationDecisions
        )
    }

    /// 每个连续区间的末两次写入才各计一张物理纹理。缩放、专用目标和自定义命令均隔开区间。
    private static func markPairedTargets(
        nodes: [RenderNode], hasDerivative: Bool, diagnostics: inout [RenderNodeDiagnostic]
    ) {
        // 整链双缓冲可以预先合并 renderTarget 用途。分段路径沿用每步的真实描述符，不能跨用途复用。
        if !hasDerivative, nodes.allSatisfy({ node in
            guard !node.breaksFusion, let filter = node.filter else { return false }
            return RenderExecutionCompiler.supportsPairedTarget(filter)
        }) {
            for index in 0..<(nodes.count - 2) { diagnostics[index].sharesLaterTarget = true }
            return
        }
        var length = 0
        var lastKind: RenderNodeKind?
        for (index, node) in nodes.enumerated() {
            guard !node.breaksFusion, node.kind == .compute || node.kind == .render,
                  let filter = node.filter, filter.otherInputTextures.isEmpty,
                  RenderExecutionCompiler.supportsPairedTarget(filter) else {
                length = 0
                continue
            }
            length = lastKind == node.kind ? length + 1 : 1
            lastKind = node.kind
            if length > 2 { diagnostics[index - 2].sharesLaterTarget = true }
        }
    }

    private static func nodeKind(for filter: C7FilterProtocol) -> RenderNodeKind {
        if filter is C7FilterPipelineProtocol {
            return .combination
        }
        switch filter.resolvedModifierDescription {
        case .compute:
            return .compute
        case .render:
            return .render
        case .blit:
            return .blit
        case .mps:
            return .mps
        case .metalCommand:
            return .metalCommand
        }
    }

    static func resolveOutputContract(_ declared: RenderOutputContract, preserving previous: RenderOutputContract) -> RenderOutputContract {
        guard declared != .preserveInput else { return previous }
        return RenderOutputContract(
            inputAlphaExpectation: declared.inputAlphaExpectation == .preserveInput ? previous.inputAlphaExpectation : declared.inputAlphaExpectation,
            alpha: declared.alpha == .preserveInput ? previous.alpha : declared.alpha,
            colorSpace: declared.colorSpace.preservesInput ? previous.colorSpace : declared.colorSpace,
            pixelFormat: declared.pixelFormat.preservesInput ? previous.pixelFormat : declared.pixelFormat,
            additionalAttachments: declared.secondaryAttachments.isEmpty ? previous.secondaryAttachments : declared.secondaryAttachments,
            colorTransferPolicy: declared.colorTransferPolicy == .automatic ? previous.colorTransferPolicy : declared.colorTransferPolicy,
            toneMappingPolicy: declared.toneMappingPolicy == .preserveInput ? previous.toneMappingPolicy : declared.toneMappingPolicy,
            pixelFormatFallbackPolicy: declared.pixelFormatFallbackPolicy == .preserveInput ? previous.pixelFormatFallbackPolicy : declared.pixelFormatFallbackPolicy,
            quantization: declared.quantization == .automatic ? previous.quantization : declared.quantization,
            allowsLossyConversion: previous.allowsLossyConversion || declared.allowsLossyConversion,
            preservesOrientation: previous.preservesOrientation && declared.preservesOrientation
        )
    }

    private static func nodeName(for filter: C7FilterProtocol) -> String {
        let typeName = String(describing: Swift.type(of: filter))
        let modifierName = filter.resolvedModifierDescription.name
        return modifierName.isEmpty ? typeName : "\(typeName).\(modifierName)"
    }

    fileprivate static func parameterSummary(for filter: C7FilterProtocol) -> [String: String] {
        if let layer = filter as? LayerComposite, let identity = layer.kernelConfigurationIdentity {
            return [
                "layer": identity, "normalizedFrame": String(describing: layer.normalizedFrame),
                "contentRegion": String(describing: layer.contentRegion), "opacity": String(layer.opacity),
                "blendMode": String(describing: layer.blendMode), "cornerRadius": String(layer.cornerRadius),
                "cornerCurve": String(describing: layer.cornerCurve), "tintColor": String(describing: layer.tintColor)
            ]
        }
        var summary = filter.parameterDescription
            .mapValues { value in
                if filter is C7Blend, let texture = value as? MTLTexture {
                    return RenderExecutionCompiler.texturePlanningFingerprint(texture)
                }
                return String(describing: value)
            }
            .sorted { $0.key < $1.key }
            .reduce(into: [String: String]()) { partialResult, pair in
                partialResult[pair.key] = pair.value
            }
        let metalCommandFilter = filter as? C7MetalCommandEncodingProtocol
        if let metalCommandFilter {
            summary["metalCommandRequiredCapabilities"] = metalCommandFilter.requiredMetalCapabilities.map(\.rawValue).joined(separator: ",")
        }
        let destinationContract = filter.destinationTextureContract
        if metalCommandFilter != nil || destinationContract != FilterDestinationTextureContract() {
            summary["destinationTextureAliasingPolicy"] = destinationContract.aliasingPolicy.rawValue
            summary["destinationTextureUsage"] = String(destinationContract.usage.rawValue)
        }
        return summary
    }
}
