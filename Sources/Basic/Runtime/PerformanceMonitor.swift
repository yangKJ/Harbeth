//
//  PerformanceMonitor.swift
//  Harbeth
//
//  Created by Condy on 2024/3/20.
//

import Foundation
import Metal

final class PerformanceMonitor: @unchecked Sendable {
    struct Configuration: Sendable {
        var enabled: Bool = false
        var logLevel: LogLevel = .warning
        var maxStoredMetrics: Int = 100
        var autoCleanupInterval: TimeInterval = 300
        var gpuTimeWarningThreshold: TimeInterval = 0.016
        var cpuTimeWarningThreshold: TimeInterval = 0.033
    }

    enum LogLevel: Int, Comparable, Sendable {
        case error = 0
        case warning = 1
        case info = 2
        case debug = 3
        static func < (lhs: LogLevel, rhs: LogLevel) -> Bool {
            lhs.rawValue < rhs.rawValue
        }
    }

    private var metricsCache: [String: Metrics] = [:]
    private let cacheLock = NSLock()
    private var cleanupTimer: DispatchSourceTimer?
    private var configuration = Configuration()
    private var pendingGPUOperations: [String: Int] = [:]
    private var activeIdentifiers: Set<String> = []
    private var completedCommandBufferCount = 0
    private var completedGPUTimeNanoseconds: UInt64 = 0

    init(enabled: Bool) {
        self.configuration = Configuration(enabled: enabled)
        if enabled {
            startCleanupTimer()
        }
    }

    deinit { cleanupTimer?.cancel() }

    func configure(_ config: Configuration) {
        cacheLock.lock()
        self.configuration = config
        let timerToCancel = updateCleanupTimerLocked()
        cacheLock.unlock()
        timerToCancel?.cancel()
    }

    var isEnabled: Bool {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return configuration.enabled
    }

    private var cleanupInterval: TimeInterval {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return configuration.autoCleanupInterval
    }

    func setupEnablePerformanceMonitor(_ enable: Bool) {
        cacheLock.lock()
        var config = self.configuration
        config.enabled = enable
        self.configuration = config
        let timerToCancel = updateCleanupTimerLocked()
        cacheLock.unlock()
        timerToCancel?.cancel()
    }

    var hasActiveCleanupTimer: Bool {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return cleanupTimer != nil
    }

    private func startCleanupTimer() {
        cacheLock.lock()
        _ = updateCleanupTimerLocked()
        cacheLock.unlock()
    }

