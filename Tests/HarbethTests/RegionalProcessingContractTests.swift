import CoreGraphics
import Metal
import simd
import XCTest
@testable import Harbeth

final class RegionalProcessingContractTests: XCTestCase {

    func testLanczosRegionMappingKeepsIdentityAndGlobalCropPhase() throws {
        let source = try makePatternTexture(width: 18, height: 18)
        let fullRegion = CGRect(x: 0, y: 0, width: 18, height: 18)
        let identity = ImageRegionTransform(sourceRegion: fullRegion, outputRegion: fullRegion,
            inverse: matrix_identity_float3x3, interpolation: .lanczos)
        let unchanged: MTLTexture = try HarbethIO(element: source, filter: identity).output()
        XCTAssertEqual(try bytes(in: unchanged), try bytes(in: source))
        XCTAssertEqual(ImageRegionTransform(sourceRegion: fullRegion, outputRegion: fullRegion,
            inverse: matrix_identity_float3x3).interpolation, .linear)

        let inverse = simd_float3x3(diagonal: SIMD3(1.3, 1.3, 1))
        let outputRegion = CGRect(x: 4, y: 4, width: 4, height: 4)
        let full: MTLTexture = try HarbethIO(element: source, filter: ImageRegionTransform(
            sourceRegion: fullRegion, outputRegion: outputRegion, inverse: inverse,
            edgeClamped: true, outputSize: outputRegion.size, interpolation: .lanczos
        )).output()
        let cropped: MTLTexture = try HarbethIO(element: source,
            filter: C7CropBlit(rect: CGRect(x: 0, y: 2, width: 16, height: 16))).output()
        let partial: MTLTexture = try HarbethIO(element: cropped, filter: ImageRegionTransform(
            sourceRegion: CGRect(x: 0, y: 0, width: 16, height: 16), outputRegion: outputRegion, inverse: inverse,
            edgeClamped: true, outputSize: outputRegion.size, interpolation: .lanczos
        )).output()
        let delta = zip(try bytes(in: full), try bytes(in: partial)).map { abs(Int($0) - Int($1)) }.max() ?? 0
        XCTAssertLessThanOrEqual(delta, 1)
    }

    func testHighMinificationLanczosRetainsFullSupportAndTilePhase() throws {
        let side = 512
        let pixels = (0..<side * side).flatMap { index -> [Float] in
            let value: Float = (index % side + index / side) % 2 == 0 ? 1 : 0
            return [value, value, value, 1]
        }
        let source = try NeighborhoodTestImage.make(width: side, height: side, values: pixels)
        let region = CGRect(x: 0, y: 0, width: side, height: side)
        let full = try HarbethIO(element: source, filter: ImageRegionTransform(
            sourceRegion: region, outputRegion: region, inverse: matrix_identity_float3x3,
            edgeClamped: true, outputSize: CGSize(width: 8, height: 8), interpolation: .lanczos
        )).output()
        let tile = try HarbethIO(element: source, filter: ImageRegionTransform(
            sourceRegion: region, outputRegion: CGRect(x: 128, y: 128, width: 256, height: 256),
            inverse: matrix_identity_float3x3, edgeClamped: true,
            outputSize: CGSize(width: 4, height: 4), interpolation: .lanczos
        )).output()
        let values = try NeighborhoodTestImage.read(full)
        let tileValues = try NeighborhoodTestImage.read(tile)
        for y in 0..<4 { for x in 0..<4 {
            for channel in 0..<4 {
                XCTAssertEqual(tileValues[(y * 4 + x) * 4 + channel],
                    values[((y + 2) * 8 + x + 2) * 4 + channel], accuracy: 0.001)
            }
            XCTAssertEqual(tileValues[(y * 4 + x) * 4], 0.5, accuracy: 0.003)
        } }
    }

    func testProjectiveLanczosHasFiniteOutputAtExtremeFootprints() throws {
        let source = try NeighborhoodTestImage.make(width: 4, height: 4,
            values: Array(repeating: [Float](arrayLiteral: 2, 0.5, 0, 0.5), count: 16).flatMap { $0 })
        let inverse = simd_float3x3(rows: [SIMD3(1, 0, 0), SIMD3(0, 1, 0), SIMD3(0.001, 0, 0.00001)])
        let region = CGRect(x: 0, y: 0, width: 4, height: 4)
        let output = try HarbethIO(element: source, filter: ImageRegionTransform(
            sourceRegion: region, outputRegion: region, inverse: inverse, edgeClamped: true,
            outputSize: CGSize(width: 2, height: 2), interpolation: .lanczos
        )).output()
        let values = try NeighborhoodTestImage.read(output)
        XCTAssertTrue(values.allSatisfy(\.isFinite))
        for index in stride(from: 0, to: values.count, by: 4) {
            XCTAssertEqual(values[index], 2, accuracy: 0.003)
            XCTAssertEqual(values[index + 3], 0.5, accuracy: 0.001)
        }
        var invalid = inverse
        invalid[0].x = .nan
        XCTAssertThrowsError(try HarbethIO(element: source, filter: ImageRegionTransform(
            sourceRegion: region, outputRegion: region, inverse: invalid, interpolation: .lanczos
        )).output())
    }

