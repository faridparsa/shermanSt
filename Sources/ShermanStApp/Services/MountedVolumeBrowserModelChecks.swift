import Foundation
import ShermanStCore

#if DEBUG
private enum SyntheticBrowserServiceError: Error {
    case unavailable
}

/// Inert dependency used only by the DEBUG browser-model checks. It never
/// opens a path, enumerates a real volume, or changes the host mount table.
private final class SyntheticMountedVolumeBrowserService: MountedVolumeBrowserServicing, @unchecked Sendable {
    private let lock = NSLock()
    private var volumes: [MountedVolumeSnapshot]
    private var snapshot: MountedVolumeEnumerationSnapshot
    private var shouldRevalidate = true
    private var shouldFailRefresh = false
    private var shouldFailEnumeration = false
    private var revalidationDelayNanoseconds: UInt64 = 0
    private var refreshes = 0
    private var refreshNotificationFlags: [Bool] = []
    private var enumerations = 0
    private var revalidations = 0

    init(volume: MountedVolumeSnapshot, snapshot: MountedVolumeEnumerationSnapshot) {
        volumes = [volume]
        self.snapshot = snapshot
    }

    private func recordRefresh() {
        lock.lock()
        refreshes += 1
        lock.unlock()
    }

    func refreshInventory(notifyOperationService: Bool) async -> Bool {
        recordRefresh()
        return lock.withLock {
            refreshNotificationFlags.append(notifyOperationService)
            return !shouldFailRefresh
        }
    }

    func recordedRefreshNotificationFlags() -> [Bool] {
        lock.withLock { refreshNotificationFlags }
    }

    func activeSnapshots() -> [MountedVolumeSnapshot] {
        lock.lock()
        defer { lock.unlock() }
        return volumes
    }

    private func revalidationResult(for generation: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        revalidations += 1
        return shouldRevalidate && !shouldFailRefresh && volumes.contains {
            $0.generation == generation && $0.lifecycle == .active
        }
    }

    private func configuredRevalidationDelay() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return revalidationDelayNanoseconds
    }

    func revalidateGeneration(_ generation: UUID) async -> Bool {
        let delay = configuredRevalidationDelay()
        if delay > 0 {
            try? await Task.sleep(nanoseconds: delay)
        }
        return revalidationResult(for: generation)
    }

    func enumerateSnapshot(for generation: UUID) throws -> MountedVolumeEnumerationSnapshot {
        lock.lock()
        defer { lock.unlock() }
        enumerations += 1
        guard !shouldFailEnumeration,
              volumes.contains(where: { $0.generation == generation && $0.lifecycle == .active }) else {
            throw SyntheticBrowserServiceError.unavailable
        }
        return snapshot
    }

    func replaceVolumes(_ values: [MountedVolumeSnapshot]) {
        lock.lock()
        volumes = values
        lock.unlock()
    }

    func setSnapshot(_ value: MountedVolumeEnumerationSnapshot) {
        lock.lock()
        snapshot = value
        lock.unlock()
    }

    func setRevalidation(_ value: Bool) {
        lock.lock()
        shouldRevalidate = value
        lock.unlock()
    }

    func setRefreshFailure(_ value: Bool) {
        lock.lock()
        shouldFailRefresh = value
        lock.unlock()
    }

    func setEnumerationFailure(_ value: Bool) {
        lock.lock()
        shouldFailEnumeration = value
        lock.unlock()
    }

    func setRevalidationDelay(nanoseconds: UInt64) {
        lock.lock()
        revalidationDelayNanoseconds = nanoseconds
        lock.unlock()
    }

    func counts() -> (refreshes: Int, enumerations: Int, revalidations: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (refreshes, enumerations, revalidations)
    }
}

@MainActor
private final class SyntheticMountedVolumeApprovalRequester: MountedVolumeApprovalRequesting {
    private(set) var manifests: [DeletionTargetManifest] = []
    private(set) var invalidatedRequestIDs: [String] = []
    var returnsChallenge = true
    var requestDelayNanoseconds: UInt64 = 0

