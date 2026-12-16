import Foundation

enum TerminalProcessDriverSpawnResult: Equatable {
    case spawned(pid: Int32)
    /// The driver cannot prove whether a child was created. Callers must retain
    /// the driver/plan handle and must never retry this operation implicitly.
    case unknown
    /// The driver has positive evidence that no child was created.
    case failed(errno: Int32)
}

enum TerminalProcessGroupProbe: Equatable {
    case present
    case absent
    case failed(errno: Int32)
}

enum TerminalProcessSignalResult: Equatable {
    case sent
    case noSuchProcess
    case failed(errno: Int32)
}

enum TerminalProcessDriverEvent: Equatable {
    case stdoutBytes(Data)
    case stderrBytes(Data)
    case observation(TerminalSupervisionState.Event)
    case cancellationRequested
    case deadlineReached
    case driverFailed(errno: Int32)
}

/// Boundary for a future local process adapter. No implementation is connected
/// to the app, and this protocol is not an execution or authorization surface.
protocol TerminalProcessDriver {
    /// Must revalidate the plan immediately before spawn and establish a
    /// dedicated process group plus descriptor-backed cwd/file actions. Return
    /// failed only when no child is proven; use unknown if creation is ambiguous.
    func spawn(_ plan: TerminalSpawnPlan) -> TerminalProcessDriverSpawnResult

    /// Multiplexes independently draining stdout/stderr readers, direct-child
    /// wait/reap notifications, and cancellation. The argument is an absolute
    /// monotonic deadline in nanoseconds; a nil return means it elapsed without
    /// a driver event.
    func nextEvent(untilMonotonicNanoseconds deadline: UInt64) -> TerminalProcessDriverEvent?

    /// Thread-safe enqueue of a cancellation request for the coordinator's
    /// serialized event loop. Implementations must tolerate concurrent callers.
    func requestCancellation()

    /// On an uncertain terminal result, stop queueing/retaining output but keep
    /// both pipe readers draining to EOF so the child cannot block on full pipes.
    func discardOutputAndContinueDraining()

    /// Probe only the process group created for this operation. A probe after
    /// child reaping is read-only; a reported present group remains uncertain.
    func probeProcessGroup(pid: Int32) -> TerminalProcessGroupProbe

    /// Must serialize the signal against direct-child wait/reap under the same
    /// driver lock. If wait/reap has completed, return noSuchProcess without
    /// calling kill(-pid, signal): the PID/PGID may already have been reused.
    /// Never signal after an observed group-absence result.
    func signalProcessGroup(pid: Int32, signal: Int32) -> TerminalProcessSignalResult
}

/// Deterministic reducer used to validate event ordering without spawning a
/// child or opening pipes. The real driver's concurrent readers must keep
/// draining both streams after the retention budget is exhausted.
struct TerminalSupervisionEventReducer: Equatable {
    enum ReductionError: Error, Equatable {
        case observationRejected(TerminalSupervisionState.TransitionError)
        case outputAfterEOF
        case outputAfterReadFailure
        case outputAfterDrainTimeout
        case orchestrationEventRequiresCoordinator
        case driverFailureRequiresPreservation(Int32)
    }

    private(set) var state = TerminalSupervisionState()
    private(set) var output: TerminalOutputCapture

    init(outputRetentionLimit: Int = TerminalOutputCapture.defaultRetentionLimit) {
        output = TerminalOutputCapture(retentionLimit: outputRetentionLimit)
    }

    mutating func receive(_ event: TerminalProcessDriverEvent) throws {
        switch event {
        case let .stdoutBytes(bytes):
            if state.stdout != .open {
                switch state.stdout {
                case .eof: throw ReductionError.outputAfterEOF
                case .readFailed: throw ReductionError.outputAfterReadFailure
                case .drainTimedOut: throw ReductionError.outputAfterDrainTimeout
                case .open: break
                }
            }
            output.append(bytes, from: .stdout)
        case let .stderrBytes(bytes):
            if state.stderr != .open {
                switch state.stderr {
                case .eof: throw ReductionError.outputAfterEOF
                case .readFailed: throw ReductionError.outputAfterReadFailure
                case .drainTimedOut: throw ReductionError.outputAfterDrainTimeout
                case .open: break
                }
            }
            output.append(bytes, from: .stderr)
        case let .observation(observation):
            do {
                try state.apply(observation)
            } catch let error as TerminalSupervisionState.TransitionError {
                throw ReductionError.observationRejected(error)
            }
        case .cancellationRequested, .deadlineReached:
            throw ReductionError.orchestrationEventRequiresCoordinator
        case let .driverFailed(errno):
            throw ReductionError.driverFailureRequiresPreservation(errno)
        }
    }
}

