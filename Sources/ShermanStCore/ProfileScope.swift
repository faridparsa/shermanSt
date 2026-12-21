import CryptoKit
import Foundation

// MARK: - Connection Source Identity

/// Identifies the originating AI client or transport surface connecting to Sherman St.
public enum ConnectionSourceKind: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case chatGPTTunnel
    case claudeDesktop
    case claudeCode
    case codex
    case geminiCLI
    case cursor
    case vsCode
    case windsurf
    case httpMCP
    case genericMCP

    public var displayName: String {
        switch self {
        case .chatGPTTunnel: return "ChatGPT Web"
        case .claudeDesktop: return "Claude Desktop"
        case .claudeCode: return "Claude Code"
        case .codex: return "Codex / ChatGPT Desktop"
        case .geminiCLI: return "Gemini CLI"
        case .cursor: return "Cursor"
        case .vsCode: return "VS Code"
        case .windsurf: return "Windsurf"
        case .httpMCP: return "Local HTTP MCP"
        case .genericMCP: return "Stdio MCP"
        }
    }

    public var sfSymbol: String {
        switch self {
        case .chatGPTTunnel: return "point.3.connected.trianglepath.dotted"
        case .claudeDesktop: return "sparkles.rectangle.stack"
        case .claudeCode: return "terminal.fill"
        case .codex: return "chevron.left.forwardslash.chevron.right"
        case .geminiCLI: return "sparkle"
        case .cursor: return "cursorarrow.rays"
        case .vsCode: return "curlybraces"
        case .windsurf: return "wind"
        case .httpMCP: return "network"
        case .genericMCP: return "cable.connector"
        }
    }

    public var accentColorKey: String {
        switch self {
        case .chatGPTTunnel, .codex: return "emerald"
        case .claudeDesktop, .claudeCode: return "amber"
        case .geminiCLI, .cursor, .vsCode: return "cyan"
        case .windsurf, .httpMCP, .genericMCP: return "teal"
        }
    }

    public init(aiClient: SupportedAIClient) {
        switch aiClient {
        case .chatGPTWeb: self = .chatGPTTunnel
        case .claudeDesktop: self = .claudeDesktop
        case .claudeCode: self = .claudeCode
        case .codex: self = .codex
        case .geminiCLI: self = .geminiCLI
        case .cursor: self = .cursor
        case .vsCode: self = .vsCode
        case .windsurf: self = .windsurf
        case .genericMCP: self = .httpMCP
        }
    }
}

/// Unique identifier for one AI client connection source (`<kind>:<instanceKey>`).
public struct ConnectionID: Codable, Equatable, Hashable, Sendable, CodingKeyRepresentable, CustomStringConvertible {
    public let kind: ConnectionSourceKind
    public let instanceKey: String

    public var rawValue: String { "\(kind.rawValue):\(instanceKey)" }
    public var description: String { rawValue }

    public var displayName: String {
        if instanceKey == "default" || instanceKey.isEmpty {
            return kind.displayName
        }
        return "\(kind.displayName) (\(instanceKey))"
    }

    /// Compact single-line button/pill label (max ~18 chars, omitting redundant tunnel/UUID suffixes).
    public var shortDisplayName: String {
        let base: String
        switch kind {
        case .chatGPTTunnel: base = "ChatGPT Web"
        case .claudeDesktop: base = "Claude Desktop"
        case .claudeCode: base = "Claude Code"
        case .codex: base = "Codex"
        case .geminiCLI: base = "Gemini CLI"
        case .cursor: base = "Cursor"
        case .vsCode: base = "VS Code"
        case .windsurf: base = "Windsurf"
        case .httpMCP: base = (instanceKey == "default" || instanceKey.isEmpty) ? "HTTP MCP" : instanceKey
        case .genericMCP: base = (instanceKey == "default" || instanceKey.isEmpty) ? "Stdio MCP" : instanceKey
        }
        return Self.truncateSingleLine(base, maxLength: 18)
    }

    public static func truncateSingleLine(_ text: String, maxLength: Int = 18) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > maxLength, maxLength >= 4 else { return trimmed }
        return String(trimmed.prefix(maxLength - 1)) + "…"
    }

    public init(kind: ConnectionSourceKind, instanceKey: String = "default") {
        self.kind = kind
        self.instanceKey = Self.sanitizeInstanceKey(instanceKey)
    }

    public static func sanitizeInstanceKey(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "default" }
        let mapped = trimmed.unicodeScalars.map { scalar -> Character in
            if CharacterSet.alphanumerics.contains(scalar) || scalar == "-" || scalar == "_" || scalar == "." {
                return Character(scalar)
            }
            return "-"
        }
        let collapsed = String(mapped).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return collapsed.isEmpty ? "default" : String(collapsed.prefix(96))
    }

    public static func parse(_ raw: String) -> ConnectionID? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("\0") else { return nil }
        if let colon = trimmed.firstIndex(of: ":") {
            let kindRaw = String(trimmed[..<colon])
            let instanceRaw = String(trimmed[trimmed.index(after: colon)...])
            guard let kind = ConnectionSourceKind(rawValue: kindRaw) else { return nil }
            return ConnectionID(kind: kind, instanceKey: instanceRaw)
        }
        if let kind = ConnectionSourceKind(rawValue: trimmed) {
            return ConnectionID(kind: kind, instanceKey: "default")
        }
        return nil
    }

    public static let genericDefault = ConnectionID(kind: .genericMCP, instanceKey: "default")
    public static let httpDefault = ConnectionID(kind: .httpMCP, instanceKey: "default")
    public static let claudeDesktopDefault = ConnectionID(kind: .claudeDesktop, instanceKey: "default")
    public static let claudeCodeDefault = ConnectionID(kind: .claudeCode, instanceKey: "default")
    public static let codexDefault = ConnectionID(kind: .codex, instanceKey: "default")
    public static let geminiDefault = ConnectionID(kind: .geminiCLI, instanceKey: "default")
    public static let cursorDefault = ConnectionID(kind: .cursor, instanceKey: "default")
    public static let vsCodeDefault = ConnectionID(kind: .vsCode, instanceKey: "default")
    public static let windsurfDefault = ConnectionID(kind: .windsurf, instanceKey: "default")

    public static func chatGPT(tunnelID: String) -> ConnectionID {
        let cleaned = tunnelID.trimmingCharacters(in: .whitespacesAndNewlines)
        return ConnectionID(kind: .chatGPTTunnel, instanceKey: cleaned.isEmpty ? "default" : cleaned)
    }

    // MARK: CodingKeyRepresentable

    private struct RawCodingKey: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
    }

    public var codingKey: any CodingKey {
        RawCodingKey(stringValue: rawValue)!
    }

    public init?<T: CodingKey>(codingKey: T) {
        guard let parsed = Self.parse(codingKey.stringValue) else { return nil }
        self = parsed
    }
}

