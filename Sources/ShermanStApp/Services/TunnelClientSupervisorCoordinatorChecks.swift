import Foundation

private final class FakeTunnelClientSupervisorDriver: TunnelClientSupervisorDriver {
    enum PeerMode {
        case matching
        case mismatchedClient
        case attestationFailure
    }

    var calls: [String] = []
    var listenerStarts = true
    var spawnMode: TunnelClientSupervisorSpawnOutcome = .started(
        TunnelClientSupervisorLaunch(
            sessionID: "session-1",
            generationID: "generation-1",
            tunnelID: "tunnel_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            clientPID: 400,
            clientStartTime: 4_000
        )
    )
    var peerMode: PeerMode = .matching
    var admissionExit: TunnelClientSupervisorAdmissionExit = .peerClosed
    var childExit: TunnelClientSupervisorProcessExit = .reaped(0)
    var clientExit: TunnelClientSupervisorProcessExit = .reaped(0)
    var cleanupSucceeds = true

    func prepareSession() -> Result<String, TunnelClientSupervisorDriverFailure> {
        calls.append("prepare")
        return .success("session-1")
    }

    func startListener(sessionID: String) -> Result<Void, TunnelClientSupervisorDriverFailure> {
        calls.append("start-listener")
        return listenerStarts ? .success(()) : .failure(.listenerStart)
    }

    func spawnClient(sessionID: String, generationID: String, tunnelID: String) -> TunnelClientSupervisorSpawnOutcome {
        calls.append("spawn-client")
        switch spawnMode {
        case .definitelyNotStarted:
            return .definitelyNotStarted
        case .unknownDisposition:
            return .unknownDisposition
        case .started:
            return .started(TunnelClientSupervisorLaunch(
                sessionID: sessionID,
                generationID: generationID,
                tunnelID: tunnelID,
                clientPID: 400,
                clientStartTime: 4_000
            ))
        }
    }

    func acceptAttestedPeer(launch: TunnelClientSupervisorLaunch) -> Result<TunnelClientSupervisorPeer, TunnelClientSupervisorDriverFailure> {
        calls.append("accept-peer")
        switch peerMode {
        case .attestationFailure:
            return .failure(.peerAttestation)
        case .matching:
            return .success(TunnelClientSupervisorPeer(
                sessionID: launch.sessionID,
                generationID: launch.generationID,
                tunnelID: launch.tunnelID,
                clientPID: launch.clientPID,
                clientStartTime: launch.clientStartTime,
                childPID: 401,
                childStartTime: 4_010
            ))
        case .mismatchedClient:
            return .success(TunnelClientSupervisorPeer(
                sessionID: launch.sessionID,
                generationID: launch.generationID,
                tunnelID: launch.tunnelID,
                clientPID: launch.clientPID + 1,
                clientStartTime: launch.clientStartTime,
                childPID: 401,
                childStartTime: 4_010
            ))
        }
    }

    func runAdmissionSession(peer: TunnelClientSupervisorPeer) -> TunnelClientSupervisorAdmissionExit {
        calls.append("serve-admission")
        return admissionExit
    }

    func closePeer() { calls.append("close-peer") }
    func closeListener() { calls.append("close-listener") }
    func requestClientStop(launch: TunnelClientSupervisorLaunch) { calls.append("stop-client") }

    func waitForChildExit(peer: TunnelClientSupervisorPeer) -> TunnelClientSupervisorProcessExit {
        calls.append("wait-child")
        return childExit
    }

    func waitForClientExit(launch: TunnelClientSupervisorLaunch) -> TunnelClientSupervisorProcessExit {
        calls.append("wait-client")
        return clientExit
    }

    func cleanupSession(sessionID: String) -> Bool {
        calls.append("cleanup")
        return cleanupSucceeds
    }

    func preserveSession(sessionID: String) {
        calls.append("preserve")
    }
}

