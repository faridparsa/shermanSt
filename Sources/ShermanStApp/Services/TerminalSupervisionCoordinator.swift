import Darwin
import Foundation

/// Supplies absolute monotonic time. Production uses
/// SystemTerminalMonotonicClock; tests inject a deterministic clock.
protocol TerminalMonotonicClock {
    var nowNanoseconds: UInt64 { get }
}

/// Production time source for future supervision. mach_continuous_time is
/// monotonic and advances across system sleep; no wall-clock adjustments apply.
enum TerminalMonotonicTime {
    /// Converts mach ticks without floating-point rounding. Saturates only if
    /// the mathematically correct nanosecond value cannot fit in UInt64.
    static func nanoseconds(ticks: UInt64, numerator: UInt64, denominator: UInt64) -> UInt64 {
        guard numerator > 0, denominator > 0 else { return UInt64.max }
        let product = ticks.multipliedFullWidth(by: numerator)
        guard product.high < denominator else { return UInt64.max }
        return denominator.dividingFullWidth(product).quotient
    }
}

struct SystemTerminalMonotonicClock: TerminalMonotonicClock {
    enum ClockError: Error, Equatable {
        case timebaseUnavailable(Int32)
    }

    private let numerator: UInt64
    private let denominator: UInt64

    init() throws {
        var timebase = mach_timebase_info_data_t()
        let result = mach_timebase_info(&timebase)
        guard result == KERN_SUCCESS,
              timebase.numer > 0,
              timebase.denom > 0 else {
            throw ClockError.timebaseUnavailable(result)
        }
        numerator = UInt64(timebase.numer)
        denominator = UInt64(timebase.denom)
    }

    var nowNanoseconds: UInt64 {
        TerminalMonotonicTime.nanoseconds(
            ticks: mach_continuous_time(),
            numerator: numerator,
            denominator: denominator
        )
    }
}

struct TerminalSupervisionTiming: Equatable {
    let executionTimeoutNanoseconds: UInt64
    let terminationGraceNanoseconds: UInt64
    let streamDrainTimeoutNanoseconds: UInt64
    let processGroupDrainTimeoutNanoseconds: UInt64
}

struct TerminalSupervisionResult: Equatable {
    let state: TerminalSupervisionState
    let output: TerminalOutputCapture.Snapshot
    let temporaryDirectory: TerminalTemporaryDirectory.CleanupResult
}

/// Typed handle returned immediately after a child is created. It retains the
/// exact spawn plan and driver until supervision reaches a terminal disposition.
struct TerminalSupervisionSession: @unchecked Sendable {
    let operationID: String
    let plan: TerminalSpawnPlan
    let driver: TerminalProcessDriver
    let reducer: TerminalSupervisionEventReducer
}

enum TerminalSupervisionStartResult {
    case started(TerminalSupervisionSession)
    case definitelyNotStarted(TerminalSupervisionResult)
    case unknown(TerminalSupervisionSession, TerminalSupervisionResult)
}

/// Synchronous orchestration over an injected driver and monotonic clock.
/// This is deliberately not installed in app composition and has no concrete
/// process driver. It retains the plan for the entire run and never infers
/// group absence from a signal return code.
struct TerminalSupervisionCoordinator {
    private let timing: TerminalSupervisionTiming

    init(timing: TerminalSupervisionTiming) {
        self.timing = timing
    }

    /// Test/convenience wrapper. Production commit must call start(), return
    /// the session, then schedule supervise() outside the authority lock.
    func run(
        plan: TerminalSpawnPlan,
        driver: TerminalProcessDriver,
        clock: TerminalMonotonicClock
    ) -> TerminalSupervisionResult {
        switch start(operationID: "terminal-supervision-run", plan: plan, driver: driver) {
        case let .definitelyNotStarted(result):
            return result
        case let .unknown(_, result):
            return result
        case let .started(session):
            return supervise(session, clock: clock)
        }
    }

