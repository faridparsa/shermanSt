import CryptoKit
import Foundation
import ShermanStCore

/// Immutable metadata-only directory-listing plan. The opened directory
/// descriptor pins the exact target object beneath the admitted root; this
/// plan neither enumerates entries nor reads file contents.
struct CanonicalMetadataListingPlan: CanonicalEffectPlan, Sendable {
    let operationID: String
    let intentFingerprint: String
    let root: CommitRootToken
    let kind: CanonicalEffectKind = .metadataOperation
    let requiredApprovalBinding: ApprovalBinding? = nil
    let requiredApprovalRequirement: ApprovalRequirement? = nil
    let requiredGrant: CanonicalGrantBinding? = nil
    let planFingerprint: String
    let pathComponents: [String]
    let descriptorRoot: ReadOnlyDescriptorRoot
    let directory: OpenedReadOnlyObject

    init?(
        operationID: String,
        intentFingerprint: String,
        root: CommitRootToken,
        descriptorRoot: ReadOnlyDescriptorRoot,
        pathComponents: [String]
    ) {
        guard UUID(uuidString: operationID) != nil,
              !intentFingerprint.isEmpty,
              root.descriptor === descriptorRoot,
              !root.descriptorIdentity.isEmpty,
              pathComponents.allSatisfy(Self.isCanonicalComponent) else {
            return nil
        }

        let opened: OpenedReadOnlyObject
        do {
            opened = pathComponents.isEmpty
                ? try descriptorRoot.openRootDirectory()
                : try descriptorRoot.openDirectory(pathComponents: pathComponents)
        } catch {
            return nil
        }

        guard opened.metadata.kind == .directory,
              opened.rootIdentityFingerprint == root.descriptorIdentity,
              !opened.identityFingerprint.isEmpty else {
            return nil
        }

        self.operationID = operationID.lowercased()
        self.intentFingerprint = intentFingerprint
        self.root = root
        self.pathComponents = pathComponents
        self.descriptorRoot = descriptorRoot
        self.directory = opened
        self.planFingerprint = Self.fingerprint([
            "kind", "metadata-directory-listing",
            "operation-id", operationID.lowercased(),
            "intent-fingerprint", intentFingerprint,
            "root-id", root.id,
            "root-descriptor-identity", root.descriptorIdentity,
            "target-descriptor-identity", opened.identityFingerprint,
            "path-component-count", String(pathComponents.count)
        ] + pathComponents.enumerated().flatMap { ["path-component-\($0.offset)", $0.element] })
    }

    /// Reopens the requested relative path beneath the retained root and
    /// compares the new descriptor identity with the pinned target. Call this
    /// after any asynchronous approval boundary and immediately before a
    /// future metadata enumerator starts.
    func revalidateTarget() -> Bool {
        guard root.descriptor === descriptorRoot,
              root.descriptorIdentity == descriptorRoot.identityFingerprint,
              let current = try? directory.currentMetadata(),
              current.kind == .directory,
              current.identity == directory.metadata.identity else {
            return false
        }

        let reopened: OpenedReadOnlyObject
        do {
            reopened = pathComponents.isEmpty
                ? try descriptorRoot.openRootDirectory()
                : try descriptorRoot.openDirectory(pathComponents: pathComponents)
        } catch {
            return false
        }
        return reopened.rootIdentityFingerprint == root.descriptorIdentity &&
            reopened.identityFingerprint == directory.identityFingerprint
    }

    private static func isCanonicalComponent(_ value: String) -> Bool {
        !value.isEmpty &&
        value != "." &&
        value != ".." &&
        !value.contains("/") &&
        !value.unicodeScalars.contains(where: { $0.value == 0 })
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
