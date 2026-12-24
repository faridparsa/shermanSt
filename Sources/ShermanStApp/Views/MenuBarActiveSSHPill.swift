import ShermanStCore
import SwiftUI

struct MenuBarActiveSSHDisplayState: Equatable, Sendable {
    let title: String
    let subtitle: String
    let symbolName: String
    let tintHexKey: String
    let isActiveOrAttention: Bool

    var color: Color {
        switch tintHexKey {
        case "emerald": return ObsidianPalette.emerald
        case "amber": return ObsidianPalette.amber
        case "crimson": return ObsidianPalette.crimson
        case "cyan": return ObsidianPalette.cyan
        default: return .secondary
        }
    }

    static func resolve(
        profilesCount: Int,
        selectedProfile: SSHTargetProfile?,
        connectionState: SSHGuestConnectionState
    ) -> MenuBarActiveSSHDisplayState {
        if let profile = selectedProfile {
            let shortAlias = String(profile.alias.prefix(14))
            switch connectionState {
            case .connected:
                return MenuBarActiveSSHDisplayState(
                    title: "SSH · \(shortAlias)",
                    subtitle: "\(profile.userAtHost):\(profile.port) · Connected",
                    symbolName: "network",
                    tintHexKey: "emerald",
                    isActiveOrAttention: true
                )
            case .connecting, .bootstrapping:
                return MenuBarActiveSSHDisplayState(
                    title: "SSH · Connecting…",
                    subtitle: "\(profile.alias) (\(profile.userAtHost))",
                    symbolName: "network",
                    tintHexKey: "amber",
                    isActiveOrAttention: true
                )
            case let .error(code, message):
                return MenuBarActiveSSHDisplayState(
                    title: "SSH · Error",
                    subtitle: "\(profile.alias): \(code.rawValue) — \(message)",
                    symbolName: "network.slash",
                    tintHexKey: "crimson",
                    isActiveOrAttention: true
                )
            case .disconnected:
                return MenuBarActiveSSHDisplayState(
                    title: "SSH · \(shortAlias)",
                    subtitle: "\(profile.userAtHost):\(profile.port) · Disconnected",
                    symbolName: "network",
                    tintHexKey: "cyan",
                    isActiveOrAttention: true
                )
            }
        }

        if profilesCount > 0 {
            return MenuBarActiveSSHDisplayState(
                title: "SSH Ready",
                subtitle: "\(profilesCount) SSH target(s) configured",
                symbolName: "network",
                tintHexKey: "cyan",
                isActiveOrAttention: true
            )
        }

        return MenuBarActiveSSHDisplayState(
            title: "No SSH",
            subtitle: "Add a Remote SSH target",
            symbolName: "network",
            tintHexKey: "secondary",
            isActiveOrAttention: false
        )
    }
}

@MainActor
private final class ActiveSSHPopoverState: ObservableObject {
    @Published var isPresented: Bool = false
}

/// Isolated Menu Bar Active SSH Target Status Pill.
/// Observes `SSHGuestConnectionManager` directly inside a leaf view so SSH telemetry ticks
/// never redraw the entire Menu Bar.
struct MenuBarActiveSSHPill: View {
    @ObservedObject var sshConnectionManager: SSHGuestConnectionManager
    @ObservedObject var desktopStore: ObsidianDesktopStore
    let onSwitchMode: (ExecutionTargetMode) -> Void
    @StateObject private var popoverState = ActiveSSHPopoverState()

    private var displayState: MenuBarActiveSSHDisplayState {
        MenuBarActiveSSHDisplayState.resolve(
            profilesCount: sshConnectionManager.profiles.count,
            selectedProfile: sshConnectionManager.selectedProfile,
            connectionState: sshConnectionManager.connectionState
        )
    }

