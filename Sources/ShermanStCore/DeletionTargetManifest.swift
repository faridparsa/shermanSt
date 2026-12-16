import CryptoKit
import Foundation

/// Stable identity supplied by a trusted descriptor-based resolver.
/// A missing/zero file number is not accepted as an object identity.
public struct FileObjectIdentity: Equatable, Hashable, Sendable {
    public let deviceNumber: UInt64
    public let fileNumber: UInt64
    public let creationTimeNanoseconds: Int64

    public init(
        deviceNumber: UInt64,
        fileNumber: UInt64,
        creationTimeNanoseconds: Int64
    ) {
        self.deviceNumber = deviceNumber
        self.fileNumber = fileNumber
        self.creationTimeNanoseconds = creationTimeNanoseconds
    }

    public var isValid: Bool {
        fileNumber != 0
    }
}

/// Identity for one admitted root instance. Mount generation must change after
/// unmount/remount even when the visible path and underlying device are reused.
public struct DeletionRootSnapshot: Equatable, Sendable {
    public let rootIdentifier: String
    public let mountGeneration: String
    public let displayName: String
    public let objectIdentity: FileObjectIdentity

    public init(
        rootIdentifier: String,
        mountGeneration: String,
        displayName: String,
        objectIdentity: FileObjectIdentity
    ) {
        self.rootIdentifier = rootIdentifier
        self.mountGeneration = mountGeneration
        self.displayName = displayName
        self.objectIdentity = objectIdentity
    }
}

public enum DeletionTargetKind: String, Equatable, Sendable {
    case regularFile
    case directory
    case symbolicLink
    case other
}

/// Metadata for one directory entry in a fully enumerated deletion target set.
/// The caller must obtain this through trusted no-follow descriptor-relative
/// resolution; this value type does not resolve paths or inspect the filesystem.
public struct DeletionTargetSnapshot: Equatable, Sendable {
    public let rootIdentifier: String
    public let mountGeneration: String
    public let pathComponents: [String]
    public let parentIdentity: FileObjectIdentity
    public let objectIdentity: FileObjectIdentity
    public let kind: DeletionTargetKind
    public let logicalSize: UInt64
    public let modifiedTimeNanoseconds: Int64
    public let changeTimeNanoseconds: Int64
    /// Per-directory-entry identity when the volume supports ATTR_CMNEXT_LINKID.
    public let linkIdentifier: UInt64?
    /// Optional write-generation counter; zero is invalid (for example, mmap can make it unavailable).
    public let writeGenerationCount: UInt32?
    public let linkCount: UInt64

    public init(
        rootIdentifier: String,
        mountGeneration: String,
        pathComponents: [String],
        parentIdentity: FileObjectIdentity,
        objectIdentity: FileObjectIdentity,
        kind: DeletionTargetKind,
        logicalSize: UInt64,
        modifiedTimeNanoseconds: Int64,
        changeTimeNanoseconds: Int64,
        linkIdentifier: UInt64? = nil,
        writeGenerationCount: UInt32? = nil,
        linkCount: UInt64
    ) {
        self.rootIdentifier = rootIdentifier
        self.mountGeneration = mountGeneration
        self.pathComponents = pathComponents
        self.parentIdentity = parentIdentity
        self.objectIdentity = objectIdentity
        self.kind = kind
        self.logicalSize = logicalSize
        self.modifiedTimeNanoseconds = modifiedTimeNanoseconds
        self.changeTimeNanoseconds = changeTimeNanoseconds
        self.linkIdentifier = linkIdentifier
        self.writeGenerationCount = writeGenerationCount
        self.linkCount = linkCount
    }
}

