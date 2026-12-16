import Darwin
import Foundation
import ShermanStCore

struct MountedVolumeEnumerationSnapshot: Sendable {
    let root: DeletionRootSnapshot
    let targets: [DeletionTargetSnapshot]
    let itemCount: Int
    let totalBytes: UInt64

    /// Converts selected paths into the existing manifest model.
    /// Selecting a directory includes every descendant in the complete snapshot.
    func manifest(forSelectedPaths selectedPaths: [[String]]) throws -> DeletionTargetManifest {
        guard !selectedPaths.isEmpty else { throw DeletionManifestError.emptyTargets }
        for path in selectedPaths {
            guard !path.isEmpty,
                  path.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("/") && !$0.unicodeScalars.contains(where: { $0.value == 0 }) }) else {
                throw DeletionManifestError.invalidPath
            }
            guard targets.contains(where: { $0.pathComponents == path }) else {
                throw MountedVolumeEnumerationError.selectedTargetUnavailable
            }
        }
        let selected = targets.filter { target in
            selectedPaths.contains { selectedPath in
                target.pathComponents.count >= selectedPath.count &&
                target.pathComponents.prefix(selectedPath.count).elementsEqual(selectedPath)
            }
        }
        return try DeletionManifestBuilder.build(roots: [root], targets: selected)
    }
}

enum MountedVolumeEnumerationError: Error, Equatable {
    case generationUnavailable
    case generationRetired
    case inventoryUnavailable
    case selectedTargetUnavailable
    case bulkReadFailed(Int32)
    case malformedRecord
    case missingRequiredAttribute
    case invalidEntryName
    case duplicateEntryName
    case invalidObjectIdentity
    case parentIdentityMismatch
    case unsupportedObjectKind
    case mountBoundary
    case objectChanged
    case directoryChanged
    case depthLimitExceeded
    case entryLimitExceeded
    case sizeOverflow
}

struct BulkDirectoryEntry: Equatable {
    enum Kind: Equatable {
        case regularFile
        case directory
        case symbolicLink
        case other
    }

    let name: String
    let kind: Kind
    let fileID: UInt64
    let parentID: UInt64
    let creationTimeNanoseconds: Int64
    let modifiedTimeNanoseconds: Int64
    let changeTimeNanoseconds: Int64
    let fileFlags: UInt32?
    let writeGenerationCount: UInt32?
    let mountStatus: UInt32?
    let linkIdentifier: UInt64?
}

/// Defensive parser for getattrlistbulk's length-prefixed attribute records.
/// It consumes only attributes marked as returned by the kernel and validates
/// every fixed-width field and attrreference before exposing a filename.
enum MountedVolumeBulkAttributeParser {
    private static func bit(_ value: Int32) -> UInt32 {
        UInt32(truncatingIfNeeded: value)
    }

    static func parse(_ bytes: UnsafeRawBufferPointer, recordCount: Int) throws -> [BulkDirectoryEntry] {
        guard recordCount >= 0, recordCount <= 100_000 else {
            throw MountedVolumeEnumerationError.malformedRecord
        }
        if recordCount == 0 { return [] }
        guard bytes.baseAddress != nil else { throw MountedVolumeEnumerationError.malformedRecord }

        var result: [BulkDirectoryEntry] = []
        result.reserveCapacity(recordCount)
        var recordOffset = 0

        for _ in 0..<recordCount {
            guard recordOffset <= bytes.count - MemoryLayout<UInt32>.size else {
                throw MountedVolumeEnumerationError.malformedRecord
            }
            let recordLength = Int(bytes.loadUnaligned(fromByteOffset: recordOffset, as: UInt32.self))
            let minimumLength = MemoryLayout<UInt32>.size + 5 * MemoryLayout<UInt32>.size
            guard recordLength >= minimumLength,
                  recordLength % MemoryLayout<UInt64>.alignment == 0,
                  recordLength <= bytes.count - recordOffset else {
                throw MountedVolumeEnumerationError.malformedRecord
            }
            let record = UnsafeRawBufferPointer(
                start: bytes.baseAddress!.advanced(by: recordOffset),
                count: recordLength
            )
            result.append(try parseRecord(record))
            recordOffset += recordLength
        }
        return result
    }

