import Foundation
import ShermanStCore

#if DEBUG
/// A controllable suspension point used only by the coordinator's DEBUG tests.
private actor ApprovalCoordinatorTestGate {
    private let targetStage: String
    private var hasPaused = false
    private var releaseContinuation: CheckedContinuation<Void, Never>?
    private var enteredContinuation: CheckedContinuation<Void, Never>?

    init(targetStage: String) {
        self.targetStage = targetStage
    }

    func pauseIfNeeded(_ stage: String) async {
        guard stage == targetStage else { return }
        hasPaused = true
        enteredContinuation?.resume()
        await withCheckedContinuation { continuation in
            releaseContinuation = continuation
        }
    }

    func waitUntilPaused() async {
        if hasPaused { return }
        await withCheckedContinuation { continuation in
            enteredContinuation = continuation
        }
    }

    func release() {
        releaseContinuation?.resume()
        releaseContinuation = nil
    }
}

/// Synthetic state-machine checks for the app-target coordinator wrapper.
/// Runs only when explicitly requested by a local debug launch argument.
@MainActor
func runLocalApprovalCoordinatorChecks() async -> String {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let requirement = ApprovalRequirement.uncertainDestructiveEffect(
        summary: "Synthetic coordinator check; no operation will execute."
    )
    let binding = ApprovalBinding.uncertainDestructiveAction(
        requestFingerprint: "coordinator-check-binding"
    )
    var passed = 0
    var failures: [String] = []

    func check(_ condition: Bool, _ name: String) {
        if condition {
            passed += 1
        } else {
            failures.append(name)
        }
    }

    let coordinator = LocalApprovalCoordinator()
    let first = await coordinator.requestApproval(
        requestID: "coordinator-check-1",
        requirement: requirement,
        binding: binding,
        now: now,
        expiresAt: now.addingTimeInterval(60)
    )
    check(first != nil, "first challenge issued")
    guard let first else {
        return "FAIL: approval coordinator fixture could not issue its first challenge"
    }

    let concurrent = await coordinator.requestApproval(
        requestID: "coordinator-check-2",
        requirement: requirement,
        binding: binding,
        now: now,
        expiresAt: now.addingTimeInterval(60)
    )
    check(concurrent == nil, "second unresolved challenge rejected")
    check(await coordinator.pendingChallenges(now: now).count == 1, "only one pending challenge exposed")

    await coordinator.invalidateRequest(requestID: first.requestID)
    check(await coordinator.pendingChallenges(now: now).isEmpty, "request invalidation removes pending challenge")
    check(!(await coordinator.approveLocally(challengeID: first.id, now: now)), "invalidated challenge cannot be approved")

    let declined = await coordinator.requestApproval(
        requestID: "coordinator-check-3",
        requirement: requirement,
        binding: binding,
        now: now,
        expiresAt: now.addingTimeInterval(60)
    )
    check(declined != nil, "declined request slot can be reused")
    guard let declined else { return "FAIL: declined challenge could not be issued" }
    check(await coordinator.declineLocally(challengeID: declined.id), "local decline invalidates challenge")

    let approved = await coordinator.requestApproval(
        requestID: "coordinator-check-4",
        requirement: requirement,
        binding: binding,
        now: now,
        expiresAt: now.addingTimeInterval(60)
    )
    check(approved != nil, "new challenge can issue after decline")
    guard let approved else { return "FAIL: approval challenge after decline could not be issued" }
    check(await coordinator.approveLocally(challengeID: approved.id, now: now), "local approval recorded")

    let wrongBinding = ApprovalBinding.uncertainDestructiveAction(
        requestFingerprint: "different-binding"
    )
    check(!(await coordinator.consume(
        challengeID: approved.id,
        requestID: approved.requestID,
        binding: wrongBinding,
        now: now
    )), "consume rejects changed action binding")
    check(await coordinator.consume(
        challengeID: approved.id,
        requestID: approved.requestID,
        binding: binding,
        now: now
    ), "exact approved binding consumed once")
    check(!(await coordinator.consume(
        challengeID: approved.id,
        requestID: approved.requestID,
        binding: binding,
        now: now
    )), "consumed approval cannot be replayed")

    let expiring = await coordinator.requestApproval(
        requestID: "coordinator-check-5",
        requirement: requirement,
        binding: binding,
        now: now,
        expiresAt: now.addingTimeInterval(60)
    )
    check(expiring != nil, "expiring challenge issued")
    guard let expiring else { return "FAIL: expiring challenge could not be issued" }
    check(await coordinator.pendingChallenges(now: now.addingTimeInterval(61)).isEmpty, "expired challenge removed from pending queue")
    check(!(await coordinator.approveLocally(
        challengeID: expiring.id,
        now: now.addingTimeInterval(61)
    )), "expired challenge cannot be approved")

    let invalidated = await coordinator.requestApproval(
        requestID: "coordinator-check-6",
        requirement: requirement,
        binding: binding,
        now: now,
        expiresAt: now.addingTimeInterval(60)
    )
    check(invalidated != nil, "challenge for cancellation check issued")
    guard let invalidated else { return "FAIL: invalidation challenge could not be issued" }
    await coordinator.invalidateRequest(requestID: invalidated.requestID)
    check(!(await coordinator.approveLocally(challengeID: invalidated.id, now: now)), "cancelled request cannot be approved")

    let issueGate = ApprovalCoordinatorTestGate(targetStage: "issue")
    let issueCoordinator = LocalApprovalCoordinator(beforeLedgerCallForTesting: { stage in
        await issueGate.pauseIfNeeded(stage)
    })
    let issueTask = Task {
        await issueCoordinator.requestApproval(
            requestID: "coordinator-race-issue",
            requirement: requirement,
            binding: binding,
            now: now,
            expiresAt: now.addingTimeInterval(60)
        )
    }
    await issueGate.waitUntilPaused()
    await issueCoordinator.invalidateRequest(requestID: "coordinator-race-issue")
    await issueGate.release()
    check(await issueTask.value == nil, "invalidation during issue prevents challenge publication")

    let approveGate = ApprovalCoordinatorTestGate(targetStage: "approve")
    let approveCoordinator = LocalApprovalCoordinator(beforeLedgerCallForTesting: { stage in
        await approveGate.pauseIfNeeded(stage)
    })
    let approveChallenge = await approveCoordinator.requestApproval(
        requestID: "coordinator-race-approve",
        requirement: requirement,
        binding: binding,
        now: now,
        expiresAt: now.addingTimeInterval(60)
    )
    guard let approveChallenge else { return "FAIL: approval race challenge could not be issued" }
    let approveTask = Task {
        await approveCoordinator.approveLocally(challengeID: approveChallenge.id, now: now)
    }
    await approveGate.waitUntilPaused()
    await approveCoordinator.invalidateRequest(requestID: approveChallenge.requestID)
    await approveGate.release()
    check(!(await approveTask.value), "invalidation during approval prevents approval state")

    let declineGate = ApprovalCoordinatorTestGate(targetStage: "decline")
    let declineCoordinator = LocalApprovalCoordinator(beforeLedgerCallForTesting: { stage in
        await declineGate.pauseIfNeeded(stage)
    })
    let declineChallenge = await declineCoordinator.requestApproval(
        requestID: "coordinator-race-decline",
        requirement: requirement,
        binding: binding,
        now: now,
        expiresAt: now.addingTimeInterval(60)
    )
    guard let declineChallenge else { return "FAIL: decline race challenge could not be issued" }
    let declineTask = Task {
        await declineCoordinator.declineLocally(challengeID: declineChallenge.id)
    }
    await declineGate.waitUntilPaused()
    await declineCoordinator.invalidateRequest(requestID: declineChallenge.requestID)
    await declineGate.release()
    check(!(await declineTask.value), "invalidation during decline preserves invalidated state")

    let consumeGate = ApprovalCoordinatorTestGate(targetStage: "consume")
    let consumeCoordinator = LocalApprovalCoordinator(beforeLedgerCallForTesting: { stage in
        await consumeGate.pauseIfNeeded(stage)
    })
    let consumeChallenge = await consumeCoordinator.requestApproval(
        requestID: "coordinator-race-consume",
        requirement: requirement,
        binding: binding,
        now: now,
        expiresAt: now.addingTimeInterval(60)
    )
    guard let consumeChallenge else { return "FAIL: consume race challenge could not be issued" }
    check(await consumeCoordinator.approveLocally(challengeID: consumeChallenge.id, now: now), "consume race fixture approved")
    let consumeTask = Task {
        await consumeCoordinator.consume(
            challengeID: consumeChallenge.id,
            requestID: consumeChallenge.requestID,
            binding: binding,
            now: now
        )
    }
    await consumeGate.waitUntilPaused()
    await consumeCoordinator.invalidateRequest(requestID: consumeChallenge.requestID)
    await consumeGate.release()
    check(!(await consumeTask.value), "invalidation during consume prevents successful consumption")

    let manifestRootIdentity = FileObjectIdentity(
        deviceNumber: 1,
        fileNumber: 10,
        creationTimeNanoseconds: 100
    )
    let manifestRoot = DeletionRootSnapshot(
        rootIdentifier: "approval-manifest-root",
        mountGeneration: "approval-manifest-generation",
        displayName: "Synthetic Volume",
        objectIdentity: manifestRootIdentity
    )
    let manifestTarget = DeletionTargetSnapshot(
        rootIdentifier: manifestRoot.rootIdentifier,
        mountGeneration: manifestRoot.mountGeneration,
        pathComponents: ["selected.txt"],
        parentIdentity: manifestRootIdentity,
        objectIdentity: FileObjectIdentity(deviceNumber: 1, fileNumber: 11, creationTimeNanoseconds: 110),
        kind: .regularFile,
        logicalSize: 64,
        modifiedTimeNanoseconds: 120,
        changeTimeNanoseconds: 130,
        linkIdentifier: 140,
        writeGenerationCount: 150,
        linkCount: 1
    )
    do {
        let manifest = try DeletionManifestBuilder.build(roots: [manifestRoot], targets: [manifestTarget])
        let manifestCoordinator = LocalApprovalCoordinator()
        let manifestChallenge = await manifestCoordinator.requestApproval(
            requestID: "manifest-approval-bridge-check",
            requirement: .permanentDeletion,
            binding: manifest.approvalBinding,
            now: now,
            expiresAt: now.addingTimeInterval(60)
        )
        check(manifestChallenge != nil, "deletion manifest issues a local approval challenge")
        if let manifestChallenge {
            check(manifestChallenge.requirement == .permanentDeletion, "manifest challenge requires permanent-deletion approval")
            check(manifestChallenge.binding == manifest.approvalBinding, "manifest challenge binds the exact digest and target summaries")
            let pending = await manifestCoordinator.pendingChallenges(now: now)
            check(pending.contains(manifestChallenge), "manifest challenge appears in local approval queue")

            let replacementGeneration = "approval-manifest-generation-replacement"
            let replacementRoot = DeletionRootSnapshot(
                rootIdentifier: manifestRoot.rootIdentifier,
                mountGeneration: replacementGeneration,
                displayName: manifestRoot.displayName,
                objectIdentity: manifestRoot.objectIdentity
            )
            let replacementTarget = DeletionTargetSnapshot(
                rootIdentifier: manifestTarget.rootIdentifier,
                mountGeneration: replacementGeneration,
                pathComponents: manifestTarget.pathComponents,
                parentIdentity: manifestTarget.parentIdentity,
                objectIdentity: manifestTarget.objectIdentity,
                kind: manifestTarget.kind,
                logicalSize: manifestTarget.logicalSize,
                modifiedTimeNanoseconds: manifestTarget.modifiedTimeNanoseconds,
                changeTimeNanoseconds: manifestTarget.changeTimeNanoseconds,
                linkIdentifier: manifestTarget.linkIdentifier,
                writeGenerationCount: manifestTarget.writeGenerationCount,
                linkCount: manifestTarget.linkCount
            )
            let replacementManifest = try DeletionManifestBuilder.build(
                roots: [replacementRoot],
                targets: [replacementTarget]
            )
            check(replacementManifest.digest != manifest.digest,
                  "manifest digest changes when only the mounted-volume generation changes")
            check(replacementManifest.approvalBinding != manifest.approvalBinding,
                  "approval binding preserves the mounted-volume generation through the canonical digest")
            check(DeletionManifestBuilder.revalidate(approved: manifest, current: replacementManifest) == .changed,
                  "manifest revalidation rejects an otherwise identical target on a replacement mount generation")
            check(await manifestCoordinator.approveLocally(challengeID: manifestChallenge.id, now: now),
                  "exact manifest challenge can be approved locally")
            let approvalModel = LocalApprovalCenterModel(coordinator: LocalApprovalCoordinator())
            let modelChallenge = await approvalModel.requestPermanentDeletionApproval(for: manifest)
            let modelPendingCount = approvalModel.pendingChallenges.count
            check(modelChallenge != nil && modelPendingCount == 1,
                  "local approval model publishes the manifest-bound challenge")
            if let modelChallenge {
                await approvalModel.invalidateRequest(requestID: modelChallenge.requestID)
                let modelQueueIsEmpty = approvalModel.pendingChallenges.isEmpty
                let modelInvalidationMessage = approvalModel.statusMessage?.contains("mounted generation could not be freshly validated") == true
                check(modelQueueIsEmpty && modelInvalidationMessage,
                      "local approval model invalidates and removes a stale mounted-generation request")
            }
            check(!(await manifestCoordinator.consume(
                challengeID: manifestChallenge.id,
                requestID: manifestChallenge.requestID,
                binding: replacementManifest.approvalBinding,
                now: now
            )), "approved manifest cannot be consumed against a replacement mount generation")
            check(await manifestCoordinator.consume(
                challengeID: manifestChallenge.id,
                requestID: manifestChallenge.requestID,
                binding: manifest.approvalBinding,
                now: now
            ), "approved manifest consumes only with the exact original generation binding")
        }
        let modelCoordinator = LocalApprovalCoordinator()
        let approvalModel = await MainActor.run {
            LocalApprovalCenterModel(coordinator: modelCoordinator)
        }
        let modelChallenge = await approvalModel.requestPermanentDeletionApproval(for: manifest)
        check(modelChallenge != nil, "local approval model requests permanent deletion approval")
        if let modelChallenge {
            check(modelChallenge.binding == manifest.approvalBinding, "local approval model preserves exact manifest binding")
            let isPending = await MainActor.run { approvalModel.pendingChallenges.contains(modelChallenge) }
            check(isPending, "local approval model publishes manifest challenge to approval center")
            let status = await MainActor.run { approvalModel.statusMessage }
            check(status?.contains("No operation was executed") == true, "local approval model states no operation executes")
        }

        // Biometric / Touch ID approval hardening checks using an isolated ephemeral UserDefaults suite.
        let suiteName = "local.shermanst.biometric-check.\(UUID().uuidString)"
        if let testDefaults = UserDefaults(suiteName: suiteName) {
            defer { testDefaults.removePersistentDomain(forName: suiteName) }
            check(LocalApprovalCenterModel.requireBiometricApprovalKey == "requireBiometricApproval",
                  "biometric approval toggle uses exact UserDefaults key requireBiometricApproval")
            check(!testDefaults.bool(forKey: LocalApprovalCenterModel.requireBiometricApprovalKey),
                  "requireBiometricApproval defaults to false")

            final class AuthCounter: @unchecked Sendable {
                private let lock = NSLock()
                var count = 0
                func increment() { lock.lock(); count += 1; lock.unlock() }
                func value() -> Int { lock.lock(); defer { lock.unlock() }; return count }
            }

            // 1. Toggle OFF: approves without invoking biometricAuthenticator.
            let offCounter = AuthCounter()
            let offCoordinator = LocalApprovalCoordinator()
            let offModel = await MainActor.run {
                LocalApprovalCenterModel(
                    coordinator: offCoordinator,
                    defaults: testDefaults,
                    biometricAuthenticator: { _ in offCounter.increment(); return false }
                )
            }
            if let c1 = await offModel.requestOperationApproval(
                requestID: "bio-check-off",
                requirement: requirement,
                binding: binding
            ) {
                await offModel.approve(challengeID: c1.id)
                let status1 = await offModel.decisionStatus(challengeID: c1.id)
                check(offCounter.value() == 0 && status1 == .approved,
                      "when requireBiometricApproval is false, approve does not prompt LocalAuthentication and approves")
            } else {
                check(false, "biometric-off check challenge issued")
            }

            // 2. Toggle ON + auth fails/cancelled: challenge remains pending.
            testDefaults.set(true, forKey: LocalApprovalCenterModel.requireBiometricApprovalKey)
            let failCounter = AuthCounter()
            let failCoordinator = LocalApprovalCoordinator()
            let failModel = await MainActor.run {
                LocalApprovalCenterModel(
                    coordinator: failCoordinator,
                    defaults: testDefaults,
                    biometricAuthenticator: { _ in failCounter.increment(); return false }
                )
            }
            if let c2 = await failModel.requestOperationApproval(
                requestID: "bio-check-fail",
                requirement: requirement,
                binding: binding
            ) {
                await failModel.approve(challengeID: c2.id)
                let status2 = await failModel.decisionStatus(challengeID: c2.id)
                let stillPending = await MainActor.run { failModel.pendingChallenges.contains(where: { $0.id == c2.id }) }
                check(failCounter.value() == 1 && status2 == .pending && stillPending,
                      "when requireBiometricApproval is true and auth fails, challenge remains pending")
            } else {
                check(false, "biometric-fail check challenge issued")
            }

            // 3. Toggle ON + auth succeeds: challenge is approved.
            let passCounter = AuthCounter()
            let passCoordinator = LocalApprovalCoordinator()
            let passModel = await MainActor.run {
                LocalApprovalCenterModel(
                    coordinator: passCoordinator,
                    defaults: testDefaults,
                    biometricAuthenticator: { _ in passCounter.increment(); return true }
                )
            }
            if let c3 = await passModel.requestOperationApproval(
                requestID: "bio-check-pass",
                requirement: requirement,
                binding: binding
            ) {
                await passModel.approve(challengeID: c3.id)
                let status3 = await passModel.decisionStatus(challengeID: c3.id)
                check(passCounter.value() == 1 && status3 == .approved,
                      "when requireBiometricApproval is true and auth succeeds, challenge is approved")
            } else {
                check(false, "biometric-pass check challenge issued")
            }
        }
    } catch {
        check(false, "manifest-to-local-approval bridge: \(error)")
    }

    if failures.isEmpty {
        return "PASS: \(passed) local approval coordinator state-machine checks"
    }
    return "FAIL: \(passed) passed; failed: \(failures.joined(separator: ", "))"
}
#endif
