import Darwin
import Foundation

enum CanonicalMetadataListingObjectKind: String, Equatable, Sendable {
    case regularFile
    case directory
    case symbolicLink
    case other
}

struct CanonicalMetadataListingEntry: Equatable, Sendable {
    let name: String
    let kind: CanonicalMetadataListingObjectKind
    let fileID: UInt64
    let parentID: UInt64
    let logicalSize: UInt64
    let linkCount: UInt64
    let creationTimeNanoseconds: Int64
    let modifiedTimeNanoseconds: Int64
    let changeTimeNanoseconds: Int64
    let fileFlags: UInt32?
    let writeGenerationCount: UInt32?
    let mountStatus: UInt32?
    let linkIdentifier: UInt64?
}

struct CanonicalMetadataListingResult: Equatable, Sendable {
    let operationID: String
    let rootIdentifier: String
    let rootDescriptorIdentity: String
    let directoryDescriptorIdentity: String
    let pathComponents: [String]
    let entries: [CanonicalMetadataListingEntry]
}

enum CanonicalMetadataListingExecutionError: Error, Equatable {
    case rootRetired
    case targetChanged
    case directoryChanged
    case malformedEntry
    case entryLimitExceeded
    case listingFailed(Int32)
}

/// One-level metadata-only enumerator. It reopens the exact planned directory,
/// obtains getattrlistbulk records, validates each entry with fstatat(NOFOLLOW),
/// and repeats the bulk snapshot before publishing. It never opens file contents.
extension MountedVolumeDirectoryEnumerator {
    func enumerateDirectory(
        plan: CanonicalMetadataListingPlan,
        isRootCurrent: () -> Bool
    ) throws -> CanonicalMetadataListingResult {
        guard isRootCurrent() else { throw CanonicalMetadataListingExecutionError.rootRetired }
        guard plan.revalidateTarget() else { throw CanonicalMetadataListingExecutionError.targetChanged }

        let directory: OpenedReadOnlyObject
        do {
            directory = plan.pathComponents.isEmpty
                ? try plan.descriptorRoot.openRootDirectory()
                : try plan.descriptorRoot.openDirectory(pathComponents: plan.pathComponents)
        } catch {
            throw CanonicalMetadataListingExecutionError.targetChanged
        }

        let before = try directory.currentMetadata()
        guard before == plan.directory.metadata,
              before.kind == .directory else {
            throw CanonicalMetadataListingExecutionError.directoryChanged
        }

        let first = try readMetadataEntries(from: directory, isGenerationActive: isRootCurrent)
            .sorted { $0.name < $1.name }
        guard first.count <= maximumEntries else {
            throw CanonicalMetadataListingExecutionError.entryLimitExceeded
        }

        var entries: [CanonicalMetadataListingEntry] = []
        entries.reserveCapacity(first.count)
        for value in first {
            guard isRootCurrent() else { throw CanonicalMetadataListingExecutionError.rootRetired }
            guard value.parentID == before.identity.fileNumber,
                  !value.name.isEmpty,
                  value.name != ".",
                  value.name != "..",
                  !value.name.contains("/"),
                  !value.name.unicodeScalars.contains(where: { $0.value == 0 }) else {
                throw CanonicalMetadataListingExecutionError.malformedEntry
            }

            var info = stat()
            let status = value.name.withCString {
                fstatat(directory.descriptor, $0, &info, AT_SYMLINK_NOFOLLOW)
            }
            guard status == 0 else {
                throw CanonicalMetadataListingExecutionError.listingFailed(errno)
            }

            let actualKind = Self.kind(for: info.st_mode)
            let remainsOnDirectoryFilesystem = UInt64(info.st_dev) == before.filesystemDevice
            let isExplicitMountBoundary = value.kind == .directory &&
                value.mountStatus.map(MountedVolumeDirectoryEnumerator.isMountBoundary) == true
            guard actualKind == value.kind,
                  UInt64(info.st_ino) == value.fileID,
                  UInt64(info.st_nlink) > 0,
                  remainsOnDirectoryFilesystem || isExplicitMountBoundary,
                  Self.nanoseconds(info.st_birthtimespec) == value.creationTimeNanoseconds,
                  Self.nanoseconds(info.st_mtimespec) == value.modifiedTimeNanoseconds,
                  Self.nanoseconds(info.st_ctimespec) == value.changeTimeNanoseconds,
                  info.st_size >= 0 else {
                throw CanonicalMetadataListingExecutionError.directoryChanged
            }

            entries.append(CanonicalMetadataListingEntry(
                name: value.name,
                kind: Self.listingKind(value.kind),
                fileID: value.fileID,
                parentID: value.parentID,
                logicalSize: UInt64(info.st_size),
                linkCount: UInt64(info.st_nlink),
                creationTimeNanoseconds: value.creationTimeNanoseconds,
                modifiedTimeNanoseconds: value.modifiedTimeNanoseconds,
                changeTimeNanoseconds: value.changeTimeNanoseconds,
                fileFlags: value.fileFlags,
                writeGenerationCount: value.writeGenerationCount,
                mountStatus: value.mountStatus,
                linkIdentifier: value.linkIdentifier
            ))
        }

        guard try directory.currentMetadata() == before else {
            throw CanonicalMetadataListingExecutionError.directoryChanged
        }
        guard isRootCurrent() else { throw CanonicalMetadataListingExecutionError.rootRetired }

        let verificationDirectory: OpenedReadOnlyObject
        do {
            verificationDirectory = plan.pathComponents.isEmpty
                ? try plan.descriptorRoot.openRootDirectory()
                : try plan.descriptorRoot.openDirectory(pathComponents: plan.pathComponents)
        } catch {
            throw CanonicalMetadataListingExecutionError.targetChanged
        }
        guard verificationDirectory.identityFingerprint == directory.identityFingerprint,
              try verificationDirectory.currentMetadata() == before else {
            throw CanonicalMetadataListingExecutionError.directoryChanged
        }
        let second = try readMetadataEntries(from: verificationDirectory, isGenerationActive: isRootCurrent)
            .sorted { $0.name < $1.name }
        guard second == first,
              try verificationDirectory.currentMetadata() == before else {
            throw CanonicalMetadataListingExecutionError.directoryChanged
        }
        guard plan.revalidateTarget() else {
            throw CanonicalMetadataListingExecutionError.targetChanged
        }
        guard isRootCurrent() else { throw CanonicalMetadataListingExecutionError.rootRetired }

        return CanonicalMetadataListingResult(
            operationID: plan.operationID,
            rootIdentifier: plan.root.id,
            rootDescriptorIdentity: plan.root.descriptorIdentity,
            directoryDescriptorIdentity: directory.identityFingerprint,
            pathComponents: plan.pathComponents,
            entries: entries
        )
    }