// MARK: - Target Identity

/// Destination execution surface controlled by Sherman St.
public enum TargetKind: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case localMac
    case virtualDisplay
    case agentVM
    case remoteSSH

    public var executionTargetMode: ExecutionTargetMode {
        switch self {
        case .localMac: return .hostMac
        case .virtualDisplay: return .virtualDisplay
        case .agentVM: return .agentVM
        case .remoteSSH: return .remoteSSH
        }
    }

    public var displayName: String {
        switch self {
        case .localMac: return "This Mac"
        case .virtualDisplay: return "Virtual Display"
        case .agentVM: return "Agent VM"
        case .remoteSSH: return "Remote SSH"
        }
    }

    public var sfSymbol: String {
        switch self {
        case .localMac: return "desktopcomputer"
        case .virtualDisplay: return "display.2"
        case .agentVM: return "square.stack.3d.up.fill"
        case .remoteSSH: return "server.rack"
        }
    }

    public var accentColorKey: String {
        switch self {
        case .localMac: return "amber"
        case .virtualDisplay: return "teal"
        case .agentVM: return "cyan"
        case .remoteSSH: return "emerald"
        }
    }
}

/// Unique identifier for a concrete destination (`<kind>:<instanceKey>`).
public struct TargetID: Codable, Equatable, Hashable, Sendable, CodingKeyRepresentable, CustomStringConvertible {
    public let kind: TargetKind
    public let instanceKey: String

    public var executionTargetMode: ExecutionTargetMode {
        kind.executionTargetMode
    }

    public var rawValue: String { "\(kind.rawValue):\(instanceKey)" }
    public var description: String { rawValue }

    public var displayName: String {
        switch kind {
        case .localMac: return "This Mac"
        case .virtualDisplay: return "Virtual Display"
        case .agentVM: return "VM (\(instanceKey))"
        case .remoteSSH: return "SSH (\(instanceKey))"
        }
    }

    public init(kind: TargetKind, instanceKey: String) {
        self.kind = kind
        self.instanceKey = ConnectionID.sanitizeInstanceKey(instanceKey)
    }

    public static let localMac = TargetID(kind: .localMac, instanceKey: "host")
    public static let virtualDisplay = TargetID(kind: .virtualDisplay, instanceKey: "host")

    public static func agentVM(id: String) -> TargetID {
        TargetID(kind: .agentVM, instanceKey: id)
    }

    public static func remoteSSH(id: String) -> TargetID {
        TargetID(kind: .remoteSSH, instanceKey: id)
    }

    public static func parse(_ raw: String) -> TargetID? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("\0") else { return nil }
        if trimmed == "localMac" || trimmed == "host_mac" { return .localMac }
        if trimmed == "virtualDisplay" || trimmed == "virtual_display" { return .virtualDisplay }
        guard let colon = trimmed.firstIndex(of: ":") else { return nil }
        let kindRaw = String(trimmed[..<colon])
        let instanceRaw = String(trimmed[trimmed.index(after: colon)...])
        guard let kind = TargetKind(rawValue: kindRaw) else { return nil }
        if kind == .localMac { return .localMac }
        if kind == .virtualDisplay { return .virtualDisplay }
        return TargetID(kind: kind, instanceKey: instanceRaw)
    }

    // MARK: CodingKeyRepresentable

    private struct RawCodingKey: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
    }

    public var codingKey: any CodingKey {
        RawCodingKey(stringValue: rawValue)!
    }

    public init?<T: CodingKey>(codingKey: T) {
        guard let parsed = Self.parse(codingKey.stringValue) else { return nil }
        self = parsed
    }
}

// MARK: - Profile Scope Identity

/// Canonical `(ConnectionID, TargetID)` pair — the fundamental unit of isolation in Sherman St.
public struct ProfileScopeID: Codable, Equatable, Hashable, Sendable, CodingKeyRepresentable, CustomStringConvertible {
    public let connectionID: ConnectionID
    public let targetID: TargetID

    public init(connectionID: ConnectionID, targetID: TargetID) {
        self.connectionID = connectionID
        self.targetID = targetID
    }

    public var rawValue: String { "\(connectionID.rawValue)|\(targetID.rawValue)" }
    public var description: String { "\(connectionID.rawValue) -> \(targetID.rawValue)" }

    /// Deterministic, filesystem-safe filename stem for per-pair JSON persistence.
    public var storageKey: String {
        let digest = SHA256.hash(data: Data(rawValue.utf8))
        let shortHash = digest.prefix(4).map { String(format: "%02x", $0) }.joined()
        let cPart = Self.safeSlug("\(connectionID.kind.rawValue)-\(connectionID.instanceKey)")
        let tPart = Self.safeSlug("\(targetID.kind.rawValue)-\(targetID.instanceKey)")
        return "\(cPart)__\(tPart)__\(shortHash)"
    }

