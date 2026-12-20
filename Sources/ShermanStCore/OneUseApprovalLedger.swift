import CryptoKit
import Foundation

/// Non-secret identity for the exact action a local approval is being requested for.
/// Secret payload bytes are deliberately never part of an approval binding.
public enum ApprovalBinding: Equatable, Sendable {
    case deletionManifest(digest: String, itemCount: Int, totalBytes: UInt64, targetSummaries: [String])
    case criticalSetting(name: String, requestedValueSummary: String, requestedValueFingerprint: String)
    case uncertainDestructiveAction(requestFingerprint: String)
    case secretDisclosure(secretReference: String, secretRevision: String, destination: String, purpose: String)
    case supervisedGUISession(durationSeconds: Int, triggerSummary: String, requestFingerprint: String)
    case supervisedTerminalSession(durationSeconds: Int, triggerSummary: String, requestFingerprint: String)
    case guiAction(action: String, targetSummary: String, requestFingerprint: String)
    case bridgeTransfer(direction: String, sourceSHA256: String, sourceSize: UInt64, targetID: String, targetPath: String, purpose: String)

    /// Stable fingerprint tying the displayed approval binding to the exact
    /// immutable operation intent. Secret-disclosure fields are length-prefixed
    /// before hashing so delimiters inside user-controlled values are unambiguous.
    package var canonicalIntentFingerprint: String {
        switch self {
        case let .deletionManifest(digest, _, _, _):
            return digest
        case let .criticalSetting(_, _, fingerprint):
            return fingerprint
        case let .uncertainDestructiveAction(fingerprint):
            return fingerprint
        case let .secretDisclosure(reference, revision, destination, purpose):
            var encoded = Data()
            for value in [reference, revision, destination, purpose] {
                let bytes = Array(value.utf8)
                var length = UInt64(bytes.count).bigEndian
                withUnsafeBytes(of: &length) { encoded.append(contentsOf: $0) }
                encoded.append(contentsOf: bytes)
            }
            return SHA256.hash(data: encoded).map { String(format: "%02x", $0) }.joined()
        case let .supervisedGUISession(_, _, fingerprint):
            return fingerprint
        case let .supervisedTerminalSession(_, _, fingerprint):
            return fingerprint
        case let .guiAction(_, _, fingerprint):
            return fingerprint
        case let .bridgeTransfer(direction, sourceSHA256, sourceSize, targetID, targetPath, purpose):
            var encoded = Data()
            for value in [direction, sourceSHA256, String(sourceSize), targetID, targetPath, purpose] {
                let bytes = Array(value.utf8)
                var length = UInt64(bytes.count).bigEndian
                withUnsafeBytes(of: &length) { encoded.append(contentsOf: $0) }
                encoded.append(contentsOf: bytes)
            }
            return SHA256.hash(data: encoded).map { String(format: "%02x", $0) }.joined()
        }
    }
}

public struct ApprovalChallenge: Equatable, Sendable, Identifiable {
    public let id: String
    public let requestID: String
    public let requirement: ApprovalRequirement
    public let binding: ApprovalBinding
    public let issuedAt: Date
    public let expiresAt: Date

    public init(
        id: String,
        requestID: String,
        requirement: ApprovalRequirement,
        binding: ApprovalBinding,
        issuedAt: Date,
        expiresAt: Date
    ) {
        self.id = id
        self.requestID = requestID
        self.requirement = requirement
        self.binding = binding
        self.issuedAt = issuedAt
        self.expiresAt = expiresAt
    }
}

