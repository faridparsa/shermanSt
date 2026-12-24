import Foundation

// MARK: - Policy Proposal Schema & Context

/// Compact, read-only, non-secret snapshot of one configured `(Connection × Target)` profile
/// passed to the on-device model so read/inspect questions can be answered without touching Keychain or grants.
public struct PolicyProposalProfileSnapshot: Codable, Equatable, Sendable {
    public let connectionIDRaw: String
    public let targetIDRaw: String
    public let terminalEnabled: Bool
    public let terminalApprovalRequired: Bool
    public let terminalCommandBudget: Int
    public let terminalSessionDuration: Int
    public let screenCaptureEnabled: Bool
    public let guiInputEnabled: Bool
    public let guiApprovalRequired: Bool
    public let guiActionBudget: Int
    public let guiSessionDuration: Int
    public let bridgePushEnabled: Bool
    public let bridgePullEnabled: Bool
    public let allowedAppIdentifiers: [String]
    public let readOnlyFolders: [String]
    public let readWriteFolders: [String]
    public let allowedBrowserDomains: [String]

    public init(
        connectionIDRaw: String,
        targetIDRaw: String,
        terminalEnabled: Bool,
        terminalApprovalRequired: Bool,
        terminalCommandBudget: Int,
        terminalSessionDuration: Int,
        screenCaptureEnabled: Bool,
        guiInputEnabled: Bool,
        guiApprovalRequired: Bool,
        guiActionBudget: Int,
        guiSessionDuration: Int,
        bridgePushEnabled: Bool,
        bridgePullEnabled: Bool,
        allowedAppIdentifiers: [String] = [],
        readOnlyFolders: [String] = [],
        readWriteFolders: [String] = [],
        allowedBrowserDomains: [String] = []
    ) {
        self.connectionIDRaw = connectionIDRaw
        self.targetIDRaw = targetIDRaw
        self.terminalEnabled = terminalEnabled
        self.terminalApprovalRequired = terminalApprovalRequired
        self.terminalCommandBudget = terminalCommandBudget
        self.terminalSessionDuration = terminalSessionDuration
        self.screenCaptureEnabled = screenCaptureEnabled
        self.guiInputEnabled = guiInputEnabled
        self.guiApprovalRequired = guiApprovalRequired
        self.guiActionBudget = guiActionBudget
        self.guiSessionDuration = guiSessionDuration
        self.bridgePushEnabled = bridgePushEnabled
        self.bridgePullEnabled = bridgePullEnabled
        self.allowedAppIdentifiers = allowedAppIdentifiers
        self.readOnlyFolders = readOnlyFolders
        self.readWriteFolders = readWriteFolders
        self.allowedBrowserDomains = allowedBrowserDomains
    }

    public init(from profile: ScopedConnectionTargetProfile) {
        self.connectionIDRaw = profile.scopeID.connectionID.rawValue
        self.targetIDRaw = profile.scopeID.targetID.rawValue
        self.terminalEnabled = profile.terminalEnabled
        self.terminalApprovalRequired = profile.terminalApprovalRequired
        self.terminalCommandBudget = profile.terminalCommandBudget
        self.terminalSessionDuration = profile.terminalSessionDuration
        self.screenCaptureEnabled = profile.screenCaptureEnabled
        self.guiInputEnabled = profile.guiInputEnabled
        self.guiApprovalRequired = profile.guiApprovalRequired
        self.guiActionBudget = profile.guiActionBudget
        self.guiSessionDuration = profile.guiSessionDuration
        self.bridgePushEnabled = profile.bridgePushEnabled
        self.bridgePullEnabled = profile.bridgePullEnabled
        self.allowedAppIdentifiers = profile.appRules.filter(\.allowed).map(\.identifier)
        self.readOnlyFolders = profile.readOnlyFolders
        self.readWriteFolders = profile.readWriteFolders
        self.allowedBrowserDomains = profile.allowedBrowserDomains
    }
}