#if DEBUG
func runTerminalSupervisionDriverChecks() -> String {
    var passed = 0
    var failures: [String] = []
    func check(_ condition: Bool, _ name: String) {
        if condition { passed += 1 } else { failures.append(name) }
    }

    var reducer = TerminalSupervisionEventReducer()
    let events: [TerminalProcessDriverEvent] = [
        .observation(.spawnSucceeded(pid: 1200)),
        .stdoutBytes(Data([1, 2, 3])),
        .stderrBytes(Data([8, 9])),
        .stdoutBytes(Data([4, 5])),
        .observation(.processGroupPresent),
        .observation(.childExited(code: 0)),
        .observation(.stderrEOF),
        .observation(.stdoutEOF),
        .observation(.processGroupAbsent),
        .observation(.cleanupDeferredDescendantLifetimeUnknown)
    ]
    var accepted = true
    for event in events {
        do { try reducer.receive(event) } catch { accepted = false }
    }
    check(accepted, "interleaved driver observations are accepted")
    check(reducer.output.snapshot.stdout == Data([1, 2, 3, 4, 5]),
          "stdout chunks preserve their independent order")
    check(reducer.output.snapshot.stderr == Data([8, 9]),
          "stderr chunks preserve their independent order")
    check(reducer.output.snapshot.totalBytesRead == 7,
          "both streams contribute to total observed bytes")
    check(reducer.state.outcome == .completedWithUnknownDescendantLifetime(exitCode: 0),
          "direct-child success preserves unknown descendant lifetime")

    var bounded = TerminalSupervisionEventReducer(outputRetentionLimit: 3)
    do {
        try bounded.receive(.observation(.spawnSucceeded(pid: 1201)))
        try bounded.receive(.stdoutBytes(Data([1, 2, 3, 4])))
        try bounded.receive(.stderrBytes(Data([5, 6])))
        try bounded.receive(.observation(.stdoutEOF))
        try bounded.receive(.observation(.stderrEOF))
    } catch {
        failures.append("bounded interleaved drain fixture rejected event: \(error)")
    }
    check(bounded.output.snapshot.retainedByteCount == 3,
          "combined retention budget is enforced")
    check(bounded.output.snapshot.totalBytesRead == 6,
          "bytes beyond retention remain counted after continued draining")
    check(bounded.output.snapshot.truncated,
          "bounded output explicitly reports truncation")

    var afterEOF = TerminalSupervisionEventReducer()
    _ = try? afterEOF.receive(.observation(.spawnSucceeded(pid: 1202)))
    _ = try? afterEOF.receive(.observation(.stdoutEOF))
    do {
        try afterEOF.receive(.stdoutBytes(Data([1])))
        check(false, "bytes after stdout EOF are rejected")
    } catch {
        check(error as? TerminalSupervisionEventReducer.ReductionError == .outputAfterEOF,
              "bytes after stdout EOF are rejected")
    }

    var cancellation = TerminalSupervisionEventReducer()
    let cancellationEvents: [TerminalProcessDriverEvent] = [
        .observation(.spawnSucceeded(pid: 1203)),
        .observation(.cancellationRequested),
        .observation(.termSent),
        .observation(.killSent),
        .observation(.childSignaled(signal: SIGKILL)),
        .observation(.stdoutEOF),
        .observation(.stderrEOF),
        .observation(.processGroupAbsent),
        .observation(.cleanupDeferredDescendantLifetimeUnknown)
    ]
    do {
        for event in cancellationEvents { try cancellation.receive(event) }
        check(cancellation.state.outcome == .cancelledWithUnknownDescendantLifetime(signal: SIGKILL),
              "fake cancellation trace reports the direct-child signal with unknown descendant lifetime")
    } catch {
        failures.append("cancellation trace rejected event: \(error)")
    }

    var coordinatorBoundary = TerminalSupervisionEventReducer()
    do {
        try coordinatorBoundary.receive(.deadlineReached)
        check(false, "deadline events require the orchestration coordinator")
    } catch {
        check(error as? TerminalSupervisionEventReducer.ReductionError == .orchestrationEventRequiresCoordinator,
              "deadline events require the orchestration coordinator")
    }
    do {
        try coordinatorBoundary.receive(.driverFailed(errno: EIO))
        check(false, "driver failure requires explicit termination preservation")
    } catch {
        check(error as? TerminalSupervisionEventReducer.ReductionError == .driverFailureRequiresPreservation(EIO),
              "driver failure requires explicit termination preservation")
    }

    var rejected = TerminalSupervisionEventReducer()
    _ = try? rejected.receive(.observation(.spawnSucceeded(pid: 1204)))
    do {
        try rejected.receive(.observation(.processGroupAbsent))
        check(false, "group absence before child reaping is rejected")
    } catch {
        check(error as? TerminalSupervisionEventReducer.ReductionError ==
              .observationRejected(.childNotReaped),
              "group absence before child reaping is rejected")
    }

    return failures.isEmpty
        ? "PASS: \(passed) Terminal supervision driver checks"
        : "FAIL: \(passed) passed; " + failures.joined(separator: "; ")
}
#endif