    private static func parseRecord(_ record: UnsafeRawBufferPointer) throws -> BulkDirectoryEntry {
        var cursor = MemoryLayout<UInt32>.size
        let common = try readUInt32(record, &cursor)
        guard common & UInt32(truncatingIfNeeded: ATTR_CMN_RETURNED_ATTRS) != 0 else {
            throw MountedVolumeEnumerationError.missingRequiredAttribute
        }
        _ = try readUInt32(record, &cursor) // volume attributes
        let directory = try readUInt32(record, &cursor)
        _ = try readUInt32(record, &cursor) // file attributes
        let fork = try readUInt32(record, &cursor)

        let nameReferenceOffset: Int
        var nameReference: (offset: Int32, length: UInt32)?
        if common & bit(ATTR_CMN_NAME) != 0 {
            nameReferenceOffset = cursor
            let offset = try readInt32(record, &cursor)
            let length = try readUInt32(record, &cursor)
            nameReference = (offset, length)
        } else {
            nameReferenceOffset = -1
        }

        let objectType = common & bit(ATTR_CMN_OBJTYPE) != 0
            ? try readUInt32(record, &cursor) : nil
        let creation = common & bit(ATTR_CMN_CRTIME) != 0
            ? try readTimespecNanoseconds(record, &cursor) : nil
        let modified = common & bit(ATTR_CMN_MODTIME) != 0
            ? try readTimespecNanoseconds(record, &cursor) : nil
        let changed = common & bit(ATTR_CMN_CHGTIME) != 0
            ? try readTimespecNanoseconds(record, &cursor) : nil
        let flags = common & bit(ATTR_CMN_FLAGS) != 0
            ? try readUInt32(record, &cursor) : nil
        let writeGeneration = common & bit(ATTR_CMN_GEN_COUNT) != 0
            ? try readUInt32(record, &cursor) : nil
        let fileID = common & bit(ATTR_CMN_FILEID) != 0
            ? try readUInt64(record, &cursor) : nil
        let parentID = common & bit(ATTR_CMN_PARENTID) != 0
            ? try readUInt64(record, &cursor) : nil
        let mountStatus = directory & bit(ATTR_DIR_MOUNTSTATUS) != 0
            ? try readUInt32(record, &cursor) : nil
        let linkID = fork & bit(ATTR_CMNEXT_LINKID) != 0
            ? try readUInt64(record, &cursor) : nil

        guard let nameReference,
              let objectType,
              let creation,
              let modified,
              let changed,
              let fileID,
              let parentID else {
            throw MountedVolumeEnumerationError.missingRequiredAttribute
        }
        guard fileID > 0, parentID > 0 else {
            throw MountedVolumeEnumerationError.invalidObjectIdentity
        }

        let nameOffset = Int64(nameReferenceOffset) + Int64(nameReference.offset)
        let nameLength = Int(nameReference.length)
        guard nameReference.offset > 0,
              nameLength >= 2,
              nameLength <= 4096,
              nameOffset >= Int64(cursor),
              nameOffset <= Int64(record.count),
              nameLength <= record.count - Int(nameOffset) else {
            throw MountedVolumeEnumerationError.malformedRecord
        }
        let nameStart = Int(nameOffset)
        let namePointer = record.baseAddress!.advanced(by: nameStart).assumingMemoryBound(to: UInt8.self)
        let nameBytes = UnsafeBufferPointer<UInt8>(start: namePointer, count: nameLength)
        guard nameBytes.last == 0,
              !nameBytes.dropLast().contains(0),
              let name = String(bytes: nameBytes.dropLast(), encoding: .utf8),
              !name.isEmpty,
              name != ".",
              name != "..",
              !name.contains("/") else {
            throw MountedVolumeEnumerationError.invalidEntryName
        }

        let kind: BulkDirectoryEntry.Kind
        switch objectType {
        case UInt32(truncatingIfNeeded: VREG.rawValue): kind = .regularFile
        case UInt32(truncatingIfNeeded: VDIR.rawValue): kind = .directory
        case UInt32(truncatingIfNeeded: VLNK.rawValue): kind = .symbolicLink
        default: kind = .other
        }
        if kind == .directory && mountStatus == nil {
            throw MountedVolumeEnumerationError.missingRequiredAttribute
        }

        return BulkDirectoryEntry(
            name: name,
            kind: kind,
            fileID: fileID,
            parentID: parentID,
            creationTimeNanoseconds: creation,
            modifiedTimeNanoseconds: modified,
            changeTimeNanoseconds: changed,
            fileFlags: flags,
            writeGenerationCount: writeGeneration.flatMap { $0 == 0 ? nil : $0 },
            mountStatus: mountStatus,
            linkIdentifier: linkID.flatMap { $0 == 0 ? nil : $0 }
        )
    }

