import Darwin
import Foundation
import ShermanStCore

#if DEBUG
private final class TerminalFakeClock: TerminalMonotonicClock {
    var nowNanoseconds: UInt64 = 1_000
}

private final class TerminalFakeDriver: TerminalProcessDriver {
    let clock: TerminalFakeClock
    var events: [TerminalProcessDriverEvent]
    var emptyPolls: Int
    var emptyPollsAfterEvents: Int
    var earlyNilPolls: Int
    var spawnResult: TerminalProcessDriverSpawnResult?
    var probes: [TerminalProcessGroupProbe]
    var signals: [TerminalProcessSignalResult]
    private(set) var signalled: [Int32] = []
    private(set) var discardRequested = false
    private(set) var spawnCount = 0
    private(set) var deadlines: [UInt64] = []

    init(
        clock: TerminalFakeClock,
        events: [TerminalProcessDriverEvent] = [],
        emptyPolls: Int = 0,
        emptyPollsAfterEvents: Int = 0,
        earlyNilPolls: Int = 0,
        spawnResult: TerminalProcessDriverSpawnResult? = nil,
        probes: [TerminalProcessGroupProbe] = [],
        signals: [TerminalProcessSignalResult] = []
    ) {
        self.clock = clock
        self.events = events
        self.emptyPolls = emptyPolls
        self.emptyPollsAfterEvents = emptyPollsAfterEvents
        self.earlyNilPolls = earlyNilPolls
        self.spawnResult = spawnResult
        self.probes = probes
        self.signals = signals
    }

    func spawn(_ plan: TerminalSpawnPlan) -> TerminalProcessDriverSpawnResult {
        spawnCount += 1
        do {
            try plan.revalidateBeforeSpawn()
        } catch {
            return .failed(errno: ESTALE)
        }
        return spawnResult ?? .spawned(pid: 3210)
    }

    func nextEvent(untilMonotonicNanoseconds deadline: UInt64) -> TerminalProcessDriverEvent? {
        deadlines.append(deadline)
        if earlyNilPolls > 0 {
            earlyNilPolls -= 1
            return nil
        }
        if emptyPolls > 0 {
            emptyPolls -= 1
            clock.nowNanoseconds = max(clock.nowNanoseconds, deadline)
            return nil
        }
        if !events.isEmpty { return events.removeFirst() }
        if emptyPollsAfterEvents > 0 {
            emptyPollsAfterEvents -= 1
            clock.nowNanoseconds = max(clock.nowNanoseconds, deadline)
            return nil
        }
        clock.nowNanoseconds = max(clock.nowNanoseconds, deadline)
        return nil
    }

    func requestCancellation() {
        events.insert(.cancellationRequested, at: 0)
    }

    func discardOutputAndContinueDraining() {
        discardRequested = true
    }

    func probeProcessGroup(pid: Int32) -> TerminalProcessGroupProbe {
        guard !probes.isEmpty else { return .failed(errno: EIO) }
        return probes.removeFirst()
    }

    func signalProcessGroup(pid: Int32, signal: Int32) -> TerminalProcessSignalResult {
        signalled.append(signal)
        guard !signals.isEmpty else { return .failed(errno: EIO) }
        return signals.removeFirst()
    }
}

private final class TerminalPrequeuedCancellationDriver: TerminalProcessDriver {
    let base = DarwinTerminalProcessDriver()
    private(set) var waitObserverPublishedBeforeSpawnReturned = false
    private(set) var signalResults: [TerminalProcessSignalResult] = []

    func spawn(_ plan: TerminalSpawnPlan) -> TerminalProcessDriverSpawnResult {
        // Put cancellation ahead of every event the new child can publish.
        base.requestCancellation()
        let result = base.spawn(plan)
        if case .spawned = result {
            let deadline = DispatchTime.now() + .seconds(2)
            while !base.didReapChildForTesting() && DispatchTime.now() < deadline {
                usleep(500)
            }
            waitObserverPublishedBeforeSpawnReturned = base.didReapChildForTesting()
        }
        return result
    }

    func nextEvent(untilMonotonicNanoseconds deadline: UInt64) -> TerminalProcessDriverEvent? {
        base.nextEvent(untilMonotonicNanoseconds: deadline)
    }

    func requestCancellation() { base.requestCancellation() }
    func discardOutputAndContinueDraining() { base.discardOutputAndContinueDraining() }
    func probeProcessGroup(pid: Int32) -> TerminalProcessGroupProbe {
        base.probeProcessGroup(pid: pid)
    }
    func signalProcessGroup(pid: Int32, signal: Int32) -> TerminalProcessSignalResult {
        let result = base.signalProcessGroup(pid: pid, signal: signal)
        signalResults.append(result)
        return result
    }
}

private struct TerminalCoordinatorFixture {
    let plan: TerminalSpawnPlan
    let temporaryDirectory: TerminalTemporaryDirectory
    let homePath: String

