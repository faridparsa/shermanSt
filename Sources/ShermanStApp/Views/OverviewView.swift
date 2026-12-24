import SwiftUI
import ShermanStCore

@MainActor
private final class PermissionsStatusModel: ObservableObject {
    @Published var screenRecordingGranted = false
    @Published var accessibilityGranted = false

    func refresh() {
        Task.detached(priority: .userInitiated) {
            let screen = DarwinScreenAndGUIDriver.hasScreenRecordingPermission
            let accessibility = DarwinScreenAndGUIDriver.hasAccessibilityPermission
            await MainActor.run {
                self.screenRecordingGranted = screen
                self.accessibilityGranted = accessibility
            }
        }
    }
}

struct OverviewView: View {
    @ObservedObject var connectionManager: ControlPlaneConnectionManager
    @ObservedObject var hudController: SupervisionHUDController
    @StateObject private var permissions = PermissionsStatusModel()

    private let capabilities: [(title: String, detail: String, symbol: String, badge: String, active: Bool)] = [
        ("file.list", "Descriptor-pinned O_NOFOLLOW directory metadata listing.", "folder", "Active", true),
        ("file.read", "Regular-file read with 30-day scoped grants and per-secret disclosure approval.", "doc.text.magnifyingglass", "Active", true),
        ("file.write", "Atomic temp-file + renameat writes inside descriptor-pinned roots (max 1 MiB).", "square.and.pencil", "Active", true),
        ("file.move_to_trash", "Recoverable macOS Trash move (approval-free).", "trash", "Active", true),
        ("app.open", "Configurable local app allowlist (Settings → Apps).", "app.badge.checkmark", "Active", true),
        ("terminal.run", "Classified, supervised command execution with scrubbed env, live viewer, and 1 MiB cap.", "terminal", "Active", true),
        ("screen.capture", "ScreenCaptureKit display capture with sensitive-window redaction (supervised).", "camera.viewfinder", "Supervised", true),
        ("gui.click", "Display-bounded CGEvent click with Anti-Self-Approval window hit-test.", "cursorarrow.click", "Supervised", true),
        ("gui.type", "Unicode text typing guarded by Anti-Self-Approval and sensitive-app denylist.", "keyboard", "Supervised", true),
        ("gui.hotkey", "Shortcut actuation with destructive-key escalation and Anti-Self-Approval.", "command", "Supervised", true),
        ("gui.scroll", "Display-bounded scroll actuation with Anti-Self-Approval hit-test.", "scroll", "Supervised", true),
        ("file.permanent_delete", "Disabled: macOS APFS public APIs lack an atomic expected-identity unlink primitive.", "xmark.shield", "Disabled (Kernel Limit)", false)
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Mac control, with clear boundaries.")
                        .font(.largeTitle.weight(.semibold))
                    Text("Sherman St v1.0 — single linearizable authorization authority for local and tunneled MCP clients.")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                }