    private static func readUInt32(_ bytes: UnsafeRawBufferPointer, _ cursor: inout Int) throws -> UInt32 {
        guard cursor >= 0, cursor <= bytes.count - MemoryLayout<UInt32>.size else {
            throw MountedVolumeEnumerationError.malformedRecord
        }
        defer { cursor += MemoryLayout<UInt32>.size }
        return bytes.loadUnaligned(fromByteOffset: cursor, as: UInt32.self)
    }

    private static func readInt32(_ bytes: UnsafeRawBufferPointer, _ cursor: inout Int) throws -> Int32 {
        guard cursor >= 0, cursor <= bytes.count - MemoryLayout<Int32>.size else {
            throw MountedVolumeEnumerationError.malformedRecord
        }
        defer { cursor += MemoryLayout<Int32>.size }
        return bytes.loadUnaligned(fromByteOffset: cursor, as: Int32.self)
    }

    private static func readUInt64(_ bytes: UnsafeRawBufferPointer, _ cursor: inout Int) throws -> UInt64 {
        guard cursor >= 0, cursor <= bytes.count - MemoryLayout<UInt64>.size else {
            throw MountedVolumeEnumerationError.malformedRecord
        }
        defer { cursor += MemoryLayout<UInt64>.size }
        return bytes.loadUnaligned(fromByteOffset: cursor, as: UInt64.self)
    }

    private static func readTimespecNanoseconds(_ bytes: UnsafeRawBufferPointer, _ cursor: inout Int) throws -> Int64 {
        guard cursor >= 0, cursor <= bytes.count - MemoryLayout<timespec>.size else {
            throw MountedVolumeEnumerationError.malformedRecord
        }
        let value = bytes.loadUnaligned(fromByteOffset: cursor, as: timespec.self)
        cursor += MemoryLayout<timespec>.size
        let seconds = Int64(value.tv_sec)
        let nanos = Int64(value.tv_nsec)
        guard (0..<1_000_000_000).contains(nanos) else {
            throw MountedVolumeEnumerationError.malformedRecord
        }
        let (base, overflow) = seconds.multipliedReportingOverflow(by: 1_000_000_000)
        let (result, additionOverflow) = base.addingReportingOverflow(nanos)
        guard !overflow, !additionOverflow else {
            throw MountedVolumeEnumerationError.malformedRecord
        }
        return result
    }
}

/// Recursively captures metadata only. It never reads file contents and never
/// follows symlinks, crosses a mounted-volume boundary, or returns a partial
/// snapshot as complete.
struct MountedVolumeDirectoryEnumerator {
    let maximumDepth: Int
    let maximumEntries: Int
    let batchBufferSize: Int

    init(
        maximumDepth: Int = 128,
        maximumEntries: Int = 100_000,
        batchBufferSize: Int = 64 * 1024
    ) {
        precondition(maximumDepth >= 0 && maximumEntries > 0 && batchBufferSize > 0)
        self.maximumDepth = maximumDepth
        self.maximumEntries = maximumEntries
        self.batchBufferSize = batchBufferSize
    }

    static func isMountBoundary(_ mountStatus: UInt32) -> Bool {
        let mountPoint = UInt32(truncatingIfNeeded: DIR_MNTSTATUS_MNTPOINT)
        let trigger = UInt32(truncatingIfNeeded: DIR_MNTSTATUS_TRIGGER)
        return mountStatus & (mountPoint | trigger) != 0
    }

