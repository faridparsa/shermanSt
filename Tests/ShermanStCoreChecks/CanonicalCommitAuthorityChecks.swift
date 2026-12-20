import Foundation
import Darwin
import ShermanStCore

private final class RecordingCancellationHandle: CanonicalEffectExecutionHandle, @unchecked Sendable {
    private let lock = NSLock()
    private var storedRequests = 0
    var requests: Int {
        lock.lock(); defer { lock.unlock() }
        return storedRequests
    }
    func requestCancellation() {
        lock.lock(); storedRequests += 1; lock.unlock()
    }
    func result() async -> CanonicalEffectResult {
        CanonicalEffectResult(outcome: .succeeded, sanitizedSummary: "test operation completed")
    }
}

private final class RecordingCommitStarter: CanonicalEffectStarter, @unchecked Sendable {
    private let lock = NSLock()
    private var storedEffects: [CanonicalCommitEffect] = []
    var result: CanonicalEffectStartResult = .started(RecordingCancellationHandle())
    var entered: DispatchSemaphore?
    var release: DispatchSemaphore?

    var effects: [CanonicalCommitEffect] {
        lock.lock(); defer { lock.unlock() }
        return storedEffects
    }

    func start(_ effect: CanonicalCommitEffect) -> CanonicalEffectStartResult {
        lock.lock(); storedEffects.append(effect); lock.unlock()
        entered?.signal()
        _ = release?.wait(timeout: .now() + 5)
        return result
    }
}

private struct TestCanonicalEffectPlan: CanonicalEffectPlan, Sendable {
    let operationID: String
    let intentFingerprint: String
    let root: CommitRootToken
    let kind: CanonicalEffectKind
    let requiredApprovalBinding: ApprovalBinding?
    let requiredApprovalRequirement: ApprovalRequirement?
    let requiredGrant: CanonicalGrantBinding?
    let planFingerprint: String

    init(
        operationID: String, intentFingerprint: String, root: CommitRootToken,
        kind: CanonicalEffectKind,
        requiredApprovalBinding: ApprovalBinding? = nil,
        requiredApprovalRequirement: ApprovalRequirement? = nil,
        requiredGrant: CanonicalGrantBinding? = nil,
        planFingerprint: String? = nil
    ) {
        self.operationID = operationID
        self.intentFingerprint = intentFingerprint
        self.root = root
        self.kind = kind
        self.requiredApprovalBinding = requiredApprovalBinding
        self.requiredApprovalRequirement = requiredApprovalRequirement
        self.requiredGrant = requiredGrant
        self.planFingerprint = planFingerprint ?? "test-plan-\(operationID)-\(intentFingerprint)"
    }
}

private final class TestCanonicalRootDescriptor: CanonicalRootDescriptor, @unchecked Sendable {
    let identityFingerprint: String
    init(_ identity: String) { identityFingerprint = identity }
}

private final class MutableTestCanonicalRootDescriptor: CanonicalRootDescriptor, @unchecked Sendable {
    var identityFingerprint: String
    init(_ identity: String) { identityFingerprint = identity }
}

private final class MutableTestCanonicalEffectPlan: CanonicalEffectPlan, @unchecked Sendable {
    let operationID: String
    var intentFingerprint: String
    var root: CommitRootToken
    var kind: CanonicalEffectKind
    var requiredApprovalBinding: ApprovalBinding?
    var requiredApprovalRequirement: ApprovalRequirement?
    var requiredGrant: CanonicalGrantBinding?
    var requiredTargetDescriptorIdentity: String?
    var requiredProtectedReadRevision: String?
    var requiredReadDescriptor: (any CanonicalReadDescriptor)?
    var planFingerprint: String

    init(
        operationID: String, intentFingerprint: String, root: CommitRootToken,
        kind: CanonicalEffectKind, requiredApprovalBinding: ApprovalBinding?,
        requiredApprovalRequirement: ApprovalRequirement?, requiredGrant: CanonicalGrantBinding?,
        requiredTargetDescriptorIdentity: String?, requiredProtectedReadRevision: String?,
        planFingerprint: String
    ) {
        self.operationID = operationID
        self.intentFingerprint = intentFingerprint
        self.root = root
        self.kind = kind
        self.requiredApprovalBinding = requiredApprovalBinding
        self.requiredApprovalRequirement = requiredApprovalRequirement
        self.requiredGrant = requiredGrant
        self.requiredTargetDescriptorIdentity = requiredTargetDescriptorIdentity
        self.requiredProtectedReadRevision = requiredProtectedReadRevision
        self.planFingerprint = planFingerprint
    }
}

private final class TestCanonicalReadDescriptor: CanonicalReadDescriptor, @unchecked Sendable {
    let fileDescriptor: Int32
    let identityFingerprint: String
    let rootIdentityFingerprint: String
    init(_ descriptor: Int32, _ identity: String, rootIdentity: String = "read-root-fd") {
        fileDescriptor = descriptor
        identityFingerprint = identity
        rootIdentityFingerprint = rootIdentity
    }
}

private final class MutableTestCanonicalReadDescriptor: CanonicalReadDescriptor, @unchecked Sendable {
    private let lock = NSLock()
    private var storedDescriptor: Int32
    private var storedIdentity: String
    private var storedRootIdentity: String
    init(_ descriptor: Int32, _ identity: String, rootIdentity: String) {
        storedDescriptor = descriptor
        storedIdentity = identity
        storedRootIdentity = rootIdentity
    }
    var fileDescriptor: Int32 { lock.lock(); defer { lock.unlock() }; return storedDescriptor }
    var identityFingerprint: String { lock.lock(); defer { lock.unlock() }; return storedIdentity }
    var rootIdentityFingerprint: String { lock.lock(); defer { lock.unlock() }; return storedRootIdentity }
    func substitute(descriptor: Int32, identity: String, rootIdentity: String) {
        lock.lock(); defer { lock.unlock() }
        storedDescriptor = descriptor
        storedIdentity = identity
        storedRootIdentity = rootIdentity
    }
}

private final class SequenceReadAdapter: ProtectedReadSyscallAdapter, @unchecked Sendable {
    private let lock = NSLock()
    private var outcomes: [ProtectedReadOutcome]
    private var storedCalls: [(Int32, UInt64, Int)] = []
    init(_ outcomes: [ProtectedReadOutcome]) { self.outcomes = outcomes }
    var calls: [(Int32, UInt64, Int)] { lock.lock(); defer { lock.unlock() }; return storedCalls }
    func read(descriptor: Int32, offset: UInt64, maximumBytes: Int) -> ProtectedReadOutcome {
        lock.lock(); defer { lock.unlock() }
        storedCalls.append((descriptor, offset, maximumBytes))
        return outcomes.isEmpty ? .denied : outcomes.removeFirst()
    }
}

private final class ReadClaimResult: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: ProtectedReadClaimOutcome?
    func set(_ value: ProtectedReadClaimOutcome) { lock.lock(); stored = value; lock.unlock() }
    func get() -> ProtectedReadClaimOutcome? { lock.lock(); defer { lock.unlock() }; return stored }
}

private final class RecordingReadAdapter: ProtectedReadSyscallAdapter, @unchecked Sendable {
    private let lock = NSLock()
    private var storedCalls: [(Int32, UInt64, Int)] = []
    var entered: DispatchSemaphore?
    var release: DispatchSemaphore?

    var calls: [(Int32, UInt64, Int)] {
        lock.lock(); defer { lock.unlock() }
        return storedCalls
    }

    func read(descriptor: Int32, offset: UInt64, maximumBytes: Int) -> ProtectedReadOutcome {
        lock.lock(); storedCalls.append((descriptor, offset, maximumBytes)); lock.unlock()
        entered?.signal()
        _ = release?.wait(timeout: .now() + 5)
        return .completed(ProtectedReadResult(bytes: Data([0x41])))
    }
}

private final class BooleanResult: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set(_ newValue: Bool) { lock.lock(); value = newValue; lock.unlock() }
    func get() -> Bool { lock.lock(); defer { lock.unlock() }; return value }
}

private final class CommitDispositionResult: @unchecked Sendable {
    private let lock = NSLock()
    private var value: CanonicalCommitDisposition?
    func set(_ newValue: CanonicalCommitDisposition) { lock.lock(); value = newValue; lock.unlock() }
    func get() -> CanonicalCommitDisposition? { lock.lock(); defer { lock.unlock() }; return value }
}

