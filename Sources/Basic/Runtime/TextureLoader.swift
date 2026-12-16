//
//  TextureLoader.swift
//  Harbeth
//
//  Created by Condy on 2023/8/8.
//

import Foundation
import Metal
import MetalKit
import ImageIO
import CoreGraphics
import CoreImage
import CoreVideo
import ObjectiveC

/// Converts various image sources into Metal textures or creates empty ones.
public struct TextureLoader {

    private static let defaultUsage: MTLTextureUsage = [.shaderRead, .shaderWrite]

    /// Default options for texture creation via MTKTextureLoader.
    public static var defaultOptions: [MTKTextureLoader.Option: Any] {
        [
            .textureUsage: NSNumber(value: defaultUsage.rawValue),
            .generateMipmaps: false,
            .SRGB: false,
            .textureCPUCacheMode: true,
        ]
    }
    /// Optimized for read-only shader access (e.g., input textures).
    public static var shaderReadTextureOptions: [MTKTextureLoader.Option: Any] {
        [
            .textureUsage: NSNumber(value: MTLTextureUsage.shaderRead.rawValue),
            .generateMipmaps: false,
            .SRGB: false,
            .textureCPUCacheMode: true,
        ]
    }

    public let texture: MTLTexture

    /// 像素缓冲解析后的纹理源。
    ///
    /// 对于普通 RGBA pixel buffer，`planeTextures` 只包含主纹理；
    /// 对于 multi-plane YCbCr 输入，`primaryTexture` 仍保持轻量入口，
    /// 但 `planeTextures` 会把所有可直接桥接的 plane textures 一并暴露出来。
    public struct PixelBufferTextureSource {
        public let primaryTexture: MTLTexture
        public let planeTextures: [MTLTexture]
        public let bridgePlan: PixelBufferTextureBridgePlan
        public let retainedOwners: [AnyObject]

        public init(primaryTexture: MTLTexture, planeTextures: [MTLTexture], bridgePlan: PixelBufferTextureBridgePlan, retainedOwners: [AnyObject] = []) {
            self.primaryTexture = primaryTexture
            self.planeTextures = planeTextures
            self.bridgePlan = bridgePlan
            self.retainedOwners = retainedOwners
        }

        public var requiresPlaneAwareDecoding: Bool {
            bridgePlan.requiresColorConversion && planeTextures.count > 1
        }

        public var exposesAllDirectPlaneTextures: Bool {
            bridgePlan.directPlaneBridgeCount == planeTextures.count && bridgePlan.supportsDirectPlaneTextures
        }
    }
    /// Is it a blank texture?
    public var isBlank: Bool { texture.c7.isBlank() }
    public init(with texture: MTLTexture) { self.texture = texture }

    /// Resolves a CPU upload row stride that satisfies Metal's texture-buffer alignment requirement.
    ///
    /// This keeps the common "packed RGBA bytes" call site lightweight while avoiding
    /// small-texture upload failures on platforms that require wider row alignment.
    public static func alignedBytesPerRow(minimum: Int, pixelFormat: MTLPixelFormat, device: MTLDevice = HarbethContext.shared.device) -> Int {
        let alignment: Int
        if #available(iOS 13.0, macOS 10.15, tvOS 13.0, *) {
            alignment = max(device.minimumTextureBufferAlignment(for: pixelFormat), 1)
        } else {
            alignment = 1
        }
        let clampedMinimum = max(minimum, 1)
        let remainder = clampedMinimum % alignment
        return remainder == 0 ? clampedMinimum : clampedMinimum + alignment - remainder
    }

    /// Expands packed CPU image bytes into an upload buffer whose row stride satisfies Metal alignment.
    public static func alignedTextureBytes(_ bytes: [UInt8],
                                           packedBytesPerRow: Int,
                                           height: Int,
                                           pixelFormat: MTLPixelFormat,
                                           device: MTLDevice = HarbethContext.shared.device) -> (bytes: [UInt8], bytesPerRow: Int) {
        let alignedRowBytes = alignedBytesPerRow(
            minimum: packedBytesPerRow,
            pixelFormat: pixelFormat,
            device: device
        )
        guard alignedRowBytes != packedBytesPerRow else {
            return (bytes, packedBytesPerRow)
        }
        var alignedBytes = [UInt8](repeating: 0, count: alignedRowBytes * max(height, 1))
        for row in 0..<height {
            let sourceStart = row * packedBytesPerRow
            let sourceEnd = sourceStart + packedBytesPerRow
            let destinationStart = row * alignedRowBytes
            alignedBytes.replaceSubrange(
                destinationStart..<(destinationStart + packedBytesPerRow),
                with: bytes[sourceStart..<sourceEnd]
            )
        }
        return (alignedBytes, alignedRowBytes)
    }

    /// Uploads packed CPU bytes into a texture while automatically fixing row alignment.
    ///
    /// Prefer this helper when the source row stride is tightly packed, for example
    /// `width * 4` RGBA8 buffers built in tests, diagnostics, or lightweight host-side tools.
    public static func replaceTexture(_ texture: MTLTexture, region: MTLRegion, mipmapLevel: Int = 0, bytes: [UInt8], packedBytesPerRow: Int) {
        let upload = alignedTextureBytes(
            bytes,
            packedBytesPerRow: packedBytesPerRow,
            height: region.size.height,
            pixelFormat: texture.pixelFormat,
            device: texture.device
        )
        texture.replace(
            region: region,
            mipmapLevel: mipmapLevel,
            withBytes: upload.bytes,
            bytesPerRow: upload.bytesPerRow
        )
    }
}

extension TextureLoader {

