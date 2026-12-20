import AppKit
import ShermanStCore
import SwiftUI

@MainActor
final class AIConnectionsHubViewModel: ObservableObject {
    @Published var revealBearerToken: Bool = false
    @Published var portDraft: String = ""
    @Published var copiedIndicatorID: String?
    @Published var expandedRoutingConnections: Set<String> = []
    @Published var pendingPresetTargetForConnection: [String: TargetID] = [:]
    @Published var newHTTPClientLabelDraft: String = ""
    @Published var revealedNamedHTTPClientIDs: Set<UUID> = []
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

    func toggleRoutingExpanded(_ connRaw: String) {
        if expandedRoutingConnections.contains(connRaw) {
            expandedRoutingConnections.remove(connRaw)
        } else {
            expandedRoutingConnections.insert(connRaw)
        }
    }
}

/// Obsidian dark-glass **AI Connections Hub** unifying:
/// 1. 1-Click setup + per-connection Allowed Destinations & routing (Pinned vs Multi-Target)
/// 2. Local Streamable HTTP MCP loopback server (`127.0.0.1:<port>/mcp`) with named multi-client tokens
/// 3. Remote ChatGPT Web (OpenAI Secure MCP Tunnel) credentials, status & routing
struct AIConnectionsHubView: View {
    @ObservedObject var connectionManager: ControlPlaneConnectionManager
    @ObservedObject var connector: AIClientAutoConnectorService
    @ObservedObject var tunnelModel: TunnelConnectionSettingsModel
    @ObservedObject var themeStore: ShermanStThemeStore
    @ObservedObject private var scopeStore = ScopedProfileStore.shared
    @ObservedObject private var scopeState = ProfileScopeUIState.shared
    var sshConnectionManager: SSHGuestConnectionManager? = nil
    #if arch(arm64)
    var agentVMManager: AgentVMManager? = nil
    #endif
    var defaultProjectSlug: String? = nil
    var onConfigurePair: ((ProfileScopeID) -> Void)? = nil

    @StateObject private var hubModel = AIConnectionsHubViewModel()

    private var availableTargets: [TargetID] {
        let sshProfiles = sshConnectionManager?.profiles ?? []
        #if arch(arm64)
        let vms = agentVMManager?.vms ?? []
        #else
        let vms: [AgentVMManifest] = []
        #endif
        return scopeStore.availableTargets(sshProfiles: sshProfiles, agentVMs: vms)
    }

    private func targetDisplayName(_ targetID: TargetID) -> String {
        let sshProfiles = sshConnectionManager?.profiles
        #if arch(arm64)
        let vms = agentVMManager?.vms
        #else
        let vms: [AgentVMManifest]? = nil
        #endif
        return scopeStore.shortDisplayName(for: targetID, sshProfiles: sshProfiles, agentVMs: vms)
    }

    private func targetFullDisplayName(_ targetID: TargetID) -> String {
        let sshProfiles = sshConnectionManager?.profiles
        #if arch(arm64)
        let vms = agentVMManager?.vms
        #else
        let vms: [AgentVMManifest]? = nil
        #endif
        return scopeStore.fullDisplayName(for: targetID, sshProfiles: sshProfiles, agentVMs: vms)
    }

