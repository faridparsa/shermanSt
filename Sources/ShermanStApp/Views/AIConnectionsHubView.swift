import AppKit
import ShermanStCore
import SwiftUI

@MainActor
final class AIConnectionsHubViewModel: ObservableObject {
    @Published var revealBearerToken: Bool = false
    @Published var portDraft: String = ""
    @Published var copiedIndicatorID: String?
    private var clearCopiedTask: Task<Void, Never>?

    func syncPortDraft(from manager: ControlPlaneConnectionManager) {
        if portDraft.isEmpty {
            portDraft = String(manager.httpMCPPort)
        }
    }

    func applyPort(to manager: ControlPlaneConnectionManager) {
        let trimmed = portDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = UInt16(trimmed) else {
            portDraft = String(manager.httpMCPPort)
            return
        }
        let clamped = LocalHTTPMCPServer.clampedPort(parsed)
        portDraft = String(clamped)
        let wasListening = manager.isHTTPMCPListening
        if wasListening && manager.httpMCPPort != clamped {
            manager.stopHTTPMCP()
        }
        manager.httpMCPPort = clamped
        if wasListening && !manager.isHTTPMCPListening {
            Task { await manager.startHTTPMCP() }
        }
    }

    func flashCopied(_ id: String) {
        clearCopiedTask?.cancel()
        copiedIndicatorID = id
        clearCopiedTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            if self?.copiedIndicatorID == id {
                self?.copiedIndicatorID = nil
            }
        }
    }
}