    /// Creates a Metal texture from a finite Core Image recipe without crossing a CGImage readback boundary.
    public init(with ciImage: CIImage, options: [MTKTextureLoader.Option: Any]? = nil) throws {
        let extent = ciImage.extent.integral
        guard extent.isNull == false, extent.isInfinite == false, extent.width > 0, extent.height > 0 else {
            throw HarbethError.configurationInvalid("CIImage input requires a finite, non-empty extent.")
        }
        if let pixelBuffer = ciImage.pixelBuffer {
            try self.init(with: pixelBuffer, options: options)
            return
        }
        if #available(iOS 18.0, macOS 15.0, tvOS 18.0, *), let metalTexture = ciImage.metalTexture {
            self.init(with: metalTexture)
            return
        }
        let pixelFormat = TextureLoader.preferredPixelFormat(for: ciImage)
        let texture = try TextureLoader.makeTexture(
            width: Int(extent.width),
            height: Int(extent.height),
            options: [.texturePixelFormat: pixelFormat],
            identifier: "CIImageInput"
        )
        guard let commandBuffer = HarbethContext.shared.makeCommandBuffer() else {
            HarbethContext.shared.texturePool.enqueueTextureSync(texture)
            throw HarbethError.commandBuffer
        }
        let normalizedImage = extent.origin == .zero ? ciImage : ciImage.transformed(
            by: CGAffineTransform(
                translationX: -extent.origin.x,
                y: -extent.origin.y
            )
        )
        HarbethContext.shared.coreImageContext.render(
            normalizedImage,
            to: texture,
            commandBuffer: commandBuffer,
            bounds: CGRect(origin: .zero, size: extent.size),
            colorSpace: ciImage.colorSpace ?? HarbethContext.shared.colorSpace
        )
        do {
            try commandBuffer.commitAndWaitUntilCompleted(identifier: "CIImageInput")
            HarbethContext.shared.recycleCommandBuffer(commandBuffer)
            self.init(with: texture)
        } catch {
            HarbethContext.shared.texturePool.enqueueTextureSync(texture)
            HarbethContext.shared.recycleCommandBuffer(commandBuffer)
            throw error
        }
    }

    /// Creates a new MTLTexture from a given bitmap image.
    /// - Parameters:
    ///   - cgImage: Bitmap image
    ///   - options: Dictonary of MTKTextureLoaderOptions.
    public init(with cgImage: CGImage, options: [MTKTextureLoader.Option: Any]? = nil) throws {
        let loader = HarbethContext.shared.runtimeDevice.textureLoader
        let options = options ?? TextureLoader.defaultOptions
        let preferredPixelFormat = TextureLoader.preferredPixelFormat(for: cgImage)
        // 部分 ImageIO 的 XRGB/RGBX 图被 MetalKit 按 BGRA 解释，占位字节会变成颜色/alpha。
        // 先用 Core Graphics 兑现不透明输入的通道合同，不能把没有 alpha 的图片当预乘图。
        if cgImage.alphaInfo == .noneSkipFirst || cgImage.alphaInfo == .noneSkipLast {
            let format: MTLPixelFormat = preferredPixelFormat == .rgba8Unorm && (options[.SRGB] as? Bool) == true
                ? .rgba8Unorm_srgb : preferredPixelFormat
            self.texture = try TextureLoader.drawCGImageToTexture(cgImage, pixelFormat: format)
            return
        }
        if let texture = try? loader.newTexture(cgImage: cgImage, options: options),
           preferredPixelFormat != .rgba16Float || texture.pixelFormat == .rgba16Float {
            self.texture = texture
            return
        }
        // MetalKit 不保证 CGImage 的精确纹理位深；HDR/扩展线性输入必须校验为 16F。
        self.texture = try TextureLoader.drawCGImageToTexture(cgImage, pixelFormat: preferredPixelFormat)
    }

    /// Creates a new MTLTexture from a CVPixelBuffer.
    /// - Parameters:
    ///   - pixelBuffer: Pixel buffer to load.
    ///   - options: Dictonary of MTKTextureLoaderOptions.
    public init(with pixelBuffer: CVPixelBuffer, options: [MTKTextureLoader.Option: Any]? = nil) throws {
        let source = try TextureLoader.resolveTextureSource(with: pixelBuffer, options: options)
        if source.requiresPlaneAwareDecoding {
            self.texture = try TextureLoader.decodeYCbCrTextureSource(source, owner: pixelBuffer)
        } else {
            self.texture = source.primaryTexture
        }
    }

    /// Creates a new MTLTexture from a CMSampleBuffer.
    /// - Parameters:
    ///   - sampleBuffer: Sample buffer whose image buffer should be loaded.
    ///   - options: Dictonary of MTKTextureLoaderOptions.
    public init(with sampleBuffer: CMSampleBuffer, options: [MTKTextureLoader.Option: Any]? = nil) throws {
        let source = try TextureLoader.resolveTextureSource(with: sampleBuffer, options: options)
        if source.requiresPlaneAwareDecoding {
            guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
                throw HarbethError.CMSampleBufferToCVPixelBuffer
            }
            self.texture = try TextureLoader.decodeYCbCrTextureSource(source, owner: pixelBuffer)
        } else {
            self.texture = source.primaryTexture
        }
    }

    /// Creates a new MTLTexture from a UIImage / NSImage.
    /// - Parameters:
    ///   - image: A UIImage / NSImage.
    ///   - options: Dictonary of MTKTextureLoaderOptions.
    public init(with image: C7Image, options: [MTKTextureLoader.Option: Any]? = nil) throws {
        #if os(iOS) || os(tvOS)
        let normalizedImage = image.imageOrientation == .up ? image : image.c7.flattened(isOpaque: false)
        if let cgImage = normalizedImage.cgImage {
            try self.init(with: cgImage, options: options)
        } else {
            throw HarbethError.image2CGImage
        }
        #else
        if let cgImage = image.cgImage {
            try self.init(with: cgImage, options: options)
        } else {
            throw HarbethError.image2CGImage
        }
        #endif
    }

    /// Creates a new MTLTexture from a Data.
    /// - Parameters:
    ///   - data: Data.
    ///   - options: Dictonary of MTKTextureLoaderOptions.
    public init(with data: Data, options: [MTKTextureLoader.Option: Any]? = nil) throws {
        let loader = HarbethContext.shared.runtimeDevice.textureLoader
        let options = options ?? TextureLoader.defaultOptions
        self.texture = try loader.newTexture(data: data, options: options)
    }

    public init(with data: Data, loadingOptions: ImageLoadingOptions, options: [MTKTextureLoader.Option: Any]? = nil) throws {
        let source = CGImageSourceCreateWithData(data as CFData, nil)
        guard let source else {
            throw HarbethError.source2Texture
        }
        let cgImage = try TextureLoader.loadCGImage(from: source, loadingOptions: loadingOptions)
        try self.init(with: cgImage, options: options)
    }

    public init(with url: URL, loadingOptions: ImageLoadingOptions = .default, options: [MTKTextureLoader.Option: Any]? = nil) throws {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            throw HarbethError.source2Texture
        }
        let cgImage = try TextureLoader.loadCGImage(from: source, loadingOptions: loadingOptions)
        try self.init(with: cgImage, options: options)
    }

    public init(with asset: ImageAsset, options: [MTKTextureLoader.Option: Any]? = nil) throws {
        switch asset.storage {
        case .data(let data):
            try self.init(with: data, loadingOptions: asset.loadingOptions, options: options)
        case .url(let url):
            try self.init(with: url, loadingOptions: asset.loadingOptions, options: options)
        case .cgImage(let cgImage):
            let transformed = try TextureLoader.loadCGImage(from: cgImage, loadingOptions: asset.loadingOptions)
            try self.init(with: transformed, options: options)
        }
    }

    public init(with bundleURL: URL, name: String, options: [MTKTextureLoader.Option: Any]? = nil) throws {
        let loader = HarbethContext.shared.runtimeDevice.textureLoader
        guard let assetBundle = Bundle(url: bundleURL),
              let imageURL = assetBundle.url(forResource: name, withExtension: nil) else {
            throw HarbethError.makeTexture
        }
        let options = options ?? TextureLoader.defaultOptions
        self.texture = try loader.newTexture(URL: imageURL, options: options)
    }

    #if os(macOS)
    /// Creates a new MTLTexture from a NSBitmapImageRep.
    /// - Parameters:
    ///   - bitmap: NSBitmapImageRep.
    ///   - pixelFormat: Indicates the pixelFormat, The format of the picture should be consistent with the data.
    public init(with bitmap: NSBitmapImageRep, pixelFormat: MTLPixelFormat = .rgba8Unorm) throws {
        guard let data = bitmap.bitmapData else {
            throw HarbethError.bitmapDataNotFound
        }
        let texture = try TextureLoader.makeTexture(
            width: bitmap.pixelsWide,
            height: bitmap.pixelsHigh,
            options: [TextureLoader.Option.texturePixelFormat: pixelFormat]
        )
        let region = MTLRegionMake2D(0, 0, bitmap.pixelsWide, bitmap.pixelsHigh)
        texture.replace(region: region, mipmapLevel: 0, withBytes: data, bytesPerRow: bitmap.bytesPerRow)
        self.texture = texture
    }
    #endif
}

