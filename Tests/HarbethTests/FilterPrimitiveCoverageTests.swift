import Metal
import CoreGraphics
import XCTest
@_spi(PerformanceMeasurement) @testable import Harbeth

final class FilterPrimitiveCoverageTests: XCTestCase {

    func testSpatialBlurDeclaresFullImageSamplingAndSanitizesInvalidFactors() {
        let motion = C7MotionBlur(radius: .nan, blurAngle: .infinity)
        var zoom = C7ZoomBlur(radius: -.infinity)
        zoom.blurCenter = C7Point2D(x: .nan, y: 2)
        XCTAssertEqual(motion.factors, [0, 0])
        XCTAssertEqual(zoom.factors, [0, 1, 0])
        for filter in [motion as C7FilterProtocol, zoom] {
            XCTAssertEqual(filter.samplingFootprint, .dynamic)
            XCTAssertEqual(filter.kernelPixelContract.coordinateDependency, .fullImage)
            XCTAssertEqual(filter.kernelPixelContract.globalDependency, .imageDimensions)
            XCTAssertEqual(filter.kernelPixelContract.inputAlphaExpectation, .premultiplied)
            XCTAssertEqual(filter.kernelPixelContract.dynamicRangeBehavior, .preservesExtendedRange)
            XCTAssertFalse(filter.kernelPixelContract.canAutoTile)
        }
    }

    func testSpatialBlurZeroRadiusPreservesRGBA16ThroughBothPublicEntries() throws {
        let source = try makeRGBA16FloatTexture(width: 3, pixels: [
            -0.1, 1.4, 0.2, 0.5, 0, 0, 0, 0, 0.4, 0.3, 0.2, 1
        ])
        let expected = try rgba16FloatPixels(in: source)
        for filter in [C7MotionBlur(radius: 0, blurAngle: 37) as C7FilterProtocol, C7ZoomBlur(radius: 0)] {
            let io = try HarbethIO(element: source, filter: filter).renderTexture(profile: .exportQuality)
            let node = try ImageNode.texture(source).applying(filter).makeFrame(profile: .exportQuality)
            XCTAssertEqual(try rgba16FloatPixels(in: io), expected)
            XCTAssertEqual(try rgba16FloatPixels(in: node.texture), expected)
        }
    }

    func testSpatialBlurPreservesConstantExtendedPremultipliedPixels() throws {
        let source = try makeRGBA16FloatTexture(width: 3, pixels: Array(repeating: [-0.1, 1.4, 0.2, 0.5], count: 3).flatMap { $0 })
        let expected = try rgba16FloatPixels(in: source)
        for filter in [C7MotionBlur(radius: 6, blurAngle: 37) as C7FilterProtocol, C7ZoomBlur(radius: 7)] {
            let io = try HarbethIO(element: source, filter: filter).renderTexture(profile: .exportQuality)
            let node = try ImageNode.texture(source).applying(filter).makeFrame(profile: .exportQuality)
            for output in [io, node.texture] {
                let actual = try rgba16FloatPixels(in: output)
                for (value, baseline) in zip(actual, expected) {
                    XCTAssertEqual(value, baseline, accuracy: 0.002)
                }
            }
        }
    }

    func testToneMappingSanitizesParametersAndDeclaresSDROrEDRContract() {
        let sanitized = C7ToneMapping(
            inputNitsPerUnit: .nan,
            sourcePeakNits: -.infinity,
            targetReferenceWhiteNits: 0,
            targetPeakNits: .nan,
            shoulderStrength: .infinity,
            highlightDesaturation: -1
        )
        let edr = C7ToneMapping(
            inputNitsPerUnit: 1_000,
            sourcePeakNits: 1_000,
            targetReferenceWhiteNits: 203,
            targetPeakNits: 400
        )

        XCTAssertEqual(sanitized.inputNitsPerUnit, 1_000)
        XCTAssertEqual(sanitized.sourcePeakNits, 1_000)
        XCTAssertEqual(sanitized.targetReferenceWhiteNits, 100)
        XCTAssertEqual(sanitized.targetPeakNits, 100)
        XCTAssertEqual(sanitized.shoulderStrength, 4)
        XCTAssertEqual(sanitized.highlightDesaturation, 0)
        XCTAssertEqual(sanitized.kernelPixelContract.dynamicRangeBehavior, .toneMapsToSDR)
        XCTAssertEqual(edr.kernelPixelContract.dynamicRangeBehavior, .toneMapsToEDR)
        XCTAssertTrue(edr.kernelPixelContract.dynamicRangeBehavior.isExtendedRangeSafe)
        XCTAssertEqual(edr.kernelPixelContract.inputAlphaExpectation, .premultiplied)
        XCTAssertEqual(edr.kernelPixelContract.outputAlpha, .premultiplied)
        XCTAssertEqual(edr.memoryAccessPattern, .point)
    }

    func testToneMappingMapsReferenceWhiteToOneAndPreservesAlpha() throws {
        let source = try makeRGBA16FloatTexture(width: 1, pixels: [0.005, 0.005, 0.005, 0.5])
        let output: MTLTexture = try HarbethIO(
            element: source,
            filter: C7ToneMapping(
                inputNitsPerUnit: 10_000,
                sourcePeakNits: 1_000,
                targetReferenceWhiteNits: 100,
                targetPeakNits: 100
            )
        ).output()
        let pixel = try rgba16FloatPixels(in: output)

        XCTAssertEqual(pixel[0], 0.5, accuracy: 0.01)
        XCTAssertEqual(pixel[1], 0.5, accuracy: 0.01)
        XCTAssertEqual(pixel[2], 0.5, accuracy: 0.01)
        XCTAssertEqual(pixel[3], 0.5, accuracy: 0.01)
    }

    func testToneMappingKeepsExplicitEDRHeadroom() throws {
        let source = try makeRGBA16FloatTexture(width: 1, pixels: [0.04, 0.04, 0.04, 0.4])
        let output: MTLTexture = try HarbethIO(
            element: source,
            filter: C7ToneMapping(
                inputNitsPerUnit: 10_000,
                sourcePeakNits: 1_000,
                targetReferenceWhiteNits: 203,
                targetPeakNits: 400,
                highlightDesaturation: 0
            )
        ).output()
        let pixel = try rgba16FloatPixels(in: output)
        let expectedPeak = Float(400.0 / 203.0)

        XCTAssertEqual(pixel[0], expectedPeak * 0.4, accuracy: 0.02)
        XCTAssertEqual(pixel[1], expectedPeak * 0.4, accuracy: 0.02)
        XCTAssertEqual(pixel[2], expectedPeak * 0.4, accuracy: 0.02)
        XCTAssertEqual(pixel[3], 0.4, accuracy: 0.01)
    }

    func testToneMappingCanonicalizesTransparentPixels() throws {
        let source = try makeRGBA16FloatTexture(width: 1, pixels: [3, 2, 1, 0])
        let output: MTLTexture = try HarbethIO(
            element: source,
            filter: C7ToneMapping(
                inputNitsPerUnit: 1_000,
                sourcePeakNits: 1_000,
                targetReferenceWhiteNits: 203,
                targetPeakNits: 400
            )
        ).output()

        XCTAssertEqual(try rgba16FloatPixels(in: output), [0, 0, 0, 0])
    }

    #if os(macOS)
    func testHostComputeSamplesPreserveRenderedPixelsAndRejectInvalidSlots() throws {
        let device = HarbethContext.shared.device
        guard device.supportsCounterSampling(.atStageBoundary),
              let timestamps = device.counterSets?.first(where: { $0.name == MTLCommonCounterSet.timestamp.rawValue }) else {
            throw XCTSkip("当前设备不支持计算阶段时间戳")
        }
        let sample = MTLCounterSampleBufferDescriptor()
        sample.counterSet = timestamps
        sample.sampleCount = 2
        sample.storageMode = .shared
        let buffer = try device.makeCounterSampleBuffer(descriptor: sample)
        let pass = MTLComputePassDescriptor()
        pass.sampleBufferAttachments[0].sampleBuffer = buffer
        pass.sampleBufferAttachments[0].startOfEncoderSampleIndex = 0
        pass.sampleBufferAttachments[0].endOfEncoderSampleIndex = 0
        let command = try XCTUnwrap(device.makeCommandQueue()?.makeCommandBuffer())
        let input = try makeRGBA16FloatTexture(width: 1, pixels: [0.5, 0.25, 0.125, 1])
        let output = try makeRGBA16FloatTexture(width: 1, pixels: [0, 0, 0, 0])
        let filter = C7Exposure(exposure: -1)
        XCTAssertThrowsError(try filter.encodeSampledCompute(from: input, to: output, into: command, descriptor: pass))
        pass.sampleBufferAttachments[0].endOfEncoderSampleIndex = 1
        _ = try filter.encodeSampledCompute(from: input, to: output, into: command, descriptor: pass)
        try command.commitAndWaitUntilCompleted(identifier: "计量普通计算阶段")
        XCTAssertEqual(try rgba16FloatPixels(in: output), [0.25, 0.125, 0.0625, 1])
        let data = try XCTUnwrap(buffer.resolveCounterRange(0..<2))
        let times = data.withUnsafeBytes { Array($0.bindMemory(to: UInt64.self)) }
        XCTAssertEqual(times.count, 2)
        XCTAssertGreaterThan(try XCTUnwrap(times.last), try XCTUnwrap(times.first))
    }
    #endif

    func testPQNearBlackSurvivesAnExplicitFloat32LinearWorkingSurface() throws {
        let source = try makeRGBA16FloatTexture(width: 1, pixels: [1 / 876, 2 / 876, 3 / 876, 1])
        var decode = HarbethIO(element: source, filter: C7RGBTransferConversion(mode: .pqToLinear))
        decode.bufferPixelFormat = .rgba32Float
        let linear: MTLTexture = try decode.output()
        XCTAssertEqual(linear.pixelFormat, .rgba32Float)
        var encode = HarbethIO(element: linear, filter: C7RGBTransferConversion(mode: .linearToPQ))
        encode.bufferPixelFormat = .rgba16Float
        let output: MTLTexture = try encode.output()
        let samples = try rgba16FloatPixels(in: output)
        for channel in 0..<3 {
            XCTAssertEqual(samples[channel], Float(channel + 1) / 876, accuracy: 0.00005)
        }
        XCTAssertEqual(samples[3], 1)
    }

    func testPQAndHLGTransferRoundTripPreservesSignedValuesAndAlpha() throws {
        let source = try makeRGBA16FloatTexture(width: 1, pixels: [-0.02, 0.18, 0.75, 0.35])
        for pair in [(C7RGBTransferConversion.Mode.pqToLinear, C7RGBTransferConversion.Mode.linearToPQ),
                     (C7RGBTransferConversion.Mode.hlgToLinear, C7RGBTransferConversion.Mode.linearToHLG)] {
            let decoded: MTLTexture = try HarbethIO(element: source,
                filter: C7RGBTransferConversion(mode: pair.0)).output()
            let encoded: MTLTexture = try HarbethIO(element: decoded,
                filter: C7RGBTransferConversion(mode: pair.1)).output()
            let pixel = try rgba16FloatPixels(in: encoded)
            XCTAssertEqual(pixel[0], -0.02, accuracy: 0.01)
            XCTAssertEqual(pixel[1], 0.18, accuracy: 0.01)
            XCTAssertEqual(pixel[2], 0.75, accuracy: 0.02)
            XCTAssertEqual(pixel[3], 0.35, accuracy: 0.01)
            XCTAssertEqual(C7RGBTransferConversion(mode: pair.0).kernelPixelContract.dynamicRangeBehavior,
                           .preservesExtendedRange)
        }
    }

