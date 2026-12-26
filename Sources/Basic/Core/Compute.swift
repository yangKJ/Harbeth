//
//  Compute.swift
//  ATMetalBand
//
//  Created by Condy on 2022/2/13.
//

/// 文档
/// https://colin19941.gitbooks.io/metal-programming-guide-zh/content/Data-Parallel_Compute_Processing_Compute_Command_Encoder.html

import Foundation
@preconcurrency import MetalKit

#if os(macOS)
extension C7FilterProtocol {
    /// 离线采样仅支持单个普通计算阶段。调用方持有采样缓冲区并负责提交命令。
    @_spi(PerformanceMeasurement)
    public func encodeSampledCompute(
        from source: MTLTexture, to destination: MTLTexture,
        into command: MTLCommandBuffer, descriptor: MTLComputePassDescriptor
    ) throws -> MTLTexture {
        guard case .compute(let kernel) = resolvedModifierDescription,
              !(self is C7FilterPipelineProtocol), !(self is ImageRegionTransform),
              !(self is C7Resize), !(self is C7LanczosResize), !(self is TemporaryTextureRequirementProviding),
              command.status == .notEnqueued, command.device === source.device, command.device === destination.device,
              command.device.supportsCounterSampling(.atStageBoundary),
              let attachment = descriptor.sampleBufferAttachments[0],
              let samples = attachment.sampleBuffer, samples.device === command.device,
              (0..<samples.sampleCount).contains(attachment.startOfEncoderSampleIndex),
              (0..<samples.sampleCount).contains(attachment.endOfEncoderSampleIndex),
              attachment.startOfEncoderSampleIndex != attachment.endOfEncoderSampleIndex else {
            throw HarbethError.configurationInvalid("计算阶段或 GPU 计量设置不受支持。")
        }
        try (self as? GeometryParameterValidating)?.validateGeometryParameters(inputSize: C7Size(texture: source))
        return try Compute.drawing(
            with: kernel, commandBuffer: command, textures: [destination, source] + otherInputTextures, filter: self,
            makeEncoder: { $0.makeComputeCommandEncoder(descriptor: descriptor) }
        )
    }
}
#endif

struct Compute {
    /// Create a parallel computation pipeline.
    /// Performance intensive operations should not be invoked frequently
    /// - parameter kernel: Specifies the name of the data parallel computing coloring function
    /// - Returns: MTLComputePipelineState
    @inlinable
    static func makeComputePipelineState(with kernel: String) throws -> MTLComputePipelineState {
        let context = HarbethContext.shared
        /// 先读取缓存管线
        if let pipelineState = context.computePipelineState(for: kernel) {
            HarbethContext.shared.performanceMonitor.recordPipelineCacheLookup("compute", hit: true)
            return pipelineState
        }
        /// 同步阻塞编译计算程序来创建管道状态
        let identity = KernelFunctionIdentity(kind: .compute, primaryName: kernel)
        guard let pipeline = try? context.makeComputePipelineState(identity: identity) else {
            HarbethContext.shared.performanceMonitor.recordPipelineCacheLookup("compute", hit: false)
            throw HarbethError.computePipelineState(kernel)
        }
        HarbethContext.shared.performanceMonitor.recordPipelineCacheLookup("compute", hit: false)
        return pipeline
    }

    static func makeComputePipelineState(with identity: KernelFunctionIdentity) throws -> MTLComputePipelineState {
        let context = HarbethContext.shared
        if let pipelineState = context.computePipelineState(for: identity) {
            HarbethContext.shared.performanceMonitor.recordPipelineCacheLookup("compute.identity", hit: true)
            return pipelineState
        }
        guard let pipeline = try? context.makeComputePipelineState(identity: identity) else {
            HarbethContext.shared.performanceMonitor.recordPipelineCacheLookup("compute.identity", hit: false)
            throw HarbethError.computePipelineState(identity.primaryName)
        }
        HarbethContext.shared.performanceMonitor.recordPipelineCacheLookup("compute.identity", hit: false)
        return pipeline
    }
    
