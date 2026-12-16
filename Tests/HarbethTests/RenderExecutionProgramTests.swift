import Metal
import XCTest
@testable import Harbeth

final class RenderExecutionProgramTests: XCTestCase {
    override func setUp() {
        super.setUp()
        HarbethContext.shared.removeAllRenderPlans()
    }

    override func tearDown() {
        HarbethContext.shared.removeAllRenderPlans()
        super.tearDown()
    }

    func testProgramFreezesFusionAndDiagnosticsFromTheSameFilterChain() {
        let program = RenderExecutionCompiler.compile(
            filters: [
                C7Brightness(brightness: 0.1),
                C7Contrast(contrast: 1.1),
                C7Saturation(saturation: 0.9),
            ],
            inputSize: C7Size(width: 8, height: 6),
            profile: .stablePreview
        )

        XCTAssertEqual(program.filters.count, 1)
        XCTAssertEqual((program.filters.first as? C7FusedPointOperations)?.fusedOperationCount, 3)
        XCTAssertEqual(program.plan.graph.nodes.count, 1)
        XCTAssertEqual(program.diagnostics.nodes.count, 1)
        XCTAssertTrue(program.fingerprint.contains(program.diagnostics.graphFingerprint))
    }

    func testProgramCarriesPartialSamplerResolutionIntoExecutionAndDiagnostics() {
        let descriptor = ImageSamplerDescriptor(
            minFilter: .nearest,
            magFilter: .linear,
            sAddressMode: .repeat,
            tAddressMode: .repeat
        )
        let program = RenderExecutionCompiler.compile(
            filters: [C7Rotate(angle: 10)],
            inputSize: C7Size(width: 8, height: 6),
            samplerDescriptor: descriptor
        )
        let adapted = program.filters.first as? C7Rotate

        XCTAssertEqual(adapted?.samplingMode, .adaptive)
        XCTAssertEqual(adapted?.edgeMode, .repeat)
        XCTAssertEqual(program.diagnostics.samplerExecutionCoverage.mode, .partial)
        XCTAssertEqual(program.diagnostics.samplerExecutionCoverage.coveredFilterTypes, ["C7Rotate"])
        XCTAssertEqual(program.diagnostics.samplerExecutionCoverage.metadataOnlyFilterTypes, ["C7Rotate"])
    }

    func testProgramExpandsStageLifecycleIntoExecutableStepLiveness() {
        let program = RenderExecutionCompiler.compile(
            filters: [RenderGrayscale(), RenderSepia()],
            inputSize: C7Size(width: 8, height: 6),
            profile: .stablePreview
        )

        XCTAssertEqual(program.plan.optimizedStages.count, 1)
        XCTAssertEqual(program.steps.count, 2)
        XCTAssertEqual(program.steps.map(\.stageIndex), [0, 0])
        XCTAssertEqual(program.steps.map(\.lifecycleAction), [.reuseTransient, .allocatePersistentOutput])
    }

    func testProgramMaterializesDerivativeResizeAsExecutableStep() throws {
        let derivative = ImageDerivativeSpec(
            name: "execution-program-thumbnail",
            renderIntent: .delivery,
            sourceTier: .thumbnail,
            semantic: RenderProfile.stablePreview.defaultDerivativeSpec.semantic,
            outputSizePolicy: .maxPixelSize(4)
        )
        let texture = try makeTexture()
        let io = HarbethIO<MTLTexture>(
            element: texture,
            filters: [C7Brightness(brightness: 0.1)]
        ).configured(for: .stablePreview)
        let program = io.makeRenderProgram(input: texture, derivative: derivative)
        let output = try io.executeRenderProgram(input: texture, program: program)

        XCTAssertTrue(program.diagnostics.containsDerivativeResize)
        XCTAssertEqual(program.steps.count, 2)
        XCTAssertTrue(program.steps.last?.filter is C7Resize)
        let derivativeStep = try XCTUnwrap(program.steps.last)
        let derivativeLifecycle = try XCTUnwrap(
            program.diagnostics.optimizationPlan.lifecycleDecisions.first(where: {
                $0.stageIndex == derivativeStep.stageIndex
            })
        )
        XCTAssertEqual(derivativeStep.lifecycleAction, derivativeLifecycle.action)
        XCTAssertEqual(output.width, 4)
        XCTAssertEqual(output.height, 3)
    }

