import Foundation

/// Pure observation ledger for a future Terminal process supervisor.
/// It records what the supervisor has actually observed; it does not signal,
/// spawn, wait, drain pipes, authorize commands, or infer escaped descendants.
struct TerminalSupervisionState: Equatable, Sendable {
    enum Child: Equatable, Sendable {
        case notSpawned
        case running
        case exited(Int32)
        case signaled(Int32)
        case waitFailed(Int32)

        var isReaped: Bool {
            switch self {
            case .exited, .signaled: true
            case .notSpawned, .running, .waitFailed: false
            }
        }
    }

    enum Stream: Equatable, Sendable {
        case open
        case eof
        case readFailed(Int32)
        case drainTimedOut

        var isTerminal: Bool {
            switch self {
            case .eof, .readFailed, .drainTimedOut: true
            case .open: false
            }
        }
    }

    enum ProcessGroup: Equatable, Sendable {
        case unobserved
        case present
        case absent
        case probeFailed(Int32)
    }

    enum Escalation: Equatable, Sendable {
        case none
        case cancellationRequested
        case termSent
        case killSent
    }

    enum Cleanup: Equatable, Sendable {
        case pending
        case removed
        case alreadyAbsent
        case deferredNonEmpty
        case deferredDescendantLifetimeUnknown
        case preservedTerminationUnknown
        case failed(Int32)
    }

    enum Outcome: Equatable, Sendable {
        case awaitingSpawn
        case spawnFailed(Int32)
        case running
        case awaitingObservation
        case awaitingCleanup
        case completedWithUnknownDescendantLifetime(exitCode: Int32)
        case commandFailedWithUnknownDescendantLifetime(exitCode: Int32)
        case completedAfterCancellationRequestWithUnknownDescendantLifetime(exitCode: Int32)
        case cancelledWithUnknownDescendantLifetime(signal: Int32)
        case incomplete(reason: IncompleteReason)
        case terminationUnknown
    }

    enum IncompleteReason: Equatable, Sendable {
        case childWaitFailed(Int32)
        case stdoutReadFailed(Int32)
        case stderrReadFailed(Int32)
        case stdoutDrainTimedOut
        case stderrDrainTimedOut
        case processGroupProbeFailed(Int32)
        case processGroupStillPresent
        case cleanupFailed(Int32)
    }

    enum Event: Equatable, Sendable {
        case spawnSucceeded(pid: Int32)
        case spawnFailed(errno: Int32)
        case childExited(code: Int32)
        case childSignaled(signal: Int32)
        case childWaitFailed(errno: Int32)
        case stdoutEOF
        case stderrEOF
        case stdoutReadFailed(errno: Int32)
        case stderrReadFailed(errno: Int32)
        case stdoutDrainTimedOut
        case stderrDrainTimedOut
        case processGroupPresent
        case processGroupAbsent
        case processGroupProbeFailed(errno: Int32)
        case cancellationRequested
        case termSent
        case killSent
        case cleanupRemoved
        case cleanupAlreadyAbsent
        case cleanupDeferredNonEmpty
        case cleanupDeferredDescendantLifetimeUnknown
        case cleanupPreservedTerminationUnknown
        case cleanupFailed(errno: Int32)
    }

    private(set) var processID: Int32?
    private(set) var child: Child = .notSpawned
    private(set) var stdout: Stream = .open
    private(set) var stderr: Stream = .open
    private(set) var processGroup: ProcessGroup = .unobserved
    private(set) var escalation: Escalation = .none
    private(set) var cleanup: Cleanup = .pending
    private(set) var spawnFailure: Int32?

    enum TransitionError: Error, Equatable {
        case spawnAlreadyResolved
        case childNotRunning
        case streamAlreadyResolved
        case processNotSpawned
        case invalidProcessID
        case processGroupAlreadyAbsent
        case childNotReaped
        case cancellationNotRequested
        case termNotSent
        case cleanupBeforeSafeDisposition
        case cleanupAfterChildCreated
        case cleanupAlreadyResolved
    }

