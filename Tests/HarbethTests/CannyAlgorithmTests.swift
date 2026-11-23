//
//  CannyAlgorithmTests.swift
//  Harbeth
//
//  Created by Condy on 2026/11/16.
//

import XCTest
import Metal
import MetalPerformanceShaders
@testable import Harbeth

final class CannyAlgorithmTests: XCTestCase {
    func testMPSCannyKeepsIndependentTransformThresholdsAndSigma() {
        let canny = MPSCanny(lowThreshold: 0.12, highThreshold: 0.63, sigma: 2.0, linearToGrayScaleTransform: SIMD3(0.2, 0.3, 0.5))
        XCTAssertEqual(canny.lowThreshold, 0.12, accuracy: 0.0001)
        XCTAssertEqual(canny.highThreshold, 0.63, accuracy: 0.0001)
        XCTAssertEqual(canny.sigma, 2.0, accuracy: 0.0001)
        XCTAssertEqual(canny.linearToGrayScaleTransform, SIMD3(0.2, 0.3, 0.5))
        var copy = canny
        copy.lowThreshold = 0.2
        XCTAssertEqual(canny.lowThreshold, 0.12, accuracy: 0.0001)
    }

    func testCannyModifierDescriptionMatchesThePublicModifier() {
        let canny = MPSCanny()
        let legacy = FilterModifierDescription(canny.modifier)
        let resolved = canny.resolvedModifierDescription

        XCTAssertEqual(resolved.name, legacy.name)
        XCTAssertEqual(resolved.recipeName, legacy.recipeName)
        XCTAssertEqual(canny.kernelDescriptor().functionIdentity.primaryName, legacy.name)
        XCTAssertEqual(HarbethContext.shared.supportsMPS, MPSSupportsMTLDevice(HarbethContext.shared.device))
    }

    func testRenderPreparationAndDispatchUseCannyModifierDescription() async throws {
        let source = try makeTexture(width: 65, height: 41) { x, _ in
            x < 33 ? [0, 0, 0, 255] : [255, 255, 255, 255]
        }
        let canny = MPSCanny()
        let probe = CannyModifierProbe(base: canny)
        let expected: MTLTexture = try HarbethIO(element: source, filter: canny).output()
        let direct: MTLTexture = try HarbethIO(element: source, filter: probe).output()
        let frame = try await ImageNode.texture(source)
            .applying(filters: [probe])
            .makeFrameAsync(profile: .readbackQuality)
        let pipeline: MTLTexture = try HarbethIO(element: source, filter: CannyProbePipeline(stage: probe)).output()
        let expectedBytes = try XCTUnwrap(expected.c7.bytes())

        XCTAssertEqual(try XCTUnwrap(direct.c7.bytes()), expectedBytes)
        XCTAssertEqual(try XCTUnwrap(frame.texture.c7.bytes()), expectedBytes)
        XCTAssertEqual(try XCTUnwrap(pipeline.c7.bytes()), expectedBytes)
    }

    func testNativeCannyUsesMPSReferencePipeline() {
        let canny = C7Canny(threshold1: 0.1, threshold2: 0.5)
        XCTAssertEqual(canny.pipelineFilters.count, 2)
        XCTAssertEqual(canny.pipelineFilters[0].modifier, C7Grayed(with: .luminosity).modifier)
        XCTAssertTrue(canny.pipelineFilters[1] is MPSCanny)
        XCTAssertEqual(canny.makeFinalFilter(otherInputTextures: nil)?.modifier, .compute(kernel: "C7CannyFinal"))
        XCTAssertEqual(canny.kernelPixelContract.outputAlpha, .opaque)
    }

    func testConstantGrayHasNoEdgesAndOpaqueGrayOutput() throws {
        let source = try makeTexture(width: 8, height: 8) { _, _ in [80, 80, 80, 255] }
        let output: MTLTexture = try HarbethIO(element: source, filter: C7Canny()).output()
        let bytes = try XCTUnwrap(output.c7.bytes())
        XCTAssertTrue(bytes.dropLast().allSatisfy { $0 == 0 || $0 == 255 })
        for pixel in stride(from: 0, to: bytes.count, by: 4) {
            XCTAssertEqual(bytes[pixel], bytes[pixel + 1]); XCTAssertEqual(bytes[pixel], bytes[pixel + 2]); XCTAssertEqual(bytes[pixel + 3], 255)
        }
        // MPS 对图像外部使用其边缘定义；平坦内部不能生成边缘。
        for y in 3..<5 { for x in 3..<5 { XCTAssertEqual(bytes[(y * 8 + x) * 4], 0) } }
    }

