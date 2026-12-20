import Darwin
import Foundation
import ShermanStCore

/// Concrete macOS driver for the already-reviewed one-client coordinator.
/// This type is deliberately not installed in normal app composition yet:
/// Platform workspace matching, manual credential entry, and runtime peer
/// attestation acceptance must be completed before a local Connect action is
/// exposed. Tests must never invoke `spawnClient` with the user's tunnel ID.
final class DarwinTunnelClientSupervisorDriver: TunnelClientSupervisorDriver, @unchecked Sendable {
    private enum ProcessInstanceObservation: Equatable {
        case matching
        case gone
        case unknown
    }

    private final class SessionRecord {
        let session: DarwinTunnelPeerSessionDirectory
        var listener: DarwinTunnelPeerSocketListener?
        var process: Process?
        var launch: TunnelClientSupervisorLaunch?
        var launchRecord: TunnelClientLaunchRecord?
        var peer: TunnelClientSupervisorPeer?
        var connection: DarwinTunnelPeerConnection?
        var debugEvents = ["session-created"]

        init(session: DarwinTunnelPeerSessionDirectory) {
            self.session = session
        }
    }

    private let lock = NSLock()
    private var sessions: [String: SessionRecord] = [:]
    private let authority: CanonicalCommitAuthority
    private let credentialStore: DataProtectionKeychainCredentialStore
    private let executablePath: String
    private let toolDispatcher: CanonicalToolDispatcher?

    init(
        authority: CanonicalCommitAuthority,
        credentialStore: DataProtectionKeychainCredentialStore = .runtime,
        executablePath: String = TunnelClientReleasePin.executablePath,
        toolDispatcher: CanonicalToolDispatcher? = nil
    ) {
        self.authority = authority
        self.credentialStore = credentialStore
        self.executablePath = executablePath
        self.toolDispatcher = toolDispatcher
    }

    func prepareSession() -> Result<String, TunnelClientSupervisorDriverFailure> {
        guard !Thread.isMainThread else { return .failure(.sessionPreparation) }
        lock.lock()
        let available = sessions.isEmpty
        lock.unlock()
        guard available else { return .failure(.sessionPreparation) }
        switch DarwinTunnelPeerSessionDirectory.createFromMainBundle() {
        case .failure:
            return .failure(.sessionPreparation)
        case let .success(session):
            let sessionID = session.paths.directory
            lock.lock()
            defer { lock.unlock() }
            guard sessions.isEmpty, sessions[sessionID] == nil else {
                session.preserveAfterUncertainTermination()
                return .failure(.sessionPreparation)
            }
            sessions[sessionID] = SessionRecord(session: session)
            return .success(sessionID)
        }
    }

    func startListener(sessionID: String) -> Result<Void, TunnelClientSupervisorDriverFailure> {
        guard !Thread.isMainThread,
              let record = record(for: sessionID), record.listener == nil else {
            return .failure(.listenerStart)
        }
        let listener = DarwinTunnelPeerSocketListener(socketPath: record.session.paths.peerSocket)
        guard case .success = listener.start() else {
            record.debugEvents.append("listener-start-failed")
            return .failure(.listenerStart)
        }
        record.listener = listener
        record.debugEvents.append("listener-started")
        return .success(())
    }

    func spawnClient(
        sessionID: String,
        generationID: String,
        tunnelID: String
    ) -> TunnelClientSupervisorSpawnOutcome {
        guard !Thread.isMainThread,
              let record = record(for: sessionID),
              record.listener != nil,
              record.process == nil,
              !tunnelID.isEmpty else {
            return .definitelyNotStarted
        }

        let profileDigest: String
        switch record.session.writeProfile(tunnelID: tunnelID) {
        case let .failure(error):
            record.debugEvents.append("profile-write-failed-\(error)")
            return .definitelyNotStarted
        case let .success(digest):
            profileDigest = digest
            record.debugEvents.append("profile-written")
        }

        let plan: DarwinTunnelClientSpawnPlan
        switch DarwinTunnelClientSpawnPlan.build(
            executablePath: executablePath,
            profilePath: record.session.paths.profile,
            profileSHA256: profileDigest,
            ownerUID: record.session.ownerUID
        ) {
        case let .failure(error):
            record.debugEvents.append("spawn-plan-failed-\(error)")
            return .definitelyNotStarted
        case let .success(value):
            plan = value
        }
        switch plan.revalidateBeforeSpawn() {
        case .success:
            record.debugEvents.append("spawn-plan-revalidated")
        case let .failure(error):
            record.debugEvents.append("spawn-plan-revalidation-failed-\(error)")
            return .definitelyNotStarted
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: plan.executablePath)
        process.arguments = Array(plan.arguments.dropFirst())
        process.environment = Dictionary(uniqueKeysWithValues: plan.environment.compactMap { entry in
            guard let separator = entry.firstIndex(of: "=") else { return nil }
            let key = String(entry[..<separator])
            let value = String(entry[entry.index(after: separator)...])
            return (key, value)
        })
        process.currentDirectoryURL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            record.debugEvents.append("process-run-failed")
            return .definitelyNotStarted
        }
        record.debugEvents.append("process-started")