    func testBrightnessPreservesExtendedPixelsAndAlphaInRealMetalExecution() throws {
        let filter = C7Brightness(brightness: 0.25)
        XCTAssertEqual(filter.kernelPixelContract.workingColorSpace, .extendedLinearDisplayP3)
        XCTAssertEqual(filter.kernelPixelContract.precision, .float32)
        XCTAssertEqual(filter.kernelPixelContract.dynamicRangeBehavior, .preservesExtendedRange)
        XCTAssertEqual(filter.kernelPixelContract.outputAlpha, .preserveInput)

        let source = try makeRGBA16FloatTexture(width: 1, pixels: [-0.5, 1.5, 0.25, 0.375])
        let output: MTLTexture = try HarbethIO(element: source, filter: filter).output()
        let pixel = try rgba16FloatPixels(in: output)

        XCTAssertEqual(pixel[0], -0.40625, accuracy: 0.01)
        XCTAssertEqual(pixel[1], 1.59375, accuracy: 0.01)
        XCTAssertEqual(pixel[2], 0.34375, accuracy: 0.01)
        XCTAssertEqual(pixel[3], 0.375, accuracy: 0.01)
    }

    func testExposurePreservesExtendedPixelsAndAlphaInRealMetalExecution() throws {
        let filter = C7Exposure(exposure: 1)
        XCTAssertEqual(filter.kernelPixelContract.workingColorSpace, .extendedLinearDisplayP3)
        XCTAssertEqual(filter.kernelPixelContract.precision, .float32)
        XCTAssertEqual(filter.kernelPixelContract.dynamicRangeBehavior, .preservesExtendedRange)
        XCTAssertEqual(filter.kernelPixelContract.outputAlpha, .preserveInput)

        let source = try makeRGBA16FloatTexture(width: 1, pixels: [-0.5, 1.5, 0.25, 0.625])
        let output: MTLTexture = try HarbethIO(element: source, filter: filter).output()
        let pixel = try rgba16FloatPixels(in: output)

        XCTAssertEqual(pixel[0], -1, accuracy: 0.01)
        XCTAssertEqual(pixel[1], 3, accuracy: 0.01)
        XCTAssertEqual(pixel[2], 0.5, accuracy: 0.01)
        XCTAssertEqual(pixel[3], 0.625, accuracy: 0.01)
    }

    func testDisplacementMapMovesPixelsWithSignedPixelFlow() throws {
        let source = try makeRGBA8Texture(
            width: 3,
            pixels: [
                255, 0, 0, 255,
                0, 255, 0, 200,
                0, 0, 255, 128
            ]
        )
        let flow = try makeRGBA16FloatTexture(
            width: 3,
            pixels: Array(repeating: [1, 0, 0, 1], count: 3).flatMap { $0 }
        )
        let output: MTLTexture = try HarbethIO(
            element: source,
            filter: C7DisplacementMap(
                displacementTexture: flow,
                samplingMode: .nearest,
                edgeMode: .clamp
            )
        ).output()

        XCTAssertEqual(
            try rgba8Pixels(in: output),
            [
                0, 255, 0, 200,
                0, 0, 255, 128,
                0, 0, 255, 128
            ]
        )
    }

    func testNormalizedDisplacementNeutralValueIsIdentity() throws {
        let sourcePixels: [UInt8] = [
            12, 34, 56, 78,
            90, 123, 145, 167
        ]
        let source = try makeRGBA8Texture(width: 2, pixels: sourcePixels)
        let neutralFlow = try makeRGBA16FloatTexture(
            width: 2,
            pixels: Array(repeating: [0.5, 0.5, 0, 1], count: 2).flatMap { $0 }
        )
        let output: MTLTexture = try HarbethIO(
            element: source,
            filter: C7DisplacementMap(
                displacementTexture: neutralFlow,
                encoding: .normalized,
                samplingMode: .nearest,
                edgeMode: .clamp
            )
        ).output()

        XCTAssertEqual(try rgba8Pixels(in: output), sourcePixels)
    }

    func testZeroConfidenceProtectsOriginalFromDisplacement() throws {
        let sourcePixels: [UInt8] = [
            255, 0, 0, 255,
            0, 255, 0, 128
        ]
        let source = try makeRGBA8Texture(width: 2, pixels: sourcePixels)
        let flow = try makeRGBA16FloatTexture(
            width: 2,
            pixels: Array(repeating: [1, 0, 0, 1], count: 2).flatMap { $0 }
        )
        let confidence = try makeRGBA16FloatTexture(
            width: 2,
            pixels: Array(repeating: [0, 0, 0, 1], count: 2).flatMap { $0 }
        )
        let filter = C7DisplacementMap(
            displacementTexture: flow,
            confidenceTexture: confidence,
            samplingMode: .nearest,
            edgeMode: .clamp
        )
        let output: MTLTexture = try HarbethIO(element: source, filter: filter).output()

        XCTAssertEqual(try rgba8Pixels(in: output), sourcePixels)
        XCTAssertEqual(filter.otherInputTextures.count, 2)
        XCTAssertEqual(filter.makeKernelExecutionPlan(inputSize: C7Size(width: 2, height: 1)).inputTextureCount, 3)
        XCTAssertEqual(filter.memoryAccessPattern, .multiTexture)
        XCTAssertEqual(filter.kernelPixelContract.samplingFootprint, .dynamic)
        XCTAssertEqual(filter.kernelPixelContract.coordinateDependency, .transformed)
        XCTAssertFalse(filter.kernelPixelContract.canAutoTile)
    }

    func testRecentProfessionalColorPrimitivesKeepIdentityAndAlpha() throws {
        let sourcePixels: [UInt8] = [71, 133, 201, 117]
        let source = try makeRGBA8Texture(width: 1, pixels: sourcePixels)
        let filters: [C7FilterProtocol] = [
            C7SelectiveHSL(),
            C7ColorGrading(),
            C7WhitesBlacks()
        ]

        for filter in filters {
            let output: MTLTexture = try HarbethIO(element: source, filter: filter).output()
            let pixel = try rgba8Pixels(in: output)
            for channel in 0..<4 {
                XCTAssertEqual(pixel[channel], sourcePixels[channel], accuracy: 1)
            }
        }
    }

    func testNumericLevelsGammaWorksOnStraightColorAndPreservesAlpha() throws {
        let source = try makeRGBA16FloatTexture(width: 2, pixels: [0.125, 0.25, 0.375, 0.5, 0, 0, 0, 0])
        let filter = C7LevelsAdjustment(gamma: SIMD3(repeating: 2))
        let output: MTLTexture = try HarbethIO(element: source, filter: filter).output()
        let values = try rgba16FloatPixels(in: output)
        XCTAssertEqual(values[0], 0.25, accuracy: 0.002)
        XCTAssertEqual(values[1], sqrt(0.5) * 0.5, accuracy: 0.002)
        XCTAssertEqual(values[2], sqrt(0.75) * 0.5, accuracy: 0.002)
        XCTAssertEqual(values[3], 0.5)
        XCTAssertEqual(Array(values[4...7]), [0, 0, 0, 0])
        XCTAssertEqual(filter.kernelParameterBindings.count, 5)
        XCTAssertEqual(filter.kernelPixelContract.dynamicRangeBehavior, .clampsToUnitRange)
    }

    func testNumericLevelsInputOutputRangesCanInvertAndStayFinite() throws {
        let source = try makeRGBA16FloatTexture(width: 3, pixels: [0, 0, 0, 1, 0.5, 0.5, 0.5, 1, 1, 1, 1, 1])
        let filter = C7LevelsAdjustment(inputBlack: SIMD3(repeating: 0.25), inputWhite: SIMD3(repeating: 0.75),
                                       outputBlack: SIMD3(repeating: 1), outputWhite: .zero)
        let output: MTLTexture = try HarbethIO(element: source, filter: filter).output()
        let values = try rgba16FloatPixels(in: output)
        XCTAssertEqual(values[0], 1, accuracy: 0.002)
        XCTAssertEqual(values[4], 0.5, accuracy: 0.002)
        XCTAssertEqual(values[8], 0, accuracy: 0.002)
        let invalid = C7LevelsAdjustment(inputBlack: SIMD3(repeating: .nan), gamma: SIMD3(repeating: .infinity),
                                        inputWhite: .zero)
        let corrected: MTLTexture = try HarbethIO(element: source, filter: invalid).output()
        XCTAssertTrue(try rgba16FloatPixels(in: corrected).allSatisfy { $0.isFinite })
    }

    func testShapePreservingCurvesMatchKnownHermiteValuesAndBounds() {
        let points = [C7Point2D(x: 0, y: 0), C7Point2D(x: 0.5, y: 0.25), C7Point2D(x: 1, y: 1)]
        XCTAssertEqual(C7Curves.shapePreservingValue(0.25, points: points), 0.109375, accuracy: 0.000001)
        XCTAssertEqual(C7Curves.shapePreservingValue(0.75, points: points), 0.578125, accuracy: 0.000001)
        let turning = [C7Point2D(x: 0, y: 0.2), C7Point2D(x: 0.1, y: 0.9),
                       C7Point2D(x: 0.8, y: 0.1), C7Point2D(x: 1, y: 0.7)]
        for pair in zip(turning, turning.dropFirst()) {
            for step in 0...100 {
                let x = pair.0.x + (pair.1.x - pair.0.x) * Float(step) / 100
                let y = C7Curves.shapePreservingValue(x, points: turning)
                XCTAssertGreaterThanOrEqual(y, min(pair.0.y, pair.1.y) - 0.000001)
                XCTAssertLessThanOrEqual(y, max(pair.0.y, pair.1.y) + 0.000001)
            }
        }
    }

    func testShapePreservingCurveGPUTracksControlPlotAcrossAllSamples() throws {
        let points = [C7Point2D(x: 0, y: 0), C7Point2D(x: 0.1, y: 0.8),
                      C7Point2D(x: 0.7, y: 0.2), C7Point2D(x: 1, y: 1)]
        let values = (0...256).map { Float16(Float($0) / 256) }
        let texture = try makeRGBA16FloatTexture(width: values.count, pixels: values.flatMap { [$0, $0, $0, Float16(1)] })
        let output: MTLTexture = try HarbethIO(element: texture,
            filter: C7Curves(rgbPoints: points, interpolation: .shapePreserving)).output()
        let pixels = try rgba16FloatPixels(in: output)
        for (index, value) in values.enumerated() {
            let expected = C7Curves.shapePreservingValue(Float(value), points: points)
            XCTAssertEqual(pixels[index * 4], expected, accuracy: 0.002)
            XCTAssertEqual(pixels[index * 4 + 3], 1)
        }
    }

    func testPreparedCurvesMatchUnpreparedGPUAcrossOrdersAndDomains() throws {
        let points = [
            C7Point2D(x: 0, y: 0.02),
            C7Point2D(x: 0.12, y: 0.03),
            C7Point2D(x: 0.4, y: 0.76),
            C7Point2D(x: 0.8, y: 0.58),
            C7Point2D(x: 1, y: 0.95)
        ]
        let inputs: [Float16] = (0...1024).flatMap { index -> [Float16] in
            let value = Float(index) / 512 - 0.5
            let alpha: Float = [0, 0.25, 0.5, 1][index % 4]
            return [Float16(value * alpha), Float16((1 - value) * alpha), Float16(value * 0.5 * alpha), Float16(alpha)]
        }
        let source = try makeRGBA16FloatTexture(width: inputs.count / 4, pixels: inputs)

        for order in [C7Curves.CompositionOrder.rgbThenChannels, .channelsThenRGB] {
            for extrapolation in [C7Curves.Extrapolation.clampToEndpoints, .linear] {
                let activeMaster = C7Curves(
                    rgbPoints: points,
                    redPoints: points,
                    greenPoints: [],
                    interpolation: .shapePreserving,
                    extrapolation: extrapolation,
                    compositionOrder: order
                )
                var unitMaster = activeMaster
                unitMaster.rgbPoints = C7Curves().rgbPoints
                var repeatedKnot = unitMaster
                repeatedKnot.redPoints.insert(points[1], at: 1)
                for filter in [activeMaster, unitMaster, repeatedKnot] {
                    let reference = try HarbethIO(element: source, filter: UnpreparedCurves(filter: filter))
                        .renderTexture(profile: .exportQuality)
                    let actual = try HarbethIO(element: source, filter: filter).renderTexture(profile: .exportQuality)
                    let pixels = try rgba16FloatPixels(in: actual)
                    for (index, expected) in try rgba16FloatPixels(in: reference).enumerated() {
                        let tolerance = index % 4 == 3 ? 0 : Float(Float16(expected).ulp)
                        XCTAssertEqual(pixels[index], expected, accuracy: tolerance, "通道分量 \(index)")
                    }
                }
            }
        }
    }