    func testCropNoOpReturnsTheRequestedSourceRegion() throws {
        let source = try makePatternTexture(width: 4, height: 4)
        let output: MTLTexture = try HarbethIO(
            element: source,
            filter: C7CropBlit(rect: CGRect(x: 1, y: 1, width: 2, height: 2))
        ).output()

        XCTAssertEqual(output.width, 2)
        XCTAssertEqual(output.height, 2)
        XCTAssertEqual(try bytes(in: output), [11, 12, 13, 255, 12, 13, 14, 255, 21, 22, 23, 255, 22, 23, 24, 255])
    }

    func testCopyRegionPasteBackToTheSameLocationIsPixelStable() throws {
        let source = try makePatternTexture(width: 4, height: 4)
        let before = try bytes(in: source)
        let output: MTLTexture = try HarbethIO(
            element: source,
            filter: C7CopyRegionBlit(
                sourceRect: CGRect(x: 1, y: 1, width: 2, height: 2),
                destOrigin: MTLOrigin(x: 1, y: 1, z: 0)
            )
        ).output()

        XCTAssertEqual(output.width, 4)
        XCTAssertEqual(output.height, 4)
        XCTAssertEqual(try bytes(in: output), before)
    }

    func testCopyRegionStagesOverlappingInPlaceMovesInEveryDirection() throws {
        let cases: [(name: String, source: CGRect, destination: MTLOrigin)] = [
            ("right", CGRect(x: 0, y: 1, width: 4, height: 3), MTLOrigin(x: 1, y: 1, z: 0)),
            ("left", CGRect(x: 1, y: 1, width: 4, height: 3), MTLOrigin(x: 0, y: 1, z: 0)),
            ("down", CGRect(x: 1, y: 0, width: 3, height: 4), MTLOrigin(x: 1, y: 1, z: 0)),
            ("up", CGRect(x: 1, y: 1, width: 3, height: 4), MTLOrigin(x: 1, y: 0, z: 0))
        ]

        for testCase in cases {
            let texture = try makePatternTexture(width: 5, height: 5)
            let before = try bytes(in: texture)
            let output: MTLTexture = try HarbethIO(
                element: texture,
                filter: C7CopyRegionBlit(sourceRect: testCase.source, destOrigin: testCase.destination)
            ).output()

            XCTAssertTrue(output === texture, testCase.name)
            XCTAssertEqual(
                try bytes(in: output),
                expectedBytes(afterCopying: testCase.source, to: testCase.destination, in: before, width: 5),
                testCase.name
            )
        }
    }

    func testTextureRegionRectRejectsNonIntegerAndEmptyRects() throws {
        XCTAssertNil(TextureRegionRect(rect: CGRect(x: 1.5, y: 1, width: 2, height: 2)))
        XCTAssertNil(TextureRegionRect(rect: CGRect(x: 1, y: 1, width: 0, height: 2)))
        XCTAssertNil(TextureRegionRect(rect: CGRect(x: 1, y: 1, width: CGFloat.nan, height: 2)))

        let huge = TextureRegionRect(x: Int.max, y: 0, width: 1, height: 1)
        XCTAssertFalse(huge.fits(in: try MaskTestHelpers.makeTexture(width: 2, height: 2)))
    }

    func testCropRejectsFractionalRegionBeforeMetalCopy() throws {
        let source = try makePatternTexture(width: 4, height: 4)
        XCTAssertThrowsError(try HarbethIO(
            element: source,
            filter: C7CropBlit(rect: CGRect(x: 1.5, y: 1, width: 2, height: 2))
        ).output()) { error in
            assertTextureCropFailure(error)
        }
    }

