import Foundation

// MARK: - Two-Prefix Command Schema (NL-13)
//
// `/` = Actions & Settings (mutate state / configure / run; chainable left-to-right)
// `.` = Views & Navigation (pure UI navigation; never mutates settings)

public enum AssistantCommandPrefixKind: String, Codable, Equatable, Sendable {
    /// `/` — Actions & Settings
    case actionSlash = "/"
    /// `.` — Views & Navigation
    case viewDot = "."
    /// Free-form natural language (Layer 1 NL -> Layer 2 Foundation Models)
    case natural = ""

    public var badgeLabel: String {
        switch self {
        case .actionSlash: return "/ ACTION"
        case .viewDot: return ". VIEW"
        case .natural: return "CHAT"
        }
    }
}

public enum AssistantTargetMode: String, CaseIterable, Codable, Identifiable, Sendable {
    case localMac = "local-mac"
    case virtualDisplay = "virtual-display"
    case agentVM = "agent-vm"
    case ssh = "ssh"
    case windows = "windows"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .localMac: return "Local Mac"
        case .virtualDisplay: return "Virtual Display"
        case .agentVM: return "Agent VM"
        case .ssh: return "Remote SSH"
        case .windows: return "Windows"
        }
    }

    public var executionTargetModeRaw: String {
        switch self {
        case .localMac: return ExecutionTargetMode.hostMac.rawValue
        case .virtualDisplay: return ExecutionTargetMode.virtualDisplay.rawValue
        case .agentVM: return ExecutionTargetMode.agentVM.rawValue
        case .ssh, .windows: return ExecutionTargetMode.remoteSSH.rawValue
        }
    }

    public static func parse(_ raw: String) -> AssistantTargetMode? {
        let norm = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: "-")
            .replacingOccurrences(of: " ", with: "-")
        switch norm {
        case "local-mac", "local", "host", "host-mac", "this-mac", "my-mac", "mac":
            return .localMac
        case "virtual-display", "virtual", "virtual-screen", "extended-display", "virtual-extended-display":
            return .virtualDisplay
        case "agent-vm", "vm", "macos-vm", "linux-vm", "sandbox":
            return .agentVM
        case "ssh", "remote-ssh", "remote", "linux", "pi", "raspberry-pi":
            return .ssh
        case "windows", "win", "win10", "win11", "windows-ssh":
            return .windows
        default:
            return nil
        }
    }
}

public enum AssistantNavigationTarget: String, CaseIterable, Codable, Identifiable, Sendable {
    // Workspace windows / panels
    case terminal = ".terminal"
    case feed = ".feed"
    case telemetry = ".telemetry"
    case files = ".files"
    case approvals = ".approvals"
    case projects = ".projects"
    case connections = ".connections"
    case matrix = ".matrix"
    case assistant = ".assistant"

    // Settings & deep sub-tabs
    case settings = ".settings"
    case settingsBackups = ".settings.backups"
    case settingsAccess = ".settings.access"
    case settingsAllowedApps = ".settings.allowed-apps"
    case settingsShell = ".settings.shell"
    case settingsGUI = ".settings.gui"
    case settingsScreen = ".settings.screen"
    case settingsAssistant = ".settings.assistant"
    case settingsAppearance = ".settings.appearance"
    case settingsAtmosphere = ".settings.atmosphere"
    case settingsShortcuts = ".settings.shortcuts"
    case settingsConnections = ".settings.connections"
    case settingsProfiles = ".settings.profiles"
    case settingsLayouts = ".settings.layouts"
    case settingsUpdates = ".settings.updates"

    // Additional workspace apps & overlays
    case activity = ".activity"
    case security = ".security"
    case docs = ".docs"
    case readiness = ".readiness"
    case mission = ".mission"
    case spotlight = ".spotlight"
    case mini = ".mini"
    case hud = ".hud"

    // Window management (non-policy UI actions)
    case close = ".close"
    case closeAll = ".close-all"
    case minimize = ".minimize"
    case tileLeft = ".tile-left"
    case tileRight = ".tile-right"
    case center = ".center"
    case zoom = ".zoom"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .terminal: return "Structured Terminal"
        case .feed: return "Live Screen Feed"
        case .telemetry: return "Governance & Telemetry"
        case .files: return "Files"
        case .approvals: return "Approvals"
        case .projects: return "Projects & Files"
        case .connections: return "Connections & Tunnel"
        case .matrix: return "Execution Matrix"
        case .assistant: return "Assistant"
        case .settings: return "Settings"
        case .settingsBackups: return "Backup & Transfer"
        case .settingsAccess: return "Access Control"
        case .settingsAllowedApps: return "Allowed Apps"
        case .settingsShell: return "Terminal Supervision"
        case .settingsGUI: return "GUI Supervision"
        case .settingsScreen: return "Screen & Virtual Display"
        case .settingsAssistant: return "Assistant Settings"
        case .settingsAppearance: return "Desktop & Appearance"
        case .settingsAtmosphere: return "Atmosphere"
        case .settingsShortcuts: return "Shortcuts & Mini HUD"
        case .settingsConnections: return "Connections & Tunnel"
        case .settingsProfiles: return "Profiles & Scope"
        case .settingsLayouts: return "Layouts Manager"
        case .settingsUpdates: return "Updates"
        case .activity: return "Activity Log"
        case .security: return "Security Monitor"
        case .docs: return "Documentation Hub"
        case .readiness: return "System Readiness"
        case .mission: return "Mission Control"
        case .spotlight: return "Spotlight Search"
        case .mini: return "Mini Assistant"
        case .hud: return "Mini HUD"
        case .close: return "Close Window"
        case .closeAll: return "Close All Windows"
        case .minimize: return "Minimize Window"
        case .tileLeft: return "Tile Left Half"
        case .tileRight: return "Tile Right Half"
        case .center: return "Center Window"
        case .zoom: return "Zoom / Restore Window"
        }
    }

    public var subtitle: String {
        switch self {
        case .terminal: return "Open live terminal stream window"
        case .feed: return "Open live screen feed viewport"
        case .telemetry: return "Open metrics, telemetry & event log"
        case .files: return "Open project & artifact file browser"
        case .approvals: return "Open pending approval queue"
        case .projects: return "Open projects & runs manager"
        case .connections: return "Open MCP & tunnel connections"
        case .matrix: return "Open live tool call matrix"
        case .assistant: return "Focus Sherman Assistant window"
        case .settings: return "Open Settings"
        case .settingsBackups: return "Settings → Backup & Transfer"
        case .settingsAccess: return "Access Control → Folders & Drives"
        case .settingsAllowedApps: return "Access Control → Allowed Apps"
        case .settingsShell: return "Settings → Terminal Supervision"
        case .settingsGUI: return "Settings → GUI Supervision"
        case .settingsScreen: return "Settings → GUI Supervision (Screen)"
        case .settingsAssistant: return "Settings → Assistant Settings"
        case .settingsAppearance: return "Settings → Desktop & Appearance"
        case .settingsAtmosphere: return "Open Atmosphere backdrop studio"
        case .settingsShortcuts: return "Settings → Mini HUD & Security"
        case .settingsConnections: return "Settings → Connections & Tunnel"
        case .settingsProfiles: return "Access Control → Profile Scope"
        case .settingsLayouts: return "Settings → Layouts Manager"
        case .settingsUpdates: return "Settings → Check for Updates"
        case .activity: return "Open activity audit log window"
        case .security: return "Open security monitor window"
        case .docs: return "Open built-in documentation hub"
        case .readiness: return "Open permissions & readiness check"
        case .mission: return "Toggle Mission Control overview"
        case .spotlight: return "Toggle Sherman Spotlight search"
        case .mini: return "Toggle Mini Assistant overlay"
        case .hud: return "Toggle Mini HUD overlay"
        case .close: return "Close the focused desktop window"
        case .closeAll: return "Close all open desktop windows"
        case .minimize: return "Minimize the focused window to Dock"
        case .tileLeft: return "Snap focused window to left half"
        case .tileRight: return "Snap focused window to right half"
        case .center: return "Center the focused desktop window"
        case .zoom: return "Toggle maximize/restore on focused window"
        }
    }

    public var isStateMutating: Bool { false }
}

public enum AssistantActionCommandName: String, CaseIterable, Codable, Identifiable, Sendable {
    case scope = "/scope"
    case connect = "/connect"
    case reconnect = "/reconnect"
    case disconnect = "/disconnect"
    case target = "/target"
    case shell = "/shell"
    case gui = "/gui"
    case project = "/project"
    case run = "/run"
    case layout = "/layout"
    case mode = "/mode"
    case opacity = "/opacity"
    case atmosphere = "/atmosphere"
    case appearance = "/appearance"
    case clear = "/clear"
    case reset = "/reset"
    case stop = "/stop"
    case status = "/status"
    case help = "/help"

    public var id: String { rawValue }

    public var syntax: String {
        switch self {
        case .scope: return "/scope <connection> -> <target>"
        case .connect: return "/connect <connection> -> <target>"
        case .reconnect: return "/reconnect"
        case .disconnect: return "/disconnect"
        case .target: return "/target <mode>"
        case .shell: return "/shell <on|off> [for <duration>] [limit <count>]"
        case .gui: return "/gui <on|off> [for <duration>] [limit <count>]"
        case .project: return "/project create <name> | use <existing>"
        case .run: return "/run start [optional-name] | export [format]"
        case .layout: return "/layout <preset>"
        case .mode: return "/mode <obsidian|split>"
        case .opacity: return "/opacity <35-100|reset>"
        case .atmosphere: return "/atmosphere <on|off>"
        case .appearance: return "/appearance <system|dark|light>"
        case .clear: return "/clear [chat]"
        case .reset: return "/reset <opacity|layout>"
        case .stop: return "/stop"
        case .status: return "/status"
        case .help: return "/help"
        }
    }