    static func make(command: String = "pwd") throws -> TerminalCoordinatorFixture {
        let homePath = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShermanSt-Terminal-Coordinator-\(UUID().uuidString)", isDirectory: true)
            .path
        try FileManager.default.createDirectory(
            atPath: homePath,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        let homeURL = URL(fileURLWithPath: homePath, isDirectory: true)
        let home = try HomeRootResolver(homeDirectoryURL: homeURL).resolve()
        let context = try TerminalDirectoryContext(homeRoot: home)
        let temporaryDirectory = try TerminalTemporaryDirectory()
        let plan = try TerminalSpawnPlan(
            command: command,
            directoryContext: context,
            temporaryDirectory: temporaryDirectory,
            startupMode: .clean
        )
        return TerminalCoordinatorFixture(
            plan: plan,
            temporaryDirectory: temporaryDirectory,
            homePath: homePath
        )
    }

    func removeFixture() {
        // This fixture is used only with TerminalFakeDriver, which never
        // creates an OS child; explicit test teardown is therefore safe.
        try? FileManager.default.removeItem(atPath: temporaryDirectory.path)
        try? FileManager.default.removeItem(atPath: homePath)
    }
}

func runTerminalSupervisionCoordinatorChecks() -> String {
    let timing = TerminalSupervisionTiming(
        executionTimeoutNanoseconds: 100,
        terminationGraceNanoseconds: 20,
        streamDrainTimeoutNanoseconds: 30,
        processGroupDrainTimeoutNanoseconds: 25
    )
    var passed = 0
    var failures: [String] = []
    func check(_ condition: Bool, _ name: String) {
        if condition { passed += 1 } else { failures.append(name) }
    }

    check(TerminalMonotonicTime.nanoseconds(ticks: 10, numerator: 3, denominator: 2) == 15,
          "monotonic tick conversion uses exact integer scaling")
    check(TerminalMonotonicTime.nanoseconds(ticks: UInt64.max, numerator: 2, denominator: 2) == UInt64.max,
          "full-width conversion preserves a representable result when the intermediate product overflows")
    check(TerminalMonotonicTime.nanoseconds(ticks: UInt64.max, numerator: UInt64.max, denominator: 1) == UInt64.max,
          "monotonic conversion saturates when the final nanosecond value is unrepresentable")

    // The canonical Terminal plan retains the exact root and immutable spawn inputs.
    do {
        let fixture = try TerminalCoordinatorFixture.make()
        defer { fixture.removeFixture() }
        let root = CommitRootToken(id: "terminal-plan-root", descriptor: fixture.plan.canonicalRootDescriptor)
        let binding = ApprovalBinding.uncertainDestructiveAction(requestFingerprint: "terminal-plan-intent")
        let plan = CanonicalTerminalEffectPlan(
            operationID: "terminal-plan-operation",
            intentFingerprint: "terminal-plan-intent",
            root: root,
            spawnPlan: fixture.plan,
            requiredApprovalBinding: binding,
            requiredApprovalRequirement: .uncertainDestructiveEffect(summary: "Run terminal command")
        )
        check(plan != nil, "canonical Terminal plan binds a descriptor-backed spawn plan and approval intent")
        if let plan {
            let effect = CanonicalCommitEffect(plan: plan)
            check(effect.plan.planFingerprint == fixture.plan.canonicalFingerprint, "canonical effect retains the exact Terminal spawn-plan fingerprint")

            let adapterClock = TerminalFakeClock()
            let adapterDriver = TerminalFakeDriver(
                clock: adapterClock,
                events: [
                    .observation(.childExited(code: 0)),
                    .observation(.stdoutEOF),
                    .observation(.stderrEOF)
                ],
                probes: [.absent]
            )
            let adapter = CanonicalTerminalEffectStarter(
                driver: adapterDriver,
                coordinator: TerminalSupervisionCoordinator(timing: timing),
                clock: adapterClock
            )
            switch adapter.start(effect) {
            case let .started(handle):
                check(adapterDriver.spawnCount == 1 && adapterDriver.deadlines.isEmpty, "typed commit adapter returns immediately after the synchronous spawn")
                let supervisionFinished = DispatchSemaphore(value: 0)
                Task {
                    _ = await handle.result()
                    supervisionFinished.signal()
                }
                check(supervisionFinished.wait(timeout: .now() + 2) == .success, "execution handle starts supervision after the synchronous commit boundary")
                check(adapterDriver.spawnCount == 1, "post-commit supervision never spawns a second child")
            case .definitelyNotStarted:
                failures.append("typed Terminal adapter rejected its matching immutable plan")
            case .unknownDisposition:
                failures.append("typed Terminal adapter classified a known successful spawn as unknown")
            }
        }
        let otherFixture = try TerminalCoordinatorFixture.make()
        defer { otherFixture.removeFixture() }
        let otherRoot = CommitRootToken(id: "terminal-plan-root", descriptor: otherFixture.plan.canonicalRootDescriptor)
        let substituted = CanonicalTerminalEffectPlan(
            operationID: "terminal-plan-substituted",
            intentFingerprint: "terminal-plan-intent",
            root: otherRoot,
            spawnPlan: fixture.plan
        )
        check(substituted == nil, "Terminal plan rejects a different root descriptor object even when root ID matches")
    } catch {
        failures.append("canonical Terminal plan fixture failed: \(error)")
    }

    // The authority-facing start phase must return before any supervision poll.
    do {
        let fixture = try TerminalCoordinatorFixture.make()
        defer { fixture.removeFixture() }
        let clock = TerminalFakeClock()
        let driver = TerminalFakeDriver(
            clock: clock,
            events: [
                .observation(.childExited(code: 0)),
                .observation(.stdoutEOF),
                .observation(.stderrEOF)
            ],
            probes: [.absent]
        )
        let coordinator = TerminalSupervisionCoordinator(timing: timing)
        switch coordinator.start(operationID: "start-phase-test", plan: fixture.plan, driver: driver) {
        case let .started(session):
            check(session.operationID == "start-phase-test", "start session retains the canonical operation ID")
            check(driver.spawnCount == 1 && driver.deadlines.isEmpty, "start performs one spawn and no supervision wait")
            let result = coordinator.supervise(session, clock: clock)
            check(result.state.outcome == .completedWithUnknownDescendantLifetime(exitCode: 0), "separate supervision completes the started session")
            check(driver.spawnCount == 1, "supervision never spawns a second child")
        case .definitelyNotStarted:
            failures.append("successful spawn was classified as definitely not started")
        case .unknown(_, _):
            failures.append("valid spawned child was classified as unknown")
        }
    } catch {
        failures.append("start/supervise split fixture failed: \(error)")
    }

    // A failed spawn is a definitive non-start and never yields a session.
    do {
        let fixture = try TerminalCoordinatorFixture.make()
        defer { fixture.removeFixture() }
        let clock = TerminalFakeClock()
        let driver = TerminalFakeDriver(clock: clock, spawnResult: .failed(errno: EACCES))
        switch TerminalSupervisionCoordinator(timing: timing).start(
            operationID: "definitive-nonstart", plan: fixture.plan, driver: driver
        ) {
        case let .definitelyNotStarted(result):
            check(result.state.outcome == .spawnFailed(EACCES), "spawn error remains a definitive non-start")
            check(driver.spawnCount == 1 && !driver.discardRequested, "definitive non-start does not enter supervision")
        case .started:
            failures.append("failed spawn incorrectly produced a running session")
        case .unknown(_, _):
            failures.append("definitive spawn error incorrectly became unknown")
        }
    } catch {
        failures.append("definitive non-start fixture failed: \(error)")
    }

    // A child may exist even if its initial observation is malformed.
    do {
        let fixture = try TerminalCoordinatorFixture.make()
        defer { fixture.removeFixture() }
        let clock = TerminalFakeClock()
        let driver = TerminalFakeDriver(clock: clock, spawnResult: .spawned(pid: 0))
        switch TerminalSupervisionCoordinator(timing: timing).start(
            operationID: "unknown-start", plan: fixture.plan, driver: driver
        ) {
        case let .unknown(session, result):
            check(session.operationID == "unknown-start", "unknown start retains the exact process/plan handle")
            check(driver.discardRequested, "unknown post-spawn state keeps both pipe readers draining")
            check(result.temporaryDirectory == .deferredTerminationUnknown, "unknown spawn fixture preserves temporary-directory ownership")
        case .started:
            failures.append("malformed spawned-child observation incorrectly produced a running session")
        case .definitelyNotStarted:
            failures.append("post-spawn uncertainty incorrectly became a definitive non-start")
        }
    } catch {
        failures.append("unknown start fixture failed: \(error)")
    }

    // An ambiguous driver spawn keeps the exact plan/driver handle alive.
    do {
        let fixture = try TerminalCoordinatorFixture.make()
        defer { fixture.removeFixture() }
        let driver = TerminalFakeDriver(clock: TerminalFakeClock(), spawnResult: .unknown)
        switch TerminalSupervisionCoordinator(timing: timing).start(
            operationID: "ambiguous-spawn", plan: fixture.plan, driver: driver
        ) {
        case let .unknown(session, result):
            check(session.operationID == "ambiguous-spawn", "ambiguous spawn retains its typed driver/plan handle")
            check(driver.discardRequested && result.temporaryDirectory == .deferredTerminationUnknown, "ambiguous spawn drains output and preserves temporary-directory evidence")
        case .started:
            failures.append("ambiguous spawn incorrectly produced a started session")
        case .definitelyNotStarted:
            failures.append("ambiguous spawn incorrectly became a definitive non-start")
        }
    } catch {
        failures.append("ambiguous spawn fixture failed: \(error)")
    }

    do {
        let systemClock = try SystemTerminalMonotonicClock()
        let firstClockReading = systemClock.nowNanoseconds
        let secondClockReading = systemClock.nowNanoseconds
        check(secondClockReading >= firstClockReading,
              "mach_continuous_time-backed clock is nondecreasing")
    } catch {
        failures.append("system monotonic clock initialization failed: \(error)")
    }

    // Normal completion: child reaped, group independently absent, both pipes EOF.
    do {
        let fixture = try TerminalCoordinatorFixture.make()
        defer { fixture.removeFixture() }
        let clock = TerminalFakeClock()
        let driver = TerminalFakeDriver(
            clock: clock,
            events: [
                .stdoutBytes(Data([1, 2, 3])),
                .stderrBytes(Data([7, 8])),
                .observation(.childExited(code: 0)),
                .observation(.stdoutEOF),
                .observation(.stderrEOF)
            ],
            probes: [.absent]
        )
        let result = TerminalSupervisionCoordinator(timing: timing).run(
            plan: fixture.plan, driver: driver, clock: clock
        )
        check(result.state.outcome == .completedWithUnknownDescendantLifetime(exitCode: 0), "normal direct-child completion keeps descendant lifetime unknown")
        check(result.output.stdout == Data([1, 2, 3]) && result.output.stderr == Data([7, 8]),
              "coordinator retains independent stdout and stderr byte streams")
        check(result.output.totalBytesRead == 5, "coordinator reports total bytes read across streams")
        check(result.temporaryDirectory == .deferredDescendantLifetimeUnknown, "normal completion defers empty TMPDIR cleanup")
        check(driver.signalled.isEmpty, "normal completion does not signal the process group")
    } catch {
        failures.append("normal fixture failed: \(error)")
    }

    // Execution timeout: TERM, grace expiry, KILL, then child/group/stream evidence.
    do {
        let fixture = try TerminalCoordinatorFixture.make()
        defer { fixture.removeFixture() }
        let clock = TerminalFakeClock()
        let driver = TerminalFakeDriver(
            clock: clock,
            events: [
                .observation(.childSignaled(signal: SIGKILL)),
                .observation(.stdoutEOF),
                .observation(.stderrEOF)
            ],
            emptyPolls: 2,
            probes: [.present, .absent],
            signals: [.sent, .sent]
        )
        let result = TerminalSupervisionCoordinator(timing: timing).run(
            plan: fixture.plan, driver: driver, clock: clock
        )
        check(driver.signalled == [SIGTERM, SIGKILL], "execution timeout sends TERM then KILL only after grace")
        check(result.state.outcome == .cancelledWithUnknownDescendantLifetime(signal: SIGKILL), "timeout termination reports direct-child signal with unknown descendant lifetime (\(result.state.outcome), signals \(driver.signalled), group \(result.state.processGroup), streams \(result.state.stdout)/\(result.state.stderr), cleanup \(result.state.cleanup))")
        check(result.temporaryDirectory == .deferredDescendantLifetimeUnknown, "TMPDIR remains preserved after tracked observations because descendant lifetime is unknown (\(result.temporaryDirectory))")
    } catch {
        failures.append("timeout fixture failed: \(error)")
    }

    // Cancellation after normal child exit is ignored as a race, not signalled.
    do {
        let fixture = try TerminalCoordinatorFixture.make()
        defer { fixture.removeFixture() }
        let clock = TerminalFakeClock()
        let driver = TerminalFakeDriver(
            clock: clock,
            events: [
                .observation(.childExited(code: 0)),
                .cancellationRequested,
                .observation(.stdoutEOF),
                .observation(.stderrEOF)
            ],
            probes: [.absent]
        )
        let result = TerminalSupervisionCoordinator(timing: timing).run(
            plan: fixture.plan, driver: driver, clock: clock
        )
        check(result.state.outcome == .completedWithUnknownDescendantLifetime(exitCode: 0), "late cancellation cannot rewrite normal completion")
        check(driver.signalled.isEmpty, "late cancellation never signals after group absence")
    } catch {
        failures.append("cancellation-race fixture failed: \(error)")
    }

    // Drain deadline is independent from execution timeout and preserves TMPDIR.
    do {
        let fixture = try TerminalCoordinatorFixture.make()
        let path = fixture.temporaryDirectory.path
        let clock = TerminalFakeClock()
        let driver = TerminalFakeDriver(
            clock: clock,
            events: [
                .observation(.childExited(code: 0)),
                .observation(.stdoutEOF)
            ],
            probes: [.absent]
        )
        let result = TerminalSupervisionCoordinator(timing: timing).run(
            plan: fixture.plan, driver: driver, clock: clock
        )
        check(result.state.outcome == .terminationUnknown, "one stream missing at its drain deadline is preserved as unknown")
        check(result.temporaryDirectory == .deferredTerminationUnknown, "drain timeout explicitly preserves TMPDIR")
        check(FileManager.default.fileExists(atPath: path), "empty TMPDIR remains present after uncertain drain")
        try? FileManager.default.removeItem(atPath: path)
        try? FileManager.default.removeItem(atPath: fixture.homePath)
    } catch {
        failures.append("drain-timeout fixture failed: \(error)")
    }

    // A signal ESRCH result is followed by a separate group probe; group absence
    // before wait/reap is not accepted as safe evidence.
    do {
        let fixture = try TerminalCoordinatorFixture.make()
        let path = fixture.temporaryDirectory.path
        let clock = TerminalFakeClock()
        let driver = TerminalFakeDriver(
            clock: clock,
            events: [.cancellationRequested],
            probes: [.absent],
            signals: [.noSuchProcess]
        )
        let result = TerminalSupervisionCoordinator(timing: timing).run(
            plan: fixture.plan, driver: driver, clock: clock
        )
        check(driver.signalled == [SIGTERM], "ESRCH does not trigger an unsafe second signal")
        check(result.state.outcome == .terminationUnknown, "ESRCH plus pre-reap group absence remains unknown")
        check(FileManager.default.fileExists(atPath: path), "ESRCH race preserves TMPDIR")
        try? FileManager.default.removeItem(atPath: path)
        try? FileManager.default.removeItem(atPath: fixture.homePath)
    } catch {
        failures.append("ESRCH fixture failed: \(error)")
    }

    // A group that remains present beyond its drain deadline is preserved.
    do {
        let fixture = try TerminalCoordinatorFixture.make()
        let path = fixture.temporaryDirectory.path
        let clock = TerminalFakeClock()
        let driver = TerminalFakeDriver(
            clock: clock,
            events: [
                .observation(.childExited(code: 0)),
                .observation(.stdoutEOF),
                .observation(.stderrEOF)
            ],
            probes: [.present, .present]
        )
        let result = TerminalSupervisionCoordinator(timing: timing).run(
            plan: fixture.plan, driver: driver, clock: clock
        )
        check(result.state.outcome == .terminationUnknown, "still-present process group at bounded deadline is unknown")
        check(result.temporaryDirectory == .deferredTerminationUnknown, "still-present group preserves TMPDIR")
        check(FileManager.default.fileExists(atPath: path), "group-preserved TMPDIR remains on disk")
        try? FileManager.default.removeItem(atPath: path)
        try? FileManager.default.removeItem(atPath: fixture.homePath)
    } catch {
        failures.append("group-timeout fixture failed: \(error)")
    }

    // Probe failure and signal failure both fail closed without claiming cleanup.
    do {
        let fixture = try TerminalCoordinatorFixture.make()
        let path = fixture.temporaryDirectory.path
        let clock = TerminalFakeClock()
        let driver = TerminalFakeDriver(
            clock: clock,
            events: [.cancellationRequested],
            probes: [.failed(errno: EPERM)],
            signals: [.failed(errno: EPERM)]
        )
        let result = TerminalSupervisionCoordinator(timing: timing).run(
            plan: fixture.plan, driver: driver, clock: clock
        )
        check(result.state.outcome == .terminationUnknown, "signal and group-probe failure preserve unknown termination")
        check(result.temporaryDirectory == .deferredTerminationUnknown, "group-probe failure preserves TMPDIR")
        check(FileManager.default.fileExists(atPath: path), "probe-failure TMPDIR remains on disk")
        try? FileManager.default.removeItem(atPath: path)
        try? FileManager.default.removeItem(atPath: fixture.homePath)
    } catch {
        failures.append("probe-failure fixture failed: \(error)")
    }


    // Spawn failure never creates a live child and permits ordinary TMPDIR cleanup.
    do {
        let fixture = try TerminalCoordinatorFixture.make()
        defer { fixture.removeFixture() }
        let clock = TerminalFakeClock()
        let driver = TerminalFakeDriver(clock: clock, spawnResult: .failed(errno: EACCES))
        let result = TerminalSupervisionCoordinator(timing: timing).run(
            plan: fixture.plan, driver: driver, clock: clock
        )
        check(result.state.outcome == .spawnFailed(EACCES), "spawn failure is reported without a child")
        check(result.temporaryDirectory == .removed, "spawn failure cleans the unused empty TMPDIR")
    } catch {
        failures.append("spawn-failure fixture failed: \(error)")
    }

    // A driver that violates the deadline contract (nil before deadline) fails closed.
    do {
        let fixture = try TerminalCoordinatorFixture.make()
        let path = fixture.temporaryDirectory.path
        let clock = TerminalFakeClock()
        let driver = TerminalFakeDriver(clock: clock, earlyNilPolls: 1)
        let result = TerminalSupervisionCoordinator(timing: timing).run(
            plan: fixture.plan, driver: driver, clock: clock
        )
        check(result.state.outcome == .terminationUnknown, "early nil from driver is not mistaken for a reached deadline")
        check(result.temporaryDirectory == .deferredTerminationUnknown, "driver deadline-contract failure preserves TMPDIR")
        check(FileManager.default.fileExists(atPath: path), "driver contract failure leaves TMPDIR present")
        try? FileManager.default.removeItem(atPath: path)
        try? FileManager.default.removeItem(atPath: fixture.homePath)
    } catch {
        failures.append("early-nil fixture failed: \(error)")
    }

    // A process group may disappear during its bounded post-child drain window.
    do {
        let fixture = try TerminalCoordinatorFixture.make()
        defer { fixture.removeFixture() }
        let clock = TerminalFakeClock()
        let driver = TerminalFakeDriver(
            clock: clock,
            events: [
                .observation(.childExited(code: 0)),
                .observation(.stdoutEOF),
                .observation(.stderrEOF)
            ],
            emptyPollsAfterEvents: 1,
            probes: [.present, .absent]
        )
        let result = TerminalSupervisionCoordinator(timing: timing).run(
            plan: fixture.plan, driver: driver, clock: clock
        )
        check(result.state.outcome == .completedWithUnknownDescendantLifetime(exitCode: 0), "group disappearance before bounded deadline permits completion (\(result.state.outcome), group \(result.state.processGroup), child \(result.state.child), streams \(result.state.stdout)/\(result.state.stderr), cleanup \(result.state.cleanup), probes left \(driver.probes))")
        check(result.temporaryDirectory == .deferredDescendantLifetimeUnknown, "cleanup follows the later independent group-absence probe (\(result.temporaryDirectory))")
    } catch {
        failures.append("group-disappearance fixture failed: \(error)")
    }

    // Cancellation arriving after child reaping is ignored even if a group probe said present.
    do {
        let fixture = try TerminalCoordinatorFixture.make()
        defer { fixture.removeFixture() }
        let clock = TerminalFakeClock()
        let driver = TerminalFakeDriver(
            clock: clock,
            events: [
                .observation(.childExited(code: 0)),
                .cancellationRequested,
                .observation(.stdoutEOF),
                .observation(.stderrEOF)
            ],
            probes: [.present, .absent],
            signals: [.noSuchProcess]
        )
        let result = TerminalSupervisionCoordinator(timing: timing).run(
            plan: fixture.plan, driver: driver, clock: clock
        )
        check(driver.signalled.isEmpty, "cancellation after child reap never signals a possibly reused PGID")
        check(result.state.outcome == .completedWithUnknownDescendantLifetime(exitCode: 0),
              "late cancellation after child reap does not rewrite normal completion")
        check(result.temporaryDirectory == .deferredDescendantLifetimeUnknown, "confirmed group absence permits cleanup after ESRCH")
    } catch {
        failures.append("post-reap ESRCH fixture failed: \(error)")
    }

    // Cancellation may be queued before the wait observer publishes a child
    // that has already exited. ESRCH plus group absence is not a substitute
    // for the independent wait/reap observation; wait briefly for that event.
    do {
        let fixture = try TerminalCoordinatorFixture.make()
        defer { fixture.removeFixture() }
        let clock = TerminalFakeClock()
        let driver = TerminalFakeDriver(
            clock: clock,
            events: [
                .observation(.processGroupProbeFailed(errno: EIO)),
                .cancellationRequested,
                .observation(.childExited(code: 0)),
                .observation(.stdoutEOF),
                .observation(.stderrEOF)
            ],
            probes: [.absent],
            signals: [.noSuchProcess]
        )
        let result = TerminalSupervisionCoordinator(timing: timing).run(
            plan: fixture.plan, driver: driver, clock: clock
        )
        check(driver.signalled == [SIGTERM],
              "cancellation-before-reap race attempts TERM only once")
        check(result.state.child == .exited(0) && result.state.processGroup == .absent,
              "delayed child-reap event completes the pending group-absence observation")
        check(result.state.stdout == .eof && result.state.stderr == .eof,
              "both reader observations are still required after the delayed reaping event")
        check(result.state.outcome == .completedAfterCancellationRequestWithUnknownDescendantLifetime(exitCode: 0),
              "cancellation-before-reap ordering does not misclassify a normally exited child")
        check(result.temporaryDirectory == .deferredDescendantLifetimeUnknown,
              "resolved cancellation/reap race preserves descendant-lifetime uncertainty")
    } catch {
        failures.append("cancellation-before-reap observation fixture failed: \(error)")
    }

    // Pipe readers can publish EOF before waitpid publishes child reaping.
    // A cancellation queued in that interval must still wait for the child
    // event and must not mistake reader completion for process completion.
    do {
        let fixture = try TerminalCoordinatorFixture.make()
        defer { fixture.removeFixture() }
        let clock = TerminalFakeClock()
        let driver = TerminalFakeDriver(
            clock: clock,
            events: [
                .stdoutBytes(Data("early-out".utf8)),
                .stderrBytes(Data("early-err".utf8)),
                .observation(.stdoutEOF),
                .observation(.stderrEOF),
                .cancellationRequested,
                .observation(.childExited(code: 0))
            ],
            probes: [.absent],
            signals: [.noSuchProcess]
        )
        let result = TerminalSupervisionCoordinator(timing: timing).run(
            plan: fixture.plan, driver: driver, clock: clock
        )
        check(result.state.child == .exited(0) &&
              result.state.stdout == .eof && result.state.stderr == .eof,
              "reader EOF observations before child reaping do not complete the operation")
        check(result.state.processGroup == .absent,
              "pending group absence is committed only after delayed child reaping")
        check(result.output.stdout == Data("early-out".utf8) &&
              result.output.stderr == Data("early-err".utf8),
              "output published before EOF is retained before the child-reap event")
        check(result.state.outcome == .completedAfterCancellationRequestWithUnknownDescendantLifetime(exitCode: 0),
              "cancellation between reader EOF and child reaping preserves normal exit provenance")
        check(result.temporaryDirectory == .deferredDescendantLifetimeUnknown,
              "reader-first completion still preserves unknown descendant lifetime")
    } catch {
        failures.append("reader-EOF-before-reap cancellation fixture failed: \(error)")
    }

    // If the independent wait observation never arrives, the coordinator must
    // still return after a bounded interval and preserve TMPDIR.
    do {
        let fixture = try TerminalCoordinatorFixture.make()
        let path = fixture.temporaryDirectory.path
        let clock = TerminalFakeClock()
        let driver = TerminalFakeDriver(
            clock: clock,
            events: [.cancellationRequested],
            probes: [.absent],
            signals: [.noSuchProcess]
        )
        let result = TerminalSupervisionCoordinator(timing: timing).run(
            plan: fixture.plan, driver: driver, clock: clock
        )
        check(result.state.outcome == .terminationUnknown,
              "missing child-reap publication remains termination-unknown after its deadline")
        check(result.temporaryDirectory == .deferredTerminationUnknown &&
              FileManager.default.fileExists(atPath: path),
              "bounded wait failure preserves the private TMPDIR")
        try? FileManager.default.removeItem(atPath: path)
        try? FileManager.default.removeItem(atPath: fixture.homePath)
    } catch {
        failures.append("bounded child-reap observation fixture failed: \(error)")
    }

    // A cancellation queued behind all completion observations is later than
    // the operation's tracked completion boundary. Do not consume it as a new
    // operation or rewrite the already-established direct-child result.
    do {
        let fixture = try TerminalCoordinatorFixture.make()
        defer { fixture.removeFixture() }
        let clock = TerminalFakeClock()
        let driver = TerminalFakeDriver(
            clock: clock,
            events: [
                .observation(.childExited(code: 0)),
                .stdoutBytes(Data("late-out".utf8)),
                .stderrBytes(Data("late-err".utf8)),
                .observation(.stdoutEOF),
                .observation(.stderrEOF),
                .cancellationRequested
            ],
            probes: [.absent],
            signals: [.sent]
        )
        let result = TerminalSupervisionCoordinator(timing: timing).run(
            plan: fixture.plan, driver: driver, clock: clock
        )
        check(driver.signalled.isEmpty,
              "cancellation queued after both EOFs never signals a completed process")
        check(driver.events == [.cancellationRequested],
              "coordinator returns at complete tracked evidence without consuming a later cancellation")
        check(result.state.outcome == .completedWithUnknownDescendantLifetime(exitCode: 0) &&
              result.output.stdout == Data("late-out".utf8) &&
              result.output.stderr == Data("late-err".utf8),
              "late cancellation does not rewrite completion or discard already-queued stream output")
    } catch {
        failures.append("post-completion cancellation fixture failed: \(error)")
    }

    // Failed signaling while the group is still present must preserve uncertainty.
    do {
        let fixture = try TerminalCoordinatorFixture.make()
        let path = fixture.temporaryDirectory.path
        let clock = TerminalFakeClock()
        let driver = TerminalFakeDriver(
            clock: clock,
            events: [.cancellationRequested],
            probes: [.present],
            signals: [.failed(errno: EPERM)]
        )
        let result = TerminalSupervisionCoordinator(timing: timing).run(
            plan: fixture.plan, driver: driver, clock: clock
        )
        check(result.state.outcome == .terminationUnknown, "failed signal with a present group is unknown")
        check(result.temporaryDirectory == .deferredTerminationUnknown, "failed signal preserves TMPDIR")
        check(FileManager.default.fileExists(atPath: path), "failed-signal TMPDIR remains on disk")
        try? FileManager.default.removeItem(atPath: path)
        try? FileManager.default.removeItem(atPath: fixture.homePath)
    } catch {
        failures.append("signal-failure fixture failed: \(error)")
    }

    // A nonempty but otherwise safely terminated TMPDIR is deferred, not failed.
    do {
        let fixture = try TerminalCoordinatorFixture.make()
        defer { fixture.removeFixture() }
        let outputPath = fixture.temporaryDirectory.path + "/retained-output"
        _ = FileManager.default.createFile(atPath: outputPath, contents: Data([1, 2, 3]))
        let clock = TerminalFakeClock()
        let driver = TerminalFakeDriver(
            clock: clock,
            events: [
                .observation(.childExited(code: 0)),
                .observation(.stdoutEOF),
                .observation(.stderrEOF)
            ],
            probes: [.absent]
        )
        let result = TerminalSupervisionCoordinator(timing: timing).run(
            plan: fixture.plan, driver: driver, clock: clock
        )
        check(result.state.outcome == .completedWithUnknownDescendantLifetime(exitCode: 0),
              "nonempty TMPDIR after safe termination is a deferred cleanup outcome")
        check(result.temporaryDirectory == .deferredDescendantLifetimeUnknown, "nonempty TMPDIR is not recursively deleted")
        check(FileManager.default.fileExists(atPath: outputPath), "command output is preserved")
        try? FileManager.default.removeItem(atPath: outputPath)
    } catch {
        failures.append("nonempty-cleanup fixture failed: \(error)")
    }



    // If the child exits during TERM grace, KILL must not target a possibly reused PGID.
    do {
        let fixture = try TerminalCoordinatorFixture.make()
        let path = fixture.temporaryDirectory.path
        let clock = TerminalFakeClock()
        let driver = TerminalFakeDriver(
            clock: clock,
            events: [
                .cancellationRequested,
                .observation(.childExited(code: 0)),
                .observation(.stdoutEOF),
                .observation(.stderrEOF)
            ],
            emptyPollsAfterEvents: 1,
            probes: [.present, .present],
            signals: [.sent, .sent]
        )
        let result = TerminalSupervisionCoordinator(timing: timing).run(
            plan: fixture.plan, driver: driver, clock: clock
        )
        check(driver.signalled == [SIGTERM],
              "coordinator never sends KILL after the direct child has been reaped")
        check(result.state.outcome == .terminationUnknown,
              "still-present group after child reaping remains unknown")
        check(result.temporaryDirectory == .deferredTerminationUnknown,
              "reaped-child group uncertainty preserves TMPDIR")
        check(FileManager.default.fileExists(atPath: path),
              "reaped-child group uncertainty leaves TMPDIR present")
        try? FileManager.default.removeItem(atPath: path)
        try? FileManager.default.removeItem(atPath: fixture.homePath)
    } catch {
        failures.append("reaped-child-no-kill fixture failed: \(error)")
    }

    // A TERM request racing with an ordinary exit is not mislabeled as signal death.
    do {
        let fixture = try TerminalCoordinatorFixture.make()
        defer { fixture.removeFixture() }
        let clock = TerminalFakeClock()
        let driver = TerminalFakeDriver(
            clock: clock,
            events: [
                .observation(.childExited(code: 0)),
                .observation(.stdoutEOF),
                .observation(.stderrEOF)
            ],
            probes: [.absent],
            signals: [.sent]
        )
        driver.requestCancellation()
        let result = TerminalSupervisionCoordinator(timing: timing).run(
            plan: fixture.plan, driver: driver, clock: clock
        )
        check(driver.signalled == [SIGTERM], "cancellation sends TERM once")
        check(result.state.outcome == .completedAfterCancellationRequestWithUnknownDescendantLifetime(exitCode: 0),
              "normal child exit after TERM preserves the cancellation race and unknown descendant lifetime")
        check(result.temporaryDirectory == .deferredDescendantLifetimeUnknown, "normal exit race still requires group and stream evidence")
    } catch {
        failures.append("TERM/normal-exit fixture failed: \(error)")
    }

    // A driver failure after spawn is unknown termination and preserves TMPDIR.
    do {
        let fixture = try TerminalCoordinatorFixture.make()
        let path = fixture.temporaryDirectory.path
        let clock = TerminalFakeClock()
        let driver = TerminalFakeDriver(
            clock: clock,
            events: [.driverFailed(errno: EIO)]
        )
        let result = TerminalSupervisionCoordinator(timing: timing).run(
            plan: fixture.plan, driver: driver, clock: clock
        )
        check(result.state.outcome == .terminationUnknown, "driver failure after spawn reports unknown termination")
        check(result.temporaryDirectory == .deferredTerminationUnknown, "driver failure preserves TMPDIR")
        check(FileManager.default.fileExists(atPath: path), "driver-failure TMPDIR remains on disk")
        try? FileManager.default.removeItem(atPath: path)
        try? FileManager.default.removeItem(atPath: fixture.homePath)
    } catch {
        failures.append("driver-failure fixture failed: \(error)")
    }

    // A failed post-reap group probe never permits ordinary cleanup.
    do {
        let fixture = try TerminalCoordinatorFixture.make()
        let path = fixture.temporaryDirectory.path
        let clock = TerminalFakeClock()
        let driver = TerminalFakeDriver(
            clock: clock,
            events: [.observation(.childExited(code: 0))],
            probes: [.failed(errno: EIO)]
        )
        let result = TerminalSupervisionCoordinator(timing: timing).run(
            plan: fixture.plan, driver: driver, clock: clock
        )
        check(result.state.outcome == .terminationUnknown, "post-reap group probe failure is unknown")
        check(result.temporaryDirectory == .deferredTerminationUnknown, "post-reap probe failure preserves TMPDIR")
        check(FileManager.default.fileExists(atPath: path), "post-reap probe failure leaves TMPDIR present")
        try? FileManager.default.removeItem(atPath: path)
        try? FileManager.default.removeItem(atPath: fixture.homePath)
    } catch {
        failures.append("post-reap probe-failure fixture failed: \(error)")
    }


    // A pipe read failure cancels a still-running child, but remains an incomplete result.
    do {
        let fixture = try TerminalCoordinatorFixture.make()
        let path = fixture.temporaryDirectory.path
        let clock = TerminalFakeClock()
        let driver = TerminalFakeDriver(
            clock: clock,
            events: [
                .observation(.stdoutReadFailed(errno: EIO)),
                .observation(.childSignaled(signal: SIGTERM)),
                .observation(.stderrEOF)
            ],
            probes: [.absent],
            signals: [.sent]
        )
        let result = TerminalSupervisionCoordinator(timing: timing).run(
            plan: fixture.plan, driver: driver, clock: clock
        )
        check(driver.signalled == [SIGTERM], "stream read failure initiates best-effort TERM")
        check(driver.discardRequested, "uncertain result keeps pipe readers draining while discarding output")
        check(result.state.outcome == .terminationUnknown, "stream read failure never becomes success after cancellation")
        check(result.temporaryDirectory == .deferredTerminationUnknown, "stream read failure preserves TMPDIR")
        check(FileManager.default.fileExists(atPath: path), "stream-failure TMPDIR remains present")
        try? FileManager.default.removeItem(atPath: path)
        try? FileManager.default.removeItem(atPath: fixture.homePath)
    } catch {
        failures.append("stream-read-failure fixture failed: \(error)")
    }

    // A failed wait is not reinterpreted as reaping and cannot safely signal a possibly reused PID.
    do {
        let fixture = try TerminalCoordinatorFixture.make()
        let path = fixture.temporaryDirectory.path
        let clock = TerminalFakeClock()
        let driver = TerminalFakeDriver(
            clock: clock,
            events: [.observation(.childWaitFailed(errno: ECHILD))]
        )
        let result = TerminalSupervisionCoordinator(timing: timing).run(
            plan: fixture.plan, driver: driver, clock: clock
        )
        check(driver.signalled.isEmpty, "wait failure never signals after reaping status becomes unknown")
        check(result.state.outcome == .terminationUnknown, "wait failure remains unknown and is never treated as reaped")
        check(result.temporaryDirectory == .deferredTerminationUnknown, "wait failure preserves TMPDIR")
        check(FileManager.default.fileExists(atPath: path), "wait-failure TMPDIR remains present")
        try? FileManager.default.removeItem(atPath: path)
        try? FileManager.default.removeItem(atPath: fixture.homePath)
    } catch {
        failures.append("wait-failure fixture failed: \(error)")
    }


    // An observed group absence is terminal: no later probe may touch the PGID.
    do {
        let fixture = try TerminalCoordinatorFixture.make()
        let clock = TerminalFakeClock()
        let driver = TerminalFakeDriver(
            clock: clock,
            events: [
                .observation(.childExited(code: 0)),
                .observation(.processGroupAbsent),
                .observation(.stdoutEOF)
            ],
            probes: [.present, .present]
        )
        let result = TerminalSupervisionCoordinator(timing: timing).run(
            plan: fixture.plan, driver: driver, clock: clock
        )
        check(result.state.outcome == .terminationUnknown,
              "missing stderr after EOF is preserved even after group absence")
        check(driver.probes == [.present],
              "coordinator never probes again after terminal group-absence observation")
        try? FileManager.default.removeItem(atPath: fixture.temporaryDirectory.path)
        try? FileManager.default.removeItem(atPath: fixture.homePath)
    } catch {
        failures.append("terminal-group-absence fixture failed: \(error)")
    }

    return failures.isEmpty
        ? "PASS: \(passed) Terminal supervision coordinator checks"
        : "FAIL: \(passed) passed; " + failures.joined(separator: "; ")
}
#endif


#if DEBUG
func runDarwinTerminalProcessDriverChecks() -> String {
    var passed = 0
    var failures: [String] = []
    func check(_ condition: Bool, _ name: String) {
        if condition { passed += 1 } else { failures.append(name) }
    }

    var closeOnExecPipe: [Int32] = [-1, -1]
    let pipeCreated = DarwinTerminalProcessDriver.createCloseOnExecPipe(&closeOnExecPipe)
    check(pipeCreated, "pipe endpoints are created with atomic close-on-exec")
    if pipeCreated {
        let readFlags = fcntl(closeOnExecPipe[0], F_GETFD)
        let writeFlags = fcntl(closeOnExecPipe[1], F_GETFD)
        check(readFlags >= 0 && writeFlags >= 0 &&
              (readFlags & FD_CLOEXEC) != 0 && (writeFlags & FD_CLOEXEC) != 0,
              "both pipe endpoints have FD_CLOEXEC before any later setup")
        _ = close(closeOnExecPipe[0])
        _ = close(closeOnExecPipe[1])
    }

    do {
        let fixture = try TerminalCoordinatorFixture.make(
            command: "printf 'driver-out'; printf 'driver-err' >&2"
        )
        defer { fixture.removeFixture() }

        let driver = DarwinTerminalProcessDriver(queueLimit: 8, readChunkSize: 1024)
        let clock = try SystemTerminalMonotonicClock()
        let deadline = clock.nowNanoseconds.addingReportingOverflow(5_000_000_000)
        let absoluteDeadline = deadline.overflow ? UInt64.max : deadline.partialValue

        let spawn = driver.spawn(fixture.plan)
        guard case let .spawned(pid) = spawn else {
            failures.append("synthetic zsh child failed to spawn: \(spawn)")
            return "FAIL: \(passed) passed; " + failures.joined(separator: "; ")
        }
        check(pid > 0, "spawn returns a positive direct-child PID")

        // Exercise the thread-safe cancellation queue without signaling the
        // harmless fixture child; duplicate requests must coalesce.
        driver.requestCancellation()
        driver.requestCancellation()

        var stdout = Data()
        var stderr = Data()
        var childExitCode: Int32?
        var stdoutEOF = false
        var stderrEOF = false
        var cancellationEvents = 0
        var readFailure = false

        while clock.nowNanoseconds < absoluteDeadline &&
              (childExitCode == nil || !stdoutEOF || !stderrEOF) {
            guard let event = driver.nextEvent(untilMonotonicNanoseconds: absoluteDeadline) else {
                break
            }
            switch event {
            case let .stdoutBytes(bytes):
                stdout.append(bytes)
            case let .stderrBytes(bytes):
                stderr.append(bytes)
            case .cancellationRequested:
                cancellationEvents += 1
            case let .observation(observation):
                switch observation {
                case let .childExited(code): childExitCode = code
                case .stdoutEOF: stdoutEOF = true
                case .stderrEOF: stderrEOF = true
                case .stdoutReadFailed, .stderrReadFailed, .childWaitFailed:
                    readFailure = true
                default: break
                }
            case .driverFailed:
                readFailure = true
            case .deadlineReached:
                break
            }
        }

        check(childExitCode == 0, "direct child is waited and reaped with exit status zero")
        check(stdoutEOF && stderrEOF, "stdout and stderr are independently drained to EOF")
        check(stdout == Data("driver-out".utf8), "stdout bytes arrive intact")
        check(stderr == Data("driver-err".utf8), "stderr bytes arrive intact")
        check(cancellationEvents == 1, "concurrent cancellation requests are coalesced")
        check(!readFailure, "no wait or pipe-read failure is observed")

        var groupResult = driver.probeProcessGroup(pid: pid)
        let groupDeadline = clock.nowNanoseconds.addingReportingOverflow(1_000_000_000)
        let groupEnd = groupDeadline.overflow ? UInt64.max : groupDeadline.partialValue
        while groupResult == .present && clock.nowNanoseconds < groupEnd {
            usleep(5_000)
            groupResult = driver.probeProcessGroup(pid: pid)
        }
        check(groupResult == .absent, "read-only process-group probe observes group absence")
        check(driver.signalProcessGroup(pid: pid, signal: SIGTERM) == .noSuchProcess,
              "signal after direct-child reaping/group absence is rejected without kill")

    } catch {
        failures.append("synthetic driver fixture failed: \(error)")
    }

    // Reaping state and its event must be published atomically with respect
    // to concurrent cancellation. Once didReapChildForTesting() is true, a
    // later cancellation event must never overtake the child-exit event.
    do {
        let fixture = try TerminalCoordinatorFixture.make(command: "true")
        defer { fixture.removeFixture() }
        let driver = DarwinTerminalProcessDriver()
        let clock = try SystemTerminalMonotonicClock()
        let deadlineResult = clock.nowNanoseconds.addingReportingOverflow(3_000_000_000)
        let deadline = deadlineResult.overflow ? UInt64.max : deadlineResult.partialValue
        guard case .spawned = driver.spawn(fixture.plan) else {
            failures.append("reaping/cancellation ordering fixture failed to spawn")
            return "FAIL: \\(passed) passed; " + failures.joined(separator: "; ")
        }
        while !driver.didReapChildForTesting() && clock.nowNanoseconds < deadline {
            usleep(500)
        }
        let observedReap = driver.didReapChildForTesting()
        driver.requestCancellation()

        var childExitIndex: Int?
        var cancellationIndex: Int?
        var stdoutEOF = false
        var stderrEOF = false
        var eventIndex = 0
        while clock.nowNanoseconds < deadline &&
              (childExitIndex == nil || cancellationIndex == nil || !stdoutEOF || !stderrEOF) {
            guard let event = driver.nextEvent(untilMonotonicNanoseconds: deadline) else { break }
            switch event {
            case .cancellationRequested:
                cancellationIndex = eventIndex
            case let .observation(observation):
                switch observation {
                case .childExited, .childSignaled: childExitIndex = eventIndex
                case .stdoutEOF: stdoutEOF = true
                case .stderrEOF: stderrEOF = true
                default: break
                }
            default: break
            }
            eventIndex += 1
        }
        check(observedReap, "driver exposes direct-child reaping before the cancellation race is injected")
        check(childExitIndex != nil && cancellationIndex != nil &&
              childExitIndex! < cancellationIndex!,
              "child-reap event is queued before cancellation requested after reaping")
        check(stdoutEOF && stderrEOF,
              "both reader completions remain observable after the reaping/cancellation race")
    } catch {
        failures.append("reaping/cancellation ordering fixture failed: \\(error)")
    }

    // Cancellation is the only event expected while these sleeping children
    // run. Verify it wakes a blocked wait, and that a request made immediately
    // after a wait deadline remains queued for the next poll.
    do {
        func cancellationWakeFixture(
            requestDuringWait: Bool
        ) throws -> (firstWaitReceivedCancellation: Bool,
                     firstWaitTimedOut: Bool,
                     laterWaitReceivedCancellation: Bool,
                     childAndReadersFinished: Bool) {
            let fixture = try TerminalCoordinatorFixture.make(command: "sleep 5")
            let driver = DarwinTerminalProcessDriver()
            let clock = try SystemTerminalMonotonicClock()
            var childPID: Int32?
            defer {
                if let childPID {
                    _ = driver.signalProcessGroup(pid: childPID, signal: SIGKILL)
                    let cleanupDeadline = clock.nowNanoseconds.addingReportingOverflow(2_000_000_000)
                    let cleanupEnd = cleanupDeadline.overflow ? UInt64.max : cleanupDeadline.partialValue
                    while !driver.didReapChildForTesting() && clock.nowNanoseconds < cleanupEnd {
                        usleep(1_000)
                    }
                }
                fixture.removeFixture()
            }
            guard case let .spawned(pid) = driver.spawn(fixture.plan) else {
                throw TerminalSpawnPlanError.temporaryDirectoryChanged
            }
            childPID = pid

            let firstWaitDuration: UInt64 = requestDuringWait ? 1_000_000_000 : 20_000_000
            let firstDeadlineResult = clock.nowNanoseconds.addingReportingOverflow(firstWaitDuration)
            let firstDeadline = firstDeadlineResult.overflow ? UInt64.max : firstDeadlineResult.partialValue
            if requestDuringWait {
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(20)) {
                    driver.requestCancellation()
                }
            }
            let firstEvent = driver.nextEvent(untilMonotonicNanoseconds: firstDeadline)
            let firstWaitReceivedCancellation = firstEvent == .cancellationRequested
            let firstWaitTimedOut = firstEvent == nil
            if !requestDuringWait { driver.requestCancellation() }
            let laterEvent: TerminalProcessDriverEvent?
            if firstWaitReceivedCancellation {
                laterEvent = firstEvent
            } else {
                let laterDeadlineResult = clock.nowNanoseconds.addingReportingOverflow(1_000_000_000)
                let laterDeadline = laterDeadlineResult.overflow ? UInt64.max : laterDeadlineResult.partialValue
                laterEvent = driver.nextEvent(untilMonotonicNanoseconds: laterDeadline)
            }
            let laterWaitReceivedCancellation = laterEvent == .cancellationRequested
            let signalWasSent = driver.signalProcessGroup(pid: pid, signal: SIGKILL) == .sent

            let finishDeadlineResult = clock.nowNanoseconds.addingReportingOverflow(2_000_000_000)
            let finishDeadline = finishDeadlineResult.overflow ? UInt64.max : finishDeadlineResult.partialValue
            var childSignaled = false
            var stdoutEOF = false
            var stderrEOF = false
            while clock.nowNanoseconds < finishDeadline &&
                  (!childSignaled || !stdoutEOF || !stderrEOF) {
                guard let event = driver.nextEvent(untilMonotonicNanoseconds: finishDeadline) else { break }
                if case let .observation(observation) = event {
                    switch observation {
                    case .childSignaled(signal: SIGKILL): childSignaled = true
                    case .stdoutEOF: stdoutEOF = true
                    case .stderrEOF: stderrEOF = true
                    default: break
                    }
                }
            }
            return (firstWaitReceivedCancellation, firstWaitTimedOut,
                    laterWaitReceivedCancellation,
                    signalWasSent && childSignaled && stdoutEOF && stderrEOF)
        }

        let duringWait = try cancellationWakeFixture(requestDuringWait: true)
        check(duringWait.firstWaitReceivedCancellation,
              "cancellation request wakes a driver blocked in nextEvent")
        check(duringWait.childAndReadersFinished,
              "woken cancellation event can be followed by safe termination and both reader completions")

        let afterDeadline = try cancellationWakeFixture(requestDuringWait: false)
        check(afterDeadline.firstWaitTimedOut,
              "bounded driver wait returns nil when its deadline expires without an event")
        check(afterDeadline.laterWaitReceivedCancellation,
              "cancellation queued at the wait/deadline boundary is delivered by the next poll")
        check(afterDeadline.childAndReadersFinished,
              "deadline-boundary cancellation remains actionable while the child is unreaped")
    } catch {
        failures.append("cancellation wake/deadline fixture failed: \(error)")
    }

