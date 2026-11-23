//
//  HarbethIO.swift
//  Harbeth
//
//  Created by Condy on 2022/10/22.
//  https://github.com/yangKJ/Harbeth

import Foundation
import ImageIO
@preconcurrency import MetalKit
@preconcurrency import CoreImage
@preconcurrency import CoreMedia
@preconcurrency import CoreVideo

/// Quickly add filters to sources.
/// Support use `UIImage/NSImage, CGImage, CIImage, MTLTexture, CMSampleBuffer, CVPixelBuffer/CVImageBuffer`.
///
/// For example:
///
///     let filter = C7Storyboard(ranks: 2)
///     let dest = HarbethIO.init(element: originImage, filter: filter)
///     ImageView.image = try? dest.output()
///
///     // Asynchronous add filters to sources.
///     dest.transmitOutput(success: { [weak self] image in
///         // do somthing..
///     })
///
/// 异步提交保留输入与滤镜引用，不会深拷贝自定义引用类型滤镜。
/// 调用方必须在执行期间保持共享参数不变，并保证输入纹理的 GPU 读写依赖正确。
/// 取消通知或 scheduled 交付不代表 GPU 已完成，不能据此改写仍在使用的资源。
public struct HarbethIO<Dest>: @unchecked Sendable {
    public typealias Element = Dest
    public private(set) var element: Dest
    public let filters: [C7FilterProtocol]
    /// Stable instance identity exposed for external rendering, diagnostics and cancellation correlation.
    public let identifier: String

    // MARK: - Public Output Contract

    /// Optional output texture pixel-format override.
    /// Keep `nil` to preserve the source texture format; set a value only when the output contract
    /// requires an explicit format.
    public var bufferPixelFormat: MTLPixelFormat?
    /// Controls when asynchronous texture-first output is delivered.
    ///
    /// When `true`, `transmitOutput(...)` and internal texture-frame delivery can return after the
    /// command buffer is scheduled, before GPU completion. The consumer must keep the texture on a
    /// compatible GPU dependency chain and must not perform immediate CPU readback. When `false`,
    /// delivery follows GPU completion and can report command-buffer failure.
    ///
    /// This flag does not change synchronous `output()` behavior. Image, pixel-buffer and
    /// sample-buffer outputs also continue to wait for GPU completion before materialization.
    public var transmitOutputRealTimeCommit: Bool = false
    /// The submission policy of asynchronous output maintains
    /// the independent delivery of each submission by default.
    public var submissionPolicy: RenderSubmissionPolicy = .independent
    /// Explicit CIImage output-orientation override.
    ///
    /// Set this when the caller needs the legacy `.downMirrored` correction after
    /// producing a CIImage from a texture-backed source.
    ///
    /// This remains public until CIImage source-orientation metadata has a complete
    /// replacement contract. Making it internal now would leave a live behavior
    /// without any public producer.
    public var mirrored: Bool = false

    // MARK: - Internal Execution Policy

    /// Stable render intent for planning and diagnostics.
    internal var renderProfile: RenderProfile = .stablePreview
    internal var preservesInputTexture = false
    internal var executionProgramCache: RenderExecutionProgramCache?

    // MARK: - Public Initialization

    public init(element: Dest, filter: C7FilterProtocol) {
        self.init(element: element, filters: [filter])
    }

    public init(element: Dest, filters: C7FilterProtocol...) {
        self.init(element: element, filters: filters)
    }

    public init(element: Dest, filters: [C7FilterProtocol]) {
        self.init(element: element, filters: filters, identifier: UUID().uuidString)
    }

    public init(element: Dest, filter: C7FilterProtocol, identifier: String) {
        self.init(element: element, filters: [filter], identifier: identifier)
    }

    public init(element: Dest, filters: [C7FilterProtocol], identifier: String) {
        self.element = element
        self.identifier = identifier
        self.filters = filters
    }

    /// 保留同一滤镜链与配置，更换下一帧输入。缓存核对参数、尺寸和输出档位。
    /// 在途期间不能并发重配置共享的引用类型滤镜。
    public func replacingInput(with input: Dest) -> Self {
        var value = self
        value.element = input
        value.executionProgramCache = executionProgramCache ?? RenderExecutionProgramCache()
        return value
    }

}

// MARK: - Public Direct Output

