import Foundation

struct TunnelClientSupervisorLaunch: Equatable, Sendable {
    let sessionID: String
    let generationID: String
    let tunnelID: String
    let clientPID: Int32
    let clientStartTime: UInt64
}

struct TunnelClientSupervisorPeer: Equatable, Sendable {
    let sessionID: String
    let generationID: String
    let tunnelID: String
    let clientPID: Int32
    let clientStartTime: UInt64
    let childPID: Int32
    let childStartTime: UInt64
}

enum TunnelClientSupervisorDriverFailure: Error, Equatable {
    case sessionPreparation
    case listenerStart
    case peerAttestation
}

enum TunnelClientSupervisorSpawnOutcome: Equatable {
    case started(TunnelClientSupervisorLaunch)
    case definitelyNotStarted
    case unknownDisposition
}

enum TunnelClientSupervisorProcessExit: Equatable {
    case reaped(Int32)
    /// The peer is a child of tunnel-client, not the app; the app can confirm
    /// its exact PID/start-time instance disappeared but cannot waitpid it.
    case disappeared
    case unknown
}

enum TunnelClientSupervisorAdmissionExit: Equatable {
    case peerClosed
    case failed
}

protocol TunnelClientSupervisorDriver: AnyObject {
    func prepareSession() -> Result<String, TunnelClientSupervisorDriverFailure>
    func startListener(sessionID: String) -> Result<Void, TunnelClientSupervisorDriverFailure>
    func spawnClient(sessionID: String, generationID: String, tunnelID: String) -> TunnelClientSupervisorSpawnOutcome
    func acceptAttestedPeer(launch: TunnelClientSupervisorLaunch) -> Result<TunnelClientSupervisorPeer, TunnelClientSupervisorDriverFailure>
    /// Returns only after the app-side admission session has closed its accepted peer connection.
    func runAdmissionSession(peer: TunnelClientSupervisorPeer) -> TunnelClientSupervisorAdmissionExit
    func closePeer()
    func closeListener()
    func requestClientStop(launch: TunnelClientSupervisorLaunch)
    func waitForChildExit(peer: TunnelClientSupervisorPeer) -> TunnelClientSupervisorProcessExit
    func waitForClientExit(launch: TunnelClientSupervisorLaunch) -> TunnelClientSupervisorProcessExit
    func cleanupSession(sessionID: String) -> Bool
    func preserveSession(sessionID: String)
}

/// Process-local lease: an uncertain prior generation keeps its tunnel ID
/// reserved, preventing a second tunnel-client from overlapping it.
final class TunnelClientSupervisorLeaseRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var active: [String: String] = [:]

    func acquire(tunnelID: String, generationID: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard active[tunnelID] == nil else { return false }
        active[tunnelID] = generationID
        return true
    }

    @discardableResult
    func release(tunnelID: String, generationID: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard active[tunnelID] == generationID else { return false }
        active.removeValue(forKey: tunnelID)
        return true
    }

    func activeGeneration(for tunnelID: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return active[tunnelID]
    }
}

struct TunnelClientSupervisorEvidence {
    private enum SpawnState {
        case notAttempted
        case definitelyNotStarted
        case unknown
        case started(TunnelClientSupervisorLaunch)
    }

    private(set) var sessionID: String
    private(set) var generationID: String
    private(set) var tunnelID: String
    private(set) var listenerStarted = false
    private(set) var listenerClosed = false
    private var spawnState: SpawnState = .notAttempted
    private(set) var peer: TunnelClientSupervisorPeer?
    private(set) var peerClosed = false
    private(set) var childExitStatus: Int32?
    private(set) var clientExitStatus: Int32?
    private(set) var preservationRequired = false
    private(set) var cleanupCompleted = false

    init(sessionID: String, generationID: String, tunnelID: String) {
        self.sessionID = sessionID
        self.generationID = generationID
        self.tunnelID = tunnelID
    }

    mutating func recordListenerStarted() -> Bool {
        guard !listenerStarted, !listenerClosed, !preservationRequired else { return false }
        listenerStarted = true
        return true
    }

    mutating func recordSpawnDefinitelyNotStarted() -> Bool {
        guard listenerStarted, case .notAttempted = spawnState else { return false }
        spawnState = .definitelyNotStarted
        return true
    }