    // Exercise the real spawn adapter when the parent starts with all three
    // standard descriptors closed. pipe()/open() then reuse descriptors 0-2;
    // the adapter must relocate them before adding dup2/addclose actions.
    do {
        let fixture = try TerminalCoordinatorFixture.make(
            command: "printf 'low-fd-out'; printf 'low-fd-err' >&2"
        )
        defer { fixture.removeFixture() }
        let driver = DarwinTerminalProcessDriver()
        let clock = try SystemTerminalMonotonicClock()
        var savedDescriptors: [Int32] = []
        var standardDescriptorsClosed = false

        func restoreStandardDescriptors() {
            if standardDescriptorsClosed {
                for (index, saved) in savedDescriptors.enumerated() {
                    if dup2(saved, Int32(index)) < 0 {
                        failures.append("failed to restore standard descriptor \(index)")
                    }
                    close(saved)
                }
            } else {
                for saved in savedDescriptors { close(saved) }
            }
            savedDescriptors.removeAll()
            standardDescriptorsClosed = false
        }
        defer { restoreStandardDescriptors() }

        var saveFailed = false
        for descriptor in Int32(0)...Int32(2) {
            let saved = fcntl(descriptor, F_DUPFD_CLOEXEC, 10)
            guard saved >= 0 else {
                saveFailed = true
                break
            }
            savedDescriptors.append(saved)
        }

        if saveFailed {
            failures.append("could not preserve original standard descriptors for low-FD fixture")
            restoreStandardDescriptors()
        } else {
            fflush(nil)
            for descriptor in Int32(0)...Int32(2) { close(descriptor) }
            standardDescriptorsClosed = true

            let spawnResult = driver.spawn(fixture.plan)
            restoreStandardDescriptors()

            switch spawnResult {
            case let .spawned(pid):
                let deadlineResult = clock.nowNanoseconds.addingReportingOverflow(5_000_000_000)
                let deadline = deadlineResult.overflow ? UInt64.max : deadlineResult.partialValue
                var stdout = Data()
                var stderr = Data()
                var exitCode: Int32?
                var stdoutEOF = false
                var stderrEOF = false

                while clock.nowNanoseconds < deadline &&
                      (exitCode == nil || !stdoutEOF || !stderrEOF) {
                    guard let event = driver.nextEvent(untilMonotonicNanoseconds: deadline) else {
                        break
                    }
                    switch event {
                    case let .stdoutBytes(bytes): stdout.append(bytes)
                    case let .stderrBytes(bytes): stderr.append(bytes)
                    case let .observation(observation):
                        switch observation {
                        case let .childExited(code): exitCode = code
                        case .stdoutEOF: stdoutEOF = true
                        case .stderrEOF: stderrEOF = true
                        default: break
                        }
                    default: break
                    }
                }

                check(exitCode == 0, "spawn succeeds when parent standard descriptors are closed")
                check(stdoutEOF && stderrEOF, "low-FD spawn independently drains both child streams")
                check(stdout == Data("low-fd-out".utf8) && stderr == Data("low-fd-err".utf8),
                      "low-FD spawn preserves child stdout/stderr routing")
                check(driver.probeProcessGroup(pid: pid) == .absent,
                      "low-FD child process group is independently observed absent")
            case let .failed(code):
                failures.append("low-FD spawn failed with errno \(code)")
            case .unknown:
                failures.append("low-FD spawn returned an unknown disposition")
            }
        }
    } catch {
        failures.append("low-FD driver fixture failed: \(error)")
    }

