import Darwin
import Foundation
import ShermanStCore

#if DEBUG
private actor LocalOperationServiceTestGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var isOpen = false
    private var hasEnteredWait = false

    func wait() async {
        if isOpen { return }
        hasEnteredWait = true
        await withCheckedContinuation { continuation = $0 }
    }

    func didEnterWait() -> Bool { hasEnteredWait }

    func open() {
        isOpen = true
        continuation?.resume()
        continuation = nil
    }
}

private actor LocalOperationServiceEventObservation {
    private var queuedCancelledBeforeRefresh = false
    private var workHandlerStartCount = 0

    func recordQueuedCancellation(_ value: Bool) {
        queuedCancelledBeforeRefresh = value
    }

    func didCancelQueuedWorkBeforeRefresh() -> Bool {
        queuedCancelledBeforeRefresh
    }

    func recordWorkHandlerStart() {
        workHandlerStartCount += 1
    }

    func recordedWorkHandlerStartCount() -> Int { workHandlerStartCount }
}

private struct LocalOperationTestApprovedPlan: CanonicalEffectPlan, Sendable {
    let operationID: String
    let intentFingerprint: String
    let root: CommitRootToken
    let kind: CanonicalEffectKind = .metadataOperation
    let requiredApprovalBinding: ApprovalBinding?
    let requiredApprovalRequirement: ApprovalRequirement?
    let requiredGrant: CanonicalGrantBinding? = nil
    let planFingerprint: String
}

private struct LocalOperationTestPlan: CanonicalEffectPlan, Sendable {
    let operationID: String
    let intentFingerprint: String
    let root: CommitRootToken
    let kind: CanonicalEffectKind = .metadataOperation
    let requiredApprovalBinding: ApprovalBinding? = nil
    let requiredApprovalRequirement: ApprovalRequirement? = nil
    let requiredGrant: CanonicalGrantBinding? = nil
    let planFingerprint: String
}

private actor LocalOperationAsyncSignal {
    private var continuation: CheckedContinuation<Void, Never>?
    private var signalled = false

    func wait() async {
        if signalled { return }
        await withCheckedContinuation { continuation = $0 }
    }

    func signal() {
        signalled = true
        continuation?.resume()
        continuation = nil
    }
}

private struct LocalOperationTestReadAdapter: ProtectedReadSyscallAdapter {
    func read(descriptor: Int32, offset: UInt64, maximumBytes: Int) -> ProtectedReadOutcome {
        .denied
    }
}

private final class LocalOperationTestExecutionHandle: CanonicalEffectExecutionHandle, @unchecked Sendable {
    private let resultValue: CanonicalEffectResult
    let resultStarted = LocalOperationAsyncSignal()
    private let lock = NSLock()
    private var cancellationCount = 0

    init(result: CanonicalEffectResult) {
        resultValue = result
    }

    func requestCancellation() {
        lock.lock()
        cancellationCount += 1
        lock.unlock()
    }

    func result() async -> CanonicalEffectResult {
        await resultStarted.signal()
        return resultValue
    }

    var cancellations: Int {
        lock.lock()
        defer { lock.unlock() }
        return cancellationCount
    }
}

private final class LocalOperationTestEffectStarter: CanonicalEffectStarter, @unchecked Sendable {
    private let handle: any CanonicalEffectExecutionHandle
    private let lock = NSLock()
    private var count = 0

    init(handle: any CanonicalEffectExecutionHandle) {
        self.handle = handle
    }

    func start(_ effect: CanonicalCommitEffect) -> CanonicalEffectStartResult {
        lock.lock()
        count += 1
        lock.unlock()
        return .started(handle)
    }

    var startCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}