    public var subtitle: String {
        switch self {
        case .scope: return "Set active Connection × Target profile"
        case .connect: return "Activate or bind a connection to a target"
        case .reconnect: return "Reconnect active SSH / remote target"
        case .disconnect: return "Disconnect active SSH / remote target"
        case .target: return "Switch execution target mode"
        case .shell: return "Configure terminal access, duration & budget"
        case .gui: return "Configure GUI supervision, duration & budget"
        case .project: return "Create or switch active project"
        case .run: return "Start or export a supervised run"
        case .layout: return "Apply an Obsidian Desktop layout preset"
        case .mode: return "Switch workspace mode (obsidian or split)"
        case .opacity: return "Set focused window opacity or reset all"
        case .atmosphere: return "Resume or pause background animation"
        case .appearance: return "Switch appearance mode (system, dark, light)"
        case .clear: return "Clear scope/project context (or chat history)"
        case .reset: return "Reset window opacities or desktop layout"
        case .stop: return "Emergency stop / pause supervised execution"
        case .status: return "Show current mode, scope, project & run status"
        case .help: return "List available / and . commands"
        }
    }
}

public enum AssistantActionCommand: Equatable, Sendable {
    case setScope(connectionIDRaw: String, targetIDRaw: String)
    case connect(connectionIDRaw: String, targetIDRaw: String)
    case reconnect
    case disconnect
    case setTargetMode(AssistantTargetMode)
    case configureShell(enabled: Bool, durationSeconds: Int?, commandLimit: Int?)
    case configureGUI(enabled: Bool, durationSeconds: Int?, actionLimit: Int?)
    case createProject(name: String)
    case useProject(name: String)
    case startRun(name: String?)
    case exportRun(format: String?)
    case setLayout(presetKey: String)
    case setWorkspaceMode(String)
    case setOpacity(percent: Int?)
    case setAtmosphere(enabled: Bool)
    case setAppearanceMode(String)
    case clearContext(includeChat: Bool)
    case resetTarget(String)
    case emergencyStop
    case showStatus
    case showHelp
}

public struct AssistantParsedActionStep: Equatable, Sendable, Identifiable {
    public let id: String
    public let rawSegment: String
    public let command: AssistantActionCommand
    public let effectiveConnectionIDRaw: String?
    public let effectiveTargetIDRaw: String?
    public let effectiveProjectName: String?
    public let displaySummary: String
    public let isStateMutating: Bool

    public init(
        id: String,
        rawSegment: String,
        command: AssistantActionCommand,
        effectiveConnectionIDRaw: String?,
        effectiveTargetIDRaw: String?,
        effectiveProjectName: String?,
        displaySummary: String,
        isStateMutating: Bool = true
    ) {
        self.id = id
        self.rawSegment = rawSegment
        self.command = command
        self.effectiveConnectionIDRaw = effectiveConnectionIDRaw
        self.effectiveTargetIDRaw = effectiveTargetIDRaw
        self.effectiveProjectName = effectiveProjectName
        self.displaySummary = displaySummary
        self.isStateMutating = isStateMutating
    }
}

public struct AssistantCommandParseError: Error, Equatable, Sendable {
    public let command: String
    public let missingSlot: String?
    public let message: String
    public let hint: String
    public let expectedValues: [String]

    public init(
        command: String,
        missingSlot: String?,
        message: String,
        hint: String,
        expectedValues: [String] = []
    ) {
        self.command = command
        self.missingSlot = missingSlot
        self.message = message
        self.hint = hint
        self.expectedValues = expectedValues
    }
}

public enum AssistantCommandParseResult: Equatable, Sendable {
    case notACommand
    case navigation(AssistantNavigationTarget)
    case actions(
        steps: [AssistantParsedActionStep],
        carriedConnectionIDRaw: String?,
        carriedTargetIDRaw: String?,
        carriedProjectName: String?
    )
    case error(AssistantCommandParseError)
}

// MARK: - Parser

public enum AssistantCommandParser {
    public static let knownActionKeywords: [String] = AssistantActionCommandName.allCases.map(\.rawValue)
    public static let supportedExportFormats: [String] = ["pdf", "docx", "zip", "html", "markdown", "md", "json"]
    public static let supportedLayoutPresets: [String] = [
        "sherman-default",
        "gui-supervision",
        "assistant-focus",
        "remote-ops",
        "all-in-one",
        "coding",
        "security-audit",
        "run-review"
    ]

    public static func parse(
        _ input: String,
        context: PolicyProposalContext
    ) -> AssistantCommandParseResult {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .notACommand }

        // Pure UI Navigation (`.`)
        if trimmed.hasPrefix(".") {
            let lowered = trimmed.lowercased()
            // Strictly reject chaining `.` with `/` mutating commands so prefixes never mix.
            if lowered.contains(" /") {
                return .error(
                    AssistantCommandParseError(
                        command: trimmed,
                        missingSlot: nil,
                        message: "Cannot mix `.` navigation commands with `/` action commands in the same prompt.",
                        hint: "Use `.` for opening views/settings, or `/` for state-changing actions.",
                        expectedValues: AssistantNavigationTarget.allCases.map(\.rawValue)
                    )
                )
            }
            let firstToken = lowered.split(whereSeparator: { $0.isWhitespace }).first.map(String.init) ?? lowered
            if let target = AssistantNavigationTarget(rawValue: firstToken) {
                return .navigation(target)
            }
            let suggestions = AssistantNavigationTarget.allCases
                .map(\.rawValue)
                .filter { $0.contains(firstToken.dropFirst()) }
            return .error(
                AssistantCommandParseError(
                    command: firstToken,
                    missingSlot: "<view>",
                    message: "Unknown view or settings path '\(firstToken)'.",
                    hint: "Try `.terminal`, `.telemetry`, `.settings.allowed-apps`, or `.settings.backups`.",
                    expectedValues: suggestions.isEmpty ? AssistantNavigationTarget.allCases.map(\.rawValue) : suggestions
                )
            )
        }

        // Action & Settings (`/`) — chainable left-to-right
        guard trimmed.hasPrefix("/") else {
            return .notACommand
        }

        // Guard against stray `.` navigation inside a `/` chain.
        let segments = splitActionSegments(trimmed)
        guard !segments.isEmpty else {
            return .error(
                AssistantCommandParseError(
                    command: "/",
                    missingSlot: "<command>",
                    message: "Enter an action command after `/`.",
                    hint: "Available: \(knownActionKeywords.joined(separator: ", "))",
                    expectedValues: knownActionKeywords
                )
            )
        }

        var carriedConn = context.defaultConnectionIDRaw
        var carriedTarget = context.defaultTargetIDRaw
        var carriedProject: String? = nil
        var parsedSteps: [AssistantParsedActionStep] = []

