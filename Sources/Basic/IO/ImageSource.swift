//
//  ImageSource.swift
//  Harbeth
//
//  Created by Condy on 2026/6/20.
//

import Foundation
@preconcurrency import Metal
import CoreGraphics
import CoreImage
import CoreVideo
import CoreMedia

/// 高级 texture-first 渲染的统一输入面。
public enum ImageSource {
    case texture(MTLTexture)
    /// 已物化的帧；来源与节点持有其租约，裸纹理物化会创建独立副本。
    case renderedFrame(RenderedFrame)
    case image(C7Image)
    case cgImage(CGImage)
    case ciImage(CIImage)
    case pixelBuffer(CVPixelBuffer)
    case sampleBuffer(CMSampleBuffer)
    case data(Data)
    case asset(ImageAsset)

    public func makeTexture() throws -> MTLTexture {
        switch self {
        case .texture(let texture):
            return texture
        case .renderedFrame(let frame):
            return try frame.makeIndependentTexture()
        case .image(let image):
            return try TextureLoader(with: image).texture
        case .cgImage(let image):
            return try TextureLoader(with: image).texture
        case .ciImage(let image):
            return try TextureLoader(with: image).texture
        case .pixelBuffer(let pixelBuffer):
            if pixelBuffer.c7.makeTextureBridgePlan().loadStrategy == .directMetalTexture,
               let texture = pixelBuffer.c7.toMTLTexture() {
                return texture
            }
            return try TextureLoader(with: pixelBuffer).texture
        case .sampleBuffer(let sampleBuffer):
            return try TextureLoader(with: sampleBuffer).texture
        case .data(let data):
            return try TextureLoader(with: data).texture
        case .asset(let asset):
            return try TextureLoader(with: asset).texture
        }
    }

    public var orientation: FrameOrientation {
        if case .renderedFrame(let frame) = self { return frame.orientation }
        #if os(iOS) || os(tvOS)
        if case .image(let image) = self {
            switch image.imageOrientation {
            case .up: return .up
            case .down: return .down
            case .left: return .left
            case .right: return .right
            case .upMirrored: return .upMirrored
            case .downMirrored: return .downMirrored
            case .leftMirrored: return .leftMirrored
            case .rightMirrored: return .rightMirrored
            @unknown default: return .unknown
            }
        }
        #endif
        return .up
    }

    public var colorSpace: CGColorSpace? {
        switch self {
        case .renderedFrame(let frame):
            return frame.colorSpace ?? frame.outputColorSpaceContract.cgColorSpace
        case .image(let image):
            return image.c7.toCGImage()?.colorSpace
        case .cgImage(let image):
            return image.colorSpace
        case .ciImage(let image):
            return image.colorSpace
        case .asset(let asset):
            if case .cgImage(let image) = asset.storage {
                return image.colorSpace
            }
            return nil
        default:
            return nil
        }
    }

    /// 输入携带的真实颜色配置文件身份。
    public var colorProfile: ImageColorProfileDescriptor? {
        if let colorSpace {
            return ImageColorProfileDescriptor(colorSpace: colorSpace, origin: .embedded)
        }
        let attachmentColorSpace: ImageColorSpaceContract?
        switch self {
        case .pixelBuffer(let pixelBuffer):
            attachmentColorSpace = pixelBuffer.c7.contract.attachmentColorSpace
        case .sampleBuffer(let sampleBuffer):
            attachmentColorSpace = sampleBuffer.c7.contract.pixelBufferContract?.attachmentColorSpace
        case .texture, .renderedFrame, .image, .cgImage, .ciImage, .data, .asset:
            attachmentColorSpace = nil
        }
        return attachmentColorSpace.map {
            ImageColorProfileDescriptor(colorSpace: $0, origin: .pixelBufferAttachments)
        }
    }