    func testPreparedCurvesSegmentSearchKeepsBoundariesAndCrowdedPoints() throws {
        let coarse = (0..<32).map { index -> C7Point2D in
            let x = Float(index) / 31
            return .init(x: x, y: 0.25 * x + 0.75 * x * x)
        }
        var fine = (0..<31).map { index -> C7Point2D in
            let x = Float(index) / 255
            return .init(x: x, y: 0.7 * x)
        }
        fine.append(.init(x: 1, y: 1))
        var crowded = fine
        crowded[15].x = crowded[14].x + 0.0005
        let nine = (0...8).map { index -> C7Point2D in
            let x = Float(index) / 8
            return .init(x: x, y: 0.65 * x + 0.35 * x * x)
        }
        let curves = C7Curves(
            rgbPoints: nine,
            redPoints: coarse,
            greenPoints: fine,
            bluePoints: crowded,
            interpolation: .shapePreserving,
            extrapolation: .linear,
            compositionOrder: .channelsThenRGB
        )

        let binding = try XCTUnwrap(curves.kernelParameterBindings.first { $0.name == "preparedTangents" })
        guard case .floatArray(let data) = binding.value else { return XCTFail("缺少曲线参数") }
        XCTAssertEqual(data[Int(data[1]) + coarse.count], 32)
        XCTAssertEqual(data[Int(data[2]) + fine.count], 256)
        XCTAssertEqual(data[Int(data[3]) + crowded.count], 0)

        let boundaries = (0...256).map { Float16(Float($0) / 256) }
        let knots = (nine + coarse + fine + crowded).map { Float16($0.x) }
        let probes: [Float16] = (boundaries + knots).flatMap { [$0.nextDown, $0, $0.nextUp] } + [-0.25, 1.5]
        let inputs = probes.enumerated().flatMap { index, value -> [Float16] in
            let alpha: Float16 = [1, 0.5, 0.25, 0][index % 4]
            return [value * alpha, value * alpha, value * alpha, alpha]
        }
        let source = try makeRGBA16FloatTexture(width: probes.count, pixels: inputs)
        let expected = try HarbethIO(element: source, filter: UnpreparedCurves(filter: curves))
            .renderTexture(profile: .exportQuality)
        let actual = try HarbethIO(element: source, filter: curves).renderTexture(profile: .exportQuality)
        let pixels = try rgba16FloatPixels(in: actual)
        for (index, reference) in try rgba16FloatPixels(in: expected).enumerated() {
            let tolerance = index % 4 == 3 ? 0 : Float(Float16(reference).ulp)
            XCTAssertEqual(pixels[index], reference, accuracy: tolerance, "通道分量 \(index)")
        }
    }

    func testPreparedCurvesRefreshAfterPointMutationAndModeSwitch() throws {
        var edit = C7Curves(interpolation: .shapePreserving)
        let original = edit
        edit.redPoints.insert(C7Point2D(x: 0.5, y: 0.2), at: 1)
        let current = C7Curves(redPoints: edit.redPoints, interpolation: .shapePreserving)
        XCTAssertEqual(edit.kernelParameterBindings, current.kernelParameterBindings)
        XCTAssertNotEqual(original.kernelParameterBindings, current.kernelParameterBindings)
        edit.interpolation = .linear
        XCTAssertEqual(edit.kernelParameterBindings, C7Curves(redPoints: edit.redPoints, interpolation: .linear).kernelParameterBindings)
        edit.redPoints[1].y = 0.8
        edit.interpolation = .shapePreserving
        XCTAssertEqual(edit.kernelParameterBindings, C7Curves(redPoints: edit.redPoints, interpolation: .shapePreserving).kernelParameterBindings)

        let source = try makeRGBA16FloatTexture(width: 1, pixels: [0.5, 0.5, 0.5, 1])
        let output = try ImageNode.texture(source).applying(edit).makeFrame(profile: .exportQuality)
        let pixels = try rgba16FloatPixels(in: output.texture)
        XCTAssertEqual(pixels[0], Float(Float16(0.8)), accuracy: 0.001)
        XCTAssertEqual(Array(pixels.dropFirst()), [0.5, 0.5, 1])
    }

    private struct UnpreparedCurves: C7FilterProtocol {
        let filter: C7Curves

        var modifier: ModifierEnum { filter.modifier }
        var memoryAccessPattern: MemoryAccessPattern { filter.memoryAccessPattern }
        var kernelPixelContract: KernelPixelContract { filter.kernelPixelContract }
        var kernelOutputContract: RenderOutputContract { filter.kernelOutputContract }

        var kernelParameterBindings: [KernelParameterBinding] {
            filter.kernelParameterBindings.map { binding in
                if binding.index == 8 {
                    return KernelParameterBinding(name: binding.name, index: 8, stage: .compute, value: .floatArray([0, 0, 0, 0]))
                }
                return binding
            }
        }
    }

    func testCurvesWithEmptyChannelsKeepValidMetalBindings() throws {
        let source = try makeRGBA16FloatTexture(width: 1, pixels: [0.25, 0.5, 0.75, 1])
        for interpolation: C7Curves.Interpolation in [.legacy, .linear, .shapePreserving] {
            let filter = C7Curves(
                rgbPoints: [], redPoints: [], greenPoints: [], bluePoints: [],
                interpolation: interpolation
            )
            let output: MTLTexture = try HarbethIO(element: source, filter: filter).output()
            let pixels = try rgba16FloatPixels(in: output)
            for (actual, expected) in zip(pixels, [Float(0.25), 0.5, 0.75, 1]) {
                XCTAssertEqual(actual, expected, accuracy: 0.002)
            }
        }

        let red = [C7Point2D(x: 0, y: 0), C7Point2D(x: 1, y: 0.5)]
        let filter = C7Curves(rgbPoints: [], redPoints: red, greenPoints: [], bluePoints: [], interpolation: .shapePreserving)
        let output: MTLTexture = try HarbethIO(element: source, filter: filter).output()
        let pixels = try rgba16FloatPixels(in: output)
        for (actual, expected) in zip(pixels, [Float(0.125), 0.5, 0.75, 1]) {
            XCTAssertEqual(actual, expected, accuracy: 0.002)
        }
    }

    func testCurvesCompositionOrderIsExplicitAndShaderBound() throws {
        let rgb = [C7Point2D(x: 0, y: 0), C7Point2D(x: 0.5, y: 0.25), C7Point2D(x: 1, y: 1)]
        let red = [C7Point2D(x: 0, y: 0.3), C7Point2D(x: 1, y: 0.9)]
        let texture = try makeRGBA16FloatTexture(width: 1, pixels: [0.25, 0.5, 0.75, 1])
        for mode: C7Curves.Interpolation in [.linear, .shapePreserving] {
            let filter = C7Curves(rgbPoints: rgb, redPoints: red, interpolation: mode, compositionOrder: .channelsThenRGB)
            let output: MTLTexture = try HarbethIO(element: texture, filter: filter).output()
            let expected = mode == .linear ? Float(0.225) : C7Curves.shapePreservingValue(0.45, points: rgb)
            XCTAssertEqual(try rgba16FloatPixels(in: output)[0], expected, accuracy: 0.002)
        }
        let ordered = C7Curves(rgbPoints: [C7Point2D(x: 0, y: 0), C7Point2D(x: 1, y: 0.5)], redPoints: red,
                               compositionOrder: .channelsThenRGB)
        let output: MTLTexture = try HarbethIO(element: texture, filter: ordered).output()
        XCTAssertEqual(try rgba16FloatPixels(in: output)[0], 0.225, accuracy: 0.002)
    }

    func testShapePreservingCurvesUseStraightColorsAndKeepTransparentPixelsEmpty() throws {
        let points = [C7Point2D(x: 0, y: 0.2), C7Point2D(x: 0.5, y: 0.3), C7Point2D(x: 1, y: 0.9)]
        let texture = try makeRGBA16FloatTexture(width: 2, pixels: [0.125, 0.25, 0.375, 0.5, 0, 0, 0, 0])
        let output: MTLTexture = try HarbethIO(element: texture,
            filter: C7Curves(rgbPoints: points, interpolation: .shapePreserving, compositionOrder: .channelsThenRGB)).output()
        let pixels = try rgba16FloatPixels(in: output)
        for (index, value): (Int, Float) in [Float(0.25), 0.5, 0.75].enumerated() {
            XCTAssertEqual(pixels[index], C7Curves.shapePreservingValue(value, points: points) * 0.5, accuracy: 0.002)
        }
        XCTAssertEqual(pixels[3], 0.5)
        XCTAssertEqual(Array(pixels[4...7]), [0, 0, 0, 0])
    }

    func testShapePreservingCurvesLinearExtrapolationKeepsExtendedPixels() throws {
        let texture = try makeRGBA16FloatTexture(width: 1, pixels: [-0.5, 2, 0.5, 0.4])
        let filter = C7Curves(interpolation: .shapePreserving, extrapolation: .linear, compositionOrder: .channelsThenRGB)
        let output: MTLTexture = try HarbethIO(element: texture, filter: filter).output()
        let pixels = try rgba16FloatPixels(in: output)
        for (actual, expected) in zip(pixels, [Float(-0.5), 2, 0.5, 0.4]) { XCTAssertEqual(actual, expected, accuracy: 0.002) }
        XCTAssertEqual(filter.kernelPixelContract.dynamicRangeBehavior, .preservesExtendedRange)
    }

    func testCurvesClampLowerAndExtrapolateUpperEndpoint() throws {
        let source = try makeRGBA16FloatTexture(width: 2, pixels: [-0.5, 2, 0.5, 1, -0.25, 0.8, 0.1, 0.4])
        let mode = C7Curves.Extrapolation.linearAboveUpperEndpoint
        for interpolation in [C7Curves.Interpolation.linear, .shapePreserving] {
            let filter = C7Curves(interpolation: interpolation, extrapolation: mode)
            let output: MTLTexture = try HarbethIO(element: source, filter: filter).output()
            let pixels = try rgba16FloatPixels(in: output)
            let expected: [Float] = [0, 2, 0.5, 1, 0, 0.8, 0.1, 0.4]
            for (actual, target) in zip(pixels, expected) {
                XCTAssertEqual(actual, target, accuracy: 0.002)
            }
        }
        let points = [C7Point2D(x: 0, y: 0.2), C7Point2D(x: 1, y: 0.9)]
        XCTAssertEqual(C7Curves.shapePreservingValue(-0.5, points: points, extrapolation: mode), 0.2, accuracy: 0.000001)
        XCTAssertEqual(C7Curves.shapePreservingValue(1.5, points: points, extrapolation: mode), 1.25, accuracy: 0.000001)
    }