    func testStepImageProducesEdgesMatchingDirectMPSReference() throws {
        let source = try makeTexture(width: 16, height: 16) { x, _ in x < 8 ? [0, 0, 0, 255] : [255, 255, 255, 255] }
        let native: MTLTexture = try HarbethIO(element: source, filter: C7Canny()).output()
        let gray: MTLTexture = try HarbethIO(element: source, filter: C7Grayed(with: .luminosity)).output()
        let reference: MTLTexture = try HarbethIO(element: gray, filter: MPSCanny(lowThreshold: 0.2, highThreshold: 0.4)).output()
        let a = try XCTUnwrap(native.c7.bytes()), b = try XCTUnwrap(reference.c7.bytes())
        XCTAssertGreaterThan(a.filter { $0 == 255 }.count, 0)
        for i in stride(from: 0, to: a.count, by: 4) { XCTAssertEqual(a[i], a[i + 1]); XCTAssertEqual(a[i], a[i + 2]); XCTAssertEqual(a[i + 3], 255); XCTAssertEqual(a[i], b[i]) }
    }

    func testWeakEdgeChainLongerThanThirtyTwoPixelsMatchesMPSReferenceAndThresholdChanges() throws {
        let source = try makeTexture(width: 64, height: 64) { x, y in
            let edge = abs(x - y) <= 1 ? 150 : 0
            return [UInt8(edge), UInt8(edge), UInt8(edge), 255]
        }
        let low: MTLTexture = try HarbethIO(element: source, filter: C7Canny(threshold1: 0.05, threshold2: 0.2)).output()
        let high: MTLTexture = try HarbethIO(element: source, filter: C7Canny(threshold1: 0.4, threshold2: 0.8)).output()
        let gray: MTLTexture = try HarbethIO(element: source, filter: C7Grayed(with: .luminosity)).output()
        let reference: MTLTexture = try HarbethIO(element: gray, filter: MPSCanny(lowThreshold: 0.05, highThreshold: 0.2)).output()
        let lowBytes = try XCTUnwrap(low.c7.bytes()), highBytes = try XCTUnwrap(high.c7.bytes()), refBytes = try XCTUnwrap(reference.c7.bytes())
        XCTAssertEqual(lowBytes.count, 64 * 64 * 4); XCTAssertNotEqual(lowBytes, highBytes)
        for i in stride(from: 0, to: lowBytes.count, by: 4) { XCTAssertEqual(lowBytes[i], refBytes[i]); XCTAssertEqual(lowBytes[i + 3], 255) }
    }

    func testDirectCannyKeepsLongWeakEdgesConnectedToStrongEdges() throws {
        let connected = try makeTexture(width: 65, height: 117) { x, y in
            let contrast = UInt8(255 - min(max(y - 16, 0), 42) * 149 / 42)
            return x < 33 ? [0, 0, 0, 255] : [contrast, contrast, contrast, 255]
        }
        let isolated = try makeTexture(width: 65, height: 117) { x, _ in
            x < 33 ? [0, 0, 0, 255] : [106, 106, 106, 255]
        }
        let filter = MPSCanny(lowThreshold: 0.12, highThreshold: 0.32)
        let connectedOutput = try directOutput(connected, filter: filter)
        let isolatedOutput = try directOutput(isolated, filter: filter)
        let farRow = 100 * connected.width * 4
        XCTAssertTrue((29...36).contains { connectedOutput[farRow + $0 * 4] == 255 })
        XCTAssertTrue((29...36).allSatisfy { isolatedOutput[farRow + $0 * 4] == 0 })
        for index in stride(from: 0, to: connectedOutput.count, by: 4) {
            let edge = connectedOutput[index]
            XCTAssertEqual(connectedOutput[index + 1], edge)
            XCTAssertEqual(connectedOutput[index + 2], edge)
            XCTAssertEqual(connectedOutput[index + 3], 255)
        }
    }