    private func updateCleanupTimerLocked() -> DispatchSourceTimer? {
        guard configuration.enabled else {
            let timer = cleanupTimer
            cleanupTimer = nil
            return timer
        }
        if let cleanupTimer {
            cleanupTimer.schedule(deadline: .now(), repeating: max(configuration.autoCleanupInterval, 1))
            return nil
        }
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now(), repeating: max(configuration.autoCleanupInterval, 1))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.cleanupOldMetrics(maxAge: self.cleanupInterval)
        }
        timer.resume()
        cleanupTimer = timer
        return nil
    }

    @discardableResult
    func beginMonitoring(_ identifier: String) -> Metrics {
        guard isEnabled else { return Metrics() }
        let metrics = Metrics(startTime: CACurrentMediaTime())
        cacheLock.lock()
        if metricsCache[identifier] == nil { makeRoomLocked() }
        activeIdentifiers.insert(identifier)
        metricsCache[identifier] = metrics
        pendingGPUOperations[identifier] = 0
        cacheLock.unlock()
        return metrics
    }

    @discardableResult
    func endMonitoring(_ identifier: String) -> Metrics? {
        guard isEnabled else { return nil }
        cacheLock.lock()
        guard var metrics = metricsCache[identifier] else {
            cacheLock.unlock()
            return nil
        }
        metrics.endTime = CACurrentMediaTime()
        activeIdentifiers.remove(identifier)
        metricsCache[identifier] = metrics
        let shouldLog = pendingGPUOperations[identifier] == 0
        let logConfiguration = configuration
        cacheLock.unlock()
        if shouldLog { logMetrics(metrics, for: identifier, configuration: logConfiguration, isFinal: true) }
        return metrics
    }

    func recordTextureCreation(_ identifier: String, created: Bool = true) {
        guard isEnabled else { return }
        cacheLock.lock()
        defer { cacheLock.unlock() }
        initializeMetricsIfNeeded(identifier)
        if created {
            metricsCache[identifier]?.textureCreations += 1
        } else {
            metricsCache[identifier]?.textureReuses += 1
        }
    }

    func recordTextureReuse(_ identifier: String, source: String) {
        guard isEnabled else { return }
        cacheLock.lock()
        defer { cacheLock.unlock() }
        initializeMetricsIfNeeded(identifier)
        metricsCache[identifier]?.appendResourceEvent("reuse:\(source)")
    }

    func recordPipelineCacheLookup(_ identifier: String, hit: Bool) {
        guard isEnabled else { return }
        cacheLock.lock()
        defer { cacheLock.unlock() }
        initializeMetricsIfNeeded(identifier)
        if hit {
            metricsCache[identifier]?.pipelineCacheHits += 1
        } else {
            metricsCache[identifier]?.pipelineCacheMisses += 1
        }
    }

    func recordImageResolutionCacheLookup(_ identifier: String, hit: Bool) {
        guard isEnabled else { return }
        cacheLock.lock()
        defer { cacheLock.unlock() }
        initializeMetricsIfNeeded(identifier)
        if hit {
            metricsCache[identifier]?.imageResolutionCacheHits += 1
        } else {
            metricsCache[identifier]?.imageResolutionCacheMisses += 1
        }
    }

    func recordRenderStageCount(_ identifier: String, stageCount: Int) {
        guard isEnabled else { return }
        cacheLock.lock()
        defer { cacheLock.unlock() }
        initializeMetricsIfNeeded(identifier)
        metricsCache[identifier]?.stageCount = stageCount
    }

    func recordReadbackBoundary(_ identifier: String) {
        guard isEnabled else { return }
        cacheLock.lock()
        defer { cacheLock.unlock() }
        initializeMetricsIfNeeded(identifier)
        metricsCache[identifier]?.readbackBoundaryCount += 1
    }

    func recordPixelFormatConversion(_ identifier: String, from: MTLPixelFormat, to: MTLPixelFormat) {
        guard isEnabled else { return }
        cacheLock.lock()
        defer { cacheLock.unlock() }
        initializeMetricsIfNeeded(identifier)
        metricsCache[identifier]?.pixelFormatConversions += 1
        metricsCache[identifier]?.appendResourceEvent("pixelFormat:\(from.rawValue)->\(to.rawValue)")
    }

    func recordAlphaConversion(_ identifier: String, contract: ImageAlphaContract) {
        guard isEnabled else { return }
        cacheLock.lock()
        defer { cacheLock.unlock() }
        initializeMetricsIfNeeded(identifier)
        metricsCache[identifier]?.alphaConversions += 1
        metricsCache[identifier]?.appendResourceEvent("alpha:\(contract)")
    }

    func recordColorConversion(_ identifier: String, contract: ImageColorSpaceContract) {
        guard isEnabled else { return }
        cacheLock.lock()
        defer { cacheLock.unlock() }
        initializeMetricsIfNeeded(identifier)
        metricsCache[identifier]?.colorConversions += 1
        metricsCache[identifier]?.appendResourceEvent("color:\(contract.name)")
    }

    func recordRenderTargetCreation(_ identifier: String) {
        guard isEnabled else { return }
        cacheLock.lock()
        defer { cacheLock.unlock() }
        initializeMetricsIfNeeded(identifier)
        metricsCache[identifier]?.renderTargetCreations += 1
    }

    func recordRenderOptimizationPlan(_ identifier: String, plan: RenderOptimizationPlan) {
        guard isEnabled else { return }
        cacheLock.lock()
        defer { cacheLock.unlock() }
        initializeMetricsIfNeeded(identifier)
        metricsCache[identifier]?.optimizerDecisionCount += plan.decisions.count
        metricsCache[identifier]?.textureLifecycleDecisionCount += plan.lifecycleDecisions.count
        for decision in plan.decisions {
            metricsCache[identifier]?.appendResourceEvent("optimizer:\(decision)")
        }
    }

    func recordPreviewHostStrategy(_ identifier: String, strategy: PreviewHostStrategy) {
        guard isEnabled else { return }
        cacheLock.lock()
        defer { cacheLock.unlock() }
        initializeMetricsIfNeeded(identifier)
        switch strategy {
        case .metalTextureHost:
            metricsCache[identifier]?.previewHostMetalStrategyCount += 1
        case .sampleBufferPassthroughHost:
            metricsCache[identifier]?.previewHostPassthroughStrategyCount += 1
        case .sampleBufferRematerializedHost:
            metricsCache[identifier]?.previewHostRematerializedStrategyCount += 1
        }
        metricsCache[identifier]?.appendResourceEvent("previewHostExecution:strategy:\(strategy.rawValue)")
    }

    func recordPreviewHostEnqueue(_ identifier: String) {
        guard isEnabled else { return }
        cacheLock.lock()
        defer { cacheLock.unlock() }
        initializeMetricsIfNeeded(identifier)
        metricsCache[identifier]?.previewHostEnqueueCount += 1
    }

    func recordPreviewHostRecovery(_ identifier: String) {
        guard isEnabled else { return }
        cacheLock.lock()
        defer { cacheLock.unlock() }
        initializeMetricsIfNeeded(identifier)
        metricsCache[identifier]?.previewHostRecoveryCount += 1
        metricsCache[identifier]?.appendResourceEvent("previewHostExecution:recovery:flush")
    }

    func recordPreviewHostFallbackToMetal(_ identifier: String) {
        guard isEnabled else { return }
        cacheLock.lock()
        defer { cacheLock.unlock() }
        initializeMetricsIfNeeded(identifier)
        metricsCache[identifier]?.previewHostFallbackCount += 1
        metricsCache[identifier]?.appendResourceEvent("previewHostExecution:fallback:metal")
    }

    func recordPreviewHostPredictionDrift(_ identifier: String, predicted: PreviewHostStrategy, actual: PreviewHostStrategy) {
        guard isEnabled else { return }
        cacheLock.lock()
        defer { cacheLock.unlock() }
        initializeMetricsIfNeeded(identifier)
        metricsCache[identifier]?.previewHostPredictionDriftCount += 1
        metricsCache[identifier]?.appendResourceEvent("previewHostExecution:drift:\(predicted.rawValue)->\(actual.rawValue)")
    }

    func recordPreviewHostVisibilityPause(_ identifier: String) {
        guard isEnabled else { return }
        cacheLock.lock()
        defer { cacheLock.unlock() }
        initializeMetricsIfNeeded(identifier)
        metricsCache[identifier]?.previewHostVisibilityPauseCount += 1
        metricsCache[identifier]?.appendResourceEvent("previewHostLifecycle:visibilityPause")
    }

    func recordPreviewHostVisibilityResume(_ identifier: String) {
        guard isEnabled else { return }
        cacheLock.lock()
        defer { cacheLock.unlock() }
        initializeMetricsIfNeeded(identifier)
        metricsCache[identifier]?.previewHostVisibilityResumeCount += 1
        metricsCache[identifier]?.appendResourceEvent("previewHostLifecycle:visibilityResume")
    }

    func recordPreviewHostLifecyclePause(_ identifier: String, reason: PreviewHostSuspensionReason) {
        guard isEnabled else { return }
        cacheLock.lock()
        defer { cacheLock.unlock() }
        initializeMetricsIfNeeded(identifier)
        metricsCache[identifier]?.previewHostLifecyclePauseCount += 1
        metricsCache[identifier]?.appendResourceEvent("previewHostLifecycle:pause:\(reason.rawValue)")
    }

    func recordPreviewHostLifecycleResume(_ identifier: String) {
        guard isEnabled else { return }
        cacheLock.lock()
        defer { cacheLock.unlock() }
        initializeMetricsIfNeeded(identifier)
        metricsCache[identifier]?.previewHostLifecycleResumeCount += 1
        metricsCache[identifier]?.appendResourceEvent("previewHostLifecycle:resume")
    }

    func recordPreviewHostFailure(_ identifier: String, reason: PreviewHostFailureReason) {
        guard isEnabled else { return }
        cacheLock.lock()
        defer { cacheLock.unlock() }
        initializeMetricsIfNeeded(identifier)
        metricsCache[identifier]?.previewHostFailureCount += 1
        metricsCache[identifier]?.appendResourceEvent("previewHostFailure:\(reason.rawValue)")
    }

    func recordPreviewHostExecution(_ identifier: String, report: PreviewHostExecutionReport) {
        guard isEnabled else { return }
        cacheLock.lock()
        defer { cacheLock.unlock() }
        initializeMetricsIfNeeded(identifier)
        metricsCache[identifier]?.previewHostStrategySwitchCount = report.strategySwitchCount
        metricsCache[identifier]?.previewHostActivationCount = report.activationCount
        metricsCache[identifier]?.previewHostDeactivationCount = report.deactivationCount
        metricsCache[identifier]?.previewHostRecoveryCount = report.recoveryCount
        metricsCache[identifier]?.previewHostFallbackCount = report.fallbackCount
        metricsCache[identifier]?.previewHostLifecyclePauseCount = report.lifecyclePauseCount
        metricsCache[identifier]?.previewHostLifecycleResumeCount = report.lifecycleResumeCount
        metricsCache[identifier]?.previewHostVisibilityPauseCount = report.visibilityPauseCount
        metricsCache[identifier]?.previewHostVisibilityResumeCount = report.visibilityResumeCount
        metricsCache[identifier]?.previewHostEnqueueCount = report.enqueueCount
        metricsCache[identifier]?.previewHostFailureCount = report.failureCountsByReason.values.reduce(0, +)
        metricsCache[identifier]?.appendResourceEvent(
            "previewHostExecution:state=\(report.state):actual=\(report.actualResolvedHostStrategy):backing=\(report.actualBackingKind):payload=\(report.payloadMode)"
        )
    }

    func recordPreviewHostFleetSnapshot(_ identifier: String, snapshot: PreviewHostFleetSnapshot) {
        guard isEnabled else { return }
        cacheLock.lock()
        defer { cacheLock.unlock() }
        initializeMetricsIfNeeded(identifier)
        metricsCache[identifier]?.previewHostSuspendedHostCount = snapshot.suspendedHostCount
        metricsCache[identifier]?.previewHostMaxConcurrentSampleBufferHostCount = snapshot.maxConcurrentSampleBufferHosts
        metricsCache[identifier]?.appendResourceEvent(
            "previewHostFleet:active=\(snapshot.activeHostCount):sampleBuffer=\(snapshot.activeSampleBufferHostCount):suspended=\(snapshot.suspendedHostCount):fallback=\(snapshot.fallbackHostCount)"
        )
    }

    func recordPreviewHostPoolSnapshot(_ identifier: String, snapshot: SampleBufferPreviewHostPoolSnapshot) {
        guard isEnabled else { return }
        cacheLock.lock()
        defer { cacheLock.unlock() }
        initializeMetricsIfNeeded(identifier)
        metricsCache[identifier]?.previewHostActiveLeaseCount = snapshot.activeLeaseCount
        metricsCache[identifier]?.previewHostPooledLayerCount = snapshot.pooledLayerCount
        metricsCache[identifier]?.previewHostPoolReuseCount = snapshot.totalReuseCount
        metricsCache[identifier]?.appendResourceEvent(
            "previewHostPool:active=\(snapshot.activeLeaseCount):pooled=\(snapshot.pooledLayerCount):reuse=\(snapshot.totalReuseCount)"
        )
    }

    func recordFilterProcessing(_ identifier: String, filterName: String, duration: TimeInterval) {
        guard isEnabled else { return }
        cacheLock.lock()
        defer { cacheLock.unlock() }
        initializeMetricsIfNeeded(identifier)
        metricsCache[identifier]?.filterProcessingTimes[filterName] = duration
    }

    func recordMemoryAllocation(_ identifier: String, bytes: Int, source _: String) {
        guard isEnabled else { return }
        cacheLock.lock()
        defer { cacheLock.unlock() }
        initializeMetricsIfNeeded(identifier)
        guard var metrics = metricsCache[identifier] else { return }
        metrics.totalMemoryAllocated += bytes
        metrics.peakMemoryAllocation = max(metrics.peakMemoryAllocation, bytes)
        metricsCache[identifier] = metrics
    }

    func recordError(_ identifier: String, error: Error) {
        guard isEnabled else { return }
        let description = error.localizedDescription
        let diagnosticCode = error.harbethDiagnosticCode
        let diagnosticMetadata = error.harbethDiagnosticMetadata.merging(["operation": identifier]) { current, _ in current }
        cacheLock.lock()
        initializeMetricsIfNeeded(identifier)
        metricsCache[identifier]?.appendError(description)
        cacheLock.unlock()
        HarbethLogger.log(
            .error,
            category: "performance",
            code: diagnosticCode,
            outcome: .failed,
            metadata: diagnosticMetadata,
            correlationID: identifier,
            message: description
        )
    }

    func beginGPUOperation(_ identifier: String) {
        guard isEnabled else { return }
        cacheLock.lock()
        initializeMetricsIfNeeded(identifier)
        pendingGPUOperations[identifier, default: 0] += 1
        cacheLock.unlock()
    }

    func completeGPUOperation(_ identifier: String, commandBuffer: MTLCommandBuffer) {
        guard isEnabled else { return }
        let startTime = commandBuffer.gpuStartTime
        let endTime = commandBuffer.gpuEndTime
        let gpuTimeNanoseconds: UInt64
        if endTime > startTime, startTime > 0 {
            gpuTimeNanoseconds = UInt64((endTime - startTime) * 1_000_000_000)
        } else {
            gpuTimeNanoseconds = 0
        }

        cacheLock.lock()
        initializeMetricsIfNeeded(identifier)
        metricsCache[identifier]?.gpuTotalTimeNanoseconds += gpuTimeNanoseconds
        completedCommandBufferCount += 1
        completedGPUTimeNanoseconds += gpuTimeNanoseconds
        let pendingCount = max((pendingGPUOperations[identifier] ?? 1) - 1, 0)
        pendingGPUOperations[identifier] = pendingCount
        let metrics = metricsCache[identifier]
        let shouldLog = pendingCount == 0 && (metrics?.endTime ?? 0) > 0
        let logConfiguration = configuration
        cacheLock.unlock()
        if shouldLog, let metrics {
            logMetrics(metrics, for: identifier, configuration: logConfiguration, isFinal: true)
        }
    }

    func getMetrics(_ identifier: String) -> Metrics? {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return metricsCache[identifier]
    }

    /// 累计真实完成的 command buffer，避免同一标识重新开始监控时丢失上游阶段计数。
    func gpuWorkSnapshot() -> (commandBufferCount: Int, nanoseconds: UInt64) {
        cacheLock.withLock { (completedCommandBufferCount, completedGPUTimeNanoseconds) }
    }

    func cleanupOldMetrics(maxAge: TimeInterval = 300) {
        guard isEnabled else { return }
        let now = CACurrentMediaTime()
        cacheLock.lock()
        defer { cacheLock.unlock() }
        metricsCache = metricsCache.filter { identifier, metrics in
            let endTime = metrics.endTime > 0 ? metrics.endTime : metrics.startTime
            return isActiveLocked(identifier) || (now - endTime) < maxAge
        }
        pendingGPUOperations = pendingGPUOperations.filter { metricsCache[$0.key] != nil }
        makeRoomLocked(incoming: 0)
    }

    private func isActiveLocked(_ identifier: String) -> Bool {
        activeIdentifiers.contains(identifier) || (pendingGPUOperations[identifier] ?? 0) > 0
    }

    /// 实时提交可能每帧产生新标识。达到上限时批量清出旧记录，不等数分钟后的定时清理。
    private func makeRoomLocked(incoming: Int = 1) {
        let limit = max(1, configuration.maxStoredMetrics)
        let overflow = metricsCache.count + incoming - limit
        guard overflow > 0 else { return }
        let candidates = metricsCache.compactMap { key, value -> (String, TimeInterval)? in
            isActiveLocked(key) ? nil : (key, max(value.startTime, value.endTime))
        }.sorted { $0.1 < $1.1 }
        for (key, _) in candidates.prefix(max(overflow, limit / 4)) {
            metricsCache.removeValue(forKey: key)
            pendingGPUOperations.removeValue(forKey: key)
        }
    }

    func clearAllMetrics() {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        metricsCache.removeAll()
        pendingGPUOperations.removeAll()
        activeIdentifiers.removeAll()
    }

    func getSummary() -> Summary {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        var summary = Summary()
        summary.totalOperations = metricsCache.count
        for (_, metrics) in metricsCache {
            summary.totalProcessingTime += metrics.totalProcessingTime
            summary.totalCPUTime += metrics.cpuTime
            summary.totalGPUTime += metrics.gpuTotalTime
            summary.averageGPUUtilization += metrics.gpuUtilization
            summary.totalTextureCreations += metrics.textureCreations
            summary.totalTextureReuses += metrics.textureReuses
            summary.totalPipelineCacheHits += metrics.pipelineCacheHits
            summary.totalPipelineCacheMisses += metrics.pipelineCacheMisses
            summary.totalImageResolutionCacheHits += metrics.imageResolutionCacheHits
            summary.totalImageResolutionCacheMisses += metrics.imageResolutionCacheMisses
            summary.totalStages += metrics.stageCount
            summary.totalReadbackBoundaries += metrics.readbackBoundaryCount
            summary.totalPixelFormatConversions += metrics.pixelFormatConversions
            summary.totalAlphaConversions += metrics.alphaConversions
            summary.totalColorConversions += metrics.colorConversions
            summary.totalRenderTargetCreations += metrics.renderTargetCreations
            summary.totalOptimizerDecisions += metrics.optimizerDecisionCount
            summary.totalTextureLifecycleDecisions += metrics.textureLifecycleDecisionCount
            summary.totalPreviewHostMetalStrategyDecisions += metrics.previewHostMetalStrategyCount
            summary.totalPreviewHostPassthroughStrategyDecisions += metrics.previewHostPassthroughStrategyCount
            summary.totalPreviewHostRematerializedStrategyDecisions += metrics.previewHostRematerializedStrategyCount
            summary.totalPreviewHostEnqueues += metrics.previewHostEnqueueCount
            summary.totalPreviewHostRecoveries += metrics.previewHostRecoveryCount
            summary.totalPreviewHostFallbacks += metrics.previewHostFallbackCount
            summary.totalPreviewHostPredictionDrifts += metrics.previewHostPredictionDriftCount
            summary.totalPreviewHostVisibilityPauses += metrics.previewHostVisibilityPauseCount
            summary.totalPreviewHostVisibilityResumes += metrics.previewHostVisibilityResumeCount
            summary.totalPreviewHostLifecyclePauses += metrics.previewHostLifecyclePauseCount
            summary.totalPreviewHostLifecycleResumes += metrics.previewHostLifecycleResumeCount
            summary.totalPreviewHostFailures += metrics.previewHostFailureCount
            summary.totalPreviewHostStrategySwitches += metrics.previewHostStrategySwitchCount
            summary.totalPreviewHostActivations += metrics.previewHostActivationCount
            summary.totalPreviewHostDeactivations += metrics.previewHostDeactivationCount
            summary.maxPreviewHostConcurrentSampleBufferHosts = max(summary.maxPreviewHostConcurrentSampleBufferHosts, metrics.previewHostMaxConcurrentSampleBufferHostCount)
            summary.maxPreviewHostSuspendedHostCount = max(summary.maxPreviewHostSuspendedHostCount, metrics.previewHostSuspendedHostCount)
            summary.maxPreviewHostActiveLeaseCount = max(summary.maxPreviewHostActiveLeaseCount, metrics.previewHostActiveLeaseCount)
            summary.maxPreviewHostPooledLayerCount = max(summary.maxPreviewHostPooledLayerCount, metrics.previewHostPooledLayerCount)
            summary.totalPreviewHostPoolReuses += metrics.previewHostPoolReuseCount
            summary.totalFilters += metrics.filterProcessingTimes.count
            summary.totalMemoryAllocated += metrics.totalMemoryAllocated
            summary.peakMemoryAllocation = max(summary.peakMemoryAllocation, metrics.peakMemoryAllocation)
            summary.totalErrors += metrics.errorCount
            if metrics.totalProcessingTime > summary.longestOperationTime {
                summary.longestOperationTime = metrics.totalProcessingTime
            }
            if summary.shortestOperationTime == 0 || metrics.totalProcessingTime < summary.shortestOperationTime {
                summary.shortestOperationTime = metrics.totalProcessingTime
            }
        }
        let totalOps = Double(metricsCache.count)
        if totalOps > 0 {
            summary.averageProcessingTime = summary.totalProcessingTime / totalOps
            summary.averageCPUTime = summary.totalCPUTime / totalOps
            summary.averageGPUTime = summary.totalGPUTime / totalOps
            summary.averageGPUUtilization = summary.averageGPUUtilization / totalOps
            if summary.totalProcessingTime > 0 {
                summary.gpuCpuRatio = summary.totalGPUTime / summary.totalProcessingTime
            }
        }
        return summary
    }

    private func initializeMetricsIfNeeded(_ identifier: String) {
        if metricsCache[identifier] == nil {
            makeRoomLocked()
            metricsCache[identifier] = Metrics(startTime: CACurrentMediaTime())
            pendingGPUOperations[identifier] = 0
        }
    }

    private func logMetrics(_ metrics: Metrics, for identifier: String, configuration: Configuration, isFinal: Bool = false) {
        guard configuration.logLevel >= .info else { return }
        let totalTimeStr = String(format: "%.3f", metrics.totalProcessingTime * 1000)
        let cpuTimeStr = String(format: "%.3f", metrics.cpuTime * 1000)
        let gpuTime = metrics.gpuTotalTime
        let gpuTimeStr = gpuTime > 0 ? String(format: "%.3f", gpuTime * 1000) : "0.000"
        let gpuUtilizationStr = String(format: "%.1f", metrics.gpuUtilization * 100)
        let texHit = String(format: "%.1f", metrics.textureCacheHitRate * 100)
        let pipelineHit = String(format: "%.1f", metrics.pipelineCacheHitRate * 100)
        let memAlloc = String(format: "%.1f", Double(metrics.totalMemoryAllocated) / 1_000_000)
        let peakMem = String(format: "%.1f", Double(metrics.peakMemoryAllocation) / 1_000_000)
        var filterStr = ""
        if !metrics.filterProcessingTimes.isEmpty {
            if let slowest = metrics.slowestFilter {
                filterStr += "\nSlowest Filter: \(slowest.name) (\(String(format: "%.2f", slowest.time * 1000))ms)"
            }
            if let fastest = metrics.fastestFilter {
                filterStr += "\nFastest Filter: \(fastest.name) (\(String(format: "%.2f", fastest.time * 1000))ms)"
            }
            let avgFilterTime = String(format: "%.2f", metrics.averageFilterTime * 1000)
            filterStr += "\nAverage Filter Time: \(avgFilterTime)ms"
            filterStr += "\nTotal Filters: \(metrics.filterProcessingTimes.count)"
        }
        HarbethLogger.log(
            .info,
            category: "performance",
            code: "harbeth.performance.summary",
            outcome: .observed,
            correlationID: identifier,
            message: """
                \(identifier):
                Total Time: \(totalTimeStr)ms | CPU Time: \(cpuTimeStr)ms | GPU Time: \(gpuTimeStr)ms
                GPU Utilization: \(gpuUtilizationStr)% | Texture Hit Rate: \(texHit)% | Pipeline Hit Rate: \(pipelineHit)%
                Memory Allocated: \(memAlloc) MB | Largest Allocation: \(peakMem) MB | Errors: \(metrics.errorCount)\(filterStr)
                """
        )
        if isFinal && configuration.logLevel >= .warning {
            if gpuTime > configuration.gpuTimeWarningThreshold {
                HarbethLogger.log(
                    .warning,
                    category: "performance",
                    code: "harbeth.performance.gpu_budget_exceeded",
                    outcome: .degraded,
                    metadata: [
                        "actualMilliseconds": gpuTimeStr,
                        "thresholdMilliseconds": String(Int(configuration.gpuTimeWarningThreshold * 1000))
                    ],
                    correlationID: identifier,
                    message: "GPU time \(gpuTimeStr)ms exceeded \(Int(configuration.gpuTimeWarningThreshold * 1000))ms"
                )
            }
            if metrics.cpuTime > configuration.cpuTimeWarningThreshold {
                HarbethLogger.log(
                    .warning,
                    category: "performance",
                    code: "harbeth.performance.cpu_budget_exceeded",
                    outcome: .degraded,
                    metadata: [
                        "actualMilliseconds": cpuTimeStr,
                        "thresholdMilliseconds": String(Int(configuration.cpuTimeWarningThreshold * 1000))
                    ],
                    correlationID: identifier,
                    message: "CPU time \(cpuTimeStr)ms exceeded \(Int(configuration.cpuTimeWarningThreshold * 1000))ms"
                )
            }
        }
    }
}

