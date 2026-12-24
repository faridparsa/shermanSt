import ShermanStCore
import SwiftUI

#if arch(arm64)
struct MenuBarActiveVMDisplayState: Equatable, Sendable {
    let title: String
    let subtitle: String
    let symbolName: String
    let tintHexKey: String
    let isActiveOrAttention: Bool
    let vsockConnected: Bool

    var color: Color {
        switch tintHexKey {
        case "emerald": return ObsidianPalette.emerald
        case "amber": return ObsidianPalette.amber
        case "crimson": return ObsidianPalette.crimson
        case "cyan": return ObsidianPalette.cyan
        case "teal": return ObsidianPalette.teal
        case "indigo": return Color.indigo
        default: return .secondary
        }
    }

    static func resolve(
        vmsCount: Int,
        runningVM: AgentVMManifest?,
        selectedVM: AgentVMManifest?,
        vmState: AgentVMManager.VMState,
        guestAgentConnected: Bool,
        isStorageMounted: Bool
    ) -> MenuBarActiveVMDisplayState {
        guard isStorageMounted else {
            return MenuBarActiveVMDisplayState(
                title: "VM Offline",
                subtitle: "VM storage volume is unmounted",
                symbolName: "externaldrive.badge.xmark",
                tintHexKey: "amber",
                isActiveOrAttention: true,
                vsockConnected: false
            )
        }

        if let runningVM {
            switch vmState {
            case .running:
                return MenuBarActiveVMDisplayState(
                    title: "\(runningVM.osFamily.shortName) · Running",
                    subtitle: "\(runningVM.name) (\(runningVM.osVersionLabel))",
                    symbolName: runningVM.osFamily.sfSymbol,
                    tintHexKey: "emerald",
                    isActiveOrAttention: true,
                    vsockConnected: guestAgentConnected
                )
            case .paused:
                return MenuBarActiveVMDisplayState(
                    title: "\(runningVM.osFamily.shortName) · Paused",
                    subtitle: "\(runningVM.name) (\(runningVM.osVersionLabel))",
                    symbolName: runningVM.osFamily.sfSymbol,
                    tintHexKey: "amber",
                    isActiveOrAttention: true,
                    vsockConnected: guestAgentConnected
                )
            case .starting, .stopping:
                return MenuBarActiveVMDisplayState(
                    title: "\(runningVM.osFamily.shortName) · \(vmState == .starting ? "Booting" : "Stopping")",
                    subtitle: runningVM.name,
                    symbolName: runningVM.osFamily.sfSymbol,
                    tintHexKey: "amber",
                    isActiveOrAttention: true,
                    vsockConnected: false
                )
            default:
                break
            }
        }

        if vmState == .downloadingRestoreImage || vmState == .installingMacOS {
            return MenuBarActiveVMDisplayState(
                title: "VM Installing…",
                subtitle: selectedVM?.name ?? "Provisioning new VM",
                symbolName: "arrow.down.circle.fill",
                tintHexKey: "amber",
                isActiveOrAttention: true,
                vsockConnected: false
            )
        }

        if let selectedVM {
            let isErr = vmState == .error
            return MenuBarActiveVMDisplayState(
                title: isErr ? "\(selectedVM.osFamily.shortName) · Error" : "\(selectedVM.osFamily.shortName) · Stopped",
                subtitle: "\(selectedVM.name) (\(selectedVM.osVersionLabel))",
                symbolName: selectedVM.osFamily.sfSymbol,
                tintHexKey: isErr ? "crimson" : selectedVM.osFamily.accentColorKey,
                isActiveOrAttention: true,
                vsockConnected: false
            )
        }

        if vmsCount > 0 {
            return MenuBarActiveVMDisplayState(
                title: "VM Ready",
                subtitle: "\(vmsCount) VM(s) configured",
                symbolName: "server.rack",
                tintHexKey: "cyan",
                isActiveOrAttention: true,
                vsockConnected: false
            )
        }

        return MenuBarActiveVMDisplayState(
            title: "No VM",
            subtitle: "Create macOS or Linux Agent VM",
            symbolName: "server.rack",
            tintHexKey: "secondary",
            isActiveOrAttention: false,
            vsockConnected: false
        )
    }
}