    func testSimulatorUsesDirectCannyForImageNode() async throws {
        #if targetEnvironment(simulator)
        let source = try makeTexture(width: 65, height: 41) { x, _ in
            x < 33 ? [0, 0, 0, 255] : [255, 255, 255, 255]
        }
        let filter = MPSCanny()
        XCTAssertEqual(filter.modifier, .metalCommand(label: "MPSCanny"))
        let frame = try await ImageNode.texture(source)
            .applying(filters: [C7Canny()])
            .makeFrameAsync(profile: .readbackQuality)
        let bytes = try XCTUnwrap(frame.texture.c7.bytes())
        XCTAssertTrue(stride(from: 0, to: bytes.count, by: 4).contains { bytes[$0] == 255 })
        #else
        throw XCTSkip("该用例验证模拟器上的 ImageNode 自动选路。")
        #endif
    }

    private func directOutput(_ source: MTLTexture, filter: MPSCanny) throws -> [UInt8] {
        let destination = try makeTexture(width: source.width, height: source.height) { _, _ in [0, 0, 0, 0] }
        let commandBuffer = try XCTUnwrap(HarbethContext.shared.commandQueue.makeCommandBuffer())
        let context = try MetalCommandEncodingContext(commandBuffer: commandBuffer, textures: [destination, source])
        let output = try filter.encodeMetalCommands(context: context, route: .fallback)
        XCTAssertTrue(output === destination)
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        XCTAssertEqual(commandBuffer.status, .completed, String(describing: commandBuffer.error))
        return Array(try XCTUnwrap(output.c7.bytes()))
    }

    private func makeTexture(width: Int, height: Int, pixel: (Int, Int) -> [UInt8]) throws -> MTLTexture {
        try XCTSkipIf(MTLCreateSystemDefaultDevice() == nil, "Metal device is unavailable")
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: width, height: height, mipmapped: false)
        descriptor.usage = [.shaderRead, .shaderWrite]
        let texture = try XCTUnwrap(MTLCreateSystemDefaultDevice()!.makeTexture(descriptor: descriptor))
        var bytes = [UInt8](); bytes.reserveCapacity(width * height * 4)
        for y in 0..<height { for x in 0..<width { bytes.append(contentsOf: pixel(x, y)) } }
        TextureLoader.replaceTexture(texture, region: MTLRegionMake2D(0, 0, width, height), bytes: bytes, packedBytesPerRow: width * 4)
        return texture
    }
}

private struct CannyModifierProbe: MPSKernelProtocol, C7MetalCommandEncodingProtocol, FilterModifierDescribing {
    let base: MPSCanny

    var modifier: ModifierEnum {
        XCTFail("渲染准备和分派不应读取携带 MPS 内核的公开 modifier。")
        return base.modifier
    }

    var modifierDescription: FilterModifierDescription { base.modifierDescription }
    var factors: [Float] { base.factors }
    var destinationTextureContract: FilterDestinationTextureContract { base.destinationTextureContract }
    var samplingFootprint: SamplingFootprint { base.samplingFootprint }

    func encode(commandBuffer: MTLCommandBuffer, textures: [MTLTexture]) throws -> MTLTexture {
        try base.encode(commandBuffer: commandBuffer, textures: textures)
    }

    func metalCommandExecutionRoute(in environment: MetalCommandEnvironment) -> MetalCommandExecutionRoute {
        base.metalCommandExecutionRoute(in: environment)
    }

    func encodeMetalCommands(context: MetalCommandEncodingContext, route: MetalCommandExecutionRoute) throws -> MTLTexture {
        try base.encodeMetalCommands(context: context, route: route)
    }
}

private struct CannyProbePipeline: C7FilterPipelineProtocol {
    let stage: CannyModifierProbe

    var pipelineFilters: [C7FilterProtocol] { [stage] }

    func makeFinalFilter(otherInputTextures: C7InputTextures?) -> C7FilterProtocol? {
        C7Canny().makeFinalFilter(otherInputTextures: otherInputTextures)
    }
}