/// Structured natural-language setup proposal emitted by an on-device model or test stub.
/// Contains zero raw CLI commands or credential fields and must always pass
/// `PolicyProposalValidator.validate(...)` before preview or apply.
public struct PolicyProposal: Codable, Equatable, Sendable {
    public var summary: String
    public var answer: String?
    public var connectionIDRaw: String?
    public var targetIDRaw: String?
    public var starterPresetRaw: String?
    public var terminalEnabled: Bool?
    public var terminalApprovalRequired: Bool?
    public var screenCaptureEnabled: Bool?
    public var guiInputEnabled: Bool?
    public var guiApprovalRequired: Bool?
    public var bridgePushEnabled: Bool?
    public var bridgePullEnabled: Bool?
    public var terminalCommandBudget: Int?
    public var terminalSessionDuration: Int?
    public var guiActionBudget: Int?
    public var guiSessionDuration: Int?
    public var allowedAppIdentifiers: [String]
    public var readOnlyFolders: [String]
    public var readWriteFolders: [String]
    public var allowedBrowserDomains: [String]
    public var appearancePreferences: [String: String]
    public var note: String?
    public var decodeWarnings: [String]

    public init(
        summary: String,
        answer: String? = nil,
        connectionIDRaw: String? = nil,
        targetIDRaw: String? = nil,
        starterPresetRaw: String? = nil,
        terminalEnabled: Bool? = nil,
        terminalApprovalRequired: Bool? = nil,
        screenCaptureEnabled: Bool? = nil,
        guiInputEnabled: Bool? = nil,
        guiApprovalRequired: Bool? = nil,
        bridgePushEnabled: Bool? = nil,
        bridgePullEnabled: Bool? = nil,
        terminalCommandBudget: Int? = nil,
        terminalSessionDuration: Int? = nil,
        guiActionBudget: Int? = nil,
        guiSessionDuration: Int? = nil,
        allowedAppIdentifiers: [String] = [],
        readOnlyFolders: [String] = [],
        readWriteFolders: [String] = [],
        allowedBrowserDomains: [String] = [],
        appearancePreferences: [String: String] = [:],
        note: String? = nil,
        decodeWarnings: [String] = []
    ) {
        self.summary = summary
        self.answer = answer
        self.connectionIDRaw = connectionIDRaw
        self.targetIDRaw = targetIDRaw
        self.starterPresetRaw = starterPresetRaw
        self.terminalEnabled = terminalEnabled
        self.terminalApprovalRequired = terminalApprovalRequired
        self.screenCaptureEnabled = screenCaptureEnabled
        self.guiInputEnabled = guiInputEnabled
        self.guiApprovalRequired = guiApprovalRequired
        self.bridgePushEnabled = bridgePushEnabled
        self.bridgePullEnabled = bridgePullEnabled
        self.terminalCommandBudget = terminalCommandBudget
        self.terminalSessionDuration = terminalSessionDuration
        self.guiActionBudget = guiActionBudget
        self.guiSessionDuration = guiSessionDuration
        self.allowedAppIdentifiers = allowedAppIdentifiers
        self.readOnlyFolders = readOnlyFolders
        self.readWriteFolders = readWriteFolders
        self.allowedBrowserDomains = allowedBrowserDomains
        self.appearancePreferences = appearancePreferences
        self.note = note
        self.decodeWarnings = decodeWarnings
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        summary = try container.decodeIfPresent(String.self, forKey: .summary) ?? ""
        answer = try container.decodeIfPresent(String.self, forKey: .answer)
        connectionIDRaw = try container.decodeIfPresent(String.self, forKey: .connectionIDRaw)
        targetIDRaw = try container.decodeIfPresent(String.self, forKey: .targetIDRaw)
        starterPresetRaw = try container.decodeIfPresent(String.self, forKey: .starterPresetRaw)
        terminalEnabled = try container.decodeIfPresent(Bool.self, forKey: .terminalEnabled)
        terminalApprovalRequired = try container.decodeIfPresent(Bool.self, forKey: .terminalApprovalRequired)
        screenCaptureEnabled = try container.decodeIfPresent(Bool.self, forKey: .screenCaptureEnabled)
        guiInputEnabled = try container.decodeIfPresent(Bool.self, forKey: .guiInputEnabled)
        guiApprovalRequired = try container.decodeIfPresent(Bool.self, forKey: .guiApprovalRequired)
        bridgePushEnabled = try container.decodeIfPresent(Bool.self, forKey: .bridgePushEnabled)
        bridgePullEnabled = try container.decodeIfPresent(Bool.self, forKey: .bridgePullEnabled)
        terminalCommandBudget = try container.decodeIfPresent(Int.self, forKey: .terminalCommandBudget)
        terminalSessionDuration = try container.decodeIfPresent(Int.self, forKey: .terminalSessionDuration)
        guiActionBudget = try container.decodeIfPresent(Int.self, forKey: .guiActionBudget)
        guiSessionDuration = try container.decodeIfPresent(Int.self, forKey: .guiSessionDuration)
        allowedAppIdentifiers = try container.decodeIfPresent([String].self, forKey: .allowedAppIdentifiers) ?? []
        readOnlyFolders = try container.decodeIfPresent([String].self, forKey: .readOnlyFolders) ?? []
        readWriteFolders = try container.decodeIfPresent([String].self, forKey: .readWriteFolders) ?? []
        allowedBrowserDomains = try container.decodeIfPresent([String].self, forKey: .allowedBrowserDomains) ?? []
        appearancePreferences = try container.decodeIfPresent([String: String].self, forKey: .appearancePreferences) ?? [:]
        note = try container.decodeIfPresent(String.self, forKey: .note)
        decodeWarnings = try container.decodeIfPresent([String].self, forKey: .decodeWarnings) ?? []
    }
}