                // Direct Local MCP Stdio Transport Card
                ObsidianGroupCard(title: "Local Transport (Claude Desktop / Cursor)", tint: ObsidianPalette.cyan) {
                    VStack(alignment: .leading, spacing: 14) {
                        HStack(alignment: .center, spacing: 14) {
                            Image(systemName: connectionManager.isLocalMCPListening ? "bolt.horizontal.circle.fill" : "bolt.horizontal.circle")
                                .font(.system(size: 28, weight: .medium))
                                .foregroundStyle(connectionManager.isLocalMCPListening ? ObsidianPalette.emerald : .secondary)
                                .frame(width: 44, height: 44)
                                .background(ObsidianPalette.hoverFill, in: RoundedRectangle(cornerRadius: 10))

                            VStack(alignment: .leading, spacing: 3) {
                                Text("Direct Local MCP Stdio")
                                    .font(.headline)
                                Text("Connect Claude Desktop, Cursor, or any local MCP client over a private 0600 same-UID socket without a cloud account.")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 0)
                            Text(connectionManager.isLocalMCPListening ? "Listening (\(connectionManager.localMCPClientCount))" : "Stopped")
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(ObsidianPalette.hoverFill, in: Capsule())
                        }

                        HStack(spacing: 10) {
                            if connectionManager.isLocalMCPListening {
                                Button("Stop Local MCP") {
                                    connectionManager.stopLocalMCP()
                                }
                                .buttonStyle(.obsidian(tint: ObsidianPalette.amber))
                            } else {
                                Button("Start Local MCP") {
                                    connectionManager.startLocalMCP()
                                }
                                .buttonStyle(.obsidian(tint: ObsidianPalette.emerald, prominent: true))
                            }

                            Button {
                                connectionManager.copyLocalMCPConfigToClipboard()
                            } label: {
                                Label("Copy Client Config JSON", systemImage: "doc.on.doc")
                            }
                            .buttonStyle(.obsidian(tint: ObsidianPalette.cyan))
                        }

                        if let message = connectionManager.localMCPStatusMessage {
                            Text(message)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                }

                // OpenAI Secure MCP Tunnel Transport Card
                ObsidianGroupCard(title: "Remote Transport (OpenAI Secure MCP Tunnel)", tint: ObsidianPalette.cyan) {
                    VStack(alignment: .leading, spacing: 14) {
                        HStack(alignment: .center, spacing: 14) {
                            Image(systemName: tunnelIconName)
                                .font(.system(size: 28, weight: .medium))
                                .foregroundStyle(tunnelIconColor)
                                .frame(width: 44, height: 44)
                                .background(ObsidianPalette.hoverFill, in: RoundedRectangle(cornerRadius: 10))

                            VStack(alignment: .leading, spacing: 3) {
                                Text(connectionManager.tunnelState.title)
                                    .font(.headline)
                                Text(connectionManager.tunnelState.detail)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 0)
                            Text(connectionManager.tunnelState.badgeTitle)
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(ObsidianPalette.hoverFill, in: Capsule())
                        }

                        HStack(spacing: 10) {
                            TextField("Tunnel ID (tunnel_...)", text: $connectionManager.tunnelID)
                                .textFieldStyle(.obsidian)
                                .frame(maxWidth: 320)

                            Button("Connect") {
                                connectionManager.connectTunnel()
                            }
                            .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, prominent: true))
                            .disabled(isTunnelActive)

                            Button("Pause") {
                                connectionManager.pauseTunnel()
                            }
                            .buttonStyle(.obsidian(tint: ObsidianPalette.amber))
                            .disabled(!isTunnelActive)

                            Button("Disconnect", role: .destructive) {
                                connectionManager.disconnectTunnel()
                            }
                            .buttonStyle(.obsidian(tint: ObsidianPalette.crimson))
                            .disabled(connectionManager.tunnelState == .disconnected)
                        }
                    }
                }

