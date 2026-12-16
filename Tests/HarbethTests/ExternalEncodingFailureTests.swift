// 由 Condy 创建于 2026/11/17。异常后宿主仍可提交前缀，已编码表面必须保持独占。
import XCTest
import Metal
import CoreVideo
@testable import Harbeth

final class ExternalEncodingFailureTests: XCTestCase {
    func testFailureCannotRecycleOrOverwriteAnotherRequestsTextures() throws {
        let context = HarbethContext.shared
        let source = try pixel([0.25, 0, 0, 1]), blue = try pixel([0, 0, 0.75, 1])
        let queue = try XCTUnwrap(source.device.makeCommandQueue())
        for profile in [RenderProfile.stablePreview, .exportQuality] {
            for afterEncoding in [false, true] {
                context.texturePool.purgeAllTexturesSync()
                let command = try XCTUnwrap(queue.makeCommandBuffer())
                let node = ImageNode.texture(source).applying(filters: [C7Brightness(brightness: 0), EncodingFailure(afterEncoding: afterEncoding)])
                XCTAssertThrowsError(try node.encodeFrame(into: command, inputColorSpace: .sRGB, workingColorSpace: .sRGB, profile: profile))
                XCTAssertEqual(command.status, .notEnqueued)
                XCTAssertEqual(context.texturePoolStatistics.currentTextureCount, 0)
                let leases = try (0..<2).map { _ in try TextureLoader.makeTextureLease(width: 17, height: 13, options: [
                    .texturePixelFormat: MTLPixelFormat.rgba16Float, .textureUsage: C7Brightness().destinationTextureContract.usage
                ]) }
                let other = try XCTUnwrap(queue.makeCommandBuffer())
                for lease in leases { _ = try PipelineIdentityFilter().encode(commandBuffer: other, textures: [lease.texture, blue]) }
                complete(other)
                complete(command)
                for lease in leases {
                    XCTAssertEqual(Array(try NeighborhoodTestImage.read(lease.texture).prefix(4)), [0, 0, 0.75, 1])
                    lease.release()
                }
            }
        }
        context.texturePool.purgeAllTexturesSync()
    }

    func testSuccessfulFrameOwnsItsOutputBeyondGPUCompletion() throws {
        let context = HarbethContext.shared, source = try pixel([0.25, 0, 0, 1])
        context.texturePool.purgeAllTexturesSync()
        let command = try XCTUnwrap(source.device.makeCommandQueue()?.makeCommandBuffer())
        let frame = try ImageNode.texture(source).applying(C7Brightness(brightness: 0.1))
            .encodeFrame(into: command, inputColorSpace: .sRGB, workingColorSpace: .sRGB)
        complete(command)
        XCTAssertEqual(context.texturePoolStatistics.currentTextureCount, 0)
        XCTAssertEqual(try NeighborhoodTestImage.read(frame.texture)[0], 0.35, accuracy: 0.001)
        frame.lease?.release()
        XCTAssertEqual(context.texturePoolStatistics.currentTextureCount, 1)
        context.texturePool.purgeAllTexturesSync()
    }

    func testFailedUnsubmittedBufferReturnsProtectedLeasesOnDestruction() throws {
        let context = HarbethContext.shared, source = try pixel([0.25, 0, 0, 1])
        context.texturePool.purgeAllTexturesSync()
        try autoreleasepool {
            let command = try XCTUnwrap(source.device.makeCommandQueue()?.makeCommandBuffer())
            let node = ImageNode.texture(source).applying(filters: [C7Brightness(), EncodingFailure(afterEncoding: true)])
            XCTAssertThrowsError(try node.encodeFrame(into: command, inputColorSpace: .sRGB, workingColorSpace: .sRGB))
            XCTAssertEqual(context.texturePoolStatistics.currentTextureCount, 0)
        }
        XCTAssertEqual(context.texturePoolStatistics.currentTextureCount, 2)
        context.texturePool.purgeAllTexturesSync()
    }

