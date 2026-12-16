import AppKit
import Foundation
import ShermanStCore

/// Host-side AI client detector and 1-click config connector.
///
/// Never executes shell commands as an LLM tool: writes only into deterministic
/// client configuration paths in the user's home directory, always creates a
/// `.shermanst.bak` backup of an existing config file, preserves all unrelated
/// entries/comments, and fails closed on malformed JSON without corrupting files.
@MainActor
final class AIClientAutoConnectorService: ObservableObject {
    struct ClientStatusRecord: Equatable, Identifiable {
        let client: SupportedAIClient
        let isInstalledOnHost: Bool
        let configFileExists: Bool
        let configState: AIClientConfigState
        let configFileURL: URL?

        var id: String { client.rawValue }
    }

    @Published private(set) var records: [ClientStatusRecord] = []
    @Published private(set) var lastActionMessage: String?
    @Published private(set) var lastActionIsError: Bool = false
    @Published private(set) var recentConnectHintClient: SupportedAIClient?
    @Published private(set) var recentCopiedBadgeID: String?

    private weak var connectionManager: ControlPlaneConnectionManager?
    private let activityLog: LocalActivityLog
    private let homeDirectoryURL: URL
    private let checkHostApps: Bool
    private let binaryPathOverride: String?
    private var copyFeedbackTask: Task<Void, Never>?

    init(
        connectionManager: ControlPlaneConnectionManager,
        activityLog: LocalActivityLog,
        homeDirectoryOverride: URL? = nil,
        binaryPathOverride: String? = nil
    ) {
        self.connectionManager = connectionManager
        self.activityLog = activityLog
        self.homeDirectoryURL = (homeDirectoryOverride ?? FileManager.default.homeDirectoryForCurrentUser).standardizedFileURL
        self.checkHostApps = (homeDirectoryOverride == nil)
        self.binaryPathOverride = binaryPathOverride
        scanStatuses()
    }

    var resolvedBinaryPath: String {
        binaryPathOverride ?? ControlPlaneConnectionManager.resolvedMCPServerBinaryPath
    }

    func configFileURL(for client: SupportedAIClient) -> URL? {
        guard let rel = client.configRelativePathFromHome else { return nil }
        return homeDirectoryURL.appendingPathComponent(rel, isDirectory: false)
    }

    func scanStatuses() {
        let binaryPath = resolvedBinaryPath
        let fm = FileManager.default
        var updated: [ClientStatusRecord] = []

        for client in SupportedAIClient.allCases {
            let fileURL = configFileURL(for: client)
            let fileExists = fileURL.map { fm.fileExists(atPath: $0.path) } ?? false
            let existingData = fileURL.flatMap { try? Data(contentsOf: $0) }
            let state = AIClientConfigMerger.isConfigured(
                existingData: existingData,
                client: client,
                expectedBinaryPath: binaryPath
            )
            let detected = detectInstalled(client: client, configExists: fileExists, fm: fm)
            updated.append(
                ClientStatusRecord(
                    client: client,
                    isInstalledOnHost: detected,
                    configFileExists: fileExists,
                    configState: state,
                    configFileURL: fileURL
                )
            )
        }
        records = updated
    }

    func record(for client: SupportedAIClient) -> ClientStatusRecord? {
        records.first(where: { $0.client == client })
    }