    var body: some View {
        let _ = scopeStore.revision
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
                        Text("Detects installed AI clients, injects --connection-id identity, and isolates Allowed Destinations per client.")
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
        let connID = ConnectionID.parse(client.defaultConnectionIDRawValue) ?? .genericDefault
        let routing = scopeStore.routingConfig(for: connID)
        let isExpanded = hubModel.expandedRoutingConnections.contains(connID.rawValue)

        VStack(alignment: .leading, spacing: 8) {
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
                        routingSummaryBadge(routing)
                    }
                    Text(client.subtitle)
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer(minLength: 8)

                ObsidianActionButton(
                    title: "Destinations",
                    symbol: isExpanded ? "chevron.up" : "chevron.down",
                    tint: ObsidianPalette.teal,
                    compact: true
                ) {
                    hubModel.toggleRoutingExpanded(connID.rawValue)
                }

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

            if isExpanded {
                allowedDestinationsPanel(for: connID)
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
        let defaultHTTPRouting = scopeStore.routingConfig(for: .httpDefault)
        let isDefaultHTTPExpanded = hubModel.expandedRoutingConnections.contains(ConnectionID.httpDefault.rawValue)

        return ThemedSurfaceCard(themeStore: themeStore, borderOverride: tint.opacity(0.35)) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    TintedIconBadge(systemName: "network.badge.shield.half.filled", color: tint, size: 28)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("// LOCAL STREAMABLE HTTP MCP (SDKS, OLLAMA, LM STUDIO, OPENCLAW)")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundStyle(tint)
                        Text("Strict 127.0.0.1 loopback server with constant-time 256-bit Bearer auth & per-token isolated profiles.")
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
                            .foregroundStyle(ObsidianPalette.cyan)
                            .textSelection(.enabled)
                    }
                    Spacer()
                    Text("PORT")
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(.secondary)
                    TextField("48765", text: $hubModel.portDraft)
                        .textFieldStyle(.obsidian(accent: ObsidianPalette.teal))
                        .frame(width: 78)
                        .onSubmit { hubModel.applyPort(to: connectionManager) }
                    ObsidianActionButton(title: "Apply Port", tint: ObsidianPalette.teal, compact: true) {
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

                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text("PRIMARY BEARER TOKEN (http_mcp:default)")
                                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                routingSummaryBadge(defaultHTTPRouting)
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
                            title: "Destinations",
                            symbol: isDefaultHTTPExpanded ? "chevron.up" : "chevron.down",
                            tint: ObsidianPalette.teal,
                            compact: true
                        ) {
                            hubModel.toggleRoutingExpanded(ConnectionID.httpDefault.rawValue)
                        }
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

                    if isDefaultHTTPExpanded {
                        allowedDestinationsPanel(for: .httpDefault)
                    }
                }
                .padding(10)
                .background(ObsidianPalette.terminalBg.opacity(0.85), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.white.opacity(0.08), lineWidth: 1))

                // Named HTTP Client Tokens (Per-SDK / Per-Model Isolation)
                VStack(alignment: .leading, spacing: 8) {
                    Text("// NAMED HTTP CLIENT TOKENS (EACH CLIENT HAS ITS OWN PROFILE & DESTINATIONS)")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundStyle(ObsidianPalette.teal)

                    ForEach(connectionManager.namedHTTPClients) { client in
                        namedHTTPClientRow(client)
                    }

                    HStack(spacing: 8) {
                        TextField("Add named client (e.g., Ollama, LM Studio, OpenClaw)", text: $hubModel.newHTTPClientLabelDraft)
                            .textFieldStyle(.obsidian(accent: ObsidianPalette.teal))
                        ObsidianActionButton(
                            title: "Add Client Token",
                            symbol: "plus.circle.fill",
                            tint: ObsidianPalette.teal,
                            filled: true,
                            compact: true
                        ) {
                            let label = hubModel.newHTTPClientLabelDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !label.isEmpty else { return }
                            _ = connectionManager.addNamedHTTPClient(label: label)
                            hubModel.newHTTPClientLabelDraft = ""
                        }
                        .disabled(hubModel.newHTTPClientLabelDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
                .padding(10)
                .background(Color.white.opacity(0.025), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(ObsidianPalette.teal.opacity(0.22), lineWidth: 1))

                HStack(spacing: 12) {
                    Toggle("Persist Bearer tokens in macOS Keychain across restarts", isOn: $connectionManager.persistHTTPBearerToken)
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

    @ViewBuilder
    private func namedHTTPClientRow(_ client: NamedHTTPMCPClient) -> some View {
        let connID = client.connectionID
        let routing = scopeStore.routingConfig(for: connID)
        let isExpanded = hubModel.expandedRoutingConnections.contains(connID.rawValue)
        let token = connectionManager.bearerToken(forNamedClient: client.id) ?? ""
        let revealed = hubModel.revealedNamedHTTPClientIDs.contains(client.id)

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(client.label)
                            .font(.system(size: 11.5, weight: .semibold))
                        Text(connID.rawValue)
                            .font(.system(size: 9, design: .monospaced))
                            .foregroundStyle(.secondary)
                        routingSummaryBadge(routing)
                    }
                    Text(revealed ? token : maskedToken(token))
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                Spacer()

                ObsidianActionButton(
                    title: "Destinations",
                    symbol: isExpanded ? "chevron.up" : "chevron.down",
                    tint: ObsidianPalette.teal,
                    compact: true
                ) {
                    hubModel.toggleRoutingExpanded(connID.rawValue)
                }

                ObsidianActionButton(
                    title: revealed ? "Hide" : "Reveal",
                    symbol: revealed ? "eye.slash" : "eye",
                    tint: .secondary,
                    compact: true
                ) {
                    if revealed {
                        hubModel.revealedNamedHTTPClientIDs.remove(client.id)
                    } else {
                        hubModel.revealedNamedHTTPClientIDs.insert(client.id)
                    }
                }

                ObsidianActionButton(
                    title: hubModel.copiedIndicatorID == "named:\(client.id)" ? "Copied!" : "Copy Token",
                    symbol: hubModel.copiedIndicatorID == "named:\(client.id)" ? "checkmark" : "key.fill",
                    tint: ObsidianPalette.amber,
                    compact: true
                ) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(token, forType: .string)
                    hubModel.flashCopied("named:\(client.id)")
                }

                ObsidianActionButton(title: "Rotate", symbol: "arrow.triangle.2.circlepath", tint: ObsidianPalette.cyan, compact: true) {
                    connectionManager.rotateNamedHTTPClientToken(id: client.id)
                }

                ObsidianActionButton(title: "Remove", symbol: "trash", tint: ObsidianPalette.crimson, compact: true) {
                    connectionManager.removeNamedHTTPClient(id: client.id)
                }
            }

            if isExpanded {
                allowedDestinationsPanel(for: connID)
            }
        }
        .padding(8)
        .background(ObsidianPalette.terminalBg.opacity(0.9), in: RoundedRectangle(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.white.opacity(0.08), lineWidth: 1))
    }

    // MARK: - Section 3: Remote ChatGPT Web (OpenAI Secure MCP Tunnel)

    private var remoteTunnelSection: some View {
        let tunnelConnected: Bool = {
            if case .connected = connectionManager.tunnelState { return true }
            return false
        }()
        let chatConnID = ConnectionID.chatGPT(tunnelID: connectionManager.tunnelID)
        let chatRouting = scopeStore.routingConfig(for: chatConnID)
        let isExpanded = hubModel.expandedRoutingConnections.contains(chatConnID.rawValue)

        return ThemedSurfaceCard(themeStore: themeStore, borderOverride: (tunnelConnected ? ObsidianPalette.emerald : ObsidianPalette.cyan).opacity(0.32)) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    TintedIconBadge(systemName: "point.3.connected.trianglepath.dotted", color: ObsidianPalette.cyan, size: 28)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text("// CHATGPT WEB (OPENAI SECURE MCP TUNNEL)")
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                .foregroundStyle(ObsidianPalette.cyan)
                            routingSummaryBadge(chatRouting)
                        }
                        Text(tunnelModel.keyStatus)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    ObsidianActionButton(
                        title: "Destinations",
                        symbol: isExpanded ? "chevron.up" : "chevron.down",
                        tint: ObsidianPalette.teal,
                        compact: true
                    ) {
                        hubModel.toggleRoutingExpanded(chatConnID.rawValue)
                    }
                    Text(connectionManager.tunnelState.badgeTitle.uppercased())
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(tunnelConnected ? ObsidianPalette.emerald : .secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background((tunnelConnected ? ObsidianPalette.emerald : Color.white).opacity(0.12), in: Capsule())
                }

                if isExpanded {
                    allowedDestinationsPanel(for: chatConnID)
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

    // MARK: - Per-Connection Allowed Destinations & Routing Panel

    @ViewBuilder
    private func allowedDestinationsPanel(for connectionID: ConnectionID) -> some View {
        let routing = scopeStore.routingConfig(for: connectionID)

        VStack(alignment: .leading, spacing: 8) {
            Text("// ALLOWED DESTINATIONS")
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .lineLimit(1)
                .foregroundStyle(ObsidianPalette.teal)

            ObsidianRadioGroup(
                options: ConnectionTargetRoutingMode.allCases,
                selection: Binding(
                    get: { routing.mode },
                    set: { scopeStore.setRoutingMode($0, for: connectionID) }
                ),
                label: { $0.displayName },
                tint: ObsidianPalette.teal
            )

            Text(routing.mode == .pinned
                 ? "Pinned: locked to 1 target. MCP target.select calls fail with TARGET_SWITCH_FORBIDDEN."
                 : "Multi-Target: AI can switch via target.select strictly between checked targets below. Switching swaps all permissions & active project.")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            VStack(spacing: 5) {
                ForEach(availableTargets, id: \.self) { targetID in
                    allowedDestinationRow(connectionID: connectionID, targetID: targetID, routing: routing)
                }
            }
        }
        .padding(10)
        .background(Color.black.opacity(0.28), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(ObsidianPalette.teal.opacity(0.26), lineWidth: 1))
    }

    @ViewBuilder
    private func allowedDestinationRow(
        connectionID: ConnectionID,
        targetID: TargetID,
        routing: ConnectionRoutingConfig
    ) -> some View {
        let isAllowed: Bool = (routing.mode == .pinned)
            ? (routing.pinnedTargetID == targetID)
            : routing.allowedTargetIDs.contains(targetID)
        let isActive = routing.activeTargetID == targetID
        let pairScope = ProfileScopeID(connectionID: connectionID, targetID: targetID)
        let posture = scopeStore.postureSummary(for: pairScope)
        let postureColor: Color = posture.isStrict ? ObsidianPalette.amber : ObsidianPalette.emerald

        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Button {
                    if routing.mode == .pinned {
                        scopeStore.setPinnedTarget(targetID, for: connectionID)
                        if !scopeStore.hasExplicitProfile(for: pairScope) {
                            hubModel.pendingPresetTargetForConnection[connectionID.rawValue] = targetID
                        }
                    } else {
                        let enabling = !isAllowed
                        scopeStore.setTargetAllowed(targetID, allowed: enabling, for: connectionID, defaultProjectSlug: defaultProjectSlug)
                        if enabling && !scopeStore.hasExplicitProfile(for: pairScope) {
                            hubModel.pendingPresetTargetForConnection[connectionID.rawValue] = targetID
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: isAllowed
                              ? (routing.mode == .pinned ? "smallcircle.filled.circle.fill" : "checkmark.square.fill")
                              : (routing.mode == .pinned ? "circle" : "square"))
                            .font(.system(size: 12))
                            .foregroundStyle(isAllowed ? ObsidianPalette.emerald : .secondary)

                        Text(targetDisplayName(targetID))
                            .font(.system(size: 11, weight: isAllowed ? .semibold : .regular))
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .foregroundStyle(isAllowed ? .primary : .secondary)
                    }
                    .padding(.vertical, 3)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .help(targetFullDisplayName(targetID))

                if isActive {
                    Text("ACTIVE")
                        .font(.system(size: 8, weight: .bold, design: .monospaced))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundStyle(ObsidianPalette.cyan)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(ObsidianPalette.cyan.opacity(0.14), in: Capsule())
                }

                Spacer()

                if isAllowed {
                    Text(posture.label)
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundStyle(postureColor)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(postureColor.opacity(0.12), in: Capsule())

                    ObsidianDropdownMenuButton(
                        title: "Preset",
                        symbol: "wand.and.stars",
                        tint: ObsidianPalette.teal,
                        compact: true,
                        menuTitle: "Starter Preset",
                        minWidth: 220
                    ) {
                        ProfileStarterPreset.allCases.map { preset in
                            .action(
                                id: "hub.preset.\(pairScope.storageKey).\(preset.rawValue)",
                                title: preset.displayName,
                                subtitle: preset.summary,
                                symbol: "slider.horizontal.3"
                            ) {
                                scopeStore.applyPreset(preset, to: pairScope, defaultProjectSlug: defaultProjectSlug)
                            }
                        }
                    }

                    ObsidianActionButton(title: "Configure ›", tint: ObsidianPalette.cyan, compact: true) {
                        scopeState.focus(scopeID: pairScope)
                        onConfigurePair?(pairScope)
                    }
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(Color.white.opacity(isAllowed ? 0.04 : 0.015), in: RoundedRectangle(cornerRadius: 6))

            if isAllowed && hubModel.pendingPresetTargetForConnection[connectionID.rawValue] == targetID {
                VStack(alignment: .leading, spacing: 5) {
                    Text("New target enabled — starter preset:")
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(ObsidianPalette.amber)
                    WrapGridHStack(spacing: 6) {
                        ForEach(ProfileStarterPreset.allCases, id: \.self) { preset in
                            ObsidianActionButton(
                                title: preset.displayName,
                                tint: preset == .strictDefault ? ObsidianPalette.amber : ObsidianPalette.emerald,
                                compact: true
                            ) {
                                scopeStore.applyPreset(preset, to: pairScope, defaultProjectSlug: defaultProjectSlug)
                                hubModel.pendingPresetTargetForConnection.removeValue(forKey: connectionID.rawValue)
                            }
                        }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
            }
        }
    }

    @ViewBuilder
    private func routingSummaryBadge(_ routing: ConnectionRoutingConfig) -> some View {
        let label = routing.mode == .pinned
            ? "Pinned → \(targetDisplayName(routing.pinnedTargetID))"
            : "Multi (\(routing.allowedTargetIDs.count) targets · \(targetDisplayName(routing.activeTargetID)))"
        Text(label)
            .font(.system(size: 8.5, weight: .bold, design: .monospaced))
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(ObsidianPalette.teal)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(ObsidianPalette.teal.opacity(0.12), in: Capsule())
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