func runTunnelClientSupervisorCoordinatorChecks() -> String {
    var checks = 0
    func check(_ condition: @autoclosure () -> Bool, _ message: String) {
        precondition(condition(), message)
        checks += 1
    }

    let tunnelID = "tunnel_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    func coordinator(
        _ driver: FakeTunnelClientSupervisorDriver,
        _ leases: TunnelClientSupervisorLeaseRegistry,
        generationID: String = "generation-1"
    ) -> TunnelClientSupervisorCoordinator {
        TunnelClientSupervisorCoordinator(
            tunnelID: tunnelID,
            generationID: generationID,
            leases: leases,
            driver: driver
        )
    }

    do {
        let driver = FakeTunnelClientSupervisorDriver()
        let leases = TunnelClientSupervisorLeaseRegistry()
        let result = coordinator(driver, leases).run()
        check(result == .cleaned(admissionExit: .peerClosed), "normal peer closure plus both reaped processes permits session cleanup")
        check(driver.calls == ["prepare", "start-listener", "spawn-client", "accept-peer", "serve-admission", "close-listener", "stop-client", "wait-child", "wait-client", "cleanup"], "normal supervisor lifecycle preserves listener/peer/process/cleanup ordering")
        check(leases.activeGeneration(for: tunnelID) == nil, "successful cleanup releases the one-client tunnel lease")
    }

    do {
        let driver = FakeTunnelClientSupervisorDriver()
        driver.listenerStarts = false
        let leases = TunnelClientSupervisorLeaseRegistry()
        check(coordinator(driver, leases).run() == .cleaned(admissionExit: nil), "listener startup failure before spawn permits cleanup")
        check(driver.calls == ["prepare", "start-listener", "close-listener", "cleanup"], "listener failure never starts tunnel-client")
        check(leases.activeGeneration(for: tunnelID) == nil, "pre-spawn failure releases tunnel lease after cleanup")
    }

    do {
        let driver = FakeTunnelClientSupervisorDriver()
        driver.spawnMode = .definitelyNotStarted
        let leases = TunnelClientSupervisorLeaseRegistry()
        check(coordinator(driver, leases).run() == .cleaned(admissionExit: nil), "definite no-child spawn failure permits cleanup")
        check(driver.calls.suffix(3) == ["spawn-client", "close-listener", "cleanup"], "definite spawn failure closes listener before cleanup")
    }

    do {
        let driver = FakeTunnelClientSupervisorDriver()
        driver.spawnMode = .unknownDisposition
        let leases = TunnelClientSupervisorLeaseRegistry()
        check(coordinator(driver, leases).run() == .preserved, "ambiguous process creation preserves the session directory")
        check(driver.calls.suffix(2) == ["close-listener", "preserve"], "ambiguous spawn never attempts cleanup")
        check(leases.activeGeneration(for: tunnelID) == "generation-1", "uncertain generation retains its lease against overlap")
        let second = coordinator(FakeTunnelClientSupervisorDriver(), leases, generationID: "generation-2")
        check(second.run() == .leaseAlreadyHeld, "a second client for the same tunnel is rejected while prior disposition is uncertain")
    }

    do {
        let driver = FakeTunnelClientSupervisorDriver()
        driver.peerMode = .mismatchedClient
        let leases = TunnelClientSupervisorLeaseRegistry()
        check(coordinator(driver, leases).run() == .preserved, "peer PID mismatch fails closed and preserves staged files")
        check(driver.calls.contains("stop-client") && driver.calls.contains("preserve"), "peer mismatch requests client stop and preserves session")
        check(!driver.calls.contains("cleanup"), "peer mismatch cannot clean an unattested child session")
    }

    do {
        let driver = FakeTunnelClientSupervisorDriver()
        driver.peerMode = .attestationFailure
        let leases = TunnelClientSupervisorLeaseRegistry()
        check(coordinator(driver, leases).run() == .preserved, "attestation failure preserves the session")
        check(driver.calls.contains("close-peer") && driver.calls.contains("stop-client"), "attestation failure closes peer and requests client stop")
    }

    do {
        let driver = FakeTunnelClientSupervisorDriver()
        driver.childExit = .disappeared
        let leases = TunnelClientSupervisorLeaseRegistry()
        check(coordinator(driver, leases).run() == .cleaned(admissionExit: .peerClosed), "observed disappearance of the attested child permits cleanup after the client is reaped")
        check(driver.calls.contains("stop-client") && driver.calls.contains("cleanup"), "the coordinator stops the client before observing child/client exit and cleaning")
    }

    do {
        let driver = FakeTunnelClientSupervisorDriver()
        driver.admissionExit = .failed
        let leases = TunnelClientSupervisorLeaseRegistry()
        check(coordinator(driver, leases).run() == .cleaned(admissionExit: .failed), "admission protocol failure still waits for both process reaps before cleanup")
        check(driver.calls.contains("wait-child") && driver.calls.contains("wait-client"), "admission failure cannot bypass child/client reaping")
    }

    do {
        let driver = FakeTunnelClientSupervisorDriver()
        driver.childExit = .unknown
        let leases = TunnelClientSupervisorLeaseRegistry()
        check(coordinator(driver, leases).run() == .preserved, "unreaped child disposition prevents cleanup")
        check(driver.calls.contains("wait-client") && driver.calls.contains("preserve"), "client is still observed after uncertain child wait and session is preserved")
        check(!driver.calls.contains("cleanup"), "unknown child lifetime never reaches cleanup")
    }

    do {
        let driver = FakeTunnelClientSupervisorDriver()
        driver.clientExit = .unknown
        let leases = TunnelClientSupervisorLeaseRegistry()
        check(coordinator(driver, leases).run() == .preserved, "unreaped tunnel-client disposition prevents cleanup")
        check(!driver.calls.contains("cleanup"), "unknown tunnel-client lifetime never reaches cleanup")
    }

    do {
        let driver = FakeTunnelClientSupervisorDriver()
        driver.cleanupSucceeds = false
        let leases = TunnelClientSupervisorLeaseRegistry()
        check(coordinator(driver, leases).run() == .preserved, "cleanup failure preserves the remaining session directory")
        check(driver.calls.suffix(2) == ["cleanup", "preserve"], "failed cleanup is followed by preservation")
        check(leases.activeGeneration(for: tunnelID) == "generation-1", "failed cleanup retains the one-client lease")
    }

    do {
        let leases = TunnelClientSupervisorLeaseRegistry()
        check(leases.acquire(tunnelID: tunnelID, generationID: "one"), "first generation acquires tunnel lease")
        check(!leases.acquire(tunnelID: tunnelID, generationID: "two"), "second generation cannot acquire an active tunnel lease")
        check(!leases.release(tunnelID: tunnelID, generationID: "two"), "a different generation cannot release the active lease")
        check(leases.release(tunnelID: tunnelID, generationID: "one"), "only the owning generation releases the lease")
    }

    do {
        var evidence = TunnelClientSupervisorEvidence(sessionID: "session-1", generationID: "generation-1", tunnelID: tunnelID)
        let launch = TunnelClientSupervisorLaunch(
            sessionID: "session-1",
            generationID: "generation-1",
            tunnelID: tunnelID,
            clientPID: 400,
            clientStartTime: 4_000
        )
        let peer = TunnelClientSupervisorPeer(
            sessionID: "session-1",
            generationID: "generation-1",
            tunnelID: tunnelID,
            clientPID: 400,
            clientStartTime: 4_000,
            childPID: 401,
            childStartTime: 4_010
        )
        check(evidence.recordListenerStarted(), "evidence accepts one listener start")
        let wrongGenerationLaunch = TunnelClientSupervisorLaunch(
            sessionID: "session-1",
            generationID: "generation-2",
            tunnelID: tunnelID,
            clientPID: 400,
            clientStartTime: 4_000
        )
        check(!evidence.recordClientStarted(wrongGenerationLaunch), "evidence rejects a client launch from another generation")
        check(evidence.recordClientStarted(launch), "evidence binds the spawned client identity")
        let wrongGenerationPeer = TunnelClientSupervisorPeer(
            sessionID: "session-1",
            generationID: "generation-2",
            tunnelID: tunnelID,
            clientPID: 400,
            clientStartTime: 4_000,
            childPID: 401,
            childStartTime: 4_010
        )
        check(!evidence.recordPeerAttested(wrongGenerationPeer), "evidence rejects a peer from another process generation")
        check(evidence.recordPeerAttested(peer), "evidence binds the attested child to the launched client")
        check(!evidence.recordPeerAttested(peer), "evidence rejects duplicate peer admission")
        check(!evidence.mayCleanup, "a connected peer cannot be cleaned")
        check(evidence.recordPeerClosed(), "evidence records peer closure")
        check(!evidence.recordChildReaped(pid: 999, startTime: 4_010, status: 0), "evidence rejects a mismatched child PID")
        check(evidence.recordChildReaped(pid: 401, startTime: 4_010, status: 0), "evidence records exact child reaping")
        check(evidence.recordClientReaped(pid: 400, startTime: 4_000, status: 0), "evidence records exact client reaping")
        check(evidence.recordListenerClosed(), "evidence records listener closure")
        check(evidence.mayCleanup, "cleanup requires peer closure, both process reaps, and listener closure")
        evidence.requirePreservation()
        check(!evidence.mayCleanup, "preservation is irreversible and vetoes later cleanup")
    }

    do {
        var evidence = TunnelClientSupervisorEvidence(sessionID: "session-1", generationID: "generation-1", tunnelID: tunnelID)
        check(evidence.recordListenerStarted(), "edge evidence starts listener")
        let invalidLaunches = [
            TunnelClientSupervisorLaunch(sessionID: "other-session", generationID: "generation-1", tunnelID: tunnelID, clientPID: 400, clientStartTime: 4_000),
            TunnelClientSupervisorLaunch(sessionID: "session-1", generationID: "other-generation", tunnelID: tunnelID, clientPID: 400, clientStartTime: 4_000),
            TunnelClientSupervisorLaunch(sessionID: "session-1", generationID: "generation-1", tunnelID: "tunnel_bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", clientPID: 400, clientStartTime: 4_000),
            TunnelClientSupervisorLaunch(sessionID: "session-1", generationID: "generation-1", tunnelID: tunnelID, clientPID: 1, clientStartTime: 4_000),
            TunnelClientSupervisorLaunch(sessionID: "session-1", generationID: "generation-1", tunnelID: tunnelID, clientPID: 400, clientStartTime: 0)
        ]
        for launch in invalidLaunches {
            check(!evidence.recordClientStarted(launch), "evidence rejects malformed or foreign client launch identity")
        }
        let launch = TunnelClientSupervisorLaunch(
            sessionID: "session-1", generationID: "generation-1", tunnelID: tunnelID,
            clientPID: 400, clientStartTime: 4_000
        )
        let peer = TunnelClientSupervisorPeer(
            sessionID: "session-1", generationID: "generation-1", tunnelID: tunnelID,
            clientPID: 400, clientStartTime: 4_000, childPID: 401, childStartTime: 4_010
        )
        check(evidence.recordClientStarted(launch), "valid client launch follows rejected candidates")
        check(evidence.recordPeerAttested(peer), "valid child peer is admitted for disappearance evidence")
        check(!evidence.recordChildDisappeared(pid: 401, startTime: 4_011), "child disappearance requires exact start-time identity")
        check(!evidence.recordChildDisappeared(pid: 999, startTime: 4_010), "child disappearance requires exact PID identity")
        check(!evidence.recordChildDisappeared(pid: 401, startTime: 4_010), "child disappearance cannot be recorded before peer closure")
        check(evidence.recordPeerClosed(), "peer closure precedes disappearance evidence")
        check(evidence.recordChildDisappeared(pid: 401, startTime: 4_010), "exact attested child disappearance is recorded")
        check(!evidence.recordChildDisappeared(pid: 401, startTime: 4_010), "child disappearance evidence is one-shot")
        check(!evidence.recordClientReaped(pid: 400, startTime: 4_001, status: 0), "client reap requires exact start-time identity")
        check(!evidence.recordClientReaped(pid: 999, startTime: 4_000, status: 0), "client reap requires exact PID identity")
        check(evidence.recordClientReaped(pid: 400, startTime: 4_000, status: 0), "exact client reap is recorded")
        check(evidence.recordListenerClosed(), "listener closure completes edge evidence")
        check(evidence.mayCleanup, "exact disappearance plus client reap and listener closure permits cleanup")
        check(evidence.recordCleanupCompleted(), "cleanup completion is recorded once")
        check(!evidence.mayCleanup, "completed cleanup cannot be repeated")
        check(!evidence.recordCleanupCompleted(), "cleanup completion evidence is one-shot")
    }

    do {
        var evidence = TunnelClientSupervisorEvidence(sessionID: "session-1", generationID: "generation-1", tunnelID: tunnelID)
        check(!evidence.recordPeerClosed(), "peer closure cannot be recorded before peer admission")
        check(evidence.recordListenerStarted(), "monotonic evidence starts the listener")
        check(!evidence.recordListenerStarted(), "listener start evidence is one-shot")
        check(evidence.recordSpawnDefinitelyNotStarted(), "definite no-spawn disposition follows listener start")
        check(!evidence.recordSpawnDefinitelyNotStarted(), "spawn disposition cannot be recorded twice")
        check(!evidence.recordSpawnUnknown(), "definite no-spawn cannot be rewritten as uncertain")
        check(!evidence.recordClientStarted(TunnelClientSupervisorLaunch(
            sessionID: "session-1", generationID: "generation-1", tunnelID: tunnelID,
            clientPID: 400, clientStartTime: 4_000
        )), "a client cannot appear after definite no-spawn evidence")
        check(evidence.recordListenerClosed(), "pre-spawn listener closure is recorded")
        check(!evidence.recordListenerClosed(), "listener closure evidence is one-shot")
        check(!evidence.recordListenerStarted(), "closed listener cannot be restarted in the same session")
        check(evidence.mayCleanup, "closed listener plus definite no-spawn permits cleanup")
    }

    do {
        var evidence = TunnelClientSupervisorEvidence(sessionID: "session-1", generationID: "generation-1", tunnelID: tunnelID)
        check(evidence.recordListenerStarted(), "uncertain-spawn evidence starts listener")
        check(evidence.recordSpawnUnknown(), "uncertain spawn is recorded")
        check(!evidence.recordSpawnDefinitelyNotStarted(), "uncertain spawn cannot be downgraded to definite no-spawn")
        check(!evidence.recordClientStarted(TunnelClientSupervisorLaunch(
            sessionID: "session-1", generationID: "generation-1", tunnelID: tunnelID,
            clientPID: 400, clientStartTime: 4_000
        )), "unknown spawn cannot later be rewritten as a known client start")
        check(evidence.recordListenerClosed(), "uncertain-spawn listener is closed")
        check(!evidence.mayCleanup, "unknown spawn remains non-cleanable after listener closure")
        check(evidence.preservationRequired, "unknown spawn permanently requires preservation")
    }

    return "PASS: \(checks) tunnel-client supervisor fake-driver/evidence checks"
}