        for (index, segment) in segments.enumerated() {
            let trimmedSeg = segment.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let firstSpace = trimmedSeg.firstIndex(where: { $0.isWhitespace }) else {
                // Single-token command (no arguments)
                let cmdRaw = trimmedSeg.lowercased()
                switch cmdRaw {
                case "/scope", "/connect":
                    return .error(
                        AssistantCommandParseError(
                            command: cmdRaw,
                            missingSlot: "<connection> -> <target>",
                            message: "'\(cmdRaw)' requires `<connection> -> <target>`.",
                            hint: "Example: \(cmdRaw) ChatGPT -> Local Mac",
                            expectedValues: context.connectionIDs.map { context.connectionDisplayNames[$0] ?? $0 }
                        )
                    )
                case "/target":
                    return .error(
                        AssistantCommandParseError(
                            command: "/target",
                            missingSlot: "<mode>",
                            message: "'/target' requires an execution mode.",
                            hint: "Example: /target virtual-display",
                            expectedValues: AssistantTargetMode.allCases.map(\.rawValue)
                        )
                    )
                case "/shell", "/gui":
                    return .error(
                        AssistantCommandParseError(
                            command: cmdRaw,
                            missingSlot: "<on|off>",
                            message: "'\(cmdRaw)' requires `on` or `off`.",
                            hint: "Example: \(cmdRaw) on for 60m limit 10",
                            expectedValues: ["on", "off"]
                        )
                    )
                case "/project":
                    return .error(
                        AssistantCommandParseError(
                            command: "/project",
                            missingSlot: "create|use <name>",
                            message: "'/project' requires `create <name>` or `use <existing>`.",
                            hint: "Example: /project create my-proj",
                            expectedValues: ["create", "use"]
                        )
                    )
                case "/run":
                    return .error(
                        AssistantCommandParseError(
                            command: "/run",
                            missingSlot: "start|export",
                            message: "'/run' requires `start [name]` or `export [format]`.",
                            hint: "Example: /run start",
                            expectedValues: ["start", "export"]
                        )
                    )
                case "/atmosphere":
                    return .error(
                        AssistantCommandParseError(
                            command: "/atmosphere",
                            missingSlot: "<on|off>",
                            message: "'/atmosphere' requires `on` or `off`.",
                            hint: "Example: /atmosphere on",
                            expectedValues: ["on", "off"]
                        )
                    )
                case "/appearance":
                    return .error(
                        AssistantCommandParseError(
                            command: "/appearance",
                            missingSlot: "<system|dark|light>",
                            message: "'/appearance' requires `system`, `dark`, or `light`.",
                            hint: "Example: /appearance light",
                            expectedValues: ["system", "dark", "light"]
                        )
                    )
                case "/layout":
                    return .error(
                        AssistantCommandParseError(
                            command: "/layout",
                            missingSlot: "<preset>",
                            message: "'/layout' requires a layout preset name.",
                            hint: "Available: \(supportedLayoutPresets.joined(separator: ", "))",
                            expectedValues: supportedLayoutPresets
                        )
                    )
                case "/mode":
                    return .error(
                        AssistantCommandParseError(
                            command: "/mode",
                            missingSlot: "<obsidian|split>",
                            message: "'/mode' requires `obsidian` or `split`.",
                            hint: "Example: /mode split",
                            expectedValues: ["obsidian", "split"]
                        )
                    )
                case "/opacity":
                    return .error(
                        AssistantCommandParseError(
                            command: "/opacity",
                            missingSlot: "<35-100|reset>",
                            message: "'/opacity' requires a percentage (35–100) or `reset`.",
                            hint: "Example: /opacity 90 or /opacity reset",
                            expectedValues: ["100", "90", "80", "65", "50", "reset"]
                        )
                    )
                case "/reset":
                    return .error(
                        AssistantCommandParseError(
                            command: "/reset",
                            missingSlot: "<opacity|layout>",
                            message: "'/reset' requires `opacity` or `layout`.",
                            hint: "Example: /reset opacity or /reset layout",
                            expectedValues: ["opacity", "layout"]
                        )
                    )
                case "/clear":
                    parsedSteps.append(
                        AssistantParsedActionStep(
                            id: "step-\(index)-clear",
                            rawSegment: trimmedSeg,
                            command: .clearContext(includeChat: false),
                            effectiveConnectionIDRaw: nil,
                            effectiveTargetIDRaw: nil,
                            effectiveProjectName: nil,
                            displaySummary: "Clear active scope, project & run context",
                            isStateMutating: false
                        )
                    )
                    carriedConn = nil
                    carriedTarget = nil
                    carriedProject = nil
                    continue
                case "/reconnect":
                    parsedSteps.append(
                        AssistantParsedActionStep(
                            id: "step-\(index)-reconnect",
                            rawSegment: trimmedSeg,
                            command: .reconnect,
                            effectiveConnectionIDRaw: carriedConn,
                            effectiveTargetIDRaw: carriedTarget,
                            effectiveProjectName: carriedProject,
                            displaySummary: "Reconnect active remote target"
                        )
                    )
                    continue
                case "/disconnect":
                    parsedSteps.append(
                        AssistantParsedActionStep(
                            id: "step-\(index)-disconnect",
                            rawSegment: trimmedSeg,
                            command: .disconnect,
                            effectiveConnectionIDRaw: carriedConn,
                            effectiveTargetIDRaw: carriedTarget,
                            effectiveProjectName: carriedProject,
                            displaySummary: "Disconnect active remote target"
                        )
                    )
                    continue
                case "/stop":
                    parsedSteps.append(
                        AssistantParsedActionStep(
                            id: "step-\(index)-stop",
                            rawSegment: trimmedSeg,
                            command: .emergencyStop,
                            effectiveConnectionIDRaw: carriedConn,
                            effectiveTargetIDRaw: carriedTarget,
                            effectiveProjectName: carriedProject,
                            displaySummary: "Emergency stop / pause supervised execution"
                        )
                    )
                    continue
                case "/status":
                    parsedSteps.append(
                        AssistantParsedActionStep(
                            id: "step-\(index)-status",
                            rawSegment: trimmedSeg,
                            command: .showStatus,
                            effectiveConnectionIDRaw: carriedConn,
                            effectiveTargetIDRaw: carriedTarget,
                            effectiveProjectName: carriedProject,
                            displaySummary: "Show current Sherman St status",
                            isStateMutating: false
                        )
                    )
                    continue
                case "/help":
                    parsedSteps.append(
                        AssistantParsedActionStep(
                            id: "step-\(index)-help",
                            rawSegment: trimmedSeg,
                            command: .showHelp,
                            effectiveConnectionIDRaw: carriedConn,
                            effectiveTargetIDRaw: carriedTarget,
                            effectiveProjectName: carriedProject,
                            displaySummary: "Show / and . command cheat sheet",
                            isStateMutating: false
                        )
                    )
                    continue
                default:
                    return .error(
                        AssistantCommandParseError(
                            command: cmdRaw,
                            missingSlot: "<command>",
                            message: "Unknown action command '\(cmdRaw)'.",
                            hint: "Available: \(knownActionKeywords.joined(separator: ", "))",
                            expectedValues: knownActionKeywords
                        )
                    )
                }
            }

            let cmdRaw = String(trimmedSeg[..<firstSpace]).lowercased()
            let argsRaw = trimmedSeg[firstSpace...].trimmingCharacters(in: .whitespacesAndNewlines)

            switch cmdRaw {
            case "/scope", "/connect":
                guard let pair = parseConnectionTargetPair(argsRaw, context: context) else {
                    return .error(
                        AssistantCommandParseError(
                            command: cmdRaw,
                            missingSlot: argsRaw.contains("->") ? "<target>" : "<connection> -> <target>",
                            message: "Could not resolve `<connection> -> <target>` from '\(argsRaw)'.",
                            hint: "Format: \(cmdRaw) ChatGPT -> Local Mac",
                            expectedValues: context.targetIDs.map { context.targetDisplayNames[$0] ?? $0 }
                        )
                    )
                }
                carriedConn = pair.connectionID
                carriedTarget = pair.targetID
                let connLabel = context.connectionDisplayNames[pair.connectionID] ?? pair.connectionID
                let targetLabel = context.targetDisplayNames[pair.targetID] ?? pair.targetID
                let cmd: AssistantActionCommand = (cmdRaw == "/scope")
                    ? .setScope(connectionIDRaw: pair.connectionID, targetIDRaw: pair.targetID)
                    : .connect(connectionIDRaw: pair.connectionID, targetIDRaw: pair.targetID)
                let summary = (cmdRaw == "/scope")
                    ? "Set scope to \(connLabel) → \(targetLabel)"
                    : "Connect \(connLabel) → \(targetLabel)"
                parsedSteps.append(
                    AssistantParsedActionStep(
                        id: "step-\(index)-\(cmdRaw)",
                        rawSegment: trimmedSeg,
                        command: cmd,
                        effectiveConnectionIDRaw: carriedConn,
                        effectiveTargetIDRaw: carriedTarget,
                        effectiveProjectName: carriedProject,
                        displaySummary: summary
                    )
                )

            case "/target":
                guard let mode = AssistantTargetMode.parse(argsRaw) else {
                    return .error(
                        AssistantCommandParseError(
                            command: "/target",
                            missingSlot: "<mode>",
                            message: "Unknown target mode '\(argsRaw)'.",
                            hint: "Use one of: \(AssistantTargetMode.allCases.map(\.rawValue).joined(separator: ", "))",
                            expectedValues: AssistantTargetMode.allCases.map(\.rawValue)
                        )
                    )
                }
                parsedSteps.append(
                    AssistantParsedActionStep(
                        id: "step-\(index)-target",
                        rawSegment: trimmedSeg,
                        command: .setTargetMode(mode),
                        effectiveConnectionIDRaw: carriedConn,
                        effectiveTargetIDRaw: carriedTarget,
                        effectiveProjectName: carriedProject,
                        displaySummary: "Switch target mode to \(mode.displayName)"
                    )
                )

            case "/shell", "/gui":
                let isShell = (cmdRaw == "/shell")
                switch parseToggleWithOptions(command: cmdRaw, argsRaw: argsRaw) {
                case .success(let parsed):
                    let cmd: AssistantActionCommand = isShell
                        ? .configureShell(
                            enabled: parsed.enabled,
                            durationSeconds: parsed.durationSeconds,
                            commandLimit: parsed.limit
                        )
                        : .configureGUI(
                            enabled: parsed.enabled,
                            durationSeconds: parsed.durationSeconds,
                            actionLimit: parsed.limit
                        )
                    var parts: [String] = [isShell ? "Terminal \(parsed.enabled ? "On" : "Off")" : "GUI \(parsed.enabled ? "On" : "Off")"]
                    if let d = parsed.durationSeconds {
                        parts.append("for \(formatDurationLabel(d))")
                    }
                    if let l = parsed.limit {
                        parts.append("limit \(l)")
                    }
                    let scopePrefix: String
                    if let c = carriedConn, let t = carriedTarget {
                        let cl = context.connectionDisplayNames[c] ?? c
                        let tl = context.targetDisplayNames[t] ?? t
                        scopePrefix = "\(cl) → \(tl): "
                    } else {
                        scopePrefix = ""
                    }
                    parsedSteps.append(
                        AssistantParsedActionStep(
                            id: "step-\(index)-\(cmdRaw)",
                            rawSegment: trimmedSeg,
                            command: cmd,
                            effectiveConnectionIDRaw: carriedConn,
                            effectiveTargetIDRaw: carriedTarget,
                            effectiveProjectName: carriedProject,
                            displaySummary: scopePrefix + parts.joined(separator: " ")
                        )
                    )
                case .failure(let err):
                    return .error(err)
                }

            case "/project":
                let tokens = argsRaw.split(whereSeparator: { $0.isWhitespace })
                guard let subRaw = tokens.first?.lowercased() else {
                    return .error(
                        AssistantCommandParseError(
                            command: "/project",
                            missingSlot: "create|use <name>",
                            message: "'/project' requires `create <name>` or `use <existing>`.",
                            hint: "Example: /project use test",
                            expectedValues: ["create", "use"]
                        )
                    )
                }
                let name = argsRaw.dropFirst(subRaw.count).trimmingCharacters(in: .whitespacesAndNewlines)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                guard !name.isEmpty else {
                    return .error(
                        AssistantCommandParseError(
                            command: "/project \(subRaw)",
                            missingSlot: subRaw == "create" ? "<name>" : "<existing>",
                            message: "'/project \(subRaw)' requires a project name.",
                            hint: "Example: /project \(subRaw) my-project"
                        )
                    )
                }
                if subRaw == "create" {
                    carriedProject = name
                    parsedSteps.append(
                        AssistantParsedActionStep(
                            id: "step-\(index)-project-create",
                            rawSegment: trimmedSeg,
                            command: .createProject(name: name),
                            effectiveConnectionIDRaw: carriedConn,
                            effectiveTargetIDRaw: carriedTarget,
                            effectiveProjectName: carriedProject,
                            displaySummary: "Create project '\(name)'"
                        )
                    )
                } else if subRaw == "use" || subRaw == "select" || subRaw == "open" {
                    carriedProject = name
                    parsedSteps.append(
                        AssistantParsedActionStep(
                            id: "step-\(index)-project-use",
                            rawSegment: trimmedSeg,
                            command: .useProject(name: name),
                            effectiveConnectionIDRaw: carriedConn,
                            effectiveTargetIDRaw: carriedTarget,
                            effectiveProjectName: carriedProject,
                            displaySummary: "Use project '\(name)'"
                        )
                    )
                } else {
                    return .error(
                        AssistantCommandParseError(
                            command: "/project",
                            missingSlot: "create|use",
                            message: "Unknown '/project' subcommand '\(subRaw)'.",
                            hint: "Use `/project create <name>` or `/project use <existing>`.",
                            expectedValues: ["create", "use"]
                        )
                    )
                }

            case "/run":
                let tokens = argsRaw.split(whereSeparator: { $0.isWhitespace })
                guard let subRaw = tokens.first?.lowercased() else {
                    return .error(
                        AssistantCommandParseError(
                            command: "/run",
                            missingSlot: "start|export",
                            message: "'/run' requires `start [optional-name]` or `export [format]`.",
                            hint: "Example: /run start",
                            expectedValues: ["start", "export"]
                        )
                    )
                }
                let rest = argsRaw.dropFirst(subRaw.count).trimmingCharacters(in: .whitespacesAndNewlines)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                if subRaw == "start" || subRaw == "new" {
                    let optionalName = rest.isEmpty ? nil : rest
                    let projectSuffix = carriedProject.map { " in '\($0)'" } ?? ""
                    parsedSteps.append(
                        AssistantParsedActionStep(
                            id: "step-\(index)-run-start",
                            rawSegment: trimmedSeg,
                            command: .startRun(name: optionalName),
                            effectiveConnectionIDRaw: carriedConn,
                            effectiveTargetIDRaw: carriedTarget,
                            effectiveProjectName: carriedProject,
                            displaySummary: optionalName.map { "Start run '\($0)'\(projectSuffix)" } ?? "Start new run\(projectSuffix)"
                        )
                    )
                } else if subRaw == "export" {
                    let formatRaw = rest.isEmpty ? nil : rest.lowercased()
                    if let f = formatRaw, !supportedExportFormats.contains(f) {
                        return .error(
                            AssistantCommandParseError(
                                command: "/run export",
                                missingSlot: "<format>",
                                message: "Unknown export format '\(f)'.",
                                hint: "Supported formats: \(supportedExportFormats.joined(separator: ", "))",
                                expectedValues: supportedExportFormats
                            )
                        )
                    }
                    let label = formatRaw?.uppercased() ?? "PDF"
                    parsedSteps.append(
                        AssistantParsedActionStep(
                            id: "step-\(index)-run-export",
                            rawSegment: trimmedSeg,
                            command: .exportRun(format: formatRaw),
                            effectiveConnectionIDRaw: carriedConn,
                            effectiveTargetIDRaw: carriedTarget,
                            effectiveProjectName: carriedProject,
                            displaySummary: "Export run (\(label))"
                        )
                    )
                } else {
                    return .error(
                        AssistantCommandParseError(
                            command: "/run",
                            missingSlot: "start|export",
                            message: "Unknown '/run' subcommand '\(subRaw)'.",
                            hint: "Use `/run start [name]` or `/run export [format]`.",
                            expectedValues: ["start", "export"]
                        )
                    )
                }

            case "/atmosphere":
                guard let enabled = parseOnOff(argsRaw) else {
                    return .error(
                        AssistantCommandParseError(
                            command: "/atmosphere",
                            missingSlot: "<on|off>",
                            message: "Expected `on` or `off` for '/atmosphere', got '\(argsRaw)'.",
                            hint: "Example: /atmosphere on or /atmosphere off",
                            expectedValues: ["on", "off"]
                        )
                    )
                }
                parsedSteps.append(
                    AssistantParsedActionStep(
                        id: "step-\(index)-atmosphere",
                        rawSegment: trimmedSeg,
                        command: .setAtmosphere(enabled: enabled),
                        effectiveConnectionIDRaw: carriedConn,
                        effectiveTargetIDRaw: carriedTarget,
                        effectiveProjectName: carriedProject,
                        displaySummary: enabled ? "Resume Atmosphere animation" : "Pause Atmosphere animation"
                    )
                )

            case "/appearance":
                let modeRaw = argsRaw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard ["system", "dark", "light"].contains(modeRaw) else {
                    return .error(
                        AssistantCommandParseError(
                            command: "/appearance",
                            missingSlot: "<system|dark|light>",
                            message: "Unknown appearance mode '\(argsRaw)'.",
                            hint: "Expected one of: system, dark, light.",
                            expectedValues: ["system", "dark", "light"]
                        )
                    )
                }
                parsedSteps.append(
                    AssistantParsedActionStep(
                        id: "step-\(index)-appearance",
                        rawSegment: trimmedSeg,
                        command: .setAppearanceMode(modeRaw),
                        effectiveConnectionIDRaw: carriedConn,
                        effectiveTargetIDRaw: carriedTarget,
                        effectiveProjectName: carriedProject,
                        displaySummary: "Set appearance mode to \(modeRaw.capitalized)"
                    )
                )

            case "/layout":
                let norm = argsRaw.trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
                    .replacingOccurrences(of: "_", with: "-")
                    .replacingOccurrences(of: " ", with: "-")
                let resolved: String? = {
                    switch norm {
                    case "sherman-default", "default", "sherman": return "sherman-default"
                    case "gui-supervision", "gui", "supervision": return "gui-supervision"
                    case "assistant-focus", "assistant": return "assistant-focus"
                    case "remote-ops", "remote", "ssh": return "remote-ops"
                    case "all-in-one", "all-in-one-command", "command", "all": return "all-in-one"
                    case "coding", "code": return "coding"
                    case "security-audit", "security", "audit": return "security-audit"
                    case "run-review", "review", "run": return "run-review"
                    default: return nil
                    }
                }()
                guard let presetKey = resolved else {
                    return .error(
                        AssistantCommandParseError(
                            command: "/layout",
                            missingSlot: "<preset>",
                            message: "Unknown layout preset '\(argsRaw)'.",
                            hint: "Available: \(supportedLayoutPresets.joined(separator: ", "))",
                            expectedValues: supportedLayoutPresets
                        )
                    )
                }
                parsedSteps.append(
                    AssistantParsedActionStep(
                        id: "step-\(index)-layout",
                        rawSegment: trimmedSeg,
                        command: .setLayout(presetKey: presetKey),
                        effectiveConnectionIDRaw: carriedConn,
                        effectiveTargetIDRaw: carriedTarget,
                        effectiveProjectName: carriedProject,
                        displaySummary: "Switch layout to \(presetKey)"
                    )
                )

            case "/mode":
                let norm = argsRaw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let resolved: String? = {
                    switch norm {
                    case "obsidian", "obsidian-desktop", "desktop": return "obsidian"
                    case "split", "classic", "classic-split": return "split"
                    default: return nil
                    }
                }()
                guard let modeKey = resolved else {
                    return .error(
                        AssistantCommandParseError(
                            command: "/mode",
                            missingSlot: "<obsidian|split>",
                            message: "Unknown workspace mode '\(argsRaw)'.",
                            hint: "Expected: obsidian or split.",
                            expectedValues: ["obsidian", "split"]
                        )
                    )
                }
                parsedSteps.append(
                    AssistantParsedActionStep(
                        id: "step-\(index)-mode",
                        rawSegment: trimmedSeg,
                        command: .setWorkspaceMode(modeKey),
                        effectiveConnectionIDRaw: carriedConn,
                        effectiveTargetIDRaw: carriedTarget,
                        effectiveProjectName: carriedProject,
                        displaySummary: modeKey == "split" ? "Switch to Classic Split" : "Switch to Obsidian Desktop"
                    )
                )

            case "/opacity":
                let norm = argsRaw.trimmingCharacters(in: .whitespacesAndNewlines)
                    .replacingOccurrences(of: "%", with: "")
                    .lowercased()
                if norm == "reset" || norm == "default" {
                    parsedSteps.append(
                        AssistantParsedActionStep(
                            id: "step-\(index)-opacity-reset",
                            rawSegment: trimmedSeg,
                            command: .setOpacity(percent: nil),
                            effectiveConnectionIDRaw: carriedConn,
                            effectiveTargetIDRaw: carriedTarget,
                            effectiveProjectName: carriedProject,
                            displaySummary: "Reset all window opacities to default"
                        )
                    )
                } else if let pct = Int(norm), pct >= 35 && pct <= 100 {
                    parsedSteps.append(
                        AssistantParsedActionStep(
                            id: "step-\(index)-opacity",
                            rawSegment: trimmedSeg,
                            command: .setOpacity(percent: pct),
                            effectiveConnectionIDRaw: carriedConn,
                            effectiveTargetIDRaw: carriedTarget,
                            effectiveProjectName: carriedProject,
                            displaySummary: "Set focused window opacity to \(pct)%"
                        )
                    )
                } else {
                    return .error(
                        AssistantCommandParseError(
                            command: "/opacity",
                            missingSlot: "<35-100|reset>",
                            message: "Expected a percentage between 35 and 100, or `reset`.",
                            hint: "Example: /opacity 85 or /opacity reset",
                            expectedValues: ["100", "90", "80", "65", "50", "reset"]
                        )
                    )
                }

            case "/reset":
                let norm = argsRaw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard norm == "opacity" || norm == "opacities" || norm == "layout" || norm == "windows" else {
                    return .error(
                        AssistantCommandParseError(
                            command: "/reset",
                            missingSlot: "<opacity|layout>",
                            message: "Unknown reset target '\(argsRaw)'.",
                            hint: "Expected: opacity or layout.",
                            expectedValues: ["opacity", "layout"]
                        )
                    )
                }
                let canonical = (norm == "opacity" || norm == "opacities") ? "opacity" : "layout"
                parsedSteps.append(
                    AssistantParsedActionStep(
                        id: "step-\(index)-reset",
                        rawSegment: trimmedSeg,
                        command: .resetTarget(canonical),
                        effectiveConnectionIDRaw: carriedConn,
                        effectiveTargetIDRaw: carriedTarget,
                        effectiveProjectName: carriedProject,
                        displaySummary: canonical == "opacity" ? "Reset all window opacities" : "Reset desktop layout to default"
                    )
                )

            case "/clear":
                let norm = argsRaw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let includeChat = (norm == "chat" || norm == "all" || norm == "history" || norm == "messages")
                parsedSteps.append(
                    AssistantParsedActionStep(
                        id: "step-\(index)-clear",
                        rawSegment: trimmedSeg,
                        command: .clearContext(includeChat: includeChat),
                        effectiveConnectionIDRaw: nil,
                        effectiveTargetIDRaw: nil,
                        effectiveProjectName: nil,
                        displaySummary: includeChat ? "Clear conversation & active context" : "Clear active scope, project & run context",
                        isStateMutating: false
                    )
                )
                carriedConn = nil
                carriedTarget = nil
                carriedProject = nil

            default:
                return .error(
                    AssistantCommandParseError(
                        command: cmdRaw,
                        missingSlot: "<command>",
                        message: "Unknown action command '\(cmdRaw)'.",
                        hint: "Available: \(knownActionKeywords.joined(separator: ", "))",
                        expectedValues: knownActionKeywords
                    )
                )
            }
        }