    /// Bounded synchronous start phase for the canonical commit adapter. It
    /// returns as soon as spawn is resolved; it never waits for child lifetime.
    func start(
        operationID: String,
        plan: TerminalSpawnPlan,
        driver: TerminalProcessDriver
    ) -> TerminalSupervisionStartResult {
        var reducer = TerminalSupervisionEventReducer()
        plan.markSpawnAttempted()
        switch driver.spawn(plan) {
        case .unknown:
            driver.discardOutputAndContinueDraining()
            let disposition = plan.preserveTemporaryDirectoryAfterUncertainTermination()
            let session = TerminalSupervisionSession(
                operationID: operationID, plan: plan, driver: driver, reducer: reducer
            )
            return .unknown(session, TerminalSupervisionResult(
                state: reducer.state,
                output: reducer.output.snapshot,
                temporaryDirectory: disposition
            ))
        case let .failed(code):
            try? reducer.receive(.observation(.spawnFailed(errno: code)))
            let disposition = plan.cleanupUnusedTemporaryDirectoryAfterSpawnFailure()
            return .definitelyNotStarted(TerminalSupervisionResult(
                state: reducer.state,
                output: reducer.output.snapshot,
                temporaryDirectory: disposition
            ))
        case let .spawned(pid):
            plan.markChildCreated()
            do {
                try reducer.receive(.observation(.spawnSucceeded(pid: pid)))
            } catch {
                // A child may already exist. Keep draining and preserve all
                // process/temporary-directory evidence; never report non-start.
                driver.discardOutputAndContinueDraining()
                let disposition = plan.preserveTemporaryDirectoryAfterUncertainTermination()
                let session = TerminalSupervisionSession(
                    operationID: operationID, plan: plan, driver: driver, reducer: reducer
                )
                return .unknown(session, TerminalSupervisionResult(
                    state: reducer.state,
                    output: reducer.output.snapshot,
                    temporaryDirectory: disposition
                ))
            }
            return .started(TerminalSupervisionSession(
                operationID: operationID,
                plan: plan,
                driver: driver,
                reducer: reducer
            ))
        }
    }

