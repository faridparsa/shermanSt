import Foundation
import LocalAuthentication
import Observation
import ShermanStCore

/// Non-authoritative display hints attached to a pending `ApprovalChallenge`
/// so the local UI clearly shows which target & open app triggered it (`I_13`).
struct ApprovalChallengeUIMetadata: Sendable {
    let executionTargetBadge: String
    let executionTargetTintKey: String
    let nonAllowlistedIdentifier: String?
    let nonAllowlistedAppName: String?
    let addToAllowlistAction: (@Sendable () -> Void)?
    let connectionIDRaw: String?
    let connectionDisplayName: String?
    let targetIDRaw: String?
    let profileScopeIDRaw: String?

    init(
        executionTargetBadge: String,
        executionTargetTintKey: String = "amber",
        nonAllowlistedIdentifier: String? = nil,
        nonAllowlistedAppName: String? = nil,
        addToAllowlistAction: (@Sendable () -> Void)? = nil,
        connectionIDRaw: String? = nil,
        connectionDisplayName: String? = nil,
        targetIDRaw: String? = nil,
        profileScopeIDRaw: String? = nil
    ) {
        self.executionTargetBadge = executionTargetBadge
        self.executionTargetTintKey = executionTargetTintKey
        self.nonAllowlistedIdentifier = nonAllowlistedIdentifier
        self.nonAllowlistedAppName = nonAllowlistedAppName
        self.addToAllowlistAction = addToAllowlistAction
        self.connectionIDRaw = connectionIDRaw
        self.connectionDisplayName = connectionDisplayName
        self.targetIDRaw = targetIDRaw
        self.profileScopeIDRaw = profileScopeIDRaw
    }
}

/// Main-actor bridge for the local approval queue. Approval records a decision
/// only; this model has no reference to any operation executor.
@MainActor
@Observable
final class LocalApprovalCenterModel {
    static let requireBiometricApprovalKey = "requireBiometricApproval"

    private let coordinator: LocalApprovalCoordinator
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let biometricAuthenticator: @Sendable (String) async -> Bool
    @ObservationIgnored private var uiMetadataByChallengeID: [String: ApprovalChallengeUIMetadata] = [:]

    private(set) var pendingChallenges: [ApprovalChallenge] = []
    private(set) var isRefreshing = false
    private(set) var statusMessage: String?

    #if DEBUG
    @ObservationIgnored private var didSeedUITestFixture = false
    @ObservationIgnored private var didRunCoordinatorChecks = false
    #endif

    init(
        coordinator: LocalApprovalCoordinator,
        defaults: UserDefaults = .standard,
        biometricAuthenticator: (@Sendable (String) async -> Bool)? = nil
    ) {
        self.coordinator = coordinator
        self.defaults = defaults
        self.biometricAuthenticator = biometricAuthenticator ?? { reason in
            await Self.evaluateDeviceOwnerAuthentication(reason: reason)
        }
    }

