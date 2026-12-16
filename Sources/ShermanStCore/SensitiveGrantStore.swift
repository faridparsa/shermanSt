import Foundation

/// Metadata for a single locally confirmed, read-only sensitive-data grant.
/// It contains no protected item contents.
public struct SensitiveGrantRecord: Equatable, Sendable, Identifiable {
    public let id: String
    public let grant: SensitiveDataGrant

    public init(id: String, grant: SensitiveDataGrant) {
        self.id = id
        self.grant = grant
    }
}

/// Compatibility façade for the local grant inventory. The canonical grant
/// records, revisions, and revocation state live in CanonicalCommitAuthority.
/// This actor owns no independent grant dictionary and exposes no remote API.
public actor SensitiveGrantStore {
    private let authority: CanonicalCommitAuthority

    public init() {
        authority = CanonicalCommitAuthority()
    }

    package init(authority: CanonicalCommitAuthority) {
        self.authority = authority
    }

    /// Package visibility prevents this from becoming a public library API.
    /// The app must keep calls behind a direct local UI confirmation path;
    /// package visibility alone is not proof of UI provenance.
    @discardableResult
    package func createLocally(
        category: SensitiveDataCategory,
        folder: ScopedLocation,
        purpose: String,
        now: Date,
        expiresAt: Date
    ) -> SensitiveGrantRecord? {
        let normalizedPurpose = purpose.trimmingCharacters(in: .whitespacesAndNewlines)
        guard folder.isCanonical,
              !folder.pathComponents.isEmpty,
              !normalizedPurpose.isEmpty,
              normalizedPurpose.count <= 300,
              expiresAt > now,
              expiresAt.timeIntervalSince(now) <= OperationPolicy.maximumGrantLifetime else {
            return nil
        }

        let grant = SensitiveDataGrant(
            category: category,
            folder: folder,
            purpose: normalizedPurpose,
            createdAt: now,
            expiresAt: expiresAt,
            origin: .localControlPanel,
            revoked: false
        )
        let record = SensitiveGrantRecord(id: UUID().uuidString.lowercased(), grant: grant)
        guard authority.installGrantRecord(id: record.id, grant: grant, now: now) else { return nil }
        return record
    }

    /// Revocation is immediate in the canonical authority. Revision advancement
    /// blocks every later commit/read claim before task cancellation is signalled.
    @discardableResult
    package func revokeLocally(id: String) -> Bool {
        authority.revokeGrant(id: id)
    }

    /// Evaluates against canonical authority-owned grant records; callers cannot
    /// supply a fabricated SensitiveDataGrant to this path.
    package func evaluateRead(
        category: SensitiveDataCategory,
        target: ScopedLocation,
        purpose: String,
        now: Date,
        localGrantFlowAvailable: Bool = true
    ) -> PolicyDecision {
        guard target.isCanonical else { return .deny(.missingSensitiveTarget) }
        let records = authority.localGrantRecords()
        let covering = records
            .filter { $0.grant.folder.contains(target) }
            .sorted { $0.grant.createdAt > $1.grant.createdAt }

        guard let record = covering.first(where: { $0.grant.category == category }) ?? covering.first else {
            return localGrantFlowAvailable
                ? .requireLocalGrant(category: category)
                : .deny(.approvalInterfaceUnavailable)
        }

        return OperationPolicy.evaluate(
            OperationContext(
                intent: .sensitiveRead(category: category),
                target: target,
                purpose: purpose,
                grant: record.grant,
                localApprovalAvailable: localGrantFlowAvailable
            ),
            now: now
        )
    }

    /// Local settings view can display scope/status without exposing item data.
    package func localRecords() -> [SensitiveGrantRecord] {
        authority.localGrantRecords()
    }
}