    public static let defaultScope = ProfileScopeID(connectionID: .genericDefault, targetID: .localMac)

    public static func parse(_ raw: String) -> ProfileScopeID? {
        let parts = raw.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2,
              let conn = ConnectionID.parse(String(parts[0])),
              let target = TargetID.parse(String(parts[1])) else {
            return nil
        }
        return ProfileScopeID(connectionID: conn, targetID: target)
    }

    private static func safeSlug(_ raw: String) -> String {
        let lower = raw.lowercased()
        let scalars = lower.unicodeScalars.map { scalar -> Character in
            if CharacterSet.alphanumerics.contains(scalar) || scalar == "-" || scalar == "_" {
                return Character(scalar)
            }
            return "-"
        }
        let s = String(scalars)
        return String(s.prefix(48))
    }

    // MARK: CodingKeyRepresentable

    private struct RawCodingKey: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
    }

    public var codingKey: any CodingKey {
        RawCodingKey(stringValue: rawValue)!
    }

    public init?<T: CodingKey>(codingKey: T) {
        guard let parsed = Self.parse(codingKey.stringValue) else { return nil }
        self = parsed
    }
}

// MARK: - Connection Target Routing

public enum ConnectionTargetRoutingMode: String, Codable, CaseIterable, Equatable, Sendable {
    case pinned
    case multiTarget

    public var displayName: String {
        switch self {
        case .pinned: return "Pinned (1 Target)"
        case .multiTarget: return "Multi-Target (Switchable)"
        }
    }

    public var protocolLabel: String {
        switch self {
        case .pinned: return "pinned"
        case .multiTarget: return "multi_target"
        }
    }
}

public struct ConnectionRoutingConfig: Codable, Equatable, Sendable {
    public let connectionID: ConnectionID
    public var displayName: String
    public var mode: ConnectionTargetRoutingMode
    public var pinnedTargetID: TargetID
    public var allowedTargetIDs: [TargetID]
    public var activeTargetID: TargetID
    public var enabled: Bool

    public init(
        connectionID: ConnectionID,
        displayName: String? = nil,
        mode: ConnectionTargetRoutingMode = .pinned,
        pinnedTargetID: TargetID = .localMac,
        allowedTargetIDs: [TargetID] = [.localMac],
        activeTargetID: TargetID? = nil,
        enabled: Bool = true
    ) {
        self.connectionID = connectionID
        self.displayName = (displayName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? displayName!
            : connectionID.displayName
        self.mode = mode
        self.pinnedTargetID = pinnedTargetID

        var dedupedAllowed: [TargetID] = []
        for item in allowedTargetIDs where !dedupedAllowed.contains(item) {
            dedupedAllowed.append(item)
        }
        if !dedupedAllowed.contains(pinnedTargetID) {
            dedupedAllowed.insert(pinnedTargetID, at: 0)
        }
        self.allowedTargetIDs = dedupedAllowed

        if mode == .pinned {
            self.activeTargetID = pinnedTargetID
        } else if let activeTargetID, dedupedAllowed.contains(activeTargetID) {
            self.activeTargetID = activeTargetID
        } else {
            self.activeTargetID = dedupedAllowed.first ?? pinnedTargetID
        }
        self.enabled = enabled
    }

    /// Ensures `mode`, `pinnedTargetID`, `allowedTargetIDs`, and `activeTargetID` remain internally consistent.
    public mutating func normalize() {
        var deduped: [TargetID] = []
        for t in allowedTargetIDs where !deduped.contains(t) {
            deduped.append(t)
        }
        if mode == .pinned {
            if !deduped.contains(pinnedTargetID) {
                deduped.insert(pinnedTargetID, at: 0)
            }
            activeTargetID = pinnedTargetID
        } else {
            if !deduped.contains(activeTargetID) {
                activeTargetID = deduped.first ?? pinnedTargetID
            }
            if deduped.isEmpty {
                deduped = [pinnedTargetID]
            }
        }
        allowedTargetIDs = deduped
    }

    /// Enforces `TARGET_SWITCH_FORBIDDEN` (.pinned) and `TARGET_NOT_ALLOWED` (unlisted target).
    public mutating func selectTarget(_ targetID: TargetID) -> Result<TargetID, RemoteTargetErrorCode> {
        guard enabled else {
            return .failure(.permissionDenied)
        }
        guard mode == .multiTarget else {
            return .failure(.targetSwitchForbidden)
        }
        guard allowedTargetIDs.contains(targetID) else {
            return .failure(.targetNotAllowed)
        }
        activeTargetID = targetID
        return .success(targetID)
    }

    public func isTargetAllowed(_ targetID: TargetID) -> Bool {
        guard enabled else { return false }
        if mode == .pinned {
            return targetID == pinnedTargetID
        }
        return allowedTargetIDs.contains(targetID)
    }
}

// MARK: - Per-Pair Isolated Profile

public enum ProfileStarterPreset: String, Codable, CaseIterable, Equatable, Sendable {
    case strictDefault
    case readOnlySafe
    case workspaceTerminal
    case fullSupervisedDesktop

    public var displayName: String {
        switch self {
        case .strictDefault: return "Strict Default (Locked)"
        case .readOnlySafe: return "Read-Only Safe"
        case .workspaceTerminal: return "Workspace & Terminal"
        case .fullSupervisedDesktop: return "Full Supervised Desktop"
        }
    }

