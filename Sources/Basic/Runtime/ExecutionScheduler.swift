//
//  ExecutionScheduler.swift
//  Harbeth
//
//  Created by Condy on 2026/8/1.
//

import Foundation
@preconcurrency import Metal

final class ExecutionScheduler: @unchecked Sendable {
    private final class SubmissionRecord: @unchecked Sendable {
        enum Phase {
            case queued
            case executing
            case commitClaimed
        }

        let state: RenderSubmissionStateStorage
        let operation: BlockOperation
        let executionGeneration: UInt64
        let commandQueue: MTLCommandQueue
        let scopeIdentifier: String?
        let onDiscard: @Sendable (RenderSubmissionDiscardReason) -> Void
        var phase: Phase = .queued

        init(
            state: RenderSubmissionStateStorage,
            operation: BlockOperation,
            executionGeneration: UInt64,
            commandQueue: MTLCommandQueue,
            scopeIdentifier: String?,
            onDiscard: @escaping @Sendable (RenderSubmissionDiscardReason) -> Void
        ) {
            self.state = state
            self.operation = operation
            self.executionGeneration = executionGeneration
            self.commandQueue = commandQueue
            self.scopeIdentifier = scopeIdentifier
            self.onDiscard = onDiscard
        }
    }

    private let device: MTLDevice
    private let lock = NSLock()
    private var commandQueueStorage: MTLCommandQueue
    private var operationQueueStorage: OperationQueue
    private var generationStorage: UInt64 = 0
    private var submissions: [String: SubmissionRecord] = [:]
    private var latestSubmissionByScope: [String: String] = [:]

    init(device: MTLDevice) {
        self.device = device
        guard let commandQueue = device.makeCommandQueue() else {
            fatalError("Could not create command queue")
        }
        self.commandQueueStorage = commandQueue
        self.operationQueueStorage = Self.makeOperationQueue()
    }

    var commandQueue: MTLCommandQueue {
        lock.withLock { commandQueueStorage }
    }

    var operationQueue: OperationQueue {
        lock.withLock { operationQueueStorage }
    }

    var generation: UInt64 {
        lock.withLock { generationStorage }
    }

    var maxConcurrentOperationCount: Int {
        get { operationQueue.maxConcurrentOperationCount }
        set { operationQueue.maxConcurrentOperationCount = max(newValue, 1) }
    }

    func makeCommandBuffer() -> MTLCommandBuffer? {
        commandQueue.makeCommandBuffer()
    }

    @discardableResult
    func submit(
        sourceIdentifier: String,
        policy: RenderSubmissionPolicy,
        execute: @escaping @Sendable (RenderSubmissionContext) -> Void,
        onDiscard: @escaping @Sendable (RenderSubmissionDiscardReason) -> Void
    ) -> RenderSubmissionHandle {
        let identifier = UUID().uuidString
        let executionSnapshot = lock.withLock {
            (generation: generationStorage, commandQueue: commandQueueStorage, operationQueue: operationQueueStorage)
        }
        let generation = executionSnapshot.generation
        let state = RenderSubmissionStateStorage(
            identifier: identifier,
            sourceIdentifier: sourceIdentifier,
            executionGeneration: generation,
            policy: policy
        )
        let context = RenderSubmissionContext(identifier: identifier, scheduler: self)
        let operation = BlockOperation { [weak self] in
            guard self?.beginSubmission(identifier: identifier) == true else { return }
            execute(context)
        }
        let scopeIdentifier = policy.behavior == .latestOnly ? policy.resolvedScopeIdentifier ?? sourceIdentifier : nil
        let record = SubmissionRecord(
            state: state,
            operation: operation,
            executionGeneration: generation,
            commandQueue: executionSnapshot.commandQueue,
            scopeIdentifier: scopeIdentifier,
            onDiscard: onDiscard
        )

        let registration = lock.withLock { () -> (queue: OperationQueue?, superseded: SubmissionRecord?) in
            guard generation == generationStorage,
                  executionSnapshot.commandQueue === commandQueueStorage,
                  executionSnapshot.operationQueue === operationQueueStorage else {
                return (nil, nil)
            }
            // 注册与撤销旧提交共享同一临界区，旧请求不能在两者之间抢先交付。
            let superseded = scopeIdentifier.flatMap { latestSubmissionByScope[$0] }.flatMap {
                removeSubmissionLocked(identifier: $0, reason: .superseded)
            }
            submissions[identifier] = record
            if let scopeIdentifier {
                latestSubmissionByScope[scopeIdentifier] = identifier
            }
            return (executionSnapshot.operationQueue, superseded)
        }

        let handle = RenderSubmissionHandle(state: state) { [weak self] in
            self?.discardSubmission(identifier: identifier, reason: .callerCancelled)
        }

        guard let queue = registration.queue else {
            state.update(state: .discarded, discardReason: .executionRecovery)
            onDiscard(.executionRecovery)
            return handle
        }

        registration.superseded?.operation.cancel()
        registration.superseded?.onDiscard(.superseded)
        queue.addOperation(operation)

        return handle
    }