    func testCurvesMultiPointSegmentsMapActualPixelsContinuously() throws {
        let sourceValues: [UInt8] = [63, 64, 65, 127, 128, 191, 192, 193]
        let sourcePixels = sourceValues.flatMap { [$0, $0, $0, UInt8.max] }
        let source = try makeRGBA8Texture(width: sourceValues.count, pixels: sourcePixels)
        let points = [
            C7Point2D(x: 0, y: 0),
            C7Point2D(x: 0.25, y: 0.75),
            C7Point2D(x: 0.75, y: 0.25),
            C7Point2D(x: 1, y: 1)
        ]
        let output: MTLTexture = try HarbethIO(
            element: source,
            filter: C7Curves(rgbPoints: points, interpolation: .linear)
        ).output()
        let outputPixels = try rgba8Pixels(in: output)
        let outputValues = stride(from: 0, to: outputPixels.count, by: 4).map { outputPixels[$0] }

        XCTAssertEqual(outputValues[1], 191, accuracy: 2)
        XCTAssertEqual(outputValues[4], 127, accuracy: 2)
        XCTAssertEqual(outputValues[6], 64, accuracy: 2)
        XCTAssertLessThanOrEqual(abs(Int(outputValues[0]) - Int(outputValues[1])), 4)
        XCTAssertLessThanOrEqual(abs(Int(outputValues[1]) - Int(outputValues[2])), 4)
        XCTAssertLessThanOrEqual(abs(Int(outputValues[5]) - Int(outputValues[6])), 4)
        XCTAssertLessThanOrEqual(abs(Int(outputValues[6]) - Int(outputValues[7])), 4)
        for index in stride(from: 3, to: outputPixels.count, by: 4) {
            XCTAssertEqual(outputPixels[index], UInt8.max)
        }
    }

    func testLegacyCurvesKeepPreviouslyPersistedMultiPointRendering() throws {
        let source = try makeRGBA8Texture(width: 1, pixels: [77, 77, 77, 255])
        let points = [
            C7Point2D(x: 0, y: 0),
            C7Point2D(x: 0.3, y: 0.2),
            C7Point2D(x: 0.7, y: 0.8),
            C7Point2D(x: 1, y: 1)
        ]
        let legacy: MTLTexture = try HarbethIO(
            element: source,
            filter: C7Curves(rgbPoints: points, interpolation: .legacy)
        ).output()
        let corrected: MTLTexture = try HarbethIO(
            element: source,
            filter: C7Curves(rgbPoints: points, interpolation: .linear)
        ).output()
        let legacyValue = try rgba8Pixels(in: legacy)[0]
        let correctedValue = try rgba8Pixels(in: corrected)[0]

        XCTAssertEqual(legacyValue, 137, accuracy: 3)
        XCTAssertEqual(correctedValue, 52, accuracy: 3)
    }

    func testCurvesKeepSDREndpointsAndVersionHDRExtrapolation() throws {
        let source = try makeRGBA16FloatTexture(width: 1, pixels: [-0.5, 2, 0.5, 0.4])
        let points = [C7Point2D(x: 0, y: 0), C7Point2D(x: 1, y: 1)]
        let sdr: MTLTexture = try HarbethIO(element: source,
            filter: C7Curves(rgbPoints: points, redPoints: points, greenPoints: points,
                             bluePoints: points, interpolation: .linear)).output()
        let hdrFilter = C7Curves(rgbPoints: points, redPoints: points, greenPoints: points,
                                 bluePoints: points, interpolation: .linear, extrapolation: .linear)
        let hdr: MTLTexture = try HarbethIO(element: source, filter: hdrFilter).output()
        let sdrPixel = try rgba16FloatPixels(in: sdr)
        let hdrPixel = try rgba16FloatPixels(in: hdr)

        XCTAssertEqual(sdrPixel[0], 0, accuracy: 0.01)
        XCTAssertEqual(sdrPixel[1], 1, accuracy: 0.01)
        XCTAssertEqual(hdrPixel[0], -0.5, accuracy: 0.01)
        XCTAssertEqual(hdrPixel[1], 2, accuracy: 0.01)
        XCTAssertEqual(hdrPixel[3], 0.4, accuracy: 0.01)
        XCTAssertEqual(hdrFilter.kernelPixelContract.dynamicRangeBehavior, .preservesExtendedRange)
    }

    func testLookupPoliciesPreserveExtendedPixelsWithoutChangingLegacyDefaults() throws {
        let source = try makeRGBA16FloatTexture(width: 1, pixels: [1.5, -0.5, 0.25, 0.4])
        let oneDimensionalTexture = try makeRGBA16FloatTexture(width: 2, pixels: [
            0, 0, 0, 1, 1, 1, 1, 1
        ])
        let oneDimensional = C7LookupTable1D(lookupTexture: oneDimensionalTexture, intensity: 1,
                                              domainPolicy: .preserveOutsideDomain)
        let oneDimensionalOutput: MTLTexture = try HarbethIO(element: source, filter: oneDimensional).output()
        let oneDimensionalPixel = try rgba16FloatPixels(in: oneDimensionalOutput)
        XCTAssertEqual(oneDimensionalPixel[0], 1.5, accuracy: 0.01)
        XCTAssertEqual(oneDimensionalPixel[1], -0.5, accuracy: 0.01)
        XCTAssertEqual(oneDimensionalPixel[3], 0.4, accuracy: 0.01)
        XCTAssertEqual(C7LookupTable1D(lookupTexture: oneDimensionalTexture).domainPolicy, .clampToEdge)
        XCTAssertEqual(oneDimensional.kernelPixelContract.dynamicRangeBehavior, .preservesExtendedRange)

        let lookupPixels = Array(repeating: [Float16](arrayLiteral: 0, 0, 0, 1), count: 512 * 512).flatMap { $0 }
        let twoDimensionalTexture = try makeRGBA16FloatTexture(width: 512, height: 512, pixels: lookupPixels)
        let twoDimensional = C7LookupTable(lookupTexture: twoDimensionalTexture, intensity: 1,
                                            domainPolicy: .preserveOutsideDomain)
        let twoDimensionalOutput: MTLTexture = try HarbethIO(element: source, filter: twoDimensional).output()
        let twoDimensionalPixel = try rgba16FloatPixels(in: twoDimensionalOutput)
        let expected: [Float] = [1.5, -0.5, 0.25, 0.4]
        for index in 0..<4 { XCTAssertEqual(twoDimensionalPixel[index], expected[index], accuracy: 0.01) }
        XCTAssertEqual(C7LookupTable(lookupTexture: twoDimensionalTexture).domainPolicy, .legacy)
    }

    func testColorCubeVersionsDomainClampAndHDRPreservation() throws {
        var values: [Float] = []
        for blue in 0...1 { for green in 0...1 { for red in 0...1 {
            values.append(contentsOf: [Float(red), Float(green), Float(blue), 1])
        } } }
        let resource = C7ColorCube.Resource(dimension: 2,
            data: values.withUnsafeBufferPointer { Data(buffer: $0) })
        let source = try makeRGBA16FloatTexture(width: 1, pixels: [1.5, -0.5, 0.25, 0.6])
        let legacy: MTLTexture = try HarbethIO(element: source,
            filter: C7ColorCube(cubeResource: resource)).output()
        let hdrFilter = C7ColorCube(cubeResource: resource, domainPolicy: .preserveOutsideDomain)
        let hdr: MTLTexture = try HarbethIO(element: source, filter: hdrFilter).output()
        let legacyPixel = try rgba16FloatPixels(in: legacy)
        let hdrPixel = try rgba16FloatPixels(in: hdr)
        XCTAssertEqual(legacyPixel[0], 1, accuracy: 0.01)
        XCTAssertEqual(legacyPixel[1], 0, accuracy: 0.01)
        XCTAssertEqual(hdrPixel[0], 1.5, accuracy: 0.01)
        XCTAssertEqual(hdrPixel[1], -0.5, accuracy: 0.01)
        XCTAssertEqual(hdrPixel[3], 0.6, accuracy: 0.01)
        XCTAssertEqual(hdrFilter.kernelPixelContract.dynamicRangeBehavior, .preservesExtendedRange)
    }

    func testNeighborhoodDetailFiltersDeclareOnePixelHalo() {
        XCTAssertEqual(C7EdgeAwareSharpen(amount: 1).samplingFootprint, .neighborhood(radius: 1))
        XCTAssertEqual(C7SharpenDetail(clarity: 1).samplingFootprint, .neighborhood(radius: 1))
    }

    func testEdgeAwareSharpenKeepsUniformImageIdenticalAtCorners() throws {
        let sourcePixels: [UInt8] = Array(repeating: [128, 128, 128, 255], count: 25).flatMap { $0 }
        let source = try makeRGBA8Texture(width: 5, height: 5, pixels: sourcePixels)
        let output: MTLTexture = try HarbethIO(
            element: source,
            filter: C7EdgeAwareSharpen(amount: 1, edgeThreshold: 0)
        ).output()

        let outputPixels = try rgba8Pixels(in: output)
        for index in stride(from: 0, to: outputPixels.count, by: 4) {
            XCTAssertEqual(outputPixels[index], 128, accuracy: 1)
            XCTAssertEqual(outputPixels[index + 1], 128, accuracy: 1)
            XCTAssertEqual(outputPixels[index + 2], 128, accuracy: 1)
            XCTAssertEqual(outputPixels[index + 3], 255)
        }
    }

    func testDetailSharpeningKeepsUniformExtendedRangeAndAlpha() throws {
        let pixel: [Float16] = [2, -0.25, 0.5, 0.45]
        let source = try makeRGBA16FloatTexture(width: 3, height: 3,
            pixels: Array(repeating: pixel, count: 9).flatMap { $0 })
        for filter: C7FilterProtocol in [
            C7SharpenDetail(sharpen: 1, clarity: 1, detail: 1),
            C7EdgeAwareSharpen(amount: 1, edgeThreshold: 0)
        ] {
            let output: MTLTexture = try HarbethIO(element: source, filter: filter).output()
            let values = try rgba16FloatPixels(in: output)
            XCTAssertEqual(values[0], 2, accuracy: 0.02)
            XCTAssertEqual(values[1], -0.25, accuracy: 0.02)
            XCTAssertEqual(values[2], 0.5, accuracy: 0.02)
            XCTAssertEqual(values[3], 0.45, accuracy: 0.02)
            XCTAssertEqual(filter.kernelPixelContract.dynamicRangeBehavior, .preservesExtendedRange)
        }
    }

    func testSharpenDetailDoesNotInventStructureOnUniformImage() throws {
        let sourcePixels: [UInt8] = Array(repeating: [128, 128, 128, 255], count: 25).flatMap { $0 }
        let source = try makeRGBA8Texture(width: 5, height: 5, pixels: sourcePixels)
        let output: MTLTexture = try HarbethIO(
            element: source,
            filter: C7SharpenDetail(sharpen: 0, clarity: 1, detail: 1)
        ).output()

        let outputPixels = try rgba8Pixels(in: output)
        for index in stride(from: 0, to: outputPixels.count, by: 4) {
            XCTAssertEqual(outputPixels[index], 128, accuracy: 1)
            XCTAssertEqual(outputPixels[index + 1], 128, accuracy: 1)
            XCTAssertEqual(outputPixels[index + 2], 128, accuracy: 1)
            XCTAssertEqual(outputPixels[index + 3], 255)
        }
    }

    func testChannelControlBlendControlsRenderedStrength() throws {
        let sourcePixels: [UInt8] = [50, 75, 100, 128]
        let source = try makeRGBA8Texture(width: 1, pixels: sourcePixels)
        let disabled: MTLTexture = try HarbethIO(
            element: source,
            filter: C7ChannelControl(red: 0.5, green: -0.5, blue: 0, alpha: 0.5, blend: 0)
        ).output()
        let applied: MTLTexture = try HarbethIO(
            element: source,
            filter: C7ChannelControl(red: 0.5, green: -0.5, blue: 0, alpha: 0.5, blend: 1)
        ).output()

        XCTAssertEqual(try rgba8Pixels(in: disabled), sourcePixels)
        let appliedPixels = try rgba8Pixels(in: applied)
        XCTAssertEqual(appliedPixels[0], 38, accuracy: 1)
        XCTAssertEqual(appliedPixels[1], 19, accuracy: 1)
        XCTAssertEqual(appliedPixels[2], 50, accuracy: 1)
        XCTAssertEqual(appliedPixels[3], 64, accuracy: 1)
    }

