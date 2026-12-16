import Darwin
import Foundation
import ShermanStCore

#if DEBUG
private enum SyntheticBulkRecordBuilder {
    private static func bit<T: BinaryInteger>(_ value: T) -> UInt32 { UInt32(truncatingIfNeeded: value) }

    static func make(
        nameBytes: [UInt8],
        type: UInt32 = UInt32(truncatingIfNeeded: VREG.rawValue),
        fileID: UInt64 = 42,
        parentID: UInt64 = 1,
        includeParentID: Bool = true,
        includeReturnedAttributes: Bool = true,
        includeOptionalAttributes: Bool = true,
        directoryMountStatus: UInt32? = nil,
        nameOffsetOverride: Int32? = nil,
        nameLengthOverride: UInt32? = nil
    ) -> Data {
        var common = bit(ATTR_CMN_NAME) | bit(ATTR_CMN_OBJTYPE) |
            bit(ATTR_CMN_CRTIME) | bit(ATTR_CMN_MODTIME) |
            bit(ATTR_CMN_CHGTIME) | bit(ATTR_CMN_FILEID)
        if includeReturnedAttributes { common |= bit(ATTR_CMN_RETURNED_ATTRS) }
        if includeParentID { common |= bit(ATTR_CMN_PARENTID) }
        if includeOptionalAttributes {
            common |= bit(ATTR_CMN_FLAGS) | bit(ATTR_CMN_GEN_COUNT)
        }
        let directory = directoryMountStatus == nil ? 0 : bit(ATTR_DIR_MOUNTSTATUS)
        let fork = includeOptionalAttributes ? bit(ATTR_CMNEXT_LINKID) : 0

        var data = Data()
        append(UInt32(0), to: &data)
        append(common, to: &data)
        append(UInt32(0), to: &data)
        append(directory, to: &data)
        append(UInt32(0), to: &data)
        append(fork, to: &data)

        let referenceOffset = data.count
        append(Int32(0), to: &data)
        append(nameLengthOverride ?? UInt32(nameBytes.count), to: &data)
        append(type, to: &data)
        append(Int64(1), to: &data); append(Int64(10), to: &data)
        append(Int64(2), to: &data); append(Int64(20), to: &data)
        append(Int64(3), to: &data); append(Int64(30), to: &data)
        if includeOptionalAttributes {
            append(UInt32(0), to: &data)
            append(UInt32(9), to: &data)
        }
        append(fileID, to: &data)
        if includeParentID { append(parentID, to: &data) }
        if let directoryMountStatus { append(directoryMountStatus, to: &data) }
        if includeOptionalAttributes { append(UInt64(99), to: &data) }

        let nameStart = data.count
        data.append(contentsOf: nameBytes)
        while data.count % 8 != 0 { data.append(0) }
        write(UInt32(data.count), at: 0, in: &data)
        write(nameOffsetOverride ?? Int32(nameStart - referenceOffset), at: referenceOffset, in: &data)
        return data
    }

    static func append<T>(_ value: T, to data: inout Data) {
        var mutable = value
        withUnsafeBytes(of: &mutable) { data.append(contentsOf: $0) }
    }

    static func write<T>(_ value: T, at offset: Int, in data: inout Data) {
        var mutable = value
        withUnsafeBytes(of: &mutable) { bytes in
            data.replaceSubrange(offset..<(offset + bytes.count), with: bytes)
        }
    }
}

