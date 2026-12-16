import Darwin
import Foundation
import ShermanStCore

#if DEBUG
private actor MountedVolumeEventRouterTestGate {
    private var hasEntered = false
    private var isReleased = false
    private var entryWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiter: CheckedContinuation<Void, Never>?

    func hold() async {
        hasEntered = true
        let waiters = entryWaiters
        entryWaiters.removeAll()
        waiters.forEach { $0.resume() }
        guard !isReleased else { return }
        await withCheckedContinuation { releaseWaiter = $0 }
    }

    func waitUntilEntered() async {
        if hasEntered { return }
        await withCheckedContinuation { entryWaiters.append($0) }
    }

    func release() {
        isReleased = true
        releaseWaiter?.resume()
        releaseWaiter = nil
    }
}

private actor MountedVolumeEventRouterTestObservations {
    private var retirementCompleted = false
    private var freshInventoryCompleted = false
    private var resumedTooEarly = false
    private var refreshCount = 0

    func markRetirementCompleted() { retirementCompleted = true }
    func markFreshInventoryCompleted() { freshInventoryCompleted = true }

    func recordResumeAttempt() {
        if !retirementCompleted || !freshInventoryCompleted {
            resumedTooEarly = true
        }
    }

    func recordRefresh() { refreshCount += 1 }

    func snapshot() -> (refreshCount: Int, resumedTooEarly: Bool) {
        (refreshCount, resumedTooEarly)
    }
}

private func waitForRegistrySemaphore(
    _ semaphore: DispatchSemaphore,
    timeout: DispatchTime
) -> DispatchTimeoutResult {
    semaphore.wait(timeout: timeout)
}

private final class MountedVolumeRegistryPublicationGateFixture: MountedVolumeRegistryPublicationGate, @unchecked Sendable {
    let entered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var outcomes: [Bool]
    private let pausesFirstTransition: Bool
    private var transitionIndex = 0
    private var recordedRetirements: [[String]] = []
    private var recordedAdmissions: [[CommitRootToken]] = []

    init(outcomes: [Bool], pausesFirstTransition: Bool = false) {
        self.outcomes = outcomes
        self.pausesFirstTransition = pausesFirstTransition
    }

    func afterAuthorityTransitionBeforeMaterialization(
        retiring: [String], admitting: [CommitRootToken]
    ) -> Bool {
        lock.lock()
        let index = transitionIndex
        transitionIndex += 1
        recordedRetirements.append(retiring)
        recordedAdmissions.append(admitting)
        let outcome = outcomes.isEmpty ? true : outcomes.removeFirst()
        lock.unlock()
        if pausesFirstTransition && index == 0 {
            entered.signal()
            _ = release.wait(timeout: .now() + 5)
        }
        return outcome
    }

    func waitForEntry() -> Bool {
        entered.wait(timeout: .now() + 2) == .success
    }

    func snapshot() -> (retirements: [[String]], admissions: [[CommitRootToken]]) {
        lock.lock(); defer { lock.unlock() }
        return (recordedRetirements, recordedAdmissions)
    }
}

private struct MountedVolumePublicationEffectPlan: CanonicalEffectPlan, Sendable {
    let operationID: String
    let intentFingerprint: String
    let root: CommitRootToken
    let kind: CanonicalEffectKind = .metadataOperation
    let requiredApprovalBinding: ApprovalBinding? = nil
    let requiredApprovalRequirement: ApprovalRequirement? = nil
    let requiredGrant: CanonicalGrantBinding? = nil
    let planFingerprint: String
}

private final class MountedVolumeRegistryAsyncCheckResult: @unchecked Sendable {
    private let lock = NSLock()
    private var storedReconcileResult: Bool?
    private var storedVisibleCount: Int?

    func setReconcileResult(_ value: Bool) { lock.lock(); storedReconcileResult = value; lock.unlock() }
    func setVisibleCount(_ value: Int) { lock.lock(); storedVisibleCount = value; lock.unlock() }
    var reconcileResult: Bool? { lock.lock(); defer { lock.unlock() }; return storedReconcileResult }
    var visibleCount: Int? { lock.lock(); defer { lock.unlock() }; return storedVisibleCount }
}

private final class MountedVolumeRegistryCheckState: @unchecked Sendable {
    private let lock = NSLock()
    private var inventory: [MountedVolumeCandidate]
    private var refreshCount = 0
    private var disappearanceRetiredBeforeRefresh = false
    private var homeLaneActiveDuringDisappearance = false
    private var edgeRefreshCount = 0
    private var edgeWasActiveBeforeRefresh: [Bool] = []

    init(inventory: [MountedVolumeCandidate]) {
        self.inventory = inventory
    }

    func setInventory(_ value: [MountedVolumeCandidate]) {
        lock.lock(); defer { lock.unlock() }
        inventory = value
    }

    func inventorySnapshot() -> [MountedVolumeCandidate] {
        lock.lock(); defer { lock.unlock() }
        return inventory
    }

    func recordMainRefresh(retired: Bool, homeActive: Bool) {
        lock.lock(); defer { lock.unlock() }
        refreshCount += 1
        disappearanceRetiredBeforeRefresh = disappearanceRetiredBeforeRefresh || retired
        homeLaneActiveDuringDisappearance = homeActive
    }

    func mainSnapshot() -> (refreshCount: Int, retired: Bool, homeActive: Bool) {
        lock.lock(); defer { lock.unlock() }
        return (refreshCount, disappearanceRetiredBeforeRefresh, homeLaneActiveDuringDisappearance)
    }

    func recordEdgeRefresh(active: Bool) {
        lock.lock(); defer { lock.unlock() }
        edgeRefreshCount += 1
        edgeWasActiveBeforeRefresh.append(active)
    }

    func edgeSnapshot() -> (refreshCount: Int, activeBeforeRefresh: [Bool]) {
        lock.lock(); defer { lock.unlock() }
        return (edgeRefreshCount, edgeWasActiveBeforeRefresh)
    }
}

private final class MountedVolumeRefreshTestState: @unchecked Sendable {
    private let lock = NSLock()
    private let firstWorkStarted = DispatchSemaphore(value: 0)
    private let releaseFirstWork = DispatchSemaphore(value: 0)
    private let allCompletionsDelivered = DispatchSemaphore(value: 0)
    private var workCount = 0
    private var completionResults: [Bool] = []

    func performInventory() -> Bool {
        lock.lock()
        workCount += 1
        let currentRun = workCount
        lock.unlock()
        if currentRun == 1 {
            firstWorkStarted.signal()
            releaseFirstWork.wait()
            return false
        }
        return true
    }

    func recordCompletion(_ succeeded: Bool) {
        lock.lock()
        completionResults.append(succeeded)
        let isComplete = completionResults.count == 3
        lock.unlock()
        if isComplete { allCompletionsDelivered.signal() }
    }

    func waitUntilFirstWorkStarts() -> Bool {
        firstWorkStarted.wait(timeout: .now() + .seconds(5)) == .success
    }

    func unblockFirstWork() {
        releaseFirstWork.signal()
    }

    func waitUntilCompletionsArrive() -> Bool {
        allCompletionsDelivered.wait(timeout: .now() + .seconds(5)) == .success
    }

    func snapshot() -> (workCount: Int, completionResults: [Bool]) {
        lock.lock()
        defer { lock.unlock() }
        return (workCount, completionResults)
    }
}

private final class MountedVolumeEventRouterRecoveryTestState: @unchecked Sendable {
    private let lock = NSLock()
    private var outcomes = [false, true, true]
    private var refreshCount = 0
    private var resumeCount = 0

    func performRefresh(notifyOperationService: Bool) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        refreshCount += 1
        let succeeded = outcomes.isEmpty ? false : outcomes.removeFirst()
        if succeeded && notifyOperationService { resumeCount += 1 }
        return succeeded
    }

    func snapshot() -> (refreshCount: Int, resumeCount: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (refreshCount, resumeCount)
    }
}

private final class MountedVolumeRefreshFailureTestState: @unchecked Sendable {
    private let lock = NSLock()
    private let completionArrived = DispatchSemaphore(value: 0)
    private var workCount = 0
    private var completionResults: [Bool] = []
    private var completionWorkCounts: [Int] = []

    func performInventory() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        workCount += 1
        return workCount > 1
    }

    func recordCompletion(_ succeeded: Bool) {
        lock.lock()
        completionResults.append(succeeded)
        completionWorkCounts.append(workCount)
        lock.unlock()
        completionArrived.signal()
    }

    func waitForCompletion() -> Bool {
        completionArrived.wait(timeout: .now() + .seconds(5)) == .success
    }

    func snapshot() -> (workCount: Int, completionResults: [Bool], completionWorkCounts: [Int]) {
        lock.lock()
        defer { lock.unlock() }
        return (workCount, completionResults, completionWorkCounts)
    }
}