    public var summary: String {
        switch self {
        case .strictDefault:
            return "Default-deny: no apps, no extra folders, approval required for everything."
        case .readOnlySafe:
            return "Read-only active project access and screen capture; terminal & GUI input disabled."
        case .workspaceTerminal:
            return "Active project read/write + supervised terminal & bridge transfers; GUI input disabled."
        case .fullSupervisedDesktop:
            return "Active project R/W + supervised terminal, GUI automation, and starter allowed apps."
        }
    }
}

public struct ScopedAppRule: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: String { identifier.lowercased() }
    public let identifier: String
    public let displayName: String
    public var allowed: Bool
    public var windowPlacement: String
    public var hideCompletely: Bool

    public init(
        identifier: String,
        displayName: String,
        allowed: Bool = true,
        windowPlacement: String = "stay_in_place",
        hideCompletely: Bool = false
    ) {
        self.identifier = identifier
        self.displayName = displayName
        self.allowed = allowed
        self.windowPlacement = windowPlacement
        self.hideCompletely = hideCompletely
    }
}

public struct PersistedSensitiveGrant: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let category: SensitiveDataCategory
    public let rootIdentifier: String
    public let pathComponents: [String]
    public let purpose: String
    public let createdAt: Date
    public let expiresAt: Date
    public var revoked: Bool

    public init(
        id: String = UUID().uuidString.lowercased(),
        category: SensitiveDataCategory,
        rootIdentifier: String,
        pathComponents: [String],
        purpose: String,
        createdAt: Date,
        expiresAt: Date,
        revoked: Bool = false
    ) {
        self.id = id
        self.category = category
        self.rootIdentifier = rootIdentifier
        self.pathComponents = pathComponents
        self.purpose = purpose
        self.createdAt = createdAt
        self.expiresAt = expiresAt
        self.revoked = revoked
    }

    public var location: ScopedLocation {
        ScopedLocation(rootIdentifier: rootIdentifier, pathComponents: pathComponents)
    }

    public func toSensitiveDataGrant() -> SensitiveDataGrant {
        SensitiveDataGrant(
            category: category,
            folder: location,
            purpose: purpose,
            createdAt: createdAt,
            expiresAt: expiresAt,
            origin: .localControlPanel,
            revoked: revoked
        )
    }
}

public struct ScopedConnectionTargetProfile: Codable, Equatable, Sendable {
    public let scopeID: ProfileScopeID
    public var presetOrigin: String
    public var updatedAt: Date

    // 1. Applications & Window Placement
    public var appRules: [ScopedAppRule]
    public var allowUnlistedAppLaunch: Bool

    // 2. Projects & Filesystem Scope
    public var activeProjectSlug: String?
    public var allowedProjectSlugs: [String]
    public var readOnlyFolders: [String]
    public var readWriteFolders: [String]
    public var allowedMountedVolumeIDs: [String]

    // 3. Sensitive Data & Deny Lists
    public var sensitiveDataGrants: [PersistedSensitiveGrant]
    public var deniedPathPatterns: [String]
    public var deniedCommandPatterns: [String]
    public var sensitiveAppIdentifiers: [String]

    // 4. Terminal Policy
    public var terminalEnabled: Bool
    public var terminalApprovalRequired: Bool
    public var terminalSessionDuration: Int
    public var terminalCommandBudget: Int
    public var forwardSSHAgentSocket: Bool
    public var loadUserZshStartupFiles: Bool

    // 5. GUI & Screen Capture Policy
    public var screenCaptureEnabled: Bool
    public var guiInputEnabled: Bool
    public var guiApprovalRequired: Bool
    public var guiSessionDuration: Int
    public var guiActionBudget: Int
    public var redactNonAllowlistedAppsInScreenshots: Bool
    public var targetScopedFilesInVM: Bool

    // 6. Bridge Policy
    public var bridgePushEnabled: Bool
    public var bridgePullEnabled: Bool
    public var bridgeMaxTransferBytes: Int

    // 7. Browser & DOM Policy (v1.3 Wave 2, backward-compatible)
    public var allowedBrowserDomains: [String]
    public var deniedBrowserDomains: [String]

    private enum CodingKeys: String, CodingKey {
        case scopeID, presetOrigin, updatedAt
        case appRules, allowUnlistedAppLaunch
        case activeProjectSlug, allowedProjectSlugs, readOnlyFolders, readWriteFolders, allowedMountedVolumeIDs
        case sensitiveDataGrants, deniedPathPatterns, deniedCommandPatterns, sensitiveAppIdentifiers
        case terminalEnabled, terminalApprovalRequired, terminalSessionDuration, terminalCommandBudget
        case forwardSSHAgentSocket, loadUserZshStartupFiles
        case screenCaptureEnabled, guiInputEnabled, guiApprovalRequired, guiSessionDuration, guiActionBudget
        case redactNonAllowlistedAppsInScreenshots, targetScopedFilesInVM
        case bridgePushEnabled, bridgePullEnabled, bridgeMaxTransferBytes
        case allowedBrowserDomains, deniedBrowserDomains
    }