    func testEncodeFrameWritesCompatibleBGRA8DestinationOnSameCommandBuffer() throws {
        let source = try pixel([0.25, 0.1, 0.75, 1])
        let queue = try XCTUnwrap(source.device.makeCommandQueue())
        let command = try XCTUnwrap(queue.makeCommandBuffer())
        let destination = try makeTexture(device: source.device, width: source.width, height: source.height, pixelFormat: .bgra8Unorm)
        let node = ImageNode.texture(source).applying(try C7TextureGeometry(width: source.width, height: source.height))
        let baseline = try node.encodeFrame(into: command, inputColorSpace: .sRGB, workingColorSpace: .sRGB, pixelFormat: .bgra8Unorm)
        let targeted = try node.encodeFrame(into: command, inputColorSpace: .sRGB, workingColorSpace: .sRGB, pixelFormat: .bgra8Unorm, destinationTexture: destination)
        XCTAssertTrue(targeted.texture === destination)
        complete(command)
        let count = source.width * source.height * 4
        XCTAssertNil(targeted.lease)
        XCTAssertEqual(try XCTUnwrap(baseline.texture.c7.rawBytes(maximumBytes: count)),
                       try XCTUnwrap(destination.c7.rawBytes(maximumBytes: count)))
        baseline.lease?.release()
        targeted.lease?.release()
    }