func runMountedVolumeRegistryChecks() async -> String {
    let manager = FileManager.default
    var temporaryPath = [CChar](repeating: 0, count: Int(PATH_MAX))
    guard realpath(manager.temporaryDirectory.path, &temporaryPath) != nil else {
        return "FAIL: could not canonicalize synthetic temporary directory"
    }
    let canonicalPath = String(decoding: temporaryPath.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    let rootURL = URL(fileURLWithPath: canonicalPath, isDirectory: true).appendingPathComponent(
        "ShermanSt-MountRegistry-\(UUID().uuidString)",
        isDirectory: true
    )
    do {
        try manager.createDirectory(at: rootURL, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: rootURL) }
        let root = try ReadOnlyDescriptorRoot.openRoot(at: rootURL.path)
        let registry = MountedVolumeRegistry()
        let identity = MountedVolumeIdentity(
            volumeUUID: "synthetic-volume-uuid",
            foundationIdentifier: nil,
            mediaUUID: "synthetic-media-uuid",
            bsdName: "disk-synthetic",
            filesystemType: "apfs",
            filesystemSourceFingerprint: "synthetic-source-fingerprint",
            filesystemID: "101:202",
            mountPath: "/Volumes/ShermanSt-Synthetic"
        )
        let candidate = MountedVolumeCandidate(
            identity: identity,
            isBrowsable: true,
            isLocal: true,
            isRemovable: false,
            isEjectable: false,
            isReadOnly: false,
            isEncrypted: false,
            root: root
        )
        var passed = 0
        var failures: [String] = []
        func check(_ condition: Bool, _ name: String) {
            if condition { passed += 1 } else { failures.append(name) }
        }
        check(MountedVolumeInventory.eligibleCandidates(from: [.candidate(candidate), .excluded(.finallyNonBrowsable)])?.count == 1,
              "a final non-browsable observation can be excluded without invalidating other candidates")
        check(MountedVolumeInventory.eligibleCandidates(from: [.excluded(.finallyNonBrowsable)])?.isEmpty == true,
              "a complete inventory of only finally non-browsable mounts is a successful empty candidate set")
        check(MountedVolumeInventory.eligibleCandidates(from: [.candidate(candidate), .inconclusive(.initialIdentityUnavailable)]) == nil,
              "one uncertain listed mount makes the entire inventory inconclusive rather than retiring its prior generation")
        check(MountedVolumeInventory.eligibleCandidates(from: [
            .inconclusive(.initialRootUnavailable(EPERM))
        ]) == nil && MountedVolumeInventory.eligibleCandidates(from: [
            .inconclusive(.initialRootUnavailable(EACCES))
        ]) == nil,
              "EPERM and EACCES root-open failures keep the whole inventory inconclusive and preserve prior generations")
        check(MountedVolumeInventory.eligibleCandidates(from: [
            .inconclusive(.initialRootUnavailable(ENOENT))
        ]) == nil,
              "non-permission root-open failures also remain inconclusive until fresh inventory confirms absence")
        let replacementRootURL = rootURL.appendingPathExtension("replacement")
        try manager.createDirectory(at: replacementRootURL, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: replacementRootURL) }
        let replacementRoot = try ReadOnlyDescriptorRoot.openRoot(at: replacementRootURL.path)
        check(MountedVolumeInventory.candidateRootIdentityMatches(pinnedRoot: root, currentRoot: root),
              "candidate root revalidation accepts the same pinned directory object")
        check(!MountedVolumeInventory.candidateRootIdentityMatches(pinnedRoot: root, currentRoot: replacementRoot),
              "candidate root revalidation rejects a replacement directory at the candidate path")


        // pause after canonical admission but before registry
        // materialization. Readers must remain blocked until the exact descriptor
        // and generation are published together.
        let publicationAuthority = CanonicalCommitAuthority()
        let publicationGate = MountedVolumeRegistryPublicationGateFixture(
            outcomes: [true], pausesFirstTransition: true
        )
        let publicationRegistry = MountedVolumeRegistry(
            authority: publicationAuthority, publicationGate: publicationGate
        )
        let publicationResult = MountedVolumeRegistryAsyncCheckResult()
        let publicationFinished = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            publicationResult.setReconcileResult(publicationRegistry.reconcile(with: [candidate]))
            publicationFinished.signal()
        }
        if publicationGate.waitForEntry() {
            if let stagedToken = publicationGate.snapshot().admissions.first?.first {
                let operationID = UUID().uuidString.lowercased()
                let wrongDescriptorToken = CommitRootToken(
                    id: stagedToken.id, descriptor: replacementRoot
                )
                let wrongDescriptorPlan = MountedVolumePublicationEffectPlan(
                    operationID: operationID,
                    intentFingerprint: "root-publication-wrong-descriptor",
                    root: wrongDescriptorToken,
                    planFingerprint: "root-publication-wrong-descriptor-\(operationID)"
                )
                let wrongDescriptorEffect = CanonicalCommitEffect(plan: wrongDescriptorPlan)
                check(!publicationAuthority.prepare(
                    wrongDescriptorEffect, authorization: CanonicalOperationAuthorization()
                ), "operation cannot prepare against the staged generation with a substituted descriptor")
                check(publicationAuthority.commit(operationID: operationID, now: Date()) == .denied("operation-not-prepared-or-replayed"),
                      "substituted descriptor cannot reach typed effect start before publication")
            } else {
                check(false, "staged generation token is captured by the publication barrier")
            }
            let readerStarted = DispatchSemaphore(value: 0)
            let readerFinished = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                readerStarted.signal()
                publicationResult.setVisibleCount(publicationRegistry.activeSnapshots().count)
                readerFinished.signal()
            }
            check(waitForRegistrySemaphore(readerStarted, timeout: .now() + 2) == .success,
                  "competing registry reader reaches the publication boundary")
            check(waitForRegistrySemaphore(readerFinished, timeout: .now() + .milliseconds(50)) == .timedOut,
                  "registry readers cannot observe authority admission before descriptor materialization")
            publicationGate.release.signal()
            check(waitForRegistrySemaphore(publicationFinished, timeout: .now() + 2) == .success &&
                  publicationResult.reconcileResult == true,
                  "staged root transition completes after the publication barrier is released")
            check(waitForRegistrySemaphore(readerFinished, timeout: .now() + 2) == .success &&
                  publicationResult.visibleCount == 1,
                  "the exact active generation becomes visible only after publication")
            if let published = publicationRegistry.activeSnapshots().first {
                let exactToken = CommitRootToken(id: published.generation.uuidString, descriptor: root)
                let substitutedToken = CommitRootToken(id: published.generation.uuidString, descriptor: replacementRoot)
                check(publicationAuthority.isRootActive(exactToken) &&
                      publicationRegistry.root(for: published.generation) === root,
                      "authority and registry publish the same generation and exact descriptor object")
                let exactOperationID = UUID().uuidString.lowercased()
                let exactDescriptorPlan = MountedVolumePublicationEffectPlan(
                    operationID: exactOperationID,
                    intentFingerprint: "root-publication-exact-descriptor",
                    root: exactToken,
                    planFingerprint: "root-publication-exact-descriptor-\(exactOperationID)"
                )
                check(publicationAuthority.prepare(
                    CanonicalCommitEffect(plan: exactDescriptorPlan),
                    authorization: CanonicalOperationAuthorization()
                ), "exact published generation/descriptor pair can prepare a typed operation")
                check(!publicationAuthority.isRootActive(substitutedToken),
                      "a same-fingerprint replacement descriptor cannot inherit the published generation")
            } else {
                check(false, "published generation is available after the barrier")
            }
        } else {
            publicationGate.release.signal()
            _ = waitForRegistrySemaphore(publicationFinished, timeout: .now() + 2)
            check(false, "deterministic publication barrier is reached")
        }

        // simulate materialization failure after an atomic
        // authority transition. The old root stays retired and the newly
        // admitted descriptor remains inaccessible through the registry.
        let failureAuthority = CanonicalCommitAuthority()
        let failureGate = MountedVolumeRegistryPublicationGateFixture(outcomes: [true, false])
        let failureRegistry = MountedVolumeRegistry(authority: failureAuthority, publicationGate: failureGate)
        check(failureRegistry.reconcile(with: [candidate]),
              "initial generation is admitted and materialized")
        let oldFailureSnapshot = failureRegistry.activeSnapshots().first
        let replacementIdentity = MountedVolumeIdentity(
            volumeUUID: "synthetic-volume-uuid-replacement",
            foundationIdentifier: identity.foundationIdentifier,
            mediaUUID: identity.mediaUUID,
            bsdName: identity.bsdName,
            filesystemType: identity.filesystemType,
            filesystemSourceFingerprint: identity.filesystemSourceFingerprint,
            filesystemID: identity.filesystemID,
            mountPath: identity.mountPath
        )
        let failedPublicationCandidate = MountedVolumeCandidate(
            identity: replacementIdentity, isBrowsable: true, isLocal: true,
            isRemovable: false, isEjectable: false, isReadOnly: false,
            isEncrypted: false, root: replacementRoot
        )
        check(!failureRegistry.reconcile(with: [failedPublicationCandidate]),
              "injected materialization failure is reported after authority transition")
        let failureTransitions = failureGate.snapshot()
        if let oldFailureSnapshot,
           let newToken = failureTransitions.admissions.last?.first {
            let oldToken = CommitRootToken(id: oldFailureSnapshot.generation.uuidString, descriptor: root)
            let newGeneration = UUID(uuidString: newToken.id)
            check(!failureAuthority.isRootActive(oldToken),
                  "old root remains denied after materialization failure")
            check(failureAuthority.isRootActive(newToken),
                  "authority transition is not rolled back after materialization failure")
            check(failureRegistry.activeSnapshots().isEmpty &&
                  failureRegistry.root(for: newGeneration ?? UUID()) == nil,
                  "new root remains unusable because no descriptor generation was published")
            check(failureRegistry.snapshot(for: oldFailureSnapshot.generation)?.lifecycle == .retired,
                  "old registry entry is materialized as retired rather than left active")
            let substitutedRecoveryRoot = try ReadOnlyDescriptorRoot.openRoot(at: replacementRootURL.path)
            let substitutedRecoveryCandidate = MountedVolumeCandidate(
                identity: replacementIdentity, isBrowsable: true, isLocal: true,
                isRemovable: false, isEjectable: false, isReadOnly: false,
                isEncrypted: false, root: substitutedRecoveryRoot
            )
            check(!failureRegistry.reconcile(with: [substitutedRecoveryCandidate]) &&
                  failureRegistry.activeSnapshots().isEmpty,
                  "a replacement descriptor cannot recover the pending generation")
            check(failureRegistry.reconcile(with: [failedPublicationCandidate]),
                  "fresh inventory reconciles and publishes the exact pending authority-admitted descriptor")
            let recoveredSnapshot = failureRegistry.activeSnapshots().first
            check(recoveredSnapshot?.generation.uuidString == newToken.id &&
                  failureRegistry.root(for: newGeneration ?? UUID()) === replacementRoot &&
                  failureAuthority.isRootActive(newToken),
                  "recovery exposes only the original staged generation/descriptor pair")
        } else {
            check(false, "failed publication captures the authority-admitted generation")
        }

        // when the authority rejects a staged retire/admit
        // transition, registry entries are not partially retired or admitted.
        let rejectedAuthority = CanonicalCommitAuthority()
        let rejectedRegistry = MountedVolumeRegistry(authority: rejectedAuthority)
        check(rejectedRegistry.reconcile(with: [candidate]),
              "initial registry generation is materialized")
        let rejectedPrior = rejectedRegistry.allSnapshots().first
        let rejectedRevision = rejectedRegistry.currentRevision()
        if let rejectedPrior {
            check(rejectedAuthority.applyRootTransition(
                retiring: [rejectedPrior.generation.uuidString], admitting: []
            ), "authority-side retirement wins before the staged registry refresh")
            check(!rejectedRegistry.reconcile(with: [failedPublicationCandidate]),
                  "stale staged retire/admit transition is rejected by the authority")
            let afterRejectedTransition = rejectedRegistry.allSnapshots()
            check(afterRejectedTransition.count == 1 &&
                  afterRejectedTransition.first?.generation == rejectedPrior.generation &&
                  afterRejectedTransition.first?.lifecycle == .active &&
                  afterRejectedTransition.first?.identity == rejectedPrior.identity &&
                  afterRejectedTransition.first?.observedAt == rejectedPrior.observedAt,
                  "rejected authority transition leaves registry entries logically unchanged")
            check(rejectedRegistry.currentRevision() == rejectedRevision &&
                  rejectedRegistry.activeSnapshots().isEmpty &&
                  rejectedRegistry.root(for: rejectedPrior.generation) == nil,
                  "no partial admission is visible and registry fails closed after authority desynchronization")
        } else {
            check(false, "prior registry snapshot is available for rejection fixture")
        }

        // two staged inventories based on the same registry
        // revision cannot both publish. The stale delta is rejected without
        // mutating state, then the caller rebuilds against the new revision.
        let revisionAuthority = CanonicalCommitAuthority()
        let revisionRegistry = MountedVolumeRegistry(authority: revisionAuthority)
        let baseRevision = revisionRegistry.currentRevision()
        check(baseRevision == 0, "new registry exposes its initial revision")
        check(revisionRegistry.reconcile(with: [candidate], expectedRevision: baseRevision),
              "first staged inventory publishes against its captured revision")
        let committedRevision = revisionRegistry.currentRevision()
        let firstRevisionSnapshot = revisionRegistry.activeSnapshots().first
        check(committedRevision == baseRevision + 1 && firstRevisionSnapshot != nil,
              "successful publication advances the registry revision exactly once")
        let staleRevisionIdentity = MountedVolumeIdentity(
            volumeUUID: "synthetic-volume-uuid-stale-delta",
            foundationIdentifier: identity.foundationIdentifier,
            mediaUUID: identity.mediaUUID,
            bsdName: identity.bsdName,
            filesystemType: identity.filesystemType,
            filesystemSourceFingerprint: identity.filesystemSourceFingerprint,
            filesystemID: identity.filesystemID,
            mountPath: identity.mountPath
        )
        let staleRevisionCandidate = MountedVolumeCandidate(
            identity: staleRevisionIdentity, isBrowsable: true, isLocal: true,
            isRemovable: false, isEjectable: false, isReadOnly: false,
            isEncrypted: false, root: replacementRoot
        )
        check(!revisionRegistry.reconcile(with: [staleRevisionCandidate], expectedRevision: baseRevision),
              "stale second inventory staged from the old revision is rejected")
        check(revisionRegistry.currentRevision() == committedRevision &&
              revisionRegistry.activeSnapshots().first?.generation == firstRevisionSnapshot?.generation &&
              revisionRegistry.root(for: firstRevisionSnapshot?.generation ?? UUID()) === root,
              "stale delta rejection leaves the first published generation and descriptor unchanged")
        check(revisionRegistry.reconcile(with: [staleRevisionCandidate], expectedRevision: committedRevision),
              "rebuilt inventory publishes against the latest registry revision")
        let rebuiltSnapshot = revisionRegistry.activeSnapshots().first
        check(rebuiltSnapshot?.identity.volumeUUID == staleRevisionIdentity.volumeUUID &&
              rebuiltSnapshot?.generation != firstRevisionSnapshot?.generation &&
              revisionRegistry.currentRevision() == committedRevision + 1,
              "rebased delta retires the old generation and publishes a fresh revision")

        let ordinaryChildURL = rootURL.appendingPathComponent("ordinary-content-change")
        defer { try? manager.removeItem(at: ordinaryChildURL) }
        try Data("synthetic content".utf8).write(to: ordinaryChildURL)
        let rootAfterOrdinaryChange = try ReadOnlyDescriptorRoot.openRoot(at: rootURL.path)
        check(MountedVolumeInventory.candidateRootIdentityMatches(pinnedRoot: root, currentRoot: rootAfterOrdinaryChange),
              "ordinary child content changes do not change the candidate root object identity")
        let mountRecord = MountedFilesystemRecord(
            path: "/Volumes/ShermanSt-Synthetic",
            source: "/dev/disk-synthetic",
            type: "apfs",
            filesystemID: MountedFilesystemID(first: 101, second: 202),
            isRootFilesystem: false,
            isDontBrowse: false
        )
        let matchingMountRecord = MountedFilesystemRecord(
            path: mountRecord.path,
            source: mountRecord.source,
            type: mountRecord.type,
            filesystemID: mountRecord.filesystemID,
            isRootFilesystem: false,
            isDontBrowse: false
        )
        let conflictingMountSource = MountedFilesystemRecord(
            path: mountRecord.path,
            source: "/dev/disk-other",
            type: mountRecord.type,
            filesystemID: mountRecord.filesystemID,
            isRootFilesystem: false,
            isDontBrowse: false
        )
        let conflictingMountID = MountedFilesystemRecord(
            path: mountRecord.path,
            source: mountRecord.source,
            type: mountRecord.type,
            filesystemID: MountedFilesystemID(first: 303, second: 404),
            isRootFilesystem: false,
            isDontBrowse: false
        )
        check(MountedVolumeInventory.duplicateMountRecordsAreConsistent([mountRecord, matchingMountRecord]),
              "identical getfsstat records for one mount path are consistent")
        check(ReadOnlyDescriptorRoot.mountedFilesystemMetadataMatches(
            actualFilesystemID: mountRecord.filesystemID,
            actualMountPath: mountRecord.path,
            actualSource: mountRecord.source,
            actualFilesystemType: mountRecord.type,
            expectedFilesystemID: mountRecord.filesystemID,
            expectedMountPath: mountRecord.path,
            expectedSource: mountRecord.source,
            expectedFilesystemType: mountRecord.type
        ), "descriptor mount metadata accepts a complete exact filesystem match")
        check(!ReadOnlyDescriptorRoot.mountedFilesystemMetadataMatches(
            actualFilesystemID: mountRecord.filesystemID,
            actualMountPath: mountRecord.path,
            actualSource: mountRecord.source,
            actualFilesystemType: "hfs",
            expectedFilesystemID: mountRecord.filesystemID,
            expectedMountPath: mountRecord.path,
            expectedSource: mountRecord.source,
            expectedFilesystemType: mountRecord.type
        ), "descriptor mount metadata rejects a filesystem-type mismatch despite matching path, source, and fsid")
        check(!ReadOnlyDescriptorRoot.mountedFilesystemMetadataMatches(
            actualFilesystemID: mountRecord.filesystemID,
            actualMountPath: mountRecord.path,
            actualSource: mountRecord.source,
            actualFilesystemType: mountRecord.type,
            expectedFilesystemID: MountedFilesystemID(first: 9, second: 9),
            expectedMountPath: mountRecord.path,
            expectedSource: mountRecord.source,
            expectedFilesystemType: mountRecord.type
        ), "descriptor mount metadata rejects a filesystem-ID mismatch")
        check(!MountedVolumeInventory.duplicateMountRecordsAreConsistent([mountRecord, conflictingMountSource]),
              "conflicting getfsstat sources for one mount path make inventory ambiguous")
        check(!MountedVolumeInventory.duplicateMountRecordsAreConsistent([conflictingMountID, mountRecord]),
              "conflicting getfsstat filesystem IDs for one mount path make inventory ambiguous independent of order")
        let rootMountRecord = MountedFilesystemRecord(
            path: "/",
            source: "/dev/root-synthetic",
            type: "apfs",
            filesystemID: MountedFilesystemID(first: 1, second: 2),
            isRootFilesystem: true,
            isDontBrowse: false
        )
        check(MountedVolumeInventory.rootFilesystemID(in: [rootMountRecord, mountRecord]) == rootMountRecord.filesystemID,
              "inventory derives the root filesystem identity from the explicit root mount record")
        check(MountedVolumeInventory.rootFilesystemID(in: [mountRecord]) == nil,
              "inventory without an explicit root mount record is inconclusive")
        check(MountedVolumeInventory.rootFilesystemID(in: [rootMountRecord, MountedFilesystemRecord(
            path: "/",
            source: "/dev/root-other",
            type: "apfs",
            filesystemID: MountedFilesystemID(first: 3, second: 4),
            isRootFilesystem: true,
            isDontBrowse: false
        )]) == nil, "conflicting root mount records prevent root filesystem classification")
        check(MountedVolumeInventory.validatedMountRecord(at: mountRecord.path, in: [mountRecord, matchingMountRecord])?.source == mountRecord.source,
              "final mount revalidation accepts consistent duplicate records")
        check({
            if case .matching = MountedVolumeInventory.finalMountObservation(
                initial: mountRecord,
                finalMounts: [rootMountRecord, matchingMountRecord]
            ) { return true }
            return false
        }(), "final mount observation accepts an unchanged path, source, type, and filesystem ID")
        check({
            if case .excluded(.finalPathAbsent) = MountedVolumeInventory.finalMountObservation(
                initial: mountRecord,
                finalMounts: [rootMountRecord]
            ) { return true }
            return false
        }(), "final mount observation excludes a path positively absent from the complete newer mount table")
        check({
            if case .inconclusive(.finalMountIdentityChanged) = MountedVolumeInventory.finalMountObservation(
                initial: mountRecord,
                finalMounts: [rootMountRecord, conflictingMountID]
            ) { return true }
            return false
        }(), "final mount observation treats a different filesystem ID at the same path as inconclusive replacement")
        let finalDontBrowseRecord = MountedFilesystemRecord(
            path: mountRecord.path,
            source: mountRecord.source,
            type: mountRecord.type,
            filesystemID: mountRecord.filesystemID,
            isRootFilesystem: false,
            isDontBrowse: true
        )
        check({
            if case .excluded(.finalMountBecameIneligible) = MountedVolumeInventory.finalMountObservation(
                initial: mountRecord,
                finalMounts: [rootMountRecord, finalDontBrowseRecord]
            ) { return true }
            return false
        }(), "final mount observation excludes a mount that became explicitly MNT_DONTBROWSE")
        let sharedRootMountRecord = MountedFilesystemRecord(
            path: "/",
            source: "/dev/root-synthetic",
            type: "apfs",
            filesystemID: mountRecord.filesystemID,
            isRootFilesystem: true,
            isDontBrowse: false
        )
        check({
            if case .excluded(.finalMountBecameIneligible) = MountedVolumeInventory.finalMountObservation(
                initial: mountRecord,
                finalMounts: [sharedRootMountRecord, mountRecord]
            ) { return true }
            return false
        }(), "final mount observation excludes a candidate that now shares the root filesystem ID")
        check({
            if case .inconclusive(.finalRootRecordUnavailable) = MountedVolumeInventory.finalMountObservation(
                initial: mountRecord,
                finalMounts: [matchingMountRecord]
            ) { return true }
            return false
        }(), "final mount observation remains inconclusive when the root filesystem record is missing")
        check(MountedVolumeInventory.validatedMountRecord(at: mountRecord.path, in: [mountRecord, conflictingMountSource]) == nil,
              "final mount revalidation rejects conflicting duplicate sources")
        check(MountedVolumeInventory.validatedMountRecord(at: mountRecord.path, in: [conflictingMountID, mountRecord]) == nil,
              "final mount revalidation rejects conflicting duplicate IDs independent of order")
        check(MountedVolumeInventory.validatedNonRootMountRecord(
            at: mountRecord.path,
            filesystemID: mountRecord.filesystemID,
            in: [rootMountRecord, mountRecord]
        )?.path == mountRecord.path,
              "final mount revalidation accepts a candidate distinct from the explicit root filesystem")
        check(MountedVolumeInventory.validatedNonRootMountRecord(
            at: mountRecord.path,
            filesystemID: mountRecord.filesystemID,
            in: [mountRecord]
        ) == nil, "final mount revalidation rejects snapshots missing the explicit root record")
        check(MountedVolumeInventory.validatedNonRootMountRecord(
            at: mountRecord.path,
            filesystemID: rootMountRecord.filesystemID,
            in: [rootMountRecord, mountRecord]
        ) == nil, "final mount revalidation rejects a candidate that shares the root filesystem ID")
        check(MountedVolumeInventory.validatedNonRootMountRecord(
            at: mountRecord.path,
            filesystemID: MountedFilesystemID(first: 505, second: 606),
            in: [rootMountRecord, mountRecord]
        ) == nil, "final mount revalidation rejects a candidate whose filesystem ID changed")
        let duplicateRoot = try ReadOnlyDescriptorRoot.openRoot(at: rootURL.path)
        let matchingDuplicate = MountedVolumeCandidate(
            identity: identity,
            isBrowsable: true,
            isLocal: true,
            isRemovable: false,
            isEjectable: false,
            isReadOnly: false,
            isEncrypted: false,
            root: duplicateRoot
        )
        let conflictingDuplicate = MountedVolumeCandidate(
            identity: identity,
            isBrowsable: true,
            isLocal: true,
            isRemovable: false,
            isEjectable: false,
            isReadOnly: true,
            isEncrypted: false,
            root: root
        )
        check(MountedVolumeInventory.duplicateIdentitiesAreConsistent([candidate, matchingDuplicate]),
              "duplicate identity records for the same root object and properties are consistent")
        check(!MountedVolumeInventory.duplicateIdentitiesAreConsistent([candidate, conflictingDuplicate]),
              "duplicate identity records with conflicting read-only properties make inventory ambiguous")
        let alternateRootURL = rootURL.appendingPathComponent("alternate-root", isDirectory: true)
        try manager.createDirectory(at: alternateRootURL, withIntermediateDirectories: false)
        let alternateRoot = try ReadOnlyDescriptorRoot.openRoot(at: alternateRootURL.path)
        let conflictingRootDuplicate = MountedVolumeCandidate(
            identity: identity,
            isBrowsable: true,
            isLocal: true,
            isRemovable: false,
            isEjectable: false,
            isReadOnly: false,
            isEncrypted: false,
            root: alternateRoot
        )
        check(!MountedVolumeInventory.duplicateIdentitiesAreConsistent([candidate, conflictingRootDuplicate]),
              "duplicate identity records pinned to different root objects make inventory ambiguous")
        let conflictingPathIdentity = MountedVolumeIdentity(
            volumeUUID: "different-volume-uuid",
            foundationIdentifier: identity.foundationIdentifier,
            mediaUUID: identity.mediaUUID,
            bsdName: identity.bsdName,
            filesystemType: identity.filesystemType,
            filesystemSourceFingerprint: identity.filesystemSourceFingerprint,
            filesystemID: identity.filesystemID,
            mountPath: identity.mountPath
        )
        let conflictingPathCandidate = MountedVolumeCandidate(
            identity: conflictingPathIdentity,
            isBrowsable: true,
            isLocal: true,
            isRemovable: false,
            isEjectable: false,
            isReadOnly: false,
            isEncrypted: false,
            root: root
        )
        check(!MountedVolumeInventory.duplicateIdentitiesAreConsistent([candidate, conflictingPathCandidate]),
              "different volume identities claiming one mount path make inventory ambiguous")
        let ambiguousRegistry = MountedVolumeRegistry()
        ambiguousRegistry.reconcile(with: [candidate])
        let ambiguousPriorGeneration = ambiguousRegistry.activeSnapshots().first?.generation
        let ambiguousInventory: [MountedVolumeCandidate]? =
            MountedVolumeInventory.duplicateIdentitiesAreConsistent([candidate, conflictingPathCandidate])
                ? [candidate, conflictingPathCandidate] : nil
        ambiguousRegistry.reconcile(with: ambiguousInventory)
        check(ambiguousPriorGeneration.flatMap { ambiguousRegistry.snapshot(for: $0)?.lifecycle } == .active &&
              ambiguousPriorGeneration.map { ambiguousRegistry.root(for: $0) != nil } == true,
              "ambiguous duplicate inventory preserves the last validated generation and descriptor")
        func candidateForPath(
            _ path: String,
            isLocal: Bool? = true,
            isRemovable: Bool? = false
        ) -> MountedVolumeCandidate {
            let pathIdentity = MountedVolumeIdentity(
                volumeUUID: identity.volumeUUID,
                foundationIdentifier: identity.foundationIdentifier,
                mediaUUID: identity.mediaUUID,
                bsdName: identity.bsdName,
                filesystemType: identity.filesystemType,
                filesystemSourceFingerprint: identity.filesystemSourceFingerprint,
                filesystemID: identity.filesystemID,
                mountPath: path
            )
            return MountedVolumeCandidate(
                identity: pathIdentity,
                isBrowsable: true,
                isLocal: isLocal,
                isRemovable: isRemovable,
                isEjectable: false,
                isReadOnly: false,
                root: root
            )
        }

        check(MountedVolumeInventory.passesInitialMountFilters(path: "/Volumes/ShermanSt-Synthetic"),
              "canonical direct-child mount proceeds to final eligibility validation")
        check(MountedVolumeInventory.passesInitialMountFilters(path: "/Volumes/ShermanSt-RootFlag"),
              "initial MNT_ROOTFS flag is deferred to final mount-table disposition")
        check(MountedVolumeInventory.passesInitialMountFilters(path: "/Volumes/ShermanSt-RootIdentity"),
              "initial shared root filesystem identity is deferred to final mount-table disposition")
        check(MountedVolumeInventory.passesInitialMountFilters(path: "/Volumes/ShermanSt-Hidden"),
              "initial MNT_DONTBROWSE flag is deferred to final mount-table disposition")

        check(MountedVolumeInventory.inventoryBufferIsComplete(returnedCount: 7, capacity: 8),
              "getfsstat buffer with spare capacity is a complete inventory")
        check(!MountedVolumeInventory.inventoryBufferIsComplete(returnedCount: 8, capacity: 8),
              "getfsstat buffer filled exactly to capacity is treated as potentially truncated")
        check(MountedVolumeInventory.inventoryBufferIsComplete(returnedCount: 0, capacity: 8),
              "successful empty getfsstat inventory is complete when buffer has capacity")
        check(!MountedVolumeInventory.inventoryBufferIsComplete(returnedCount: -1, capacity: 8),
              "failed getfsstat result is never considered complete")
        check(!MountedVolumeInventory.inventoryBufferIsComplete(returnedCount: 9, capacity: 8),
              "impossible getfsstat count beyond buffer capacity is never considered complete")

        check(MountedVolumeInventory.volumeUUIDsAreConsistent(
            diskArbitrationUUID: "volume-a",
            foundationUUID: "volume-a",
            descriptorUUID: "volume-a"
        ), "matching Disk Arbitration, Foundation, and descriptor UUIDs are accepted")
        check(MountedVolumeInventory.volumeUUIDsAreConsistent(
            diskArbitrationUUID: "volume-a",
            foundationUUID: nil,
            descriptorUUID: "volume-a"
        ), "matching Disk Arbitration and descriptor UUIDs are accepted without Foundation UUID")
        check(MountedVolumeInventory.volumeUUIDsAreConsistent(
            diskArbitrationUUID: nil,
            foundationUUID: "volume-a",
            descriptorUUID: "volume-a"
        ), "matching Foundation and descriptor UUIDs are accepted without Disk Arbitration UUID")
        check(!MountedVolumeInventory.volumeUUIDsAreConsistent(
            diskArbitrationUUID: "volume-a",
            foundationUUID: nil,
            descriptorUUID: "volume-b"
        ), "Disk Arbitration and descriptor UUID mismatch is rejected")
        check(!MountedVolumeInventory.volumeUUIDsAreConsistent(
            diskArbitrationUUID: nil,
            foundationUUID: "volume-a",
            descriptorUUID: "volume-b"
        ), "Foundation and descriptor UUID mismatch is rejected")
        check(!MountedVolumeInventory.volumeUUIDsAreConsistent(
            diskArbitrationUUID: "volume-a",
            foundationUUID: nil,
            descriptorUUID: nil
        ), "missing descriptor UUID cannot satisfy a Disk Arbitration UUID")
        check(!MountedVolumeInventory.volumeUUIDsAreConsistent(
            diskArbitrationUUID: nil,
            foundationUUID: "volume-a",
            descriptorUUID: nil
        ), "missing descriptor UUID cannot satisfy a Foundation UUID")
        check(!MountedVolumeInventory.volumeUUIDsAreConsistent(
            diskArbitrationUUID: "volume-a",
            foundationUUID: "volume-b",
            descriptorUUID: "volume-a"
        ), "conflicting Disk Arbitration and Foundation UUIDs are rejected")
        check(MountedVolumeInventory.volumeUUIDsAreConsistent(
            diskArbitrationUUID: nil,
            foundationUUID: nil,
            descriptorUUID: nil
        ), "missing supplemental UUID observations do not conflict, but candidate admission separately requires a descriptor volume UUID")

        check(MountedVolumeInventory.normalizedDiskArbitrationMountPath(
            URL(string: "file:///Volumes/ShermanSt/../ShermanSt-Test")
        ) == "/Volumes/ShermanSt-Test",
              "Disk Arbitration mount paths are standardized before lifecycle identity matching")
        check(MountedVolumeInventory.normalizedDiskArbitrationMountPath(nil) == nil,
              "missing Disk Arbitration mount path remains unavailable rather than fabricated")
        let normalizedPair = MountedVolumeIdentity(
            volumeUUID: identity.volumeUUID?.uppercased(),
            foundationIdentifier: "changed-secondary-id",
            mediaUUID: "changed-media-id",
            bsdName: "changed-bsd-name",
            filesystemType: "changed-fstype",
            filesystemSourceFingerprint: "changed-source",
            filesystemID: "changed-fsid",
            mountPath: identity.mountPath
        )
        check(identity.recognizesSameMountedVolume(as: normalizedPair),
              "path-plus-UUID recognition normalizes UUID case and ignores secondary metadata")
        let changedPathPair = MountedVolumeIdentity(
            volumeUUID: identity.volumeUUID,
            foundationIdentifier: nil,
            mediaUUID: nil,
            bsdName: nil,
            filesystemType: identity.filesystemType,
            filesystemSourceFingerprint: identity.filesystemSourceFingerprint,
            filesystemID: identity.filesystemID,
            mountPath: identity.mountPath + "-renamed"
        )
        check(!identity.recognizesSameMountedVolume(as: changedPathPair),
              "changed mount path is a new mounted-volume identity")
        let changedUUIDPair = MountedVolumeIdentity(
            volumeUUID: "different-volume-uuid",
            foundationIdentifier: identity.foundationIdentifier,
            mediaUUID: identity.mediaUUID,
            bsdName: identity.bsdName,
            filesystemType: identity.filesystemType,
            filesystemSourceFingerprint: identity.filesystemSourceFingerprint,
            filesystemID: identity.filesystemID,
            mountPath: identity.mountPath
        )
        check(!identity.recognizesSameMountedVolume(as: changedUUIDPair),
              "changed volume UUID is a new mounted-volume identity")
        let foundationOnlyIdentity = MountedVolumeIdentity(
            volumeUUID: nil,
            foundationIdentifier: "stable-foundation-volume-id",
            mediaUUID: nil,
            bsdName: identity.bsdName,
            filesystemType: identity.filesystemType,
            filesystemSourceFingerprint: identity.filesystemSourceFingerprint,
            filesystemID: identity.filesystemID,
            mountPath: identity.mountPath
        )
        check(!identity.recognizesSameMountedVolume(as: foundationOnlyIdentity),
              "missing volume UUID cannot match an established mounted-volume identity")
        check(foundationOnlyIdentity.recognitionKey == nil,
              "Foundation identifier alone cannot replace the required path-plus-volume-UUID recognition pair")
        check(!MountedVolumeCandidate(
            identity: foundationOnlyIdentity,
            isBrowsable: true,
            isLocal: true,
            isRemovable: false,
            isEjectable: false,
            isReadOnly: false,
            root: root
        ).isEligible, "candidate without a volume UUID is not admitted")

        registry.reconcile(with: [candidate])
        let first = registry.activeSnapshots().first
        check(first?.identity == identity, "eligible candidate admitted")
        check(first?.lifecycle == .active, "new mount generation active")
        check(first?.isEncrypted == false, "new snapshot preserves an explicit unencrypted-volume value")
        check(first.map { registry.root(for: $0.generation) != nil } == true, "active generation owns root descriptor")

        registry.reconcile(with: [candidate])
        let repeated = registry.activeSnapshots().first
        check(repeated?.generation == first?.generation, "unchanged inventory preserves generation")
        check(registry.activeSnapshots().count == 1, "reconciliation does not duplicate active entries")

        registry.reconcile(with: nil)
        let afterFailedInventory = registry.activeSnapshots().first
        check(afterFailedInventory?.generation == first?.generation &&
              afterFailedInventory?.lifecycle == .active,
              "failed inventory preserves the last validated active generation")
        check(afterFailedInventory.map { registry.root(for: $0.generation) != nil } == true,
              "failed inventory does not release the validated root descriptor")

        let refreshedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let refreshedProperties = MountedVolumeCandidate(
            identity: identity,
            isBrowsable: true,
            isLocal: false,
            isRemovable: true,
            isEjectable: true,
            isReadOnly: true,
            isEncrypted: true,
            root: root
        )
        registry.reconcile(with: [refreshedProperties], observedAt: refreshedAt)
        let refreshedSnapshot = registry.activeSnapshots().first
        check(refreshedSnapshot?.generation == first?.generation,
              "property-only inventory changes preserve the mounted generation")
        check(refreshedSnapshot?.isNetwork == true &&
              refreshedSnapshot?.isRemovable == true &&
              refreshedSnapshot?.isEjectable == true &&
              refreshedSnapshot?.isReadOnly == true &&
              refreshedSnapshot?.isEncrypted == true,
              "same-identity reconciliation refreshes volume eligibility, access, and encryption properties")
        check(refreshedSnapshot?.observedAt == refreshedAt,
              "same-identity reconciliation advances snapshot observation time")

        let writableProperties = MountedVolumeCandidate(
            identity: identity,
            isBrowsable: true,
            isLocal: false,
            isRemovable: true,
            isEjectable: true,
            isReadOnly: false,
            isEncrypted: true,
            root: root
        )
        registry.reconcile(with: [writableProperties], observedAt: refreshedAt.addingTimeInterval(1))
        let writableSnapshot = registry.activeSnapshots().first
        check(writableSnapshot?.generation == first?.generation,
              "read-only property reversal preserves the same mounted generation")
        check(writableSnapshot?.isReadOnly == false,
              "fresh same-identity inventory clears stale read-only state when the volume becomes writable")

        let unknownProperties = MountedVolumeCandidate(
            identity: identity,
            isBrowsable: true,
            isLocal: false,
            isRemovable: true,
            isEjectable: true,
            isReadOnly: nil,
            isEncrypted: nil,
            root: root
        )
        registry.reconcile(with: [unknownProperties], observedAt: refreshedAt.addingTimeInterval(2))
        let unknownSnapshot = registry.activeSnapshots().first
        check(unknownSnapshot?.generation == first?.generation,
              "unknown access and encryption metadata preserve the same mounted generation")
        check(unknownSnapshot?.isReadOnly == nil && unknownSnapshot?.isEncrypted == nil,
              "fresh unknown metadata clears stale read-only and encryption values instead of retaining them")

        registry.noteDisappearance(bsdName: identity.bsdName, mountPath: identity.mountPath)
        check(first.flatMap { registry.snapshot(for: $0.generation)?.lifecycle } == .active,
              "incomplete disappearance hint cannot retire a UUID-identified generation")
        registry.noteDisappearance(volumeUUID: identity.volumeUUID, bsdName: identity.bsdName, mountPath: identity.mountPath)
        check(first.flatMap { registry.snapshot(for: $0.generation)?.lifecycle } == .retired, "strongly identified disappearance retires generation")
        check(first.map { registry.root(for: $0.generation) == nil } == true, "retirement releases root descriptor")
        check(registry.activeSnapshots().isEmpty &&
              first.flatMap { registry.snapshot(for: $0.generation)?.isEncrypted } == nil,
              "retired generation is inactive and preserves its last observed unknown encryption metadata")

        registry.reconcile(with: [candidate, candidate])
        let replacement = registry.activeSnapshots().first
        check(replacement?.generation != first?.generation, "reappearance receives fresh generation")
        check(replacement?.lifecycle == .active, "reappeared mount admitted only as new active generation")
        check(registry.activeSnapshots().count == 1, "duplicate inventory records do not duplicate generations")

        registry.noteDisappearance(volumeUUID: "unrelated-volume")
        check(replacement.map { registry.snapshot(for: $0.generation)?.lifecycle == .active } == true, "unrelated disappearance does not retire generation")

        let changedIdentity = MountedVolumeIdentity(
            volumeUUID: "replacement-volume-uuid",
            foundationIdentifier: nil,
            mediaUUID: "replacement-media-uuid",
            bsdName: "disk-replacement",
            filesystemType: "apfs",
            filesystemSourceFingerprint: "replacement-source-fingerprint",
            filesystemID: "101:202",
            mountPath: identity.mountPath
        )
        let changedCandidate = MountedVolumeCandidate(
            identity: changedIdentity,
            isBrowsable: true,
            isLocal: true,
            isRemovable: false,
            isEjectable: false,
            isReadOnly: false,
            root: root
        )
        registry.reconcile(with: [changedCandidate])
        let samePathReplacement = registry.activeSnapshots().first
        check(samePathReplacement?.identity == changedIdentity, "same-path replacement adopts fresh volume identity")
        check(samePathReplacement?.generation != replacement?.generation, "same-path replacement receives new generation")
        check(replacement.flatMap { registry.snapshot(for: $0.generation)?.lifecycle } == .retired, "old same-path generation is retired")

        let sourceRegistry = MountedVolumeRegistry()
        let networkIdentity = MountedVolumeIdentity(
            volumeUUID: "network-volume-uuid",
            foundationIdentifier: nil,
            mediaUUID: "network-media-uuid",
            bsdName: "disk-network",
            filesystemType: "smbfs",
            filesystemSourceFingerprint: "server-a/share",
            filesystemID: "707:808",
            mountPath: "/Volumes/NetworkShare"
        )
        let networkCandidate = MountedVolumeCandidate(
            identity: networkIdentity,
            isBrowsable: true,
            isLocal: false,
            isRemovable: false,
            isEjectable: false,
            isReadOnly: false,
            root: root
        )
        sourceRegistry.reconcile(with: [networkCandidate])
        let firstNetworkGeneration = sourceRegistry.activeSnapshots().first
        let changedSourceIdentity = MountedVolumeIdentity(
            volumeUUID: networkIdentity.volumeUUID,
            foundationIdentifier: networkIdentity.foundationIdentifier,
            mediaUUID: networkIdentity.mediaUUID,
            bsdName: networkIdentity.bsdName,
            filesystemType: networkIdentity.filesystemType,
            filesystemSourceFingerprint: "server-b/share",
            filesystemID: networkIdentity.filesystemID,
            mountPath: networkIdentity.mountPath
        )
        let changedSourceCandidate = MountedVolumeCandidate(
            identity: changedSourceIdentity,
            isBrowsable: true,
            isLocal: false,
            isRemovable: false,
            isEjectable: false,
            isReadOnly: false,
            root: root
        )
        sourceRegistry.reconcile(with: [changedSourceCandidate])
        let changedSourceGeneration = sourceRegistry.activeSnapshots().first
        check(changedSourceGeneration?.identity == changedSourceIdentity,
              "network source fingerprint changes are reflected in mounted identity")
        check(changedSourceGeneration?.generation == firstNetworkGeneration?.generation,
              "unchanged mount path and volume UUID preserve the generation when secondary source metadata changes")
        check(firstNetworkGeneration.flatMap {
            sourceRegistry.snapshot(for: $0.generation)?.lifecycle
        } == .active, "secondary metadata changes do not retire a still-matching path-plus-UUID identity")

        let changedPathIdentity = MountedVolumeIdentity(
            volumeUUID: networkIdentity.volumeUUID,
            foundationIdentifier: networkIdentity.foundationIdentifier,
            mediaUUID: networkIdentity.mediaUUID,
            bsdName: networkIdentity.bsdName,
            filesystemType: networkIdentity.filesystemType,
            filesystemSourceFingerprint: changedSourceIdentity.filesystemSourceFingerprint,
            filesystemID: networkIdentity.filesystemID,
            mountPath: "/Volumes/NetworkShare-Renamed"
        )
        let changedPathCandidate = MountedVolumeCandidate(
            identity: changedPathIdentity,
            isBrowsable: true,
            isLocal: false,
            isRemovable: false,
            isEjectable: false,
            isReadOnly: false,
            root: root
        )
        sourceRegistry.reconcile(with: [changedPathCandidate])
        let changedPathGeneration = sourceRegistry.activeSnapshots().first
        check(changedPathGeneration?.generation != firstNetworkGeneration?.generation,
              "mount path change with the same volume UUID requires a fresh generation")
        check(firstNetworkGeneration.flatMap {
            sourceRegistry.snapshot(for: $0.generation)?.lifecycle
        } == .retired, "old mount-path generation is retired after path change")

        registry.noteDisappearance(volumeUUID: changedIdentity.volumeUUID, bsdName: changedIdentity.bsdName)
        check(samePathReplacement.flatMap { registry.snapshot(for: $0.generation)?.lifecycle } == .retired, "UUID-correlated BSD-name disappearance retires matching generation")
        check(samePathReplacement.map { registry.root(for: $0.generation) == nil } == true, "BSD-name retirement releases root descriptor")
        registry.reconcile(with: [changedCandidate])
        let reappearedAgain = registry.activeSnapshots().first
        check(reappearedAgain?.generation != samePathReplacement?.generation, "same identity after disappearance gets a new generation")

        let nonBrowsable = MountedVolumeCandidate(
            identity: changedIdentity,
            isBrowsable: false,
            isLocal: true,
            isRemovable: false,
            isEjectable: false,
            isReadOnly: false,
            root: root
        )
        registry.reconcile(with: [nonBrowsable])
        check(registry.activeSnapshots().isEmpty, "non-browsable candidate is not admitted")
        check(reappearedAgain.flatMap { registry.snapshot(for: $0.generation)?.lifecycle } == .retired, "eligibility loss retires prior generation")

        let ambiguousIdentity = MountedVolumeIdentity(
            volumeUUID: nil,
            foundationIdentifier: nil,
            mediaUUID: nil,
            bsdName: "disk-unknown",
            filesystemType: "apfs",
            filesystemSourceFingerprint: "unknown-source-fingerprint",
            filesystemID: "303:404",
            mountPath: "/Volumes/ShermanSt-Ambiguous"
        )
        let ambiguous = MountedVolumeCandidate(
            identity: ambiguousIdentity,
            isBrowsable: true,
            isLocal: true,
            isRemovable: false,
            isEjectable: false,
            isReadOnly: false,
            root: root
        )
        registry.reconcile(with: [ambiguous])
        check(registry.activeSnapshots().isEmpty, "candidate without volume identity is rejected")

        let outsideIdentity = MountedVolumeIdentity(
            volumeUUID: "outside-volume",
            foundationIdentifier: nil,
            mediaUUID: nil,
            bsdName: "disk-outside",
            filesystemType: "apfs",
            filesystemSourceFingerprint: "outside-source-fingerprint",
            filesystemID: "505:606",
            mountPath: "/Users/example"
        )
        let outside = MountedVolumeCandidate(
            identity: outsideIdentity,
            isBrowsable: true,
            isLocal: true,
            isRemovable: false,
            isEjectable: false,
            isReadOnly: false,
            root: root
        )
        registry.reconcile(with: [outside])
        check(registry.activeSnapshots().isEmpty, "non-volume-root path is rejected")

        let nestedPathIdentity = MountedVolumeIdentity(
            volumeUUID: "nested-path-volume",
            foundationIdentifier: nil,
            mediaUUID: nil,
            bsdName: "disk-nested",
            filesystemType: "apfs",
            filesystemSourceFingerprint: "nested-source-fingerprint",
            filesystemID: "707:808",
            mountPath: "/Volumes/Parent/Child"
        )
        let nestedPath = MountedVolumeCandidate(
            identity: nestedPathIdentity,
            isBrowsable: true,
            isLocal: true,
            isRemovable: false,
            isEjectable: false,
            isReadOnly: false,
            root: root
        )
        registry.reconcile(with: [nestedPath])
        check(registry.activeSnapshots().isEmpty, "nested mount path is not accepted as a direct volume root")
        check(!candidateForPath("/Volumes//ShermanSt-Synthetic").isEligible, "repeated path separators are rejected")
        check(!candidateForPath("/Volumes/ShermanSt-Synthetic/").isEligible, "trailing path separator is rejected")
        check(!candidateForPath("/Volumes/").isEligible, "empty direct-child mount name is rejected")
        check(!MountedVolumeInventory.isCanonicalDirectVolumePath(
            "/VolumesElse/ShermanSt-Fake"
        ), "sibling path prefix cannot impersonate the /Volumes discovery directory")
        check(!MountedVolumeInventory.isCanonicalDirectVolumePath(
            "Volumes/ShermanSt-Relative"
        ), "relative mount path is rejected")
        check(!MountedVolumeInventory.isCanonicalDirectVolumePath(
            "/Volumes/."
        ), "dot mount component is rejected")
        check(!MountedVolumeInventory.isCanonicalDirectVolumePath(
            "/Volumes/.."
        ), "dot-dot mount component is rejected")
        check(!MountedVolumeInventory.isCanonicalDirectVolumePath(
            "/Volumes/Bad\u{0000}Name"
        ), "NUL-containing mount path is rejected")
        check(!MountedVolumeInventory.isCanonicalDirectVolumePath(
            "/Volumes/Parent/Child"
        ), "nested mount path is not a direct discovery child")
        check(candidateForPath(
            "/Volumes/ShermanSt-Network",
            isLocal: false
        ).isEligible, "fully identified browsable network volume is not excluded solely for being non-local")
        check(candidateForPath(
            "/Volumes/ShermanSt-Removable",
            isRemovable: true
        ).isEligible, "fully identified browsable removable volume is not excluded solely for being removable")

        let volumesDirectoryIdentity = MountedVolumeIdentity(
            volumeUUID: "volumes-directory",
            foundationIdentifier: nil,
            mediaUUID: nil,
            bsdName: "disk-volumes",
            filesystemType: "apfs",
            filesystemSourceFingerprint: "volumes-source-fingerprint",
            filesystemID: "909:1001",
            mountPath: "/Volumes"
        )
        let volumesDirectory = MountedVolumeCandidate(
            identity: volumesDirectoryIdentity,
            isBrowsable: true,
            isLocal: true,
            isRemovable: false,
            isEjectable: false,
            isReadOnly: false,
            root: root
        )
        registry.reconcile(with: [volumesDirectory])
        check(registry.activeSnapshots().isEmpty, "discovery directory itself is never an allowed root")

        let eventAuthority = CanonicalCommitAuthority()
        let eventRegistry = MountedVolumeRegistry(authority: eventAuthority)
        let eventInventory = [candidate]
        eventRegistry.reconcile(with: eventInventory)
        let eventFirst = eventRegistry.activeSnapshots().first!
        let eventBridge = OperationRootLifecycleBridge(authority: eventAuthority)
        await eventBridge.synchronizeMountedRoots(
            eventRegistry.allSnapshots(),
            descriptorBackedGenerations: [eventFirst.generation]
        )
        let validatedHome = try HomeRootResolver(homeDirectoryURL: rootURL).resolve()
        let homeLaneRegistered = await eventBridge.registerHomeRoot(validatedHome)
        check(homeLaneRegistered, "lifecycle bridge registers validated home root independently")
        let homeLaneState = await eventBridge.laneSnapshot(for: validatedHome.key)?.state
        check(homeLaneState == .active, "home-root lane is active alongside mounted generation")
        let forgedHome = ValidatedOperationRoot(
            key: .home(identity: FileObjectIdentity(deviceNumber: 1, fileNumber: 999_999, creationTimeNanoseconds: 999_999)),
            descriptorRoot: root
        )
        check(!(await eventBridge.registerHomeRoot(forgedHome)),
              "lifecycle bridge rejects a home key that disagrees with descriptor identity")
        let preparedMountedRoot = await eventBridge.prepareMountedRoot(
            snapshot: eventFirst,
            descriptorRoot: root
        )
        check(preparedMountedRoot?.key == .mountedVolume(generation: eventFirst.generation),
              "active descriptor-backed mounted generation prepares an operation root context")
        let eventState = MountedVolumeRegistryCheckState(inventory: eventInventory)
        let router = MountedVolumeEventRouter(
            registry: eventRegistry,
            operationBridge: eventBridge
        ) { _ in
            let retired = await eventBridge.laneSnapshot(for: .mountedVolume(generation: eventFirst.generation))?.state == .retired
            let homeActive = await eventBridge.laneSnapshot(for: validatedHome.key)?.state == .active
            eventState.recordMainRefresh(retired: retired, homeActive: homeActive)
            eventRegistry.reconcile(with: eventState.inventorySnapshot())
            let activeGenerations = Set(eventRegistry.activeSnapshots().compactMap { snapshot in
                eventRegistry.root(for: snapshot.generation) == nil ? nil : snapshot.generation
            })
            await eventBridge.synchronizeMountedRoots(
                eventRegistry.allSnapshots(),
                descriptorBackedGenerations: activeGenerations
            )
            return true
        }
        await router.handle(.appeared)
        check(eventState.mainSnapshot().refreshCount == 1, "appearance event schedules fresh inventory")
        check(eventRegistry.activeSnapshots().first?.generation == eventFirst.generation, "duplicate appearance preserves unchanged generation")
        await router.handle(.descriptionChanged)
        check(eventState.mainSnapshot().refreshCount == 2, "description change schedules fresh inventory")
        check(eventRegistry.activeSnapshots().first?.generation == eventFirst.generation, "unchanged description refresh preserves generation")

        eventState.setInventory([])
        await router.handle(.disappeared(
            volumeUUID: identity.volumeUUID,
            bsdName: identity.bsdName,
            mountPath: identity.mountPath
        ))
        check(eventState.mainSnapshot().retired, "disappearance retires generation before inventory refresh")
        check(eventState.mainSnapshot().homeActive, "mounted disappearance leaves independently registered home lane active")
        check(eventRegistry.activeSnapshots().isEmpty, "disappearance plus empty inventory leaves no active root")
        check(eventRegistry.root(for: eventFirst.generation) == nil, "event-driven retirement releases descriptor")

        eventState.setInventory([candidate])
        await router.handle(.appeared)
        let eventReappeared = eventRegistry.activeSnapshots().first
        check(eventReappeared?.generation != eventFirst.generation, "appearance after disappearance receives fresh generation")
        let oldEventLaneState = await eventBridge.laneSnapshot(for: .mountedVolume(generation: eventFirst.generation))?.state
        let newEventLaneState = await eventBridge.laneSnapshot(for: .mountedVolume(generation: eventReappeared!.generation))?.state
        check(oldEventLaneState == .retired && newEventLaneState == .active,
              "same-identity reappearance receives a fresh scheduler lane without reviving the retired one")
        check(eventState.mainSnapshot().refreshCount == 4, "each Disk Arbitration event schedules one reconciliation")

        await router.handle(.descriptionChanged)
        check(eventRegistry.activeSnapshots().first?.generation == eventReappeared?.generation, "duplicate description event does not churn generation")

        eventState.setInventory([changedCandidate])
        await router.handle(.descriptionChanged)
        let eventReplacement = eventRegistry.activeSnapshots().first
        check(eventReplacement?.identity == changedIdentity, "description change reconciles same-path volume replacement")
        check(eventReplacement?.generation != eventReappeared?.generation, "same-path event replacement receives fresh generation")
        let reappearedLaneState = await eventBridge.laneSnapshot(for: .mountedVolume(generation: eventReappeared!.generation))?.state
        let replacementLaneState = await eventBridge.laneSnapshot(for: .mountedVolume(generation: eventReplacement!.generation))?.state
        check(reappearedLaneState == .retired && replacementLaneState == .active,
              "same-path replacement retires old scheduler lane and registers the new generation")

        let replacementGeneration = eventReplacement?.generation
        await router.handle(.disappeared(
            volumeUUID: nil,
            bsdName: changedIdentity.bsdName,
            mountPath: changedIdentity.mountPath
        ))
        check(eventRegistry.activeSnapshots().first?.generation == replacementGeneration,
              "incomplete disappearance hint cannot retire a UUID-identified replacement")

        await router.handle(.disappeared(
            volumeUUID: identity.volumeUUID,
            bsdName: changedIdentity.bsdName,
            mountPath: changedIdentity.mountPath
        ))
        check(eventRegistry.activeSnapshots().first?.generation == replacementGeneration,
              "stale UUID cannot retire a replacement that reuses its BSD name and mount path")

        await router.handle(.disappeared(
            volumeUUID: changedIdentity.volumeUUID,
            bsdName: identity.bsdName,
            mountPath: changedIdentity.mountPath
        ))
        check(eventRegistry.activeSnapshots().first?.generation == replacementGeneration,
              "stale BSD name cannot override a matching replacement UUID")

        await router.handle(.disappeared(
            volumeUUID: "unrelated-volume",
            bsdName: "disk-unrelated",
            mountPath: "/Volumes/Unrelated"
        ))
        check(eventRegistry.activeSnapshots().first?.generation == eventReplacement?.generation, "unrelated disappearance event preserves current generation")

        await router.handle(.disappeared(
            volumeUUID: identity.volumeUUID,
            bsdName: identity.bsdName,
            mountPath: identity.mountPath
        ))
        check(eventRegistry.activeSnapshots().first?.identity == changedIdentity, "late old-volume disappearance is reconciled against fresh replacement inventory")
        check(eventRegistry.activeSnapshots().first?.lifecycle == .active, "fresh inventory re-admits replacement after stale path event")

        eventState.setInventory([])
        eventRegistry.reconcile(with: [])
        await eventBridge.synchronizeMountedRoots(eventRegistry.allSnapshots(), descriptorBackedGenerations: [])
        check(eventRegistry.activeSnapshots().isEmpty, "fresh inventory detects lost disappearance notification")
        check(await eventBridge.laneSnapshot(for: .mountedVolume(generation: eventReplacement!.generation))?.state == .retired,
              "successful empty inventory retires the remaining mounted scheduler lane")
        let retiredReplacementSnapshot = eventRegistry.snapshot(for: eventReplacement!.generation)!
        check(await eventBridge.prepareMountedRoot(snapshot: retiredReplacementSnapshot, descriptorRoot: root) == nil,
              "retired mounted generation cannot prepare a new operation root context")

        // A delayed disappearance from an earlier mount incarnation can carry
        // exactly the same stable identifiers as a rapid same-volume remount.
        // The callback is therefore indistinguishable from a current removal:
        // retire conservatively, then let mandatory fresh inventory re-admit
        // the still-present volume under a new generation.
        eventState.setInventory([candidate])
        await router.handle(.appeared)
        let sameIdentityRemount = eventRegistry.activeSnapshots().first!
        await router.handle(.disappeared(
            volumeUUID: identity.volumeUUID,
            bsdName: identity.bsdName,
            mountPath: identity.mountPath
        ))
        let afterIndistinguishableStaleEvent = eventRegistry.activeSnapshots().first
        check(eventRegistry.snapshot(for: sameIdentityRemount.generation)?.lifecycle == .retired,
              "same-identity delayed disappearance conservatively retires the current generation")
        check(afterIndistinguishableStaleEvent?.identity == identity &&
              afterIndistinguishableStaleEvent?.generation != sameIdentityRemount.generation,
              "fresh inventory re-admits a still-present same-identity remount with a new generation")
        let sameIdentityRetiredLaneState = await eventBridge.laneSnapshot(
            for: .mountedVolume(generation: sameIdentityRemount.generation)
        )?.state
        let sameIdentityReplacementLaneState: RootOperationLaneState? = if let replacement = afterIndistinguishableStaleEvent {
            await eventBridge.laneSnapshot(for: .mountedVolume(generation: replacement.generation))?.state
        } else {
            nil
        }
        check(sameIdentityRetiredLaneState == .retired && sameIdentityReplacementLaneState == .active,
              "indistinguishable stale event cannot revive the retired lane and fresh inventory activates a replacement lane")

        // The service forwards each Disk Arbitration callback through an
        // independent Task, so disappearance retirement can race reconciliation.
        // Exercise both registry operations concurrently, then require the
        // mandatory fresh inventory to converge without reviving the old lane.
        let concurrentRegistry = MountedVolumeRegistry()
        concurrentRegistry.reconcile(with: [candidate])
        let concurrentInitial = concurrentRegistry.activeSnapshots().first!
        let concurrentBridge = OperationRootLifecycleBridge()
        await concurrentBridge.synchronizeMountedRoots(
            concurrentRegistry.allSnapshots(),
            descriptorBackedGenerations: [concurrentInitial.generation]
        )
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                _ = concurrentRegistry.noteDisappearance(
                    volumeUUID: identity.volumeUUID,
                    bsdName: identity.bsdName,
                    mountPath: identity.mountPath
                )
            }
            group.addTask {
                concurrentRegistry.reconcile(with: [candidate])
            }
        }
        // The event router's mandatory post-callback inventory is authoritative,
        // regardless of which registry operation won the concurrent race.
        concurrentRegistry.reconcile(with: [candidate])
        let concurrentActiveGenerations = Set(concurrentRegistry.activeSnapshots().compactMap { snapshot in
            concurrentRegistry.root(for: snapshot.generation) == nil ? nil : snapshot.generation
        })
        await concurrentBridge.synchronizeMountedRoots(
            concurrentRegistry.allSnapshots(),
            descriptorBackedGenerations: concurrentActiveGenerations
        )
        let concurrentFinal = concurrentRegistry.activeSnapshots().first
        let concurrentOldLaneState = await concurrentBridge.laneSnapshot(
            for: .mountedVolume(generation: concurrentInitial.generation)
        )?.state
        let concurrentNewLaneState: RootOperationLaneState? = if let final = concurrentFinal {
            await concurrentBridge.laneSnapshot(for: .mountedVolume(generation: final.generation))?.state
        } else {
            nil
        }
        check(concurrentFinal?.identity == identity &&
              concurrentFinal?.generation != concurrentInitial.generation &&
              concurrentRegistry.snapshot(for: concurrentInitial.generation)?.lifecycle == .retired,
              "concurrent appearance/disappearance hints converge on fresh inventory with a new generation")
        check(concurrentOldLaneState == .retired && concurrentNewLaneState == .active,
              "concurrent event interleaving keeps the old scheduler lane retired and the fresh lane active")

        let refreshTestState = MountedVolumeRefreshTestState()
        let refreshCoordinator = MountedVolumeRefreshCoordinator(
            delay: .milliseconds(0),
            queueLabel: "com.shermanst.volume-inventory-check-\(UUID().uuidString)",
            performInventory: { refreshTestState.performInventory() }
        )
        refreshCoordinator.schedule { refreshTestState.recordCompletion($0) }
        let firstRefreshStarted = refreshTestState.waitUntilFirstWorkStarts()
        check(firstRefreshStarted, "refresh coordinator starts its first inventory pass")
        refreshCoordinator.schedule { refreshTestState.recordCompletion($0) }
        refreshCoordinator.schedule { refreshTestState.recordCompletion($0) }
        let whileFirstPassBlocked = refreshTestState.snapshot()
        check(whileFirstPassBlocked.workCount == 1,
              "requests arriving during an inventory pass are coalesced rather than run concurrently")
        refreshTestState.unblockFirstWork()
        let allRefreshCompletionsArrived = refreshTestState.waitUntilCompletionsArrive()
        let completedRefreshes = refreshTestState.snapshot()
        check(allRefreshCompletionsArrived && completedRefreshes.workCount == 2,
              "a request received during inventory causes exactly one follow-up pass")
        check(completedRefreshes.completionResults == [true, true, true],
              "all waiting completions receive the final successful pass result")

        let failureTestState = MountedVolumeRefreshFailureTestState()
        let failureCoordinator = MountedVolumeRefreshCoordinator(
            delay: .milliseconds(0),
            queueLabel: "com.shermanst.volume-inventory-failure-check-\(UUID().uuidString)",
            performInventory: { failureTestState.performInventory() }
        )
        failureCoordinator.schedule { succeeded in
            failureTestState.recordCompletion(succeeded)
            if !succeeded {
                // Multiple requests from one completion must coalesce without
                // losing either waiter or requiring a third inventory pass.
                failureCoordinator.schedule { failureTestState.recordCompletion($0) }
                failureCoordinator.schedule { failureTestState.recordCompletion($0) }
            }
        }
        let initialFailureCompleted = failureTestState.waitForCompletion()
        let firstExplicitRetryCompleted = failureTestState.waitForCompletion()
        let secondExplicitRetryCompleted = failureTestState.waitForCompletion()
        let recoveredFailure = failureTestState.snapshot()
        check(initialFailureCompleted && recoveredFailure.completionWorkCounts.first == 1 &&
              recoveredFailure.completionResults.first == false,
              "a failed inventory pass reports failure without an implicit retry")
        check(firstExplicitRetryCompleted && secondExplicitRetryCompleted &&
              recoveredFailure.workCount == 2 &&
              Array(recoveredFailure.completionWorkCounts.suffix(2)) == [2, 2] &&
              Array(recoveredFailure.completionResults.suffix(2)) == [true, true],
              "multiple reentrant completion requests coalesce into one recovery pass without losing waiters")

        let routerRecoveryState = MountedVolumeEventRouterRecoveryTestState()
        let recoveryRouter = MountedVolumeEventRouter(
            registry: MountedVolumeRegistry(),
            operationBridge: OperationRootLifecycleBridge()
        ) { notifyOperationService in
            routerRecoveryState.performRefresh(notifyOperationService: notifyOperationService)
        }
        let failedRouterRefresh = await recoveryRouter.refreshInventory(notifyOperationService: true)
        let afterFailedRouterRefresh = routerRecoveryState.snapshot()
        check(!failedRouterRefresh && afterFailedRouterRefresh.refreshCount == 1 &&
              afterFailedRouterRefresh.resumeCount == 0,
              "failed routed inventory reports failure and never resumes pending operations")
        let recoveredRouterRefresh = await recoveryRouter.refreshInventory(notifyOperationService: true)
        let afterRecoveredRouterRefresh = routerRecoveryState.snapshot()
        check(recoveredRouterRefresh && afterRecoveredRouterRefresh.refreshCount == 2 &&
              afterRecoveredRouterRefresh.resumeCount == 1,
              "an explicit successful refresh recovers after failure and resumes exactly once")

        let validationOnlyRefresh = await recoveryRouter.refreshInventory(notifyOperationService: false)
        let afterValidationOnlyRefresh = routerRecoveryState.snapshot()
        check(validationOnlyRefresh && afterValidationOnlyRefresh.refreshCount == 3 &&
              afterValidationOnlyRefresh.resumeCount == 1,
              "a successful validation-only refresh never resumes unrelated pending operations")

        let pruningRegistry = MountedVolumeRegistry()
        var pruningGenerations: [UUID] = []
        for index in 0..<130 {
            let pruningIdentity = MountedVolumeIdentity(
                volumeUUID: "pruning-volume-\(index)",
                foundationIdentifier: nil,
                mediaUUID: nil,
                bsdName: "disk-pruning-\(index)",
                filesystemType: "apfs",
                filesystemSourceFingerprint: "source-pruning-\(index)",
                filesystemID: "\(1000 + index):202",
                mountPath: "/Volumes/Pruning-\(index)"
            )
            let pruningCandidate = MountedVolumeCandidate(
                identity: pruningIdentity,
                isBrowsable: true,
                isLocal: true,
                isRemovable: false,
                isEjectable: false,
                isReadOnly: false,
                root: root
            )
            pruningRegistry.reconcile(with: [pruningCandidate])
            guard let generation = pruningRegistry.activeSnapshots().first?.generation else {
                failures.append("retired-generation pruning fixture could not admit a synthetic candidate")
                break
            }
            pruningGenerations.append(generation)
            let retired = pruningRegistry.noteDisappearance(
                volumeUUID: pruningIdentity.volumeUUID,
                bsdName: pruningIdentity.bsdName,
                mountPath: pruningIdentity.mountPath
            )
            if !retired.contains(generation) {
                failures.append("retired-generation pruning fixture did not retire its current generation")
                break
            }
        }
        let retainedRetiredEntries = pruningRegistry.allSnapshots()
        let prunedGenerationCount = pruningGenerations.filter {
            pruningRegistry.snapshot(for: $0) == nil
        }.count
        check(pruningGenerations.count == 130 && retainedRetiredEntries.count == 128 &&
              retainedRetiredEntries.allSatisfy { $0.lifecycle == .retired },
              "registry retains at most 128 retired generation snapshots after repeated replacement")
        check(prunedGenerationCount == 2,
              "oldest retired generation metadata is pruned when the retention bound is exceeded")
        check(retainedRetiredEntries.allSatisfy {
            pruningRegistry.root(for: $0.generation) == nil
        } && pruningRegistry.activeSnapshots().isEmpty,
              "retired-generation retention never retains root descriptors or exposes an active stale lane")

        let preservationRegistry = MountedVolumeRegistry()
        preservationRegistry.reconcile(with: [candidate])
        let preservationGeneration = preservationRegistry.activeSnapshots().first!.generation
        let failedInitialBridge = OperationRootLifecycleBridge()
        await failedInitialBridge.synchronizeMountedRoots(
            preservationRegistry.allSnapshots(),
            descriptorBackedGenerations: [preservationGeneration],
            inventorySucceeded: false
        )
        check(await failedInitialBridge.laneSnapshot(for: .mountedVolume(generation: preservationGeneration)) == nil,
              "failed initial inventory cannot register a mounted-generation lane")
        await failedInitialBridge.synchronizeMountedRoots(
            preservationRegistry.allSnapshots(),
            descriptorBackedGenerations: [preservationGeneration],
            inventorySucceeded: true
        )
        check(await failedInitialBridge.laneSnapshot(for: .mountedVolume(generation: preservationGeneration))?.state == .active,
              "successful inventory admits the descriptor-backed mounted-generation lane")
        let preservationBridge = OperationRootLifecycleBridge()
        await preservationBridge.synchronizeMountedRoots(
            preservationRegistry.allSnapshots(),
            descriptorBackedGenerations: [preservationGeneration]
        )
        preservationRegistry.reconcile(with: nil)
        await preservationBridge.synchronizeMountedRoots(
            preservationRegistry.allSnapshots(),
            descriptorBackedGenerations: [preservationGeneration],
            inventorySucceeded: false
        )
        check(await preservationBridge.laneSnapshot(for: .mountedVolume(generation: preservationGeneration))?.state == .active,
              "failed inventory preserves the active mounted scheduler lane")
        preservationRegistry.reconcile(with: [])
        await preservationBridge.synchronizeMountedRoots(
            preservationRegistry.allSnapshots(),
            descriptorBackedGenerations: []
        )
        check(await preservationBridge.laneSnapshot(for: .mountedVolume(generation: preservationGeneration))?.state == .retired,
              "successful empty inventory retires a previously active mounted scheduler lane")
        check(eventState.mainSnapshot().refreshCount == 13, "event router preserves ordered refresh count")

        let edgeRegistry = MountedVolumeRegistry()
        edgeRegistry.reconcile(with: [candidate])
        let edgeGeneration = edgeRegistry.activeSnapshots().first!.generation
        let edgeBridge = OperationRootLifecycleBridge()
        await edgeBridge.synchronizeMountedRoots(
            edgeRegistry.allSnapshots(),
            descriptorBackedGenerations: [edgeGeneration]
        )
        let edgeState = MountedVolumeRegistryCheckState(inventory: [candidate])
        let edgeRouter = MountedVolumeEventRouter(
            registry: edgeRegistry,
            operationBridge: edgeBridge
        ) { _ in
            let edgeLaneState = await edgeBridge.laneSnapshot(for: .mountedVolume(generation: edgeGeneration))?.state
            edgeState.recordEdgeRefresh(
                active: edgeRegistry.snapshot(for: edgeGeneration)?.lifecycle == .active && edgeLaneState == .active
            )
            edgeRegistry.reconcile(with: [candidate])
            let activeGenerations = Set(edgeRegistry.activeSnapshots().compactMap { snapshot in
                edgeRegistry.root(for: snapshot.generation) == nil ? nil : snapshot.generation
            })
            await edgeBridge.synchronizeMountedRoots(
                edgeRegistry.allSnapshots(),
                descriptorBackedGenerations: activeGenerations
            )
            return true
        }
        await edgeRouter.handle(.disappeared(volumeUUID: nil, bsdName: nil, mountPath: nil))
        check(edgeState.edgeSnapshot().activeBeforeRefresh == [true],
              "identity-free disappearance hint cannot immediately retire a generation")
        check(edgeState.edgeSnapshot().refreshCount == 1 &&
              edgeRegistry.activeSnapshots().first?.generation == edgeGeneration,
              "identity-free disappearance still triggers fresh inventory reconciliation")
        await edgeRouter.handle(.disappeared(
            volumeUUID: identity.volumeUUID,
            bsdName: "conflicting-bsd-name",
            mountPath: "/Volumes/Conflicting-Path"
        ))
        check(edgeState.edgeSnapshot().activeBeforeRefresh == [true, true],
              "matching UUID with conflicting secondary fields cannot immediately retire a generation")
        check(edgeState.edgeSnapshot().refreshCount == 2 &&
              edgeRegistry.activeSnapshots().first?.generation == edgeGeneration,
              "conflicting secondary identity fields still trigger fresh inventory reconciliation")

        let independentRegistry = MountedVolumeRegistry()
        let secondIdentity = MountedVolumeIdentity(
            volumeUUID: "synthetic-second-volume-uuid",
            foundationIdentifier: nil,
            mediaUUID: "synthetic-second-media-uuid",
            bsdName: "disk-synthetic-second",
            filesystemType: "apfs",
            filesystemSourceFingerprint: "synthetic-second-source-fingerprint",
            filesystemID: "303:404",
            mountPath: "/Volumes/ShermanSt-Second-Synthetic"
        )
        let secondRootURL = rootURL.appendingPathComponent("SecondRoot", isDirectory: true)
        try manager.createDirectory(at: secondRootURL, withIntermediateDirectories: false)
        let secondRoot = try ReadOnlyDescriptorRoot.openRoot(at: secondRootURL.path)
        let secondCandidate = MountedVolumeCandidate(
            identity: secondIdentity,
            isBrowsable: true,
            isLocal: false,
            isRemovable: true,
            isEjectable: true,
            isReadOnly: false,
            root: secondRoot
        )
        independentRegistry.reconcile(with: [candidate, secondCandidate])
        let initialIndependentSnapshots = independentRegistry.activeSnapshots()
        let firstIndependent = initialIndependentSnapshots.first { $0.identity == identity }
        let secondIndependent = initialIndependentSnapshots.first { $0.identity == secondIdentity }
        check(initialIndependentSnapshots.count == 2 && firstIndependent != nil && secondIndependent != nil,
              "independent eligible mounted roots coexist in one inventory")
        if let firstIndependent, let secondIndependent {
            independentRegistry.reconcile(with: [secondCandidate])
            check(independentRegistry.snapshot(for: firstIndependent.generation)?.lifecycle == .retired &&
                  independentRegistry.root(for: firstIndependent.generation) == nil,
                  "removing one root retires only that root and releases only its descriptor")
            check(independentRegistry.activeSnapshots().map(\.generation) == [secondIndependent.generation] &&
                  independentRegistry.root(for: secondIndependent.generation) != nil,
                  "unaffected root remains active with its original descriptor and generation")
            independentRegistry.reconcile(with: [candidate, secondCandidate])
            let reappearedIndependent = independentRegistry.activeSnapshots().first { $0.identity == identity }
            let retainedIndependent = independentRegistry.activeSnapshots().first { $0.identity == secondIdentity }
            check(reappearedIndependent?.generation != firstIndependent.generation &&
                  retainedIndependent?.generation == secondIndependent.generation,
                  "reappearing root receives a fresh generation without churning the unaffected root")
            if let reappearedIndependent, let retainedIndependent {
                independentRegistry.reconcile(with: [secondCandidate, candidate, secondCandidate])
                let afterReorderedMultiRootInventory = independentRegistry.activeSnapshots()
                check(Set(afterReorderedMultiRootInventory.map(\.generation)) ==
                      Set([reappearedIndependent.generation, retainedIndependent.generation]),
                      "reordered inventory and duplicate candidate preserve both root generations")
                check(afterReorderedMultiRootInventory.count == 2 &&
                      independentRegistry.root(for: reappearedIndependent.generation) != nil &&
                      independentRegistry.root(for: retainedIndependent.generation) != nil,
                      "reordered multi-root inventory does not duplicate entries or release descriptors")
                let changedSecondIdentity = MountedVolumeIdentity(
                    volumeUUID: secondIdentity.volumeUUID,
                    foundationIdentifier: secondIdentity.foundationIdentifier,
                    mediaUUID: secondIdentity.mediaUUID,
                    bsdName: secondIdentity.bsdName,
                    filesystemType: secondIdentity.filesystemType,
                    filesystemSourceFingerprint: "synthetic-second-source-fingerprint-replaced",
                    filesystemID: secondIdentity.filesystemID,
                    mountPath: secondIdentity.mountPath
                )
                let changedSecondCandidate = MountedVolumeCandidate(
                    identity: changedSecondIdentity,
                    isBrowsable: true,
                    isLocal: false,
                    isRemovable: true,
                    isEjectable: true,
                    isReadOnly: false,
                    root: secondRoot
                )
                independentRegistry.reconcile(with: [candidate, changedSecondCandidate])
                let afterSecondSourceReplacement = independentRegistry.activeSnapshots()
                let unaffectedAfterSourceReplacement = afterSecondSourceReplacement.first { $0.identity == identity }
                let replacementSecond = afterSecondSourceReplacement.first { $0.identity == changedSecondIdentity }
                check(unaffectedAfterSourceReplacement?.generation == reappearedIndependent.generation &&
                      replacementSecond?.generation == retainedIndependent.generation,
                      "secondary source metadata refresh preserves the matching path-plus-UUID generation without churning other roots")
                check(independentRegistry.snapshot(for: retainedIndependent.generation)?.lifecycle == .active &&
                      independentRegistry.root(for: retainedIndependent.generation) != nil &&
                      replacementSecond.map { independentRegistry.root(for: $0.generation) != nil } == true,
                      "secondary source metadata refresh retains the same root generation and its refreshed descriptor")
                if let replacementSecond {
                    independentRegistry.reconcile(with: nil)
                    let afterFailedMultiRootInventory = independentRegistry.activeSnapshots()
                    check(Set(afterFailedMultiRootInventory.map(\.generation)) ==
                          Set([reappearedIndependent.generation, replacementSecond.generation]),
                          "failed inventory preserves every active generation in a multi-root registry")
                    check(independentRegistry.root(for: reappearedIndependent.generation) != nil &&
                          independentRegistry.root(for: replacementSecond.generation) != nil,
                          "failed multi-root inventory retains both validated root descriptors")
                    independentRegistry.reconcile(with: [])
                    check(independentRegistry.snapshot(for: reappearedIndependent.generation)?.lifecycle == .retired &&
                          independentRegistry.snapshot(for: replacementSecond.generation)?.lifecycle == .retired,
                          "successful empty inventory retires every previously active root")
                    check(independentRegistry.root(for: reappearedIndependent.generation) == nil &&
                          independentRegistry.root(for: replacementSecond.generation) == nil,
                          "successful empty multi-root inventory releases both root descriptors")
                } else {
                    failures.append("network source replacement fixture did not admit the changed root")
                }
            } else {
                failures.append("independent-root reappearance fixture did not admit both candidates")
            }
        } else {
            failures.append("independent-root fixture did not admit both candidates")
        }

        // Independently spawned callback Tasks must not overlap the complete
        // disappearance-notification and inventory-success/resume sequence.
        let interleavingAuthority = CanonicalCommitAuthority()
        let interleavingRegistry = MountedVolumeRegistry(authority: interleavingAuthority)
        interleavingRegistry.reconcile(with: [candidate])
        let interleavingSnapshot = interleavingRegistry.activeSnapshots().first
        if let interleavingSnapshot {
            let interleavingBridge = OperationRootLifecycleBridge(authority: interleavingAuthority)
            await interleavingBridge.synchronizeMountedRoots(
                interleavingRegistry.allSnapshots(),
                descriptorBackedGenerations: [interleavingSnapshot.generation]
            )
            if let interleavingRoot = await interleavingBridge.prepareMountedRoot(
                snapshot: interleavingSnapshot,
                descriptorRoot: root
            ) {
                let blockerID = UUID().uuidString.lowercased()
                let queuedID = UUID().uuidString.lowercased()
                let service = LocalOperationService(
                    rootBridge: interleavingBridge,
                    rootValidator: { context in
                        guard case let .mountedVolume(generation) = context.key else { return false }
                        return interleavingRegistry.snapshot(for: generation)?.identity == interleavingSnapshot.identity &&
                            interleavingRegistry.root(for: generation) === context.descriptorRoot
                    },
                    workHandler: { operationID, _ in
                        if operationID == blockerID {
                            do {
                                try await Task.sleep(nanoseconds: 30_000_000_000)
                                return LocalOperationWorkResult(
                                    outcome: .succeeded,
                                    sanitizedSummary: "Synthetic blocker completed"
                                )
                            } catch {
                                return LocalOperationWorkResult(
                                    outcome: .cancelled,
                                    code: .cancelled,
                                    sanitizedSummary: "Synthetic blocker acknowledged cancellation"
                                )
                            }
                        }
                        return LocalOperationWorkResult(
                            outcome: .succeeded,
                            sanitizedSummary: "Synthetic queued operation completed"
                        )
                    }
                )
                let blockerSubmitted = await service.submit(operationID: blockerID, on: interleavingRoot)
                var blockerRunning = false
                for _ in 0..<200 {
                    if await service.snapshot(for: blockerID)?.lifecycle.state == .running {
                        blockerRunning = true
                        break
                    }
                    try? await Task.sleep(nanoseconds: 5_000_000)
                }
                let queuedSubmitted = await service.submit(operationID: queuedID, on: interleavingRoot)
                let initialQueuedState = await service.snapshot(for: queuedID)?.lifecycle.state
                check(blockerSubmitted && blockerRunning && queuedSubmitted && initialQueuedState == .queued,
                      "interleaving fixture establishes one running and one queued operation")

                let retirementGate = MountedVolumeEventRouterTestGate()
                let observations = MountedVolumeEventRouterTestObservations()
                let interleavingRouter = MountedVolumeEventRouter(
                    registry: interleavingRegistry,
                    operationBridge: interleavingBridge,
                    onRetirement: { retirements in
                        await retirementGate.hold()
                        await service.handleRootRetirements(retirements)
                        await observations.markRetirementCompleted()
                    },
                    scheduleRefresh: { notifyOperationService in
                        interleavingRegistry.reconcile(with: [])
                        let retirements = await interleavingBridge.synchronizeMountedRoots(
                            interleavingRegistry.allSnapshots(),
                            descriptorBackedGenerations: [],
                            inventorySucceeded: true
                        )
                        await service.handleRootRetirements(retirements)
                        await observations.markFreshInventoryCompleted()
                        await observations.recordResumeAttempt()
                        if notifyOperationService {
                            await service.resumePendingOperations()
                        }
                        await observations.recordRefresh()
                        return true
                    }
                )
                let disappearanceTask = Task {
                    await interleavingRouter.handle(.disappeared(
                        volumeUUID: interleavingSnapshot.identity.volumeUUID,
                        bsdName: interleavingSnapshot.identity.bsdName,
                        mountPath: interleavingSnapshot.identity.mountPath
                    ))
                }
                await retirementGate.waitUntilEntered()
                let overlappingAppearanceTask = Task {
                    await interleavingRouter.handle(.appeared)
                }
                let manualRefreshTask = Task {
                    await interleavingRouter.refreshInventory(notifyOperationService: true)
                }
                for _ in 0..<1_000 {
                    if await interleavingRouter.queuedEventCount() == 3 { break }
                    await Task.yield()
                }
                let allEventsAccepted = await interleavingRouter.queuedEventCount() == 3
                let observationsBeforeRelease = await observations.snapshot()
                let queuedStateBeforeRelease = await service.snapshot(for: queuedID)?.lifecycle.state
                check(allEventsAccepted && observationsBeforeRelease.refreshCount == 0 &&
                      queuedStateBeforeRelease == .queued,
                      "later callback and manual refresh cannot reconcile or resume queued work while retirement notification is suspended")
                await retirementGate.release()
                await disappearanceTask.value
                await overlappingAppearanceTask.value
                let manualRefreshSucceeded = await manualRefreshTask.value
                let observationsAfterRelease = await observations.snapshot()
                let queuedStateAfterRelease = await service.snapshot(for: queuedID)?.lifecycle.state
                check(manualRefreshSucceeded && observationsAfterRelease.refreshCount == 3 &&
                      !observationsAfterRelease.resumedTooEarly,
                      "callbacks and manual refresh complete only after retirement notification and fresh inventory reconciliation")
                check(queuedStateAfterRelease == .cancelled,
                      "queued work is cancelled by retirement before either successful-inventory resume callback")
            } else {
                failures.append("interleaving fixture could not prepare its synthetic mounted root")
            }
        } else {
            failures.append("interleaving fixture could not admit its synthetic mounted root")
        }

        // The service-level queue must also serialize explicit refresh requests
        // with callbacks before either reaches the actor-isolated event router.
        let lifecycleQueue = MountedVolumeLifecycleTaskQueue()
        let lifecycleGate = MountedVolumeEventRouterTestGate()
        let lifecycleObservations = MountedVolumeEventRouterTestObservations()
        let staleCandidateRegistry = MountedVolumeRegistry()
        staleCandidateRegistry.reconcile(with: [candidate])
        let staleCandidateGeneration = staleCandidateRegistry.activeSnapshots().first!.generation
        let retirementDelivery = lifecycleQueue.enqueue {
            let retired = staleCandidateRegistry.noteDisappearance(
                volumeUUID: identity.volumeUUID,
                bsdName: identity.bsdName,
                mountPath: identity.mountPath
            )
            await lifecycleGate.hold()
            await lifecycleObservations.markRetirementCompleted()
            return retired.contains(staleCandidateGeneration)
        }
        await lifecycleGate.waitUntilEntered()
        let queuedManualRefresh = lifecycleQueue.enqueue {
            // This candidate has the same identity as the just-retired entry.
            // Reconciliation may admit it again, but must never revive the old generation.
            staleCandidateRegistry.reconcile(with: [candidate])
            await lifecycleObservations.markFreshInventoryCompleted()
            await lifecycleObservations.recordResumeAttempt()
            await lifecycleObservations.recordRefresh()
            return true
        }
        let lifecycleBeforeRelease = await lifecycleObservations.snapshot()
        check(lifecycleBeforeRelease.refreshCount == 0,
              "service lifecycle queue holds a manual refresh behind an unfinished retirement callback")
        await lifecycleGate.release()
        let retirementDelivered = await retirementDelivery.value
        let manualRefreshDelivered = await queuedManualRefresh.value
        let lifecycleAfterRelease = await lifecycleObservations.snapshot()
        let staleCandidateReplacement = staleCandidateRegistry.activeSnapshots().first
        check(retirementDelivered && manualRefreshDelivered && lifecycleAfterRelease.refreshCount == 1 &&
              !lifecycleAfterRelease.resumedTooEarly &&
              staleCandidateRegistry.snapshot(for: staleCandidateGeneration)?.lifecycle == .retired &&
              staleCandidateReplacement?.generation != staleCandidateGeneration,
              "queued stale candidate can only re-admit under a fresh generation after retirement notification completes")

        // CFUUID DiskArbitration extraction & partitioned pass preservation
        let sampleCFUUID = CFUUIDCreateFromString(kCFAllocatorDefault, "5B511183-5C6E-4B11-AB6B-01BA7938E2B3" as CFString)
        check(
            MountedVolumeInventory.uuidString(sampleCFUUID) == "5b511183-5c6e-4b11-ab6b-01ba7938e2b3",
            "MountedVolumeInventory.uuidString extracts DiskArbitration CFUUIDRef values cleanly"
        )
        let partRegistry = MountedVolumeRegistry()
        partRegistry.reconcile(with: [candidate, secondCandidate])
        let preservedGen = partRegistry.activeSnapshots().first(where: { $0.identity.mountPath == secondCandidate.identity.mountPath })?.generation
        let partPass = MountedVolumePartitionedPass(
            candidates: [candidate],
            inconclusiveMountPaths: [secondCandidate.identity.mountPath]
        )
        let partOK = partRegistry.reconcile(pass: partPass)
        let afterPartSnapshots = partRegistry.activeSnapshots()
        check(
            partOK &&
            afterPartSnapshots.count == 2 &&
            afterPartSnapshots.contains(where: { $0.identity.mountPath == candidate.identity.mountPath }) &&
            afterPartSnapshots.contains(where: { $0.generation == preservedGen }),
            "partitioned inventory pass admits clean volumes alongside an unrelated inconclusive mount while preserving existing generations"
        )

        if failures.isEmpty { return "PASS: \(passed) mounted-volume registry checks" }
        return "FAIL: \(passed) passed; failed: \(failures.joined(separator: ", "))"
    } catch {
        return "FAIL: mounted-volume registry fixture error: \(error)"
    }
}
#endif