    mutating func recordSpawnUnknown() -> Bool {
        guard listenerStarted, case .notAttempted = spawnState else { return false }
        spawnState = .unknown
        preservationRequired = true
        return true
    }

    mutating func recordClientStarted(_ launch: TunnelClientSupervisorLaunch) -> Bool {
        guard listenerStarted,
              !listenerClosed,
              launch.sessionID == sessionID,
              launch.generationID == generationID,
              launch.tunnelID == tunnelID,
              launch.clientPID > 1,
              launch.clientStartTime > 0,
              !launch.tunnelID.isEmpty,
              case .notAttempted = spawnState else { return false }
        spawnState = .started(launch)
        return true
    }

    mutating func recordPeerAttested(_ candidate: TunnelClientSupervisorPeer) -> Bool {
        guard peer == nil,
              !peerClosed,
              case let .started(launch) = spawnState,
              candidate.sessionID == sessionID,
              candidate.sessionID == launch.sessionID,
              candidate.generationID == generationID,
              candidate.tunnelID == launch.tunnelID,
              candidate.clientPID == launch.clientPID,
              candidate.clientStartTime == launch.clientStartTime,
              candidate.childPID > 1,
              candidate.childPID != candidate.clientPID,
              candidate.childStartTime > 0 else { return false }
        peer = candidate
        return true
    }

    mutating func recordPeerClosed() -> Bool {
        guard peer != nil, !peerClosed else { return false }
        peerClosed = true
        return true
    }

    mutating func recordChildReaped(pid: Int32, startTime: UInt64, status: Int32) -> Bool {
        guard let peer,
              peerClosed,
              peer.childPID == pid,
              peer.childStartTime == startTime,
              childExitStatus == nil else { return false }
        childExitStatus = status
        return true
    }

    mutating func recordChildDisappeared(pid: Int32, startTime: UInt64) -> Bool {
        guard let peer,
              peerClosed,
              peer.childPID == pid,
              peer.childStartTime == startTime,
              childExitStatus == nil else { return false }
        childExitStatus = -1
        return true
    }

    mutating func recordClientReaped(pid: Int32, startTime: UInt64, status: Int32) -> Bool {
        guard case let .started(launch) = spawnState,
              launch.clientPID == pid,
              launch.clientStartTime == startTime,
              clientExitStatus == nil else { return false }
        clientExitStatus = status
        return true
    }

    mutating func recordListenerClosed() -> Bool {
        guard !listenerClosed else { return false }
        listenerClosed = true
        return true
    }

    mutating func requirePreservation() {
        preservationRequired = true
    }

    var mayCleanup: Bool {
        guard !preservationRequired, !cleanupCompleted, listenerClosed else { return false }
        switch spawnState {
        case .notAttempted, .definitelyNotStarted:
            return true
        case .unknown:
            return false
        case .started:
            return peer != nil && peerClosed && childExitStatus != nil && clientExitStatus != nil
        }
    }

    mutating func recordCleanupCompleted() -> Bool {
        guard mayCleanup else { return false }
        cleanupCompleted = true
        return true
    }
}

enum TunnelClientSupervisorResult: Equatable {
    case cleaned(admissionExit: TunnelClientSupervisorAdmissionExit?)
    case preserved
    case leaseAlreadyHeld
    case preparationFailed
}

struct TunnelClientSupervisorCoordinator {
    let tunnelID: String
    let generationID: String
    let leases: TunnelClientSupervisorLeaseRegistry
    let driver: TunnelClientSupervisorDriver