public extension HarbethIO {
    @available(iOS 15.0, macOS 12.0, tvOS 15.0, *)
    func transmitOutput(outputColorSpace: ImageColorSpaceContract? = nil) async throws -> Dest {
        let relay = RenderSubmissionCancellationRelay()
        let transfer: HarbethUncheckedTransfer<Dest> = try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                let handle = transmitOutput(outputColorSpace: outputColorSpace, complete: { result in
                    switch result {
                    case .success(let output):
                        continuation.resume(returning: HarbethUncheckedTransfer(value: output))
                    case .failure(let error):
                        continuation.resume(throwing: error)
                    }
                })
                relay.store(handle)
            }
        }, onCancel: {
            relay.cancel()
        })
        return transfer.value
    }

    /// Synchronously renders the current source and filter chain.
    /// 显式颜色输出在图像和图像缓冲交付前完成像素转换，未标记位图沿用已有解码默认配置。
    /// - Returns: The rendered result after GPU work required by this output has completed.
    /// - Throws: 有滤镜或需物化色彩空间时，不支持原类型输出的输入返回 `renderableUnsupportedInputType`。
    func output(outputColorSpace: ImageColorSpaceContract? = nil) throws -> Dest {
        if let outputColorSpace, !outputColorSpace.preservesInput, (element as? MTLTexture) == nil {
            return try colorManagedOutput(outputColorSpace)
        }
        if self.filters.isEmpty {
            // 空滤镜仅在需要为非 texture 输入物化色彩空间合同时进入下方统一分发。
            guard outputColorSpace != nil, (element as? MTLTexture) == nil else {
                return element
            }
        }
        if HarbethContext.shared.enablePerformanceMonitor {
            HarbethContext.shared.performanceMonitor.beginMonitoring(identifier)
        }
        defer { HarbethContext.shared.performanceMonitor.endMonitoring(identifier) }
        switch element {
        case let ee as MTLTexture:
            return try castOutput(filtering(texture: ee))
        case let ee as C7Image:
            return try castOutput(filtering(image: ee, outputColorSpace: outputColorSpace))
        case let ee as CIImage:
            return try castOutput(filtering(ciImage: ee, outputColorSpace: outputColorSpace))
        case let ee where CFGetTypeID(ee as CFTypeRef) == CGImage.typeID:
            return try castOutput(filtering(cgImage: ee as! CGImage, outputColorSpace: outputColorSpace))
        case let ee where CFGetTypeID(ee as CFTypeRef) == CVPixelBufferGetTypeID():
            return try castOutput(filtering(pixelBuffer: ee as! CVPixelBuffer, outputColorSpace: outputColorSpace))
        case let ee where CFGetTypeID(ee as CFTypeRef) == CMSampleBufferGetTypeID():
            return try castOutput(filtering(sampleBuffer: ee as! CMSampleBuffer, outputColorSpace: outputColorSpace))
        default:
            throw HarbethError.renderableUnsupportedInputType
        }
    }

    /// Convenience callback form of `transmitOutput(outputColorSpace:complete:)`.
    @discardableResult
    func transmitOutput(success: @escaping @Sendable (Dest) -> Void, failed: (@Sendable (HarbethError) -> Void)? = nil) -> RenderSubmissionHandle {
        transmitOutput(outputColorSpace: nil) { result in
            switch result {
            case .success(let output):
                success(output)
            case .failure(let error):
                failed?(HarbethError.toHarbethError(error))
            }
        }
    }

    /// Submits the current source and filter chain without blocking the caller for GPU completion.
    ///
    /// Filtered work is encoded on Harbeth's render operation queue. The completion closure is not
    /// delivered on a guaranteed queue; UI callers must explicitly hop to the main actor. A no-filter
    /// fast path may complete inline because no asynchronous render work exists. For texture-first
    /// output, `transmitOutputRealTimeCommit` selects scheduled or completed delivery. Outputs that
    /// require CPU materialization always wait for GPU completion.
    /// - Parameters:
    ///   - outputColorSpace: Optional output color-space contract applied before delivery.
    ///   - complete: Receives the rendered result or a structured ``HarbethError``.
    @discardableResult
    func transmitOutput(outputColorSpace: ImageColorSpaceContract? = nil, complete: @escaping @Sendable (Result<Dest, HarbethError>) -> Void) -> RenderSubmissionHandle {
        if let outputColorSpace, !outputColorSpace.preservesInput, (element as? MTLTexture) == nil {
            return HarbethContext.shared.submitRenderOperation(
                sourceIdentifier: identifier,
                policy: submissionPolicy,
                execute: { submission in
                    do {
                        let output = HarbethUncheckedTransfer(value: try self.colorManagedOutput(outputColorSpace))
                        submission.deliver { complete(.success(output.value)) }
                    } catch {
                        submission.deliver { complete(.failure(HarbethError.toHarbethError(error))) }
                    }
                },
                onDiscard: { _ in complete(.failure(.renderableTaskCancelled)) }
            )
        }
        if self.filters.isEmpty {
            do {
                complete(.success(try output(outputColorSpace: outputColorSpace)))
            } catch {
                complete(.failure(HarbethError.toHarbethError(error)))
            }
            return completedSubmissionHandle()
        }
        if HarbethContext.shared.enablePerformanceMonitor {
            HarbethContext.shared.performanceMonitor.beginMonitoring(identifier)
        }
        switch element {
        case let ee as MTLTexture:
            return filtering(texture: ee, complete: {
                HarbethContext.shared.performanceMonitor.endMonitoring(self.identifier)
                complete(self.castResult($0))
            })
        case let ee as C7Image:
            return filtering(image: ee, outputColorSpace: outputColorSpace, complete: {
                HarbethContext.shared.performanceMonitor.endMonitoring(self.identifier)
                complete(self.castResult($0))
            })
        case let ee as CIImage:
            return filtering(ciImage: ee, outputColorSpace: outputColorSpace, complete: {
                HarbethContext.shared.performanceMonitor.endMonitoring(self.identifier)
                complete(self.castResult($0))
            })
        case let ee where CFGetTypeID(ee as CFTypeRef) == CGImage.typeID:
            return filtering(cgImage: ee as! CGImage, outputColorSpace: outputColorSpace, complete: {
                HarbethContext.shared.performanceMonitor.endMonitoring(self.identifier)
                complete(self.castResult($0))
            })
        case let ee where CFGetTypeID(ee as CFTypeRef) == CVPixelBufferGetTypeID():
            return filtering(pixelBuffer: ee as! CVPixelBuffer, outputColorSpace: outputColorSpace, complete: {
                HarbethContext.shared.performanceMonitor.endMonitoring(self.identifier)
                complete(self.castResult($0))
            })
        case let ee where CFGetTypeID(ee as CFTypeRef) == CMSampleBufferGetTypeID():
            return filtering(sampleBuffer: ee as! CMSampleBuffer, outputColorSpace: outputColorSpace, complete: {
                HarbethContext.shared.performanceMonitor.endMonitoring(self.identifier)
                complete(self.castResult($0))
            })
        default:
            HarbethContext.shared.performanceMonitor.endMonitoring(self.identifier)
            complete(.failure(.renderableUnsupportedInputType))
            return completedSubmissionHandle()
        }
    }
}

// MARK: - Internal Realtime Texture Delivery

extension HarbethIO {

    /// Internal asynchronous texture execution primitive used by typed output bridges.
    @discardableResult
    func filtering(texture: MTLTexture, complete: @escaping C7TextureResultBlock) -> RenderSubmissionHandle {
        filtering(
            texture: texture,
            delivery: resolvedTransmitOutputDelivery(requiresCompletedGPUWork: false),
            complete: complete
        )
    }

    @discardableResult
    private func filtering(texture: MTLTexture, delivery: HarbethIOTransmitOutputDelivery, complete: @escaping C7TextureResultBlock) -> RenderSubmissionHandle {
        if self.filters.isEmpty {
            complete(.success(texture))
            return completedSubmissionHandle()
        }
        let program = makeRenderProgram(input: texture)
        prepareTextureLifecycle(for: program.plan, inputPixelFormat: texture.pixelFormat)
        let operationState = HarbethUncheckedTransfer(value: (io: self, texture: texture, program: program))
        return HarbethContext.shared.submitRenderOperation(
            sourceIdentifier: identifier,
            policy: submissionPolicy,
            execute: { submission in
                let io = operationState.value.io
                let inputTexture = operationState.value.texture
                let program = operationState.value.program
                do {
                    guard let commandBuffer = submission.makeCommandBuffer() else {
                        if submission.isActive {
                            submission.deliver { complete(.failure(.commandBuffer)) }
                        }
                        return
                    }
                    let rendering: RawTextureRendering
                    do {
                        if io.shouldUseDoubleBuffer(input: inputTexture, program: program, minimumFilterCount: 4) {
                            rendering = try io.doubleBuffering(input: inputTexture, program: program, commandBuffer: commandBuffer)
                        } else {
                            rendering = try io.singleBuffer(input: inputTexture, program: program, commandBuffer: commandBuffer)
                        }
                    } catch {
                        HarbethContext.shared.recycleCommandBuffer(commandBuffer)
                        throw error
                    }
                    guard submission.claimCommit() else {
                        io.recycleRawTextures(rendering.failureRecycling)
                        HarbethContext.shared.recycleCommandBuffer(commandBuffer)
                        return
                    }

                    switch delivery {
                    case .commandBufferScheduled:
                        let cleanupState = RawTextureScheduledCleanupState()
                        commandBuffer.addCompletedHandler { _ in
                            if let delivered = cleanupState.recordCompletion() {
                                io.recycleRawTextures(rendering.recycling(deliverySucceeded: delivered))
                            }
                        }
                        // scheduled 后立即交付，保持低延迟语义。
                        commandBuffer.realTimeCommit(identifier: io.identifier) {
                            let delivered = submission.deliver {
                                complete(.success(rendering.output))
                            }
                            if let delivered = cleanupState.recordDelivery(delivered) {
                                io.recycleRawTextures(rendering.recycling(deliverySucceeded: delivered))
                            }
                        }
                    case .gpuCompleted:
                        let callbackState = HarbethUncheckedTransfer(value: (commandBuffer: commandBuffer, rendering: rendering))
                        commandBuffer.asyncCommit(identifier: io.identifier) { result in
                            switch result {
                            case .success:
                                let delivered = submission.deliver {
                                    complete(.success(callbackState.value.rendering.output))
                                }
                                io.recycleRawTextures(callbackState.value.rendering.recycling(deliverySucceeded: delivered))
                                HarbethContext.shared.recycleCommandBuffer(callbackState.value.commandBuffer)
                            case .failure(let error):
                                io.recycleRawTextures(callbackState.value.rendering.failureRecycling)
                                HarbethContext.shared.recycleCommandBuffer(callbackState.value.commandBuffer)
                                submission.deliver {
                                    complete(.failure(HarbethError.toHarbethError(error)))
                                }
                            }
                        }
                    }
                } catch {
                    submission.deliver {
                        complete(.failure(HarbethError.toHarbethError(error)))
                    }
                }
            },
            onDiscard: { _ in complete(.failure(.renderableTaskCancelled)) }
        )
    }