extension TextureLoader {
    struct YCbCrDecodeStrategy {
        let layout: YCbCrPlaneDecodeFilter.Layout
        let conversionMatrix: Matrix3x3
        let conversionOffset: SIMD3<Float>
        let destinationPixelFormat: MTLPixelFormat
        let descriptor: String
        let matrixContract: YCbCrDecodeMatrix
    }

    /// 仅 BGRA8 的显式 sRGB 输入允许硬件解码；其它格式仍使用其桥接合同。
    public static func resolveTextureSource(with pixelBuffer: CVPixelBuffer, options: [MTKTextureLoader.Option: Any]? = nil, decodesSRGB: Bool = false) throws -> PixelBufferTextureSource {
        let bridgePlan = pixelBuffer.c7.makeTextureBridgePlan()
        if decodesSRGB {
            guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA,
                  bridgePlan.loadStrategy == .directMetalTexture,
                  let reference = pixelBuffer.c7.convertPlaneTextureReference(
                    textureCache: HarbethContext.shared.cvMetalTextureCache,
                    pixelFormat: .bgra8Unorm_srgb,
                    planeIndex: 0
                  ) else { throw HarbethError.source2Texture }
            return PixelBufferTextureSource(
                primaryTexture: reference.texture,
                planeTextures: [reference.texture],
                bridgePlan: bridgePlan,
                retainedOwners: [pixelBuffer, reference.owner]
            )
        }
        switch bridgePlan.loadStrategy {
        case .directMetalTexture:
            #if targetEnvironment(simulator)
            guard let texture = pixelBuffer.c7.toMTLTexture() else { throw HarbethError.source2Texture }
            return PixelBufferTextureSource(
                primaryTexture: texture,
                planeTextures: [texture],
                bridgePlan: bridgePlan,
                retainedOwners: [pixelBuffer]
            )
            #else
            guard let format = bridgePlan.contract.preferredMetalPixelFormat,
                  let reference = pixelBuffer.c7.convertPlaneTextureReference(
                    textureCache: HarbethContext.shared.cvMetalTextureCache,
                    pixelFormat: format,
                    planeIndex: 0
                  ) else { throw HarbethError.source2Texture }
            // 句柄归单次纹理源持有，避免给纹理挂载长期 owner 导致采集池滞留。
            return PixelBufferTextureSource(
                primaryTexture: reference.texture,
                planeTextures: [reference.texture],
                bridgePlan: bridgePlan,
                retainedOwners: [pixelBuffer, reference.owner]
            )
            #endif
        case .directPlaneTexture:
            #if targetEnvironment(simulator)
            guard let texture = pixelBuffer.c7.toMTLTexture() else {
                throw HarbethError.source2Texture
            }
            return PixelBufferTextureSource(
                primaryTexture: texture,
                planeTextures: [texture],
                bridgePlan: bridgePlan,
                retainedOwners: TextureLoader.resolveRetainedOwners(primaryTexture: texture, fallbackOwner: pixelBuffer)
            )
            #else
            let references = pixelBuffer.c7.createPlaneTextureReferences()
            let textures = references.map(\.texture)
            if let primary = textures.first, textures.count == bridgePlan.directPlaneBridgeCount {
                return PixelBufferTextureSource(
                    primaryTexture: primary,
                    planeTextures: textures,
                    bridgePlan: bridgePlan,
                    retainedOwners: [pixelBuffer] + references.map(\.owner)
                )
            }
            guard let cgImage = pixelBuffer.c7.toCGImage() else {
                throw HarbethError.source2Texture
            }
            let texture = try TextureLoader(with: cgImage, options: options).texture
            TextureOwnerRegistry.attach(pixelBuffer, to: texture)
            return PixelBufferTextureSource(
                primaryTexture: texture,
                planeTextures: [texture],
                bridgePlan: bridgePlan,
                retainedOwners: [pixelBuffer]
            )
            #endif
        case .cgImageFallback:
            guard let cgImage = pixelBuffer.c7.toCGImage() else {
                throw HarbethError.source2Texture
            }
            let texture = try TextureLoader(with: cgImage, options: options).texture
            TextureOwnerRegistry.attach(pixelBuffer, to: texture)
            return PixelBufferTextureSource(
                primaryTexture: texture,
                planeTextures: [texture],
                bridgePlan: bridgePlan,
                retainedOwners: [pixelBuffer]
            )
        case .cpuCopyFallback:
            let texture = try copyTextureFromPixelBuffer(pixelBuffer, bridgePlan: bridgePlan)
            return PixelBufferTextureSource(
                primaryTexture: texture,
                planeTextures: [texture],
                bridgePlan: bridgePlan,
                retainedOwners: [pixelBuffer]
            )
        }
    }