    func testChannelControlOpacityScalesPremultipliedPixelsThroughBothEntries() throws {
        let source = try makeRGBA8Texture(width: 1, pixels: [100, 150, 200, 255])
        for alpha: Float in [0, 0.18, 0.5, 1] {
            let filter = C7ChannelControl(alpha: alpha, blend: 1)
            let io = try HarbethIO(element: source, filter: filter).renderTexture(profile: .readbackQuality)
            let frame = try ImageNode.texture(source).applying(filter).makeFrame(profile: .readbackQuality)
            for output in [io, frame.texture] {
                let pixels = try rgba8Pixels(in: output)
                for (index, value) in [100, 150, 200, 255].enumerated() {
                    XCTAssertEqual(Int(pixels[index]), Int((Float(value) * alpha).rounded()), accuracy: 1)
                }
            }
            XCTAssertEqual(frame.alphaType, .premultiplied)
        }
    }

    func testChannelControlPartialBlendScalesExistingTransparentPixelsOnce() throws {
        let source = try makeRGBA8Texture(width: 1, pixels: [50, 75, 100, 128])
        let filter = C7ChannelControl(alpha: 0.5, blend: 0.5)
        let frame = try ImageNode.texture(source).applying(filter).makeFrame(profile: .readbackQuality)
        let output = try rgba8Pixels(in: frame.texture)
        for (index, expected) in [38, 56, 75, 96].enumerated() {
            XCTAssertEqual(Int(output[index]), expected, accuracy: 1)
        }
    }

    func testChannelControlOpacityPreservesExtendedRangeAndNegativeColor() throws {
        let source = try makeRGBA16FloatTexture(width: 1, pixels: [-0.1, 1.4, 0.2, 0.5])
        let filter = C7ChannelControl(alpha: 0.5, blend: 1)
        let frame = try ImageNode.texture(source).applying(filter).makeFrame(profile: .readbackQuality)
        let output = try rgba16FloatPixels(in: frame.texture)
        for (index, expected): (Int, Float) in [-0.05, 0.7, 0.1, 0.25].enumerated() {
            XCTAssertEqual(output[index], expected, accuracy: 0.002)
        }
    }

    func testChannelControlFramesCarryTransparentOutputFromOpaqueSource() throws {
        let data = Data([100, 150, 200, 255])
        let provider = try XCTUnwrap(CGDataProvider(data: data as CFData))
        let image = try XCTUnwrap(CGImage(
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ))
        XCTAssertEqual(ImageSource.cgImage(image).alphaType, .alphaIsOne)
        let filters: [C7FilterProtocol] = [C7ChannelControl(alpha: 0.18, blend: 1), C7Brightness(brightness: 0)]
        let node = try ImageNode.cgImage(image).applying(filters: filters).makeFrame(profile: .readbackQuality)
        let io = try FrameRenderer(source: .cgImage(image), filters: filters, profile: .readbackQuality).renderFrame()
        for frame in [node, io] {
            XCTAssertEqual(frame.alphaType, .premultiplied)
            XCTAssertEqual(try XCTUnwrap(frame.texture.c7.toCGImage(alphaType: frame.alphaType)).alphaInfo, .premultipliedLast)
        }
    }

    func testExposureProducesOneStopGainAndPreservesAlpha() throws {
        let source = try makeRGBA8Texture(width: 1, pixels: [64, 64, 64, 123])
        let output: MTLTexture = try HarbethIO(
            element: source,
            filter: C7Exposure(exposure: 1)
        ).output()
        let pixels = try rgba8Pixels(in: output)

        XCTAssertEqual(pixels[0], 128, accuracy: 1)
        XCTAssertEqual(pixels[1], 128, accuracy: 1)
        XCTAssertEqual(pixels[2], 128, accuracy: 1)
        XCTAssertEqual(pixels[3], 123)
    }

    func testWhiteBalanceWarmDirectionRaisesRedRelativeToBlue() throws {
        let source = try makeRGBA8Texture(width: 1, pixels: [128, 128, 128, 211])
        let output: MTLTexture = try HarbethIO(
            element: source,
            filter: C7WhiteBalance(temperature: 6_500, tint: 0)
        ).output()
        let pixels = try rgba8Pixels(in: output)

        XCTAssertGreaterThan(pixels[0], pixels[2])
        XCTAssertEqual(pixels[3], 211)
    }

    func testSelectiveHSLRedChannelDesaturatesRedWithoutShiftingBlue() throws {
        let sourcePixels: [UInt8] = [255, 0, 0, 255, 0, 0, 255, 255]
        let source = try makeRGBA8Texture(width: 2, pixels: sourcePixels)
        var adjustments = Array(repeating: SIMD3<Float>.zero, count: C7SelectiveHSL.channelCount)
        adjustments[0] = SIMD3<Float>(0, -1, 0)
        let output: MTLTexture = try HarbethIO(
            element: source,
            filter: C7SelectiveHSL(adjustments: adjustments)
        ).output()
        let pixels = try rgba8Pixels(in: output)

        let redOutputChroma = Int(pixels[0...2].max()!) - Int(pixels[0...2].min()!)
        XCTAssertLessThanOrEqual(redOutputChroma, 8)
        XCTAssertEqual(Array(pixels[4...7]), Array(sourcePixels[4...7]))
        XCTAssertEqual(pixels[3], 255)
    }

    func testSelectiveHSLPhotographicPreservesGrayAndExtendedRange() throws {
        let source = try makeRGBA16FloatTexture(width: 6, pixels: [
            0, 0, 0, 0.25,
            1, 1, 1, 0.5,
            0.001, 0.0005, 0.0003, 0.41,
            0.18, 0.18, 0.18, 0.7,
            -0.1, -0.1, -0.1, 0.63,
            2, 2, 2, 0.82
        ])
        let baseline = try rgba16FloatPixels(in: source)
        let filter = C7SelectiveHSL(
            adjustments: Array(repeating: SIMD3<Float>(1, 1, 1), count: C7SelectiveHSL.channelCount),
            response: .photographic
        )
        let output = try HarbethIO(element: source, filter: filter).renderTexture(profile: .exportQuality)
        let actual = try rgba16FloatPixels(in: output)

        XCTAssertTrue(actual.allSatisfy(\.isFinite))
        for pixel in [0, 1, 3, 4, 5] {
            for channel in 0..<4 {
                XCTAssertEqual(actual[pixel * 4 + channel], baseline[pixel * 4 + channel])
            }
        }
        XCTAssertLessThan(actual[8] / baseline[8], 1.01)
        for index in stride(from: 3, to: actual.count, by: 4) {
            XCTAssertEqual(actual[index], baseline[index])
        }
    }

    func testSelectiveHSLResponseIsExplicitAndKeepsParameterLayout() {
        let legacy = C7SelectiveHSL()
        let photographic = C7SelectiveHSL(response: .photographic)
        let size = C7Size(width: 4, height: 4)

        XCTAssertEqual(legacy.response, .additive)
        XCTAssertEqual(legacy.makeKernelExecutionPlan(inputSize: size).passes.first?.functionIdentity.primaryName, "C7SelectiveHSL")
        XCTAssertEqual(photographic.makeKernelExecutionPlan(inputSize: size).passes.first?.functionIdentity.primaryName, "C7SelectiveHSLPhotographic")
        XCTAssertEqual(legacy.kernelParameterBindings, photographic.kernelParameterBindings)
        XCTAssertEqual(photographic.memoryAccessPattern, .point)
        XCTAssertTrue(photographic.kernelPixelContract.canAutoTile)
    }

    func testPhotographicNeutralChangesOnlyEligiblePixelsInOnePass() throws {
        let source = try makeRGBA16FloatTexture(width: 9, pixels: [
            0.71, 0.71, 0.71, 1,
            0.355, 0.355, 0.355, 0.5,
            0.12, 0.12, 0.12, 1,
            0.12, 0.34, 0.75, 1,
            1, 1, 1, 1,
            1.4, 1.4, 1.4, 1,
            -0.1, -0.1, -0.1, 1,
            0, 0, 0, 0.34,
            0, 0, 0, 0
        ])
        let filter = C7SelectiveHSL(
            response: .photographicNeutral,
            neutralShadows: SIMD3<Float>(-0.018, 0.005, 0),
            neutralHighlights: SIMD3<Float>(0.065, 0, -0.004)
        )
        let baseline = try rgba16FloatPixels(in: source)
        let rendered = try HarbethIO(element: source, filter: filter).renderTexture(profile: .exportQuality)
        let result = try rgba16FloatPixels(in: rendered)

        XCTAssertEqual(filter.makeKernelExecutionPlan(inputSize: C7Size(width: 9, height: 1)).passes.count, 1)
        XCTAssertTrue(filter.kernelPixelContract.canAutoTile)
        XCTAssertEqual(filter.kernelPixelContract.inputAlphaExpectation, .premultiplied)
        XCTAssertGreaterThan(result[0], baseline[0] + 0.03)
        XCTAssertLessThan(result[8], baseline[8] - 0.01)
        for channel in 0..<3 {
            XCTAssertEqual(result[4 + channel] * 2, result[channel], accuracy: 0.001)
        }
        for channel in 12..<result.count {
            XCTAssertEqual(result[channel], baseline[channel], accuracy: 0.001)
        }
        for index in stride(from: 3, to: result.count, by: 4) {
            XCTAssertEqual(result[index], baseline[index])
        }
    }

    func testPhotographicHueWindowSeparatesWarmAndGreenInputInOnePass() throws {
        let window = try XCTUnwrap(C7SelectiveHSL.HueWindow(
            hueEdges: SIMD4<Float>(44, 57, 96, 118),
            chromaEdges: SIMD2<Float>(0.12, 0.29),
            rotation: 28.8
        ))
        let filter = C7SelectiveHSL(hueWindow: window)
        let source = try makeRGBA16FloatTexture(width: 7, pixels: [
            0.88, 0.87, 0.18, 1,
            0.44, 0.435, 0.09, 0.5,
            0.80, 0.47, 0.17, 1,
            0.52, 0.52, 0.50, 1,
            0.04, 0.04, 0.01, 1,
            1.4, 1.4, 1.4, 1,
            0, 0, 0, 0
        ])
        let before = try rgba16FloatPixels(in: source)
        let output = try HarbethIO(element: source, filter: filter).renderTexture(profile: .exportQuality)
        let after = try rgba16FloatPixels(in: output)

        XCTAssertEqual(filter.makeKernelExecutionPlan(inputSize: C7Size(width: 7, height: 1)).passes.count, 1)
        XCTAssertTrue(filter.kernelPixelContract.canAutoTile)
        XCTAssertLessThan(after[0], before[0] - 0.15)
        for channel in 0..<3 {
            XCTAssertEqual(after[channel], 2 * after[channel + 4], accuracy: 0.002)
        }
        XCTAssertEqual(Array(after[8...]), Array(before[8...]))
        XCTAssertEqual(after[3], before[3])
        XCTAssertEqual(after[7], before[7])
    }