    func testMixedStagesPreserveStepOrderSizesAndLifecycle() {
        let filters: [C7FilterProtocol] = [
            C7Flip(horizontal: true),
            RenderGrayscale(),
            RenderSepia(),
            C7Resize(width: 6, height: 4),
            C7Brightness(brightness: 0.1)
        ]
        let derivative = ImageDerivativeSpec(
            name: "mixed-stage-thumbnail",
            renderIntent: .delivery,
            sourceTier: .thumbnail,
            semantic: RenderProfile.stablePreview.defaultDerivativeSpec.semantic,
            outputSizePolicy: .maxPixelSize(3)
        )
        for _ in 0..<2 {
            let program = RenderExecutionCompiler.compile(
                filters: filters,
                inputSize: C7Size(width: 8, height: 6),
                derivative: derivative,
                planCacheKey: "mixed-stage-lifecycle"
            )
            XCTAssertEqual(program.steps.map(\.nodeIndex), [0, 1, 2, 3, 4, 5])
            XCTAssertEqual(program.steps.map(\.stageIndex), [0, 1, 1, 2, 3, 4])
            XCTAssertEqual(program.steps.map(\.outputSize), [
                C7Size(width: 8, height: 6), C7Size(width: 8, height: 6),
                C7Size(width: 8, height: 6), C7Size(width: 6, height: 4),
                C7Size(width: 6, height: 4), C7Size(width: 3, height: 2)
            ])
            XCTAssertEqual(program.steps.map(\.filter.modifier),
                           (filters + [C7Resize(width: 3, height: 2)]).map(\.modifier))
            XCTAssertEqual(program.steps[1].lifecycleAction, .reuseTransient)
            XCTAssertEqual(program.steps.last?.lifecycleAction, .allocatePersistentOutput)
            for step in program.steps where step.nodeIndex != 1 {
                XCTAssertEqual(step.lifecycleAction, program.diagnostics.optimizationPlan.lifecycleDecisions
                    .first(where: { $0.stageIndex == step.stageIndex })?.action)
            }
        }
    }

    func testExecutorRejectsProgramFromDifferentFilterChain() throws {
        let texture = try makeTexture()
        let sourceIO = HarbethIO<MTLTexture>(
            element: texture,
            filters: [C7Brightness(brightness: 0.1)]
        ).configured(for: .stablePreview)
        let differentIO = HarbethIO<MTLTexture>(
            element: texture,
            filters: [C7Contrast(contrast: 1.1)]
        ).configured(for: .stablePreview)
        let program = sourceIO.makeRenderProgram(input: texture)

        XCTAssertThrowsError(try differentIO.executeRenderProgram(input: texture, program: program))
    }

    func testHarbethIOAndImageNodeUseTheSamePointwiseLowering() throws {
        let texture = try makeTexture()
        let filters: [C7FilterProtocol] = [
            C7Brightness(brightness: 0.1),
            C7Contrast(contrast: 1.1),
        ]
        let ioProgram = HarbethIO<MTLTexture>(element: texture, filters: filters)
            .configured(for: .stablePreview)
            .makeRenderProgram(input: texture)
        let nodePlan = try ImageNode.source(.texture(texture))
            .applying(filters: filters)
            .makeRenderPlan(profile: .stablePreview)

        XCTAssertEqual(ioProgram.filters.count, 1)
        XCTAssertEqual(ioProgram.diagnostics.nodes.count, 1)
        XCTAssertEqual(nodePlan.diagnostics.nodes.count, 1)
        XCTAssertEqual(ioProgram.diagnostics.nodes.first?.name, nodePlan.diagnostics.nodes.first?.name)
    }

    func testRenderTaskUsesSuppliedProgramDiagnostics() throws {
        let texture = try makeTexture()
        let io = HarbethIO<MTLTexture>(
            element: texture,
            filters: [C7Brightness(brightness: 0.1), C7Contrast(contrast: 1.1)]
        ).configured(for: .stablePreview)
        let program = io.makeRenderProgram(input: texture)
        let task = try io.startCompiledRenderTextureTask(program: program)

        _ = try task.output()
        XCTAssertEqual(task.diagnostics?.graphFingerprint, program.diagnostics.graphFingerprint)
        XCTAssertEqual(task.diagnostics?.nodes.count, program.filters.count)
    }

