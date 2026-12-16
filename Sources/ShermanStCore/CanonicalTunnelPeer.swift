import CryptoKit
import Darwin
import Foundation

/// Credential delivery mode declared by the app-owned tunnel profile.
/// Only file references are accepted for stdio because tunnel-client's child
/// inherits the parent's environment.
public enum CanonicalTunnelCredentialSource: String, Equatable, Sendable {
    case fileReference
    case environment
    case literal
}

/// Process evidence collected by the local app from its own launch record and
/// macOS process/socket inspection. No field is supplied by MCP clientInfo or
/// other remote request metadata.
public struct CanonicalTunnelPeerEvidence: Equatable, Sendable {
    public let localPeerPID: Int32
    public let auditTokenPID: Int32
    public let auditTokenEUID: UInt32
    public let childPID: Int32
    public let childUID: UInt32
    public let childParentPID: Int32
    public let childStartTime: UInt64
    public let childExecutablePath: String
    public let childExecutableSHA256: String
    public let childPIDVersion: UInt32
    public let clientPID: Int32
    public let clientUID: UInt32
    public let clientParentPID: Int32
    public let clientStartTime: UInt64
    public let clientExecutablePath: String
    public let clientExecutableSHA256: String
    public let clientProfilePath: String
    public let clientProfilePathArgument: String
    public let clientProfileSHA256: String
    public let tunnelID: String
    public let credentialReferenceID: String
    public let credentialSource: CanonicalTunnelCredentialSource
    public let inheritedCredentialEnvironmentKeys: Set<String>

    public init(
        localPeerPID: Int32,
        auditTokenPID: Int32,
        auditTokenEUID: UInt32,
        childPID: Int32,
        childUID: UInt32,
        childParentPID: Int32,
        childStartTime: UInt64,
        childExecutablePath: String,
        childExecutableSHA256: String,
        childPIDVersion: UInt32,
        clientPID: Int32,
        clientUID: UInt32,
        clientParentPID: Int32,
        clientStartTime: UInt64,
        clientExecutablePath: String,
        clientExecutableSHA256: String,
        clientProfilePath: String,
        clientProfilePathArgument: String,
        clientProfileSHA256: String,
        tunnelID: String,
        credentialReferenceID: String,
        credentialSource: CanonicalTunnelCredentialSource,
        inheritedCredentialEnvironmentKeys: Set<String>
    ) {
        self.localPeerPID = localPeerPID
        self.auditTokenPID = auditTokenPID
        self.auditTokenEUID = auditTokenEUID
        self.childPID = childPID
        self.childUID = childUID
        self.childParentPID = childParentPID
        self.childStartTime = childStartTime
        self.childExecutablePath = childExecutablePath
        self.childExecutableSHA256 = childExecutableSHA256
        self.childPIDVersion = childPIDVersion
        self.clientPID = clientPID
        self.clientUID = clientUID
        self.clientParentPID = clientParentPID
        self.clientStartTime = clientStartTime
        self.clientExecutablePath = clientExecutablePath
        self.clientExecutableSHA256 = clientExecutableSHA256
        self.clientProfilePath = clientProfilePath
        self.clientProfilePathArgument = clientProfilePathArgument
        self.clientProfileSHA256 = clientProfileSHA256
        self.tunnelID = tunnelID
        self.credentialReferenceID = credentialReferenceID
        self.credentialSource = credentialSource
        self.inheritedCredentialEnvironmentKeys = inheritedCredentialEnvironmentKeys
    }
}

/// Exact launch facts retained by the app before it accepts an MCP child
/// connection. A new tunnel-client launch gets a new policy generation.
public struct CanonicalTunnelPeerPolicy: Equatable, Sendable {
    public let expectedUID: UInt32
    public let expectedAppPID: Int32
    public let expectedClientPID: Int32
    public let expectedClientStartTime: UInt64
    public let expectedClientExecutablePath: String
    public let expectedClientExecutableSHA256: String
    public let expectedChildExecutablePath: String
    public let expectedChildExecutableSHA256: String
    public let expectedProfilePath: String
    public let expectedProfileSHA256: String
    public let expectedTunnelID: String
    public let expectedCredentialReferenceID: String