    public init(
        scopeID: ProfileScopeID,
        presetOrigin: String,
        updatedAt: Date = Date(),
        appRules: [ScopedAppRule] = [],
        allowUnlistedAppLaunch: Bool = false,
        activeProjectSlug: String? = nil,
        allowedProjectSlugs: [String] = [],
        readOnlyFolders: [String] = [],
        readWriteFolders: [String] = [],
        allowedMountedVolumeIDs: [String] = [],
        sensitiveDataGrants: [PersistedSensitiveGrant] = [],
        deniedPathPatterns: [String] = [],
        deniedCommandPatterns: [String] = [],
        sensitiveAppIdentifiers: [String] = [],
        terminalEnabled: Bool = false,
        terminalApprovalRequired: Bool = true,
        terminalSessionDuration: Int = 0,
        terminalCommandBudget: Int = 0,
        forwardSSHAgentSocket: Bool = false,
        loadUserZshStartupFiles: Bool = false,
        screenCaptureEnabled: Bool = false,
        guiInputEnabled: Bool = false,
        guiApprovalRequired: Bool = true,
        guiSessionDuration: Int = 0,
        guiActionBudget: Int = 0,
        redactNonAllowlistedAppsInScreenshots: Bool = true,
        targetScopedFilesInVM: Bool = true,
        bridgePushEnabled: Bool = false,
        bridgePullEnabled: Bool = false,
        bridgeMaxTransferBytes: Int = ProjectWorkspaceSecurity.maximumFileBytes,
        allowedBrowserDomains: [String] = [],
        deniedBrowserDomains: [String] = []
    ) {
        self.scopeID = scopeID
        self.presetOrigin = presetOrigin
        self.updatedAt = updatedAt
        self.appRules = appRules
        self.allowUnlistedAppLaunch = allowUnlistedAppLaunch
        self.activeProjectSlug = activeProjectSlug
        self.allowedProjectSlugs = allowedProjectSlugs
        self.readOnlyFolders = readOnlyFolders
        self.readWriteFolders = readWriteFolders
        self.allowedMountedVolumeIDs = allowedMountedVolumeIDs
        self.sensitiveDataGrants = sensitiveDataGrants
        self.deniedPathPatterns = deniedPathPatterns
        self.deniedCommandPatterns = deniedCommandPatterns
        self.sensitiveAppIdentifiers = sensitiveAppIdentifiers
        self.terminalEnabled = terminalEnabled
        self.terminalApprovalRequired = terminalApprovalRequired
        self.terminalSessionDuration = terminalSessionDuration
        self.terminalCommandBudget = terminalCommandBudget
        self.forwardSSHAgentSocket = forwardSSHAgentSocket
        self.loadUserZshStartupFiles = loadUserZshStartupFiles
        self.screenCaptureEnabled = screenCaptureEnabled
        self.guiInputEnabled = guiInputEnabled
        self.guiApprovalRequired = guiApprovalRequired
        self.guiSessionDuration = guiSessionDuration
        self.guiActionBudget = guiActionBudget
        self.redactNonAllowlistedAppsInScreenshots = redactNonAllowlistedAppsInScreenshots
        self.targetScopedFilesInVM = targetScopedFilesInVM
        self.bridgePushEnabled = bridgePushEnabled
        self.bridgePullEnabled = bridgePullEnabled
        self.bridgeMaxTransferBytes = min(max(0, bridgeMaxTransferBytes), ProjectWorkspaceSecurity.maximumFileBytes)
        self.allowedBrowserDomains = allowedBrowserDomains
        self.deniedBrowserDomains = deniedBrowserDomains
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        scopeID = try container.decode(ProfileScopeID.self, forKey: .scopeID)
        presetOrigin = try container.decode(String.self, forKey: .presetOrigin)
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
        appRules = try container.decodeIfPresent([ScopedAppRule].self, forKey: .appRules) ?? []
        allowUnlistedAppLaunch = try container.decodeIfPresent(Bool.self, forKey: .allowUnlistedAppLaunch) ?? false
        activeProjectSlug = try container.decodeIfPresent(String.self, forKey: .activeProjectSlug)
        allowedProjectSlugs = try container.decodeIfPresent([String].self, forKey: .allowedProjectSlugs) ?? []
        readOnlyFolders = try container.decodeIfPresent([String].self, forKey: .readOnlyFolders) ?? []
        readWriteFolders = try container.decodeIfPresent([String].self, forKey: .readWriteFolders) ?? []
        allowedMountedVolumeIDs = try container.decodeIfPresent([String].self, forKey: .allowedMountedVolumeIDs) ?? []
        sensitiveDataGrants = try container.decodeIfPresent([PersistedSensitiveGrant].self, forKey: .sensitiveDataGrants) ?? []
        deniedPathPatterns = try container.decodeIfPresent([String].self, forKey: .deniedPathPatterns) ?? []
        deniedCommandPatterns = try container.decodeIfPresent([String].self, forKey: .deniedCommandPatterns) ?? []
        sensitiveAppIdentifiers = try container.decodeIfPresent([String].self, forKey: .sensitiveAppIdentifiers) ?? []
        terminalEnabled = try container.decodeIfPresent(Bool.self, forKey: .terminalEnabled) ?? false
        terminalApprovalRequired = try container.decodeIfPresent(Bool.self, forKey: .terminalApprovalRequired) ?? true
        terminalSessionDuration = try container.decodeIfPresent(Int.self, forKey: .terminalSessionDuration) ?? 0
        terminalCommandBudget = try container.decodeIfPresent(Int.self, forKey: .terminalCommandBudget) ?? 0
        forwardSSHAgentSocket = try container.decodeIfPresent(Bool.self, forKey: .forwardSSHAgentSocket) ?? false
        loadUserZshStartupFiles = try container.decodeIfPresent(Bool.self, forKey: .loadUserZshStartupFiles) ?? false
        screenCaptureEnabled = try container.decodeIfPresent(Bool.self, forKey: .screenCaptureEnabled) ?? false
        guiInputEnabled = try container.decodeIfPresent(Bool.self, forKey: .guiInputEnabled) ?? false
        guiApprovalRequired = try container.decodeIfPresent(Bool.self, forKey: .guiApprovalRequired) ?? true
        guiSessionDuration = try container.decodeIfPresent(Int.self, forKey: .guiSessionDuration) ?? 0
        guiActionBudget = try container.decodeIfPresent(Int.self, forKey: .guiActionBudget) ?? 0
        redactNonAllowlistedAppsInScreenshots = try container.decodeIfPresent(Bool.self, forKey: .redactNonAllowlistedAppsInScreenshots) ?? true
        targetScopedFilesInVM = try container.decodeIfPresent(Bool.self, forKey: .targetScopedFilesInVM) ?? true
        bridgePushEnabled = try container.decodeIfPresent(Bool.self, forKey: .bridgePushEnabled) ?? false
        bridgePullEnabled = try container.decodeIfPresent(Bool.self, forKey: .bridgePullEnabled) ?? false
        let rawBridgeMax = try container.decodeIfPresent(Int.self, forKey: .bridgeMaxTransferBytes) ?? ProjectWorkspaceSecurity.maximumFileBytes
        bridgeMaxTransferBytes = min(max(0, rawBridgeMax), ProjectWorkspaceSecurity.maximumFileBytes)
        allowedBrowserDomains = try container.decodeIfPresent([String].self, forKey: .allowedBrowserDomains) ?? []
        deniedBrowserDomains = try container.decodeIfPresent([String].self, forKey: .deniedBrowserDomains) ?? []
    }