extension PerformanceMonitor {
    struct Summary {
        var totalOperations: Int = 0
        var totalProcessingTime: TimeInterval = 0
        var averageProcessingTime: TimeInterval = 0
        var longestOperationTime: TimeInterval = 0
        var shortestOperationTime: TimeInterval = 0
        var totalCPUTime: TimeInterval = 0
        var averageCPUTime: TimeInterval = 0
        var totalGPUTime: TimeInterval = 0
        var averageGPUTime: TimeInterval = 0
        var averageGPUUtilization: Double = 0
        var gpuCpuRatio: Double = 0
        var totalTextureCreations: Int = 0
        var totalTextureReuses: Int = 0
        var totalPipelineCacheHits: Int = 0
        var totalPipelineCacheMisses: Int = 0
        var totalImageResolutionCacheHits: Int = 0
        var totalImageResolutionCacheMisses: Int = 0
        var totalStages: Int = 0
        var totalReadbackBoundaries: Int = 0
        var totalPixelFormatConversions: Int = 0
        var totalAlphaConversions: Int = 0
        var totalColorConversions: Int = 0
        var totalRenderTargetCreations: Int = 0
        var totalOptimizerDecisions: Int = 0
        var totalTextureLifecycleDecisions: Int = 0
        var totalPreviewHostMetalStrategyDecisions: Int = 0
        var totalPreviewHostPassthroughStrategyDecisions: Int = 0
        var totalPreviewHostRematerializedStrategyDecisions: Int = 0
        var totalPreviewHostEnqueues: Int = 0
        var totalPreviewHostRecoveries: Int = 0
        var totalPreviewHostFallbacks: Int = 0
        var totalPreviewHostPredictionDrifts: Int = 0
        var totalPreviewHostVisibilityPauses: Int = 0
        var totalPreviewHostVisibilityResumes: Int = 0
        var totalPreviewHostLifecyclePauses: Int = 0
        var totalPreviewHostLifecycleResumes: Int = 0
        var totalPreviewHostFailures: Int = 0
        var totalPreviewHostStrategySwitches: Int = 0
        var totalPreviewHostActivations: Int = 0
        var totalPreviewHostDeactivations: Int = 0
        var maxPreviewHostConcurrentSampleBufferHosts: Int = 0
        var maxPreviewHostSuspendedHostCount: Int = 0
        var maxPreviewHostActiveLeaseCount: Int = 0
        var maxPreviewHostPooledLayerCount: Int = 0
        var totalPreviewHostPoolReuses: Int = 0
        var totalFilters: Int = 0
        var totalMemoryAllocated: Int = 0
        var peakMemoryAllocation: Int = 0
        var totalErrors: Int = 0