    func completedSubmissionHandle() -> RenderSubmissionHandle {
        .completed(sourceIdentifier: identifier, policy: submissionPolicy)
    }
}

// MARK: - Private Output Dispatch Support

private extension HarbethIO {
    var requestedTransmitOutputDelivery: HarbethIOTransmitOutputDelivery {
        transmitOutputRealTimeCommit ? .commandBufferScheduled : .gpuCompleted
    }

    func castOutput<Value>(_ value: Value) throws -> Dest {
        guard let output = value as? Dest else {
            throw HarbethError.renderableInvalidOutputType
        }
        return output
    }

    func castResult<Value>(_ result: Result<Value, HarbethError>) -> Result<Dest, HarbethError> {
        switch result {
        case .success(let value):
            do {
                return .success(try castOutput(value))
            } catch {
                return .failure(HarbethError.toHarbethError(error))
            }
        case .failure(let error):
            return .failure(error)
        }
    }
}

extension HarbethIO {
    func resolvedTransmitOutputDelivery(requiresCompletedGPUWork: Bool) -> HarbethIOTransmitOutputDelivery {
        requiresCompletedGPUWork ? .gpuCompleted : requestedTransmitOutputDelivery
    }
}

// MARK: - Internal Render Program Execution

extension HarbethIO {
    private func filtering(texture: MTLTexture) throws -> MTLTexture {
        let program = makeRenderProgram(input: texture)
        return try executeRenderProgram(input: texture, program: program)
    }

    func executeRenderProgram(input texture: MTLTexture, program: RenderExecutionProgram) throws -> MTLTexture {
        guard program.sourceFilterFingerprint == filters.chainRecipe.fingerprint,
              program.diagnostics.inputSize == C7Size(texture: texture) else {
            throw HarbethError.configurationInvalid(
                "RenderExecutionProgram does not match the HarbethIO input or filter chain."
            )
        }
        guard program.steps.isEmpty == false else { return texture }
        switch groupStrategy(for: program.plan) {
        case .batched:
            return try processBatchedFilters(input: texture, program: program)
        case .interleaved:
            return try processInterleavedFilters(input: texture, program: program)
        }
    }

    private func processBatchedFilters(input: MTLTexture, program: RenderExecutionProgram) throws -> MTLTexture {
        prepareTextureLifecycle(for: program.plan, inputPixelFormat: input.pixelFormat)
        let commandBuffer = try makeCommandBuffer(for: nil)
        let rendering: RawTextureRendering
        do {
            if shouldUseDoubleBuffer(input: input, program: program, minimumFilterCount: 1) {
                rendering = try doubleBuffering(input: input, program: program, commandBuffer: commandBuffer)
            } else {
                rendering = try singleBuffer(input: input, program: program, commandBuffer: commandBuffer)
            }
        } catch {
            HarbethContext.shared.recycleCommandBuffer(commandBuffer)
            throw error
        }
        do {
            try commandBuffer.commitAndWaitUntilCompleted(identifier: identifier)
            recycleRawTextures(rendering.successRecycling)
            HarbethContext.shared.recycleCommandBuffer(commandBuffer)
            return rendering.output
        } catch {
            recycleRawTextures(rendering.failureRecycling)
            HarbethContext.shared.recycleCommandBuffer(commandBuffer)
            throw error
        }
    }

    private func processInterleavedFilters(input: MTLTexture, program: RenderExecutionProgram) throws -> MTLTexture {
        prepareTextureLifecycle(for: program.plan, inputPixelFormat: input.pixelFormat)
        var outputTexture = input
        var ownedOutput: MTLTexture?
        for step in program.steps {
            let commandBuffer: MTLCommandBuffer
            do {
                commandBuffer = try makeCommandBuffer(for: nil)
            } catch {
                recycleRawTextures(ownedOutput.map { [$0] } ?? [])
                throw error
            }
            let previousOwnedOutput = ownedOutput
            let stage: RawTextureStage
            do {
                stage = try textureIO(input: outputTexture, filter: step.filter, for: commandBuffer)
            } catch {
                recycleRawTextures(previousOwnedOutput.map { [$0] } ?? [])
                HarbethContext.shared.recycleCommandBuffer(commandBuffer)
                throw error
            }
            outputTexture = stage.texture
            do {
                try commandBuffer.commitAndWaitUntilCompleted(identifier: identifier)
                recycleRawTextures(
                    [previousOwnedOutput, stage.allocatedDestination]
                        .compactMap { $0 }
                        .filter { $0 !== outputTexture }
                )
                if outputTexture === stage.allocatedDestination {
                    ownedOutput = stage.allocatedDestination
                } else if outputTexture === previousOwnedOutput {
                    ownedOutput = previousOwnedOutput
                } else {
                    ownedOutput = nil
                }
                HarbethContext.shared.recycleCommandBuffer(commandBuffer)
            } catch {
                recycleRawTextures([previousOwnedOutput, stage.allocatedDestination].compactMap { $0 })
                HarbethContext.shared.recycleCommandBuffer(commandBuffer)
                throw error
            }
        }
        return outputTexture
    }
}

// MARK: - Internal Render Program Planning

