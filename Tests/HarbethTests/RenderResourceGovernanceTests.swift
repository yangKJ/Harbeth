import XCTest
import Metal
@testable import Harbeth

final class RenderResourceGovernanceTests: XCTestCase {
    private func makeRequest() throws -> RenderRequest {
        guard MTLCreateSystemDefaultDevice() != nil else {
            throw XCTSkip("Metal device is unavailable.")
        }
        let texture = try TextureLoader.makeTexture(
            width: 16,
            height: 12,
            options: [.texturePixelFormat: MTLPixelFormat.rgba8Unorm],
            identifier: "RenderResourceGovernanceTests"
        )
        return try HarbethIO(element: texture, filters: [
            C7Brightness(brightness: 0.1),
            C7Contrast(contrast: 1.05)
        ]).makeRenderRequest(profile: .stablePreview)
    }

    func testEstimateComesFromTheCompiledOptimizationPlan() throws {
        let request = try makeRequest()
        let plan = request.diagnostics.optimizationPlan

        XCTAssertEqual(request.resourceEstimate.transientBytes, plan.estimatedTransientByteCount)
        XCTAssertEqual(request.resourceEstimate.persistentBytes, plan.estimatedPersistentByteCount)
        XCTAssertEqual(request.resourceEstimate.totalBytes, plan.estimatedTransientByteCount + plan.estimatedPersistentByteCount)
        XCTAssertEqual(request.resourceEstimate.stageCount, request.diagnostics.stageCount)
        XCTAssertTrue(request.resourceAdmission.isAccepted)
    }

    func testRejectedBudgetFailsBeforeTextureOrFrameExecution() throws {
        let request = try makeRequest().withResourceBudget(
            RenderResourceBudget(maximumStageCount: 0)
        )

        XCTAssertFalse(request.resourceAdmission.isAccepted)
        XCTAssertEqual(request.resourceAdmission.violations.map(\.limit), [.stageCount])

        XCTAssertThrowsError(try request.renderTexture()) { error in
            guard let harbethError = error as? HarbethError,
                  case .renderResourceBudgetExceeded(let admission) = harbethError else {
                return XCTFail("Expected HarbethError.renderResourceBudgetExceeded, got \(error).")
            }
            XCTAssertEqual(harbethError.harbethDiagnosticCode, "harbeth.render.resource_budget_exceeded")
            XCTAssertEqual(admission.violations.first?.maximum, 0)
        }
        XCTAssertThrowsError(try request.renderFrame())
    }

    func testAcceptedBudgetIsTracedIntoFrameMetadata() throws {
        let budget = RenderResourceBudget(
            maximumTotalBytes: Int.max,
            maximumTextureCount: Int.max,
            maximumStageCount: Int.max
        )
        let request = try makeRequest().withResourceBudget(budget)

        let frame = try request.renderFrame()

        XCTAssertEqual(frame.metadata["renderResourceBudget"], budget.fingerprint)
        XCTAssertEqual(frame.metadata["renderResourceEstimate"], request.resourceEstimate.fingerprint)
    }

    func testMeasuredRenderReportsAllocatorRequestsAndBytes() throws {
        let request = try makeRequest().withResourceBudget(
            RenderResourceBudget(maximumTotalBytes: Int.max)
        )

        let result = try request.renderFrameWithResourceReport()
        let observation = result.report.observation

        XCTAssertTrue(result.report.admission.isAccepted)
        XCTAssertGreaterThan(observation.textureRequestCount, 0)
        XCTAssertGreaterThan(observation.allocationCount + observation.reuseCount, 0)
        XCTAssertGreaterThan(observation.allocatedBytes + observation.reusedBytes, 0)
        XCTAssertEqual(result.output.metadata["renderResourceEstimate"], request.resourceEstimate.fingerprint)
    }

    func testRenderStageWithTwoStepsRequiresTransientTexture() throws {
        let texture = try TextureLoader.makeTexture(width: 16, height: 12,
            options: [.texturePixelFormat: MTLPixelFormat.rgba8Unorm], identifier: "RenderResourceGovernanceTests.twoSteps")
        let request = try HarbethIO(element: texture, filters: [RenderGrayscale(), RenderSepia()])
            .makeRenderRequest(profile: .stablePreview)

        XCTAssertEqual(request.diagnostics.stageCount, 1)
        XCTAssertGreaterThan(request.resourceEstimate.transientBytes, 0)
        let limited = request.withResourceBudget(.init(maximumTransientBytes: 0))
        XCTAssertFalse(limited.resourceAdmission.isAccepted)
    }

