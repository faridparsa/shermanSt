import Foundation
import ShermanStCore

func runCanonicalReplayLedgerChecks() -> Int {
    var checks = 0
    func check(_ condition: Bool, _ message: String) {
        require(condition, message)
        checks += 1
    }

    func peer(childPID: Int32 = 101) -> CanonicalTunnelPeerContext {
        let tunnelID = "tunnel_0123456789abcdef0123456789abcdef"
        let clientPath = "/private/tmp/shermanst-synthetic-tunnel-client"
        let childPath = "/private/tmp/SyntheticShermanStMCPServer"
        let profilePath = "/private/tmp/shermanst-test-profile.yaml"
        let clientHash = String(repeating: "c", count: 64)
        let childHash = String(repeating: "d", count: 64)
        let profileHash = String(repeating: "e", count: 64)
        let credentialReference = "credential-principal-1"
        let policy = CanonicalTunnelPeerPolicy(
            expectedUID: 501, expectedAppPID: 300,
            expectedClientPID: 100, expectedClientStartTime: 1_000,
            expectedClientExecutablePath: clientPath,
            expectedClientExecutableSHA256: clientHash,
            expectedChildExecutablePath: childPath,
            expectedChildExecutableSHA256: childHash,
            expectedProfilePath: profilePath,
            expectedProfileSHA256: profileHash,
            expectedTunnelID: tunnelID,
            expectedCredentialReferenceID: credentialReference
        )
        let evidence = CanonicalTunnelPeerEvidence(
            localPeerPID: childPID, auditTokenPID: childPID, auditTokenEUID: 501,
            childPID: childPID, childUID: 501, childParentPID: 100,
            childStartTime: UInt64(1_000 + childPID), childExecutablePath: childPath,
            childExecutableSHA256: childHash, childPIDVersion: UInt32(childPID - 94),
            clientPID: 100, clientUID: 501, clientParentPID: 300, clientStartTime: 1_000,
            clientExecutablePath: clientPath, clientExecutableSHA256: clientHash,
            clientProfilePath: profilePath, clientProfilePathArgument: profilePath,
            clientProfileSHA256: profileHash, tunnelID: tunnelID,
            credentialReferenceID: credentialReference, credentialSource: .fileReference,
            inheritedCredentialEnvironmentKeys: []
        )
        guard case let .success(context) = CanonicalTunnelPeerAttestor.attest(evidence: evidence, policy: policy) else {
            preconditionFailure("synthetic process evidence must pass tunnel-peer attestation")
        }
        return context
    }

    let digest = String(repeating: "f", count: 64)
    let ledger = CanonicalCommitAuthority(replayLedger: CanonicalReplayLedger(maximumEntries: 8, retentionNanoseconds: 100))
    let originalPeer = peer()
    check(ledger.reserveRemoteRequest(peer: originalPeer, requestID: "jsonrpc-1", requestDigest: digest, operationID: "operation-1", now: 10) == .reserved(operationID: "operation-1"), "first authenticated peer/request pair reserves an operation")
    check(ledger.reserveRemoteRequest(peer: originalPeer, requestID: "jsonrpc-1", requestDigest: digest, operationID: "operation-replacement", now: 11) == .duplicateInFlight(operationID: "operation-1"), "same peer/request/digest returns the original in-flight operation")
    check(ledger.reserveRemoteRequest(peer: originalPeer, requestID: "jsonrpc-1", requestDigest: String(repeating: "9", count: 64), operationID: "operation-2", now: 12) == .requestIDConflict, "same request ID with a different canonical digest is rejected")
    check(!ledger.completeRemoteRequest(peerID: originalPeer.peerID, requestID: "jsonrpc-1", requestDigest: digest, operationID: "wrong-operation", now: 13), "completion cannot substitute the reserved operation ID")
    check(!ledger.completeRemoteRequest(peerID: originalPeer.peerID, requestID: "jsonrpc-1", requestDigest: String(repeating: "9", count: 64), operationID: "operation-1", now: 13), "completion cannot substitute the canonical request digest")
    check(ledger.completeRemoteRequest(peerID: originalPeer.peerID, requestID: "jsonrpc-1", requestDigest: digest, operationID: "operation-1", now: 14), "only the exact in-flight reservation can be marked complete")
    check(ledger.reserveRemoteRequest(peer: originalPeer, requestID: "jsonrpc-1", requestDigest: digest, operationID: "operation-retry", now: 15) == .duplicateCompleted(operationID: "operation-1"), "completed duplicate resolves to the original operation record")
    let distinctDigest = String(repeating: "8", count: 64)
    check(ledger.reserveRemoteRequest(peer: originalPeer, requestID: "jsonrpc-1", requestDigest: distinctDigest, operationID: "operation-next-turn", now: 16) == .reserved(operationID: "operation-next-turn"), "distinct new request may reuse a JSON-RPC ID after the prior request has completed")
    check(ledger.completeRemoteRequest(peerID: originalPeer.peerID, requestID: "jsonrpc-1", requestDigest: distinctDigest, operationID: "operation-next-turn", now: 17), "reused-ID reservation completes cleanly")

    let restartedPeer = peer(childPID: 102)
    check(ledger.reserveRemoteRequest(peer: restartedPeer, requestID: "jsonrpc-2", requestDigest: digest, operationID: "operation-2", now: 20) == .reserved(operationID: "operation-2"), "new request may reserve under the same stable peer after reconnect")
    check(ledger.reserveRemoteRequest(peer: restartedPeer, requestID: "jsonrpc-2", requestDigest: digest, operationID: "operation-replacement", now: 21) == .duplicateInFlight(operationID: "operation-2"), "same-generation duplicate is recognized")
    let crossGenerationLedger = CanonicalCommitAuthority(replayLedger: CanonicalReplayLedger(maximumEntries: 8, retentionNanoseconds: 100))
    check(crossGenerationLedger.reserveRemoteRequest(peer: originalPeer, requestID: "jsonrpc-restart", requestDigest: digest, operationID: "operation-restart", now: 30) == .reserved(operationID: "operation-restart"), "cross-generation fixture reserves under the original generation")
    check(crossGenerationLedger.reserveRemoteRequest(peer: restartedPeer, requestID: "jsonrpc-restart", requestDigest: digest, operationID: "operation-new", now: 31) == .generationChangedInFlight(operationID: "operation-restart"), "in-flight duplicate from a new process generation requires canonical reconciliation")

    let bounded = CanonicalCommitAuthority(replayLedger: CanonicalReplayLedger(maximumEntries: 1, retentionNanoseconds: 100))
    check(bounded.reserveRemoteRequest(peer: originalPeer, requestID: "capacity-1", requestDigest: digest, operationID: "capacity-op-1", now: 100) == .reserved(operationID: "capacity-op-1"), "bounded ledger accepts its first live entry")
    check(bounded.reserveRemoteRequest(peer: originalPeer, requestID: "capacity-2", requestDigest: digest, operationID: "capacity-op-2", now: 101) == .capacityExceeded, "capacity pressure fails closed without evicting a live reservation")
    check(bounded.replayReservationCount == 1, "capacity rejection preserves the existing replay reservation")
    check(bounded.pruneExpiredReplayEntries(now: 200) == 1, "entry expires exactly at its monotonic retention deadline")
    check(bounded.reserveRemoteRequest(peer: originalPeer, requestID: "capacity-2", requestDigest: digest, operationID: "capacity-op-2", now: 200) == .reserved(operationID: "capacity-op-2"), "expired replay record may be replaced only after expiry")

    check(ledger.reserveRemoteRequest(peer: originalPeer, requestID: "invalid", requestDigest: "not-a-digest", operationID: "operation-invalid", now: 25) == .invalid, "malformed request digest is rejected")
    check(ledger.reserveRemoteRequest(peer: originalPeer, requestID: "invalid id", requestDigest: digest, operationID: "operation-invalid", now: 25) == .invalid, "request identifiers containing whitespace are rejected")
    check(ledger.reserveRemoteRequest(peer: originalPeer, requestID: "overflow", requestDigest: digest, operationID: "operation-overflow", now: UInt64.max - 50) == .invalid, "monotonic deadline overflow fails closed")

    let concurrent = CanonicalCommitAuthority(replayLedger: CanonicalReplayLedger(maximumEntries: 8, retentionNanoseconds: 100))
    let start = DispatchSemaphore(value: 0)
    let results = ReplayReservationResults()
    for index in 0..<2 {
        DispatchQueue.global().async {
            start.wait()
            let operationID = "concurrent-operation-\(index)"
            results.append(concurrent.reserveRemoteRequest(peer: originalPeer, requestID: "concurrent-request", requestDigest: digest, operationID: operationID, now: 500))
        }
    }
    start.signal()
    start.signal()
    let observed = results.waitForTwo()
    check(observed.filter { if case .reserved = $0 { return true }; return false }.count == 1, "concurrent identical request reservations have exactly one winner")
    check(observed.filter { if case .duplicateInFlight = $0 { return true }; return false }.count == 1, "concurrent loser receives the original in-flight reservation")
    check(concurrent.replayReservationCount == 1, "concurrent replay race creates exactly one ledger entry")

    return checks
}

private final class ReplayReservationResults: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [CanonicalReplayReservation] = []
    private let ready = DispatchSemaphore(value: 0)

    func append(_ value: CanonicalReplayReservation) {
        lock.lock()
        values.append(value)
        lock.unlock()
        ready.signal()
    }

    func waitForTwo() -> [CanonicalReplayReservation] {
        _ = ready.wait(timeout: .now() + 2)
        _ = ready.wait(timeout: .now() + 2)
        lock.lock()
        defer { lock.unlock() }
        return values
    }
}