    public init(
        expectedUID: UInt32,
        expectedAppPID: Int32,
        expectedClientPID: Int32,
        expectedClientStartTime: UInt64,
        expectedClientExecutablePath: String,
        expectedClientExecutableSHA256: String,
        expectedChildExecutablePath: String,
        expectedChildExecutableSHA256: String,
        expectedProfilePath: String,
        expectedProfileSHA256: String,
        expectedTunnelID: String,
        expectedCredentialReferenceID: String
    ) {
        self.expectedUID = expectedUID
        self.expectedAppPID = expectedAppPID
        self.expectedClientPID = expectedClientPID
        self.expectedClientStartTime = expectedClientStartTime
        self.expectedClientExecutablePath = expectedClientExecutablePath
        self.expectedClientExecutableSHA256 = expectedClientExecutableSHA256
        self.expectedChildExecutablePath = expectedChildExecutablePath
        self.expectedChildExecutableSHA256 = expectedChildExecutableSHA256
        self.expectedProfilePath = expectedProfilePath
        self.expectedProfileSHA256 = expectedProfileSHA256
        self.expectedTunnelID = expectedTunnelID
        self.expectedCredentialReferenceID = expectedCredentialReferenceID
    }
}

public enum CanonicalTunnelPeerAttestationFailure: String, Error, Equatable, Sendable {
    case invalidChildProcess
    case invalidClientProcess
    case parentProcessMismatch
    case appParentMismatch
    case socketPeerIdentityMismatch
    case processOwnerMismatch
    case missingProcessStartTime
    case missingChildProcessVersion
    case executablePathMismatch
    case executableDigestMismatch
    case invalidExecutableDigest
    case childExecutablePathMismatch
    case childExecutableDigestMismatch
    case invalidChildExecutableDigest
    case profilePathMismatch
    case profileDigestMismatch
    case invalidProfileDigest
    case tunnelIDMismatch
    case invalidTunnelID
    case credentialReferenceMismatch
    case invalidCredentialReference
    case credentialSourceNotFileBacked
    case inheritedCredentialEnvironment
}

/// Authenticated local tunnel peer. Deliberately contains no ChatGPT user,
/// workspace-member, conversation, or MCP clientInfo identity.
public struct CanonicalTunnelPeerContext: Equatable, Sendable {
    public let peerID: String
    public let processGenerationID: String
    public let tunnelID: String
    public let credentialReferenceID: String
    public let clientPID: Int32
    public let clientStartTime: UInt64
    public let childPID: Int32
    public let childStartTime: UInt64
    public let childPIDVersion: UInt32
    public let clientExecutableSHA256: String
    public let childExecutableSHA256: String
    public let profileSHA256: String

}