    private func readMetadataEntries(
        from directory: OpenedReadOnlyObject,
        isGenerationActive: () -> Bool
    ) throws -> [BulkDirectoryEntry] {
        do {
            return try readEntries(from: directory, isGenerationActive: isGenerationActive)
        } catch let error as MountedVolumeEnumerationError {
            switch error {
            case .generationRetired:
                throw CanonicalMetadataListingExecutionError.rootRetired
            case .entryLimitExceeded:
                throw CanonicalMetadataListingExecutionError.entryLimitExceeded
            case let .bulkReadFailed(code):
                throw CanonicalMetadataListingExecutionError.listingFailed(code)
            case .directoryChanged, .objectChanged:
                throw CanonicalMetadataListingExecutionError.directoryChanged
            default:
                throw CanonicalMetadataListingExecutionError.malformedEntry
            }
        }
    }

    private static func kind(for mode: mode_t) -> BulkDirectoryEntry.Kind {
        switch mode & S_IFMT {
        case S_IFREG: return .regularFile
        case S_IFDIR: return .directory
        case S_IFLNK: return .symbolicLink
        default: return .other
        }
    }

    private static func listingKind(_ kind: BulkDirectoryEntry.Kind) -> CanonicalMetadataListingObjectKind {
        switch kind {
        case .regularFile: return .regularFile
        case .directory: return .directory
        case .symbolicLink: return .symbolicLink
        case .other: return .other
        }
    }

    private static func nanoseconds(_ value: timespec) -> Int64 {
        let (seconds, overflow) = Int64(value.tv_sec).multipliedReportingOverflow(by: 1_000_000_000)
        guard !overflow else { return value.tv_sec < 0 ? Int64.min : Int64.max }
        let (result, additionOverflow) = seconds.addingReportingOverflow(Int64(value.tv_nsec))
        guard !additionOverflow else { return value.tv_sec < 0 ? Int64.min : Int64.max }
        return result
    }
}
