import Foundation
import ShermanStCore

func runDeletionManifestChecks() async -> Int {
    var count = 0

    func check(_ condition: Bool, _ message: String) {
        require(condition, "deletion manifest: \(message)")
        count += 1
    }

    func expectError(
        roots: [DeletionRootSnapshot],
        targets: [DeletionTargetSnapshot],
        _ expected: DeletionManifestError,
        _ message: String
    ) {
        do {
            _ = try DeletionManifestBuilder.build(roots: roots, targets: targets)
            check(false, message)
        } catch let error as DeletionManifestError {
            check(error == expected, message)
        } catch {
            check(false, message)
        }
    }

    func identity(_ file: UInt64, _ birth: Int64, device: UInt64 = 1) -> FileObjectIdentity {
        FileObjectIdentity(
            deviceNumber: device,
            fileNumber: file,
            creationTimeNanoseconds: birth
        )
    }

    func target(
        _ path: [String],
        parent: FileObjectIdentity,
        object: FileObjectIdentity,
        kind: DeletionTargetKind = .regularFile,
        size: UInt64 = 0,
        modified: Int64 = 2_000,
        changed: Int64? = nil,
        linkIdentifier: UInt64? = nil,
        includeLinkIdentifier: Bool = true,
        writeGenerationCount: UInt32? = 1,
        links: UInt64 = 1,
        rootID: String = "home-root",
        generation: String = "home-generation-1"
    ) -> DeletionTargetSnapshot {
        let resolvedLinkIdentifier = includeLinkIdentifier
            ? (linkIdentifier ?? object.fileNumber + 10_000)
            : nil
        return DeletionTargetSnapshot(
            rootIdentifier: rootID,
            mountGeneration: generation,
            pathComponents: path,
            parentIdentity: parent,
            objectIdentity: object,
            kind: kind,
            logicalSize: size,
            modifiedTimeNanoseconds: modified,
            changeTimeNanoseconds: changed ?? modified,
            linkIdentifier: resolvedLinkIdentifier,
            writeGenerationCount: writeGenerationCount,
            linkCount: links
        )
    }

    let homeIdentity = identity(100, 1_000)
    let home = DeletionRootSnapshot(
        rootIdentifier: "home-root",
        mountGeneration: "home-generation-1",
        displayName: "Home",
        objectIdentity: homeIdentity
    )
    let directoryIdentity = identity(101, 1_001)
    let directory = target(
        ["Work"],
        parent: homeIdentity,
        object: directoryIdentity,
        kind: .directory,
        size: 777,
        modified: 2_001,
        links: 2
    )
    let fileA = target(
        ["Work", "a.txt"],
        parent: directoryIdentity,
        object: identity(102, 1_002),
        size: 100,
        modified: 3_000
    )
    let fileB = target(
        ["Work", "b.txt"],
        parent: directoryIdentity,
        object: identity(103, 1_003),
        size: 50,
        modified: 3_001
    )
    let directFile = target(
        ["single.txt"],
        parent: homeIdentity,
        object: identity(104, 1_004),
        size: 20,
        modified: 3_002
    )
    let targets = [directory, fileA, fileB, directFile]

    guard let manifest = try? DeletionManifestBuilder.build(roots: [home], targets: targets) else {
        require(false, "valid synthetic manifest builds")
        return count
    }
    check(manifest.itemCount == 4, "item count includes directories and files")
    check(manifest.totalBytes == 170, "byte total includes regular files but not directory metadata size")
    check(manifest.targets.first?.pathComponents == ["Work"], "targets are canonically sorted")
    check(manifest.targetSummaries.count == 4, "every target has one display summary")
    check(manifest.targetSummaries.first == "Home:/Work", "display summary contains root label and exact relative path")
    check(manifest.digest.hasPrefix("sha256:"), "manifest digest identifies SHA-256")

    let reversed = try? DeletionManifestBuilder.build(roots: [home], targets: Array(targets.reversed()))
    check(reversed?.digest == manifest.digest, "input order does not change canonical digest")
    check(reversed?.targets == manifest.targets, "output targets have deterministic order")
    check(reversed.map { manifest.isExactlyEqual(to: $0) } == true, "exact manifest comparison accepts identical canonical values")
    if let reversed {
        check(DeletionManifestBuilder.revalidate(approved: manifest, current: reversed) == .unchanged, "fresh identical manifest revalidates")
    } else {
        check(false, "reversed manifest exists for revalidation")
    }

    let changedRootIdentity = DeletionRootSnapshot(
        rootIdentifier: "home-root",
        mountGeneration: "home-generation-1",
        displayName: "Home",
        objectIdentity: identity(900, 9_000)
    )
    let changedRootTarget = target(
        ["single.txt"],
        parent: changedRootIdentity.objectIdentity,
        object: directFile.objectIdentity,
        size: directFile.logicalSize,
        modified: directFile.modifiedTimeNanoseconds
    )
    let rootIdentityChanged = try? DeletionManifestBuilder.build(roots: [changedRootIdentity], targets: [changedRootTarget])
    check(rootIdentityChanged?.digest != manifest.digest, "root object identity change changes digest")

    let renamedRoot = DeletionRootSnapshot(
        rootIdentifier: "home-root",
        mountGeneration: "home-generation-1",
        displayName: "Home Renamed",
        objectIdentity: homeIdentity
    )
    let rootLabelChanged = try? DeletionManifestBuilder.build(roots: [renamedRoot], targets: [directFile])
    let directOnly = try? DeletionManifestBuilder.build(roots: [home], targets: [directFile])
    check(rootLabelChanged?.digest != directOnly?.digest, "root display-label change changes digest")

    let renamedRootIdentity = DeletionRootSnapshot(
        rootIdentifier: "home-root-renamed",
        mountGeneration: "home-generation-1",
        displayName: "Home",
        objectIdentity: homeIdentity
    )
    let renamedRootTarget = target(
        ["single.txt"],
        parent: homeIdentity,
        object: directFile.objectIdentity,
        size: directFile.logicalSize,
        modified: directFile.modifiedTimeNanoseconds,
        rootID: "home-root-renamed"
    )
    let rootIdentifierChanged = try? DeletionManifestBuilder.build(roots: [renamedRootIdentity], targets: [renamedRootTarget])
    check(rootIdentifierChanged?.digest != directOnly?.digest, "root identifier change changes digest")

    let changedGenerationRoot = DeletionRootSnapshot(
        rootIdentifier: "home-root",
        mountGeneration: "home-generation-2",
        displayName: "Home",
        objectIdentity: homeIdentity
    )
    let changedGenerationTargets = targets.map {
        target(
            $0.pathComponents,
            parent: $0.parentIdentity,
            object: $0.objectIdentity,
            kind: $0.kind,
            size: $0.logicalSize,
            modified: $0.modifiedTimeNanoseconds,
            links: $0.linkCount,
            generation: "home-generation-2"
        )
    }
    let generationChanged = try? DeletionManifestBuilder.build(roots: [changedGenerationRoot], targets: changedGenerationTargets)
    check(generationChanged?.digest != manifest.digest, "mount-generation change changes digest")
    if let generationChanged {
        check(DeletionManifestBuilder.revalidate(approved: manifest, current: generationChanged) == .changed, "remount invalidates prior manifest")
    }

    let identityChangedTargets = [directory, target(["Work", "a.txt"], parent: directoryIdentity, object: identity(999, 9_999), size: 100, modified: 3_000), fileB, directFile]
    let identityChanged = try? DeletionManifestBuilder.build(roots: [home], targets: identityChangedTargets)
    check(identityChanged?.digest != manifest.digest, "file object identity change changes digest")

    let pathChangedTargets = [directory, target(["Work", "renamed.txt"], parent: directoryIdentity, object: fileA.objectIdentity, size: 100, modified: 3_000), fileB, directFile]
    let pathChanged = try? DeletionManifestBuilder.build(roots: [home], targets: pathChangedTargets)
    check(pathChanged?.digest != manifest.digest, "target path change changes digest")

    let sizeChangedTargets = [directory, target(["Work", "a.txt"], parent: directoryIdentity, object: fileA.objectIdentity, size: 101, modified: 3_000), fileB, directFile]
    let sizeChanged = try? DeletionManifestBuilder.build(roots: [home], targets: sizeChangedTargets)
    check(sizeChanged?.digest != manifest.digest, "file size change changes digest")

    let kindChangedTargets = [
        directory,
        target(["Work", "a.txt"], parent: directoryIdentity, object: fileA.objectIdentity, kind: .directory, size: 100, modified: 3_000),
        fileB,
        directFile
    ]
    let kindChanged = try? DeletionManifestBuilder.build(roots: [home], targets: kindChangedTargets)
    check(kindChanged?.digest != manifest.digest, "target kind change changes digest")

    let targetSetChanged = try? DeletionManifestBuilder.build(roots: [home], targets: [directory, fileA, directFile])
    check(targetSetChanged?.digest != manifest.digest, "adding or removing a target changes the target-set digest")
    if let targetSetChanged {
        check(DeletionManifestBuilder.revalidate(approved: manifest, current: targetSetChanged) == .changed, "changed target set fails revalidation")
    }

    let timeChangedTargets = [directory, target(["Work", "a.txt"], parent: directoryIdentity, object: fileA.objectIdentity, size: 100, modified: 3_100), fileB, directFile]
    let timeChanged = try? DeletionManifestBuilder.build(roots: [home], targets: timeChangedTargets)
    check(timeChanged?.digest != manifest.digest, "modification time change changes digest")

    let changeTimeChangedTargets = [directory, target(["Work", "a.txt"], parent: directoryIdentity, object: fileA.objectIdentity, size: 100, modified: 3_000, changed: 3_100), fileB, directFile]
    let changeTimeChanged = try? DeletionManifestBuilder.build(roots: [home], targets: changeTimeChangedTargets)
    check(changeTimeChanged?.digest != manifest.digest, "status change time change changes digest")

    let linkIdentifierChangedTargets = [directory, target(["Work", "a.txt"], parent: directoryIdentity, object: fileA.objectIdentity, size: 100, modified: 3_000, linkIdentifier: 99_999), fileB, directFile]
    let linkIdentifierChanged = try? DeletionManifestBuilder.build(roots: [home], targets: linkIdentifierChangedTargets)
    check(linkIdentifierChanged?.digest != manifest.digest, "per-directory-entry link identity change changes digest")

    let writeGenerationChangedTargets = [directory, target(["Work", "a.txt"], parent: directoryIdentity, object: fileA.objectIdentity, size: 100, modified: 3_000, writeGenerationCount: 2), fileB, directFile]
    let writeGenerationChanged = try? DeletionManifestBuilder.build(roots: [home], targets: writeGenerationChangedTargets)
    check(writeGenerationChanged?.digest != manifest.digest, "write-generation change changes digest")

    let metadataUnavailableTargets = [directory, target(["Work", "a.txt"], parent: directoryIdentity, object: fileA.objectIdentity, size: 100, modified: 3_000, includeLinkIdentifier: false, writeGenerationCount: nil), fileB, directFile]
    let metadataUnavailable = try? DeletionManifestBuilder.build(roots: [home], targets: metadataUnavailableTargets)
    check(metadataUnavailable?.digest != manifest.digest, "absence of optional filesystem identity metadata is explicitly bound")

    let hardlinkObject = identity(800, 8_000)
    let hardlinkA = target(["Work", "hard-a.txt"], parent: directoryIdentity, object: hardlinkObject, size: 100, linkIdentifier: 80_001, links: 2)
    let hardlinkB = target(["Work", "hard-b.txt"], parent: directoryIdentity, object: hardlinkObject, size: 100, linkIdentifier: 80_002, links: 2)
    let hardlinkManifest = try? DeletionManifestBuilder.build(roots: [home], targets: [directory, hardlinkA, hardlinkB])
    check(hardlinkManifest?.itemCount == 3 && hardlinkManifest?.totalBytes == 200, "distinct hard-link entries bind separately and count logical bytes per entry")
    check(hardlinkA.objectIdentity == hardlinkB.objectIdentity && hardlinkA.linkIdentifier != hardlinkB.linkIdentifier, "hard-link entries can share an object identity but retain distinct link identities")

    let linkCountChangedTargets = [directory, target(["Work", "a.txt"], parent: directoryIdentity, object: fileA.objectIdentity, size: 100, modified: 3_000, links: 2), fileB, directFile]
    let linkCountChanged = try? DeletionManifestBuilder.build(roots: [home], targets: linkCountChangedTargets)
    check(linkCountChanged?.digest != manifest.digest, "link-count change changes digest")

    let parentChangedTargets = [directory, target(["Work", "a.txt"], parent: identity(555, 5_555), object: fileA.objectIdentity, size: 100, modified: 3_000), fileB, directFile]
    expectError(roots: [home], targets: parentChangedTargets, .parentIdentityMismatch, "parent identity mismatch is rejected")

    let duplicateTargets = targets + [fileA]
    expectError(roots: [home], targets: duplicateTargets, .duplicateTargetPath, "duplicate target path is rejected")
    expectError(roots: [home], targets: [target(["Work", "missing.txt"], parent: directoryIdentity, object: identity(105, 1_005), rootID: "other-root")], .missingRoot, "target without a registered root is rejected")
    expectError(roots: [home], targets: [target(["Work", "a.txt"], parent: directoryIdentity, object: fileA.objectIdentity, generation: "stale-generation")], .mountGenerationMismatch, "stale mount generation is rejected")
    expectError(roots: [home], targets: [target([], parent: homeIdentity, object: identity(106, 1_006))], .rootTargetNotAllowed, "deletion of the allowed root itself is rejected")
    expectError(roots: [home], targets: [target(["."], parent: homeIdentity, object: identity(107, 1_007))], .invalidPath, "dot path component is rejected")
    expectError(roots: [home], targets: [target([".."], parent: homeIdentity, object: identity(108, 1_008))], .invalidPath, "parent traversal component is rejected")
    expectError(roots: [home], targets: [target(["folder/name"], parent: homeIdentity, object: identity(109, 1_009))], .invalidPath, "slash-containing path component is rejected")
    expectError(roots: [home], targets: [target(["bad\u{0000}name"], parent: homeIdentity, object: identity(110, 1_010))], .invalidPath, "NUL-containing path component is rejected")
    expectError(roots: [home], targets: [target(["Work", ""], parent: directoryIdentity, object: identity(118, 1_020))], .invalidPath, "empty path component is rejected")

    expectError(roots: [home], targets: [target(["link"], parent: homeIdentity, object: identity(111, 1_011), kind: .symbolicLink)], .unsupportedObjectKind, "symbolic links are not traversed or deleted by this manifest contract")
    expectError(roots: [home], targets: [target(["socket"], parent: homeIdentity, object: identity(112, 1_012), kind: .other)], .unsupportedObjectKind, "unsupported object kind is rejected")
    expectError(roots: [home], targets: [target(["cross-device"], parent: homeIdentity, object: identity(113, 1_013, device: 2))], .crossDeviceIdentity, "cross-device target identity is rejected")
    expectError(roots: [home], targets: [target(["bad-parent"], parent: identity(114, 1_014, device: 2), object: identity(115, 1_015))], .crossDeviceIdentity, "cross-device parent identity is rejected")
    expectError(roots: [home], targets: [target(["invalid-object"], parent: homeIdentity, object: identity(0, 1_016))], .invalidObjectIdentity, "zero file number is rejected")
    expectError(roots: [home], targets: [target(["invalid-parent"], parent: identity(0, 1_017), object: identity(116, 1_018))], .invalidParentIdentity, "zero parent file number is rejected")
    expectError(roots: [home], targets: [target(["no-links"], parent: homeIdentity, object: identity(117, 1_019), links: 0)], .invalidLinkCount, "zero link count is rejected")
    expectError(roots: [home], targets: [target(["no-link-id"], parent: homeIdentity, object: identity(118, 1_020), linkIdentifier: 0)], .invalidLinkIdentifier, "zero per-link identifier is rejected")
    expectError(roots: [home], targets: [target(["no-write-generation"], parent: homeIdentity, object: identity(119, 1_021), writeGenerationCount: 0)], .invalidWriteGenerationCount, "zero write-generation count is rejected")

    let fileParent = target(["Work"], parent: homeIdentity, object: directoryIdentity, kind: .regularFile)
    expectError(roots: [home], targets: [fileParent, fileA], .parentNotDirectory, "nested target cannot have a non-directory manifest parent")
    let deepChild = target(["Work", "Sub", "deep.txt"], parent: identity(600, 6_000), object: identity(601, 6_001))
    expectError(roots: [home], targets: [fileParent, deepChild], .parentNotDirectory, "a non-directory ancestor cannot contain a nested target")

    let duplicateRoot = DeletionRootSnapshot(rootIdentifier: "home-root", mountGeneration: "other", displayName: "Other", objectIdentity: identity(200, 2_000))
    expectError(roots: [home, duplicateRoot], targets: [directFile], .duplicateRootIdentifier, "duplicate root identity is rejected")
    let duplicateDisplayRoot = DeletionRootSnapshot(rootIdentifier: "external-volume", mountGeneration: "external-generation-1", displayName: "Home", objectIdentity: identity(201, 2_001, device: 2))
    let duplicateDisplayTarget = target(["external.txt"], parent: duplicateDisplayRoot.objectIdentity, object: identity(202, 2_002, device: 2), rootID: "external-volume", generation: "external-generation-1")
    expectError(roots: [home, duplicateDisplayRoot], targets: [directFile, duplicateDisplayTarget], .duplicateRootDisplayName, "ambiguous duplicate root display names are rejected")
    let duplicateObjectRoot = DeletionRootSnapshot(rootIdentifier: "home-alias", mountGeneration: "alias-generation", displayName: "Home Alias", objectIdentity: homeIdentity)
    let aliasTarget = target(["alias.txt"], parent: homeIdentity, object: identity(202, 2_002), rootID: "home-alias", generation: "alias-generation")
    expectError(roots: [home, duplicateObjectRoot], targets: [directFile, aliasTarget], .duplicateRootObjectIdentity, "duplicate root object identities are rejected")
    let unusedRoot = DeletionRootSnapshot(rootIdentifier: "unused-root", mountGeneration: "unused-generation", displayName: "Unused", objectIdentity: identity(203, 2_003, device: 3))
    expectError(roots: [home, unusedRoot], targets: [directFile], .unusedRoot, "unused root snapshots are rejected")
    let invalidRoot = DeletionRootSnapshot(rootIdentifier: " ", mountGeneration: "generation", displayName: "Home", objectIdentity: homeIdentity)
    expectError(roots: [invalidRoot], targets: [directFile], .invalidRootIdentifier, "blank root identity is rejected")
    let controlRoot = DeletionRootSnapshot(rootIdentifier: "home\nroot", mountGeneration: "generation", displayName: "Home", objectIdentity: homeIdentity)
    expectError(roots: [controlRoot], targets: [directFile], .invalidRootIdentifier, "control characters in root identity are rejected")
    let invalidGeneration = DeletionRootSnapshot(rootIdentifier: "home-root", mountGeneration: " ", displayName: "Home", objectIdentity: homeIdentity)
    expectError(roots: [invalidGeneration], targets: [directFile], .invalidMountGeneration, "blank mount generation is rejected")
    let invalidDisplay = DeletionRootSnapshot(rootIdentifier: "home-root", mountGeneration: "home-generation-1", displayName: "Home\nVolume", objectIdentity: homeIdentity)
    expectError(roots: [invalidDisplay], targets: [directFile], .invalidRootDisplayName, "control characters in root display name are rejected")
    let invalidRootObject = DeletionRootSnapshot(rootIdentifier: "home-root", mountGeneration: "home-generation-1", displayName: "Home", objectIdentity: identity(0, 1_000))
    expectError(roots: [invalidRootObject], targets: [directFile], .invalidRootObjectIdentity, "invalid root object identity is rejected")
    expectError(roots: [], targets: [directFile], .emptyRoots, "empty root list is rejected")
    expectError(roots: [home], targets: [], .emptyTargets, "empty target list is rejected")

    let overflowTargets = [
        target(["max.bin"], parent: homeIdentity, object: identity(300, 3_000), size: UInt64.max),
        target(["one.bin"], parent: homeIdentity, object: identity(301, 3_001), size: 1)
    ]
    expectError(roots: [home], targets: overflowTargets, .sizeOverflow, "total byte overflow is rejected")

    let externalIdentity = identity(500, 5_000, device: 2)
    let externalRoot = DeletionRootSnapshot(
        rootIdentifier: "external-volume",
        mountGeneration: "external-generation-1",
        displayName: "External",
        objectIdentity: externalIdentity
    )
    let externalFile = target(
        ["archive.zip"],
        parent: externalIdentity,
        object: identity(501, 5_001, device: 2),
        size: 250,
        rootID: "external-volume",
        generation: "external-generation-1"
    )
    let multiRoot = try? DeletionManifestBuilder.build(
        roots: [externalRoot, home],
        targets: [externalFile, directFile]
    )
    check(multiRoot?.itemCount == 2 && multiRoot?.totalBytes == 270, "manifest supports separately identified multiple roots")
    check(multiRoot?.roots.first?.rootIdentifier == "external-volume", "multiple roots are sorted deterministically")

    let ledger = OneUseApprovalLedger()
    let challenge = ApprovalChallenge(
        id: "manifest-approval-001",
        requestID: "manifest-request-001",
        requirement: .permanentDeletion,
        binding: manifest.approvalBinding,
        issuedAt: Date(timeIntervalSince1970: 1_800_000_000),
        expiresAt: Date(timeIntervalSince1970: 1_800_000_090)
    )
    check(await ledger.issue(challenge), "manifest approval binding is accepted by the one-use ledger")
    check(await ledger.approveLocally(
        challengeID: challenge.id,
        requestID: challenge.requestID,
        binding: manifest.approvalBinding,
        now: Date(timeIntervalSince1970: 1_800_000_001)
    ), "manifest-bound deletion approval can be recorded")
    check(await ledger.consume(
        challengeID: challenge.id,
        requestID: challenge.requestID,
        binding: manifest.approvalBinding,
        now: Date(timeIntervalSince1970: 1_800_000_002)
    ), "exact manifest binding can be consumed once")
    check(!(await ledger.consume(
        challengeID: challenge.id,
        requestID: challenge.requestID,
        binding: manifest.approvalBinding,
        now: Date(timeIntervalSince1970: 1_800_000_003)
    )), "manifest-bound deletion approval cannot be replayed")

    return count
}