    func testCopyRegionRejectsFractionalSourceRegionAndNonZeroDepth() throws {
        let source = try makePatternTexture(width: 4, height: 4)

        XCTAssertThrowsError(try HarbethIO(
            element: source,
            filter: C7CopyRegionBlit(
                sourceRect: CGRect(x: 1.5, y: 1, width: 2, height: 2),
                destOrigin: MTLOrigin(x: 1, y: 1, z: 0)
            )
        ).output()) { error in
            assertTextureCropFailure(error)
        }

        XCTAssertThrowsError(try HarbethIO(
            element: source,
            filter: C7CopyRegionBlit(
                sourceRect: CGRect(x: 1, y: 1, width: 2, height: 2),
                destOrigin: MTLOrigin(x: 1, y: 1, z: 1)
            )
        ).output()) { error in
            assertTextureCropFailure(error)
        }
    }

    func testPointFilterReportsPointSamplingFootprint() {
        XCTAssertEqual(C7Brightness(brightness: 0.1).samplingFootprint, .point)
    }

    func testLegacyNeighborhoodDoesNotGuessASeparateHalo() {
        XCTAssertEqual(NeighborhoodProbeFilter().samplingFootprint, .dynamic)
        XCTAssertFalse(NeighborhoodProbeFilter().samplingFootprint.canAutoTile)
    }

    func testSamplingFootprintRejectsNegativeNeighborhoodRadius() {
        let footprint = SamplingFootprint.neighborhood(radius: -1)
        XCTAssertFalse(footprint.isValid)
        XCTAssertNil(footprint.haloRadius)
        XCTAssertFalse(footprint.canAutoTile)
    }

    func testSamplingFootprintUsesStableCodableShape() throws {
        let footprint = SamplingFootprint.neighborhood(radius: 12)
        let data = try JSONEncoder().encode(footprint)
        let decoded = try JSONDecoder().decode(SamplingFootprint.self, from: data)

        XCTAssertEqual(decoded, footprint)
        XCTAssertEqual(decoded.fingerprint, "neighborhood:12")
    }

    func testRegionContextRequiresWriteRegionInsideReadRegion() throws {
        let logical = CGRect(x: 0, y: 0, width: 100, height: 80)
        XCTAssertThrowsError(try TextureRegionContext(
            logicalExtent: logical,
            readRegion: CGRect(x: 10, y: 10, width: 20, height: 20),
            writeRegion: CGRect(x: 20, y: 20, width: 20, height: 20)
        )) { error in
            guard case .some(.textureRegionInvalidWriteRegion) = error as? HarbethError else {
                return XCTFail("Expected HarbethError.textureRegionInvalidWriteRegion, got \(error)")
            }
        }
    }

    func testRegionContextExpandsAndClampsReadRegion() throws {
        let context = try TextureRegionContext(
            logicalExtent: CGRect(x: 0, y: 0, width: 100, height: 80),
            readRegion: CGRect(x: 2, y: 3, width: 10, height: 12),
            writeRegion: CGRect(x: 4, y: 5, width: 4, height: 4)
        )

        let expanded = try context.expandingReadRegion(by: 8)
        XCTAssertEqual(expanded.readRegion, CGRect(x: 0, y: 0, width: 20, height: 23))
        XCTAssertEqual(expanded.writeRegion, context.writeRegion)
        XCTAssertEqual(expanded.logicalExtent, context.logicalExtent)
    }

    func testTextureMappingContextKeepsIndependentInputAndOutputSpaces() throws {
        let context = try TextureMappingContext(
            inputLogicalExtent: CGRect(x: 0, y: 0, width: 12_000, height: 8_000),
            inputRegion: CGRect(x: 7_000, y: 1_000, width: 2_048, height: 2_048),
            outputLogicalExtent: CGRect(x: 0, y: 0, width: 12_000, height: 8_000),
            outputRegion: CGRect(x: 2_952, y: 1_000, width: 2_048, height: 2_048)
        )

        XCTAssertEqual(context.kernelValues, [
            7_000, 1_000, 12_000, 8_000,
            2_952, 1_000, 12_000, 8_000
        ])
    }

    func testTextureMappingContextRejectsRegionOutsideLogicalExtent() {
        XCTAssertThrowsError(try TextureMappingContext(
            inputLogicalExtent: CGRect(x: 0, y: 0, width: 100, height: 80),
            inputRegion: CGRect(x: 90, y: 0, width: 20, height: 20),
            outputLogicalExtent: CGRect(x: 0, y: 0, width: 100, height: 80),
            outputRegion: CGRect(x: 0, y: 0, width: 20, height: 20)
        ))
    }

    func testPointFootprintLeavesRegionUnchanged() throws {
        let context = try TextureRegionContext(
            logicalExtent: CGRect(x: 0, y: 0, width: 30, height: 30),
            readRegion: CGRect(x: 5, y: 5, width: 10, height: 10),
            writeRegion: CGRect(x: 6, y: 6, width: 4, height: 4)
        )

        let resolved = try context.expandingReadRegion(for: .point)
        XCTAssertEqual(resolved, context)
    }