extension HarbethIO {
    func makeRenderProgram(input texture: MTLTexture, derivative: ImageDerivativeSpec? = nil, sourceDescriptor: ImageSourceDescriptor? = nil) -> RenderExecutionProgram {
        let inputSize = C7Size(texture: texture)
        // Cache key covers exactly what `GraphCompiler.compile` consumes on this path: the filter
        // chain recipe (type + kernel + parameters, via the same `chainRecipe` fingerprint ImageNode
        // uses), the input dimensions, and the render profile (which also fixes the derivative).
        // `compilationSource` is constant (`.filtersPrimitive`) here, so it is a fixed prefix.
        // Same key ⇒ identical plan, so a stable chain rendered repeatedly (realtime / video) only
        // compiles the render graph once instead of on every frame.
        let effectiveDerivative = derivative ?? renderProfile.defaultDerivativeSpec
        var size = inputSize
        let sourceSizes = filters.map { filter -> String in
            size = filter.resize(input: size)
            return "\(size.width)x\(size.height)"
        }.joined(separator: ",")
        let sourceFilterFingerprint = filters.chainRecipe.fingerprint
        // 平面解码节点持有当前帧的 CVPixelBuffer 与 CVMetalTexture，计划只能活在本次执行中。
        let cacheKey: String? = filters.contains { $0 is PreparedYCbCrDecode } ? nil : [
            "filtersPrimitive",
            "generation=\(HarbethContext.shared.executionGeneration)",
            "sizes=\(sourceSizes)",
            "executionProgram=v1",
            sourceFilterFingerprint,
            "input=\(inputSize.width)x\(inputSize.height)",
            "profile=\(renderProfile.rawValue)",
            "derivative=\(effectiveDerivative.fingerprint)",
            "source=\(sourceDescriptor?.fingerprint ?? "none")",
            "auxiliary=\(filters.flatMap { $0.otherInputTextures }.map { String(describing: ObjectIdentifier($0)) }.joined(separator: ","))",
        ].joined(separator: "|")
        let cachedProgram = cacheKey.flatMap { executionProgramCache?.value(for: $0) }
        let program = cachedProgram ?? RenderExecutionCompiler.compile(
            filters: filters,
            inputSize: inputSize,
            profile: renderProfile,
            derivative: effectiveDerivative,
            compilationSource: .filtersPrimitive,
            sourceDescriptor: sourceDescriptor,
            planCacheKey: cacheKey,
            sourceFilterFingerprint: PointwiseFusionPlanner.canReuseSourceFingerprint(filters) ? sourceFilterFingerprint : nil
        )
        if let cacheKey { executionProgramCache?.store(program, for: cacheKey) }
        HarbethContext.shared.performanceMonitor.recordPipelineCacheLookup(
            "renderPlan",
            hit: program.reusedCachedPlan
        )
        if HarbethContext.shared.enablePerformanceMonitor {
            let plan = program.plan
            HarbethContext.shared.performanceMonitor.recordRenderStageCount(identifier, stageCount: plan.optimizedStages.count)
            if plan.requiresCompletedGPUWork {
                HarbethContext.shared.performanceMonitor.recordReadbackBoundary(identifier)
            }
            let diagnostics = plan.diagnostics
            HarbethContext.shared.performanceMonitor.recordRenderOptimizationPlan(identifier, plan: diagnostics.optimizationPlan)
            if diagnostics.outputContract.requiresAlphaConversion {
                HarbethContext.shared.performanceMonitor.recordAlphaConversion(identifier, contract: diagnostics.outputContract.alpha)
            }
            if diagnostics.outputContract.requiresColorSpaceConversion {
                HarbethContext.shared.performanceMonitor.recordColorConversion(identifier, contract: diagnostics.outputContract.colorSpace)
            }
        }
        return program
    }

    func prepareTextureLifecycle(for plan: RenderPlan, inputPixelFormat: MTLPixelFormat) {
        let reservations = plan.diagnostics.optimizationPlan.prewarmReservations
        guard reservations.isEmpty == false else { return }
        // Execution starts immediately after planning, so the reservations must be
        // materialized synchronously to have a real chance to improve reuse.
        HarbethContext.shared.prewarmTexturePoolSync(reservations: reservations, fallbackPixelFormat: inputPixelFormat, defaultCount: 1)
    }

    func prewarmDoubleBufferReservations(for plan: RenderPlan, fallbackSize: C7Size, inputPixelFormat: MTLPixelFormat) {
        let reservations = plan.diagnostics.optimizationPlan.prewarmReservations
        let effectiveReservations: [RenderTextureReservation]
        if reservations.isEmpty {
            effectiveReservations = [
                RenderTextureReservation(
                    stageIndices: Array(0..<max(plan.graph.nodes.count, 1)),
                    size: fallbackSize,
                    pixelFormat: PixelFormatContract(pixelFormat: inputPixelFormat, preservesInput: false),
                    reason: .transientReuse,
                    count: 2
                )
            ]
        } else {
            effectiveReservations = reservations
        }
        HarbethContext.shared.prewarmTexturePoolSync(
            reservations: effectiveReservations,
            fallbackPixelFormat: inputPixelFormat,
            defaultCount: 2
        )
    }

    func groupStrategy(for plan: RenderPlan) -> HarbethIOExecutionStrategy {
        return plan.graph.nodes.count > 1 ? .batched : .interleaved
    }

    // MARK: - Internal Texture Allocation

    func resolvedBufferPixelFormat(sourcePixelFormat: MTLPixelFormat) -> MTLPixelFormat {
        bufferPixelFormat ?? sourcePixelFormat
    }

    private func setupBufferPixelFormat(with sourceTexture: MTLTexture) -> MTLPixelFormat {
        resolvedBufferPixelFormat(sourcePixelFormat: sourceTexture.pixelFormat)
    }

    private func createDestTexture(with sourceTexture: MTLTexture, filter: C7FilterProtocol) throws -> MTLTexture {
        guard shouldCreateDestinationTexture(for: filter, sourceTexture: sourceTexture) else {
            return sourceTexture
        }
        let targetPixelFormat = declaredOutputPixelFormat(for: filter) ?? setupBufferPixelFormat(with: sourceTexture)
        var resize = filter.resize(input: C7Size(texture: sourceTexture))
        // Calculate target size considering device limits
        let (deviceMaxWidth, deviceMaxHeight) = Device.makeTexture2DMaxSize(width: resize.width, height: resize.height)
        resize = C7Size(width: deviceMaxWidth, height: deviceMaxHeight)
        // Host-side frame sources often use `kCVPixelFormatType_32BGRA`.
        // Keep the output pixel format aligned with the source to avoid channel mismatch.
        var options: [TextureLoader.Option: Any] = [
            .texturePixelFormat: targetPixelFormat,
            .textureUsage: outputTextureUsage(for: filter)
        ]
        if let storageMode = outputTextureStorageMode(for: filter) {
            options[.textureStorageMode] = storageMode
        }
        let texture = try TextureLoader.makeTexture(
            width: resize.width,
            height: resize.height,
            options: options,
            identifier: identifier
        )
        if HarbethContext.shared.enablePerformanceMonitor {
            if sourceTexture.pixelFormat != targetPixelFormat {
                HarbethContext.shared.performanceMonitor.recordPixelFormatConversion(
                    identifier,
                    from: sourceTexture.pixelFormat,
                    to: targetPixelFormat
                )
            }
            // Record memory allocation
            let bytesPerPixel = 4 // RGBA8
            let memoryBytes = resize.width * resize.height * bytesPerPixel
            HarbethContext.shared.performanceMonitor.recordMemoryAllocation(identifier, bytes: memoryBytes, source: "Texture")
        }
        return texture
    }