    /// Long-running phase. This may block for the full child lifetime and must
    /// never be invoked while CanonicalCommitAuthority holds its state lock.
    func supervise(
        _ session: TerminalSupervisionSession,
        clock: TerminalMonotonicClock
    ) -> TerminalSupervisionResult {
        let plan = session.plan
        let driver = session.driver
        var reducer = session.reducer
        var temporaryDisposition: TerminalTemporaryDirectory.CleanupResult = .deferredTerminationUnknown
        let executionDeadline = Self.adding(clock.nowNanoseconds, timing.executionTimeoutNanoseconds)
        var terminationDeadline: UInt64?
        var streamDeadline: UInt64?
        var groupDeadline: UInt64?
        var childReapObservationDeadline: UInt64?
        var pendingGroupAbsence = false
        var didRequestCancellation = false

        while true {
            // Process-group absence is terminal for this PID/PGID. Never probe
            // or signal it again after this observation.
            if reducer.state.processGroup == .absent {
                groupDeadline = nil
            }

            if reducer.state.child.isReaped {
                childReapObservationDeadline = nil
                if pendingGroupAbsence && reducer.state.processGroup != .absent {
                    do {
                        try reducer.receive(.observation(.processGroupAbsent))
                    } catch {
                        return preserve(plan: plan, driver: driver, reducer: reducer)
                    }
                    pendingGroupAbsence = false
                }

                if reducer.state.stdout == .open || reducer.state.stderr == .open {
                    if streamDeadline == nil {
                        streamDeadline = Self.adding(
                            clock.nowNanoseconds,
                            timing.streamDrainTimeoutNanoseconds
                        )
                    }
                }

                if reducer.state.processGroup == .unobserved {
                    switch driver.probeProcessGroup(pid: reducer.state.processID!) {
                    case .present:
                        if !record(.processGroupPresent, in: &reducer) {
                            return preserve(plan: plan, driver: driver, reducer: reducer)
                        }
                        groupDeadline = Self.adding(
                            clock.nowNanoseconds,
                            timing.processGroupDrainTimeoutNanoseconds
                        )
                    case .absent:
                        if !record(.processGroupAbsent, in: &reducer) {
                            return preserve(plan: plan, driver: driver, reducer: reducer)
                        }
                    case let .failed(code):
                        _ = record(.processGroupProbeFailed(errno: code), in: &reducer)
                        return preserve(plan: plan, driver: driver, reducer: reducer)
                    }
                } else if reducer.state.processGroup == .present && groupDeadline == nil {
                    groupDeadline = Self.adding(
                        clock.nowNanoseconds,
                        timing.processGroupDrainTimeoutNanoseconds
                    )
                }
            }

            // ESRCH/group absence can race ahead of waitpid publication when
            // cancellation is queued just before the wait observer acquires its
            // lock. Give the independent child observer a bounded opportunity
            // to publish reaping; do not misclassify this ordinary ordering as
            // an unrecoverable termination failure, and never probe the group
            // again after the driver has observed it absent.
            if pendingGroupAbsence && reducer.state.child == .running {
                if childReapObservationDeadline == nil {
                    childReapObservationDeadline = Self.adding(
                        clock.nowNanoseconds,
                        timing.terminationGraceNanoseconds
                    )
                }
                if let deadline = childReapObservationDeadline,
                   clock.nowNanoseconds >= deadline {
                    return preserve(plan: plan, driver: driver, reducer: reducer)
                }
            }

            if reducer.state.hasCompleteTrackedProcessEvidence {
                // Process-group absence plus pipe EOF still cannot account for
                // a setsid() descendant that closed its inherited descriptors.
                // Preserve TMPDIR for every arbitrary shell command until a
                // trustworthy descendant-lifetime mechanism exists.
                temporaryDisposition = plan.deferTemporaryDirectoryForUnknownDescendantLifetime()
                switch temporaryDisposition {
                case .deferredDescendantLifetimeUnknown:
                    _ = record(.cleanupDeferredDescendantLifetimeUnknown, in: &reducer)
                case .removed:
                    _ = record(.cleanupRemoved, in: &reducer)
                case .alreadyAbsent:
                    _ = record(.cleanupAlreadyAbsent, in: &reducer)
                case .deferredNonEmpty:
                    _ = record(.cleanupDeferredNonEmpty, in: &reducer)
                case .deferredTerminationUnknown:
                    _ = record(.cleanupPreservedTerminationUnknown, in: &reducer)
                case let .failed(code):
                    _ = record(.cleanupFailed(errno: code), in: &reducer)
                }
                return TerminalSupervisionResult(
                    state: reducer.state,
                    output: reducer.output.snapshot,
                    temporaryDirectory: temporaryDisposition
                )
            }

            if Self.requiresPreservation(reducer.state) {
                let groupDrainStillPending: Bool
                if case .incomplete(reason: .processGroupStillPresent) = reducer.state.outcome,
                   let deadline = groupDeadline,
                   clock.nowNanoseconds <= deadline {
                    groupDrainStillPending = true
                } else {
                    groupDrainStillPending = false
                }

                let cancellationWindowStillPending =
                    reducer.state.child == .running &&
                    didRequestCancellation &&
                    ((terminationDeadline.map { clock.nowNanoseconds <= $0 } ?? false) ||
                     (groupDeadline.map { clock.nowNanoseconds <= $0 } ?? false) ||
                     (childReapObservationDeadline.map { clock.nowNanoseconds <= $0 } ?? false))

                let otherStreamStillDraining =
                    reducer.state.child.isReaped &&
                    streamDeadline.map { clock.nowNanoseconds <= $0 } == true &&
                    (reducer.state.stdout == .open || reducer.state.stderr == .open) &&
                    (isReadFailure(reducer.state.stdout) || isReadFailure(reducer.state.stderr))

                if !groupDrainStillPending &&
                   !cancellationWindowStillPending &&
                   !otherStreamStillDraining {
                    // A stream-read failure can trigger best-effort cancellation while
                    // the child is still running. A wait failure cannot safely
                    // signal a PID whose reaping status is unknown.
                    if reducer.state.child == .running &&
                       !didRequestCancellation &&
                       reducer.state.processID != nil {
                        guard beginCancellation(
                            pid: reducer.state.processID!,
                            driver: driver,
                            clock: clock,
                            reducer: &reducer,
                            terminationDeadline: &terminationDeadline,
                            pendingGroupAbsence: &pendingGroupAbsence
                        ) else {
                            return preserve(plan: plan, driver: driver, reducer: reducer)
                        }
                        didRequestCancellation = true
                        continue
                    }
                    return preserve(plan: plan, driver: driver, reducer: reducer)
                }
            }

            if reducer.state.child == .running,
               !didRequestCancellation,
               clock.nowNanoseconds >= executionDeadline {
                if beginCancellation(pid: reducer.state.processID!, driver: driver,
                                     clock: clock, reducer: &reducer,
                                     terminationDeadline: &terminationDeadline,
                                     pendingGroupAbsence: &pendingGroupAbsence) {
                    didRequestCancellation = true
                } else {
                    return preserve(plan: plan, driver: driver, reducer: reducer)
                }
                continue
            }

            if let deadline = terminationDeadline,
               clock.nowNanoseconds >= deadline {
                guard escalateToKill(pid: reducer.state.processID!, driver: driver,
                                     clock: clock, reducer: &reducer,
                                     terminationDeadline: &terminationDeadline,
                                     groupDeadline: &groupDeadline,
                                     pendingGroupAbsence: &pendingGroupAbsence) else {
                    return preserve(plan: plan, driver: driver, reducer: reducer)
                }
                terminationDeadline = nil
                continue
            }

            if let deadline = groupDeadline,
               clock.nowNanoseconds >= deadline {
                switch driver.probeProcessGroup(pid: reducer.state.processID!) {
                case .absent:
                    if reducer.state.child.isReaped {
                        _ = record(.processGroupAbsent, in: &reducer)
                        groupDeadline = nil
                        continue
                    }
                    pendingGroupAbsence = true
                    return preserve(plan: plan, driver: driver, reducer: reducer)
                case .present:
                    if reducer.state.processGroup == .unobserved {
                        _ = record(.processGroupPresent, in: &reducer)
                    }
                    return preserve(plan: plan, driver: driver, reducer: reducer)
                case let .failed(code):
                    _ = record(.processGroupProbeFailed(errno: code), in: &reducer)
                    return preserve(plan: plan, driver: driver, reducer: reducer)
                }
            }

            if let deadline = streamDeadline,
               clock.nowNanoseconds >= deadline {
                if reducer.state.stdout == .open {
                    _ = record(.stdoutDrainTimedOut, in: &reducer)
                }
                if reducer.state.stderr == .open {
                    _ = record(.stderrDrainTimedOut, in: &reducer)
                }
                return preserve(plan: plan, driver: driver, reducer: reducer)
            }

            let nextDeadline = Self.minimum([
                reducer.state.child == .running && !didRequestCancellation ? executionDeadline : nil,
                terminationDeadline,
                streamDeadline,
                groupDeadline,
                childReapObservationDeadline
            ])
            guard let deadline = nextDeadline else {
                return preserve(plan: plan, driver: driver, reducer: reducer)
            }

            guard let event = driver.nextEvent(untilMonotonicNanoseconds: deadline) else {
                guard clock.nowNanoseconds >= deadline else {
                    return preserve(plan: plan, driver: driver, reducer: reducer)
                }
                continue
            }

            switch event {
            case .cancellationRequested:
                // A cancellation arriving after normal child exit is a race,
                // not a reason to signal a possibly reused process-group ID.
                guard reducer.state.child == .running else {
                    continue
                }
                guard !didRequestCancellation else { continue }
                guard beginCancellation(pid: reducer.state.processID!, driver: driver,
                                        clock: clock, reducer: &reducer,
                                        terminationDeadline: &terminationDeadline,
                                        pendingGroupAbsence: &pendingGroupAbsence) else {
                    return preserve(plan: plan, driver: driver, reducer: reducer)
                }
                didRequestCancellation = true
            case .deadlineReached:
                if reducer.state.child == .running && !didRequestCancellation {
                    guard beginCancellation(pid: reducer.state.processID!, driver: driver,
                                            clock: clock, reducer: &reducer,
                                            terminationDeadline: &terminationDeadline,
                                            pendingGroupAbsence: &pendingGroupAbsence) else {
                        return preserve(plan: plan, driver: driver, reducer: reducer)
                    }
                    didRequestCancellation = true
                }
            case let .driverFailed(code):
                _ = code
                return preserve(plan: plan, driver: driver, reducer: reducer)
            default:
                do {
                    try reducer.receive(event)
                } catch {
                    return preserve(plan: plan, driver: driver, reducer: reducer)
                }
                if reducer.state.child.isReaped {
                    if let deadline = streamDeadline, clock.nowNanoseconds > deadline {
                        return preserve(plan: plan, driver: driver, reducer: reducer)
                    }
                }
                if case .present = reducer.state.processGroup,
                   reducer.state.child.isReaped,
                   groupDeadline == nil {
                    groupDeadline = Self.adding(
                        clock.nowNanoseconds,
                        timing.processGroupDrainTimeoutNanoseconds
                    )
                }
            }
        }
    }

