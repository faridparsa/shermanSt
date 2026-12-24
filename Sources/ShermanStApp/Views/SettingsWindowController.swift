import AppKit
import ShermanStCore
import SwiftUI

enum SettingsSection: String, CaseIterable, Identifiable {
    case desktopAppearance = "Desktop & Appearance"
    case layouts = "Layouts"
    case connection = "Connections & Tunnel"
    case projectsAndAlerts = "Projects & Alerts"
    case miniHUDAndSecurity = "Mini HUD & Security"
    case terminalSupervision = "Terminal Supervision"
    case guiAndVM = "GUI Supervision"
    case assistantSettings = "Assistant Settings"
    case backupAndTransfer = "Backup & Transfer"
    case updates = "Updates"

    var id: String { rawValue }

    var symbolName: String {
        switch self {
        case .desktopAppearance: return "macwindow.on.rectangle"
        case .layouts: return "rectangle.3.group"
        case .connection: return "network"
        case .projectsAndAlerts: return "folder.badge.gearshape"
        case .miniHUDAndSecurity: return "shield.lefthalf.filled"
        case .terminalSupervision: return "terminal"
        case .guiAndVM: return "display.2"
        case .assistantSettings: return "sparkles.rectangle.stack"
        case .backupAndTransfer: return "externaldrive.badge.timemachine"
        case .updates: return "arrow.down.circle"
        }
    }

    var badgeColor: Color {
        switch self {
        case .desktopAppearance: return ObsidianPalette.cyan
        case .layouts: return ObsidianPalette.teal
        case .connection: return ObsidianPalette.emerald
        case .projectsAndAlerts: return ObsidianPalette.emerald
        case .miniHUDAndSecurity: return ObsidianPalette.amber
        case .terminalSupervision: return ObsidianPalette.teal
        case .guiAndVM: return ObsidianPalette.cyan
        case .assistantSettings: return ObsidianPalette.cyan
        case .backupAndTransfer: return ObsidianPalette.cyan
        case .updates: return ObsidianPalette.emerald
        }
    }
}

@MainActor
final class SettingsContentState: ObservableObject {
    @Published var selectedSection: SettingsSection
    @Published var newLayoutNameDraft: String = ""
    @Published var newDesktopLayoutNameDraft: String = ""
    @Published var layoutStatusMessage: String?
    @Published var renamingDesktopLayoutID: String? = nil
    @Published var renamingDesktopLayoutDraft: String = ""
    @Published var expandedAppsEditorLayoutID: String? = nil
    @Published var foundationModelsAvailability: LocalPolicyBrokerAvailability = makeDefaultLocalPolicyBroker().availability()

    init(selectedSection: SettingsSection = .desktopAppearance) {
        self.selectedSection = selectedSection
    }

    func refreshFoundationModelsAvailability() {
        foundationModelsAvailability = makeDefaultLocalPolicyBroker().availability()
    }
}

/// Real `NSWindow`-backed Settings window controller (`⌘,`) supporting direct
/// deep-linking across all 7 reorganized Obsidian Settings categories.
@MainActor
final class SettingsWindowController: NSObject, ObservableObject {
    let contentState = SettingsContentState()

    private let themeStore: ShermanStThemeStore
    private let layoutStore: WorkspaceLayoutStore
    private let desktopStore: ObsidianDesktopStore
    private let backdropStore: BackdropStudioStore
    private let connectionManager: ControlPlaneConnectionManager
    private let floatingController: FloatingViewportWindowController
    private let projectWorkspaceManager: ProjectWorkspaceManager
    private let taskCompletionMonitor: TaskCompletionMonitor
    private let hudController: SupervisionHUDController
    private var sshConnectionManager: SSHGuestConnectionManager?
    #if arch(arm64)
    private let agentVMManager: AgentVMManager
    #endif

    private var window: NSWindow?

    #if arch(arm64)
    init(
        themeStore: ShermanStThemeStore,
        layoutStore: WorkspaceLayoutStore,
        desktopStore: ObsidianDesktopStore,
        backdropStore: BackdropStudioStore = .shared,
        connectionManager: ControlPlaneConnectionManager,
        floatingController: FloatingViewportWindowController,
        projectWorkspaceManager: ProjectWorkspaceManager,
        taskCompletionMonitor: TaskCompletionMonitor,
        hudController: SupervisionHUDController,
        agentVMManager: AgentVMManager,
        sshConnectionManager: SSHGuestConnectionManager? = nil
    ) {
        self.themeStore = themeStore
        self.layoutStore = layoutStore
        self.desktopStore = desktopStore
        self.backdropStore = backdropStore
        self.connectionManager = connectionManager
        self.floatingController = floatingController
        self.projectWorkspaceManager = projectWorkspaceManager
        self.taskCompletionMonitor = taskCompletionMonitor
        self.hudController = hudController
        self.agentVMManager = agentVMManager
        self.sshConnectionManager = sshConnectionManager
        super.init()
    }
    #else
    init(
        themeStore: ShermanStThemeStore,
        layoutStore: WorkspaceLayoutStore,
        desktopStore: ObsidianDesktopStore,
        backdropStore: BackdropStudioStore = .shared,
        connectionManager: ControlPlaneConnectionManager,
        floatingController: FloatingViewportWindowController,
        projectWorkspaceManager: ProjectWorkspaceManager,
        taskCompletionMonitor: TaskCompletionMonitor,
        hudController: SupervisionHUDController,
        sshConnectionManager: SSHGuestConnectionManager? = nil
    ) {
        self.themeStore = themeStore
        self.layoutStore = layoutStore
        self.desktopStore = desktopStore
        self.backdropStore = backdropStore
        self.connectionManager = connectionManager
        self.floatingController = floatingController
        self.projectWorkspaceManager = projectWorkspaceManager
        self.taskCompletionMonitor = taskCompletionMonitor
        self.hudController = hudController
        self.sshConnectionManager = sshConnectionManager
        super.init()
    }
    #endif

    func open(section: SettingsSection? = nil) {
        if let section {
            contentState.selectedSection = section
        }

        if let existing = window {
            NSApp.activate(ignoringOtherApps: true)
            existing.makeKeyAndOrderFront(nil)
            return
        }

        let newWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1080, height: 720),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        newWindow.title = "Sherman St Settings"
        newWindow.appearance = NSAppearance(named: .darkAqua)
        newWindow.minSize = NSSize(width: 900, height: 600)
        newWindow.isReleasedWhenClosed = false
        newWindow.center()

        #if arch(arm64)
        let rootView = SettingsAppContentView(
            contentState: contentState,
            themeStore: themeStore,
            layoutStore: layoutStore,
            desktopStore: desktopStore,
            backdropStore: backdropStore,
            connectionManager: connectionManager,
            floatingController: floatingController,
            projectWorkspaceManager: projectWorkspaceManager,
            taskCompletionMonitor: taskCompletionMonitor,
            hudController: hudController,
            agentVMManager: agentVMManager,
            sshConnectionManager: sshConnectionManager,
            dockBottomClearance: 24
        )
        #else
        let rootView = SettingsAppContentView(
            contentState: contentState,
            themeStore: themeStore,
            layoutStore: layoutStore,
            desktopStore: desktopStore,
            backdropStore: backdropStore,
            connectionManager: connectionManager,
            floatingController: floatingController,
            projectWorkspaceManager: projectWorkspaceManager,
            taskCompletionMonitor: taskCompletionMonitor,
            hudController: hudController,
            sshConnectionManager: sshConnectionManager,
            dockBottomClearance: 24
        )
        #endif

        newWindow.contentView = NSHostingView(rootView: rootView)
        window = newWindow
        NSApp.activate(ignoringOtherApps: true)
        newWindow.makeKeyAndOrderFront(nil)
    }
}

struct SettingsAppContentView: View {
    @ObservedObject var contentState: SettingsContentState
    @ObservedObject var themeStore: ShermanStThemeStore
    @ObservedObject var layoutStore: WorkspaceLayoutStore
    @ObservedObject var desktopStore: ObsidianDesktopStore
    @ObservedObject var backdropStore: BackdropStudioStore
    @ObservedObject var connectionManager: ControlPlaneConnectionManager
    @ObservedObject var floatingController: FloatingViewportWindowController
    @ObservedObject var projectWorkspaceManager: ProjectWorkspaceManager
    @ObservedObject var taskCompletionMonitor: TaskCompletionMonitor
    @ObservedObject var hudController: SupervisionHUDController
    #if arch(arm64)
    @ObservedObject var agentVMManager: AgentVMManager
    #endif
    var sshConnectionManager: SSHGuestConnectionManager? = nil
    var dockBottomClearance: CGFloat = 96

    @StateObject private var tunnelModel = TunnelConnectionSettingsModel()
    @StateObject private var securityModel = SecuritySettingsModel()
    @StateObject private var appsModel = AppsSettingsModel()
    @StateObject private var backupCoordinator = SettingsBundleCoordinator.shared
    @ObservedObject private var updateChecker = GitHubReleaseUpdateChecker.shared
    @ObservedObject private var assistantPrefs = AssistantPreferencesStore.shared