    private func createDestTextureLease(with sourceTexture: MTLTexture, filter: C7FilterProtocol) throws -> TextureLease? {
        try (filter as? GeometryParameterValidating)?.validateGeometryParameters(inputSize: C7Size(texture: sourceTexture))
        guard shouldCreateDestinationTexture(for: filter, sourceTexture: sourceTexture) else {
            return nil
        }
        let targetPixelFormat = declaredOutputPixelFormat(for: filter) ?? setupBufferPixelFormat(with: sourceTexture)
        var resize = filter.resize(input: C7Size(texture: sourceTexture))
        let (deviceMaxWidth, deviceMaxHeight) = Device.makeTexture2DMaxSize(width: resize.width, height: resize.height)
        resize = C7Size(width: deviceMaxWidth, height: deviceMaxHeight)
        var options: [TextureLoader.Option: Any] = [
            .texturePixelFormat: targetPixelFormat,
            .textureUsage: outputTextureUsage(for: filter)
        ]
        if let storageMode = outputTextureStorageMode(for: filter) {
            options[.textureStorageMode] = storageMode
        }
        let lease = try TextureLoader.makeTextureLease(
            width: resize.width,
            height: resize.height,
            options: options,
            identifier: identifier
        )
        if HarbethContext.shared.enablePerformanceMonitor {
            if sourceTexture.pixelFormat != targetPixelFormat {
                HarbethContext.shared.performanceMonitor.recordPixelFormatConversion(
                    identifier,
                    from: sourceTexture.pixelFormat,
                    to: targetPixelFormat
                )
            }
            let bytesPerPixel = 4
            let memoryBytes = resize.width * resize.height * bytesPerPixel
            HarbethContext.shared.performanceMonitor.recordMemoryAllocation(
                identifier,
                bytes: memoryBytes,
                source: "TextureLease"
            )
        }
        return lease
    }

    private func outputTextureUsage(for filter: C7FilterProtocol) -> MTLTextureUsage {
        switch filter.resolvedModifierDescription {
        case .render:
            return filter.destinationTextureContract.usage.union(.renderTarget)
        case .compute, .blit, .mps, .metalCommand:
            return filter.destinationTextureContract.usage
        }
    }

    private func shouldCreateDestinationTexture(for filter: C7FilterProtocol, sourceTexture: MTLTexture) -> Bool {
        if preservesInputTexture || filter.destinationTextureContract.aliasingPolicy == .requiredDistinct {
            return true
        }
        if let pixelFormat = declaredOutputPixelFormat(for: filter), pixelFormat != sourceTexture.pixelFormat {
            return true
        }
        if let bufferPixelFormat, bufferPixelFormat != sourceTexture.pixelFormat {
            return true
        }
        return renderProfile.createsDestinationTexture && (filter.parameterDescription["needCreateDestTexture"] as? Bool ?? true)
    }

    private func validateDestinationAliasing(for filter: C7FilterProtocol, source: MTLTexture, destination: MTLTexture) throws {
        guard filter.destinationTextureContract.aliasingPolicy == .requiredDistinct,
              source === destination else {
            return
        }
        throw HarbethError.configurationInvalid(
            "Filter destination contract requires distinct source and destination textures."
        )
    }

    private func declaredOutputPixelFormat(for filter: C7FilterProtocol) -> MTLPixelFormat? {
        filter.kernelOutputContract.primaryAttachment.pixelFormat.metalPixelFormat
    }

    private func outputTextureStorageMode(for filter: C7FilterProtocol) -> MTLStorageMode? {
        filter.destinationTextureContract.storageMode
    }

    /// Do you need to create a new metal texture command buffer.
    func makeCommandBuffer(for buffer: MTLCommandBuffer? = nil) throws -> MTLCommandBuffer {
        if let commandBuffer = buffer { return commandBuffer }
        guard let commandBuffer = HarbethContext.shared.makeCommandBuffer() else { throw HarbethError.commandBuffer }
        return commandBuffer
    }

    /// Create a new texture based on the filter content.
    private func textureIO(input texture: MTLTexture, filter: C7FilterProtocol, for buffer: MTLCommandBuffer) throws -> RawTextureStage {
        let destTexture = try createDestTexture(with: texture, filter: filter)
        let allocatedDestination = destTexture === texture ? nil : destTexture
        do {
            try validateDestinationAliasing(for: filter, source: texture, destination: destTexture)
            if let pipelineFilter = filter as? C7FilterPipelineProtocol {
                let output = try FilterPipelineExecutor.apply(
                    filter: pipelineFilter,
                    source: texture,
                    destination: destTexture,
                    commandBuffer: buffer
                )
                return RawTextureStage(texture: output, allocatedDestination: allocatedDestination)
            }
            let inputTexture = try filter.combinationBegin(for: buffer, source: texture, dest: destTexture)
            try validateDestinationAliasing(for: filter, source: inputTexture, destination: destTexture)
            let outputTexture = try filter.apply(form: inputTexture, to: destTexture, for: buffer, complete: nil)
            let output = try filter.combinationAfter(for: buffer, input: outputTexture, source: texture)
            return RawTextureStage(texture: output, allocatedDestination: allocatedDestination)
        } catch {
            recycleRawTextures(allocatedDestination.map { [$0] } ?? [])
            throw error
        }
    }

    func textureIOManaged(input texture: MTLTexture, filter: C7FilterProtocol, for buffer: MTLCommandBuffer) throws -> ManagedTextureResult {
        let destLease = try createDestTextureLease(with: texture, filter: filter)
        // 编码前即保护输出，后续阶段抛错也不能把待提交的表面交给其他请求。
        destLease?.retainUntilCompleted(by: buffer)
        let destTexture = destLease?.texture ?? texture
        do {
            try validateDestinationAliasing(for: filter, source: texture, destination: destTexture)
            if let pipelineFilter = filter as? C7FilterPipelineProtocol {
                let finalTexture = try FilterPipelineExecutor.apply(
                    filter: pipelineFilter,
                    source: texture,
                    destination: destTexture,
                    commandBuffer: buffer
                )
                return ManagedTextureResult(texture: finalTexture, lease: destLease)
            }
            let inputTexture = try filter.combinationBegin(for: buffer, source: texture, dest: destTexture)
            try validateDestinationAliasing(for: filter, source: inputTexture, destination: destTexture)
            let outputTexture = try filter.apply(form: inputTexture, to: destTexture, for: buffer, complete: nil)
            let finalTexture = try filter.combinationAfter(for: buffer, input: outputTexture, source: texture)
            return ManagedTextureResult(texture: finalTexture, lease: destLease)
        } catch {
            destLease?.release()
            throw error
        }
    }