    @discardableResult
    func connect(client: SupportedAIClient) -> Bool {
        guard client.supportsAutoConfig, let targetURL = configFileURL(for: client) else {
            return false
        }
        let binaryPath = resolvedBinaryPath
        let fm = FileManager.default

        if let connectionManager, !connectionManager.isLocalMCPListening {
            connectionManager.startLocalMCP()
        }

        do {
            let parentDir = targetURL.deletingLastPathComponent()
            try fm.createDirectory(at: parentDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])

            let existingData: Data?
            if fm.fileExists(atPath: targetURL.path) {
                existingData = try Data(contentsOf: targetURL)
                let backupURL = URL(fileURLWithPath: targetURL.path + ".shermanst.bak")
                if fm.fileExists(atPath: backupURL.path) {
                    try fm.removeItem(at: backupURL)
                }
                try fm.copyItem(at: targetURL, to: backupURL)
            } else {
                existingData = nil
            }

            let outputData: Data
            switch client.configFormat {
            case .json:
                outputData = try AIClientConfigMerger.mergeJSONConfig(
                    existingData: existingData,
                    client: client,
                    serverBinaryPath: binaryPath
                )
            case .toml:
                let existingText = existingData.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                let mergedText = AIClientConfigMerger.mergeCodexTOML(
                    existingText: existingText,
                    serverBinaryPath: binaryPath
                )
                outputData = Data(mergedText.utf8)
            case .snippet, .tunnel:
                return false
            }

            try outputData.write(to: targetURL, options: .atomic)
            if checkHostApps {
                connectionManager?.autoStartLocalMCPOnLaunch = true
            }
            lastActionIsError = false
            lastActionMessage = client.postConnectHint
            recentConnectHintClient = client
            scanStatuses()
            activityLog.record(
                transport: .localUI,
                operation: "ai_client.connect",
                targetSummary: client.displayName,
                outcome: .succeeded,
                detail: "Configured \(targetURL.lastPathComponent) for Sherman St Local MCP."
            )
            return true
        } catch {
            lastActionIsError = true
            lastActionMessage = "Could not update \(targetURL.lastPathComponent): \(error.localizedDescription)"
            activityLog.record(
                transport: .localUI,
                operation: "ai_client.connect",
                targetSummary: client.displayName,
                outcome: .failed,
                detail: error.localizedDescription
            )
            return false
        }
    }

    @discardableResult
    func disconnect(client: SupportedAIClient) -> Bool {
        guard client.supportsAutoConfig, let targetURL = configFileURL(for: client) else {
            return false
        }
        let fm = FileManager.default
        guard fm.fileExists(atPath: targetURL.path) else {
            scanStatuses()
            return true
        }

        do {
            let existingData = try Data(contentsOf: targetURL)
            let outputData: Data
            switch client.configFormat {
            case .json:
                outputData = try AIClientConfigMerger.removeFromJSONConfig(
                    existingData: existingData,
                    client: client
                )
            case .toml:
                let existingText = String(data: existingData, encoding: .utf8) ?? ""
                let cleanedText = AIClientConfigMerger.removeFromCodexTOML(existingText: existingText)
                outputData = Data(cleanedText.utf8)
            case .snippet, .tunnel:
                return false
            }

            try outputData.write(to: targetURL, options: .atomic)
            lastActionIsError = false
            lastActionMessage = "Removed sherman-st from \(client.displayName) config."
            if recentConnectHintClient == client {
                recentConnectHintClient = nil
            }
            scanStatuses()
            activityLog.record(
                transport: .localUI,
                operation: "ai_client.disconnect",
                targetSummary: client.displayName,
                outcome: .succeeded,
                detail: "Removed sherman-st entry from \(targetURL.lastPathComponent)."
            )
            return true
        } catch {
            lastActionIsError = true
            lastActionMessage = "Could not remove sherman-st from \(targetURL.lastPathComponent): \(error.localizedDescription)"
            activityLog.record(
                transport: .localUI,
                operation: "ai_client.disconnect",
                targetSummary: client.displayName,
                outcome: .failed,
                detail: error.localizedDescription
            )
            return false
        }
    }

    func copySnippet(for client: SupportedAIClient) {
        let text: String
        if client == .genericMCP, let connectionManager, connectionManager.isHTTPMCPListening {
            text = connectionManager.httpMCPClientConfigJSON
        } else {
            text = AIClientConfigMerger.stdioConfigSnippet(for: client, serverBinaryPath: resolvedBinaryPath)
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        triggerCopiedBadge("snippet:\(client.rawValue)")
        lastActionIsError = false
        lastActionMessage = "Copied \(client.displayName) MCP config snippet to clipboard."
    }

    func copyCLICommand(for client: SupportedAIClient) {
        guard let cmd = client.cliCommand(serverBinaryPath: resolvedBinaryPath) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(cmd, forType: .string)
        triggerCopiedBadge("cli:\(client.rawValue)")
        lastActionIsError = false
        lastActionMessage = "Copied CLI setup command for \(client.displayName) to clipboard."
    }

    private func triggerCopiedBadge(_ badgeID: String) {
        copyFeedbackTask?.cancel()
        recentCopiedBadgeID = badgeID
        copyFeedbackTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            if self?.recentCopiedBadgeID == badgeID {
                self?.recentCopiedBadgeID = nil
            }
        }
    }

    // MARK: - Installation Detection

    private func detectInstalled(client: SupportedAIClient, configExists: Bool, fm: FileManager) -> Bool {
        if configExists { return true }
        guard checkHostApps else { return false }

        switch client {
        case .claudeDesktop:
            return hasAppBundle(named: "Claude.app", fm: fm)
                || fm.fileExists(atPath: homeDirectoryURL.appendingPathComponent("Library/Application Support/Claude").path)
        case .claudeCode:
            return resolveExecutableInStandardPaths(name: "claude", fm: fm) != nil
                || fm.fileExists(atPath: homeDirectoryURL.appendingPathComponent(".claude").path)
        case .codex:
            return resolveExecutableInStandardPaths(name: "codex", fm: fm) != nil
                || hasAppBundle(named: "Codex.app", fm: fm)
                || hasAppBundle(named: "ChatGPT.app", fm: fm)
                || fm.fileExists(atPath: homeDirectoryURL.appendingPathComponent(".codex").path)
        case .geminiCLI:
            return resolveExecutableInStandardPaths(name: "gemini", fm: fm) != nil
                || fm.fileExists(atPath: homeDirectoryURL.appendingPathComponent(".gemini").path)
        case .cursor:
            return hasAppBundle(named: "Cursor.app", fm: fm)
                || resolveExecutableInStandardPaths(name: "cursor", fm: fm) != nil
                || fm.fileExists(atPath: homeDirectoryURL.appendingPathComponent(".cursor").path)
        case .vsCode:
            return hasAppBundle(named: "Visual Studio Code.app", fm: fm)
                || resolveExecutableInStandardPaths(name: "code", fm: fm) != nil
                || fm.fileExists(atPath: homeDirectoryURL.appendingPathComponent("Library/Application Support/Code").path)
        case .windsurf:
            return hasAppBundle(named: "Windsurf.app", fm: fm)
                || fm.fileExists(atPath: homeDirectoryURL.appendingPathComponent(".codeium/windsurf").path)
        case .genericMCP, .chatGPTWeb:
            return true
        }
    }

    private func hasAppBundle(named bundleName: String, fm: FileManager) -> Bool {
        let systemApp = URL(fileURLWithPath: "/Applications/\(bundleName)").path
        let userApp = homeDirectoryURL.appendingPathComponent("Applications/\(bundleName)").path
        return fm.fileExists(atPath: systemApp) || fm.fileExists(atPath: userApp)
    }

    private func resolveExecutableInStandardPaths(name: String, fm: FileManager) -> String? {
        let searchDirs = [
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin",
            homeDirectoryURL.appendingPathComponent(".local/bin").path,
            homeDirectoryURL.appendingPathComponent(".npm-global/bin").path,
            homeDirectoryURL.appendingPathComponent(".volta/bin").path,
            homeDirectoryURL.appendingPathComponent(".bun/bin").path
        ]
        for dir in searchDirs {
            let candidate = (dir as NSString).appendingPathComponent(name)
            if fm.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }
}
