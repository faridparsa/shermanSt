import Foundation
import ShermanStCore

struct LocalOperationWorkResult: Sendable {
    let outcome: OperationOutcome
    let code: OperationResultCode?
    let sanitizedSummary: String
    let exitCode: Int32?
    let outputTruncated: Bool
    let completedSteps: Int?
    let totalSteps: Int?
    let terminalStartupMode: TerminalStartupMode?

    init(
        outcome: OperationOutcome,
        code: OperationResultCode? = nil,
        sanitizedSummary: String,
        exitCode: Int32? = nil,
        outputTruncated: Bool = false,
        completedSteps: Int? = nil,
        totalSteps: Int? = nil,
        terminalStartupMode: TerminalStartupMode? = nil
    ) {
        self.outcome = outcome
        self.code = code
        self.sanitizedSummary = sanitizedSummary
        self.exitCode = exitCode
        self.outputTruncated = outputTruncated
        self.completedSteps = completedSteps
        self.totalSteps = totalSteps
        self.terminalStartupMode = terminalStartupMode
    }
}

struct LocalOperationSnapshot: Equatable, Sendable {
    let lifecycle: OperationLifecycle
    let result: OperationResult?
}

private actor LocalOperationStartGate {
    private var continuation: CheckedContinuation<Bool, Never>?
    private var decision: Bool?

    func wait() async -> Bool {
        if let decision { return decision }
        return await withCheckedContinuation { continuation = $0 }
    }

    func open(allowStart: Bool) {
        decision = allowStart
        continuation?.resume(returning: allowStart)
        continuation = nil
    }
}