    // MARK: Factories

    public static func strictDefault(
        for scopeID: ProfileScopeID,
        now: Date = Date()
    ) -> ScopedConnectionTargetProfile {
        ScopedConnectionTargetProfile(
            scopeID: scopeID,
            presetOrigin: ProfileStarterPreset.strictDefault.rawValue,
            updatedAt: now,
            appRules: [],
            allowUnlistedAppLaunch: false,
            activeProjectSlug: nil,
            allowedProjectSlugs: [],
            readOnlyFolders: [],
            readWriteFolders: [],
            allowedMountedVolumeIDs: [],
            sensitiveDataGrants: [],
            deniedPathPatterns: [],
            deniedCommandPatterns: [],
            sensitiveAppIdentifiers: [],
            terminalEnabled: false,
            terminalApprovalRequired: true,
            terminalSessionDuration: SupervisedTerminalSessionDuration.perCommand.rawValue,
            terminalCommandBudget: 0,
            screenCaptureEnabled: false,
            guiInputEnabled: false,
            guiApprovalRequired: true,
            guiSessionDuration: SupervisedGUISessionDuration.perCommand.rawValue,
            guiActionBudget: 0,
            bridgePushEnabled: false,
            bridgePullEnabled: false,
            bridgeMaxTransferBytes: ProjectWorkspaceSecurity.maximumFileBytes
        )
    }

    public static func fromPreset(
        _ preset: ProfileStarterPreset,
        for scopeID: ProfileScopeID,
        defaultProjectSlug: String? = ProjectWorkspaceStore.defaultInboxSlug,
        now: Date = Date()
    ) -> ScopedConnectionTargetProfile {
        switch preset {
        case .strictDefault:
            return .strictDefault(for: scopeID, now: now)

        case .readOnlySafe:
            let slugs = defaultProjectSlug.map { [$0] } ?? []
            return ScopedConnectionTargetProfile(
                scopeID: scopeID,
                presetOrigin: preset.rawValue,
                updatedAt: now,
                appRules: [],
                allowUnlistedAppLaunch: false,
                activeProjectSlug: defaultProjectSlug,
                allowedProjectSlugs: slugs,
                readOnlyFolders: [],
                readWriteFolders: [],
                allowedMountedVolumeIDs: [],
                sensitiveDataGrants: [],
                deniedPathPatterns: [],
                deniedCommandPatterns: [],
                sensitiveAppIdentifiers: [],
                terminalEnabled: false,
                terminalApprovalRequired: true,
                terminalSessionDuration: SupervisedTerminalSessionDuration.perCommand.rawValue,
                terminalCommandBudget: 0,
                screenCaptureEnabled: true,
                guiInputEnabled: false,
                guiApprovalRequired: true,
                guiSessionDuration: SupervisedGUISessionDuration.perCommand.rawValue,
                guiActionBudget: 0,
                bridgePushEnabled: false,
                bridgePullEnabled: false,
                bridgeMaxTransferBytes: ProjectWorkspaceSecurity.maximumFileBytes
            )

        case .workspaceTerminal:
            let slugs = defaultProjectSlug.map { [$0] } ?? []
            return ScopedConnectionTargetProfile(
                scopeID: scopeID,
                presetOrigin: preset.rawValue,
                updatedAt: now,
                appRules: [],
                allowUnlistedAppLaunch: false,
                activeProjectSlug: defaultProjectSlug,
                allowedProjectSlugs: slugs,
                readOnlyFolders: [],
                readWriteFolders: [],
                allowedMountedVolumeIDs: [],
                sensitiveDataGrants: [],
                deniedPathPatterns: [],
                deniedCommandPatterns: [],
                sensitiveAppIdentifiers: [],
                terminalEnabled: true,
                terminalApprovalRequired: true,
                terminalSessionDuration: SupervisedTerminalSessionDuration.tenMinutes.rawValue,
                terminalCommandBudget: SupervisedTerminalCommandBudget.twentyFive.rawValue,
                screenCaptureEnabled: true,
                guiInputEnabled: false,
                guiApprovalRequired: true,
                guiSessionDuration: SupervisedGUISessionDuration.perCommand.rawValue,
                guiActionBudget: 0,
                bridgePushEnabled: true,
                bridgePullEnabled: true,
                bridgeMaxTransferBytes: ProjectWorkspaceSecurity.maximumFileBytes
            )

        case .fullSupervisedDesktop:
            let slugs = defaultProjectSlug.map { [$0] } ?? []
            let starterApps: [ScopedAppRule]
            if scopeID.targetID.kind == .localMac || scopeID.targetID.kind == .virtualDisplay {
                starterApps = [
                    ScopedAppRule(identifier: "com.apple.finder", displayName: "Finder"),
                    ScopedAppRule(identifier: "com.apple.TextEdit", displayName: "TextEdit"),
                    ScopedAppRule(identifier: "com.apple.Preview", displayName: "Preview"),
                    ScopedAppRule(identifier: "com.apple.Terminal", displayName: "Terminal")
                ]
            } else {
                starterApps = []
            }
            return ScopedConnectionTargetProfile(
                scopeID: scopeID,
                presetOrigin: preset.rawValue,
                updatedAt: now,
                appRules: starterApps,
                allowUnlistedAppLaunch: false,
                activeProjectSlug: defaultProjectSlug,
                allowedProjectSlugs: slugs,
                readOnlyFolders: [],
                readWriteFolders: [],
                allowedMountedVolumeIDs: [],
                sensitiveDataGrants: [],
                deniedPathPatterns: [],
                deniedCommandPatterns: [],
                sensitiveAppIdentifiers: [],
                terminalEnabled: true,
                terminalApprovalRequired: true,
                terminalSessionDuration: SupervisedTerminalSessionDuration.tenMinutes.rawValue,
                terminalCommandBudget: SupervisedTerminalCommandBudget.twentyFive.rawValue,
                screenCaptureEnabled: true,
                guiInputEnabled: true,
                guiApprovalRequired: true,
                guiSessionDuration: SupervisedGUISessionDuration.tenMinutes.rawValue,
                guiActionBudget: SupervisedGUIActionBudget.fifteen.rawValue,
                bridgePushEnabled: true,
                bridgePullEnabled: true,
                bridgeMaxTransferBytes: ProjectWorkspaceSecurity.maximumFileBytes
            )
        }
    }