    func requestPermanentDeletionApproval(for manifest: DeletionTargetManifest) async -> ApprovalChallenge? {
        manifests.append(manifest)
        if requestDelayNanoseconds > 0 {
            try? await Task.sleep(nanoseconds: requestDelayNanoseconds)
        }
        guard returnsChallenge else { return nil }
        let now = Date()
        return ApprovalChallenge(
            id: "synthetic-browser-approval",
            requestID: "synthetic-browser-request-\(manifests.count)",
            requirement: .permanentDeletion,
            binding: manifest.approvalBinding,
            issuedAt: now,
            expiresAt: now.addingTimeInterval(60)
        )
    }

    func invalidateRequest(requestID: String) async {
        invalidatedRequestIDs.append(requestID)
    }
}

@MainActor
func makeSyntheticMountedVolumeBrowserUIFixture(
    approvalCenterModel: LocalApprovalCenterModel
) -> MountedVolumeBrowserModel {
    let generation = UUID()
    let generationString = generation.uuidString.lowercased()
    let rootIdentity = FileObjectIdentity(deviceNumber: 77, fileNumber: 700, creationTimeNanoseconds: 7_000)
    let folderIdentity = FileObjectIdentity(deviceNumber: 77, fileNumber: 701, creationTimeNanoseconds: 7_001)
    let fileIdentity = FileObjectIdentity(deviceNumber: 77, fileNumber: 702, creationTimeNanoseconds: 7_002)
    let rootID = "synthetic-ui-root"
    let root = DeletionRootSnapshot(
        rootIdentifier: rootID,
        mountGeneration: generationString,
        displayName: "Sherman St Synthetic",
        objectIdentity: rootIdentity
    )
    let folder = DeletionTargetSnapshot(
        rootIdentifier: rootID,
        mountGeneration: generationString,
        pathComponents: ["Demo Folder"],
        parentIdentity: rootIdentity,
        objectIdentity: folderIdentity,
        kind: .directory,
        logicalSize: 0,
        modifiedTimeNanoseconds: 8_000,
        changeTimeNanoseconds: 8_001,
        linkCount: 1
    )
    let file = DeletionTargetSnapshot(
        rootIdentifier: rootID,
        mountGeneration: generationString,
        pathComponents: ["Demo Folder", "example.txt"],
        parentIdentity: folderIdentity,
        objectIdentity: fileIdentity,
        kind: .regularFile,
        logicalSize: 128,
        modifiedTimeNanoseconds: 9_000,
        changeTimeNanoseconds: 9_001,
        linkCount: 1
    )
    let snapshot = MountedVolumeEnumerationSnapshot(
        root: root,
        targets: [folder, file],
        itemCount: 2,
        totalBytes: 128
    )
    let volume = MountedVolumeSnapshot(
        identity: MountedVolumeIdentity(
            volumeUUID: "synthetic-ui-volume",
            foundationIdentifier: nil,
            mediaUUID: "synthetic-ui-media",
            bsdName: "disk-synthetic-ui",
            filesystemType: "apfs",
            filesystemSourceFingerprint: "synthetic-ui-source",
            filesystemID: "77:77",
            mountPath: "/Volumes/ShermanSt-Synthetic"
        ),
        generation: generation,
        lifecycle: .active,
        isNetwork: false,
        isRemovable: false,
        isEjectable: false,
        isReadOnly: false,
        isEncrypted: nil,
        observedAt: Date(timeIntervalSince1970: 1_800_000_000)
    )
    let service = SyntheticMountedVolumeBrowserService(volume: volume, snapshot: snapshot)
    return MountedVolumeBrowserModel(service: service, approvalCenterModel: approvalCenterModel)
}

