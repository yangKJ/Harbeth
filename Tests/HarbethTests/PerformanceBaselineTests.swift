import XCTest
import Metal
import CoreVideo
@testable import Harbeth

final class PerformanceBaselineTests: XCTestCase {

    /// 固定同一输入和输出。只比较末步直写与中间纹理复制，避免把宿主排队算进 GPU 时间。
    func testPairedGeometryOutputAndParameterScrubbing() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["HARBETH_RUN_DELIVERY_BENCHMARKS"] == "1")
        let context = HarbethContext.shared
        let source = try makeTexture(width: 640, height: 360, pixel: [66, 112, 150, 255])
        func report(_ name: String, _ values: [Double]) {
            let ordered = values.sorted()
            func p(_ fraction: Double) -> Double { ordered[Int(ceil(fraction * Double(ordered.count))) - 1] }
            print("Harbeth \(name) n=\(values.count) ms p50=\(p(0.5)) p95=\(p(0.95)) p99=\(p(0.99))")
        }
        let geometry = try C7TextureGeometry(width: 3840, height: 2160, mirrorsHorizontally: true)
        let node = ImageNode.texture(source).applying(geometry)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 3840, height: 2160, mipmapped: false)
        descriptor.usage = [.shaderRead, .shaderWrite]
        descriptor.storageMode = .shared
        let target = try XCTUnwrap(source.device.makeTexture(descriptor: descriptor))
        let queue = try XCTUnwrap(source.device.makeCommandQueue())
        var wall = [[Double](), [Double]()], gpu = wall
        for round in 0..<43 {
            for variant in (round.isMultiple(of: 2) ? [0, 1] : [1, 0]) {
                try autoreleasepool {
                    let start = DispatchTime.now().uptimeNanoseconds
                    let command = try XCTUnwrap(queue.makeCommandBuffer())
                    let frame = try node.encodeFrame(
                        into: command, inputColorSpace: .sRGB, workingColorSpace: .sRGB, pixelFormat: .bgra8Unorm,
                        profile: .exportQuality, destinationTexture: variant == 0 ? nil : target
                    )
                    XCTAssertEqual(frame.texture === target, variant == 1)
                    if variant == 0 {
                        let blit = try XCTUnwrap(command.makeBlitCommandEncoder())
                        blit.copy(from: frame.texture, to: target)
                        blit.endEncoding()
                    }
                    command.commit()
                    command.waitUntilCompleted()
                    let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
                    XCTAssertEqual(command.status, .completed)
                    if round >= 3 {
                        wall[variant].append(elapsed)
                        if command.gpuEndTime > command.gpuStartTime {
                            gpu[variant].append((command.gpuEndTime - command.gpuStartTime) * 1000)
                        }
                    }
                    withExtendedLifetime(frame) {}
                }
            }
        }
        for index in 0...1 {
            let name = index == 0 ? "4K-copy" : "4K-direct"
            report(name + "-wall", wall[index])
            if !gpu[index].isEmpty { report(name + "-gpu", gpu[index]) }
        }
        context.removeAllRenderPlans()
        var cold: [Double] = [], warm: [Double] = []
        for i in 0..<300 {
            let filters: [C7FilterProtocol] = [C7Brightness(brightness: Float(i) / 600), C7Contrast(contrast: 1.05)]
            let io = HarbethIO(element: source, filters: filters)
            let start = DispatchTime.now().uptimeNanoseconds
            let reused = io.makeRenderProgram(input: source)
            let middle = DispatchTime.now().uptimeNanoseconds
            let compiled = RenderExecutionCompiler.compile(filters: filters, inputSize: C7Size(texture: source))
            let end = DispatchTime.now().uptimeNanoseconds
            XCTAssertEqual(reused.reusedCachedPlan, i != 0)
            XCTAssertEqual(reused.fingerprint, compiled.fingerprint)
            cold.append(Double(end - middle) / 1e6)
            warm.append(Double(middle - start) / 1e6)
        }
        report("scrub-full-compile", cold)
        report("scrub-plan-rebind", warm)
    }

    func testHarbethIOFilterChainClockBaseline() throws {
        let input = try makeTexture(width: 256, height: 256, pixel: [96, 128, 160, 255])
        let filters: [C7FilterProtocol] = [
            C7Brightness(brightness: 0.08),
            C7Contrast(contrast: 1.05),
            C7Saturation(saturation: 1.1)
        ]

        measure(metrics: [XCTClockMetric()]) {
            autoreleasepool {
                do {
                    _ = try HarbethIO(element: input, filters: filters)
                        .configured(for: .stablePreview)
                        .renderTexture()
                } catch {
                    XCTFail("Expected HarbethIO baseline render to succeed: \(error)")
                }
            }
        }
    }

    func testImageNodeFilterChainClockBaseline() throws {
        let input = try makeTexture(width: 256, height: 256, pixel: [96, 128, 160, 255])
        let node = ImageNode
            .texture(input)
            .applying(C7Brightness(brightness: 0.08))
            .applying(C7Contrast(contrast: 1.05))
            .applying(C7Saturation(saturation: 1.1))

        measure(metrics: [XCTClockMetric()]) {
            autoreleasepool {
                do {
                    _ = try node.makeTexture(profile: .stablePreview)
                } catch {
                    XCTFail("Expected ImageNode baseline render to succeed: \(error)")
                }
            }
        }
    }

    func testImageNodeGeometrySamplerClockBaseline() throws {
        let input = try makeTexture(width: 256, height: 256, pixel: [255, 64, 32, 255])
        let filter = RenderQuadTransform(
            quad: .init(
                topLeft: .init(x: 0.08, y: 0.02),
                topRight: .init(x: 0.94, y: 0.1),
                bottomLeft: .init(x: 0.04, y: 0.92),
                bottomRight: .init(x: 0.98, y: 0.88)
            )
        )
        let node = ImageNode
            .texture(input)
            .applying(filter)
            .withSamplerDescriptor(.nearest)

        measure(metrics: [XCTClockMetric()]) {
            autoreleasepool {
                do {
                    _ = try node.makeTexture(profile: .stablePreview)
                } catch {
                    XCTFail("Expected geometry sampler baseline render to succeed: \(error)")
                }
            }
        }
    }

    func testImageNodeEditRouteClockBaseline() throws {
        let input = try makeTexture(width: 256, height: 256, pixel: [180, 96, 48, 255])
        let node = ImageNode
            .texture(input)
            .editing(
                EditRecipe(
                    geometry: ImageTransformRecipe(
                        targetSize: CGSize(width: 220, height: 220),
                        aspectPolicy: .fit
                    )
                )
            )
            .applying(C7Brightness(brightness: 0.06))

        measure(metrics: [XCTClockMetric()]) {
            autoreleasepool {
                do {
                    _ = try node.makeTexture(profile: .stablePreview)
                } catch {
                    XCTFail("Expected edit route baseline render to succeed: \(error)")
                }
            }
        }
    }

    func testImageNodeLayerCompositeRouteClockBaseline() throws {
        let background = try makeTexture(width: 256, height: 256, pixel: [48, 48, 48, 255])
        let layer = try makeTexture(width: 128, height: 128, pixel: [220, 128, 64, 255])
        let recipe = LayerCompositeRecipe(
            background: .texture(background),
            layers: [
                ImageLayer(
                    content: .texture(layer),
                    normalizedFrame: CGRect(x: 0.1, y: 0.1, width: 0.8, height: 0.8),
                    opacity: 0.9
                )
            ]
        )
        let node = ImageNode.layerComposite(recipe)

        measure(metrics: [XCTClockMetric()]) {
            autoreleasepool {
                do {
                    _ = try node.makeTexture(profile: recipe.profile, derivative: recipe.derivative)
                } catch {
                    XCTFail("Expected layer composite route baseline render to succeed: \(error)")
                }
            }
        }
    }

    func testImageNodeTwoLayerCompositeRouteClockBaseline() throws {
        let background = try makeTexture(width: 256, height: 256, pixel: [48, 48, 48, 255])
        let firstLayer = try makeTexture(width: 128, height: 128, pixel: [220, 128, 64, 255])
        let secondLayer = try makeTexture(width: 128, height: 128, pixel: [64, 160, 220, 255])
        let recipe = LayerCompositeRecipe(
            background: .texture(background),
            layers: [
                ImageLayer(
                    content: .texture(firstLayer),
                    normalizedFrame: CGRect(x: 0.1, y: 0.1, width: 0.8, height: 0.8),
                    opacity: 0.9
                ),
                ImageLayer(
                    content: .texture(secondLayer),
                    normalizedFrame: CGRect(x: 0.25, y: 0.2, width: 0.55, height: 0.55),
                    opacity: 0.7
                )
            ]
        )
        let node = ImageNode.layerComposite(recipe)

        measure(metrics: [XCTClockMetric()]) {
            autoreleasepool {
                do {
                    _ = try node.makeTexture(profile: recipe.profile, derivative: recipe.derivative)
                } catch {
                    XCTFail("Expected two-layer composite route baseline render to succeed: \(error)")
                }
            }
        }
    }

    func testImageNodeProgrammableBlendLayerCompositeRouteClockBaseline() throws {
        let background = try makeTexture(width: 256, height: 256, pixel: [48, 48, 48, 255])
        let layer = try makeTexture(width: 128, height: 128, pixel: [220, 128, 64, 255])
        let recipe = LayerCompositeRecipe(
            background: .texture(background),
            layers: [
                ImageLayer(
                    content: .texture(layer),
                    normalizedFrame: CGRect(x: 0.1, y: 0.1, width: 0.8, height: 0.8),
                    programmableBlend: LayerProgrammableBlend(
                        functionName: "C7BlendColorAdd",
                        intensity: 0.8,
                        librarySource: .sourceFallback("layer-programmable-blend")
                    )
                )
            ]
        )
        let node = ImageNode.layerComposite(recipe)

        measure(metrics: [XCTClockMetric()]) {
            autoreleasepool {
                do {
                    _ = try node.makeTexture(profile: recipe.profile, derivative: recipe.derivative)
                } catch {
                    XCTFail("Expected programmable blend composite route baseline render to succeed: \(error)")
                }
            }
        }
    }

    func testImageNodeTransitionRouteClockBaseline() throws {
        let from = try makeTexture(width: 256, height: 256, pixel: [255, 64, 64, 255])
        let to = try makeTexture(width: 256, height: 256, pixel: [64, 64, 255, 255])
        let recipe = TransitionRecipe(
            from: .texture(from),
            to: .texture(to),
            kernel: .dissolve,
            progress: 0.5
        )
        let node = ImageNode.transition(recipe)

        measure(metrics: [XCTClockMetric()]) {
            autoreleasepool {
                do {
                    _ = try node.makeTexture(profile: recipe.profile, derivative: recipe.derivative)
                } catch {
                    XCTFail("Expected transition route baseline render to succeed: \(error)")
                }
            }
        }
    }

    func testImageNodePageCurlTransition1080pClockBaseline() throws {
        let from = try makeTexture(width: 1920, height: 1080, pixel: [255, 64, 64, 255])
        let to = try makeTexture(width: 1920, height: 1080, pixel: [64, 64, 255, 255])
        let recipe = TransitionRecipe(
            from: .texture(from),
            to: .texture(to),
            kernel: .pageCurl(angleDegrees: 15, radius: 0.22, shadowStrength: 0.7),
            progress: 0.5
        )
        let node = ImageNode.transition(recipe)

        measure(metrics: [XCTClockMetric()]) {
            autoreleasepool {
                do {
                    _ = try node.makeTexture(profile: recipe.profile, derivative: recipe.derivative)
                } catch {
                    XCTFail("Expected Page Curl transition baseline render to succeed: \(error)")
                }
            }
        }
    }

    func testPixelBufferYCbCrBridgeClockBaseline() throws {
        let pixelBuffer = try makeBiPlanarPixelBuffer(width: 320, height: 180)
        let io = HarbethIO(
            element: pixelBuffer,
            filters: [C7Brightness(brightness: 0.05)]
        ).configured(for: .stablePreview)

        measure(metrics: [XCTClockMetric()]) {
            autoreleasepool {
                do {
                    _ = try io.renderTexture()
                } catch {
                    XCTFail("Expected pixel buffer baseline render to succeed: \(error)")
                }
            }
        }
    }

    private func makeTexture(width: Int, height: Int, pixel: [UInt8]) throws -> MTLTexture {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device is unavailable.")
        }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        descriptor.usage = [.shaderRead, .shaderWrite]
        guard let texture = device.makeTexture(descriptor: descriptor) else {
            throw XCTSkip("Could not create Metal texture.")
        }
        let bytes = Array(repeating: pixel, count: width * height).flatMap { $0 }
        texture.replace(
            region: MTLRegionMake2D(0, 0, width, height),
            mipmapLevel: 0,
            withBytes: bytes,
            bytesPerRow: width * 4
        )
        return texture
    }

    func testMaskCompositeRecipePathBenchmark() throws {
        let background = try makeTexture(width: 256, height: 256, pixel: [255, 255, 255, 255])
        let layer = try makeTexture(width: 128, height: 128, pixel: [220, 128, 64, 255])
        let gradient = try makeTexture(width: 128, height: 128, pixel: [128, 128, 128, 255])
        let subtractMask = try makeTexture(width: 128, height: 128, pixel: [64, 0, 0, 255])

        let recipe = MaskCompositeRecipe(
            baseMask: MaskDescriptor(texture: gradient, blendMode: .mix),
            masks: [
                MaskDescriptor(texture: subtractMask, component: .red, blendMode: .subtract)
            ]
        )
        let descriptor = try recipe.makeMaskDescriptor()
        let node = ImageNode.layerComposite(LayerCompositeRecipe(
            background: .texture(background),
            layers: [
                ImageLayer(
                    content: .texture(layer),
                    normalizedFrame: CGRect(x: 0.1, y: 0.1, width: 0.8, height: 0.8),
                    opacity: 0.9,
                    mask: descriptor
                )
            ]
        ))

        let options = XCTMeasureOptions()
        options.iterationCount = 5

        measure(metrics: [XCTClockMetric()], options: options) {
            autoreleasepool {
                do {
                    _ = try node.makeTexture(profile: .stablePreview)
                } catch {
                    XCTFail("Expected mask composite recipe path to succeed: \(error)")
                }
            }
        }
    }

    private func makeBiPlanarPixelBuffer(width: Int, height: Int) throws -> CVPixelBuffer {
        var pixelBuffer: CVPixelBuffer?
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:]
        ]
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            attributes as CFDictionary,
            &pixelBuffer
        )
        guard status == kCVReturnSuccess, let pixelBuffer else {
            throw XCTSkip("Could not create bi-planar pixel buffer.")
        }
        return pixelBuffer
    }

    func testMaskGradientRecipePathBenchmark() throws {
        let size = C7Size(width: 64, height: 64)
        let linear = MaskGradientRecipe(
            size: size,
            kind: .linear(startPoint: CGPoint(x: 0, y: 0), endPoint: CGPoint(x: 1, y: 1))
        )
        let radial = MaskGradientRecipe(
            size: size,
            kind: .radial(center: CGPoint(x: 0.5, y: 0.5), startRadius: 0.0, endRadius: 0.3)
        )

        let options = XCTMeasureOptions()
        options.iterationCount = 5

        measure(metrics: [XCTClockMetric()], options: options) {
            autoreleasepool {
                do {
                    _ = try linear.makeMaskDescriptor(component: .red)
                    _ = try radial.makeMaskDescriptor(component: .red)
                } catch {
                    XCTFail("Expected mask gradient recipe path to succeed: \(error)")
                }
            }
        }
    }

    func testMaskShapeRecipePathBenchmark() throws {
        let size = C7Size(width: 64, height: 64)
        let rect = MaskShapeRecipe(
            size: size,
            kind: .rectangle(rect: CGRect(x: 0.1, y: 0.1, width: 0.8, height: 0.8), feather: 0.05)
        )
        let ellipse = MaskShapeRecipe(
            size: size,
            kind: .ellipse(rect: CGRect(x: 0.1, y: 0.1, width: 0.8, height: 0.8), feather: 0.05)
        )
        let triangle = MaskShapeRecipe.triangle(
            size: size,
            rect: CGRect(x: 0.14, y: 0.12, width: 0.72, height: 0.72),
            feather: 0.05
        )
        let star = MaskShapeRecipe.star(
            size: size,
            rect: CGRect(x: 0.16, y: 0.16, width: 0.68, height: 0.68),
            points: 5,
            innerRadiusRatio: 0.44,
            feather: 0.05
        )

        let options = XCTMeasureOptions()
        options.iterationCount = 5

        measure(metrics: [XCTClockMetric()], options: options) {
            autoreleasepool {
                do {
                    _ = try rect.makeMaskDescriptor(component: .red)
                    _ = try ellipse.makeMaskDescriptor(component: .red)
                    _ = try triangle.makeMaskDescriptor(component: .red)
                    _ = try star.makeMaskDescriptor(component: .red)
                } catch {
                    XCTFail("Expected mask shape recipe path to succeed: \(error)")
                }
            }
        }
    }

    func testMaskPathRecipePathBenchmark() throws {
        let size = C7Size(width: 64, height: 64)
        let triangleBounds = CGRect(x: 0.1, y: 0.1, width: 0.8, height: 0.8)
        let triangle = MaskPathRecipe(
            size: size,
            subpaths: [
                .polygon([
                    CGPoint(x: triangleBounds.midX, y: triangleBounds.minY),
                    CGPoint(x: triangleBounds.maxX, y: triangleBounds.maxY),
                    CGPoint(x: triangleBounds.minX, y: triangleBounds.maxY)
                ])
            ]
        )
        let heart = MaskPathRecipe.heart(
            size: size,
            rect: CGRect(x: 0.18, y: 0.16, width: 0.64, height: 0.64),
            profile: .stablePreview
        )

        let options = XCTMeasureOptions()
        options.iterationCount = 5

        measure(metrics: [XCTClockMetric()], options: options) {
            autoreleasepool {
                do {
                    _ = try triangle.makeMaskDescriptor(component: .red)
                    _ = try heart.makeMaskDescriptor(component: .red)
                } catch {
                    XCTFail("Expected mask path recipe path to succeed: \(error)")
                }
            }
        }
    }
}
