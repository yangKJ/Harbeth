//
//  RenderQuadTransform.swift
//  Harbeth
//
//  Created by Condy on 2026/6/20.
//

import Foundation
import MetalKit
import simd

/// Four-corner perspective transform foundation.
///
/// This is the low-level primitive behind live perspective, corner pin,
/// document correction, and future guided upright style workflows.
public struct RenderQuadTransform: RenderProtocol, SamplerAdaptableFilter {

    public struct Quad: Equatable, Codable, Sendable {
        public static let identity = Quad(
            topLeft: .init(x: 0, y: 0),
            topRight: .init(x: 1, y: 0),
            bottomLeft: .init(x: 0, y: 1),
            bottomRight: .init(x: 1, y: 1)
        )

        public var topLeft: FreePoint2D
        public var topRight: FreePoint2D
        public var bottomLeft: FreePoint2D
        public var bottomRight: FreePoint2D

        public init(topLeft: FreePoint2D, topRight: FreePoint2D, bottomLeft: FreePoint2D, bottomRight: FreePoint2D) {
            self.topLeft = topLeft
            self.topRight = topRight
            self.bottomLeft = bottomLeft
            self.bottomRight = bottomRight
        }

        var configurationIdentity: String {
            [topLeft, topRight, bottomLeft, bottomRight].map {
                "\($0.x.bitPattern),\($0.y.bitPattern)"
            }.joined(separator: ",")
        }
    }

    public var quad: Quad
    public var viewportMode: Transform3DViewportMode
    public var samplingMode: SpatialSamplingMode
    public var edgeMode: SpatialEdgeMode
    /// 最小包围视口按源图左上像素边界向外取整，完整保留透视边缘。
    public var alignsViewportToPixels: Bool

    private var regionMapping: (source: CGRect, output: CGRect, inverse: simd_float3x3, size: CGSize)?

    /// Samples an existing resident region without materializing the complete logical image.
    /// Regions and inverseHomography use the caller's global pixel coordinate system.
    public init(sourceRegion: CGRect, outputRegion: CGRect, inverseHomography: simd_float3x3,
                outputSize: CGSize, samplingMode: SpatialSamplingMode = .linear,
                edgeMode: SpatialEdgeMode = .transparent) {
        self.init(quad: .identity, samplingMode: samplingMode, edgeMode: edgeMode)
        self.regionMapping = (sourceRegion, outputRegion, inverseHomography, outputSize)
    }

    public var modifier: ModifierEnum {
        .render(vertex: "basicVertex", fragment: "quadTransformFragment")
    }

    public var renderSamplerConsumption: RenderSamplerConsumption {
        .shaderDefined
    }

    public var kernelConfigurationIdentity: String? {
        let sampling = "sampling=\(samplingMode.rawValue)|edge=\(edgeMode.rawValue)"
        if let regionMapping {
            let source = regionMapping.source
            let output = regionMapping.output
            let size = regionMapping.size
            let rects = [source.origin.x, source.origin.y, source.width, source.height,
                         output.origin.x, output.origin.y, output.width, output.height, size.width, size.height]
                .map { String(Double($0).bitPattern) }.joined(separator: ",")
            return "\(sampling)|region=\(rects)|inverse=\(regionMapping.inverse.renderGeometryConfigurationIdentity)"
        }
        return "\(sampling)|quad=\(quad.configurationIdentity)|viewport=\(viewportMode.rawValue)|pixelAligned=\(alignsViewportToPixels)"
    }

    public init(quad: Quad = .identity,
                viewportMode: Transform3DViewportMode = .minimumEnclosing,
                samplingMode: SpatialSamplingMode = .adaptive,
                edgeMode: SpatialEdgeMode = .transparent,
                alignsViewportToPixels: Bool = false) {
        self.quad = quad
        self.viewportMode = viewportMode
        self.samplingMode = samplingMode
        self.edgeMode = edgeMode
        self.alignsViewportToPixels = alignsViewportToPixels
    }

    public func resize(input size: C7Size) -> C7Size {
        if let regionMapping { return C7Size(width: Int(regionMapping.size.width), height: Int(regionMapping.size.height)) }
        let viewport = RenderQuadTransformLayout.resolvedViewport(
            for: CGSize(width: size.width, height: size.height),
            quad: quad,
            viewportMode: viewportMode,
            alignsToPixels: alignsViewportToPixels
        ).standardized

        return C7Size(
            width: max(Int(viewport.width.rounded()), 1),
            height: max(Int(viewport.height.rounded()), 1)
        )
    }

    public func setupVertices(inputSize: C7Size) -> [Float]? {
        [
            -1.0, -1.0, 0.0, 1.0,
             1.0, -1.0, 1.0, 1.0,
            -1.0,  1.0, 0.0, 0.0,
             1.0,  1.0, 1.0, 0.0,
        ]
    }

    public func samplerAdaptation(for descriptor: ImageSamplerDescriptor) -> SamplerAdaptation {
        guard descriptor != .default else {
            return .notApplicable
        }
        let samplingMode = descriptor.compatibleSpatialSamplingMode
        let edgeMode = descriptor.compatibleSpatialEdgeMode
        guard samplingMode != nil || edgeMode != nil else {
            return .metadataOnly
        }
        var resolved = self
        if let samplingMode {
            resolved.samplingMode = samplingMode
        }
        if let edgeMode {
            resolved.edgeMode = edgeMode
        }
        if samplingMode != nil, edgeMode != nil, descriptor.mipFilter == .notMipmapped {
            return .covered(resolved)
        }
        return .partial(resolved)
    }