public enum CanonicalTunnelPeerAttestor {
    public static func attest(
        evidence: CanonicalTunnelPeerEvidence,
        policy: CanonicalTunnelPeerPolicy
    ) -> Result<CanonicalTunnelPeerContext, CanonicalTunnelPeerAttestationFailure> {
        guard evidence.childPID > 1,
              evidence.clientPID > 1,
              evidence.childPID != evidence.clientPID,
              policy.expectedAppPID > 1 else {
            return .failure(.invalidChildProcess)
        }
        guard evidence.localPeerPID == evidence.childPID,
              evidence.auditTokenPID == evidence.childPID else {
            return .failure(.socketPeerIdentityMismatch)
        }
        guard evidence.clientPID == policy.expectedClientPID,
              evidence.childParentPID == policy.expectedClientPID else {
            return .failure(.parentProcessMismatch)
        }
        guard evidence.clientParentPID == policy.expectedAppPID else {
            return .failure(.appParentMismatch)
        }
        guard evidence.auditTokenEUID == policy.expectedUID,
              evidence.childUID == policy.expectedUID,
              evidence.clientUID == policy.expectedUID else {
            return .failure(.processOwnerMismatch)
        }
        guard evidence.clientStartTime > 0,
              evidence.childStartTime > 0,
              evidence.clientStartTime == policy.expectedClientStartTime else {
            return .failure(.missingProcessStartTime)
        }
        guard evidence.childPIDVersion > 0 else {
            return .failure(.missingChildProcessVersion)
        }
        guard isCanonicalAbsolutePath(evidence.clientExecutablePath),
              evidence.clientExecutablePath == policy.expectedClientExecutablePath else {
            return .failure(.executablePathMismatch)
        }
        guard isSHA256(evidence.clientExecutableSHA256),
              evidence.clientExecutableSHA256 == policy.expectedClientExecutableSHA256 else {
            return .failure(isSHA256(evidence.clientExecutableSHA256) ? .executableDigestMismatch : .invalidExecutableDigest)
        }
        guard isCanonicalAbsolutePath(evidence.childExecutablePath),
              evidence.childExecutablePath == policy.expectedChildExecutablePath else {
            return .failure(.childExecutablePathMismatch)
        }
        guard isSHA256(evidence.childExecutableSHA256),
              evidence.childExecutableSHA256 == policy.expectedChildExecutableSHA256 else {
            return .failure(isSHA256(evidence.childExecutableSHA256) ? .childExecutableDigestMismatch : .invalidChildExecutableDigest)
        }
        guard isCanonicalAbsolutePath(evidence.clientProfilePath),
              evidence.clientProfilePath == policy.expectedProfilePath,
              evidence.clientProfilePathArgument == policy.expectedProfilePath else {
            return .failure(.profilePathMismatch)
        }
        guard isSHA256(evidence.clientProfileSHA256),
              evidence.clientProfileSHA256 == policy.expectedProfileSHA256 else {
            return .failure(isSHA256(evidence.clientProfileSHA256) ? .profileDigestMismatch : .invalidProfileDigest)
        }
        guard isValidTunnelID(evidence.tunnelID),
              evidence.tunnelID == policy.expectedTunnelID else {
            return .failure(isValidTunnelID(evidence.tunnelID) ? .tunnelIDMismatch : .invalidTunnelID)
        }
        guard isOpaqueIdentifier(evidence.credentialReferenceID),
              evidence.credentialReferenceID == policy.expectedCredentialReferenceID else {
            return .failure(isOpaqueIdentifier(evidence.credentialReferenceID) ? .credentialReferenceMismatch : .invalidCredentialReference)
        }
        guard evidence.credentialSource == .fileReference else {
            return .failure(.credentialSourceNotFileBacked)
        }
        guard evidence.inheritedCredentialEnvironmentKeys.isEmpty else {
            return .failure(.inheritedCredentialEnvironment)
        }

        let peerID = digest([
            "sherman-tunnel-peer-v1",
            evidence.tunnelID,
            evidence.credentialReferenceID
        ])
        let generationID = digest([
            "sherman-tunnel-process-generation-v1",
            peerID,
            String(evidence.clientPID),
            String(evidence.clientStartTime),
            String(evidence.childPID),
            String(evidence.childStartTime),
            String(evidence.childPIDVersion),
            evidence.clientExecutableSHA256,
            evidence.childExecutableSHA256,
            evidence.clientProfileSHA256
        ])
        return .success(CanonicalTunnelPeerContext(
            peerID: peerID,
            processGenerationID: generationID,
            tunnelID: evidence.tunnelID,
            credentialReferenceID: evidence.credentialReferenceID,
            clientPID: evidence.clientPID,
            clientStartTime: evidence.clientStartTime,
            childPID: evidence.childPID,
            childStartTime: evidence.childStartTime,
            childPIDVersion: evidence.childPIDVersion,
            clientExecutableSHA256: evidence.clientExecutableSHA256,
            childExecutableSHA256: evidence.childExecutableSHA256,
            profileSHA256: evidence.clientProfileSHA256
        ))
    }

    private static func isCanonicalAbsolutePath(_ value: String) -> Bool {
        guard value.hasPrefix("/"), !value.contains("\0"), !value.contains("//"),
              let separator = value.lastIndex(of: "/"), separator != value.startIndex else {
            return false
        }
        let components = value.split(separator: "/", omittingEmptySubsequences: false)
        guard !components.contains("."),
              !components.contains(".."),
              components.last?.isEmpty == false else { return false }
        let parent = String(value[..<separator])
        guard let resolvedParent = realpath(parent, nil) else { return false }
        let canonicalParent = String(cString: resolvedParent)
        free(resolvedParent)
        return canonicalParent == parent
    }

    private static func isSHA256(_ value: String) -> Bool {
        value.count == 64 && value.unicodeScalars.allSatisfy {
            (48...57).contains($0.value) || (97...102).contains($0.value)
        }
    }

    private static func isValidTunnelID(_ value: String) -> Bool {
        value.range(
            of: #"^tunnel_(?:[a-z0-9]{32}|[a-z0-9]{4}_[a-z0-9]{32})$"#,
            options: .regularExpression
        ) != nil
    }

    private static func isOpaqueIdentifier(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 128 &&
        value.unicodeScalars.allSatisfy { !CharacterSet.whitespacesAndNewlines.contains($0) && !CharacterSet.controlCharacters.contains($0) }
    }

    private static func digest(_ fields: [String]) -> String {
        var data = Data()
        for field in fields {
            let bytes = Data(field.utf8)
            var length = UInt64(bytes.count).bigEndian
            withUnsafeBytes(of: &length) { data.append(contentsOf: $0) }
            data.append(bytes)
        }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