    func enumerate(
        root: ReadOnlyDescriptorRoot,
        identity: MountedVolumeIdentity,
        generation: UUID,
        isGenerationActive: () -> Bool = { true }
    ) throws -> MountedVolumeEnumerationSnapshot {
        guard isGenerationActive() else { throw MountedVolumeEnumerationError.generationRetired }
        let rootIdentifier = "mounted-volume:\(generation.uuidString.lowercased())"
        let rootSnapshot = DeletionRootSnapshot(
            rootIdentifier: rootIdentifier,
            mountGeneration: generation.uuidString.lowercased(),
            displayName: URL(fileURLWithPath: identity.mountPath).lastPathComponent,
            objectIdentity: root.metadata.identity
        )
        let rootDirectory = try root.openRootDirectory()
        let initialRootMetadata = rootDirectory.metadata
        var targets: [DeletionTargetSnapshot] = []
        targets.reserveCapacity(256)
        var directoryMetadataByPath: [[String]: ReadOnlyObjectMetadata] = [:]
        var entriesByDirectory: [[String]: [BulkDirectoryEntry]] = [:]
        try walk(
            directory: rootDirectory,
            pathComponents: [],
            depth: 0,
            root: root,
            rootIdentifier: rootIdentifier,
            generation: generation.uuidString.lowercased(),
            targets: &targets,
            directoryMetadataByPath: &directoryMetadataByPath,
            entriesByDirectory: &entriesByDirectory,
            visitedDirectoryIdentities: [root.metadata.identity],
            isGenerationActive: isGenerationActive
        )
        try revalidateTargets(
            targets,
            root: root,
            directoryMetadataByPath: directoryMetadataByPath,
            entriesByDirectory: entriesByDirectory,
            isGenerationActive: isGenerationActive
        )
        let rootAfter = try root.openRootDirectory()
        guard try rootAfter.currentMetadata() == initialRootMetadata else {
            throw MountedVolumeEnumerationError.directoryChanged
        }

        var totalBytes: UInt64 = 0
        for target in targets where target.kind == .regularFile {
            let (sum, overflow) = totalBytes.addingReportingOverflow(target.logicalSize)
            guard !overflow else { throw MountedVolumeEnumerationError.sizeOverflow }
            totalBytes = sum
        }
        // The generation may retire while final metadata and totals are being
        // assembled; do not publish a snapshot after the last revalidation.
        guard isGenerationActive() else { throw MountedVolumeEnumerationError.generationRetired }
        return MountedVolumeEnumerationSnapshot(
            root: rootSnapshot,
            targets: targets.sorted {
                $0.pathComponents.lexicographicallyPrecedes($1.pathComponents)
            },
            itemCount: targets.count,
            totalBytes: totalBytes
        )
    }