    @inlinable
    static func makeComputePipelineState(
        with kernel: String,
        complete: @escaping @Sendable (Result<MTLComputePipelineState, HarbethError>) -> Void
    ) {
        let context = HarbethContext.shared
        /// 先读取缓存管线
        if let pipelineState = context.computePipelineState(for: kernel) {
            HarbethContext.shared.performanceMonitor.recordPipelineCacheLookup("compute", hit: true)
            complete(.success(pipelineState))
            return
        }
        let identity = KernelFunctionIdentity(kind: .compute, primaryName: kernel)
        let operation = BlockOperation {
            do {
                let pipeline = try context.makeComputePipelineState(identity: identity)
                HarbethContext.shared.performanceMonitor.recordPipelineCacheLookup("compute", hit: false)
                complete(.success(pipeline))
            } catch {
                HarbethContext.shared.performanceMonitor.recordPipelineCacheLookup("compute", hit: false)
                complete(.failure(HarbethError.computePipelineState(kernel)))
            }
        }
        HarbethContext.shared.renderOperationQueue.addOperation(operation)
    }

    static func makeComputePipelineState(
        with identity: KernelFunctionIdentity,
        complete: @escaping @Sendable (Result<MTLComputePipelineState, HarbethError>) -> Void
    ) {
        let context = HarbethContext.shared
        if let pipelineState = context.computePipelineState(for: identity) {
            HarbethContext.shared.performanceMonitor.recordPipelineCacheLookup("compute.identity", hit: true)
            complete(.success(pipelineState))
            return
        }
        let operation = BlockOperation {
            do {
                let pipeline = try context.makeComputePipelineState(identity: identity)
                HarbethContext.shared.performanceMonitor.recordPipelineCacheLookup("compute.identity", hit: false)
                complete(.success(pipeline))
            } catch {
                HarbethContext.shared.performanceMonitor.recordPipelineCacheLookup("compute.identity", hit: false)
                complete(.failure(HarbethError.computePipelineState(identity.primaryName)))
            }
        }
        HarbethContext.shared.renderOperationQueue.addOperation(operation)
    }
    
    static func drawing(
        with kernel: String,
        commandBuffer: MTLCommandBuffer,
        textures: [MTLTexture],
        filter: C7FilterProtocol,
        makeEncoder: (MTLCommandBuffer) -> MTLComputeCommandEncoder? = { $0.makeComputeCommandEncoder() }
    ) throws -> MTLTexture {
        let descriptor = filter.kernelDescriptor(inputSize: textures.count > 1 ? C7Size(texture: textures[1]) : nil)
        let identity = pipelineIdentity(identity: descriptor.functionIdentity, textures: textures, filter: filter)
        let pipelineState = descriptor.functionIdentity.primaryName == kernel
        ? try makeComputePipelineState(with: identity)
        : try makeComputePipelineState(with: kernel)
        if let region = filter as? ImageRegionTransform,
           let output = try LanczosResampling.encodeRegion(filter: region, commandBuffer: commandBuffer, textures: textures, descriptor: descriptor) { return output }
        if filter is C7Resize || filter is C7LanczosResize,
           let output = try LanczosResampling.encode(commandBuffer: commandBuffer, textures: textures, descriptor: descriptor) { return output }
        if filter is TemporaryTextureRequirementProviding, let output = try OutlineFlatClassification.encode(commandBuffer: commandBuffer, textures: textures, descriptor: descriptor, identity: identity) { return output }
        // 管线可能因缺失函数抛错，成功后才创建需要显式结束的编码器。
        guard let computeEncoder = makeEncoder(commandBuffer) else {
            throw HarbethError.makeComputeCommandEncoder
        }
        return try encoding(
            commandBuffer: commandBuffer,
            computeEncoder: computeEncoder,
            pipelineState: pipelineState,
            textures: textures,
            filter: filter,
            parameterBindings: descriptor.parameterBindings,
            cellSize: identity.primaryName == "C7OrderedDitherCells" ? (filter as? C7OrderedDither)?.pixelSize ?? 1 : 1
        )
    }
    