    nonisolated private static func evaluateDeviceOwnerAuthentication(reason: String) async -> Bool {
        await Task.detached(priority: .userInitiated) {
            let context = LAContext()
            var authError: NSError?
            guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &authError) else {
                return false
            }
            do {
                return try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
            } catch {
                return false
            }
        }.value
    }

    func refresh() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        #if DEBUG
        await seedUITestFixtureIfRequested()
        await runCoordinatorChecksIfRequested()
        #endif
        pendingChallenges = await coordinator.pendingChallenges(now: .now)
    }

    /// Creates a local-only permanent-deletion challenge bound to the exact
    /// manifest. This records a request; it never executes deletion.
    func requestPermanentDeletionApproval(for manifest: DeletionTargetManifest) async -> ApprovalChallenge? {
        let now = Date()
        let challenge = await coordinator.requestApproval(
            requestID: UUID().uuidString,
            requirement: .permanentDeletion,
            binding: manifest.approvalBinding,
            now: now,
            expiresAt: now.addingTimeInterval(OneUseApprovalLedger.maximumChallengeLifetime)
        )
        statusMessage = challenge == nil
            ? "A deletion approval is already pending or could not be issued. No operation was executed."
            : "A local approval request was created for the exact manifest. No operation was executed."
        pendingChallenges = await coordinator.pendingChallenges(now: now)
        return challenge
    }

    /// Creates a local-only one-use disclosure challenge for an immutable
    /// protected-read plan. The challenge is bound to the exact secret revision,
    /// destination, and purpose. Approval records a decision only; it does not
    /// read, release, or transmit protected bytes.
    func requestSecretDisclosureApproval(for plan: CanonicalProtectedReadPlan) async -> ApprovalChallenge? {
        guard let requirement = plan.requiredApprovalRequirement,
              let binding = plan.requiredApprovalBinding,
              case .secretDisclosure = requirement,
              case .secretDisclosure = binding else {
            statusMessage = "The protected-read plan has no valid disclosure approval binding. No content was read or disclosed."
            return nil
        }

        let now = Date()
        let challenge = await coordinator.requestApproval(
            requestID: plan.operationID,
            requirement: requirement,
            binding: binding,
            now: now,
            expiresAt: now.addingTimeInterval(OneUseApprovalLedger.maximumChallengeLifetime)
        )
        statusMessage = challenge == nil
            ? "A disclosure approval is already pending or could not be issued. No content was read or disclosed."
            : "A local approval request was created for the exact secret revision, destination, and purpose. No content was read or disclosed."
        pendingChallenges = await coordinator.pendingChallenges(now: now)
        return challenge
    }

    /// Updates only the local prompt projection after the canonical authority
    /// has successfully consumed the challenge while pinning the syscall plan.
    func noteSecretDisclosurePrepared(
        for plan: CanonicalProtectedReadPlan,
        challengeID: String
    ) async -> Bool {
        guard let binding = plan.requiredApprovalBinding else { return false }
        let consumed = await coordinator.noteAuthorityConsumed(
            challengeID: challengeID,
            requestID: plan.operationID,
            binding: binding
        )
        pendingChallenges = await coordinator.pendingChallenges(now: Date())
        return consumed
    }

    /// Mirrors one-use approval consumption after a non-protected operation's
    /// canonical commit disposition. This updates only the local prompt projection.
    func noteOperationConsumed(
        challengeID: String,
        requestID: String,
        binding: ApprovalBinding
    ) async -> Bool {
        let consumed = await coordinator.noteAuthorityConsumed(
            challengeID: challengeID, requestID: requestID, binding: binding
        )
        pendingChallenges = await coordinator.pendingChallenges(now: Date())
        if consumed {
            statusMessage = "Local approval was consumed by the canonical operation start."
        }
        return consumed
    }

    func metadata(for challengeID: String) -> ApprovalChallengeUIMetadata? {
        uiMetadataByChallengeID[challengeID]
    }

    func requestOperationApproval(
        requestID: String,
        requirement: ApprovalRequirement,
        binding: ApprovalBinding,
        uiMetadata: ApprovalChallengeUIMetadata? = nil
    ) async -> ApprovalChallenge? {
        let now = Date()
        let challenge = await coordinator.requestApproval(
            requestID: requestID,
            requirement: requirement,
            binding: binding,
            now: now,
            expiresAt: now.addingTimeInterval(OneUseApprovalLedger.maximumChallengeLifetime)
        )
        if let challenge, let uiMetadata {
            uiMetadataByChallengeID[challenge.id] = uiMetadata
        }
        statusMessage = challenge == nil
            ? "An approval request is already pending or could not be issued."
            : "A local approval request is waiting for your decision."
        pendingChallenges = await coordinator.pendingChallenges(now: now)
        return challenge
    }

    func approveAndAddToAllowlist(challengeID: String) async {
        let meta = uiMetadataByChallengeID[challengeID]
        meta?.addToAllowlistAction?()
        await approve(challengeID: challengeID)
    }

    func decisionStatus(challengeID: String) async -> ApprovalDecisionStatus {
        await coordinator.decisionStatus(challengeID: challengeID, now: Date())
    }

    func consumeApproved(
        challengeID: String,
        requestID: String,
        binding: ApprovalBinding
    ) async -> Bool {
        let consumed = await coordinator.consumeApproved(
            challengeID: challengeID,
            requestID: requestID,
            binding: binding,
            now: Date()
        )
        pendingChallenges = await coordinator.pendingChallenges(now: Date())
        return consumed
    }

    func invalidateRequest(requestID: String) async {
        await coordinator.invalidateRequest(requestID: requestID)
        statusMessage = "The approval request was invalidated because its mounted generation could not be freshly validated. No operation was executed."
        pendingChallenges = await coordinator.pendingChallenges(now: .now)
    }

    func approve(challengeID: String) async {
        if defaults.bool(forKey: Self.requireBiometricApprovalKey) {
            let reason = "Authenticate to approve the pending Sherman St operation."
            let authenticated = await biometricAuthenticator(reason)
            guard authenticated else {
                statusMessage = "Touch ID or macOS authentication failed or was cancelled. Approval remains pending."
                await refresh()
                return
            }
        }
        let approved = await coordinator.approveLocally(challengeID: challengeID, now: .now)
        statusMessage = approved
            ? "Approval recorded locally. No operation was executed."
            : "This approval expired or was invalidated. No operation was executed."
        await refresh()
    }

    func decline(challengeID: String) async {
        let declined = await coordinator.declineLocally(challengeID: challengeID)
        statusMessage = declined
            ? "Approval declined. No operation was executed."
            : "This approval was no longer pending. No operation was executed."
        await refresh()
    }

    #if DEBUG
    /// Synthetic challenge for local UI acceptance only. No executor consumes it.
    private func seedUITestFixtureIfRequested() async {
        guard !didSeedUITestFixture,
              ProcessInfo.processInfo.arguments.contains("--shermanst-ui-test-seed-approval") else {
            return
        }
        didSeedUITestFixture = true

        let now = Date()
        let summary = "Synthetic UI acceptance fixture only. No operation will execute."
        _ = await coordinator.requestApproval(
            requestID: "debug-ui-approval-request",
            requirement: .uncertainDestructiveEffect(summary: summary),
            binding: .uncertainDestructiveAction(requestFingerprint: "debug-ui-approval-fixture"),
            now: now,
            expiresAt: now.addingTimeInterval(60)
        )
    }
    private func runCoordinatorChecksIfRequested() async {
        guard !didRunCoordinatorChecks,
              ProcessInfo.processInfo.arguments.contains("--shermanst-run-approval-coordinator-checks") else {
            return
        }
        didRunCoordinatorChecks = true
        statusMessage = await runLocalApprovalCoordinatorChecks()
    }
    #endif
}