public enum DeletionManifestError: Error, Equatable, Sendable {
    case emptyRoots
    case emptyTargets
    case invalidRootIdentifier
    case invalidMountGeneration
    case invalidRootDisplayName
    case invalidRootObjectIdentity
    case duplicateRootIdentifier
    case duplicateRootDisplayName
    case duplicateRootObjectIdentity
    case unusedRoot
    case missingRoot
    case mountGenerationMismatch
    case invalidPath
    case rootTargetNotAllowed
    case invalidObjectIdentity
    case invalidParentIdentity
    case crossDeviceIdentity
    case unsupportedObjectKind
    case duplicateTargetPath
    case parentIdentityMismatch
    case parentNotDirectory
    case invalidLinkCount
    case invalidLinkIdentifier
    case invalidWriteGenerationCount
    case sizeOverflow
}

public struct DeletionTargetManifest: Equatable, Sendable {
    public let roots: [DeletionRootSnapshot]
    public let targets: [DeletionTargetSnapshot]
    public let itemCount: Int
    public let totalBytes: UInt64
    public let digest: String
    public let targetSummaries: [String]

    public var approvalBinding: ApprovalBinding {
        .deletionManifest(
            digest: digest,
            itemCount: itemCount,
            totalBytes: totalBytes,
            targetSummaries: targetSummaries
        )
    }

    /// Digest equality is checked together with the canonical values. The
    /// digest is a compact binding, not a substitute for exact comparison.
    public func isExactlyEqual(to other: DeletionTargetManifest) -> Bool {
        digest == other.digest &&
        roots == other.roots &&
        targets == other.targets &&
        itemCount == other.itemCount &&
        totalBytes == other.totalBytes &&
        targetSummaries == other.targetSummaries
    }
}

public enum DeletionManifestRevalidationResult: Equatable, Sendable {
    case unchanged
    case changed
}

public enum DeletionManifestBuilder {
    private struct TargetPathKey: Hashable {
        let rootIdentifier: String
        let mountGeneration: String
        let components: [String]
    }

