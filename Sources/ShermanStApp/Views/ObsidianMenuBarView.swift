import AppKit
import ShermanStCore
import SwiftUI

struct ObsidianMenuBarAnchorKey: PreferenceKey {
    static let defaultValue: [String: CGFloat] = [:]
    static func reduce(value: inout [String: CGFloat], nextValue: () -> [String: CGFloat]) {
        value.merge(nextValue(), uniquingKeysWith: { $1 })
    }
}

@MainActor
private final class ObsidianMenuBarViewModel: ObservableObject {
    @Published var isSaveLayoutPopoverPresented: Bool = false
    @Published var saveLayoutDraft: String = ""
}

struct ObsidianMenuBarView: View {
    @ObservedObject var desktopStore: ObsidianDesktopStore
    @ObservedObject var layoutStore: WorkspaceLayoutStore
    @ObservedObject var menuController: ObsidianMenuOverlayController
    let connectionManager: ControlPlaneConnectionManager
    let hudController: SupervisionHUDController
    let miniHUDController: MiniSupervisionHUDController
    let projectWorkspaceManager: ProjectWorkspaceManager
    let approvalCenterModel: LocalApprovalCenterModel
    let selectedMode: ExecutionTargetMode
    let onSwitchMode: (ExecutionTargetMode) -> Void
    let onOpenReadinessChecklist: () -> Void
    let connectionPopoverBuilder: () -> AnyView
    var sshConnectionManager: SSHGuestConnectionManager? = nil
    #if arch(arm64)
    var agentVMManager: AgentVMManager? = nil
    #endif

    @StateObject private var model = ObsidianMenuBarViewModel()