    func testGeometryWritesMappedPixelBufferWithoutIntermediateCopy() throws {
        let source = try pixel([0.25, 0.1, 0.75, 1])
        var buffer: CVPixelBuffer?
        let attributes = [kCVPixelBufferMetalCompatibilityKey: true, kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        XCTAssertEqual(CVPixelBufferCreate(nil, source.width, source.height, kCVPixelFormatType_32BGRA,
                                           attributes, &buffer), kCVReturnSuccess)
        let pixelBuffer = try XCTUnwrap(buffer)
        let mapped = try TextureLoader.resolveGPUTextureSource(with: pixelBuffer, usage: [.shaderRead, .shaderWrite])
        let command = try XCTUnwrap(source.device.makeCommandQueue()?.makeCommandBuffer())
        let node = ImageNode.texture(source).applying(try C7TextureGeometry(width: source.width, height: source.height))
        let frame = try node.encodeFrame(
            into: command, inputColorSpace: .sRGB, workingColorSpace: .sRGB,
            pixelFormat: .bgra8Unorm, destinationTexture: mapped.primaryTexture
        )
        XCTAssertTrue(frame.texture === mapped.primaryTexture)
        withExtendedLifetime(mapped.retainedOwners) { complete(command) }
        XCTAssertEqual(CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly), kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        let bytes = try XCTUnwrap(CVPixelBufferGetBaseAddress(pixelBuffer)).assumingMemoryBound(to: UInt8.self)
        for (index, expected) in [191, 26, 64, 255].enumerated() {
            XCTAssertLessThanOrEqual(abs(Int(bytes[index]) - expected), 1)
        }
    }

    func testEncodeFrameFallsBackForMismatchedOrAliasedDestination() throws {
        let source = try pixel([0.25, 0.1, 0.75, 1])
        let queue = try XCTUnwrap(source.device.makeCommandQueue())
        let command = try XCTUnwrap(queue.makeCommandBuffer())
        let node = ImageNode.texture(source).applying(try C7TextureGeometry(width: source.width, height: source.height))
        let wrongSize = try makeTexture(device: source.device, width: source.width - 1, height: source.height, pixelFormat: .bgra8Unorm)
        let wrongSizeFrame = try node.encodeFrame(into: command, inputColorSpace: .sRGB, workingColorSpace: .sRGB, pixelFormat: .bgra8Unorm, destinationTexture: wrongSize)
        XCTAssertFalse(wrongSizeFrame.texture === wrongSize)
        let aliasedFrame = try node.encodeFrame(into: command, inputColorSpace: .sRGB, workingColorSpace: .sRGB, pixelFormat: source.pixelFormat, destinationTexture: source)
        XCTAssertFalse(aliasedFrame.texture === source)
        let reference = try node.encodeFrame(into: command, inputColorSpace: .sRGB, workingColorSpace: .sRGB, pixelFormat: .bgra8Unorm)
        complete(command)
        let count = source.width * source.height * 4
        XCTAssertEqual(try XCTUnwrap(wrongSizeFrame.texture.c7.rawBytes(maximumBytes: count)),
                       try XCTUnwrap(reference.texture.c7.rawBytes(maximumBytes: count)))
        XCTAssertEqual(try NeighborhoodTestImage.read(aliasedFrame.texture), try NeighborhoodTestImage.read(source))
        wrongSizeFrame.lease?.release()
        aliasedFrame.lease?.release()
    }

    func testExternalEightLayerCompositeMatchesPreparedPathAndUsesTwoTargets() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let size = (width: 17, height: 13)
        let background = try NeighborhoodTestImage(width: size.width, height: size.height,
                                                    format: .rgba16Float).texture
        let mask = try NeighborhoodTestImage(width: size.width, height: size.height,
                                              format: .rgba16Float, constant: 0.75).texture
        let layers = try (0..<8).map { index -> ImageLayer in
            let texture = try NeighborhoodTestImage(width: size.width, height: size.height,
                                                     format: .rgba16Float).texture
            return ImageLayer(
                content: .texture(texture),
                normalizedFrame: CGRect(x: 0, y: 0, width: 1, height: 1),
                opacity: Float(0.35 + Double(index % 3) * 0.2),
                mask: index.isMultiple(of: 2) ? MaskDescriptor(texture: mask, component: .red) : nil
            )
        }
        let recipe = LayerCompositeRecipe(background: .texture(background), layers: layers)
        let expected = try ImageNode.layerComposite(recipe).makeTexture(
            profile: .stablePreview, derivative: recipe.derivative
        )
        let expectedBytes = try XCTUnwrap(expected.c7.rawBytes(maximumBytes: size.width * size.height * 8))
        let ledger = RenderResourceLedger()
        let command = try XCTUnwrap(device.makeCommandQueue()?.makeCommandBuffer())
        let frame = try RenderResourceObservationScope.withLedger(ledger) {
            try ImageNode.layerComposite(recipe).encodeFrame(
                into: command, inputColorSpace: .sRGB, workingColorSpace: .sRGB,
                pixelFormat: .rgba16Float, profile: .stablePreview, alphaType: .premultiplied,
                destinationTexture: nil
            )
        }
        complete(command)
        XCTAssertEqual(try XCTUnwrap(frame.texture.c7.rawBytes(maximumBytes: expectedBytes.count)), expectedBytes)
        XCTAssertNotNil(frame.lease)
        frame.lease?.release()
        let observation = ledger.snapshot()
        XCTAssertEqual(observation.textureRequestCount, 2)
        XCTAssertEqual(try XCTUnwrap(observation.peakLiveTextureBytes), frame.texture.allocatedSize * 2)
    }

    func testExternalEncodingTracksMultipleSegmentsAndMatchesStepwiseReference() throws {
        let source = try NeighborhoodTestImage(width: 17, height: 13, format: .rgba16Float).texture
        let filters: [C7FilterProtocol] = [
            RenderGrayscale(), RenderSepia(), RenderGrayscale(), RenderSepia(),
            C7Resize(width: 9, height: 7),
            RenderSepia(), RenderGrayscale(), RenderSepia(), RenderGrayscale()
        ]
        let node = ImageNode.texture(source).applying(filters: filters)
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let ledger = RenderResourceLedger()
        let command = try XCTUnwrap(device.makeCommandQueue()?.makeCommandBuffer())
        let frame = try RenderResourceObservationScope.withLedger(ledger) {
            try node.encodeFrame(into: command, inputColorSpace: .sRGB, workingColorSpace: .sRGB,
                                 pixelFormat: .rgba16Float, profile: .stablePreview, alphaType: .premultiplied)
        }
        complete(command)
        XCTAssertEqual(frame.texture.width, 9)
        XCTAssertEqual(frame.texture.height, 7)
        let observation = ledger.snapshot()
        XCTAssertEqual(observation.textureRequestCount, 5)

        var reference = source
        for filter in filters {
            reference = try HarbethIO(element: reference, filters: [filter]).output()
        }
        let actualPixels = try NeighborhoodTestImage.read(frame.texture)
        let expectedPixels = try NeighborhoodTestImage.read(reference)
        XCTAssertEqual(actualPixels.count, expectedPixels.count)
        for (actual, expected) in zip(actualPixels, expectedPixels) {
            XCTAssertEqual(actual, expected, accuracy: 0.002)
        }
        frame.lease?.release()
    }

