import Foundation
import ShermanStCore

/// Retains a started Terminal session and runs supervision only when the
/// post-commit owner asks for its result. The supervisor task is post-commit;
/// the Darwin driver queues only its stdout/stderr drain and child-reap workers
/// during the bounded spawn call so child pipes are drained promptly.
private final class TerminalSupervisionWork: @unchecked Sendable {
    let session: TerminalSupervisionSession
    let coordinator: TerminalSupervisionCoordinator
    let clock: any TerminalMonotonicClock

    init(
        session: TerminalSupervisionSession,
        coordinator: TerminalSupervisionCoordinator,
        clock: any TerminalMonotonicClock
    ) {
        self.session = session
        self.coordinator = coordinator
        self.clock = clock
    }

    func run() -> CanonicalEffectResult {
        let result = coordinator.supervise(session, clock: clock)
        let outcome: OperationOutcome
        let code: OperationResultCode?
        let summary: String
        let exitCode: Int32?

        switch result.state.outcome {
        case let .completedWithUnknownDescendantLifetime(value):
            outcome = .succeeded
            code = nil
            summary = "Terminal process completed; descendant lifetime remains unverified."
            exitCode = value
        case let .commandFailedWithUnknownDescendantLifetime(value):
            outcome = .failed
            code = .processFailed
            summary = "Terminal process exited unsuccessfully; descendant lifetime remains unverified."
            exitCode = value
        case let .completedAfterCancellationRequestWithUnknownDescendantLifetime(value):
            outcome = .partiallyCompleted
            code = .cancelled
            summary = "Terminal process completed after cancellation was requested; descendant lifetime remains unverified."
            exitCode = value
        case .cancelledWithUnknownDescendantLifetime:
            outcome = .cancelled
            code = .cancelled
            summary = "Terminal process was cancelled; descendant lifetime remains unverified."
            exitCode = nil
        case .spawnFailed:
            outcome = .failed
            code = .processFailed
            summary = "Terminal process did not start."
            exitCode = nil
        case .incomplete, .terminationUnknown:
            outcome = .partiallyCompleted
            code = .internalFailure
            summary = "Terminal supervision ended with incomplete process evidence."
            exitCode = nil
        case .awaitingSpawn, .running, .awaitingObservation, .awaitingCleanup:
            outcome = .partiallyCompleted
            code = .internalFailure
            summary = "Terminal supervision returned before a terminal process disposition."
            exitCode = nil
        }

        return CanonicalEffectResult(
            outcome: outcome,
            code: code,
            sanitizedSummary: summary,
            exitCode: exitCode,
            outputTruncated: result.output.truncated
        )
    }
}

/// One-shot, concurrency-safe execution handle. Cancellation is synchronous;
/// result() starts the long-running supervisor outside CanonicalCommitAuthority.
private final class CanonicalTerminalExecutionHandle: CanonicalEffectExecutionHandle, @unchecked Sendable {
    private let work: TerminalSupervisionWork
    private let lock = NSLock()
    private var task: Task<CanonicalEffectResult, Never>?

    init(work: TerminalSupervisionWork) {
        self.work = work
    }

    func requestCancellation() {
        work.session.driver.requestCancellation()
    }

    private func taskForResult() -> Task<CanonicalEffectResult, Never> {
        lock.lock()
        defer { lock.unlock() }
        if let task { return task }
        let work = self.work
        let created = Task.detached { work.run() }
        task = created
        return created
    }

    func result() async -> CanonicalEffectResult {
        await taskForResult().value
    }
}

/// Dormant typed Terminal adapter. It is intentionally not installed in app
/// composition; the shared authority still uses its rejecting default starter.
final class CanonicalTerminalEffectStarter: CanonicalEffectStarter, @unchecked Sendable {
    private let driver: any TerminalProcessDriver
    private let coordinator: TerminalSupervisionCoordinator
    private let clock: any TerminalMonotonicClock

    init(
        driver: any TerminalProcessDriver,
        coordinator: TerminalSupervisionCoordinator,
        clock: any TerminalMonotonicClock
    ) {
        self.driver = driver
        self.coordinator = coordinator
        self.clock = clock
    }

    func start(_ effect: CanonicalCommitEffect) -> CanonicalEffectStartResult {
        guard effect.kind == .terminalSpawn,
              let plan = effect.plan as? CanonicalTerminalEffectPlan,
              plan.operationID == effect.operationID,
              plan.intentFingerprint == effect.intentFingerprint,
              plan.root == effect.root,
              plan.planFingerprint == effect.plan.planFingerprint else {
            return .definitelyNotStarted(code: "unsupported-or-mismatched-terminal-plan")
        }

        switch coordinator.start(operationID: effect.operationID, plan: plan.spawnPlan, driver: driver) {
        case let .started(session):
            let work = TerminalSupervisionWork(session: session, coordinator: coordinator, clock: clock)
            return .started(CanonicalTerminalExecutionHandle(work: work))
        case .definitelyNotStarted:
            return .definitelyNotStarted(code: "terminal-spawn-rejected")
        case let .unknown(session, _):
            let work = TerminalSupervisionWork(session: session, coordinator: coordinator, clock: clock)
            return .unknownDisposition(
                code: "terminal-spawn-disposition-unknown",
                handle: CanonicalTerminalExecutionHandle(work: work)
            )
        }
    }
}