    static func drawing(
        with kernel: String,
        commandBuffer: MTLCommandBuffer,
        textures: [MTLTexture],
        filter: C7FilterProtocol,
        complete: @escaping @Sendable (Result<MTLTexture, HarbethError>) -> Void
    ) {
        let descriptor = filter.kernelDescriptor(inputSize: textures.count > 1 ? C7Size(texture: textures[1]) : nil)
        let identity = pipelineIdentity(identity: descriptor.functionIdentity, textures: textures, filter: filter)
        let makePipeline: (@escaping @Sendable (Result<MTLComputePipelineState, HarbethError>) -> Void) -> Void = {
            callback in
            if descriptor.functionIdentity.primaryName == kernel {
                makeComputePipelineState(with: identity, complete: callback)
            } else {
                makeComputePipelineState(with: kernel, complete: callback)
            }
        }
        let execution = HarbethUncheckedTransfer(value: (commandBuffer, textures, filter, descriptor.parameterBindings, descriptor))
        makePipeline { res in
            switch res {
            case .success(let pipelineState):
                do {
                    if let region = execution.value.2 as? ImageRegionTransform,
                       let output = try LanczosResampling.encodeRegion(filter: region, commandBuffer: execution.value.0,
                            textures: execution.value.1, descriptor: execution.value.4) {
                        complete(.success(output))
                        return
                    }
                    if execution.value.2 is C7Resize || execution.value.2 is C7LanczosResize,
                       let output = try LanczosResampling.encode(commandBuffer: execution.value.0, textures: execution.value.1, descriptor: execution.value.4) {
                        complete(.success(output)); return
                    }
                    if execution.value.2 is TemporaryTextureRequirementProviding, let output = try OutlineFlatClassification.encode(commandBuffer: execution.value.0, textures: execution.value.1, descriptor: execution.value.4, identity: identity) {
                        complete(.success(output)); return
                    }
                } catch { complete(.failure(error as? HarbethError ?? .configurationInvalid(error.localizedDescription))); return }
                guard let computeEncoder = execution.value.0.makeComputeCommandEncoder() else {
                    complete(.failure(HarbethError.makeComputeCommandEncoder))
                    return
                }
                do {
                    let destTexture = try encoding(
                        commandBuffer: execution.value.0,
                        computeEncoder: computeEncoder,
                        pipelineState: pipelineState,
                        textures: execution.value.1,
                        filter: execution.value.2,
                        parameterBindings: execution.value.3,
                        cellSize: identity.primaryName == "C7OrderedDitherCells" ? (execution.value.2 as? C7OrderedDither)?.pixelSize ?? 1 : 1
                    )
                    complete(.success(destTexture))
                } catch {
                    complete(.failure(error as? HarbethError ?? .configurationInvalid(error.localizedDescription)))
                }
            case .failure(let error): complete(.failure(error))
            }
        }
    }
    
    private static func pipelineIdentity(identity: KernelFunctionIdentity, textures: [MTLTexture], filter: C7FilterProtocol) -> KernelFunctionIdentity {
        guard identity.functionConstants.isEmpty, let target = textures.first else { return identity }
        // 只压缩内置完整画布的派发；带区域绑定的包装器继续使用规范内核。
        let cells = identity.primaryName == "C7OrderedDither" && (filter as? C7OrderedDither).map { $0.pixelSize >= 4 } == true
        let outline = identity.primaryName == "C7StickerOutline" && target.width >= 512 && target.height >= 512
            && (target.device.supportsFamily(.apple7) || target.device.supportsFamily(.mac2))
        guard cells || outline else { return identity }
        switch identity.librarySource {
        case .harbethFramework: break
        case .automatic:
            let runtime = HarbethContext.shared.runtimeDevice
            if (runtime.externalLibraries() + [runtime.defaultLibrary].compactMap { $0 }).contains(where: {
                $0.makeFunction(name: identity.primaryName) != nil
            }) { return identity }
        default: return identity
        }
        if cells { return KernelFunctionIdentity(kind: identity.kind, primaryName: "C7OrderedDitherCells", librarySource: .harbethFramework) }
        return KernelFunctionIdentity(
            kind: identity.kind,
            primaryName: identity.primaryName,
            secondaryName: identity.secondaryName,
            librarySource: identity.librarySource,
            functionConstants: [.init(name: "stickerUsesSIMDGroup", index: 0, value: .bool(true))]
        )
    }