    func testPhotographicNeutralColorWindowUsesOnePassAndPreservesCoverage() throws {
        let hue = try XCTUnwrap(C7SelectiveHSL.HueWindow(
            hueEdges: SIMD4<Float>(22, 34, 46, 65),
            chromaEdges: SIMD2<Float>(0.925, 0.995),
            rotation: 3.8
        ))
        let window = try XCTUnwrap(C7SelectiveHSL.NeutralColorWindow(hueWindow: hue, saturationDelta: -0.04))
        XCTAssertNil(C7SelectiveHSL.NeutralColorWindow(hueWindow: hue, saturationDelta: .nan))
        let source = try makeRGBA16FloatTexture(width: 7, pixels: [
            0.99, 0.60, 0.01, 1,
            0.495, 0.30, 0.005, 0.5,
            0.78, 0.51, 0.32, 1,
            0.72, 0.72, 0.72, 1,
            0.05, 0.35, 1, 1,
            1.7, 1.7, 1.7, 1,
            0, 0, 0, 0
        ])
        let prior = C7SelectiveHSL(response: .photographicNeutral, neutralHighlights: SIMD3(0.01, 0, -0.01))
        let filter = C7SelectiveHSL(
            response: .photographicNeutral,
            neutralHighlights: prior.neutralHighlights,
            neutralColorWindow: window
        )
        let size = C7Size(width: 7, height: 1)
        let legacyPlan = prior.makeKernelExecutionPlan(inputSize: size)
        let plan = filter.makeKernelExecutionPlan(inputSize: size)
        XCTAssertEqual(legacyPlan.passes.first?.functionIdentity.primaryName, "C7SelectiveHSLPhotographicNeutral")
        XCTAssertEqual(plan.passes.first?.functionIdentity.primaryName, "C7SelectiveHSLPhotographicNeutralColorWindow")
        XCTAssertEqual(plan.passes.count, 1)
        XCTAssertEqual(filter.kernelParameterBindings.map(\.index), [0, 1, 2, 3, 4, 5, 12])
        XCTAssertEqual(filter.kernelPixelContract, prior.kernelPixelContract)

        let old = try HarbethIO(element: source, filter: prior).renderTexture(profile: .exportQuality)
        let current = try HarbethIO(element: source, filter: filter).renderTexture(profile: .exportQuality)
        let before = try rgba16FloatPixels(in: old)
        let after = try rgba16FloatPixels(in: current)
        XCTAssertGreaterThan(after[1], before[1] + 0.025)
        XCTAssertGreaterThan(after[2], before[2] + 0.01)
        XCTAssertEqual(Array(after[8...]), Array(before[8...]))
        XCTAssertEqual(after[3], before[3])
        XCTAssertEqual(after[7], before[7])
        for channel in 0..<3 {
            XCTAssertEqual(after[channel], 2 * after[channel + 4], accuracy: 0.002)
        }
    }

    func testLabHighlightMappingKeepsExtendedChannelsAndCoverage() throws {
        let source = try makeRGBA16FloatTexture(width: 4, pixels: [
            0.64, 0.83, 1.07, 1,
            0.32, 0.415, 0.535, 0.5,
            1.08, 1.08, 1.08, 1,
            1.07, 0.85, 0.64, 1,
        ])
        func window(mapsHighlights: Bool?) throws -> C7SelectiveHSL.LabColorWindow {
            let correction = try XCTUnwrap(C7SelectiveHSL.LabColorCorrection(
                hueEdges: SIMD4(225, 241, 270, 290),
                chromaEdges: SIMD2(8, 15),
                lightnessEdges: SIMD2(89, 96),
                delta: SIMD3(0.45, 1.1, 9),
                minimumLightnessEdges: SIMD2(65, 73),
                chromaFadeEdges: SIMD2(34, 45),
                mapsHighlightsAtGamutBoundary: mapsHighlights
            ))
            return try XCTUnwrap(C7SelectiveHSL.LabColorWindow(
                hueEdges: SIMD4(220, 240, 270, 300), chromaEdges: SIMD2(8, 10),
                highlightEdges: SIMD2(70, 90), low: SIMD3(0, 0, 0), high: SIMD3(90, 0, 0),
                corrections: [correction]
            ))
        }
        let baseline = C7SelectiveHSL(response: .photographicNeutral, labColorWindow: try window(mapsHighlights: nil))
        let adjusted = C7SelectiveHSL(response: .photographicNeutral, labColorWindow: try window(mapsHighlights: true))
        let before = try rgba16FloatPixels(in: HarbethIO(element: source, filter: baseline).renderTexture(profile: .exportQuality))
        let after = try rgba16FloatPixels(in: HarbethIO(element: source, filter: adjusted).renderTexture(profile: .exportQuality))
        let redDifference = abs(after[0] - before[0])
        let greenDifference = abs(after[1] - before[1])
        XCTAssertGreaterThan(redDifference + greenDifference, 0.01)
        XCTAssertEqual(after[2], before[2])
        XCTAssertEqual(after[3], before[3])
        XCTAssertEqual(after[6], before[6])
        XCTAssertEqual(after[7], before[7])
        XCTAssertEqual(Array(after.dropFirst(8)), Array(before.dropFirst(8)))
        for channel in 0..<3 {
            XCTAssertEqual(after[channel], 2 * after[channel + 4], accuracy: 0.002)
        }
    }

    func testPhotographicHighlightNeutralizationKeepsCoverageAndExtendedBlue() throws {
        let highlights = try XCTUnwrap(C7SelectiveHSL.HighlightNeutralization(
            amount: 0.65,
            greenEdges: SIMD2(0.74, 0.93),
            blueEdges: SIMD2(0.82, 0.97),
            chromaEdges: SIMD4(0.012, 0.065, 0.25, 0.42),
            cyanEdges: SIMD2(0.30, 0.58)
        ))
        let source = try makeRGBA16FloatTexture(width: 6, pixels: [
            0.81, 0.93, 1.12, 1,
            0.405, 0.465, 0.56, 0.5,
            0.92, 0.88, 0.80, 1,
            0.29, 0.55, 0.95, 1,
            0.94, 0.94, 0.94, 1,
            0, 0, 0, 0,
        ])
        let reference = C7SelectiveHSL(response: .photographicNeutral)
        let filter = C7SelectiveHSL(highlightNeutralization: highlights)
        XCTAssertEqual(
            filter.makeKernelExecutionPlan(inputSize: C7Size(width: 6, height: 1)).passes
                .map { $0.functionIdentity.primaryName },
            ["C7SelectiveHSLPhotographicHighlights"]
        )
        let baseline = try HarbethIO(element: source, filter: reference).renderTexture(profile: .exportQuality)
        let adjusted = try HarbethIO(element: source, filter: filter).renderTexture(profile: .exportQuality)
        let before = try rgba16FloatPixels(in: baseline)
        let after = try rgba16FloatPixels(in: adjusted)
        XCTAssertGreaterThan(after[0], before[0] + 0.09)
        XCTAssertGreaterThan(after[1], before[1] + 0.03)
        XCTAssertEqual(after[2], before[2])
        XCTAssertEqual(after[3], before[3])
        XCTAssertEqual(after[7], before[7])
        XCTAssertEqual(Array(after.dropFirst(8)), Array(before.dropFirst(8)))
        for channel in 0..<3 {
            XCTAssertEqual(after[channel], 2 * after[channel + 4], accuracy: 0.002)
        }
    }

    func testPhotographicHighlightNeutralizationNarrowsChromaOnlyBelowFullTone() throws {
        let source = try makeRGBA16FloatTexture(width: 3, pixels: [
            0.65, 0.73, 0.80, 1,
            0.60, 0.74, 0.88, 1,
            0.78, 0.94, 1.09, 1,
        ])
        let render: (Float) throws -> [Float] = { scale in
            let window = try XCTUnwrap(C7SelectiveHSL.HighlightNeutralization(
                amount: 0.65,
                greenEdges: SIMD2(0.45, 0.91),
                blueEdges: SIMD2(0.58, 0.84),
                chromaEdges: SIMD4(0.012, 0.065, 0.25, 0.42),
                cyanEdges: SIMD2(0.25, 0.51),
                lowerToneChromaScale: scale
            ))
            let filter = C7SelectiveHSL(highlightNeutralization: window)
            let frame = try HarbethIO(element: source, filter: filter).renderTexture(profile: .exportQuality)
            return try self.rgba16FloatPixels(in: frame)
        }
        let wide = try render(1)
        let narrow = try render(0.29)
        XCTAssertGreaterThan(narrow[0], 0.69)
        XCTAssertLessThan(narrow[4], wide[4] - 0.03)
        XCTAssertEqual(narrow[4], 0.60, accuracy: 0.002)
        XCTAssertEqual(Array(narrow.dropFirst(8)), Array(wide.dropFirst(8)))
    }

    func testPhotographicHighlightsCanExpandChromaWithLimitedGreenGain() throws {
        let source = try makeRGBA16FloatTexture(width: 4, pixels: [
            0.56, 0.90, 1.02, 1,
            0.62, 0.74, 0.90, 1,
            0.25, 0.47, 0.96, 1,
            0.28, 0.45, 0.51, 0.5,
        ])
        let upper = try XCTUnwrap(C7SelectiveHSL.HighlightNeutralization.UpperToneExpansion(
            greenEdges: SIMD2(0.79, 0.89), chromaFadeOffsets: SIMD2(0.16, 0.22), greenAmount: 0.28
        ))
        let render: (C7SelectiveHSL.HighlightNeutralization.UpperToneExpansion?) throws -> [Float] = { expansion in
            let parameters = try XCTUnwrap(C7SelectiveHSL.HighlightNeutralization(
                amount: 0.65, greenEdges: SIMD2(0.45, 0.91), blueEdges: SIMD2(0.58, 0.84),
                chromaEdges: SIMD4(0.012, 0.065, 0.25, 0.42), cyanEdges: SIMD2(0.25, 0.51),
                lowerToneChromaScale: 0.29, upperToneExpansion: expansion
            ))
            let stage = C7SelectiveHSL(highlightNeutralization: parameters)
            let result = try HarbethIO(element: source, filter: stage).renderTexture(profile: .exportQuality)
            return try self.rgba16FloatPixels(in: result)
        }
        let original = try render(nil)
        let fitted = try render(upper)
        XCTAssertGreaterThan(fitted[0], original[0] + 0.13)
        XCTAssertGreaterThan(fitted[1], original[1])
        XCTAssertLessThan(fitted[1], original[1] + 0.04)
        XCTAssertEqual(fitted[2], original[2])
        XCTAssertEqual(fitted[3], original[3])
        XCTAssertEqual(Array(fitted[4..<12]), Array(original[4..<12]))
        for c in 0..<4 {
            XCTAssertEqual(fitted[12 + c] * 2, fitted[c], accuracy: 0.002)
        }
    }

    func testPhotographicHighlightsExtendOnlyForClippedBlue() throws {
        let source = try makeRGBA16FloatTexture(width: 4, pixels: [
            0.51, 0.815, 1.02, 1,
            0.41, 0.775, 0.90, 1,
            0.18, 0.42, 1, 1,
            0.255, 0.4075, 0.51, 0.5,
        ])
        let render: (SIMD4<Float>?) throws -> [Float] = { clip in
            let upper = try XCTUnwrap(C7SelectiveHSL.HighlightNeutralization.UpperToneExpansion(
                greenEdges: SIMD2(0.69, 0.95), chromaFadeOffsets: SIMD2(0.14, 0.22),
                greenAmount: 0.28, blueClipExpansion: clip
            ))
            let parameters = try XCTUnwrap(C7SelectiveHSL.HighlightNeutralization(
                amount: 0.65, greenEdges: SIMD2(0.45, 0.91), blueEdges: SIMD2(0.58, 0.84),
                chromaEdges: SIMD4(0.012, 0.065, 0.25, 0.42), cyanEdges: SIMD2(0.25, 0.51),
                lowerToneChromaScale: 0.29, upperToneExpansion: upper
            ))
            let stage = C7SelectiveHSL(highlightNeutralization: parameters)
            let result = try HarbethIO(element: source, filter: stage).renderTexture(profile: .exportQuality)
            return try self.rgba16FloatPixels(in: result)
        }
        let original = try render(nil)
        let fitted = try render(SIMD4(0.97, 0.998, 0.13, 0.30))
        XCTAssertGreaterThan(fitted[0], original[0] + 0.12)
        XCTAssertEqual(fitted[2], original[2])
        XCTAssertEqual(fitted[3], original[3])
        XCTAssertEqual(Array(fitted[4..<12]), Array(original[4..<12]))
        for c in 0..<4 {
            XCTAssertEqual(fitted[12 + c] * 2, fitted[c], accuracy: 0.002)
        }
    }