    func testFusedPointwiseBrightnessAndContrastNeedNoTemporaryTexture() throws {
        let texture = try TextureLoader.makeTexture(width: 16, height: 12,
            options: [.texturePixelFormat: MTLPixelFormat.rgba8Unorm], identifier: "RenderResourceGovernanceTests.fused")
        let request = try HarbethIO(element: texture, filters: [C7Brightness(brightness: 0.1), C7Contrast(contrast: 1.05)])
            .makeRenderRequest(profile: .stablePreview)

        XCTAssertEqual(request.diagnostics.stageCount, 1)
        XCTAssertEqual(request.resourceEstimate.transientBytes, 0)
        XCTAssertTrue(request.withResourceBudget(.init(maximumTransientBytes: 0)).resourceAdmission.isAccepted)
    }
    func testBudgetTracksStorageWidthAndPeakSurvivesReuse() throws {
        for (format, bytes) in [(MTLPixelFormat.r8Unorm, 1), (.r16Float, 2), (.rg16Float, 4),
                                (.rgba8Unorm, 4), (.rgba16Float, 8), (.rgba32Float, 16)] {
            let texture = try TextureLoader.makeTexture(width: 32, height: 24, options: [.texturePixelFormat: format])
            let request = try ImageNode.texture(texture).applying(filters: [RenderGrayscale(), RenderSepia()]).makeRenderRequest()
            XCTAssertEqual(request.resourceEstimate.transientBytes, 32 * 24 * bytes)
            XCTAssertEqual(request.resourceEstimate.persistentBytes, 32 * 24 * bytes)
        }
        let ledger = RenderResourceLedger()
        let a = try TextureLoader.makeTexture(width: 12, height: 12)
        let b = try TextureLoader.makeTexture(width: 16, height: 16)
        ledger.recordAllocation(texture: a, heapBacked: false)
        ledger.recordAllocation(texture: b, heapBacked: false)
        ledger.recordReturn(a)
        ledger.recordReuse(texture: a)
        XCTAssertEqual(ledger.snapshot().peakLiveTextureBytes, a.allocatedSize + b.allocatedSize)
        XCTAssertEqual(ledger.snapshot().reusedBytes, a.allocatedSize)
    }

    func testLayerPreparationAndBatchedResizeMatchSplitAndReuseTargets() throws {
        let base = try NeighborhoodTestImage(width: 32, height: 24, format: .rgba16Float, constant: 0.2).texture
        let top = try NeighborhoodTestImage(width: 32, height: 24, format: .rgba16Float).texture
        let layers = (0..<8).map { index in
            ImageLayer(content: .texture(top), opacity: Float(index + 1) / 10)
        }
        let derivative = ImageDerivativeSpec(
            name: "scaled", renderIntent: .delivery, sourceTier: .thumbnail,
            semantic: RenderProfile.stablePreview.defaultDerivativeSpec.semantic,
            outputSizePolicy: .exact(C7Size(width: 16, height: 12))
        )
        var split = base
        for layer in layers {
            split = try ImageNode.layerComposite(.init(background: .texture(split), layers: [layer])).makeTexture()
        }
        let reference = try ImageNode.texture(split).applying(C7Resize(width: 16, height: 12)).makeTexture()
        let recipe = LayerCompositeRecipe(background: .texture(base), layers: layers)
        let request = try ImageNode.layerComposite(recipe).makeRenderRequest(derivative: derivative)
        let context = HarbethContext.shared
        let enabled = context.enablePerformanceMonitor
        context.enablePerformanceMonitor = true
        defer { context.enablePerformanceMonitor = enabled }
        let before = context.performanceMonitor.gpuWorkSnapshot()
        let result = try request.renderTextureWithResourceReport()
        let after = context.performanceMonitor.gpuWorkSnapshot()
        XCTAssertEqual(try NeighborhoodTestImage.read(result.output), try NeighborhoodTestImage.read(reference))
        XCTAssertEqual(after.commandBufferCount - before.commandBufferCount, 1)
        XCTAssertEqual(result.report.observation.textureRequestCount, 3)
        XCTAssertEqual(request.resourceEstimate.textureCount, 3)
        XCTAssertEqual(request.resourceEstimate.transientBytes, 2 * 32 * 24 * 8)
        XCTAssertEqual(request.resourceEstimate.persistentBytes, 16 * 12 * 8)
        XCTAssertGreaterThan(try XCTUnwrap(result.report.observation.peakLiveTextureBytes), result.output.allocatedSize)
        var prepared = recipe
        prepared.layers[0].filters = [C7Brightness(brightness: 0.1)]
        let heavier = try ImageNode.layerComposite(prepared).makeRenderRequest(derivative: derivative)
        XCTAssertGreaterThan(heavier.resourceEstimate.transientBytes, request.resourceEstimate.transientBytes)
    }