    private static func calculateBaseSize(pattern: MemoryAccessPattern, pipelineState: MTLComputePipelineState) -> MTLSize {
        let maxThreads = pipelineState.maxTotalThreadsPerThreadgroup
        let architecture = Device.detectGPUArchitecture()
        switch (pattern, architecture) {
        case (.point, .appleSilicon):
            let size = min(32, Int(sqrt(Float(maxThreads))))
            return MTLSize(width: size, height: size, depth: 1)
        case (.point, .intel):
            let size = min(16, Int(sqrt(Float(maxThreads))))
            return MTLSize(width: size, height: size, depth: 1)
        case (.neighborhood, _):
            return MTLSize(width: 8, height: 8, depth: 1)
        case (.dualTexture, .appleSilicon):
            let size = min(24, Int(sqrt(Float(maxThreads))))
            return MTLSize(width: size, height: size, depth: 1)
        case (.dualTexture, .intel):
            return MTLSize(width: 16, height: 16, depth: 1)
        case (.multiTexture, _):
            return MTLSize(width: 16, height: 16, depth: 1)
        default:
            return MTLSize(width: 16, height: 16, depth: 1)
        }
    }
    
    private static func adjustForAspectRatio(_ size: MTLSize, texture: MTLTexture) -> MTLSize {
        let aspectRatio = Float(texture.width) / Float(texture.height)
        if aspectRatio > 2.0 {
            let newWidth = size.width * 2
            let newHeight = max(size.height / 2, 1)
            return MTLSize(width: newWidth, height: newHeight, depth: 1)
        } else if aspectRatio < 0.5 {
            let newHeight = size.height * 2
            let newWidth = max(size.width / 2, 1)
            return MTLSize(width: newWidth, height: newHeight, depth: 1)
        } else {
            return size
        }
    }
    
    private static func calculateOptimalThreadgroupSize(
        for pipelineState: MTLComputePipelineState,
        texture: MTLTexture,
        filter: C7FilterProtocol
    ) -> MTLSize {
        if case .compute(kernel: "C7Deband") = filter.resolvedModifierDescription,
           texture.width >= 512, texture.height >= 512 {
            let width = max(pipelineState.threadExecutionWidth, 1)
            let height = min(8, pipelineState.maxTotalThreadsPerThreadgroup / width)
            if height > 0 { return MTLSize(width: width, height: height, depth: 1) }
        }
        let pattern = filter.memoryAccessPattern
        let baseSize = calculateBaseSize(pattern: pattern, pipelineState: pipelineState)
        return adjustForAspectRatio(baseSize, texture: texture)
    }
    