    private func beginCancellation(
        pid: Int32,
        driver: TerminalProcessDriver,
        clock: TerminalMonotonicClock,
        reducer: inout TerminalSupervisionEventReducer,
        terminationDeadline: inout UInt64?,
        pendingGroupAbsence: inout Bool
    ) -> Bool {
        // The driver must serialize this signal with wait/reap and reject it
        // once the direct child has been reaped.
        guard reducer.state.child == .running else { return false }
        guard record(.cancellationRequested, in: &reducer) else { return false }
        switch driver.signalProcessGroup(pid: pid, signal: SIGTERM) {
        case .sent:
            guard record(.termSent, in: &reducer) else { return false }
            terminationDeadline = Self.adding(
                clock.nowNanoseconds,
                timing.terminationGraceNanoseconds
            )
            return true
        case .noSuchProcess:
            return resolveSignalRace(pid: pid, errno: ESRCH, driver: driver,
                                      reducer: &reducer,
                                      pendingGroupAbsence: &pendingGroupAbsence)
        case let .failed(code):
            return resolveSignalRace(pid: pid, errno: code, driver: driver,
                                      reducer: &reducer,
                                      pendingGroupAbsence: &pendingGroupAbsence)
        }
    }

    private func escalateToKill(
        pid: Int32,
        driver: TerminalProcessDriver,
        clock: TerminalMonotonicClock,
        reducer: inout TerminalSupervisionEventReducer,
        terminationDeadline: inout UInt64?,
        groupDeadline: inout UInt64?,
        pendingGroupAbsence: inout Bool
    ) -> Bool {
        // A reaped child's PID may already identify an unrelated process group.
        guard reducer.state.child == .running else { return false }
        switch driver.probeProcessGroup(pid: pid) {
        case .absent:
            if reducer.state.child.isReaped {
                return record(.processGroupAbsent, in: &reducer)
            }
            pendingGroupAbsence = true
            return true
        case .failed(let code):
            _ = record(.processGroupProbeFailed(errno: code), in: &reducer)
            return false
        case .present:
            if reducer.state.processGroup == .unobserved {
                guard record(.processGroupPresent, in: &reducer) else { return false }
            }
        }

        switch driver.signalProcessGroup(pid: pid, signal: SIGKILL) {
        case .sent:
            guard record(.killSent, in: &reducer) else { return false }
            groupDeadline = Self.adding(
                clock.nowNanoseconds,
                timing.processGroupDrainTimeoutNanoseconds
            )
            terminationDeadline = nil
            return true
        case .noSuchProcess:
            let resolved = resolveSignalRace(pid: pid, errno: ESRCH, driver: driver,
                                              reducer: &reducer,
                                              pendingGroupAbsence: &pendingGroupAbsence)
            terminationDeadline = nil
            return resolved
        case let .failed(code):
            let resolved = resolveSignalRace(pid: pid, errno: code, driver: driver,
                                              reducer: &reducer,
                                              pendingGroupAbsence: &pendingGroupAbsence)
            terminationDeadline = nil
            return resolved
        }
    }