    func testFailureAfterMultipleSegmentsSubmitsAndDoesNotPoisonReusedTexture() throws {
        let context = HarbethContext.shared
        context.texturePool.purgeAllTexturesSync()
        let source = try NeighborhoodTestImage(width: 17, height: 13, format: .rgba16Float,
                                                constant: 0.25).texture
        let queue = try XCTUnwrap(source.device.makeCommandQueue())
        let command = try XCTUnwrap(queue.makeCommandBuffer())
        let node = ImageNode.texture(source).applying(filters: [
            RenderGrayscale(), RenderSepia(), RenderGrayscale(), RenderSepia(),
            C7Resize(width: 9, height: 7),
            RenderGrayscale(), RenderSepia(), RenderGrayscale(), RenderSepia(), EncodingFailure(afterEncoding: true)
        ])
        XCTAssertThrowsError(try node.encodeFrame(into: command, inputColorSpace: .sRGB, workingColorSpace: .sRGB,
                                                  pixelFormat: .rgba16Float, profile: .stablePreview,
                                                  alphaType: .premultiplied))
        XCTAssertEqual(command.status, .notEnqueued)
        XCTAssertEqual(context.texturePoolStatistics.currentTextureCount, 0)

        let lease = try TextureLoader.makeTextureLease(width: 9, height: 7, options: [
            .texturePixelFormat: MTLPixelFormat.rgba16Float,
            .textureUsage: MTLTextureUsage([.shaderRead, .shaderWrite, .renderTarget])
        ])
        let replacement = try NeighborhoodTestImage(width: 9, height: 7, format: .rgba16Float, constant: 0.75).texture
        let followUp = try XCTUnwrap(queue.makeCommandBuffer())
        _ = try PipelineIdentityFilter().encode(commandBuffer: followUp, textures: [lease.texture, replacement])
        complete(followUp)
        complete(command)
        XCTAssertEqual(try NeighborhoodTestImage.read(lease.texture), try NeighborhoodTestImage.read(replacement))
        lease.release()
        context.texturePool.purgeAllTexturesSync()
    }

    func testExternalLayerOrderMatchesIndependentPremultipliedSourceOver() throws {
        let black = try pixel([0, 0, 0, 1])
        let red = try pixel([0.5, 0, 0, 0.5])
        let green = try pixel([0, 0.25, 0, 0.25])
        let mask = MaskDescriptor(texture: try pixel([0.5, 0, 0, 1]), component: .red)
        let recipe = LayerCompositeRecipe(background: .texture(black), layers: [
            ImageLayer(content: .texture(red), opacity: 0.5),
            ImageLayer(content: .texture(green), mask: mask),
            ImageLayer(content: .texture(red), compositingMask: mask)
        ])
        let command = try XCTUnwrap(black.device.makeCommandQueue()?.makeCommandBuffer())
        let result = try ImageNode.layerComposite(recipe).encodeFrame(
            into: command, inputColorSpace: .sRGB, workingColorSpace: .sRGB, alphaType: .premultiplied
        )
        complete(command)
        // 三次有效覆盖率分别为 1/4、1/8、1/4。后层按未覆盖比例衰减已有颜色。
        let expected: [Float] = [0.25 + 0.25 * 0.875 * 0.75, 0.125 * 0.75, 0, 1]
        let pixels = try NeighborhoodTestImage.read(result.texture)
        for (index, value) in pixels.enumerated() { XCTAssertEqual(value, expected[index % 4], accuracy: 0.001) }
    }

