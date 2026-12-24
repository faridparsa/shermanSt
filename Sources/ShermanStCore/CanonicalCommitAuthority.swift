import Foundation

/// Stable, path-free root authority identity. Descriptor identity is supplied by
/// the trusted local resolver and is never accepted from a remote request.
/// Production conformers MUST expose an immutable identity for their entire
/// retained lifetime. A mutable reference implementation can invalidate token
/// hashing/equality and is supported only as an adversarial test double.
package protocol CanonicalRootDescriptor: AnyObject, Sendable {
    var identityFingerprint: String { get }
}

/// A generation token strongly retains the exact validated descriptor-root
/// owner. Equality binds both the generation ID and descriptor identity; a
/// replacement object can never inherit an earlier generation token.
package struct CommitRootToken: Hashable, Sendable {
    package let id: String
    package let descriptor: any CanonicalRootDescriptor
    package var descriptorIdentity: String { descriptor.identityFingerprint }

    package init(id: String, descriptor: any CanonicalRootDescriptor) {
        self.id = id
        self.descriptor = descriptor
    }

    package static func == (lhs: CommitRootToken, rhs: CommitRootToken) -> Bool {
        lhs.id == rhs.id && lhs.descriptor === rhs.descriptor &&
            lhs.descriptorIdentity == rhs.descriptorIdentity
    }

    package func hash(into hasher: inout Hasher) {
        hasher.combine(id)
        hasher.combine(ObjectIdentifier(descriptor))
        hasher.combine(descriptorIdentity)
    }
}

package enum CanonicalEffectKind: Equatable, Sendable {
    case metadataOperation
    case terminalSpawn
    case applicationLaunch
    case protectedRead
}

/// Immutable operation-family plan retained by the canonical authority.
/// Production conformers MUST be immutable value types with immutable stored
/// fields; reference-type plans are forbidden because a caller could mutate a
/// retained object concurrently with commit after a field-by-field snapshot
/// check. Plans are data-only holders: no callbacks or effect methods are
/// permitted. A concrete app plan may retain immutable descriptor-backed local
/// handles whose identity is separately revalidated by the authority/adapter.
/// The mutable reference conformer in CanonicalCommitAuthorityChecks is an
/// adversarial test double only and is not a supported production plan shape.
package protocol CanonicalEffectPlan: Sendable {
    var operationID: String { get }
    var intentFingerprint: String { get }
    var root: CommitRootToken { get }
    var kind: CanonicalEffectKind { get }
    var requiredApprovalBinding: ApprovalBinding? { get }
    var requiredApprovalRequirement: ApprovalRequirement? { get }
    var requiredGrant: CanonicalGrantBinding? { get }
    /// Protected-read plans expose their exact target file identity and content
    /// revision so the authority can bind its syscall plan to the approved plan.
    var requiredTargetDescriptorIdentity: String? { get }
    var requiredProtectedReadRevision: String? { get }
    /// Exact retained descriptor object for protected reads. Identity strings
    /// alone are insufficient because a same-inode descriptor can be substituted.
    var requiredReadDescriptor: (any CanonicalReadDescriptor)? { get }
    var planFingerprint: String { get }
}

extension CanonicalEffectPlan {
    package var requiredTargetDescriptorIdentity: String? { nil }
    package var requiredProtectedReadRevision: String? { nil }
    package var requiredReadDescriptor: (any CanonicalReadDescriptor)? { nil }
}

/// Immutable description of the synchronous effect-start boundary. It retains
/// the exact typed plan object that was prepared; adapters cannot look up or
/// substitute a different plan by operation ID.
package struct CanonicalCommitEffect: Equatable, Sendable {
    package let plan: any CanonicalEffectPlan
    package var operationID: String { plan.operationID }
    package var intentFingerprint: String { plan.intentFingerprint }
    package var root: CommitRootToken { plan.root }
    package var kind: CanonicalEffectKind { plan.kind }
    package var requiredApprovalBinding: ApprovalBinding? { plan.requiredApprovalBinding }
    package var requiredApprovalRequirement: ApprovalRequirement? { plan.requiredApprovalRequirement }
    package var requiredGrant: CanonicalGrantBinding? { plan.requiredGrant }

    package init(plan: any CanonicalEffectPlan) {
        self.plan = plan
    }

    package static func == (lhs: CanonicalCommitEffect, rhs: CanonicalCommitEffect) -> Bool {
        lhs.operationID == rhs.operationID &&
            lhs.intentFingerprint == rhs.intentFingerprint &&
            lhs.root == rhs.root && lhs.kind == rhs.kind &&
            lhs.requiredApprovalBinding == rhs.requiredApprovalBinding &&
            lhs.requiredApprovalRequirement == rhs.requiredApprovalRequirement &&
            lhs.requiredGrant == rhs.requiredGrant &&
            lhs.plan.planFingerprint == rhs.plan.planFingerprint
    }
}

package protocol CanonicalEffectCancellationHandle: Sendable {
    /// Must be bounded, synchronous, idempotent, and safe from any thread.
    /// It may signal a task/process supervisor but must not await or call UI.
    func requestCancellation()
}

package struct CanonicalEffectResult: Equatable, Sendable {
    package let outcome: OperationOutcome
    package let code: OperationResultCode?
    package let sanitizedSummary: String
    package let exitCode: Int32?
    package let outputTruncated: Bool

    package init(
        outcome: OperationOutcome, code: OperationResultCode? = nil,
        sanitizedSummary: String, exitCode: Int32? = nil, outputTruncated: Bool = false
    ) {
        self.outcome = outcome
        self.code = code
        self.sanitizedSummary = sanitizedSummary
        self.exitCode = exitCode
        self.outputTruncated = outputTruncated
    }
}

package protocol CanonicalEffectExecutionHandle: CanonicalEffectCancellationHandle {
    func result() async -> CanonicalEffectResult
}

package enum CanonicalEffectStartResult: Sendable {
    case started(any CanonicalEffectExecutionHandle)
    case definitelyNotStarted(code: String)
    case unknownDisposition(code: String, handle: any CanonicalEffectExecutionHandle)
}

/// Implementations may perform only bounded synchronous preparation/start work
/// (for example fixed descriptor setup and posix_spawn). A process adapter may
/// enqueue its fixed stream-drain and direct-child observation workers before
/// returning, but must not await, call UI code, wait for process lifetime, or
/// perform arbitrary/unbounded work. The authority invokes start while holding
/// its non-recursive state lock: implementations MUST NOT call back into this
/// authority, invoke a facade that may call it, or synchronously wait on work
/// that needs the authority lock. They must return only after the OS start
/// primitive has a definite started / definitely-not-started / unknown result.
package protocol CanonicalEffectStarter: Sendable {
    func start(_ effect: CanonicalCommitEffect) -> CanonicalEffectStartResult
}

package struct CanonicalGrantBinding: Equatable, Sendable {
    package let id: String
    package let revision: UInt64
    package let grant: SensitiveDataGrant
    package let target: ScopedLocation
    package let descriptorIdentity: String

    package init(id: String, revision: UInt64, grant: SensitiveDataGrant, target: ScopedLocation, descriptorIdentity: String) {
        self.id = id
        self.revision = revision
        self.grant = grant
        self.target = target
        self.descriptorIdentity = descriptorIdentity
    }
}

package struct CanonicalOperationAuthorization: Equatable, Sendable {
    package let approvalID: String?
    package let approvalBinding: ApprovalBinding?
    package let approvalRequirement: ApprovalRequirement?
    package let grant: CanonicalGrantBinding?

    package init(
        approvalID: String? = nil,
        approvalBinding: ApprovalBinding? = nil,
        approvalRequirement: ApprovalRequirement? = nil,
        grant: CanonicalGrantBinding? = nil
    ) {
        self.approvalID = approvalID
        self.approvalBinding = approvalBinding
        self.approvalRequirement = approvalRequirement
        self.grant = grant
    }
}

package enum CanonicalCommitDisposition: Equatable, Sendable {
    case denied(String)
    case started
    case definitelyNotStarted(String)
    case unknownDisposition(String)
}

/// A single synchronous state cell for commit-relevant approval, grant, root,
/// and operation state. It is intentionally standalone: callers must migrate
/// every canonical writer here before treating this as production authority.
/// The lock is held only for bounded state transitions and the typed synchronous
/// effect-start call; it is never held across process lifetime or protected I/O.
private final class RejectingCanonicalEffectStarter: CanonicalEffectStarter, Sendable {
    func start(_ effect: CanonicalCommitEffect) -> CanonicalEffectStartResult {
        .definitelyNotStarted(code: "no-effect-adapter-installed")
    }
}

private final class RejectingProtectedReadAdapter: ProtectedReadSyscallAdapter, Sendable {
    func read(descriptor: Int32, offset: UInt64, maximumBytes: Int) -> ProtectedReadOutcome {
        .denied
    }
}