    public static func resolveTextureSource(with sampleBuffer: CMSampleBuffer, options: [MTKTextureLoader.Option: Any]? = nil) throws -> PixelBufferTextureSource {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            throw HarbethError.CMSampleBufferToCVPixelBuffer
        }
        let source = try resolveTextureSource(with: pixelBuffer, options: options)
        return PixelBufferTextureSource(
            primaryTexture: source.primaryTexture,
            planeTextures: source.planeTextures,
            bridgePlan: source.bridgePlan,
            retainedOwners: source.retainedOwners
        )
    }

    private static func copyTextureFromPixelBuffer(_ pixelBuffer: CVPixelBuffer, bridgePlan: PixelBufferTextureBridgePlan) throws -> MTLTexture {
        let pixelFormat = bridgePlan.contract.preferredMetalPixelFormat
            ?? TextureLoader.pixelFormat(from: CVPixelBufferGetPixelFormatType(pixelBuffer))
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        guard let texture = HarbethContext.shared.device.makeTexture(descriptor: .texture2DDescriptor(
            pixelFormat: pixelFormat,
            width: width,
            height: height,
            mipmapped: false
        )) else {
            throw HarbethError.textureLoader
        }
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else {
            throw HarbethError.source2Texture
        }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let region = MTLRegionMake2D(0, 0, width, height)
        texture.replace(region: region, mipmapLevel: 0, withBytes: baseAddress, bytesPerRow: bytesPerRow)
        TextureOwnerRegistry.attach(pixelBuffer, to: texture)
        return texture
    }

    static func makeYCbCrDecodeStrategy(for pixelBuffer: CVPixelBuffer, bridgePlan: PixelBufferTextureBridgePlan) -> YCbCrDecodeStrategy? {
        guard bridgePlan.requiresColorConversion else {
            return nil
        }
        let layout: YCbCrPlaneDecodeFilter.Layout
        switch bridgePlan.contract.colorModel {
        case .yCbCrBiPlanar:
            layout = .biPlanar
        case .yCbCrTriPlanar:
            layout = .triPlanar
        case .rgba, .monochrome, .unknown:
            return nil
        }
        let isTenBitBiPlanar = bridgePlan.contract.cvPixelFormatType == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            || bridgePlan.contract.cvPixelFormatType == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
            || bridgePlan.contract.cvPixelFormatType == kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange
            || bridgePlan.contract.cvPixelFormatType == kCVPixelFormatType_422YpCbCr10BiPlanarFullRange
        let isFullRange = bridgePlan.contract.cvPixelFormatType == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            || bridgePlan.contract.cvPixelFormatType == kCVPixelFormatType_420YpCbCr8PlanarFullRange
            || bridgePlan.contract.cvPixelFormatType == kCVPixelFormatType_422YpCbCr8BiPlanarFullRange
            || bridgePlan.contract.cvPixelFormatType == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
            || bridgePlan.contract.cvPixelFormatType == kCVPixelFormatType_422YpCbCr10BiPlanarFullRange
        let destinationPixelFormat: MTLPixelFormat = {
            if isTenBitBiPlanar {
                return .rgba16Float
            }
            if let colorSpace = bridgePlan.contract.attachmentColorSpace, colorSpace.isWideGamut || colorSpace.isHDRTransfer {
                return .rgba16Float
            }
            return .rgba8Unorm
        }()
        let lumaOffset: Float = isFullRange ? 0.0 : (isTenBitBiPlanar ? -(64.0 / 1023.0) : (-16.0 / 255.0))
        let descriptorSuffix = isTenBitBiPlanar ? "10Bit" : ""
        let conversionMatrix: Matrix3x3
        let descriptor: String
        if bridgePlan.contract.yCbCrMatrixAttachment == .ituR709_2 {
            conversionMatrix = isFullRange ? Matrix3x3.Kernel.to709FullRange : Matrix3x3.Kernel.to709
            descriptor = (isFullRange ? "709FullRange" : "709VideoRange") + descriptorSuffix
            let matrixContract: YCbCrDecodeMatrix = isFullRange ? .bt709FullRange : .bt709VideoRange
            return YCbCrDecodeStrategy(
                layout: layout,
                conversionMatrix: conversionMatrix,
                conversionOffset: SIMD3<Float>(lumaOffset, -0.5, -0.5),
                destinationPixelFormat: destinationPixelFormat,
                descriptor: descriptor,
                matrixContract: matrixContract
            )
        } else if bridgePlan.contract.yCbCrMatrixAttachment == .ituR2020 {
            conversionMatrix = isFullRange ? Matrix3x3.Kernel.to2020FullRange : Matrix3x3.Kernel.to2020
            descriptor = (isFullRange ? "2020FullRange" : "2020VideoRange") + descriptorSuffix
            let matrixContract: YCbCrDecodeMatrix = isFullRange ? .bt2020FullRange : .bt2020VideoRange
            return YCbCrDecodeStrategy(
                layout: layout,
                conversionMatrix: conversionMatrix,
                conversionOffset: SIMD3<Float>(lumaOffset, -0.5, -0.5),
                destinationPixelFormat: destinationPixelFormat,
                descriptor: descriptor,
                matrixContract: matrixContract
            )
        } else if isFullRange {
            conversionMatrix = Matrix3x3.Kernel.to601FullRange
            descriptor = "601FullRange" + descriptorSuffix
        } else {
            conversionMatrix = Matrix3x3.Kernel.to601
            descriptor = "601VideoRange" + descriptorSuffix
        }
        return YCbCrDecodeStrategy(
            layout: layout,
            conversionMatrix: conversionMatrix,
            conversionOffset: SIMD3<Float>(lumaOffset, -0.5, -0.5),
            destinationPixelFormat: destinationPixelFormat,
            descriptor: descriptor,
            matrixContract: isFullRange ? .bt601FullRange : .bt601VideoRange
        )
    }

    static func makeYCbCrDecodeContract(for pixelBuffer: CVPixelBuffer, bridgePlan: PixelBufferTextureBridgePlan) -> YCbCrDecodeContract? {
        guard let strategy = makeYCbCrDecodeStrategy(for: pixelBuffer, bridgePlan: bridgePlan) else {
            return nil
        }
        let layout: YCbCrPlaneLayout = strategy.layout == .biPlanar ? .biPlanar : .triPlanar
        return YCbCrDecodeContract(
            layout: layout,
            matrix: strategy.matrixContract,
            componentBitDepth: yCbCrComponentBitDepth(for: bridgePlan.contract.cvPixelFormatType),
            destinationPixelFormat: strategy.destinationPixelFormat
        )
    }

    private static func yCbCrComponentBitDepth(for pixelFormatType: OSType) -> Int {
        switch pixelFormatType {
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
             kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
             kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange,
             kCVPixelFormatType_422YpCbCr10BiPlanarFullRange:
            return 10
        default:
            return 8
        }
    }

    static func makeBridgePolicy(for bridgePlan: PixelBufferTextureBridgePlan) -> PixelBufferBridgePolicy {
        if bridgePlan.requiresColorConversion && bridgePlan.directPlaneBridgeCount > 1 {
            return .directPlaneDecodeToRGBA
        }
        switch bridgePlan.loadStrategy {
        case .directMetalTexture:
            return .directTexturePassthrough
        case .directPlaneTexture:
            return .directPlanePassthrough
        case .cgImageFallback:
            return .cgImageMaterialization
        case .cpuCopyFallback:
            return .cpuCopyMaterialization
        }
    }

    /// 仅解析来源，不提交 GPU；同步 TextureLoader 入口继续保留原物化合同。
    static func planeAwarePreparation(_ source: ImageSource) throws -> (texture: MTLTexture, filter: C7FilterProtocol)? {
        let pixelBuffer: CVPixelBuffer
        switch source {
        case .pixelBuffer(let value): pixelBuffer = value
        case .sampleBuffer(let value):
            guard let value = CMSampleBufferGetImageBuffer(value) else { throw HarbethError.CMSampleBufferToCVPixelBuffer }
            pixelBuffer = value
        default: return nil
        }
        let bridge = pixelBuffer.c7.makeTextureBridgePlan()
        guard bridge.requiresColorConversion, bridge.directPlaneBridgeCount > 1 else { return nil }
        let resolved = try resolveTextureSource(with: pixelBuffer)
        guard resolved.requiresPlaneAwareDecoding,
              let strategy = makeYCbCrDecodeStrategy(for: pixelBuffer, bridgePlan: resolved.bridgePlan) else { return nil }
        let filter = PreparedYCbCrDecode(
            decode: YCbCrPlaneDecodeFilter(layout: strategy.layout, conversionMatrix: strategy.conversionMatrix,
                conversionOffset: strategy.conversionOffset, planeTextures: resolved.planeTextures),
            size: C7Size(width: resolved.bridgePlan.contract.width, height: resolved.bridgePlan.contract.height),
            format: strategy.destinationPixelFormat, owners: resolved.retainedOwners
        )
        return (resolved.primaryTexture, filter)
    }

    private static func decodeYCbCrTextureSource(_ source: PixelBufferTextureSource, owner: CVPixelBuffer) throws -> MTLTexture {
        guard let strategy = makeYCbCrDecodeStrategy(for: owner, bridgePlan: source.bridgePlan) else {
            return source.primaryTexture
        }
        let outputTexture = try makeTexture(
            width: source.bridgePlan.contract.width,
            height: source.bridgePlan.contract.height,
            options: [.texturePixelFormat: strategy.destinationPixelFormat],
            identifier: "YCbCrDecode"
        )
        let filter = YCbCrPlaneDecodeFilter(
            layout: strategy.layout,
            conversionMatrix: strategy.conversionMatrix,
            conversionOffset: strategy.conversionOffset,
            planeTextures: source.planeTextures
        )
        guard let commandBuffer = HarbethContext.shared.makeCommandBuffer() else {
            HarbethContext.shared.texturePool.enqueueTextureSync(outputTexture)
            throw HarbethError.commandBuffer
        }
        do {
            commandBuffer.label = "Harbeth.YCbCrDecode.\(strategy.descriptor)"
            _ = try filter.applyAtTexture(form: source.primaryTexture, to: outputTexture, for: commandBuffer)
            try commandBuffer.commitAndWaitUntilCompleted(identifier: "YCbCrDecode")
            HarbethContext.shared.recycleCommandBuffer(commandBuffer)
            return outputTexture
        } catch {
            HarbethContext.shared.texturePool.enqueueTextureSync(outputTexture)
            HarbethContext.shared.recycleCommandBuffer(commandBuffer)
            throw error
        }
    }

    private static func resolveRetainedOwners(primaryTexture: MTLTexture, fallbackOwner: AnyObject) -> [AnyObject] {
        let owners = TextureOwnerRegistry.owners(for: primaryTexture)
        return owners.isEmpty ? [fallbackOwner] : owners
    }

    private static func attachOwner(_ owner: AnyObject, to texture: MTLTexture) {
        let owners = TextureOwnerRegistry.owners(for: texture)
        guard owners.contains(where: { $0 === owner }) == false else { return }
        TextureOwnerRegistry.attach(owners + [owner], to: texture)
    }

    public struct Option: Hashable, Equatable, RawRepresentable, @unchecked Sendable {
        public let rawValue: UInt16
        public init(rawValue: UInt16) {
            self.rawValue = rawValue
        }
    }

    /// Unified entry point for creating empty textures with pooling.
    /// - Parameters:
    ///   - width: The texture width, must be greater than 0, maximum resolution is 16384.
    ///   - height: The texture height, must be greater than 0, maximum resolution is 16384.
    ///   - options: Configure other parameters about generating metal textures.
    ///   - identifier: Identifier used by pooling and performance diagnostics.
    public static func makeTexture(width: Int, height: Int, options: [Option: Any]? = nil, identifier: String = "Render") throws -> MTLTexture {
        let configuration = makeTextureConfiguration(width: width, height: height, options: options)
        let allocator = HarbethContext.shared.textureAllocator
        if let texture = allocator.dequeueTexture(
            matching: configuration.descriptor,
            allowsSizeTolerance: configuration.allowsSizeTolerance
        ) {
            HarbethContext.shared.performanceMonitor.recordTextureCreation(identifier, created: false)
            HarbethContext.shared.performanceMonitor.recordTextureReuse(identifier, source: "TexturePool")
            return texture
        }
        guard let texture = allocator.makeTexture(
            descriptor: configuration.descriptor,
            device: HarbethContext.shared.device
        ) else {
            throw HarbethError.makeTexture
        }
        HarbethContext.shared.performanceMonitor.recordTextureCreation(identifier, created: true)
        HarbethContext.shared.performanceMonitor.recordRenderTargetCreation(identifier)
        if HarbethContext.shared.enablePerformanceMonitor {
            HarbethContext.shared.performanceMonitor.recordMemoryAllocation(identifier, bytes: texture.allocatedSize, source: "Texture")
        }
        return texture
    }

    /// Creates a texture lease whose lifetime controls when the texture is
    /// returned to the pool. This is the preferred API for texture-first frame
    /// renderers that need deterministic ownership.
    public static func makeTextureLease(width: Int, height: Int, options: [Option: Any]? = nil, identifier: String = "Render") throws -> TextureLease {
        let configuration = makeTextureConfiguration(width: width, height: height, options: options)
        let logicalExtent = C7Size(width: configuration.descriptor.width, height: configuration.descriptor.height)
        let allocator = HarbethContext.shared.textureAllocator
        if let lease = allocator.dequeueTextureLease(
            matching: configuration.descriptor,
            allowsSizeTolerance: configuration.allowsSizeTolerance,
            logicalExtent: logicalExtent
        ) {
            HarbethContext.shared.performanceMonitor.recordTextureCreation(identifier, created: false)
            HarbethContext.shared.performanceMonitor.recordTextureReuse(identifier, source: "TextureLease")
            return lease
        }

        guard let texture = allocator.makeTexture(
            descriptor: configuration.descriptor,
            device: HarbethContext.shared.device
        ) else {
            throw HarbethError.makeTexture
        }
        HarbethContext.shared.performanceMonitor.recordTextureCreation(identifier, created: true)
        HarbethContext.shared.performanceMonitor.recordRenderTargetCreation(identifier)
        if HarbethContext.shared.enablePerformanceMonitor {
            HarbethContext.shared.performanceMonitor.recordMemoryAllocation(identifier, bytes: texture.allocatedSize, source: "Texture")
        }
        return allocator.makeLease(for: texture, logicalExtent: logicalExtent)
    }

    public static func makeTexture(at size: CGSize, options: [Option: Any]? = nil, identifier: String = "Render") throws -> MTLTexture {
        return try makeTexture(width: Int(size.width), height: Int(size.height), options: options, identifier: identifier)
    }

    static func makeTextureConfiguration(width: Int, height: Int, options: [Option: Any]?) -> (descriptor: MTLTextureDescriptor, allowsSizeTolerance: Bool) {
        let opts = options ?? [:]
        let pixelFormat = opts[.texturePixelFormat] as? MTLPixelFormat ?? .rgba8Unorm
        let usage = opts[.textureUsage] as? MTLTextureUsage ?? defaultUsage
        let sampleCount = max((opts[.textureSampleCount] as? Int) ?? 1, 1)
        let requestedMipmapped = (opts[.textureMipmapped] as? Bool) ?? false
        let requestedAllowGPUOptimized = (opts[.textureAllowGPUOptimizedContents] as? Bool) ?? true
        let allowsSizeTolerance = (opts[.textureAllowsSizeTolerance] as? Bool) ?? false
        let storageMode = (opts[.textureStorageMode] as? MTLStorageMode) ?? defaultStorageMode(for: usage)
        let cpuCacheMode = (opts[.textureCPUCacheMode] as? MTLCPUCacheMode) ?? .defaultCache
        let hazardTrackingMode = (opts[.textureHazardTrackingMode] as? MTLHazardTrackingMode) ?? .default
        let (maxWidth, maxHeight) = Device.makeTexture2DMaxSize(width: width, height: height)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: pixelFormat,
            width: max(maxWidth, 1),
            height: max(maxHeight, 1),
            mipmapped: requestedMipmapped && sampleCount == 1
        )
        descriptor.usage = usage
        descriptor.storageMode = storageMode
        descriptor.cpuCacheMode = cpuCacheMode
        descriptor.hazardTrackingMode = hazardTrackingMode
        descriptor.sampleCount = sampleCount
        descriptor.textureType = sampleCount > 1 ? .type2DMultisample : .type2D
        if #available(iOS 12.0, macOS 10.14, tvOS 12.0, *) {
            descriptor.allowGPUOptimizedContents = storageMode == .private ? requestedAllowGPUOptimized : false
        }
        return (descriptor, allowsSizeTolerance)
    }

    private static func defaultStorageMode(for usage: MTLTextureUsage) -> MTLStorageMode {
        #if os(iOS) || os(tvOS) || targetEnvironment(simulator)
        return .shared
        #else
        // 默认结果仍允许 CPU 检查；明确的 GPU-only 中间资源可通过 option 选择 private。
        return usage.contains(.shaderWrite) ? .shared : .private
        #endif
    }
}