        return .actions(
            steps: parsedSteps,
            carriedConnectionIDRaw: carriedConn,
            carriedTargetIDRaw: carriedTarget,
            carriedProjectName: carriedProject
        )
    }

    // MARK: - Helpers

    /// Splits a chained `/` command string only at whitespace followed by a `/<known-command>` token,
    /// keeping slashes inside arguments/paths intact.
    public static func splitActionSegments(_ input: String) -> [String] {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/") else { return [] }
        let knownSet = Set(knownActionKeywords)
        let tokens = trimmed.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !tokens.isEmpty else { return [] }

        var segments: [String] = []
        var current: [String] = []

        for tok in tokens {
            let lower = tok.lowercased()
            if !current.isEmpty && (knownSet.contains(lower) || (tok.hasPrefix("/") && lower.count > 1 && lower.dropFirst().allSatisfy { $0.isLetter || $0 == "-" })) {
                segments.append(current.joined(separator: " "))
                current = [tok]
            } else {
                current.append(tok)
            }
        }
        if !current.isEmpty {
            segments.append(current.joined(separator: " "))
        }
        return segments
    }

    public static func parseDurationSeconds(_ raw: String) -> Int? {
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if clean == "0" || clean == "per-action" || clean == "per-command" || clean == "once" {
            return 0
        }
        let pattern = #"^(\d+)\s*(s|sec|secs|second|seconds|m|min|mins|minute|minutes|h|hr|hrs|hour|hours|d|day|days)?$"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: clean, range: NSRange(clean.startIndex..., in: clean)),
              let numRange = Range(match.range(at: 1), in: clean),
              let num = Int(clean[numRange]) else {
            return nil
        }
        let unit: String
        if match.numberOfRanges > 2, let uRange = Range(match.range(at: 2), in: clean) {
            unit = String(clean[uRange])
        } else {
            unit = "m"
        }
        switch unit {
        case "s", "sec", "secs", "second", "seconds": return num
        case "m", "min", "mins", "minute", "minutes": return num * 60
        case "h", "hr", "hrs", "hour", "hours": return num * 3600
        case "d", "day", "days": return num * 86_400
        default: return nil
        }
    }

    public static func formatDurationLabel(_ seconds: Int) -> String {
        if seconds == 0 { return "per-action" }
        if seconds % 86_400 == 0 { return "\(seconds / 86_400)d" }
        if seconds % 3600 == 0 { return "\(seconds / 3600)h" }
        if seconds % 60 == 0 { return "\(seconds / 60)m" }
        return "\(seconds)s"
    }

    private struct ParsedToggleOptions {
        let enabled: Bool
        let durationSeconds: Int?
        let limit: Int?
    }

    private static func parseToggleWithOptions(
        command: String,
        argsRaw: String
    ) -> Result<ParsedToggleOptions, AssistantCommandParseError> {
        let tokens = argsRaw.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard let first = tokens.first, let enabled = parseOnOff(first) else {
            return .failure(
                AssistantCommandParseError(
                    command: command,
                    missingSlot: "<on|off>",
                    message: "Expected `on` or `off` for '\(command)'.",
                    hint: "Example: \(command) on for 60m limit 10",
                    expectedValues: ["on", "off"]
                )
            )
        }
        // When disabling access, never require or expect duration/budget arguments.
        if !enabled {
            return .success(ParsedToggleOptions(enabled: false, durationSeconds: nil, limit: nil))
        }
        var durationSeconds: Int? = nil
        var limit: Int? = nil
        var i = 1
        while i < tokens.count {
            let key = tokens[i].lowercased()
            if key == "for" {
                guard i + 1 < tokens.count else {
                    return .failure(
                        AssistantCommandParseError(
                            command: command,
                            missingSlot: "<duration>",
                            message: "Missing duration after `for`.",
                            hint: "Examples: 15m, 30m, 60m, 2h, 1d",
                            expectedValues: ["15m", "30m", "60m", "2h", "1d"]
                        )
                    )
                }
                let rawDur = tokens[i + 1]
                // Support two-token durations like "2 hours"
                var consumed = 2
                var durSecs = parseDurationSeconds(rawDur)
                if durSecs == nil && i + 2 < tokens.count {
                    durSecs = parseDurationSeconds(rawDur + tokens[i + 2])
                    if durSecs != nil { consumed = 3 }
                }
                guard let resolved = durSecs else {
                    return .failure(
                        AssistantCommandParseError(
                            command: command,
                            missingSlot: "<duration>",
                            message: "Invalid duration '\(rawDur)'.",
                            hint: "Use forms like 15m, 60m, 2h, 1d, or per-action.",
                            expectedValues: ["15m", "30m", "60m", "2h", "1d"]
                        )
                    )
                }
                durationSeconds = resolved
                i += consumed
            } else if key == "limit" || key == "max" || key == "budget" {
                guard i + 1 < tokens.count, let count = Int(tokens[i + 1]), count >= 0 else {
                    return .failure(
                        AssistantCommandParseError(
                            command: command,
                            missingSlot: "<count>",
                            message: "Expected a non-negative integer after `\(key)`.",
                            hint: "Examples: 10, 20, 50, 0 (unlimited)",
                            expectedValues: ["10", "20", "50", "100", "0"]
                        )
                    )
                }
                limit = count
                i += 2
            } else {
                // Allow bare duration / error clearly
                if let d = parseDurationSeconds(key), durationSeconds == nil {
                    durationSeconds = d
                    i += 1
                } else {
                    return .failure(
                        AssistantCommandParseError(
                            command: command,
                            missingSlot: "for <duration> | limit <count>",
                            message: "Unexpected argument '\(tokens[i])' in '\(command)'.",
                            hint: "Syntax: \(command) <on|off> [for <duration>] [limit <count>]",
                            expectedValues: ["for", "limit"]
                        )
                    )
                }
            }
        }
        return .success(ParsedToggleOptions(enabled: enabled, durationSeconds: durationSeconds, limit: limit))
    }

    static func parseOnOff(_ raw: String) -> Bool? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "on", "enable", "enabled", "true", "start", "resume", "allow", "yes":
            return true
        case "off", "disable", "disabled", "false", "stop", "pause", "deny", "no":
            return false
        default:
            return nil
        }
    }

    static func resolveConnectionByLabel(_ raw: String, context: PolicyProposalContext) -> String? {
        let needle = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return nil }
        let snapshotConns = Set(context.profileSnapshots.map(\.connectionIDRaw))
        let realChatGPT = context.connectionIDs
            .filter { $0.hasPrefix("chatGPTTunnel:") && $0 != "chatGPTTunnel:default" }
            .sorted { (snapshotConns.contains($0) ? 0 : 1, $0) < (snapshotConns.contains($1) ? 0 : 1, $1) }
            .first

        // Exact raw / display name matches first
        for rawID in context.connectionIDs {
            if rawID == "chatGPTTunnel:default", realChatGPT != nil { continue }
            if rawID.lowercased() == needle { return rawID }
            if let display = context.connectionDisplayNames[rawID]?.lowercased(), display == needle { return rawID }
            if let parsed = ConnectionID.parse(rawID) {
                if parsed.shortDisplayName.lowercased() == needle || parsed.kind.displayName.lowercased() == needle {
                    return rawID
                }
            }
        }
        // Fuzzy alias fallback
        if ["chatgpt", "chatgpt web", "gpt", "openai tunnel"].contains(needle) {
            return realChatGPT ?? context.connectionIDs.first { $0.hasPrefix("chatGPTTunnel:") }
        }
        if needle == "claude" || needle == "claude desktop" {
            return context.connectionIDs.first { $0.hasPrefix("claudeDesktop:") }
                ?? context.connectionIDs.first { $0.hasPrefix("claudeCode:") }
        }
        for rawID in context.connectionIDs {
            if rawID == "chatGPTTunnel:default", realChatGPT != nil { continue }
            let display = (context.connectionDisplayNames[rawID] ?? rawID).lowercased()
            if display.contains(needle) { return rawID }
        }
        return nil
    }

    static func resolveTargetByLabel(_ raw: String, context: PolicyProposalContext) -> String? {
        let needle = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return nil }

        for rawID in context.targetIDs {
            if rawID.lowercased() == needle { return rawID }
            if let display = context.targetDisplayNames[rawID]?.lowercased(), display == needle { return rawID }
            for alias in context.targetAliases[rawID] ?? [] where alias.lowercased() == needle {
                return rawID
            }
        }
        if ["local mac", "local", "this mac", "my mac", "host mac", "local-mac"].contains(needle) {
            return context.targetIDs.first { $0 == TargetID.localMac.rawValue }
        }
        if ["virtual display", "virtual screen", "virtual-display", "extended display"].contains(needle) {
            return context.targetIDs.first { $0 == TargetID.virtualDisplay.rawValue }
        }
        for rawID in context.targetIDs {
            let display = (context.targetDisplayNames[rawID] ?? rawID).lowercased()
            if display.contains(needle) { return rawID }
            if (context.targetAliases[rawID] ?? []).contains(where: { $0.lowercased().contains(needle) }) {
                return rawID
            }
        }
        return nil
    }

    private static func parseConnectionTargetPair(
        _ argsRaw: String,
        context: PolicyProposalContext
    ) -> (connectionID: String, targetID: String)? {
        let normalized = argsRaw.replacingOccurrences(of: "→", with: "->")
        let parts = normalized.components(separatedBy: "->")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard parts.count == 2 else { return nil }
        guard let connID = resolveConnectionByLabel(parts[0], context: context),
              let targetID = resolveTargetByLabel(parts[1], context: context) else {
            return nil
        }
        return (connID, targetID)
    }
}