    func testDynamicAndGlobalFootprintsCannotGuessReadRegion() throws {
        let context = try TextureRegionContext(logicalSize: C7Size(width: 32, height: 24))

        XCTAssertThrowsError(try context.expandingReadRegion(for: .dynamic)) { error in
            guard case .some(.textureRegionUnsupportedFootprint) = error as? HarbethError else {
                return XCTFail("Expected HarbethError.textureRegionUnsupportedFootprint, got \(error)")
            }
        }
        XCTAssertThrowsError(try context.expandingReadRegion(for: .global)) { error in
            guard case .some(.textureRegionUnsupportedFootprint) = error as? HarbethError else {
                return XCTFail("Expected HarbethError.textureRegionUnsupportedFootprint, got \(error)")
            }
        }
    }

    func testPointwiseDualInputCanReverseOutputWriteRegion() throws {
        let output = try TextureRegionContext(
            logicalExtent: CGRect(x: 0, y: 0, width: 100, height: 80),
            readRegion: CGRect(x: 10, y: 12, width: 30, height: 20),
            writeRegion: CGRect(x: 14, y: 16, width: 12, height: 8),
            globalOrigin: CGPoint(x: 10, y: 12)
        )
        let input = try output.inputReadContext(
            forInputLogicalExtent: output.logicalExtent,
            footprint: .point
        )
        XCTAssertEqual(input.readRegion, output.writeRegion)
        XCTAssertEqual(input.writeRegion, output.writeRegion)
        XCTAssertEqual(input.globalOrigin, output.globalOrigin)
    }

    func testInputReadContextRejectsDifferentInputExtentAndUnknownMapping() throws {
        let output = try TextureRegionContext(logicalSize: C7Size(width: 32, height: 24))
        XCTAssertThrowsError(try output.inputReadContext(
            forInputLogicalExtent: CGRect(x: 0, y: 0, width: 16, height: 24), footprint: .point
        ))
        XCTAssertThrowsError(try output.inputReadContext(
            forInputLogicalExtent: output.logicalExtent, footprint: .dynamic
        ))
        XCTAssertThrowsError(try output.inputReadContext(
            forInputLogicalExtent: output.logicalExtent, footprint: .global
        ))
    }

    func testBlendInputReadContextsRequireEqualFullCanvas() throws {
        let texture = try makePatternTexture(width: 12, height: 8)
        let output = try TextureRegionContext(logicalSize: C7Size(width: 12, height: 8))
        let contexts = try C7Blend(with: .sourceOver, blendTexture: texture)
            .inputReadContexts(for: output)
        XCTAssertEqual(contexts.primary, contexts.blend)
        XCTAssertNil(try C7Blend(with: .sourceOver, blendTexture: nil).inputReadContexts(for: output).blend)

        let smaller = try makePatternTexture(width: 6, height: 8)
        XCTAssertThrowsError(try C7Blend(with: .sourceOver, blendTexture: smaller)
            .inputReadContexts(for: output)) { error in
            guard case HarbethError.textureSizeMismatch = error else { return XCTFail("应当拒绝尺寸不匹配") }
        }
    }

    func testBlendCroppedInputsMatchTheSameFullCanvasRegion() throws {
        let base = try makePatternTexture(width: 13, height: 11)
        let top = try NeighborhoodTestImage(width: 13, height: 11, format: .rgba8Unorm).texture
        let window = CGRect(x: 3, y: 2, width: 7, height: 5)
        let output = try TextureRegionContext(
            logicalExtent: CGRect(x: 0, y: 0, width: 13, height: 11),
            readRegion: window, writeRegion: window
        )
        func crop(_ texture: MTLTexture, _ rect: CGRect) throws -> MTLTexture {
            try HarbethIO(element: texture, filter: C7CropBlit(rect: rect)).output()
        }
        for mode in [C7Blend.BlendType.sourceOver, .dissolve, .multiply, .mask] {
            let blend = C7Blend(with: mode, blendTexture: top, intensity: 0.65)
            let regions = try blend.inputReadContexts(for: output)
            let full = try HarbethIO(element: base, filter: blend).output()
            let local = try C7Blend(with: mode, blendTexture: crop(top, XCTUnwrap(regions.blend).readRegion), intensity: 0.65)
            let tile = try HarbethIO(element: crop(base, regions.primary.readRegion), filter: local).output()
            XCTAssertEqual(try bytes(in: tile), try bytes(in: crop(full, window)))
        }
    }