    func testExternalEncodingRejectsNonTrivialRasterLayer() throws {
        let texture = try NeighborhoodTestImage(width: 17, height: 13, format: .rgba16Float).texture
        let recipe = LayerCompositeRecipe(
            background: .texture(texture),
            layers: [ImageLayer(content: .texture(texture), rasterSampleCount: 2)]
        )
        let command = try XCTUnwrap(texture.device.makeCommandQueue()?.makeCommandBuffer())
        XCTAssertThrowsError(try ImageNode.layerComposite(recipe).encodeFrame(
            into: command, inputColorSpace: .sRGB, workingColorSpace: .sRGB,
            pixelFormat: .rgba16Float, profile: .stablePreview, alphaType: .premultiplied
        )) { error in
            guard case HarbethError.configurationInvalid = error else { return XCTFail("应明确拒绝不支持的栅格图层") }
        }
        complete(command)
    }

    func testSharedEncodingContextDoesNotReplayPreviousCustomFilterInstance() throws {
        let texture = try pixel([0.3, 0.1, 0.1, 1])
        let context = ImageNodeEncodingContext()
        let queue = try XCTUnwrap(texture.device.makeCommandQueue())
        let a = RecordingBlit(), b = RecordingBlit()
        for filter in [a, b] {
            let command = try XCTUnwrap(queue.makeCommandBuffer())
            let frame = try ImageNode.texture(texture).applying(filter).encodeFrame(
                into: command, inputColorSpace: .sRGB, workingColorSpace: .sRGB,
                context: context, identifier: "custom-blit"
            )
            withExtendedLifetime(frame) { complete(command) }
        }
        XCTAssertEqual(a.encodes, 1)
        XCTAssertEqual(b.encodes, 1)
        XCTAssertEqual(context.reuseStatistics.boundPrograms, 0)
    }

    private func pixel(_ value: [Float]) throws -> MTLTexture {
        try NeighborhoodTestImage.make(width: 17, height: 13, values: Array(repeating: value, count: 221).flatMap { $0 })
    }

    private func makeTexture(device: MTLDevice, width: Int, height: Int, pixelFormat: MTLPixelFormat) throws -> MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: pixelFormat, width: width, height: height, mipmapped: false)
        descriptor.usage = [.shaderRead, .shaderWrite, .renderTarget]
        descriptor.storageMode = .shared
        return try XCTUnwrap(device.makeTexture(descriptor: descriptor))
    }
    private func complete(_ command: MTLCommandBuffer) {
        let done = DispatchSemaphore(value: 0)
        command.addCompletedHandler { _ in done.signal() }
        command.commit(); command.waitUntilCompleted()
        XCTAssertEqual(done.wait(timeout: .now() + 5), .success)
        XCTAssertNil(command.error)
    }
}

private struct EncodingFailure: C7FilterProtocol, BlitProtocol {
    let afterEncoding: Bool
    var modifier: ModifierEnum { .blit }
    func encode(commandBuffer: MTLCommandBuffer, textures: [MTLTexture]) throws -> MTLTexture {
        if afterEncoding { _ = try PipelineIdentityFilter().encode(commandBuffer: commandBuffer, textures: textures) }
        throw HarbethError.configurationInvalid("受控阶段失败")
    }
}

private final class RecordingBlit: C7FilterProtocol, BlitProtocol {
    var encodes = 0
    var modifier: ModifierEnum { .blit }

    func encode(commandBuffer: MTLCommandBuffer, textures: [MTLTexture]) throws -> MTLTexture {
        encodes += 1
        return try PipelineIdentityFilter().encode(commandBuffer: commandBuffer, textures: textures)
    }
}
