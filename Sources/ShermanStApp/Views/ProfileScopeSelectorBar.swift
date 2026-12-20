import ShermanStCore
import SwiftUI

@MainActor
private final class ScopeSelectorBannerModel: ObservableObject {
    @Published var statusNote: String? = nil
}

/// Reusable Obsidian-styled `[ Connection ▾ ] → [ Target ▾ ]` scope bar used across
/// Settings, Access Control, Quick Settings, and Workspace so users always know
/// and switch which `(ConnectionID, TargetID)` pair they are inspecting or editing.
///
/// Zero `@State` macros; zero stock SwiftUI controls.
struct ProfileScopeSelectorBar: View {
    @ObservedObject var scopeState: ProfileScopeUIState = .shared
    @ObservedObject var scopeStore: ScopedProfileStore = .shared
    var connectionManager: ControlPlaneConnectionManager? = nil
    var sshConnectionManager: SSHGuestConnectionManager? = nil
    #if arch(arm64)
    var agentVMManager: AgentVMManager? = nil
    #endif
    var defaultProjectSlug: String? = nil
    var compact: Bool = false
    var showLifecycleActions: Bool = true

    @StateObject private var localModel = ScopeSelectorBannerModel()

    private var availableConnections: [ConnectionID] {
        scopeStore.knownConnections(
            detectedClients: SupportedAIClient.allCases,
            httpClients: connectionManager?.namedHTTPClients,
            tunnelID: connectionManager?.tunnelID
        )
    }

    private var availableTargets: [TargetID] {
        let sshProfiles = sshConnectionManager?.profiles
        #if arch(arm64)
        let vms = agentVMManager?.vms
        #else
        let vms: [AgentVMManifest]? = nil
        #endif
        return scopeStore.availableTargets(sshProfiles: sshProfiles, agentVMs: vms)
    }

    private func connectionLabel(_ connID: ConnectionID) -> String {
        let httpClients = connectionManager?.namedHTTPClients
        return scopeStore.shortDisplayName(for: connID, httpClients: httpClients)
    }

    private func connectionFullLabel(_ connID: ConnectionID) -> String {
        let httpClients = connectionManager?.namedHTTPClients
        return scopeStore.fullDisplayName(for: connID, httpClients: httpClients)
    }

    private func targetLabel(_ targetID: TargetID) -> String {
        let sshProfiles = sshConnectionManager?.profiles
        #if arch(arm64)
        let vms = agentVMManager?.vms
        #else
        let vms: [AgentVMManifest]? = nil
        #endif
        return scopeStore.shortDisplayName(for: targetID, sshProfiles: sshProfiles, agentVMs: vms)
    }

    private func targetFullLabel(_ targetID: TargetID) -> String {
        let sshProfiles = sshConnectionManager?.profiles
        #if arch(arm64)
        let vms = agentVMManager?.vms
        #else
        let vms: [AgentVMManifest]? = nil
        #endif
        return scopeStore.fullDisplayName(for: targetID, sshProfiles: sshProfiles, agentVMs: vms)
    }

    private var selectedConnectionTint: Color {
        switch scopeState.selectedConnectionID.kind.accentColorKey {
        case "emerald": return ObsidianPalette.emerald
        case "amber": return ObsidianPalette.amber
        case "teal": return ObsidianPalette.teal
        default: return ObsidianPalette.cyan
        }
    }

    private var selectedTargetTint: Color {
        switch scopeState.selectedTargetID.kind.executionTargetMode {
        case .hostMac: return ObsidianPalette.amber
        case .virtualDisplay: return ObsidianPalette.teal
        case .agentVM: return ObsidianPalette.cyan
        case .remoteSSH: return ObsidianPalette.emerald
        }
    }

    private func targetSymbol(_ targetID: TargetID) -> String {
        switch targetID.kind {
        case .localMac: return "desktopcomputer"
        case .virtualDisplay: return "display.2"
        case .agentVM: return "cpu.fill"
        case .remoteSSH: return "network.badge.shield.half.filled"
        }
    }