extension TextureLoader {

    public static func shaderReadTexture(with cgImage: CGImage) throws -> MTLTexture {
        try TextureLoader(with: cgImage, options: shaderReadTextureOptions).texture
    }

    public static func copyTexture(with texture: MTLTexture, identifier: String = "Render") throws -> MTLTexture {
        let width = texture.width, height = texture.height
        // 纹理最好不要又作为输入纹理又作为输出纹理，否则会出现重复内容，
        // 所以需要新的纹理来承载输出。返回给调用方的纹理不能同时入池，
        // 否则后续 dequeue 可能覆盖仍在使用或 GPU in-flight 的纹理。
        return try makeTexture(
            width: width,
            height: height,
            options: [
                .texturePixelFormat: texture.pixelFormat,
                .textureUsage: texture.usage,
                .textureSampleCount: texture.sampleCount,
                .textureStorageMode: texture.storageMode,
                .textureCPUCacheMode: texture.cpuCacheMode,
                .textureHazardTrackingMode: texture.hazardTrackingMode,
                .textureMipmapped: texture.mipmapLevelCount > 1,
                .textureAllowsSizeTolerance: true,
            ],
            identifier: identifier
        )
    }

    private static func pixelFormat(from cvFormat: OSType) -> MTLPixelFormat {
        switch cvFormat {
        case kCVPixelFormatType_32BGRA:
            return .bgra8Unorm
        case kCVPixelFormatType_32RGBA:
            return .rgba8Unorm
        case kCVPixelFormatType_64RGBAHalf:
            return .rgba16Float
        case kCVPixelFormatType_OneComponent8:
            return .r8Unorm
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
             kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
             kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange,
             kCVPixelFormatType_422YpCbCr10BiPlanarFullRange:
            return .rgba16Float
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
            return .bgra8Unorm
        default: return .bgra8Unorm
        }
    }