func runLocalOperationServiceChecks() async -> String {
    let manager = FileManager.default
    let rootURL = manager.temporaryDirectory.appendingPathComponent(
        "ShermanSt-LocalOperationService-\(UUID().uuidString)",
        isDirectory: true
    )
    do {
        try manager.createDirectory(at: rootURL, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: rootURL) }
        let homeRoot = try HomeRootResolver(homeDirectoryURL: rootURL).resolve()
        let firstVolumeURL = rootURL.appendingPathComponent("volume-a", isDirectory: true)
        let secondVolumeURL = rootURL.appendingPathComponent("volume-b", isDirectory: true)
        let replacementVolumeURL = rootURL.appendingPathComponent("volume-a-replacement", isDirectory: true)
        try manager.createDirectory(at: firstVolumeURL, withIntermediateDirectories: false)
        try manager.createDirectory(at: secondVolumeURL, withIntermediateDirectories: false)
        try manager.createDirectory(at: replacementVolumeURL, withIntermediateDirectories: false)
        let firstDescriptorRoot = try HomeRootResolver(homeDirectoryURL: firstVolumeURL).resolve().descriptorRoot
        let secondDescriptorRoot = try HomeRootResolver(homeDirectoryURL: secondVolumeURL).resolve().descriptorRoot
        // Reopen the same synthetic root to model an inventory refresh. The
        // registry must retain the original admitted descriptor object.
        let refreshedSecondDescriptorRoot = try HomeRootResolver(homeDirectoryURL: secondVolumeURL).resolve().descriptorRoot
        let replacementDescriptorRoot = try HomeRootResolver(homeDirectoryURL: replacementVolumeURL).resolve().descriptorRoot
        let sharedAuthority = CanonicalCommitAuthority()
        let registry = MountedVolumeRegistry(authority: sharedAuthority)

        func candidate(
            volumeUUID: String,
            bsdName: String,
            source: String,
            mountPath: String,
            root: ReadOnlyDescriptorRoot
        ) -> MountedVolumeCandidate {
            let identity = MountedVolumeIdentity(
                volumeUUID: volumeUUID,
                foundationIdentifier: nil,
                mediaUUID: "media-\(volumeUUID)",
                bsdName: bsdName,
                filesystemType: "apfs",
                filesystemSourceFingerprint: source,
                filesystemID: "700:800",
                mountPath: mountPath
            )
            return MountedVolumeCandidate(
                identity: identity,
                isBrowsable: true,
                isLocal: true,
                isRemovable: false,
                isEjectable: false,
                isReadOnly: false,
                isEncrypted: false,
                root: root
            )
        }

        let firstCandidate = candidate(
            volumeUUID: "service-volume-a",
            bsdName: "disk-service-a",
            source: "service-source-a",
            mountPath: "/Volumes/ShermanSt-Service-A",
            root: firstDescriptorRoot
        )
        let secondCandidate = candidate(
            volumeUUID: "service-volume-b",
            bsdName: "disk-service-b",
            source: "service-source-b",
            mountPath: "/Volumes/ShermanSt-Service-B",
            root: secondDescriptorRoot
        )
        let refreshedSecondCandidate = candidate(
            volumeUUID: "service-volume-b",
            bsdName: "disk-service-b",
            source: "service-source-b",
            mountPath: "/Volumes/ShermanSt-Service-B",
            root: refreshedSecondDescriptorRoot
        )
        let replacementCandidate = candidate(
            volumeUUID: "service-volume-a-replacement",
            bsdName: "disk-service-a-replacement",
            source: "service-source-a-replacement",
            mountPath: "/Volumes/ShermanSt-Service-A",
            root: replacementDescriptorRoot
        )
        registry.reconcile(with: [firstCandidate, secondCandidate])
        let initialSnapshots = registry.activeSnapshots()
        guard let firstSnapshot = initialSnapshots.first(where: { $0.identity.volumeUUID == "service-volume-a" }),
              let secondSnapshot = initialSnapshots.first(where: { $0.identity.volumeUUID == "service-volume-b" }) else {
            return "FAIL: synthetic mounted roots were not admitted"
        }

        let bridge = OperationRootLifecycleBridge(authority: sharedAuthority)
        let initialGenerations = Set([firstSnapshot.generation, secondSnapshot.generation])
        await bridge.synchronizeMountedRoots(
            registry.allSnapshots(),
            descriptorBackedGenerations: initialGenerations
        )
        guard await bridge.registerHomeRoot(homeRoot),
              let firstRoot = await bridge.prepareMountedRoot(snapshot: firstSnapshot, descriptorRoot: firstDescriptorRoot),
              let secondRoot = await bridge.prepareMountedRoot(snapshot: secondSnapshot, descriptorRoot: secondDescriptorRoot) else {
            return "FAIL: validated home or mounted root context could not be prepared"
        }

        let runningVolumeID = UUID().uuidString.lowercased()
        let queuedVolumeID = UUID().uuidString.lowercased()
        let homeBlockerID = UUID().uuidString.lowercased()
        let homeOperationID = UUID().uuidString.lowercased()
        let unaffectedOperationID = UUID().uuidString.lowercased()
        let homeGate = LocalOperationServiceTestGate()
        let handler: LocalOperationService.WorkHandler = { operationID, _ in
            if operationID == homeBlockerID {
                await homeGate.wait()
                return LocalOperationWorkResult(
                    outcome: .succeeded,
                    sanitizedSummary: "Home lane blocker completed",
                    completedSteps: 1,
                    totalSteps: 1
                )
            }
            if operationID == runningVolumeID {
                do {
                    try await Task.sleep(nanoseconds: 30_000_000_000)
                    return LocalOperationWorkResult(
                        outcome: .succeeded,
                        sanitizedSummary: "Volume operation completed before cancellation",
                        completedSteps: 1,
                        totalSteps: 1
                    )
                } catch {
                    return LocalOperationWorkResult(
                        outcome: .cancelled,
                        code: .cancelled,
                        sanitizedSummary: "Synthetic running task acknowledged cancellation"
                    )
                }
            }
            return LocalOperationWorkResult(
                outcome: .succeeded,
                sanitizedSummary: operationID == unaffectedOperationID
                    ? "Synthetic\n" + String(repeating: "x", count: 300)
                    : "Synthetic operation completed",
                completedSteps: 1,
                totalSteps: 1
            )
        }
        let rootValidator: LocalOperationService.RootValidator = { root in
            switch root.key {
            case let .home(identity):
                return identity == homeRoot.identity &&
                    root.descriptorRoot.metadata.identity == homeRoot.identity &&
                    root.descriptorRoot.isOwnedByCurrentUser()
            case let .mountedVolume(generation):
                return registry.snapshot(for: generation)?.lifecycle == .active &&
                    registry.root(for: generation) === root.descriptorRoot
            }
        }
        let service = LocalOperationService(
            rootBridge: bridge,
            rootValidator: rootValidator,
            workHandler: handler
        )
        var passed = 0
        var failures: [String] = []
        func check(_ condition: Bool, _ name: String) {
            if condition { passed += 1 } else { failures.append(name) }
        }
        func waitForState(_ operationID: String, _ expected: ShermanOperationState) async -> Bool {
            for _ in 0..<200 {
                if await service.snapshot(for: operationID)?.lifecycle.state == expected { return true }
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
            return false
        }

        let unhandledService = LocalOperationService(
            rootBridge: bridge,
            rootValidator: rootValidator
        )
        check(!(await unhandledService.submit(
            operationID: UUID().uuidString.lowercased(),
            on: firstRoot
        )), "service with the default nil work handler rejects submission without enqueueing or execution")

        let mismatchedDescriptorContext = await bridge.prepareMountedRoot(
            snapshot: firstSnapshot,
            descriptorRoot: secondDescriptorRoot
        )
        check(mismatchedDescriptorContext == nil,
              "root bridge rejects a descriptor that does not belong to the active mounted generation before constructing an operation context")

        check(await service.submit(operationID: runningVolumeID, on: firstRoot),
              "service admits an operation on a validated mounted root")
        check(await waitForState(runningVolumeID, .running),
              "first operation starts on its root lane")
        check(await service.submit(operationID: queuedVolumeID, on: firstRoot),
              "second same-root operation is queued")
        check(await service.snapshot(for: queuedVolumeID)?.lifecycle.state == .queued,
              "same-root FIFO keeps the second operation queued behind the running task")
        check(await service.submit(operationID: homeBlockerID, on: homeRoot),
              "home-root blocker is admitted independently")
        check(await waitForState(homeBlockerID, .running),
              "home-root lane starts its first operation")
        check(await service.submit(operationID: homeOperationID, on: homeRoot),
              "second home-root operation is admitted behind the blocker")
        check(await service.snapshot(for: homeOperationID)?.lifecycle.state == .queued,
              "home-root FIFO queues its second operation independently")
        check(await service.submit(
            operationID: unaffectedOperationID,
            on: secondRoot,
            terminalStartupMode: .userZshEnvironment
        ), "unaffected mounted-root operation is admitted independently")
        check(firstRoot.descriptorRoot !== secondRoot.descriptorRoot,
              "independent mounted-root lanes retain distinct descriptor identities")
        check(await waitForState(unaffectedOperationID, .succeeded),
              "unaffected mounted-root work completes concurrently")
        let boundedSummary = await service.snapshot(for: unaffectedOperationID)?.result?.sanitizedSummary ?? ""
        check(boundedSummary.count <= 240 && !boundedSummary.contains("\n"),
              "operation result summaries remove control characters and enforce a strict length bound")
        check(await service.snapshot(for: unaffectedOperationID)?.result?.terminalStartupMode == .userZshEnvironment,
              "submitted user-startup mode is retained in the operation result independently of handler output")

        registry.reconcile(with: [firstCandidate, refreshedSecondCandidate])
        let refreshedSecondSnapshot = registry.activeSnapshots().first(where: {
            $0.identity.volumeUUID == "service-volume-b"
        })
        check(refreshedSecondSnapshot?.generation == secondSnapshot.generation,
              "same-identity inventory refresh preserves the mounted generation")
        check(registry.root(for: secondSnapshot.generation) === secondDescriptorRoot,
              "same-generation inventory refresh retains the exact originally admitted descriptor object")
        let substitutedSameGenerationContext: ValidatedOperationRoot? = if let refreshedSecondSnapshot {
            await bridge.prepareMountedRoot(
                snapshot: refreshedSecondSnapshot,
                descriptorRoot: refreshedSecondDescriptorRoot
            )
        } else {
            nil
        }
        check(substitutedSameGenerationContext == nil,
              "a newly opened descriptor object cannot substitute into an existing generation")
        let staleDescriptorOperationID = UUID().uuidString.lowercased()
        check(await service.submit(operationID: staleDescriptorOperationID, on: secondRoot),
              "the previously admitted root context remains valid because the registry retains its exact descriptor")
        check(await waitForState(staleDescriptorOperationID, .succeeded),
              "previously admitted descriptor context completes after same-identity inventory refresh")
        guard let refreshedSecondSnapshot,
              let refreshedSecondContext = await bridge.prepareMountedRoot(
                snapshot: refreshedSecondSnapshot,
                descriptorRoot: secondDescriptorRoot
              ) else {
            return "FAIL: retained same-generation descriptor context could not be prepared"
        }
        check(refreshedSecondContext.descriptorRoot === secondDescriptorRoot,
              "fresh context reuses the exact retained descriptor identity")
        let refreshedDescriptorOperationID = UUID().uuidString.lowercased()
        check(await service.submit(operationID: refreshedDescriptorOperationID, on: refreshedSecondContext),
              "fresh same-generation descriptor context admits work")
        check(await waitForState(refreshedDescriptorOperationID, .succeeded),
              "work completes against the refreshed descriptor context")

        let eventObservations = LocalOperationServiceEventObservation()
        let router = MountedVolumeEventRouter(
            registry: registry,
            operationBridge: bridge,
            onRetirement: { retirements in
                await service.handleRootRetirements(retirements)
            }
        ) { _ in
            await eventObservations.recordQueuedCancellation(
                await service.snapshot(for: queuedVolumeID)?.lifecycle.state == .cancelled
            )
            registry.reconcile(with: [replacementCandidate, refreshedSecondCandidate])
            let activeGenerations = Set(registry.activeSnapshots().compactMap { snapshot in
                registry.root(for: snapshot.generation) == nil ? nil : snapshot.generation
            })
            let retirements = await bridge.synchronizeMountedRoots(
                registry.allSnapshots(),
                descriptorBackedGenerations: activeGenerations,
                inventorySucceeded: true
            )
            await service.handleRootRetirements(retirements)
            return true
        }
        await router.handle(.disappeared(
            volumeUUID: firstCandidate.identity.volumeUUID,
            bsdName: firstCandidate.identity.bsdName,
            mountPath: firstCandidate.identity.mountPath
        ))

        check(await eventObservations.didCancelQueuedWorkBeforeRefresh(),
              "strong disappearance cancels queued work before inventory refresh begins")
        check(await service.snapshot(for: queuedVolumeID)?.lifecycle.state == .cancelled,
              "queued volume operation remains cancelled after refresh")
        let runningStateAfterRetirement = await service.snapshot(for: runningVolumeID)?.lifecycle.state
        check(runningStateAfterRetirement == .cancelling || runningStateAfterRetirement == .cancelled,
              "strong disappearance signals cancellation without prematurely marking running work terminal")
        check(await waitForState(runningVolumeID, .cancelled),
              "running handler acknowledges cancellation before terminal state")
        check(await service.snapshot(for: homeBlockerID)?.lifecycle.state == .running,
              "mounted-root retirement does not cancel the running home-root operation")
        check(await service.snapshot(for: unaffectedOperationID)?.lifecycle.state == .succeeded,
              "mounted-root retirement does not alter unaffected mounted-root work")
        check(await service.snapshot(for: homeOperationID)?.lifecycle.state == .queued,
              "mounted-root retirement leaves queued home-root work intact")
        await homeGate.open()
        check(await waitForState(homeBlockerID, .succeeded),
              "home-root blocker completes after its controlled release")
        check(await waitForState(homeOperationID, .succeeded),
              "queued home-root work proceeds in FIFO order after mounted-root retirement")
        check(await bridge.laneSnapshot(for: firstRoot.key)?.state == .retired,
              "disappearing mounted generation retires its scheduler lane")
        check(await bridge.laneSnapshot(for: homeRoot.key)?.state == .active,
              "home-root scheduler lane remains active after mounted disappearance")
        check(await bridge.laneSnapshot(for: secondRoot.key)?.state == .active,
              "unaffected mounted-root scheduler lane remains active")

        let replacementSnapshot = registry.activeSnapshots().first(where: {
            $0.identity.volumeUUID == replacementCandidate.identity.volumeUUID
        })
        check(replacementSnapshot?.generation != firstSnapshot.generation,
              "same-path replacement receives a fresh mounted generation")
        guard let replacementSnapshot,
              let replacementContext = await bridge.prepareMountedRoot(
                snapshot: replacementSnapshot,
                descriptorRoot: replacementDescriptorRoot
              ) else {
            return "FAIL: same-path replacement did not receive a fresh validated context"
        }
        let replacementOperationID = UUID().uuidString.lowercased()
        check(await service.submit(operationID: replacementOperationID, on: replacementContext),
              "replacement generation accepts new work without inheriting old queue entries")
        check(await waitForState(replacementOperationID, .succeeded),
              "replacement generation work completes on its fresh lane")
        check(!(await service.submit(operationID: UUID().uuidString.lowercased(), on: firstRoot)),
              "stale retired root context cannot admit new work")
        check(!(await service.submit(operationID: replacementOperationID, on: replacementContext)),
              "duplicate operation IDs are rejected")

        registry.reconcile(with: nil)
        let preserved = await bridge.synchronizeMountedRoots(
            registry.allSnapshots(),
            descriptorBackedGenerations: Set(registry.activeSnapshots().map(\.generation)),
            inventorySucceeded: false
        )
        await service.handleRootRetirements(preserved)
        check(await bridge.laneSnapshot(for: secondRoot.key)?.state == .active,
              "failed inventory preserves the unaffected mounted-root lane")

        registry.reconcile(with: [])
        let emptyRetirements = await bridge.synchronizeMountedRoots(
            registry.allSnapshots(),
            descriptorBackedGenerations: [],
            inventorySucceeded: true
        )
        await service.handleRootRetirements(emptyRetirements)
        check(await bridge.laneSnapshot(for: secondRoot.key)?.state == .retired,
              "successful empty inventory retires the remaining mounted-root lane")
        check(await bridge.laneSnapshot(for: homeRoot.key)?.state == .active,
              "successful empty mounted inventory leaves the home-root lane active")

        let unavailableService = LocalOperationService(
            rootBridge: bridge,
            rootValidator: rootValidator
        )
        check(!(await unavailableService.submit(
            operationID: UUID().uuidString.lowercased(),
            on: homeRoot
        )), "service without an injected handler fails closed as unavailable")

        // Exercise retirement while submit is suspended in its root validator.
        // The validator returns a stale positive result after retirement; the
        // bridge's enqueue gate must still reject the operation before handler start.
        let raceVolumeURL = rootURL.appendingPathComponent("volume-submit-retirement-race", isDirectory: true)
        try manager.createDirectory(at: raceVolumeURL, withIntermediateDirectories: false)
        let raceDescriptorRoot = try HomeRootResolver(homeDirectoryURL: raceVolumeURL).resolve().descriptorRoot
        let raceAuthority = CanonicalCommitAuthority()
        let raceRegistry = MountedVolumeRegistry(authority: raceAuthority)
        let raceCandidate = candidate(
            volumeUUID: "service-volume-submit-race",
            bsdName: "disk-service-submit-race",
            source: "service-source-submit-race",
            mountPath: "/Volumes/ShermanSt-Service-Submit-Race",
            root: raceDescriptorRoot
        )
        raceRegistry.reconcile(with: [raceCandidate])
        guard let raceSnapshot = raceRegistry.activeSnapshots().first else {
            return "FAIL: submit-retirement race fixture could not admit its synthetic generation"
        }
        let raceBridge = OperationRootLifecycleBridge(authority: raceAuthority)
        await raceBridge.synchronizeMountedRoots(
            raceRegistry.allSnapshots(),
            descriptorBackedGenerations: [raceSnapshot.generation]
        )
        guard let raceRoot = await raceBridge.prepareMountedRoot(
            snapshot: raceSnapshot,
            descriptorRoot: raceDescriptorRoot
        ) else {
            return "FAIL: submit-retirement race fixture could not prepare its descriptor context"
        }
        let raceGate = LocalOperationServiceTestGate()
        let raceObservation = LocalOperationServiceEventObservation()
        let raceService = LocalOperationService(
            rootBridge: raceBridge,
            rootValidator: { _ in
                await raceGate.wait()
                return true
            },
            workHandler: { _, _ in
                await raceObservation.recordWorkHandlerStart()
                return LocalOperationWorkResult(outcome: .succeeded, sanitizedSummary: "Unexpected race handler start")
            }
        )
        let raceOperationID = UUID().uuidString.lowercased()
        let raceSubmission = Task {
            await raceService.submit(operationID: raceOperationID, on: raceRoot)
        }
        var validationSuspended = false
        for _ in 0..<200 {
            if await raceGate.didEnterWait() {
                validationSuspended = true
                break
            }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        check(validationSuspended,
              "submit-retirement race fixture suspends after entering root validation")
        let raceRetirements = await raceBridge.retireMountedGenerations([raceSnapshot.generation])
        await raceService.handleRootRetirements(raceRetirements)
        await raceGate.open()
        let raceAccepted = await raceSubmission.value
        check(!raceAccepted,
              "bridge rejects submit when its root generation retires during asynchronous validation")
        check(await raceService.snapshot(for: raceOperationID)?.lifecycle.state == .failed,
              "raced submit terminates as unavailable instead of remaining queued on a retired lane")
        let raceHandlerStartCount = await raceObservation.recordedWorkHandlerStartCount()
        let raceLaneState = await raceBridge.laneSnapshot(for: raceRoot.key)?.state
        check(raceHandlerStartCount == 0 && raceLaneState == .retired,
              "retired-generation submit race never starts the work handler and leaves the lane retired")

        let canonicalHandle = LocalOperationTestExecutionHandle(
            result: CanonicalEffectResult(
                outcome: .succeeded,
                sanitizedSummary: "Canonical local operation completed"
            )
        )
        let canonicalStarter = LocalOperationTestEffectStarter(handle: canonicalHandle)
        let canonicalAuthority = CanonicalCommitAuthority(effectStarter: canonicalStarter, protectedReadAdapter: LocalOperationTestReadAdapter())
        let canonicalBridge = OperationRootLifecycleBridge(authority: canonicalAuthority)
        guard await canonicalBridge.registerHomeRoot(homeRoot),
              let canonicalRootToken = await canonicalBridge.commitToken(for: homeRoot) else {
            return "FAIL: canonical local-operation fixture could not admit its home root"
        }
        let canonicalApprovalCoordinator = LocalApprovalCoordinator(
            ledger: OneUseApprovalLedger(authority: canonicalAuthority)
        )
        let canonicalApprovalModel = await MainActor.run {
            LocalApprovalCenterModel(coordinator: canonicalApprovalCoordinator)
        }
        let canonicalService = LocalOperationService(
            rootBridge: canonicalBridge,
            rootValidator: { $0.identity.isValid && $0.descriptorRoot.metadata.identity == $0.identity },
            approvalCenterModel: canonicalApprovalModel
        )
        let canonicalOperationID = UUID().uuidString.lowercased()
        let canonicalPlan = LocalOperationTestPlan(
            operationID: canonicalOperationID,
            intentFingerprint: "canonical-local-operation-intent",
            root: canonicalRootToken,
            planFingerprint: "canonical-local-operation-plan"
        )
        let canonicalEffect = CanonicalCommitEffect(plan: canonicalPlan)
        let canonicalSubmitted = await canonicalService.submit(
            effect: canonicalEffect,
            authorization: CanonicalOperationAuthorization(),
            on: homeRoot
        )
        check(canonicalSubmitted, "LocalOperationService accepts a typed plan through the shared authority without a generic work handler")
        check(canonicalStarter.startCount == 1, "LocalOperationService commits exactly one typed effect start")
        await canonicalHandle.resultStarted.wait()
        for _ in 0..<256 {
            if await canonicalService.snapshot(for: canonicalOperationID)?.result != nil { break }
            await Task.yield()
        }
        let canonicalSnapshot = await canonicalService.snapshot(for: canonicalOperationID)
        check(canonicalSnapshot?.result?.outcome == OperationOutcome.succeeded, "LocalOperationService records the canonical execution result")
        check(await canonicalBridge.executionHandle(operationID: canonicalOperationID) == nil, "canonical execution handle is released only after result completion")

        let approvedOperationID = UUID().uuidString.lowercased()
        let approvedIntent = "canonical-approved-local-operation-intent"
        let approvedRequirement = ApprovalRequirement.uncertainDestructiveEffect(
            summary: "Synthetic LocalOperationService approval-projection fixture"
        )
        let approvedBinding = ApprovalBinding.uncertainDestructiveAction(
            requestFingerprint: approvedIntent
        )
        let approvalNow = Date()
        let approvedChallenge = await canonicalApprovalCoordinator.requestApproval(
            requestID: approvedOperationID,
            requirement: approvedRequirement,
            binding: approvedBinding,
            now: approvalNow,
            expiresAt: approvalNow.addingTimeInterval(60)
        )
        check(approvedChallenge != nil, "LocalOperationService fixture issues a local approval for a second canonical operation")
        if let approvedChallenge {
            check(await canonicalApprovalCoordinator.approveLocally(
                challengeID: approvedChallenge.id, now: Date()
            ), "LocalOperationService fixture records local approval before typed commit")
            await canonicalApprovalModel.refresh()
            let approvedPlan = LocalOperationTestApprovedPlan(
                operationID: approvedOperationID,
                intentFingerprint: approvedIntent,
                root: canonicalRootToken,
                requiredApprovalBinding: approvedBinding,
                requiredApprovalRequirement: approvedRequirement,
                planFingerprint: "canonical-approved-local-operation-plan"
            )
            let approvedSubmitted = await canonicalService.submit(
                effect: CanonicalCommitEffect(plan: approvedPlan),
                authorization: CanonicalOperationAuthorization(
                    approvalID: approvedChallenge.id,
                    approvalBinding: approvedBinding,
                    approvalRequirement: approvedRequirement,
                    grant: nil
                ),
                on: homeRoot
            )
            check(approvedSubmitted, "LocalOperationService submits the approved typed operation")
            for _ in 0..<256 {
                if await canonicalService.snapshot(for: approvedOperationID)?.result != nil { break }
                await Task.yield()
            }
            check(await canonicalService.snapshot(for: approvedOperationID)?.result?.outcome == .succeeded,
                  "approved typed operation completes after one canonical start")
            check(await MainActor.run { canonicalApprovalModel.pendingChallenges.isEmpty },
                  "generic canonical commit consumption refreshes the local approval prompt projection")
            let followupNow = Date()
            let followupChallenge = await canonicalApprovalCoordinator.requestApproval(
                requestID: UUID().uuidString.lowercased(),
                requirement: approvedRequirement,
                binding: .uncertainDestructiveAction(requestFingerprint: "followup-after-consumption"),
                now: followupNow,
                expiresAt: followupNow.addingTimeInterval(60)
            )
            check(followupChallenge != nil,
                  "consumed generic approval releases the single-prompt slot for the next local request")
            if let followupChallenge {
                _ = await canonicalApprovalCoordinator.declineLocally(challengeID: followupChallenge.id)
            }
        }
        check(canonicalStarter.startCount == 2,
              "canonical starter observes one start for each original typed operation and no projection-only retries")

        if failures.isEmpty {
            return "PASS: \(passed) local operation service integration checks"
        }
        return "FAIL: \(failures.joined(separator: "; ")) (\(passed) passed)"
    } catch {
        return "FAIL: local operation service fixture error: \(error)"
    }
}
#endif