private final class ActiveVMPopoverState: ObservableObject {
    @Published var isPresented: Bool = false
}

/// Isolated Menu Bar Active VM Status Pill.
/// Observes `AgentVMManager` directly inside a leaf view so VM ticks never redraw the entire Menu Bar.
struct MenuBarActiveVMPill: View {
    @ObservedObject var agentVMManager: AgentVMManager
    @ObservedObject var projectWorkspaceManager: ProjectWorkspaceManager
    @ObservedObject var desktopStore: ObsidianDesktopStore
    @StateObject private var popoverState = ActiveVMPopoverState()

    private var displayState: MenuBarActiveVMDisplayState {
        MenuBarActiveVMDisplayState.resolve(
            vmsCount: agentVMManager.vms.count,
            runningVM: agentVMManager.runningVM,
            selectedVM: agentVMManager.selectedVM,
            vmState: agentVMManager.vmState,
            guestAgentConnected: agentVMManager.guestAgentConnected,
            isStorageMounted: agentVMManager.storageInfo.isMounted
        )
    }

    private var isActiveVMSelectedAsPinned: Bool {
        guard let active = agentVMManager.activeVM,
              let pinnedID = projectWorkspaceManager.activeProject.pinnedVMID else {
            return false
        }
        return active.id == pinnedID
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
                if isActiveVMSelectedAsPinned {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 8))
                        .foregroundStyle(ObsidianPalette.amber)
                }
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
        }
        .buttonStyle(.plain)
        .help("\(resolved.subtitle) — Click to manage or switch Agent VMs")
        .popover(isPresented: $popoverState.isPresented, arrowEdge: .top) {
            vmPopoverContent
        }
    }

    private var vmPopoverContent: some View {
        let resolved = displayState
        let activeVM = agentVMManager.activeVM

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: resolved.symbolName)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(resolved.color)
                VStack(alignment: .leading, spacing: 2) {
                    Text(activeVM?.name ?? "NO AGENT VM CONFIGURED")
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                    Text(resolved.subtitle)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                if resolved.vsockConnected {
                    Text("VSOCK")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundStyle(ObsidianPalette.emerald)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(ObsidianPalette.emerald.opacity(0.14), in: Capsule())
                        .overlay(Capsule().strokeBorder(ObsidianPalette.emerald.opacity(0.35), lineWidth: 1))
                }
            }

            if let activeVM {
                HStack(spacing: 6) {
                    Text(activeVM.variant.displayName)
                    Text("·")
                    Text("\(activeVM.hardware.cpuCount) vCPU")
                    Text("·")
                    Text("\(activeVM.hardware.memorySizeGB) GB RAM")
                    Text("·")
                    Text("\(activeVM.hardware.diskSizeGB) GB")
                }
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(.secondary)

                HStack(spacing: 6) {
                    if agentVMManager.vmState == .running {
                        Button {
                            Task { await agentVMManager.pauseVM() }
                        } label: {
                            Label("Pause", systemImage: "pause.fill")
                                .font(.caption2.weight(.semibold))
                        }
                        .buttonStyle(.obsidian(tint: ObsidianPalette.amber, compact: true))

                        Button {
                            Task { await agentVMManager.stopVM(force: false) }
                        } label: {
                            Label("Stop", systemImage: "stop.fill")
                                .font(.caption2.weight(.semibold))
                        }
                        .buttonStyle(.obsidian(tint: ObsidianPalette.crimson, compact: true))
                    } else if agentVMManager.vmState == .paused {
                        Button {
                            Task { await agentVMManager.resumeVM() }
                        } label: {
                            Label("Resume", systemImage: "play.fill")
                                .font(.caption2.weight(.semibold))
                        }
                        .buttonStyle(.obsidian(tint: ObsidianPalette.emerald, prominent: true, compact: true))

                        Button {
                            Task { await agentVMManager.stopVM(force: false) }
                        } label: {
                            Label("Stop", systemImage: "stop.fill")
                                .font(.caption2.weight(.semibold))
                        }
                        .buttonStyle(.obsidian(tint: ObsidianPalette.crimson, compact: true))
                    } else if agentVMManager.isVMInstalled &&
                                agentVMManager.vmState != .starting &&
                                agentVMManager.vmState != .installingMacOS &&
                                agentVMManager.vmState != .downloadingRestoreImage {
                        Button {
                            Task { await agentVMManager.startVM(id: activeVM.id) }
                        } label: {
                            Label("Start VM", systemImage: "play.fill")
                                .font(.caption2.weight(.semibold))
                        }
                        .buttonStyle(.obsidian(tint: ObsidianPalette.emerald, prominent: true, compact: true))
                    }

                    Button {
                        popoverState.isPresented = false
                        _ = desktopStore.openOrFocusApp(.liveScreenFeed)
                    } label: {
                        Label("Live Screen", systemImage: "display")
                            .font(.caption2)
                    }
                    .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, compact: true))
                }
            }

            if !agentVMManager.vms.isEmpty {
                Divider().overlay(ObsidianPalette.hairline)
                Text("// SAVED VIRTUAL MACHINES (\(agentVMManager.vms.count))")
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundStyle(.secondary)

                ScrollView {
                    VStack(spacing: 4) {
                        ForEach(agentVMManager.vms) { vm in
                            vmRow(vm)
                        }
                    }
                }
                .frame(maxHeight: 168)
            }

            Divider().overlay(ObsidianPalette.hairline)

            HStack(spacing: 8) {
                Button {
                    popoverState.isPresented = false
                    desktopStore.openStudio(tab: .vms)
                } label: {
                    Label("Open Studio", systemImage: "server.rack")
                        .font(.caption2.weight(.semibold))
                }
                .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, compact: true))

                Spacer()

                Button {
                    popoverState.isPresented = false
                    agentVMManager.requestOpenCreateVMSheet = true
                    _ = desktopStore.openOrFocusApp(.vmAndDisplayStudio)
                } label: {
                    Label("+ New VM", systemImage: "plus")
                        .font(.caption2.weight(.semibold))
                }
                .buttonStyle(.obsidian(tint: ObsidianPalette.emerald, prominent: true, compact: true))
            }
        }
        .padding(12)
        .frame(width: 340)
        .background(ObsidianPalette.canvas)
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(ObsidianPalette.cyan.opacity(0.25), lineWidth: 1)
        )
        .preferredColorScheme(ShermanStThemeStore.shared.preferredColorScheme)
    }

    @ViewBuilder
    private func vmRow(_ vm: AgentVMManifest) -> some View {
        let isRunning = agentVMManager.runningVMID == vm.id && agentVMManager.vmState == .running
        let isSelected = agentVMManager.selectedVMID == vm.id
        let isPinned = projectWorkspaceManager.activeProject.pinnedVMID == vm.id

        HStack(spacing: 7) {
            Button {
                agentVMManager.selectVM(id: vm.id)
            } label: {
                HStack(spacing: 7) {
                    Circle()
                        .fill(isRunning ? ObsidianPalette.emerald : (isSelected ? ObsidianPalette.cyan : Color.secondary.opacity(0.4)))
                        .frame(width: 6, height: 6)
                    Image(systemName: vm.osFamily.sfSymbol)
                        .font(.caption2)
                        .foregroundStyle(ObsidianPalette.cyan)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(vm.name)
                            .font(.system(size: 11, weight: .semibold))
                            .lineLimit(1)
                        Text("\(vm.osVersionLabel) · \(vm.variant.displayName)")
                            .font(.system(size: 9, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                let nextPinned = isPinned ? nil : vm.id
                projectWorkspaceManager.setPinnedVM(
                    projectID: projectWorkspaceManager.activeProject.id,
                    vmID: nextPinned
                )
            } label: {
                Image(systemName: isPinned ? "pin.fill" : "pin")
                    .font(.system(size: 10))
                    .foregroundStyle(isPinned ? ObsidianPalette.amber : Color.secondary.opacity(0.75))
            }
            .buttonStyle(.plain)
            .help(isPinned ? "Unpin VM from project '\(projectWorkspaceManager.activeProject.name)'" : "Pin VM to project '\(projectWorkspaceManager.activeProject.name)'")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            (isSelected ? ObsidianPalette.cyan : Color.white)
                .opacity(isSelected ? 0.12 : 0.04),
            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder((isSelected ? ObsidianPalette.cyan : Color.white).opacity(isSelected ? 0.35 : 0.08), lineWidth: 1)
        )
    }
}
#endif
