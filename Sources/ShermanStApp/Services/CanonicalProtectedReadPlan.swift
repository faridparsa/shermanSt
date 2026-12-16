import CryptoKit
import Foundation
import ShermanStCore

/// Data-only, locally authorized protected-read intent. The plan pins the
/// exact regular-file descriptor, metadata revision, root generation, grant,
/// and one-use disclosure approval binding. It never reads or returns bytes.
struct CanonicalProtectedReadPlan: CanonicalEffectPlan, Sendable {
    static let maximumBytesPerSyscall = CanonicalCommitAuthority.maximumProtectedReadBytes

    let operationID: String
    let intentFingerprint: String
    let requestDigest: String
    let root: CommitRootToken
    let kind: CanonicalEffectKind = .protectedRead
    let requiredApprovalBinding: ApprovalBinding?
    let requiredApprovalRequirement: ApprovalRequirement?
    let requiredGrant: CanonicalGrantBinding?
    var requiredTargetDescriptorIdentity: String? { descriptor.identityFingerprint }
    var requiredProtectedReadRevision: String? { secretRevision }
    var requiredReadDescriptor: (any CanonicalReadDescriptor)? { descriptor }
    let planFingerprint: String

    let target: ScopedLocation
    let descriptor: OpenedReadOnlyObject
    let descriptorMetadata: ReadOnlyObjectMetadata
    let maximumBytes: Int
    let destination: String
    let purpose: String
    let secretReference: String
    let secretRevision: String

    init?(
        operationID: String,
        requestDigest: String,
        root: CommitRootToken,
        target: ScopedLocation,
        descriptor: OpenedReadOnlyObject,
        grant: CanonicalGrantBinding,
        destination: String,
        maximumBytes: Int = Self.maximumBytesPerSyscall
    ) {
        let normalizedDestination = destination.trimmingCharacters(in: .whitespacesAndNewlines)
        let purpose = grant.grant.purpose
        let effectiveNow = Date()
        guard UUID(uuidString: operationID)?.uuidString.lowercased() == operationID,
              Self.isSHA256(requestDigest),
              let admittedRoot = root.descriptor as? ReadOnlyDescriptorRoot,
              descriptor.isOpenedUnder(admittedRoot),
              descriptor.rootIdentityFingerprint == root.descriptorIdentity,
              descriptor.metadata.kind == .regularFile,
              descriptor.metadata.linkCount > 0,
              target.isCanonical,
              target.rootIdentifier == root.id,
              !target.pathComponents.isEmpty,
              target.pathComponents.allSatisfy({
                  !$0.unicodeScalars.contains(where: { $0.value == 0 })
              }),
              !grant.id.isEmpty,
              grant.revision > 0,
              grant.grant.origin == .localControlPanel,
              !grant.grant.revoked,
              grant.grant.createdAt <= effectiveNow,
              grant.grant.expiresAt > effectiveNow,
              grant.grant.expiresAt.timeIntervalSince(grant.grant.createdAt) <= OperationPolicy.maximumGrantLifetime,
              grant.grant.folder.contains(target),
              grant.target == target,
              grant.descriptorIdentity == root.descriptorIdentity,
              !purpose.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !normalizedDestination.isEmpty,
              normalizedDestination.count <= 255,
              maximumBytes > 0,
              maximumBytes <= Self.maximumBytesPerSyscall else {
            return nil
        }

        let reference = target.rootIdentifier + "/" + target.pathComponents.joined(separator: "/")
        let revision = Self.fingerprint([
            "grant-id", grant.id,
            "grant-revision", String(grant.revision),
            "descriptor-identity", descriptor.identityFingerprint,
            "file-size", String(descriptor.metadata.size),
            "file-modified-ns", String(descriptor.metadata.modifiedTimeNanoseconds),
            "file-changed-ns", String(descriptor.metadata.changeTimeNanoseconds),
            "file-links", String(descriptor.metadata.linkCount),
            "filesystem-device", String(descriptor.metadata.filesystemDevice)
        ])
        let binding = ApprovalBinding.secretDisclosure(
            secretReference: reference,
            secretRevision: revision,
            destination: normalizedDestination,
            purpose: purpose
        )
        let requirement = ApprovalRequirement.secretDisclosure(
            destination: normalizedDestination,
            purpose: purpose
        )

        self.operationID = operationID
        self.intentFingerprint = binding.canonicalIntentFingerprint
        self.requestDigest = requestDigest
        self.root = root
        self.requiredApprovalBinding = binding
        self.requiredApprovalRequirement = requirement
        self.requiredGrant = grant
        self.target = target
        self.descriptor = descriptor
        self.descriptorMetadata = descriptor.metadata
        self.maximumBytes = maximumBytes
        self.destination = normalizedDestination
        self.purpose = purpose
        self.secretReference = reference
        self.secretRevision = revision
        self.planFingerprint = Self.fingerprint([
            "kind", "protected-read",
            "operation-id", operationID,
            "request-digest", requestDigest,
            "root-id", root.id,
            "root-descriptor", root.descriptorIdentity,
            "target-root", target.rootIdentifier,
            "target-component-count", String(target.pathComponents.count)
        ] + target.pathComponents.flatMap { ["target-component", $0] } + [
            "descriptor-identity", descriptor.identityFingerprint,
            "descriptor-root-identity", descriptor.rootIdentityFingerprint,
            "metadata-revision", revision,
            "grant-id", grant.id,
            "grant-revision", String(grant.revision),
            "grant-category", grant.grant.category.rawValue,
            "grant-purpose", purpose,
            "destination", normalizedDestination,
            "maximum-bytes", String(maximumBytes),
            "approval-binding", binding.canonicalIntentFingerprint
        ])
    }

    /// Revalidates the pinned descriptor and resolves the canonical relative
    /// target again beneath the exact retained root, rejecting path replacement.
    func revalidateDescriptor() -> Bool {
        guard let admittedRoot = root.descriptor as? ReadOnlyDescriptorRoot,
              descriptor.isOpenedUnder(admittedRoot),
              descriptor.rootIdentityFingerprint == root.descriptorIdentity,
              let current = try? descriptor.currentMetadata(),
              current == descriptorMetadata,
              let currentPathObject = try? admittedRoot.openRegularFileForProtectedRead(
                pathComponents: target.pathComponents
              ) else {
            return false
        }
        return currentPathObject.isOpenedUnder(admittedRoot) &&
            currentPathObject.identityFingerprint == descriptor.identityFingerprint &&
            currentPathObject.metadata == descriptorMetadata
    }

    private static func isSHA256(_ value: String) -> Bool {
        value.utf8.count == 64 &&
            value.utf8.allSatisfy {
                ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102)
            }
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