    public var alphaType: AlphaType {
        switch self {
        case .renderedFrame(let frame): return frame.alphaType
        case .cgImage(let image): return image.c7.alphaType
        case .ciImage:
            return .premultiplied
        #if os(iOS) || os(tvOS)
        case .image(let image):
            if let cgImage = image.cgImage {
                return cgImage.c7.alphaType
            }
            return .premultiplied
        #else
        case .image:
            return .premultiplied
        #endif
        case .asset(let asset):
            if case .cgImage(let image) = asset.storage {
                return image.c7.alphaType
            }
            return .premultiplied
        default:
            return .premultiplied
        }
    }

    public var cachePolicy: ImageCachePolicy {
        .transient
    }

    public var kindName: String {
        switch self {
        case .texture: return "texture"
        case .renderedFrame: return "renderedFrame"
        case .image: return "image"
        case .cgImage: return "cgImage"
        case .ciImage: return "ciImage"
        case .pixelBuffer: return "pixelBuffer"
        case .sampleBuffer: return "sampleBuffer"
        case .data: return "data"
        case .asset(let asset): return asset.storage.kindName
        }
    }

    public var loadingOptions: ImageLoadingOptions {
        switch self {
        case .asset(let asset):
            return asset.loadingOptions
        case .texture, .renderedFrame, .image, .cgImage, .ciImage, .pixelBuffer, .sampleBuffer, .data:
            return .default
        }
    }

    public var sourceTier: ImageSourceTier {
        switch self {
        case .renderedFrame(let frame): return frame.sourceTier
        case .asset(let asset):
            return asset.sourceTier
        case .texture, .image, .cgImage, .ciImage, .pixelBuffer, .sampleBuffer, .data:
            return .original
        }
    }