    return failures.isEmpty
        ? "PASS: \(passed) Darwin Terminal process-driver checks"
        : "FAIL: \(passed) passed; " + failures.joined(separator: "; ")
}
#endif


#if DEBUG
func runDarwinTerminalCoordinatorIntegrationChecks() -> String {
    var passed = 0
    var failures: [String] = []
    func check(_ condition: Bool, _ name: String) {
        if condition { passed += 1 } else { failures.append(name) }
    }

    // Deterministically queue cancellation before spawn, then hold the
    // coordinator outside its event loop until waitpid has published the
    // already-exited child's event behind that cancellation.
    do {
        let fixture = try TerminalCoordinatorFixture.make(command: "true")
        defer { fixture.removeFixture() }
        let driver = TerminalPrequeuedCancellationDriver()
        let clock = try SystemTerminalMonotonicClock()
        let timing = TerminalSupervisionTiming(
            executionTimeoutNanoseconds: 2_000_000_000,
            terminationGraceNanoseconds: 100_000_000,
            streamDrainTimeoutNanoseconds: 1_000_000_000,
            processGroupDrainTimeoutNanoseconds: 1_000_000_000
        )
        let result = TerminalSupervisionCoordinator(timing: timing).run(
            plan: fixture.plan,
            driver: driver,
            clock: clock
        )
        check(driver.waitObserverPublishedBeforeSpawnReturned,
              "test queues cancellation before the delayed child-reap observation")
        check(driver.signalResults == [.noSuchProcess],
              "cancellation cannot signal after the driver has already reaped the child")
        check(result.state.child == .exited(0) && result.state.processGroup == .absent,
              "coordinator consumes the delayed child-reap event after pending group absence")
        check(result.state.stdout == .eof && result.state.stderr == .eof,
              "coordinator still waits for both reader EOF observations")
        check(result.state.outcome == .completedAfterCancellationRequestWithUnknownDescendantLifetime(exitCode: 0),
              "prequeued cancellation does not turn a normal exit into termination uncertainty")
        check(result.temporaryDirectory == .deferredDescendantLifetimeUnknown,
              "resolved real-driver cancellation race retains descendant-lifetime uncertainty")
    } catch {
        failures.append("prequeued cancellation/child-reap integration fixture failed: \(error)")
    }

    do {
        let fixture = try TerminalCoordinatorFixture.make(
            command: "printf 'coordinator-out'; printf 'coordinator-err' >&2"
        )
        defer { fixture.removeFixture() }
        let driver = DarwinTerminalProcessDriver()
        let clock = try SystemTerminalMonotonicClock()
        let timing = TerminalSupervisionTiming(
            executionTimeoutNanoseconds: 5_000_000_000,
            terminationGraceNanoseconds: 100_000_000,
            streamDrainTimeoutNanoseconds: 1_000_000_000,
            processGroupDrainTimeoutNanoseconds: 1_000_000_000
        )
        let result = TerminalSupervisionCoordinator(timing: timing).run(
            plan: fixture.plan,
            driver: driver,
            clock: clock
        )
        check(result.state.outcome == .completedWithUnknownDescendantLifetime(exitCode: 0),
              "direct command success is separate from unknown descendant lifetime")
        check(result.output.stdout == Data("coordinator-out".utf8) &&
              result.output.stderr == Data("coordinator-err".utf8),
              "coordinator preserves both independently captured streams")
        check(result.temporaryDirectory == .deferredDescendantLifetimeUnknown,
              "coordinator preserves empty TMPDIR when arbitrary descendant lifetime is unprovable")
        check(FileManager.default.fileExists(atPath: fixture.temporaryDirectory.path),
              "deferred TMPDIR remains present after direct command success")
    } catch {
        failures.append("driver/coordinator integration fixture failed: \(error)")
    }

    // A descendant that calls setsid() escapes the tracked process group but
    // keeps inherited output pipes open. Group absence alone must not permit
    // success or TMPDIR cleanup; the stream deadline must preserve the path.
    do {
        let pidPath = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShermanSt-escaped-descendant-\(UUID().uuidString).pid")
            .path
        let pythonSource = """
        import os, sys, time
        child = os.fork()
        if child == 0:
            os.setsid()
            with open(sys.argv[1], "w") as stream:
                stream.write(str(os.getpid()))
            time.sleep(3)
            os._exit(0)
        os._exit(0)
        """
        let command = "/usr/bin/python3 -c '\(pythonSource)' '\(pidPath)'"
        let escapedFixture = try TerminalCoordinatorFixture.make(command: command)
        let escapedTemporaryPath = escapedFixture.temporaryDirectory.path
        var escapedChildPID: Int32?
        defer {
            if let escapedChildPID { _ = kill(escapedChildPID, SIGKILL) }
            try? FileManager.default.removeItem(atPath: pidPath)
            try? FileManager.default.removeItem(atPath: escapedTemporaryPath)
            escapedFixture.removeFixture()
        }

        var driver: DarwinTerminalProcessDriver? = DarwinTerminalProcessDriver()
        weak var weakDriver = driver
        let clock = try SystemTerminalMonotonicClock()
        let timing = TerminalSupervisionTiming(
            executionTimeoutNanoseconds: 2_000_000_000,
            terminationGraceNanoseconds: 50_000_000,
            streamDrainTimeoutNanoseconds: 200_000_000,
            processGroupDrainTimeoutNanoseconds: 200_000_000
        )
        let result = TerminalSupervisionCoordinator(timing: timing).run(
            plan: escapedFixture.plan,
            driver: driver!,
            clock: clock
        )

        check(result.state.processGroup == .absent,
              "tracked process group can be absent while an escaped descendant remains")
        check(result.state.outcome == .terminationUnknown &&
              (result.state.stdout == .drainTimedOut || result.state.stderr == .drainTimedOut),
              "open inherited pipes prevent success after escaped-descendant group absence")
        check(result.temporaryDirectory == .deferredTerminationUnknown,
              "escaped descendant uncertainty preserves the private TMPDIR")
        check(FileManager.default.fileExists(atPath: escapedTemporaryPath),
              "preserved TMPDIR remains present while escaped descendant may be alive")

        var pidFileText: String?
        for _ in 0..<200 {
            if let value = try? String(contentsOfFile: pidPath, encoding: .utf8) {
                pidFileText = value
                break
            }
            usleep(5_000)
        }
        if let pidFileText,
           let value = Int32(pidFileText.trimmingCharacters(in: .whitespacesAndNewlines)),
           value > 0 {
            escapedChildPID = value
            check(kill(value, 0) == 0,
                  "escaped descendant is still alive after coordinator returns")
            driver = nil
            check(weakDriver != nil,
                  "pipe-reader tasks retain the driver after the coordinator releases ownership")
            let killSucceeded = kill(value, SIGKILL) == 0 || errno == ESRCH
            check(killSucceeded, "test cleanup can terminate the synthetic escaped descendant")
            let releaseDeadline = DispatchTime.now() + .seconds(2)
            while weakDriver != nil && DispatchTime.now() < releaseDeadline {
                usleep(5_000)
            }
            check(weakDriver == nil,
                  "driver ownership is released after delayed pipe readers reach EOF")
            weakDriver = nil
        } else {
            failures.append("escaped descendant PID was not published for test cleanup")
            driver = nil
            weakDriver = nil
        }

    } catch {
        failures.append("escaped-descendant fixture failed: \(error)")
    }

    // Stress completion ordering with both readers active, a deliberately
    // tiny event queue, and enough output to force reader backpressure. The
    // child-exit observation may be enqueued before or after either EOF; the
    // coordinator must not return until both readers have a terminal result.
    do {
        let pythonSource = """
        import os, threading
        payload = bytes([120]) * 4096
        def write_all(fd):
            for _ in range(256):
                view = memoryview(payload)
                while view:
                    written = os.write(fd, view)
                    view = view[written:]
        out = threading.Thread(target=write_all, args=(1,))
        err = threading.Thread(target=write_all, args=(2,))
        out.start()
        err.start()
        out.join()
        err.join()
        """
        let command = "/usr/bin/python3 -c '\(pythonSource)'"
        let stressFixture = try TerminalCoordinatorFixture.make(command: command)
        defer { stressFixture.removeFixture() }
        let stressDriver = DarwinTerminalProcessDriver(queueLimit: 8, readChunkSize: 1024)
        let stressClock = try SystemTerminalMonotonicClock()
        let stressTiming = TerminalSupervisionTiming(
            executionTimeoutNanoseconds: 10_000_000_000,
            terminationGraceNanoseconds: 100_000_000,
            streamDrainTimeoutNanoseconds: 3_000_000_000,
            processGroupDrainTimeoutNanoseconds: 1_000_000_000
        )
        let stressResult = TerminalSupervisionCoordinator(timing: stressTiming).run(
            plan: stressFixture.plan,
            driver: stressDriver,
            clock: stressClock
        )
        let expectedBytes: UInt64 = 2 * 1024 * 1024
        check(stressDriver.didSaturateOutputQueueForTesting(),
              "dual-stream completion fixture saturates the bounded event queue")
        check(stressResult.state.child == .exited(0),
              "dual-stream completion fixture observes direct-child reaping")
        check(stressResult.state.stdout == .eof && stressResult.state.stderr == .eof,
              "coordinator waits for both pipe-reader EOF observations regardless of event order")
        check(stressResult.state.processGroup == .absent,
              "coordinator independently observes group absence after child reaping")
        check(stressResult.output.totalBytesRead == expectedBytes,
              "both readers drain all bytes despite the shared retention cap")
        check(stressResult.output.retainedByteCount == TerminalOutputCapture.defaultRetentionLimit &&
              stressResult.output.truncated,
              "coordinator retains only the bounded prefix while accounting for complete output")
        check(stressResult.state.outcome == .completedWithUnknownDescendantLifetime(exitCode: 0),
              "reader/reaper interleaving completes without an early unknown-termination return")
        check(stressResult.temporaryDirectory == .deferredDescendantLifetimeUnknown,
              "complete tracked observations still preserve TMPDIR for unknown descendant lifetime")
    } catch {
        failures.append("dual-stream/reaper stress fixture failed: \(error)")
    }

    // Let stdout reach EOF well before stderr starts a large write. The
    // stderr reader must still saturate/drain the shared queue without
    // starving the already-completed stdout reader or losing byte accounting.
    do {
        let pythonSource = """
        import os, time
        os.write(1, b"early-stdout")
        os.close(1)
        time.sleep(0.05)
        payload = bytes([120]) * 4096
        for _ in range(512):
            view = memoryview(payload)
            while view:
                written = os.write(2, view)
                view = view[written:]
        """
        let command = "/usr/bin/python3 -c '\(pythonSource)'"
        let fixture = try TerminalCoordinatorFixture.make(command: command)
        defer { fixture.removeFixture() }
        let driver = DarwinTerminalProcessDriver(queueLimit: 8, readChunkSize: 1024)
        let clock = try SystemTerminalMonotonicClock()
        let timing = TerminalSupervisionTiming(
            executionTimeoutNanoseconds: 10_000_000_000,
            terminationGraceNanoseconds: 100_000_000,
            streamDrainTimeoutNanoseconds: 3_000_000_000,
            processGroupDrainTimeoutNanoseconds: 1_000_000_000
        )
        let result = TerminalSupervisionCoordinator(timing: timing).run(
            plan: fixture.plan,
            driver: driver,
            clock: clock
        )
        let expectedBytes: UInt64 = 12 + 2 * 1024 * 1024
        check(driver.didSaturateOutputQueueForTesting(),
              "stderr backpressure fixture saturates the shared event queue after stdout EOF")
        check(result.state.stdout == .eof && result.state.stderr == .eof,
              "early stdout EOF and delayed stderr EOF are both observed")
        check(result.state.child == .exited(0) && result.state.processGroup == .absent,
              "early-reader completion does not replace child reaping or group observation")
        check(result.output.stdout == Data("early-stdout".utf8),
              "stdout bytes preceding its early EOF remain intact")
        check(result.output.totalBytesRead == expectedBytes,
              "stderr continues draining and accounting after stdout has reached EOF")
        check(result.output.retainedByteCount == TerminalOutputCapture.defaultRetentionLimit &&
              result.output.truncated && result.output.stderr.prefix(32) == Data(repeating: 120, count: 32),
              "combined retention remains bounded while the stderr prefix is retained")
        check(result.state.outcome == .completedWithUnknownDescendantLifetime(exitCode: 0) &&
              result.temporaryDirectory == .deferredDescendantLifetimeUnknown,
              "one reader reaching EOF early does not trigger premature completion or TMPDIR cleanup")
    } catch {
        failures.append("early-stdout/late-stderr fixture failed: \(error)")
    }

    // Request cancellation while both readers are backpressured by a tiny
    // queue. The request must be serialized into the same event stream as
    // child-reap/EOF observations, TERM must precede reaping, and the
    // coordinator must continue draining both pipes after cancellation.
    do {
        let pythonSource = """
        import os, threading, time
        payload = bytes([120]) * 4096
        def write_all(fd):
            for _ in range(4096):
                view = memoryview(payload)
                while view:
                    written = os.write(fd, view)
                    view = view[written:]
        out = threading.Thread(target=write_all, args=(1,))
        err = threading.Thread(target=write_all, args=(2,))
        out.start()
        err.start()
        out.join()
        err.join()
        time.sleep(5)
        """
        let command = "/usr/bin/python3 -c '\(pythonSource)'"
        let cancelFixture = try TerminalCoordinatorFixture.make(command: command)
        defer { cancelFixture.removeFixture() }
        let cancelDriver = DarwinTerminalProcessDriver(queueLimit: 8, readChunkSize: 1024)
        let cancelClock = try SystemTerminalMonotonicClock()
        let cancelTiming = TerminalSupervisionTiming(
            executionTimeoutNanoseconds: 10_000_000_000,
            terminationGraceNanoseconds: 250_000_000,
            streamDrainTimeoutNanoseconds: 3_000_000_000,
            processGroupDrainTimeoutNanoseconds: 1_000_000_000
        )
        DispatchQueue.global(qos: .userInitiated).async {
            let requestDeadline = DispatchTime.now() + .seconds(3)
            while DispatchTime.now() < requestDeadline {
                if cancelDriver.didSaturateOutputQueueForTesting() {
                    cancelDriver.requestCancellation()
                    return
                }
                usleep(1_000)
            }
            cancelDriver.requestCancellation()
        }
        let cancelResult = TerminalSupervisionCoordinator(timing: cancelTiming).run(
            plan: cancelFixture.plan,
            driver: cancelDriver,
            clock: cancelClock
        )
        check(cancelDriver.didSaturateOutputQueueForTesting(),
              "cancellation fixture reaches reader backpressure before the request")
        check(cancelResult.state.escalation == .termSent,
              "queued cancellation is consumed and TERM is recorded before child reaping")
        check(cancelResult.state.child == .signaled(SIGTERM),
              "direct child is reaped with the TERM disposition")
        check(cancelResult.state.stdout == .eof && cancelResult.state.stderr == .eof,
              "both pipe readers finish draining after cancellation")
        check(cancelResult.state.processGroup == .absent,
              "cancelled operation independently observes process-group absence")
        check(cancelResult.output.totalBytesRead > 0,
              "pipe readers continue accounting for bytes while cancellation is processed")
        check(cancelResult.state.outcome == .cancelledWithUnknownDescendantLifetime(signal: SIGTERM),
              "cancellation result remains distinct from descendant-lifetime certainty")
        check(cancelResult.temporaryDirectory == .deferredDescendantLifetimeUnknown,
              "cancelled child still cannot authorize TMPDIR reclamation")
    } catch {
        failures.append("backpressured cancellation fixture failed: \(error)")
    }

    return failures.isEmpty
        ? "PASS: \(passed) Darwin Terminal coordinator integration checks"
        : "FAIL: \(passed) passed; " + failures.joined(separator: "; ")
}
#endif


