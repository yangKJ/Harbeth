// 由 Condy 创建于 2026/12/10。

import simd
import XCTest
@testable import Harbeth

final class RenderConfigurationIdentityTests: XCTestCase {
    func testCanvasConfigurationIdentityTracksAllUniformInputs() {
        let identity = matrix_identity_float3x3
        let projective = RenderProjectiveCanvas(canvasToSource: identity, outputSize: C7Size(width: 8, height: 8))
        let shifted = RenderProjectiveCanvas(canvasToSource: identity, canvasOrigin: SIMD2(1, 0), outputSize: C7Size(width: 8, height: 8))
        XCTAssertEqual(projective.kernelConfigurationIdentity, RenderProjectiveCanvas(canvasToSource: identity, outputSize: C7Size(width: 8, height: 8)).kernelConfigurationIdentity)
        XCTAssertNotEqual(projective.kernelConfigurationIdentity, shifted.kernelConfigurationIdentity)
        var changedProjection = projective
        changedProjection.canvasToSource.columns.2.x = 1
        XCTAssertNotEqual(projective.recipeDescriptor.fingerprint, changedProjection.recipeDescriptor.fingerprint)

        let cylindrical = RenderCylindricalCanvas(canvasToProjected: identity, focalLength: 10, principalPoint: .zero, outputSize: C7Size(width: 8, height: 8))
        let changed = RenderCylindricalCanvas(canvasToProjected: identity, focalLength: 11, principalPoint: .zero, outputSize: C7Size(width: 8, height: 8))
        XCTAssertNotEqual(cylindrical.kernelConfigurationIdentity, changed.kernelConfigurationIdentity)
        var changedCanvas = cylindrical
        changedCanvas.outputSize = C7Size(width: 9, height: 8)
        XCTAssertNotEqual(cylindrical.recipeDescriptor.fingerprint, changedCanvas.recipeDescriptor.fingerprint)
    }

    func testGeometryPointAndSamplingChangesAreIdentityChanges() throws {
        let base = try RenderMeshWarp(rows: 2, columns: 2, controlPoints: [.zero, .init(x: 1, y: 0), .init(x: 0, y: 1), .init(x: 1, y: 1)])
        let moved = try RenderMeshWarp(rows: 2, columns: 2, controlPoints: [.zero, .init(x: 0.9, y: 0), .init(x: 0, y: 1), .init(x: 1, y: 1)])
        XCTAssertNotEqual(base.kernelConfigurationIdentity, moved.kernelConfigurationIdentity)

        let points: [FreePoint2D] = [.zero, .init(x: 1, y: 0), .init(x: 0, y: 1)]
        let mask = try RenderVectorMask(points: points, rasterSampleCount: 1)
        let supersampled = try RenderVectorMask(points: points, rasterSampleCount: 4)
        XCTAssertNotEqual(mask.kernelConfigurationIdentity, supersampled.kernelConfigurationIdentity)
        var movedPoints = points
        movedPoints[1].x = 0.9
        let movedMask = try RenderVectorMask(points: movedPoints, rasterSampleCount: 1)
        XCTAssertNotEqual(mask.recipeDescriptor.fingerprint, movedMask.recipeDescriptor.fingerprint)
    }
}