    var body: some View {
        let resolved = displayState
        let pillColor = resolved.color

        Button {
            popoverState.isPresented.toggle()
        } label: {
            HStack(spacing: 5) {
                Circle()
                    .fill(pillColor)
                    .frame(width: 6, height: 6)
                Image(systemName: resolved.symbolName)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(pillColor)
                Text(resolved.title)
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(resolved.isActiveOrAttention ? ObsidianPalette.primaryText : Color.secondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(
                (resolved.isActiveOrAttention ? pillColor : Color.white)
                    .opacity(resolved.isActiveOrAttention ? 0.14 : 0.06),
                in: Capsule()
            )
            .overlay(
                Capsule()
                    .strokeBorder(
                        (resolved.isActiveOrAttention ? pillColor : Color.white)
                            .opacity(resolved.isActiveOrAttention ? 0.38 : 0.14),
                        lineWidth: 1
                    )
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .help("\(resolved.subtitle) — Click to manage or switch Remote SSH targets")
        .popover(isPresented: $popoverState.isPresented, arrowEdge: .top) {
            sshPopoverContent
        }
    }

    private var sshPopoverContent: some View {
        let resolved = displayState
        let activeProfile = sshConnectionManager.selectedProfile
        let isBusy = sshConnectionManager.connectionState == .connecting || sshConnectionManager.connectionState == .bootstrapping

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: resolved.symbolName)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(resolved.color)
                VStack(alignment: .leading, spacing: 2) {
                    Text(activeProfile?.alias ?? "NO REMOTE SSH TARGET")
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                    Text(resolved.subtitle)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer()
                if sshConnectionManager.isConnected {
                    Text(sshConnectionManager.capabilities.screen ? "X11" : "HEADLESS")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundStyle(ObsidianPalette.emerald)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(ObsidianPalette.emerald.opacity(0.14), in: Capsule())
                        .overlay(Capsule().strokeBorder(ObsidianPalette.emerald.opacity(0.35), lineWidth: 1))
                }
            }

            if let activeProfile {
                HStack(spacing: 6) {
                    Text(activeProfile.authMethod.displayName)
                    Text("·")
                    Text(activeProfile.pinnedRemoteRoot)
                }
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)

                HStack(spacing: 6) {
                    if sshConnectionManager.isConnected {
                        Button {
                            Task { await sshConnectionManager.disconnect() }
                        } label: {
                            Label("Disconnect", systemImage: "xmark.circle.fill")
                                .font(.caption2.weight(.semibold))
                                .lineLimit(1)
                        }
                        .buttonStyle(.obsidian(tint: ObsidianPalette.crimson, compact: true))
                        .focusEffectDisabled()
                    } else {
                        Button {
                            Task {
                                await sshConnectionManager.connect(profile: activeProfile)
                                if sshConnectionManager.isConnected {
                                    onSwitchMode(.remoteSSH)
                                }
                            }
                        } label: {
                            Label(isBusy ? "Connecting…" : "Connect", systemImage: "bolt.fill")
                                .font(.caption2.weight(.semibold))
                                .lineLimit(1)
                        }
                        .buttonStyle(.obsidian(tint: ObsidianPalette.emerald, prominent: true, compact: true))
                        .focusEffectDisabled()
                        .disabled(isBusy)
                    }

                    Button {
                        popoverState.isPresented = false
                        onSwitchMode(.remoteSSH)
                        _ = desktopStore.openOrFocusApp(.liveScreenFeed)
                    } label: {
                        Label("Live Feed", systemImage: "display")
                            .font(.caption2)
                            .lineLimit(1)
                    }
                    .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, compact: true))
                    .focusEffectDisabled()

                    Button {
                        popoverState.isPresented = false
                        sshConnectionManager.openOnboarding(editing: activeProfile)
                    } label: {
                        Label("Edit", systemImage: "pencil")
                            .font(.caption2)
                            .lineLimit(1)
                    }
                    .buttonStyle(.obsidian(compact: true))
                    .focusEffectDisabled()
                }
            }

            if !sshConnectionManager.profiles.isEmpty {
                Divider().overlay(ObsidianPalette.hairline)
                Text("// SAVED SSH TARGETS (\(sshConnectionManager.profiles.count))")
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundStyle(.secondary)

                ScrollView {
                    VStack(spacing: 4) {
                        ForEach(sshConnectionManager.profiles) { profile in
                            sshProfileRow(profile)
                        }
                    }
                }
                .frame(maxHeight: 168)
            }

            Divider().overlay(ObsidianPalette.hairline)

            HStack(spacing: 8) {
                Button {
                    popoverState.isPresented = false
                    desktopStore.openStudio(tab: .remoteSSH)
                } label: {
                    Label("Manage in Studio", systemImage: "network")
                        .font(.caption2.weight(.semibold))
                        .lineLimit(1)
                }
                .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, compact: true))
                .focusEffectDisabled()

                Spacer()

                Button {
                    popoverState.isPresented = false
                    sshConnectionManager.openOnboarding(editing: nil)
                } label: {
                    Label("+ Add Target", systemImage: "plus")
                        .font(.caption2.weight(.semibold))
                        .lineLimit(1)
                }
                .buttonStyle(.obsidian(tint: ObsidianPalette.emerald, prominent: true, compact: true))
                .focusEffectDisabled()
            }
        }
        .padding(12)
        .frame(width: 340)
        .background(ObsidianPalette.canvas)
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(ObsidianPalette.emerald.opacity(0.28), lineWidth: 1)
        )
        .preferredColorScheme(ShermanStThemeStore.shared.preferredColorScheme)
    }

    @ViewBuilder
    private func sshProfileRow(_ profile: SSHTargetProfile) -> some View {
        let isSelected = sshConnectionManager.selectedTargetID == profile.id
        let isConnectedTarget = isSelected && sshConnectionManager.isConnected

        HStack(spacing: 7) {
            Button {
                Task { await sshConnectionManager.selectProfile(id: profile.id) }
            } label: {
                HStack(spacing: 7) {
                    Circle()
                        .fill(isConnectedTarget ? ObsidianPalette.emerald : (isSelected ? ObsidianPalette.cyan : Color.secondary.opacity(0.4)))
                        .frame(width: 6, height: 6)
                    Image(systemName: "network")
                        .font(.caption2)
                        .foregroundStyle(isConnectedTarget ? ObsidianPalette.emerald : ObsidianPalette.cyan)
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 5) {
                            Text(profile.alias)
                                .font(.system(size: 11, weight: .semibold))
                                .lineLimit(1)
                            if isSelected {
                                Text("DEFAULT")
                                    .font(.system(size: 8, weight: .bold, design: .monospaced))
                                    .foregroundStyle(ObsidianPalette.cyan)
                            }
                        }
                        Text("\(profile.userAtHost)\(profile.port == 22 ? "" : ":\(profile.port)")")
                            .font(.system(size: 9, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()

            if !isConnectedTarget {
                Button {
                    Task {
                        await sshConnectionManager.connect(profile: profile)
                        if sshConnectionManager.isConnected {
                            onSwitchMode(.remoteSSH)
                        }
                    }
                } label: {
                    Image(systemName: "bolt.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(ObsidianPalette.emerald)
                        .padding(4)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .help("Connect to \(profile.alias)")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            (isSelected ? ObsidianPalette.emerald : Color.white)
                .opacity(isSelected ? 0.12 : 0.04),
            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder((isSelected ? ObsidianPalette.emerald : Color.white).opacity(isSelected ? 0.35 : 0.08), lineWidth: 1)
        )
    }
}