func runCanonicalCommitAuthorityChecks() -> Int {
    var checks = 0
    func check(_ condition: Bool, _ message: String) {
        require(condition, message)
        checks += 1
    }
    func makeApproval(id: String, requestID: String, fingerprint: String, now: Date, expiresAt: Date) -> ApprovalChallenge {
        ApprovalChallenge(
            id: id,
            requestID: requestID,
            requirement: .criticalSecuritySetting(setting: "local-security-setting"),
            binding: .criticalSetting(name: "local-security-setting", requestedValueSummary: "Enable secure setting", requestedValueFingerprint: fingerprint),
            issuedAt: now,
            expiresAt: expiresAt
        )
    }
    func makeGrant(id: String, revision: UInt64, rootID: String, targetName: String, descriptorIdentity: String, now: Date) -> CanonicalGrantBinding {
        let folder = ScopedLocation(rootIdentifier: rootID, pathComponents: ["Secrets"])
        let target = ScopedLocation(rootIdentifier: rootID, pathComponents: ["Secrets", targetName])
        let grant = SensitiveDataGrant(
            category: .privateKey, folder: folder, purpose: "read-private-key",
            createdAt: now, expiresAt: now.addingTimeInterval(300),
            origin: .localControlPanel, revoked: false
        )
        return CanonicalGrantBinding(id: id, revision: revision, grant: grant, target: target, descriptorIdentity: descriptorIdentity)
    }

    func makeEffect(
        operationID: String, intentFingerprint: String, root: CommitRootToken,
        kind: CanonicalEffectKind,
        requiredApprovalBinding: ApprovalBinding? = nil,
        requiredApprovalRequirement: ApprovalRequirement? = nil,
        requiredGrant: CanonicalGrantBinding? = nil,
        planFingerprint: String? = nil
    ) -> CanonicalCommitEffect {
        let plan = TestCanonicalEffectPlan(
            operationID: operationID, intentFingerprint: intentFingerprint, root: root,
            kind: kind, requiredApprovalBinding: requiredApprovalBinding,
            requiredApprovalRequirement: requiredApprovalRequirement, requiredGrant: requiredGrant,
            planFingerprint: planFingerprint
        )
        return CanonicalCommitEffect(plan: plan)
    }

    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let starter = RecordingCommitStarter()
    let authority = CanonicalCommitAuthority(effectStarter: starter, protectedReadAdapter: RecordingReadAdapter())
    let root = CommitRootToken(id: "root-A", descriptor: TestCanonicalRootDescriptor("descriptor-A"))
    check(authority.applyRootTransition(retiring: [], admitting: [root]), "canonical authority admits a new root generation")
    check(!authority.applyRootTransition(retiring: [], admitting: [root]), "canonical authority rejects duplicate root generation admission")
    let sameIdentityReplacement = CommitRootToken(id: root.id, descriptor: TestCanonicalRootDescriptor("descriptor-A"))
    check(!authority.isRootActive(sameIdentityReplacement), "new descriptor object cannot inherit a root token even with matching identity fingerprint")
    check(!authority.applyRootTransition(retiring: [root.id], admitting: [sameIdentityReplacement]), "invalid retire-and-re-admit transition is rejected atomically")
    check(authority.isRootActive(root), "failed root transition leaves the prior active generation untouched")

    let challenge1 = makeApproval(id: "approval-1", requestID: "operation-1", fingerprint: "intent-1", now: now, expiresAt: now.addingTimeInterval(60))
    let effect = makeEffect(operationID: "operation-1", intentFingerprint: "intent-1", root: root, kind: .metadataOperation, requiredApprovalBinding: challenge1.binding, requiredApprovalRequirement: challenge1.requirement)
    let emptyPlanFingerprintEffect = makeEffect(operationID: "empty-plan-fingerprint", intentFingerprint: "empty-plan-intent", root: root, kind: .metadataOperation, planFingerprint: "")
    check(!authority.prepare(emptyPlanFingerprintEffect, authorization: CanonicalOperationAuthorization()), "canonical authority rejects an operation plan without a stable fingerprint")
    check(authority.issueApproval(challenge1, now: now), "canonical authority issues a bounded typed approval")
    let mismatchedIntentEffect = makeEffect(operationID: "operation-1-intent-mismatch", intentFingerprint: "different-intent", root: root, kind: .metadataOperation, requiredApprovalBinding: challenge1.binding, requiredApprovalRequirement: challenge1.requirement)
    check(!authority.prepare(mismatchedIntentEffect, authorization: CanonicalOperationAuthorization(approvalID: "approval-1", approvalBinding: challenge1.binding, approvalRequirement: challenge1.requirement)), "approval binding fingerprint must match the immutable operation intent")
    let secretBindingA = ApprovalBinding.secretDisclosure(secretReference: "secret:1", secretRevision: "rev:2", destination: "local-recipient", purpose: "backup")
    let secretBindingB = ApprovalBinding.secretDisclosure(secretReference: "secret:1", secretRevision: "rev:2", destination: "different-recipient", purpose: "backup")
    check(secretBindingA.canonicalIntentFingerprint == secretBindingA.canonicalIntentFingerprint && secretBindingA.canonicalIntentFingerprint != secretBindingB.canonicalIntentFingerprint, "secret disclosure fingerprint is stable and binds exact reference, revision, destination, and purpose")
    let duplicateRequestChallenge = makeApproval(id: "approval-duplicate", requestID: "operation-1", fingerprint: "other-intent", now: now, expiresAt: now.addingTimeInterval(60))
    check(!authority.issueApproval(duplicateRequestChallenge, now: now), "canonical authority rejects a second approval challenge for the same request")
    let malformedRequirement = ApprovalChallenge(
        id: "approval-malformed", requestID: "operation-malformed",
        requirement: .criticalSecuritySetting(setting: "different-setting"),
        binding: challenge1.binding, issuedAt: now, expiresAt: now.addingTimeInterval(60)
    )
    check(!authority.issueApproval(malformedRequirement, now: now), "approval requirement must match its typed binding")
    check(authority.approveLocally(id: "approval-1", requestID: "operation-1", binding: challenge1.binding, now: now), "local approval binds exact typed request and action")
    check(authority.prepare(effect, authorization: CanonicalOperationAuthorization(approvalID: "approval-1", approvalBinding: challenge1.binding, approvalRequirement: challenge1.requirement)), "immutable operation is prepared against active root")
    check(authority.commit(operationID: effect.operationID, now: now) == .started, "canonical commit consumes approval and starts typed effect")
    check(starter.effects.count == 1, "successful commit invokes exactly one effect start")
    check(starter.effects.first?.plan.planFingerprint == effect.plan.planFingerprint, "effect starter receives the same immutable plan fingerprint that was prepared")
    // a second commit after a successful start returns the retained disposition.
    check(authority.commit(operationID: effect.operationID, now: now) == .started, "duplicate commit observes the original started disposition without replaying the effect")
    check(starter.effects.count == 1, "duplicate commit never invokes the effect starter twice")
    let genericReadEffect = makeEffect(operationID: "generic-read-start", intentFingerprint: "read-intent", root: root, kind: .protectedRead)
    check(authority.prepare(genericReadEffect, authorization: CanonicalOperationAuthorization()), "protected-read generic-start fixture prepares")
    check(authority.commit(operationID: genericReadEffect.operationID, now: now) == .denied("protected-read-requires-syscall-gate"), "protected reads cannot bypass the one-use syscall gate")

    let mismatchChallenge = makeApproval(id: "approval-mismatch", requestID: "operation-mismatch", fingerprint: "intent-mismatch", now: now, expiresAt: now.addingTimeInterval(60))
    check(authority.issueApproval(mismatchChallenge, now: now), "typed binding mismatch fixture is issued")
    check(authority.approveLocally(id: mismatchChallenge.id, requestID: mismatchChallenge.requestID, binding: mismatchChallenge.binding, now: now), "typed binding mismatch fixture is locally approved")
    let mismatchEffect = makeEffect(operationID: mismatchChallenge.requestID, intentFingerprint: "intent-mismatch", root: root, kind: .metadataOperation, requiredApprovalBinding: mismatchChallenge.binding, requiredApprovalRequirement: mismatchChallenge.requirement)
    let substitutedBinding: ApprovalBinding = .criticalSetting(name: "different-setting", requestedValueSummary: "Enable secure setting", requestedValueFingerprint: "intent-mismatch")
    check(!authority.prepare(mismatchEffect, authorization: CanonicalOperationAuthorization(approvalID: mismatchChallenge.id, approvalBinding: substitutedBinding, approvalRequirement: mismatchChallenge.requirement)), "operation preparation rejects a substituted binding before it can enter the commit queue")
    check(authority.commit(operationID: mismatchEffect.operationID, now: now) == .denied("operation-not-prepared-or-replayed"), "unbound operation cannot reach effect start")

    let challenge2 = makeApproval(id: "approval-2", requestID: "operation-2", fingerprint: "intent-2", now: now, expiresAt: now.addingTimeInterval(60))
    let invalidated = makeEffect(operationID: "operation-2", intentFingerprint: "intent-2", root: root, kind: .metadataOperation, requiredApprovalBinding: challenge2.binding, requiredApprovalRequirement: challenge2.requirement)
    check(authority.issueApproval(challenge2, now: now), "second typed approval fixture is issued")
    check(authority.approveLocally(id: "approval-2", requestID: "operation-2", binding: challenge2.binding, now: now), "second typed approval fixture is approved")
    authority.invalidateApproval(id: "approval-2")
    check(authority.prepare(invalidated, authorization: CanonicalOperationAuthorization(approvalID: "approval-2", approvalBinding: challenge2.binding, approvalRequirement: challenge2.requirement)), "invalidated operation can be represented but not committed")
    check(authority.commit(operationID: invalidated.operationID, now: now) == .denied("approval-missing-expired-or-mismatched"), "invalidation before commit denies effect start")

    let grant = makeGrant(id: "grant-1", revision: 1, rootID: "root-A", targetName: "private-key", descriptorIdentity: "descriptor-A", now: now)
    check(authority.installGrant(grant, now: now), "canonical authority installs a typed locally provisioned grant binding")
    let remoteGrantValue = SensitiveDataGrant(category: grant.grant.category, folder: grant.grant.folder, purpose: grant.grant.purpose, createdAt: now, expiresAt: now.addingTimeInterval(300), origin: .remoteRequest, revoked: false)
    let remoteGrant = CanonicalGrantBinding(id: "remote-grant", revision: 1, grant: remoteGrantValue, target: grant.target, descriptorIdentity: "descriptor-A")
    check(!authority.installGrant(remoteGrant, now: now), "remote-origin grant cannot enter canonical local grant authority")
    let outOfScopeTarget = ScopedLocation(rootIdentifier: "root-A", pathComponents: ["Outside", "private-key"])
    let outOfScopeGrant = CanonicalGrantBinding(id: "out-of-scope-grant", revision: 1, grant: grant.grant, target: outOfScopeTarget, descriptorIdentity: "descriptor-A")
    check(!authority.installGrant(outOfScopeGrant, now: now), "grant target must be component-wise inside its approved folder scope")
    let substitutedGrantTarget = ScopedLocation(rootIdentifier: "root-A", pathComponents: ["Secrets", "different-key"])
    let substitutedGrant = CanonicalGrantBinding(id: grant.id, revision: grant.revision, grant: grant.grant, target: substitutedGrantTarget, descriptorIdentity: grant.descriptorIdentity)
    let substitutedGrantEffect = makeEffect(operationID: "operation-3-substituted", intentFingerprint: "intent-3-substituted", root: root, kind: .metadataOperation, requiredGrant: substitutedGrant)
    check(authority.prepare(substitutedGrantEffect, authorization: CanonicalOperationAuthorization(grant: substitutedGrant)), "same-scope substituted grant target can be represented for commit-time validation")
    check(authority.commit(operationID: substitutedGrantEffect.operationID, now: now) == .denied("grant-missing-revoked-expired-or-mismatched"), "commit rejects a target different from the exact target retained in the canonical grant record")

    // every retained evidence field is snapshotted at prepare. A
    // mutable reference plan cannot rewrite digest, policy, approval, grant,
    // root, descriptor, target, or content revision before commit.
    let evidenceStarter = RecordingCommitStarter()
    let evidenceAuthority = CanonicalCommitAuthority(effectStarter: evidenceStarter, protectedReadAdapter: RecordingReadAdapter())
    let mutableRootDescriptor = MutableTestCanonicalRootDescriptor("case-10-root-descriptor")
    let evidenceRoot = CommitRootToken(id: "case-10-root", descriptor: mutableRootDescriptor)
    let alternateEvidenceRoot = CommitRootToken(id: "case-10-alternate-root", descriptor: TestCanonicalRootDescriptor("case-10-alternate-descriptor"))
    check(evidenceAuthority.applyRootTransition(retiring: [], admitting: [evidenceRoot, alternateEvidenceRoot]), "both evidence-mutation roots are admitted")
    let evidenceGrant = makeGrant(id: "case-10-grant", revision: 1, rootID: evidenceRoot.id, targetName: "private-key", descriptorIdentity: evidenceRoot.descriptorIdentity, now: now)
    check(evidenceAuthority.installGrant(evidenceGrant, now: now), "evidence-mutation grant is installed")
    let evidenceApproval = makeApproval(id: "case-10-approval", requestID: "case-10-operation", fingerprint: "case-10-intent", now: now, expiresAt: now.addingTimeInterval(60))
    check(evidenceAuthority.issueApproval(evidenceApproval, now: now), "evidence-mutation approval is issued")
    check(evidenceAuthority.approveLocally(id: evidenceApproval.id, requestID: evidenceApproval.requestID, binding: evidenceApproval.binding, now: now), "evidence-mutation approval is locally approved")
    let evidencePlan = MutableTestCanonicalEffectPlan(
        operationID: evidenceApproval.requestID, intentFingerprint: "case-10-intent",
        root: evidenceRoot, kind: .metadataOperation,
        requiredApprovalBinding: evidenceApproval.binding,
        requiredApprovalRequirement: evidenceApproval.requirement,
        requiredGrant: evidenceGrant,
        requiredTargetDescriptorIdentity: "approved-target-descriptor",
        requiredProtectedReadRevision: "approved-content-revision",
        planFingerprint: "approved-policy-evidence"
    )
    let evidenceEffect = CanonicalCommitEffect(plan: evidencePlan)
    let evidenceAuthorization = CanonicalOperationAuthorization(
        approvalID: evidenceApproval.id, approvalBinding: evidenceApproval.binding,
        approvalRequirement: evidenceApproval.requirement, grant: evidenceGrant
    )
    check(evidenceAuthority.prepare(evidenceEffect, authorization: evidenceAuthorization), "immutable evidence plan is prepared")

    evidencePlan.intentFingerprint = "mutated-digest"
    check(evidenceAuthority.commit(operationID: evidencePlan.operationID, now: now) == .denied("operation-plan-mutated"), "changed request digest is rejected before effect start")
    evidencePlan.intentFingerprint = "case-10-intent"

    evidencePlan.planFingerprint = "mutated-policy-evidence"
    check(evidenceAuthority.commit(operationID: evidencePlan.operationID, now: now) == .denied("operation-plan-mutated"), "changed policy/plan evidence fingerprint is rejected")
    evidencePlan.planFingerprint = "approved-policy-evidence"

    evidencePlan.root = alternateEvidenceRoot
    check(evidenceAuthority.commit(operationID: evidencePlan.operationID, now: now) == .denied("operation-plan-mutated"), "changed root generation is rejected")
    evidencePlan.root = evidenceRoot

    evidencePlan.requiredApprovalBinding = .criticalSetting(
        name: "different-setting", requestedValueSummary: "Enable secure setting",
        requestedValueFingerprint: "case-10-intent"
    )
    check(evidenceAuthority.commit(operationID: evidencePlan.operationID, now: now) == .denied("operation-plan-mutated"), "changed approval binding is rejected")
    evidencePlan.requiredApprovalBinding = evidenceApproval.binding

    evidencePlan.requiredApprovalRequirement = .criticalSecuritySetting(setting: "different-setting")
    check(evidenceAuthority.commit(operationID: evidencePlan.operationID, now: now) == .denied("operation-plan-mutated"), "changed approval requirement is rejected")
    evidencePlan.requiredApprovalRequirement = evidenceApproval.requirement

    let changedGrantRevision = CanonicalGrantBinding(
        id: evidenceGrant.id, revision: evidenceGrant.revision + 1,
        grant: evidenceGrant.grant, target: evidenceGrant.target,
        descriptorIdentity: evidenceGrant.descriptorIdentity
    )
    evidencePlan.requiredGrant = changedGrantRevision
    check(evidenceAuthority.commit(operationID: evidencePlan.operationID, now: now) == .denied("operation-plan-mutated"), "changed grant revision is rejected")
    evidencePlan.requiredGrant = evidenceGrant

    let changedGrantTarget = ScopedLocation(rootIdentifier: evidenceRoot.id, pathComponents: ["Secrets", "other-key"])
    evidencePlan.requiredGrant = CanonicalGrantBinding(
        id: evidenceGrant.id, revision: evidenceGrant.revision,
        grant: evidenceGrant.grant, target: changedGrantTarget,
        descriptorIdentity: evidenceGrant.descriptorIdentity
    )
    check(evidenceAuthority.commit(operationID: evidencePlan.operationID, now: now) == .denied("operation-plan-mutated"), "changed canonical target identity is rejected")
    evidencePlan.requiredGrant = evidenceGrant

    evidencePlan.requiredGrant = CanonicalGrantBinding(
        id: evidenceGrant.id, revision: evidenceGrant.revision,
        grant: evidenceGrant.grant, target: evidenceGrant.target,
        descriptorIdentity: "substituted-grant-descriptor"
    )
    check(evidenceAuthority.commit(operationID: evidencePlan.operationID, now: now) == .denied("operation-plan-mutated"), "changed grant descriptor identity is rejected")
    evidencePlan.requiredGrant = evidenceGrant

    evidencePlan.requiredTargetDescriptorIdentity = "substituted-target-descriptor"
    check(evidenceAuthority.commit(operationID: evidencePlan.operationID, now: now) == .denied("operation-plan-mutated"), "changed target descriptor evidence is rejected")
    evidencePlan.requiredTargetDescriptorIdentity = "approved-target-descriptor"

    evidencePlan.requiredProtectedReadRevision = "substituted-content-revision"
    check(evidenceAuthority.commit(operationID: evidencePlan.operationID, now: now) == .denied("operation-plan-mutated"), "changed protected content revision evidence is rejected")
    evidencePlan.requiredProtectedReadRevision = "approved-content-revision"

    mutableRootDescriptor.identityFingerprint = "mutated-root-descriptor-identity"
    check(evidenceAuthority.commit(operationID: evidencePlan.operationID, now: now) == .denied("operation-plan-mutated"), "mutated descriptor identity behind the same root token is rejected")
    mutableRootDescriptor.identityFingerprint = "case-10-root-descriptor"

    check(evidenceAuthority.commit(operationID: evidencePlan.operationID, now: now) == .started,
          "restoring the exact immutable evidence permits the original prepared operation")
    check(evidenceStarter.effects.count == 1, "evidence mutation attempts never create additional starts")

    // The protected-read preparation path bypasses commit(), so it must apply
    // the same immutable plan snapshot before consuming disclosure approval.
    let protectedMutationAdapter = RecordingReadAdapter()
    let protectedMutationAuthority = CanonicalCommitAuthority(
        effectStarter: RecordingCommitStarter(),
        protectedReadAdapter: protectedMutationAdapter
    )
    let protectedMutationRoot = CommitRootToken(
        id: "case-10-protected-root",
        descriptor: TestCanonicalRootDescriptor("case-10-protected-root-descriptor")
    )
    check(protectedMutationAuthority.applyRootTransition(
        retiring: [], admitting: [protectedMutationRoot]
    ), "protected-read mutation root is admitted")
    let protectedMutationGrant = makeGrant(
        id: "case-10-protected-grant", revision: 1,
        rootID: protectedMutationRoot.id, targetName: "private-key",
        descriptorIdentity: protectedMutationRoot.descriptorIdentity, now: now
    )
    check(protectedMutationAuthority.installGrant(protectedMutationGrant, now: now),
          "protected-read mutation grant is installed")
    let protectedMutationTargetReference = protectedMutationRoot.id + "/Secrets/private-key"
    let protectedMutationBinding = ApprovalBinding.secretDisclosure(
        secretReference: protectedMutationTargetReference,
        secretRevision: "approved-secret-revision",
        destination: "local-recipient", purpose: "read-private-key"
    )
    let protectedMutationRequirement = ApprovalRequirement.secretDisclosure(
        destination: "local-recipient", purpose: "read-private-key"
    )
    let protectedMutationApproval = ApprovalChallenge(
        id: "case-10-protected-approval", requestID: "case-10-protected-operation",
        requirement: protectedMutationRequirement, binding: protectedMutationBinding,
        issuedAt: now, expiresAt: now.addingTimeInterval(60)
    )
    check(protectedMutationAuthority.issueApproval(protectedMutationApproval, now: now),
          "protected-read disclosure approval is issued")
    check(protectedMutationAuthority.approveLocally(
        id: protectedMutationApproval.id,
        requestID: protectedMutationApproval.requestID,
        binding: protectedMutationBinding, now: now
    ), "protected-read disclosure approval is locally approved")
    let protectedMutationDescriptor = TestCanonicalReadDescriptor(
        987, "case-10-protected-target-descriptor",
        rootIdentity: protectedMutationRoot.descriptorIdentity
    )
    let protectedMutationPlan = MutableTestCanonicalEffectPlan(
        operationID: protectedMutationApproval.requestID,
        intentFingerprint: protectedMutationBinding.canonicalIntentFingerprint,
        root: protectedMutationRoot, kind: .protectedRead,
        requiredApprovalBinding: protectedMutationBinding,
        requiredApprovalRequirement: protectedMutationRequirement,
        requiredGrant: protectedMutationGrant,
        requiredTargetDescriptorIdentity: "case-10-protected-target-descriptor",
        requiredProtectedReadRevision: "approved-secret-revision",
        planFingerprint: "approved-protected-read-policy"
    )
    protectedMutationPlan.requiredReadDescriptor = protectedMutationDescriptor
    let protectedMutationEffect = CanonicalCommitEffect(plan: protectedMutationPlan)
    check(protectedMutationAuthority.prepare(
        protectedMutationEffect,
        authorization: CanonicalOperationAuthorization(
            approvalID: protectedMutationApproval.id,
            approvalBinding: protectedMutationBinding,
            approvalRequirement: protectedMutationRequirement,
            grant: protectedMutationGrant
        )
    ), "protected-read effect prepares with immutable evidence")
    let substitutedProtectedMutationDescriptor = TestCanonicalReadDescriptor(
        988, "case-10-protected-target-descriptor",
        rootIdentity: protectedMutationRoot.descriptorIdentity
    )
    protectedMutationPlan.planFingerprint = "mutated-protected-read-policy"
    check(!protectedMutationAuthority.prepareApprovedProtectedRead(
        operationID: protectedMutationPlan.operationID,
        grantID: protectedMutationGrant.id, root: protectedMutationRoot,
        descriptor: protectedMutationDescriptor, target: protectedMutationGrant.target,
        purpose: protectedMutationGrant.grant.purpose, maximumBytes: 32, now: now
    ), "protected-read gate rejects mutated policy fingerprint before consuming approval")
    protectedMutationPlan.planFingerprint = "approved-protected-read-policy"
    protectedMutationPlan.requiredReadDescriptor = substitutedProtectedMutationDescriptor
    check(!protectedMutationAuthority.prepareApprovedProtectedRead(
        operationID: protectedMutationPlan.operationID,
        grantID: protectedMutationGrant.id, root: protectedMutationRoot,
        descriptor: substitutedProtectedMutationDescriptor, target: protectedMutationGrant.target,
        purpose: protectedMutationGrant.grant.purpose, maximumBytes: 32, now: now
    ), "protected-read snapshot rejects mutation of the retained descriptor object")
    protectedMutationPlan.requiredReadDescriptor = protectedMutationDescriptor
    check(!protectedMutationAuthority.prepareApprovedProtectedRead(
        operationID: protectedMutationPlan.operationID,
        grantID: protectedMutationGrant.id, root: protectedMutationRoot,
        descriptor: substitutedProtectedMutationDescriptor, target: protectedMutationGrant.target,
        purpose: protectedMutationGrant.grant.purpose, maximumBytes: 32, now: now
    ), "protected-read gate rejects same-identity descriptor-object substitution")
    check(protectedMutationAuthority.prepareApprovedProtectedRead(
        operationID: protectedMutationPlan.operationID,
        grantID: protectedMutationGrant.id, root: protectedMutationRoot,
        descriptor: protectedMutationDescriptor, target: protectedMutationGrant.target,
        purpose: protectedMutationGrant.grant.purpose, maximumBytes: 32, now: now
    ), "exact protected-read evidence can consume approval after mutation rejection")
    check(protectedMutationAdapter.calls.isEmpty,
          "plan mutation rejection occurs before any protected-read syscall")
    let revokedEffect = makeEffect(operationID: "operation-3", intentFingerprint: "intent-3", root: root, kind: .metadataOperation, requiredGrant: grant)
    check(authority.prepare(revokedEffect, authorization: CanonicalOperationAuthorization(grant: grant)), "grant-bound operation prepares")
    check(authority.revokeGrant(id: grant.id), "grant revocation advances canonical revision")
    check(authority.commit(operationID: revokedEffect.operationID, now: now) == .denied("operation-not-prepared-or-replayed"), "grant revocation invalidates the prepared operation before commit")

    let wrongGrant = makeGrant(id: "missing-grant", revision: 1, rootID: "root-A", targetName: "private-key", descriptorIdentity: "descriptor-A", now: now)
    let challenge4 = makeApproval(id: "approval-4", requestID: "operation-4", fingerprint: "intent-4", now: now, expiresAt: now.addingTimeInterval(60))
    let combinedA = makeEffect(operationID: "operation-4", intentFingerprint: "intent-4", root: root, kind: .metadataOperation, requiredApprovalBinding: challenge4.binding, requiredApprovalRequirement: challenge4.requirement, requiredGrant: wrongGrant)
    check(authority.issueApproval(challenge4, now: now), "combined authorization typed approval is issued")
    check(authority.approveLocally(id: "approval-4", requestID: "operation-4", binding: challenge4.binding, now: now), "combined authorization typed approval is approved")
    check(authority.prepare(combinedA, authorization: CanonicalOperationAuthorization(approvalID: "approval-4", approvalBinding: challenge4.binding, approvalRequirement: challenge4.requirement, grant: wrongGrant)), "combined authorization operation prepares")
    check(authority.commit(operationID: combinedA.operationID, now: now) == .denied("grant-missing-revoked-expired-or-mismatched"), "grant failure denies before consuming approval")
    check(authority.installGrant(wrongGrant, now: now), "correcting the missing grant does not require replacing the approved request")
    check(authority.commit(operationID: combinedA.operationID, now: now) == .started, "approval remains usable after a separate grant validation failure")

    let retiredRoot = CommitRootToken(id: "root-B", descriptor: TestCanonicalRootDescriptor("descriptor-B"))
    check(authority.applyRootTransition(retiring: [], admitting: [retiredRoot]), "second root generation is admitted")
    let retiredEffect = makeEffect(operationID: "operation-5", intentFingerprint: "intent-5", root: retiredRoot, kind: .terminalSpawn)
    check(authority.prepare(retiredEffect, authorization: CanonicalOperationAuthorization()), "operation prepares against second root")
    check(authority.applyRootTransition(retiring: [retiredRoot.id], admitting: []), "root retirement is published atomically")
    check(authority.commit(operationID: retiredEffect.operationID, now: now) == .denied("operation-not-prepared-or-replayed"), "retirement invalidates prepared operation before effect start")
    check(!authority.applyRootTransition(retiring: [], admitting: [retiredRoot]), "retired generation token can never be reactivated")

    let raceStarter = RecordingCommitStarter()
    let raceAuthority = CanonicalCommitAuthority(effectStarter: raceStarter, protectedReadAdapter: RecordingReadAdapter())
    let raceRoot = CommitRootToken(id: "root-C", descriptor: TestCanonicalRootDescriptor("descriptor-C"))
    check(raceAuthority.applyRootTransition(retiring: [], admitting: [raceRoot]), "race fixture root is admitted")
    let raceEffect = makeEffect(operationID: "operation-6", intentFingerprint: "intent-6", root: raceRoot, kind: .terminalSpawn)
    check(raceAuthority.prepare(raceEffect, authorization: CanonicalOperationAuthorization()), "race fixture operation prepares")
    let blockingStarter = raceStarter
    let entered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    blockingStarter.entered = entered
    blockingStarter.release = release
    let commitResult = BooleanResult()
    DispatchQueue.global().async {
        commitResult.set(raceAuthority.commit(operationID: raceEffect.operationID, now: now) == .started)
    }
    check(entered.wait(timeout: .now() + 2) == .success, "commit reaches synchronous start while holding canonical state lock")
    let retirementDone = DispatchSemaphore(value: 0)
    DispatchQueue.global().async {
        _ = raceAuthority.applyRootTransition(retiring: [raceRoot.id], admitting: [])
        retirementDone.signal()
    }
    check(retirementDone.wait(timeout: .now() + 0.05) == .timedOut, "retirement cannot overtake an already-linearized synchronous effect start")
    release.signal()
    check(retirementDone.wait(timeout: .now() + 2) == .success, "root retirement proceeds immediately after synchronous start returns")
    check(commitResult.get(), "effect start ordered first completes before root retirement")
    check(raceAuthority.commit(operationID: raceEffect.operationID, now: now) == .started, "post-retirement duplicate observes the already-linearized start disposition")
    check(raceStarter.effects.count == 1, "post-retirement duplicate cannot create a second start")

    let duplicateStarter = RecordingCommitStarter()
    let duplicateAuthority = CanonicalCommitAuthority(effectStarter: duplicateStarter, protectedReadAdapter: RecordingReadAdapter())
    let duplicateRoot = CommitRootToken(id: "root-duplicate-race", descriptor: TestCanonicalRootDescriptor("descriptor-duplicate-race"))
    check(duplicateAuthority.applyRootTransition(retiring: [], admitting: [duplicateRoot]), "duplicate-commit race root is admitted")
    let duplicateEffect = makeEffect(operationID: "operation-duplicate-race", intentFingerprint: "intent-duplicate-race", root: duplicateRoot, kind: .terminalSpawn)
    check(duplicateAuthority.prepare(duplicateEffect, authorization: CanonicalOperationAuthorization()), "duplicate-commit race operation prepares")
    let duplicateEntered = DispatchSemaphore(value: 0)
    let duplicateRelease = DispatchSemaphore(value: 0)
    duplicateStarter.entered = duplicateEntered
    duplicateStarter.release = duplicateRelease
    let firstDisposition = CommitDispositionResult()
    let secondDisposition = CommitDispositionResult()
    DispatchQueue.global().async {
        firstDisposition.set(duplicateAuthority.commit(operationID: duplicateEffect.operationID, now: now))
    }
    check(duplicateEntered.wait(timeout: .now() + 2) == .success, "first duplicate-race caller enters the synchronous starter")
    let secondReady = DispatchSemaphore(value: 0)
    let secondFinished = DispatchSemaphore(value: 0)
    DispatchQueue.global().async {
        secondReady.signal()
        secondDisposition.set(duplicateAuthority.commit(operationID: duplicateEffect.operationID, now: now))
        secondFinished.signal()
    }
    check(secondReady.wait(timeout: .now() + 2) == .success, "second duplicate-race caller is released toward the authority")
    duplicateRelease.signal()
    check(secondFinished.wait(timeout: .now() + 2) == .success, "second duplicate-race caller observes the first commit result")
    check(firstDisposition.get() == .started && secondDisposition.get() == .started, "racing duplicate callers observe the same stored start disposition")
    check(duplicateStarter.effects.count == 1, "racing duplicate callers produce exactly one effect start")

    // approval invalidation must serialize after a start that has already entered the synchronous adapter.
    let approvalRaceStarter = RecordingCommitStarter()
    let approvalRaceAuthority = CanonicalCommitAuthority(effectStarter: approvalRaceStarter, protectedReadAdapter: RecordingReadAdapter())
    let approvalRaceRoot = CommitRootToken(id: "approval-race-root", descriptor: TestCanonicalRootDescriptor("approval-race-descriptor"))
    check(approvalRaceAuthority.applyRootTransition(retiring: [], admitting: [approvalRaceRoot]), "approval-race root is admitted")
    let approvalRaceChallenge = makeApproval(id: "approval-race", requestID: "approval-race-operation", fingerprint: "approval-race-intent", now: now, expiresAt: now.addingTimeInterval(60))
    check(approvalRaceAuthority.issueApproval(approvalRaceChallenge, now: now), "approval-race challenge is issued")
    check(approvalRaceAuthority.approveLocally(id: approvalRaceChallenge.id, requestID: approvalRaceChallenge.requestID, binding: approvalRaceChallenge.binding, now: now), "approval-race challenge is approved")
    let approvalRaceEffect = makeEffect(operationID: approvalRaceChallenge.requestID, intentFingerprint: "approval-race-intent", root: approvalRaceRoot, kind: .metadataOperation, requiredApprovalBinding: approvalRaceChallenge.binding, requiredApprovalRequirement: approvalRaceChallenge.requirement)
    check(approvalRaceAuthority.prepare(approvalRaceEffect, authorization: CanonicalOperationAuthorization(approvalID: approvalRaceChallenge.id, approvalBinding: approvalRaceChallenge.binding, approvalRequirement: approvalRaceChallenge.requirement)), "approval-race operation is prepared")
    let approvalStartEntered = DispatchSemaphore(value: 0)
    let approvalStartRelease = DispatchSemaphore(value: 0)
    approvalRaceStarter.entered = approvalStartEntered
    approvalRaceStarter.release = approvalStartRelease
    let approvalCommitFinished = DispatchSemaphore(value: 0)
    let approvalCommitResult = CommitDispositionResult()
    DispatchQueue.global().async {
        approvalCommitResult.set(approvalRaceAuthority.commit(operationID: approvalRaceEffect.operationID, now: now))
        approvalCommitFinished.signal()
    }
    check(approvalStartEntered.wait(timeout: .now() + 2) == .success, "commit enters the synchronous starter before invalidation")
    let approvalInvalidationFinished = DispatchSemaphore(value: 0)
    DispatchQueue.global().async {
        approvalRaceAuthority.invalidateApproval(id: approvalRaceChallenge.id)
        approvalInvalidationFinished.signal()
    }
    check(approvalInvalidationFinished.wait(timeout: .now() + 0.05) == .timedOut, "invalidation cannot overtake the lock-held synchronous start")
    approvalStartRelease.signal()
    check(approvalCommitFinished.wait(timeout: .now() + 2) == .success, "synchronous start finishes before invalidation")
    check(approvalInvalidationFinished.wait(timeout: .now() + 2) == .success, "queued invalidation applies immediately after start")
    check(approvalCommitResult.get() == .started, "start disposition remains committed after later invalidation")
    check(approvalRaceAuthority.commit(operationID: approvalRaceEffect.operationID, now: now) == .started && approvalRaceStarter.effects.count == 1, "duplicate after invalidation returns the stored disposition without a second start")

    // retirement cannot overtake the lock-held start linearization point.
    let rootRaceStarter = RecordingCommitStarter()
    let rootRaceAuthority = CanonicalCommitAuthority(effectStarter: rootRaceStarter, protectedReadAdapter: RecordingReadAdapter())
    let rootRaceToken = CommitRootToken(id: "root-commit-race", descriptor: TestCanonicalRootDescriptor("root-commit-race-fd"))
    check(rootRaceAuthority.applyRootTransition(retiring: [], admitting: [rootRaceToken]), "root generation is admitted")
    let rootRaceEffect = makeEffect(operationID: "root-commit-race-operation", intentFingerprint: "root-commit-race-intent", root: rootRaceToken, kind: .terminalSpawn)
    check(rootRaceAuthority.prepare(rootRaceEffect, authorization: CanonicalOperationAuthorization()), "root-bound operation is prepared")
    let rootStartEntered = DispatchSemaphore(value: 0)
    let rootStartRelease = DispatchSemaphore(value: 0)
    rootRaceStarter.entered = rootStartEntered
    rootRaceStarter.release = rootStartRelease
    let rootCommitFinished = DispatchSemaphore(value: 0)
    let rootCommitResult = CommitDispositionResult()
    DispatchQueue.global().async {
        rootCommitResult.set(rootRaceAuthority.commit(operationID: rootRaceEffect.operationID, now: now))
        rootCommitFinished.signal()
    }
    check(rootStartEntered.wait(timeout: .now() + 2) == .success, "commit enters starter while root remains active")
    let rootRetirementFinished = DispatchSemaphore(value: 0)
    let rootRetirementResult = BooleanResult()
    DispatchQueue.global().async {
        rootRetirementResult.set(rootRaceAuthority.applyRootTransition(retiring: [rootRaceToken.id], admitting: []))
        rootRetirementFinished.signal()
    }
    check(rootRetirementFinished.wait(timeout: .now() + 0.05) == .timedOut, "root retirement waits behind the synchronous start")
    rootStartRelease.signal()
    check(rootCommitFinished.wait(timeout: .now() + 2) == .success, "start resolves before root retirement")
    check(rootRetirementFinished.wait(timeout: .now() + 2) == .success && rootRetirementResult.get(), "root retires immediately after start linearizes")
    check(rootCommitResult.get() == .started && rootRaceStarter.effects.count == 1, "committed start remains exactly once after retirement")
    check(rootRaceAuthority.commit(operationID: rootRaceEffect.operationID, now: now) == .started && rootRaceStarter.effects.count == 1, "duplicate after retirement observes the first disposition")

    // approval expiry is evaluated at commit, not only at preparation.
    let expiredApprovalStarter = RecordingCommitStarter()
    let expiredApprovalAuthority = CanonicalCommitAuthority(effectStarter: expiredApprovalStarter, protectedReadAdapter: RecordingReadAdapter())
    let expiredApprovalRoot = CommitRootToken(id: "expired-approval-root", descriptor: TestCanonicalRootDescriptor("expired-approval-descriptor"))
    check(expiredApprovalAuthority.applyRootTransition(retiring: [], admitting: [expiredApprovalRoot]), "expired-approval root is admitted")
    let expiringChallenge = makeApproval(id: "expiring-approval", requestID: "expiring-operation", fingerprint: "expiring-intent", now: now, expiresAt: now.addingTimeInterval(1))
    check(expiredApprovalAuthority.issueApproval(expiringChallenge, now: now), "short-lived approval is issued")
    check(expiredApprovalAuthority.approveLocally(id: expiringChallenge.id, requestID: expiringChallenge.requestID, binding: expiringChallenge.binding, now: now), "short-lived approval is approved")
    let expiringEffect = makeEffect(operationID: expiringChallenge.requestID, intentFingerprint: "expiring-intent", root: expiredApprovalRoot, kind: .metadataOperation, requiredApprovalBinding: expiringChallenge.binding, requiredApprovalRequirement: expiringChallenge.requirement)
    check(expiredApprovalAuthority.prepare(expiringEffect, authorization: CanonicalOperationAuthorization(approvalID: expiringChallenge.id, approvalBinding: expiringChallenge.binding, approvalRequirement: expiringChallenge.requirement)), "operation prepares before approval expiry")
    check(expiredApprovalAuthority.commit(operationID: expiringEffect.operationID, now: now.addingTimeInterval(2)) == .denied("approval-missing-expired-or-mismatched"), "expired approval is denied at final commit")
    check(expiredApprovalStarter.effects.isEmpty, "expired approval produces no adapter start")

    // one request/operation ID cannot be rebound to a different immutable intent.
    let intentSubstitutionStarter = RecordingCommitStarter()
    let intentSubstitutionAuthority = CanonicalCommitAuthority(effectStarter: intentSubstitutionStarter, protectedReadAdapter: RecordingReadAdapter())
    let intentSubstitutionRoot = CommitRootToken(id: "intent-substitution-root", descriptor: TestCanonicalRootDescriptor("intent-substitution-descriptor"))
    check(intentSubstitutionAuthority.applyRootTransition(retiring: [], admitting: [intentSubstitutionRoot]), "intent-substitution root is admitted")
    let originalIntentEffect = makeEffect(operationID: "same-request-id", intentFingerprint: "original-intent", root: intentSubstitutionRoot, kind: .metadataOperation, planFingerprint: "original-plan")
    let substitutedIntentEffect = makeEffect(operationID: "same-request-id", intentFingerprint: "substituted-intent", root: intentSubstitutionRoot, kind: .metadataOperation, planFingerprint: "substituted-plan")
    check(intentSubstitutionAuthority.prepare(originalIntentEffect, authorization: CanonicalOperationAuthorization()), "original intent is prepared")
    check(!intentSubstitutionAuthority.prepare(substitutedIntentEffect, authorization: CanonicalOperationAuthorization()), "different payload/plan under the same request ID is rejected")
    check(intentSubstitutionAuthority.commit(operationID: originalIntentEffect.operationID, now: now) == .started, "original immutable intent remains authoritative")
    check(intentSubstitutionStarter.effects.count == 1, "intent substitution cannot produce a second start")

    // the same mount identity must enter through a new generation and fresh operation approval.
    let generationStarter = RecordingCommitStarter()
    let generationAuthority = CanonicalCommitAuthority(effectStarter: generationStarter, protectedReadAdapter: RecordingReadAdapter())
    let oldGeneration = CommitRootToken(id: "mount-generation-old", descriptor: TestCanonicalRootDescriptor("stable-mount-identity"))
    check(generationAuthority.applyRootTransition(retiring: [], admitting: [oldGeneration]), "original mount generation is admitted")
    let oldGenerationEffect = makeEffect(operationID: "old-generation-operation", intentFingerprint: "old-generation-intent", root: oldGeneration, kind: .metadataOperation)
    check(generationAuthority.prepare(oldGenerationEffect, authorization: CanonicalOperationAuthorization()), "old generation operation is prepared")
    let newGeneration = CommitRootToken(id: "mount-generation-new", descriptor: TestCanonicalRootDescriptor("stable-mount-identity"))
    check(generationAuthority.applyRootTransition(retiring: [oldGeneration.id], admitting: [newGeneration]), "same mount identity is admitted only under a fresh generation ID")
    check(!generationAuthority.isRootActive(oldGeneration) && generationAuthority.isRootActive(newGeneration), "old generation remains retired while new generation is active")
    check(generationAuthority.commit(operationID: oldGenerationEffect.operationID, now: now) == .denied("operation-not-prepared-or-replayed"), "old operation record cannot cross the generation replacement")
    let newGenerationChallenge = makeApproval(id: "new-generation-approval", requestID: "new-generation-operation", fingerprint: "new-generation-intent", now: now, expiresAt: now.addingTimeInterval(60))
    check(generationAuthority.issueApproval(newGenerationChallenge, now: now), "new generation requires a fresh approval challenge")
    check(generationAuthority.approveLocally(id: newGenerationChallenge.id, requestID: newGenerationChallenge.requestID, binding: newGenerationChallenge.binding, now: now), "new generation approval is local and exact")
    let newGenerationEffect = makeEffect(operationID: newGenerationChallenge.requestID, intentFingerprint: "new-generation-intent", root: newGeneration, kind: .metadataOperation, requiredApprovalBinding: newGenerationChallenge.binding, requiredApprovalRequirement: newGenerationChallenge.requirement)
    check(generationAuthority.prepare(newGenerationEffect, authorization: CanonicalOperationAuthorization(approvalID: newGenerationChallenge.id, approvalBinding: newGenerationChallenge.binding, approvalRequirement: newGenerationChallenge.requirement)), "new generation operation is prepared with its new token")
    check(generationAuthority.commit(operationID: newGenerationEffect.operationID, now: now) == .started, "only the new generation operation may start")
    check(generationStarter.effects.count == 1, "generation replacement produces one new-generation start")

    // a same-category grant reissue cannot inherit the old operation's authorization.
    let grantReissueStarter = RecordingCommitStarter()
    let grantReissueAuthority = CanonicalCommitAuthority(effectStarter: grantReissueStarter, protectedReadAdapter: RecordingReadAdapter())
    let grantReissueRoot = CommitRootToken(id: "grant-reissue-root", descriptor: TestCanonicalRootDescriptor("grant-reissue-descriptor"))
    check(grantReissueAuthority.applyRootTransition(retiring: [], admitting: [grantReissueRoot]), "grant-reissue root is admitted")
    let oldCommitGrant = makeGrant(id: "old-commit-grant", revision: 1, rootID: grantReissueRoot.id, targetName: "private-key", descriptorIdentity: grantReissueRoot.descriptorIdentity, now: now)
    check(grantReissueAuthority.installGrant(oldCommitGrant, now: now), "original local grant is installed")
    let oldCommitApproval = makeApproval(id: "old-commit-approval", requestID: "old-grant-operation", fingerprint: "old-grant-intent", now: now, expiresAt: now.addingTimeInterval(60))
    check(grantReissueAuthority.issueApproval(oldCommitApproval, now: now), "original grant operation approval is issued")
    check(grantReissueAuthority.approveLocally(id: oldCommitApproval.id, requestID: oldCommitApproval.requestID, binding: oldCommitApproval.binding, now: now), "original grant operation is locally approved")
    let oldGrantEffect = makeEffect(operationID: oldCommitApproval.requestID, intentFingerprint: "old-grant-intent", root: grantReissueRoot, kind: .metadataOperation, requiredApprovalBinding: oldCommitApproval.binding, requiredApprovalRequirement: oldCommitApproval.requirement, requiredGrant: oldCommitGrant)
    check(grantReissueAuthority.prepare(oldGrantEffect, authorization: CanonicalOperationAuthorization(approvalID: oldCommitApproval.id, approvalBinding: oldCommitApproval.binding, approvalRequirement: oldCommitApproval.requirement, grant: oldCommitGrant)), "original grant-bound operation is prepared")
    check(grantReissueAuthority.revokeGrant(id: oldCommitGrant.id), "original grant is revoked and its revision advances")
    let newCommitGrant = makeGrant(id: "new-commit-grant", revision: 1, rootID: grantReissueRoot.id, targetName: "private-key", descriptorIdentity: grantReissueRoot.descriptorIdentity, now: now)
    check(newCommitGrant.grant.category == oldCommitGrant.grant.category && grantReissueAuthority.installGrant(newCommitGrant, now: now), "same-category grant is reissued under a new grant ID")
    check(grantReissueAuthority.commit(operationID: oldGrantEffect.operationID, now: now) == .denied("operation-not-prepared-or-replayed"), "old operation cannot inherit the reissued grant")
    let newCommitApproval = makeApproval(id: "new-commit-approval", requestID: "new-grant-operation", fingerprint: "new-grant-intent", now: now, expiresAt: now.addingTimeInterval(60))
    check(grantReissueAuthority.issueApproval(newCommitApproval, now: now), "reissued grant requires a new approval challenge")
    check(grantReissueAuthority.approveLocally(id: newCommitApproval.id, requestID: newCommitApproval.requestID, binding: newCommitApproval.binding, now: now), "new grant approval is locally confirmed")
    let newGrantEffect = makeEffect(operationID: newCommitApproval.requestID, intentFingerprint: "new-grant-intent", root: grantReissueRoot, kind: .metadataOperation, requiredApprovalBinding: newCommitApproval.binding, requiredApprovalRequirement: newCommitApproval.requirement, requiredGrant: newCommitGrant)
    check(grantReissueAuthority.prepare(newGrantEffect, authorization: CanonicalOperationAuthorization(approvalID: newCommitApproval.id, approvalBinding: newCommitApproval.binding, approvalRequirement: newCommitApproval.requirement, grant: newCommitGrant)), "new grant-bound operation requires a new immutable plan")
    check(grantReissueAuthority.commit(operationID: newGrantEffect.operationID, now: now) == .started, "only the freshly authorized grant operation may start")
    check(grantReissueStarter.effects.count == 1, "grant reissue produces exactly one fresh start")

    // COMMIT-CLOCK-01: a stale caller clock cannot extend an approval past wall-clock expiry.
    let wallClockIssue = Date()
    let wallClockAuthority = CanonicalCommitAuthority(effectStarter: RecordingCommitStarter(), protectedReadAdapter: RecordingReadAdapter())
    let wallClockRoot = CommitRootToken(id: "wall-clock-root", descriptor: TestCanonicalRootDescriptor("wall-clock-descriptor"))
    check(wallClockAuthority.applyRootTransition(retiring: [], admitting: [wallClockRoot]), "COMMIT-CLOCK-01: wall-clock root is admitted")
    let wallClockChallenge = makeApproval(id: "wall-clock-approval", requestID: "wall-clock-operation", fingerprint: "wall-clock-intent", now: wallClockIssue, expiresAt: wallClockIssue.addingTimeInterval(0.05))
    check(wallClockAuthority.issueApproval(wallClockChallenge, now: wallClockIssue), "COMMIT-CLOCK-01: short wall-clock approval is issued")
    check(wallClockAuthority.approveLocally(id: wallClockChallenge.id, requestID: wallClockChallenge.requestID, binding: wallClockChallenge.binding, now: wallClockIssue), "COMMIT-CLOCK-01: short wall-clock approval is locally approved")
    let wallClockEffect = makeEffect(operationID: wallClockChallenge.requestID, intentFingerprint: "wall-clock-intent", root: wallClockRoot, kind: .metadataOperation, requiredApprovalBinding: wallClockChallenge.binding, requiredApprovalRequirement: wallClockChallenge.requirement)
    check(wallClockAuthority.prepare(wallClockEffect, authorization: CanonicalOperationAuthorization(approvalID: wallClockChallenge.id, approvalBinding: wallClockChallenge.binding, approvalRequirement: wallClockChallenge.requirement)), "COMMIT-CLOCK-01: operation prepares before wall-clock expiry")
    Thread.sleep(forTimeInterval: 0.08)
    check(wallClockAuthority.commit(operationID: wallClockEffect.operationID, now: wallClockIssue) == .denied("approval-missing-expired-or-mismatched"), "COMMIT-CLOCK-01: stale caller timestamp cannot extend an expired approval")

    let readNow = Date()
    let staleClockAuthority = CanonicalCommitAuthority(effectStarter: RecordingCommitStarter(), protectedReadAdapter: RecordingReadAdapter())
    let staleClockGrant = makeGrant(id: "stale-clock-grant", revision: 1, rootID: "stale-clock-root", targetName: "private-key", descriptorIdentity: "stale-clock-root-fd", now: Date(timeIntervalSince1970: 1))
    check(!staleClockAuthority.installGrant(staleClockGrant, now: Date(timeIntervalSince1970: 1)), "READ-GATE-02: a backdated caller clock cannot install an already-expired grant")

    let readAdapter = RecordingReadAdapter()
    let readAuthority = CanonicalCommitAuthority(effectStarter: RecordingCommitStarter(), protectedReadAdapter: readAdapter)
    let readRoot = CommitRootToken(id: "read-root", descriptor: TestCanonicalRootDescriptor("read-root-fd"))
    check(readAuthority.applyRootTransition(retiring: [], admitting: [readRoot]), "protected-read root is admitted")
    let readGrant = makeGrant(id: "read-grant", revision: 1, rootID: "read-root", targetName: "private-key", descriptorIdentity: "read-root-fd", now: readNow)
    check(readAuthority.installGrant(readGrant, now: readNow), "protected-read grant is installed")
    check(!readAuthority.prepareProtectedRead(operationID: "bad-read-plan", grantID: readGrant.id, root: readRoot, descriptor: TestCanonicalReadDescriptor(17, "substituted-fd", rootIdentity: "wrong-root"), target: readGrant.target, purpose: readGrant.grant.purpose, maximumBytes: 1024, now: readNow), "descriptor substitution is rejected when immutable read plan is prepared")
    check(!readAuthority.prepareProtectedRead(operationID: "bad-purpose-plan", grantID: readGrant.id, root: readRoot, descriptor: TestCanonicalReadDescriptor(17, "file-identity", rootIdentity: "read-root-fd"), target: readGrant.target, purpose: "different-purpose", maximumBytes: 1024, now: readNow), "purpose substitution is rejected when immutable read plan is prepared")
    let substitutedTarget = ScopedLocation(rootIdentifier: "read-root", pathComponents: ["Secrets", "other-key"])
    check(readAuthority.canonicalGrantBinding(id: readGrant.id, target: readGrant.target, descriptorIdentity: readGrant.descriptorIdentity, now: readNow) == readGrant,
          "authority returns only the exact active grant revision and descriptor binding")
    check(readAuthority.canonicalGrantBinding(id: readGrant.id, target: substitutedTarget, descriptorIdentity: readGrant.descriptorIdentity, now: readNow) == nil,
          "grant-binding lookup rejects a target outside the exact stored scope")
    check(readAuthority.canonicalGrantBinding(id: readGrant.id, target: readGrant.target, descriptorIdentity: "substituted-descriptor", now: readNow) == nil,
          "grant-binding lookup rejects a descriptor different from the stored target binding")
    check(!readAuthority.prepareProtectedRead(operationID: "bad-target-plan", grantID: readGrant.id, root: readRoot, descriptor: TestCanonicalReadDescriptor(17, "file-identity", rootIdentity: "read-root-fd"), target: substitutedTarget, purpose: readGrant.grant.purpose, maximumBytes: 1024, now: readNow), "target substitution is rejected when immutable read plan is prepared")
    check(readAuthority.prepareProtectedRead(operationID: "read-op", grantID: readGrant.id, root: readRoot, descriptor: TestCanonicalReadDescriptor(17, "file-identity", rootIdentity: "read-root-fd"), target: readGrant.target, purpose: readGrant.grant.purpose, maximumBytes: 1024, now: readNow), "trusted resolver pins immutable protected-read plan")
    check(readAuthority.performProtectedRead(operationID: "read-op", grantID: readGrant.id, expectedRevision: 1, offset: 9, byteCount: 1024, now: readNow) == .ready(sequence: 1), "one-use protected read stages exactly one bounded syscall result")
    check(readAdapter.calls.count == 1 && readAdapter.calls[0].0 == 17 && readAdapter.calls[0].1 == 9 && readAdapter.calls[0].2 == 1024, "protected read binds retained descriptor, offset, and byte count")
    check(readAuthority.performProtectedRead(operationID: "read-op", grantID: readGrant.id, expectedRevision: 1, offset: 1033, byteCount: 512, now: readNow) == .denied, "READ-GATE-11: another chunk cannot start while a prior result is pending disclosure")
    check(readAuthority.discloseProtectedReadResult(operationID: "read-op", grantID: "other-grant", expectedRevision: 1, sequence: 1, now: readNow) == .denied, "READ-GATE-07: wrong grant cannot disclose or consume the pending result")
    check(readAuthority.discloseProtectedReadResult(operationID: "read-op", grantID: readGrant.id, expectedRevision: 1, sequence: 1, now: readNow) == .completed(ProtectedReadResult(bytes: Data([0x41]))), "staged protected-read bytes require a separate current grant/root disclosure check")
    check(readAuthority.discloseProtectedReadResult(operationID: "read-op", grantID: readGrant.id, expectedRevision: 1, sequence: 1, now: readNow) == .denied, "a disclosed sequence cannot be disclosed a second time")
    check(!readAuthority.discardProtectedReadResult(operationID: "read-op", grantID: readGrant.id, sequence: 1), "a disclosed sequence cannot be discarded or reused")
    check(readAuthority.performProtectedRead(operationID: "read-op", grantID: "other-grant", expectedRevision: 1, offset: 1033, byteCount: 512, now: readNow) == .denied, "read plan cannot be rebound to another grant")
    check(readAuthority.performProtectedRead(operationID: "read-op", grantID: readGrant.id, expectedRevision: 1, offset: 1033, byteCount: 1025, now: readNow) == .denied, "read larger than immutable plan is denied")
    check(readAuthority.performProtectedRead(operationID: "read-op", grantID: readGrant.id, expectedRevision: 1, offset: UInt64(Int64.max), byteCount: 1, now: readNow) == .denied, "read offset overflow is rejected before syscall")
    check(readAdapter.calls.count == 1, "rejected protected-read attempts perform no syscall")
    check(readAuthority.revokeGrant(id: readGrant.id), "grant is revoked after the first disclosed chunk")
    check(readAuthority.performProtectedRead(operationID: "read-op", grantID: readGrant.id, expectedRevision: 1, offset: 1033, byteCount: 512, now: readNow) == .denied, "revocation between chunks prevents every subsequent read")
    check(readAuthority.applyRootTransition(retiring: [readRoot.id], admitting: []), "protected-read root generation retires")
    check(readAuthority.performProtectedRead(operationID: "read-op", grantID: readGrant.id, expectedRevision: 1, offset: 2048, byteCount: 512, now: readNow) == .denied, "root retirement blocks every subsequent protected-read syscall")

    let revokeBeforeAdapter = RecordingReadAdapter()
    let revokeBeforeAuthority = CanonicalCommitAuthority(effectStarter: RecordingCommitStarter(), protectedReadAdapter: revokeBeforeAdapter)
    check(revokeBeforeAuthority.applyRootTransition(retiring: [], admitting: [readRoot]), "pre-claim revocation root is admitted")
    check(revokeBeforeAuthority.installGrant(readGrant, now: readNow), "pre-claim revocation grant is installed")
    check(revokeBeforeAuthority.prepareProtectedRead(operationID: "revoke-before-claim", grantID: readGrant.id, root: readRoot, descriptor: TestCanonicalReadDescriptor(20, "pre-revoke-file", rootIdentity: "read-root-fd"), target: readGrant.target, purpose: readGrant.grant.purpose, maximumBytes: 512, now: readNow), "pre-claim revocation plan is prepared")
    check(revokeBeforeAuthority.revokeGrant(id: readGrant.id), "grant revocation linearizes before the protected-read claim")
    check(revokeBeforeAuthority.canonicalGrantBinding(id: readGrant.id, target: readGrant.target, descriptorIdentity: readGrant.descriptorIdentity, now: readNow) == nil,
          "authority never returns a new binding for a revoked grant")
    check(revokeBeforeAuthority.performProtectedRead(operationID: "revoke-before-claim", grantID: readGrant.id, expectedRevision: 1, offset: 0, byteCount: 512, now: readNow) == .denied, "revoked grant denies the first protected-read claim")
    check(revokeBeforeAdapter.calls.isEmpty, "revocation before claim invokes no protected-read syscall")

    let replacementGrantAdapter = RecordingReadAdapter()
    let replacementGrantAuthority = CanonicalCommitAuthority(effectStarter: RecordingCommitStarter(), protectedReadAdapter: replacementGrantAdapter)
    check(replacementGrantAuthority.applyRootTransition(retiring: [], admitting: [readRoot]), "grant-replacement root is admitted")
    check(replacementGrantAuthority.installGrant(readGrant, now: readNow), "original grant revision is installed")
    check(replacementGrantAuthority.prepareProtectedRead(operationID: "old-grant-operation", grantID: readGrant.id, root: readRoot, descriptor: TestCanonicalReadDescriptor(26, "old-grant-file", rootIdentity: "read-root-fd"), target: readGrant.target, purpose: readGrant.grant.purpose, maximumBytes: 512, now: readNow), "original grant operation is prepared")
    check(replacementGrantAuthority.revokeGrant(id: readGrant.id), "original grant revision is revoked")
    let replacementGrant = makeGrant(id: "read-grant-replacement", revision: 1, rootID: "read-root", targetName: "private-key", descriptorIdentity: "read-root-fd", now: readNow)
    check(replacementGrantAuthority.installGrant(replacementGrant, now: readNow), "same-category reauthorization requires a distinct new grant record")
    check(replacementGrantAuthority.performProtectedRead(operationID: "old-grant-operation", grantID: replacementGrant.id, expectedRevision: 1, offset: 0, byteCount: 512, now: readNow) == .denied, "old operation cannot inherit a replacement grant of the same category")
    check(replacementGrantAuthority.prepareProtectedRead(operationID: "new-grant-operation", grantID: replacementGrant.id, root: readRoot, descriptor: TestCanonicalReadDescriptor(27, "new-grant-file", rootIdentity: "read-root-fd"), target: replacementGrant.target, purpose: replacementGrant.grant.purpose, maximumBytes: 512, now: readNow), "replacement grant requires a fresh operation plan")
    check(replacementGrantAuthority.performProtectedRead(operationID: "new-grant-operation", grantID: replacementGrant.id, expectedRevision: 1, offset: 0, byteCount: 512, now: readNow) == .ready(sequence: 1), "fresh operation may claim under the replacement grant")
    check(replacementGrantAuthority.discloseProtectedReadResult(operationID: "new-grant-operation", grantID: replacementGrant.id, expectedRevision: 1, sequence: 1, now: readNow) == .completed(ProtectedReadResult(bytes: Data([0x41]))), "same-category reauthorization releases bytes only through the new grant and plan")

    let discardAdapter = SequenceReadAdapter([.completed(ProtectedReadResult(bytes: Data([0x55])))])
    let discardAuthority = CanonicalCommitAuthority(effectStarter: RecordingCommitStarter(), protectedReadAdapter: discardAdapter)
    check(discardAuthority.applyRootTransition(retiring: [], admitting: [readRoot]), "discard-result root is admitted")
    check(discardAuthority.installGrant(readGrant, now: readNow), "discard-result grant is installed")
    check(discardAuthority.prepareProtectedRead(operationID: "discard-result", grantID: readGrant.id, root: readRoot, descriptor: TestCanonicalReadDescriptor(28, "discard-file", rootIdentity: "read-root-fd"), target: readGrant.target, purpose: readGrant.grant.purpose, maximumBytes: 512, now: readNow), "discard-result plan is prepared")
    check(discardAuthority.performProtectedRead(operationID: "discard-result", grantID: readGrant.id, expectedRevision: 1, offset: 0, byteCount: 512, now: readNow) == .ready(sequence: 1), "discard fixture stages one syscall result")
    check(discardAuthority.discardProtectedReadResult(operationID: "discard-result", grantID: readGrant.id, sequence: 1), "cancelled local consumer discards staged bytes")
    check(discardAuthority.discloseProtectedReadResult(operationID: "discard-result", grantID: readGrant.id, expectedRevision: 1, sequence: 1, now: readNow) == .denied, "discarded bytes cannot later be disclosed")
    check(discardAdapter.calls.count == 1, "discarding staged bytes does not retry or read ahead")

    let mutableReadAdapter = RecordingReadAdapter()
    let mutableReadAuthority = CanonicalCommitAuthority(effectStarter: RecordingCommitStarter(), protectedReadAdapter: mutableReadAdapter)
    check(mutableReadAuthority.applyRootTransition(retiring: [], admitting: [readRoot]), "descriptor-substitution root is admitted")
    check(mutableReadAuthority.installGrant(readGrant, now: readNow), "descriptor-substitution grant is installed")
    let mutableDescriptor = MutableTestCanonicalReadDescriptor(21, "stable-file", rootIdentity: "read-root-fd")
    check(mutableReadAuthority.prepareProtectedRead(operationID: "descriptor-substitution", grantID: readGrant.id, root: readRoot, descriptor: mutableDescriptor, target: readGrant.target, purpose: readGrant.grant.purpose, maximumBytes: 512, now: readNow), "mutable descriptor is snapshotted by the read plan")
    mutableDescriptor.substitute(descriptor: 22, identity: "replacement-file", rootIdentity: "read-root-fd")
    check(mutableReadAuthority.performProtectedRead(operationID: "descriptor-substitution", grantID: readGrant.id, expectedRevision: 1, offset: 0, byteCount: 512, now: readNow) == .denied, "descriptor substitution after preparation is denied")
    check(mutableReadAdapter.calls.isEmpty, "descriptor substitution invokes no syscall")

    let sequenceAdapter = SequenceReadAdapter([
        .completed(ProtectedReadResult(bytes: Data([0x01, 0x02]))),
        .completed(ProtectedReadResult()),
        .completed(ProtectedReadResult(errorCode: EINTR)),
        .completed(ProtectedReadResult(errorCode: EIO))
    ])
    let sequenceAuthority = CanonicalCommitAuthority(effectStarter: RecordingCommitStarter(), protectedReadAdapter: sequenceAdapter)
    check(sequenceAuthority.applyRootTransition(retiring: [], admitting: [readRoot]), "short-read/EOF/error root is admitted")
    check(sequenceAuthority.installGrant(readGrant, now: readNow), "short-read/EOF/error grant is installed")
    check(sequenceAuthority.prepareProtectedRead(operationID: "short-read-sequence", grantID: readGrant.id, root: readRoot, descriptor: TestCanonicalReadDescriptor(23, "sequence-file", rootIdentity: "read-root-fd"), target: readGrant.target, purpose: readGrant.grant.purpose, maximumBytes: 32, now: readNow), "short-read/EOF/error plan is prepared")
    check(sequenceAuthority.performProtectedRead(operationID: "short-read-sequence", grantID: readGrant.id, expectedRevision: 1, offset: 0, byteCount: 32, now: readNow) == .ready(sequence: 1), "short read consumes its own one-use syscall sequence")
    check(sequenceAuthority.discloseProtectedReadResult(operationID: "short-read-sequence", grantID: readGrant.id, expectedRevision: 1, sequence: 1, now: readNow) == .completed(ProtectedReadResult(bytes: Data([0x01, 0x02]))), "short-read bytes are disclosed only through the separate gate")
    check(sequenceAuthority.performProtectedRead(operationID: "short-read-sequence", grantID: readGrant.id, expectedRevision: 1, offset: 2, byteCount: 30, now: readNow) == .ready(sequence: 2), "the remainder requires a fresh syscall claim after a short read")
    check(sequenceAuthority.discloseProtectedReadResult(operationID: "short-read-sequence", grantID: readGrant.id, expectedRevision: 1, sequence: 2, now: readNow) == .completed(ProtectedReadResult()), "EOF is a completed single syscall result")
    check(sequenceAuthority.performProtectedRead(operationID: "short-read-sequence", grantID: readGrant.id, expectedRevision: 1, offset: 2, byteCount: 30, now: readNow) == .ready(sequence: 3), "a retry after EOF/error must obtain a new sequence")
    check(sequenceAuthority.discloseProtectedReadResult(operationID: "short-read-sequence", grantID: readGrant.id, expectedRevision: 1, sequence: 3, now: readNow) == .completed(ProtectedReadResult(errorCode: EINTR)), "EINTR consumes its own sequence without an implicit retry")
    check(sequenceAuthority.performProtectedRead(operationID: "short-read-sequence", grantID: readGrant.id, expectedRevision: 1, offset: 2, byteCount: 30, now: readNow) == .ready(sequence: 4), "a definitive error retry requires a fresh sequence")
    check(sequenceAuthority.discloseProtectedReadResult(operationID: "short-read-sequence", grantID: readGrant.id, expectedRevision: 1, sequence: 4, now: readNow) == .completed(ProtectedReadResult(errorCode: EIO)), "definitive I/O error is disclosed as one completed syscall result")
    check(sequenceAdapter.calls.count == 4, "short read, EOF, EINTR, and EIO each invoke exactly one syscall")

    let malformedAdapter = SequenceReadAdapter([
        .completed(ProtectedReadResult(bytes: Data(repeating: 0x7f, count: 17))),
        .completed(ProtectedReadResult(bytes: Data([0x01]), errorCode: EIO))
    ])
    let malformedAuthority = CanonicalCommitAuthority(effectStarter: RecordingCommitStarter(), protectedReadAdapter: malformedAdapter)
    check(malformedAuthority.applyRootTransition(retiring: [], admitting: [readRoot]), "malformed adapter-result root is admitted")
    check(malformedAuthority.installGrant(readGrant, now: readNow), "malformed adapter-result grant is installed")
    check(malformedAuthority.prepareProtectedRead(operationID: "oversized-adapter-result", grantID: readGrant.id, root: readRoot, descriptor: TestCanonicalReadDescriptor(29, "oversized-adapter-file", rootIdentity: "read-root-fd"), target: readGrant.target, purpose: readGrant.grant.purpose, maximumBytes: 16, now: readNow), "oversized adapter-result plan is prepared")
    check(malformedAuthority.performProtectedRead(operationID: "oversized-adapter-result", grantID: readGrant.id, expectedRevision: 1, offset: 0, byteCount: 16, now: readNow) == .denied, "adapter cannot return more bytes than the claimed syscall maximum")
    check(malformedAuthority.prepareProtectedRead(operationID: "mixed-error-result", grantID: readGrant.id, root: readRoot, descriptor: TestCanonicalReadDescriptor(30, "mixed-error-file", rootIdentity: "read-root-fd"), target: readGrant.target, purpose: readGrant.grant.purpose, maximumBytes: 16, now: readNow), "mixed error-result plan is prepared after malformed output is discarded")
    check(malformedAuthority.performProtectedRead(operationID: "mixed-error-result", grantID: readGrant.id, expectedRevision: 1, offset: 0, byteCount: 16, now: readNow) == .denied, "adapter cannot pair nonempty bytes with a syscall error")
    check(malformedAdapter.calls.count == 2, "malformed adapter outputs are rejected without retries")

    let postClaimDescriptorAdapter = RecordingReadAdapter()
    let postClaimDescriptorAuthority = CanonicalCommitAuthority(effectStarter: RecordingCommitStarter(), protectedReadAdapter: postClaimDescriptorAdapter)
    check(postClaimDescriptorAuthority.applyRootTransition(retiring: [], admitting: [readRoot]), "post-claim descriptor root is admitted")
    check(postClaimDescriptorAuthority.installGrant(readGrant, now: readNow), "post-claim descriptor grant is installed")
    let postClaimDescriptor = MutableTestCanonicalReadDescriptor(31, "post-claim-file", rootIdentity: "read-root-fd")
    check(postClaimDescriptorAuthority.prepareProtectedRead(operationID: "post-claim-descriptor", grantID: readGrant.id, root: readRoot, descriptor: postClaimDescriptor, target: readGrant.target, purpose: readGrant.grant.purpose, maximumBytes: 16, now: readNow), "post-claim descriptor plan is prepared")
    check(postClaimDescriptorAuthority.performProtectedRead(operationID: "post-claim-descriptor", grantID: readGrant.id, expectedRevision: 1, offset: 0, byteCount: 16, now: readNow) == .ready(sequence: 1), "post-claim descriptor syscall stages a result")
    postClaimDescriptor.substitute(descriptor: 32, identity: "post-claim-replacement", rootIdentity: "read-root-fd")
    check(postClaimDescriptorAuthority.discloseProtectedReadResult(operationID: "post-claim-descriptor", grantID: readGrant.id, expectedRevision: 1, sequence: 1, now: readNow) == .denied, "descriptor substitution after syscall but before disclosure discards staged bytes")
    check(postClaimDescriptorAdapter.calls.count == 1, "post-claim descriptor substitution cannot trigger another syscall")

    let expiryAdapter = RecordingReadAdapter()
    let expiryAuthority = CanonicalCommitAuthority(effectStarter: RecordingCommitStarter(), protectedReadAdapter: expiryAdapter)
    check(expiryAuthority.applyRootTransition(retiring: [], admitting: [readRoot]), "expiry-before-disclosure root is admitted")
    check(expiryAuthority.installGrant(readGrant, now: readNow), "expiry-before-disclosure grant is installed")
    check(expiryAuthority.prepareProtectedRead(operationID: "expiry-before-disclosure", grantID: readGrant.id, root: readRoot, descriptor: TestCanonicalReadDescriptor(33, "expiry-file", rootIdentity: "read-root-fd"), target: readGrant.target, purpose: readGrant.grant.purpose, maximumBytes: 16, now: readNow), "expiry-before-disclosure plan is prepared")
    check(expiryAuthority.performProtectedRead(operationID: "expiry-before-disclosure", grantID: readGrant.id, expectedRevision: 1, offset: 0, byteCount: 16, now: readNow) == .ready(sequence: 1), "expiry fixture stages one bounded syscall result")
    check(expiryAuthority.discloseProtectedReadResult(operationID: "expiry-before-disclosure", grantID: readGrant.id, expectedRevision: 1, sequence: 1, now: readNow.addingTimeInterval(301)) == .denied, "grant expiry after syscall but before disclosure discards staged bytes")
    check(expiryAdapter.calls.count == 1, "expiry before disclosure cannot trigger a retry")

    let overMaximumAuthority = CanonicalCommitAuthority(effectStarter: RecordingCommitStarter(), protectedReadAdapter: RecordingReadAdapter())
    check(overMaximumAuthority.applyRootTransition(retiring: [], admitting: [readRoot]), "maximum-byte-bound root is admitted")
    check(overMaximumAuthority.installGrant(readGrant, now: readNow), "maximum-byte-bound grant is installed")
    check(!overMaximumAuthority.prepareProtectedRead(operationID: "over-maximum-plan", grantID: readGrant.id, root: readRoot, descriptor: TestCanonicalReadDescriptor(24, "maximum-file", rootIdentity: "read-root-fd"), target: readGrant.target, purpose: readGrant.grant.purpose, maximumBytes: CanonicalCommitAuthority.maximumProtectedReadBytes + 1, now: readNow), "immutable plan cannot exceed the fixed implementation read maximum")

    let disclosureAdapter = RecordingReadAdapter()
    let disclosureAuthority = CanonicalCommitAuthority(effectStarter: RecordingCommitStarter(), protectedReadAdapter: disclosureAdapter)
    check(disclosureAuthority.applyRootTransition(retiring: [], admitting: [readRoot]), "post-claim disclosure root is admitted")
    check(disclosureAuthority.installGrant(readGrant, now: readNow), "post-claim disclosure grant is installed")
    check(disclosureAuthority.prepareProtectedRead(operationID: "revoke-before-disclosure", grantID: readGrant.id, root: readRoot, descriptor: TestCanonicalReadDescriptor(25, "disclosure-file", rootIdentity: "read-root-fd"), target: readGrant.target, purpose: readGrant.grant.purpose, maximumBytes: 512, now: readNow), "post-claim disclosure plan is prepared")
    check(disclosureAuthority.performProtectedRead(operationID: "revoke-before-disclosure", grantID: readGrant.id, expectedRevision: 1, offset: 0, byteCount: 512, now: readNow) == .ready(sequence: 1), "protected-read syscall completes and stages bytes before revocation")
    check(disclosureAuthority.revokeGrant(id: readGrant.id), "revocation linearizes after syscall but before disclosure")
    check(disclosureAuthority.discloseProtectedReadResult(operationID: "revoke-before-disclosure", grantID: readGrant.id, expectedRevision: 1, sequence: 1, now: readNow) == .denied, "revocation after claim discards staged bytes before disclosure")
    check(disclosureAdapter.calls.count == 1, "post-claim revocation cannot trigger a second syscall")

    let barrierAdapter = RecordingReadAdapter()
    let barrierAuthority = CanonicalCommitAuthority(effectStarter: RecordingCommitStarter(), protectedReadAdapter: barrierAdapter)
    check(barrierAuthority.applyRootTransition(retiring: [], admitting: [readRoot]), "revocation-race root is admitted")
    check(barrierAuthority.installGrant(readGrant, now: readNow), "revocation race grant is installed")
    check(barrierAuthority.prepareProtectedRead(operationID: "read-race", grantID: readGrant.id, root: readRoot, descriptor: TestCanonicalReadDescriptor(18, "file-identity-race", rootIdentity: "read-root-fd"), target: readGrant.target, purpose: readGrant.grant.purpose, maximumBytes: 512, now: readNow), "race read plan is pinned before syscall")
    check(barrierAuthority.prepareProtectedRead(operationID: "read-race-second", grantID: readGrant.id, root: readRoot, descriptor: TestCanonicalReadDescriptor(19, "file-identity-race-second", rootIdentity: "read-root-fd"), target: readGrant.target, purpose: readGrant.grant.purpose, maximumBytes: 512, now: readNow), "second concurrent read plan shares the same grant")
    let readEntered = DispatchSemaphore(value: 0)
    let readRelease = DispatchSemaphore(value: 0)
    barrierAdapter.entered = readEntered
    barrierAdapter.release = readRelease
    let readFinished = DispatchSemaphore(value: 0)
    let firstReadOutcome = ReadClaimResult()
    DispatchQueue.global().async {
        firstReadOutcome.set(barrierAuthority.performProtectedRead(operationID: "read-race", grantID: readGrant.id, expectedRevision: 1, offset: 0, byteCount: 512, now: readNow))
        readFinished.signal()
    }
    check(readEntered.wait(timeout: .now() + 2) == .success, "protected-read syscall starts after one-use claim")
    check(barrierAuthority.performProtectedRead(operationID: "read-race-second", grantID: readGrant.id, expectedRevision: 1, offset: 0, byteCount: 512, now: readNow) == .denied, "a concurrent second claim for the same grant is denied while the first syscall is in flight")
    check(barrierAdapter.calls.count == 1, "concurrent claim race invokes at most one syscall")
    check(barrierAuthority.revokeGrant(id: readGrant.id), "revocation completes while already-claimed syscall is in progress")
    readRelease.signal()
    check(readFinished.wait(timeout: .now() + 2) == .success, "already-claimed syscall is allowed to complete")
    check(firstReadOutcome.get() == .denied, "revocation discards the in-flight syscall result before it can be disclosed")
    check(barrierAuthority.performProtectedRead(operationID: "read-race", grantID: readGrant.id, expectedRevision: 1, offset: 512, byteCount: 512, now: readNow) == .denied, "revocation blocks every subsequent protected-read syscall")
    check(barrierAdapter.calls.count == 1, "only the pre-revocation claimed syscall reaches adapter")

    let cancellationAdapter = RecordingReadAdapter()
    let cancellationAuthority = CanonicalCommitAuthority(effectStarter: RecordingCommitStarter(), protectedReadAdapter: cancellationAdapter)
    check(cancellationAuthority.applyRootTransition(retiring: [], admitting: [readRoot]), "READ-GATE-10: cancellation-race root is admitted")
    check(cancellationAuthority.installGrant(readGrant, now: readNow), "READ-GATE-10: cancellation-race grant is installed")
    check(cancellationAuthority.prepareProtectedRead(operationID: "cancel-read-race", grantID: readGrant.id, root: readRoot, descriptor: TestCanonicalReadDescriptor(34, "cancel-race-file", rootIdentity: "read-root-fd"), target: readGrant.target, purpose: readGrant.grant.purpose, maximumBytes: 512, now: readNow), "READ-GATE-10: cancellation-race read plan is pinned")
    let cancelReadEntered = DispatchSemaphore(value: 0)
    let cancelReadRelease = DispatchSemaphore(value: 0)
    cancellationAdapter.entered = cancelReadEntered
    cancellationAdapter.release = cancelReadRelease
    let cancelReadFinished = DispatchSemaphore(value: 0)
    let cancelReadOutcome = ReadClaimResult()
    DispatchQueue.global().async {
        cancelReadOutcome.set(cancellationAuthority.performProtectedRead(operationID: "cancel-read-race", grantID: readGrant.id, expectedRevision: 1, offset: 0, byteCount: 512, now: readNow))
        cancelReadFinished.signal()
    }
    check(cancelReadEntered.wait(timeout: .now() + 2) == .success, "READ-GATE-10: cancellable read claims before cancellation")
    check(cancellationAuthority.cancelProtectedReadPlan(operationID: "cancel-read-race", grantID: readGrant.id), "READ-GATE-10: operation cancellation removes the active read plan")
    cancelReadRelease.signal()
    check(cancelReadFinished.wait(timeout: .now() + 2) == .success, "READ-GATE-10: cancelled in-flight syscall is allowed to return")
    check(cancelReadOutcome.get() == .denied, "READ-GATE-10: cancelled in-flight syscall bytes are discarded")
    check(cancellationAuthority.discloseProtectedReadResult(operationID: "cancel-read-race", grantID: readGrant.id, expectedRevision: 1, sequence: 1, now: readNow) == .denied, "READ-GATE-10: cancelled read result cannot be disclosed")
    check(cancellationAdapter.calls.count == 1, "READ-GATE-10: cancellation does not issue a second syscall")

    let rootRetirementAdapter = RecordingReadAdapter()
    let rootRetirementAuthority = CanonicalCommitAuthority(effectStarter: RecordingCommitStarter(), protectedReadAdapter: rootRetirementAdapter)
    check(rootRetirementAuthority.applyRootTransition(retiring: [], admitting: [readRoot]), "root-retirement race root is admitted")
    check(rootRetirementAuthority.installGrant(readGrant, now: readNow), "root-retirement race grant is installed")
    check(rootRetirementAuthority.prepareProtectedRead(operationID: "root-read-race", grantID: readGrant.id, root: readRoot, descriptor: TestCanonicalReadDescriptor(19, "root-race-file", rootIdentity: "read-root-fd"), target: readGrant.target, purpose: readGrant.grant.purpose, maximumBytes: 512, now: readNow), "root-retirement race read plan is pinned")
    let rootReadEntered = DispatchSemaphore(value: 0)
    let rootReadRelease = DispatchSemaphore(value: 0)
    rootRetirementAdapter.entered = rootReadEntered
    rootRetirementAdapter.release = rootReadRelease
    let rootReadFinished = DispatchSemaphore(value: 0)
    let rootReadOutcome = ReadClaimResult()
    DispatchQueue.global().async {
        rootReadOutcome.set(rootRetirementAuthority.performProtectedRead(operationID: "root-read-race", grantID: readGrant.id, expectedRevision: 1, offset: 0, byteCount: 512, now: readNow))
        rootReadFinished.signal()
    }
    check(rootReadEntered.wait(timeout: .now() + 2) == .success, "root-bound read syscall claims before retirement")
    check(rootRetirementAuthority.applyRootTransition(retiring: [readRoot.id], admitting: []), "root retirement completes while claimed read is in progress")
    rootReadRelease.signal()
    check(rootReadFinished.wait(timeout: .now() + 2) == .success, "already-claimed root-bound syscall may finish")
    check(rootReadOutcome.get() == .denied, "root retirement discards bytes from an already-claimed syscall before disclosure")
    check(rootRetirementAuthority.discloseProtectedReadResult(operationID: "root-read-race", grantID: readGrant.id, expectedRevision: 1, sequence: 1, now: readNow) == .denied, "root-retired read result cannot pass the separate disclosure gate")
    check(rootRetirementAuthority.performProtectedRead(operationID: "root-read-race", grantID: readGrant.id, expectedRevision: 1, offset: 512, byteCount: 512, now: readNow) == .denied, "root retirement blocks all later syscall claims")
    check(rootRetirementAdapter.calls.count == 1, "only the pre-retirement claimed read reaches adapter")

    let preparedRetirementAuthority = CanonicalCommitAuthority()
    let preparedRetirementRoot = CommitRootToken(id: "root-prepared-retire", descriptor: TestCanonicalRootDescriptor("descriptor-prepared-retire"))
    check(preparedRetirementAuthority.applyRootTransition(retiring: [], admitting: [preparedRetirementRoot]), "prepared-operation retirement root is admitted")
    let preparedRetirementEffect = makeEffect(operationID: "operation-prepared-retire", intentFingerprint: "intent-prepared-retire", root: preparedRetirementRoot, kind: .terminalSpawn)
    check(preparedRetirementAuthority.prepare(preparedRetirementEffect, authorization: CanonicalOperationAuthorization()), "prepared operation is recorded before root retirement")
    check(preparedRetirementAuthority.applyRootTransition(retiring: [preparedRetirementRoot.id], admitting: []), "root retirement invalidates prepared operation state")
    check(preparedRetirementAuthority.commit(operationID: preparedRetirementEffect.operationID, now: now) == .denied("operation-not-prepared-or-replayed"), "retired-root prepared operation cannot be committed later")

    let rootCancellationHandle = RecordingCancellationHandle()
    let rootCancellationStarter = RecordingCommitStarter()
    rootCancellationStarter.result = .started(rootCancellationHandle)
    let rootCancellationAuthority = CanonicalCommitAuthority(effectStarter: rootCancellationStarter, protectedReadAdapter: RecordingReadAdapter())
    let rootCancellationRoot = CommitRootToken(id: "root-cancel", descriptor: TestCanonicalRootDescriptor("descriptor-cancel"))
    check(rootCancellationAuthority.applyRootTransition(retiring: [], admitting: [rootCancellationRoot]), "started-operation cancellation root is admitted")
    let rootCancellationEffect = makeEffect(operationID: "operation-root-cancel", intentFingerprint: "intent-root-cancel", root: rootCancellationRoot, kind: .terminalSpawn)
    check(rootCancellationAuthority.prepare(rootCancellationEffect, authorization: CanonicalOperationAuthorization()), "root cancellation operation prepares")
    check(rootCancellationAuthority.commit(operationID: rootCancellationEffect.operationID, now: now) == .started, "root cancellation operation starts with a retained handle")
    check(rootCancellationAuthority.applyRootTransition(retiring: [rootCancellationRoot.id], admitting: []), "root retirement atomically removes authority before signalling cancellation")
    check(rootCancellationHandle.requests == 1, "root retirement requests cancellation exactly once")
    check(rootCancellationAuthority.completeOperation(operationID: rootCancellationEffect.operationID), "terminal result releases the retained cancellation handle")
    check(!rootCancellationAuthority.completeOperation(operationID: rootCancellationEffect.operationID), "duplicate terminal result is rejected")

    let preparedGrantAuthority = CanonicalCommitAuthority()
    let preparedGrantRoot = CommitRootToken(id: "root-prepared-grant", descriptor: TestCanonicalRootDescriptor("descriptor-prepared-grant"))
    check(preparedGrantAuthority.applyRootTransition(retiring: [], admitting: [preparedGrantRoot]), "prepared-grant root is admitted")
    let preparedGrantBinding = makeGrant(id: "grant-prepared", revision: 1, rootID: preparedGrantRoot.id, targetName: "private-key", descriptorIdentity: preparedGrantRoot.descriptorIdentity, now: now)
    check(preparedGrantAuthority.installGrant(preparedGrantBinding, now: now), "prepared grant is installed")
    let preparedGrantEffect = makeEffect(operationID: "operation-prepared-grant", intentFingerprint: "intent-prepared-grant", root: preparedGrantRoot, kind: .metadataOperation, requiredGrant: preparedGrantBinding)
    check(preparedGrantAuthority.prepare(preparedGrantEffect, authorization: CanonicalOperationAuthorization(grant: preparedGrantBinding)), "grant-dependent operation is prepared")
    check(preparedGrantAuthority.revokeGrant(id: preparedGrantBinding.id), "grant revocation invalidates prepared operation state")
    check(preparedGrantAuthority.commit(operationID: preparedGrantEffect.operationID, now: now) == .denied("operation-not-prepared-or-replayed"), "revoked-grant prepared operation cannot be committed later")

    let grantCancellationHandle = RecordingCancellationHandle()
    let grantCancellationStarter = RecordingCommitStarter()
    grantCancellationStarter.result = .started(grantCancellationHandle)
    let grantCancellationAuthority = CanonicalCommitAuthority(effectStarter: grantCancellationStarter, protectedReadAdapter: RecordingReadAdapter())
    let grantCancellationRoot = CommitRootToken(id: "root-grant-cancel", descriptor: TestCanonicalRootDescriptor("descriptor-grant-cancel"))
    check(grantCancellationAuthority.applyRootTransition(retiring: [], admitting: [grantCancellationRoot]), "grant-revocation cancellation root is admitted")
    let grantCancellationBinding = makeGrant(id: "grant-cancel", revision: 1, rootID: grantCancellationRoot.id, targetName: "private-key", descriptorIdentity: grantCancellationRoot.descriptorIdentity, now: now)
    check(grantCancellationAuthority.installGrant(grantCancellationBinding, now: now), "grant-revocation cancellation grant is installed")
    let grantCancellationEffect = makeEffect(operationID: "operation-grant-cancel", intentFingerprint: "intent-grant-cancel", root: grantCancellationRoot, kind: .metadataOperation, requiredGrant: grantCancellationBinding)
    check(grantCancellationAuthority.prepare(grantCancellationEffect, authorization: CanonicalOperationAuthorization(grant: grantCancellationBinding)), "grant-revocation cancellation operation prepares")
    check(grantCancellationAuthority.commit(operationID: grantCancellationEffect.operationID, now: now) == .started, "grant-revocation cancellation operation starts")
    check(grantCancellationAuthority.revokeGrant(id: grantCancellationBinding.id), "grant revocation advances canonical state before cancellation")
    check(grantCancellationHandle.requests == 1, "grant revocation requests cancellation exactly once")
    check(grantCancellationAuthority.commit(operationID: grantCancellationEffect.operationID, now: now) == .started, "post-revocation duplicate preserves the original start disposition without starting again")
    check(grantCancellationStarter.effects.count == 1, "grant revocation cannot make a duplicate commit invoke a second start")

    let nonStartStarter = RecordingCommitStarter()
    nonStartStarter.result = .definitelyNotStarted(code: "spawn-rejected")
    let nonStartAuthority = CanonicalCommitAuthority(effectStarter: nonStartStarter, protectedReadAdapter: RecordingReadAdapter())
    let nonStartRoot = CommitRootToken(id: "root-nonstart", descriptor: TestCanonicalRootDescriptor("descriptor-nonstart"))
    check(nonStartAuthority.applyRootTransition(retiring: [], admitting: [nonStartRoot]), "definitive non-start fixture root is admitted")
    let nonStartEffect = makeEffect(operationID: "operation-nonstart", intentFingerprint: "intent-nonstart", root: nonStartRoot, kind: .terminalSpawn)
    check(nonStartAuthority.prepare(nonStartEffect, authorization: CanonicalOperationAuthorization()), "definitive non-start fixture prepares")
    check(nonStartAuthority.commit(operationID: nonStartEffect.operationID, now: now) == .definitelyNotStarted("spawn-rejected"), "definitive start rejection is preserved distinctly")
    check(nonStartAuthority.commit(operationID: nonStartEffect.operationID, now: now) == .definitelyNotStarted("spawn-rejected"), "duplicate commit preserves definitive non-start without retrying")

    let unknownStarter = RecordingCommitStarter()
    let unknownHandle = RecordingCancellationHandle()
    unknownStarter.result = .unknownDisposition(code: "spawn-state-ambiguous", handle: unknownHandle)
    let unknownAuthority = CanonicalCommitAuthority(effectStarter: unknownStarter, protectedReadAdapter: RecordingReadAdapter())
    let unknownRoot = CommitRootToken(id: "root-unknown", descriptor: TestCanonicalRootDescriptor("descriptor-unknown"))
    check(unknownAuthority.applyRootTransition(retiring: [], admitting: [unknownRoot]), "unknown-disposition fixture root is admitted")
    let unknownEffect = makeEffect(operationID: "operation-unknown", intentFingerprint: "intent-unknown", root: unknownRoot, kind: .terminalSpawn)
    check(unknownAuthority.prepare(unknownEffect, authorization: CanonicalOperationAuthorization()), "unknown-disposition fixture prepares")
    check(unknownAuthority.commit(operationID: unknownEffect.operationID, now: now) == .unknownDisposition("spawn-state-ambiguous"), "ambiguous start outcome is preserved fail-closed")
    check(unknownAuthority.executionHandle(operationID: unknownEffect.operationID) != nil, "unknown start retains its execution handle for supervision and evidence")
    check(unknownAuthority.commit(operationID: unknownEffect.operationID, now: now) == .unknownDisposition("spawn-state-ambiguous"), "duplicate commit preserves unknown disposition without retrying")
    check(unknownStarter.effects.count == 1, "unknown disposition never triggers an automatic second start")
    check(unknownAuthority.applyRootTransition(retiring: [unknownRoot.id], admitting: []), "root retirement cancels an unknown-but-possibly-started operation")
    check(unknownHandle.requests == 1, "unknown start handle receives root-retirement cancellation exactly once")
    check(unknownAuthority.completeOperation(operationID: unknownEffect.operationID), "unknown operation releases its handle only after terminal evidence")

    let expired = makeApproval(id: "approval-expired", requestID: "operation-expired", fingerprint: "expired-intent", now: now, expiresAt: now)
    check(!authority.issueApproval(expired, now: now), "zero-lifetime typed approval is rejected")

    // MARK: - v1.1 TargetRootToken, DisplayGeneration (I_12), Non-Allowlisted App Escalation (I_13), and Bridge Transfer Binding (I_11)

    let targetStarter = RecordingCommitStarter()
    let targetHandle = RecordingCancellationHandle()
    targetStarter.result = .started(targetHandle)
    let v11Authority = CanonicalCommitAuthority(effectStarter: targetStarter, protectedReadAdapter: RecordingReadAdapter())
    guard let sshToken1 = v11Authority.activateTargetRoot(mode: .remoteSSH, targetID: "target-box-1", displayDimensions: ExecutionDisplaySize(width: 1920, height: 1080)) else {
        check(false, "activateTargetRoot creates valid remote-ssh TargetRootToken")
        return checks
    }
    check(sshToken1.rawToken == "remote-ssh:target-box-1:1" && v11Authority.isTargetRootActive(sshToken1), "TargetRootToken format matches remote-ssh:<id>:<gen> and is active")
    let sshCommitToken1 = v11Authority.activeTargetCommitRootToken()!
    let sshEffect = makeEffect(operationID: "ssh-op-1", intentFingerprint: "ssh-intent-1", root: sshCommitToken1, kind: .terminalSpawn)
    check(v11Authority.prepare(sshEffect, authorization: CanonicalOperationAuthorization()), "target-bound operation prepares on active TargetRootToken")
    check(v11Authority.commit(operationID: sshEffect.operationID, now: now) == .started, "target-bound operation starts")

    let shaHex = String(repeating: "a", count: 64)
    let bridgeBinding = ApprovalBinding.bridgeTransfer(
        direction: "push",
        sourceSHA256: shaHex,
        sourceSize: 4096,
        targetID: "target-box-1",
        targetPath: "inputs/data.bin",
        purpose: "Upload training file"
    )
    let bridgeChallenge = ApprovalChallenge(
        id: "bridge-app-1",
        requestID: "bridge-req-1",
        requirement: .bridgeTransfer(direction: "push", targetID: "target-box-1", targetPath: "inputs/data.bin", purpose: "Upload training file"),
        binding: bridgeBinding,
        issuedAt: now,
        expiresAt: now.addingTimeInterval(60)
    )
    check(v11Authority.issueApproval(bridgeChallenge, now: now), "bridgeTransfer challenge issues cleanly")
    let bridgeTamperedSHA = ApprovalBinding.bridgeTransfer(
        direction: "push",
        sourceSHA256: String(repeating: "b", count: 64),
        sourceSize: 4096,
        targetID: "target-box-1",
        targetPath: "inputs/data.bin",
        purpose: "Upload training file"
    )
    check(v11Authority.approveLocally(id: bridgeChallenge.id, requestID: bridgeChallenge.requestID, binding: bridgeBinding, now: now), "exact bridgeTransfer challenge approves locally")
    check(!v11Authority.consumeApproval(id: bridgeChallenge.id, requestID: bridgeChallenge.requestID, binding: bridgeTamperedSHA, now: now.addingTimeInterval(1)), "I_11: SHA-256 mismatch cannot consume bridge approval")
    check(v11Authority.consumeApproval(id: bridgeChallenge.id, requestID: bridgeChallenge.requestID, binding: bridgeBinding, now: now.addingTimeInterval(1)), "exact bridgeTransfer approval consumes once")
    check(!v11Authority.consumeApproval(id: bridgeChallenge.id, requestID: bridgeChallenge.requestID, binding: bridgeBinding, now: now.addingTimeInterval(2)), "bridgeTransfer approval is strictly one-use")

    let pendingBridge = ApprovalChallenge(
        id: "bridge-app-2",
        requestID: "bridge-req-2",
        requirement: .bridgeTransfer(direction: "pull", targetID: "target-box-1", targetPath: "out.log", purpose: "Inspect"),
        binding: .bridgeTransfer(direction: "pull", sourceSHA256: shaHex, sourceSize: 128, targetID: "target-box-1", targetPath: "out.log", purpose: "Inspect"),
        issuedAt: now,
        expiresAt: now.addingTimeInterval(60)
    )
    check(v11Authority.issueApproval(pendingBridge, now: now), "pending bridgeTransfer issues before disconnect")
    let retired = v11Authority.retireCurrentTargetRoot(invalidatePendingApprovals: true)
    check(retired == sshToken1 && !v11Authority.isTargetRootActive(sshToken1), "retireCurrentTargetRoot atomically retires TargetRootToken")
    check(targetHandle.requests == 1, "target root retirement cancels active remote operation")
    check(!v11Authority.approveLocally(id: pendingBridge.id, requestID: pendingBridge.requestID, binding: pendingBridge.binding, now: now), "target root retirement invalidates pending bridge approvals")

    // Display generation & coordinate bounds integrity (I_12)
    let genAuthority = CanonicalCommitAuthority()
    let g1 = genAuthority.displayStateSnapshot().generation
    genAuthority.recordScreenCaptureCompleted(displayGeneration: g1, dimensions: ExecutionDisplaySize(width: 1920, height: 1080))
    check(
        genAuthority.validateDisplayCoordinates(x: 960, y: 540, expectedDisplayGeneration: g1) == .valid(generation: g1, dimensions: ExecutionDisplaySize(width: 1920, height: 1080)),
        "I_12: in-bounds click on current display generation succeeds"
    )
    if case let .failClosed(code, _, _, _) = genAuthority.validateDisplayCoordinates(x: 1920, y: 540, expectedDisplayGeneration: g1) {
        check(code == .coordinatesOutOfBounds, "I_12: coordinate equal to logical width fails closed with COORDINATES_OUT_OF_BOUNDS")
    } else {
        check(false, "I_12: out-of-bounds point must fail closed")
    }
    let g2 = genAuthority.bumpDisplayGeneration(dimensions: ExecutionDisplaySize(width: 1280, height: 720))
    check(g2 > g1, "bumpDisplayGeneration increments generation monotonically")
    if case let .failClosed(code, curGen, curDims, _) = genAuthority.validateDisplayCoordinates(x: 500, y: 400, expectedDisplayGeneration: g1) {
        check(code == .displayChangedRecaptureRequired && curGen == g2 && curDims == ExecutionDisplaySize(width: 1280, height: 720), "I_12: stale display click fails closed with DISPLAY_CHANGED_RECAPTURE_REQUIRED and new dimensions")
    } else {
        check(false, "I_12: click after display change must fail closed until screen.capture")
    }
    genAuthority.recordScreenCaptureCompleted(displayGeneration: g2, dimensions: ExecutionDisplaySize(width: 1280, height: 720))
    check(
        genAuthority.validateDisplayCoordinates(x: 500, y: 400, expectedDisplayGeneration: g2) == .valid(generation: g2, dimensions: ExecutionDisplaySize(width: 1280, height: 720)),
        "I_12: fresh screen.capture clears recapture requirement on new generation"
    )

    // Non-allowlisted open-app GUI escalation (I_13)
    _ = genAuthority.startLocalGUISession(duration: .tenMinutes, actionBudget: 10, now: now)
    let nonAllowlistedDecision = genAuthority.evaluateGUIOperation(
        antiSelfApprovalHit: nil,
        destructiveReason: nil,
        sensitiveAppReason: nil,
        nonAllowlistedAppReason: "App 'Calculator' is not on the Allowed Apps list",
        consumeActionBudget: true,
        now: now
    )
    check(
        nonAllowlistedDecision == .requirePerActionApproval(reason: "App 'Calculator' is not on the Allowed Apps list"),
        "I_13: non-allowlisted open app forces per-action approval even during active GUI session"
    )
    let antiSelfWithNonAllowlisted = genAuthority.evaluateGUIOperation(
        antiSelfApprovalHit: "Blocked by Anti-Self-Approval invariant",
        destructiveReason: nil,
        sensitiveAppReason: nil,
        nonAllowlistedAppReason: "Non-allowlisted",
        now: now
    )
    check(
        antiSelfWithNonAllowlisted == .hardBlocked(reason: "Blocked by Anti-Self-Approval invariant"),
        "Anti-Self-Approval still hard-blocks ahead of non-allowlisted escalation"
    )

    return checks
}
