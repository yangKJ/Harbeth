// 由 Condy 创建于 2026/12/10。

import Metal
import QuartzCore
import simd
import XCTest
@testable import Harbeth

final class RenderOutputContractRegressionTests: XCTestCase {
    func testMovedAndResizedLayerMatchesColdResult() throws {
        let context = HarbethContext.shared
        context.resetCaches()
        defer { context.resetCaches() }
        let base = try texture([0, 0, 0, 255], width: 4)
        let layer = try texture([255, 0, 0, 255])
        let source = ImageNode.texture(base)

        func node(_ x: CGFloat, width: CGFloat) throws -> ImageNode {
            let filter = try RenderLayerComposite(
                layerTexture: layer, normalizedFrame: CGRect(x: x, y: 0, width: width, height: 1)
            )
            return source.applying(filter).withCachePolicy(.persistent)
        }

        let left = try node(0, width: 0.5)
        let right = try node(0.5, width: 0.5)
        let narrow = try node(0.5, width: 0.25)
        XCTAssertNotEqual(left.resolutionFingerprint(), right.resolutionFingerprint())
        XCTAssertNotEqual(right.resolutionFingerprint(), narrow.resolutionFingerprint())
        let leftPixels = try rawPixels(left.makeTexture())
        let rightPixels = try rawPixels(right.makeTexture())
        let narrowPixels = try rawPixels(narrow.makeTexture())
        XCTAssertEqual([leftPixels[0], leftPixels[4], leftPixels[8], leftPixels[12]], [255, 255, 0, 0])
        XCTAssertEqual([rightPixels[0], rightPixels[4], rightPixels[8], rightPixels[12]], [0, 0, 255, 255])
        XCTAssertEqual([narrowPixels[0], narrowPixels[4], narrowPixels[8], narrowPixels[12]], [0, 0, 255, 0])
        context.resetCaches()
        XCTAssertEqual(rightPixels, try rawPixels(right.makeTexture()))
        XCTAssertEqual(narrowPixels, try rawPixels(narrow.makeTexture()))
    }

    func testRenderLayerAppliesInputAlphaContractExactlyOnce() throws {
        let layer = try RenderLayerComposite(layerTexture: texture([0, 0, 0, 0]))
        let cases: [(AlphaType, [UInt8], [UInt8])] = [
            (.nonPremultiplied, [255, 0, 0, 128], [128, 0, 0, 128]),
            (.premultiplied, [128, 0, 0, 128], [128, 0, 0, 128]),
            (.alphaIsOne, [255, 0, 0, 255], [255, 0, 0, 255]),
        ]
        for (alpha, input, expected) in cases {
            let frame = RenderedFrame(texture: try texture(input), alphaType: alpha,
                                      profile: .stablePreview, generation: 0, identifier: UUID().uuidString)
            let result = try ImageNode.source(.renderedFrame(frame)).applying(layer).makeFrame()
            XCTAssertEqual(try rawPixels(result.texture), expected)
            XCTAssertEqual(result.alphaType, .premultiplied)
        }
    }

    func testRenderDescriptorAndCachedPlanUseDeclaredContract() throws {
        let context = HarbethContext.shared
        context.removeAllRenderPlans()
        defer { context.removeAllRenderPlans() }
        let source = try texture([0, 0, 0, 255])
        let a = RenderOutputProbe(renderOutputContract: .preserveInput)
        let declared = RenderOutputContract(
            pixelFormat: .rgba16Float,
            additionalAttachments: [.luminance(index: 1, pixelFormat: .rgba8Unorm)],
            toneMappingPolicy: .toneMapToSDR,
            quantization: .disabled
        )
        let b = RenderOutputProbe(renderOutputContract: declared)
        XCTAssertEqual(b.kernelDescriptor().outputContract, declared)
        XCTAssertNotEqual(a.recipeDescriptor.fingerprint, b.recipeDescriptor.fingerprint)
        _ = HarbethIO(element: source, filter: a).makeRenderProgram(input: source)
        let next = HarbethIO(element: source, filter: b)
        let cold = next.makeRenderProgram(input: source)
        let warm = next.makeRenderProgram(input: source)
        XCTAssertFalse(cold.reusedCachedPlan)
        XCTAssertTrue(warm.reusedCachedPlan)
        XCTAssertEqual(cold.diagnostics.outputContract, declared)
        XCTAssertEqual(warm.diagnostics.outputContract, declared)
        let rendered = try XCTUnwrap(ImageNode.texture(source).applying(b).makeAttachmentSet())
        XCTAssertEqual(rendered.outputContract, declared)
        XCTAssertEqual(rendered.primary?.pixelFormat, .rgba16Float)
        XCTAssertEqual(rendered.attachment(index: 1)?.pixelFormat, .rgba8Unorm)
    }