    public var descriptor: ImageSourceDescriptor {
        switch self {
        case .renderedFrame(let frame):
            return ImageSourceDescriptor(
                kind: kindName,
                sourceTier: sourceTier,
                alphaType: frame.alphaType,
                orientation: frame.orientation,
                cachePolicy: cachePolicy,
                semantic: frame.semantic,
                colorProfile: colorProfile,
                texturePixelFormat: PixelFormatContract(pixelFormat: frame.pixelFormat, preservesInput: false)
            )
        case .texture(let texture):
            return ImageSourceDescriptor(
                kind: kindName,
                sourceTier: sourceTier,
                alphaType: alphaType,
                orientation: orientation,
                cachePolicy: cachePolicy,
                semantic: .sourceOriginal,
                loadingOptions: loadingOptions,
                colorProfile: colorProfile,
                texturePixelFormat: PixelFormatContract(
                    pixelFormat: texture.pixelFormat,
                    preservesInput: false
                )
            )
        case .pixelBuffer(let pixelBuffer):
            let bridgePlan = pixelBuffer.c7.makeTextureBridgePlan()
            return ImageSourceDescriptor(
                kind: kindName,
                sourceTier: sourceTier,
                alphaType: alphaType,
                orientation: orientation,
                cachePolicy: cachePolicy,
                semantic: .sourceOriginal,
                loadingOptions: loadingOptions,
                colorProfile: colorProfile,
                pixelBufferContract: pixelBuffer.c7.contract,
                pixelBufferBridgePlan: bridgePlan,
                pixelBufferBridgePolicy: TextureLoader.makeBridgePolicy(for: bridgePlan),
                yCbCrDecodeContract: TextureLoader.makeYCbCrDecodeContract(for: pixelBuffer, bridgePlan: bridgePlan)
            )
        case .sampleBuffer(let sampleBuffer):
            let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer)
            let bridgePlan = pixelBuffer?.c7.makeTextureBridgePlan()
            return ImageSourceDescriptor(
                kind: kindName,
                sourceTier: sourceTier,
                alphaType: alphaType,
                orientation: orientation,
                cachePolicy: cachePolicy,
                semantic: .sourceOriginal,
                loadingOptions: loadingOptions,
                colorProfile: colorProfile,
                pixelBufferContract: pixelBuffer?.c7.contract,
                pixelBufferBridgePlan: bridgePlan,
                pixelBufferBridgePolicy: bridgePlan.map(TextureLoader.makeBridgePolicy(for:)),
                yCbCrDecodeContract: pixelBuffer.flatMap {
                    guard let bridgePlan else { return nil }
                    return TextureLoader.makeYCbCrDecodeContract(for: $0, bridgePlan: bridgePlan)
                },
                sampleBufferContract: sampleBuffer.c7.contract
            )
        default:
            return ImageSourceDescriptor(
                kind: kindName,
                sourceTier: sourceTier,
                alphaType: alphaType,
                orientation: orientation,
                cachePolicy: cachePolicy,
                semantic: .sourceOriginal,
                loadingOptions: loadingOptions,
                colorProfile: colorProfile,
                texturePixelFormat: inferredCGImagePixelFormat
            )
        }
    }

    private var inferredCGImagePixelFormat: PixelFormatContract? {
        let image: CGImage?
        switch self {
        case .image(let source):
            image = source.c7.toCGImage()
        case .cgImage(let source):
            image = source
        case .asset(let asset):
            if case .cgImage(let source) = asset.storage {
                image = source
            } else {
                image = nil
            }
        case .texture, .renderedFrame, .ciImage, .pixelBuffer, .sampleBuffer, .data:
            image = nil
        }
        return image.map {
            PixelFormatContract(
                pixelFormat: TextureLoader.preferredPixelFormat(for: $0),
                preservesInput: false
            )
        }
    }

    var resolvedSizeHint: C7Size? {
        switch self {
        case .renderedFrame(let frame):
            return frame.resolvedOutputSize
        case .texture(let texture):
            return C7Size(texture: texture)
        case .cgImage(let image):
            return C7Size(cgImage: image)
        case .ciImage(let image):
            let extent = image.extent.integral
            guard extent.isNull == false, extent.isInfinite == false, extent.width > 0, extent.height > 0 else {
                return nil
            }
            return C7Size(width: Int(extent.width), height: Int(extent.height))
        case .image(let image):
            #if os(iOS) || os(tvOS)
            // 非正向图像由解码器正规化后取尺寸，避免规划与实际旋转结果不一致。
            guard image.imageOrientation == .up else { return nil }
            #endif
            return image.cgImage.map { C7Size(cgImage: $0) }
        case .pixelBuffer(let pixelBuffer):
            return C7Size(pixelBuffer: pixelBuffer)
        case .sampleBuffer(let sampleBuffer):
            return C7Size(sampleBuffer: sampleBuffer)
        case .data:
            return nil
        case .asset(let asset):
            switch asset.storage {
            case .cgImage(let image):
                return asset.loadingOptions.sizePolicy.resolvedSize(for: C7Size(cgImage: image))
            case .data, .url:
                return nil
            }
        }
    }

    var resolutionFingerprint: String {
        resolutionFingerprint(checksum: { $0.resolutionChecksum })
    }

    /// 使用外部提供的 Data checksum 生成来源身份，供同一请求内复用已计算的结果。
    func resolutionFingerprint(checksum: (Data) -> UInt64) -> String {
        switch self {
        case .renderedFrame(let frame):
            return [
                descriptor.fingerprint,
                "frame=\(frame.identifier):\(frame.generation):\(frame.resolvedOutputSize.width)x\(frame.resolvedOutputSize.height)",
                "texture=\(ObjectIdentifier(frame.texture).hashValue)"
            ].joined(separator: "|")
        case .texture(let texture):
            return [
                descriptor.fingerprint,
                "textureObject=\(ObjectIdentifier(texture).hashValue)",
                "size=\(texture.width)x\(texture.height)",
                "pixelFormat=\(texture.pixelFormat.rawValue)"
            ].joined(separator: "|")
        case .cgImage(let image):
            return [
                descriptor.fingerprint,
                "object=\(ObjectIdentifier(image).hashValue)",
                "size=\(image.width)x\(image.height)"
            ].joined(separator: "|")
        case .ciImage(let image):
            let extent = image.extent.integral
            return [
                descriptor.fingerprint,
                "object=\(ObjectIdentifier(image).hashValue)",
                "extent=\(extent.origin.x),\(extent.origin.y),\(extent.width),\(extent.height)"
            ].joined(separator: "|")
        case .image(let image):
            let objectIdentity = ObjectIdentifier(image).hashValue
            let pixelWidth = Int((image.size.width * image.scale).rounded())
            let pixelHeight = Int((image.size.height * image.scale).rounded())
            var parts = [
                descriptor.fingerprint,
                "object=\(objectIdentity)",
                "size=\(pixelWidth)x\(pixelHeight)",
                "scale=\(String(format: "%.4f", image.scale))"
            ]
            if let cgImage = image.cgImage {
                parts.append("cgObject=\(ObjectIdentifier(cgImage).hashValue)")
            }
            return parts.joined(separator: "|")
        case .pixelBuffer(let pixelBuffer):
            return [
                descriptor.fingerprint,
                "object=\(ObjectIdentifier(pixelBuffer).hashValue)"
            ].joined(separator: "|")
        case .sampleBuffer(let sampleBuffer):
            return [
                descriptor.fingerprint,
                "object=\(ObjectIdentifier(sampleBuffer).hashValue)"
            ].joined(separator: "|")
        case .data(let data):
            return [
                descriptor.fingerprint,
                "bytes=\(data.count)",
                "checksum=\(checksum(data))"
            ].joined(separator: "|")
        case .asset(let asset):
            return [
                descriptor.fingerprint,
                asset.storage.resolutionFingerprint(checksum: checksum)
            ].joined(separator: "|")
        }
    }
}

