import Foundation

/// Configurable in-memory duration for a locally approved Supervised Terminal Session.
/// Setting `.perCommand` disables session auto-approval and prompts for every
/// non-routine command individually.
public enum SupervisedTerminalSessionDuration: Int, CaseIterable, Equatable, Sendable, Identifiable {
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

/// Time unit selector for custom manual terminal/GUI supervision durations.
public enum SupervisedDurationUnit: String, CaseIterable, Identifiable, Codable, Sendable {
    case minutes
    case hours
    case days

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .minutes: return "Minutes"
        case .hours: return "Hours"
        case .days: return "Days"
        }
    }

    public var secondsMultiplier: Int {
        switch self {
        case .minutes: return 60
        case .hours: return 3600
        case .days: return 86_400
        }
    }

    /// Maximum supported session duration (30 days in seconds).
    public static let maximumDurationSeconds: Int = 30 * 86_400

    /// Decomposes a non-negative duration in seconds into `(value, unit)` using the
    /// largest exact whole unit (`days`, then `hours`, otherwise `minutes`).
    public static func decompose(seconds: Int) -> (value: Int, unit: SupervisedDurationUnit) {
        let clamped = max(0, seconds)
        guard clamped > 0 else { return (0, .minutes) }
        if clamped % 86_400 == 0 {
            return (clamped / 86_400, .days)
        }
        if clamped % 3600 == 0 {
            return (clamped / 3600, .hours)
        }
        return (max(1, (clamped + 59) / 60), .minutes)
    }

    /// Converts a non-negative manual integer value + unit into seconds (capped at 30 days).
    public static func seconds(for value: Int, unit: SupervisedDurationUnit) -> Int {
        guard value > 0 else { return 0 }
        let (product, overflow) = value.multipliedReportingOverflow(by: unit.secondsMultiplier)
        if overflow {
            return maximumDurationSeconds
        }
        return min(product, maximumDurationSeconds)
    }

    public static func formatLongDuration(seconds: Int) -> String {
        let clamped = max(0, seconds)
        if clamped == 0 {
            return "Per-command (always prompt)"
        }
        if clamped % 86_400 == 0 {
            let d = clamped / 86_400
            return d == 1 ? "1 day" : "\(d) days"
        }
        if clamped % 3600 == 0 {
            let h = clamped / 3600
            return h == 1 ? "1 hour" : "\(h) hours"
        }
        if clamped % 60 == 0 {
            let m = clamped / 60
            return m == 1 ? "1 minute" : "\(m) minutes"
        }
        return "\(clamped) seconds"
    }

    public static func formatCompactDuration(seconds: Int) -> String {
        let clamped = max(0, seconds)
        if clamped == 0 { return "Per-cmd" }
        if clamped % 86_400 == 0 { return "\(clamped / 86_400)d" }
        if clamped % 3600 == 0 { return "\(clamped / 3600)h" }
        return "\(max(1, clamped / 60))m"
    }
}

/// Configurable consecutive non-routine terminal command budget per session
/// (runaway-loop guardrail).
public enum SupervisedTerminalCommandBudget: Int, CaseIterable, Equatable, Sendable, Identifiable {
    case unlimited = 0
    case ten = 10
    case twentyFive = 25
    case fifty = 50
    case oneHundred = 100

    public var id: Int { rawValue }

    public var limitCount: Int? {
        rawValue > 0 ? rawValue : nil
    }

    public var displayName: String {
        switch self {
        case .unlimited: return "Unlimited"
        case .ten: return "10 cmds"
        case .twentyFive: return "25 cmds"
        case .fifty: return "50 cmds"
        case .oneHundred: return "100 cmds"
        }
    }
}

/// Immutable snapshot of the active in-memory Supervised Terminal Session.
/// Stored only in RAM inside CanonicalCommitAuthority and cleared on quit,
/// expiry, Pause/Stop, or explicit revocation.
public struct SupervisedTerminalSessionSnapshot: Equatable, Sendable {
    public let sessionID: String
    public let startedAt: Date
    public let expiresAt: Date
    public let isPaused: Bool
    public let pauseReason: SupervisedSessionPauseReason?
    public let commandCount: Int
    public let commandBudget: Int?

    public init(
        sessionID: String,
        startedAt: Date,
        expiresAt: Date,
        isPaused: Bool,
        pauseReason: SupervisedSessionPauseReason? = nil,
        commandCount: Int = 0,
        commandBudget: Int? = nil
    ) {
        self.sessionID = sessionID
        self.startedAt = startedAt
        self.expiresAt = expiresAt
        self.isPaused = isPaused
        self.pauseReason = isPaused ? (pauseReason ?? .manual) : nil
        self.commandCount = max(0, commandCount)
        self.commandBudget = commandBudget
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

/// Linearizable decision returned by CanonicalCommitAuthority for non-routine,
/// non-critical terminal commands. Permanent deletion and critical security
/// changes are always evaluated before session eligibility.
public enum SupervisedTerminalSessionDecision: Equatable, Sendable {
    case allow(sessionID: String)
    case requireSessionApproval(durationSeconds: Int)
    case requirePerCommandApproval
    case sessionPaused
    case commandBudgetExhausted(count: Int, limit: Int)
}
