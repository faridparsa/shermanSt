import AppKit
import ShermanStCore
import SwiftUI

@MainActor
final class WorkspaceViewModel: ObservableObject {
    @Published var selectedMode: ExecutionTargetMode
    @Published var isConnectionPopoverPresented: Bool = false
    @Published var isLayoutPopoverPresented: Bool = false
    @Published var isProjectPopoverPresented: Bool = false
    @Published var saveLayoutNameDraft: String = ""
    @Published var screenRecordingGranted: Bool = false
    @Published var accessibilityGranted: Bool = false
    @Published var isDividerHovered: Bool = false

    private let policyStore: SupervisedGUIPolicyStore
    private var modeObserver: NSObjectProtocol?

    init(policyStore: SupervisedGUIPolicyStore = .shared) {
        self.policyStore = policyStore
        self.selectedMode = policyStore.executionTargetMode
        self.modeObserver = NotificationCenter.default.addObserver(
            forName: SupervisedGUIPolicyStore.executionTargetModeDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let stored = self.policyStore.executionTargetMode
                if self.selectedMode != stored {
                    self.selectedMode = stored
                }
            }
        }
    }

    func setExecutionMode(_ mode: ExecutionTargetMode) {
        selectedMode = mode
        policyStore.executionTargetMode = mode
    }

    func refreshPermissions() {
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

/// Default Workspace view (/ ):
/// - Top compact control bar (Execution Mode, Connection Pill, Layout Profiles, PiP buttons)
/// - Reorderable / toggleable Workspace modules via `WorkspaceLayoutStore`
/// - GeometryReader-based resizable split (persisted 72% Screen / 28% Terminal ratio)
/// - Native root `.sheet(item:)` for Approvals (zero ZStack overlay occlusion)
struct WorkspaceView: View {
    @ObservedObject var connectionManager: ControlPlaneConnectionManager
    @ObservedObject var hudController: SupervisionHUDController
    @ObservedObject var liveTerminalModel: LiveTerminalSessionModel
    @ObservedObject var screenPreviewModel: LiveScreenPreviewModel
    @ObservedObject var floatingController: FloatingViewportWindowController
    @ObservedObject var miniHUDController: MiniSupervisionHUDController
    @ObservedObject var themeStore: ShermanStThemeStore
    @ObservedObject var layoutStore: WorkspaceLayoutStore
    @ObservedObject var telemetryModel: ExecutionTelemetryModel
    @ObservedObject var virtualDisplayManager: VirtualDisplayManager
    #if arch(arm64)
    @ObservedObject var agentVMManager: AgentVMManager
    #endif
    let approvalCenterModel: LocalApprovalCenterModel
    let activityLog: LocalActivityLog
    let grantInventoryModel: SensitiveGrantInventoryModel
    let mountedVolumeBrowserModel: MountedVolumeBrowserModel?
    @ObservedObject var projectWorkspaceManager: ProjectWorkspaceManager
    @ObservedObject var taskCompletionMonitor: TaskCompletionMonitor
    @ObservedObject var readinessModel: StartupReadinessModel
    @ObservedObject var desktopStore: ObsidianDesktopStore
    @ObservedObject var benchStore: PromptTestBenchStore
    @ObservedObject private var backgroundAppSession = BackgroundAppSessionManager.shared
    var sshConnectionManager: SSHGuestConnectionManager? = nil
    let openApprovalsTab: () -> Void
    let reviewPendingApprovalSheet: () -> Void
    let onToggleTakeover: () -> Void
    let openSettingsSection: (SettingsSection) -> Void

    @StateObject private var model = WorkspaceViewModel()
    @StateObject private var spatialInteraction = SpatialNodeInteractionModel()

    var body: some View {
        Group {
            if layoutStore.canvasMode == .obsidianDesktop {
                #if arch(arm64)
                ObsidianDesktopView(
                    desktopStore: desktopStore,
                    themeStore: themeStore,
                    layoutStore: layoutStore,
                    telemetryModel: telemetryModel,
                    screenPreviewModel: screenPreviewModel,
                    liveTerminalModel: liveTerminalModel,
                    hudController: hudController,
                    miniHUDController: miniHUDController,
                    connectionManager: connectionManager,
                    floatingController: floatingController,
                    virtualDisplayManager: virtualDisplayManager,
                    agentVMManager: agentVMManager,
                    approvalCenterModel: approvalCenterModel,
                    activityLog: activityLog,
                    grantInventoryModel: grantInventoryModel,
                    mountedVolumeBrowserModel: mountedVolumeBrowserModel,
                    projectWorkspaceManager: projectWorkspaceManager,
                    taskCompletionMonitor: taskCompletionMonitor,
                    benchStore: benchStore,
                    readinessModel: readinessModel,
                    sshConnectionManager: sshConnectionManager,
                    policyStore: .shared,
                    selectedMode: model.selectedMode,
                    screenRecordingGranted: model.screenRecordingGranted,
                    accessibilityGranted: model.accessibilityGranted,
                    onSwitchMode: { switchExecutionMode($0) },
                    onToggleTakeover: onToggleTakeover,
                    onRunSlashCommand: { handleSlashCommand($0) },
                    onOpenReadinessChecklist: {
                        readinessModel.openChecklist(
                            localMCPRunning: connectionManager.isLocalMCPListening,
                            tunnelID: connectionManager.tunnelID
                        )
                    },
                    connectionPopoverBuilder: { AnyView(connectionPopoverContent) }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                #else
                ObsidianDesktopView(
                    desktopStore: desktopStore,
                    themeStore: themeStore,
                    layoutStore: layoutStore,
                    telemetryModel: telemetryModel,
                    screenPreviewModel: screenPreviewModel,
                    liveTerminalModel: liveTerminalModel,
                    hudController: hudController,
                    miniHUDController: miniHUDController,
                    connectionManager: connectionManager,
                    floatingController: floatingController,
                    virtualDisplayManager: virtualDisplayManager,
                    approvalCenterModel: approvalCenterModel,
                    activityLog: activityLog,
                    grantInventoryModel: grantInventoryModel,
                    mountedVolumeBrowserModel: mountedVolumeBrowserModel,
                    projectWorkspaceManager: projectWorkspaceManager,
                    taskCompletionMonitor: taskCompletionMonitor,
                    benchStore: benchStore,
                    readinessModel: readinessModel,
                    sshConnectionManager: sshConnectionManager,
                    policyStore: .shared,
                    selectedMode: model.selectedMode,
                    screenRecordingGranted: model.screenRecordingGranted,
                    accessibilityGranted: model.accessibilityGranted,
                    onSwitchMode: { switchExecutionMode($0) },
                    onToggleTakeover: onToggleTakeover,
                    onRunSlashCommand: { handleSlashCommand($0) },
                    onOpenReadinessChecklist: {
                        readinessModel.openChecklist(
                            localMCPRunning: connectionManager.isLocalMCPListening,
                            tunnelID: connectionManager.tunnelID
                        )
                    },
                    connectionPopoverBuilder: { AnyView(connectionPopoverContent) }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                #endif
            } else {
                GeometryReader { legacyGeo in
                    ZStack(alignment: .topLeading) {
                        VStack(spacing: 0) {
                            GeometryReader { headerGeo in
                        let isCompactWidth = headerGeo.size.width < 1180
                        floatingTopCommandPill(isCompactWidth: isCompactWidth)
                            .frame(maxWidth: .infinity, maxHeight: 44, alignment: .center)
                    }
                    .frame(height: 44)
                    .padding(.horizontal, 14)
                    .padding(.top, 8)
                    .padding(.bottom, 6)
                    .background(themeStore.showsTechnicalDotGrid ? AnyShapeStyle(ObsidianPalette.canvas) : AnyShapeStyle(themeStore.canvasBackground))

                    if !approvalCenterModel.pendingChallenges.isEmpty {
                        pendingApprovalBanner
                    }

                    if let completion = taskCompletionMonitor.activeCompletionBanner {
                        taskCompletionToastBanner(completion)
                    }

                    if layoutStore.canvasMode == .spatialCanvas {
                        #if arch(arm64)
                        SpatialCanvasWorkspaceView(
                            themeStore: themeStore,
                            layoutStore: layoutStore,
                            telemetryModel: telemetryModel,
                            screenPreviewModel: screenPreviewModel,
                            liveTerminalModel: liveTerminalModel,
                            hudController: hudController,
                            connectionManager: connectionManager,
                            floatingController: floatingController,
                            virtualDisplayManager: virtualDisplayManager,
                            agentVMManager: agentVMManager,
                            approvalCenterModel: approvalCenterModel,
                            activityLog: activityLog,
                            grantInventoryModel: grantInventoryModel,
                            mountedVolumeBrowserModel: mountedVolumeBrowserModel,
                            projectWorkspaceManager: projectWorkspaceManager,
                            taskCompletionMonitor: taskCompletionMonitor,
                            sshConnectionManager: sshConnectionManager,
                            policyStore: .shared,
                            selectedMode: model.selectedMode,
                            screenRecordingGranted: model.screenRecordingGranted,
                            accessibilityGranted: model.accessibilityGranted,
                            interactionModel: spatialInteraction,
                            onSwitchMode: { switchExecutionMode($0) },
                            onToggleTakeover: onToggleTakeover,
                            onOpenSettingsSection: openSettingsSection,
                            onRunSlashCommand: { handleSlashCommand($0) }
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        #else
                        SpatialCanvasWorkspaceView(
                            themeStore: themeStore,
                            layoutStore: layoutStore,
                            telemetryModel: telemetryModel,
                            screenPreviewModel: screenPreviewModel,
                            liveTerminalModel: liveTerminalModel,
                            hudController: hudController,
                            connectionManager: connectionManager,
                            floatingController: floatingController,
                            virtualDisplayManager: virtualDisplayManager,
                            approvalCenterModel: approvalCenterModel,
                            activityLog: activityLog,
                            grantInventoryModel: grantInventoryModel,
                            mountedVolumeBrowserModel: mountedVolumeBrowserModel,
                            projectWorkspaceManager: projectWorkspaceManager,
                            taskCompletionMonitor: taskCompletionMonitor,
                            sshConnectionManager: sshConnectionManager,
                            policyStore: .shared,
                            selectedMode: model.selectedMode,
                            screenRecordingGranted: model.screenRecordingGranted,
                            accessibilityGranted: model.accessibilityGranted,
                            interactionModel: spatialInteraction,
                            onSwitchMode: { switchExecutionMode($0) },
                            onToggleTakeover: onToggleTakeover,
                            onOpenSettingsSection: openSettingsSection,
                            onRunSlashCommand: { handleSlashCommand($0) }
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        #endif
                    } else {
                        #if arch(arm64)
                        SplitViewProDashboard(
                            themeStore: themeStore,
                            layoutStore: layoutStore,
                            telemetryModel: telemetryModel,
                            screenPreviewModel: screenPreviewModel,
                            liveTerminalModel: liveTerminalModel,
                            hudController: hudController,
                            connectionManager: connectionManager,
                            floatingController: floatingController,
                            virtualDisplayManager: virtualDisplayManager,
                            agentVMManager: agentVMManager,
                            approvalCenterModel: approvalCenterModel,
                            activityLog: activityLog,
                            grantInventoryModel: grantInventoryModel,
                            mountedVolumeBrowserModel: mountedVolumeBrowserModel,
                            projectWorkspaceManager: projectWorkspaceManager,
                            taskCompletionMonitor: taskCompletionMonitor,
                            sshConnectionManager: sshConnectionManager,
                            policyStore: .shared,
                            selectedMode: model.selectedMode,
                            screenRecordingGranted: model.screenRecordingGranted,
                            accessibilityGranted: model.accessibilityGranted,
                            onSwitchMode: { switchExecutionMode($0) },
                            onToggleTakeover: onToggleTakeover,
                            onOpenSettingsSection: openSettingsSection,
                            liveScreenSurface: { AnyView(screenViewportPane) }
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        #else
                        SplitViewProDashboard(
                            themeStore: themeStore,
                            layoutStore: layoutStore,
                            telemetryModel: telemetryModel,
                            screenPreviewModel: screenPreviewModel,
                            liveTerminalModel: liveTerminalModel,
                            hudController: hudController,
                            connectionManager: connectionManager,
                            floatingController: floatingController,
                            virtualDisplayManager: virtualDisplayManager,
                            approvalCenterModel: approvalCenterModel,
                            activityLog: activityLog,
                            grantInventoryModel: grantInventoryModel,
                            mountedVolumeBrowserModel: mountedVolumeBrowserModel,
                            projectWorkspaceManager: projectWorkspaceManager,
                            taskCompletionMonitor: taskCompletionMonitor,
                            sshConnectionManager: sshConnectionManager,
                            policyStore: .shared,
                            selectedMode: model.selectedMode,
                            screenRecordingGranted: model.screenRecordingGranted,
                            accessibilityGranted: model.accessibilityGranted,
                            onSwitchMode: { switchExecutionMode($0) },
                            onToggleTakeover: onToggleTakeover,
                            onOpenSettingsSection: openSettingsSection,
                            liveScreenSurface: { AnyView(screenViewportPane) }
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        #endif
                    }
                }
                        .background(
                            WorkspaceKeyShortcutBridge(
                                screenPreviewModel: screenPreviewModel,
                                layoutStore: layoutStore,
                                projectWorkspaceManager: projectWorkspaceManager
                            )
                            .allowsHitTesting(false)
                        )
                        .background(ObsidianDesktopHostProbeView(controller: ObsidianMenuOverlayController.shared))

                        ObsidianContextMenuOverlay(
                            controller: ObsidianMenuOverlayController.shared,
                            containerSize: legacyGeo.size
                        )
                    }
                }
            }
        }
        .navigationTitle("Workspace")
        .onAppear {
            model.selectedMode = SupervisedGUIPolicyStore.shared.executionTargetMode
            model.refreshPermissions()
            #if arch(arm64)
            agentVMManager.refreshInstallationStatus()
            #endif
        }
        .task {
            await approvalCenterModel.refresh()
        }
    }

    private func switchExecutionMode(_ newMode: ExecutionTargetMode) {
        model.setExecutionMode(newMode)
        if newMode == .virtualDisplay {
            if virtualDisplayManager.isReady {
                Task { await virtualDisplayManager.refreshCurrentFrame() }
            } else if virtualDisplayManager.state == .inactive || virtualDisplayManager.state == .error {
                Task { await virtualDisplayManager.startVirtualDisplay() }
            }
        }
        if let sshConnectionManager {
            Task { await sshConnectionManager.handleExecutionModeChanged(to: newMode) }
        }
    }

    private func handleSlashCommand(_ raw: String) {
        let lower = raw.lowercased()
        switch lower {
        case "/mode local", "/local":
            switchExecutionMode(.hostMac)
            spatialInteraction.commandFeedbackMessage = "Switched → LOCAL MAC"
        case "/mode virtual", "/virtual":
            switchExecutionMode(.virtualDisplay)
            spatialInteraction.commandFeedbackMessage = "Switched → VIRTUAL DISPLAY"
        case "/mode vm", "/vm":
            switchExecutionMode(.agentVM)
            spatialInteraction.commandFeedbackMessage = "Switched → AGENT VM"
        case "/mode ssh", "/ssh":
            switchExecutionMode(.remoteSSH)
            spatialInteraction.commandFeedbackMessage = "Switched → REMOTE SSH"
        case "/pause":
            hudController.pauseSession()
            spatialInteraction.commandFeedbackMessage = "Paused GUI supervision"
        case "/resume":
            hudController.resumeSession()
            spatialInteraction.commandFeedbackMessage = "Resumed GUI supervision"
        case "/stop":
            hudController.stopSession()
            spatialInteraction.commandFeedbackMessage = "Stopped GUI supervision"
        case "/takeover", "/handback":
            onToggleTakeover()
            spatialInteraction.commandFeedbackMessage = telemetryModel.isHumanTakeoverActive ? "Entered Human Takeover" : "Handed back to AI"
        case "/float screen":
            floatingController.toggleScreenFloating()
        case "/float terminal":
            floatingController.toggleTerminalFloating()
        case "/snap":
            layoutStore.snapNodesToGrid()
            spatialInteraction.commandFeedbackMessage = "Snapped spatial nodes to grid"
        case "/split":
            layoutStore.canvasMode = .classicSplit
        case "/canvas":
            layoutStore.canvasMode = .spatialCanvas
        case "/desktop", "/os":
            layoutStore.canvasMode = .obsidianDesktop
        case "/projects", "/files":
            layoutStore.canvasMode = .spatialCanvas
            layoutStore.setNodeOpen(.projectsAndFiles, isOpen: true)
        case "/hud":
            miniHUDController.toggle()
        default:
            spatialInteraction.commandFeedbackMessage = "Unknown command: \(raw)"
        }
    }

    private var pendingApprovalBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "hand.raised.fill")
                .foregroundStyle(ObsidianPalette.amber)
            Text("\(approvalCenterModel.pendingChallenges.count) local approval request(s) pending confirmation")
                .font(.caption.weight(.semibold))
            Spacer()
            Button("Review & Approve") {
                reviewPendingApprovalSheet()
            }
            .buttonStyle(.obsidian(tint: ObsidianPalette.amber, prominent: true, compact: true))
            Button("Open Queue") {
                openApprovalsTab()
            }
            .buttonStyle(.obsidian(tint: ObsidianPalette.amber, compact: true))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .background(ObsidianPalette.amber.opacity(0.14))
        .overlay(alignment: .bottom) { Divider().overlay(ObsidianPalette.amber.opacity(0.35)) }
    }

    private func taskCompletionToastBanner(_ event: TaskCompletionEvent) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "checkmark.seal.fill")
                .foregroundStyle(ObsidianPalette.emerald)
            Text("AI Task Finished · \(event.projectName) / \(event.runTitle) — \(event.stepCount) steps in \(event.formattedDuration)")
                .font(.caption.weight(.semibold))
                .lineLimit(1)
            Spacer()
            Button("View Run") {
                if layoutStore.canvasMode == .spatialCanvas {
                    layoutStore.setNodeOpen(.projectsAndFiles, isOpen: true)
                    layoutStore.bringToFront(.projectsAndFiles)
                } else {
                    layoutStore.isSplitRightRailVisible = true
                }
                taskCompletionMonitor.dismissBanner()
            }
            .buttonStyle(.obsidian(tint: ObsidianPalette.emerald, prominent: true, compact: true))
            .help("Open // PROJECTS & FILES to inspect this run's screenshots, trace.json, and terminal logs")

            Button("Dismiss") {
                taskCompletionMonitor.dismissBanner()
            }
            .buttonStyle(.obsidian(tint: .secondary, compact: true))
            .help("Dismiss completion banner")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .background(ObsidianPalette.emerald.opacity(0.15))
        .overlay(alignment: .bottom) { Divider().overlay(ObsidianPalette.emerald.opacity(0.35)) }
    }

    // MARK: - Module Container (Rearrangeable)

    @ViewBuilder
    private func moduleContainer(for module: WorkspaceModuleID, index: Int) -> some View {
        VStack(spacing: 0) {
            if layoutStore.isEditingLayout {
                HStack(spacing: 8) {
                    Image(systemName: "line.3.horizontal")
                        .font(.caption2)
                        .foregroundStyle(themeStore.accentColor)
                    Text(module.displayName)
                        .font(.caption.weight(.semibold))
                    Spacer()
                    Button {
                        layoutStore.moveModule(module, offset: -1)
                    } label: {
                        Image(systemName: "arrow.up")
                    }
                    .controlSize(.mini)
                    .disabled(index == 0)

                    Button {
                        layoutStore.moveModule(module, offset: 1)
                    } label: {
                        Image(systemName: "arrow.down")
                    }
                    .controlSize(.mini)
                    .disabled(index == layoutStore.moduleOrder.count - 1)

                    if module != .screenAndTerminalSplit {
                        Button("Hide") {
                            layoutStore.setModuleVisible(module, visible: false)
                        }
                        .controlSize(.mini)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 4)
                .background(themeStore.accentColor.opacity(0.14))
            }

            switch module {
            case .quickStatusStrip:
                quickStatusStripView
            case .permissionsBar:
                permissionsAndEnvironmentBar
            case .screenAndTerminalSplit:
                mainSplitContainer
            }
        }
    }

    // MARK: - Single-Row Responsive Floating Top Command Pill (~44pt height)

    private func floatingTopCommandPill(isCompactWidth: Bool) -> some View {
        HStack(spacing: isCompactWidth ? 6 : 10) {
            connectionPillButton(isCompact: isCompactWidth)

            projectPillButton(isCompact: isCompactWidth)

            readinessPillButton(isCompact: isCompactWidth)

            // 3-Mode Color-Coded Environment Switcher Pill
            HStack(spacing: 3) {
                ForEach(ExecutionTargetMode.allCases) { mode in
                    let isSelected = (model.selectedMode == mode)
                    let labelText: String = {
                        guard isCompactWidth else { return mode.displayName }
                        switch mode {
                        case .hostMac: return "LOCAL"
                        case .virtualDisplay: return "VIRTUAL"
                        case .agentVM: return "VM"
                        case .remoteSSH: return "SSH"
                        }
                    }()
                    Button {
                        switchExecutionMode(mode)
                    } label: {
                        HStack(spacing: 4) {
                            Circle()
                                .fill(isSelected ? mode.modeAccentColor : Color.secondary.opacity(0.45))
                                .frame(width: 6, height: 6)
                            Text(labelText)
                                .font(.system(size: 10, weight: isSelected ? .bold : .medium, design: .monospaced))
                                .foregroundStyle(isSelected ? .primary : .secondary)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, isCompactWidth ? 7 : 9)
                        .padding(.vertical, 4)
                        .background(
                            Capsule()
                                .fill(isSelected ? mode.modeAccentColor.opacity(0.20) : Color.clear)
                        )
                        .overlay(
                            Capsule()
                                .strokeBorder(isSelected ? mode.modeAccentColor.opacity(0.75) : Color.clear, lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                    .help(mode.subtitle)
                }
            }
            .padding(3)
            .background(Color.black.opacity(0.24), in: Capsule())

            // Live Latency / FPS telemetry chip
            HStack(spacing: 5) {
                if model.selectedMode == .virtualDisplay && virtualDisplayManager.isReady {
                    Text(String(format: "%.0f FPS", virtualDisplayManager.liveFPS))
                        .foregroundStyle(ObsidianPalette.teal)
                }
                if let ms = telemetryModel.latestMCPLatencyMs {
                    Text(String(format: "%.1fms", ms))
                        .foregroundStyle(ObsidianPalette.cyan)
                }
            }
            .font(.system(size: 10, weight: .semibold, design: .monospaced))
            .lineLimit(1)
            .fixedSize()

            Spacer(minLength: 2)

            // Desktop ↔ Canvas ↔ Classic Split Toggle + Snap + Layouts + PiP + Settings
            HStack(spacing: isCompactWidth ? 4 : 6) {
                ObsidianSegmentedControl(
                    options: WorkspaceCanvasMode.allCases,
                    selection: $layoutStore.canvasMode,
                    label: { mode in
                        switch mode {
                        case .obsidianDesktop: return "Desktop"
                        case .spatialCanvas: return "Canvas"
                        case .classicSplit: return "Split"
                        }
                    },
                    tint: ObsidianPalette.cyan
                )
                .frame(width: isCompactWidth ? 168 : 196)
                .help("Switch between Obsidian Desktop, Spatial Node Canvas, and Classic Split")

                if layoutStore.canvasMode == .spatialCanvas {
                    Button {
                        withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                            layoutStore.snapNodesToGrid()
                        }
                    } label: {
                        if isCompactWidth {
                            Image(systemName: "square.grid.2x2")
                        } else {
                            Label("Snap", systemImage: "square.grid.2x2")
                        }
                    }
                    .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, compact: true))
                    .help("Fit and align Spatial Canvas nodes to window")
                }

                layoutProfilePillButton(isCompact: isCompactWidth)

                Button {
                    miniHUDController.toggle()
                } label: {
                    Image(systemName: miniHUDController.isVisible ? "menubar.dock.rectangle.badge.record" : "pip")
                }
                .buttonStyle(.obsidian(tint: miniHUDController.isVisible ? ObsidianPalette.cyan : .secondary, compact: true))
                .help("Toggle 320×64 Persistent Mini HUD")

                Button {
                    floatingController.toggleScreenFloating()
                } label: {
                    Image(systemName: floatingController.isScreenFloating ? "pip.exit" : "pip.enter")
                }
                .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, compact: true))
                .help("Float Screen PiP (⌘⇧F)")

                Button {
                    floatingController.toggleTerminalFloating()
                } label: {
                    Image(systemName: floatingController.isTerminalFloating ? "arrow.down.right.and.arrow.up.left" : "macwindow.on.rectangle")
                }
                .buttonStyle(.obsidian(tint: ObsidianPalette.teal, compact: true))
                .help("Float Terminal PiP (⌘⇧T)")

                Button {
                    openSettingsSection(.desktopAppearance)
                } label: {
                    Image(systemName: "gearshape.fill")
                }
                .buttonStyle(.obsidian(tint: .secondary, compact: true))
                .help("Open Sherman St Settings (⌘,)")
            }

            // Global Emergency Kill-Switch Crimson Pill
            Button {
                hudController.triggerEmergencyKillSwitch()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "octagon.fill")
                        .font(.system(size: 10))
                    Text(isCompactWidth ? hudController.killSwitchSymbol : "KILL \(hudController.killSwitchSymbol)")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .lineLimit(1)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, isCompactWidth ? 8 : 10)
                .padding(.vertical, 5)
                .background(ObsidianPalette.crimson.opacity(0.92), in: Capsule())
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.25), lineWidth: 1))
            }
            .buttonStyle(.plain)
            .fixedSize()
            .help("Emergency Kill-Switch (\(hudController.killSwitchSymbol)): immediately terminate GUI session")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .frame(height: 40)
        .background(themeStore.elevatedSurfaceColor, in: Capsule())
        .background(.ultraThinMaterial.opacity(0.55), in: Capsule())
        .overlay(Capsule().strokeBorder(themeStore.borderStrokeColor, lineWidth: 1))
        .shadow(color: Color.black.opacity(0.35), radius: 12, y: 4)
    }

    private func projectPillButton(isCompact: Bool) -> some View {
        Button {
            model.isProjectPopoverPresented.toggle()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "folder.fill.badge.gearshape")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(ObsidianPalette.emerald)
                if !isCompact {
                    Text(projectWorkspaceManager.activeProject.name)
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .lineLimit(1)
                    if let run = projectWorkspaceManager.activeRun {
                        Text("· \(run.stepCount)s")
                            .font(.system(size: 9, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }
                Image(systemName: "chevron.down")
                    .font(.system(size: 8))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, isCompact ? 7 : 9)
            .padding(.vertical, 4)
            .background(ObsidianPalette.emerald.opacity(0.14), in: Capsule())
            .overlay(Capsule().strokeBorder(ObsidianPalette.emerald.opacity(0.36), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .fixedSize()
        .popover(isPresented: $model.isProjectPopoverPresented, arrowEdge: .bottom) {
            projectPopoverContent
        }
        .help("Active Project: \(projectWorkspaceManager.activeProject.name) (MCP root_id 'project')")
    }

    private var projectPopoverContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Active Project & Run", systemImage: "folder.fill.badge.gearshape")
                    .font(.headline)
                Spacer()
                Button("Open // PROJECTS & FILES") {
                    model.isProjectPopoverPresented = false
                    layoutStore.canvasMode = .spatialCanvas
                    layoutStore.setNodeOpen(.projectsAndFiles, isOpen: true)
                }
                .buttonStyle(.obsidian(tint: ObsidianPalette.emerald, prominent: true, compact: true))
            }

            Divider().overlay(Color.white.opacity(0.08))

            ForEach(projectWorkspaceManager.projects) { project in
                Button {
                    projectWorkspaceManager.selectProject(id: project.id)
                } label: {
                    HStack {
                        Image(systemName: projectWorkspaceManager.activeProject.id == project.id ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(projectWorkspaceManager.activeProject.id == project.id ? ObsidianPalette.emerald : .secondary)
                        Text(project.name)
                            .font(.subheadline)
                        Spacer()
                        Text(project.slug)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }

            Divider().overlay(Color.white.opacity(0.08))

            HStack(spacing: 8) {
                Button("Start New Run") {
                    _ = projectWorkspaceManager.startNewRun(mode: model.selectedMode)
                }
                .buttonStyle(.obsidian(tint: ObsidianPalette.teal, compact: true))

                if projectWorkspaceManager.activeRun != nil {
                    Button("Complete Run") {
                        projectWorkspaceManager.completeActiveRun()
                    }
                    .buttonStyle(.obsidian(tint: ObsidianPalette.emerald, compact: true))
                }
                Spacer()
                Button("Reveal Folder") {
                    projectWorkspaceManager.revealInFinder(relativePath: "projects/\(projectWorkspaceManager.activeProject.slug)")
                }
                .buttonStyle(.obsidian(tint: .secondary, compact: true))
            }
        }
        .padding(14)
        .frame(width: 360)
    }

    private func readinessPillButton(isCompact: Bool) -> some View {
        let ready = readinessModel.snapshot.requiredPermissionsReady && readinessModel.snapshot.vmStorageMounted
        let tint = ready ? ObsidianPalette.emerald : ObsidianPalette.amber
        let missing = readinessModel.snapshot.missingRequiredCount
        return Button {
            readinessModel.openChecklist(
                localMCPRunning: connectionManager.isLocalMCPListening,
                tunnelID: connectionManager.tunnelID
            )
        } label: {
            HStack(spacing: 4) {
                Image(systemName: ready ? "checkmark.shield.fill" : "exclamationmark.shield.fill")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(tint)
                if !isCompact || !ready {
                    Text(ready ? "READY" : "SETUP (\(missing))")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundStyle(tint)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(tint.opacity(0.14), in: Capsule())
            .overlay(Capsule().strokeBorder(tint.opacity(0.38), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help("Open System Readiness Checklist (Screen Recording, Accessibility, MCP Tunnel & Agent VM Storage)")
    }

    private func connectionPillButton(isCompact: Bool) -> some View {
        Button {
            model.isConnectionPopoverPresented.toggle()
        } label: {
            HStack(spacing: 5) {
                Circle()
                    .fill(connectionDotColor)
                    .frame(width: 7, height: 7)
                if !isCompact {
                    Text(connectionPillLabel)
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                }
                Image(systemName: "chevron.down")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, isCompact ? 8 : 10)
            .padding(.vertical, 4)
            .background(connectionDotColor.opacity(0.14), in: Capsule())
            .overlay(Capsule().strokeBorder(connectionDotColor.opacity(0.32), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .fixedSize()
        .accessibilityIdentifier("navigation.connectionSettings")
        .popover(isPresented: $model.isConnectionPopoverPresented, arrowEdge: .bottom) {
            connectionPopoverContent
        }
        .help("Local MCP & OpenAI Secure Tunnel (\(connectionPillLabel))")
    }

    private func layoutProfilePillButton(isCompact: Bool) -> some View {
        Button {
            model.isLayoutPopoverPresented.toggle()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "rectangle.3.group")
                    .font(.caption)
                    .foregroundStyle(themeStore.accentColor)
                if !isCompact {
                    Text(activeLayoutName)
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                }
                Image(systemName: "chevron.down")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, isCompact ? 7 : 9)
            .padding(.vertical, 4)
            .background(themeStore.accentColor.opacity(0.12), in: Capsule())
            .overlay(Capsule().strokeBorder(themeStore.accentColor.opacity(0.28), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .fixedSize()
        .popover(isPresented: $model.isLayoutPopoverPresented, arrowEdge: .bottom) {
            layoutPopoverContent
        }
        .help("Workspace Layouts: \(activeLayoutName)")
    }

    private var activeLayoutName: String {
        layoutStore.allProfiles.first(where: { $0.id == layoutStore.activeProfileID })?.name ?? "Custom Layout"
    }

    private var layoutPopoverContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Workspace Layout & Snap Presets", systemImage: "rectangle.3.group")
                    .font(.headline)
                Spacer()
                Button(layoutStore.isEditingLayout ? "Done" : "Rearrange") {
                    layoutStore.isEditingLayout.toggle()
                }
                .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, compact: true))
                .help("Toggle Split View module reordering")
            }

            if layoutStore.canvasMode == .spatialCanvas {
                VStack(alignment: .leading, spacing: 6) {
                    Text("1-CLICK SNAP LAYOUTS")
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(.secondary)
                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                        ForEach(SpatialSnapLayoutPreset.allCases) { preset in
                            Button {
                                layoutStore.applySnapLayout(preset)
                                model.isLayoutPopoverPresented = false
                            } label: {
                                Label(preset.shortName, systemImage: preset.symbolName)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, compact: true))
                            .help(preset.displayName)
                        }
                    }
                }
                Divider().overlay(Color.white.opacity(0.08))
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("SPLIT ARRANGEMENT")
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(.secondary)
                ObsidianSegmentedControl(
                    options: WorkspaceSplitArrangement.allCases,
                    selection: $layoutStore.arrangement,
                    label: { $0.displayName },
                    tint: ObsidianPalette.teal,
                    wrap: true
                )
            }

            Divider()

            Text("Saved Layouts")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            ForEach(layoutStore.allProfiles) { profile in
                HStack(spacing: 8) {
                    Button {
                        layoutStore.applyProfile(profile, floatingController: floatingController, themeStore: themeStore)
                    } label: {
                        HStack {
                            Image(systemName: layoutStore.activeProfileID == profile.id ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(layoutStore.activeProfileID == profile.id ? themeStore.accentColor : .secondary)
                            Text(profile.name)
                                .font(.subheadline)
                            Spacer()
                            Text("\(Int(round(profile.splitRatio * 100)))%")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.plain)

                    if !profile.isBuiltIn {
                        Button(role: .destructive) {
                            layoutStore.deleteCustomProfile(id: profile.id)
                        } label: {
                            Image(systemName: "trash")
                                .font(.caption)
                        }
                        .buttonStyle(.borderless)
                    }
                }
            }

            Divider()

            HStack(spacing: 6) {
                TextField("Save current layout as…", text: $model.saveLayoutNameDraft)
                    .textFieldStyle(.obsidian(compact: true))
                Button("Save") {
                    _ = layoutStore.saveCurrentLayout(
                        named: model.saveLayoutNameDraft,
                        floatingController: floatingController,
                        themeStore: themeStore
                    )
                    model.saveLayoutNameDraft = ""
                }
                .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, prominent: true, compact: true))
                .disabled(model.saveLayoutNameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            HStack {
                Button("Reset 72% / 28%") {
                    layoutStore.resetToDefault(floatingController: floatingController, themeStore: themeStore)
                }
                .controlSize(.small)
                Spacer()
                Button("Theme & Appearance…") {
                    model.isLayoutPopoverPresented = false
                    openSettingsSection(.desktopAppearance)
                }
                .controlSize(.small)
            }
        }
        .padding(14)
        .frame(width: 340)
    }

    private var connectionDotColor: Color {
        if case .connected = connectionManager.tunnelState { return .green }
        if connectionManager.isLocalMCPListening || connectionManager.isHTTPMCPListening { return .green }
        if case .connecting = connectionManager.tunnelState { return .orange }
        if case .error = connectionManager.tunnelState { return .red }
        return .secondary
    }

    private var connectionPillLabel: String {
        let localActive = connectionManager.isLocalMCPListening
        let httpActive = connectionManager.isHTTPMCPListening
        let tunnelLive: Bool
        if case .connected = connectionManager.tunnelState {
            tunnelLive = true
        } else {
            tunnelLive = false
        }
        switch (localActive, httpActive, tunnelLive) {
        case (true, true, true): return "Stdio + HTTP + Tunnel"
        case (true, true, false): return "Local Stdio + HTTP"
        case (true, false, true): return "Local MCP + Tunnel Live"
        case (false, true, true): return "HTTP MCP + Tunnel Live"
        case (true, false, false): return "Local MCP (\(connectionManager.localMCPClientCount))"
        case (false, true, false): return "HTTP MCP (:\(connectionManager.httpMCPPort))"
        case (false, false, true): return "Tunnel Live"
        case (false, false, false): return "Connect MCP / Tunnel"
        }
    }

    private var connectionPopoverContent: some View {
        let localListening = connectionManager.isLocalMCPListening
        let tunnelConnected: Bool = {
            if case .connected = connectionManager.tunnelState { return true }
            return false
        }()

        return VStack(alignment: .leading, spacing: 12) {
            ObsidianGroupCard(title: "Local MCP (Claude / Cursor)", tint: localListening ? ObsidianPalette.emerald : ObsidianPalette.cyan) {
                HStack {
                    TintedIconBadge(systemName: "bolt.horizontal.circle.fill", color: localListening ? ObsidianPalette.emerald : ObsidianPalette.cyan, size: 22)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Darwin Unix Socket")
                            .font(.system(size: 11.5, weight: .semibold))
                        Text(connectionManager.localMCPSocketPath)
                            .font(.system(size: 9.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                    }
                    Spacer()
                    Text(localListening ? "LISTENING" : "STOPPED")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundStyle(localListening ? ObsidianPalette.emerald : .secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background((localListening ? ObsidianPalette.emerald : Color.white).opacity(0.10), in: Capsule())
                        .overlay(Capsule().stroke((localListening ? ObsidianPalette.emerald : Color.white).opacity(0.28), lineWidth: 1))
                }
                HStack(spacing: 8) {
                    if localListening {
                        ObsidianActionButton(title: "Stop Local MCP", symbol: "stop.fill", tint: ObsidianPalette.crimson, compact: true) {
                            connectionManager.stopLocalMCP()
                        }
                    } else {
                        ObsidianActionButton(title: "Start Local MCP", symbol: "play.fill", tint: ObsidianPalette.emerald, filled: true, compact: true) {
                            connectionManager.startLocalMCP()
                        }
                    }
                    ObsidianActionButton(title: "Copy JSON", symbol: "doc.on.doc", tint: ObsidianPalette.cyan, compact: true) {
                        connectionManager.copyLocalMCPConfigToClipboard()
                    }
                    ObsidianActionButton(title: "Copy Socket", symbol: "link", tint: ObsidianPalette.teal, compact: true) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(connectionManager.localMCPSocketPath, forType: .string)
                    }
                }
            }

            ObsidianGroupCard(title: "Local Streamable HTTP MCP", tint: connectionManager.isHTTPMCPListening ? ObsidianPalette.teal : ObsidianPalette.cyan) {
                HStack {
                    TintedIconBadge(systemName: "network.badge.shield.half.filled", color: connectionManager.isHTTPMCPListening ? ObsidianPalette.teal : ObsidianPalette.cyan, size: 22)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Loopback HTTP · Bearer Auth")
                            .font(.system(size: 11.5, weight: .semibold))
                        Text(connectionManager.httpMCPEndpointURLString)
                            .font(.system(size: 9.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .textSelection(.enabled)
                    }
                    Spacer()
                    Text(connectionManager.isHTTPMCPListening ? "LISTENING" : "STOPPED")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundStyle(connectionManager.isHTTPMCPListening ? ObsidianPalette.emerald : .secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background((connectionManager.isHTTPMCPListening ? ObsidianPalette.emerald : Color.white).opacity(0.10), in: Capsule())
                        .overlay(Capsule().stroke((connectionManager.isHTTPMCPListening ? ObsidianPalette.emerald : Color.white).opacity(0.28), lineWidth: 1))
                }
                HStack(spacing: 8) {
                    if connectionManager.isHTTPMCPListening {
                        ObsidianActionButton(title: "Stop HTTP", symbol: "stop.fill", tint: ObsidianPalette.crimson, compact: true) {
                            connectionManager.stopHTTPMCP()
                        }
                    } else {
                        ObsidianActionButton(title: "Start HTTP", symbol: "play.fill", tint: ObsidianPalette.teal, filled: true, compact: true) {
                            Task { await connectionManager.startHTTPMCP() }
                        }
                    }
                    ObsidianActionButton(title: "Copy Config", symbol: "doc.on.doc", tint: ObsidianPalette.cyan, compact: true) {
                        connectionManager.copyHTTPMCPConfigToClipboard()
                    }
                    ObsidianActionButton(title: "Copy Token", symbol: "key.fill", tint: ObsidianPalette.amber, compact: true) {
                        connectionManager.copyHTTPBearerTokenToClipboard()
                    }
                }
            }

            ObsidianGroupCard(title: "OpenAI Secure Tunnel", tint: tunnelConnected ? ObsidianPalette.emerald : connectionDotColor) {
                HStack {
                    TintedIconBadge(systemName: "point.3.connected.trianglepath.dotted", color: connectionDotColor, size: 22)
                    Text("Remote Peer Ingress")
                        .font(.system(size: 11.5, weight: .semibold))
                    Spacer()
                    Text(connectionManager.tunnelState.badgeTitle.uppercased())
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundStyle(connectionDotColor)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(connectionDotColor.opacity(0.12), in: Capsule())
                        .overlay(Capsule().stroke(connectionDotColor.opacity(0.35), lineWidth: 1))
                }

                HStack(spacing: 6) {
                    TextField("tunnel_...", text: $connectionManager.tunnelID)
                        .textFieldStyle(.obsidian(compact: true))
                    ObsidianActionButton(title: "Copy ID", symbol: "doc.on.doc", tint: ObsidianPalette.cyan, compact: true) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(connectionManager.tunnelID, forType: .string)
                    }
                    .disabled(connectionManager.tunnelID.isEmpty)
                }

                HStack(spacing: 8) {
                    switch connectionManager.tunnelState {
                    case .connected:
                        ObsidianActionButton(title: "Pause", symbol: "pause.fill", tint: ObsidianPalette.amber, compact: true) {
                            connectionManager.pauseTunnel()
                        }
                        ObsidianActionButton(title: "Disconnect", symbol: "xmark", tint: ObsidianPalette.crimson, compact: true) {
                            connectionManager.disconnectTunnel()
                        }
                    case .connecting:
                        ObsidianActionButton(title: "Cancel", symbol: "xmark", tint: ObsidianPalette.crimson, compact: true) {
                            connectionManager.disconnectTunnel()
                        }
                    case .paused:
                        ObsidianActionButton(title: "Resume", symbol: "play.fill", tint: ObsidianPalette.emerald, filled: true, compact: true) {
                            connectionManager.connectTunnel()
                        }
                        ObsidianActionButton(title: "Disconnect", symbol: "xmark", tint: ObsidianPalette.crimson, compact: true) {
                            connectionManager.disconnectTunnel()
                        }
                    case .disconnected, .error:
                        ObsidianActionButton(title: "Connect", symbol: "bolt.fill", tint: ObsidianPalette.cyan, filled: true, compact: true) {
                            connectionManager.connectTunnel()
                        }
                    }
                    Spacer()
                    ObsidianActionButton(title: "Manage AI Connections…", symbol: "slider.horizontal.3", tint: ObsidianPalette.cyan, filled: true, compact: true) {
                        model.isConnectionPopoverPresented = false
                        openSettingsSection(.connection)
                    }
                }

                if case .error(let err) = connectionManager.tunnelState {
                    Text(err)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(ObsidianPalette.crimson)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(14)
        .frame(width: 424)
        .background(ObsidianPalette.canvas)
        .preferredColorScheme(.dark)
    }

    // MARK: - Reorderable Strips

    private var quickStatusStripView: some View {
        HStack(spacing: 10) {
            if hudController.activeSession != nil {
                HStack(spacing: 8) {
                    Circle()
                        .fill(hudController.isPaused ? Color.orange : Color.green)
                        .frame(width: 8, height: 8)
                    Text(hudController.isPaused ? "Session Paused · \(hudController.remainingTimeText)" : "GUI Session Active · \(hudController.remainingTimeText)")
                        .font(.caption.monospacedDigit().weight(.semibold))

                    Button(hudController.isPaused ? "Resume" : "Pause") {
                        if hudController.isPaused {
                            hudController.resumeSession()
                        } else {
                            hudController.pauseSession()
                        }
                    }
                    .controlSize(.mini)

                    Button("Stop", role: .destructive) {
                        hudController.stopSession()
                    }
                    .controlSize(.mini)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background((hudController.isPaused ? Color.orange : Color.green).opacity(0.16), in: Capsule())
            } else {
                HStack(spacing: 6) {
                    Image(systemName: "shield.lefthalf.filled")
                        .font(.caption)
                        .foregroundStyle(themeStore.accentColor)
                    Text("Supervision Armed · Kill-switch \(hudController.killSwitchSymbol)")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Color.primary.opacity(0.05), in: Capsule())
            }

            if !approvalCenterModel.pendingChallenges.isEmpty {
                Button {
                    reviewPendingApprovalSheet()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "hand.raised.fill")
                            .foregroundStyle(.white)
                        Text("Approval Pending (\(approvalCenterModel.pendingChallenges.count)) — Review")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                    }
                    .padding(.horizontal, 11)
                    .padding(.vertical, 4)
                    .background(Color.orange, in: Capsule())
                }
                .buttonStyle(.plain)

                Button("Queue") {
                    openApprovalsTab()
                }
                .controlSize(.mini)
            }

            Spacer()

            Text("\(Int(round(layoutStore.splitRatio * 100)))% / \(100 - Int(round(layoutStore.splitRatio * 100)))%")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 7)
        .background(themeStore.elevatedSurfaceColor.opacity(0.55))
        .overlay(alignment: .bottom) { Divider().overlay(themeStore.borderStrokeColor) }
    }

    @ViewBuilder
    private var permissionsAndEnvironmentBar: some View {
        HStack(spacing: 10) {
            if model.selectedMode == .hostMac {
                permissionBadge(
                    title: "Screen Recording",
                    granted: model.screenRecordingGranted,
                    action: { DarwinScreenAndGUIDriver.openScreenRecordingSettings() }
                )
                permissionBadge(
                    title: "Accessibility",
                    granted: model.accessibilityGranted,
                    action: { DarwinScreenAndGUIDriver.openAccessibilitySettings() }
                )
                Button {
                    model.refreshPermissions()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .help("Refresh macOS TCC permissions")
            } else {
                #if arch(arm64)
                Label(
                    "\(agentVMManager.storageInfo.volumeName) · \(agentVMManager.storageInfo.formattedAvailableSpace) free",
                    systemImage: agentVMManager.storageInfo.isExternalVolume ? "externaldrive.fill" : "internaldrive"
                )
                .font(.caption)
                .foregroundStyle(agentVMManager.storageInfo.hasLowFreeSpace ? .orange : .secondary)
                #endif
            }

            Spacer()

            if model.isLayoutPopoverPresented == false {
                Button {
                    openSettingsSection(.guiAndVM)
                } label: {
                    Label("GUI & VM Settings", systemImage: "slider.horizontal.3")
                }
                .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, compact: true))
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .background(themeStore.canvasBackground.opacity(0.85))
        .overlay(alignment: .bottom) { Divider().overlay(themeStore.borderStrokeColor) }
    }

    // MARK: - Resizable Split Canvas (Persisted Ratio, Default 72% / 28%)

    @ViewBuilder
    private var mainSplitContainer: some View {
        if layoutStore.isTerminalCollapsed {
            screenViewportPane
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    collapsedTerminalStrip
                }
        } else {
            GeometryReader { proxy in
                let totalSpan = layoutStore.arrangement.isHorizontal ? proxy.size.width : proxy.size.height
                let dividerThickness: CGFloat = 7
                let usableSpan = max(120, totalSpan - dividerThickness)
                let primarySpan = usableSpan * layoutStore.splitRatio
                let secondarySpan = max(90, usableSpan - primarySpan)

                if layoutStore.arrangement.isHorizontal {
                    HStack(spacing: 0) {
                        if layoutStore.arrangement.primaryIsScreen {
                            screenViewportPane.frame(width: primarySpan, height: proxy.size.height)
                            splitDividerHandle(isHorizontal: true, usableSpan: usableSpan)
                            terminalPaneContainer.frame(width: secondarySpan, height: proxy.size.height)
                        } else {
                            terminalPaneContainer.frame(width: primarySpan, height: proxy.size.height)
                            splitDividerHandle(isHorizontal: true, usableSpan: usableSpan)
                            screenViewportPane.frame(width: secondarySpan, height: proxy.size.height)
                        }
                    }
                } else {
                    VStack(spacing: 0) {
                        if layoutStore.arrangement.primaryIsScreen {
                            screenViewportPane.frame(width: proxy.size.width, height: primarySpan)
                            splitDividerHandle(isHorizontal: false, usableSpan: usableSpan)
                            terminalPaneContainer.frame(width: proxy.size.width, height: secondarySpan)
                        } else {
                            terminalPaneContainer.frame(width: proxy.size.width, height: primarySpan)
                            splitDividerHandle(isHorizontal: false, usableSpan: usableSpan)
                            screenViewportPane.frame(width: proxy.size.width, height: secondarySpan)
                        }
                    }
                }
            }
            .coordinateSpace(name: "WorkspaceSplitSpace")
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func splitDividerHandle(isHorizontal: Bool, usableSpan: CGFloat) -> some View {
        ZStack {
            Rectangle()
                .fill(model.isDividerHovered ? themeStore.accentColor.opacity(0.32) : themeStore.borderStrokeColor.opacity(0.8))
            Capsule()
                .fill(model.isDividerHovered ? themeStore.accentColor : Color.secondary.opacity(0.55))
                .frame(width: isHorizontal ? 3 : 40, height: isHorizontal ? 40 : 3)
        }
        .frame(width: isHorizontal ? 7 : nil, height: isHorizontal ? nil : 7)
        .contentShape(Rectangle())
        .onHover { hovering in
            model.isDividerHovered = hovering
            if hovering {
                (isHorizontal ? NSCursor.resizeLeftRight : NSCursor.resizeUpDown).set()
            } else {
                NSCursor.arrow.set()
            }
        }
        .onTapGesture(count: 2) {
            layoutStore.splitRatio = WorkspaceLayoutStore.defaultSplitRatio
        }
        .gesture(
            DragGesture(minimumDistance: 1, coordinateSpace: .named("WorkspaceSplitSpace"))
                .onChanged { value in
                    let location = isHorizontal ? value.location.x : value.location.y
                    let fraction = Double(location / usableSpan)
                    layoutStore.splitRatio = WorkspaceLayoutStore.clampedSplitRatio(fraction)
                }
        )
    }

    // MARK: - Live Screen Viewport

    @ViewBuilder
    private var screenViewportPane: some View {
        if floatingController.isScreenFloating {
            VStack(spacing: 14) {
                TintedIconBadge(systemName: "pip.enter", color: themeStore.accentColor, size: 46)
                Text("Screen is Detached in Floating PiP Window")
                    .font(.headline)
                Text("Resize, pin on top, or adjust opacity in the corner window.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Button("Re-dock Screen (⌘⇧F)") {
                    floatingController.dockScreen()
                }
                .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, prominent: true, compact: true))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(themeStore.canvasBackground)
        } else if let scrubbedFrame = screenPreviewModel.displayedFlightFrame {
            splitReplayFrameOverlayView(frame: scrubbedFrame)
        } else {
            switch model.selectedMode {
            case .agentVM:
                agentVMScreenPane
            case .virtualDisplay:
                virtualDisplayScreenPane
            case .remoteSSH:
                if let sshConnectionManager {
                    RemoteSSHLiveViewportCard(
                        sshConnectionManager: sshConnectionManager,
                        screenPreviewModel: screenPreviewModel,
                        telemetryModel: telemetryModel
                    )
                } else {
                    hostMacScreenPane
                }
            case .hostMac:
                hostMacScreenPane
            }
        }
    }

    private func splitReplayFrameOverlayView(frame: CapturedFlightFrame) -> some View {
        ZStack {
            ObsidianPalette.terminalBg

            Image(nsImage: frame.image)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .padding(6)

            if screenPreviewModel.showClickReticle,
               let pt = frame.clickPoint,
               frame.logicalWidth > 0,
               frame.logicalHeight > 0 {
                GeometryReader { proxy in
                    let nx = min(max(0, pt.x / Double(frame.logicalWidth)), 1)
                    let ny = min(max(0, pt.y / Double(frame.logicalHeight)), 1)
                    Circle()
                        .stroke(ObsidianPalette.cyan, lineWidth: 2)
                        .frame(width: 22, height: 22)
                        .position(x: proxy.size.width * nx, y: proxy.size.height * ny)
                }
                .allowsHitTesting(false)
            }

            VStack {
                HStack {
                    Text("REPLAY · \(frame.actionLabel)")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(ObsidianPalette.amber.opacity(0.88), in: Capsule())
                        .foregroundStyle(.black)
                    Spacer()
                    Button("Back to Live") {
                        screenPreviewModel.returnToLive()
                    }
                    .buttonStyle(.obsidian(tint: ObsidianPalette.emerald, prominent: true, compact: true))
                    .help("Exit replay frame and return to live screen feed")
                }
                .padding(8)
                Spacer()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var virtualDisplayScreenPane: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Circle()
                    .fill(virtualDisplayManager.isReady ? ObsidianPalette.teal : .secondary)
                    .frame(width: 8, height: 8)
                Text("Virtual Display (1920×1080)")
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                if virtualDisplayManager.isReady {
                    Text(String(format: "%.0f FPS", virtualDisplayManager.liveFPS))
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(ObsidianPalette.teal)
                }
                Spacer(minLength: 8)
                backgroundAppControlsInline(isVirtualMode: true)
                if virtualDisplayManager.isReady || virtualDisplayManager.state == .starting {
                    if virtualDisplayManager.isReady {
                        Button {
                            Task { await virtualDisplayManager.refreshCurrentFrame() }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .controlSize(.mini)
                        .help("Refresh Virtual Display frame")
                    }
                    Button("Stop Display", role: .destructive) {
                        Task { await virtualDisplayManager.stopVirtualDisplay() }
                    }
                    .controlSize(.mini)
                } else {
                    Button("Enable Virtual Display") {
                        Task { await virtualDisplayManager.startVirtualDisplay() }
                    }
                    .buttonStyle(.obsidian(tint: ObsidianPalette.teal, prominent: true, compact: true))
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(themeStore.elevatedSurfaceColor)

            incompatibleAppNoticeBanner

            ZStack {
                ObsidianPalette.terminalBg
                if virtualDisplayManager.isReady {
                    if let liveImage = virtualDisplayManager.liveFrameImage {
                        GeometryReader { proxy in
                            ZStack {
                                Image(nsImage: liveImage)
                                    .resizable()
                                    .aspectRatio(contentMode: .fit)
                                    .frame(width: proxy.size.width, height: proxy.size.height)
                                    .contentShape(Rectangle())
                                    .gesture(
                                        DragGesture(minimumDistance: 0)
                                            .onEnded { value in
                                                let normX = min(max(0, value.location.x / max(1, proxy.size.width)), 1)
                                                let normY = min(max(0, value.location.y / max(1, proxy.size.height)), 1)
                                                let bounds = virtualDisplayManager.virtualBounds
                                                _ = virtualDisplayManager.performClickWithCursorSnapBack(
                                                    localX: normX * bounds.width,
                                                    localY: normY * bounds.height,
                                                    button: "left",
                                                    modifiers: []
                                                )
                                            }
                                    )
                                agentCursorOverlay(in: proxy.size)
                            }
                        }
                    } else {
                        VStack(spacing: 10) {
                            TintedIconBadge(systemName: "display", color: ObsidianPalette.teal, size: 44)
                            Text("Virtual Display Active — Capturing Frame…")
                                .font(.headline)
                            Text(virtualDisplayManager.statusDetail)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            Button("Refresh Frame") {
                                Task { await virtualDisplayManager.refreshCurrentFrame() }
                            }
                            .buttonStyle(.obsidian(tint: ObsidianPalette.teal, prominent: true, compact: true))
                        }
                        .padding()
                    }
                } else {
                    VStack(spacing: 10) {
                        TintedIconBadge(systemName: "rectangle.dashed.badge.record", color: ObsidianPalette.teal, size: 44)
                        Text(virtualDisplayManager.statusDetail)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .padding()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private var agentVMScreenPane: some View {
        #if arch(arm64)
        VStack(spacing: 0) {
            if let vm = agentVMManager.virtualMachineForDisplay,
               agentVMManager.vmState == .running || agentVMManager.vmState == .paused {
                HStack(spacing: 10) {
                    Circle()
                        .fill(agentVMManager.vmState == .running ? Color.green : Color.orange)
                        .frame(width: 8, height: 8)
                    Text(agentVMManager.vmState == .running ? "Agent VM Live" : "Agent VM Paused")
                        .font(.caption.weight(.semibold))

                    Text(agentVMManager.guestAgentConnected
                         ? "Guest Agent Ready (vsock)"
                         : "Waiting for ShermanStGuestAgent on vsock")
                        .font(.caption)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(
                            (agentVMManager.guestAgentConnected ? Color.green : Color.orange).opacity(0.18),
                            in: Capsule()
                        )

                    if agentVMManager.guestAgentConnected {
                        Text("AX: \(agentVMManager.guestAccessibilityGranted ? "OK" : "Off") · Screen: \(agentVMManager.guestScreenRecordingGranted ? "OK" : "Off")")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    Toggle("Capture System Keys", isOn: $agentVMManager.captureSystemKeysInView)
                        .toggleStyle(.obsidian(tint: ObsidianPalette.cyan))
                        .font(.caption)

                    Button {
                        NSWorkspace.shared.open(agentVMManager.activeVMPaths.sharedDirectoryURL)
                    } label: {
                        Label("Shared Folder", systemImage: "folder")
                    }
                    .buttonStyle(.obsidian(compact: true))

                    if agentVMManager.vmState == .running {
                        Button("Pause") { Task { await agentVMManager.pauseVM() } }
                            .buttonStyle(.obsidian(tint: ObsidianPalette.amber, compact: true))
                    } else {
                        Button("Resume") { Task { await agentVMManager.resumeVM() } }
                            .buttonStyle(.obsidian(tint: ObsidianPalette.emerald, compact: true))
                    }

                    Button("Stop VM", role: .destructive) {
                        Task { await agentVMManager.stopVM(force: false) }
                    }
                    .buttonStyle(.obsidian(tint: ObsidianPalette.crimson, compact: true))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(themeStore.elevatedSurfaceColor)

                if !agentVMManager.guestAgentConnected {
                    if agentVMManager.activeVM?.osFamily.isLinux == true {
                        LinuxGuestAgentGuideCard(
                            agentVMManager: agentVMManager,
                            preferRootSharedFolder: false,
                            isCompact: true
                        )
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(ObsidianPalette.canvas.opacity(0.9))
                    } else {
                        HStack(spacing: 8) {
                            Image(systemName: "info.circle")
                                .foregroundStyle(.orange)
                            Text(agentVMManager.sharedHelperInstructions)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .background(Color.orange.opacity(0.10))
                    }
                }

                AgentVMDisplayView(
                    virtualMachine: vm,
                    capturesSystemKeys: agentVMManager.captureSystemKeysInView
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black)
            } else {
                agentVMSetupOrStartCard
            }
        }
        #else
        ContentUnavailableView(
            "Apple Silicon Required",
            systemImage: "cpu",
            description: Text("macOS Virtualization requires Apple Silicon (arm64). Switch to My Mac mode above.")
        )
        #endif
    }

    #if arch(arm64)
    private var agentVMSetupOrStartCard: some View {
        let profile = SupervisedGUIPolicyStore.shared.vmHardwareProfile
        return ScrollView {
            VStack(spacing: 16) {
                TintedIconBadge(systemName: "desktopcomputer", color: themeStore.accentColor, size: 54)

                Text(agentVMManager.isVMInstalled ? "Isolated macOS Agent VM Ready" : "Create an Isolated macOS Agent VM")
                    .font(.title2.weight(.semibold))

                Text(agentVMManager.statusDetail)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 540)

                // Storage Location Card (Internal Disk or External Drive /Volumes/...)
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Label(
                            "VM Location · \(agentVMManager.storageInfo.volumeName)",
                            systemImage: agentVMManager.storageInfo.isExternalVolume ? "externaldrive.fill" : "internaldrive.fill"
                        )
                        .font(.caption.weight(.semibold))

                        Spacer()

                        Text(agentVMManager.storageInfo.isMounted
                             ? "\(agentVMManager.storageInfo.formattedAvailableSpace) free"
                             : "Unmounted")
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundStyle(
                                !agentVMManager.storageInfo.isMounted ? .red :
                                (agentVMManager.storageInfo.hasLowFreeSpace ? .orange : .secondary)
                            )

                        Button("Choose Location…") {
                            agentVMManager.chooseStorageLocation()
                        }
                        .controlSize(.small)
                    }

                    Text(agentVMManager.storageInfo.path)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)

                    if !agentVMManager.storageInfo.isMounted {
                        Label("External volume '\(agentVMManager.storageInfo.volumeName)' is disconnected. Reconnect it or choose another location.", systemImage: "exclamationmark.octagon.fill")
                            .font(.caption)
                            .foregroundStyle(.red)
                    } else if agentVMManager.storageInfo.hasLowFreeSpace && !agentVMManager.isVMInstalled {
                        Label("Recommended free space is at least 45 GB for macOS VM download & installation.", systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
                .padding(12)
                .frame(maxWidth: 540, alignment: .leading)
                .background(themeStore.elevatedSurfaceColor, in: RoundedRectangle(cornerRadius: themeStore.cornerRadius))
                .overlay(
                    RoundedRectangle(cornerRadius: themeStore.cornerRadius)
                        .strokeBorder(themeStore.borderStrokeColor, lineWidth: 1)
                )

                if agentVMManager.vmState == .downloadingRestoreImage || agentVMManager.vmState == .installingMacOS {
                    VStack(spacing: 8) {
                        ProgressView(value: agentVMManager.progressFraction, total: 1.0)
                            .frame(width: 340)
                        HStack(spacing: 12) {
                            Text("\(Int(round(agentVMManager.progressFraction * 100)))%")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                            Button("Cancel", role: .destructive) {
                                agentVMManager.cancelProvisioning()
                            }
                            .controlSize(.small)
                        }
                    }
                } else if agentVMManager.isVMInstalled {
                    HStack(spacing: 12) {
                        Button {
                            Task { await agentVMManager.startVM() }
                        } label: {
                            Label("Start Agent VM", systemImage: "play.fill")
                        }
                        .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, prominent: true, compact: true))
                        .disabled(agentVMManager.vmState == .starting || !agentVMManager.storageInfo.isMounted)

                        Button("Shared Folder") {
                            try? agentVMManager.stageSharedGuestTools()
                            NSWorkspace.shared.open(agentVMManager.paths.sharedDirectoryURL)
                        }
                        .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, compact: true))
                        .disabled(!agentVMManager.storageInfo.isMounted)

                        Button("VM Settings…") {
                            openSettingsSection(.guiAndVM)
                        }
                        .buttonStyle(.obsidian(tint: .secondary, compact: true))
                    }

                    if agentVMManager.activeVM?.osFamily.isLinux == true {
                        LinuxGuestAgentGuideCard(
                            agentVMManager: agentVMManager,
                            preferRootSharedFolder: false,
                            isCompact: true
                        )
                        .frame(maxWidth: 540)
                    }
                } else {
                    VStack(spacing: 12) {
                        HStack(spacing: 16) {
                            Label("\(profile.cpuCount) vCPUs", systemImage: "cpu")
                            Label("\(profile.memorySizeGB) GB RAM", systemImage: "memorychip")
                            Label("\(profile.diskSizeGB) GB Sparse Disk", systemImage: "internaldrive")
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)

                        HStack(spacing: 12) {
                            Button {
                                Task { await agentVMManager.startProvisioning() }
                            } label: {
                                Label("Download macOS & Create Agent VM", systemImage: "arrow.down.circle.fill")
                            }
                            .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, prominent: true, compact: true))
                            .disabled(!agentVMManager.isSupportedOnHost || !agentVMManager.storageInfo.isMounted)

                            Button("Configure Hardware…") {
                                openSettingsSection(.guiAndVM)
                            }
                            .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, compact: true))
                        }
                    }
                }

                if let error = agentVMManager.lastErrorMessage {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 520)
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(themeStore.canvasBackground)
    }
    #endif

    private var hostMacScreenPane: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                TintedIconBadge(systemName: "macwindow", color: themeStore.accentColor, size: 20)
                Text(backgroundAppSession.boundApp.map { "Local App · \($0.displayName)" } ?? "My Mac Shared Desktop")
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)

                if let bound = backgroundAppSession.boundApp {
                    Text("\(Int(bound.windowFrame.width))×\(Int(bound.windowFrame.height))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else if !screenPreviewModel.latestResolutionText.isEmpty {
                    Text(screenPreviewModel.latestResolutionText)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                backgroundAppControlsInline(isVirtualMode: false)

                if backgroundAppSession.boundApp == nil && screenPreviewModel.latestImage != nil {
                    Button("Clear Frame") {
                        screenPreviewModel.clear()
                    }
                    .controlSize(.mini)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(themeStore.elevatedSurfaceColor.opacity(0.65))

            incompatibleAppNoticeBanner

            ZStack {
                LinearGradient(
                    colors: [
                        themeStore.canvasBackground,
                        themeStore.accentColor.opacity(0.08),
                        themeStore.canvasBackground
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )

                if let boundImage = backgroundAppSession.liveBoundWindowImage,
                   let bound = backgroundAppSession.boundApp {
                    GeometryReader { proxy in
                        ZStack {
                            Image(nsImage: boundImage)
                                .resizable()
                                .aspectRatio(contentMode: .fit)
                                .frame(width: proxy.size.width, height: proxy.size.height)
                                .clipShape(RoundedRectangle(cornerRadius: themeStore.cornerRadius * 0.75, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: themeStore.cornerRadius * 0.75, style: .continuous)
                                        .strokeBorder(themeStore.borderStrokeColor, lineWidth: 1)
                                )
                                .contentShape(Rectangle())
                                .gesture(
                                    DragGesture(minimumDistance: 0)
                                        .onEnded { value in
                                            let normX = min(max(0, value.location.x / max(1, proxy.size.width)), 1)
                                            let normY = min(max(0, value.location.y / max(1, proxy.size.height)), 1)
                                            _ = backgroundAppSession.performBoundClick(
                                                windowLocalX: normX * bound.windowFrame.width,
                                                windowLocalY: normY * bound.windowFrame.height,
                                                button: "left",
                                                modifiers: []
                                            )
                                        }
                                )
                            agentCursorOverlay(in: proxy.size)
                        }
                    }
                    .padding(12)
                } else if let image = screenPreviewModel.latestImage {
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: themeStore.cornerRadius * 0.75, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: themeStore.cornerRadius * 0.75, style: .continuous)
                                .strokeBorder(themeStore.borderStrokeColor, lineWidth: 1)
                        )
                        .padding(12)
                } else {
                    ThemedSurfaceCard(themeStore: themeStore) {
                        VStack(spacing: 12) {
                            TintedIconBadge(systemName: "camera.viewfinder", color: themeStore.accentColor, size: 48)
                            Text("My Mac Supervision Canvas")
                                .font(.headline)
                            Text("Select a local app above to drive it silently in the background with an independent agent mouse & keyboard, or leave unbound for shared desktop capture.")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                                .frame(maxWidth: 420)
                        }
                        .padding(10)
                    }
                    .padding(20)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private func backgroundAppControlsInline(isVirtualMode: Bool) -> some View {
        HStack(spacing: 6) {
            Menu {
                let apps = backgroundAppSession.runningSelectableApps()
                if apps.isEmpty {
                    Text("No running desktop apps found")
                } else {
                    ForEach(apps) { app in
                        Button {
                            Task {
                                await backgroundAppSession.bindApp(
                                    pid: app.pid,
                                    virtualDisplayManager: virtualDisplayManager,
                                    isVirtualMode: isVirtualMode
                                )
                            }
                        } label: {
                            if backgroundAppSession.boundApp?.pid == app.pid {
                                Label(app.displayName, systemImage: "checkmark")
                            } else {
                                Text(app.displayName)
                            }
                        }
                    }
                }

                if backgroundAppSession.boundApp != nil {
                    Divider()
                    Button(role: .destructive) {
                        Task {
                            await backgroundAppSession.unbindApp(restoreWindow: true)
                        }
                    } label: {
                        Label("Unbind App", systemImage: "xmark.circle")
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: backgroundAppSession.boundApp == nil ? "app.dashed" : "app.badge.checkmark")
                        .font(.caption2)
                    Text(backgroundAppSession.boundApp?.displayName ?? "Select App")
                        .font(.caption2.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: 110, alignment: .leading)
                }
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Choose an app for background agent control without interrupting your mouse or keyboard")

            if backgroundAppSession.boundApp != nil {
                Toggle(isOn: Binding(
                    get: { backgroundAppSession.hideCompletely },
                    set: { newValue in
                        Task {
                            await backgroundAppSession.setHideCompletely(
                                newValue,
                                virtualDisplayManager: virtualDisplayManager,
                                isVirtualMode: isVirtualMode
                            )
                        }
                    }
                )) {
                    Label("Hide", systemImage: backgroundAppSession.hideCompletely ? "eye.slash.fill" : "eye")
                        .font(.caption2.weight(.medium))
                }
                .toggleStyle(.button)
                .controlSize(.mini)
                .help("Park the bound app offscreen on the Virtual Display so it stays completely out of sight while still rendering")
            }
        }
    }

    @ViewBuilder
    private var incompatibleAppNoticeBanner: some View {
        if let notice = backgroundAppSession.incompatibleAppPrompt {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .font(.subheadline)
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(notice.displayName) does not accept background input")
                        .font(.caption.weight(.semibold))
                    Text(notice.reason)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer(minLength: 8)
                Button("Use Shared Mouse & Keyboard") {
                    backgroundAppSession.approveSharedForegroundForPromptedApp()
                }
                .buttonStyle(.obsidian(tint: ObsidianPalette.amber, prominent: true, compact: true))
                Button("Cancel") {
                    backgroundAppSession.dismissIncompatiblePrompt()
                }
                .buttonStyle(.obsidian(tint: .secondary, compact: true))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Color.orange.opacity(0.14))
            .overlay(
                Rectangle()
                    .frame(height: 1)
                    .foregroundStyle(Color.orange.opacity(0.35)),
                alignment: .bottom
            )
        }
    }

    @ViewBuilder
    private func agentCursorOverlay(in size: CGSize) -> some View {
        if let normPoint = backgroundAppSession.agentCursorNormalizedPoint,
           size.width > 0, size.height > 0 {
            let xPos = min(max(0, normPoint.x), 1) * size.width
            let yPos = min(max(0, normPoint.y), 1) * size.height
            ZStack(alignment: .topLeading) {
                Circle()
                    .stroke(ObsidianPalette.teal, lineWidth: 2.5)
                    .background(Circle().fill(ObsidianPalette.teal.opacity(0.22)))
                    .frame(width: 24, height: 24)
                    .position(x: xPos, y: yPos)

                if let label = backgroundAppSession.agentCursorActionLabel, !label.isEmpty {
                    Text(label)
                        .font(.system(size: 10, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            Capsule(style: .continuous)
                                .fill(ObsidianPalette.teal.opacity(0.92))
                        )
                        .position(
                            x: min(max(44, xPos + 34), max(44, size.width - 44)),
                            y: max(14, yPos - 18)
                        )
                }
            }
            .id(backgroundAppSession.agentCursorPulseToken)
            .allowsHitTesting(false)
            .animation(.easeOut(duration: 0.16), value: normPoint)
        }
    }

    private func permissionBadge(title: String, granted: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Circle()
                    .fill(granted ? Color.green : Color.orange)
                    .frame(width: 7, height: 7)
                Text(granted ? title : "Enable \(title)")
                    .font(.caption2.weight(.medium))
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background((granted ? Color.green : Color.orange).opacity(0.16), in: Capsule())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Collapsible Live Terminal Pane

    private var collapsedTerminalStrip: some View {
        HStack(spacing: 10) {
            Label("Live Terminal", systemImage: "terminal")
                .font(.caption.weight(.semibold))
            if liveTerminalModel.isRunning {
                Text("Running · \(String(format: "%.1fs", liveTerminalModel.elapsedSeconds))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.green)
            } else if let exit = liveTerminalModel.exitCode {
                Text("Exit \(exit)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Show Terminal") {
                layoutStore.isTerminalCollapsed = false
            }
            .controlSize(.mini)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(themeStore.elevatedSurfaceColor)
        .overlay(alignment: .top) { Divider().overlay(themeStore.borderStrokeColor) }
    }

    private var terminalPaneContainer: some View {
        VStack(spacing: 0) {
            if floatingController.isTerminalFloating {
                HStack(spacing: 12) {
                    Label("Terminal is detached in Floating PiP Window", systemImage: "macwindow.on.rectangle")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Re-dock Terminal (⌘⇧T)") {
                        floatingController.dockTerminal()
                    }
                    .controlSize(.small)
                    Button("Hide") {
                        layoutStore.isTerminalCollapsed = true
                    }
                    .controlSize(.small)
                }
                .padding(14)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(themeStore.canvasBackground)
            } else {
                LiveTerminalPaneView(
                    liveTerminal: liveTerminalModel,
                    themeStore: themeStore,
                    isCompact: false,
                    onCollapse: { layoutStore.isTerminalCollapsed = true }
                )
                .background(themeStore.canvasBackground)
            }
        }
    }
}

/// Reusable live terminal output viewer embedded in Workspace, Floating Terminal PiP, and Activity.
struct LiveTerminalPaneView: View {
    @ObservedObject var liveTerminal: LiveTerminalSessionModel
    @ObservedObject var themeStore: ShermanStThemeStore
    let isCompact: Bool
    var onCollapse: (() -> Void)? = nil
    var onSaveTranscriptSnapshot: (() -> Void)? = nil
    var onToggleFloat: (() -> Void)? = nil

    init(
        liveTerminal: LiveTerminalSessionModel,
        themeStore: ShermanStThemeStore = .shared,
        isCompact: Bool,
        onCollapse: (() -> Void)? = nil,
        onSaveTranscriptSnapshot: (() -> Void)? = nil,
        onToggleFloat: (() -> Void)? = nil
    ) {
        self.liveTerminal = liveTerminal
        self.themeStore = themeStore
        self.isCompact = isCompact
        self.onCollapse = onCollapse
        self.onSaveTranscriptSnapshot = onSaveTranscriptSnapshot
        self.onToggleFloat = onToggleFloat
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                TintedIconBadge(systemName: "terminal.fill", color: .teal, size: 18)
                Text("Live Terminal")
                    .font(.caption.weight(.semibold))

                Text(liveTerminal.isRunning ? "Running" : (liveTerminal.exitCode.map { "Exit \($0)" } ?? "Idle"))
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(
                        liveTerminal.isRunning ? Color.green.opacity(0.22) : Color.secondary.opacity(0.18),
                        in: Capsule()
                    )

                if liveTerminal.hasContent {
                    Text(String(format: "%.1fs", liveTerminal.elapsedSeconds))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                if !liveTerminal.workingDirectory.isEmpty {
                    Text(liveTerminal.workingDirectory)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer()

                if liveTerminal.isRunning {
                    Button("Stop", role: .destructive) {
                        liveTerminal.stopRunningCommand()
                    }
                    .buttonStyle(.obsidian(tint: ObsidianPalette.crimson, prominent: true, compact: true))
                    .help("Terminate currently running command")
                } else {
                    if let onSaveTranscriptSnapshot {
                        Button("Save Log") {
                            onSaveTranscriptSnapshot()
                        }
                        .controlSize(.mini)
                        .disabled(!liveTerminal.hasContent)
                        .help("Save current terminal output snapshot to active run terminal/ logs")
                    }

                    Button("Copy") {
                        copyTerminalOutput()
                    }
                    .controlSize(.mini)
                    .disabled(liveTerminal.stdoutText.isEmpty && liveTerminal.stderrText.isEmpty)
                    .help("Copy live terminal stdout & stderr to clipboard")

                    Button("Clear") {
                        liveTerminal.clear()
                    }
                    .controlSize(.mini)
                    .disabled(!liveTerminal.hasContent)
                    .help("Clear visible terminal output buffer")
                }

                if let onCollapse, !isCompact {
                    Button {
                        onCollapse()
                    } label: {
                        Image(systemName: "chevron.down")
                    }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                    .help("Collapse Live Terminal")
                }
            }

            if !liveTerminal.commandSummary.isEmpty {
                Text("$ \(liveTerminal.commandSummary)")
                    .font(.caption.monospaced())
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .textSelection(.enabled)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    if !liveTerminal.stdoutText.isEmpty {
                        Text(liveTerminal.stdoutText)
                            .font(.system(.caption, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    if !liveTerminal.stderrText.isEmpty {
                        Text(liveTerminal.stderrText)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.orange)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    if liveTerminal.stdoutText.isEmpty && liveTerminal.stderrText.isEmpty {
                        Text(liveTerminal.isRunning ? "Streaming output…" : "Command output from My Mac or Agent VM streams here live.")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(8)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(themeStore.elevatedSurfaceColor, in: RoundedRectangle(cornerRadius: max(6, themeStore.cornerRadius - 4)))
            .overlay(
                RoundedRectangle(cornerRadius: max(6, themeStore.cornerRadius - 4))
                    .strokeBorder(themeStore.borderStrokeColor, lineWidth: 1)
            )
            .obsidianContextMenu(controller: .shared, title: "Structured Terminal") {
                var items: [ObsidianContextMenuItem] = [
                    .action(
                        id: "term.copy",
                        title: "Copy All Output",
                        symbol: "doc.on.doc",
                        tint: ObsidianPalette.cyan,
                        isDisabled: liveTerminal.stdoutText.isEmpty && liveTerminal.stderrText.isEmpty
                    ) {
                        copyTerminalOutput()
                    },
                    .action(
                        id: "term.clear",
                        title: "Clear View",
                        symbol: "trash",
                        isDisabled: !liveTerminal.hasContent
                    ) {
                        liveTerminal.clear()
                    }
                ]
                if let onSaveTranscriptSnapshot {
                    items.append(
                        .action(
                            id: "term.snapshot",
                            title: "Save Transcript Snapshot to Active Run",
                            symbol: "square.and.arrow.down",
                            tint: ObsidianPalette.teal,
                            isDisabled: !liveTerminal.hasContent
                        ) {
                            onSaveTranscriptSnapshot()
                        }
                    )
                }
                if let onToggleFloat {
                    items.append(.divider(id: "term.div"))
                    items.append(
                        .action(
                            id: "term.float",
                            title: "Float / Dock Terminal Window",
                            shortcut: "⌘⇧T",
                            symbol: "macwindow.on.rectangle"
                        ) {
                            onToggleFloat()
                        }
                    )
                }
                return items
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private func copyTerminalOutput() {
        let combined = [liveTerminal.stdoutText, liveTerminal.stderrText]
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(combined, forType: .string)
    }
}

private struct WorkspaceKeyShortcutBridge: NSViewRepresentable {
    @ObservedObject var screenPreviewModel: LiveScreenPreviewModel
    @ObservedObject var layoutStore: WorkspaceLayoutStore
    @ObservedObject var projectWorkspaceManager: ProjectWorkspaceManager

    func makeCoordinator() -> Coordinator {
        Coordinator(
            screenPreviewModel: screenPreviewModel,
            layoutStore: layoutStore,
            projectWorkspaceManager: projectWorkspaceManager
        )
    }

    func makeNSView(context: Context) -> ShortcutHostNSView {
        let view = ShortcutHostNSView()
        context.coordinator.attach(to: view)
        return view
    }

    func updateNSView(_ nsView: ShortcutHostNSView, context: Context) {
        context.coordinator.attach(to: nsView)
    }

    static func dismantleNSView(_ nsView: ShortcutHostNSView, coordinator: Coordinator) {
        coordinator.detach()
    }

    @MainActor
    final class Coordinator {
        let screenPreviewModel: LiveScreenPreviewModel
        let layoutStore: WorkspaceLayoutStore
        let projectWorkspaceManager: ProjectWorkspaceManager
        private weak var hostView: ShortcutHostNSView?
        private var monitorToken: Any?

        init(
            screenPreviewModel: LiveScreenPreviewModel,
            layoutStore: WorkspaceLayoutStore,
            projectWorkspaceManager: ProjectWorkspaceManager
        ) {
            self.screenPreviewModel = screenPreviewModel
            self.layoutStore = layoutStore
            self.projectWorkspaceManager = projectWorkspaceManager
        }

        func attach(to view: ShortcutHostNSView) {
            self.hostView = view
            guard monitorToken == nil else { return }
            monitorToken = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self else { return event }
                return self.handleKeyDown(event)
            }
        }

        func detach() {
            if let monitorToken {
                NSEvent.removeMonitor(monitorToken)
                self.monitorToken = nil
            }
        }

        private func handleKeyDown(_ event: NSEvent) -> NSEvent? {
            guard let window = hostView?.window,
                  event.window === window,
                  window.attachedSheet == nil else {
                return event
            }

            let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
            let isTypingInText = (window.firstResponder is NSTextView) || (window.firstResponder is NSTextField)

            if event.keyCode == 53 && modifiers.isEmpty { // Esc
                if isTypingInText {
                    window.makeFirstResponder(nil)
                    if !projectWorkspaceManager.searchQuery.isEmpty {
                        projectWorkspaceManager.searchQuery = ""
                    }
                    return nil
                }
                if screenPreviewModel.isInReplayMode {
                    screenPreviewModel.returnToLive()
                    return nil
                }
                if layoutStore.maximizedNodeID != nil {
                    layoutStore.maximizedNodeID = nil
                    return nil
                }
                if !projectWorkspaceManager.searchQuery.isEmpty {
                    projectWorkspaceManager.searchQuery = ""
                    return nil
                }
                return event
            }

            guard !isTypingInText, modifiers.isEmpty else {
                return event
            }

            switch event.keyCode {
            case 49: // Space
                guard !screenPreviewModel.flightFrames.isEmpty else { return event }
                screenPreviewModel.togglePlayback()
                return nil
            case 123: // Left Arrow
                guard !screenPreviewModel.flightFrames.isEmpty else { return event }
                screenPreviewModel.stepBackward()
                return nil
            case 124: // Right Arrow
                guard !screenPreviewModel.flightFrames.isEmpty else { return event }
                screenPreviewModel.stepForward()
                return nil
            default:
                return event
            }
        }
    }
}

private final class ShortcutHostNSView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