package final class CanonicalCommitAuthority: @unchecked Sendable {
    package static let maximumProtectedReadBytes = 64 * 1024

    private enum ApprovalState { case pending, approved, consumed, invalidated }
    private struct Approval {
        let challenge: ApprovalChallenge
        var state: ApprovalState
    }
    private struct Grant {
        var revision: UInt64
        var value: SensitiveDataGrant
        let target: ScopedLocation?
        let descriptorIdentity: String?
        var nextReadSequence: UInt64
    }
    private struct ProtectedReadDescriptorSnapshot: Equatable, Sendable {
        let fileDescriptor: Int32
        let identityFingerprint: String
        let rootIdentityFingerprint: String
    }
    private struct ProtectedReadPlan {
        let grantID: String
        let grantRevision: UInt64
        let root: CommitRootToken
        let descriptor: any CanonicalReadDescriptor
        let descriptorFileDescriptor: Int32
        let descriptorIdentityFingerprint: String
        let descriptorRootIdentityFingerprint: String
        let target: ScopedLocation
        let purpose: String
        let category: SensitiveDataCategory
        let maximumBytes: Int
        var inFlightSequence: UInt64?
        var pendingResultSequence: UInt64?
        var pendingResult: ProtectedReadResult?
    }
    private enum OperationState { case prepared, committing, started, cancellationRequested, completed, failed, unknown }
    /// Captures every commit-relevant plan field at prepare. Canonical plans are
    /// data-only by contract, but this snapshot also fails closed if a reference
    /// implementation mutates its evidence before the synchronous start.
    private struct OperationPlanSnapshot: Sendable {
        let operationID: String
        let intentFingerprint: String
        let rootID: String
        let rootDescriptorObject: ObjectIdentifier
        let rootDescriptorIdentity: String
        let kind: CanonicalEffectKind
        let requiredApprovalBinding: ApprovalBinding?
        let requiredApprovalRequirement: ApprovalRequirement?
        let requiredGrant: CanonicalGrantBinding?
        let requiredTargetDescriptorIdentity: String?
        let requiredProtectedReadRevision: String?
        let requiredReadDescriptorObject: ObjectIdentifier?
        let planFingerprint: String

        init(effect: CanonicalCommitEffect) {
            operationID = effect.operationID
            intentFingerprint = effect.intentFingerprint
            rootID = effect.root.id
            rootDescriptorObject = ObjectIdentifier(effect.root.descriptor)
            rootDescriptorIdentity = effect.root.descriptorIdentity
            kind = effect.kind
            requiredApprovalBinding = effect.requiredApprovalBinding
            requiredApprovalRequirement = effect.requiredApprovalRequirement
            requiredGrant = effect.requiredGrant
            requiredTargetDescriptorIdentity = effect.plan.requiredTargetDescriptorIdentity
            requiredProtectedReadRevision = effect.plan.requiredProtectedReadRevision
            requiredReadDescriptorObject = effect.plan.requiredReadDescriptor.map { ObjectIdentifier($0) }
            planFingerprint = effect.plan.planFingerprint
        }

        func matches(_ effect: CanonicalCommitEffect) -> Bool {
            effect.operationID == operationID &&
            effect.intentFingerprint == intentFingerprint &&
            effect.root.id == rootID &&
            ObjectIdentifier(effect.root.descriptor) == rootDescriptorObject &&
            effect.root.descriptorIdentity == rootDescriptorIdentity &&
            effect.kind == kind &&
            effect.requiredApprovalBinding == requiredApprovalBinding &&
            effect.requiredApprovalRequirement == requiredApprovalRequirement &&
            effect.requiredGrant == requiredGrant &&
            effect.plan.requiredTargetDescriptorIdentity == requiredTargetDescriptorIdentity &&
            effect.plan.requiredProtectedReadRevision == requiredProtectedReadRevision &&
            effect.plan.requiredReadDescriptor.map { ObjectIdentifier($0) } == requiredReadDescriptorObject &&
            effect.plan.planFingerprint == planFingerprint
        }
    }
    private struct Operation {
        let effect: CanonicalCommitEffect
        let planSnapshot: OperationPlanSnapshot
        let authorization: CanonicalOperationAuthorization
        var state: OperationState
        var executionHandle: (any CanonicalEffectExecutionHandle)?
        var commitDisposition: CanonicalCommitDisposition?
    }

    private let lock = NSLock()
    private let effectStarter: any CanonicalEffectStarter
    private let protectedReadAdapter: any ProtectedReadSyscallAdapter
    private let replayLedger: CanonicalReplayLedger
    private var activeRoots: [String: CommitRootToken] = [:]
    private var seenRootIDs: Set<String> = []
    private var approvals: [String: Approval] = [:]
    private var issuedApprovalRequestIDs: Set<String> = []
    private var grants: [String: Grant] = [:]
    private var operations: [String: Operation] = [:]
    private var protectedReadPlans: [String: ProtectedReadPlan] = [:]
    private var inFlightProtectedReadGrantIDs: Set<String> = []
    private var pendingProtectedReadGrantIDs: Set<String> = []
    private var activeGUISessions: [ProfileScopeID: SupervisedGUISessionSnapshot] = [:]
    private var activeTerminalSessions: [ProfileScopeID: SupervisedTerminalSessionSnapshot] = [:]
    private var targetSessionGeneration: UInt64 = 0
    private var activeTargetRoot: (token: TargetRootToken, commitToken: CommitRootToken)?
    private var currentDisplayGeneration: UInt64 = 1
    private var currentDisplayDimensions: ExecutionDisplaySize?
    private var lastCapturedDisplayGeneration: UInt64?
    private var staleDisplayNeedsRecapture: Bool = false
    private var hasGUIActivityOnCurrentDisplay: Bool = false

    package convenience init(replayLedger: CanonicalReplayLedger = CanonicalReplayLedger()) {
        self.init(
            effectStarter: RejectingCanonicalEffectStarter(),
            protectedReadAdapter: RejectingProtectedReadAdapter(),
            replayLedger: replayLedger
        )
    }

    package init(
        effectStarter: any CanonicalEffectStarter,
        protectedReadAdapter: any ProtectedReadSyscallAdapter,
        replayLedger: CanonicalReplayLedger = CanonicalReplayLedger()
    ) {
        self.effectStarter = effectStarter
        self.protectedReadAdapter = protectedReadAdapter
        self.replayLedger = replayLedger
    }

    @discardableResult
    package func applyRootTransition(retiring: [String], admitting: [CommitRootToken]) -> Bool {
        lock.lock()
        guard Set(retiring).count == retiring.count,
              Set(admitting.map(\.id)).count == admitting.count,
              retiring.allSatisfy({ activeRoots[$0] != nil }),
              admitting.allSatisfy({ !$0.id.isEmpty && !$0.descriptorIdentity.isEmpty && !seenRootIDs.contains($0.id) }),
              Set(admitting.map(\.id)).isDisjoint(with: Set(retiring)) else {
            lock.unlock()
            return false
        }

        let retiringIDs = Set(retiring)
        for id in retiring { activeRoots.removeValue(forKey: id) }
        let retiringReadPlanIDs = protectedReadPlans.compactMap { operationID, plan in
            retiringIDs.contains(plan.root.id) ? operationID : nil
        }
        for operationID in retiringReadPlanIDs {
            if let plan = protectedReadPlans.removeValue(forKey: operationID) {
                pendingProtectedReadGrantIDs.remove(plan.grantID)
            }
        }
        for (operationID, var operation) in operations
        where retiringIDs.contains(operation.effect.root.id) && operation.state == .prepared {
            operation.state = .failed
            operations[operationID] = operation
        }
        var executionHandles: [any CanonicalEffectExecutionHandle] = []
        for (operationID, var operation) in operations
        where retiringIDs.contains(operation.effect.root.id) && (operation.state == .started || operation.state == .unknown) {
            operation.state = .cancellationRequested
            if let handle = operation.executionHandle { executionHandles.append(handle) }
            operations[operationID] = operation
        }
        for token in admitting {
            activeRoots[token.id] = token
            seenRootIDs.insert(token.id)
        }
        lock.unlock()

        // State retirement linearizes before cancellation requests. The handles
        // are typed, synchronous, and invoked outside the authority lock.
        executionHandles.forEach { $0.requestCancellation() }
        return true
    }

    package func isRootActive(_ token: CommitRootToken) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return activeRoots[token.id] == token
    }

    /// The shared authority is the sole owner of replay reservations. The
    /// ledger uses its own narrow lock so reservation never nests with the
    /// commit-state lock or invokes operation code while locked.
    package func reserveRemoteRequest(
        peer: CanonicalTunnelPeerContext,
        requestID: String,
        requestDigest: String,
        operationID: String,
        now: UInt64
    ) -> CanonicalReplayReservation {
        replayLedger.reserve(
            peer: peer, requestID: requestID, requestDigest: requestDigest,
            operationID: operationID, now: now
        )
    }

    @discardableResult
    package func completeRemoteRequest(
        peerID: String,
        requestID: String,
        requestDigest: String,
        operationID: String,
        now: UInt64
    ) -> Bool {
        replayLedger.complete(
            peerID: peerID, requestID: requestID, requestDigest: requestDigest,
            operationID: operationID, now: now
        )
    }

    package func pruneExpiredReplayEntries(now: UInt64) -> Int {
        replayLedger.pruneExpired(now: now)
    }

    package var replayReservationCount: Int { replayLedger.count }

    @discardableResult
    package func issueApproval(_ challenge: ApprovalChallenge, now: Date) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !challenge.id.isEmpty, !challenge.requestID.isEmpty,
              now >= challenge.issuedAt, now < challenge.expiresAt,
              challenge.expiresAt.timeIntervalSince(challenge.issuedAt) <= OneUseApprovalLedger.maximumChallengeLifetime,
              OneUseApprovalLedger.bindingIsWellFormed(challenge.binding),
              OneUseApprovalLedger.requirementMatchesBinding(challenge.requirement, challenge.binding),
              approvals[challenge.id] == nil,
              !issuedApprovalRequestIDs.contains(challenge.requestID) else { return false }
        approvals[challenge.id] = Approval(challenge: challenge, state: .pending)
        issuedApprovalRequestIDs.insert(challenge.requestID)
        return true
    }

    @discardableResult
    package func approveLocally(id: String, requestID: String, binding: ApprovalBinding, now: Date) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard var approval = approvals[id], approval.state == .pending,
              approval.challenge.requestID == requestID,
              approval.challenge.binding == binding,
              now >= approval.challenge.issuedAt, now < approval.challenge.expiresAt else { return false }
        approval.state = .approved
        approvals[id] = approval
        return true
    }

    package func invalidateApproval(id: String) {
        lock.lock(); defer { lock.unlock() }
        guard var approval = approvals[id], approval.state != .consumed else { return }
        approval.state = .invalidated
        approvals[id] = approval
    }

    /// Consumes a locally approved one-use challenge bound to the exact
    /// requestID and ApprovalBinding within its validity window.
    @discardableResult
    package func consumeApproval(id: String, requestID: String, binding: ApprovalBinding, now: Date) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard var approval = approvals[id], approval.state == .approved,
              approval.challenge.requestID == requestID,
              approval.challenge.binding == binding,
              now >= approval.challenge.issuedAt, now < approval.challenge.expiresAt else { return false }
        approval.state = .consumed
        approvals[id] = approval
        return true
    }

    // MARK: - Supervised GUI Session

    /// Returns all currently active in-memory supervised GUI sessions keyed by `ProfileScopeID`.
    package func activeGUISessionsByScope(now: Date = Date()) -> [ProfileScopeID: SupervisedGUISessionSnapshot] {
        lock.lock(); defer { lock.unlock() }
        var live: [ProfileScopeID: SupervisedGUISessionSnapshot] = [:]
        var expired: [ProfileScopeID] = []
        for (scope, session) in activeGUISessions {
            if session.isActive(at: now) {
                live[scope] = session
            } else {
                expired.append(scope)
            }
        }
        for scope in expired {
            activeGUISessions.removeValue(forKey: scope)
        }
        return live
    }

    /// Returns the current in-memory supervised GUI session for a specific `ProfileScopeID` if it has not expired.
    package func guiSessionSnapshot(
        scopeID: ProfileScopeID = .defaultScope,
        now: Date = Date()
    ) -> SupervisedGUISessionSnapshot? {
        lock.lock(); defer { lock.unlock() }
        guard let session = activeGUISessions[scopeID] else { return nil }
        guard session.isActive(at: now) else {
            activeGUISessions.removeValue(forKey: scopeID)
            return nil
        }
        return session
    }

    /// Evaluates a GUI/screen operation atomically within `scopeID` against:
    /// 1) Mandatory Anti-Self-Approval hard-block (never prompts),
    /// 2) Per-action escalation for destructive shortcuts, sensitive apps, and non-allowlisted open apps,
    /// 3) Active time-boxed supervised GUI session state scoped strictly to `scopeID`.
    package func evaluateGUIOperation(
        scopeID: ProfileScopeID = .defaultScope,
        antiSelfApprovalHit: String?,
        destructiveReason: String?,
        sensitiveAppReason: String?,
        nonAllowlistedAppReason: String? = nil,
        requestedSessionDuration: SupervisedGUISessionDuration = .tenMinutes,
        requestedDurationSeconds: Int? = nil,
        actionBudgetLimit: Int? = nil,
        consumeActionBudget: Bool = false,
        now: Date = Date()
    ) -> SupervisedGUISessionDecision {
        lock.lock(); defer { lock.unlock() }

        // Mandatory Anti-Self-Approval Invariant: always hard-blocks even if a session is active.
        if let antiSelfApprovalHit, !antiSelfApprovalHit.isEmpty {
            return .hardBlocked(reason: antiSelfApprovalHit)
        }

        if let destructiveReason, !destructiveReason.isEmpty {
            return .requirePerActionApproval(reason: destructiveReason)
        }

        if let sensitiveAppReason, !sensitiveAppReason.isEmpty {
            return .requirePerActionApproval(reason: sensitiveAppReason)
        }

        if let nonAllowlistedAppReason, !nonAllowlistedAppReason.isEmpty {
            return .requirePerActionApproval(reason: nonAllowlistedAppReason)
        }

        let effectiveRequestedSeconds = max(0, requestedDurationSeconds ?? requestedSessionDuration.rawValue)

        guard let session = activeGUISessions[scopeID] else {
            guard effectiveRequestedSeconds > 0 else {
                return .requirePerActionApproval(reason: "Per-command GUI supervision requires individual approval for this action.")
            }
            return .requireSessionApproval(durationSeconds: effectiveRequestedSeconds)
        }
        guard session.isActive(at: now) else {
            activeGUISessions.removeValue(forKey: scopeID)
            guard effectiveRequestedSeconds > 0 else {
                return .requirePerActionApproval(reason: "Per-command GUI supervision requires individual approval for this action.")
            }
            return .requireSessionApproval(durationSeconds: effectiveRequestedSeconds)
        }
        if session.isPaused {
            return .sessionPaused
        }
        let effectiveLimit = actionBudgetLimit ?? session.actionBudget
        if let limit = effectiveLimit, limit > 0, session.actionCount >= limit {
            activeGUISessions[scopeID] = SupervisedGUISessionSnapshot(
                sessionID: session.sessionID,
                startedAt: session.startedAt,
                expiresAt: session.expiresAt,
                isPaused: true,
                pauseReason: .budgetExhausted,
                actionCount: session.actionCount,
                actionBudget: limit
            )
            return .actionBudgetExhausted(count: session.actionCount, limit: limit)
        }
        if consumeActionBudget {
            activeGUISessions[scopeID] = SupervisedGUISessionSnapshot(
                sessionID: session.sessionID,
                startedAt: session.startedAt,
                expiresAt: session.expiresAt,
                isPaused: false,
                pauseReason: nil,
                actionCount: session.actionCount + 1,
                actionBudget: effectiveLimit
            )
        }
        return .allow(sessionID: session.sessionID)
    }

    /// Atomically consumes an approved one-use session challenge and starts the
    /// in-memory time-boxed Supervised GUI Session for `scopeID` inside the single authority lock.
    @discardableResult
    package func startApprovedGUISession(
        scopeID: ProfileScopeID = .defaultScope,
        approvalID: String,
        requestID: String,
        binding: ApprovalBinding,
        duration: SupervisedGUISessionDuration,
        actionBudget: Int? = nil,
        now: Date = Date()
    ) -> SupervisedGUISessionSnapshot? {
        startApprovedGUISession(
            scopeID: scopeID,
            approvalID: approvalID,
            requestID: requestID,
            binding: binding,
            durationSeconds: duration.rawValue,
            actionBudget: actionBudget,
            now: now
        )
    }

    @discardableResult
    package func startApprovedGUISession(
        scopeID: ProfileScopeID = .defaultScope,
        approvalID: String,
        requestID: String,
        binding: ApprovalBinding,
        durationSeconds: Int,
        actionBudget: Int? = nil,
        now: Date = Date()
    ) -> SupervisedGUISessionSnapshot? {
        lock.lock(); defer { lock.unlock() }
        guard durationSeconds > 0,
              case let .supervisedGUISession(bindingDuration, _, _) = binding,
              bindingDuration == durationSeconds,
              var approval = approvals[approvalID],
              approval.state == .approved,
              approval.challenge.requestID == requestID,
              approval.challenge.binding == binding,
              now >= approval.challenge.issuedAt,
              now < approval.challenge.expiresAt else {
            return nil
        }
        approval.state = .consumed
        approvals[approvalID] = approval

        let session = SupervisedGUISessionSnapshot(
            sessionID: UUID().uuidString.lowercased(),
            startedAt: now,
            expiresAt: now.addingTimeInterval(TimeInterval(durationSeconds)),
            isPaused: false,
            pauseReason: nil,
            actionCount: 1,
            actionBudget: actionBudget
        )
        activeGUISessions[scopeID] = session
        return session
    }

    /// Starts a time-boxed Supervised GUI Session for `scopeID` directly from local UI interaction.
    @discardableResult
    package func startLocalGUISession(
        scopeID: ProfileScopeID = .defaultScope,
        duration: SupervisedGUISessionDuration,
        actionBudget: Int? = nil,
        now: Date = Date()
    ) -> SupervisedGUISessionSnapshot {
        startLocalGUISession(
            scopeID: scopeID,
            durationSeconds: duration.rawValue,
            actionBudget: actionBudget,
            now: now
        )
    }

    @discardableResult
    package func startLocalGUISession(
        scopeID: ProfileScopeID = .defaultScope,
        durationSeconds: Int,
        actionBudget: Int? = nil,
        now: Date = Date()
    ) -> SupervisedGUISessionSnapshot {
        lock.lock(); defer { lock.unlock() }
        let clampedSeconds = max(0, durationSeconds)
        let session = SupervisedGUISessionSnapshot(
            sessionID: UUID().uuidString.lowercased(),
            startedAt: now,
            expiresAt: now.addingTimeInterval(TimeInterval(clampedSeconds)),
            isPaused: false,
            pauseReason: nil,
            actionCount: 0,
            actionBudget: actionBudget
        )
        activeGUISessions[scopeID] = session
        return session
    }

    @discardableResult
    package func pauseGUISession(scopeID: ProfileScopeID = .defaultScope, now: Date = Date()) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let session = activeGUISessions[scopeID], session.isActive(at: now) else {
            activeGUISessions.removeValue(forKey: scopeID)
            return false
        }
        activeGUISessions[scopeID] = SupervisedGUISessionSnapshot(
            sessionID: session.sessionID,
            startedAt: session.startedAt,
            expiresAt: session.expiresAt,
            isPaused: true,
            pauseReason: .manual,
            actionCount: session.actionCount,
            actionBudget: session.actionBudget
        )
        return true
    }

    @discardableResult
    package func resumeGUISession(
        scopeID: ProfileScopeID = .defaultScope,
        resetActionCount: Bool = true,
        now: Date = Date()
    ) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let session = activeGUISessions[scopeID], session.isActive(at: now) else {
            activeGUISessions.removeValue(forKey: scopeID)
            return false
        }
        activeGUISessions[scopeID] = SupervisedGUISessionSnapshot(
            sessionID: session.sessionID,
            startedAt: session.startedAt,
            expiresAt: session.expiresAt,
            isPaused: false,
            pauseReason: nil,
            actionCount: resetActionCount ? 0 : session.actionCount,
            actionBudget: session.actionBudget
        )
        return true
    }

    /// Immediately terminates either the specified `scopeID`'s GUI session or all GUI sessions
    /// (when `scopeID == nil`, e.g., Emergency Kill-Switch) and invalidates pending GUI challenges.
    @discardableResult
    package func revokeGUISession(scopeID: ProfileScopeID? = nil) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let hadSession: Bool
        if let scopeID {
            hadSession = activeGUISessions.removeValue(forKey: scopeID) != nil
        } else {
            hadSession = !activeGUISessions.isEmpty
            activeGUISessions.removeAll()
        }
        var invalidatedAny = false
        for (id, var approval) in approvals where approval.state == .pending || approval.state == .approved {
            switch approval.challenge.binding {
            case .supervisedGUISession, .guiAction:
                approval.state = .invalidated
                approvals[id] = approval
                invalidatedAny = true
            default:
                break
            }
        }
        return hadSession || invalidatedAny
    }

    // MARK: - Supervised Terminal Session

    /// Returns all currently active in-memory supervised terminal sessions keyed by `ProfileScopeID`.
    package func activeTerminalSessionsByScope(now: Date = Date()) -> [ProfileScopeID: SupervisedTerminalSessionSnapshot] {
        lock.lock(); defer { lock.unlock() }
        var live: [ProfileScopeID: SupervisedTerminalSessionSnapshot] = [:]
        var expired: [ProfileScopeID] = []
        for (scope, session) in activeTerminalSessions {
            if session.isActive(at: now) {
                live[scope] = session
            } else {
                expired.append(scope)
            }
        }
        for scope in expired {
            activeTerminalSessions.removeValue(forKey: scope)
        }
        return live
    }

    /// Returns the current in-memory supervised terminal session for `scopeID` if it has not expired.
    package func terminalSessionSnapshot(
        scopeID: ProfileScopeID = .defaultScope,
        now: Date = Date()
    ) -> SupervisedTerminalSessionSnapshot? {
        lock.lock(); defer { lock.unlock() }
        guard let session = activeTerminalSessions[scopeID] else { return nil }
        guard session.isActive(at: now) else {
            activeTerminalSessions.removeValue(forKey: scopeID)
            return nil
        }
        return session
    }

    /// Evaluates a non-routine, non-critical terminal command strictly within `scopeID`.
    package func evaluateTerminalOperation(
        scopeID: ProfileScopeID = .defaultScope,
        requestedSessionDuration: SupervisedTerminalSessionDuration = .tenMinutes,
        requestedDurationSeconds: Int? = nil,
        commandBudgetLimit: Int? = nil,
        consumeCommandBudget: Bool = false,
        now: Date = Date()
    ) -> SupervisedTerminalSessionDecision {
        lock.lock(); defer { lock.unlock() }

        let effectiveRequestedSeconds = max(0, requestedDurationSeconds ?? requestedSessionDuration.rawValue)

        if let session = activeTerminalSessions[scopeID] {
            guard session.isActive(at: now) else {
                activeTerminalSessions.removeValue(forKey: scopeID)
                return effectiveRequestedSeconds > 0
                    ? .requireSessionApproval(durationSeconds: effectiveRequestedSeconds)
                    : .requirePerCommandApproval
            }
            if session.isPaused {
                return .sessionPaused
            }
            let effectiveLimit = commandBudgetLimit ?? session.commandBudget
            if let limit = effectiveLimit, limit > 0, session.commandCount >= limit {
                activeTerminalSessions[scopeID] = SupervisedTerminalSessionSnapshot(
                    sessionID: session.sessionID,
                    startedAt: session.startedAt,
                    expiresAt: session.expiresAt,
                    isPaused: true,
                    pauseReason: .budgetExhausted,
                    commandCount: session.commandCount,
                    commandBudget: limit
                )
                return .commandBudgetExhausted(count: session.commandCount, limit: limit)
            }
            if consumeCommandBudget {
                activeTerminalSessions[scopeID] = SupervisedTerminalSessionSnapshot(
                    sessionID: session.sessionID,
                    startedAt: session.startedAt,
                    expiresAt: session.expiresAt,
                    isPaused: false,
                    pauseReason: nil,
                    commandCount: session.commandCount + 1,
                    commandBudget: effectiveLimit
                )
            }
            return .allow(sessionID: session.sessionID)
        }

        guard effectiveRequestedSeconds > 0 else {
            return .requirePerCommandApproval
        }
        return .requireSessionApproval(durationSeconds: effectiveRequestedSeconds)
    }

    /// Atomically consumes an approved one-use terminal session challenge and
    /// starts the in-memory time-boxed Supervised Terminal Session for `scopeID`.
    @discardableResult
    package func startApprovedTerminalSession(
        scopeID: ProfileScopeID = .defaultScope,
        approvalID: String,
        requestID: String,
        binding: ApprovalBinding,
        duration: SupervisedTerminalSessionDuration,
        commandBudget: Int? = nil,
        now: Date = Date()
    ) -> SupervisedTerminalSessionSnapshot? {
        startApprovedTerminalSession(
            scopeID: scopeID,
            approvalID: approvalID,
            requestID: requestID,
            binding: binding,
            durationSeconds: duration.rawValue,
            commandBudget: commandBudget,
            now: now
        )
    }

    @discardableResult
    package func startApprovedTerminalSession(
        scopeID: ProfileScopeID = .defaultScope,
        approvalID: String,
        requestID: String,
        binding: ApprovalBinding,
        durationSeconds: Int,
        commandBudget: Int? = nil,
        now: Date = Date()
    ) -> SupervisedTerminalSessionSnapshot? {
        lock.lock(); defer { lock.unlock() }
        guard durationSeconds > 0,
              case let .supervisedTerminalSession(bindingDuration, _, _) = binding,
              bindingDuration == durationSeconds,
              var approval = approvals[approvalID],
              approval.state == .approved,
              approval.challenge.requestID == requestID,
              approval.challenge.binding == binding,
              now >= approval.challenge.issuedAt,
              now < approval.challenge.expiresAt else {
            return nil
        }
        approval.state = .consumed
        approvals[approvalID] = approval

        let session = SupervisedTerminalSessionSnapshot(
            sessionID: UUID().uuidString.lowercased(),
            startedAt: now,
            expiresAt: now.addingTimeInterval(TimeInterval(durationSeconds)),
            isPaused: false,
            commandCount: 1,
            commandBudget: commandBudget
        )
        activeTerminalSessions[scopeID] = session
        return session
    }

    /// Starts a time-boxed Supervised Terminal Session for `scopeID` directly from local UI.
    @discardableResult
    package func startLocalTerminalSession(
        scopeID: ProfileScopeID = .defaultScope,
        duration: SupervisedTerminalSessionDuration,
        commandBudget: Int? = nil,
        now: Date = Date()
    ) -> SupervisedTerminalSessionSnapshot? {
        startLocalTerminalSession(
            scopeID: scopeID,
            durationSeconds: duration.rawValue,
            commandBudget: commandBudget,
            now: now
        )
    }

    @discardableResult
    package func startLocalTerminalSession(
        scopeID: ProfileScopeID = .defaultScope,
        durationSeconds: Int,
        commandBudget: Int? = nil,
        now: Date = Date()
    ) -> SupervisedTerminalSessionSnapshot? {
        guard durationSeconds > 0 else { return nil }
        lock.lock(); defer { lock.unlock() }
        let session = SupervisedTerminalSessionSnapshot(
            sessionID: UUID().uuidString.lowercased(),
            startedAt: now,
            expiresAt: now.addingTimeInterval(TimeInterval(durationSeconds)),
            isPaused: false,
            commandCount: 0,
            commandBudget: commandBudget
        )
        activeTerminalSessions[scopeID] = session
        return session
    }

    @discardableResult
    package func pauseTerminalSession(scopeID: ProfileScopeID = .defaultScope, now: Date = Date()) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let session = activeTerminalSessions[scopeID], session.isActive(at: now) else {
            activeTerminalSessions.removeValue(forKey: scopeID)
            return false
        }
        activeTerminalSessions[scopeID] = SupervisedTerminalSessionSnapshot(
            sessionID: session.sessionID,
            startedAt: session.startedAt,
            expiresAt: session.expiresAt,
            isPaused: true,
            pauseReason: .manual,
            commandCount: session.commandCount,
            commandBudget: session.commandBudget
        )
        return true
    }

    @discardableResult
    package func resumeTerminalSession(
        scopeID: ProfileScopeID = .defaultScope,
        resetCommandCount: Bool = true,
        now: Date = Date()
    ) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let session = activeTerminalSessions[scopeID], session.isActive(at: now) else {
            activeTerminalSessions.removeValue(forKey: scopeID)
            return false
        }
        activeTerminalSessions[scopeID] = SupervisedTerminalSessionSnapshot(
            sessionID: session.sessionID,
            startedAt: session.startedAt,
            expiresAt: session.expiresAt,
            isPaused: false,
            pauseReason: nil,
            commandCount: resetCommandCount ? 0 : session.commandCount,
            commandBudget: session.commandBudget
        )
        return true
    }

    /// Immediately terminates either `scopeID`'s terminal session or all terminal sessions (`scopeID == nil`).
    @discardableResult
    package func revokeTerminalSession(scopeID: ProfileScopeID? = nil) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let hadSession: Bool
        if let scopeID {
            hadSession = activeTerminalSessions.removeValue(forKey: scopeID) != nil
        } else {
            hadSession = !activeTerminalSessions.isEmpty
            activeTerminalSessions.removeAll()
        }
        var invalidatedAny = false
        for (id, var approval) in approvals where approval.state == .pending || approval.state == .approved {
            if case .supervisedTerminalSession = approval.challenge.binding {
                approval.state = .invalidated
                approvals[id] = approval
                invalidatedAny = true
            }
        }
        return hadSession || invalidatedAny
    }

    @discardableResult
    package func installGrant(_ binding: CanonicalGrantBinding, now: Date) -> Bool {
        guard binding.target.isCanonical, binding.grant.folder.contains(binding.target),
              !binding.descriptorIdentity.isEmpty else { return false }
        return installGrantRecord(id: binding.id, grant: binding.grant, revision: binding.revision, target: binding.target, descriptorIdentity: binding.descriptorIdentity, now: now)
    }

    @discardableResult
    package func installGrantRecord(id: String, grant: SensitiveDataGrant, revision: UInt64 = 1, target: ScopedLocation? = nil, descriptorIdentity: String? = nil, now: Date) -> Bool {
        let effectiveNow = max(now, Date())
        lock.lock(); defer { lock.unlock() }
        let normalizedPurpose = grant.purpose.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, revision > 0,
              grant.origin == .localControlPanel, !grant.revoked,
              grant.folder.isCanonical, !grant.folder.pathComponents.isEmpty,
              !normalizedPurpose.isEmpty, normalizedPurpose == grant.purpose,
              grant.purpose.count <= 300,
              grant.expiresAt > effectiveNow, effectiveNow >= grant.createdAt,
              grant.expiresAt.timeIntervalSince(grant.createdAt) <= OperationPolicy.maximumGrantLifetime,
              target.map({ $0.isCanonical && grant.folder.contains($0) }) ?? true,
              descriptorIdentity.map({ !$0.isEmpty }) ?? true,
              grants[id] == nil else { return false }
        grants[id] = Grant(revision: revision, value: grant, target: target, descriptorIdentity: descriptorIdentity, nextReadSequence: 0)
        return true
    }

    package func localGrantRecords() -> [SensitiveGrantRecord] {
        lock.lock(); defer { lock.unlock() }
        return grants.map { SensitiveGrantRecord(id: $0.key, grant: $0.value.value) }
            .sorted { $0.grant.createdAt > $1.grant.createdAt }
    }

    /// Produces a revisioned binding only from a currently active authority-owned
    /// grant. The caller cannot supply or override the revision, scope, or grant
    /// metadata; target and descriptor identity are checked while holding the
    /// same lock used by revocation and protected-read claims.
    package func canonicalGrantBinding(
        id: String,
        target: ScopedLocation,
        descriptorIdentity: String,
        now: Date
    ) -> CanonicalGrantBinding? {
        let effectiveNow = max(now, Date())
        lock.lock()
        defer { lock.unlock() }
        guard let record = grants[id],
              !record.value.revoked,
              record.value.origin == .localControlPanel,
              record.value.expiresAt > effectiveNow,
              effectiveNow >= record.value.createdAt,
              record.value.folder.contains(target),
              target.isCanonical,
              !descriptorIdentity.isEmpty,
              record.target.map({ $0 == target }) ?? true,
              record.descriptorIdentity.map({ $0 == descriptorIdentity }) ?? true else {
            return nil
        }
        return CanonicalGrantBinding(
            id: id,
            revision: record.revision,
            grant: record.value,
            target: target,
            descriptorIdentity: descriptorIdentity
        )
    }

    @discardableResult
    package func revokeGrant(id: String) -> Bool {
        lock.lock()
        guard var grant = grants[id], !grant.value.revoked else {
            lock.unlock()
            return false
        }
        let old = grant.value
        grant.value = SensitiveDataGrant(
            category: old.category, folder: old.folder, purpose: old.purpose,
            createdAt: old.createdAt, expiresAt: old.expiresAt,
            origin: old.origin, revoked: true
        )
        if grant.revision < UInt64.max {
            grant.revision += 1
        }
        grants[id] = grant
        let revokedReadPlanIDs = protectedReadPlans.compactMap { operationID, plan in
            plan.grantID == id ? operationID : nil
        }
        for operationID in revokedReadPlanIDs {
            protectedReadPlans.removeValue(forKey: operationID)
        }
        pendingProtectedReadGrantIDs.remove(id)

        for (operationID, var operation) in operations
        where operation.authorization.grant?.id == id && operation.state == .prepared {
            operation.state = .failed
            operations[operationID] = operation
        }
        var executionHandles: [any CanonicalEffectExecutionHandle] = []
        for (operationID, var operation) in operations
        where operation.authorization.grant?.id == id && (operation.state == .started || operation.state == .unknown) {
            operation.state = .cancellationRequested
            if let handle = operation.executionHandle { executionHandles.append(handle) }
            operations[operationID] = operation
        }
        lock.unlock()

        // Revocation/revision change linearizes before cancellation requests.
        executionHandles.forEach { $0.requestCancellation() }
        return true
    }

    package func executionHandle(operationID: String) -> (any CanonicalEffectExecutionHandle)? {
        lock.lock(); defer { lock.unlock() }
        guard let operation = operations[operationID],
              operation.state == .started || operation.state == .unknown || operation.state == .cancellationRequested else { return nil }
        return operation.executionHandle
    }

    @discardableResult
    package func completeOperation(operationID: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard var operation = operations[operationID],
              operation.state == .started || operation.state == .unknown || operation.state == .cancellationRequested else { return false }
        operation.state = .completed
        operation.executionHandle = nil
        operations[operationID] = operation
        return true
    }

    @discardableResult
    package func prepare(_ effect: CanonicalCommitEffect, authorization: CanonicalOperationAuthorization) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !effect.operationID.isEmpty, !effect.intentFingerprint.isEmpty,
              !effect.plan.planFingerprint.isEmpty,
              effect.requiredApprovalBinding.map({ $0.canonicalIntentFingerprint == effect.intentFingerprint }) ?? true,
              activeRoots[effect.root.id] == effect.root,
              effect.requiredGrant == nil || (
                effect.requiredGrant?.target.rootIdentifier == effect.root.id &&
                effect.requiredGrant?.descriptorIdentity == effect.root.descriptorIdentity &&
                effect.requiredGrant.map { $0.grant.folder.contains($0.target) } == true
              ),
              effect.requiredApprovalBinding == authorization.approvalBinding,
              effect.requiredApprovalRequirement == authorization.approvalRequirement,
              effect.requiredGrant == authorization.grant,
              (effect.requiredApprovalBinding == nil) == (effect.requiredApprovalRequirement == nil),
              (effect.requiredApprovalBinding == nil) == (authorization.approvalID == nil),
              operations[effect.operationID] == nil else { return false }
        operations[effect.operationID] = Operation(
            effect: effect, planSnapshot: OperationPlanSnapshot(effect: effect),
            authorization: authorization, state: .prepared,
            executionHandle: nil, commitDisposition: nil
        )
        return true
    }

    @discardableResult
    package func discardPreparedOperation(operationID: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard var operation = operations[operationID], operation.state == .prepared else { return false }
        operation.state = .failed
        operations[operationID] = operation
        return true
    }

    /// Final validation, approval consumption, and typed effect start share one
    /// lock-held linearization point. The starter must return immediately after
    /// the OS has accepted/definitively rejected the start request.
    package func commit(operationID: String, now: Date) -> CanonicalCommitDisposition {
        let effectiveNow = max(now, Date())
        lock.lock(); defer { lock.unlock() }
        guard var operation = operations[operationID] else { return .denied("operation-not-prepared-or-replayed") }
        // A duplicate caller observes the exact first synchronous disposition.
        // It never re-enters the starter, even after later cancellation/result
        // projection changes the operation lifecycle state.
        if let disposition = operation.commitDisposition { return disposition }
        guard operation.state == .prepared else { return .denied("operation-not-prepared-or-replayed") }
        guard operation.planSnapshot.matches(operation.effect) else { return .denied("operation-plan-mutated") }
        guard operation.effect.kind != .protectedRead else { return .denied("protected-read-requires-syscall-gate") }
        guard activeRoots[operation.effect.root.id] == operation.effect.root else { return .denied("root-retired-or-replaced") }
        if let approvalID = operation.authorization.approvalID {
            guard let expectedBinding = operation.authorization.approvalBinding,
                  let expectedRequirement = operation.authorization.approvalRequirement,
                  let approval = approvals[approvalID], approval.state == .approved,
                  approval.challenge.requestID == operationID,
                  approval.challenge.binding == expectedBinding,
                  approval.challenge.requirement == expectedRequirement,
                  effectiveNow >= approval.challenge.issuedAt,
                  effectiveNow < approval.challenge.expiresAt else {
                return .denied("approval-missing-expired-or-mismatched")
            }
        } else if operation.authorization.approvalBinding != nil || operation.authorization.approvalRequirement != nil {
            return .denied("approval-binding-without-challenge")
        }
        if let expected = operation.authorization.grant {
            guard let grant = grants[expected.id], !grant.value.revoked,
                  grant.revision == expected.revision, grant.value == expected.grant,
                  expected.target.isCanonical,
                  expected.target.rootIdentifier == operation.effect.root.id,
                  expected.descriptorIdentity == operation.effect.root.descriptorIdentity,
                  grant.value.origin == .localControlPanel,
                  grant.value.folder.contains(expected.target),
                  grant.target.map({ $0 == expected.target }) ?? true,
                  grant.descriptorIdentity.map({ $0 == expected.descriptorIdentity }) ?? true,
                  effectiveNow >= grant.value.createdAt, effectiveNow < grant.value.expiresAt else {
                return .denied("grant-missing-revoked-expired-or-mismatched")
            }
        }
        if let approvalID = operation.authorization.approvalID, var approval = approvals[approvalID] {
            approval.state = .consumed
            approvals[approvalID] = approval
        }
        operation.state = .committing
        operations[operationID] = operation
        switch effectStarter.start(operation.effect) {
        case .started(let handle):
            operation.state = .started
            operation.executionHandle = handle
            operation.commitDisposition = .started
            operations[operationID] = operation
            return .started
        case .definitelyNotStarted(let code):
            operation.state = .failed
            operation.commitDisposition = .definitelyNotStarted(code)
            operations[operationID] = operation
            return .definitelyNotStarted(code)
        case .unknownDisposition(let code, let handle):
            operation.state = .unknown
            operation.executionHandle = handle
            operation.commitDisposition = .unknownDisposition(code)
            operations[operationID] = operation
            return .unknownDisposition(code)
        }
    }

    /// Consumes the exact locally approved challenge and pins the file descriptor
    /// for the protected-read syscall gate. This is the only non-fixture entry
    /// point that can create a production protected-read plan.
    @discardableResult
    package func prepareApprovedProtectedRead(
        operationID: String, grantID: String, root: CommitRootToken,
        descriptor: any CanonicalReadDescriptor, target: ScopedLocation,
        purpose: String, maximumBytes: Int, now: Date
    ) -> Bool {
        let normalizedPurpose = purpose.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveNow = max(now, Date())
        let descriptorSnapshot = Self.protectedReadDescriptorSnapshot(descriptor)
        let fileDescriptor = descriptorSnapshot.fileDescriptor
        let descriptorIdentity = descriptorSnapshot.identityFingerprint
        let descriptorRootIdentity = descriptorSnapshot.rootIdentityFingerprint
        let targetReference = target.rootIdentifier + "/" + target.pathComponents.joined(separator: "/")

        lock.lock(); defer { lock.unlock() }
        guard let operation = operations[operationID],
              operation.state == .prepared,
              operation.planSnapshot.matches(operation.effect),
              operation.effect.kind == .protectedRead,
              operation.effect.root == root,
              activeRoots[root.id] == root,
              operation.effect.plan.requiredTargetDescriptorIdentity == descriptorIdentity,
              let requiredReadDescriptor = operation.effect.plan.requiredReadDescriptor,
              requiredReadDescriptor === descriptor,
              let expectedRevision = operation.effect.plan.requiredProtectedReadRevision,
              let expectedGrant = operation.authorization.grant,
              expectedGrant.id == grantID,
              expectedGrant.target == target,
              expectedGrant.descriptorIdentity == root.descriptorIdentity,
              operation.effect.requiredGrant == expectedGrant,
              let approvalID = operation.authorization.approvalID,
              let approvalBinding = operation.authorization.approvalBinding,
              let approvalRequirement = operation.authorization.approvalRequirement,
              operation.effect.requiredApprovalBinding == approvalBinding,
              operation.effect.requiredApprovalRequirement == approvalRequirement,
              case let .secretDisclosure(secretReference, secretRevision, destination, approvalPurpose) = approvalBinding,
              case let .secretDisclosure(requirementDestination, requirementPurpose) = approvalRequirement,
              secretReference == targetReference,
              secretRevision == expectedRevision,
              !destination.isEmpty,
              destination == requirementDestination,
              approvalPurpose == requirementPurpose,
              approvalPurpose == purpose,
              !normalizedPurpose.isEmpty,
              normalizedPurpose == purpose,
              approvals[approvalID].map({
                  $0.state == .approved &&
                  $0.challenge.requestID == operationID &&
                  $0.challenge.binding == approvalBinding &&
                  $0.challenge.requirement == approvalRequirement &&
                  effectiveNow >= $0.challenge.issuedAt &&
                  effectiveNow < $0.challenge.expiresAt
              }) == true,
              protectedReadPlans[operationID] == nil,
              fileDescriptor >= 0,
              !descriptorIdentity.isEmpty,
              descriptorRootIdentity == root.descriptorIdentity,
              target.isCanonical,
              target.rootIdentifier == root.id,
              !target.pathComponents.isEmpty,
              maximumBytes > 0,
              maximumBytes <= Self.maximumProtectedReadBytes,
              let grant = grants[grantID],
              !grant.value.revoked,
              grant.revision == expectedGrant.revision,
              grant.value == expectedGrant.grant,
              grant.value.origin == .localControlPanel,
              grant.value.purpose == purpose,
              grant.value.folder.contains(target),
              grant.target.map({ $0 == target }) ?? true,
              grant.descriptorIdentity.map({ $0 == root.descriptorIdentity }) ?? true,
              effectiveNow >= grant.value.createdAt,
              effectiveNow < grant.value.expiresAt else { return false }

        approvals[approvalID]?.state = .consumed
        protectedReadPlans[operationID] = ProtectedReadPlan(
            grantID: grantID, grantRevision: grant.revision, root: root,
            descriptor: descriptor, descriptorFileDescriptor: fileDescriptor,
            descriptorIdentityFingerprint: descriptorIdentity,
            descriptorRootIdentityFingerprint: descriptorRootIdentity,
            target: target, purpose: purpose, category: grant.value.category,
            maximumBytes: maximumBytes, inFlightSequence: nil,
            pendingResultSequence: nil, pendingResult: nil
        )
        return true
    }

    /// DEBUG-only compatibility fixture for the lower-level syscall gate. It
    /// deliberately cannot create a production protected-read plan in Release;
    /// production must use prepareApprovedProtectedRead after authority.prepare.
    @discardableResult
    package func prepareProtectedRead(
        operationID: String, grantID: String, root: CommitRootToken,
        descriptor: any CanonicalReadDescriptor, target: ScopedLocation,
        purpose: String, maximumBytes: Int, now: Date
    ) -> Bool {
        #if DEBUG
        let normalizedPurpose = purpose.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveNow = max(now, Date())
        let descriptorSnapshot = Self.protectedReadDescriptorSnapshot(descriptor)
        lock.lock(); defer { lock.unlock() }
        let fileDescriptor = descriptorSnapshot.fileDescriptor
        let descriptorIdentity = descriptorSnapshot.identityFingerprint
        let descriptorRootIdentity = descriptorSnapshot.rootIdentityFingerprint
        guard !operationID.isEmpty, protectedReadPlans[operationID] == nil,
              fileDescriptor >= 0, !descriptorIdentity.isEmpty,
              activeRoots[root.id] == root, target.isCanonical,
              target.rootIdentifier == root.id,
              descriptorRootIdentity == root.descriptorIdentity,
              !normalizedPurpose.isEmpty, normalizedPurpose == purpose,
              maximumBytes > 0, maximumBytes <= Self.maximumProtectedReadBytes,
              let grant = grants[grantID], !grant.value.revoked, effectiveNow >= grant.value.createdAt,
              effectiveNow < grant.value.expiresAt, grant.value.folder.contains(target),
              grant.target.map({ $0 == target }) ?? true,
              grant.descriptorIdentity.map({ $0 == root.descriptorIdentity }) ?? true,
              grant.value.purpose == purpose, grant.value.origin == .localControlPanel else { return false }
        protectedReadPlans[operationID] = ProtectedReadPlan(
            grantID: grantID, grantRevision: grant.revision, root: root,
            descriptor: descriptor, descriptorFileDescriptor: fileDescriptor,
            descriptorIdentityFingerprint: descriptorIdentity,
            descriptorRootIdentityFingerprint: descriptorRootIdentity,
            target: target, purpose: purpose, category: grant.value.category,
            maximumBytes: maximumBytes, inFlightSequence: nil,
            pendingResultSequence: nil, pendingResult: nil
        )
        return true
        #else
        return false
        #endif
    }

    /// Claims and performs exactly one bounded syscall. A grant permits only one
    /// in-flight or undisclosed chunk at a time. The syscall runs outside the
    /// authority lock; its bytes remain private in the authority until the
    /// separate disclosure gate revalidates the grant and root.
    package func performProtectedRead(
        operationID: String, grantID: String, expectedRevision: UInt64,
        offset: UInt64, byteCount: Int, now: Date
    ) -> ProtectedReadClaimOutcome {
        guard byteCount > 0, byteCount <= Self.maximumProtectedReadBytes,
              offset <= UInt64(Int64.max) - UInt64(byteCount) else { return .denied }
        let effectiveNow = max(now, Date())

        // Obtain the retained descriptor reference under the lock, but read its
        // externally implemented properties only after unlocking.
        lock.lock()
        guard let initialPlan = protectedReadPlans[operationID] else {
            lock.unlock()
            return .denied
        }
        let descriptorObject = initialPlan.descriptor
        lock.unlock()
        let descriptorSnapshot = Self.protectedReadDescriptorSnapshot(descriptorObject)

        lock.lock()
        guard var plan = protectedReadPlans[operationID],
              plan.descriptor === descriptorObject,
              plan.inFlightSequence == nil, plan.pendingResultSequence == nil,
              plan.pendingResult == nil,
              !inFlightProtectedReadGrantIDs.contains(grantID),
              !pendingProtectedReadGrantIDs.contains(grantID),
              byteCount <= plan.maximumBytes,
              isProtectedReadPlanValid(plan, descriptorSnapshot: descriptorSnapshot,
                                       grantID: grantID, expectedRevision: expectedRevision, now: effectiveNow),
              var grant = grants[grantID], grant.nextReadSequence < UInt64.max else {
            lock.unlock()
            return .denied
        }

        grant.nextReadSequence += 1
        let sequence = grant.nextReadSequence
        plan.inFlightSequence = sequence
        grants[grantID] = grant
        protectedReadPlans[operationID] = plan
        inFlightProtectedReadGrantIDs.insert(grantID)
        let descriptorFileDescriptor = plan.descriptorFileDescriptor
        lock.unlock()

        let syscallOutcome = protectedReadAdapter.read(
            descriptor: descriptorFileDescriptor, offset: offset, maximumBytes: byteCount
        )
        let completedDescriptorSnapshot = Self.protectedReadDescriptorSnapshot(descriptorObject)

        lock.lock()
        inFlightProtectedReadGrantIDs.remove(grantID)
        guard var completedPlan = protectedReadPlans[operationID],
              completedPlan.descriptor === descriptorObject,
              completedPlan.inFlightSequence == sequence,
              isProtectedReadPlanValid(completedPlan, descriptorSnapshot: completedDescriptorSnapshot,
                                       grantID: grantID, expectedRevision: expectedRevision, now: Date()) else {
            if let current = protectedReadPlans[operationID], current.inFlightSequence == sequence {
                protectedReadPlans.removeValue(forKey: operationID)
            }
            pendingProtectedReadGrantIDs.remove(grantID)
            lock.unlock()
            return .denied
        }

        completedPlan.inFlightSequence = nil
        switch syscallOutcome {
        case .denied:
            protectedReadPlans[operationID] = completedPlan
            lock.unlock()
            return .denied
        case let .completed(result):
            guard result.bytes.count <= byteCount,
                  result.errorCode == nil || result.bytes.isEmpty else {
                protectedReadPlans.removeValue(forKey: operationID)
                pendingProtectedReadGrantIDs.remove(grantID)
                lock.unlock()
                return .denied
            }
            completedPlan.pendingResultSequence = sequence
            completedPlan.pendingResult = result
            protectedReadPlans[operationID] = completedPlan
            pendingProtectedReadGrantIDs.insert(grantID)
            lock.unlock()
            return .ready(sequence: sequence)
        }
    }

    /// Releases one completed syscall result only after a fresh grant/root/
    /// descriptor check. Revocation, expiry, or root retirement after the claim
    /// discards the buffered bytes instead of returning them to the caller.
    package func discloseProtectedReadResult(
        operationID: String, grantID: String, expectedRevision: UInt64,
        sequence: UInt64, now: Date
    ) -> ProtectedReadOutcome {
        let effectiveNow = max(now, Date())
        lock.lock()
        guard let initialPlan = protectedReadPlans[operationID],
              initialPlan.grantID == grantID,
              initialPlan.grantRevision == expectedRevision,
              initialPlan.pendingResultSequence == sequence,
              initialPlan.inFlightSequence == nil else {
            lock.unlock()
            return .denied
        }
        let descriptorObject = initialPlan.descriptor
        lock.unlock()
        let descriptorSnapshot = Self.protectedReadDescriptorSnapshot(descriptorObject)

        lock.lock()
        guard var plan = protectedReadPlans[operationID],
              plan.descriptor === descriptorObject,
              plan.grantID == grantID,
              plan.grantRevision == expectedRevision,
              plan.pendingResultSequence == sequence,
              plan.inFlightSequence == nil,
              let result = plan.pendingResult else {
            lock.unlock()
            return .denied
        }
        guard isProtectedReadPlanValid(plan, descriptorSnapshot: descriptorSnapshot,
                                       grantID: grantID, expectedRevision: expectedRevision, now: effectiveNow) else {
            protectedReadPlans.removeValue(forKey: operationID)
            pendingProtectedReadGrantIDs.remove(grantID)
            lock.unlock()
            return .denied
        }

        plan.pendingResultSequence = nil
        plan.pendingResult = nil
        protectedReadPlans[operationID] = plan
        pendingProtectedReadGrantIDs.remove(grantID)
        lock.unlock()
        return .completed(result)
    }

    /// Cancels the operation's read plan. An already-claimed synchronous
    /// syscall may finish, but its post-syscall check will find the plan absent
    /// and discard its bytes before they can be disclosed.
    @discardableResult
    package func cancelProtectedReadPlan(operationID: String, grantID: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let plan = protectedReadPlans[operationID], plan.grantID == grantID else {
            return false
        }
        protectedReadPlans.removeValue(forKey: operationID)
        pendingProtectedReadGrantIDs.remove(grantID)
        return true
    }

    /// Explicitly discards a buffered read result when its local consumer
    /// abandons disclosure but intends to retain the plan for a later chunk.
    /// A sequence can be discarded only once.
    @discardableResult
    package func discardProtectedReadResult(
        operationID: String, grantID: String, sequence: UInt64
    ) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard var plan = protectedReadPlans[operationID],
              plan.grantID == grantID,
              plan.pendingResultSequence == sequence,
              plan.pendingResult != nil,
              plan.inFlightSequence == nil else { return false }
        plan.pendingResultSequence = nil
        plan.pendingResult = nil
        protectedReadPlans[operationID] = plan
        pendingProtectedReadGrantIDs.remove(grantID)
        return true
    }

    private static func protectedReadDescriptorSnapshot(
        _ descriptor: any CanonicalReadDescriptor
    ) -> ProtectedReadDescriptorSnapshot {
        ProtectedReadDescriptorSnapshot(
            fileDescriptor: descriptor.fileDescriptor,
            identityFingerprint: descriptor.identityFingerprint,
            rootIdentityFingerprint: descriptor.rootIdentityFingerprint
        )
    }

    /// Called only while the authority lock is held. Descriptor properties are
    /// captured outside the lock and compared here as inert values.
    private func isProtectedReadPlanValid(
        _ plan: ProtectedReadPlan, descriptorSnapshot: ProtectedReadDescriptorSnapshot,
        grantID: String, expectedRevision: UInt64, now: Date
    ) -> Bool {
        guard plan.grantID == grantID, plan.grantRevision == expectedRevision,
              activeRoots[plan.root.id] == plan.root,
              plan.target.rootIdentifier == plan.root.id,
              descriptorSnapshot.fileDescriptor == plan.descriptorFileDescriptor,
              descriptorSnapshot.identityFingerprint == plan.descriptorIdentityFingerprint,
              descriptorSnapshot.rootIdentityFingerprint == plan.descriptorRootIdentityFingerprint,
              plan.descriptorRootIdentityFingerprint == plan.root.descriptorIdentity,
              plan.target.isCanonical,
              let grant = grants[grantID], !grant.value.revoked,
              grant.revision == expectedRevision,
              grant.value.folder.contains(plan.target),
              grant.target.map({ $0 == plan.target }) ?? true,
              grant.descriptorIdentity.map({ $0 == plan.root.descriptorIdentity }) ?? true,
              grant.value.purpose == plan.purpose,
              grant.value.category == plan.category,
              grant.value.origin == .localControlPanel,
              now >= grant.value.createdAt, now < grant.value.expiresAt else { return false }
        return true
    }

    // MARK: - Remote/VM Target Root Generations (I_8, I_11)

    package func activeTargetRootSnapshot() -> TargetRootToken? {
        lock.lock(); defer { lock.unlock() }
        return activeTargetRoot?.token
    }

    package func activeTargetCommitRootToken() -> CommitRootToken? {
        lock.lock(); defer { lock.unlock() }
        return activeTargetRoot?.commitToken
    }

    package func isTargetRootActive(_ token: TargetRootToken) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let current = activeTargetRoot else { return false }
        return current.token == token && activeRoots[current.commitToken.id] == current.commitToken
    }

    @discardableResult
    package func activateTargetRoot(
        mode: ExecutionTargetMode,
        targetID: String,
        displayDimensions: ExecutionDisplaySize? = nil
    ) -> TargetRootToken? {
        let trimmedTarget = targetID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTarget.isEmpty, (mode == .remoteSSH || mode == .agentVM) else { return nil }

        lock.lock()
        var cancelledHandles: [any CanonicalEffectExecutionHandle] = []
        if let previous = activeTargetRoot {
            cancelledHandles.append(contentsOf: retireRootLocked(id: previous.commitToken.id, invalidatePendingApprovals: true))
            activeTargetRoot = nil
        }

        targetSessionGeneration &+= 1
        let gen = max(1, targetSessionGeneration)
        if gen != targetSessionGeneration {
            targetSessionGeneration = gen
        }
        let targetToken = TargetRootToken(mode: mode, targetID: trimmedTarget, sessionGeneration: gen)
        let descriptor = TargetSessionRootDescriptor(identityFingerprint: "target-root:\(targetToken.rawToken)")
        let commitToken = CommitRootToken(id: targetToken.rawToken, descriptor: descriptor)

        activeRoots[commitToken.id] = commitToken
        seenRootIDs.insert(commitToken.id)
        activeTargetRoot = (token: targetToken, commitToken: commitToken)

        currentDisplayGeneration &+= 1
        currentDisplayDimensions = displayDimensions
        if lastCapturedDisplayGeneration != nil || hasGUIActivityOnCurrentDisplay {
            staleDisplayNeedsRecapture = true
        }
        lock.unlock()

        cancelledHandles.forEach { $0.requestCancellation() }
        return targetToken
    }

    @discardableResult
    package func retireCurrentTargetRoot(invalidatePendingApprovals: Bool = true) -> TargetRootToken? {
        lock.lock()
        guard let previous = activeTargetRoot else {
            lock.unlock()
            return nil
        }
        activeTargetRoot = nil
        let handles = retireRootLocked(id: previous.commitToken.id, invalidatePendingApprovals: invalidatePendingApprovals)
        currentDisplayGeneration &+= 1
        currentDisplayDimensions = nil
        if lastCapturedDisplayGeneration != nil || hasGUIActivityOnCurrentDisplay {
            staleDisplayNeedsRecapture = true
        }
        lock.unlock()

        handles.forEach { $0.requestCancellation() }
        return previous.token
    }

    private func retireRootLocked(
        id retiredRootID: String,
        invalidatePendingApprovals: Bool
    ) -> [any CanonicalEffectExecutionHandle] {
        activeRoots.removeValue(forKey: retiredRootID)
        let retiringReadPlanIDs = protectedReadPlans.compactMap { operationID, plan in
            plan.root.id == retiredRootID ? operationID : nil
        }
        for operationID in retiringReadPlanIDs {
            if let plan = protectedReadPlans.removeValue(forKey: operationID) {
                pendingProtectedReadGrantIDs.remove(plan.grantID)
            }
        }
        for (operationID, var operation) in operations
        where operation.effect.root.id == retiredRootID && operation.state == .prepared {
            operation.state = .failed
            operations[operationID] = operation
        }
        var handles: [any CanonicalEffectExecutionHandle] = []
        for (operationID, var operation) in operations
        where operation.effect.root.id == retiredRootID && (operation.state == .started || operation.state == .unknown) {
            operation.state = .cancellationRequested
            if let handle = operation.executionHandle { handles.append(handle) }
            operations[operationID] = operation
        }
        if invalidatePendingApprovals {
            for (approvalID, var approval) in approvals
            where approval.state == .pending || approval.state == .approved {
                switch approval.challenge.binding {
                case .bridgeTransfer, .supervisedGUISession, .guiAction, .supervisedTerminalSession:
                    approval.state = .invalidated
                    approvals[approvalID] = approval
                default:
                    break
                }
            }
        }
        return handles
    }

    // MARK: - Monotonic Display Generation & Bounds Guard (I_12)

    package func displayStateSnapshot() -> (
        generation: UInt64,
        dimensions: ExecutionDisplaySize?,
        lastCapturedGeneration: UInt64?,
        needsRecapture: Bool
    ) {
        lock.lock(); defer { lock.unlock() }
        return (currentDisplayGeneration, currentDisplayDimensions, lastCapturedDisplayGeneration, staleDisplayNeedsRecapture)
    }

    @discardableResult
    package func bumpDisplayGeneration(dimensions: ExecutionDisplaySize? = nil) -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        currentDisplayGeneration &+= 1
        currentDisplayDimensions = dimensions
        if lastCapturedDisplayGeneration != nil || hasGUIActivityOnCurrentDisplay {
            staleDisplayNeedsRecapture = true
        }
        return currentDisplayGeneration
    }

    package func updateDisplayDimensionsWithoutBump(_ dimensions: ExecutionDisplaySize?) {
        lock.lock(); defer { lock.unlock() }
        currentDisplayDimensions = dimensions
    }

    package func recordScreenCaptureCompleted(
        displayGeneration: UInt64,
        dimensions: ExecutionDisplaySize
    ) {
        lock.lock(); defer { lock.unlock() }
        guard displayGeneration == currentDisplayGeneration else { return }
        currentDisplayDimensions = dimensions
        lastCapturedDisplayGeneration = displayGeneration
        staleDisplayNeedsRecapture = false
        hasGUIActivityOnCurrentDisplay = true
    }

    package func validateDisplayCoordinates(
        x: Double,
        y: Double,
        expectedDisplayGeneration: UInt64? = nil
    ) -> DisplayCoordinateValidationResult {
        lock.lock(); defer { lock.unlock() }

        if staleDisplayNeedsRecapture {
            let sizeText = currentDisplayDimensions.map { "\($0.width)x\($0.height)" } ?? "unknown"
            return .failClosed(
                code: .displayChangedRecaptureRequired,
                currentGeneration: currentDisplayGeneration,
                currentDimensions: currentDisplayDimensions,
                reason: "\(RemoteTargetErrorCode.displayChangedRecaptureRequired.rawValue): Display configuration changed (current generation \(currentDisplayGeneration), size \(sizeText)). Call screen.capture before submitting GUI coordinates."
            )
        }

        if let expected = expectedDisplayGeneration, expected != currentDisplayGeneration {
            let sizeText = currentDisplayDimensions.map { "\($0.width)x\($0.height)" } ?? "unknown"
            return .failClosed(
                code: .displayChangedRecaptureRequired,
                currentGeneration: currentDisplayGeneration,
                currentDimensions: currentDisplayDimensions,
                reason: "\(RemoteTargetErrorCode.displayChangedRecaptureRequired.rawValue): Submitted coordinates belong to stale display_generation \(expected) (current generation \(currentDisplayGeneration), size \(sizeText)). Call screen.capture first."
            )
        }

        if let dims = currentDisplayDimensions, dims.width > 0, dims.height > 0 {
            let inBounds = x.isFinite && y.isFinite &&
                x >= 0 && y >= 0 &&
                x < Double(dims.width) && y < Double(dims.height)
            if !inBounds {
                return .failClosed(
                    code: .coordinatesOutOfBounds,
                    currentGeneration: currentDisplayGeneration,
                    currentDimensions: dims,
                    reason: "\(RemoteTargetErrorCode.coordinatesOutOfBounds.rawValue): Point (\(Int(x)), \(Int(y))) is outside logical display bounds \(dims.width)x\(dims.height) (display_generation \(currentDisplayGeneration))."
                )
            }
        }

        hasGUIActivityOnCurrentDisplay = true
        return .valid(generation: currentDisplayGeneration, dimensions: currentDisplayDimensions)
    }
}