    private static func loadCGImage(from source: CGImageSource, loadingOptions: ImageLoadingOptions) throws -> CGImage {
        let cfOptions = makeImageSourceOptions(loadingOptions: loadingOptions)
        if loadingOptions.sizePolicy.resolvedMaxPixelSize() != nil,
           let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, cfOptions) {
            return try applyLoadingOptionsIfNeeded(to: thumbnail, loadingOptions: loadingOptions)
        }
        if let image = CGImageSourceCreateImageAtIndex(source, 0, cfOptions) {
            return try applyLoadingOptionsIfNeeded(to: image, loadingOptions: loadingOptions)
        }
        throw HarbethError.source2Texture
    }

    private static func loadCGImage(from cgImage: CGImage, loadingOptions: ImageLoadingOptions) throws -> CGImage {
        try applyLoadingOptionsIfNeeded(to: cgImage, loadingOptions: loadingOptions)
    }

    private static func makeImageSourceOptions(loadingOptions: ImageLoadingOptions) -> CFDictionary {
        var options: [CFString: Any] = [
            kCGImageSourceShouldCache: false,
            kCGImageSourceShouldCacheImmediately: false
        ]
        if let maxPixelSize = loadingOptions.sizePolicy.resolvedMaxPixelSize() {
            options[kCGImageSourceCreateThumbnailFromImageAlways] = true
            options[kCGImageSourceThumbnailMaxPixelSize] = maxPixelSize
            options[kCGImageSourceCreateThumbnailWithTransform] = true
        }
        if loadingOptions.flipsVertically {
            options[kCGImageSourceCreateThumbnailWithTransform] = true
        }
        return options as CFDictionary
    }

    private static func applyLoadingOptionsIfNeeded(to cgImage: CGImage, loadingOptions: ImageLoadingOptions) throws -> CGImage {
        let targetSize: CGSize = {
            switch loadingOptions.sizePolicy {
            case .original:
                return CGSize(width: cgImage.width, height: cgImage.height)
            case .maxPixelSize(let value):
                return CGSize(width: cgImage.width, height: cgImage.height).c7.constrained(
                    CGSize(width: max(value, 1), height: max(value, 1))
                )
            case .fit(let width, let height):
                return CGSize(width: cgImage.width, height: cgImage.height).c7.constrained(
                    CGSize(width: max(width, 1), height: max(height, 1))
                )
            }
        }()

        let outputWidth = max(Int(targetSize.width.rounded(.up)), 1)
        let outputHeight = max(Int(targetSize.height.rounded(.up)), 1)

        guard outputWidth != cgImage.width || outputHeight != cgImage.height || loadingOptions.flipsVertically else {
            return cgImage
        }

        guard let context = CGContext(
            data: nil,
            width: outputWidth,
            height: outputHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: cgImage.colorSpace ?? HarbethContext.shared.colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw HarbethError.contextCreationFailed
        }

        if loadingOptions.flipsVertically {
            context.translateBy(x: 0, y: CGFloat(outputHeight))
            context.scaleBy(x: 1, y: -1)
        }
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: outputWidth, height: outputHeight))

        guard let image = context.makeImage() else {
            throw HarbethError.source2Texture
        }
        return image
    }

    static func preferredPixelFormat(for cgImage: CGImage) -> MTLPixelFormat {
        ImageRasterPlan.requiresHighPrecision(cgImage) ? .rgba16Float : .rgba8Unorm
    }

    private static func preferredPixelFormat(for ciImage: CIImage) -> MTLPixelFormat {
        guard let colorSpace = ciImage.colorSpace else { return .rgba8Unorm }
        switch ImageColorSpaceContract(colorSpace: colorSpace).dynamicRange {
        case .extendedDynamicRange, .highDynamicRange:
            return .rgba16Float
        case .preserveInput, .standardDynamicRange, .custom:
            return .rgba8Unorm
        }
    }

    /// MetalKit 加载不可用或精度不符合时，按输入合同手动创建纹理。
    static func drawCGImageToTexture(_ cgImage: CGImage, pixelFormat: MTLPixelFormat) throws -> MTLTexture {
        let (width, height) = Device.makeTexture2DMaxSize(width: Int(cgImage.width), height: Int(cgImage.height))
        let texture = try makeTexture(
            width: width,
            height: height,
            options: [
                .textureSampleCount: 1,
                .texturePixelFormat: pixelFormat,
                .textureUsage: defaultUsage,
                .textureAllowGPUOptimizedContents: true,
            ]
        )
        let highPrecision = pixelFormat == .rgba16Float
        let bytesPerPixel = highPrecision ? 8 : 4
        let bytesPerRow = alignedBytesPerRow(minimum: width * bytesPerPixel, pixelFormat: pixelFormat)
        let dataSize = bytesPerRow * height
        let data = UnsafeMutableRawPointer.allocate(byteCount: dataSize, alignment: highPrecision ? 8 : 4)
        defer { data.deallocate() }
        let colorSpace = cgImage.colorSpace
            ?? (highPrecision ? CGColorSpace(name: CGColorSpace.extendedLinearSRGB) : HarbethContext.shared.colorSpace)
            ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = highPrecision
            ? CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder16Little.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
            : CGImageAlphaInfo.premultipliedLast.rawValue
        guard let context = CGContext(
            data: data,
            width: width,
            height: height,
            bitsPerComponent: highPrecision ? 16 : 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            throw HarbethError.contextCreationFailed
        }
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        // 目标是尚未初始化的上传缓冲；复制源像素，不能把半透明颜色叠到随机内存上。
        context.setBlendMode(.copy)
        context.draw(cgImage, in: rect)
        // Copy data to texture
        let region = MTLRegionMake2D(0, 0, width, height)
        texture.replace(region: region, mipmapLevel: 0, withBytes: data, bytesPerRow: bytesPerRow)
        return texture
    }
}

