import Foundation

/// Configurable in-memory duration for a locally approved Supervised GUI Session.
/// Setting `.perCommand` disables session auto-approval and prompts for every
/// GUI action individually.
public enum SupervisedGUISessionDuration: Int, CaseIterable, Equatable, Sendable, Identifiable {
    case perCommand = 0
    case fiveMinutes = 300
    case tenMinutes = 600
    case fifteenMinutes = 900
    case thirtyMinutes = 1800
    case sixtyMinutes = 3600

    public var id: Int { rawValue }
    public var seconds: TimeInterval { TimeInterval(rawValue) }
    public var minutes: Int { rawValue / 60 }
    public var isSessionModeEnabled: Bool { rawValue > 0 }

    public var displayName: String {
        switch self {
        case .perCommand: return "Per-command"
        case .fiveMinutes: return "5 min"
        case .tenMinutes: return "10 min"
        case .fifteenMinutes: return "15 min"
        case .thirtyMinutes: return "30 min"
        case .sixtyMinutes: return "60 min"
        }
    }

    public var longDisplayName: String {
        switch self {
        case .perCommand: return "Per-command (always prompt)"
        default: return "\(minutes) minutes"
        }
    }
}

/// Configurable consecutive GUI action budget per session (runaway-loop guardrail).
public enum SupervisedGUIActionBudget: Int, CaseIterable, Equatable, Sendable, Identifiable {
    case unlimited = 0
    case fifteen = 15
    case thirty = 30
    case fifty = 50

    public var id: Int { rawValue }

    public var limitCount: Int? {
        rawValue > 0 ? rawValue : nil
    }

    public var displayName: String {
        switch self {
        case .unlimited: return "Unlimited"
        case .fifteen: return "15 actions"
        case .thirty: return "30 actions"
        case .fifty: return "50 actions"
        }
    }
}

/// Explicit reason why a supervised session is paused.
public enum SupervisedSessionPauseReason: String, Codable, Equatable, Sendable {
    case manual
    case budgetExhausted
}

/// Immutable snapshot of the active in-memory Supervised GUI Session.
/// Sessions are stored only in RAM inside CanonicalCommitAuthority and vanish
/// on quit, expiry, Pause/Stop, or emergency kill-switch activation.
public struct SupervisedGUISessionSnapshot: Equatable, Sendable {
    public let sessionID: String
    public let startedAt: Date
    public let expiresAt: Date
    public let isPaused: Bool
    public let pauseReason: SupervisedSessionPauseReason?
    public let actionCount: Int
    public let actionBudget: Int?

    public init(
        sessionID: String,
        startedAt: Date,
        expiresAt: Date,
        isPaused: Bool,
        pauseReason: SupervisedSessionPauseReason? = nil,
        actionCount: Int = 0,
        actionBudget: Int? = nil
    ) {
        self.sessionID = sessionID
        self.startedAt = startedAt
        self.expiresAt = expiresAt
        self.isPaused = isPaused
        self.pauseReason = isPaused ? (pauseReason ?? .manual) : nil
        self.actionCount = max(0, actionCount)
        self.actionBudget = actionBudget
    }

    public func isActive(at now: Date) -> Bool {
        now >= startedAt && now < expiresAt
    }

    public func isActiveAndUnpaused(at now: Date) -> Bool {
        !isPaused && isActive(at: now)
    }

    public func remainingSeconds(at now: Date) -> TimeInterval {
        max(0, expiresAt.timeIntervalSince(now))
    }
}

/// Target window/application metadata inspected before any synthetic mouse or
/// keyboard event is posted.
public struct AntiSelfApprovalTarget: Equatable, Sendable {
    public let bundleIdentifier: String?
    public let processIdentifier: Int32?
    public let processName: String?
    public let windowTitle: String?

    public init(
        bundleIdentifier: String? = nil,
        processIdentifier: Int32? = nil,
        processName: String? = nil,
        windowTitle: String? = nil
    ) {
        self.bundleIdentifier = bundleIdentifier
        self.processIdentifier = processIdentifier
        self.processName = processName
        self.windowTitle = windowTitle
    }
}