private extension ImageSourceSizePolicy {
    func resolvedSize(for sourceSize: C7Size) -> C7Size {
        let targetSize: CGSize
        switch self {
        case .original:
            return sourceSize
        case .maxPixelSize(let value):
            let bound = CGFloat(max(value, 1))
            targetSize = CGSize(width: sourceSize.width, height: sourceSize.height)
                .c7.constrained(CGSize(width: bound, height: bound))
        case .fit(let width, let height):
            targetSize = CGSize(width: sourceSize.width, height: sourceSize.height)
                .c7.constrained(CGSize(width: max(width, 1), height: max(height, 1)))
        }
        return C7Size(
            width: max(Int(targetSize.width.rounded(.up)), 1),
            height: max(Int(targetSize.height.rounded(.up)), 1)
        )
    }
}

private extension ImageAsset.Storage {
    var resolutionFingerprint: String {
        resolutionFingerprint(checksum: { $0.resolutionChecksum })
    }

    func resolutionFingerprint(checksum: (Data) -> UInt64) -> String {
        switch self {
        case .url(let url):
            return "url=\(url.absoluteString)"
        case .data(let data):
            return "data=\(data.count)|checksum=\(checksum(data))"
        case .cgImage(let image):
            return "cgImage=\(image.width)x\(image.height)"
        }
    }
}

extension Data {
    var resolutionChecksum: UInt64 {
        var hasher = ImageContentHasher()
        withUnsafeBytes { buffer in
            for byte in buffer {
                hasher.combine(byte)
            }
        }
        return hasher.value
    }
}

extension ImageSource {
    var retainedFrame: RenderedFrame? {
        if case .renderedFrame(let frame) = self { return frame }
        return nil
    }

    /// 保留公开来源身份，只为实际执行构建内部解码阶段。
    func planeAwareIO(filters: [C7FilterProtocol], profile: RenderProfile, identifier: String, derivative: ImageDerivativeSpec? = nil) throws -> HarbethIO<MTLTexture>? {
        guard let source = try TextureLoader.planeAwarePreparation(self) else { return nil }
        let io = HarbethIO(element: source.texture, filters: [source.filter] + filters, identifier: identifier).configured(for: profile)
        guard let derivative else { return io }
        return HarbethIO(element: source.texture,
            filters: io.makeEffectiveFilters(inputSize: C7Size(texture: source.texture), derivative: derivative), identifier: identifier).configured(for: profile)
    }
}
