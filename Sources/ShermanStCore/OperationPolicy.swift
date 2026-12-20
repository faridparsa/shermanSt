import Foundation

/// A root identity and canonical, root-relative path. Callers must resolve links and
/// validate the live root/mount generation before constructing this value.
public struct ScopedLocation: Equatable, Sendable {
    public let rootIdentifier: String
    public let pathComponents: [String]

    public init(rootIdentifier: String, pathComponents: [String]) {
        self.rootIdentifier = rootIdentifier
        self.pathComponents = pathComponents
    }

    public var isCanonical: Bool {
        !rootIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        pathComponents.allSatisfy {
            !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("/")
        }
    }

    /// Component-wise containment avoids unsafe string-prefix checks.
    public func contains(_ candidate: ScopedLocation) -> Bool {
        guard isCanonical, candidate.isCanonical,
              rootIdentifier == candidate.rootIdentifier,
              pathComponents.count <= candidate.pathComponents.count else {
            return false
        }
        return zip(pathComponents, candidate.pathComponents).allSatisfy { $0 == $1 }
    }
}

public enum SensitiveDataCategory: String, Codable, Equatable, Sendable {
    case password
    case privateKey
}

/// Provenance is checked here as a policy assertion. The local grant store must
/// additionally ensure only its local control-panel workflow can persist this origin.
public enum GrantOrigin: String, Equatable, Sendable {
    case localControlPanel
    case remoteRequest
}

public struct SensitiveDataGrant: Equatable, Sendable {
    public let category: SensitiveDataCategory
    public let folder: ScopedLocation
    public let purpose: String
    public let createdAt: Date
    public let expiresAt: Date
    public let origin: GrantOrigin
    public let revoked: Bool

    public init(
        category: SensitiveDataCategory,
        folder: ScopedLocation,
        purpose: String,
        createdAt: Date,
        expiresAt: Date,
        origin: GrantOrigin = .remoteRequest,
        revoked: Bool = false
    ) {
        self.category = category
        self.folder = folder
        self.purpose = purpose
        self.createdAt = createdAt
        self.expiresAt = expiresAt
        self.origin = origin
        self.revoked = revoked
    }
}

public enum OperationIntent: Equatable, Sendable {
    case routine
    case moveToTrash
    case sensitiveRead(category: SensitiveDataCategory)
    case permanentDelete
    case uncertainDestructiveEffect(summary: String)
    case criticalSecuritySettingChange(setting: String)
    case secretDisclosure(destination: String, purpose: String)
}

public struct OperationContext: Equatable, Sendable {
    public let intent: OperationIntent
    public let target: ScopedLocation?
    public let purpose: String?
    public let grant: SensitiveDataGrant?
    public let localApprovalAvailable: Bool
    public let scopeID: ProfileScopeID?

    public init(
        intent: OperationIntent,
        target: ScopedLocation? = nil,
        purpose: String? = nil,
        grant: SensitiveDataGrant? = nil,
        localApprovalAvailable: Bool = true,
        scopeID: ProfileScopeID? = nil
    ) {
        self.intent = intent
        self.target = target
        self.purpose = purpose
        self.grant = grant
        self.localApprovalAvailable = localApprovalAvailable
        self.scopeID = scopeID
    }
}

public enum ApprovalRequirement: Equatable, Sendable {
    case permanentDeletion
    case uncertainDestructiveEffect(summary: String)
    case criticalSecuritySetting(setting: String)
    case secretDisclosure(destination: String, purpose: String)
    case supervisedGUISession(durationSeconds: Int)
    case supervisedTerminalSession(durationSeconds: Int)
    case guiAction(summary: String)
    case bridgeTransfer(direction: String, targetID: String, targetPath: String, purpose: String)
}

public enum PolicyDenial: String, Equatable, Sendable {
    case approvalInterfaceUnavailable
    case missingSensitiveGrant
    case missingSensitiveTarget
    case grantNotLocallyConfirmed
    case grantRevoked
    case grantCategoryMismatch
    case grantScopeMismatch
    case grantPurposeMismatch
    case grantExpired
    case grantNotYetValid
    case invalidGrantLifetime
    case missingSecretDisclosureDetails
    case missingDestructiveSummary
    case missingCriticalSettingName
}