func runMountedVolumeEnumeratorChecks() -> String {
    var passed = 0
    var failures: [String] = []
    func check(_ condition: Bool, _ name: String) {
        if condition { passed += 1 } else { failures.append(name) }
    }
    func parse(_ data: Data, count: Int = 1) throws -> [BulkDirectoryEntry] {
        try data.withUnsafeBytes { try MountedVolumeBulkAttributeParser.parse($0, recordCount: count) }
    }
    func expectError(
        _ data: Data,
        _ expected: MountedVolumeEnumerationError,
        _ name: String,
        count: Int = 1
    ) {
        do {
            _ = try parse(data, count: count)
            check(false, name)
        } catch let error as MountedVolumeEnumerationError {
            check(error == expected, name)
        } catch {
            check(false, name)
        }
    }

    let validFile = SyntheticBulkRecordBuilder.make(nameBytes: Array("alpha.txt".utf8) + [0])
    do {
        let entries = try parse(validFile)
        check(entries.count == 1, "valid bulk record parsed")
        check(entries.first?.name == "alpha.txt", "attrreference filename decoded")
        check(entries.first?.kind == .regularFile, "regular-file vnode type decoded")
        check(entries.first?.fileID == 42 && entries.first?.parentID == 1, "file and parent IDs decoded")
        check(entries.first?.creationTimeNanoseconds == 1_000_000_010, "creation timestamp decoded")
        check(entries.first?.modifiedTimeNanoseconds == 2_000_000_020, "modification timestamp decoded")
        check(entries.first?.changeTimeNanoseconds == 3_000_000_030, "change timestamp decoded")
        check(entries.first?.writeGenerationCount == 9, "write generation decoded")
        check(entries.first?.linkIdentifier == 99, "per-link identifier decoded")
    } catch {
        check(false, "valid bulk record parsed: \(error)")
    }

    let validDirectory = SyntheticBulkRecordBuilder.make(
        nameBytes: Array("nested".utf8) + [0],
        type: UInt32(truncatingIfNeeded: VDIR.rawValue),
        directoryMountStatus: 0
    )
    do {
        let entry = try parse(validDirectory).first
        check(entry?.kind == .directory, "directory vnode type decoded")
        check(entry?.mountStatus == 0, "directory mount status decoded")
    } catch {
        check(false, "directory bulk record parsed: \(error)")
    }

    let missingReturnedAttributes = SyntheticBulkRecordBuilder.make(
        nameBytes: Array("no-returned-bitmap".utf8) + [0],
        includeReturnedAttributes: false
    )
    expectError(missingReturnedAttributes, .missingRequiredAttribute, "missing returned-attributes bitmap rejected")

    let optionalMissing = SyntheticBulkRecordBuilder.make(
        nameBytes: Array("plain".utf8) + [0],
        includeOptionalAttributes: false
    )
    do {
        let entry = try parse(optionalMissing).first
        check(entry?.writeGenerationCount == nil, "missing write-generation attribute remains optional")
        check(entry?.linkIdentifier == nil, "missing per-link attribute remains optional")
    } catch {
        check(false, "record without optional attributes parsed: \(error)")
    }

    let second = SyntheticBulkRecordBuilder.make(nameBytes: Array("beta".utf8) + [0], fileID: 43)
    do {
        let entries = try parse(validFile + second, count: 2)
        check(entries.count == 2 && entries[1].name == "beta", "multiple length-prefixed records parsed")
    } catch {
        check(false, "multiple records parsed: \(error)")
    }
    do {
        check(try parse(validFile, count: 0).isEmpty, "zero-record batch is empty")
    } catch {
        check(false, "zero-record batch parsed")
    }

    var truncated = validFile
    SyntheticBulkRecordBuilder.write(UInt32(4), at: 0, in: &truncated)
    expectError(truncated, .malformedRecord, "short record length rejected")

    var badOffset = validFile
    SyntheticBulkRecordBuilder.write(Int32(-100), at: 24, in: &badOffset)
    expectError(badOffset, .malformedRecord, "negative attrreference offset rejected")

    var invalidNanoseconds = validFile
    SyntheticBulkRecordBuilder.write(Int64(1_000_000_000), at: 44, in: &invalidNanoseconds)
    expectError(invalidNanoseconds, .malformedRecord, "out-of-range timestamp nanoseconds rejected")

    var overflowingTimestamp = validFile
    SyntheticBulkRecordBuilder.write(Int64.max, at: 36, in: &overflowingTimestamp)
    expectError(overflowingTimestamp, .malformedRecord, "timestamp nanosecond conversion overflow rejected")

    let invalidUTF8 = SyntheticBulkRecordBuilder.make(nameBytes: [0xFF, 0])
    expectError(invalidUTF8, .invalidEntryName, "non-UTF8 filename rejected")

    let slashName = SyntheticBulkRecordBuilder.make(nameBytes: Array("bad/name".utf8) + [0])
    expectError(slashName, .invalidEntryName, "slash-containing filename rejected")
    let dotDotName = SyntheticBulkRecordBuilder.make(nameBytes: Array("..".utf8) + [0])
    expectError(dotDotName, .invalidEntryName, "parent traversal filename rejected")
    let zeroFileID = SyntheticBulkRecordBuilder.make(nameBytes: Array("zero".utf8) + [0], fileID: 0)
    expectError(zeroFileID, .invalidObjectIdentity, "zero object ID rejected")
    let zeroParentID = SyntheticBulkRecordBuilder.make(nameBytes: Array("orphan".utf8) + [0], parentID: 0)
    expectError(zeroParentID, .invalidObjectIdentity, "zero parent object ID rejected")

    let missingParent = SyntheticBulkRecordBuilder.make(
        nameBytes: Array("orphan".utf8) + [0],
        includeParentID: false
    )
    expectError(missingParent, .missingRequiredAttribute, "missing parent identity rejected")

    let missingMountStatus = SyntheticBulkRecordBuilder.make(
        nameBytes: Array("nested".utf8) + [0],
        type: UInt32(truncatingIfNeeded: VDIR.rawValue)
    )
    expectError(missingMountStatus, .missingRequiredAttribute, "directory without mount status rejected")

    let unterminated = SyntheticBulkRecordBuilder.make(nameBytes: Array("bad".utf8))
    expectError(unterminated, .invalidEntryName, "unterminated filename rejected")

    let dotName = SyntheticBulkRecordBuilder.make(nameBytes: Array(".".utf8) + [0])
    expectError(dotName, .invalidEntryName, "dot filename rejected")
    let embeddedNULName = SyntheticBulkRecordBuilder.make(nameBytes: Array("bad".utf8) + [0] + Array("name".utf8) + [0])
    expectError(embeddedNULName, .invalidEntryName, "embedded-NUL filename rejected")
    let tooShortName = SyntheticBulkRecordBuilder.make(
        nameBytes: Array("x".utf8) + [0],
        nameLengthOverride: 1
    )
    expectError(tooShortName, .malformedRecord, "too-short attrreference name rejected")
    let tooLongName = SyntheticBulkRecordBuilder.make(
        nameBytes: Array("x".utf8) + [0],
        nameLengthOverride: 4097
    )
    expectError(tooLongName, .malformedRecord, "overlong attrreference name rejected")
    var unalignedRecord = validFile
    SyntheticBulkRecordBuilder.write(UInt32(validFile.count - 1), at: 0, in: &unalignedRecord)
    expectError(unalignedRecord, .malformedRecord, "non-four-byte-aligned record length rejected")
    var fourByteOnlyAlignedRecord = validFile
    SyntheticBulkRecordBuilder.write(UInt32(validFile.count - 4), at: 0, in: &fourByteOnlyAlignedRecord)
    expectError(fourByteOnlyAlignedRecord, .malformedRecord, "four-byte but not eight-byte aligned record length rejected")
    expectError(validFile, .malformedRecord, "negative record count rejected", count: -1)
    expectError(validFile, .malformedRecord, "excessive record count rejected", count: 100_001)

    let mountPoint = SyntheticBulkRecordBuilder.make(
        nameBytes: Array("mounted".utf8) + [0],
        type: UInt32(truncatingIfNeeded: VDIR.rawValue),
        directoryMountStatus: UInt32(truncatingIfNeeded: DIR_MNTSTATUS_MNTPOINT)
    )
    do {
        check(try parse(mountPoint).first?.mountStatus == UInt32(truncatingIfNeeded: DIR_MNTSTATUS_MNTPOINT), "mountpoint status retained for boundary rejection")
    } catch {
        check(false, "mountpoint record parsed")
    }
    let mountPointFlag = UInt32(truncatingIfNeeded: DIR_MNTSTATUS_MNTPOINT)
    let triggerFlag = UInt32(truncatingIfNeeded: DIR_MNTSTATUS_TRIGGER)
    check(MountedVolumeDirectoryEnumerator.isMountBoundary(mountPointFlag), "mounted child boundary is rejected")
    check(MountedVolumeDirectoryEnumerator.isMountBoundary(triggerFlag), "automount trigger boundary is rejected")
    check(MountedVolumeDirectoryEnumerator.isMountBoundary(mountPointFlag | triggerFlag), "combined mount and trigger boundary is rejected")
    check(!MountedVolumeDirectoryEnumerator.isMountBoundary(0), "ordinary directory is not classified as a mount boundary")

    let manager = FileManager.default
    var temporaryPath = [CChar](repeating: 0, count: Int(PATH_MAX))
    guard realpath(manager.temporaryDirectory.path, &temporaryPath) != nil else {
        return "FAIL: \(passed) parser checks passed; fixture temp path unavailable"
    }
    let canonicalTemp = String(decoding: temporaryPath.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    let fixture = URL(fileURLWithPath: canonicalTemp, isDirectory: true)
        .appendingPathComponent("ShermanSt-Enumerator-\(UUID().uuidString)", isDirectory: true)
    do {
        try manager.createDirectory(at: fixture, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: fixture) }
        let nested = fixture.appendingPathComponent("nested", isDirectory: true)
        try manager.createDirectory(at: nested, withIntermediateDirectories: false)
        let alpha = fixture.appendingPathComponent("alpha.txt")
        let hardLink = fixture.appendingPathComponent("alpha-hardlink.txt")
        let beta = nested.appendingPathComponent("beta.txt")
        guard manager.createFile(atPath: alpha.path, contents: Data("alpha".utf8)),
              manager.createFile(atPath: beta.path, contents: Data("beta".utf8)) else {
            throw MountedVolumeEnumerationError.objectChanged
        }
        let linkResult = alpha.path.withCString { source in
            hardLink.path.withCString { destination in Darwin.link(source, destination) }
        }
        guard linkResult == 0 else { throw MountedVolumeEnumerationError.objectChanged }

        let root = try ReadOnlyDescriptorRoot.openRoot(at: fixture.path)
        let lateFile = fixture.appendingPathComponent("late.txt")
        guard manager.createFile(atPath: lateFile.path, contents: Data("later".utf8)) else {
            throw MountedVolumeEnumerationError.objectChanged
        }
        let identity = MountedVolumeIdentity(
            volumeUUID: "synthetic-enumerator-volume",
            foundationIdentifier: nil,
            mediaUUID: nil,
            bsdName: "disk-enumerator",
            filesystemType: "apfs",
            filesystemSourceFingerprint: "enumerator-source",
            filesystemID: "1:2",
            mountPath: "/Volumes/Synthetic"
        )
        let generation = UUID()
        let snapshot = try MountedVolumeDirectoryEnumerator().enumerate(
            root: root,
            identity: identity,
            generation: generation
        )
        check(snapshot.itemCount == 5, "recursive fixture enumerates entries added after root registration")
        check(snapshot.targets.map { $0.pathComponents }.contains(["nested", "beta.txt"]), "nested file path retained")
        check(snapshot.targets.map { $0.pathComponents } == snapshot.targets.map { $0.pathComponents }.sorted {
            $0.lexicographicallyPrecedes($1)
        }, "snapshot paths are deterministically sorted")
        check(snapshot.totalBytes == 19, "regular-file logical sizes are accumulated including hard-link entries")
        do {
            let exactDepth = try MountedVolumeDirectoryEnumerator(maximumDepth: 1).enumerate(
                root: root,
                identity: identity,
                generation: UUID()
            )
            check(exactDepth.itemCount == 5, "maximum supported depth is inclusive")
        } catch {
            check(false, "maximum supported depth is inclusive: \(error)")
        }
        do {
            _ = try MountedVolumeDirectoryEnumerator(maximumDepth: 0).enumerate(
                root: root,
                identity: identity,
                generation: UUID()
            )
            check(false, "directory beyond configured depth fails closed")
        } catch let error as MountedVolumeEnumerationError {
            check(error == .depthLimitExceeded, "directory beyond configured depth fails closed")
        } catch {
            check(false, "directory beyond configured depth returns the depth-limit error")
        }
        do {
            let exactEntryLimit = try MountedVolumeDirectoryEnumerator(maximumEntries: 5).enumerate(
                root: root,
                identity: identity,
                generation: UUID()
            )
            check(exactEntryLimit.itemCount == 5, "maximum entry count is inclusive")
        } catch {
            check(false, "maximum entry count is inclusive: \(error)")
        }
        do {
            _ = try MountedVolumeDirectoryEnumerator(maximumEntries: 4).enumerate(
                root: root,
                identity: identity,
                generation: UUID()
            )
            check(false, "entry beyond configured limit fails closed")
        } catch let error as MountedVolumeEnumerationError {
            check(error == .entryLimitExceeded, "entry beyond configured limit fails closed")
        } catch {
            check(false, "entry beyond configured limit returns the entry-limit error")
        }
        let hardLinkTargets = snapshot.targets.filter {
            $0.pathComponents == ["alpha.txt"] || $0.pathComponents == ["alpha-hardlink.txt"]
        }
        check(hardLinkTargets.count == 2 && hardLinkTargets[0].objectIdentity == hardLinkTargets[1].objectIdentity, "hard-link entries retain shared object identity")
        check(hardLinkTargets.allSatisfy { $0.linkCount == 2 }, "hard-link count comes from opened descriptors")
        var cancellationChecks = 0
        do {
            _ = try MountedVolumeDirectoryEnumerator().enumerate(
                root: root,
                identity: identity,
                generation: UUID(),
                isGenerationActive: {
                    cancellationChecks += 1
                    return cancellationChecks < 3
                }
            )
            check(false, "retired generation cancels enumeration")
        } catch let error as MountedVolumeEnumerationError {
            check(error == .generationRetired, "retired generation cancels enumeration")
        }
        var baselineGenerationChecks = 0
        do {
            _ = try MountedVolumeDirectoryEnumerator().enumerate(
                root: root,
                identity: identity,
                generation: UUID(),
                isGenerationActive: {
                    baselineGenerationChecks += 1
                    return true
                }
            )
        } catch {
            check(false, "baseline generation-check count is available: \(error)")
        }
        var finalRetirementChecks = 0
        do {
            _ = try MountedVolumeDirectoryEnumerator().enumerate(
                root: root,
                identity: identity,
                generation: UUID(),
                isGenerationActive: {
                    finalRetirementChecks += 1
                    return finalRetirementChecks < baselineGenerationChecks
                }
            )
            check(false, "generation retiring at final snapshot publication prevents return")
        } catch let error as MountedVolumeEnumerationError {
            check(error == .generationRetired && finalRetirementChecks == baselineGenerationChecks,
                  "generation retiring at final snapshot publication prevents return")
        } catch {
            check(false, "final generation retirement returns generation-retired error")
        }
        if let firstLinkID = hardLinkTargets.first?.linkIdentifier,
           let secondLinkID = hardLinkTargets.last?.linkIdentifier {
            check(firstLinkID != secondLinkID, "hard-link directory entries retain distinct link IDs")
        }
        do {
            let folderManifest = try snapshot.manifest(forSelectedPaths: [["nested"]])
            check(folderManifest.itemCount == 2, "selecting a directory includes all descendants")
            check(folderManifest.totalBytes == 4, "selected directory manifest totals descendant file bytes")
            check(folderManifest.targets.map { $0.pathComponents }.contains(["nested", "beta.txt"]), "selected directory manifest preserves descendant paths")
            check(folderManifest.approvalBinding == .deletionManifest(
                digest: folderManifest.digest,
                itemCount: 2,
                totalBytes: 4,
                targetSummaries: folderManifest.targetSummaries
            ), "selected snapshot produces approval binding")
            let fileManifest = try snapshot.manifest(forSelectedPaths: [["alpha.txt"]])
            check(fileManifest.itemCount == 1 && fileManifest.totalBytes == 5, "single-file selection produces exact manifest")
            let hardLinkManifest = try snapshot.manifest(forSelectedPaths: [["alpha-hardlink.txt"]])
            check(hardLinkManifest.itemCount == 1 && hardLinkManifest.targets.first?.linkCount == 2, "selected hard-link entry retains per-link identity")
            let duplicateSelection = try snapshot.manifest(forSelectedPaths: [["nested"], ["nested", "beta.txt"]])
            check(duplicateSelection.itemCount == 2, "overlapping directory/file selections do not duplicate targets")
        } catch {
            check(false, "snapshot-to-manifest conversion: \(error)")
        }
        do {
            _ = try snapshot.manifest(forSelectedPaths: [["missing"]])
            check(false, "unknown selected path rejected")
        } catch let error as MountedVolumeEnumerationError {
            check(error == .selectedTargetUnavailable, "unknown selected path rejected")
        } catch {
            check(false, "unknown selected path rejected with expected error")
        }
        do {
            _ = try snapshot.manifest(forSelectedPaths: [[]])
            check(false, "root directory selection rejected")
        } catch let error as DeletionManifestError {
            check(error == .invalidPath, "root directory selection rejected")
        } catch {
            check(false, "root directory selection rejected with expected error")
        }
        do {
            _ = try snapshot.manifest(forSelectedPaths: [])
            check(false, "empty selection rejected")
        } catch let error as DeletionManifestError {
            check(error == .emptyTargets, "empty selection rejected")
        } catch {
            check(false, "empty selection rejected with expected error")
        }
        for invalidComponent in ["", ".", "..", "nested/escape", "\0"] {
            do {
                _ = try snapshot.manifest(forSelectedPaths: [[invalidComponent]])
                check(false, "invalid selected path component rejected: \\(invalidComponent.debugDescription)")
            } catch let error as DeletionManifestError {
                check(error == .invalidPath, "invalid selected path component rejected: \\(invalidComponent.debugDescription)")
            } catch {
                check(false, "invalid selected path component rejected with expected error: \\(invalidComponent.debugDescription)")
            }
        }
        do {
            _ = try snapshot.manifest(forSelectedPaths: [["alpha.txt"], [".."]])
            check(false, "mixed valid and traversal selection rejected atomically")
        } catch let error as DeletionManifestError {
            check(error == .invalidPath, "mixed valid and traversal selection rejected atomically")
        } catch {
            check(false, "mixed valid and traversal selection rejected with expected error")
        }

        let directoryRaceURL = fixture.appendingPathComponent("directory-race-root", isDirectory: true)
        try manager.createDirectory(at: directoryRaceURL, withIntermediateDirectories: false)
        let directoryRaceFile = directoryRaceURL.appendingPathComponent("item.txt")
        let directoryRaceDisplaced = directoryRaceURL.appendingPathComponent("displaced.txt")
        guard manager.createFile(atPath: directoryRaceFile.path, contents: Data("original".utf8)) else {
            throw MountedVolumeEnumerationError.objectChanged
        }
        let directoryRaceRoot = try ReadOnlyDescriptorRoot.openRoot(at: directoryRaceURL.path)
        var directoryRaceChecks = 0
        var directoryRaceMutationFailed = false
        do {
            _ = try MountedVolumeDirectoryEnumerator().enumerate(
                root: directoryRaceRoot,
                identity: identity,
                generation: UUID(),
                isGenerationActive: {
                    directoryRaceChecks += 1
                    if directoryRaceChecks == 6 {
                        do {
                            try manager.moveItem(at: directoryRaceFile, to: directoryRaceDisplaced)
                            if !manager.createFile(atPath: directoryRaceFile.path, contents: Data("replacement".utf8)) {
                                directoryRaceMutationFailed = true
                            }
                        } catch {
                            directoryRaceMutationFailed = true
                        }
                    }
                    return true
                }
            )
            check(false, "directory-entry replacement before directory revalidation fails closed")
        } catch let error as MountedVolumeEnumerationError {
            check(error == .directoryChanged && !directoryRaceMutationFailed && directoryRaceChecks == 6,
                  "directory-entry replacement before directory revalidation fails closed: error=\(error), callbacks=\(directoryRaceChecks), mutationFailed=\(directoryRaceMutationFailed)")
        } catch {
            check(false, "directory-entry replacement returns directory-changed error")
        }

        let targetRaceURL = fixture.appendingPathComponent("target-race-root", isDirectory: true)
        try manager.createDirectory(at: targetRaceURL, withIntermediateDirectories: false)
        let targetRaceFile = targetRaceURL.appendingPathComponent("item.txt")
        let targetRaceDisplaced = targetRaceURL.appendingPathComponent("displaced.txt")
        guard manager.createFile(atPath: targetRaceFile.path, contents: Data("original".utf8)) else {
            throw MountedVolumeEnumerationError.objectChanged
        }
        let targetRaceRoot = try ReadOnlyDescriptorRoot.openRoot(at: targetRaceURL.path)
        var targetRaceChecks = 0
        var targetRaceMutationFailed = false
        do {
            _ = try MountedVolumeDirectoryEnumerator().enumerate(
                root: targetRaceRoot,
                identity: identity,
                generation: UUID(),
                isGenerationActive: {
                    targetRaceChecks += 1
                    if targetRaceChecks == 9 {
                        do {
                            try manager.moveItem(at: targetRaceFile, to: targetRaceDisplaced)
                            if !manager.createFile(atPath: targetRaceFile.path, contents: Data("replacement".utf8)) {
                                targetRaceMutationFailed = true
                            }
                        } catch {
                            targetRaceMutationFailed = true
                        }
                    }
                    return true
                }
            )
            check(false, "target replacement after directory verification fails closed")
        } catch let error as MountedVolumeEnumerationError {
            check(error == .objectChanged && !targetRaceMutationFailed && targetRaceChecks == 9,
                  "target replacement after directory verification fails closed: error=\(error), callbacks=\(targetRaceChecks), mutationFailed=\(targetRaceMutationFailed)")
        } catch {
            check(false, "target replacement returns object-changed error")
        }

        let inPlaceRaceURL = fixture.appendingPathComponent("in-place-race-root", isDirectory: true)
        try manager.createDirectory(at: inPlaceRaceURL, withIntermediateDirectories: false)
        let inPlaceRaceFile = inPlaceRaceURL.appendingPathComponent("item.txt")
        guard manager.createFile(atPath: inPlaceRaceFile.path, contents: Data("original".utf8)) else {
            throw MountedVolumeEnumerationError.objectChanged
        }
        let inPlaceRaceRoot = try ReadOnlyDescriptorRoot.openRoot(at: inPlaceRaceURL.path)
        var inPlaceRaceChecks = 0
        var inPlaceRaceMutationFailed = false
        do {
            _ = try MountedVolumeDirectoryEnumerator().enumerate(
                root: inPlaceRaceRoot,
                identity: identity,
                generation: UUID(),
                isGenerationActive: {
                    inPlaceRaceChecks += 1
                    if inPlaceRaceChecks == 9 {
                        do {
                            let handle = try FileHandle(forWritingTo: inPlaceRaceFile)
                            try handle.seekToEnd()
                            try handle.write(contentsOf: Data("-same-object-content-expanded".utf8))
                            try handle.close()
                        } catch {
                            inPlaceRaceMutationFailed = true
                        }
                    }
                    return true
                }
            )
            check(false, "in-place target metadata change after directory verification fails closed")
        } catch let error as MountedVolumeEnumerationError {
            check(error == .objectChanged && !inPlaceRaceMutationFailed && inPlaceRaceChecks == 9,
                  "in-place target metadata change after directory verification fails closed: error=\(error), callbacks=\(inPlaceRaceChecks), mutationFailed=\(inPlaceRaceMutationFailed)")
        } catch {
            check(false, "in-place target metadata change returns object-changed error")
        }

        let symlink = fixture.appendingPathComponent("symlink")
        try manager.createSymbolicLink(atPath: symlink.path, withDestinationPath: "alpha.txt")
        let symlinkRoot = try ReadOnlyDescriptorRoot.openRoot(at: fixture.path)
        do {
            _ = try MountedVolumeDirectoryEnumerator().enumerate(
                root: symlinkRoot,
                identity: identity,
                generation: UUID()
            )
            check(false, "symlink entry fails closed")
        } catch let error as MountedVolumeEnumerationError {
            check(error == .unsupportedObjectKind, "symlink entry fails closed")
        }

        let independentRootURL = fixture.appendingPathComponent("independent-root", isDirectory: true)
        try manager.createDirectory(at: independentRootURL, withIntermediateDirectories: false)
        let independentFile = independentRootURL.appendingPathComponent("independent.txt")
        guard manager.createFile(atPath: independentFile.path, contents: Data("independent".utf8)) else {
            throw MountedVolumeEnumerationError.objectChanged
        }
        let independentRoot = try ReadOnlyDescriptorRoot.openRoot(at: independentRootURL.path)
        let independentIdentity = MountedVolumeIdentity(
            volumeUUID: "synthetic-independent-enumerator-volume",
            foundationIdentifier: nil,
            mediaUUID: nil,
            bsdName: "disk-independent-enumerator",
            filesystemType: "apfs",
            filesystemSourceFingerprint: "independent-enumerator-source",
            filesystemID: "3:4",
            mountPath: "/Volumes/Synthetic-Independent"
        )
        let firstCandidate = MountedVolumeCandidate(
            identity: identity,
            isBrowsable: true,
            isLocal: true,
            isRemovable: false,
            isEjectable: false,
            isReadOnly: false,
            root: root
        )
        let independentCandidate = MountedVolumeCandidate(
            identity: independentIdentity,
            isBrowsable: true,
            isLocal: false,
            isRemovable: true,
            isEjectable: true,
            isReadOnly: false,
            root: independentRoot
        )
        let independentRegistry = MountedVolumeRegistry()
        independentRegistry.reconcile(with: [firstCandidate, independentCandidate])
        let firstGeneration = independentRegistry.activeSnapshots().first { $0.identity == identity }?.generation
        let independentGeneration = independentRegistry.activeSnapshots().first { $0.identity == independentIdentity }?.generation
        check(firstGeneration != nil && independentGeneration != nil &&
              independentRegistry.activeSnapshots().count == 2,
              "two descriptor roots admit independent enumeration generations")
        if let firstGeneration, let independentGeneration {
            var firstGenerationChecks = 0
            do {
                _ = try MountedVolumeDirectoryEnumerator().enumerate(
                    root: root,
                    identity: identity,
                    generation: firstGeneration,
                    isGenerationActive: {
                        firstGenerationChecks += 1
                        if firstGenerationChecks == 3 {
                            independentRegistry.reconcile(with: [independentCandidate])
                        }
                        return independentRegistry.snapshot(for: firstGeneration)?.lifecycle == .active
                    }
                )
                check(false, "in-flight enumeration cancels when only its root generation retires")
            } catch let error as MountedVolumeEnumerationError {
                check(error == .generationRetired, "in-flight enumeration cancels when only its root generation retires")
            } catch {
                check(false, "retired-root enumeration returns generation-retired error")
            }
            check(independentRegistry.snapshot(for: firstGeneration)?.lifecycle == .retired &&
                  independentRegistry.root(for: firstGeneration) == nil &&
                  independentRegistry.snapshot(for: independentGeneration)?.lifecycle == .active &&
                  independentRegistry.root(for: independentGeneration) != nil,
                  "mid-enumeration retirement preserves the unaffected root descriptor")
            do {
                let independentSnapshot = try MountedVolumeDirectoryEnumerator().enumerate(
                    root: independentRoot,
                    identity: independentIdentity,
                    generation: independentGeneration,
                    isGenerationActive: {
                        independentRegistry.snapshot(for: independentGeneration)?.lifecycle == .active
                    }
                )
                check(independentSnapshot.itemCount == 1 &&
                      independentSnapshot.targets.first?.pathComponents == ["independent.txt"],
                      "unaffected root continues metadata enumeration after the other generation retires")
            } catch {
                check(false, "unaffected root enumeration continues after independent retirement: \(error)")
            }
        } else {
            failures.append("independent enumerator generations were not admitted")
        }
    } catch {
        check(false, "recursive enumeration fixture failed: \(error)")
    }

    if failures.isEmpty { return "PASS: \(passed) mounted-volume parser/enumerator checks" }
    return "FAIL: \(passed) passed; failed: \(failures.joined(separator: ", "))"
}
#endif