    mutating func apply(_ event: Event) throws {
        switch event {
        case let .spawnSucceeded(pid):
            guard child == .notSpawned, spawnFailure == nil else { throw TransitionError.spawnAlreadyResolved }
            guard pid > 0 else { throw TransitionError.invalidProcessID }
            processID = pid
            child = .running
        case let .spawnFailed(code):
            guard child == .notSpawned, spawnFailure == nil else { throw TransitionError.spawnAlreadyResolved }
            spawnFailure = code
        case let .childExited(code):
            guard child == .running else { throw TransitionError.childNotRunning }
            child = .exited(code)
        case let .childSignaled(signal):
            guard child == .running else { throw TransitionError.childNotRunning }
            child = .signaled(signal)
        case let .childWaitFailed(code):
            guard child == .running else { throw TransitionError.childNotRunning }
            child = .waitFailed(code)
        case .stdoutEOF:
            guard stdout == .open else { throw TransitionError.streamAlreadyResolved }
            stdout = .eof
        case .stderrEOF:
            guard stderr == .open else { throw TransitionError.streamAlreadyResolved }
            stderr = .eof
        case let .stdoutReadFailed(code):
            guard stdout == .open else { throw TransitionError.streamAlreadyResolved }
            stdout = .readFailed(code)
        case let .stderrReadFailed(code):
            guard stderr == .open else { throw TransitionError.streamAlreadyResolved }
            stderr = .readFailed(code)
        case .stdoutDrainTimedOut:
            guard stdout == .open else { throw TransitionError.streamAlreadyResolved }
            stdout = .drainTimedOut
        case .stderrDrainTimedOut:
            guard stderr == .open else { throw TransitionError.streamAlreadyResolved }
            stderr = .drainTimedOut
        case .processGroupPresent:
            guard processID != nil else { throw TransitionError.processNotSpawned }
            guard processGroup != .absent else { throw TransitionError.processGroupAlreadyAbsent }
            processGroup = .present
        case .processGroupAbsent:
            guard processID != nil else { throw TransitionError.processNotSpawned }
            guard child.isReaped else { throw TransitionError.childNotReaped }
            guard processGroup != .absent else { throw TransitionError.processGroupAlreadyAbsent }
            processGroup = .absent
        case let .processGroupProbeFailed(code):
            guard processID != nil else { throw TransitionError.processNotSpawned }
            guard processGroup != .absent else { throw TransitionError.processGroupAlreadyAbsent }
            processGroup = .probeFailed(code)
        case .cancellationRequested:
            guard processID != nil, escalation == .none,
                  !child.isReaped || processGroup == .present else {
                throw TransitionError.cancellationNotRequested
            }
            escalation = .cancellationRequested
        case .termSent:
            guard escalation == .cancellationRequested else { throw TransitionError.cancellationNotRequested }
            guard processGroup != .absent else { throw TransitionError.processGroupAlreadyAbsent }
            escalation = .termSent
        case .killSent:
            guard escalation == .termSent else { throw TransitionError.termNotSent }
            guard processGroup != .absent else { throw TransitionError.processGroupAlreadyAbsent }
            escalation = .killSent
        case .cleanupRemoved:
            try recordCleanup(.removed)
        case .cleanupAlreadyAbsent:
            try recordCleanup(.alreadyAbsent)
        case .cleanupDeferredNonEmpty:
            try recordCleanup(.deferredNonEmpty)
        case .cleanupDeferredDescendantLifetimeUnknown:
            try recordCleanup(.deferredDescendantLifetimeUnknown)
        case .cleanupPreservedTerminationUnknown:
            guard processID != nil, cleanup == .pending else { throw TransitionError.cleanupAlreadyResolved }
            cleanup = .preservedTerminationUnknown
        case let .cleanupFailed(code):
            try recordCleanup(.failed(code))
        }
    }

    var hasCompleteTrackedProcessEvidence: Bool {
        child.isReaped && stdout == .eof && stderr == .eof && processGroup == .absent
    }