        let clientPID = process.processIdentifier
        guard clientPID > 1,
              let clientStartTime = Self.processStartTime(pid: clientPID) else {
            if process.isRunning { process.terminate() }
            record.debugEvents.append("process-start-identity-unavailable")
            record.session.preserveAfterUncertainTermination()
            return .unknownDisposition
        }

        let launch = TunnelClientSupervisorLaunch(
            sessionID: sessionID,
            generationID: generationID,
            tunnelID: tunnelID,
            clientPID: clientPID,
            clientStartTime: clientStartTime
        )
        let inheritedCredentialKeys = Set(plan.environment.compactMap { entry -> String? in
            guard let separator = entry.firstIndex(of: "=") else { return nil }
            let key = String(entry[..<separator])
            return DarwinTunnelClientSpawnPlan.credentialEnvironmentKeys.contains(key) ? key : nil
        })
        let launchRecord = TunnelClientLaunchRecord(
            appPID: getpid(),
            clientPID: clientPID,
            clientStartTime: clientStartTime,
            uid: record.session.ownerUID,
            executablePath: plan.executablePath,
            executableSHA256: TunnelClientReleasePin.executableSHA256,
            mcpServerExecutablePath: record.session.paths.mcpServerExecutable,
            mcpServerExecutableSHA256: record.session.mcpServerExecutableSHA256,
            profilePath: plan.profilePath,
            profilePathArgument: plan.profilePath,
            profileSHA256: profileDigest,
            tunnelID: tunnelID,
            credentialReferenceID: "runtime-key-ref-v3",
            credentialSource: .fileReference,
            inheritedCredentialEnvironmentKeys: inheritedCredentialKeys
        )
        record.process = process
        record.launch = launch
        record.launchRecord = launchRecord