    func testPrewarmRespectsFormatChangeBeforeFinalResize() throws {
        let source = try texture([128, 0, 0, 255], width: 64)
        let probe = RenderOutputProbe(renderOutputContract: .init(pixelFormat: .rgba16Float), fragment: "basicFragment")
        let derivative = ImageDerivativeSpec(
            name: "small", renderIntent: .delivery, sourceTier: .thumbnail,
            semantic: RenderProfile.stablePreview.defaultDerivativeSpec.semantic,
            outputSizePolicy: .exact(C7Size(width: 23, height: 1))
        )
        let io = HarbethIO(element: source, filters: [probe, C7Flip(horizontal: true)])
        let program = io.makeRenderProgram(input: source, derivative: derivative, sourceDescriptor: ImageSource.texture(source).descriptor)
        let reservations = program.diagnostics.optimizationPlan.prewarmReservations
        XCTAssertEqual(reservations.flatMap(\.stageIndices).count, 3)
        XCTAssertTrue(reservations.allSatisfy { $0.pixelFormat.metalPixelFormat == .rgba16Float })
        let pool = HarbethContext.shared.texturePool
        pool.purgeAllTexturesSync()
        defer { pool.purgeAllTexturesSync() }
        io.prepareTextureLifecycle(for: program, inputPixelFormat: source.pixelFormat)
        XCTAssertNotNil(pool.dequeueExactTexture(width: 23, height: 1, pixelFormat: .rgba16Float))
        XCTAssertNil(pool.dequeueExactTexture(width: 23, height: 1, pixelFormat: .rgba8Unorm))
    }

    func testSingleTextureOutputUsesRenderPixelFormat() throws {
        let source = try texture([128, 0, 0, 255])
        let probe = RenderOutputProbe(renderOutputContract: .init(pixelFormat: .rgba16Float), fragment: "basicFragment")
        let result = try HarbethIO(element: source, filter: probe).output()
        XCTAssertEqual(result.pixelFormat, .rgba16Float)
    }

    func testQuadAnd3DUniformsHaveDistinctRecipeIdentity() {
        let quad = RenderQuadTransform(quad: .identity, viewportMode: .original)
        var changed = quad
        changed.quad.topLeft.x = 0.125
        XCTAssertNotEqual(quad.recipeDescriptor.fingerprint, changed.recipeDescriptor.fingerprint)
        changed = quad
        changed.samplingMode = .nearest
        XCTAssertNotEqual(quad.recipeDescriptor.fingerprint, changed.recipeDescriptor.fingerprint)

        let rectified = RenderQuadRectifyTransform(sourceQuad: .identity)
        var alteredRectification = rectified
        alteredRectification.sourceQuad.bottomRight.x = 0.875
        XCTAssertNotEqual(rectified.recipeDescriptor.fingerprint, alteredRectification.recipeDescriptor.fingerprint)

        let region = CGRect(x: 0, y: 0, width: 16, height: 16)
        var translated = matrix_identity_float3x3
        translated.columns.2.x = 1
        let normalRegion = RenderQuadTransform(sourceRegion: region, outputRegion: region,
                                               inverseHomography: matrix_identity_float3x3, outputSize: region.size)
        let movedRegion = RenderQuadTransform(sourceRegion: region, outputRegion: region,
                                              inverseHomography: translated, outputSize: region.size)
        XCTAssertNotEqual(normalRegion.recipeDescriptor.fingerprint, movedRegion.recipeDescriptor.fingerprint)

        let plain = RenderTransform3D()
        let shifted = RenderTransform3D(transform: CATransform3DMakeTranslation(1, 0, 0))
        XCTAssertNotEqual(plain.recipeDescriptor.fingerprint, shifted.recipeDescriptor.fingerprint)
    }

    private func texture(_ pixel: [UInt8], width: Int = 1) throws -> MTLTexture {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm, width: width, height: 1, mipmapped: false
        )
        descriptor.usage = [.shaderRead, .shaderWrite, .renderTarget]
        descriptor.storageMode = .shared
        let texture = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        let bytes = Array(repeating: pixel, count: width).flatMap { $0 }
        texture.replace(region: MTLRegionMake2D(0, 0, width, 1), mipmapLevel: 0, withBytes: bytes, bytesPerRow: width * 4)
        return texture
    }

    private func rawPixels(_ texture: MTLTexture) throws -> [UInt8] {
        Array(try XCTUnwrap(texture.c7.rawBytes(maximumBytes: texture.width * 4)))
    }
}

private struct RenderOutputProbe: RenderProtocol {
    let renderOutputContract: RenderOutputContract
    let fragment: String
    var renderSamplerConsumption: RenderSamplerConsumption { .runtimeBound }
    var modifier: ModifierEnum { .render(vertex: "basicVertex", fragment: fragment) }

    init(renderOutputContract: RenderOutputContract, fragment: String = "dualOutputLuminanceFragment") {
        self.renderOutputContract = renderOutputContract
        self.fragment = fragment
    }
}