#if DEBUG
func runMountedVolumeInventoryProbe() -> String {
    guard let service = MountedVolumeService(authority: CanonicalCommitAuthority()) else {
        return "FAIL: Disk Arbitration inventory session unavailable"
    }
    guard service.start() else {
        return "FAIL: Disk Arbitration lifecycle monitor could not be started"
    }
    let expectedMountPath = ProcessInfo.processInfo.environment["SHERMANST_TEST_EXTERNAL_VOLUME"]?
        .trimmingCharacters(in: .whitespacesAndNewlines)
    for _ in 0..<60 {
        let snapshots = service.registry.activeSnapshots()
        let activePaths = snapshots.map { $0.identity.mountPath }
        let matchedVolume: MountedVolumeSnapshot?
        if let expectedMountPath, !expectedMountPath.isEmpty {
            matchedVolume = snapshots.first(where: { $0.identity.mountPath == expectedMountPath })
        } else {
            matchedVolume = snapshots.first(where: { $0.identity.volumeUUID != nil })
        }
        if let matchedVolume,
           matchedVolume.identity.volumeUUID != nil {
            let encryptionStatus = matchedVolume.isEncrypted.map {
                $0 ? "encrypted" : "not-encrypted"
            } ?? "unknown"
            return "PASS: Disk Arbitration monitor, descriptor volume-UUID correlation, and fresh getfsstat reconciliation admitted \(matchedVolume.identity.mountPath); encryptionStatus=\(encryptionStatus); activeDirectVolumeCount=\(activePaths.count)"
        }
        Thread.sleep(forTimeInterval: 0.05)
    }
    let activePaths = service.registry.activeSnapshots().map { $0.identity.mountPath }
    return "FAIL: monitor/inventory did not admit expected mounted volume; activePaths=\(activePaths); candidateDiagnostics=\(service.inventoryDiagnosticSummary())"
}
#endif