                // macOS Privacy & Supervision Permissions Card
                ObsidianGroupCard(title: "macOS Supervision Permissions", tint: ObsidianPalette.teal) {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Label("Screen Recording (screen.capture)", systemImage: permissions.screenRecordingGranted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                .foregroundStyle(permissions.screenRecordingGranted ? ObsidianPalette.emerald : ObsidianPalette.amber)
                            Spacer()
                            Text(permissions.screenRecordingGranted ? "Granted" : "Not Granted")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            if !permissions.screenRecordingGranted {
                                Button("Request") {
                                    DarwinScreenAndGUIDriver.requestScreenRecordingPermission()
                                    permissions.refresh()
                                }
                                .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, prominent: true, compact: true))
                            }
                            Button("Open Settings") {
                                DarwinScreenAndGUIDriver.openScreenRecordingSettings()
                            }
                            .buttonStyle(.obsidian(compact: true))
                        }

                        Divider()

                        HStack {
                            Label("Accessibility (gui.* actuation & \(hudController.killSwitchSymbol) kill-switch)", systemImage: permissions.accessibilityGranted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                .foregroundStyle(permissions.accessibilityGranted ? ObsidianPalette.emerald : ObsidianPalette.amber)
                            Spacer()
                            Text(permissions.accessibilityGranted ? "Granted" : "Not Granted")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Button("Open Settings") {
                                DarwinScreenAndGUIDriver.openAccessibilitySettings()
                            }
                            .buttonStyle(.obsidian(compact: true))
                        }

                        if hudController.activeSession != nil {
                            Divider()
                            HStack {
                                Label(
                                    hudController.isPaused
                                        ? "Supervised GUI Session Paused (\(hudController.remainingTimeText) left)"
                                        : "Supervised GUI Session Active (\(hudController.remainingTimeText) left)",
                                    systemImage: "eye.circle.fill"
                                )
                                .foregroundStyle(hudController.isPaused ? ObsidianPalette.amber : ObsidianPalette.emerald)
                                Spacer()
                                if hudController.isPaused {
                                    Button("Resume") { hudController.resumeSession() }
                                        .buttonStyle(.obsidian(tint: ObsidianPalette.emerald, compact: true))
                                } else {
                                    Button("Pause") { hudController.pauseSession() }
                                        .buttonStyle(.obsidian(tint: ObsidianPalette.amber, compact: true))
                                }
                                Button("Stop Session (\(hudController.killSwitchSymbol))", role: .destructive) {
                                    hudController.stopSession()
                                }
                                .buttonStyle(.obsidian(tint: ObsidianPalette.crimson, compact: true))
                            }
                        }

                        HStack {
                            Spacer()
                            Button {
                                permissions.refresh()
                                hudController.syncWithAuthority()
                            } label: {
                                Label("Refresh Status", systemImage: "arrow.clockwise")
                            }
                            .buttonStyle(.obsidian(compact: true))
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 12) {
                    Text("Governed Capabilities")
                        .font(.title2.weight(.semibold))
                    ForEach(capabilities, id: \.title) { item in
                        HStack(spacing: 14) {
                            Image(systemName: item.symbol)
                                .font(.title3)
                                .foregroundStyle(item.active ? .primary : .secondary)
                                .frame(width: 30)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.title)
                                    .font(.headline.monospaced())
                                Text(item.detail)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(item.badge)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(item.active ? .primary : .secondary)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 5)
                                .background(ObsidianPalette.hoverFill, in: Capsule())
                        }
                        .padding(.vertical, 6)
                    }
                }

                ObsidianGroupCard(title: "Security Authority", tint: ObsidianPalette.emerald) {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("CanonicalCommitAuthority remains in control", systemImage: "lock.shield")
                            .font(.headline)
                        Text("Every local and tunneled tool call passes through descriptor-pinned O_NOFOLLOW root validation, in-memory scoped sensitive-data grants, one-use local approvals, and non-secret activity auditing on this Mac.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(28)
            .frame(maxWidth: 920, alignment: .leading)
        }
        .background(ObsidianPalette.canvas)
        .preferredColorScheme(ShermanStThemeStore.shared.preferredColorScheme)
        .navigationTitle("Overview")
        .onAppear {
            permissions.refresh()
            hudController.syncWithAuthority()
        }
    }

    private var isTunnelActive: Bool {
        switch connectionManager.tunnelState {
        case .connecting, .connected: true
        case .disconnected, .paused, .error: false
        }
    }

    private var tunnelIconName: String {
        switch connectionManager.tunnelState {
        case .connected: "network"
        case .connecting: "network.badge.shield.half.filled"
        case .paused: "pause.circle"
        case .disconnected: "network.slash"
        case .error: "exclamationmark.triangle"
        }
    }

    private var tunnelIconColor: Color {
        switch connectionManager.tunnelState {
        case .connected: .green
        case .connecting: .orange
        case .paused: .yellow
        case .disconnected: .secondary
        case .error: .red
        }
    }
}