    public func setupFragmentUniformBuffer(for device: MTLDevice, inputSize: C7Size) -> MTLBuffer? {
        if let regionMapping {
            let source = regionMapping.source
            let sx = Float(inputSize.width) / Float(source.width)
            let sy = Float(inputSize.height) / Float(source.height)
            let conversion = simd_float3x3(columns: (SIMD3(sx, 0, 0), SIMD3(0, -sy, 0),
                SIMD3(-Float(source.minX) * sx - Float(inputSize.width) / 2,
                    Float(source.maxY) * sy - Float(inputSize.height) / 2, 1)))
            var uniforms = RenderQuadTransformFragmentUniforms(inverseHomography: conversion * regionMapping.inverse,
                viewportOrigin: SIMD2(Float(regionMapping.output.minX), Float(regionMapping.output.maxY)),
                viewportSize: SIMD2(Float(regionMapping.output.width), -Float(regionMapping.output.height)),
                samplingMode: UInt32(samplingMode.rawValue), edgeMode: UInt32(edgeMode.rawValue), padding: .zero)
            return device.makeBuffer(bytes: &uniforms, length: MemoryLayout<RenderQuadTransformFragmentUniforms>.stride, options: [])
        }
        let size = CGSize(width: inputSize.width, height: inputSize.height)
        let viewport = RenderQuadTransformLayout.resolvedViewport(
            for: size,
            quad: quad,
            viewportMode: viewportMode,
            alignsToPixels: alignsViewportToPixels
        ).standardized

        var uniforms = RenderQuadTransformFragmentUniforms(
            inverseHomography: RenderQuadTransformLayout.inverseHomography(for: size, quad: quad),
            viewportOrigin: SIMD2(Float(viewport.minX), Float(viewport.minY)),
            viewportSize: SIMD2(Float(viewport.width), Float(viewport.height)),
            samplingMode: UInt32(samplingMode.rawValue),
            edgeMode: UInt32(edgeMode.rawValue),
            padding: SIMD2<UInt32>(0, 0)
        )

        return device.makeBuffer(
            bytes: &uniforms,
            length: MemoryLayout<RenderQuadTransformFragmentUniforms>.stride,
            options: []
        )
    }
}

extension simd_float3x3 {
    var renderGeometryConfigurationIdentity: String {
        [columns.0, columns.1, columns.2].map {
            "\($0.x.bitPattern),\($0.y.bitPattern),\($0.z.bitPattern)"
        }.joined(separator: ",")
    }
}

struct RenderQuadTransformFragmentUniforms {
    var inverseHomography: simd_float3x3
    var viewportOrigin: SIMD2<Float>
    var viewportSize: SIMD2<Float>
    var samplingMode: UInt32
    var edgeMode: UInt32
    var padding: SIMD2<UInt32>
}

private struct RenderQuadTransformLayout {

    static func defaultViewport(for inputSize: CGSize) -> CGRect {
        CGRect(x: -0.5 * inputSize.width, y: -0.5 * inputSize.height, width: inputSize.width, height: inputSize.height)
    }

    static func resolvedViewport(for inputSize: CGSize, quad: RenderQuadTransform.Quad,
                                 viewportMode: Transform3DViewportMode, alignsToPixels: Bool) -> CGRect {
        switch viewportMode {
        case .original:
            return defaultViewport(for: inputSize)
        case .minimumEnclosing:
            let points = destinationPoints(for: inputSize, quad: quad)
            let xs = points.map(\.x)
            let ys = points.map(\.y)
            guard let minX = xs.min(), let maxX = xs.max(), let minY = ys.min(), let maxY = ys.max() else {
                return defaultViewport(for: inputSize)
            }
            let bounds = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
            guard alignsToPixels else { return bounds }
            // 中心坐标系可能有半像素原点，必须回到左上像素坐标后取整。
            return bounds.offsetBy(dx: inputSize.width / 2, dy: inputSize.height / 2).integral
                .offsetBy(dx: -inputSize.width / 2, dy: -inputSize.height / 2)
        }
    }

    static func inverseHomography(for inputSize: CGSize, quad: RenderQuadTransform.Quad) -> simd_float3x3 {
        let sourceViewport = defaultViewport(for: inputSize)
        let source = [
            CGPoint(x: sourceViewport.minX, y: sourceViewport.minY),
            CGPoint(x: sourceViewport.maxX, y: sourceViewport.minY),
            CGPoint(x: sourceViewport.minX, y: sourceViewport.maxY),
            CGPoint(x: sourceViewport.maxX, y: sourceViewport.maxY),
        ]
        let destination = destinationPoints(for: inputSize, quad: quad)
        return Homography.mapping(from: destination, to: source)
    }

    private static func destinationPoints(for inputSize: CGSize, quad: RenderQuadTransform.Quad) -> [CGPoint] {
        let viewport = defaultViewport(for: inputSize)

        func point(_ value: FreePoint2D) -> CGPoint {
            CGPoint(
                x: viewport.minX + CGFloat(value.x) * inputSize.width,
                y: viewport.minY + CGFloat(value.y) * inputSize.height
            )
        }

        return [point(quad.topLeft), point(quad.topRight), point(quad.bottomLeft), point(quad.bottomRight)]
    }
}