/// Non-secret live context supplied to both the on-device model and `PolicyProposalValidator`.
public struct PolicyProposalContext: Codable, Equatable, Sendable {
    public static let defaultAllowedAppearanceKeys: Set<String> = AdminCLIRiskClassifier.safeCosmeticConfigKeys

    public let connectionIDs: [String]
    public let targetIDs: [String]
    public let allowedAppearanceKeys: Set<String>
    public let maxTerminalCommandBudget: Int
    public let maxTerminalSessionDuration: Int
    public let maxGUIActionBudget: Int
    public let maxGUISessionDuration: Int
    public let defaultConnectionIDRaw: String?
    public let defaultTargetIDRaw: String?
    public let profileSnapshots: [PolicyProposalProfileSnapshot]
    public let connectionDisplayNames: [String: String]
    public let targetDisplayNames: [String: String]
    public let targetAliases: [String: [String]]
    public let currentAppearancePreferences: [String: String]

    public init(
        connectionIDs: [String],
        targetIDs: [String],
        allowedAppearanceKeys: Set<String> = PolicyProposalContext.defaultAllowedAppearanceKeys,
        maxTerminalCommandBudget: Int = 100,
        maxTerminalSessionDuration: Int = 3600,
        maxGUIActionBudget: Int = 100,
        maxGUISessionDuration: Int = 3600,
        defaultConnectionIDRaw: String? = nil,
        defaultTargetIDRaw: String? = nil,
        profileSnapshots: [PolicyProposalProfileSnapshot] = [],
        connectionDisplayNames: [String: String] = [:],
        targetDisplayNames: [String: String] = [:],
        targetAliases: [String: [String]] = [:],
        currentAppearancePreferences: [String: String] = [:]
    ) {
        self.connectionIDs = connectionIDs
        self.targetIDs = targetIDs
        self.allowedAppearanceKeys = allowedAppearanceKeys
        self.maxTerminalCommandBudget = max(0, maxTerminalCommandBudget)
        self.maxTerminalSessionDuration = max(0, maxTerminalSessionDuration)
        self.maxGUIActionBudget = max(0, maxGUIActionBudget)
        self.maxGUISessionDuration = max(0, maxGUISessionDuration)
        self.defaultConnectionIDRaw = defaultConnectionIDRaw
        self.defaultTargetIDRaw = defaultTargetIDRaw
        self.profileSnapshots = profileSnapshots
        self.connectionDisplayNames = connectionDisplayNames
        self.targetDisplayNames = targetDisplayNames
        self.targetAliases = targetAliases
        self.currentAppearancePreferences = currentAppearancePreferences
    }
}