@MainActor
func runMountedVolumeBrowserModelChecks() async -> String {
    var passed = 0
    var failures: [String] = []
    func check(_ condition: Bool, _ name: String) {
        if condition { passed += 1 } else { failures.append(name) }
    }

    let generation = UUID()
    let generationString = generation.uuidString.lowercased()
    let rootIdentity = FileObjectIdentity(deviceNumber: 7, fileNumber: 100, creationTimeNanoseconds: 1_000)
    let folderIdentity = FileObjectIdentity(deviceNumber: 7, fileNumber: 101, creationTimeNanoseconds: 1_001)
    let childIdentity = FileObjectIdentity(deviceNumber: 7, fileNumber: 102, creationTimeNanoseconds: 1_002)
    let looseIdentity = FileObjectIdentity(deviceNumber: 7, fileNumber: 103, creationTimeNanoseconds: 1_003)
    let rootID = "synthetic-browser-root"
    let root = DeletionRootSnapshot(
        rootIdentifier: rootID,
        mountGeneration: generationString,
        displayName: "Synthetic Volume",
        objectIdentity: rootIdentity
    )
    let folder = DeletionTargetSnapshot(
        rootIdentifier: rootID,
        mountGeneration: generationString,
        pathComponents: ["folder"],
        parentIdentity: rootIdentity,
        objectIdentity: folderIdentity,
        kind: .directory,
        logicalSize: 0,
        modifiedTimeNanoseconds: 2_000,
        changeTimeNanoseconds: 2_001,
        linkCount: 1
    )
    let child = DeletionTargetSnapshot(
        rootIdentifier: rootID,
        mountGeneration: generationString,
        pathComponents: ["folder", "child.txt"],
        parentIdentity: folderIdentity,
        objectIdentity: childIdentity,
        kind: .regularFile,
        logicalSize: 10,
        modifiedTimeNanoseconds: 3_000,
        changeTimeNanoseconds: 3_001,
        linkCount: 1
    )
    let loose = DeletionTargetSnapshot(
        rootIdentifier: rootID,
        mountGeneration: generationString,
        pathComponents: ["loose.txt"],
        parentIdentity: rootIdentity,
        objectIdentity: looseIdentity,
        kind: .regularFile,
        logicalSize: 4,
        modifiedTimeNanoseconds: 4_000,
        changeTimeNanoseconds: 4_001,
        linkCount: 1
    )
    let metadata = MountedVolumeEnumerationSnapshot(
        root: root,
        targets: [folder, child, loose],
        itemCount: 3,
        totalBytes: 14
    )
    let volume = MountedVolumeSnapshot(
        identity: MountedVolumeIdentity(
            volumeUUID: "synthetic-volume",
            foundationIdentifier: nil,
            mediaUUID: "synthetic-media",
            bsdName: "disk-synthetic",
            filesystemType: "apfs",
            filesystemSourceFingerprint: "synthetic-source",
            filesystemID: "7:7",
            mountPath: "/Volumes/Synthetic"
        ),
        generation: generation,
        lifecycle: .active,
        isNetwork: false,
        isRemovable: false,
        isEjectable: false,
        isReadOnly: false,
        isEncrypted: nil,
        observedAt: Date(timeIntervalSince1970: 1_800_000_000)
    )
    let service = SyntheticMountedVolumeBrowserService(volume: volume, snapshot: metadata)
    let approval = SyntheticMountedVolumeApprovalRequester()
    let model = MountedVolumeBrowserModel(service: service, approvalCenterModel: approval)

    await model.requestPermanentDeletionApproval()
    check(approval.manifests.isEmpty, "approval cannot be requested without a complete selected snapshot")
    check(service.counts().revalidations == 0, "empty approval request does not perform mount revalidation")

    await model.scanSelectedVolume()
    check(model.selectedGeneration == nil && service.counts().enumerations == 0,
          "scan without an active selection does not enumerate")

    await model.refreshVolumes()
    check(model.volumes.map(\.generation) == [generation], "refresh publishes the synthetic active volume")
    check(service.counts().refreshes == 1, "refresh invokes inventory exactly once")

    service.replaceVolumes([])
    await model.refreshVolumes()
    check(model.statusMessage?.contains("No eligible direct-child") == true,
          "successful empty inventory reports that no eligible mounted volumes are available")
    service.replaceVolumes([volume])
    await model.refreshVolumes()
    check(model.statusMessage == nil,
          "newly available volume clears the prior empty-inventory message")

    service.setRefreshFailure(true)
    await model.refreshVolumes()
    check(model.volumes.map(\.generation) == [generation] &&
          model.statusMessage?.contains("inventory refresh is unavailable") == true,
          "failed inventory refresh retains prior volumes but reports that they are not freshly validated")
    service.setRefreshFailure(false)
    await model.refreshVolumes()
    check(model.statusMessage == nil,
          "successful inventory refresh clears the stale-inventory warning")

    model.selectVolume(volume)
    check(model.selectedGeneration == generation && model.snapshot == nil,
          "selecting a volume does not scan metadata")
    check(model.selectedPaths.isEmpty, "selecting a volume clears prior selection")
    check(service.counts().enumerations == 0, "selection alone never enumerates")

    await model.scanSelectedVolume()
    check(model.snapshot?.itemCount == 3 && model.snapshot?.totalBytes == 14,
          "explicit scan publishes the complete synthetic metadata snapshot")
    check(service.counts().enumerations == 1, "explicit scan enumerates exactly once")

    model.setSelected(["folder", "child.txt"], selected: true)
    check(model.selectedPaths == Set([["folder", "child.txt"]]),
          "file selection records the exact relative path")
    check(model.isSelectedOrCovered(["folder", "child.txt"]), "selected file reports selected")
    check(!model.isSelectedOrCovered(["folder"]), "child selection does not select its parent")

    model.setSelected(["folder"], selected: true)
    check(model.selectedPaths == Set([["folder"]]),
          "selecting a folder collapses redundant descendant selections")
    check(model.isSelectedOrCovered(["folder", "child.txt"]),
          "selected folder visually covers every descendant")
    check(model.isCoveredBySelectedAncestor(["folder", "child.txt"]),
          "descendant is identified as covered by selected ancestor")
    model.setSelected(["folder", "child.txt"], selected: false)
    check(model.selectedPaths == Set([["folder"]]),
          "covered descendant cannot independently remove its selected ancestor")

    model.setSelected(["folder"], selected: false)
    check(model.selectedPaths.isEmpty, "folder can be deselected")
    model.setSelected(["loose.txt"], selected: true)
    await model.requestPermanentDeletionApproval()
    check(approval.manifests.count == 1, "one selected file produces one approval request")
    check(approval.manifests.last?.itemCount == 1 && approval.manifests.last?.totalBytes == 4,
          "file approval manifest contains only the selected file")
    check(approval.manifests.last?.targetSummaries == ["Synthetic Volume:/loose.txt"],
          "file approval binds the exact visible target summary")
    check(service.counts().revalidations == 1, "approval request revalidates before challenge issuance and performs a fresh inventory check afterward")
    check(model.statusMessage?.contains("No deletion was performed") == true,
          "successful approval request explicitly states no deletion occurred")
    check(service.recordedRefreshNotificationFlags().last == false,
          "post-issuance validation refresh does not notify or resume unrelated queued operations")

    model.setSelected(["loose.txt"], selected: false)
    model.setSelected(["folder"], selected: true)
    await model.requestPermanentDeletionApproval()
    check(approval.manifests.count == 2, "folder selection produces a second approval request")
    check(approval.manifests.last?.itemCount == 2 && approval.manifests.last?.totalBytes == 10,
          "folder manifest expands to its complete descendant set")
    check(approval.manifests.last?.targetSummaries == [
        "Synthetic Volume:/folder",
        "Synthetic Volume:/folder/child.txt"
    ], "folder manifest binds the folder and every descendant in deterministic order")

    service.setRefreshFailure(true)
    await model.refreshVolumes()
    check(approval.invalidatedRequestIDs.isEmpty &&
          model.statusMessage?.contains("inventory refresh is unavailable") == true,
          "failed inventory never invalidates a pending approval based on stale absence information")
    await model.requestPermanentDeletionApproval()
    check(approval.manifests.count == 2 &&
          model.statusMessage?.contains("could not be freshly validated") == true,
          "failed inventory refresh blocks approval even when the last known generation remains active")
    service.setRefreshFailure(false)
    await model.scanSelectedVolume()
    model.setSelected(["folder"], selected: true)

    service.setRevalidation(false)
    await model.requestPermanentDeletionApproval()
    check(approval.manifests.count == 2, "retired generation cannot issue another approval request")
    check(model.snapshot == nil && model.selectedPaths.isEmpty,
          "failed generation revalidation clears stale snapshot and selection")
    check(model.statusMessage?.contains("could not be freshly validated") == true,
          "unvalidated generation is reported clearly")

    service.setRevalidation(true)
    service.replaceVolumes([])
    await model.refreshVolumes()
    check(model.volumes.isEmpty && model.selectedGeneration == nil,
          "refresh removes a disappeared generation")
    check(model.snapshot == nil && model.selectedPaths.isEmpty,
          "disappearance clears the associated snapshot and selection")
    check(approval.invalidatedRequestIDs == ["synthetic-browser-request-2"],
          "successful inventory confirmation of generation retirement invalidates its pending approval request")
    check(model.statusMessage?.contains("pending approval request was invalidated") == true,
          "browser reports that a stale mounted-generation approval request was invalidated")

    let mismatchedGeneration = UUID()
    let mismatchedRoot = DeletionRootSnapshot(
        rootIdentifier: rootID,
        mountGeneration: mismatchedGeneration.uuidString.lowercased(),
        displayName: "Wrong Generation",
        objectIdentity: FileObjectIdentity(deviceNumber: 8, fileNumber: 200, creationTimeNanoseconds: 2_000)
    )
    service.replaceVolumes([volume])
    service.setSnapshot(MountedVolumeEnumerationSnapshot(
        root: mismatchedRoot,
        targets: [],
        itemCount: 0,
        totalBytes: 0
    ))
    await model.refreshVolumes()
    model.selectVolume(volume)
    await model.scanSelectedVolume()
    check(model.snapshot == nil, "scan result from a different generation is rejected")
    check(model.statusMessage?.contains("different mount generation") == true,
          "mismatched generation rejection is visible")

    service.setSnapshot(metadata)
    service.setEnumerationFailure(true)
    await model.scanSelectedVolume()
    check(model.snapshot == nil && model.selectedPaths.isEmpty,
          "failed scan publishes no partial snapshot or selection")
    check(model.statusMessage?.contains("failed closed") == true,
          "enumeration failure is reported as fail-closed")

    service.setEnumerationFailure(false)
    service.setSnapshot(metadata)
    await model.scanSelectedVolume()
    model.setSelected(["folder"], selected: true)
    service.setRevalidationDelay(nanoseconds: 100_000_000)
    let pendingRequest = Task { await model.requestPermanentDeletionApproval() }
    while !model.isRequestingApproval {
        await Task.yield()
    }
    model.setSelected(["loose.txt"], selected: true)
    model.selectVolume(volume)
    check(model.selectedPaths == Set([["folder"]]) && model.selectedGeneration == generation,
          "selection and volume changes are blocked during approval preparation")
    service.replaceVolumes([])
    await pendingRequest.value
    check(approval.manifests.count == 2,
          "mount retirement during approval preparation prevents challenge issuance")
    check(model.snapshot == nil && model.selectedPaths.isEmpty,
          "mount retirement during approval preparation clears stale browser state")

    service.replaceVolumes([volume])
    service.setRevalidation(true)
    service.setRevalidationDelay(nanoseconds: 0)
    service.setSnapshot(metadata)
    await model.refreshVolumes()
    model.selectVolume(volume)
    await model.scanSelectedVolume()
    model.setSelected(["loose.txt"], selected: true)
    approval.returnsChallenge = false
    await model.requestPermanentDeletionApproval()
    check(approval.manifests.count == 3,
          "approval requester receives the exact manifest even when it cannot issue a challenge")
    check(model.statusMessage?.contains("could not be issued") == true,
          "unavailable approval requester is reported without claiming approval or execution")

    service.replaceVolumes([volume])
    service.setRevalidation(true)
    service.setSnapshot(metadata)
    await model.refreshVolumes()
    model.selectVolume(volume)
    await model.scanSelectedVolume()
    model.setSelected(["loose.txt"], selected: true)
    approval.returnsChallenge = true
    approval.requestDelayNanoseconds = 100_000_000
    let pendingIssuance = Task { await model.requestPermanentDeletionApproval() }
    while approval.manifests.count < 4 {
        await Task.yield()
    }
    service.setRefreshFailure(true)
    await pendingIssuance.value
    check(!approval.invalidatedRequestIDs.contains("synthetic-browser-request-4") &&
          model.statusMessage?.contains("inventory is unavailable") == true,
          "failed post-issuance inventory preserves the challenge instead of inferring generation retirement")
    service.setRefreshFailure(false)
    service.replaceVolumes([])
    await model.refreshVolumes()
    check(approval.invalidatedRequestIDs.last == "synthetic-browser-request-4",
          "later successful inventory invalidates the challenge after confirming retirement during issuance")
    check(model.snapshot == nil && model.selectedPaths.isEmpty &&
          model.statusMessage?.contains("invalidated") == true,
          "confirmed issuance-race retirement clears the stale snapshot and selection without claiming execution")

    let retirementApproval = SyntheticMountedVolumeApprovalRequester()
    let retirementService = SyntheticMountedVolumeBrowserService(volume: volume, snapshot: metadata)
    let retirementModel = MountedVolumeBrowserModel(
        service: retirementService,
        approvalCenterModel: retirementApproval
    )
    await retirementModel.refreshVolumes()
    retirementModel.selectVolume(volume)
    await retirementModel.scanSelectedVolume()
    retirementModel.setSelected(["loose.txt"], selected: true)
    await retirementModel.requestPermanentDeletionApproval()
    check(retirementApproval.manifests.count == 1,
          "lifecycle retirement fixture first issues one generation-bound approval request")
    await retirementModel.mountedGenerationsRetired([generation])
    check(retirementApproval.invalidatedRequestIDs == ["synthetic-browser-request-1"],
          "lifecycle retirement notification invalidates the pending challenge without a view refresh")
    check(retirementModel.snapshot == nil && retirementModel.selectedPaths.isEmpty,
          "lifecycle retirement notification clears stale browser snapshot and selection without a view refresh")

    let inFlightRetirementApproval = SyntheticMountedVolumeApprovalRequester()
    inFlightRetirementApproval.requestDelayNanoseconds = 100_000_000
    let inFlightRetirementService = SyntheticMountedVolumeBrowserService(volume: volume, snapshot: metadata)
    let inFlightRetirementModel = MountedVolumeBrowserModel(
        service: inFlightRetirementService,
        approvalCenterModel: inFlightRetirementApproval
    )
    await inFlightRetirementModel.refreshVolumes()
    inFlightRetirementModel.selectVolume(volume)
    await inFlightRetirementModel.scanSelectedVolume()
    inFlightRetirementModel.setSelected(["loose.txt"], selected: true)
    let inFlightRequest = Task { await inFlightRetirementModel.requestPermanentDeletionApproval() }
    while inFlightRetirementApproval.manifests.isEmpty {
        await Task.yield()
    }
    await inFlightRetirementModel.mountedGenerationsRetired([generation])
    await inFlightRequest.value
    check(inFlightRetirementApproval.invalidatedRequestIDs == ["synthetic-browser-request-1"],
          "retirement callback during asynchronous challenge issuance is caught by the post-issuance selection revalidation")
    check(inFlightRetirementModel.snapshot == nil && inFlightRetirementModel.selectedPaths.isEmpty,
          "retirement during challenge issuance cannot restore or retain a stale browser snapshot")

    let expectedFolderManifest = try? metadata.manifest(forSelectedPaths: [["folder"]])
    check(expectedFolderManifest?.itemCount == 2 && expectedFolderManifest?.totalBytes == 10,
          "synthetic fixture independently validates the expected folder manifest")

    if failures.isEmpty {
        return "PASS: \(passed) mounted-volume browser model checks"
    }
    return "FAIL: \(passed)/\(passed + failures.count) mounted-volume browser model checks; " + failures.joined(separator: ", ")
}
#endif
