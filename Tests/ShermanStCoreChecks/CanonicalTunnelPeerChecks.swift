import Foundation
import ShermanStCore

func runCanonicalTunnelPeerChecks() -> Int {
    var passed = 0
    func check(_ condition: Bool, _ message: String) {
        precondition(condition, message)
        passed += 1
    }

    let tunnelID = "tunnel_0123456789abcdef0123456789abcdef"
    let executablePath = "/private/tmp/shermanst-synthetic-tunnel-client"
    let profilePath = "/private/tmp/shermanst-test-profile.yaml"
    let executableDigest = String(repeating: "a", count: 64)
    let childExecutablePath = "/private/tmp/SyntheticShermanStMCPServer"
    let childExecutableDigest = String(repeating: "c", count: 64)
    let profileDigest = String(repeating: "b", count: 64)
    let credentialReferenceID = "runtime-key-ref-v3"

    func policy(
        uid: UInt32 = 501,
        appPID: Int32 = 300,
        clientPID: Int32 = 410,
        clientStart: UInt64 = 1_800_000_000,
        executable: String = executablePath,
        executableHash: String = executableDigest,
        childExecutable: String = childExecutablePath,
        childExecutableHash: String = childExecutableDigest,
        profile: String = profilePath,
        profileHash: String = profileDigest,
        tunnel: String = tunnelID,
        credential: String = credentialReferenceID
    ) -> CanonicalTunnelPeerPolicy {
        CanonicalTunnelPeerPolicy(
            expectedUID: uid,
            expectedAppPID: appPID,
            expectedClientPID: clientPID,
            expectedClientStartTime: clientStart,
            expectedClientExecutablePath: executable,
            expectedClientExecutableSHA256: executableHash,
            expectedChildExecutablePath: childExecutable,
            expectedChildExecutableSHA256: childExecutableHash,
            expectedProfilePath: profile,
            expectedProfileSHA256: profileHash,
            expectedTunnelID: tunnel,
            expectedCredentialReferenceID: credential
        )
    }

    func evidence(
        childPID: Int32 = 411,
        localPeerPID: Int32? = nil,
        auditTokenPID: Int32? = nil,
        auditTokenEUID: UInt32 = 501,
        childUID: UInt32 = 501,
        childParentPID: Int32 = 410,
        childStart: UInt64 = 1_800_000_001,
        childPIDVersion: UInt32 = 7,
        clientPID: Int32 = 410,
        clientUID: UInt32 = 501,
        clientParentPID: Int32 = 300,
        clientStart: UInt64 = 1_800_000_000,
        executable: String = executablePath,
        executableHash: String = executableDigest,
        childExecutable: String = childExecutablePath,
        childExecutableHash: String = childExecutableDigest,
        profile: String = profilePath,
        commandProfile: String = profilePath,
        profileHash: String = profileDigest,
        tunnel: String = tunnelID,
        credential: String = credentialReferenceID,
        source: CanonicalTunnelCredentialSource = .fileReference,
        inheritedKeys: Set<String> = []
    ) -> CanonicalTunnelPeerEvidence {
        CanonicalTunnelPeerEvidence(
            localPeerPID: localPeerPID ?? childPID,
            auditTokenPID: auditTokenPID ?? childPID,
            auditTokenEUID: auditTokenEUID,
            childPID: childPID,
            childUID: childUID,
            childParentPID: childParentPID,
            childStartTime: childStart,
            childExecutablePath: childExecutable,
            childExecutableSHA256: childExecutableHash,
            childPIDVersion: childPIDVersion,
            clientPID: clientPID,
            clientUID: clientUID,
            clientParentPID: clientParentPID,
            clientStartTime: clientStart,
            clientExecutablePath: executable,
            clientExecutableSHA256: executableHash,
            clientProfilePath: profile,
            clientProfilePathArgument: commandProfile,
            clientProfileSHA256: profileHash,
            tunnelID: tunnel,
            credentialReferenceID: credential,
            credentialSource: source,
            inheritedCredentialEnvironmentKeys: inheritedKeys
        )
    }

    let valid = CanonicalTunnelPeerAttestor.attest(evidence: evidence(), policy: policy())
    guard case let .success(validContext) = valid else {
        preconditionFailure("valid app-inspected tunnel child must attest")
    }
    check(validContext.tunnelID == tunnelID, "attested context retains the exact tunnel ID")
    check(validContext.credentialReferenceID == credentialReferenceID, "attested context retains only the opaque credential reference")
    check(validContext.peerID.count == 64 && validContext.processGenerationID.count == 64, "peer and process-generation identifiers are SHA-256 digests")

    check(CanonicalTunnelPeerAttestor.attest(evidence: evidence(childPID: 1), policy: policy()) == .failure(.invalidChildProcess), "PID 1 is not an MCP child")
    check(CanonicalTunnelPeerAttestor.attest(evidence: evidence(childPID: 410), policy: policy()) == .failure(.invalidChildProcess), "MCP child cannot be the tunnel-client process")
    check(CanonicalTunnelPeerAttestor.attest(evidence: evidence(localPeerPID: 412), policy: policy()) == .failure(.socketPeerIdentityMismatch), "LOCAL_PEERPID must match the process inspected by the app")
    check(CanonicalTunnelPeerAttestor.attest(evidence: evidence(auditTokenPID: 412), policy: policy()) == .failure(.socketPeerIdentityMismatch), "audit-token PID must match LOCAL_PEERPID and proc_pidinfo")
    check(CanonicalTunnelPeerAttestor.attest(evidence: evidence(auditTokenEUID: 502), policy: policy()) == .failure(.processOwnerMismatch), "audit-token effective UID must match the expected local user")
    check(CanonicalTunnelPeerAttestor.attest(evidence: evidence(childUID: 502), policy: policy()) == .failure(.processOwnerMismatch), "MCP child UID must match the app-owned peer")
    check(CanonicalTunnelPeerAttestor.attest(evidence: evidence(clientUID: 502), policy: policy()) == .failure(.processOwnerMismatch), "tunnel-client UID must match the app-owned peer")
    check(CanonicalTunnelPeerAttestor.attest(evidence: evidence(childParentPID: 412), policy: policy()) == .failure(.parentProcessMismatch), "MCP child must be a direct child of the tracked tunnel-client")
    check(CanonicalTunnelPeerAttestor.attest(evidence: evidence(clientPID: 412), policy: policy()) == .failure(.parentProcessMismatch), "untracked tunnel-client PID is rejected")
    check(CanonicalTunnelPeerAttestor.attest(evidence: evidence(clientParentPID: 301), policy: policy()) == .failure(.appParentMismatch), "tunnel-client must be a direct child of the app process that launched it")
    check(CanonicalTunnelPeerAttestor.attest(evidence: evidence(clientStart: 0), policy: policy()) == .failure(.missingProcessStartTime), "missing tunnel-client start time is rejected")
    check(CanonicalTunnelPeerAttestor.attest(evidence: evidence(clientStart: 1_800_000_099), policy: policy()) == .failure(.missingProcessStartTime), "PID reuse or a different process generation is rejected")
    check(CanonicalTunnelPeerAttestor.attest(evidence: evidence(childStart: 0), policy: policy()) == .failure(.missingProcessStartTime), "missing MCP child start time is rejected")
    check(CanonicalTunnelPeerAttestor.attest(evidence: evidence(childPIDVersion: 0), policy: policy()) == .failure(.missingChildProcessVersion), "missing LOCAL_PEERTOKEN process version is rejected")
    check(CanonicalTunnelPeerAttestor.attest(evidence: evidence(executable: "/usr/bin/false"), policy: policy()) == .failure(.executablePathMismatch), "unexpected executable path is rejected")
    check(CanonicalTunnelPeerAttestor.attest(evidence: evidence(executableHash: String(repeating: "c", count: 64)), policy: policy()) == .failure(.executableDigestMismatch), "unapproved tunnel-client binary digest is rejected")
    check(CanonicalTunnelPeerAttestor.attest(evidence: evidence(executableHash: "not-a-digest"), policy: policy()) == .failure(.invalidExecutableDigest), "malformed executable digest is rejected")
    check(CanonicalTunnelPeerAttestor.attest(evidence: evidence(childExecutable: "/usr/bin/false"), policy: policy()) == .failure(.childExecutablePathMismatch), "unexpected MCP child executable path is rejected")
    check(CanonicalTunnelPeerAttestor.attest(evidence: evidence(childExecutableHash: String(repeating: "d", count: 64)), policy: policy()) == .failure(.childExecutableDigestMismatch), "unapproved MCP child executable digest is rejected")
    check(CanonicalTunnelPeerAttestor.attest(evidence: evidence(childExecutableHash: "not-a-digest"), policy: policy()) == .failure(.invalidChildExecutableDigest), "malformed MCP child executable digest is rejected")
    check(CanonicalTunnelPeerAttestor.attest(evidence: evidence(profile: "/tmp/other.yaml"), policy: policy()) == .failure(.profilePathMismatch), "unexpected profile path is rejected")
    check(CanonicalTunnelPeerAttestor.attest(evidence: evidence(commandProfile: "/tmp/other.yaml"), policy: policy()) == .failure(.profilePathMismatch), "tunnel-client command line must name the app-owned profile")
    check(CanonicalTunnelPeerAttestor.attest(evidence: evidence(profileHash: String(repeating: "d", count: 64)), policy: policy()) == .failure(.profileDigestMismatch), "changed profile contents are rejected")
    check(CanonicalTunnelPeerAttestor.attest(evidence: evidence(tunnel: "tunnel_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"), policy: policy()) == .failure(.tunnelIDMismatch), "different tunnel ID is rejected")
    check(CanonicalTunnelPeerAttestor.attest(evidence: evidence(tunnel: "not-a-tunnel"), policy: policy()) == .failure(.invalidTunnelID), "malformed tunnel ID is rejected")
    check(CanonicalTunnelPeerAttestor.attest(evidence: evidence(credential: "different-key-ref"), policy: policy()) == .failure(.credentialReferenceMismatch), "different runtime credential principal is rejected")
    check(CanonicalTunnelPeerAttestor.attest(evidence: evidence(credential: " "), policy: policy()) == .failure(.invalidCredentialReference), "blank credential reference is rejected")
    check(CanonicalTunnelPeerAttestor.attest(evidence: evidence(source: .environment), policy: policy()) == .failure(.credentialSourceNotFileBacked), "environment-delivered runtime key is rejected")
    check(CanonicalTunnelPeerAttestor.attest(evidence: evidence(source: .literal), policy: policy()) == .failure(.credentialSourceNotFileBacked), "literal runtime key is rejected")
    check(CanonicalTunnelPeerAttestor.attest(evidence: evidence(inheritedKeys: ["CONTROL_PLANE_API_KEY"]), policy: policy()) == .failure(.inheritedCredentialEnvironment), "inherited control-plane key environment is rejected")
    check(CanonicalTunnelPeerAttestor.attest(evidence: evidence(inheritedKeys: ["OPENAI_API_KEY"]), policy: policy()) == .failure(.inheritedCredentialEnvironment), "inherited OpenAI key environment is rejected")

    let childRestartEvidence = evidence(childPID: 415, childStart: 1_800_000_005, childPIDVersion: 8)
    let childRestart = CanonicalTunnelPeerAttestor.attest(evidence: childRestartEvidence, policy: policy())
    guard case let .success(childRestartContext) = childRestart else {
        preconditionFailure("new child generation under same client must attest")
    }
    check(childRestartContext.peerID == validContext.peerID, "child restart retains stable tunnel peer identity")
    check(childRestartContext.processGenerationID != validContext.processGenerationID, "child restart changes process-generation identity")

    let newClientPolicy = policy(clientPID: 420, clientStart: 1_800_000_100)
    let newClientEvidence = evidence(childPID: 421, childParentPID: 420, childStart: 1_800_000_101, childPIDVersion: 9, clientPID: 420, clientStart: 1_800_000_100)
    let newClient = CanonicalTunnelPeerAttestor.attest(evidence: newClientEvidence, policy: newClientPolicy)
    guard case let .success(newClientContext) = newClient else {
        preconditionFailure("new tunnel-client generation under same tunnel and credential must attest")
    }
    check(newClientContext.peerID == validContext.peerID, "supervised client restart preserves stable peer identity when tunnel and credential principal are unchanged")
    check(newClientContext.processGenerationID != validContext.processGenerationID, "supervised client restart changes process generation")
    check(validContext.credentialReferenceID != "runtime-key-secret", "context never contains runtime-key material")
    return passed
}