    var body: some View {
        let _ = scopeStore.revision
        let scopeID = scopeState.selectedScopeID
        let posture = scopeStore.postureSummary(for: scopeID)
        let routing = scopeStore.routingConfig(for: scopeState.selectedConnectionID)
        let postureTint: Color = posture.isStrict ? ObsidianPalette.amber : ObsidianPalette.emerald

        VStack(alignment: .leading, spacing: compact ? 6 : 8) {
            HStack(spacing: compact ? 6 : 8) {
                if !compact {
                    Text("// PROFILE SCOPE")
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(ObsidianPalette.cyan)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }

                // [ Connection ▾ ]
                ObsidianDropdownMenuButton(
                    title: connectionLabel(scopeState.selectedConnectionID),
                    symbol: scopeState.selectedConnectionID.kind.sfSymbol,
                    tint: selectedConnectionTint,
                    compact: true,
                    menuTitle: "Select AI Connection",
                    minWidth: 260
                ) {
                    var items: [ObsidianContextMenuItem] = [
                        .section(id: "scope.conn.header", title: "AI Connections")
                    ]
                    for conn in availableConnections {
                        let connRouting = scopeStore.routingConfig(for: conn)
                        let sub = connRouting.mode == .pinned
                            ? "Pinned → \(targetLabel(connRouting.pinnedTargetID))"
                            : "Multi-Target (\(connRouting.allowedTargetIDs.count) targets)"
                        items.append(
                            .action(
                                id: "scope.conn.\(conn.rawValue)",
                                title: connectionFullLabel(conn),
                                subtitle: sub,
                                symbol: conn.kind.sfSymbol,
                                tint: ObsidianPalette.cyan,
                                isChecked: conn == scopeState.selectedConnectionID
                            ) {
                                scopeState.focus(connectionID: conn)
                                scopeState.focus(targetID: connRouting.activeTargetID)
                            }
                        )
                    }
                    return items
                }
                .help(connectionFullLabel(scopeState.selectedConnectionID))

                Image(systemName: "arrow.right")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.secondary)

                // [ Target ▾ ]
                ObsidianDropdownMenuButton(
                    title: targetLabel(scopeState.selectedTargetID),
                    symbol: targetSymbol(scopeState.selectedTargetID),
                    tint: selectedTargetTint,
                    compact: true,
                    menuTitle: "Select Target Machine",
                    minWidth: 260
                ) {
                    var items: [ObsidianContextMenuItem] = [
                        .section(id: "scope.tgt.header", title: "Destinations for \(connectionLabel(scopeState.selectedConnectionID))")
                    ]
                    for tgt in availableTargets {
                        let pairScope = ProfileScopeID(connectionID: scopeState.selectedConnectionID, targetID: tgt)
                        let pairPosture = scopeStore.postureSummary(for: pairScope)
                        let isAllowed = (routing.mode == .pinned)
                            ? (routing.pinnedTargetID == tgt)
                            : routing.allowedTargetIDs.contains(tgt)
                        let sub = isAllowed
                            ? pairPosture.label
                            : "\(pairPosture.label) · Not in Allowed Destinations"
                        items.append(
                            .action(
                                id: "scope.tgt.\(tgt.rawValue)",
                                title: targetFullLabel(tgt),
                                subtitle: sub,
                                symbol: targetSymbol(tgt),
                                tint: isAllowed ? ObsidianPalette.emerald : ObsidianPalette.amber,
                                isChecked: tgt == scopeState.selectedTargetID
                            ) {
                                scopeState.focus(targetID: tgt)
                            }
                        )
                    }
                    return items
                }
                .help(targetFullLabel(scopeState.selectedTargetID))

                // Posture Pill
                Text(posture.label)
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .foregroundStyle(postureTint)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(postureTint.opacity(0.12), in: Capsule())
                    .overlay(Capsule().strokeBorder(postureTint.opacity(0.32), lineWidth: 1))

                Spacer(minLength: 4)

                if showLifecycleActions {
                    // Preset ▾
                    ObsidianDropdownMenuButton(
                        title: "Preset",
                        symbol: "wand.and.stars",
                        tint: ObsidianPalette.teal,
                        compact: true,
                        menuTitle: "Apply Starter Preset",
                        minWidth: 230
                    ) {
                        var items: [ObsidianContextMenuItem] = [
                            .section(id: "preset.sec", title: "Starter Presets")
                        ]
                        for preset in ProfileStarterPreset.allCases {
                            items.append(
                                .action(
                                    id: "preset.\(preset.rawValue)",
                                    title: preset.displayName,
                                    subtitle: preset.summary,
                                    symbol: "slider.horizontal.3",
                                    tint: preset == .strictDefault ? ObsidianPalette.amber : ObsidianPalette.emerald
                                ) {
                                    scopeStore.applyPreset(preset, to: scopeID, defaultProjectSlug: defaultProjectSlug)
                                    localModel.statusNote = "Applied '\(preset.displayName)' to \(connectionLabel(scopeID.connectionID)) → \(targetLabel(scopeID.targetID))."
                                }
                            )
                        }
                        return items
                    }

                    // Clone from ▾
                    ObsidianDropdownMenuButton(
                        title: "Clone…",
                        symbol: "doc.on.doc",
                        tint: ObsidianPalette.cyan,
                        compact: true,
                        menuTitle: "Clone Permissions From…",
                        minWidth: 250
                    ) {
                        let candidates = scopeStore.profiles.values
                            .filter { $0.scopeID != scopeID && !$0.isStrictDefaultPosture }
                            .sorted { $0.scopeID.rawValue < $1.scopeID.rawValue }
                        if candidates.isEmpty {
                            return [
                                .action(
                                    id: "clone.none",
                                    title: "No configured profiles to clone yet",
                                    symbol: "lock.fill",
                                    isDisabled: true
                                ) {}
                            ]
                        }
                        var items: [ObsidianContextMenuItem] = [
                            .section(id: "clone.sec", title: "Copy Rules Into Current Pair")
                        ]
                        for candidate in candidates {
                            let shortTitle = "\(connectionLabel(candidate.scopeID.connectionID)) → \(targetLabel(candidate.scopeID.targetID))"
                            let fullTitle = "\(connectionFullLabel(candidate.scopeID.connectionID)) → \(targetFullLabel(candidate.scopeID.targetID))"
                            items.append(
                                .action(
                                    id: "clone.\(candidate.scopeID.storageKey)",
                                    title: fullTitle,
                                    subtitle: candidate.postureSummary,
                                    symbol: "doc.on.doc.fill",
                                    tint: ObsidianPalette.cyan
                                ) {
                                    scopeStore.cloneProfile(from: candidate.scopeID, to: scopeID)
                                    localModel.statusNote = "Cloned permissions from \(shortTitle)."
                                }
                            )
                        }
                        return items
                    }

                    ObsidianActionButton(
                        title: "Reset",
                        symbol: "arrow.counterclockwise",
                        tint: ObsidianPalette.amber,
                        compact: true
                    ) {
                        scopeStore.resetToStrict(scopeID: scopeID)
                        localModel.statusNote = "Reset \(connectionLabel(scopeID.connectionID)) → \(targetLabel(scopeID.targetID)) to Strict Default-Deny."
                    }
                    .help("Lock this (Connection, Target) profile back to Strict Default-Deny")
                }
            }

            if let note = localModel.statusNote, !note.isEmpty, !compact {
                Text(note)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(ObsidianPalette.teal)
            }
        }
        .padding(.horizontal, compact ? 9 : 12)
        .padding(.vertical, compact ? 6 : 9)
        .background(ObsidianPalette.canvas.opacity(0.82), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(ObsidianPalette.cyan.opacity(0.24), lineWidth: 1)
        )
    }
}