// MARK: - Live Autocomplete & Schema State Engine

public struct AssistantCommandSuggestion: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let subtitle: String
    public let insertText: String
    public let badge: String
    public let isFinalStep: Bool

    public init(
        id: String,
        title: String,
        subtitle: String,
        insertText: String,
        badge: String,
        isFinalStep: Bool = false
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.insertText = insertText
        self.badge = badge
        self.isFinalStep = isFinalStep
    }
}

public struct AssistantAutocompleteState: Equatable, Sendable {
    public let prefixKind: AssistantCommandPrefixKind
    public let activeCommandName: String?
    public let nextSlot: String?
    public let selectedConnectionIDRaw: String?
    public let suggestions: [AssistantCommandSuggestion]

    public var isPopupVisible: Bool {
        prefixKind != .natural && !suggestions.isEmpty
    }

    public static let natural = AssistantAutocompleteState(
        prefixKind: .natural,
        activeCommandName: nil,
        nextSlot: nil,
        selectedConnectionIDRaw: nil,
        suggestions: []
    )
}

public enum AssistantCommandAutocomplete {
    public static func inspect(
        input: String,
        context: PolicyProposalContext,
        projectNames: [String] = []
    ) -> AssistantAutocompleteState {
        let trimmedLeading = input.trimmingCharacters(in: .whitespaces)
        guard !trimmedLeading.isEmpty else {
            return .natural
        }

        // `.` View / Navigation mode
        if trimmedLeading.hasPrefix(".") {
            let filter = trimmedLeading.lowercased()
            let matching = AssistantNavigationTarget.allCases.filter { target in
                filter == "."
                    || target.rawValue.lowercased().contains(filter)
                    || target.displayName.lowercased().contains(filter.dropFirst())
            }
            let items = matching.map { target in
                AssistantCommandSuggestion(
                    id: "dot-\(target.rawValue)",
                    title: target.rawValue,
                    subtitle: target.subtitle,
                    insertText: target.rawValue,
                    badge: "VIEW",
                    isFinalStep: true
                )
            }
            return AssistantAutocompleteState(
                prefixKind: .viewDot,
                activeCommandName: matching.count == 1 ? matching[0].rawValue : nil,
                nextSlot: items.isEmpty ? nil : "<view>",
                selectedConnectionIDRaw: nil,
                suggestions: items
            )
        }

        // `/` Action mode (supports chained segments left-to-right)
        guard trimmedLeading.hasPrefix("/") else {
            return .natural
        }

        let endsWithSpace = input.hasSuffix(" ")
        let segments = AssistantCommandParser.splitActionSegments(trimmedLeading)
        guard let lastSegment = segments.last else {
            return commandRootState(filter: "/")
        }

        // Prefix text before the active segment so accepting a suggestion preserves earlier chained commands.
        let prefixSegments = Array(segments.dropLast())
        let chainPrefix = prefixSegments.isEmpty ? "" : prefixSegments.joined(separator: " ") + " "

        let tokens = lastSegment.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard let firstToken = tokens.first else {
            return commandRootState(filter: "/")
        }
        let cmdLower = firstToken.lowercased()
        let isKnownCmd = AssistantActionCommandName(rawValue: cmdLower) != nil

        // Choosing command name itself
        if !isKnownCmd || (tokens.count == 1 && !endsWithSpace) {
            return commandRootState(filter: cmdLower, chainPrefix: chainPrefix)
        }

        let argsPortion = lastSegment.dropFirst(firstToken.count).trimmingCharacters(in: .whitespaces)
        let effectiveArgs = endsWithSpace ? argsPortion + " " : argsPortion

        switch cmdLower {
        case "/scope", "/connect":
            let normalized = effectiveArgs.replacingOccurrences(of: "→", with: "->")
            if !normalized.contains("->") {
                let connFilter = normalized.trimmingCharacters(in: .whitespaces).lowercased()
                let conns = uniqueConnectionChoices(context: context)
                let filtered = conns.filter { connFilter.isEmpty || $0.label.lowercased().contains(connFilter) || $0.id.lowercased().contains(connFilter) }
                let items = filtered.map { c in
                    AssistantCommandSuggestion(
                        id: "conn-\(c.id)",
                        title: c.label,
                        subtitle: "Select target next",
                        insertText: "\(chainPrefix)\(cmdLower) \(c.label) -> ",
                        badge: "CONNECTION",
                        isFinalStep: false
                    )
                }
                return AssistantAutocompleteState(
                    prefixKind: .actionSlash,
                    activeCommandName: cmdLower,
                    nextSlot: "<connection>",
                    selectedConnectionIDRaw: nil,
                    suggestions: items
                )
            } else {
                let parts = normalized.components(separatedBy: "->")
                let connText = parts[0].trimmingCharacters(in: .whitespaces)
                let targetFilter = (parts.count > 1 ? parts[1] : "").trimmingCharacters(in: .whitespaces).lowercased()
                let resolvedConnID = AssistantCommandParser.resolveConnectionByLabel(connText, context: context)
                let validTargets = filteredTargets(for: resolvedConnID, context: context)
                let filtered = validTargets.filter {
                    targetFilter.isEmpty || $0.label.lowercased().contains(targetFilter) || $0.id.lowercased().contains(targetFilter)
                }
                let items = filtered.map { t in
                    AssistantCommandSuggestion(
                        id: "target-\(t.id)",
                        title: t.label,
                        subtitle: t.id,
                        insertText: "\(chainPrefix)\(cmdLower) \(connText) -> \(t.label) ",
                        badge: "TARGET",
                        isFinalStep: true
                    )
                }
                return AssistantAutocompleteState(
                    prefixKind: .actionSlash,
                    activeCommandName: cmdLower,
                    nextSlot: "<target>",
                    selectedConnectionIDRaw: resolvedConnID,
                    suggestions: items
                )
            }

        case "/target":
            let filter = effectiveArgs.trimmingCharacters(in: .whitespaces).lowercased()
            let items = AssistantTargetMode.allCases
                .filter { filter.isEmpty || $0.rawValue.contains(filter) || $0.displayName.lowercased().contains(filter) }
                .map { mode in
                    AssistantCommandSuggestion(
                        id: "mode-\(mode.rawValue)",
                        title: mode.rawValue,
                        subtitle: mode.displayName,
                        insertText: "\(chainPrefix)/target \(mode.rawValue) ",
                        badge: "MODE",
                        isFinalStep: true
                    )
                }
            return AssistantAutocompleteState(
                prefixKind: .actionSlash,
                activeCommandName: "/target",
                nextSlot: "<mode>",
                selectedConnectionIDRaw: nil,
                suggestions: items
            )

        case "/atmosphere":
            let filter = effectiveArgs.trimmingCharacters(in: .whitespaces).lowercased()
            let items = ["on", "off"].filter { filter.isEmpty || $0.hasPrefix(filter) }.map { val in
                AssistantCommandSuggestion(
                    id: "atmo-\(val)",
                    title: val,
                    subtitle: val == "on" ? "Resume background animation" : "Pause background animation",
                    insertText: "\(chainPrefix)/atmosphere \(val)",
                    badge: "STATE",
                    isFinalStep: true
                )
            }
            return AssistantAutocompleteState(
                prefixKind: .actionSlash,
                activeCommandName: "/atmosphere",
                nextSlot: "<on|off>",
                selectedConnectionIDRaw: nil,
                suggestions: items
            )

        case "/appearance":
            let filter = effectiveArgs.trimmingCharacters(in: .whitespaces).lowercased()
            let modes = [
                ("system", "Follow macOS System appearance"),
                ("dark", "Obsidian Dark appearance"),
                ("light", "Crisp Slate Light appearance")
            ]
            let items = modes.filter { filter.isEmpty || $0.0.hasPrefix(filter) }.map { mode, desc in
                AssistantCommandSuggestion(
                    id: "appmode-\(mode)",
                    title: mode,
                    subtitle: desc,
                    insertText: "\(chainPrefix)/appearance \(mode)",
                    badge: "MODE",
                    isFinalStep: true
                )
            }
            return AssistantAutocompleteState(
                prefixKind: .actionSlash,
                activeCommandName: "/appearance",
                nextSlot: "<system|dark|light>",
                selectedConnectionIDRaw: nil,
                suggestions: items
            )

        case "/layout":
            let filter = effectiveArgs.trimmingCharacters(in: .whitespaces).lowercased()
            let presets: [(String, String)] = [
                ("sherman-default", "Balanced 3-column default desktop"),
                ("gui-supervision", "Matrix, Live Feed, Terminal & Telemetry"),
                ("assistant-focus", "Live Feed & Terminal beside Assistant"),
                ("remote-ops", "Live Feed & Terminal with Telemetry"),
                ("all-in-one", "Matrix, Feed, Terminal & Assistant"),
                ("coding", "Matrix, Projects & Files, and Terminal"),
                ("security-audit", "Security, Approvals, Activity & Access"),
                ("run-review", "Projects with Run Replay & Inspector")
            ]
            let items = presets.filter { filter.isEmpty || $0.0.contains(filter) || $0.1.lowercased().contains(filter) }.map { key, desc in
                AssistantCommandSuggestion(
                    id: "layout-\(key)",
                    title: key,
                    subtitle: desc,
                    insertText: "\(chainPrefix)/layout \(key)",
                    badge: "PRESET",
                    isFinalStep: true
                )
            }
            return AssistantAutocompleteState(
                prefixKind: .actionSlash,
                activeCommandName: "/layout",
                nextSlot: "<preset>",
                selectedConnectionIDRaw: nil,
                suggestions: items
            )

        case "/mode":
            let filter = effectiveArgs.trimmingCharacters(in: .whitespaces).lowercased()
            let modes: [(String, String)] = [
                ("obsidian", "Floating window Obsidian Desktop"),
                ("split", "Classic side-by-side Split workspace")
            ]
            let items = modes.filter { filter.isEmpty || $0.0.hasPrefix(filter) }.map { key, desc in
                AssistantCommandSuggestion(
                    id: "wsmode-\(key)",
                    title: key,
                    subtitle: desc,
                    insertText: "\(chainPrefix)/mode \(key)",
                    badge: "MODE",
                    isFinalStep: true
                )
            }
            return AssistantAutocompleteState(
                prefixKind: .actionSlash,
                activeCommandName: "/mode",
                nextSlot: "<obsidian|split>",
                selectedConnectionIDRaw: nil,
                suggestions: items
            )

        case "/opacity":
            let filter = effectiveArgs.trimmingCharacters(in: .whitespaces).lowercased()
            let vals: [(String, String)] = [
                ("100", "Solid 100% opacity"),
                ("90", "Crisp 90% opacity"),
                ("80", "Translucent 80% opacity"),
                ("65", "Glass 65% opacity"),
                ("50", "Sheer 50% opacity"),
                ("reset", "Reset all windows to default opacity")
            ]
            let items = vals.filter { filter.isEmpty || $0.0.hasPrefix(filter) }.map { key, desc in
                AssistantCommandSuggestion(
                    id: "opacity-\(key)",
                    title: key,
                    subtitle: desc,
                    insertText: "\(chainPrefix)/opacity \(key)",
                    badge: "OPACITY",
                    isFinalStep: true
                )
            }
            return AssistantAutocompleteState(
                prefixKind: .actionSlash,
                activeCommandName: "/opacity",
                nextSlot: "<35-100|reset>",
                selectedConnectionIDRaw: nil,
                suggestions: items
            )

        case "/reset":
            let filter = effectiveArgs.trimmingCharacters(in: .whitespaces).lowercased()
            let targets: [(String, String)] = [
                ("opacity", "Reset all window opacities to default"),
                ("layout", "Reset desktop layout to Sherman Default")
            ]
            let items = targets.filter { filter.isEmpty || $0.0.hasPrefix(filter) }.map { key, desc in
                AssistantCommandSuggestion(
                    id: "reset-\(key)",
                    title: key,
                    subtitle: desc,
                    insertText: "\(chainPrefix)/reset \(key)",
                    badge: "RESET",
                    isFinalStep: true
                )
            }
            return AssistantAutocompleteState(
                prefixKind: .actionSlash,
                activeCommandName: "/reset",
                nextSlot: "<opacity|layout>",
                selectedConnectionIDRaw: nil,
                suggestions: items
            )

        case "/clear":
            let filter = effectiveArgs.trimmingCharacters(in: .whitespaces).lowercased()
            let choices: [(String, String)] = [
                ("", "Clear active scope, project & run context"),
                ("chat", "Clear conversation history and active context")
            ]
            let items = choices.filter { filter.isEmpty || $0.0.hasPrefix(filter) }.map { key, desc in
                AssistantCommandSuggestion(
                    id: "clear-\(key.isEmpty ? "context" : key)",
                    title: key.isEmpty ? "(context)" : key,
                    subtitle: desc,
                    insertText: key.isEmpty ? "\(chainPrefix)/clear" : "\(chainPrefix)/clear \(key)",
                    badge: "CLEAR",
                    isFinalStep: true
                )
            }
            return AssistantAutocompleteState(
                prefixKind: .actionSlash,
                activeCommandName: "/clear",
                nextSlot: "[chat]",
                selectedConnectionIDRaw: nil,
                suggestions: items
            )

        case "/reconnect", "/disconnect", "/stop", "/status", "/help":
            return AssistantAutocompleteState(
                prefixKind: .actionSlash,
                activeCommandName: cmdLower,
                nextSlot: nil,
                selectedConnectionIDRaw: nil,
                suggestions: []
            )

        case "/shell", "/gui":
            let argTokens = effectiveArgs.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            if argTokens.isEmpty || (argTokens.count == 1 && !endsWithSpace && !["on", "off"].contains(argTokens[0].lowercased())) {
                let filter = argTokens.first?.lowercased() ?? ""
                let items = ["on", "off"].filter { filter.isEmpty || $0.hasPrefix(filter) }.map { val in
                    let isOff = (val == "off")
                    return AssistantCommandSuggestion(
                        id: "toggle-\(val)",
                        title: val,
                        subtitle: val == "on" ? "Enable \(cmdLower == "/shell" ? "terminal" : "GUI") access" : "Disable \(cmdLower == "/shell" ? "terminal" : "GUI") access",
                        insertText: isOff ? "\(chainPrefix)\(cmdLower) \(val)" : "\(chainPrefix)\(cmdLower) \(val) ",
                        badge: "STATE",
                        isFinalStep: isOff
                    )
                }
                return AssistantAutocompleteState(
                    prefixKind: .actionSlash,
                    activeCommandName: cmdLower,
                    nextSlot: "<on|off>",
                    selectedConnectionIDRaw: nil,
                    suggestions: items
                )
            }
            if let firstArg = argTokens.first, let enabled = AssistantCommandParser.parseOnOff(firstArg), !enabled {
                return AssistantAutocompleteState(
                    prefixKind: .actionSlash,
                    activeCommandName: cmdLower,
                    nextSlot: nil,
                    selectedConnectionIDRaw: nil,
                    suggestions: []
                )
            }
            let lastTok = endsWithSpace ? argTokens.last?.lowercased() : (argTokens.count >= 2 ? argTokens[argTokens.count - 2].lowercased() : nil)
            if lastTok == "for" {
                let items = ["15m", "30m", "60m", "2h", "1d", "per-action"].map { dur in
                    AssistantCommandSuggestion(
                        id: "dur-\(dur)",
                        title: dur,
                        subtitle: "Session duration",
                        insertText: endsWithSpace
                            ? "\(chainPrefix)\(lastSegment.trimmingCharacters(in: .whitespaces)) \(dur) "
                            : "\(chainPrefix)\(dropLastToken(lastSegment)) \(dur) ",
                        badge: "DURATION",
                        isFinalStep: false
                    )
                }
                return AssistantAutocompleteState(
                    prefixKind: .actionSlash,
                    activeCommandName: cmdLower,
                    nextSlot: "<duration>",
                    selectedConnectionIDRaw: nil,
                    suggestions: items
                )
            }
            if lastTok == "limit" || lastTok == "max" || lastTok == "budget" {
                let items = ["5", "10", "20", "50", "100", "0"].map { cnt in
                    AssistantCommandSuggestion(
                        id: "lim-\(cnt)",
                        title: cnt,
                        subtitle: cnt == "0" ? "Unlimited per session" : "Max per session",
                        insertText: endsWithSpace
                            ? "\(chainPrefix)\(lastSegment.trimmingCharacters(in: .whitespaces)) \(cnt) "
                            : "\(chainPrefix)\(dropLastToken(lastSegment)) \(cnt) ",
                        badge: "LIMIT",
                        isFinalStep: true
                    )
                }
                return AssistantAutocompleteState(
                    prefixKind: .actionSlash,
                    activeCommandName: cmdLower,
                    nextSlot: "<limit>",
                    selectedConnectionIDRaw: nil,
                    suggestions: items
                )
            }
            let base = lastSegment.trimmingCharacters(in: .whitespaces)
            var nextOpts: [AssistantCommandSuggestion] = []
            if !argTokens.contains(where: { $0.lowercased() == "for" }) {
                nextOpts.append(
                    AssistantCommandSuggestion(
                        id: "opt-for",
                        title: "for <duration>",
                        subtitle: "Set session duration (30m, 60m, 2h, 1d)",
                        insertText: "\(chainPrefix)\(base) for ",
                        badge: "OPTION",
                        isFinalStep: false
                    )
                )
            }
            if !argTokens.contains(where: { $0.lowercased() == "limit" }) {
                nextOpts.append(
                    AssistantCommandSuggestion(
                        id: "opt-limit",
                        title: "limit <count>",
                        subtitle: "Set session command/action budget",
                        insertText: "\(chainPrefix)\(base) limit ",
                        badge: "OPTION",
                        isFinalStep: false
                    )
                )
            }
            return AssistantAutocompleteState(
                prefixKind: .actionSlash,
                activeCommandName: cmdLower,
                nextSlot: nextOpts.isEmpty ? nil : "[for <duration>] [limit <count>]",
                selectedConnectionIDRaw: nil,
                suggestions: nextOpts
            )

        case "/project":
            let argTokens = effectiveArgs.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            if argTokens.isEmpty || (argTokens.count == 1 && !endsWithSpace) {
                let filter = argTokens.first?.lowercased() ?? ""
                let items = [
                    ("create", "Create a new project"),
                    ("use", "Switch to an existing project")
                ].filter { filter.isEmpty || $0.0.hasPrefix(filter) }.map { sub, desc in
                    AssistantCommandSuggestion(
                        id: "proj-\(sub)",
                        title: sub,
                        subtitle: desc,
                        insertText: "\(chainPrefix)/project \(sub) ",
                        badge: "SUBCMD",
                        isFinalStep: false
                    )
                }
                return AssistantAutocompleteState(
                    prefixKind: .actionSlash,
                    activeCommandName: "/project",
                    nextSlot: "<create|use>",
                    selectedConnectionIDRaw: nil,
                    suggestions: items
                )
            }
            let sub = argTokens[0].lowercased()
            if sub == "use" {
                let filter = argTokens.count > 1 ? argTokens.dropFirst().joined(separator: " ").lowercased() : ""
                let items = projectNames
                    .filter { filter.isEmpty || $0.lowercased().contains(filter) }
                    .map { name in
                        AssistantCommandSuggestion(
                            id: "proj-name-\(name)",
                            title: name,
                            subtitle: "Existing project",
                            insertText: "\(chainPrefix)/project use \(name) ",
                            badge: "PROJECT",
                            isFinalStep: true
                        )
                    }
                return AssistantAutocompleteState(
                    prefixKind: .actionSlash,
                    activeCommandName: "/project use",
                    nextSlot: "<existing>",
                    selectedConnectionIDRaw: nil,
                    suggestions: items
                )
            }
            return AssistantAutocompleteState(
                prefixKind: .actionSlash,
                activeCommandName: "/project create",
                nextSlot: "<name>",
                selectedConnectionIDRaw: nil,
                suggestions: []
            )

        case "/run":
            let argTokens = effectiveArgs.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            if argTokens.isEmpty || (argTokens.count == 1 && !endsWithSpace) {
                let filter = argTokens.first?.lowercased() ?? ""
                let items = [
                    ("start", "Start a new run (optional name)"),
                    ("export", "Export the active/selected run")
                ].filter { filter.isEmpty || $0.0.hasPrefix(filter) }.map { sub, desc in
                    AssistantCommandSuggestion(
                        id: "run-\(sub)",
                        title: sub,
                        subtitle: desc,
                        insertText: "\(chainPrefix)/run \(sub) ",
                        badge: "SUBCMD",
                        isFinalStep: sub == "start"
                    )
                }
                return AssistantAutocompleteState(
                    prefixKind: .actionSlash,
                    activeCommandName: "/run",
                    nextSlot: "<start|export>",
                    selectedConnectionIDRaw: nil,
                    suggestions: items
                )
            }
            let sub = argTokens[0].lowercased()
            if sub == "export" {
                let filter = argTokens.count > 1 ? argTokens[1].lowercased() : ""
                let items = AssistantCommandParser.supportedExportFormats
                    .filter { filter.isEmpty || $0.hasPrefix(filter) }
                    .map { fmt in
                        AssistantCommandSuggestion(
                            id: "fmt-\(fmt)",
                            title: fmt,
                            subtitle: "Export format",
                            insertText: "\(chainPrefix)/run export \(fmt)",
                            badge: "FORMAT",
                            isFinalStep: true
                        )
                    }
                return AssistantAutocompleteState(
                    prefixKind: .actionSlash,
                    activeCommandName: "/run export",
                    nextSlot: "<format>",
                    selectedConnectionIDRaw: nil,
                    suggestions: items
                )
            }
            return AssistantAutocompleteState(
                prefixKind: .actionSlash,
                activeCommandName: "/run start",
                nextSlot: "[optional-name]",
                selectedConnectionIDRaw: nil,
                suggestions: []
            )

        default:
            return commandRootState(filter: cmdLower, chainPrefix: chainPrefix)
        }
    }