    public static func cloned(
        from source: ScopedConnectionTargetProfile,
        to targetScopeID: ProfileScopeID,
        now: Date = Date()
    ) -> ScopedConnectionTargetProfile {
        let copy = source
        return ScopedConnectionTargetProfile(
            scopeID: targetScopeID,
            presetOrigin: "cloned:\(source.scopeID.storageKey)",
            updatedAt: now,
            appRules: copy.appRules,
            allowUnlistedAppLaunch: copy.allowUnlistedAppLaunch,
            activeProjectSlug: copy.activeProjectSlug,
            allowedProjectSlugs: copy.allowedProjectSlugs,
            readOnlyFolders: copy.readOnlyFolders,
            readWriteFolders: copy.readWriteFolders,
            allowedMountedVolumeIDs: copy.allowedMountedVolumeIDs,
            sensitiveDataGrants: copy.sensitiveDataGrants,
            deniedPathPatterns: copy.deniedPathPatterns,
            deniedCommandPatterns: copy.deniedCommandPatterns,
            sensitiveAppIdentifiers: copy.sensitiveAppIdentifiers,
            terminalEnabled: copy.terminalEnabled,
            terminalApprovalRequired: copy.terminalApprovalRequired,
            terminalSessionDuration: copy.terminalSessionDuration,
            terminalCommandBudget: copy.terminalCommandBudget,
            forwardSSHAgentSocket: copy.forwardSSHAgentSocket,
            loadUserZshStartupFiles: copy.loadUserZshStartupFiles,
            screenCaptureEnabled: copy.screenCaptureEnabled,
            guiInputEnabled: copy.guiInputEnabled,
            guiApprovalRequired: copy.guiApprovalRequired,
            guiSessionDuration: copy.guiSessionDuration,
            guiActionBudget: copy.guiActionBudget,
            redactNonAllowlistedAppsInScreenshots: copy.redactNonAllowlistedAppsInScreenshots,
            targetScopedFilesInVM: copy.targetScopedFilesInVM,
            bridgePushEnabled: copy.bridgePushEnabled,
            bridgePullEnabled: copy.bridgePullEnabled,
            bridgeMaxTransferBytes: copy.bridgeMaxTransferBytes,
            allowedBrowserDomains: copy.allowedBrowserDomains,
            deniedBrowserDomains: copy.deniedBrowserDomains
        )
    }

    // MARK: Evaluation Helpers

    public var isStrictDefaultPosture: Bool {
        appRules.isEmpty &&
        !allowUnlistedAppLaunch &&
        allowedProjectSlugs.isEmpty &&
        readOnlyFolders.isEmpty &&
        readWriteFolders.isEmpty &&
        allowedMountedVolumeIDs.isEmpty &&
        !terminalEnabled &&
        !screenCaptureEnabled &&
        !guiInputEnabled &&
        !bridgePushEnabled &&
        !bridgePullEnabled
    }

    public var postureSummary: String {
        if isStrictDefaultPosture {
            return "Locked · Default-Deny"
        }
        let appCount = appRules.filter(\.allowed).count
        let folderCount = readOnlyFolders.count + readWriteFolders.count + allowedProjectSlugs.count
        var parts: [String] = []
        parts.append("\(appCount) app\(appCount == 1 ? "" : "s")")
        parts.append("\(folderCount) scope\(folderCount == 1 ? "" : "s")")
        if terminalEnabled {
            parts.append("Terminal")
        }
        if guiInputEnabled {
            parts.append("GUI")
        } else if screenCaptureEnabled {
            parts.append("Screen")
        }
        return parts.joined(separator: " · ")
    }