    func run() -> TunnelClientSupervisorResult {
        guard !tunnelID.isEmpty, !generationID.isEmpty else { return .preparationFailed }
        guard leases.acquire(tunnelID: tunnelID, generationID: generationID) else {
            return .leaseAlreadyHeld
        }
        guard case let .success(sessionID) = driver.prepareSession() else {
            _ = leases.release(tunnelID: tunnelID, generationID: generationID)
            return .preparationFailed
        }

        var evidence = TunnelClientSupervisorEvidence(sessionID: sessionID, generationID: generationID, tunnelID: tunnelID)
        guard case .success = driver.startListener(sessionID: sessionID) else {
            driver.closeListener()
            _ = evidence.recordListenerClosed()
            return finishCleanup(sessionID: sessionID, evidence: &evidence)
        }
        guard evidence.recordListenerStarted() else {
            driver.closeListener()
            evidence.requirePreservation()
            driver.preserveSession(sessionID: sessionID)
            return .preserved
        }

        switch driver.spawnClient(sessionID: sessionID, generationID: generationID, tunnelID: tunnelID) {
        case .definitelyNotStarted:
            _ = evidence.recordSpawnDefinitelyNotStarted()
            driver.closeListener()
            _ = evidence.recordListenerClosed()
            return finishCleanup(sessionID: sessionID, evidence: &evidence)

        case .unknownDisposition:
            _ = evidence.recordSpawnUnknown()
            driver.closeListener()
            _ = evidence.recordListenerClosed()
            driver.preserveSession(sessionID: sessionID)
            return .preserved

        case let .started(launch):
            guard evidence.recordClientStarted(launch) else {
                driver.closeListener()
                driver.requestClientStop(launch: launch)
                evidence.requirePreservation()
                driver.preserveSession(sessionID: sessionID)
                return .preserved
            }
            return superviseStartedClient(launch, sessionID: sessionID, evidence: &evidence)
        }
    }

    private func superviseStartedClient(
        _ launch: TunnelClientSupervisorLaunch,
        sessionID: String,
        evidence: inout TunnelClientSupervisorEvidence
    ) -> TunnelClientSupervisorResult {
        let peer: TunnelClientSupervisorPeer
        switch driver.acceptAttestedPeer(launch: launch) {
        case let .success(candidate):
            guard evidence.recordPeerAttested(candidate) else {
                driver.closePeer()
                driver.closeListener()
                driver.requestClientStop(launch: launch)
                _ = evidence.recordListenerClosed()
                evidence.requirePreservation()
                driver.preserveSession(sessionID: sessionID)
                return .preserved
            }
            peer = candidate
        case .failure:
            driver.closePeer()
            driver.closeListener()
            driver.requestClientStop(launch: launch)
            _ = evidence.recordListenerClosed()
            evidence.requirePreservation()
            driver.preserveSession(sessionID: sessionID)
            return .preserved
        }

        let admissionExit = driver.runAdmissionSession(peer: peer)
        guard evidence.recordPeerClosed() else {
            driver.closePeer()
            driver.closeListener()
            driver.requestClientStop(launch: launch)
            _ = evidence.recordListenerClosed()
            evidence.requirePreservation()
            driver.preserveSession(sessionID: sessionID)
            return .preserved
        }
        driver.closeListener()
        guard evidence.recordListenerClosed() else {
            driver.requestClientStop(launch: launch)
            evidence.requirePreservation()
            driver.preserveSession(sessionID: sessionID)
            return .preserved
        }
        driver.requestClientStop(launch: launch)

        switch driver.waitForChildExit(peer: peer) {
        case let .reaped(status):
            _ = evidence.recordChildReaped(pid: peer.childPID, startTime: peer.childStartTime, status: status)
        case .disappeared:
            _ = evidence.recordChildDisappeared(pid: peer.childPID, startTime: peer.childStartTime)
        case .unknown:
            evidence.requirePreservation()
        }
        switch driver.waitForClientExit(launch: launch) {
        case let .reaped(status):
            _ = evidence.recordClientReaped(pid: launch.clientPID, startTime: launch.clientStartTime, status: status)
        case .disappeared, .unknown:
            evidence.requirePreservation()
        }

        guard evidence.mayCleanup else {
            evidence.requirePreservation()
            driver.preserveSession(sessionID: sessionID)
            return .preserved
        }
        return finishCleanup(sessionID: sessionID, evidence: &evidence, admissionExit: admissionExit)
    }

    private func finishCleanup(
        sessionID: String,
        evidence: inout TunnelClientSupervisorEvidence,
        admissionExit: TunnelClientSupervisorAdmissionExit? = nil
    ) -> TunnelClientSupervisorResult {
        guard evidence.mayCleanup, driver.cleanupSession(sessionID: sessionID),
              evidence.recordCleanupCompleted() else {
            evidence.requirePreservation()
            driver.preserveSession(sessionID: sessionID)
            return .preserved
        }
        _ = leases.release(tunnelID: tunnelID, generationID: generationID)
        return .cleaned(admissionExit: admissionExit)
    }
}