#if DEBUG
func runMountedVolumeRefreshProbe() async -> String {
    guard let service = MountedVolumeService(authority: CanonicalCommitAuthority()) else {
        return "FAIL: mounted-volume service could not initialize"
    }
    service.start()
    guard await service.refreshInventory() else {
        return "FAIL: awaited mounted-volume inventory refresh was unavailable"
    }
    guard let homeRoot = try? HomeRootResolver().resolve() else {
        return "FAIL: current home root could not be descriptor-validated"
    }
    var homeLaneState: RootOperationLaneState?
    for _ in 0..<50 {
        homeLaneState = await service.operationLaneSnapshot(for: homeRoot.key)?.state
        if homeLaneState == .active { break }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    guard homeLaneState == .active else {
        return "FAIL: service startup did not retain/register the validated home root lane"
    }
    let snapshots = service.activeSnapshots()
    if let first = snapshots.first {
        let context = await service.prepareOperationRoot(for: first.generation)
        let key = OperationRootKey.mountedVolume(generation: first.generation)
        let lane = await service.operationLaneSnapshot(for: key)
        guard context?.key == key && context?.identity.isValid == true && lane?.state == .active else {
            return "FAIL: fresh inventory did not prepare an active descriptor-backed scheduler lane"
        }
    }
    return "PASS: awaited fresh mounted-volume inventory and root-lane synchronization completed (\(snapshots.count) eligible volume(s))"
}
#endif