/// Obsidian dark-glass **AI Connections Hub** unifying:
/// 1. 1-Click setup for Claude Desktop, Claude Code, Codex, Gemini CLI, Cursor, VS Code, Windsurf & Local SDKs
/// 2. Local Streamable HTTP MCP loopback server (`127.0.0.1:<port>/mcp`) with Bearer token + DNS-rebinding guard
/// 3. Remote ChatGPT Web (OpenAI Secure MCP Tunnel) credentials & status
struct AIConnectionsHubView: View {
    @ObservedObject var connectionManager: ControlPlaneConnectionManager
    @ObservedObject var connector: AIClientAutoConnectorService
    @ObservedObject var tunnelModel: TunnelConnectionSettingsModel
    @ObservedObject var themeStore: ShermanStThemeStore
    @StateObject private var hubModel = AIConnectionsHubViewModel()

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            localAppsAndCLIsSection
            streamableHTTPSection
            remoteTunnelSection
        }
        .onAppear {
            connector.scanStatuses()
            hubModel.syncPortDraft(from: connectionManager)
        }
    }

    // MARK: - Section 1: Local AI Apps & Coding Agents

    private var localAppsAndCLIsSection: some View {
        ThemedSurfaceCard(themeStore: themeStore, borderOverride: ObsidianPalette.cyan.opacity(0.32)) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    TintedIconBadge(systemName: "bolt.horizontal.circle.fill", color: connectionManager.isLocalMCPListening ? ObsidianPalette.emerald : ObsidianPalette.cyan, size: 28)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("// 1-CLICK LOCAL AI APPS & CODING AGENTS")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundStyle(ObsidianPalette.cyan)
                        Text("Automatically detects installed AI clients and writes non-destructive `.shermanst.bak`-backed configs.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()

                    HStack(spacing: 6) {
                        Text(connectionManager.isLocalMCPListening ? "SOCKET LIVE (\(connectionManager.localMCPClientCount))" : "SOCKET OFF")
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(connectionManager.isLocalMCPListening ? ObsidianPalette.emerald : .secondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background((connectionManager.isLocalMCPListening ? ObsidianPalette.emerald : Color.white).opacity(0.10), in: Capsule())

                        if connectionManager.isLocalMCPListening {
                            ObsidianActionButton(title: "Stop Socket", symbol: "stop.fill", tint: ObsidianPalette.crimson, compact: true) {
                                connectionManager.stopLocalMCP()
                            }
                        } else {
                            ObsidianActionButton(title: "Start Socket", symbol: "play.fill", tint: ObsidianPalette.emerald, filled: true, compact: true) {
                                connectionManager.startLocalMCP()
                            }
                        }

                        ObsidianActionButton(title: "Rescan", symbol: "arrow.clockwise", tint: ObsidianPalette.cyan, compact: true) {
                            connector.scanStatuses()
                        }
                    }
                }

                Toggle("Auto-start Local MCP socket when Sherman St launches", isOn: $connectionManager.autoStartLocalMCPOnLaunch)
                    .toggleStyle(.obsidian(tint: ObsidianPalette.emerald))
                    .font(.caption)

                if let msg = connector.lastActionMessage, !msg.isEmpty {
                    HStack(spacing: 7) {
                        Image(systemName: connector.lastActionIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(connector.lastActionIsError ? ObsidianPalette.crimson : ObsidianPalette.emerald)
                        Text(msg)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(connector.lastActionIsError ? ObsidianPalette.crimson : ObsidianPalette.emerald)
                        Spacer()
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background((connector.lastActionIsError ? ObsidianPalette.crimson : ObsidianPalette.emerald).opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
                }

                VStack(spacing: 8) {
                    ForEach(connector.records.filter { $0.client != .chatGPTWeb }) { rec in
                        clientRow(rec)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func clientRow(_ rec: AIClientAutoConnectorService.ClientStatusRecord) -> some View {
        let client = rec.client
        let tint = tintColor(for: client)
        let statusMeta = statusAppearance(for: rec)

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Image(systemName: client.sfSymbol)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: 26, height: 26)
                    .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 7, style: .continuous))

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(client.displayName)
                            .font(.system(size: 12, weight: .semibold))
                        Text(statusMeta.label)
                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                            .foregroundStyle(statusMeta.color)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(statusMeta.color.opacity(0.13), in: Capsule())
                            .overlay(Capsule().strokeBorder(statusMeta.color.opacity(0.32), lineWidth: 1))
                    }
                    Text(client.subtitle)
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer(minLength: 8)

                if client.supportsAutoConfig {
                    switch rec.configState {
                    case .connected:
                        ObsidianActionButton(title: "Disconnect", symbol: "xmark.circle", tint: ObsidianPalette.crimson, compact: true) {
                            _ = connector.disconnect(client: client)
                        }
                    case .staleBinaryPath:
                        ObsidianActionButton(title: "Update", symbol: "arrow.triangle.2.circlepath", tint: ObsidianPalette.amber, filled: true, compact: true) {
                            _ = connector.connect(client: client)
                        }
                        ObsidianActionButton(title: "Disconnect", symbol: "xmark", tint: ObsidianPalette.crimson, compact: true) {
                            _ = connector.disconnect(client: client)
                        }
                    case .notConfigured:
                        ObsidianActionButton(title: "Connect", symbol: "link.badge.plus", tint: ObsidianPalette.emerald, filled: true, compact: true) {
                            _ = connector.connect(client: client)
                        }
                    }

                    if client.cliCommand(serverBinaryPath: connector.resolvedBinaryPath) != nil {
                        let copiedCLI = connector.recentCopiedBadgeID == "cli:\(client.rawValue)"
                        ObsidianActionButton(
                            title: copiedCLI ? "Copied!" : "Copy CLI",
                            symbol: copiedCLI ? "checkmark" : "terminal",
                            tint: copiedCLI ? ObsidianPalette.emerald : ObsidianPalette.amber,
                            compact: true
                        ) {
                            connector.copyCLICommand(for: client)
                        }
                    }

                    let copiedSnippet = connector.recentCopiedBadgeID == "snippet:\(client.rawValue)"
                    ObsidianActionButton(
                        title: copiedSnippet ? "Copied!" : (client.configFormat == .toml ? "Copy TOML" : "Copy JSON"),
                        symbol: copiedSnippet ? "checkmark" : "doc.on.doc",
                        tint: copiedSnippet ? ObsidianPalette.emerald : ObsidianPalette.cyan,
                        compact: true
                    ) {
                        connector.copySnippet(for: client)
                    }
                } else if client == .genericMCP {
                    let copiedSnippet = connector.recentCopiedBadgeID == "snippet:\(client.rawValue)"
                    ObsidianActionButton(
                        title: copiedSnippet ? "Copied!" : "Copy Stdio JSON",
                        symbol: copiedSnippet ? "checkmark" : "doc.on.doc",
                        tint: copiedSnippet ? ObsidianPalette.emerald : ObsidianPalette.cyan,
                        compact: true
                    ) {
                        connector.copySnippet(for: client)
                    }
                    ObsidianActionButton(
                        title: hubModel.copiedIndicatorID == "genericHTTP" ? "Copied!" : "Copy HTTP Config",
                        symbol: hubModel.copiedIndicatorID == "genericHTTP" ? "checkmark" : "network",
                        tint: hubModel.copiedIndicatorID == "genericHTTP" ? ObsidianPalette.emerald : ObsidianPalette.teal,
                        compact: true
                    ) {
                        connectionManager.copyHTTPMCPConfigToClipboard()
                        hubModel.flashCopied("genericHTTP")
                    }
                }
            }

            if connector.recentConnectHintClient == client || rec.configState == .connected {
                Text(client.postConnectHint)
                    .font(.caption2)
                    .foregroundStyle(connector.recentConnectHintClient == client ? ObsidianPalette.emerald : .secondary)
                    .padding(.leading, 36)
            }
        }
        .padding(10)
        .background(ObsidianPalette.terminalBg.opacity(0.85), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(
                    rec.configState == .connected ? ObsidianPalette.emerald.opacity(0.35) : Color.white.opacity(0.08),
                    lineWidth: 1
                )
        )
    }

    // MARK: - Section 2: Local Streamable HTTP MCP

    private var streamableHTTPSection: some View {
        let listening = connectionManager.isHTTPMCPListening
        let tint = listening ? ObsidianPalette.teal : ObsidianPalette.cyan

        return ThemedSurfaceCard(themeStore: themeStore, borderOverride: tint.opacity(0.35)) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    TintedIconBadge(systemName: "network.badge.shield.half.filled", color: tint, size: 28)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("// LOCAL STREAMABLE HTTP MCP (SDKS, OLLAMA, LM STUDIO, OPENCLAW)")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundStyle(tint)
                        Text("Strict 127.0.0.1 loopback server with constant-time 256-bit Bearer auth & Host/Origin DNS-rebinding guard.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()

                    Text(listening ? "LISTENING (\(connectionManager.httpMCPRequestCount) req)" : "STOPPED")
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(listening ? ObsidianPalette.emerald : .secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background((listening ? ObsidianPalette.emerald : Color.white).opacity(0.10), in: Capsule())

                    if listening {
                        ObsidianActionButton(title: "Stop HTTP", symbol: "stop.fill", tint: ObsidianPalette.crimson, compact: true) {
                            connectionManager.stopHTTPMCP()
                        }
                    } else {
                        ObsidianActionButton(title: "Start HTTP", symbol: "play.fill", tint: ObsidianPalette.teal, filled: true, compact: true) {
                            Task { await connectionManager.startHTTPMCP() }
                        }
                    }
                }

                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("ENDPOINT (POST /mcp · GET /health)")
                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                            .foregroundStyle(.secondary)
                        Text(connectionManager.httpMCPEndpointURLString)
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundStyle(ObsidianPalette.emerald)
                            .textSelection(.enabled)
                    }

                    Spacer()

                    Text("PORT")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundStyle(.secondary)
                    TextField("48765", text: $hubModel.portDraft)
                        .textFieldStyle(.obsidian(compact: true))
                        .frame(width: 72)
                    ObsidianActionButton(title: "Set Port", tint: ObsidianPalette.cyan, compact: true) {
                        hubModel.applyPort(to: connectionManager)
                    }
                    ObsidianActionButton(
                        title: hubModel.copiedIndicatorID == "httpURL" ? "Copied!" : "Copy URL",
                        symbol: hubModel.copiedIndicatorID == "httpURL" ? "checkmark" : "link",
                        tint: ObsidianPalette.cyan,
                        compact: true
                    ) {
                        connectionManager.copyHTTPMCPURLToClipboard()
                        hubModel.flashCopied("httpURL")
                    }
                }
                .padding(10)
                .background(ObsidianPalette.terminalBg.opacity(0.85), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.white.opacity(0.08), lineWidth: 1))

                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text("BEARER TOKEN (REQUIRED HEADER)")
                                .font(.system(size: 9, weight: .bold, design: .monospaced))
                                .foregroundStyle(.secondary)
                            ObsidianMicroTipButton(
                                title: "Local HTTP MCP Bearer Token",
                                summary: "Every HTTP request to 127.0.0.1:\(connectionManager.httpMCPPort)/mcp requires this constant-time 256-bit secret plus loopback-only Host/Origin headers to stop DNS-rebinding or browser tab access.",
                                guideFileName: "03-connecting-ai-clients.md",
                                sectionHeading: "Local Streamable HTTP MCP",
                                tint: ObsidianPalette.teal
                            )
                        }
                        Text(hubModel.revealBearerToken
                             ? connectionManager.httpBearerToken
                             : maskedToken(connectionManager.httpBearerToken))
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.primary)
                            .textSelection(.enabled)
                    }
                    Spacer()

                    ObsidianActionButton(
                        title: hubModel.revealBearerToken ? "Hide" : "Reveal",
                        symbol: hubModel.revealBearerToken ? "eye.slash" : "eye",
                        tint: .secondary,
                        compact: true
                    ) {
                        hubModel.revealBearerToken.toggle()
                    }
                    ObsidianActionButton(
                        title: hubModel.copiedIndicatorID == "httpToken" ? "Copied!" : "Copy Token",
                        symbol: hubModel.copiedIndicatorID == "httpToken" ? "checkmark" : "key.fill",
                        tint: ObsidianPalette.amber,
                        compact: true
                    ) {
                        connectionManager.copyHTTPBearerTokenToClipboard()
                        hubModel.flashCopied("httpToken")
                    }
                    ObsidianActionButton(title: "Rotate", symbol: "arrow.triangle.2.circlepath", tint: ObsidianPalette.crimson, compact: true) {
                        connectionManager.rotateHTTPBearerToken()
                    }
                }
                .padding(10)
                .background(ObsidianPalette.terminalBg.opacity(0.85), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.white.opacity(0.08), lineWidth: 1))

                HStack(spacing: 12) {
                    Toggle("Persist Bearer token in macOS Keychain across restarts", isOn: $connectionManager.persistHTTPBearerToken)
                        .toggleStyle(.obsidian(tint: ObsidianPalette.teal))
                        .font(.caption)

                    Spacer()

                    ObsidianActionButton(
                        title: hubModel.copiedIndicatorID == "httpConfig" ? "Copied!" : "Copy HTTP Config",
                        symbol: hubModel.copiedIndicatorID == "httpConfig" ? "checkmark" : "doc.on.doc",
                        tint: ObsidianPalette.teal,
                        filled: true,
                        compact: true
                    ) {
                        connectionManager.copyHTTPMCPConfigToClipboard()
                        hubModel.flashCopied("httpConfig")
                    }
                }

                if let msg = connectionManager.httpMCPStatusMessage, !msg.isEmpty {
                    Text(msg)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    // MARK: - Section 3: Remote ChatGPT Web (OpenAI Secure MCP Tunnel)

    private var remoteTunnelSection: some View {
        let tunnelConnected: Bool = {
            if case .connected = connectionManager.tunnelState { return true }
            return false
        }()

        return ThemedSurfaceCard(themeStore: themeStore, borderOverride: (tunnelConnected ? ObsidianPalette.emerald : ObsidianPalette.cyan).opacity(0.32)) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    TintedIconBadge(systemName: "point.3.connected.trianglepath.dotted", color: ObsidianPalette.cyan, size: 28)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text("// CHATGPT WEB (OPENAI SECURE MCP TUNNEL)")
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                .foregroundStyle(ObsidianPalette.cyan)
                            ObsidianMicroTipButton(
                                title: "OpenAI Tunnel Key",
                                summary: "Stores your runtime credential in macOS Data Protection Keychain to authenticate the outbound encrypted tunnel-client session for ChatGPT Web. All tool approvals stay strictly local on your Mac.",
                                guideFileName: "03-connecting-ai-clients.md",
                                sectionHeading: "ChatGPT Web",
                                tint: ObsidianPalette.cyan
                            )
                        }
                        Text(tunnelModel.keyStatus)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(connectionManager.tunnelState.badgeTitle.uppercased())
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(tunnelConnected ? ObsidianPalette.emerald : .secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background((tunnelConnected ? ObsidianPalette.emerald : Color.white).opacity(0.12), in: Capsule())
                }

                HStack(spacing: 8) {
                    TextField("Tunnel ID (tunnel_...)", text: $tunnelModel.tunnelIDDraft)
                        .textFieldStyle(.obsidian)
                        .accessibilityIdentifier("connection.tunnelID")
                    Button("Save ID") { tunnelModel.saveTunnelID() }
                        .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, compact: true))
                        .disabled(tunnelModel.isWorking || !TunnelConnectionSettingsModel.isValidTunnelID(tunnelModel.tunnelIDDraft))
                }

                SecureField("Paste Runtime API key here", text: $tunnelModel.runtimeKeyInput)
                    .textFieldStyle(.obsidian)
                    .accessibilityIdentifier("connection.runtimeAPIKey")

                HStack(spacing: 8) {
                    Button("Save / Replace Key") { tunnelModel.saveRuntimeKey() }
                        .buttonStyle(.obsidian(tint: ObsidianPalette.emerald, prominent: true, compact: true))
                        .disabled(tunnelModel.isWorking || !RuntimeCredentialInputValidation.isValid(tunnelModel.runtimeKeyInput))
                    Button("Clear Key", role: .destructive) { tunnelModel.clearRuntimeKey() }
                        .buttonStyle(.obsidian(tint: ObsidianPalette.crimson, compact: true))
                        .disabled(tunnelModel.isWorking || tunnelModel.hasRuntimeKey != true)
                    Button("Refresh") { tunnelModel.refreshCredentialStatus() }
                        .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, compact: true))
                        .disabled(tunnelModel.isWorking)

                    Spacer()

                    if case .connected = connectionManager.tunnelState {
                        ObsidianActionButton(title: "Disconnect", symbol: "xmark", tint: ObsidianPalette.crimson, compact: true) {
                            connectionManager.disconnectTunnel()
                        }
                    } else if case .connecting = connectionManager.tunnelState {
                        ObsidianActionButton(title: "Cancel", symbol: "xmark", tint: ObsidianPalette.crimson, compact: true) {
                            connectionManager.disconnectTunnel()
                        }
                    } else {
                        ObsidianActionButton(title: "Connect Tunnel", symbol: "bolt.fill", tint: ObsidianPalette.emerald, filled: true, compact: true) {
                            connectionManager.connectTunnel()
                        }
                    }
                }

                Divider().overlay(Color.white.opacity(0.08))

                Toggle(
                    "Local-dev login Keychain fallback (unsigned / ad-hoc builds)",
                    isOn: Binding(
                        get: { tunnelModel.allowLocalDevFallback },
                        set: { tunnelModel.allowLocalDevFallback = $0 }
                    )
                )
                .toggleStyle(.obsidian(tint: ObsidianPalette.amber))
                .font(.caption)

                if tunnelModel.entitlementMissing && !tunnelModel.allowLocalDevFallback {
                    Button("Enable Local-Dev Keychain Fallback") {
                        tunnelModel.allowLocalDevFallback = true
                    }
                    .buttonStyle(.obsidian(tint: ObsidianPalette.amber, prominent: true, compact: true))
                }

                Text(tunnelModel.message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Helpers

    private func maskedToken(_ token: String) -> String {
        guard token.count > 8 else { return "••••••••" }
        return String(repeating: "•", count: 16) + token.suffix(6)
    }

    private func tintColor(for client: SupportedAIClient) -> Color {
        switch client.accentColorKey {
        case "amber": return ObsidianPalette.amber
        case "emerald": return ObsidianPalette.emerald
        case "teal": return ObsidianPalette.teal
        default: return ObsidianPalette.cyan
        }
    }

    private func statusAppearance(for rec: AIClientAutoConnectorService.ClientStatusRecord) -> (label: String, color: Color) {
        if rec.client == .genericMCP {
            return ("ALWAYS READY", ObsidianPalette.teal)
        }
        switch rec.configState {
        case .connected:
            return ("CONNECTED", ObsidianPalette.emerald)
        case .staleBinaryPath:
            return ("UPDATE PATH", ObsidianPalette.amber)
        case .notConfigured:
            return rec.isInstalledOnHost ? ("DETECTED", ObsidianPalette.cyan) : ("NOT DETECTED", .secondary)
        }
    }
}