    func singleBuffer(input: MTLTexture, program: RenderExecutionProgram, commandBuffer: MTLCommandBuffer) throws -> RawTextureRendering {
        var currentTexture = input
        var allocatedTextures: [MTLTexture] = []
        do {
            for step in program.steps {
                let stage = try textureIO(input: currentTexture, filter: step.filter, for: commandBuffer)
                if let allocatedDestination = stage.allocatedDestination {
                    allocatedTextures.append(allocatedDestination)
                }
                currentTexture = stage.texture
            }
        } catch {
            recycleRawTextures(allocatedTextures)
            throw error
        }
        let finalTexture = currentTexture
        return RawTextureRendering(
            output: finalTexture,
            successRecycling: allocatedTextures.filter { $0 !== finalTexture },
            failureRecycling: allocatedTextures
        )
    }

    func shouldUseDoubleBuffer(input: MTLTexture, program: RenderExecutionProgram, minimumFilterCount: Int) -> Bool {
        let filters = program.filters
        guard renderProfile.enablesDoubleBuffer, filters.count >= minimumFilterCount,
              program.plan.containsBoundary == false,
              filters.contains(where: { $0 is C7MetalCommandEncodingProtocol }) == false,
              filters.allSatisfy({
                  $0.destinationTextureContract == FilterDestinationTextureContract()
                      && $0.kernelOutputContract == RenderOutputContract(
                          inputAlphaExpectation: $0.kernelOutputContract.inputAlphaExpectation,
                          alpha: $0.kernelOutputContract.alpha)
              }),
              program.steps.dropLast().allSatisfy({ $0.lifecycleAction.isTransient }) else {
            return false
        }
        var inputSize = C7Size(texture: input)
        for filter in filters {
            let outputSize = filter.resize(input: inputSize)
            if outputSize.width != inputSize.width || outputSize.height != inputSize.height {
                return false
            }
            inputSize = outputSize
        }
        return true
    }

    /// Use double buffer technology to handle filter chains.
    func doubleBuffering(input: MTLTexture, program: RenderExecutionProgram, commandBuffer: MTLCommandBuffer) throws -> RawTextureRendering {
        let filters = program.filters
        let width = input.width
        let height = input.height
        let pixelFormat = resolvedBufferPixelFormat(sourcePixelFormat: input.pixelFormat)
        let requiresRenderTarget = filters.contains { filter in
            if case .render = filter.resolvedModifierDescription { return true }
            if filter.destinationTextureContract.usage.contains(.renderTarget) { return true }
            return false
        }
        if requiresRenderTarget == false {
            prewarmDoubleBufferReservations(
                for: program.plan,
                fallbackSize: C7Size(width: width, height: height),
                inputPixelFormat: pixelFormat
            )
        }
        let doubleBufferUsage: MTLTextureUsage = requiresRenderTarget ? [.shaderRead, .shaderWrite, .renderTarget] : [.shaderRead, .shaderWrite]
        let textureA = try TextureLoader.makeTexture(
            width: width,
            height: height,
            options: [
                .texturePixelFormat: pixelFormat,
                .textureUsage: doubleBufferUsage
            ],
            identifier: identifier
        )
        let textureB: MTLTexture
        do {
            textureB = try TextureLoader.makeTexture(
                width: width,
                height: height,
                options: [
                    .texturePixelFormat: pixelFormat,
                    .textureUsage: doubleBufferUsage
                ],
                identifier: identifier
            )
        } catch {
            recycleRawTextures([textureA])
            throw error
        }
        var currentInput = input
        var currentOutput = textureA
        do {
            for (index, filter) in filters.enumerated() {
                if let filter = filter as? C7FilterPipelineProtocol {
                    currentInput = try FilterPipelineExecutor.apply(
                        filter: filter,
                        source: currentInput,
                        destination: currentOutput,
                        commandBuffer: commandBuffer
                    )
                    if index < filters.count - 1 {
                        currentOutput = currentOutput === textureA ? textureB : textureA
                    }
                    continue
                }
                let preparedInput = try filter.combinationBegin(
                    for: commandBuffer,
                    source: currentInput,
                    dest: currentOutput
                )
                let outputTexture = try filter.apply(
                    form: preparedInput,
                    to: currentOutput,
                    for: commandBuffer,
                    complete: nil
                )
                currentInput = try filter.combinationAfter(for: commandBuffer, input: outputTexture, source: currentInput)
                if index < filters.count - 1 {
                    currentOutput = currentOutput === textureA ? textureB : textureA
                }
            }
        } catch {
            recycleRawTextures([textureA, textureB])
            throw error
        }
        let finalTexture = currentInput
        let allocatedTextures = [textureA, textureB]
        return RawTextureRendering(
            output: finalTexture,
            successRecycling: allocatedTextures.filter { $0 !== finalTexture },
            failureRecycling: allocatedTextures
        )
    }

    func recycleRawTextures(_ textures: [MTLTexture]) {
        var seen = Set<ObjectIdentifier>()
        let uniqueTextures = textures.filter { seen.insert(ObjectIdentifier($0)).inserted }
        HarbethContext.shared.texturePool.enqueueTexturesSync(uniqueTextures)
    }

    // MARK: - Internal Destination Materialization