#if DEBUG
func runDarwinTerminalDriverDiscardChecks() -> String {
    var passed = 0
    var failures: [String] = []
    func check(_ condition: Bool, _ name: String) {
        if condition { passed += 1 } else { failures.append(name) }
    }

    do {
        // Both independently scheduled readers must become blocked on the
        // intentionally tiny shared queue before discard. Discard must wake
        // every blocked reader and let both pipes drain through EOF.
        let pythonSource = """
        import os, threading
        payload = bytes([120]) * 4096
        def write_all(fd):
            for _ in range(1280):
                view = memoryview(payload)
                while view:
                    written = os.write(fd, view)
                    view = view[written:]
        out = threading.Thread(target=write_all, args=(1,))
        err = threading.Thread(target=write_all, args=(2,))
        out.start()
        err.start()
        out.join()
        err.join()
        """
        let fixture = try TerminalCoordinatorFixture.make(
            command: "/usr/bin/python3 -c '\(pythonSource)'"
        )
        defer { fixture.removeFixture() }
        let driver = DarwinTerminalProcessDriver(queueLimit: 8, readChunkSize: 1024)
        let clock = try SystemTerminalMonotonicClock()
        let deadlineResult = clock.nowNanoseconds.addingReportingOverflow(8_000_000_000)
        let deadline = deadlineResult.overflow ? UInt64.max : deadlineResult.partialValue
        guard case let .spawned(pid) = driver.spawn(fixture.plan) else {
            failures.append("large synthetic stream child failed to spawn")
            return "FAIL: \(passed) passed; " + failures.joined(separator: "; ")
        }

        let saturationDeadline = DispatchTime.now() + .seconds(3)
        while !driver.didBothReadersBlockForTesting() && DispatchTime.now() < saturationDeadline {
            usleep(1_000)
        }
        let queueDidSaturate = driver.didSaturateOutputQueueForTesting()
        let bothReadersBlocked = driver.didBothReadersBlockForTesting()
        let queuedOutputBytes = driver.queuedOutputByteCountForTesting()
        driver.discardOutputAndContinueDraining()

        var childExitCode: Int32?
        var stdoutEOF = false
        var stderrEOF = false
        var retainedOutputEvents = 0
        var failed = false
        while clock.nowNanoseconds < deadline &&
              (childExitCode == nil || !stdoutEOF || !stderrEOF) {
            guard let event = driver.nextEvent(untilMonotonicNanoseconds: deadline) else {
                break
            }
            switch event {
            case .stdoutBytes, .stderrBytes:
                retainedOutputEvents += 1
            case let .observation(observation):
                switch observation {
                case let .childExited(code): childExitCode = code
                case .stdoutEOF: stdoutEOF = true
                case .stderrEOF: stderrEOF = true
                case .stdoutReadFailed, .stderrReadFailed, .childWaitFailed: failed = true
                default: break
                }
            case .driverFailed:
                failed = true
            case .cancellationRequested, .deadlineReached:
                break
            }
        }

        check(queueDidSaturate, "fixture reaches the configured bounded queue before discard")
        check(bothReadersBlocked,
              "stdout and stderr readers both block on the shared queue before discard")
        check(queuedOutputBytes <= 8 * 1024,
              "queued output bytes never exceed queueLimit multiplied by readChunkSize")
        check(childExitCode == 0, "child completes after output queue discard")
        check(stdoutEOF && stderrEOF, "both readers continue to EOF after discard")
        check(retainedOutputEvents == 0, "discarded output chunks are not re-enqueued")
        check(!failed && driver.probeProcessGroup(pid: pid) == .absent,
              "discard-and-drain completes without read/wait failure and group is absent")
    } catch {
        failures.append("discard-and-drain fixture failed: \(error)")
    }

    return failures.isEmpty
        ? "PASS: \(passed) Darwin Terminal discard-and-drain checks"
        : "FAIL: \(passed) passed; " + failures.joined(separator: "; ")
}
#endif