/// Mandatory Anti-Self-Approval Invariant:
/// Synthetic GUI actuation must hard-block (never prompt) when targeting
/// Sherman St itself or macOS security/TCC authorization prompts.
public enum AntiSelfApprovalEvaluator {
    public static let protectedSystemBundleIdentifiers: Set<String> = [
        "com.apple.securityagent",
        "com.apple.coreservices.uiagent",
        "com.apple.usernotificationcenter",
        "com.apple.localauthentication.uiagent",
        "com.apple.authkit.uiagent",
        "com.apple.systemuiserver.tcc"
    ]

    public static let protectedSystemProcessNames: Set<String> = [
        "securityagent",
        "coreservicesuiagent",
        "usernotificationcenter",
        "localauthenticationuiagent",
        "coreautha",
        "tccd"
    ]

    public static func blockReason(
        for target: AntiSelfApprovalTarget,
        ownBundleIdentifier: String?,
        ownPID: Int32
    ) -> String? {
        if let pid = target.processIdentifier, ownPID > 0, pid == ownPID {
            return "Blocked by Anti-Self-Approval invariant: target belongs to Sherman St itself (PID \(pid))."
        }

        let normalizedBundle = target.bundleIdentifier?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let normalizedOwnBundle = ownBundleIdentifier?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        if let normalizedBundle, !normalizedBundle.isEmpty {
            if let normalizedOwnBundle, !normalizedOwnBundle.isEmpty, normalizedBundle == normalizedOwnBundle {
                return "Blocked by Anti-Self-Approval invariant: target bundle '\(normalizedBundle)' is Sherman St itself."
            }
            if protectedSystemBundleIdentifiers.contains(normalizedBundle) ||
                normalizedBundle.contains("securityagent") ||
                normalizedBundle.contains("coreservices.uiagent") ||
                normalizedBundle.contains("usernotificationcenter") ||
                normalizedBundle.contains("localauthentication") {
                return "Blocked by Anti-Self-Approval invariant: cannot automate macOS security/TCC prompt '\(normalizedBundle)'."
            }
        }

        if let processName = target.processName?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(),
           !processName.isEmpty {
            if processName == "shermanst" || processName == "sherman st" {
                return "Blocked by Anti-Self-Approval invariant: target process '\(processName)' is Sherman St itself."
            }
            if protectedSystemProcessNames.contains(processName) ||
                processName.contains("securityagent") ||
                processName.contains("coreservicesuiagent") ||
                processName.contains("usernotificationcenter") ||
                processName.contains("localauthentication") {
                return "Blocked by Anti-Self-Approval invariant: cannot automate macOS security/TCC process '\(processName)'."
            }
        }

        return nil
    }
}

/// Configurable sensitive-application and dialog policy. Interactions with
/// password managers, Keychain Access, System Settings Privacy & Security, or
/// banking/authentication dialogs always escalate for explicit per-action approval.
public struct SupervisedGUISensitiveAppPolicy: Equatable, Sendable {
    public static let defaultSensitiveBundleIdentifiers: [String] = [
        "com.apple.keychainaccess",
        "com.1password.1password",
        "com.agilebits.onepassword7",
        "com.bitwarden.desktop",
        "com.lastpass.LastPass",
        "com.dashlane.Dashlane",
        "org.keepassxc.keepassxc"
    ]

    public static let systemSettingsBundleIdentifiers: Set<String> = [
        "com.apple.systempreferences",
        "com.apple.settings"
    ]

    public static let defaultSensitiveTitleKeywords: [String] = [
        "privacy & security",
        "privacy and security",
        "keychain",
        "1password",
        "bitwarden",
        "password",
        "passkey",
        "touch id",
        "online banking",
        "bank login"
    ]

    public let denylistedBundleIdentifiers: Set<String>
    public let sensitiveTitleKeywords: [String]

    public init(
        denylistedBundleIdentifiers: [String] = SupervisedGUISensitiveAppPolicy.defaultSensitiveBundleIdentifiers,
        sensitiveTitleKeywords: [String] = SupervisedGUISensitiveAppPolicy.defaultSensitiveTitleKeywords
    ) {
        self.denylistedBundleIdentifiers = Set(
            denylistedBundleIdentifiers
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
        )
        self.sensitiveTitleKeywords = sensitiveTitleKeywords
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
    }