    private func walk(
        directory: OpenedReadOnlyObject,
        pathComponents: [String],
        depth: Int,
        root: ReadOnlyDescriptorRoot,
        rootIdentifier: String,
        generation: String,
        targets: inout [DeletionTargetSnapshot],
        directoryMetadataByPath: inout [[String]: ReadOnlyObjectMetadata],
        entriesByDirectory: inout [[String]: [BulkDirectoryEntry]],
        visitedDirectoryIdentities: Set<FileObjectIdentity>,
        isGenerationActive: () -> Bool
    ) throws {
        guard isGenerationActive() else { throw MountedVolumeEnumerationError.generationRetired }
        guard depth <= maximumDepth else { throw MountedVolumeEnumerationError.depthLimitExceeded }
        let before = try directory.currentMetadata()
        guard before == directory.metadata else { throw MountedVolumeEnumerationError.directoryChanged }
        let entries = try readEntries(from: directory, isGenerationActive: isGenerationActive)
        directoryMetadataByPath[pathComponents] = before
        entriesByDirectory[pathComponents] = entries.sorted { $0.name < $1.name }
        var seenNames = Set<String>()

        for entry in entries {
            guard isGenerationActive() else { throw MountedVolumeEnumerationError.generationRetired }
            guard seenNames.insert(entry.name).inserted else {
                throw MountedVolumeEnumerationError.duplicateEntryName
            }
            guard entry.parentID == before.identity.fileNumber else {
                throw MountedVolumeEnumerationError.parentIdentityMismatch
            }
            let childPath = pathComponents + [entry.name]
            let expectedIdentity = FileObjectIdentity(
                deviceNumber: root.metadata.identity.deviceNumber,
                fileNumber: entry.fileID,
                creationTimeNanoseconds: entry.creationTimeNanoseconds
            )
            guard expectedIdentity.isValid else {
                throw MountedVolumeEnumerationError.invalidObjectIdentity
            }

            let opened: OpenedReadOnlyObject
            let targetKind: DeletionTargetKind
            switch entry.kind {
            case .regularFile:
                opened = try root.openObject(pathComponents: childPath, expectedKind: .regularFile)
                targetKind = .regularFile
            case .directory:
                guard let mountStatus = entry.mountStatus else {
                    throw MountedVolumeEnumerationError.missingRequiredAttribute
                }
                guard !Self.isMountBoundary(mountStatus) else {
                    throw MountedVolumeEnumerationError.mountBoundary
                }
                opened = try root.openDirectory(pathComponents: childPath)
                targetKind = .directory
            case .symbolicLink, .other:
                throw MountedVolumeEnumerationError.unsupportedObjectKind
            }

            let metadata = opened.metadata
            guard metadata.identity == expectedIdentity,
                  metadata.kind == (targetKind == .directory ? .directory : .regularFile),
                  metadata.modifiedTimeNanoseconds == entry.modifiedTimeNanoseconds,
                  metadata.changeTimeNanoseconds == entry.changeTimeNanoseconds,
                  metadata.filesystemDevice == root.metadata.filesystemDevice else {
                throw MountedVolumeEnumerationError.objectChanged
            }
            guard metadata.linkCount > 0 else {
                throw MountedVolumeEnumerationError.invalidObjectIdentity
            }
            targets.append(DeletionTargetSnapshot(
                rootIdentifier: rootIdentifier,
                mountGeneration: generation,
                pathComponents: childPath,
                parentIdentity: before.identity,
                objectIdentity: metadata.identity,
                kind: targetKind,
                logicalSize: targetKind == .regularFile ? metadata.size : 0,
                modifiedTimeNanoseconds: metadata.modifiedTimeNanoseconds,
                changeTimeNanoseconds: metadata.changeTimeNanoseconds,
                linkIdentifier: entry.linkIdentifier,
                writeGenerationCount: entry.writeGenerationCount,
                linkCount: metadata.linkCount
            ))
            guard targets.count <= maximumEntries else {
                throw MountedVolumeEnumerationError.entryLimitExceeded
            }

            if targetKind == .directory {
                guard !visitedDirectoryIdentities.contains(metadata.identity) else {
                    throw MountedVolumeEnumerationError.unsupportedObjectKind
                }
                var nextVisited = visitedDirectoryIdentities
                nextVisited.insert(metadata.identity)
                try walk(
                    directory: opened,
                    pathComponents: childPath,
                    depth: depth + 1,
                    root: root,
                    rootIdentifier: rootIdentifier,
                    generation: generation,
                    targets: &targets,
                    directoryMetadataByPath: &directoryMetadataByPath,
                    entriesByDirectory: &entriesByDirectory,
                    visitedDirectoryIdentities: nextVisited,
                    isGenerationActive: isGenerationActive
                )
            }
            guard try opened.currentMetadata() == metadata else {
                throw MountedVolumeEnumerationError.objectChanged
            }
        }

        guard try directory.currentMetadata() == before else {
            throw MountedVolumeEnumerationError.directoryChanged
        }
    }

    func readEntries(
        from directory: OpenedReadOnlyObject,
        isGenerationActive: () -> Bool
    ) throws -> [BulkDirectoryEntry] {
        var attributes = attrlist()
        attributes.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attributes.commonattr =
            UInt32(truncatingIfNeeded: ATTR_CMN_RETURNED_ATTRS) |
            UInt32(truncatingIfNeeded: ATTR_CMN_NAME) |
            UInt32(truncatingIfNeeded: ATTR_CMN_OBJTYPE) |
            UInt32(truncatingIfNeeded: ATTR_CMN_CRTIME) |
            UInt32(truncatingIfNeeded: ATTR_CMN_MODTIME) |
            UInt32(truncatingIfNeeded: ATTR_CMN_CHGTIME) |
            UInt32(truncatingIfNeeded: ATTR_CMN_FLAGS) |
            UInt32(truncatingIfNeeded: ATTR_CMN_GEN_COUNT) |
            UInt32(truncatingIfNeeded: ATTR_CMN_FILEID) |
            UInt32(truncatingIfNeeded: ATTR_CMN_PARENTID)
        attributes.dirattr = UInt32(truncatingIfNeeded: ATTR_DIR_MOUNTSTATUS)
        attributes.forkattr = UInt32(truncatingIfNeeded: ATTR_CMNEXT_LINKID)

        let options = UInt64(truncatingIfNeeded: FSOPT_PACK_INVAL_ATTRS) |
            UInt64(truncatingIfNeeded: FSOPT_ATTR_CMN_EXTENDED)
        var buffer = [UInt8](repeating: 0, count: batchBufferSize)
        var result: [BulkDirectoryEntry] = []

        while true {
            guard isGenerationActive() else { throw MountedVolumeEnumerationError.generationRetired }
            let count = buffer.withUnsafeMutableBytes { bytes in
                getattrlistbulk(directory.descriptor, &attributes, bytes.baseAddress, bytes.count, options)
            }
            guard count >= 0 else {
                throw MountedVolumeEnumerationError.bulkReadFailed(errno)
            }
            if count == 0 { break }
            let batch = try buffer.withUnsafeBytes {
                try MountedVolumeBulkAttributeParser.parse($0, recordCount: Int(count))
            }
            guard result.count <= maximumEntries - batch.count else {
                throw MountedVolumeEnumerationError.entryLimitExceeded
            }
            result.append(contentsOf: batch)
        }
        return result
    }