public enum PolicyDecision: Equatable, Sendable {
    case allow
    case deny(PolicyDenial)
    case requireLocalGrant(category: SensitiveDataCategory)
    case requireLocalApproval(ApprovalRequirement)
}

/// Pure policy evaluation. This does not perform operations, create grants, display
/// approvals, resolve paths, or replace enforcement in the local execution service.
public enum OperationPolicy {
    public static let maximumGrantLifetime: TimeInterval = 30 * 24 * 60 * 60

    public static func evaluate(_ context: OperationContext, now: Date) -> PolicyDecision {
        switch context.intent {
        case .routine, .moveToTrash:
            return .allow

        case .permanentDelete:
            return approval(.permanentDeletion, available: context.localApprovalAvailable)

        case let .uncertainDestructiveEffect(summary):
            guard !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .deny(.missingDestructiveSummary)
            }
            return approval(.uncertainDestructiveEffect(summary: summary), available: context.localApprovalAvailable)

        case let .criticalSecuritySettingChange(setting):
            guard !setting.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .deny(.missingCriticalSettingName)
            }
            return approval(.criticalSecuritySetting(setting: setting),
                            available: context.localApprovalAvailable)

        case let .secretDisclosure(destination, purpose):
            guard !destination.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !purpose.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .deny(.missingSecretDisclosureDetails)
            }
            return approval(.secretDisclosure(destination: destination, purpose: purpose),
                            available: context.localApprovalAvailable)

        case let .sensitiveRead(category):
            return evaluateSensitiveRead(context, category: category, now: now)
        }
    }

    /// Evaluates a request strictly within the resolved `(ConnectionID, TargetID)` profile.
    /// Grants from any other `ProfileScopeID` are never visible or inherited here.
    public static func evaluate(
        _ context: OperationContext,
        profile: ScopedConnectionTargetProfile,
        now: Date
    ) -> PolicyDecision {
        if let scopeID = context.scopeID, scopeID != profile.scopeID {
            return .deny(.grantScopeMismatch)
        }
        if case let .sensitiveRead(category) = context.intent {
            let scopedGrant: SensitiveDataGrant? = {
                if let grant = context.grant { return grant }
                guard let target = context.target else { return nil }
                return profile.matchingSensitiveGrant(for: target, category: category, now: now)
            }()
            let scopedContext = OperationContext(
                intent: context.intent,
                target: context.target,
                purpose: context.purpose,
                grant: scopedGrant,
                localApprovalAvailable: context.localApprovalAvailable,
                scopeID: profile.scopeID
            )
            return evaluate(scopedContext, now: now)
        }
        return evaluate(context, now: now)
    }

    private static func approval(
        _ requirement: ApprovalRequirement,
        available: Bool
    ) -> PolicyDecision {
        available ? .requireLocalApproval(requirement) : .deny(.approvalInterfaceUnavailable)
    }

    private static func evaluateSensitiveRead(
        _ context: OperationContext,
        category: SensitiveDataCategory,
        now: Date
    ) -> PolicyDecision {
        guard let target = context.target, target.isCanonical else {
            return .deny(.missingSensitiveTarget)
        }
        guard let grant = context.grant else {
            return context.localApprovalAvailable
                ? .requireLocalGrant(category: category)
                : .deny(.approvalInterfaceUnavailable)
        }
        guard grant.origin == .localControlPanel else {
            return .deny(.grantNotLocallyConfirmed)
        }
        guard !grant.revoked else {
            return .deny(.grantRevoked)
        }
        guard grant.category == category else {
            return .deny(.grantCategoryMismatch)
        }
        guard grant.folder.contains(target) else {
            return .deny(.grantScopeMismatch)
        }
        guard let purpose = context.purpose,
              !purpose.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !grant.purpose.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              purpose == grant.purpose else {
            return .deny(.grantPurposeMismatch)
        }
        guard grant.expiresAt > grant.createdAt,
              grant.expiresAt.timeIntervalSince(grant.createdAt) <= maximumGrantLifetime else {
            return .deny(.invalidGrantLifetime)
        }
        guard now >= grant.createdAt else {
            return .deny(.grantNotYetValid)
        }
        guard now < grant.expiresAt else {
            return .deny(.grantExpired)
        }
        return .allow
    }
}