        var textureCacheHitRate: Double {
            let total = totalTextureCreations + totalTextureReuses
            return total > 0 ? Double(totalTextureReuses) / Double(total) : 0
        }

        var pipelineCacheHitRate: Double {
            let total = totalPipelineCacheHits + totalPipelineCacheMisses
            return total > 0 ? Double(totalPipelineCacheHits) / Double(total) : 0
        }

        var imageResolutionCacheHitRate: Double {
            let total = totalImageResolutionCacheHits + totalImageResolutionCacheMisses
            return total > 0 ? Double(totalImageResolutionCacheHits) / Double(total) : 0
        }
    }

    struct Metrics {
        var startTime: TimeInterval = 0
        var endTime: TimeInterval = 0
        var gpuTotalTimeNanoseconds: UInt64 = 0
        var totalProcessingTime: TimeInterval {
            guard endTime > 0 else { return 0 }
            return endTime - startTime
        }
        var gpuTotalTime: TimeInterval {
            TimeInterval(gpuTotalTimeNanoseconds) / 1_000_000_000.0
        }
        var cpuTime: TimeInterval {
            max(totalProcessingTime - gpuTotalTime, 0)
        }
        var gpuUtilization: Double {
            totalProcessingTime > 0 ? min(max(gpuTotalTime / totalProcessingTime, 0), 1) : 0
        }
        var textureCreations: Int = 0
        var textureReuses: Int = 0
        var pipelineCacheHits: Int = 0
        var pipelineCacheMisses: Int = 0
        var imageResolutionCacheHits: Int = 0
        var imageResolutionCacheMisses: Int = 0
        var stageCount: Int = 0
        var readbackBoundaryCount: Int = 0
        var pixelFormatConversions: Int = 0
        var alphaConversions: Int = 0
        var colorConversions: Int = 0
        var renderTargetCreations: Int = 0
        var optimizerDecisionCount: Int = 0
        var textureLifecycleDecisionCount: Int = 0
        var previewHostMetalStrategyCount: Int = 0
        var previewHostPassthroughStrategyCount: Int = 0
        var previewHostRematerializedStrategyCount: Int = 0
        var previewHostEnqueueCount: Int = 0
        var previewHostRecoveryCount: Int = 0
        var previewHostFallbackCount: Int = 0
        var previewHostPredictionDriftCount: Int = 0
        var previewHostVisibilityPauseCount: Int = 0
        var previewHostVisibilityResumeCount: Int = 0
        var previewHostLifecyclePauseCount: Int = 0
        var previewHostLifecycleResumeCount: Int = 0
        var previewHostFailureCount: Int = 0
        var previewHostStrategySwitchCount: Int = 0
        var previewHostActivationCount: Int = 0
        var previewHostDeactivationCount: Int = 0
        var previewHostActiveLeaseCount: Int = 0
        var previewHostPooledLayerCount: Int = 0
        var previewHostPoolReuseCount: Int = 0
        var previewHostMaxConcurrentSampleBufferHostCount: Int = 0
        var previewHostSuspendedHostCount: Int = 0
        var textureCacheHitRate: Double {
            let total = textureCreations + textureReuses
            return total > 0 ? Double(textureReuses) / Double(total) : 0
        }