    private func revalidateTargets(
        _ targets: [DeletionTargetSnapshot],
        root: ReadOnlyDescriptorRoot,
        directoryMetadataByPath: [[String]: ReadOnlyObjectMetadata],
        entriesByDirectory: [[String]: [BulkDirectoryEntry]],
        isGenerationActive: () -> Bool
    ) throws {
        try verifyDirectories(
            root: root,
            metadataByPath: directoryMetadataByPath,
            entriesByPath: entriesByDirectory,
            isGenerationActive: isGenerationActive
        )

        for target in targets {
            guard isGenerationActive() else { throw MountedVolumeEnumerationError.generationRetired }
            let parentPath = Array(target.pathComponents.dropLast())
            let parentIdentity = parentPath.isEmpty
                ? root.metadata.identity
                : directoryMetadataByPath[parentPath]?.identity
            guard parentIdentity == target.parentIdentity else {
                throw MountedVolumeEnumerationError.parentIdentityMismatch
            }
            let opened: OpenedReadOnlyObject
            if target.kind == .directory {
                opened = try root.openDirectory(pathComponents: target.pathComponents)
            } else {
                opened = try root.openObject(pathComponents: target.pathComponents, expectedKind: .regularFile)
            }
            let value = try opened.currentMetadata()
            guard value.identity == target.objectIdentity,
                  value.modifiedTimeNanoseconds == target.modifiedTimeNanoseconds,
                  value.changeTimeNanoseconds == target.changeTimeNanoseconds,
                  value.linkCount == target.linkCount,
                  (target.kind == .regularFile ? value.size : 0) == target.logicalSize else {
                throw MountedVolumeEnumerationError.objectChanged
            }
        }
        try verifyDirectories(root: root, metadataByPath: directoryMetadataByPath, entriesByPath: entriesByDirectory, isGenerationActive: isGenerationActive)
    }

    private func verifyDirectories(
        root: ReadOnlyDescriptorRoot,
        metadataByPath: [[String]: ReadOnlyObjectMetadata],
        entriesByPath: [[String]: [BulkDirectoryEntry]],
        isGenerationActive: () -> Bool
    ) throws {
        let directoryPaths = metadataByPath.keys.sorted {
            if $0.count != $1.count { return $0.count < $1.count }
            return $0.lexicographicallyPrecedes($1)
        }
        for path in directoryPaths {
            guard isGenerationActive() else { throw MountedVolumeEnumerationError.generationRetired }
            guard let expected = metadataByPath[path],
                  let expectedEntries = entriesByPath[path] else {
                throw MountedVolumeEnumerationError.directoryChanged
            }
            let opened = path.isEmpty
                ? try root.openRootDirectory()
                : try root.openDirectory(pathComponents: path)
            guard try opened.currentMetadata() == expected else {
                throw MountedVolumeEnumerationError.directoryChanged
            }
            let currentEntries = try readEntries(from: opened, isGenerationActive: isGenerationActive).sorted { $0.name < $1.name }
            guard currentEntries == expectedEntries else {
                throw MountedVolumeEnumerationError.directoryChanged
            }
        }
    }
}