    var outcome: Outcome {
        if let spawnFailure { return .spawnFailed(spawnFailure) }
        guard processID != nil else { return .awaitingSpawn }
        if cleanup == .preservedTerminationUnknown { return .terminationUnknown }
        if case let .waitFailed(code) = child { return .incomplete(reason: .childWaitFailed(code)) }
        if case let .readFailed(code) = stdout { return .incomplete(reason: .stdoutReadFailed(code)) }
        if case let .readFailed(code) = stderr { return .incomplete(reason: .stderrReadFailed(code)) }
        if stdout == .drainTimedOut { return .incomplete(reason: .stdoutDrainTimedOut) }
        if stderr == .drainTimedOut { return .incomplete(reason: .stderrDrainTimedOut) }
        if case let .probeFailed(code) = processGroup { return .incomplete(reason: .processGroupProbeFailed(code)) }
        if processGroup == .present, child.isReaped { return .incomplete(reason: .processGroupStillPresent) }
        if case let .failed(code) = cleanup { return .incomplete(reason: .cleanupFailed(code)) }
        guard hasCompleteTrackedProcessEvidence else {
            return child.isReaped ? .awaitingObservation : .running
        }
        switch cleanup {
        case .pending: return .awaitingCleanup
        case .deferredDescendantLifetimeUnknown:
            switch child {
            case let .exited(code):
                if escalation != .none {
                    return .completedAfterCancellationRequestWithUnknownDescendantLifetime(exitCode: code)
                }
                return code == 0
                    ? .completedWithUnknownDescendantLifetime(exitCode: code)
                    : .commandFailedWithUnknownDescendantLifetime(exitCode: code)
            case let .signaled(signal):
                return .cancelledWithUnknownDescendantLifetime(signal: signal)
            default: return .awaitingCleanup
            }
        case .deferredNonEmpty, .removed, .alreadyAbsent:
            // These values are valid only before a child exists. If a future
            // caller corrupts that invariant, never report ordinary success.
            return .terminationUnknown
        case .preservedTerminationUnknown: return .terminationUnknown
        case let .failed(code): return .incomplete(reason: .cleanupFailed(code))
        }
    }

    private mutating func recordCleanup(_ disposition: Cleanup) throws {
        guard cleanup == .pending else { throw TransitionError.cleanupAlreadyResolved }
        switch disposition {
        case .pending:
            throw TransitionError.cleanupAlreadyResolved
        case .removed, .alreadyAbsent, .deferredNonEmpty, .failed:
            // These dispositions require no child to have been created. Once
            // spawn succeeds, the process may have escaped every tracked signal
            // and pipe observation; no ordinary cleanup result is admissible.
            guard processID == nil else { throw TransitionError.cleanupAfterChildCreated }
        case .deferredDescendantLifetimeUnknown:
            guard processID != nil else { throw TransitionError.processNotSpawned }
            guard hasCompleteTrackedProcessEvidence else { throw TransitionError.cleanupBeforeSafeDisposition }
        case .preservedTerminationUnknown:
            guard processID != nil else { throw TransitionError.processNotSpawned }
        }
        cleanup = disposition
    }
}