public struct PolicyProposalValidationResult: Equatable, Sendable {
    public let payloadDelta: SettingsBundlePayload
    public let diff: SettingsBundleDiff
    public let warnings: [String]
    public let droppedItems: [String]
    public let rejectedReason: String?
    public let answer: String?

    public var isValid: Bool {
        rejectedReason == nil
    }

    public init(
        payloadDelta: SettingsBundlePayload,
        diff: SettingsBundleDiff,
        warnings: [String] = [],
        droppedItems: [String] = [],
        rejectedReason: String? = nil,
        answer: String? = nil
    ) {
        self.payloadDelta = payloadDelta
        self.diff = diff
        self.warnings = warnings
        self.droppedItems = droppedItems
        self.rejectedReason = rejectedReason
        self.answer = answer
    }
}

// MARK: - Deterministic Validator

public enum PolicyProposalValidator {
    private static let forbiddenAppIdentifiers: Set<String> = [
        "local.shermanst.app",
        "com.apple.securityagent",
        "com.apple.coreservicesuiagent",
        "com.apple.usernotificationcenter",
        "com.apple.universalaccessauthwarn"
    ]

    public static func validate(
        proposal: PolicyProposal,
        current: SettingsBundlePayload,
        context: PolicyProposalContext,
        pathExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> PolicyProposalValidationResult {
        var warnings: [String] = proposal.decodeWarnings
        var droppedItems: [String] = []
        let sanitizedAnswer: String? = {
            guard let raw = proposal.answer?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty,
                  !raw.contains("\0") else {
                return nil
            }
            return raw
        }()

        // 1. Validate safe cosmetic appearancePreferences.
        var validatedAppearance: [String: String] = [:]
        for (rawKey, rawVal) in proposal.appearancePreferences.sorted(by: { $0.key < $1.key }) {
            let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
            let val = rawVal.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty, !val.isEmpty, !key.contains("\0"), !val.contains("\0") else {
                droppedItems.append("appearancePreferences.\(rawKey) (empty or null)")
                continue
            }
            if AdminCLIRiskClassifier.isForbiddenSecretKey(key) {
                droppedItems.append("appearancePreferences.\(key) (forbidden secret key)")
                warnings.append("Dropped secret-like appearance key '\(key)'.")
                continue
            }
            guard context.allowedAppearanceKeys.contains(key) else {
                droppedItems.append("appearancePreferences.\(key) (unsupported key)")
                warnings.append("Dropped unsupported appearance key '\(key)'.")
                continue
            }
            validatedAppearance[key] = val
        }

        let requestsProfileChange = proposal.starterPresetRaw != nil
            || proposal.terminalEnabled != nil
            || proposal.terminalApprovalRequired != nil
            || proposal.screenCaptureEnabled != nil
            || proposal.guiInputEnabled != nil
            || proposal.guiApprovalRequired != nil
            || proposal.bridgePushEnabled != nil
            || proposal.bridgePullEnabled != nil
            || proposal.terminalCommandBudget != nil
            || proposal.terminalSessionDuration != nil
            || proposal.guiActionBudget != nil
            || proposal.guiSessionDuration != nil
            || !proposal.allowedAppIdentifiers.isEmpty
            || !proposal.readOnlyFolders.isEmpty
            || !proposal.readWriteFolders.isEmpty
            || !proposal.allowedBrowserDomains.isEmpty

        let trimmedConn = proposal.connectionIDRaw?.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedTarget = proposal.targetIDRaw?.trimmingCharacters(in: .whitespacesAndNewlines)

        let hasExplicitConn = !(trimmedConn?.isEmpty ?? true)
        let hasExplicitTarget = !(trimmedTarget?.isEmpty ?? true)

        if hasExplicitConn, let cRaw = trimmedConn, !context.connectionIDs.contains(cRaw) || ConnectionID.parse(cRaw) == nil {
            droppedItems.append("connectionIDRaw: \(cRaw)")
            if requestsProfileChange {
                return PolicyProposalValidationResult(
                    payloadDelta: SettingsBundlePayload(),
                    diff: SettingsBundleDiff(items: []),
                    warnings: warnings,
                    droppedItems: droppedItems,
                    rejectedReason: "Unknown or unconfigured connection '\(cRaw)'.",
                    answer: sanitizedAnswer
                )
            } else {
                warnings.append("Ignored unknown connection '\(cRaw)'.")
            }
        }

        if hasExplicitTarget, let tRaw = trimmedTarget, !context.targetIDs.contains(tRaw) || TargetID.parse(tRaw) == nil {
            droppedItems.append("targetIDRaw: \(tRaw)")
            if requestsProfileChange {
                return PolicyProposalValidationResult(
                    payloadDelta: SettingsBundlePayload(),
                    diff: SettingsBundleDiff(items: []),
                    warnings: warnings,
                    droppedItems: droppedItems,
                    rejectedReason: "Unknown or unconfigured target '\(tRaw)'.",
                    answer: sanitizedAnswer
                )
            } else {
                warnings.append("Ignored unknown target '\(tRaw)'.")
            }
        }

        var delta = SettingsBundlePayload(appearancePreferences: validatedAppearance)
        var sections = Set<SettingsBundleSection>()
        if !validatedAppearance.isEmpty {
            sections.insert(.appearanceAndAtmosphere)
        }

        if requestsProfileChange {
            let effectiveConnRaw = (hasExplicitConn ? trimmedConn : context.defaultConnectionIDRaw) ?? ""
            let effectiveTargetRaw = (hasExplicitTarget ? trimmedTarget : context.defaultTargetIDRaw) ?? ""

            guard !effectiveConnRaw.isEmpty,
                  !effectiveTargetRaw.isEmpty,
                  context.connectionIDs.contains(effectiveConnRaw),
                  context.targetIDs.contains(effectiveTargetRaw),
                  let connID = ConnectionID.parse(effectiveConnRaw),
                  let targetID = TargetID.parse(effectiveTargetRaw) else {
                return PolicyProposalValidationResult(
                    payloadDelta: SettingsBundlePayload(),
                    diff: SettingsBundleDiff(items: []),
                    warnings: warnings,
                    droppedItems: droppedItems,
                    rejectedReason: "Profile changes require a valid known connection and target.",
                    answer: sanitizedAnswer
                )
            }

            let scopeID = ProfileScopeID(connectionID: connID, targetID: targetID)
            let existingProfile = current.profiles.first(where: { $0.scopeID == scopeID })
                ?? ScopedConnectionTargetProfile.strictDefault(for: scopeID)

            var updated = existingProfile

            if let rawPreset = proposal.starterPresetRaw?.trimmingCharacters(in: .whitespacesAndNewlines),
               !rawPreset.isEmpty {
                if let preset = ProfileStarterPreset(rawValue: rawPreset) {
                    var templated = ScopedConnectionTargetProfile.fromPreset(
                        preset,
                        for: scopeID,
                        defaultProjectSlug: existingProfile.activeProjectSlug
                    )
                    // Preserve existing explicit protections and never mint sensitive grants or SSH agent forwarding.
                    templated.deniedPathPatterns = existingProfile.deniedPathPatterns
                    templated.deniedCommandPatterns = existingProfile.deniedCommandPatterns
                    templated.sensitiveAppIdentifiers = existingProfile.sensitiveAppIdentifiers
                    templated.allowedProjectSlugs = existingProfile.allowedProjectSlugs
                    templated.activeProjectSlug = existingProfile.activeProjectSlug
                    templated.allowedMountedVolumeIDs = existingProfile.allowedMountedVolumeIDs
                    templated.readOnlyFolders = existingProfile.readOnlyFolders
                    templated.readWriteFolders = existingProfile.readWriteFolders
                    templated.forwardSSHAgentSocket = existingProfile.forwardSSHAgentSocket
                    templated.sensitiveDataGrants = []
                    updated = templated
                } else {
                    droppedItems.append("starterPresetRaw: \(rawPreset)")
                    warnings.append("Ignored unknown starter preset '\(rawPreset)'.")
                }
            }

            if let val = proposal.terminalEnabled { updated.terminalEnabled = val }
            if let val = proposal.terminalApprovalRequired { updated.terminalApprovalRequired = val }
            if let val = proposal.screenCaptureEnabled { updated.screenCaptureEnabled = val }
            if let val = proposal.guiInputEnabled { updated.guiInputEnabled = val }
            if let val = proposal.guiApprovalRequired { updated.guiApprovalRequired = val }
            if let val = proposal.bridgePushEnabled { updated.bridgePushEnabled = val }
            if let val = proposal.bridgePullEnabled { updated.bridgePullEnabled = val }

            if let rawBudget = proposal.terminalCommandBudget {
                let clamped = min(max(rawBudget, 0), context.maxTerminalCommandBudget)
                if clamped != rawBudget {
                    warnings.append("Clamped terminal command budget from \(rawBudget) to \(clamped).")
                }
                updated.terminalCommandBudget = clamped
            }
            if let rawDuration = proposal.terminalSessionDuration {
                let clamped = min(max(rawDuration, 0), context.maxTerminalSessionDuration)
                if clamped != rawDuration {
                    warnings.append("Clamped terminal session duration from \(rawDuration)s to \(clamped)s.")
                }
                updated.terminalSessionDuration = clamped
            }
            if let rawBudget = proposal.guiActionBudget {
                let clamped = min(max(rawBudget, 0), context.maxGUIActionBudget)
                if clamped != rawBudget {
                    warnings.append("Clamped GUI action budget from \(rawBudget) to \(clamped).")
                }
                updated.guiActionBudget = clamped
            }
            if let rawDuration = proposal.guiSessionDuration {
                let clamped = min(max(rawDuration, 0), context.maxGUISessionDuration)
                if clamped != rawDuration {
                    warnings.append("Clamped GUI session duration from \(rawDuration)s to \(clamped)s.")
                }
                updated.guiSessionDuration = clamped
            }

            // Validate allowed apps.
            for rawApp in proposal.allowedAppIdentifiers {
                let trimmed = rawApp.trimmingCharacters(in: .whitespacesAndNewlines)
                guard isValidAppIdentifierOrName(trimmed) else {
                    droppedItems.append("allowedApp: \(rawApp)")
                    warnings.append("Dropped invalid app identifier '\(rawApp)'.")
                    continue
                }
                if forbiddenAppIdentifiers.contains(trimmed.lowercased()) {
                    droppedItems.append("allowedApp: \(trimmed) (protected)")
                    warnings.append("Blocked protected system/app identifier '\(trimmed)'.")
                    continue
                }
                if let idx = updated.appRules.firstIndex(where: { $0.identifier.caseInsensitiveCompare(trimmed) == .orderedSame }) {
                    updated.appRules[idx].allowed = true
                } else {
                    updated.appRules.append(ScopedAppRule(identifier: trimmed, displayName: trimmed, allowed: true))
                }
            }

            // Validate read-only folders.
            for rawFolder in proposal.readOnlyFolders {
                if let normalized = normalizeSafeFolderPath(rawFolder) {
                    if !updated.readWriteFolders.contains(normalized) && !updated.readOnlyFolders.contains(normalized) {
                        updated.readOnlyFolders.append(normalized)
                    }
                    if !pathExists(normalized) {
                        warnings.append("Folder does not currently exist on disk: \(normalized)")
                    }
                } else {
                    droppedItems.append("readOnlyFolder: \(rawFolder)")
                    warnings.append("Rejected unsafe or malformed folder path '\(rawFolder)'.")
                }
            }

            // Validate read-write folders.
            for rawFolder in proposal.readWriteFolders {
                if let normalized = normalizeSafeFolderPath(rawFolder) {
                    updated.readOnlyFolders.removeAll { $0 == normalized }
                    if !updated.readWriteFolders.contains(normalized) {
                        updated.readWriteFolders.append(normalized)
                    }
                    if !pathExists(normalized) {
                        warnings.append("Folder does not currently exist on disk: \(normalized)")
                    }
                } else {
                    droppedItems.append("readWriteFolder: \(rawFolder)")
                    warnings.append("Rejected unsafe or malformed folder path '\(rawFolder)'.")
                }
            }

            // Validate allowed browser domains.
            for rawDomain in proposal.allowedBrowserDomains {
                if let domain = normalizeSafeBrowserDomain(rawDomain) {
                    if !updated.allowedBrowserDomains.contains(where: { $0.caseInsensitiveCompare(domain) == .orderedSame }) {
                        updated.allowedBrowserDomains.append(domain)
                    }
                } else {
                    droppedItems.append("allowedBrowserDomain: \(rawDomain)")
                    warnings.append("Rejected unsafe or invalid browser domain '\(rawDomain)'.")
                }
            }

            // Immutable protections: never clear existing deny patterns or sensitive app denylist; never mint grants.
            updated.deniedPathPatterns = mergePreservingExisting(updated.deniedPathPatterns, existing: existingProfile.deniedPathPatterns)
            updated.deniedCommandPatterns = mergePreservingExisting(updated.deniedCommandPatterns, existing: existingProfile.deniedCommandPatterns)
            updated.sensitiveAppIdentifiers = mergePreservingExisting(updated.sensitiveAppIdentifiers, existing: existingProfile.sensitiveAppIdentifiers)
            updated.sensitiveDataGrants = []

            delta.profiles = [updated]
            sections.insert(.profiles)
        }

        let diff = SettingsBundleDiffEngine.diff(
            current: current,
            incoming: delta,
            sections: sections,
            strategy: .merge,
            pathExists: pathExists
        )

        return PolicyProposalValidationResult(
            payloadDelta: delta,
            diff: diff,
            warnings: warnings,
            droppedItems: droppedItems,
            rejectedReason: nil,
            answer: sanitizedAnswer
        )
    }

    private static func isValidAppIdentifierOrName(_ raw: String) -> Bool {
        guard !raw.isEmpty, raw.count <= 255, !raw.contains("\0") else { return false }
        let bundleRegex = #"^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$"#
        let nameRegex = #"^[A-Za-z0-9][A-Za-z0-9._ +-]*$"#
        return raw.range(of: bundleRegex, options: .regularExpression) != nil
            || (raw.count <= 128 && raw.range(of: nameRegex, options: .regularExpression) != nil)
    }

    private static func normalizeSafeFolderPath(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains("\0"),
              !trimmed.contains("\n"),
              !trimmed.contains("\r") else {
            return nil
        }
        let rawParts = trimmed.split(separator: "/", omittingEmptySubsequences: false)
        if rawParts.contains("..") {
            return nil
        }
        let expanded = (trimmed as NSString).expandingTildeInPath
        guard expanded.hasPrefix("/") else {
            return nil
        }
        let standardized = URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL.path
        guard standardized != "/" else {
            return nil
        }
        return standardized
    }

    private static func normalizeSafeBrowserDomain(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty,
              trimmed != "*",
              trimmed != "*.*",
              !trimmed.contains("://"),
              !trimmed.contains("/"),
              !trimmed.contains(" "),
              !trimmed.contains("\0") else {
            return nil
        }
        return trimmed.range(of: #"^(\*\.)?[a-z0-9.-]+\.[a-z]{2,}$"#, options: .regularExpression) != nil ? trimmed : nil
    }

    private static func mergePreservingExisting(_ proposed: [String], existing: [String]) -> [String] {
        var result = existing
        for item in proposed where !result.contains(item) {
            result.append(item)
        }
        return result
    }
}