extension TextureLoader {
    /// Async convert to metal texture.
    /// - Parameters:
    ///   - cgImage: Bitmap image
    ///   - options: Dictonary of MTKTextureLoaderOptions.
    ///   - identifier: Identifier used by performance diagnostics.
    ///   - success: Successful
    ///   - failed: Failed
    public static func makeTexture(with cgImage: CGImage,
                                   options: [MTKTextureLoader.Option: Any]? = nil,
                                   identifier: String = "Render",
                                   success: @escaping @Sendable (_ texture: MTLTexture) -> Void,
                                   failed: (@Sendable (HarbethError) -> Void)? = nil) {
        let loader = HarbethContext.shared.runtimeDevice.textureLoader
        loader.newTexture(cgImage: cgImage, options: options ?? defaultOptions) { texture, error in
            if let texture = texture {
                HarbethContext.shared.performanceMonitor.recordTextureCreation(identifier, created: true)
                success(texture)
            } else if let error = error {
                failed?(.error(error))
            } else {
                failed?(.error(HarbethError.makeTexture))
            }
        }
    }
    public static func makeTexture(with image: C7Image,
                                   options: [MTKTextureLoader.Option: Any]? = nil,
                                   success: @escaping @Sendable (_ texture: MTLTexture) -> Void,
                                   failed: (@Sendable (HarbethError) -> Void)? = nil) {
        do {
            let texture = try TextureLoader(with: image, options: options).texture
            success(texture)
        } catch {
            failed?(.error(error))
        }
    }
}