    private func resolveSignalRace(
        pid: Int32,
        errno: Int32,
        driver: TerminalProcessDriver,
        reducer: inout TerminalSupervisionEventReducer,
        pendingGroupAbsence: inout Bool
    ) -> Bool {
        switch driver.probeProcessGroup(pid: pid) {
        case .absent:
            if reducer.state.child.isReaped {
                return record(.processGroupAbsent, in: &reducer)
            }
            pendingGroupAbsence = true
            // The group is terminal, but direct-child reaping is still an
            // independent observation. The main loop waits only for its
            // bounded publication window; it never probes or signals again.
            return true
        case .present:
            _ = record(.processGroupPresent, in: &reducer)
            _ = errno
            return false
        case .failed(let probeError):
            _ = record(.processGroupProbeFailed(errno: probeError), in: &reducer)
            return false
        }
    }

    private func preserve(
        plan: TerminalSpawnPlan,
        driver: TerminalProcessDriver,
        reducer: TerminalSupervisionEventReducer
    ) -> TerminalSupervisionResult {
        driver.discardOutputAndContinueDraining()
        let disposition = plan.preserveTemporaryDirectoryAfterUncertainTermination()
        var finalReducer = reducer
        if finalReducer.state.processID != nil {
            _ = record(.cleanupPreservedTerminationUnknown, in: &finalReducer)
        }
        return TerminalSupervisionResult(
            state: finalReducer.state,
            output: finalReducer.output.snapshot,
            temporaryDirectory: disposition
        )
    }

    private func record(
        _ event: TerminalSupervisionState.Event,
        in reducer: inout TerminalSupervisionEventReducer
    ) -> Bool {
        do {
            try reducer.receive(.observation(event))
            return true
        } catch {
            return false
        }
    }

    private static func requiresPreservation(_ state: TerminalSupervisionState) -> Bool {
        switch state.outcome {
        case .incomplete, .terminationUnknown: true
        default: false
        }
    }

    private func isReadFailure(_ stream: TerminalSupervisionState.Stream) -> Bool {
        if case .readFailed = stream { return true }
        return false
    }

    private static func adding(_ lhs: UInt64, _ rhs: UInt64) -> UInt64 {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? UInt64.max : sum
    }

    private static func minimum(_ values: [UInt64?]) -> UInt64? {
        values.compactMap { $0 }.min()
    }
}