    /// 显式颜色输出共用帧转换，先兑现像素，再物化对应的原输入类型。
    private func colorManagedOutput(_ colorSpace: ImageColorSpaceContract) throws -> Dest {
        switch element {
        case is C7Image, is CIImage: break
        case let value where CFGetTypeID(value as CFTypeRef) == CGImage.typeID
            || CFGetTypeID(value as CFTypeRef) == CVPixelBufferGetTypeID()
            || CFGetTypeID(value as CFTypeRef) == CMSampleBufferGetTypeID(): break
        default: throw HarbethError.renderableUnsupportedInputType
        }
        let node = ImageNode.source(try makeImageSource()).applying(filters: filters)
        var frame = try node.makeFrame(profile: renderProfile, outputColorSpace: colorSpace)
        if let bufferPixelFormat {
            frame = try frame.converted(to: RenderOutputContract(
                pixelFormat: PixelFormatContract(pixelFormat: bufferPixelFormat, preservesInput: false)
            ))
        }
        defer { withExtendedLifetime(frame) {} }
        switch element {
        case is C7Image:
            guard let output = frame.texture.c7.toImage(colorSpace: frame.colorSpace, alphaType: frame.alphaType) else {
                throw HarbethError.texture2Image
            }
            return try castOutput(output)
        case is CIImage:
            guard let cgImage = frame.texture.c7.toCGImage(colorSpace: frame.colorSpace, alphaType: frame.alphaType) else {
                throw HarbethError.texture2Image
            }
            let output = CIImage(cgImage: cgImage)
            return try castOutput(mirrored ? output.oriented(.downMirrored) : output)
        case let value where CFGetTypeID(value as CFTypeRef) == CGImage.typeID:
            guard let output = frame.texture.c7.toCGImage(colorSpace: frame.colorSpace, alphaType: frame.alphaType) else {
                throw HarbethError.texture2Image
            }
            return try castOutput(output)
        case let value where CFGetTypeID(value as CFTypeRef) == CVPixelBufferGetTypeID():
            let source = value as! CVPixelBuffer
            let output = try source.c7.makeCompatibleOutputPixelBuffer(for: frame.texture)
            output.c7.setColorSpaceAttachments(colorSpace)
            return try castOutput(output)
        default:
            let source = element as! CMSampleBuffer
            guard let pixelBuffer = CMSampleBufferGetImageBuffer(source) else { throw HarbethError.CMSampleBufferToCVPixelBuffer }
            let output = try pixelBuffer.c7.makeCompatibleOutputPixelBuffer(for: frame.texture)
            output.c7.setColorSpaceAttachments(colorSpace)
            return try castOutput(makeSampleBuffer(pixelBuffer: output, source: source, outputColorSpace: colorSpace))
        }
    }

    private func filtering(pixelBuffer: CVPixelBuffer, outputColorSpace: ImageColorSpaceContract? = nil) throws -> CVPixelBuffer {
        if var prepared = try ImageSource.pixelBuffer(pixelBuffer).planeAwareIO(filters: filters, profile: renderProfile, identifier: identifier) {
            prepared.bufferPixelFormat = bufferPixelFormat
            let texture: MTLTexture = try prepared.output()
            let color = resolvedOutputColorSpace(inputSize: C7Size(pixelBuffer: pixelBuffer), outputColorSpace: outputColorSpace)
            let output = try color.preservesInput ? pixelBuffer.c7.copyOutputTextureToCompatiblePixelBuffer(with: texture)
                : pixelBuffer.c7.makeCompatibleOutputPixelBuffer(for: texture)
            output.c7.setColorSpaceAttachments(color)
            return output
        }
        let inTexture = try TextureLoader(with: pixelBuffer).texture
        let outputColorSpace = resolvedOutputColorSpace(
            inputSize: C7Size(texture: inTexture),
            outputColorSpace: outputColorSpace
        )
        let texture = try filtering(texture: inTexture)
        let outputPixelBuffer = try outputColorSpace.preservesInput
        ? pixelBuffer.c7.copyOutputTextureToCompatiblePixelBuffer(with: texture)
        : pixelBuffer.c7.makeCompatibleOutputPixelBuffer(for: texture)
        outputPixelBuffer.c7.setColorSpaceAttachments(outputColorSpace)
        return outputPixelBuffer
    }