        var pipelineCacheHitRate: Double {
            let total = pipelineCacheHits + pipelineCacheMisses
            return total > 0 ? Double(pipelineCacheHits) / Double(total) : 0
        }

        var imageResolutionCacheHitRate: Double {
            let total = imageResolutionCacheHits + imageResolutionCacheMisses
            return total > 0 ? Double(imageResolutionCacheHits) / Double(total) : 0
        }
        var filterProcessingTimes: [String: TimeInterval] = [:]
        var totalMemoryAllocated: Int = 0
        var peakMemoryAllocation: Int = 0
        // 计数保留本次会话的累计值，详细记录只按发生顺序导出最近 256 条。
        private struct EventBuffer {
            private static let limit = 256
            var storage: [String] = []
            var head = 0

            mutating func append(_ value: String) {
                if storage.count < Self.limit {
                    storage.append(value)
                } else {
                    storage[head] = value
                    head = (head + 1) % Self.limit
                }
            }

            var recent: [String] {
                guard storage.count == Self.limit, head > 0 else { return storage }
                return Array(storage[head...]) + Array(storage[..<head])
            }

            mutating func removeAll() {
                storage.removeAll()
                head = 0
            }
        }

        private var errorBuffer = EventBuffer()
        private var resourceEventBuffer = EventBuffer()
        private(set) var errorCount = 0