    func testPhotographicColorWindowCanDesaturateOnlyBrighterSamples() throws {
        let hue = try XCTUnwrap(C7SelectiveHSL.HueWindow(
            hueEdges: SIMD4(187, 195, 211, 224), chromaEdges: SIMD2(0.29, 0.44), rotation: 0.15
        ))
        let source = try makeRGBA16FloatTexture(width: 4, pixels: [
            0.18, 0.38, 0.58, 1,
            0.38, 0.63, 0.88, 1,
            0.00, 0.60, 1.00, 1,
            0.19, 0.315, 0.44, 0.5,
        ])
        let apply: (SIMD3<Float>?) throws -> [Float] = { correction in
            let window = try XCTUnwrap(C7SelectiveHSL.NeutralColorWindow(
                hueWindow: hue, saturationDelta: -0.033,
                saturationFadeRange: SIMD2(0.86, 0.98), lightnessDelta: 0.004,
                lightnessSaturationAdjustment: correction
            ))
            let stage = C7SelectiveHSL(response: .photographicNeutral, neutralColorWindow: window)
            let result = try HarbethIO(element: source, filter: stage).renderTexture(profile: .exportQuality)
            return try self.rgba16FloatPixels(in: result)
        }
        let baseline = try apply(nil)
        let tuned = try apply(SIMD3(0.445, 0.615, -0.105))
        XCTAssertEqual(Array(tuned[0..<4]), Array(baseline[0..<4]))
        XCTAssertEqual(Array(tuned[8..<12]), Array(baseline[8..<12]))
        XCTAssertGreaterThan(tuned[4], baseline[4] + 0.025)
        XCTAssertLessThan(tuned[6], baseline[6] - 0.025)
        for channel in 0..<4 {
            XCTAssertEqual(tuned[12 + channel] * 2, tuned[4 + channel], accuracy: 0.002)
        }
    }

    func testPhotographicNeutralWindowFadesOutAtHighSaturation() throws {
        let hue = try XCTUnwrap(C7SelectiveHSL.HueWindow(
            hueEdges: SIMD4<Float>(184, 195, 212, 224),
            chromaEdges: SIMD2<Float>(0.24, 0.38),
            rotation: 0
        ))
        let window = try XCTUnwrap(C7SelectiveHSL.NeutralColorWindow(
            hueWindow: hue,
            saturationDelta: 0,
            saturationFadeRange: SIMD2<Float>(0.875, 0.96875),
            lightnessDelta: 0.0625
        ))
        XCTAssertNil(C7SelectiveHSL.NeutralColorWindow(
            hueWindow: hue, saturationDelta: 0, saturationFadeRange: SIMD2<Float>(0.9, 0.8)
        ))
        let prior = C7SelectiveHSL(response: .photographicNeutral)
        let filter = C7SelectiveHSL(response: .photographicNeutral, neutralColorWindow: window)
        let source = try makeRGBA16FloatTexture(width: 6, pixels: [
            0.18, 0.58, 0.82, 1,
            0.09, 0.29, 0.41, 0.5,
            0.004, 0.444, 0.66, 1,
            0.65, 0.28, 0.35, 1,
            1.4, 1.4, 1.4, 1,
            0, 0, 0, 0
        ])
        let size = C7Size(width: 6, height: 1)
        XCTAssertEqual(filter.makeKernelExecutionPlan(inputSize: size).passes.count, 1)
        let old = try HarbethIO(element: source, filter: prior).renderTexture(profile: .exportQuality)
        let current = try HarbethIO(element: source, filter: filter).renderTexture(profile: .exportQuality)
        let before = try rgba16FloatPixels(in: old)
        let after = try rgba16FloatPixels(in: current)
        XCTAssertGreaterThan(after[0], before[0] + 0.04)
        XCTAssertEqual(after[3], before[3])
        XCTAssertEqual(after[7], before[7])
        XCTAssertEqual(Array(after[8...]), Array(before[8...]))
        for channel in 0..<3 {
            XCTAssertEqual(after[channel], 2 * after[channel + 4], accuracy: 0.002)
        }
    }

    func testColorGradingShadowTintWeightsDarkPixelsMoreThanHighlights() throws {
        let source = try makeRGBA8Texture(
            width: 2,
            pixels: [64, 64, 64, 151, 192, 192, 192, 187]
        )
        let output: MTLTexture = try HarbethIO(
            element: source,
            filter: C7ColorGrading(
                shadows: SIMD3<Float>(240, 1, 0),
                blending: 0.5
            )
        ).output()
        let pixels = try rgba8Pixels(in: output)
        let darkBlueBias = Int(pixels[2]) - Int(pixels[0])
        let brightBlueBias = Int(pixels[6]) - Int(pixels[4])

        XCTAssertGreaterThan(darkBlueBias, brightBlueBias)
        XCTAssertEqual(pixels[3], 151)
        XCTAssertEqual(pixels[7], 187)
    }

    func testOutputQuantizationIsDeterministicWithoutDitherAndPreservesAlpha() throws {
        let source = try makeRGBA8Texture(width: 1, pixels: [100, 100, 100, 123])
        let output: MTLTexture = try HarbethIO(
            element: source,
            filter: C7OutputQuantization(bitDepth: 4, pattern: .none)
        ).output()

        XCTAssertEqual(try rgba8Pixels(in: output), [102, 102, 102, 123])
    }

    func testOutputQuantizationRegionsMatchFullFrameThroughBothEntries() throws {
        let width = 37, height = 29
        let values = quantizationFixture(width: width, height: height)
        let source = try makeRGBA16FloatTexture(width: width, height: height, pixels: values)
        for pattern in [ImageDitherPattern.none, .ordered2x2, .ordered4x4, .ordered8x8, .interleavedGradient] {
            let base = C7OutputQuantization(bitDepth: 3, pattern: pattern, seed: 71)
            let full = try rgba16FloatPixels(in: HarbethIO(element: source, filter: base).renderTexture(profile: .exportQuality))
            for region in [(5, 7, 17, 11), (2, 3, 15, 13), (16, 12, 21, 17)] {
                let (x, y, w, h) = region
                let input = quantizationCrop(values, width: width, x: x, y: y, w: w, h: h)
                let tile = try makeRGBA16FloatTexture(width: w, height: h, pixels: input)
                let filter = QuantizationRegionFilter(base: base, origin: SIMD2<Float>(Float(x), Float(y)), logicalSize: SIMD2<Float>(Float(width), Float(height)))
                let expected = quantizationCrop(full.map(Float16.init), width: width, x: x, y: y, w: w, h: h).map(Float.init)
                let io = try HarbethIO(element: tile, filter: filter).renderTexture(profile: .exportQuality)
                let node = try ImageNode.texture(tile).applying(filter).makeFrame(profile: .exportQuality)
                XCTAssertEqual(try rgba16FloatPixels(in: io), expected, "区域输出必须使用全图坐标")
                XCTAssertEqual(try rgba16FloatPixels(in: node.texture), expected)
            }
        }
    }

    func testOutputQuantizationPatternsPreserveEveryAlphaPixel() throws {
        let width = 7, height = 5
        let values = quantizationFixture(width: width, height: height)
        let source = try makeRGBA16FloatTexture(width: width, height: height, pixels: values)
        for pattern in [ImageDitherPattern.none, .ordered2x2, .ordered4x4, .ordered8x8, .interleavedGradient] {
            let filter = C7OutputQuantization(bitDepth: 2, pattern: pattern, seed: 41)
            let output = try rgba16FloatPixels(in: HarbethIO(element: source, filter: filter).renderTexture(profile: .exportQuality))
            for index in stride(from: 3, to: values.count, by: 4) {
                XCTAssertEqual(output[index], Float(values[index]))
            }
        }
    }

    func testOutputQuantizationZeroStrengthIgnoresPatternSeedAndRegionOrigin() throws {
        let values = quantizationFixture(width: 7, height: 5)
        let source = try makeRGBA16FloatTexture(width: 7, height: 5, pixels: values)
        let expected = try rgba16FloatPixels(in: HarbethIO(element: source, filter: C7OutputQuantization(bitDepth: 4, pattern: .none)).renderTexture(profile: .exportQuality))
        for pattern in [ImageDitherPattern.ordered2x2, .ordered4x4, .ordered8x8, .interleavedGradient] {
            for seed: UInt32 in [0, 71] {
                let filter = QuantizationRegionFilter(base: C7OutputQuantization(bitDepth: 4, pattern: pattern, strength: 0, seed: seed), origin: SIMD2<Float>(13, 9), logicalSize: SIMD2<Float>(37, 29))
                XCTAssertEqual(try rgba16FloatPixels(in: HarbethIO(element: source, filter: filter).renderTexture(profile: .exportQuality)), expected)
            }
        }
    }

    func testOutputQuantizationRegionSeedReplayIsDeterministic() throws {
        let source = try makeRGBA16FloatTexture(width: 7, height: 5, pixels: quantizationFixture(width: 7, height: 5))
        for pattern in [ImageDitherPattern.ordered2x2, .ordered4x4, .ordered8x8, .interleavedGradient] {
            let filter = QuantizationRegionFilter(base: C7OutputQuantization(bitDepth: 3, pattern: pattern, seed: 71), origin: SIMD2<Float>(5, 7), logicalSize: SIMD2<Float>(37, 29))
            let first = try rgba16FloatPixels(in: HarbethIO(element: source, filter: filter).renderTexture(profile: .exportQuality))
            let second = try rgba16FloatPixels(in: HarbethIO(element: source, filter: filter).renderTexture(profile: .exportQuality))
            XCTAssertEqual(first, second)
        }
    }

    func testOutputQuantizationOrderedMatricesMatchIndependentThresholdOracle() throws {
        let matrices: [(ImageDitherPattern, Int, [Int])] = [
            (.ordered2x2, 2, [0, 2, 3, 1]),
            (.ordered4x4, 4, [0, 8, 2, 10, 12, 4, 14, 6, 3, 11, 1, 9, 15, 7, 13, 5]),
            (.ordered8x8, 8, [
                0, 32, 8, 40, 2, 34, 10, 42,
                48, 16, 56, 24, 50, 18, 58, 26,
                12, 44, 4, 36, 14, 46, 6, 38,
                60, 28, 52, 20, 62, 30, 54, 22,
                3, 35, 11, 43, 1, 33, 9, 41,
                51, 19, 59, 27, 49, 17, 57, 25,
                15, 47, 7, 39, 13, 45, 5, 37,
                63, 31, 55, 23, 61, 29, 53, 21
            ])
        ]
        for (pattern, edge, ranks) in matrices {
            for step in 0..<ranks.count {
                let value = Float16(Float(step) + 0.5) / Float16(ranks.count)
                let pixels = (0..<ranks.count).flatMap { _ in [value, value, value, Float16(0.25)] }
                let source = try makeRGBA16FloatTexture(width: edge, height: edge, pixels: pixels)
                let output = try rgba16FloatPixels(in: HarbethIO(
                    element: source,
                    filter: C7OutputQuantization(bitDepth: 1, pattern: pattern)
                ).renderTexture(profile: .exportQuality))
                for (index, rank) in ranks.enumerated() {
                    let expected: Float = step + rank + 1 >= ranks.count ? 1 : 0
                    for channel in 0..<3 {
                        XCTAssertEqual(output[index * 4 + channel], expected, "矩阵阈值或朝向不一致")
                    }
                    XCTAssertEqual(output[index * 4 + 3], 0.25)
                }
            }
        }
    }

    func testOutputQuantizationPatternContractsRoundTripWithStableFactors() throws {
        let cases: [(ImageDitherPattern, Float)] = [
            (.none, 0), (.ordered4x4, 1), (.interleavedGradient, 2),
            (.ordered2x2, 3), (.ordered8x8, 4)
        ]
        for (pattern, factor) in cases {
            let contract = OutputQuantizationContract(bitDepth: 3, ditherPattern: pattern, strength: 0.75, seed: 71)
            let restored = try JSONDecoder().decode(OutputQuantizationContract.self, from: JSONEncoder().encode(contract))
            XCTAssertEqual(restored, contract)
            XCTAssertEqual(C7OutputQuantization(contract: restored).factors, [3, factor, 0.75, 71])
        }
    }