    private static func commandRootState(filter: String, chainPrefix: String = "") -> AssistantAutocompleteState {
        let items = AssistantActionCommandName.allCases
            .filter { filter == "/" || $0.rawValue.contains(filter) || $0.subtitle.lowercased().contains(filter.dropFirst()) }
            .map { cmd in
                AssistantCommandSuggestion(
                    id: "cmd-\(cmd.rawValue)",
                    title: cmd.rawValue,
                    subtitle: cmd.subtitle,
                    insertText: "\(chainPrefix)\(cmd.rawValue) ",
                    badge: "ACTION",
                    isFinalStep: false
                )
            }
        return AssistantAutocompleteState(
            prefixKind: .actionSlash,
            activeCommandName: nil,
            nextSlot: "<command>",
            selectedConnectionIDRaw: nil,
            suggestions: items
        )
    }

    private static func dropLastToken(_ segment: String) -> String {
        let parts = segment.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard parts.count > 1 else { return segment }
        return parts.dropLast().joined(separator: " ")
    }

    private static func uniqueConnectionChoices(context: PolicyProposalContext) -> [(id: String, label: String)] {
        let snapshotConns = Set(context.profileSnapshots.map(\.connectionIDRaw))
        let hasRealChatGPT = context.connectionIDs.contains { $0.hasPrefix("chatGPTTunnel:") && $0 != "chatGPTTunnel:default" }
        var seenLabels = Set<String>()
        var result: [(id: String, label: String)] = []
        let sortedIDs = context.connectionIDs.sorted {
            (snapshotConns.contains($0) ? 0 : 1, $0) < (snapshotConns.contains($1) ? 0 : 1, $1)
        }
        for rawID in sortedIDs {
            if rawID == "chatGPTTunnel:default" && hasRealChatGPT { continue }
            let label = context.connectionDisplayNames[rawID]
                ?? ConnectionID.parse(rawID)?.shortDisplayName
                ?? rawID
            if seenLabels.insert(label.lowercased()).inserted {
                result.append((rawID, label))
            }
        }
        return result
    }

    private static func filteredTargets(
        for connectionIDRaw: String?,
        context: PolicyProposalContext
    ) -> [(id: String, label: String)] {
        // Prefer targets already paired with the connection first, while keeping all valid targets selectable.
        let pairedTargets: Set<String>
        if let connID = connectionIDRaw {
            pairedTargets = Set(context.profileSnapshots.filter { $0.connectionIDRaw == connID }.map(\.targetIDRaw))
        } else {
            pairedTargets = []
        }
        return context.targetIDs
            .sorted { lhs, rhs in
                let lp = pairedTargets.contains(lhs) ? 0 : 1
                let rp = pairedTargets.contains(rhs) ? 0 : 1
                if lp != rp { return lp < rp }
                return lhs < rhs
            }
            .map { rawID in
                let label = context.targetDisplayNames[rawID]
                    ?? TargetID.parse(rawID)?.displayName
                    ?? rawID
                return (rawID, label)
            }
    }
}