    /// Builds a deterministic approval manifest from already-resolved metadata.
    /// The caller is responsible for complete recursive enumeration and must
    /// not follow symlinks or cross an inactive root/mount generation.
    public static func build(
        roots inputRoots: [DeletionRootSnapshot],
        targets inputTargets: [DeletionTargetSnapshot]
    ) throws -> DeletionTargetManifest {
        guard !inputRoots.isEmpty else { throw DeletionManifestError.emptyRoots }
        guard !inputTargets.isEmpty else { throw DeletionManifestError.emptyTargets }

        var rootsByIdentifier: [String: DeletionRootSnapshot] = [:]
        var seenDisplayNames = Set<String>()
        var seenRootObjects = Set<FileObjectIdentity>()
        for root in inputRoots {
            guard isNonblankToken(root.rootIdentifier) else {
                throw DeletionManifestError.invalidRootIdentifier
            }
            guard isNonblankToken(root.mountGeneration) else {
                throw DeletionManifestError.invalidMountGeneration
            }
            guard isDisplayable(root.displayName) else {
                throw DeletionManifestError.invalidRootDisplayName
            }
            guard root.objectIdentity.isValid else {
                throw DeletionManifestError.invalidRootObjectIdentity
            }
            guard seenDisplayNames.insert(root.displayName).inserted else {
                throw DeletionManifestError.duplicateRootDisplayName
            }
            guard seenRootObjects.insert(root.objectIdentity).inserted else {
                throw DeletionManifestError.duplicateRootObjectIdentity
            }
            guard rootsByIdentifier[root.rootIdentifier] == nil else {
                throw DeletionManifestError.duplicateRootIdentifier
            }
            rootsByIdentifier[root.rootIdentifier] = root
        }

        var seenPaths = Set<TargetPathKey>()
        var targetByPath: [TargetPathKey: DeletionTargetSnapshot] = [:]
        for target in inputTargets {
            guard let root = rootsByIdentifier[target.rootIdentifier] else {
                throw DeletionManifestError.missingRoot
            }
            guard target.mountGeneration == root.mountGeneration else {
                throw DeletionManifestError.mountGenerationMismatch
            }
            guard !target.pathComponents.isEmpty else {
                throw DeletionManifestError.rootTargetNotAllowed
            }
            guard target.pathComponents.allSatisfy(isCanonicalComponent) else {
                throw DeletionManifestError.invalidPath
            }
            guard target.objectIdentity.isValid else {
                throw DeletionManifestError.invalidObjectIdentity
            }
            guard target.parentIdentity.isValid else {
                throw DeletionManifestError.invalidParentIdentity
            }
            guard target.objectIdentity.deviceNumber == root.objectIdentity.deviceNumber,
                  target.parentIdentity.deviceNumber == root.objectIdentity.deviceNumber else {
                throw DeletionManifestError.crossDeviceIdentity
            }
            guard target.linkCount > 0 else {
                throw DeletionManifestError.invalidLinkCount
            }
            if let linkIdentifier = target.linkIdentifier, linkIdentifier == 0 {
                throw DeletionManifestError.invalidLinkIdentifier
            }
            if let writeGenerationCount = target.writeGenerationCount, writeGenerationCount == 0 {
                throw DeletionManifestError.invalidWriteGenerationCount
            }
            guard target.kind == .regularFile || target.kind == .directory else {
                throw DeletionManifestError.unsupportedObjectKind
            }

            let key = TargetPathKey(
                rootIdentifier: target.rootIdentifier,
                mountGeneration: target.mountGeneration,
                components: target.pathComponents
            )
            guard seenPaths.insert(key).inserted else {
                throw DeletionManifestError.duplicateTargetPath
            }
            targetByPath[key] = target
        }

        for target in inputTargets {
            guard let root = rootsByIdentifier[target.rootIdentifier] else {
                throw DeletionManifestError.missingRoot
            }
            if target.pathComponents.count == 1 {
                guard target.parentIdentity == root.objectIdentity else {
                    throw DeletionManifestError.parentIdentityMismatch
                }
                continue
            }

            for ancestorLength in 1..<target.pathComponents.count {
                let ancestorKey = TargetPathKey(
                    rootIdentifier: target.rootIdentifier,
                    mountGeneration: target.mountGeneration,
                    components: Array(target.pathComponents.prefix(ancestorLength))
                )
                if let ancestor = targetByPath[ancestorKey], ancestor.kind != .directory {
                    throw DeletionManifestError.parentNotDirectory
                }
            }

            let parentKey = TargetPathKey(
                rootIdentifier: target.rootIdentifier,
                mountGeneration: target.mountGeneration,
                components: Array(target.pathComponents.dropLast())
            )
            if let parent = targetByPath[parentKey] {
                guard target.parentIdentity == parent.objectIdentity else {
                    throw DeletionManifestError.parentIdentityMismatch
                }
            }
        }

        let usedRootIdentifiers = Set(inputTargets.map { $0.rootIdentifier })
        guard usedRootIdentifiers.count == rootsByIdentifier.count else {
            throw DeletionManifestError.unusedRoot
        }

        let roots = inputRoots.sorted { $0.rootIdentifier < $1.rootIdentifier }
        let targets = inputTargets.sorted(by: targetOrder)
        var totalBytes: UInt64 = 0
        for target in targets where target.kind == .regularFile {
            let (sum, overflow) = totalBytes.addingReportingOverflow(target.logicalSize)
            guard !overflow else { throw DeletionManifestError.sizeOverflow }
            totalBytes = sum
        }

        let summaries = try targets.map { target -> String in
            guard let root = rootsByIdentifier[target.rootIdentifier] else {
                throw DeletionManifestError.missingRoot
            }
            let path = target.pathComponents.map(escapedDisplayComponent).joined(separator: "/")
            return "\(escapedDisplayComponent(root.displayName)):/\(path)"
        }

        let digest = canonicalDigest(roots: roots, targets: targets)
        return DeletionTargetManifest(
            roots: roots,
            targets: targets,
            itemCount: targets.count,
            totalBytes: totalBytes,
            digest: digest,
            targetSummaries: summaries
        )
    }