#if DEBUG
func runDarwinTerminalClosedPipeEscapeChecks() -> String {
    var passed = 0
    var failures: [String] = []
    func check(_ condition: Bool, _ name: String) {
        if condition { passed += 1 } else { failures.append(name) }
    }

    let pidPath = FileManager.default.temporaryDirectory
        .appendingPathComponent("ShermanSt-closed-pipe-descendant-\(UUID().uuidString).pid").path
    do {
        let pythonSource = """
        import os, sys, time
        child = os.fork()
        if child == 0:
            os.setsid()
            marker = os.path.join(os.environ["TMPDIR"], "descendant-still-using-tmpdir")
            with open(marker, "w") as stream:
                stream.write("alive")
            with open(sys.argv[1], "w") as stream:
                stream.write(str(os.getpid()))
            os.close(1)
            os.close(2)
            time.sleep(5)
            os._exit(0)
        os._exit(0)
        """
        let command = "/usr/bin/python3 -c '\(pythonSource)' '\(pidPath)'"
        let fixture = try TerminalCoordinatorFixture.make(command: command)
        let temporaryPath = fixture.temporaryDirectory.path
        var childPID: Int32?
        defer {
            if let childPID { _ = kill(childPID, SIGKILL) }
            try? FileManager.default.removeItem(atPath: pidPath)
            try? FileManager.default.removeItem(atPath: temporaryPath)
            fixture.removeFixture()
        }

        let clock = try SystemTerminalMonotonicClock()
        let timing = TerminalSupervisionTiming(
            executionTimeoutNanoseconds: 2_000_000_000,
            terminationGraceNanoseconds: 50_000_000,
            streamDrainTimeoutNanoseconds: 500_000_000,
            processGroupDrainTimeoutNanoseconds: 500_000_000
        )
        let result = TerminalSupervisionCoordinator(timing: timing).run(
            plan: fixture.plan,
            driver: DarwinTerminalProcessDriver(),
            clock: clock
        )
        check(result.state.processGroup == .absent, "escaped child is outside tracked process group")
        check(result.state.stdout == .eof && result.state.stderr == .eof,
              "escaped child closes both pipes and readers reach EOF")
        check(result.state.outcome == .completedWithUnknownDescendantLifetime(exitCode: 0),
              "direct-child success remains separate from unknown descendant lifetime")
        check(result.temporaryDirectory == .deferredDescendantLifetimeUnknown,
              "TMPDIR cleanup is deferred despite group absence and both pipe EOFs")

        var pidText: String?
        for _ in 0..<200 {
            if let value = try? String(contentsOfFile: pidPath, encoding: .utf8) {
                pidText = value
                break
            }
            usleep(5_000)
        }
        if let pidText,
           let pid = Int32(pidText.trimmingCharacters(in: .whitespacesAndNewlines)),
           pid > 0 {
            childPID = pid
            check(kill(pid, 0) == 0, "escaped descendant is still alive after coordinator returns")
            check(FileManager.default.fileExists(atPath: temporaryPath + "/descendant-still-using-tmpdir"),
                  "escaped descendant has created a marker inside the preserved TMPDIR")
            check(FileManager.default.fileExists(atPath: temporaryPath),
                  "preserved TMPDIR remains present while descendant is alive")
            check(kill(pid, SIGKILL) == 0 || errno == ESRCH,
                  "test cleanup terminates the synthetic escaped descendant")
        } else {
            failures.append("closed-pipe descendant PID was not published")
        }
    } catch {
        failures.append("closed-pipe escape fixture failed: \(error)")
    }

    return failures.isEmpty
        ? "PASS: \(passed) Darwin Terminal closed-pipe escape checks"
        : "FAIL: \(passed) passed; " + failures.joined(separator: "; ")
}
#endif