    private func beginSubmission(identifier: String) -> Bool {
        lock.withLock {
            guard let record = submissions[identifier], record.executionGeneration == generationStorage else { return false }
            record.phase = .executing
            record.state.update(state: .executing)
            return true
        }
    }

    func isSubmissionActive(identifier: String) -> Bool {
        lock.withLock { submissions[identifier] != nil }
    }

    func makeCommandBuffer(
        identifier: String,
        create: (MTLCommandQueue) -> MTLCommandBuffer? = { $0.makeCommandBuffer() }
    ) -> MTLCommandBuffer? {
        let active = lock.withLock { submissions[identifier].flatMap { $0.phase == .executing ? $0 : nil } }
        // 队列容量耗尽时申请可能阻塞。等待期间允许取消、替换与恢复，返回后再次核对提交权。
        guard let active, let buffer = create(active.commandQueue) else { return nil }
        return lock.withLock {
            submissions[identifier] === active && active.phase == .executing ? buffer : nil
        }
    }

    /// 原子地把活跃提交转入已认领提交权的阶段。
    /// 此后的替换或恢复只能抑制交付，不能伪装成已同步取消 Metal 工作。
    func claimCommit(identifier: String) -> Bool {
        lock.withLock {
            guard let record = submissions[identifier],
                  record.phase == .executing else {
                return false
            }
            record.phase = .commitClaimed
            return true
        }
    }

    @discardableResult
    func completeSubmission(identifier: String, delivery: @escaping @Sendable () -> Void) -> Bool {
        let record = lock.withLock { () -> SubmissionRecord? in
            guard let record = submissions.removeValue(forKey: identifier) else { return nil }
            if let scopeIdentifier = record.scopeIdentifier,
               latestSubmissionByScope[scopeIdentifier] == identifier {
                latestSubmissionByScope.removeValue(forKey: scopeIdentifier)
            }
            record.state.update(state: .completed)
            return record
        }
        guard record != nil else { return false }
        delivery()
        return true
    }

    private func discardSubmission(identifier: String, reason: RenderSubmissionDiscardReason) {
        let record = lock.withLock { removeSubmissionLocked(identifier: identifier, reason: reason) }
        record?.operation.cancel()
        record?.onDiscard(reason)
    }

    private func removeSubmissionLocked(identifier: String, reason: RenderSubmissionDiscardReason) -> SubmissionRecord? {
        guard let record = submissions.removeValue(forKey: identifier) else { return nil }
        if let scope = record.scopeIdentifier, latestSubmissionByScope[scope] == identifier {
            latestSubmissionByScope.removeValue(forKey: scope)
        }
        record.state.update(state: reason == .callerCancelled ? .cancelled : .discarded, discardReason: reason)
        return record
    }

    @discardableResult
    func recover() -> UInt64 {
        guard let replacementQueue = device.makeCommandQueue() else {
            return generation
        }
        let replacementOperations = Self.makeOperationQueue(maxConcurrentOperationCount)
        let recovery = lock.withLock { () -> (UInt64, [SubmissionRecord], OperationQueue) in
            let previousQueue = operationQueueStorage
            let activeSubmissions = Array(submissions.values)
            submissions.removeAll()
            latestSubmissionByScope.removeAll()
            commandQueueStorage = replacementQueue
            operationQueueStorage = replacementOperations
            generationStorage &+= 1
            return (generationStorage, activeSubmissions, previousQueue)
        }
        recovery.2.cancelAllOperations()
        recovery.1.forEach { record in
            record.state.update(state: .discarded, discardReason: .executionRecovery)
            record.operation.cancel()
            record.onDiscard(.executionRecovery)
        }
        return recovery.0
    }

    private static func makeOperationQueue(_ maxConcurrentOperationCount: Int = 4) -> OperationQueue {
        let queue = OperationQueue()
        queue.name = "com.harbeth.render.operation"
        queue.qualityOfService = .userInteractive
        queue.maxConcurrentOperationCount = max(maxConcurrentOperationCount, 1)
        return queue
    }
}

private extension NSLock {
    func withLock<T>(_ body: () -> T) -> T {
        lock()
        defer { unlock() }
        return body()
    }
}