    // 内置 kernel 的共享执行 ABI 按函数名绑定，包装滤镜不会丢失目标格式信息。
    private static func halfOutputBindingIndex(for filter: C7FilterProtocol) -> Int? {
        guard case .compute(let name) = filter.resolvedModifierDescription else { return nil }
        switch name {
        case "C7Brightness", "C7Contrast", "C7Saturation", "C7Exposure", "C7Gamma", "C7Opacity",
             "C7Warmth", "C7Posterize", "C7Vibrance": return 1
        case "C7Temperature", "C7ColorBalanceEnhanced": return 4
        case "C7WhiteBalance": return 2
        case "C7LevelsFilter", "C7LevelsAdjustment": return 5
        case "C7HSL", "C7BlendChromaKey": return 3
        case "C7Monochrome", "C7HighlightShadowTint": return 4
        case "C7ColorRGBA", "C7ColorBurnEnhancedBlend": return 2
        case "C7SceneRelight", "HarbethTextureOverlay": return 1
        case "C7ColorMatrix4x4", "C7ColorMatrix4x5", "C7ColorCorrection", "C7Hue": return 3
        case "C7ColorVector4", "C7WhitesBlacks", "C7LuminanceAdaptiveContrast", "C7FalseColor": return 2
        case "C7ChannelControl": return 5
        case "C7Curves", "C7CurvesCubic", "C7CurvesLegacy", "C7CurvesLegacyOrdered": return 7
        case "C7DepthLensBlur": return 1
        case "C7Resize", "C7LanczosResize": return 0
        case "C7Rotate", "C7AffineTransform": return 5
        case "C7Crop": return 4
        case "HarbethTextureGeometry": return 6
        case "C7BlendColorAdd", "C7BlendColorAlpha", "C7BlendColorBurn", "C7BlendColorDodge", "C7BlendDarken", "C7BlendDarkerColor",
             "C7BlendDifference", "C7BlendDissolve", "C7BlendDivide", "C7BlendExclusion", "C7BlendHardLight", "C7BlendHardMix",
             "C7BlendHue", "C7BlendLighten", "C7BlendLighterColor", "C7BlendLinearBurn", "C7BlendLinearLight", "C7BlendLuminosity",
             "C7BlendMask", "C7BlendMultiply", "C7BlendNormal", "C7BlendOverlay", "C7BlendPinLight", "C7BlendSaturation",
             "C7BlendScreen", "C7BlendSoftLight", "C7BlendSourceOver", "C7BlendSubtract", "C7BlendVividLight", "C7BlendColor": return 1
        case "C7Highlights", "C7Shadows", "C7MaskedForegroundBlend": return 1
        case "C7HighlightShadow": return 2
        case "C7ChromaKey", "C7OutputQuantization": return 4
        case "C7PixelFormatChange": return 0
        case "C7OrderedDither", "C7OrderedDitherCells": return 5
        case "C7ColorCube": return 5
        case "C7UnpremultiplyAlpha", "C7PremultiplyAlpha": return 0
        case "C7SolidColor", "C7Pixellated", "C7Halftone": return 1
        case "C7PolkaDot", "C7Toon", "C7Haze": return 2
        case "C7LensVignetteCorrection", "C7SphereRefraction": return 5
        case "C7DefringeCorrection": return 8
        case "C7StickerOutline", "C7StickerOutlineClassified": return 3
        case "C7VoronoiOverlay", "C7VoronoiOverlayField": return 4
        case "C7Sharpen", "C7Sobel", "C7Sketch": return 1
        case "C7RGBADilation": return 2
        case "C7ConvolutionMatrix3x3", "C7MultiZoneLookup": return 3
        case "C7Deband": return 4
        case "C7HexagonalBokehFirstPass", "C7HexagonalBokehFirstPassWithCoC",
             "C7HexagonalBokehSecondPass", "C7HexagonalBokehSecondPassWithCoC",
             "C7HexagonalBokehComposite", "C7HexagonalBokehCompositeWithCoC": return 2
        default: return nil
        }
    }