    func testCachedPlanIsRejectedWhenUnfingerprintedStructureChanges() {
        let cacheKey = "structural-cache-guard"
        let first = RenderExecutionCompiler.compile(
            filters: [UnfingerprintedResizeFilter(outputWidth: 4)],
            inputSize: C7Size(width: 8, height: 6),
            planCacheKey: cacheKey
        )
        let second = RenderExecutionCompiler.compile(
            filters: [UnfingerprintedResizeFilter(outputWidth: 6)],
            inputSize: C7Size(width: 8, height: 6),
            planCacheKey: cacheKey
        )

        XCTAssertEqual(first.sourceFilterFingerprint, second.sourceFilterFingerprint)
        XCTAssertFalse(second.reusedCachedPlan)
        XCTAssertEqual(second.diagnostics.outputSize, C7Size(width: 6, height: 6))
        XCTAssertEqual(second.steps.first?.outputSize, C7Size(width: 6, height: 6))
    }

    func testDeferredFramesCarryTheirPreparedDiagnosticsFingerprint() throws {
        let texture = try makeTexture()
        let ioRequest = try HarbethIO<MTLTexture>(
            element: texture,
            filters: [C7Brightness(brightness: 0.1)]
        ).makeRenderRequest()
        let nodeRequest = try ImageNode.texture(texture)
            .applying(C7Brightness(brightness: 0.1))
            .makeRenderRequest()
        let recipeRequest = try ImageNode.texture(texture)
            .editing(EditRecipe())
            .makeRenderRequest()

        let ioFrame = try ioRequest.renderFrame()
        let nodeFrame = try nodeRequest.renderFrame()
        let recipeFrame = try recipeRequest.renderFrame()

        XCTAssertEqual(ioFrame.metadata["renderGraphFingerprint"], ioRequest.diagnostics.graphFingerprint)
        XCTAssertEqual(nodeFrame.metadata["renderGraphFingerprint"], nodeRequest.diagnostics.graphFingerprint)
        XCTAssertEqual(recipeFrame.metadata["renderGraphFingerprint"], recipeRequest.diagnostics.graphFingerprint)
        XCTAssertNotNil(ioFrame.metadata["renderExecutionFingerprint"])
        XCTAssertNotNil(nodeFrame.metadata["renderExecutionFingerprint"])
        XCTAssertNotNil(recipeFrame.metadata["renderExecutionFingerprint"])
    }

    func testCachedLayoutBindsCurrentInstancesAndInvalidatesMutatedParameters() throws {
        let firstFilter = MutableExecutionFilter()
        let first = RenderExecutionCompiler.compile(filters: [firstFilter], inputSize: C7Size(width: 8, height: 6), planCacheKey: "mutable-layout")
        let currentFilter = MutableExecutionFilter()
        let reused = RenderExecutionCompiler.compile(filters: [currentFilter], inputSize: C7Size(width: 8, height: 6), planCacheKey: "mutable-layout")
        XCTAssertTrue(reused.reusedCachedPlan)
        XCTAssertTrue((reused.steps.first?.filter as? MutableExecutionFilter) === currentFilter)
        firstFilter.brightness = 0.3
        let changed = RenderExecutionCompiler.compile(filters: [firstFilter], inputSize: C7Size(width: 8, height: 6), planCacheKey: "mutable-layout")
        XCTAssertFalse(changed.reusedCachedPlan)
        XCTAssertNotEqual(first.plan.graph.filterFingerprint, changed.plan.graph.filterFingerprint)
        XCTAssertEqual((changed.steps.first?.filter as? MutableExecutionFilter)?.brightness, 0.3)
    }

    func testReplacingInputReusesProgramAndInvalidatesChangedParameters() throws {
        let filter = MutableExecutionFilter()
        let first = try makeTexture()
        let second = try makeTexture()
        let io = HarbethIO(element: first, filters: [filter]).replacingInput(with: first)
        let original = io.makeRenderProgram(input: first)
        let next = io.replacingInput(with: second)
        let reused = next.makeRenderProgram(input: second)
        XCTAssertTrue(reused.reusedCachedPlan)
        XCTAssertEqual(original.fingerprint, reused.fingerprint)
        XCTAssertTrue(next.element === second)
        filter.brightness = 0.4
        let changed = next.makeRenderProgram(input: second)
        XCTAssertNotEqual(changed.sourceFilterFingerprint, original.sourceFilterFingerprint)
    }