/// Compatibility façade for the local approval UI. All challenge state lives in
/// the shared CanonicalCommitAuthority; this actor owns no challenge dictionary.
/// Remote ingress must never receive access to the local approval methods.
public actor OneUseApprovalLedger {
    public static let maximumChallengeLifetime: TimeInterval = 120

    private let authority: CanonicalCommitAuthority

    public init() {
        authority = CanonicalCommitAuthority()
    }

    package init(authority: CanonicalCommitAuthority) {
        self.authority = authority
    }

    @discardableResult
    package func issue(_ challenge: ApprovalChallenge) -> Bool {
        authority.issueApproval(challenge, now: challenge.issuedAt)
    }

    /// Call only from a direct local approval interaction after presenting the
    /// exact challenge details. A remote payload must never reach this method.
    @discardableResult
    package func approveLocally(
        challengeID: String,
        requestID: String,
        binding: ApprovalBinding,
        now: Date
    ) -> Bool {
        authority.approveLocally(id: challengeID, requestID: requestID, binding: binding, now: now)
    }

    /// Compatibility consume for the local approval bridge. Production effect
    /// start must consume inside CanonicalCommitAuthority.commit, not separately.
    @discardableResult
    package func consume(
        challengeID: String,
        requestID: String,
        binding: ApprovalBinding,
        now: Date
    ) -> Bool {
        authority.consumeApproval(id: challengeID, requestID: requestID, binding: binding, now: now)
    }

    package func invalidate(challengeID: String) {
        authority.invalidateApproval(id: challengeID)
    }

    package static func requirementMatchesBinding(
        _ requirement: ApprovalRequirement,
        _ binding: ApprovalBinding
    ) -> Bool {
        switch (requirement, binding) {
        case (.permanentDeletion, .deletionManifest):
            return true
        case let (.criticalSecuritySetting(requiredName), .criticalSetting(bindingName, _, _)):
            return requiredName == bindingName
        case (.uncertainDestructiveEffect, .uncertainDestructiveAction):
            return true
        case let (.secretDisclosure(requiredDestination, requiredPurpose),
                  .secretDisclosure(_, _, bindingDestination, bindingPurpose)):
            return requiredDestination == bindingDestination && requiredPurpose == bindingPurpose
        case let (.supervisedGUISession(requiredDuration),
                  .supervisedGUISession(bindingDuration, _, _)):
            return requiredDuration == bindingDuration && requiredDuration > 0
        case let (.supervisedTerminalSession(requiredDuration),
                  .supervisedTerminalSession(bindingDuration, _, _)):
            return requiredDuration == bindingDuration && requiredDuration > 0
        case (.guiAction, .guiAction):
            return true
        case let (.bridgeTransfer(reqDirection, reqTargetID, reqTargetPath, reqPurpose),
                  .bridgeTransfer(bindDirection, _, _, bindTargetID, bindTargetPath, bindPurpose)):
            return reqDirection == bindDirection &&
                reqTargetID == bindTargetID &&
                reqTargetPath == bindTargetPath &&
                reqPurpose == bindPurpose
        default:
            return false
        }
    }

    package static func bindingIsWellFormed(_ binding: ApprovalBinding) -> Bool {
        switch binding {
        case let .deletionManifest(digest, itemCount, _, targets):
            return !digest.isEmpty && itemCount > 0 && targets.count == itemCount &&
                targets.allSatisfy { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        case let .criticalSetting(name, summary, fingerprint):
            return !name.isEmpty && !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !fingerprint.isEmpty
        case let .uncertainDestructiveAction(fingerprint):
            return !fingerprint.isEmpty
        case let .secretDisclosure(reference, revision, destination, purpose):
            return !reference.isEmpty && !revision.isEmpty &&
                !destination.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                !purpose.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case let .supervisedGUISession(durationSeconds, triggerSummary, fingerprint):
            return durationSeconds > 0 &&
                durationSeconds <= SupervisedGUISessionDuration.sixtyMinutes.rawValue &&
                !triggerSummary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                !fingerprint.isEmpty
        case let .supervisedTerminalSession(durationSeconds, triggerSummary, fingerprint):
            return durationSeconds > 0 &&
                durationSeconds <= SupervisedTerminalSessionDuration.sixtyMinutes.rawValue &&
                !triggerSummary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                !fingerprint.isEmpty
        case let .guiAction(action, targetSummary, fingerprint):
            return !action.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                !targetSummary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                !fingerprint.isEmpty
        case let .bridgeTransfer(direction, sourceSHA256, _, targetID, targetPath, purpose):
            let validDirection = (direction == "push" || direction == "pull")
            let normalizedSHA = sourceSHA256.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let validSHA = normalizedSHA.count == 64 &&
                normalizedSHA.unicodeScalars.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) }
            return validDirection &&
                validSHA &&
                !targetID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                !targetPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                !purpose.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }
}