extension TextureLoader.Option {

    /// Indicates the pixelFormat, The format of the picture should be consistent with the data.
    /// The default is `MTLPixelFormat.rgba8Unorm`.
    public static let texturePixelFormat: TextureLoader.Option = .init(rawValue: 1 << 1)

    /// Description of texture usage, default is `shaderRead` and `shaderWrite`.
    /// MTLTextureUsage declares how the texture will be used over its lifetime (bitwise OR for multiple uses).
    /// This information may be used by the driver to make optimization decisions.
    public static let textureUsage: TextureLoader.Option = .init(rawValue: 1 << 2)

    /// Describes location and CPU mapping of MTLTexture.
    /// In this mode, CPU and device will nominally both use the same underlying memory when accessing the contents of the texture resource.
    /// However, coherency is only guaranteed at command buffer boundaries to minimize the required flushing of CPU and GPU caches.
    /// This is the default storage mode for iOS Textures.
    public static let textureStorageMode: TextureLoader.Option = .init(rawValue: 1 << 3)

    /// The number of samples in the texture to create. The default value is 1.
    /// When creating Buffer textures sampleCount must be 1. Implementations may round sample counts up to the next supported value.
    public static let textureSampleCount: TextureLoader.Option = .init(rawValue: 1 << 4)

    /// Allow GPU-optimization for the contents of this texture. The default value is true.
    public static let textureAllowGPUOptimizedContents: TextureLoader.Option = .init(rawValue: 1 << 5)

    /// Allows pooled texture reuse within the pool tolerance.
    /// The default is false for render-runtime correctness because geometry and mask
    /// coordinates must match the requested logical extent exactly.
    public static let textureAllowsSizeTolerance: TextureLoader.Option = .init(rawValue: 1 << 6)

    /// 是否创建 mipmap 层。默认 false，避免普通中间纹理无条件增加约三分之一的显存占用。
    public static let textureMipmapped: TextureLoader.Option = .init(rawValue: 1 << 7)

    /// 纹理 CPU cache 模式，默认 `defaultCache`。
    public static let textureCPUCacheMode: TextureLoader.Option = .init(rawValue: 1 << 8)

    /// 纹理 hazard tracking 模式，默认由 Metal 决定。
    public static let textureHazardTrackingMode: TextureLoader.Option = .init(rawValue: 1 << 9)
}

/// 解码是同一渲染程序的首阶段；CV 桥接 owner 随 GPU 完成释放。
struct PreparedYCbCrDecode: C7FilterProtocol {
    let decode: YCbCrPlaneDecodeFilter
    let size: C7Size
    let format: MTLPixelFormat
    let owners: [AnyObject]
    var modifier: ModifierEnum { decode.modifier }
    var memoryAccessPattern: MemoryAccessPattern { .multiTexture }
    var otherInputTextures: C7InputTextures { decode.otherInputTextures }
    var kernelParameterBindings: [KernelParameterBinding] { decode.kernelParameterBindings }
    var kernelOutputContract: RenderOutputContract {
        RenderOutputContract(pixelFormat: PixelFormatContract(pixelFormat: format, preservesInput: false))
    }
    func resize(input: C7Size) -> C7Size { size }
    func combinationBegin(for buffer: MTLCommandBuffer, source texture: MTLTexture, dest: MTLTexture) throws -> MTLTexture {
        let transfer = HarbethUncheckedTransfer(value: owners)
        buffer.addCompletedHandler { _ in withExtendedLifetime(transfer.value) {} }
        return texture
    }
}
