import CryptoKit
import Foundation
import ShermanStCore

/// Data-only app-launch intent. The plan pins the local allowlist decision and
/// root generation used by canonical commit preparation; it does not resolve,
/// launch, or control an application.
struct CanonicalApplicationLaunchPlan: CanonicalEffectPlan, Sendable {
    static let supportedBundleIdentifiers: Set<String> = [
        "com.apple.finder",
        "com.apple.TextEdit",
        "com.apple.Preview",
        "com.apple.Terminal"
    ]

    let operationID: String
    let intentFingerprint: String
    let root: CommitRootToken
    let kind: CanonicalEffectKind = .applicationLaunch
    let requiredApprovalBinding: ApprovalBinding? = nil
    let requiredApprovalRequirement: ApprovalRequirement? = nil
    let requiredGrant: CanonicalGrantBinding? = nil
    let planFingerprint: String
    let bundleIdentifier: String

    init?(
        operationID: String,
        bundleIdentifier: String,
        root: CommitRootToken
    ) {
        guard UUID(uuidString: operationID) != nil,
              Self.supportedBundleIdentifiers.contains(bundleIdentifier),
              !root.descriptorIdentity.isEmpty else {
            return nil
        }

        let intent = Self.fingerprint([
            "operation", "app.open",
            "bundle-identifier", bundleIdentifier
        ])
        self.operationID = operationID.lowercased()
        self.intentFingerprint = intent
        self.root = root
        self.planFingerprint = Self.fingerprint([
            "kind", "application-launch",
            "operation-id", operationID.lowercased(),
            "intent-fingerprint", intent,
            "root-id", root.id,
            "root-descriptor-identity", root.descriptorIdentity,
            "bundle-identifier", bundleIdentifier
        ])
        self.bundleIdentifier = bundleIdentifier
    }

    private static func fingerprint(_ values: [String]) -> String {
        var encoded = Data()
        for value in values {
            let bytes = Array(value.utf8)
            var length = UInt64(bytes.count).bigEndian
            withUnsafeBytes(of: &length) { encoded.append(contentsOf: $0) }
            encoded.append(contentsOf: bytes)
        }
        return SHA256.hash(data: encoded).map { String(format: "%02x", $0) }.joined()
    }
}