    func testOrderedDitherSinglePixelMatchesExistingPremultipliedChain() throws {
        let source = try makeRGBA16FloatTexture(width: 19, height: 17, pixels: orderedDitherFixture(width: 19, height: 17))
        for pattern: ImageDitherPattern in [.none, .ordered2x2, .ordered4x4, .ordered8x8, .interleavedGradient] {
            let reference = try HarbethIO(element: source, filters: [
                C7UnpremultiplyAlpha(), C7OutputQuantization(bitDepth: 3, pattern: pattern, seed: 71), C7PremultiplyAlpha()
            ]).renderTexture(profile: .exportQuality)
            let actual = try HarbethIO(element: source, filter: C7OrderedDither(pattern: pattern, seed: 71))
                .renderTexture(profile: .exportQuality)
            XCTAssertEqual(try rgba16FloatPixels(in: actual), try rgba16FloatPixels(in: reference))
        }
    }

    func testOrderedDitherCellAverageMatchesIndependentScalarOracleAndPreservesAlpha() throws {
        let width = 19, height = 17
        let input = orderedDitherFixture(width: width, height: height)
        let source = try makeRGBA16FloatTexture(width: width, height: height, pixels: input)
        for size in [1, 3, 7, 32] {
            let output = try rgba16FloatPixels(in: HarbethIO(element: source,
                filter: C7OrderedDither(levels: 5, pixelSize: size, pattern: .none)).renderTexture(profile: .exportQuality))
            for y in 0..<height {
                for x in 0..<width {
                    let index = (y * width + x) * 4
                    var sum = [Double](repeating: 0, count: 3)
                    var weight = 0.0
                    for sy in (y / size * size)..<min(height, (y / size + 1) * size) {
                        for sx in (x / size * size)..<min(width, (x / size + 1) * size) {
                            let sample = (sy * width + sx) * 4
                            let alpha = Double(input[sample + 3])
                            if alpha > 0 {
                                weight += alpha
                                for channel in 0..<3 { sum[channel] += Double(input[sample + channel]) }
                            }
                        }
                    }
                    for channel in 0..<3 {
                        let mean = Float16(weight > 0.0001 ? sum[channel] / weight : 0)
                        let level = Float16(floor(Double(mean) * 4 + 0.5) / 4)
                        let expected = Float(level * input[index + 3])
                        XCTAssertEqual(output[index + channel], expected, accuracy: 0.0005)
                    }
                    XCTAssertEqual(output[index + 3], Float(input[index + 3]))
                }
            }
        }
    }

    func testOrderedDitherNonAlignedRegionsUseCompleteCellHaloThroughBothEntries() throws {
        let width = 45, height = 35
        let values = orderedDitherFixture(width: width, height: height)
        let source = try makeRGBA16FloatTexture(width: width, height: height, pixels: values)
        for size in [3, 7, 32] {
            for pattern: ImageDitherPattern in [.ordered2x2, .ordered4x4, .ordered8x8] {
                let base = C7OrderedDither(levels: 5, pixelSize: size, pattern: pattern, seed: 71)
                let full = try rgba16FloatPixels(in: HarbethIO(element: source, filter: base).renderTexture(profile: .exportQuality))
                for (x, y, w, h) in [(1, 2, 11, 9), (17, 13, 13, 11), (38, 27, 7, 8)] {
                    let radius = size - 1
                    let ix = max(0, x - radius), iy = max(0, y - radius)
                    let iw = min(width, x + w + radius) - ix, ih = min(height, y + h + radius) - iy
                    let data = quantizationCrop(values, width: width, x: ix, y: iy, w: iw, h: ih)
                    let tile = try makeRGBA16FloatTexture(width: iw, height: ih, pixels: data)
                    let filter = QuantizationRegionFilter(base: base, origin: SIMD2<Float>(Float(ix), Float(iy)), logicalSize: SIMD2<Float>(Float(width), Float(height)))
                    let io = try rgba16FloatPixels(in: HarbethIO(element: tile, filter: filter).renderTexture(profile: .exportQuality))
                    let node = try ImageNode.texture(tile).applying(filter).makeFrame(profile: .exportQuality)
                    let expected = quantizationCrop(full.map(Float16.init), width: width, x: x, y: y, w: w, h: h)
                    XCTAssertEqual(quantizationCrop(io.map(Float16.init), width: iw, x: x - ix, y: y - iy, w: w, h: h), expected)
                    XCTAssertEqual(quantizationCrop(try rgba16FloatPixels(in: node.texture).map(Float16.init), width: iw, x: x - ix, y: y - iy, w: w, h: h), expected)
                }
            }
        }
    }

    func testOrderedDitherTransparentCellsRejectHiddenRGB() throws {
        let pixels = (0..<(9 * 7)).flatMap { _ in [Float16(0.75), Float16(0.25), Float16(0.5), Float16.zero] }
        let source = try makeRGBA16FloatTexture(width: 9, height: 7, pixels: pixels)
        for size in [3, 32] {
            let filter = C7OrderedDither(levels: 3, pixelSize: size, pattern: .ordered8x8)
            let output = try rgba16FloatPixels(in: HarbethIO(element: source, filter: filter).renderTexture(profile: .exportQuality))
            XCTAssertEqual(output, [Float](repeating: 0, count: pixels.count))
        }
    }

    func testGrayedModesPreservePartialAndZeroAlphaThroughBothEntries() throws {
        let pixels: [Float16] = [0.0625, 0.125, 0.1875, 0.25, 0.125, 0.25, 0.375, 0.5, 0.25, 0.5, 0.75, 1, 0, 0, 0, 0]
        let source = try makeRGBA16FloatTexture(width: 4, height: 1, pixels: pixels)
        let modes: [C7Grayed.GrayedMode] = [.luminosity, .desaturation, .average, .maximum, .minimum, .singleChannel(.red), .singleChannel(.green), .singleChannel(.blue)]
        for mode in modes {
            for intensity: Float in [0, 0.37, 1] {
                var filter = C7Grayed(with: mode)
                filter.intensity = intensity
                let io = try rgba16FloatPixels(in: HarbethIO(element: source, filter: filter).renderTexture(profile: .exportQuality))
                let frame = try ImageNode.texture(source).applying(filter).makeFrame(profile: .exportQuality)
                let node = try rgba16FloatPixels(in: frame.texture)
                for index in stride(from: 3, to: pixels.count, by: 4) {
                    XCTAssertEqual(io[index], Float(pixels[index]), "去色不能把原Alpha向不透明混合")
                    XCTAssertEqual(node[index], Float(pixels[index]))
                }
                if intensity == 0 { XCTAssertEqual(io, pixels.map(Float.init)) }
            }
        }
    }

    func testGrayedOpaqueRGBRemainsTheExistingAlgorithm() throws {
        let source = try makeRGBA16FloatTexture(width: 1, height: 1, pixels: [0.25, 0.5, 0.75, 1])
        let cases: [(C7Grayed.GrayedMode, Float)] = [
            (.luminosity, 0.45375), (.desaturation, 0.5), (.average, 0.5),
            (.maximum, 0.75), (.minimum, 0.25),
            (.singleChannel(.red), 0.25), (.singleChannel(.green), 0.5), (.singleChannel(.blue), 0.75)
        ]
        for (mode, expected) in cases {
            let pixels = try rgba16FloatPixels(in: HarbethIO(element: source, filter: C7Grayed(with: mode)).renderTexture(profile: .exportQuality))
            for channel in 0..<3 { XCTAssertEqual(pixels[channel], expected, accuracy: 0.0005) }
            XCTAssertEqual(pixels[3], 1)
        }
    }

    private func orderedDitherFixture(width: Int, height: Int) -> [Float16] {
        (0..<(width * height)).flatMap { index -> [Float16] in
            let x = index % width, y = index / width
            let alpha: Float = (x + y) % 7 == 0 ? 0 : Float((x + y) % 3 + 1) / 4
            return [Float16(Float(x % 8) / 8 * alpha), Float16(Float(y % 8) / 8 * alpha), Float16(0.5 * alpha), Float16(alpha)]
        }
    }

    private func quantizationFixture(width: Int, height: Int) -> [Float16] {
        (0..<(width * height)).flatMap { index -> [Float16] in
            let x = index % width, y = index / width
            return [Float16(Float(x % 13) / 12), Float16(Float(y % 9) / 8), Float16(0.5), Float16(Float((x + y) % 5) / 4)]
        }
    }

    private func quantizationCrop(_ pixels: [Float16], width: Int, x: Int, y: Int, w: Int, h: Int) -> [Float16] {
        (y..<(y + h)).flatMap { row in Array(pixels[(row * width + x) * 4..<(row * width + x + w) * 4]) }
    }

    private func makeRGBA8Texture(width: Int, height: Int = 1, pixels: [UInt8]) throws -> MTLTexture {
        guard pixels.count == width * height * 4 else {
            throw HarbethError.filterParameterInvalid("RGBA8 dimensions do not match the pixel count.")
        }
        let texture = try makeTexture(pixelFormat: .rgba8Unorm, width: width, height: height)
        texture.replace(
            region: MTLRegionMake2D(0, 0, width, height),
            mipmapLevel: 0,
            withBytes: pixels,
            bytesPerRow: width * 4
        )
        return texture
    }

    private func makeRGBA16FloatTexture(width: Int, height: Int = 1, pixels: [Float16]) throws -> MTLTexture {
        guard pixels.count == width * height * 4 else {
            throw HarbethError.filterParameterInvalid("RGBA16Float dimensions do not match the pixel count.")
        }
        let texture = try makeTexture(pixelFormat: .rgba16Float, width: width, height: height)
        pixels.withUnsafeBytes { bytes in
            texture.replace(
                region: MTLRegionMake2D(0, 0, width, height),
                mipmapLevel: 0,
                withBytes: bytes.baseAddress!,
                bytesPerRow: width * 8
            )
        }
        return texture
    }

    private func makeTexture(pixelFormat: MTLPixelFormat, width: Int, height: Int = 1) throws -> MTLTexture {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device is unavailable.")
        }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: pixelFormat,
            width: width,
            height: height,
            mipmapped: false
        )
        descriptor.usage = [.shaderRead, .shaderWrite]
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor) else {
            throw HarbethError.makeTexture
        }
        return texture
    }

    private func rgba8Pixels(in texture: MTLTexture) throws -> [UInt8] {
        guard texture.pixelFormat == .rgba8Unorm else {
            throw HarbethError.filterParameterInvalid("Expected an RGBA8 output.")
        }
        var values = Array(repeating: UInt8.zero, count: texture.width * texture.height * 4)
        texture.getBytes(
            &values,
            bytesPerRow: texture.width * 4,
            from: MTLRegionMake2D(0, 0, texture.width, texture.height),
            mipmapLevel: 0
        )
        return values
    }

    private func rgba16FloatPixels(in texture: MTLTexture) throws -> [Float] {
        guard texture.pixelFormat == .rgba16Float else {
            throw HarbethError.filterParameterInvalid("Expected an RGBA16Float output.")
        }
        var values = Array(repeating: Float16.zero, count: texture.width * texture.height * 4)
        values.withUnsafeMutableBytes { bytes in
            texture.getBytes(
                bytes.baseAddress!,
                bytesPerRow: texture.width * 8,
                from: MTLRegionMake2D(0, 0, texture.width, texture.height),
                mipmapLevel: 0
            )
        }
        return values.map(Float.init)
    }
}

/// 区域绑定同时提供原始因子，避免显式绑定覆盖默认 factors。
private struct QuantizationRegionFilter: C7FilterProtocol {
    let base: any C7FilterProtocol
    let origin: SIMD2<Float>
    let logicalSize: SIMD2<Float>

    var modifier: ModifierEnum { base.modifier }
    var memoryAccessPattern: MemoryAccessPattern { base.memoryAccessPattern }
    var kernelPixelContract: KernelPixelContract { base.kernelPixelContract }
    var kernelParameterBindings: [KernelParameterBinding] {
        base.factors.enumerated().map { index, value in
            KernelParameterBinding(name: "quantization.\(index)", index: index, stage: .compute, value: .float(value))
        } + [
            KernelParameterBinding(name: "regionContext", index: 30, stage: .compute,
                value: .floatArray([origin.x, origin.y, logicalSize.x, logicalSize.y, origin.x, origin.y, logicalSize.x, logicalSize.y]))
        ]
    }
}