    var body: some View {
        HStack(spacing: 0) {
            // Slim Floating Glass Sidebar (212pt)
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 10) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(themeStore.accentColor.opacity(0.18))
                            .frame(width: 32, height: 32)
                        Image(systemName: "shield.lefthalf.filled")
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(themeStore.accentColor)
                    }
                    .overlay(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .strokeBorder(themeStore.accentColor.opacity(0.45), lineWidth: 1)
                    )
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Settings")
                            .font(.headline)
                        Text("// CONTROL PLANE")
                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                            .foregroundStyle(ObsidianPalette.cyan)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.top, 16)
                .padding(.bottom, 10)

                ForEach(SettingsSection.allCases) { section in
                    let isSelected = contentState.selectedSection == section
                    Button {
                        contentState.selectedSection = section
                    } label: {
                        HStack(spacing: 9) {
                            Image(systemName: section.symbolName)
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(isSelected ? section.badgeColor : .secondary)
                                .frame(width: 22, height: 22)
                                .background(section.badgeColor.opacity(isSelected ? 0.20 : 0.08), in: RoundedRectangle(cornerRadius: 6))

                            Text(section.rawValue)
                                .font(.system(size: 11.5, weight: isSelected ? .semibold : .regular))
                                .foregroundStyle(isSelected ? .primary : .secondary)
                                .lineLimit(1)
                            Spacer()
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 7.5)
                        .contentShape(Rectangle())
                        .background(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(isSelected ? themeStore.accentColor.opacity(0.16) : Color.clear)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(isSelected ? themeStore.accentColor.opacity(0.48) : Color.clear, lineWidth: 1)
                        )
                        .shadow(color: isSelected ? themeStore.accentColor.opacity(0.22) : .clear, radius: 8, y: 2)
                    }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                }

                Spacer()

                Divider()
                    .overlay(ObsidianPalette.cyan.opacity(0.22))
                    .padding(.vertical, 6)

                Button {
                    NotificationCenter.default.post(name: SpatialCommandNotifications.openStartupReadiness, object: nil)
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.shield.fill")
                            .font(.caption)
                            .foregroundStyle(ObsidianPalette.emerald)
                        Text("System Readiness…")
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .background(ObsidianPalette.emerald.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(ObsidianPalette.emerald.opacity(0.28), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .padding(.horizontal, 6)

                HStack(spacing: 8) {
                    Circle()
                        .fill(themeStore.accentColor)
                        .frame(width: 8, height: 8)
                    Text(themeStore.themePreset.displayName)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 12)
                .padding(.top, 4)
                .padding(.bottom, 14)
            }
            .padding(.horizontal, 10)
            .frame(width: 228)
            .frame(maxHeight: .infinity)
            .background(ObsidianPalette.canvas.opacity(0.86))
            .background(.ultraThinMaterial)

            Rectangle()
                .fill(ObsidianPalette.cyan.opacity(0.22))
                .frame(width: 1)

            // Main Detail Scroll Pane
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    switch contentState.selectedSection {
                    case .desktopAppearance:
                        desktopAppearanceContent
                    case .layouts:
                        layoutsManagerContent
                    case .connection:
                        connectionContent
                    case .projectsAndAlerts:
                        projectsAndAlertsContent
                    case .miniHUDAndSecurity:
                        miniHUDAndSecurityContent
                    case .terminalSupervision:
                        terminalSupervisionContent
                    case .guiAndVM:
                        guiAndVMContent
                    case .assistantSettings:
                        assistantSettingsContent
                    case .backupAndTransfer:
                        backupAndTransferContent
                    case .updates:
                        updatesContent
                    }
                }
                .padding(24)
                .padding(.bottom, dockBottomClearance)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(ObsidianTechnicalGridBackground(themeStore: themeStore))
        }
        .preferredColorScheme(themeStore.preferredColorScheme)
        .tint(themeStore.accentColor)
        .onAppear {
            tunnelModel.onAppear()
            appsModel.reload()
            backupCoordinator.attach(desktopStore: desktopStore)
            backupCoordinator.refreshStatus()
            #if arch(arm64)
            agentVMManager.refreshInstallationStatus()
            #endif
        }
        .onChange(of: backupCoordinator.activeSheet) { _, newSheet in
            guard let mode = newSheet else { return }
            backupCoordinator.activeSheet = nil
            switch mode {
            case .export:
                ObsidianFloatingWindowRegistry.shared.present(
                    id: "export-ssconfig",
                    title: "Export Settings Bundle",
                    subtitle: "UTILITY WINDOW",
                    symbolName: "square.and.arrow.up.fill",
                    accentColor: ObsidianPalette.cyan,
                    defaultSize: CGSize(width: 580, height: 590),
                    minSize: CGSize(width: 520, height: 440)
                ) { closeFn in
                    SettingsBundleExportSheet(coordinator: backupCoordinator, themeStore: themeStore, onClose: closeFn)
                }
            case .importFile:
                ObsidianFloatingWindowRegistry.shared.present(
                    id: "import-ssconfig",
                    title: "Import Settings Bundle",
                    subtitle: "UTILITY WINDOW",
                    symbolName: "square.and.arrow.down.fill",
                    accentColor: ObsidianPalette.emerald,
                    defaultSize: CGSize(width: 680, height: 670),
                    minSize: CGSize(width: 560, height: 480)
                ) { closeFn in
                    SettingsBundleImportSheet(coordinator: backupCoordinator, themeStore: themeStore, onClose: closeFn)
                }
            case .installCLI:
                ObsidianFloatingWindowRegistry.shared.present(
                    id: "install-cli",
                    title: "Install shermanst CLI Link",
                    subtitle: "UTILITY WINDOW",
                    symbolName: "terminal.fill",
                    accentColor: ObsidianPalette.teal,
                    defaultSize: CGSize(width: 740, height: 500),
                    minSize: CGSize(width: 660, height: 440)
                ) { closeFn in
                    SettingsCLIInstallSheet(coordinator: backupCoordinator, themeStore: themeStore, onClose: closeFn)
                }
            case .naturalLanguageSetup:
                _ = desktopStore.openOrFocusApp(.assistant)
            }
        }
    }

    // MARK: - 7b. Assistant Settings

    private var assistantSettingsContent: some View {
        VStack(alignment: .leading, spacing: 18) {
            sectionHeader(
                codeTag: "// ASSISTANT & MINI PANEL",
                title: "Assistant Settings",
                subtitle: "Configure an optional global Mini Assistant shortcut, quick-command auto-dismiss behavior, and menu bar visibility."
            )

            ThemedSurfaceCard(themeStore: themeStore) {
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("GLOBAL MINI ASSISTANT SHORTCUT")
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(.secondary)

                        ObsidianShortcutRecorderButton(
                            title: nil,
                            currentSymbol: assistantPrefs.effectiveHotkeyDisplaySymbol,
                            defaultSymbol: "Unbound",
                            tint: ObsidianPalette.cyan,
                            menuController: .shared,
                            conflictsWith: {
                                // Prevent colliding with either Kill-Switch or Mini HUD shortcut.
                                let policy = SupervisedGUIPolicyStore.shared
                                return policy.effectiveMiniHUDHotkey ?? policy.effectiveKillSwitchShortcutForMatching
                            },
                            onRecord: { recorded in
                                let policy = SupervisedGUIPolicyStore.shared
                                if (policy.effectiveKillSwitchShortcutForMatching.map { recorded == $0 } ?? false) || recorded == policy.effectiveMiniHUDHotkey {
                                    assistantPrefs.hotkeyRegistrationError = "\(recorded.displaySymbol) is already assigned to another Sherman St shortcut."
                                } else {
                                    assistantPrefs.updateCustomHotkey(recorded)
                                }
                            },
                            onReset: { assistantPrefs.clearCustomHotkey() },
                            onClear: { assistantPrefs.clearCustomHotkey() }
                        )

                        Text(assistantPrefs.customHotkey == nil
                             ? "Currently unbound. Click above to record a custom modifier + key combination."
                             : "Press \(assistantPrefs.effectiveHotkeyDisplaySymbol) from anywhere on macOS to toggle Mini Assistant.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)

                        if let err = assistantPrefs.hotkeyRegistrationError, !err.isEmpty {
                            Text(err)
                                .font(.caption2.monospaced())
                                .foregroundStyle(ObsidianPalette.amber)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }

                    Divider().overlay(ObsidianPalette.hairline)

                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("After applying a quick command in Mini Assistant")
                                .font(.caption.weight(.semibold))
                            Text(assistantPrefs.miniAssistantStayOpenAfterApply
                                 ? "Stays open so you can review the applied status or click Revert."
                                 : "Auto-dismisses Mini Assistant immediately after Apply succeeds.")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer()
                        ObsidianRadioGroup(
                            options: [true, false],
                            selection: Binding(
                                get: { assistantPrefs.miniAssistantStayOpenAfterApply },
                                set: { assistantPrefs.miniAssistantStayOpenAfterApply = $0 }
                            ),
                            label: { $0 ? "Stay Open" : "Auto-Dismiss" },
                            tint: ObsidianPalette.cyan
                        )
                    }

                    Divider().overlay(ObsidianPalette.hairline)

                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Show Assistant icon in menu bar")
                                .font(.caption.weight(.semibold))
                            Text("Adds a top menu bar toggle button for opening Mini Assistant.")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        ObsidianToggleSwitch(
                            isOn: Binding(
                                get: { assistantPrefs.showMenuBarAssistantIcon },
                                set: { assistantPrefs.showMenuBarAssistantIcon = $0 }
                            ),
                            tint: ObsidianPalette.cyan
                        )
                    }

                    Divider().overlay(ObsidianPalette.hairline)

                    // UI-03: Aurora Border Styling
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Aurora Border on Assistant & Mini Assistant")
                                    .font(.caption.weight(.semibold))
                                Text("Adds a subtle glowing aurora perimeter around both Assistant windows (pauses automatically with Reduced Motion or paused Backdrop).")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer()
                            ObsidianToggleSwitch(
                                isOn: Binding(
                                    get: { assistantPrefs.auroraBorderEnabled },
                                    set: { assistantPrefs.auroraBorderEnabled = $0 }
                                ),
                                tint: ObsidianPalette.cyan
                            )
                        }

                        if assistantPrefs.auroraBorderEnabled {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("AURORA BORDER STYLE")
                                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                ObsidianRadioGroup(
                                    options: AssistantAuroraPreset.allCases,
                                    selection: Binding(
                                        get: { assistantPrefs.auroraBorderPreset },
                                        set: { assistantPrefs.auroraBorderPreset = $0 }
                                    ),
                                    label: { $0.displayName },
                                    tint: assistantPrefs.auroraBorderPreset.primaryColor
                                )
                            }

                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Animate Aurora Flow")
                                        .font(.caption.weight(.semibold))
                                    Text("Subtly shifts the aurora gradient along the border when Backdrop motion is active.")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                Spacer()
                                ObsidianToggleSwitch(
                                    isOn: Binding(
                                        get: { assistantPrefs.auroraAnimateBorder },
                                        set: { assistantPrefs.auroraAnimateBorder = $0 }
                                    ),
                                    tint: assistantPrefs.auroraBorderPreset.primaryColor
                                )
                            }
                        }
                    }

                    Divider().overlay(ObsidianPalette.hairline)

                    // AS-03: Apple Foundation Models live readiness + setup help
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            let fmAvailable = contentState.foundationModelsAvailability.isAvailable
                            Text("ON-DEVICE APPLE FOUNDATION MODELS")
                                .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                .foregroundStyle(.secondary)
                            let fmTint = fmAvailable ? ObsidianPalette.emerald : ObsidianPalette.amber
                            HStack(spacing: 5) {
                                Circle()
                                    .fill(fmTint)
                                    .frame(width: 6, height: 6)
                                Text(fmAvailable ? "Ready" : "Unavailable")
                                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                                    .foregroundStyle(fmTint)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(fmTint.opacity(0.14), in: Capsule())
                            .overlay(Capsule().strokeBorder(fmTint.opacity(0.42), lineWidth: 1))
                            Spacer()
                            ObsidianActionButton(
                                title: "Refresh Status",
                                symbol: "arrow.clockwise",
                                tint: ObsidianPalette.cyan,
                                compact: true
                            ) {
                                contentState.refreshFoundationModelsAvailability()
                            }
                        }

                        if let unavailableReason = contentState.foundationModelsAvailability.unavailableReason {
                            Text(unavailableReason)
                                .font(.caption)
                                .foregroundStyle(ObsidianPalette.amber)
                                .fixedSize(horizontal: false, vertical: true)
                        } else {
                            Text("Apple Intelligence on-device model is ready for open-ended configuration prompts (Layer 2). Instant deterministic commands (Layer 1) always work offline on macOS 14+.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        Text("To use on-device AI fallback (Layer 2), turn on Apple Intelligence in System Settings and accept Apple's on-device model terms if prompted.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)

                        HStack(spacing: 8) {
                            ObsidianActionButton(
                                title: "Open Apple Intelligence & Siri Settings",
                                symbol: "gearshape",
                                tint: ObsidianPalette.teal,
                                compact: true
                            ) {
                                if let url = URL(string: "x-apple.systempreferences:com.apple.Siri-Settings.extension") {
                                    NSWorkspace.shared.open(url)
                                }
                            }
                            Spacer()
                        }
                    }

                    Divider().overlay(ObsidianPalette.hairline)

                    HStack(spacing: 10) {
                        ObsidianActionButton(
                            title: "Open Full Assistant",
                            symbol: "sparkles.rectangle.stack",
                            tint: ObsidianPalette.cyan,
                            filled: true,
                            compact: true
                        ) {
                            _ = desktopStore.openOrFocusApp(.assistant)
                        }
                        ObsidianActionButton(
                            title: "Toggle Mini Assistant",
                            symbol: "pip",
                            tint: ObsidianPalette.teal,
                            compact: true
                        ) {
                            MiniAssistantWindowController.shared.toggle()
                        }
                        Spacer()
                    }
                }
            }
            .onAppear {
                contentState.refreshFoundationModelsAvailability()
            }
        }
    }

    // MARK: - 8. Backup & Transfer

    private var backupAndTransferContent: some View {
        VStack(alignment: .leading, spacing: 18) {
            sectionHeader(
                codeTag: "// SETTINGS BACKUP & PORTABILITY",
                title: "Backup & Transfer",
                subtitle: "Export personal .ssconfig backups or shareable presets, review diffs before importing, and roll back to your pre-import configuration."
            )

            ThemedSurfaceCard(themeStore: themeStore) {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 12) {
                        TintedIconBadge(systemName: "externaldrive.badge.timemachine", color: ObsidianPalette.cyan, size: 30)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Portable Settings Bundles (.ssconfig / .ssconfig.enc)")
                                .font(.headline)
                            Text("Encrypted bundles use PBKDF2-HMAC-SHA256 + AES-GCM with SHA-256 payload verification.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }

                    HStack(spacing: 10) {
                        ObsidianActionButton(
                            title: "Export Settings…",
                            symbol: "square.and.arrow.up",
                            tint: ObsidianPalette.cyan,
                            filled: true
                        ) {
                            backupCoordinator.activeSheet = .export
                        }

                        ObsidianActionButton(
                            title: "Import Settings…",
                            symbol: "square.and.arrow.down",
                            tint: ObsidianPalette.emerald
                        ) {
                            backupCoordinator.activeSheet = .importFile
                        }

                        ObsidianActionButton(
                            title: "Restore Previous Settings",
                            symbol: "arrow.uturn.backward.circle",
                            tint: ObsidianPalette.amber
                        ) {
                            do {
                                try backupCoordinator.restorePreviousSettings()
                                appsModel.reload()
                            } catch {
                                backupCoordinator.activeSheet = nil
                            }
                        }
                        .disabled(!backupCoordinator.hasRollbackSnapshot)
                    }

                    HStack(spacing: 10) {
                        ObsidianActionButton(
                            title: "Install shermanst CLI Link…",
                            symbol: "terminal",
                            tint: ObsidianPalette.teal,
                            compact: true
                        ) {
                            backupCoordinator.activeSheet = .installCLI
                        }
                        ObsidianActionButton(
                            title: "Open Assistant…",
                            symbol: "sparkles.rectangle.stack",
                            tint: ObsidianPalette.cyan,
                            compact: true
                        ) {
                            _ = desktopStore.openOrFocusApp(.assistant)
                        }
                        Spacer()
                    }

                    Text(backupCoordinator.hasRollbackSnapshot
                         ? "A 0600 pre-import rollback snapshot is ready in Application Support."
                         : "Importing settings automatically saves a pre-import rollback snapshot before modifying any store.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    if let err = backupCoordinator.lastErrorMessage {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(ObsidianPalette.crimson)
                            Text(err)
                                .font(.caption)
                                .foregroundStyle(ObsidianPalette.crimson)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(ObsidianPalette.crimson.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(ObsidianPalette.crimson.opacity(0.28), lineWidth: 1))
                    } else if let status = backupCoordinator.lastImportMessage ?? backupCoordinator.lastExportMessage {
                        HStack(spacing: 8) {
                            Image(systemName: "checkmark.seal.fill")
                                .foregroundStyle(ObsidianPalette.emerald)
                            Text(status)
                                .font(.caption)
                                .foregroundStyle(ObsidianPalette.emerald)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(ObsidianPalette.emerald.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(ObsidianPalette.emerald.opacity(0.28), lineWidth: 1))
                    }
                }
            }

            if !backupCoordinator.missingTCCPermissions.isEmpty {
                ThemedSurfaceCard(themeStore: themeStore, borderOverride: ObsidianPalette.amber.opacity(0.45)) {
                    HStack(spacing: 12) {
                        TintedIconBadge(systemName: "checklist", color: ObsidianPalette.amber, size: 28)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("System Readiness: Missing macOS Permissions")
                                .font(.subheadline.weight(.semibold))
                            Text("macOS TCC grants (\(backupCoordinator.missingTCCPermissions.joined(separator: ", "))) never transfer in .ssconfig files. Grant them on this Mac if GUI supervision is needed.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer()
                        ObsidianActionButton(
                            title: "Open Readiness…",
                            symbol: "checkmark.shield.fill",
                            tint: ObsidianPalette.amber,
                            compact: true
                        ) {
                            NotificationCenter.default.post(name: SpatialCommandNotifications.openStartupReadiness, object: nil)
                        }
                    }
                }
            }

            ThemedSurfaceCard(themeStore: themeStore) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("// SECURITY BOUNDARIES")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(ObsidianPalette.amber)
                    Text("Included: Themes, Atmosphere config, configurable shortcuts, Display & VM preset defaults, connection routing, and per-pair profiles (shareable presets strip local paths, hostnames, UUIDs, and SSH agent forwarding).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("Never exported: HTTP bearer tokens, tunnel secrets, SSH private keys, passwords, biometric gate settings, active one-use approval tokens, VM disk binaries, sensitive-data grants, or macOS TCC permissions.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    // MARK: - 9. Updates

    private var updatesContent: some View {
        VStack(alignment: .leading, spacing: 18) {
            sectionHeader(
                codeTag: "// SOFTWARE UPDATES",
                title: "In-App Release Update Checker",
                subtitle: "Compare your installed Sherman St version against published GitHub Releases (zero telemetry; automatic check is opt-in)."
            )

            ThemedSurfaceCard(themeStore: themeStore) {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 12) {
                        TintedIconBadge(systemName: "arrow.down.circle.fill", color: ObsidianPalette.emerald, size: 30)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Sherman St v\(updateChecker.currentAppVersion)")
                                .font(.headline)
                            Text(updateChecker.lastCheckedAt.map { "Last checked \(RelativeDateTimeFormatter().localizedString(for: $0, relativeTo: Date()))" } ?? "Not checked in this session yet")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        ObsidianActionButton(
                            title: updateChecker.isChecking ? "Checking..." : "Check for Updates",
                            symbol: "arrow.clockwise",
                            tint: ObsidianPalette.cyan,
                            compact: true
                        ) {
                            Task { await updateChecker.checkNow() }
                        }
                        .disabled(updateChecker.isChecking)
                    }

                    Toggle("Check daily on launch (opt-in, GitHub Releases API only)", isOn: $updateChecker.autoCheckDailyEnabled)
                        .font(.caption)
                        .toggleStyle(.obsidian(tint: ObsidianPalette.emerald))

                    if let err = updateChecker.errorMessage {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(ObsidianPalette.amber)
                            Text(err)
                                .font(.caption)
                                .foregroundStyle(ObsidianPalette.amber)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }

                    if let eval = updateChecker.evaluation {
                        Divider().overlay(ObsidianPalette.hairline)
                        HStack(spacing: 8) {
                            Image(systemName: eval.status == .updateAvailable ? "sparkles" : "checkmark.seal.fill")
                                .foregroundStyle(eval.status == .updateAvailable ? ObsidianPalette.cyan : ObsidianPalette.emerald)
                            Text(eval.summary)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                            Spacer()
                            ObsidianActionButton(title: "Open Release Page", symbol: "arrow.up.right.square", tint: ObsidianPalette.cyan, compact: true) {
                                updateChecker.openReleasePage()
                            }
                        }

                        if let dmg = updateChecker.recommendedDMGAsset {
                            HStack(spacing: 8) {
                                Text("ASSET: \(dmg.name)")
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                Spacer()
                                if let sha = dmg.sha256 ?? eval.latestRelease.expectedSHA256 {
                                    Text("SHA-256: \(String(sha.prefix(16)))…")
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(ObsidianPalette.emerald)
                                        .lineLimit(1)
                                    ObsidianActionButton(title: "Copy SHA-256", symbol: "doc.on.doc", tint: ObsidianPalette.teal, compact: true) {
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString(sha, forType: .string)
                                    }
                                }
                            }
                        }

                        if !eval.latestRelease.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("// RELEASE NOTES")
                                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                    .foregroundStyle(ObsidianPalette.cyan)
                                Text(eval.latestRelease.body)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(10)
                                    .background(ObsidianPalette.terminalBg, in: RoundedRectangle(cornerRadius: 8))
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - 1. Desktop & Appearance

    private var desktopAppearanceContent: some View {
        VStack(alignment: .leading, spacing: 18) {
            sectionHeader(
                codeTag: "// DESKTOP & VISUAL SYSTEM",
                title: "Desktop & Appearance",
                subtitle: "Customize Sherman OS themes, neon accents, frosted surfaces, interactive backdrop engine, and workspace mode."
            )

            // Live Theme & Accent Preview Strip
            ThemedSurfaceCard(themeStore: themeStore, borderOverride: themeStore.accentColor.opacity(0.40)) {
                HStack(spacing: 14) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("// LIVE PREVIEW STRIP")
                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                            .foregroundStyle(themeStore.accentColor)
                        Text("\(themeStore.themePreset.displayName) · \(themeStore.accentPalette.displayName) Accent")
                            .font(.subheadline.weight(.semibold))
                        Text("Surface: \(themeStore.surfaceStyle.displayName) · Corners: \(themeStore.cornerStyle.displayName)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    HStack(spacing: 6) {
                        Capsule()
                            .fill(themeStore.accentColor.opacity(0.22))
                            .frame(width: 48, height: 22)
                            .overlay(Capsule().strokeBorder(themeStore.accentColor, lineWidth: 1))
                            .overlay(Text("LIVE").font(.system(size: 9, weight: .bold, design: .monospaced)).foregroundStyle(themeStore.accentColor))
                        RoundedRectangle(cornerRadius: themeStore.cornerRadius / 2.0, style: .continuous)
                            .fill(themeStore.elevatedSurfaceColor)
                            .frame(width: 56, height: 26)
                            .overlay(RoundedRectangle(cornerRadius: themeStore.cornerRadius / 2.0, style: .continuous).strokeBorder(ObsidianPalette.cyan.opacity(0.35), lineWidth: 1))
                    }
                }
            }

            ThemedSurfaceCard(themeStore: themeStore) {
                VStack(alignment: .leading, spacing: 14) {
                    Text("// COLOR THEME & SURFACE")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(ObsidianPalette.cyan)

                    HStack(spacing: 12) {
                        Text("Appearance")
                            .font(.subheadline.weight(.medium))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                        ObsidianRadioGroup(
                            options: AppAppearanceMode.allCases,
                            selection: $themeStore.appearanceMode,
                            label: { $0.displayName },
                            tint: themeStore.accentColor
                        )
                        Spacer()
                    }

                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 10)], spacing: 10) {
                        ForEach(AppThemePreset.allCases) { preset in
                            Button {
                                themeStore.themePreset = preset
                            } label: {
                                HStack(spacing: 10) {
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(preset.previewSwatch)
                                        .frame(width: 28, height: 28)
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                                .strokeBorder(ObsidianPalette.hairlineStrong, lineWidth: 1)
                                        )
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(preset.displayName)
                                            .font(.caption.weight(.semibold))
                                        Text(preset.description)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                    Spacer()
                                    if themeStore.themePreset == preset {
                                        Image(systemName: "checkmark.circle.fill")
                                            .foregroundStyle(themeStore.accentColor)
                                    }
                                }
                                .padding(8)
                                .contentShape(Rectangle())
                                .background(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .fill(themeStore.themePreset == preset ? themeStore.accentColor.opacity(0.16) : Color.primary.opacity(0.04))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .strokeBorder(themeStore.themePreset == preset ? themeStore.accentColor : Color.clear, lineWidth: 1.5)
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    Divider()

                    HStack(spacing: 16) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Accent Color")
                                .font(.subheadline.weight(.medium))
                            HStack(spacing: 8) {
                                ForEach(ThemeAccentPalette.allCases) { palette in
                                    Button {
                                        themeStore.accentPalette = palette
                                    } label: {
                                        Circle()
                                            .fill(palette.color)
                                            .frame(width: 22, height: 22)
                                            .overlay(
                                                Circle()
                                                    .strokeBorder(Color.white, lineWidth: themeStore.accentPalette == palette ? 2.5 : 0)
                                            )
                                    }
                                    .buttonStyle(.plain)
                                    .help(palette.displayName)
                                }
                            }
                        }

                        Spacer()

                        VStack(alignment: .leading, spacing: 6) {
                            Text("Surface Style")
                                .font(.subheadline.weight(.medium))
                            ObsidianRadioGroup(
                                options: ThemeSurfaceStyle.allCases,
                                selection: $themeStore.surfaceStyle,
                                label: { $0.displayName },
                                tint: themeStore.accentColor
                            )
                        }
                    }

                    HStack(spacing: 12) {
                        Text("Corner Radius")
                            .font(.subheadline.weight(.medium))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                        ObsidianRadioGroup(
                            options: ThemeCornerStyle.allCases,
                            selection: $themeStore.cornerStyle,
                            label: { $0.displayName },
                            tint: themeStore.accentColor
                        )

                        Spacer()

                        ObsidianActionButton(title: "Reset Window Opacity", symbol: "circle.lefthalf.filled", tint: ObsidianPalette.cyan, compact: true) {
                            desktopStore.resetAllWindowOpacities()
                        }

                        ObsidianActionButton(title: "Reset Theme", tint: .secondary, compact: true) {
                            themeStore.resetDefaults()
                        }
                    }
                }
            }

            ThemedSurfaceCard(themeStore: themeStore) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        TintedIconBadge(systemName: "sparkles", color: ObsidianPalette.cyan, size: 28)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Atmosphere Interactive Desktop Field")
                                .font(.headline)
                            Text("Preset: \(backdropStore.config.colorPreset.displayName) · Ramp: \(backdropStore.config.glyphPreset.displayName)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        ObsidianActionButton(title: "Open Atmosphere App", symbol: "sparkles", tint: ObsidianPalette.cyan, compact: true) {
                            _ = desktopStore.openOrFocusApp(.atmosphere)
                        }
                    }
                    HStack(spacing: 16) {
                        Toggle("Pause Backdrop Animation", isOn: $backdropStore.config.isPaused)
                            .font(.caption)
                            .toggleStyle(.obsidian(tint: ObsidianPalette.amber))
                        Toggle("Telemetry Reactive", isOn: $backdropStore.config.telemetryReactive)
                            .font(.caption)
                            .toggleStyle(.obsidian(tint: ObsidianPalette.cyan))
                    }
                }
            }

            ThemedSurfaceCard(themeStore: themeStore) {
                VStack(alignment: .leading, spacing: 14) {
                    Text("Workspace Shell & Classic Split Defaults")
                        .font(.headline)

                    VStack(alignment: .leading, spacing: 6) {
                        Text("DEFAULT WORKSPACE MODE")
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(.secondary)
                        ObsidianRadioGroup(
                            options: WorkspaceCanvasMode.allCases,
                            selection: $layoutStore.canvasMode,
                            label: { $0.displayName },
                            tint: ObsidianPalette.cyan
                        )
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("CLASSIC SPLIT ARRANGEMENT")
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(.secondary)
                        ObsidianRadioGroup(
                            options: WorkspaceSplitArrangement.allCases,
                            selection: $layoutStore.arrangement,
                            label: { $0.displayName },
                            tint: ObsidianPalette.teal
                        )
                    }

                    HStack {
                        Text("Primary Screen Ratio: \(Int(round(layoutStore.splitRatio * 100)))% Screen / \(100 - Int(round(layoutStore.splitRatio * 100)))% Terminal")
                            .font(.subheadline)
                        Spacer()
                        ObsidianActionButton(title: "Reset to 72% / 28%", tint: ObsidianPalette.cyan, compact: true) {
                            layoutStore.splitRatio = WorkspaceLayoutStore.defaultSplitRatio
                            layoutStore.isTerminalCollapsed = false
                        }
                    }

                    Divider()

                    Text("Classic Split Module Order & Visibility")
                        .font(.subheadline.weight(.medium))

                    ForEach(Array(layoutStore.moduleOrder.enumerated()), id: \.element) { index, module in
                        HStack(spacing: 10) {
                            Image(systemName: "line.3.horizontal")
                                .foregroundStyle(.secondary)
                            Text(module.displayName)
                                .font(.subheadline)
                            Spacer()
                            if module != .screenAndTerminalSplit {
                                ObsidianToggleSwitch(
                                    isOn: Binding(
                                        get: { layoutStore.isModuleVisible(module) },
                                        set: { layoutStore.setModuleVisible(module, visible: $0) }
                                    ),
                                    tint: ObsidianPalette.cyan
                                )
                            } else {
                                Text("Pinned")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }

                            Button {
                                layoutStore.moveModule(module, offset: -1)
                            } label: {
                                Image(systemName: "chevron.up")
                            }
                            .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, compact: true))
                            .disabled(index == 0)

                            Button {
                                layoutStore.moveModule(module, offset: 1)
                            } label: {
                                Image(systemName: "chevron.down")
                            }
                            .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, compact: true))
                            .disabled(index == layoutStore.moduleOrder.count - 1)
                        }
                        .padding(.vertical, 3)
                    }
                }
            }
        }
    }

    // MARK: - 2. Layouts Manager (Obsidian Editable Layouts + Window Memory)

    private var layoutsManagerContent: some View {
        VStack(alignment: .leading, spacing: 18) {
            sectionHeader(
                codeTag: "// DESKTOP LAYOUT STUDIO",
                title: "Layouts & Persistent Window Memory",
                subtitle: "Create, rename, overwrite, clone presets, customize which Sherman Apps open per layout, and manage remembered window positions."
            )

            ThemedSurfaceCard(themeStore: themeStore) {
                VStack(alignment: .leading, spacing: 12) {
                    Text("// SAVE CURRENT OBSIDIAN DESKTOP")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(ObsidianPalette.teal)

                    HStack(spacing: 8) {
                        TextField("New desktop layout name (e.g., Security & Review)", text: $contentState.newDesktopLayoutNameDraft)
                            .textFieldStyle(.obsidian(accent: ObsidianPalette.teal))
                        ObsidianActionButton(
                            title: "Save Current Desktop",
                            symbol: "square.and.arrow.down",
                            tint: ObsidianPalette.teal,
                            filled: true,
                            compact: true
                        ) {
                            if let saved = desktopStore.saveCustomLayout(name: contentState.newDesktopLayoutNameDraft) {
                                contentState.newDesktopLayoutNameDraft = ""
                                contentState.layoutStatusMessage = "Saved Obsidian layout '\(saved.name)' (\(saved.windows.count) windows)."
                            }
                        }
                        .disabled(contentState.newDesktopLayoutNameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }

                    Divider()

                    Text("// BUILT-IN PRESETS")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(ObsidianPalette.cyan)

                    ForEach(ObsidianDesktopLayoutPreset.allCases) { preset in
                        let isActive = desktopStore.activePresetID == preset.rawValue
                        HStack(spacing: 10) {
                            Image(systemName: preset.symbolName)
                                .foregroundStyle(isActive ? ObsidianPalette.cyan : .secondary)
                                .frame(width: 20)
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(preset.displayName)
                                        .font(.subheadline.weight(.semibold))
                                    if isActive {
                                        Text("Active")
                                            .font(.caption2.weight(.bold))
                                            .foregroundStyle(ObsidianPalette.cyan)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 1)
                                            .background(ObsidianPalette.cyan.opacity(0.18), in: Capsule())
                                    }
                                }
                            }
                            Spacer()
                            ObsidianActionButton(title: "Apply", tint: ObsidianPalette.cyan, compact: true) {
                                desktopStore.applyPreset(preset)
                                contentState.layoutStatusMessage = "Applied built-in preset '\(preset.displayName)'."
                            }
                            ObsidianActionButton(title: "Customize Preset…", symbol: "plus.square.on.square", tint: ObsidianPalette.teal, compact: true) {
                                let cloned = desktopStore.clonePresetAsCustomLayout(preset)
                                contentState.expandedAppsEditorLayoutID = cloned.id
                                contentState.layoutStatusMessage = "Cloned '\(preset.displayName)' into editable layout '\(cloned.name)'."
                            }
                        }
                        .padding(.vertical, 3)
                    }

                    Divider()

                    Text("// CUSTOM OBSIDIAN LAYOUTS (\(desktopStore.customLayouts.count))")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(ObsidianPalette.emerald)

                    if desktopStore.customLayouts.isEmpty {
                        Text("No custom Obsidian layouts yet. Save your active desktop above or click 'Customize Preset…' to start editing.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(desktopStore.customLayouts) { layout in
                            customLayoutEditorRow(layout)
                        }
                    }

                    if let status = contentState.layoutStatusMessage {
                        Text(status)
                            .font(.caption.monospaced())
                            .foregroundStyle(ObsidianPalette.emerald)
                    }
                }
            }

            ThemedSurfaceCard(themeStore: themeStore) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        TintedIconBadge(systemName: "macwindow.badge.plus", color: ObsidianPalette.cyan, size: 28)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Persistent Per-App Window Memory")
                                .font(.headline)
                            Text("Remembers \(desktopStore.rememberedFrames.count) window frames and \(desktopStore.rememberedOpacities.count) opacity settings across closes and restarts.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        ObsidianActionButton(title: "Clear Remembered Positions", symbol: "trash.slash", tint: ObsidianPalette.crimson, compact: true) {
                            desktopStore.clearRememberedWindowPositions()
                            contentState.layoutStatusMessage = "Cleared remembered window frames and opacities."
                        }
                    }
                }
            }

            ThemedSurfaceCard(themeStore: themeStore) {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Classic Split Saved Profiles")
                        .font(.headline)
                    Text("Profiles used when Workspace Mode is switched to Classic Split.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    HStack(spacing: 8) {
                        TextField("Profile name (e.g., Coding + Corner VM)", text: $contentState.newLayoutNameDraft)
                            .textFieldStyle(.obsidian)
                        Button("Save Split Profile") {
                            if let saved = layoutStore.saveCurrentLayout(
                                named: contentState.newLayoutNameDraft,
                                floatingController: floatingController,
                                themeStore: themeStore
                            ) {
                                contentState.newLayoutNameDraft = ""
                                contentState.layoutStatusMessage = "Saved Classic Split profile '\(saved.name)'."
                            }
                        }
                        .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, prominent: true, compact: true))
                        .disabled(contentState.newLayoutNameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }

                    ForEach(layoutStore.allProfiles) { profile in
                        HStack(spacing: 10) {
                            Image(systemName: profile.isBuiltIn ? "sparkles.rectangle.stack" : "rectangle.3.group")
                                .foregroundStyle(layoutStore.activeProfileID == profile.id ? themeStore.accentColor : .secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(profile.name)
                                        .font(.subheadline.weight(.medium))
                                    if layoutStore.activeProfileID == profile.id {
                                        Text("Active")
                                            .font(.caption2.weight(.semibold))
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 1)
                                            .background(themeStore.accentColor.opacity(0.2), in: Capsule())
                                    }
                                }
                                Text("\(profile.arrangement.displayName) · \(Int(round(profile.splitRatio * 100)))% · \(profile.themePreset.displayName)")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Apply") {
                                layoutStore.applyProfile(profile, floatingController: floatingController, themeStore: themeStore)
                                contentState.layoutStatusMessage = "Applied split profile '\(profile.name)'."
                            }
                            .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, compact: true))

                            if !profile.isBuiltIn {
                                Button(role: .destructive) {
                                    layoutStore.deleteCustomProfile(id: profile.id)
                                } label: {
                                    Image(systemName: "trash")
                                }
                                .buttonStyle(.borderless)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
        }
    }

    private func customLayoutEditorRow(_ layout: SavedObsidianDesktopLayout) -> some View {
        let isActive = desktopStore.activePresetID == layout.id
        let isRenaming = contentState.renamingDesktopLayoutID == layout.id
        let isEditingApps = contentState.expandedAppsEditorLayoutID == layout.id

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "rectangle.3.group.fill")
                    .foregroundStyle(isActive ? ObsidianPalette.teal : .secondary)

                if isRenaming {
                    TextField("Layout Name", text: $contentState.renamingDesktopLayoutDraft)
                        .textFieldStyle(.obsidian(accent: ObsidianPalette.teal))
                        .frame(maxWidth: 220)
                    ObsidianActionButton(title: "Save", tint: ObsidianPalette.emerald, compact: true) {
                        desktopStore.renameCustomLayout(id: layout.id, newName: contentState.renamingDesktopLayoutDraft)
                        contentState.renamingDesktopLayoutID = nil
                    }
                    ObsidianActionButton(title: "Cancel", tint: .secondary, compact: true) {
                        contentState.renamingDesktopLayoutID = nil
                    }
                } else {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(layout.name)
                                .font(.subheadline.weight(.semibold))
                            if isActive {
                                Text("Active")
                                    .font(.caption2.weight(.bold))
                                    .foregroundStyle(ObsidianPalette.teal)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1)
                                    .background(ObsidianPalette.teal.opacity(0.18), in: Capsule())
                            }
                        }
                        Text("\(layout.windows.count) windows")
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer()

                if !isRenaming {
                    ObsidianActionButton(title: "Apply", tint: ObsidianPalette.cyan, compact: true) {
                        desktopStore.applyCustomLayout(id: layout.id)
                        contentState.layoutStatusMessage = "Applied '\(layout.name)'."
                    }
                    ObsidianActionButton(title: "Overwrite", tint: ObsidianPalette.emerald, compact: true) {
                        desktopStore.updateCustomLayoutFromCurrent(id: layout.id)
                        contentState.layoutStatusMessage = "Updated '\(layout.name)' with current desktop windows."
                    }
                    .help("Overwrite this layout with current open windows & frames")

                    ObsidianActionButton(title: isEditingApps ? "Done Apps" : "Apps", tint: ObsidianPalette.teal, compact: true) {
                        contentState.expandedAppsEditorLayoutID = isEditingApps ? nil : layout.id
                    }

                    Button {
                        contentState.renamingDesktopLayoutID = layout.id
                        contentState.renamingDesktopLayoutDraft = layout.name
                    } label: {
                        Image(systemName: "pencil")
                    }
                    .buttonStyle(.borderless)
                    .help("Rename layout")

                    Button {
                        _ = desktopStore.duplicateCustomLayout(id: layout.id)
                    } label: {
                        Image(systemName: "plus.square.on.square")
                    }
                    .buttonStyle(.borderless)
                    .help("Duplicate layout")

                    Button(role: .destructive) {
                        desktopStore.deleteCustomLayout(id: layout.id)
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.borderless)
                    .help("Delete layout")
                }
            }

            if isEditingApps {
                VStack(alignment: .leading, spacing: 6) {
                    Text("INCLUDED APPS (CLICK TO TOGGLE)")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundStyle(.secondary)

                    WrapGridHStack(spacing: 6) {
                        ForEach(ShermanAppKind.allCases.filter(\.isSingleton)) { kind in
                            let included = layout.windows.contains(where: { $0.appKind == kind })
                            Button {
                                desktopStore.toggleApp(kind, inCustomLayout: layout.id)
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: kind.symbolName)
                                        .font(.system(size: 9.5))
                                    Text(kind.title)
                                        .font(.system(size: 10, weight: .medium))
                                }
                                .foregroundStyle(included ? kind.accentColor : .secondary)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(included ? kind.accentColor.opacity(0.16) : ObsidianPalette.subtleFill, in: Capsule())
                                .overlay(Capsule().stroke(included ? kind.accentColor.opacity(0.55) : ObsidianPalette.hairline, lineWidth: 1))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(.top, 4)
            }
        }
        .padding(10)
        .background(ObsidianPalette.subtleFill, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(isActive ? ObsidianPalette.teal.opacity(0.45) : ObsidianPalette.hairline, lineWidth: 1))
    }

    // MARK: - 3. Connections & Tunnel

    private var connectionContent: some View {
        VStack(alignment: .leading, spacing: 18) {
            sectionHeader(
                codeTag: "// UNIVERSAL AI CONNECTIONS HUB",
                title: "AI Connections & Credentials",
                subtitle: "1-Click setup for Claude, Codex, Gemini, Cursor, VS Code, Windsurf, Local Streamable HTTP MCP, and OpenAI Secure Tunnel."
            )

            #if arch(arm64)
            AIConnectionsHubView(
                connectionManager: connectionManager,
                connector: connectionManager.aiConnector,
                tunnelModel: tunnelModel,
                themeStore: themeStore,
                sshConnectionManager: sshConnectionManager,
                agentVMManager: agentVMManager,
                defaultProjectSlug: projectWorkspaceManager.activeProject.slug
            ) { _ in
                contentState.selectedSection = .guiAndVM
            }
            #else
            AIConnectionsHubView(
                connectionManager: connectionManager,
                connector: connectionManager.aiConnector,
                tunnelModel: tunnelModel,
                themeStore: themeStore,
                sshConnectionManager: sshConnectionManager,
                defaultProjectSlug: projectWorkspaceManager.activeProject.slug
            ) { _ in
                contentState.selectedSection = .guiAndVM
            }
            #endif
        }
    }

    // MARK: - 4. Projects & Alerts

    private var projectsAndAlertsContent: some View {
        VStack(alignment: .leading, spacing: 18) {
            sectionHeader(
                codeTag: "// PROJECTS, ARTIFACTS & ALERTS",
                title: "Projects & AI Completion Alerts",
                subtitle: "Configure per-pair Project access, Workspace Root storage, per-session Run creation, and idle completion notifications."
            )

            scopeBarView

            ThemedSurfaceCard(themeStore: themeStore) {
                VStack(alignment: .leading, spacing: 10) {
                    let _ = scopeStore.revision
                    let scopeID = scopeState.selectedScopeID
                    let pairProfile = scopeStore.profile(for: scopeID)
                    HStack {
                        TintedIconBadge(systemName: "folder.badge.person.crop", color: ObsidianPalette.teal, size: 28)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Pair Project Access")
                                .font(.headline)
                            Text("Select which Sherman St projects \(scopeStore.shortDisplayName(for: scopeID.connectionID)) can read/write on \(scopeStore.shortDisplayName(for: scopeID.targetID)).")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    if !pairProfile.isProjectAllowed(projectWorkspaceManager.activeProject.slug) {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundStyle(ObsidianPalette.amber)
                            Text("Current top-bar project '\(projectWorkspaceManager.activeProject.name)' is not enabled for this pair.")
                                .font(.system(size: 10.5, design: .monospaced))
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .foregroundStyle(ObsidianPalette.amber)
                            Spacer()
                            ObsidianActionButton(title: "Allow Current Project", tint: ObsidianPalette.amber, filled: true, compact: true) {
                                let activeSlug = projectWorkspaceManager.activeProject.slug
                                scopeStore.mutateProfile(for: scopeID) { p in
                                    if !p.allowedProjectSlugs.contains(activeSlug) {
                                        p.allowedProjectSlugs.append(activeSlug)
                                    }
                                    p.activeProjectSlug = activeSlug
                                }
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(ObsidianPalette.amber.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(ObsidianPalette.amber.opacity(0.32), lineWidth: 1))
                    }

                    ForEach(projectWorkspaceManager.projects) { project in
                        let isAllowed = pairProfile.isProjectAllowed(project.slug)
                        let isActive = pairProfile.activeProjectSlug == project.slug
                        HStack(spacing: 8) {
                            Text(project.name)
                                .font(.system(size: 11, weight: .semibold))
                            Text("(\(project.slug))")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.secondary)
                            Spacer()
                            if isAllowed && isActive {
                                Text("ACTIVE")
                                    .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                                    .foregroundStyle(ObsidianPalette.emerald)
                            } else if isAllowed {
                                ObsidianActionButton(title: "Set Active", tint: ObsidianPalette.cyan, compact: true) {
                                    scopeStore.mutateProfile(for: scopeID) { $0.activeProjectSlug = project.slug }
                                }
                            }
                            ObsidianToggleSwitch(
                                isOn: Binding(
                                    get: { isAllowed },
                                    set: { enabled in
                                        scopeStore.mutateProfile(for: scopeID) { p in
                                            if enabled {
                                                if !p.allowedProjectSlugs.contains(project.slug) {
                                                    p.allowedProjectSlugs.append(project.slug)
                                                }
                                                if p.activeProjectSlug == nil {
                                                    p.activeProjectSlug = project.slug
                                                }
                                            } else {
                                                p.allowedProjectSlugs.removeAll { $0 == project.slug }
                                                if p.activeProjectSlug == project.slug {
                                                    p.activeProjectSlug = p.allowedProjectSlugs.first
                                                }
                                            }
                                        }
                                    }
                                ),
                                tint: ObsidianPalette.emerald
                            )
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(ObsidianPalette.subtleFill, in: RoundedRectangle(cornerRadius: 7))
                    }
                }
            }

            ThemedSurfaceCard(themeStore: themeStore) {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        TintedIconBadge(systemName: "folder.fill.badge.gearshape", color: ObsidianPalette.emerald, size: 28)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Sherman St Projects & Workspace Root")
                                .font(.headline)
                            Text("Stores projects, sanitized run traces (trace.json), screenshots, terminal logs, and shared VirtioFS files.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(projectWorkspaceManager.rootVolumeInfo.isExternalVolume ? "External Drive" : "Internal Disk")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(ObsidianPalette.emerald.opacity(0.18), in: Capsule())
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text(projectWorkspaceManager.rootVolumeInfo.path)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                        HStack(spacing: 12) {
                            Label("Volume: \(projectWorkspaceManager.rootVolumeInfo.volumeName)", systemImage: "internaldrive")
                            Label("Available: \(projectWorkspaceManager.rootVolumeInfo.formattedAvailableSpace)", systemImage: "checkmark.circle")
                                .foregroundStyle(.secondary)
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))

                    HStack(spacing: 10) {
                        ObsidianActionButton(title: "Choose Workspace Root…", symbol: "folder", tint: ObsidianPalette.emerald, filled: true, compact: true) {
                            projectWorkspaceManager.chooseWorkspaceRootDirectory()
                        }

                        ObsidianActionButton(title: "Open Folder", symbol: "arrow.up.right.square", tint: ObsidianPalette.cyan, compact: true) {
                            if projectWorkspaceManager.rootVolumeInfo.isMounted {
                                NSWorkspace.shared.open(projectWorkspaceManager.workspaceRootURL)
                            }
                        }
                        .disabled(!projectWorkspaceManager.rootVolumeInfo.isMounted)

                        ObsidianActionButton(title: "Use Default", tint: .secondary, compact: true) {
                            projectWorkspaceManager.resetWorkspaceRootToDefault()
                        }
                        .help("Reset Workspace Root back to ~/ShermanStWorkspace")
                    }
                }
            }

            ThemedSurfaceCard(themeStore: themeStore) {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        TintedIconBadge(systemName: "bell.and.waves.left.and.right.fill", color: ObsidianPalette.cyan, size: 28)
                        Text("Run Automation & Completion Alerts")
                            .font(.headline)
                    }

                    Toggle(
                        "Auto-start new Run per GUI / AI session",
                        isOn: $projectWorkspaceManager.autoStartNewRunPerSession
                    )
                    .font(.caption)
                    .toggleStyle(.obsidian(tint: ObsidianPalette.emerald))
                    .help("Automatically close the previous idle run and start a fresh Run directory whenever a new AI session begins")

                    Divider().overlay(ObsidianPalette.hairline)

                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 10) {
                            Text("COMPLETION IDLE COOLDOWN")
                                .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                            ObsidianRadioGroup(
                                options: TaskCompletionMonitor.cooldownOptions,
                                selection: $taskCompletionMonitor.idleCooldownSeconds,
                                label: { "\(Int($0))s" },
                                tint: ObsidianPalette.cyan
                            )
                        }
                        .help("Idle time after last tool completion before firing AI Task Completion alert")

                        HStack(spacing: 18) {
                            Toggle("Sound Chime", isOn: $taskCompletionMonitor.playCompletionChime)
                                .toggleStyle(.obsidian(tint: ObsidianPalette.emerald))
                                .help("Play a subtle chime when an AI task burst finishes")

                            Toggle("macOS Notifications", isOn: $taskCompletionMonitor.systemNotificationsEnabled)
                                .toggleStyle(.obsidian(tint: ObsidianPalette.emerald))
                                .help("Post a macOS Notification Banner when an AI task burst finishes")
                        }
                    }
                    .font(.caption)
                }
            }
        }
    }

    // MARK: - 5. Mini HUD & Security

    private var miniHUDAndSecurityContent: some View {
        MiniHUDAndSecuritySettingsContainer(
            themeStore: themeStore,
            securityModel: securityModel
        )
    }

    @ObservedObject private var scopeStore = ScopedProfileStore.shared
    @ObservedObject private var scopeState = ProfileScopeUIState.shared

    @ViewBuilder
    private var scopeBarView: some View {
        #if arch(arm64)
        ProfileScopeSelectorBar(
            scopeState: scopeState,
            scopeStore: scopeStore,
            connectionManager: connectionManager,
            sshConnectionManager: sshConnectionManager,
            agentVMManager: agentVMManager,
            defaultProjectSlug: projectWorkspaceManager.activeProject.slug,
            compact: false,
            showLifecycleActions: true
        )
        #else
        ProfileScopeSelectorBar(
            scopeState: scopeState,
            scopeStore: scopeStore,
            connectionManager: connectionManager,
            sshConnectionManager: sshConnectionManager,
            defaultProjectSlug: projectWorkspaceManager.activeProject.slug,
            compact: false,
            showLifecycleActions: true
        )
        #endif
    }

    // MARK: - 6. Terminal Supervision

    private var terminalSupervisionContent: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .top) {
                sectionHeader(
                    codeTag: "// SUPERVISED TERMINAL EXECUTION",
                    title: "Terminal Supervision",
                    subtitle: "Configure pair-scoped terminal access, time-boxed leases, command budget guardrails, shell startup files, denied patterns, and SSH agent forwarding."
                )
                Spacer()
                ObsidianActionButton(title: "Startup Readiness…", symbol: "checkmark.shield.fill", tint: ObsidianPalette.emerald, compact: true) {
                    NotificationCenter.default.post(name: SpatialCommandNotifications.openStartupReadiness, object: nil)
                }
            }

            scopeBarView

            TerminalSupervisionSettingsContainer(
                themeStore: themeStore,
                securityModel: securityModel,
                hudController: hudController
            )
        }
    }

    // MARK: - 7. GUI Supervision

    private var guiAndVMContent: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .top) {
                sectionHeader(
                    codeTag: "// SUPERVISED GUI GUARDRAILS",
                    title: "GUI Supervision",
                    subtitle: "Configure per-pair screen capture, GUI input leases, per-session action budgets, and host-wide emergency kill-switch shortcuts."
                )
                Spacer()
                ObsidianActionButton(title: "Startup Readiness…", symbol: "checkmark.shield.fill", tint: ObsidianPalette.emerald, compact: true) {
                    NotificationCenter.default.post(name: SpatialCommandNotifications.openStartupReadiness, object: nil)
                }
            }

            scopeBarView

            ThemedSurfaceCard(themeStore: themeStore) {
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        TintedIconBadge(systemName: "hand.raised.shield.fill", color: .orange, size: 28)
                        Text("Supervised GUI Controls (Active Pair)")
                            .font(.headline)
                    }

                    HStack(spacing: 20) {
                        HStack(spacing: 8) {
                            Text("Enable Screen Capture")
                                .font(.caption.weight(.semibold))
                            ObsidianToggleSwitch(
                                isOn: Binding(
                                    get: { appsModel.screenCaptureEnabled },
                                    set: { appsModel.setScreenCaptureEnabled($0) }
                                ),
                                tint: ObsidianPalette.cyan
                            )
                        }
                        HStack(spacing: 8) {
                            Text("Enable GUI Input")
                                .font(.caption.weight(.semibold))
                            ObsidianToggleSwitch(
                                isOn: Binding(
                                    get: { appsModel.guiInputEnabled },
                                    set: { appsModel.setGUIInputEnabled($0) }
                                ),
                                tint: ObsidianPalette.amber
                            )
                        }
                        Spacer()
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Text("SESSION DURATION (PRESETS OR CUSTOM)")
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(.secondary)
                        ObsidianOptionalRadioGroup(
                            options: SupervisedGUISessionDuration.allCases,
                            selection: appsModel.selectedGUIDurationPreset,
                            onSelect: { appsModel.updateSessionDuration($0) },
                            label: { $0.displayName },
                            tint: ObsidianPalette.amber
                        )
                        ObsidianCustomDurationInputRow(
                            valueText: $appsModel.customGUIDurationValueText,
                            unit: appsModel.customGUIDurationUnit,
                            onChangeUnit: { appsModel.setCustomGUIDurationUnit($0) },
                            effectiveSeconds: appsModel.guiSessionDurationSeconds,
                            errorMessage: appsModel.customGUIDurationError,
                            tint: ObsidianPalette.amber,
                            onCommit: { appsModel.applyCustomGUIDurationFromInput() }
                        )
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("EMERGENCY KILL-SWITCH SHORTCUT")
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(.secondary)
                        ObsidianShortcutRecorderButton(
                            title: nil,
                            currentSymbol: appsModel.effectiveKillSwitchSymbol,
                            defaultSymbol: EmergencyKillSwitchShortcut.controlOptionK.displaySymbol,
                            tint: ObsidianPalette.crimson,
                            menuController: .shared,
                            conflictsWith: { SupervisedGUIPolicyStore.shared.effectiveMiniHUDHotkey },
                            onRecord: { appsModel.updateCustomKillSwitchShortcut($0) },
                            onReset: { appsModel.resetKillSwitchToDefault() },
                            onClear: { appsModel.clearKillSwitchShortcut() }
                        )
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Text("ACTION BUDGET GUARDRAIL")
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(.secondary)
                        ObsidianOptionalRadioGroup(
                            options: SupervisedGUIActionBudget.allCases,
                            selection: appsModel.selectedGUIBudgetPreset,
                            onSelect: { appsModel.updateActionBudget($0) },
                            label: { $0.displayName },
                            tint: ObsidianPalette.cyan
                        )
                        ObsidianCustomBudgetInputRow(
                            valueText: $appsModel.customGUIBudgetText,
                            unitNoun: "actions",
                            effectiveCount: appsModel.guiActionBudgetCount,
                            errorMessage: appsModel.customGUIBudgetError,
                            tint: ObsidianPalette.cyan,
                            onCommit: { appsModel.applyCustomGUIBudgetFromInput() }
                        )
                    }

                    Divider().overlay(ObsidianPalette.hairline)

                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Redact non-allowlisted apps in screenshots")
                                .font(.caption.weight(.semibold))
                            Text("Automatically excludes windows outside Allowed Apps when capturing Host Mac & Virtual Display.")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        ObsidianToggleSwitch(
                            isOn: Binding(
                                get: { appsModel.redactNonAllowlistedAppsInScreenshots },
                                set: { appsModel.updateRedactNonAllowlistedApps($0) }
                            ),
                            tint: ObsidianPalette.cyan
                        )
                    }

                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Target-scoped files in Agent VM")
                                .font(.caption.weight(.semibold))
                            Text("Routes file.* operations strictly to the active Agent VM guest root instead of host Mac.")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        ObsidianToggleSwitch(
                            isOn: Binding(
                                get: { appsModel.targetScopedFilesInAgentVM },
                                set: { appsModel.updateTargetScopedFilesInAgentVM($0) }
                            ),
                            tint: ObsidianPalette.emerald
                        )
                    }

                    if let sshManager = sshConnectionManager {
                        Divider().overlay(ObsidianPalette.hairline)
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Remote SSH Targets (\(sshManager.profiles.count))")
                                    .font(.caption.weight(.semibold))
                                Text(sshManager.selectedProfile.map { "Selected: \($0.alias) (\($0.userAtHost)) · root: \($0.pinnedRemoteRoot)" } ?? "No Remote SSH target onboarded yet.")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            ObsidianActionButton(title: "Add / Onboarding…", symbol: "network.badge.shield.half.filled", tint: ObsidianPalette.emerald, compact: true) {
                                sshManager.openOnboarding(editing: nil)
                            }
                        }
                    }

                    Text(appsModel.selectedDuration.isSessionModeEnabled
                         ? "Approved GUI sessions auto-approve subsequent GUI actions for \(appsModel.selectedDuration.longDisplayName) (or until budget pause / Kill-Switch \(appsModel.effectiveKillSwitchSymbol))."
                         : "Per-command mode: every supervised GUI action requires individual local approval before running.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    if let statusMessage = appsModel.statusMessage, !statusMessage.isEmpty {
                        Text(statusMessage)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(ObsidianPalette.teal)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            ThemedSurfaceCard(themeStore: themeStore) {
                HStack(spacing: 12) {
                    TintedIconBadge(systemName: "arrow.triangle.turn.up.right.circle.fill", color: ObsidianPalette.cyan, size: 26)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Relocated Workspace Boundaries & Sandboxes")
                            .font(.subheadline.weight(.semibold))
                        Text("Manage Sensitive-App Denylist in the Access Control app and Agent VM / SSH Targets in VM, SSH & Display Studio.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    ObsidianActionButton(title: "VM Studio…", symbol: "server.rack", tint: ObsidianPalette.cyan, compact: true) {
                        NotificationCenter.default.post(name: SpatialCommandNotifications.openVMAndDisplayStudio, object: nil)
                    }
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: SupervisedGUIPolicyStore.killSwitchDidChangeNotification)) { _ in
            appsModel.reload()
        }
    }

    private func sectionHeader(codeTag: String = "// SYSTEM CONFIGURATION", title: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(codeTag)
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundStyle(ObsidianPalette.cyan)
            Text(title)
                .font(.title2.weight(.semibold))
            Text(subtitle)
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - 5. Mini HUD & Security Settings View

private struct MiniHUDAndSecuritySettingsContainer: View {
    @ObservedObject var themeStore: ShermanStThemeStore
    @ObservedObject var securityModel: SecuritySettingsModel

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("// MINI HUD & BIOMETRIC GUARDRAILS")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(ObsidianPalette.amber)
                    Text("Mini HUD & Security Hardening")
                        .font(.title2.weight(.semibold))
                    Text("Configure adaptive Mini HUD visibility, universal global summon shortcut, approval notifications, and Touch ID enforcement.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                ObsidianActionButton(title: "Readiness Check…", symbol: "checkmark.shield.fill", tint: ObsidianPalette.emerald, compact: true) {
                    NotificationCenter.default.post(name: SpatialCommandNotifications.openStartupReadiness, object: nil)
                }
            }

            ThemedSurfaceCard(themeStore: themeStore) {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        TintedIconBadge(systemName: "bell.badge.fill", color: ObsidianPalette.amber, size: 28)
                        Text("Approval Notifications & Mini HUD")
                            .font(.headline)
                        Spacer()
                        Text(securityModel.effectiveMiniHUDHotkeySymbol)
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundStyle(ObsidianPalette.cyan)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(ObsidianPalette.cyan.opacity(0.14), in: Capsule())
                    }

                    Toggle(
                        "Show macOS notification banners when an approval is pending",
                        isOn: $securityModel.approvalNotificationsEnabled
                    )
                    .toggleStyle(.obsidian(tint: ObsidianPalette.amber))
                    Text("Delivers a macOS Notification Center banner with sound and inline Approve / Decline actions whenever a command or GUI session needs review.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Divider().overlay(ObsidianPalette.hairline)

                    Toggle(
                        "Auto-show Mini HUD on AI activity & approvals",
                        isOn: $securityModel.miniHUDAutoShowOnActivity
                    )
                    .toggleStyle(.obsidian(tint: ObsidianPalette.cyan))
                    .help("Automatically summons the adaptive Mini HUD above other apps whenever approvals, alerts, live GUI screens, live terminal streams, file actions, or completion notices happen.")

                    Toggle(
                        "Auto-hide Mini HUD when standby / idle",
                        isOn: $securityModel.miniHUDAutoHideWhenIdle
                    )
                    .toggleStyle(.obsidian(tint: ObsidianPalette.cyan))
                    .help("Automatically dismisses the Mini HUD ~2.5s after activity settles into standby (paused whenever your pointer hovers over it).")

                    VStack(alignment: .leading, spacing: 6) {
                        Text("UNIVERSAL MINI HUD HOTKEY")
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(.secondary)
                        ObsidianShortcutRecorderButton(
                            title: nil,
                            currentSymbol: securityModel.effectiveMiniHUDHotkeySymbol,
                            defaultSymbol: MiniHUDHotkeyShortcut.controlOptionM.displaySymbol,
                            tint: ObsidianPalette.cyan,
                            menuController: .shared,
                            conflictsWith: { SupervisedGUIPolicyStore.shared.effectiveKillSwitchShortcutForMatching },
                            onRecord: { securityModel.updateCustomMiniHUDHotkey($0) },
                            onReset: { securityModel.resetMiniHUDHotkeyToDefault() },
                            onClear: { securityModel.clearMiniHUDHotkey() }
                        )
                    }
                    .help("Summon or dismiss the Context-Aware Mini HUD from any macOS Space or app without stealing focus.")

                    if let conflict = securityModel.miniHUDConflictWarning {
                        HStack(spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(ObsidianPalette.amber)
                            Text(conflict)
                                .font(.caption)
                                .foregroundStyle(ObsidianPalette.amber)
                        }
                        .padding(8)
                        .background(ObsidianPalette.amber.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                    } else {
                        Text("Press \(securityModel.effectiveMiniHUDHotkeySymbol) anywhere on macOS to summon or dismiss the hovering Mini HUD without switching focus.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: SupervisedGUIPolicyStore.killSwitchDidChangeNotification)) { _ in
                securityModel.refreshMiniHUDConflictWarning()
            }

            ThemedSurfaceCard(themeStore: themeStore) {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        TintedIconBadge(systemName: "touchid", color: .green, size: 28)
                        Text("Biometric Approval Hardening")
                            .font(.headline)
                    }

                    Toggle(
                        "Require Touch ID / macOS authentication to approve requests",
                        isOn: $securityModel.requireBiometricApproval
                    )
                    .toggleStyle(.obsidian(tint: ObsidianPalette.emerald))
                    .accessibilityIdentifier("securitySettings.requireBiometricApproval")

                    Text(securityModel.requireBiometricApproval
                         ? "Approving challenges triggers LocalAuthentication (.deviceOwnerAuthentication) before recording decisions."
                         : "Default: approvals confirm locally on click without Touch ID prompts.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}

// MARK: - 6. Terminal Supervision Settings View

private struct TerminalSupervisionSettingsContainer: View {
    @ObservedObject var themeStore: ShermanStThemeStore
    @ObservedObject var securityModel: SecuritySettingsModel
    @ObservedObject var hudController: SupervisionHUDController
    @ObservedObject private var scopeState = ProfileScopeUIState.shared
    @ObservedObject private var scopeStore = ScopedProfileStore.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            ThemedSurfaceCard(themeStore: themeStore) {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        TintedIconBadge(systemName: "bolt.shield.fill", color: ObsidianPalette.teal, size: 28)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Supervised Terminal Controls (Active Pair)")
                                .font(.headline)
                            Text("Approve once per session instead of every command. Permanent deletion stays hard-blocked and critical security changes always prompt.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Enable terminal.run for Active Pair")
                                .font(.caption.weight(.semibold))
                            Text("When off, all terminal.run requests on \(scopeStore.shortScopeLabel(for: scopeState.selectedScopeID)) are denied.")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        ObsidianToggleSwitch(
                            isOn: Binding(
                                get: { securityModel.terminalEnabled },
                                set: { securityModel.setTerminalEnabled($0) }
                            ),
                            tint: ObsidianPalette.emerald
                        )
                    }

                    Divider().overlay(ObsidianPalette.hairline)

                    Toggle(
                        "Require local approval for non-routine commands",
                        isOn: Binding(
                            get: { securityModel.terminalApprovalRequired },
                            set: { securityModel.setTerminalApprovalRequired($0) }
                        )
                    )
                    .toggleStyle(.obsidian(tint: ObsidianPalette.amber))

                    VStack(alignment: .leading, spacing: 8) {
                        Text("SESSION DURATION (PRESETS OR CUSTOM)")
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(.secondary)
                        ObsidianOptionalRadioGroup(
                            options: SupervisedTerminalSessionDuration.allCases,
                            selection: securityModel.selectedTerminalDurationPreset,
                            onSelect: { securityModel.setTerminalSessionDuration($0) },
                            label: { $0.displayName },
                            tint: ObsidianPalette.teal
                        )
                        ObsidianCustomDurationInputRow(
                            valueText: $securityModel.customTerminalDurationValueText,
                            unit: securityModel.customTerminalDurationUnit,
                            onChangeUnit: { securityModel.setCustomTerminalDurationUnit($0) },
                            effectiveSeconds: securityModel.terminalSessionDurationSeconds,
                            errorMessage: securityModel.customTerminalDurationError,
                            tint: ObsidianPalette.teal,
                            onCommit: { securityModel.applyCustomTerminalDurationFromInput() }
                        )
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Text("COMMAND BUDGET GUARDRAIL")
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(.secondary)
                        ObsidianOptionalRadioGroup(
                            options: SupervisedTerminalCommandBudget.allCases,
                            selection: securityModel.selectedTerminalBudgetPreset,
                            onSelect: { securityModel.setTerminalCommandBudget($0) },
                            label: { $0.displayName },
                            tint: ObsidianPalette.cyan
                        )
                        ObsidianCustomBudgetInputRow(
                            valueText: $securityModel.customTerminalBudgetText,
                            unitNoun: "cmds",
                            effectiveCount: securityModel.terminalCommandBudgetCount,
                            errorMessage: securityModel.customTerminalBudgetError,
                            tint: ObsidianPalette.cyan,
                            onCommit: { securityModel.applyCustomTerminalBudgetFromInput() }
                        )
                    }

                    Text(securityModel.terminalSessionDurationSeconds > 0
                         ? "When an AI runs a non-routine terminal command, you approve once for \(SupervisedDurationUnit.formatLongDuration(seconds: securityModel.terminalSessionDurationSeconds)). Subsequent commands run without re-prompting until the timer expires or the budget pauses."
                         : "Per-command mode: every non-routine terminal command prompts for individual one-use approval.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Divider()

                    HStack(spacing: 10) {
                        if let session = hudController.activeTerminalSession {
                            Circle()
                                .fill(hudController.isTerminalPaused ? ObsidianPalette.amber : ObsidianPalette.emerald)
                                .frame(width: 8, height: 8)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(hudController.isTerminalPaused ? "Terminal Session Paused" : "Terminal Session Active")
                                    .font(.subheadline.weight(.semibold))
                                let budgetPart = session.commandBudget.map { " · \(session.commandCount)/\($0) cmds" } ?? " · \(session.commandCount) cmds"
                                Text("Remaining: \(hudController.terminalRemainingTimeText)\(budgetPart)")
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if hudController.isTerminalPaused {
                                ObsidianActionButton(title: "Resume", tint: ObsidianPalette.emerald, filled: true, compact: true) {
                                    hudController.resumeTerminalSession(scopeID: scopeState.selectedScopeID)
                                }
                            } else {
                                ObsidianActionButton(title: "Pause", tint: ObsidianPalette.amber, compact: true) {
                                    hudController.pauseTerminalSession(scopeID: scopeState.selectedScopeID)
                                }
                            }
                            ObsidianActionButton(title: "Stop", tint: ObsidianPalette.crimson, compact: true) {
                                hudController.stopTerminalSession(scopeID: scopeState.selectedScopeID)
                            }
                        } else {
                            Circle()
                                .fill(Color.secondary.opacity(0.6))
                                .frame(width: 8, height: 8)
                            Text("No active terminal session")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            ObsidianActionButton(
                                title: "Start \(securityModel.terminalSessionDuration.isSessionModeEnabled ? securityModel.terminalSessionDuration.displayName : "10 min") Session Now",
                                symbol: "play.fill",
                                tint: ObsidianPalette.teal,
                                filled: true,
                                compact: true
                            ) {
                                hudController.startLocalTerminalSession(scopeID: scopeState.selectedScopeID)
                            }
                        }
                    }
                }
            }

            ThemedSurfaceCard(themeStore: themeStore) {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        TintedIconBadge(systemName: "terminal.fill", color: .teal, size: 28)
                        Text("Shell Execution & SSH Agent (Active Pair)")
                            .font(.headline)
                    }

                    Toggle(
                        "Load user Zsh environment (.zshenv)",
                        isOn: Binding(
                            get: { securityModel.loadUserZshStartupFiles },
                            set: { securityModel.setLoadUserZshStartupFiles($0) }
                        )
                    )
                    .toggleStyle(.obsidian(tint: ObsidianPalette.teal))
                    .accessibilityIdentifier("terminalSettings.loadUserZshStartupFiles")

                    Text(securityModel.loadUserZshStartupFiles
                         ? "Sherman St will run your .zshenv before supervised commands (arbitrary user code can modify PATH or functions)."
                         : "Default: /bin/zsh -f with a clean constructed environment (.zshenv skipped).")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Divider().overlay(ObsidianPalette.hairline)

                    Toggle(
                        "Forward macOS SSH agent (SSH_AUTH_SOCK) to approved terminal commands",
                        isOn: Binding(
                            get: { securityModel.forwardSSHAgentSocket },
                            set: { securityModel.setForwardSSHAgentSocket($0) }
                        )
                    )
                    .toggleStyle(.obsidian(tint: ObsidianPalette.amber))
                    .accessibilityIdentifier("terminalSettings.forwardSSHAgentSocket")

                    Text(securityModel.forwardSSHAgentSocket
                         ? "Warning: terminal.run subprocesses receive SSH_AUTH_SOCK. Control-plane API keys remain scrubbed."
                         : "Default (off): SSH_AUTH_SOCK is scrubbed from supervised terminal subprocesses.")
                        .font(.caption)
                        .foregroundStyle(securityModel.forwardSSHAgentSocket ? .orange : .secondary)
                }
            }

            ThemedSurfaceCard(themeStore: themeStore) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        TintedIconBadge(systemName: "xmark.shield.fill", color: ObsidianPalette.crimson, size: 28)
                        Text("Denied Command Patterns (Active Pair)")
                            .font(.headline)
                    }
                    Text("Any terminal.run command matching these substrings or wildcards is blocked before execution on this pair.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    ForEach(securityModel.deniedCommandPatterns, id: \.self) { pattern in
                        HStack {
                            Text(pattern)
                                .font(.system(size: 11, design: .monospaced))
                            Spacer()
                            ObsidianActionButton(title: "Remove", symbol: "trash", tint: ObsidianPalette.crimson, compact: true) {
                                securityModel.removeDeniedCommandPattern(pattern)
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(ObsidianPalette.subtleFill, in: RoundedRectangle(cornerRadius: 7))
                    }

                    HStack(spacing: 8) {
                        TextField("Pattern (e.g., curl *|sh or sudo rm)", text: $securityModel.newDeniedCommandPatternDraft)
                            .textFieldStyle(.obsidian(accent: ObsidianPalette.crimson))
                        ObsidianActionButton(title: "Block Pattern", symbol: "plus", tint: ObsidianPalette.crimson, filled: true, compact: true) {
                            securityModel.addDeniedCommandPattern()
                        }
                    }
                }
            }
        }
    }
}