    func testStablePreviewRotatesOnlyWithinEachSizeInterval() throws {
        let input = try NeighborhoodTestImage(width: 32, height: 24, format: .rgba16Float).texture
        let filters: [C7FilterProtocol] = [
            RenderGrayscale(), RenderSepia(), RenderGrayscale(), RenderSepia(),
            C7Resize(width: 16, height: 12),
            RenderGrayscale(), RenderSepia(), RenderGrayscale(), RenderSepia()
        ]
        let request = try ImageNode.texture(input).applying(filters: filters)
            .makeRenderRequest(profile: .stablePreview)
        XCTAssertEqual(request.resourceEstimate.textureCount, 5)
        let bytes = 2 * 32 * 24 * 8 + 3 * 16 * 12 * 8
        XCTAssertEqual(request.resourceEstimate.totalBytes, bytes)
        XCTAssertEqual(request.resourceEstimate.persistentBytes, 16 * 12 * 8)
        XCTAssertFalse(request.withResourceBudget(.init(maximumTotalBytes: bytes - 1)).resourceAdmission.isAccepted)
        XCTAssertTrue(request.withResourceBudget(.init(maximumTotalBytes: bytes, maximumTextureCount: 5)).resourceAdmission.isAccepted)
        let original = try NeighborhoodTestImage.read(input)
        let result = try request.renderTextureWithResourceReport()
        XCTAssertEqual(result.output.width, 16)
        XCTAssertEqual(result.output.height, 12)
        XCTAssertEqual(result.report.observation.textureRequestCount, 5)
        XCTAssertEqual(result.report.observation.allocationCount + result.report.observation.reuseCount, 5)

        var reference = input
        for filter in filters {
            reference = try ImageNode.texture(reference).applying(filter).makeTexture(profile: .stablePreview)
        }
        XCTAssertEqual(try NeighborhoodTestImage.read(result.output), try NeighborhoodTestImage.read(reference))
        let frame = try request.renderFrameWithResourceReport()
        XCTAssertEqual(frame.report.observation.textureRequestCount, 5)
        XCTAssertEqual(try NeighborhoodTestImage.read(frame.output.texture), try NeighborhoodTestImage.read(reference))
        XCTAssertEqual(try NeighborhoodTestImage.read(input), original)
    }

    func testInteractiveLatencyDoesNotRotateNineRenderTargets() throws {
        let input = try NeighborhoodTestImage(width: 32, height: 24, format: .rgba16Float).texture
        let filters: [C7FilterProtocol] = [
            RenderGrayscale(), RenderSepia(), RenderGrayscale(), RenderSepia(),
            RenderGrayscale(), RenderSepia(), RenderGrayscale(), RenderSepia(), RenderGrayscale()
        ]
        let request = try ImageNode.texture(input).applying(filters: filters)
            .makeRenderRequest(profile: .interactiveLatency)
        let result = try request.renderTextureWithResourceReport()
        XCTAssertEqual(result.report.observation.textureRequestCount, 9)
        XCTAssertEqual(request.resourceEstimate.textureCount, 9)
        XCTAssertEqual(result.output.width, 32)
        XCTAssertEqual(result.output.height, 24)
    }

    func testStablePreviewDerivativeResizeAddsOneFinalTarget() throws {
        let input = try NeighborhoodTestImage(width: 32, height: 24, format: .rgba16Float).texture
        let derivative = ImageDerivativeSpec(
            name: "governance-small", renderIntent: .delivery, sourceTier: .thumbnail,
            semantic: RenderProfile.stablePreview.defaultDerivativeSpec.semantic,
            outputSizePolicy: .exact(C7Size(width: 16, height: 12))
        )
        let request = try ImageNode.texture(input).applying(filters: [
            RenderGrayscale(), RenderSepia(), RenderGrayscale(), RenderSepia()
        ]).makeRenderRequest(profile: .stablePreview, derivative: derivative)
        XCTAssertEqual(request.diagnostics.nodes.filter { $0.name == "DerivativeResize" }.count, 1)
        XCTAssertEqual(request.resourceEstimate.textureCount, 3)
        let result = try request.renderFrameWithResourceReport()
        XCTAssertEqual(result.output.texture.width, 16)
        XCTAssertEqual(result.output.texture.height, 12)
        XCTAssertEqual(result.report.observation.textureRequestCount, 3)
        var reference = input
        let steps: [C7FilterProtocol] = [
            RenderGrayscale(), RenderSepia(), RenderGrayscale(), RenderSepia(), C7Resize(width: 16, height: 12)
        ]
        for filter in steps {
            reference = try HarbethIO(element: reference, filter: filter).output()
        }
        XCTAssertEqual(try NeighborhoodTestImage.read(result.output.texture), try NeighborhoodTestImage.read(reference))
    }

    func testPairIntervalsDoNotCrossDifferentDestinationUsage() throws {
        let input = try NeighborhoodTestImage(width: 32, height: 24, format: .rgba16Float).texture
        let filters: [C7FilterProtocol] = [
            C7Resize(width: 16, height: 12), C7Flip(horizontal: true), C7Flip(horizontal: false),
            RenderGrayscale(), RenderSepia(), RenderGrayscale()
        ]
        let request = try ImageNode.texture(input).applying(filters: filters).makeRenderRequest()
        let result = try request.renderFrameWithResourceReport()
        XCTAssertEqual(request.resourceEstimate.textureCount, 5)
        XCTAssertEqual(result.report.observation.textureRequestCount, 5)
        XCTAssertTrue(result.output.texture.usage.contains(.renderTarget))
        var reference = input
        for filter in filters { reference = try HarbethIO(element: reference, filter: filter).output() }
        XCTAssertEqual(try NeighborhoodTestImage.read(result.output.texture), try NeighborhoodTestImage.read(reference))
    }
}
