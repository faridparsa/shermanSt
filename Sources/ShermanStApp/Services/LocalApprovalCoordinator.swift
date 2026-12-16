import Foundation
import ShermanStCore

enum ApprovalDecisionStatus: Equatable, Sendable {
    case pending
    case approved
    case declined
    case consumed
    case expired
    case unknown
}

/// App-target-only bridge between local UI approval and the core one-use ledger.
/// This type is intentionally internal and is not part of ShermanStCore's public API.
actor LocalApprovalCoordinator {
    private enum ChallengeState {
        case pending
        case approving
        case approved
        case declining
        case declined
        case consuming
        case consumed
        case invalidated
        case expired

        var isUnresolved: Bool {
            switch self {
            case .pending, .approving, .approved, .declining, .consuming:
                true
            case .declined, .consumed, .invalidated, .expired:
                false
            }
        }
    }

    private struct Entry {
        let challenge: ApprovalChallenge
        var state: ChallengeState
    }

    private let ledger: OneUseApprovalLedger
    private var entries: [String: Entry] = [:]
    private var issuedRequestIDs: Set<String> = []
    private var requestBeingIssued: String?
    private var invalidatedDuringIssue: Set<String> = []

    #if DEBUG
    private let beforeLedgerCallForTesting: (@Sendable (String) async -> Void)?
    #endif

    init(ledger: OneUseApprovalLedger = OneUseApprovalLedger()) {
        self.ledger = ledger
        #if DEBUG
        beforeLedgerCallForTesting = nil
        #endif
    }

    #if DEBUG
    init(
        ledger: OneUseApprovalLedger = OneUseApprovalLedger(),
        beforeLedgerCallForTesting: @escaping @Sendable (String) async -> Void
    ) {
        self.ledger = ledger
        self.beforeLedgerCallForTesting = beforeLedgerCallForTesting
    }

    private func pauseBeforeLedgerCallForTesting(_ stage: String) async {
        await beforeLedgerCallForTesting?(stage)
    }
    #endif

    /// Only the local app's request-admission coordinator may request a prompt.
    /// A request ID can issue at most one challenge during this process.
    func requestApproval(
        requestID: String,
        requirement: ApprovalRequirement,
        binding: ApprovalBinding,
        now: Date,
        expiresAt: Date
    ) async -> ApprovalChallenge? {
        guard !requestID.isEmpty,
              !issuedRequestIDs.contains(requestID),
              requestBeingIssued == nil,
              !entries.values.contains(where: { $0.state.isUnresolved }),
              expiresAt > now,
              expiresAt.timeIntervalSince(now) <= OneUseApprovalLedger.maximumChallengeLifetime else {
            return nil
        }

        let challenge = ApprovalChallenge(
            id: UUID().uuidString.lowercased(),
            requestID: requestID,
            requirement: requirement,
            binding: binding,
            issuedAt: now,
            expiresAt: expiresAt
        )

        issuedRequestIDs.insert(requestID)
        requestBeingIssued = requestID
        #if DEBUG
        await pauseBeforeLedgerCallForTesting("issue")
        #endif
        let accepted = await ledger.issue(challenge)
        requestBeingIssued = nil

        if invalidatedDuringIssue.remove(requestID) != nil {
            await ledger.invalidate(challengeID: challenge.id)
            return nil
        }
        guard accepted else { return nil }
        entries[challenge.id] = Entry(challenge: challenge, state: .pending)
        return challenge
    }

    /// Returns only unexpired challenges that still await a local decision.
    func pendingChallenges(now: Date) async -> [ApprovalChallenge] {
        var expiredIDs: [String] = []
        for (id, entry) in entries {
            if (entry.state == .pending || entry.state == .approved),
               now >= entry.challenge.expiresAt {
                expiredIDs.append(id)
            }
        }

        for id in expiredIDs {
            entries[id]?.state = .expired
            await ledger.invalidate(challengeID: id)
        }

        return entries.values
            .filter { $0.state == .pending && now >= $0.challenge.issuedAt && now < $0.challenge.expiresAt }
            .map(\.challenge)
            .sorted { $0.issuedAt < $1.issuedAt }
    }

    /// Called only by the local ApprovalPromptView callback.
    @discardableResult
    func approveLocally(challengeID: String, now: Date) async -> Bool {
        guard var entry = entries[challengeID], entry.state == .pending else { return false }
        guard now >= entry.challenge.issuedAt, now < entry.challenge.expiresAt else {
            entries[challengeID]?.state = .expired
            await ledger.invalidate(challengeID: challengeID)
            return false
        }

        entry.state = .approving
        entries[challengeID] = entry
        #if DEBUG
        await pauseBeforeLedgerCallForTesting("approve")
        #endif
        let approved = await ledger.approveLocally(
            challengeID: challengeID,
            requestID: entry.challenge.requestID,
            binding: entry.challenge.binding,
            now: now
        )

        guard entries[challengeID]?.state == .approving else { return false }
        entries[challengeID]?.state = approved ? .approved : .expired
        return approved
    }

    /// Mirrors a one-use challenge consumed atomically by the canonical
    /// protected-read syscall-plan gate. The authority already owns the decision;
    /// this updates only the local presentation projection and releases the prompt slot.
    @discardableResult
    func noteAuthorityConsumed(
        challengeID: String,
        requestID: String,
        binding: ApprovalBinding
    ) -> Bool {
        guard var entry = entries[challengeID],
              entry.state == .approved,
              entry.challenge.requestID == requestID,
              entry.challenge.binding == binding else {
            return false
        }
        entry.state = .consumed
        entries[challengeID] = entry
        return true
    }

    /// Decline invalidates the ledger challenge and releases the single-prompt slot.
    @discardableResult
    func declineLocally(challengeID: String) async -> Bool {
        guard var entry = entries[challengeID], entry.state == .pending else { return false }
        entry.state = .declining
        entries[challengeID] = entry
        #if DEBUG
        await pauseBeforeLedgerCallForTesting("decline")
        #endif
        await ledger.invalidate(challengeID: challengeID)
        guard entries[challengeID]?.state == .declining else { return false }
        entries[challengeID]?.state = .declined
        return true
    }

    /// Returns the current decision state of a challenge without modifying it
    /// (other than expiring past-deadline pending challenges).
    func decisionStatus(challengeID: String, now: Date) async -> ApprovalDecisionStatus {
        guard let entry = entries[challengeID] else { return .unknown }
        if (entry.state == .pending || entry.state == .approved), now >= entry.challenge.expiresAt {
            entries[challengeID]?.state = .expired
            await ledger.invalidate(challengeID: challengeID)
            return .expired
        }
        switch entry.state {
        case .pending, .approving, .declining:
            return .pending
        case .approved, .consuming:
            return .approved
        case .consumed:
            return .consumed
        case .declined:
            return .declined
        case .invalidated, .expired:
            return .expired
        }
    }

    /// Consumes an already-approved challenge for a governed local operation.
    @discardableResult
    func consumeApproved(
        challengeID: String,
        requestID: String,
        binding: ApprovalBinding,
        now: Date
    ) async -> Bool {
        guard var entry = entries[challengeID],
              entry.state == .approved,
              entry.challenge.requestID == requestID,
              entry.challenge.binding == binding else {
            return false
        }
        guard now >= entry.challenge.issuedAt, now < entry.challenge.expiresAt else {
            entries[challengeID]?.state = .expired
            await ledger.invalidate(challengeID: challengeID)
            return false
        }
        entry.state = .consuming
        entries[challengeID] = entry
        let consumed = await ledger.consume(
            challengeID: challengeID,
            requestID: requestID,
            binding: binding,
            now: now
        )
        guard entries[challengeID]?.state == .consuming else { return false }
        entries[challengeID]?.state = consumed ? .consumed : .approved
        return consumed
    }

    /// Request cancellation or a changed action binding invalidates all outstanding
    /// approvals for that request. This never runs an operation.
    func invalidateRequest(requestID: String) async {
        if requestBeingIssued == requestID {
            invalidatedDuringIssue.insert(requestID)
        }

        var ids: [String] = []
        for (id, entry) in entries {
            if entry.challenge.requestID == requestID, entry.state.isUnresolved {
                ids.append(id)
            }
        }

        for id in ids {
            entries[id]?.state = .invalidated
            await ledger.invalidate(challengeID: id)
        }
    }

    #if DEBUG
    /// Debug-only compatibility exercise. Production effects must consume the
    /// approval inside CanonicalCommitAuthority.commit with the start primitive.
    @discardableResult
    func consume(
        challengeID: String,
        requestID: String,
        binding: ApprovalBinding,
        now: Date
    ) async -> Bool {
        guard var entry = entries[challengeID],
              entry.state == .approved,
              entry.challenge.requestID == requestID,
              entry.challenge.binding == binding else {
            return false
        }

        guard now >= entry.challenge.issuedAt, now < entry.challenge.expiresAt else {
            entries[challengeID]?.state = .expired
            await ledger.invalidate(challengeID: challengeID)
            return false
        }

        entry.state = .consuming
        entries[challengeID] = entry
        #if DEBUG
        await pauseBeforeLedgerCallForTesting("consume")
        #endif
        let consumed = await ledger.consume(
            challengeID: challengeID,
            requestID: requestID,
            binding: binding,
            now: now
        )

        guard entries[challengeID]?.state == .consuming else { return false }
        entries[challengeID]?.state = consumed ? .consumed : .approved
        return consumed
    }
    #endif
}