private final class TargetSessionRootDescriptor: CanonicalRootDescriptor, Sendable {
    let identityFingerprint: String

    init(identityFingerprint: String) {
        self.identityFingerprint = identityFingerprint
    }
}

/// Strongly retained descriptor identity supplied by the local descriptor resolver.
/// Concrete app adapters must own the underlying descriptor for this handle's lifetime.
package protocol CanonicalReadDescriptor: AnyObject, Sendable {
    var fileDescriptor: Int32 { get }
    var identityFingerprint: String { get }
    var rootIdentityFingerprint: String { get }
}

package struct ProtectedReadResult: Equatable, Sendable {
    package let bytes: Data
    package let errorCode: Int32?

    package init(bytes: Data = Data(), errorCode: Int32? = nil) {
        self.bytes = bytes
        self.errorCode = errorCode
    }
}

package enum ProtectedReadOutcome: Equatable, Sendable {
    case denied
    case completed(ProtectedReadResult)
}

/// A completed syscall is not disclosure. The sequence must pass the separate
/// authority-owned result-release check before its bytes can leave the authority.
package enum ProtectedReadClaimOutcome: Equatable, Sendable {
    case denied
    case ready(sequence: UInt64)
}

/// A synchronous, single-syscall adapter. Implementations must not retry, read
/// ahead, buffer another syscall, or perform work beyond this one bounded read.
package protocol ProtectedReadSyscallAdapter: Sendable {
    func read(descriptor: Int32, offset: UInt64, maximumBytes: Int) -> ProtectedReadOutcome
}