/// App-target orchestration for already-prepared local operations. The injected
/// handler is a test seam in this feature; no production adapter is connected.
actor LocalOperationService {
    typealias WorkHandler = @Sendable (String, ValidatedOperationRoot) async -> LocalOperationWorkResult
    typealias RootValidator = @Sendable (ValidatedOperationRoot) async -> Bool

    private struct Record {
        let root: ValidatedOperationRoot
        let terminalStartupMode: TerminalStartupMode?
        let effect: CanonicalCommitEffect?
        let authorization: CanonicalOperationAuthorization?
        var lifecycle: OperationLifecycle
        var task: Task<Void, Never>?
        var result: OperationResult?
    }

    private let rootBridge: OperationRootLifecycleBridge
    private let rootValidator: RootValidator
    private let workHandler: WorkHandler?
    private let approvalCenterModel: LocalApprovalCenterModel?
    private var records: [String: Record] = [:]

    init(
        rootBridge: OperationRootLifecycleBridge,
        rootValidator: @escaping RootValidator,
        workHandler: WorkHandler? = nil,
        approvalCenterModel: LocalApprovalCenterModel? = nil
    ) {
        self.rootBridge = rootBridge
        self.rootValidator = rootValidator
        self.workHandler = workHandler
        self.approvalCenterModel = approvalCenterModel
    }

    /// Enqueues only an opaque, descriptor-backed root context. This is an
    /// internal app-target API, not a remote request or filesystem API.
    @discardableResult
    func submit(
        operationID: String,
        on root: ValidatedOperationRoot,
        terminalStartupMode: TerminalStartupMode? = nil,
        now: Date = Date()
    ) async -> Bool {
        guard workHandler != nil,
              UUID(uuidString: operationID) != nil,
              records[operationID] == nil,
              await rootValidator(root) else {
            return false
        }

        var lifecycle = OperationLifecycle(requestID: operationID, createdAt: now)
        guard case .success = lifecycle.transition(to: .validated, at: now) else { return false }
        records[operationID] = Record(
            root: root,
            terminalStartupMode: terminalStartupMode,
            effect: nil,
            authorization: nil,
            lifecycle: lifecycle,
            task: nil,
            result: nil
        )

        let enqueued = await rootBridge.enqueue(operationID: operationID, on: root)
        guard enqueued else {
            failUnqueuedOperation(operationID, at: Date(), summary: "Validated root is unavailable")
            return false
        }

        if var record = records[operationID], record.lifecycle.state == .validated {
            _ = record.lifecycle.transition(to: .queued, at: Date())
            records[operationID] = record
        }
        await pump(root: root)
        return true
    }

    /// Submits a fully resolved immutable operation plan. The exact root token,
    /// approval binding, grant binding, and plan are validated by the shared
    /// authority before the operation is queued.
    @discardableResult
    func submit(
        effect: CanonicalCommitEffect,
        authorization: CanonicalOperationAuthorization,
        on root: ValidatedOperationRoot,
        terminalStartupMode: TerminalStartupMode? = nil,
        now: Date = Date()
    ) async -> Bool {
        let operationID = effect.operationID
        guard effect.kind != .protectedRead,
              UUID(uuidString: operationID) != nil,
              records[operationID] == nil,
              await rootValidator(root),
              await rootBridge.prepareCommit(effect, authorization: authorization, on: root) else {
            return false
        }

        var lifecycle = OperationLifecycle(requestID: operationID, createdAt: now)
        guard case .success = lifecycle.transition(to: .validated, at: now) else {
            _ = await rootBridge.discardPreparedOperation(operationID: operationID)
            return false
        }
        let resolvedStartupMode = terminalStartupMode ?? (effect.plan as? CanonicalTerminalEffectPlan)?.spawnPlan.startupMode
        records[operationID] = Record(
            root: root,
            terminalStartupMode: resolvedStartupMode,
            effect: effect,
            authorization: authorization,
            lifecycle: lifecycle,
            task: nil,
            result: nil
        )

        let enqueued = await rootBridge.enqueue(operationID: operationID, on: root)
        guard enqueued else {
            _ = await rootBridge.discardPreparedOperation(operationID: operationID)
            failUnqueuedOperation(operationID, at: Date(), summary: "Validated root is unavailable")
            return false
        }

        if var record = records[operationID], record.lifecycle.state == .validated {
            _ = record.lifecycle.transition(to: .queued, at: Date())
            records[operationID] = record
        }
        await pump(root: root)
        return true
    }

    /// Receives immutable lane-retirement outcomes before mounted inventory
    /// refresh. Queued work is terminally cancelled; running work is only marked
    /// cancelling until its handler acknowledges completion.
    func handleRootRetirements(_ retirements: [RootLaneRetirement]) {
        let now = Date()
        for retirement in retirements {
            for operationID in retirement.result.cancelledQueuedOperationIDs {
                guard var record = records[operationID],
                      !record.lifecycle.state.isTerminal else { continue }
                _ = record.lifecycle.transition(
                    to: .cancelled,
                    at: now,
                    sanitizedSummary: "Cancelled because its root became unavailable"
                )
                record.result = makeResult(
                    operationID: operationID,
                    outcome: .cancelled,
                    code: .cancelled,
                    summary: "Cancelled because its root became unavailable",
                    terminalStartupMode: record.terminalStartupMode,
                    finishedAt: now
                )
                records[operationID] = record
            }

            guard let runningID = retirement.result.runningOperationID,
                  var record = records[runningID],
                  !record.lifecycle.state.isTerminal else { continue }
            switch record.lifecycle.state {
            case .running:
                _ = record.lifecycle.transition(
                    to: .cancelling,
                    at: now,
                    sanitizedSummary: "Cancellation requested because its root became unavailable"
                )
            case .validated, .queued:
                if retirement.result.runningTaskCancellationSignalled {
                    _ = record.lifecycle.transition(to: .running, at: now)
                    _ = record.lifecycle.transition(
                        to: .cancelling,
                        at: now,
                        sanitizedSummary: "Cancellation requested because its root became unavailable"
                    )
                } else {
                    _ = record.lifecycle.transition(
                        to: .cancelled,
                        at: now,
                        sanitizedSummary: "Cancelled before its handler started"
                    )
                    record.result = makeResult(
                        operationID: runningID,
                        outcome: .cancelled,
                        code: .cancelled,
                        summary: "Cancelled before its handler started",
                        terminalStartupMode: record.terminalStartupMode,
                        finishedAt: now
                    )
                }
            default:
                break
            }
            records[runningID] = record
        }
    }

    func snapshot(for operationID: String) -> LocalOperationSnapshot? {
        guard let record = records[operationID] else { return nil }
        return LocalOperationSnapshot(lifecycle: record.lifecycle, result: record.result)
    }

    func snapshots() -> [String: LocalOperationSnapshot] {
        records.mapValues { LocalOperationSnapshot(lifecycle: $0.lifecycle, result: $0.result) }
    }

    func resumePendingOperations() async {
        var roots: [OperationRootKey: ValidatedOperationRoot] = [:]
        for record in records.values where record.lifecycle.state == .queued {
            roots[record.root.key] = record.root
        }
        for root in roots.values {
            await pump(root: root)
        }
    }

    private func pump(root: ValidatedOperationRoot) async {
        guard await rootValidator(root),
              let operationID = await rootBridge.startNext(on: root) else { return }
        guard var record = records[operationID], record.lifecycle.state == .queued else {
            _ = await rootBridge.finishOperation(operationID: operationID)
            return
        }

        _ = record.lifecycle.transition(to: .running, at: Date())
        records[operationID] = record

        if record.effect != nil {
            let disposition = await rootBridge.commitPreparedOperation(operationID: operationID)
            if case .denied = disposition {
                // Denied commits do not consume the canonical approval.
            } else if let authorization = record.authorization,
               let challengeID = authorization.approvalID,
               let binding = authorization.approvalBinding {
                _ = await approvalCenterModel?.noteOperationConsumed(
                    challengeID: challengeID, requestID: operationID, binding: binding
                )
            }
            switch disposition {
            case .started, .unknownDisposition:
                guard let handle = await rootBridge.executionHandle(operationID: operationID) else {
                    await complete(operationID: operationID, workResult: LocalOperationWorkResult(
                        outcome: .partiallyCompleted,
                        code: .internalFailure,
                        sanitizedSummary: "Operation start was accepted but its execution handle was unavailable."
                    ))
                    return
                }

                let startupMode = record.terminalStartupMode
                let task = Task { [self] in
                    let result = await handle.result()
                    _ = await rootBridge.completeCanonicalOperation(operationID: operationID)
                    await complete(operationID: operationID, workResult: LocalOperationWorkResult(
                        outcome: result.outcome,
                        code: result.code,
                        sanitizedSummary: result.sanitizedSummary,
                        exitCode: result.exitCode,
                        outputTruncated: result.outputTruncated,
                        terminalStartupMode: startupMode
                    ))
                }
                if var current = records[operationID] {
                    current.task = task
                    records[operationID] = current
                }
                let attached = await rootBridge.attachRunningTask(task, operationID: operationID)
                if !attached { handle.requestCancellation() }

            case .definitelyNotStarted:
                await complete(operationID: operationID, workResult: LocalOperationWorkResult(
                    outcome: .failed,
                    code: .processFailed,
                    sanitizedSummary: "Operation was definitively not started."
                ))

            case .denied:
                _ = await rootBridge.discardPreparedOperation(operationID: operationID)
                await complete(operationID: operationID, workResult: LocalOperationWorkResult(
                    outcome: .failed,
                    code: .denied,
                    sanitizedSummary: "Operation was denied by local authorization checks."
                ))
            }
            return
        }

        guard let workHandler else {
            await complete(operationID: operationID, workResult: LocalOperationWorkResult(
                outcome: .failed,
                code: .internalFailure,
                sanitizedSummary: "No immutable operation plan was available."
            ))
            return
        }

        let startGate = LocalOperationStartGate()
        let task = Task { [self] in
            let mayStart = await startGate.wait()
            let result: LocalOperationWorkResult
            if !mayStart || Task.isCancelled {
                result = LocalOperationWorkResult(
                    outcome: .cancelled,
                    code: .cancelled,
                    sanitizedSummary: "Cancelled before the test handler started"
                )
            } else {
                result = await workHandler(operationID, root)
            }
            await complete(operationID: operationID, workResult: result)
        }
        record.task = task
        records[operationID] = record

        let attached = await rootBridge.attachRunningTask(task, operationID: operationID)
        await startGate.open(allowStart: attached)
        if !attached { task.cancel() }
    }

    private func complete(operationID: String, workResult: LocalOperationWorkResult) async {
        _ = await rootBridge.finishOperation(operationID: operationID)
        guard var record = records[operationID], !record.lifecycle.state.isTerminal else { return }

        let now = Date()
        var outcome = workResult.outcome
        if workResult.outcome == .cancelled && record.lifecycle.state == .running {
            _ = record.lifecycle.transition(to: .cancelling, at: now)
        }
        if record.lifecycle.state == .cancelling,
           workResult.outcome == .cancelled {
            outcome = .cancelled
        }

        let terminalState: ShermanOperationState
        switch outcome {
        case .succeeded: terminalState = .succeeded
        case .failed: terminalState = .failed
        case .cancelled: terminalState = .cancelled
        case .partiallyCompleted: terminalState = .partiallyCompleted
        }
        let summary = Self.sanitizeSummary(workResult.sanitizedSummary)
        _ = record.lifecycle.transition(to: terminalState, at: now, sanitizedSummary: summary)
        record.result = OperationResult(
            requestID: operationID,
            outcome: outcome,
            code: workResult.code ?? (outcome == .cancelled ? .cancelled : nil),
            sanitizedSummary: summary,
            exitCode: workResult.exitCode,
            outputTruncated: workResult.outputTruncated,
            completedSteps: workResult.completedSteps,
            totalSteps: workResult.totalSteps,
            terminalStartupMode: record.terminalStartupMode ?? workResult.terminalStartupMode,
            finishedAt: now
        )
        record.task = nil
        let root = record.root
        records[operationID] = record
        await pump(root: root)
    }

    private func failUnqueuedOperation(_ operationID: String, at time: Date, summary: String) {
        guard var record = records[operationID], !record.lifecycle.state.isTerminal else { return }
        _ = record.lifecycle.transition(to: .failed, at: time, sanitizedSummary: summary)
        record.result = makeResult(
            operationID: operationID,
            outcome: .failed,
            code: .unavailable,
            summary: summary,
            terminalStartupMode: record.terminalStartupMode,
            finishedAt: time
        )
        records[operationID] = record
    }

    private func makeResult(
        operationID: String,
        outcome: OperationOutcome,
        code: OperationResultCode?,
        summary: String,
        terminalStartupMode: TerminalStartupMode? = nil,
        finishedAt: Date
    ) -> OperationResult {
        OperationResult(
            requestID: operationID,
            outcome: outcome,
            code: code,
            sanitizedSummary: Self.sanitizeSummary(summary),
            terminalStartupMode: terminalStartupMode,
            finishedAt: finishedAt
        )
    }

    private static func sanitizeSummary(_ value: String) -> String {
        let scalars = value.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        let normalized = String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespacesAndNewlines)
        return String((normalized.isEmpty ? "Operation finished" : normalized).prefix(240))
    }
}