#if DEBUG
func runTerminalSupervisionStateChecks() -> String {
    var passed = 0
    var failures: [String] = []
    func check(_ condition: Bool, _ name: String) {
        if condition { passed += 1 } else { failures.append(name) }
    }
    func apply(_ event: TerminalSupervisionState.Event, to state: inout TerminalSupervisionState) -> Bool {
        do { try state.apply(event); return true } catch { return false }
    }

    var state = TerminalSupervisionState()
    check(state.outcome == .awaitingSpawn, "initial state awaits spawn")
    check(apply(.spawnSucceeded(pid: 412), to: &state), "spawn success is recorded")
    check(state.processID == 412 && state.child == .running, "spawn binds PID and running child")
    check(!apply(.spawnSucceeded(pid: 413), to: &state), "duplicate spawn is rejected")
    var zeroPID = TerminalSupervisionState()
    check(!apply(.spawnSucceeded(pid: 0), to: &zeroPID), "zero PID cannot represent a spawned child")
    check(zeroPID.processID == nil && zeroPID.child == .notSpawned, "invalid zero PID leaves spawn state untouched")
    var negativePID = TerminalSupervisionState()
    check(!apply(.spawnSucceeded(pid: -1), to: &negativePID), "negative PID cannot represent a spawned child")
    check(apply(.processGroupPresent, to: &state), "process group presence is recorded")
    check(apply(.childExited(code: 0), to: &state), "direct child exit is recorded")
    check(state.outcome == .incomplete(reason: .processGroupStillPresent), "reaped child with live group is incomplete")
    check(apply(.stdoutEOF, to: &state), "stdout EOF is independent")
    check(apply(.stderrEOF, to: &state), "stderr EOF is independent")
    check(!apply(.cleanupRemoved, to: &state), "cleanup is blocked while process group remains")
    check(apply(.processGroupAbsent, to: &state), "process group disappearance is recorded")
    check(state.outcome == .awaitingCleanup, "complete tracked observations still await descendant-lifetime disposition")
    check(!apply(.cleanupRemoved, to: &state), "tracked observations cannot authorize TMPDIR removal after child creation")
    check(apply(.cleanupDeferredDescendantLifetimeUnknown, to: &state), "unknown descendant lifetime is explicitly recorded")
    check(state.outcome == .completedWithUnknownDescendantLifetime(exitCode: 0), "direct-child success remains distinct from descendant-lifetime certainty")
    check(!apply(.cleanupAlreadyAbsent, to: &state), "duplicate cleanup disposition is rejected")

    check(!apply(.processGroupPresent, to: &state), "observed process-group absence is terminal")
    check(!apply(.processGroupProbeFailed(errno: ESRCH), to: &state), "group probe cannot overwrite observed absence")

    var awaiting = TerminalSupervisionState()
    _ = apply(.spawnSucceeded(pid: 411), to: &awaiting)
    _ = apply(.childExited(code: 0), to: &awaiting)
    check(awaiting.outcome == .awaitingObservation, "reaped child with unobserved streams and group awaits evidence")

    var prematureGroupExit = TerminalSupervisionState()
    _ = apply(.spawnSucceeded(pid: 410), to: &prematureGroupExit)
    check(!apply(.processGroupAbsent, to: &prematureGroupExit), "group absence requires direct-child reaping")

    var failed = TerminalSupervisionState()
    check(apply(.spawnFailed(errno: EACCES), to: &failed), "spawn failure is recorded")
    check(failed.outcome == .spawnFailed(EACCES), "spawn failure is terminal without child cleanup")
    check(!apply(.processGroupAbsent, to: &failed), "group observation without spawned PID is rejected")
    check(apply(.cleanupRemoved, to: &failed), "pre-child spawn failure may record unused TMPDIR cleanup")
    check(failed.outcome == .spawnFailed(EACCES), "pre-child cleanup does not change the spawn-failure result")

    var commandFailure = TerminalSupervisionState()
    _ = apply(.spawnSucceeded(pid: 500), to: &commandFailure)
    _ = apply(.childExited(code: 7), to: &commandFailure)
    _ = apply(.stdoutEOF, to: &commandFailure)
    _ = apply(.stderrEOF, to: &commandFailure)
    _ = apply(.processGroupAbsent, to: &commandFailure)
    check(!apply(.cleanupAlreadyAbsent, to: &commandFailure), "nonzero child cannot authorize ordinary TMPDIR cleanup")
    _ = apply(.cleanupDeferredDescendantLifetimeUnknown, to: &commandFailure)
    check(commandFailure.outcome == .commandFailedWithUnknownDescendantLifetime(exitCode: 7), "nonzero direct-child exit remains separate from descendant lifetime")

    var cancelled = TerminalSupervisionState()
    _ = apply(.spawnSucceeded(pid: 600), to: &cancelled)
    check(apply(.cancellationRequested, to: &cancelled), "cancellation request is recorded")
    check(apply(.termSent, to: &cancelled), "TERM send is separately recorded")
    check(!apply(.killSent, to: &cancelled) == false, "KILL escalation follows TERM")
    _ = apply(.childSignaled(signal: SIGKILL), to: &cancelled)
    _ = apply(.stdoutEOF, to: &cancelled)
    _ = apply(.stderrEOF, to: &cancelled)
    _ = apply(.processGroupAbsent, to: &cancelled)
    check(!apply(.cleanupRemoved, to: &cancelled), "signaled child cannot authorize ordinary TMPDIR cleanup")
    _ = apply(.cleanupDeferredDescendantLifetimeUnknown, to: &cancelled)
    check(cancelled.outcome == .cancelledWithUnknownDescendantLifetime(signal: SIGKILL), "direct-child signal is reported with unknown descendant lifetime")

    var cancellationRace = TerminalSupervisionState()
    _ = apply(.spawnSucceeded(pid: 650), to: &cancellationRace)
    _ = apply(.cancellationRequested, to: &cancellationRace)
    _ = apply(.childExited(code: 0), to: &cancellationRace)
    _ = apply(.stdoutEOF, to: &cancellationRace)
    _ = apply(.stderrEOF, to: &cancellationRace)
    _ = apply(.processGroupAbsent, to: &cancellationRace)
    _ = apply(.cleanupDeferredDescendantLifetimeUnknown, to: &cancellationRace)
    check(cancellationRace.outcome == .completedAfterCancellationRequestWithUnknownDescendantLifetime(exitCode: 0), "normal direct-child exit after cancellation request still discloses unknown descendant lifetime")

    var deferred = TerminalSupervisionState()
    _ = apply(.spawnSucceeded(pid: 675), to: &deferred)
    _ = apply(.childExited(code: 0), to: &deferred)
    _ = apply(.stdoutEOF, to: &deferred)
    _ = apply(.stderrEOF, to: &deferred)
    _ = apply(.processGroupAbsent, to: &deferred)
    check(!apply(.cleanupDeferredNonEmpty, to: &deferred), "nonempty-only cleanup deferral cannot replace descendant-lifetime uncertainty")
    _ = apply(.cleanupDeferredDescendantLifetimeUnknown, to: &deferred)
    check(deferred.outcome == .completedWithUnknownDescendantLifetime(exitCode: 0), "all spawned commands retain unknown descendant-lifetime disposition")

    var uncertain = TerminalSupervisionState()
    _ = apply(.spawnSucceeded(pid: 700), to: &uncertain)
    _ = apply(.cancellationRequested, to: &uncertain)
    _ = apply(.termSent, to: &uncertain)
    _ = apply(.killSent, to: &uncertain)
    check(apply(.cleanupPreservedTerminationUnknown, to: &uncertain), "uncertain termination preserves cleanup")
    check(uncertain.outcome == .terminationUnknown, "preserved cleanup reports unknown termination")
    check(!apply(.cleanupRemoved, to: &uncertain), "preserved TMPDIR cannot later be marked removed")

    var stdoutTimeout = TerminalSupervisionState()
    _ = apply(.spawnSucceeded(pid: 800), to: &stdoutTimeout)
    _ = apply(.childExited(code: 0), to: &stdoutTimeout)
    _ = apply(.stdoutDrainTimedOut, to: &stdoutTimeout)
    _ = apply(.stderrEOF, to: &stdoutTimeout)
    _ = apply(.processGroupAbsent, to: &stdoutTimeout)
    check(stdoutTimeout.outcome == .incomplete(reason: .stdoutDrainTimedOut), "stdout timeout is incomplete")
    check(!apply(.cleanupRemoved, to: &stdoutTimeout), "timed-out stream prevents ordinary cleanup")

    var stderrReadFailure = TerminalSupervisionState()
    _ = apply(.spawnSucceeded(pid: 900), to: &stderrReadFailure)
    _ = apply(.stderrReadFailed(errno: EIO), to: &stderrReadFailure)
    check(stderrReadFailure.outcome == .incomplete(reason: .stderrReadFailed(EIO)), "stderr read failure is incomplete")

    var groupProbeFailure = TerminalSupervisionState()
    _ = apply(.spawnSucceeded(pid: 901), to: &groupProbeFailure)
    _ = apply(.processGroupProbeFailed(errno: EPERM), to: &groupProbeFailure)
    check(groupProbeFailure.outcome == .incomplete(reason: .processGroupProbeFailed(EPERM)), "group probe failure is incomplete")

    var waitFailure = TerminalSupervisionState()
    _ = apply(.spawnSucceeded(pid: 902), to: &waitFailure)
    _ = apply(.childWaitFailed(errno: ECHILD), to: &waitFailure)
    check(waitFailure.outcome == .incomplete(reason: .childWaitFailed(ECHILD)), "wait failure is incomplete")

    var lateCancellation = TerminalSupervisionState()
    _ = apply(.spawnSucceeded(pid: 9021), to: &lateCancellation)
    _ = apply(.childExited(code: 0), to: &lateCancellation)
    _ = apply(.stdoutEOF, to: &lateCancellation)
    _ = apply(.stderrEOF, to: &lateCancellation)
    _ = apply(.processGroupAbsent, to: &lateCancellation)
    check(!apply(.cancellationRequested, to: &lateCancellation), "cancellation is rejected after process-group absence")

    var escalationOrder = TerminalSupervisionState()
    _ = apply(.spawnSucceeded(pid: 903), to: &escalationOrder)
    check(!apply(.termSent, to: &escalationOrder), "TERM cannot be recorded before cancellation request")
    check(!apply(.killSent, to: &escalationOrder), "KILL cannot be recorded before TERM")

    return failures.isEmpty
        ? "PASS: \(passed) Terminal supervision state checks"
        : "FAIL: \(passed) passed; " + failures.joined(separator: "; ")
}
#endif