        var errors: [String] { errorBuffer.recent }
        var resourceEvents: [String] { resourceEventBuffer.recent }

        mutating func appendError(_ error: String) {
            errorCount += 1
            errorBuffer.append(error)
        }

        mutating func appendResourceEvent(_ event: String) {
            resourceEventBuffer.append(event)
        }

        init(startTime: TimeInterval = CACurrentMediaTime()) {
            self.startTime = startTime
        }

        mutating func reset() {
            startTime = CACurrentMediaTime()
            endTime = 0
            gpuTotalTimeNanoseconds = 0
            textureCreations = 0
            textureReuses = 0
            pipelineCacheHits = 0
            pipelineCacheMisses = 0
            imageResolutionCacheHits = 0
            imageResolutionCacheMisses = 0
            stageCount = 0
            readbackBoundaryCount = 0
            pixelFormatConversions = 0
            alphaConversions = 0
            colorConversions = 0
            renderTargetCreations = 0
            optimizerDecisionCount = 0
            textureLifecycleDecisionCount = 0
            previewHostMetalStrategyCount = 0
            previewHostPassthroughStrategyCount = 0
            previewHostRematerializedStrategyCount = 0
            previewHostEnqueueCount = 0
            previewHostRecoveryCount = 0
            previewHostFallbackCount = 0
            previewHostPredictionDriftCount = 0
            previewHostVisibilityPauseCount = 0
            previewHostVisibilityResumeCount = 0
            previewHostLifecyclePauseCount = 0
            previewHostLifecycleResumeCount = 0
            previewHostFailureCount = 0
            previewHostStrategySwitchCount = 0
            previewHostActivationCount = 0
            previewHostDeactivationCount = 0
            previewHostActiveLeaseCount = 0
            previewHostPooledLayerCount = 0
            previewHostPoolReuseCount = 0
            previewHostMaxConcurrentSampleBufferHostCount = 0
            previewHostSuspendedHostCount = 0
            filterProcessingTimes.removeAll()
            totalMemoryAllocated = 0
            peakMemoryAllocation = 0
            errorBuffer.removeAll()
            resourceEventBuffer.removeAll()
            errorCount = 0
        }

        var slowestFilter: (name: String, time: TimeInterval)? {
            filterProcessingTimes.max(by: { $0.value < $1.value }).map { (name: $0.key, time: $0.value) }
        }

        var fastestFilter: (name: String, time: TimeInterval)? {
            filterProcessingTimes.min(by: { $0.value < $1.value }).map { (name: $0.key, time: $0.value) }
        }

        var averageFilterTime: TimeInterval {
            guard !filterProcessingTimes.isEmpty else { return 0 }
            let totalTime = filterProcessingTimes.values.reduce(0, +)
            return totalTime / Double(filterProcessingTimes.count)
        }

    }
}