        // tunnel-client reads the file-backed FIFO after process start. The
        // bounded writer waits for that reader and never puts the key in argv,
        // environment, profile bytes, or process logs.
        switch credentialStore.handoffRuntimeKey(to: record.session) {
        case .success:
            guard process.isRunning else {
                record.debugEvents.append("process-exited-after-key-handoff")
                record.session.preserveAfterUncertainTermination()
                return .unknownDisposition
            }
            record.debugEvents.append("key-handoff-complete")
            return .started(launch)
        case let .failure(error):
            record.debugEvents.append("key-handoff-failed-\(error)")
            if process.isRunning { process.terminate() }
            record.session.preserveAfterUncertainTermination()
            return .unknownDisposition
        }
    }

    func acceptAttestedPeer(
        launch: TunnelClientSupervisorLaunch
    ) -> Result<TunnelClientSupervisorPeer, TunnelClientSupervisorDriverFailure> {
        guard let record = record(for: launch.sessionID) else { return .failure(.peerAttestation) }
        guard record.launch == launch else { record.debugEvents.append("peer-launch-mismatch"); return .failure(.peerAttestation) }
        guard let launchRecord = record.launchRecord else { record.debugEvents.append("peer-launch-record-missing"); return .failure(.peerAttestation) }
        guard let listener = record.listener else { record.debugEvents.append("peer-listener-missing"); return .failure(.peerAttestation) }
        switch listener.acceptAndAttest(launch: launchRecord) {
        case let .failure(error):
            record.debugEvents.append("peer-attestation-failed-\(error)")
            return .failure(.peerAttestation)
        case let .success(connection):
            record.debugEvents.append("peer-attested")
            let context = connection.context
            let peer = TunnelClientSupervisorPeer(
                sessionID: launch.sessionID,
                generationID: launch.generationID,
                tunnelID: launch.tunnelID,
                clientPID: launch.clientPID,
                clientStartTime: launch.clientStartTime,
                childPID: context.childPID,
                childStartTime: context.childStartTime
            )
            record.connection = connection
            record.peer = peer
            return .success(peer)
        }
    }

    func runAdmissionSession(peer: TunnelClientSupervisorPeer) -> TunnelClientSupervisorAdmissionExit {
        guard !Thread.isMainThread,
              let record = record(for: peer.sessionID),
              record.peer == peer,
              let connection = record.connection else {
            return .failed
        }
        let session = DarwinTunnelPeerAdmissionSession(
            connection: connection,
            authority: authority,
            admissionEnabled: toolDispatcher != nil,
            toolDispatcher: toolDispatcher,
            connectionID: .chatGPT(tunnelID: peer.tunnelID)
        )
        switch session.runUntilClosed() {
        case .peerClosed, .locallyClosed:
            record.debugEvents.append("admission-peer-closed")
            return .peerClosed
        case .failed:
            record.debugEvents.append("admission-failed")
            return .failed
        }
    }

    func closePeer() {
        allRecords().first?.connection?.close()
    }

    func closeListener() {
        allRecords().first?.listener?.stop()
    }

    func requestClientStop(launch: TunnelClientSupervisorLaunch) {
        guard let record = record(for: launch.sessionID),
              record.launch == launch else { return }
        if record.peer != nil {
            // Closing the already-attested control socket is the graceful stop
            // request. The helper observes EOF and exits; tunnel-client remains
            // alive to reap it. Do not signal the peer PID: even an immediately
            // preceding start-time check cannot make a later PID signal atomic
            // with respect to child exit and PID reuse.
            record.connection?.close()
            record.debugEvents.append("child-stop-requested-by-peer-close")
            return
        }
        // Without an attested child there is no safe child PID to signal. Stop
        // only the exact tunnel-client instance and preserve the session.
        if let process = record.process,
           process.isRunning,
           Self.processInstanceMatches(pid: launch.clientPID, startTime: launch.clientStartTime) {
            process.terminate()
        }
        record.debugEvents.append("client-stop-requested-without-peer")
    }

    func waitForChildExit(peer: TunnelClientSupervisorPeer) -> TunnelClientSupervisorProcessExit {
        guard !Thread.isMainThread else { return .unknown }
        let deadline = DispatchTime.now().uptimeNanoseconds + 8_000_000_000
        var sawUnknownObservation = false
        while DispatchTime.now().uptimeNanoseconds < deadline {
            switch Self.observeProcessInstance(pid: peer.childPID, startTime: peer.childStartTime) {
            case .gone:
                record(for: peer.sessionID)?.debugEvents.append("child-disappeared")
                return .disappeared
            case .unknown:
                if !sawUnknownObservation {
                    record(for: peer.sessionID)?.debugEvents.append("child-observation-temporarily-unavailable")
                    sawUnknownObservation = true
                }
                usleep(100_000)
            case .matching: usleep(100_000)
            }
        }
        switch Self.observeProcessInstance(pid: peer.childPID, startTime: peer.childStartTime) {
        case .gone:
            record(for: peer.sessionID)?.debugEvents.append("child-disappeared")
            return .disappeared
        case .unknown:
            record(for: peer.sessionID)?.debugEvents.append("child-exit-unknown")
            return .unknown
        case .matching:
            // Do not escalate by signaling a PID after a separate identity
            // observation: the child can exit and its PID can be reused in
            // the gap. The parent is responsible for reaping this child. If
            // graceful termination did not finish, preserve the session and
            // lease rather than risk signaling an unrelated process.
            record(for: peer.sessionID)?.debugEvents.append("child-exit-timeout-preserved")
            return .unknown
        }
    }

    func waitForClientExit(launch: TunnelClientSupervisorLaunch) -> TunnelClientSupervisorProcessExit {
        guard !Thread.isMainThread,
              let record = record(for: launch.sessionID),
              record.launch == launch,
              let process = record.process else { return .unknown }
        let deadline = DispatchTime.now().uptimeNanoseconds + 5_000_000_000
        while process.isRunning && DispatchTime.now().uptimeNanoseconds < deadline {
            usleep(100_000)
        }
        if process.isRunning {
            switch Self.observeProcessInstance(pid: launch.clientPID, startTime: launch.clientStartTime) {
            case .matching:
                // Process is the app's direct child handle. Ask Foundation
                // for a graceful termination; never issue a second raw PID
                // signal after a separate start-time observation.
                process.terminate()
                record.debugEvents.append("client-termination-escalation-requested")
                let terminateDeadline = DispatchTime.now().uptimeNanoseconds + 2_000_000_000
                while process.isRunning && DispatchTime.now().uptimeNanoseconds < terminateDeadline {
                    usleep(50_000)
                }
                guard !process.isRunning else {
                    record.debugEvents.append("client-termination-unconfirmed")
                    return .unknown
                }
            case .gone, .unknown:
                // Foundation still reports a running child, but the kernel
                // identity check cannot authorize a signal. Preserve rather
                // than risk an unbounded wait or a PID-reuse signal.
                return .unknown
            }
        }
        process.waitUntilExit()
        record.debugEvents.append("client-reaped-\(process.terminationStatus)")
        return .reaped(process.terminationStatus)
    }

    func cleanupSession(sessionID: String) -> Bool {
        guard !Thread.isMainThread,
              let record = record(for: sessionID),
              case .success = record.session.cleanupAfterVerifiedExit() else { return false }
        record.debugEvents.append("session-cleaned")
        lock.lock()
        sessions.removeValue(forKey: sessionID)
        lock.unlock()
        return true
    }

    func preserveSession(sessionID: String) {
        guard let record = record(for: sessionID) else { return }
        record.debugEvents.append("session-preserved")
        record.session.preserveAfterUncertainTermination()
    }

    #if DEBUG
    private func debugStatusForChecks() -> String {
        allRecords().first.map { $0.debugEvents.joined(separator: ",") } ?? "no-session-record"
    }
    #endif

    private func record(for sessionID: String) -> SessionRecord? {
        lock.lock()
        defer { lock.unlock() }
        return sessions[sessionID]
    }

    private func allRecords() -> [SessionRecord] {
        lock.lock()
        defer { lock.unlock() }
        return Array(sessions.values)
    }

    private static func processStartTime(pid: pid_t) -> UInt64? {
        guard let info = processInfo(pid: pid) else { return nil }
        let (seconds, overflow) = info.pbi_start_tvsec.multipliedReportingOverflow(by: 1_000_000)
        guard !overflow else { return nil }
        let (result, additionOverflow) = seconds.addingReportingOverflow(info.pbi_start_tvusec)
        return additionOverflow || result == 0 ? nil : result
    }

    private static func processInstanceMatches(pid: pid_t, startTime: UInt64) -> Bool {
        observeProcessInstance(pid: pid, startTime: startTime) == .matching
    }

    private static func observeProcessInstance(pid: pid_t, startTime: UInt64) -> ProcessInstanceObservation {
        // Invalid identities are not proof of process disappearance. Callers
        // must preserve the session whenever the target cannot be identified.
        guard pid > 1 else { return .unknown }
        if let currentStartTime = processStartTime(pid: pid) {
            return currentStartTime == startTime ? .matching : .gone
        }
        if kill(pid, 0) == 0 || errno == EPERM { return .unknown }
        return errno == ESRCH ? .gone : .unknown
    }

    #if DEBUG
    private final class IntegrationResultBox: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: String?
        func set(_ value: String) { lock.lock(); stored = value; lock.unlock() }
        func get() -> String? { lock.lock(); defer { lock.unlock() }; return stored }
    }

    static func runSyntheticIntegrationChecks(
        fakeExecutablePath: String,
        expectedSHA256: String
    ) -> String {
        guard TunnelClientReleasePin.installSyntheticOverride(
            path: fakeExecutablePath,
            digest: expectedSHA256
        ) else { return "FAIL: synthetic executable pin was rejected" }

        let box = IntegrationResultBox()
        let semaphore = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            let store = DataProtectionKeychainCredentialStore(
                service: "local.shermanst.validation.supervisor-driver",
                account: "synthetic-driver-key"
            )
            defer {
                _ = store.clearRuntimeKey()
                TunnelClientReleasePin.clearSyntheticOverride()
                semaphore.signal()
            }
            guard case .success = store.clearRuntimeKey() else {
                box.set("FAIL: synthetic credential service could not be prepared")
                return
            }
            let syntheticCredential = Data("SHERMAN-ST-SYNTHETIC-SUPERVISOR-DRIVER-V1".utf8)
            guard case .success = store.storeRuntimeKey(syntheticCredential) else {
                box.set("FAIL: synthetic credential could not be stored in the Data Protection Keychain")
                return
            }

            let tunnelID = "tunnel_" + String(repeating: "a", count: 32)
            let generationID = "synthetic-supervisor-driver-generation-1"
            let leases = TunnelClientSupervisorLeaseRegistry()
            let driver = DarwinTunnelClientSupervisorDriver(
                authority: CanonicalCommitAuthority(),
                credentialStore: store,
                executablePath: TunnelClientReleasePin.executablePath
            )
            let coordinator = TunnelClientSupervisorCoordinator(
                tunnelID: tunnelID,
                generationID: generationID,
                leases: leases,
                driver: driver
            )
            let result = coordinator.run()
            let clearSucceeded: Bool
            if case .success = store.clearRuntimeKey() { clearSucceeded = true } else { clearSucceeded = false }
            let keyAbsent: Bool
            if case .success(false) = store.hasRuntimeKey() { keyAbsent = true } else { keyAbsent = false }
            let leaseReleased = leases.activeGeneration(for: tunnelID) == nil
            if result == .cleaned(admissionExit: .peerClosed), clearSucceeded, keyAbsent, leaseReleased {
                box.set("PASS: signed-app Darwin supervisor synthetic Process/FIFO/peer/cleanup integration")
            } else {
                let resultLabel: String
                switch result {
                case .cleaned(admissionExit: .peerClosed): resultLabel = "cleaned-peer-closed"
                case .cleaned(admissionExit: .failed): resultLabel = "cleaned-admission-failed"
                case .cleaned(admissionExit: nil): resultLabel = "cleaned-before-peer"
                case .preserved: resultLabel = "preserved"
                case .leaseAlreadyHeld: resultLabel = "lease-held"
                case .preparationFailed: resultLabel = "preparation-failed"
                }
                box.set("FAIL: synthetic Darwin supervisor result=\(resultLabel), driver=\(driver.debugStatusForChecks()), clear=\(clearSucceeded), absent=\(keyAbsent), leaseReleased=\(leaseReleased)")
            }
        }
        semaphore.wait()
        return box.get() ?? "FAIL: synthetic Darwin supervisor integration produced no result"
    }

    static func runProcessIdentityChecks() -> String {
        var checks = 0
        func check(_ condition: @autoclosure () -> Bool, _ message: String) {
            precondition(condition(), message)
            checks += 1
        }

        let currentPID = getpid()
        guard let currentStart = processStartTime(pid: currentPID) else {
            return "FAIL: current process start time unavailable"
        }
        check(processInstanceMatches(pid: currentPID, startTime: currentStart), "current PID/start-time pair matches")
        check(!processInstanceMatches(pid: currentPID, startTime: currentStart &+ 1), "reused or mismatched start time is rejected")
        check(observeProcessInstance(pid: currentPID, startTime: currentStart &+ 1) == .gone, "a PID now identifying a different start-time instance is treated as the original instance's disappearance")
        check(!processInstanceMatches(pid: -1, startTime: currentStart), "invalid PID is rejected")
        check(observeProcessInstance(pid: -1, startTime: currentStart) == .unknown, "an invalid PID is uncertainty, not proof of disappearance")

        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["5"]
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        do {
            try child.run()
        } catch {
            return "FAIL: synthetic process could not be launched"
        }
        let childPID = child.processIdentifier
        guard let childStart = processStartTime(pid: childPID) else {
            if child.isRunning { child.terminate() }
            child.waitUntilExit()
            return "FAIL: synthetic child start time unavailable"
        }
        check(processInstanceMatches(pid: childPID, startTime: childStart), "synthetic child PID/start-time pair matches")
        child.terminate()
        let deadline = DispatchTime.now().uptimeNanoseconds + 2_000_000_000
        while child.isRunning && DispatchTime.now().uptimeNanoseconds < deadline { usleep(50_000) }
        if child.isRunning && processInstanceMatches(pid: childPID, startTime: childStart) {
            _ = kill(childPID, SIGKILL)
        }
        child.waitUntilExit()
        check(!processInstanceMatches(pid: childPID, startTime: childStart), "reaped synthetic child no longer matches its original PID/start-time pair")
        check(observeProcessInstance(pid: childPID, startTime: childStart) == .gone, "reaped synthetic child is positively observed absent")
        return "PASS: \(checks) tunnel-client supervisor process-identity checks"
    }
    #endif

    private static func processInfo(pid: pid_t) -> proc_bsdinfo? {
        guard pid > 1 else { return nil }
        var info = proc_bsdinfo()
        let expectedSize = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, expectedSize) == expectedSize,
              info.pbi_pid == UInt32(pid) else { return nil }
        return info
    }
}