    public func escalationReason(for target: AntiSelfApprovalTarget) -> String? {
        let bundle = target.bundleIdentifier?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let title = target.windowTitle?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""

        if let bundle, !bundle.isEmpty {
            if denylistedBundleIdentifiers.contains(bundle) {
                return "Target application '\(bundle)' is on the sensitive-app denylist and requires per-action approval."
            }
            if Self.systemSettingsBundleIdentifiers.contains(bundle) {
                if title.isEmpty ||
                    title.contains("privacy") ||
                    title.contains("security") ||
                    title.contains("password") ||
                    title.contains("touch id") ||
                    title.contains("users") {
                    return "System Settings Privacy & Security interaction requires per-action approval."
                }
            }
        }

        if !title.isEmpty {
            for keyword in sensitiveTitleKeywords where title.contains(keyword) {
                return "Sensitive window title matching '\(keyword)' requires per-action approval."
            }
        }

        return nil
    }
}

/// Classifies keyboard shortcuts for destructive OS/app actions that must
/// escalate to per-action local approval even during an active GUI session.
public enum GUIDestructiveShortcutClassifier {
    public static func normalizeKey(_ raw: String) -> String {
        let lowered = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch lowered {
        case "command", "cmd", "⌘", "super", "meta":
            return "cmd"
        case "shift", "⇧":
            return "shift"
        case "option", "opt", "alt", "⌥":
            return "alt"
        case "control", "ctrl", "⌃":
            return "ctrl"
        case "delete", "backspace", "⌫":
            return "backspace"
        case "forwarddelete", "forward_delete", "del", "⌦":
            return "forwarddelete"
        case "escape", "esc", "⎋":
            return "escape"
        case "return", "enter", "↩":
            return "return"
        case "up", "arrowup", "uparrow", "↑":
            return "up"
        case "down", "arrowdown", "downarrow", "↓":
            return "down"
        case "left", "arrowleft", "leftarrow", "←":
            return "left"
        case "right", "arrowright", "rightarrow", "→":
            return "right"
        default:
            return lowered
        }
    }

    public static func destructiveReason(for rawKeys: [String]) -> String? {
        let normalized = Set(rawKeys.map(normalizeKey).filter { !$0.isEmpty })
        guard !normalized.isEmpty else { return "Empty hotkey requires review" }

        let hasCmd = normalized.contains("cmd")
        let hasShift = normalized.contains("shift")
        let hasAlt = normalized.contains("alt")
        let hasCtrl = normalized.contains("ctrl")

        if hasCmd && normalized.contains("q") {
            if hasCtrl {
                return "Lock Screen shortcut (⌃⌘Q) requires per-action local approval."
            }
            if hasShift {
                return "Log Out macOS session shortcut (⌘⇧Q) requires per-action local approval."
            }
            if !hasAlt {
                return "Quit Application shortcut (⌘Q) requires per-action local approval."
            }
        }

        if hasCmd && (normalized.contains("backspace") || normalized.contains("forwarddelete")) {
            if hasShift {
                return "Empty Trash shortcut (⌘⇧⌫) requires per-action local approval."
            }
            return "Delete / Move to Trash shortcut (⌘⌫) requires per-action local approval."
        }

        if hasCmd && hasAlt && normalized.contains("escape") {
            return "Force Quit Applications shortcut (⌘⌥⎋) requires per-action local approval."
        }

        if hasCmd && hasShift && normalized.contains("escape") {
            return "Emergency Supervision Kill-Switch shortcut (⌘⇧⎋) cannot be triggered silently."
        }

        if hasCmd && hasCtrl && normalized.contains("power") {
            return "System Power/Restart shortcut requires per-action local approval."
        }

        return nil
    }
}

/// Linearizable decision returned by CanonicalCommitAuthority for any GUI/screen call.
public enum SupervisedGUISessionDecision: Equatable, Sendable {
    case allow(sessionID: String)
    case requireSessionApproval(durationSeconds: Int)
    case requirePerActionApproval(reason: String)
    case sessionPaused
    case actionBudgetExhausted(count: Int, limit: Int)
    case hardBlocked(reason: String)
}