    private static func encoding(
        commandBuffer: MTLCommandBuffer,
        computeEncoder: MTLComputeCommandEncoder,
        pipelineState: MTLComputePipelineState,
        textures: [MTLTexture],
        filter: C7FilterProtocol,
        parameterBindings: [KernelParameterBinding],
        cellSize: Int
    ) throws -> MTLTexture {
        if case .compute(let kernel) = filter.resolvedModifierDescription {
            computeEncoder.label = kernel + " encoder"
        }
        computeEncoder.setComputePipelineState(pipelineState)
        let destTexture = textures[0]
        for (index, texture) in textures.enumerated() {
            computeEncoder.setTexture(texture, index: index)
        }

        // Canonical kernels may opt into the shared region ABI at buffer(30).
        // Normal rendering receives the complete texture as its logical canvas;
        // region renderers can override this binding through kernelParameterBindings.
        let inputWidth = textures.count > 1 ? textures[1].width : destTexture.width
        let inputHeight = textures.count > 1 ? textures[1].height : destTexture.height
        let defaultRegionContext: [Float] = [
            0, 0, Float(inputWidth), Float(inputHeight),
            0, 0, Float(destTexture.width), Float(destTexture.height)
        ]
        defaultRegionContext.withUnsafeBytes {
            computeEncoder.setBytes($0.baseAddress!, length: $0.count, index: 30)
        }

        let factors = parameterBindings.isEmpty ? filter.factors : []
        if parameterBindings.isEmpty {
            let size = MemoryLayout<Float>.size
            for i in factors.indices {
                var factor = factors[i]
                computeEncoder.setBytes(&factor, length: size, index: i)
            }
        } else {
            do {
                try KernelBindingEncoder.encode(parameterBindings, stage: .compute, on: computeEncoder, commandBuffer: commandBuffer)
            } catch {
                computeEncoder.endEncoding()
                throw error
            }
        }
        // 内置辅助槽位只填补空位，显式绑定及同名自定义内核的参数保持优先。
        func occupies(_ index: Int) -> Bool {
            parameterBindings.isEmpty ? factors.indices.contains(index)
                : parameterBindings.contains { $0.stage == .compute && $0.index == index }
        }
        if case .compute(let name) = filter.resolvedModifierDescription,
           (name == "C7FusedPointOperations" || name == "C7FusedPointOperationsSpecialized"), !occupies(2) {
            var storage: Float = [.r16Float, .rg16Float, .rgba16Float].contains(destTexture.pixelFormat) ? 1
                : [.rgba8Unorm, .bgra8Unorm].contains(destTexture.pixelFormat) ? 2 : 0
            computeEncoder.setBytes(&storage, length: MemoryLayout<Float>.size, index: 2)
        }
        if let index = halfOutputBindingIndex(for: filter), !occupies(index) {
            var halfOutput: Float = [.r16Float, .rg16Float, .rgba16Float].contains(destTexture.pixelFormat) ? 1 : 0
            computeEncoder.setBytes(&halfOutput, length: MemoryLayout<Float>.size, index: index)
        }
        // Calculate optimal threadgroup size based on memory access pattern and GPU architecture
        let threadgroupSize = calculateOptimalThreadgroupSize(for: pipelineState, texture: destTexture, filter: filter)
        // -1 pixel to solve the problem that the edges of images are not drawn.
        // Minimum 1 pixel, solve the problem of zero without drawing.
        let dispatchWidth = (destTexture.width + cellSize - 1) / cellSize
        let width = max(Int((dispatchWidth + threadgroupSize.width - 1) / threadgroupSize.width), 1)
        let dispatchHeight = (destTexture.height + cellSize - 1) / cellSize
        let height = max(Int((dispatchHeight + threadgroupSize.height - 1) / threadgroupSize.height), 1)
        //let threadGroups = MTLSizeMake(width, height, destTexture.arrayLength)
        let threadgroupCount = MTLSize(width: width, height: height, depth: 1)
        computeEncoder.dispatchThreadgroups(threadgroupCount, threadsPerThreadgroup: threadgroupSize)
        computeEncoder.endEncoding()
        #if targetEnvironment(macCatalyst)
        // 只有 managed 资源需要同步 CPU 副本；shared/private 不能调用此 API。
        if destTexture.storageMode == .managed {
            let blitEncoder = commandBuffer.makeBlitCommandEncoder()
            blitEncoder?.synchronize(resource: destTexture)
            blitEncoder?.endEncoding()
        }
        #endif
        return destTexture
    }
}