    func testChangingOnlyPointValuesRebindsPixelsAndDiagnostics() throws {
        let texture = try NeighborhoodTestImage.make(width: 1, height: 1, values: [0.2, 0.3, 0.4, 1])
        func chain(_ value: Float) -> [C7FilterProtocol] {
            [C7Brightness(brightness: value), C7Contrast(contrast: 1.1)]
        }
        let first = HarbethIO(element: texture, filters: chain(0.1)).makeRenderProgram(input: texture)
        let second = HarbethIO(element: texture, filters: chain(0.3)).makeRenderProgram(input: texture)
        XCTAssertTrue(second.reusedCachedPlan)
        XCTAssertFalse(second.reusedBoundProgram)
        XCTAssertNotEqual(first.fingerprint, second.fingerprint)
        XCTAssertNotEqual(first.diagnostics.nodes, second.diagnostics.nodes)
        let a = ImageNode.texture(texture).applying(filters: chain(0.1))
        let b = ImageNode.texture(texture).applying(filters: chain(0.3))
        let initial = try a.makeDiagnostics()
        let count = HarbethContext.shared.renderPlanCacheCount()
        let rebound = try b.makeDiagnostics()
        XCTAssertEqual(HarbethContext.shared.renderPlanCacheCount(), count)
        XCTAssertNotEqual(initial.nodes, rebound.nodes)
        XCTAssertNotEqual(a.resolutionFingerprint(), b.resolutionFingerprint())
        let actual = try NeighborhoodTestImage.read(b.makeTexture())
        HarbethContext.shared.removeAllRenderPlans()
        XCTAssertEqual(try b.makeDiagnostics().nodes, rebound.nodes)
        XCTAssertEqual(try NeighborhoodTestImage.read(b.makeTexture()), actual)
        XCTAssertNotEqual(try NeighborhoodTestImage.read(a.makeTexture()), actual)
    }

    func testTextureFrameDeliveryCarriesFinalLease() async throws {
        let source = try makeTexture()
        let io = HarbethIO(element: source, filters: [C7Brightness(brightness: 0.1)])
        let frame: RenderedFrame = try await withCheckedThrowingContinuation { continuation in
            io.transmitFrame(outputColorSpace: .sRGB) { continuation.resume(with: $0.mapError { $0 as Error }) }
        }
        XCTAssertNotNil(frame.lease)
        XCTAssertFalse(frame.texture === source)
        XCTAssertEqual(frame.outputColorSpaceContract, .sRGB)
    }

    func testRegionalLanczosRejectsInvalidGeometry() throws {
        XCTAssertThrowsError(try MPSLanczosResize(width: 8, height: 8, sourceRect: CGRect(x: -1, y: 0, width: 4, height: 4)))
        let resize = try MPSLanczosResize(width: 4, height: 4, sourceRect: CGRect(x: 1, y: 1, width: 6, height: 4))
        XCTAssertEqual(resize.resize(input: C7Size(width: 8, height: 6)), C7Size(width: 4, height: 4))
        XCTAssertEqual(resize.factors.suffix(4), [1, 1, 6, 4])
    }

    private func makeTexture() throws -> MTLTexture {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device is unavailable.")
        }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: 8,
            height: 6,
            mipmapped: false
        )
        descriptor.usage = [.shaderRead, .shaderWrite, .renderTarget]
        guard let texture = device.makeTexture(descriptor: descriptor) else {
            throw XCTSkip("Could not create Metal texture.")
        }
        return texture
    }
}

private struct UnfingerprintedResizeFilter: C7FilterProtocol {
    let outputWidth: Int

    var modifier: ModifierEnum {
        .compute(kernel: "C7Brightness")
    }

    func resize(input size: C7Size) -> C7Size {
        C7Size(width: outputWidth, height: size.height)
    }
}

private final class MutableExecutionFilter: C7FilterProtocol {
    var brightness: Float = 0
    var modifier: ModifierEnum { .compute(kernel: "C7Brightness") }
    var factors: [Float] { [brightness] }
}