    func testEmptyWriteRegionIsAnExplicitNoOp() throws {
        let context = try TextureRegionContext(
            logicalExtent: CGRect(x: 0, y: 0, width: 20, height: 20),
            readRegion: CGRect(x: 0, y: 0, width: 20, height: 20),
            writeRegion: .zero
        )
        XCTAssertTrue(context.writeRegion.isEmpty)
    }


    func testSwirlUsesPixelCentersForBothReflectionAxesAndZeroAngle() throws {
        for (width, height) in [(13, 9), (9, 13)] {
            let source = try makePatternTexture(width: width, height: height)
            var original = try bytes(in: source)
            for offset in stride(from: 0, to: original.count, by: 4) {
                let alpha = UInt8((offset / 4) % 4 * 64 + 63)
                for channel in 0..<3 {
                    original[offset + channel] = min(original[offset + channel], alpha)
                }
                original[offset + 3] = alpha
            }
            source.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                withBytes: original, bytesPerRow: width * 4)
            let unchanged: MTLTexture = try HarbethIO(element: source,
                filter: C7Swirl(radius: 0.48, angle: 0)).output()
            XCTAssertEqual(try bytes(in: unchanged), original)
            let baseline: MTLTexture = try HarbethIO(element: source,
                filter: C7Swirl(radius: 0.48, angle: 0.3)).output()
            let baselineBytes = try bytes(in: baseline)
            for horizontal in [true, false] {
                var reflectedInput = original
                var expected = baselineBytes
                for y in 0..<height {
                    for x in 0..<width {
                        let fromX = horizontal ? width - 1 - x : x
                        let fromY = horizontal ? y : height - 1 - y
                        for channel in 0..<4 {
                            reflectedInput[(y * width + x) * 4 + channel] = original[(fromY * width + fromX) * 4 + channel]
                            expected[(y * width + x) * 4 + channel] = baselineBytes[(fromY * width + fromX) * 4 + channel]
                        }
                    }
                }
                source.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                    withBytes: reflectedInput, bytesPerRow: width * 4)
                let result: MTLTexture = try HarbethIO(element: source,
                    filter: C7Swirl(radius: 0.48, angle: -0.3)).output()
                XCTAssertEqual(try bytes(in: result), expected)
            }
        }
    }

    private func makePatternTexture(width: Int, height: Int) throws -> MTLTexture {
        let device = try MaskTestHelpers.requireDevice()
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        descriptor.usage = [.shaderRead, .shaderWrite]
        guard let texture = device.makeTexture(descriptor: descriptor) else {
            throw HarbethError.makeTexture
        }
        var pixels: [UInt8] = []
        for y in 0..<height {
            for x in 0..<width {
                let value = UInt8(y * 10 + x)
                pixels.append(contentsOf: [value, value + 1, value + 2, 255])
            }
        }
        texture.replace(
            region: MTLRegionMake2D(0, 0, width, height),
            mipmapLevel: 0,
            withBytes: pixels,
            bytesPerRow: width * 4
        )
        return texture
    }

    private func bytes(in texture: MTLTexture) throws -> [UInt8] {
        guard let bytes = texture.c7.bytes() else { throw HarbethError.texture2Image }
        return Array(bytes)
    }

    private func expectedBytes(
        afterCopying source: CGRect,
        to destination: MTLOrigin,
        in bytes: [UInt8],
        width: Int
    ) -> [UInt8] {
        var expected = bytes
        let sourceX = Int(source.origin.x)
        let sourceY = Int(source.origin.y)
        let copyWidth = Int(source.width)
        let copyHeight = Int(source.height)
        for y in 0..<copyHeight {
            for x in 0..<copyWidth {
                let sourceOffset = ((sourceY + y) * width + sourceX + x) * 4
                let destinationOffset = ((destination.y + y) * width + destination.x + x) * 4
                expected[destinationOffset..<(destinationOffset + 4)] = bytes[sourceOffset..<(sourceOffset + 4)]
            }
        }
        return expected
    }

    private func assertTextureCropFailure(_ error: Error, file: StaticString = #filePath, line: UInt = #line) {
        guard let harbethError = error as? HarbethError else {
            XCTFail("Expected HarbethError.textureCropFailed, got \(error)", file: file, line: line)
            return
        }
        guard case .textureCropFailed = harbethError else {
            XCTFail("Expected HarbethError.textureCropFailed, got \(harbethError)", file: file, line: line)
            return
        }
    }
}

private struct NeighborhoodProbeFilter: C7FilterProtocol {
    var modifier: ModifierEnum { .compute(kernel: "RegionalProcessingContractProbe") }
    var factors: [Float] { [] }
    var memoryAccessPattern: MemoryAccessPattern { .neighborhood }
}