    public func appRule(for identifier: String?, name: String? = nil) -> ScopedAppRule? {
        if let identifier, !identifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let trimmed = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
            if let hit = appRules.first(where: { $0.identifier.caseInsensitiveCompare(trimmed) == .orderedSame }) {
                return hit
            }
        }
        if let name, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            if let hit = appRules.first(where: {
                $0.displayName.caseInsensitiveCompare(trimmed) == .orderedSame ||
                $0.identifier.caseInsensitiveCompare(trimmed) == .orderedSame
            }) {
                return hit
            }
        }
        return nil
    }

    public func isAppAllowed(identifier: String?, name: String? = nil) -> Bool {
        if let rule = appRule(for: identifier, name: name) {
            return rule.allowed
        }
        return allowUnlistedAppLaunch
    }

    public func isProjectAllowed(_ slug: String) -> Bool {
        let trimmed = slug.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if allowedProjectSlugs.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            return true
        }
        if let activeProjectSlug, activeProjectSlug.caseInsensitiveCompare(trimmed) == .orderedSame {
            return true
        }
        return false
    }

    public func isMountedVolumeAllowed(_ volumeID: String) -> Bool {
        allowedMountedVolumeIDs.contains { $0.caseInsensitiveCompare(volumeID) == .orderedSame }
    }

    public func isPathDenied(_ candidatePath: String) -> String? {
        let trimmedCandidate = candidatePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedCandidate.isEmpty else { return nil }
        for rawPattern in deniedPathPatterns {
            let pattern = rawPattern.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !pattern.isEmpty else { continue }
            if Self.matchesWildcardOrPrefix(candidate: trimmedCandidate, pattern: pattern) {
                return pattern
            }
        }
        return nil
    }

    public func isCommandDenied(_ command: String) -> String? {
        let lowered = command.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lowered.isEmpty else { return nil }
        for rawPattern in deniedCommandPatterns {
            let pattern = rawPattern.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !pattern.isEmpty else { continue }
            if pattern.contains("*") {
                if Self.matchesWildcardOrPrefix(candidate: lowered, pattern: pattern) {
                    return rawPattern
                }
            } else if lowered.contains(pattern) {
                return rawPattern
            }
        }
        return nil
    }

    public func isFolderPermitted(folderPath: String, writeAccess: Bool) -> Bool {
        let normalizedCandidate = Self.normalizedFolderString(folderPath)
        guard !normalizedCandidate.isEmpty else { return false }
        let grantedList = writeAccess ? readWriteFolders : (readWriteFolders + readOnlyFolders)
        return grantedList.contains { raw in
            let granted = Self.normalizedFolderString(raw)
            guard !granted.isEmpty else { return false }
            if normalizedCandidate == granted { return true }
            if granted == "/" { return normalizedCandidate.hasPrefix("/") }
            return normalizedCandidate.hasPrefix(granted + "/")
        }
    }

    public func matchingSensitiveGrant(
        for target: ScopedLocation,
        category: SensitiveDataCategory,
        now: Date
    ) -> SensitiveDataGrant? {
        let candidates = sensitiveDataGrants
            .map { $0.toSensitiveDataGrant() }
            .filter { !$0.revoked && $0.folder.contains(target) && now >= $0.createdAt && now < $0.expiresAt }
            .sorted { $0.createdAt > $1.createdAt }
        return candidates.first(where: { $0.category == category }) ?? candidates.first
    }

    private static func normalizedFolderString(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.count > 1 && s.hasSuffix("/") {
            s.removeLast()
        }
        return s
    }

    /// Deterministic `folder:<8-char-sha256>` root identifier for a normalized directory path.
    public static func folderRootID(for path: String) -> String {
        let norm = normalizedFolderString(path)
        let digest = SHA256.hash(data: Data(norm.utf8))
        let hex8 = digest.prefix(4).map { String(format: "%02x", $0) }.joined()
        return "folder:\(hex8)"
    }

    public static func isValidFolderRootID(_ value: String) -> Bool {
        let prefix = "folder:"
        guard value.hasPrefix(prefix) else { return false }
        let suffix = String(value.dropFirst(prefix.count))
        guard suffix.utf8.count == 8 else { return false }
        return suffix.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }
    }

    /// Returns the granted local folder path and writeability for a `folder:<id>` root identifier.
    /// Read/write grants take precedence over read-only grants if both list the same folder.
    public func resolvedFolderGrant(for rootID: String) -> (path: String, writeAccess: Bool)? {
        guard Self.isValidFolderRootID(rootID) else { return nil }
        for raw in readWriteFolders {
            let norm = Self.normalizedFolderString(raw)
            if !norm.isEmpty && Self.folderRootID(for: norm) == rootID {
                return (path: norm, writeAccess: true)
            }
        }
        for raw in readOnlyFolders {
            let norm = Self.normalizedFolderString(raw)
            if !norm.isEmpty && Self.folderRootID(for: norm) == rootID {
                return (path: norm, writeAccess: false)
            }
        }
        return nil
    }

    /// Lists distinct granted external folders (`readWriteFolders` first, then `readOnlyFolders`) with deterministic `folder:<id>` tokens.
    public func authorizedFolderRoots() -> [(rootID: String, path: String, writeAccess: Bool)] {
        var result: [(rootID: String, path: String, writeAccess: Bool)] = []
        var seen = Set<String>()
        for raw in readWriteFolders {
            let norm = Self.normalizedFolderString(raw)
            guard !norm.isEmpty else { continue }
            let id = Self.folderRootID(for: norm)
            if seen.insert(id).inserted {
                result.append((rootID: id, path: norm, writeAccess: true))
            }
        }
        for raw in readOnlyFolders {
            let norm = Self.normalizedFolderString(raw)
            guard !norm.isEmpty else { continue }
            let id = Self.folderRootID(for: norm)
            if seen.insert(id).inserted {
                result.append((rootID: id, path: norm, writeAccess: false))
            }
        }
        return result
    }

    private static func matchesWildcardOrPrefix(candidate: String, pattern: String) -> Bool {
        let candLower = candidate.lowercased()
        let patLower = pattern.lowercased()
        if !patLower.contains("*") {
            let normCand = normalizedFolderString(candLower)
            let normPat = normalizedFolderString(patLower)
            return normCand == normPat ||
                normCand.hasPrefix(normPat + "/") ||
                candLower.contains(patLower)
        }
        let escaped = NSRegularExpression.escapedPattern(for: patLower)
            .replacingOccurrences(of: "\\*", with: ".*")
        return candLower.range(of: "^\(escaped)$", options: .regularExpression) != nil ||
            candLower.range(of: escaped, options: .regularExpression) != nil
    }
}