    private static let clockFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    var body: some View {
        HStack(spacing: 10) {
            leftMenus
            Spacer(minLength: 8)
            rightSystemTray
        }
        .padding(.horizontal, 12)
        .frame(height: 30)
        .background(ObsidianPalette.canvas.opacity(0.94))
        .background(.ultraThinMaterial)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(ObsidianPalette.cyan.opacity(0.20))
                .frame(height: 1)
        }
    }

    // MARK: - Left Menus (Obsidian Custom Dropdown Triggers)

    private var leftMenus: some View {
        HStack(spacing: 6) {
            obsidianBarTrigger(id: "bar.sherman") {
                Image(systemName: "shield.lefthalf.filled")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(selectedMode.modeAccentColor)
            }
            .help("Sherman St Menu (About, Readiness, Settings, Reset, Quit)")

            Text(desktopStore.focusedWindow?.appKind.title ?? "Sherman OS")
                .font(.system(size: 11.5, weight: .bold))
                .foregroundStyle(ObsidianPalette.primaryText)
                .lineLimit(1)
                .padding(.horizontal, 4)

            obsidianBarTrigger(id: "bar.file") {
                Text("File")
                    .font(.system(size: 11.5, weight: .medium))
            }

            obsidianBarTrigger(id: "bar.view") {
                Text("View")
                    .font(.system(size: 11.5, weight: .medium))
            }

            obsidianBarTrigger(id: "bar.window") {
                Text("Window")
                    .font(.system(size: 11.5, weight: .medium))
            }

            obsidianBarTrigger(id: "bar.layouts") {
                Text("Layouts")
                    .font(.system(size: 11.5, weight: .medium))
            }
            .popover(isPresented: $model.isSaveLayoutPopoverPresented, arrowEdge: .bottom) {
                saveLayoutPopoverContent
            }

            obsidianBarTrigger(id: "bar.help") {
                Text("Help")
                    .font(.system(size: 11.5, weight: .medium))
            }
        }
    }

    private func obsidianBarTrigger<Label: View>(
        id: String,
        @ViewBuilder label: () -> Label
    ) -> some View {
        let isOpen = menuController.openMenuBarDropdownID == id
        return Button {
            menuController.toggleMenuBarDropdown(id)
        } label: {
            label()
                .foregroundStyle(isOpen ? ObsidianPalette.cyan : ObsidianPalette.primaryText.opacity(0.88))
                .padding(.horizontal, 7)
                .padding(.vertical, 3.5)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(isOpen ? ObsidianPalette.cyan.opacity(0.16) : Color.clear)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .stroke(isOpen ? ObsidianPalette.cyan.opacity(0.45) : Color.clear, lineWidth: 1)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .background(
            GeometryReader { geo in
                Color.clear.preference(
                    key: ObsidianMenuBarAnchorKey.self,
                    value: [id: geo.frame(in: .named("obsidianDesktopRoot")).minX]
                )
            }
        )
    }

    func dropdownItems(for barID: String) -> [ObsidianContextMenuItem] {
        switch barID {
        case "bar.sherman":
            var items: [ObsidianContextMenuItem] = [
                .action(id: "sherman.about", title: "About Sherman St", symbol: "shield.lefthalf.filled", tint: ObsidianPalette.cyan) {
                    desktopStore.isAboutPresented = true
                },
                .action(id: "sherman.readiness", title: "System Readiness Checklist…", symbol: "checklist") {
                    onOpenReadinessChecklist()
                },
                .action(id: "sherman.atmosphere", title: "Open Atmosphere…", symbol: "sparkles", tint: ObsidianPalette.cyan) {
                    _ = desktopStore.openOrFocusApp(.atmosphere)
                },
                .divider(id: "sherman.div1"),
                .action(id: "sherman.settings", title: "Settings…", shortcut: "⌘,", symbol: "gearshape.fill") {
                    desktopStore.openSettings(section: .desktopAppearance)
                },
                .action(id: "sherman.reset", title: "Reset Desktop Layout", symbol: "arrow.counterclockwise") {
                    desktopStore.resetDefaultLayout()
                },
                .divider(id: "sherman.div2"),
                .section(id: "sherman.secMode", title: "Workspace Mode")
            ]
            for mode in WorkspaceCanvasMode.allCases {
                items.append(
                    .action(
                        id: "sherman.ws.\(mode.rawValue)",
                        title: mode.displayName,
                        symbol: mode == .obsidianDesktop ? "macwindow.on.rectangle" : "rectangle.split.2x1",
                        isChecked: layoutStore.canvasMode == mode
                    ) {
                        layoutStore.canvasMode = mode
                    }
                )
            }
            items.append(.divider(id: "sherman.div3"))
            items.append(.action(id: "sherman.quit", title: "Quit Sherman St", shortcut: "⌘Q", symbol: "power", isDestructive: true) {
                NSApp.terminate(nil)
            })
            return items

        case "bar.file":
            return [
                .action(id: "file.newrun", title: "New Run in \(projectWorkspaceManager.activeProject.name)", symbol: "plus.circle.fill", tint: ObsidianPalette.teal) {
                    _ = projectWorkspaceManager.startNewRun(mode: selectedMode)
                },
                .action(id: "file.completerun", title: "Complete Active Run", symbol: "checkmark.circle", isDisabled: projectWorkspaceManager.activeRun == nil) {
                    projectWorkspaceManager.completeActiveRun()
                },
                .divider(id: "file.div1"),
                .action(id: "file.projects", title: "Open Projects & Files", symbol: "folder.fill.badge.gearshape", tint: ObsidianPalette.teal) {
                    _ = desktopStore.openOrFocusApp(.projectsAndFiles)
                },
                .action(id: "file.bench", title: "Open Prompt & Test Bench", symbol: "text.badge.checkmark", tint: ObsidianPalette.cyan) {
                    _ = desktopStore.openOrFocusApp(.promptTestBench)
                },
                .divider(id: "file.div2"),
                .action(id: "file.closewin", title: "Close Focused Window", shortcut: "⌘W", symbol: "xmark", isDestructive: true, isDisabled: desktopStore.focusedWindowID == nil) {
                    if let focused = desktopStore.focusedWindowID {
                        desktopStore.closeWindow(id: focused)
                    }
                }
            ]

        case "bar.view":
            var items: [ObsidianContextMenuItem] = [
                .section(id: "view.secAppearance", title: "Appearance")
            ]
            for mode in AppAppearanceMode.allCases {
                let symbol: String = {
                    switch mode {
                    case .system: return "circle.lefthalf.filled"
                    case .dark: return "moon.fill"
                    case .light: return "sun.max.fill"
                    }
                }()
                items.append(
                    .action(
                        id: "view.appearance.\(mode.rawValue)",
                        title: mode.displayName,
                        symbol: symbol,
                        tint: ObsidianPalette.cyan,
                        isChecked: ShermanStThemeStore.shared.appearanceMode == mode
                    ) {
                        ShermanStThemeStore.shared.appearanceMode = mode
                    }
                )
            }
            items.append(.divider(id: "view.div1"))
            items.append(.section(id: "view.secWorkspace", title: "Workspace Mode"))
            for wsMode in WorkspaceCanvasMode.allCases {
                items.append(
                    .action(
                        id: "view.ws.\(wsMode.rawValue)",
                        title: wsMode.displayName,
                        symbol: wsMode == .obsidianDesktop ? "macwindow.on.rectangle" : "rectangle.split.2x1",
                        isChecked: layoutStore.canvasMode == wsMode
                    ) {
                        layoutStore.canvasMode = wsMode
                    }
                )
            }
            return items

        case "bar.window":
            let focused = desktopStore.focusedWindow
            let hasFocus = focused != nil
            return [
                .action(id: "win.min", title: "Minimize", shortcut: "⌘M", symbol: "minus.rectangle", isDisabled: !hasFocus) {
                    if let id = focused?.id { desktopStore.minimizeWindow(id: id) }
                },
                .action(id: "win.zoom", title: (focused?.isZoomed == true) ? "Restore Size" : "Zoom", symbol: "arrow.up.left.and.arrow.down.right", isDisabled: !hasFocus || focused?.isLocked == true) {
                    if let id = focused?.id { desktopStore.toggleZoomWindow(id: id) }
                },
                .action(id: "win.shade", title: (focused?.isShaded == true) ? "Expand Window" : "Shade to Header", symbol: (focused?.isShaded == true) ? "chevron.down" : "chevron.up", isDisabled: !hasFocus) {
                    if let id = focused?.id { desktopStore.toggleShadeWindow(id: id) }
                },
                .action(id: "win.lock", title: (focused?.isLocked == true) ? "Unlock Position" : "Lock Position", symbol: (focused?.isLocked == true) ? "lock.open" : "lock.fill", isDisabled: !hasFocus) {
                    if let id = focused?.id { desktopStore.toggleLockWindow(id: id) }
                },
                .divider(id: "win.div1"),
                .action(id: "win.tileL", title: "Tile Window Left", symbol: "rectangle.lefthalf.inset.filled", isDisabled: !hasFocus || focused?.isLocked == true) {
                    if let id = focused?.id { desktopStore.tileWindow(id: id, edge: .left) }
                },
                .action(id: "win.tileR", title: "Tile Window Right", symbol: "rectangle.righthalf.inset.filled", isDisabled: !hasFocus || focused?.isLocked == true) {
                    if let id = focused?.id { desktopStore.tileWindow(id: id, edge: .right) }
                },
                .action(id: "win.center", title: "Center Focused Window", symbol: "rectangle.center.inset.filled", isDisabled: !hasFocus || focused?.isLocked == true) {
                    if let id = focused?.id { desktopStore.centerWindow(id: id) }
                },
                .action(id: "win.cascade", title: "Cascade Windows", symbol: "rectangle.stack", isDisabled: desktopStore.openVisibleWindows.isEmpty) {
                    desktopStore.cascadeWindows()
                },
                .divider(id: "win.div2"),
                .action(id: "win.mc", title: "Mission Control", shortcut: "⌘⇧E", symbol: "square.grid.3x2") {
                    desktopStore.isMissionControlOpen.toggle()
                },
                .action(id: "win.resetOpacity", title: "Reset Window Opacity", symbol: "circle.lefthalf.filled", isDisabled: desktopStore.windows.isEmpty && desktopStore.rememberedOpacities.isEmpty) {
                    desktopStore.resetAllWindowOpacities()
                },
                .action(id: "win.clearMem", title: "Clear Remembered Window Positions", symbol: "trash.slash") {
                    desktopStore.clearRememberedWindowPositions()
                },
                .action(id: "win.closeAll", title: "Close All Windows", symbol: "xmark.square", isDestructive: true, isDisabled: desktopStore.windows.isEmpty) {
                    desktopStore.closeAllWindows()
                }
            ]

        case "bar.layouts":
            var items: [ObsidianContextMenuItem] = [
                .section(id: "lay.secBuiltIn", title: "Built-In Presets")
            ]
            for preset in ObsidianDesktopLayoutPreset.allCases {
                items.append(
                    .action(
                        id: "lay.preset.\(preset.rawValue)",
                        title: preset.displayName,
                        symbol: preset.symbolName,
                        tint: ObsidianPalette.cyan,
                        isChecked: desktopStore.activePresetID == preset.rawValue
                    ) {
                        desktopStore.applyPreset(preset)
                    }
                )
            }
            if !desktopStore.customLayouts.isEmpty {
                items.append(.divider(id: "lay.divCustom"))
                items.append(.section(id: "lay.secCustom", title: "Custom Layouts"))
                for custom in desktopStore.customLayouts {
                    items.append(
                        .action(
                            id: "lay.custom.\(custom.id)",
                            title: custom.name,
                            subtitle: "\(custom.windows.count) windows",
                            symbol: "rectangle.3.group.fill",
                            tint: ObsidianPalette.teal,
                            isChecked: desktopStore.activePresetID == custom.id
                        ) {
                            desktopStore.applyCustomLayout(id: custom.id)
                        }
                    )
                }
            }
            items.append(.divider(id: "lay.divActions"))
            items.append(.action(id: "lay.save", title: "Save Current Layout…", symbol: "square.and.arrow.down", tint: ObsidianPalette.emerald) {
                model.saveLayoutDraft = ""
                model.isSaveLayoutPopoverPresented = true
            })
            if let activePreset = ObsidianDesktopLayoutPreset(rawValue: desktopStore.activePresetID) {
                items.append(.action(id: "lay.clonePreset", title: "Clone '\(activePreset.displayName)' as Custom", symbol: "plus.square.on.square") {
                    let cloned = desktopStore.clonePresetAsCustomLayout(activePreset)
                    desktopStore.applyCustomLayout(id: cloned.id)
                })
            }
            items.append(.action(id: "lay.manage", title: "Edit Layouts in Settings…", symbol: "slider.horizontal.3") {
                desktopStore.openSettings(section: .layouts)
            })
            return items

        case "bar.help":
            return [
                .action(id: "help.docs", title: "Documentation Hub", shortcut: "⌘?", symbol: "book.pages.fill", tint: ObsidianPalette.cyan) {
                    NotificationCenter.default.post(name: SpatialCommandNotifications.openDocumentationHub, object: nil)
                },
                .action(id: "help.setup", title: "Quick Setup Guide", symbol: "list.number", tint: ObsidianPalette.emerald) {
                    NotificationCenter.default.post(name: SpatialCommandNotifications.openQuickSetupGuide, object: nil)
                },
                .action(id: "help.readiness", title: "System Readiness Checklist…", symbol: "checklist", tint: ObsidianPalette.amber) {
                    onOpenReadinessChecklist()
                },
                .divider(id: "help.div1"),
                .action(id: "help.finder", title: "Open Docs Folder in Finder", symbol: "folder") {
                    DocumentationStore.shared.openDocsFolderInFinder()
                }
            ]

        default:
            return []
        }
    }

    private var saveLayoutPopoverContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("// SAVE DESKTOP LAYOUT")
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundStyle(ObsidianPalette.cyan)

            TextField("Layout name (e.g., Audit Setup)", text: $model.saveLayoutDraft)
                .textFieldStyle(.plain)
                .font(.system(size: 12, design: .monospaced))
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .frame(width: 232)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(ObsidianPalette.terminalBg)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .stroke(ObsidianPalette.cyan.opacity(0.30), lineWidth: 1)
                )

            HStack {
                Spacer()
                ObsidianActionButton(title: "Cancel", tint: .secondary, compact: true) {
                    model.isSaveLayoutPopoverPresented = false
                }
                ObsidianActionButton(title: "Save", symbol: "checkmark", tint: ObsidianPalette.emerald, filled: true, compact: true) {
                    _ = desktopStore.saveCustomLayout(name: model.saveLayoutDraft)
                    model.isSaveLayoutPopoverPresented = false
                }
                .disabled(model.saveLayoutDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(14)
        .background(ObsidianPalette.canvas)
        .preferredColorScheme(ShermanStThemeStore.shared.preferredColorScheme)
    }

    // MARK: - Right System Tray (Isolated Leaf Observers)

    private var rightSystemTray: some View {
        HStack(spacing: 8) {
            MenuBarConnectionPill(
                connectionManager: connectionManager,
                connectionPopoverBuilder: connectionPopoverBuilder
            )

            MenuBarProjectPill(
                projectWorkspaceManager: projectWorkspaceManager,
                desktopStore: desktopStore
            )

            #if arch(arm64)
            if let agentVMManager {
                MenuBarActiveVMPill(
                    agentVMManager: agentVMManager,
                    projectWorkspaceManager: projectWorkspaceManager,
                    desktopStore: desktopStore
                )
            }
            #endif

            if let sshConnectionManager {
                MenuBarActiveSSHPill(
                    sshConnectionManager: sshConnectionManager,
                    desktopStore: desktopStore,
                    onSwitchMode: onSwitchMode
                )
            }

            // Compact 4-mode Execution Target switcher
            HStack(spacing: 2) {
                ForEach(ExecutionTargetMode.allCases) { mode in
                    let active = (selectedMode == mode)
                    let pillText: String = {
                        switch mode {
                        case .hostMac: return "Local"
                        case .virtualDisplay: return "Virtual"
                        case .agentVM: return "VM"
                        case .remoteSSH:
                            if let alias = sshConnectionManager?.selectedProfile?.alias, active {
                                return "SSH·\(String(alias.prefix(10)))"
                            }
                            return "SSH"
                        }
                    }()
                    Button {
                        onSwitchMode(mode)
                    } label: {
                        Text(pillText)
                            .font(.system(size: 9.5, weight: active ? .bold : .medium, design: .monospaced))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .foregroundStyle(active ? ObsidianPalette.primaryText : .secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2.5)
                            .background(active ? mode.modeAccentColor.opacity(0.28) : Color.clear, in: Capsule())
                            .overlay(
                                Capsule()
                                    .stroke(active ? mode.modeAccentColor.opacity(0.55) : Color.clear, lineWidth: 1)
                            )
                    }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                    .help("Switch MCP execution mode to \(mode.displayName)")
                }
            }
            .padding(2)
            .background(ObsidianPalette.subtleFill, in: Capsule())

            MenuBarSupervisionBadge(hudController: hudController)

            MenuBarPendingApprovalsBadge(
                approvalCenterModel: approvalCenterModel,
                desktopStore: desktopStore
            )

            MenuBarAssistantToggleButton(
                preferencesStore: AssistantPreferencesStore.shared,
                miniAssistantController: MiniAssistantWindowController.shared
            )

            MenuBarMiniHUDToggleButton(miniHUDController: miniHUDController)

            Button {
                menuController.dismissAll()
                desktopStore.isMissionControlOpen.toggle()
            } label: {
                Image(systemName: "square.grid.3x2")
                    .font(.system(size: 11.5))
                    .foregroundStyle(desktopStore.isMissionControlOpen ? ObsidianPalette.cyan : .secondary)
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .help("Toggle Mission Control (⌘⇧E)")

            Button {
                menuController.dismissAll()
                desktopStore.isSpotlightOpen.toggle()
            } label: {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11.5))
                    .foregroundStyle(desktopStore.isSpotlightOpen ? ObsidianPalette.cyan : .secondary)
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .help("Open Sherman Spotlight (⌘K)")

            MenuBarKillSwitchPill(hudController: hudController)

            TimelineView(.periodic(from: .now, by: 15)) { context in
                Text(Self.clockFormatter.string(from: context.date))
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Isolated Menu Bar Leaf Views (Zero Desktop Flicker)

@MainActor
private final class ConnectionPopoverState: ObservableObject {
    @Published var isPresented: Bool = false
}

struct MenuBarConnectionDisplayState: Equatable, Sendable {
    let label: String
    let isActiveOrAttention: Bool
    let tintHexKey: String

    var color: Color {
        switch tintHexKey {
        case "emerald": return ObsidianPalette.emerald
        case "amber": return ObsidianPalette.amber
        case "crimson": return ObsidianPalette.crimson
        default: return .secondary
        }
    }

    static func resolve(
        isLocalMCPListening: Bool,
        isHTTPMCPListening: Bool = false,
        tunnelState: LiveTunnelState
    ) -> MenuBarConnectionDisplayState {
        let tunnelConnected: Bool
        if case .connected = tunnelState {
            tunnelConnected = true
        } else {
            tunnelConnected = false
        }

        var parts: [String] = []
        if isLocalMCPListening { parts.append("MCP") }
        if isHTTPMCPListening { parts.append("HTTP") }
        if tunnelConnected { parts.append("Tunnel") }

        if !parts.isEmpty {
            return MenuBarConnectionDisplayState(
                label: parts.joined(separator: " · "),
                isActiveOrAttention: true,
                tintHexKey: "emerald"
            )
        }
        if case .connecting = tunnelState {
            return MenuBarConnectionDisplayState(label: "Connecting", isActiveOrAttention: true, tintHexKey: "amber")
        }
        if case .error = tunnelState {
            return MenuBarConnectionDisplayState(label: "Error", isActiveOrAttention: true, tintHexKey: "crimson")
        }
        return MenuBarConnectionDisplayState(label: "Offline", isActiveOrAttention: false, tintHexKey: "secondary")
    }
}

private struct MenuBarConnectionPill: View {
    @ObservedObject var connectionManager: ControlPlaneConnectionManager
    let connectionPopoverBuilder: () -> AnyView
    @StateObject private var state = ConnectionPopoverState()

    private var displayState: MenuBarConnectionDisplayState {
        MenuBarConnectionDisplayState.resolve(
            isLocalMCPListening: connectionManager.isLocalMCPListening,
            isHTTPMCPListening: connectionManager.isHTTPMCPListening,
            tunnelState: connectionManager.tunnelState
        )
    }

    var body: some View {
        let resolved = displayState
        let dotColor = resolved.color
        let borderOpacity = resolved.isActiveOrAttention ? 0.38 : 0.14
        let fillOpacity = resolved.isActiveOrAttention ? 0.14 : 0.06

        Button {
            state.isPresented.toggle()
        } label: {
            HStack(spacing: 5) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 6, height: 6)
                Text(resolved.label)
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(resolved.isActiveOrAttention ? ObsidianPalette.primaryText : Color.secondary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(
                (resolved.isActiveOrAttention ? dotColor : ObsidianPalette.primaryText).opacity(fillOpacity),
                in: Capsule()
            )
            .overlay(
                Capsule()
                    .strokeBorder((resolved.isActiveOrAttention ? dotColor : ObsidianPalette.primaryText).opacity(borderOpacity), lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .popover(isPresented: $state.isPresented, arrowEdge: .bottom) {
            connectionPopoverBuilder()
                .background(ObsidianPalette.canvas)
                .preferredColorScheme(ShermanStThemeStore.shared.preferredColorScheme)
        }
        .help("Manage Local MCP & OpenAI Secure Tunnel connections")
    }
}

@MainActor
private final class ProjectPopoverState: ObservableObject {
    @Published var isPresented: Bool = false
}

private struct MenuBarProjectPill: View {
    @ObservedObject var projectWorkspaceManager: ProjectWorkspaceManager
    let desktopStore: ObsidianDesktopStore
    @StateObject private var state = ProjectPopoverState()

    var body: some View {
        Button {
            state.isPresented.toggle()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "folder.fill")
                    .font(.system(size: 9.5))
                    .foregroundStyle(ObsidianPalette.teal)
                Text(projectWorkspaceManager.activeProject.name)
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .lineLimit(1)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(ObsidianPalette.teal.opacity(0.14), in: Capsule())
            .overlay(Capsule().stroke(ObsidianPalette.teal.opacity(0.32), lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .popover(isPresented: $state.isPresented, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 8) {
                Text("// PROJECTS & RUNS")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(ObsidianPalette.teal)

                ForEach(projectWorkspaceManager.projects) { proj in
                    let isActive = (projectWorkspaceManager.activeProject.id == proj.id)
                    Button {
                        projectWorkspaceManager.selectProject(id: proj.id)
                        state.isPresented = false
                    } label: {
                        HStack(spacing: 7) {
                            Image(systemName: isActive ? "checkmark.circle.fill" : "folder")
                                .font(.system(size: 11))
                                .foregroundStyle(ObsidianPalette.teal)
                            Text(proj.name)
                                .font(.system(size: 11.5, weight: isActive ? .bold : .regular))
                                .foregroundStyle(ObsidianPalette.primaryText)
                            Spacer()
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(isActive ? ObsidianPalette.teal.opacity(0.16) : ObsidianPalette.subtleFill)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                }

                Divider().overlay(ObsidianPalette.hairline)

                ObsidianActionButton(
                    title: "Open Projects & Files App",
                    symbol: "folder.fill.badge.gearshape",
                    tint: ObsidianPalette.teal,
                    compact: true
                ) {
                    state.isPresented = false
                    _ = desktopStore.openOrFocusApp(.projectsAndFiles)
                }
            }
            .padding(12)
            .frame(width: 248)
            .background(ObsidianPalette.canvas)
            .preferredColorScheme(ShermanStThemeStore.shared.preferredColorScheme)
        }
        .help("Switch active Project or manage Runs")
    }
}

private struct MenuBarSupervisionBadge: View {
    @ObservedObject var hudController: SupervisionHUDController

    var body: some View {
        if hudController.activeSession != nil {
            HStack(spacing: 5) {
                Circle()
                    .fill(hudController.isPaused ? ObsidianPalette.amber : ObsidianPalette.emerald)
                    .frame(width: 6, height: 6)
                Text(hudController.remainingTimeText)
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                Button {
                    if hudController.isPaused { hudController.resumeSession() } else { hudController.pauseSession() }
                } label: {
                    Image(systemName: hudController.isPaused ? "play.fill" : "pause.fill")
                        .font(.system(size: 8.5))
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                Button {
                    hudController.stopSession()
                } label: {
                    Image(systemName: "stop.fill")
                        .font(.system(size: 8.5))
                        .foregroundStyle(ObsidianPalette.crimson)
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background((hudController.isPaused ? ObsidianPalette.amber : ObsidianPalette.emerald).opacity(0.16), in: Capsule())
            .help("Active Supervised GUI Session")
        } else if hudController.activeTerminalSession != nil {
            HStack(spacing: 5) {
                Circle()
                    .fill(hudController.isTerminalPaused ? ObsidianPalette.amber : ObsidianPalette.teal)
                    .frame(width: 6, height: 6)
                Text("TERM \(hudController.terminalRemainingTimeText)")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                Button {
                    if hudController.isTerminalPaused { hudController.resumeTerminalSession() } else { hudController.pauseTerminalSession() }
                } label: {
                    Image(systemName: hudController.isTerminalPaused ? "play.fill" : "pause.fill")
                        .font(.system(size: 8.5))
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                Button {
                    hudController.stopTerminalSession()
                } label: {
                    Image(systemName: "stop.fill")
                        .font(.system(size: 8.5))
                        .foregroundStyle(ObsidianPalette.crimson)
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(ObsidianPalette.teal.opacity(0.16), in: Capsule())
            .help("Active Supervised Terminal Session")
        }
    }
}

private struct MenuBarPendingApprovalsBadge: View {
    let approvalCenterModel: LocalApprovalCenterModel
    let desktopStore: ObsidianDesktopStore

    var body: some View {
        if !approvalCenterModel.pendingChallenges.isEmpty {
            Button {
                _ = desktopStore.openOrFocusApp(.approvals)
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "hand.raised.fill")
                        .font(.system(size: 9.5))
                    Text("\(approvalCenterModel.pendingChallenges.count)")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                }
                .foregroundStyle(.black)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(ObsidianPalette.amber, in: Capsule())
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .help("Pending approvals waiting — click to open Approvals app")
        }
    }
}

private struct MenuBarAssistantToggleButton: View {
    @ObservedObject var preferencesStore: AssistantPreferencesStore
    @ObservedObject var miniAssistantController: MiniAssistantWindowController

    var body: some View {
        if preferencesStore.showMenuBarAssistantIcon {
            Button {
                miniAssistantController.toggle()
            } label: {
                Image(systemName: "sparkles.rectangle.stack")
                    .font(.system(size: 11.5))
                    .foregroundStyle(miniAssistantController.isVisible ? ObsidianPalette.cyan : .secondary)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .help(
                preferencesStore.customHotkey.map { "Toggle Mini Assistant (\($0.displaySymbol))" }
                ?? "Toggle Mini Assistant"
            )
        }
    }
}

private struct MenuBarMiniHUDToggleButton: View {
    @ObservedObject var miniHUDController: MiniSupervisionHUDController

    var body: some View {
        Button {
            miniHUDController.toggleFromHotkey()
        } label: {
            Image(systemName: miniHUDController.isVisible ? "menubar.dock.rectangle.badge.record" : "pip")
                .font(.system(size: 11.5))
                .foregroundStyle(miniHUDController.isVisible ? ObsidianPalette.cyan : .secondary)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .help("Toggle Adaptive Mini HUD (\(miniHUDController.hotkeySymbol))")
    }
}

private struct MenuBarKillSwitchPill: View {
    @ObservedObject var hudController: SupervisionHUDController

    var body: some View {
        Button {
            hudController.triggerEmergencyKillSwitch()
        } label: {
            HStack(spacing: 3) {
                Image(systemName: "xmark.octagon.fill")
                    .font(.system(size: 9.5))
                Text(hudController.killSwitchSymbol)
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .lineLimit(1)
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(ObsidianPalette.crimson.opacity(0.88), in: Capsule())
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .help("Emergency Kill Switch — stop active GUI & Terminal supervision immediately")
    }
}