    private func filtering(sampleBuffer: CMSampleBuffer, outputColorSpace: ImageColorSpaceContract? = nil) throws -> CMSampleBuffer {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            throw HarbethError.CMSampleBufferToCVPixelBuffer
        }
        let outputColorSpace = resolvedOutputColorSpace(
            inputSize: C7Size(pixelBuffer: pixelBuffer),
            outputColorSpace: outputColorSpace
        )
        let outputPixelBuffer = try filtering(pixelBuffer: pixelBuffer, outputColorSpace: outputColorSpace)
        return try makeSampleBuffer(pixelBuffer: outputPixelBuffer, source: sampleBuffer, outputColorSpace: outputColorSpace)
    }

    private func makeSampleBuffer(pixelBuffer: CVPixelBuffer, source: CMSampleBuffer, outputColorSpace: ImageColorSpaceContract) throws -> CMSampleBuffer {
        guard let buffer = pixelBuffer.c7.toCMSampleBuffer(reference: source) else {
            throw HarbethError.CVPixelBufferToCMSampleBuffer
        }
        if outputColorSpace.preservesInput == false, let imageBuffer = CMSampleBufferGetImageBuffer(buffer) {
            imageBuffer.c7.setColorSpaceAttachments(outputColorSpace)
        }
        return buffer
    }

    private func filtering(cgImage: CGImage, outputColorSpace: ImageColorSpaceContract? = nil) throws -> CGImage {
        let inTexture = try TextureLoader(with: cgImage).texture
        let outputColorSpace = resolvedOutputColorSpace(
            inputSize: C7Size(texture: inTexture),
            outputColorSpace: outputColorSpace
        )
        let texture = try filtering(texture: inTexture)
        return try makeCGImage(texture: texture, source: cgImage, outputColorSpace: outputColorSpace)
    }

    private func makeCGImage(texture: MTLTexture, source: CGImage, outputColorSpace: ImageColorSpaceContract) throws -> CGImage {
        guard let cgImg = texture.c7.toCGImage(colorSpace: outputColorSpace.cgColorSpace ?? source.colorSpace) else {
            throw HarbethError.texture2Image
        }
        return cgImg
    }

    private func filtering(ciImage: CIImage, outputColorSpace: ImageColorSpaceContract? = nil) throws -> CIImage {
        let inTexture = try TextureLoader(with: ciImage).texture
        let outputColorSpace = resolvedOutputColorSpace(inputSize: C7Size(texture: inTexture), outputColorSpace: outputColorSpace)
        let texture = try filtering(texture: inTexture)
        return try makeCIImage(texture: texture, source: ciImage, outputColorSpace: outputColorSpace)
    }

    private func makeCIImage(texture: MTLTexture, source: CIImage, outputColorSpace: ImageColorSpaceContract) throws -> CIImage {
        guard let cgImage = texture.c7.toCGImage(
            colorSpace: outputColorSpace.cgColorSpace ?? source.colorSpace
        ) else {
            throw HarbethError.texture2Image
        }
        let image = CIImage(cgImage: cgImage)
        return mirrored ? image.oriented(.downMirrored) : image
    }

    private func filtering(image: C7Image, outputColorSpace: ImageColorSpaceContract? = nil) throws -> C7Image {
        let inTexture = try TextureLoader(with: image).texture
        let outputColorSpace = resolvedOutputColorSpace(
            inputSize: C7Size(texture: inTexture),
            outputColorSpace: outputColorSpace
        )
        let texture = try filtering(texture: inTexture)
        return try makeImage(texture: texture, source: image, outputColorSpace: outputColorSpace)
    }

    private func makeImage(texture: MTLTexture, source: C7Image, outputColorSpace: ImageColorSpaceContract) throws -> C7Image {
        guard let outputImage = texture.c7.toImage(
            colorSpace: outputColorSpace.cgColorSpace ?? source.c7.toCGImage()?.colorSpace
        ) else {
            throw HarbethError.texture2Image
        }
        return outputImage
    }

    private func filtering(
        pixelBuffer: CVPixelBuffer,
        outputColorSpace: ImageColorSpaceContract? = nil,
        complete: @escaping @Sendable (Result<CVPixelBuffer, HarbethError>) -> Void
    ) -> RenderSubmissionHandle {
        do {
            if var prepared = try ImageSource.pixelBuffer(pixelBuffer).planeAwareIO(filters: filters, profile: renderProfile, identifier: identifier) {
                prepared.bufferPixelFormat = bufferPixelFormat
                prepared.submissionPolicy = submissionPolicy
                prepared.transmitOutputRealTimeCommit = false
                let owner = HarbethUncheckedTransfer(value: pixelBuffer)
                let color = resolvedOutputColorSpace(inputSize: C7Size(pixelBuffer: pixelBuffer), outputColorSpace: outputColorSpace)
                return prepared.transmitOutput { result in
                    complete(result.flatMap { texture in
                        do {
                            let output = try color.preservesInput ? owner.value.c7.copyOutputTextureToCompatiblePixelBuffer(with: texture)
                                : owner.value.c7.makeCompatibleOutputPixelBuffer(for: texture)
                            output.c7.setColorSpaceAttachments(color)
                            return .success(output)
                        } catch { return .failure(HarbethError.toHarbethError(error)) }
                    })
                }
            }
            let texture = try TextureLoader(with: pixelBuffer).texture
            let source = HarbethUncheckedTransfer(value: pixelBuffer)
            let outputColorSpace = resolvedOutputColorSpace(inputSize: C7Size(texture: texture), outputColorSpace: outputColorSpace)
            return filtering(
                texture: texture,
                delivery: resolvedTransmitOutputDelivery(requiresCompletedGPUWork: true),
                complete: { result in
                    switch result {
                    case .success(let outputTexture):
                        do {
                            let outputPixelBuffer = try source.value.c7.copyOutputTextureToCompatiblePixelBuffer(with: outputTexture)
                            outputPixelBuffer.c7.setColorSpaceAttachments(outputColorSpace)
                            complete(.success(outputPixelBuffer))
                        } catch {
                            complete(.failure(HarbethError.toHarbethError(error)))
                        }
                    case .failure(let error):
                        complete(.failure(error))
                    }
                }
            )
        } catch {
            complete(.failure(HarbethError.toHarbethError(error)))
            return completedSubmissionHandle()
        }
    }

    private func filtering(
        sampleBuffer: CMSampleBuffer,
        outputColorSpace: ImageColorSpaceContract? = nil,
        complete: @escaping @Sendable (Result<CMSampleBuffer, HarbethError>) -> Void
    ) -> RenderSubmissionHandle {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            complete(.failure(HarbethError.CMSampleBufferToCVPixelBuffer))
            return completedSubmissionHandle()
        }
        let outputColorSpace = resolvedOutputColorSpace(
            inputSize: C7Size(pixelBuffer: pixelBuffer),
            outputColorSpace: outputColorSpace
        )
        let source = HarbethUncheckedTransfer(value: sampleBuffer)
        return filtering(pixelBuffer: pixelBuffer, outputColorSpace: outputColorSpace, complete: { result in
            switch result {
            case .success(let outputPixelBuffer):
                do {
                    complete(.success(try makeSampleBuffer(pixelBuffer: outputPixelBuffer, source: source.value, outputColorSpace: outputColorSpace)))
                } catch {
                    complete(.failure(HarbethError.toHarbethError(error)))
                }
            case .failure(let error):
                complete(.failure(HarbethError.toHarbethError(error)))
            }
        })
    }

    private func filtering(
        cgImage: CGImage,
        outputColorSpace: ImageColorSpaceContract? = nil,
        complete: @escaping @Sendable (Result<CGImage, HarbethError>) -> Void
    ) -> RenderSubmissionHandle {
        do {
            let texture = try TextureLoader(with: cgImage).texture
            let outputColorSpace = resolvedOutputColorSpace(inputSize: C7Size(texture: texture), outputColorSpace: outputColorSpace)
            return filtering(
                texture: texture,
                delivery: resolvedTransmitOutputDelivery(requiresCompletedGPUWork: true),
                complete: { result in
                    switch result {
                    case .success(let texture):
                        do {
                            complete(.success(try makeCGImage(texture: texture, source: cgImage, outputColorSpace: outputColorSpace)))
                        } catch {
                            complete(.failure(HarbethError.toHarbethError(error)))
                        }
                    case .failure(let error):
                        complete(.failure(HarbethError.toHarbethError(error)))
                    }
                }
            )
        } catch {
            complete(.failure(HarbethError.toHarbethError(error)))
            return completedSubmissionHandle()
        }
    }

    private func filtering(
        ciImage: CIImage,
        outputColorSpace: ImageColorSpaceContract? = nil,
        complete: @escaping @Sendable (Result<CIImage, HarbethError>) -> Void
    ) -> RenderSubmissionHandle {
        do {
            let texture = try TextureLoader(with: ciImage).texture
            let outputColorSpace = resolvedOutputColorSpace(inputSize: C7Size(texture: texture), outputColorSpace: outputColorSpace)
            return filtering(
                texture: texture,
                delivery: resolvedTransmitOutputDelivery(requiresCompletedGPUWork: true),
                complete: { result in
                    switch result {
                    case .success(let texture):
                        do {
                            complete(.success(
                                try makeCIImage(texture: texture, source: ciImage, outputColorSpace: outputColorSpace)
                            ))
                        } catch {
                            complete(.failure(HarbethError.toHarbethError(error)))
                        }
                    case .failure(let error):
                        complete(.failure(error))
                    }
                }
            )
        } catch {
            complete(.failure(HarbethError.toHarbethError(error)))
            return completedSubmissionHandle()
        }
    }

    private func filtering(
        image: C7Image,
        outputColorSpace: ImageColorSpaceContract? = nil,
        complete: @escaping @Sendable (Result<C7Image, HarbethError>) -> Void
    ) -> RenderSubmissionHandle {
        do {
            let texture = try TextureLoader(with: image).texture
            let outputColorSpace = resolvedOutputColorSpace(inputSize: C7Size(texture: texture), outputColorSpace: outputColorSpace)
            return filtering(
                texture: texture,
                delivery: resolvedTransmitOutputDelivery(requiresCompletedGPUWork: true),
                complete: { result in
                    switch result {
                    case .success(let texture):
                        do {
                            complete(.success(try makeImage(texture: texture, source: image, outputColorSpace: outputColorSpace)))
                        } catch {
                            complete(.failure(HarbethError.toHarbethError(error)))
                        }
                    case .failure(let error):
                        complete(.failure(HarbethError.toHarbethError(error)))
                    }
                }
            )
        } catch {
            complete(.failure(HarbethError.toHarbethError(error)))
            return completedSubmissionHandle()
        }
    }
}