    public static func revalidate(
        approved: DeletionTargetManifest,
        current: DeletionTargetManifest
    ) -> DeletionManifestRevalidationResult {
        approved.isExactlyEqual(to: current) ? .unchanged : .changed
    }

    private static func isNonblankToken(_ value: String) -> Bool {
        !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        value == value.trimmingCharacters(in: .whitespacesAndNewlines) &&
        !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    }

    private static func isDisplayable(_ value: String) -> Bool {
        !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    }

    private static func isCanonicalComponent(_ component: String) -> Bool {
        !component.isEmpty &&
        component != "." &&
        component != ".." &&
        !component.contains("/") &&
        !component.unicodeScalars.contains(where: { $0.value == 0 })
    }

    private static func escapedDisplayComponent(_ component: String) -> String {
        component.unicodeScalars.map { scalar in
            if CharacterSet.controlCharacters.contains(scalar) {
                return "\\u{\(String(scalar.value, radix: 16))}"
            }
            return String(scalar)
        }.joined()
    }

    private static func targetOrder(
        _ lhs: DeletionTargetSnapshot,
        _ rhs: DeletionTargetSnapshot
    ) -> Bool {
        if lhs.rootIdentifier != rhs.rootIdentifier {
            return lhs.rootIdentifier < rhs.rootIdentifier
        }
        if lhs.mountGeneration != rhs.mountGeneration {
            return lhs.mountGeneration < rhs.mountGeneration
        }
        return lhs.pathComponents.lexicographicallyPrecedes(rhs.pathComponents)
    }

    private static func canonicalDigest(
        roots: [DeletionRootSnapshot],
        targets: [DeletionTargetSnapshot]
    ) -> String {
        var encoder = CanonicalManifestEncoder()
        encoder.append("ShermanSt.DeletionTargetManifest")
        encoder.append(UInt64(1))

        encoder.append(UInt64(roots.count))
        for root in roots {
            encoder.append(root.rootIdentifier)
            encoder.append(root.mountGeneration)
            encoder.append(root.displayName)
            encoder.append(root.objectIdentity)
        }

        encoder.append(UInt64(targets.count))
        for target in targets {
            encoder.append(target.rootIdentifier)
            encoder.append(target.mountGeneration)
            encoder.append(UInt64(target.pathComponents.count))
            for component in target.pathComponents {
                encoder.append(component)
            }
            encoder.append(target.parentIdentity)
            encoder.append(target.objectIdentity)
            encoder.append(target.kind.rawValue)
            encoder.append(target.logicalSize)
            encoder.append(target.modifiedTimeNanoseconds)
            encoder.append(target.changeTimeNanoseconds)
            encoder.appendOptional(target.linkIdentifier)
            encoder.appendOptional(target.writeGenerationCount.map { UInt64($0) })
            encoder.append(target.linkCount)
        }

        let hash = SHA256.hash(data: encoder.data)
        let hex = hash.map { String(format: "%02x", Int($0)) }.joined()
        return "sha256:\(hex)"
    }
}

private struct CanonicalManifestEncoder {
    private(set) var data = Data()

    mutating func append(_ string: String) {
        let bytes = Data(string.utf8)
        append(UInt64(bytes.count))
        data.append(bytes)
    }

    mutating func append(_ number: UInt64) {
        var bigEndian = number.bigEndian
        data.append(contentsOf: withUnsafeBytes(of: &bigEndian) { Array($0) })
    }

    mutating func append(_ number: Int64) {
        append(UInt64(bitPattern: number))
    }

    mutating func append(_ identity: FileObjectIdentity) {
        append(identity.deviceNumber)
        append(identity.fileNumber)
        append(identity.creationTimeNanoseconds)
    }

    mutating func appendOptional(_ value: UInt64?) {
        guard let value else {
            append(UInt64(0))
            return
        }
        append(UInt64(1))
        append(value)
    }
}
