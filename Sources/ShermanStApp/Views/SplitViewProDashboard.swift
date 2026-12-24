import AppKit
import ShermanStCore
import SwiftUI

enum ClassicSplitRightTab: String, CaseIterable, Identifiable {
    case terminal = "Terminal"
    case files = "Files"
    case runsAndApprovals = "Runs & Approvals"

    var id: String { rawValue }
}

@MainActor
final class SplitViewCockpitModel: ObservableObject {
    @Published var rightTab: ClassicSplitRightTab = .terminal
    @Published var isBottomDrawerExpanded: Bool = false
    @Published var filterQuery: String = ""
    @Published var expandedStepIDs: Set<UUID> = []
    @Published var isMainDividerHovered: Bool = false
    @Published var showHeadlessScreenPane: Bool = false

    func toggleStep(_ id: UUID) {
        if expandedStepIDs.contains(id) {
            expandedStepIDs.remove(id)
        } else {
            expandedStepIDs.insert(id)
        }
    }

    func filteredSteps(_ steps: [ExecutionTimelineStep]) -> [ExecutionTimelineStep] {
        let q = filterQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return steps }
        return steps.filter {
            $0.operation.lowercased().contains(q)
            || $0.targetSummary.lowercased().contains(q)
            || $0.mode.shortLabel.lowercased().contains(q)
        }
    }
}

/// Clean 3-zone single-focus Classic Split layout (`UI-06`):
/// 1) Compact top target strip (40pt): target switcher (Local Mac, Virtual Display, Agent VM, SSH, Windows), status + latency, Assistant / Pop Out / Settings.
/// 2) Main 2-column split (default 62% Left Live Screen Feed / 38% Right Tabbed Terminal · Files · Runs & Approvals), auto-collapsing Left Screen on headless SSH targets.
/// 3) Slim collapsible bottom drawer (collapsed by default): Telemetry + Live Event Log.
struct SplitViewProDashboard: View {
    @ObservedObject var themeStore: ShermanStThemeStore
    @ObservedObject var layoutStore: WorkspaceLayoutStore
    @ObservedObject var telemetryModel: ExecutionTelemetryModel
    @ObservedObject var screenPreviewModel: LiveScreenPreviewModel
    @ObservedObject var liveTerminalModel: LiveTerminalSessionModel
    @ObservedObject var hudController: SupervisionHUDController
    @ObservedObject var connectionManager: ControlPlaneConnectionManager
    @ObservedObject var floatingController: FloatingViewportWindowController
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
    var sshConnectionManager: SSHGuestConnectionManager? = nil
    let policyStore: SupervisedGUIPolicyStore
    let selectedMode: ExecutionTargetMode
    let screenRecordingGranted: Bool
    let accessibilityGranted: Bool
    let onSwitchMode: (ExecutionTargetMode) -> Void
    let onToggleTakeover: () -> Void
    let onOpenSettingsSection: (SettingsSection) -> Void
    var onReviewApproval: (() -> Void)? = nil
    var onOpenAssistant: (() -> Void)? = nil
    @ViewBuilder let liveScreenSurface: () -> AnyView

    @StateObject private var model = SplitViewCockpitModel()

    var body: some View {
        VStack(spacing: 0) {
            compactTopTargetStrip
                .frame(height: 40)

            Divider().overlay(ObsidianPalette.cyan.opacity(0.22))

            mainTwoColumnSplit
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider().overlay(ObsidianPalette.cyan.opacity(0.20))

            bottomTelemetryDrawer
        }
        .background(themeStore.canvasBackground)
    }

    // MARK: - Zone 1: Compact Top Target Strip (40px)

    private var compactTopTargetStrip: some View {
        let windowsProfiles = sshConnectionManager?.profiles.filter {
            sshConnectionManager?.isProfileWindows($0) == true
        } ?? []
        let activeSSHIsWindows = selectedMode == .remoteSSH && (sshConnectionManager?.isWindowsTarget == true)
        let status = targetStatusSummary

        return HStack(spacing: 10) {
            // Target Switcher Pills
            HStack(spacing: 4) {
                targetModePill(
                    title: "Local Mac",
                    symbol: "desktopcomputer",
                    tint: ObsidianPalette.amber,
                    selected: selectedMode == .hostMac
                ) {
                    onSwitchMode(.hostMac)
                }

                targetModePill(
                    title: "Virtual Display",
                    symbol: "rectangle.dashed.badge.record",
                    tint: ObsidianPalette.teal,
                    selected: selectedMode == .virtualDisplay
                ) {
                    onSwitchMode(.virtualDisplay)
                }

                targetModePill(
                    title: "Agent VM",
                    symbol: "cpu",
                    tint: ObsidianPalette.cyan,
                    selected: selectedMode == .agentVM
                ) {
                    onSwitchMode(.agentVM)
                }

                targetModePill(
                    title: "SSH",
                    symbol: "network",
                    tint: ObsidianPalette.teal,
                    selected: selectedMode == .remoteSSH && !activeSSHIsWindows
                ) {
                    if let nonWin = sshConnectionManager?.profiles.first(where: { sshConnectionManager?.isProfileWindows($0) != true }),
                       activeSSHIsWindows {
                        Task { await sshConnectionManager?.selectProfile(id: nonWin.id) }
                    }
                    onSwitchMode(.remoteSSH)
                }

                targetModePill(
                    title: "Windows",
                    symbol: "pc",
                    tint: ObsidianPalette.cyan,
                    selected: activeSSHIsWindows
                ) {
                    if let winProfile = windowsProfiles.first {
                        onSwitchMode(.remoteSSH)
                        if sshConnectionManager?.selectedProfile?.id != winProfile.id {
                            Task { await sshConnectionManager?.selectProfile(id: winProfile.id) }
                        }
                        if sshConnectionManager?.isConnected == false {
                            sshConnectionManager?.openOnboarding(editing: winProfile)
                        }
                    } else {
                        onSwitchMode(.remoteSSH)
                        sshConnectionManager?.openOnboarding(editing: nil)
                    }
                }
            }
            .padding(3)
            .background(ObsidianPalette.terminalBg.opacity(0.9), in: Capsule())
            .overlay(Capsule().strokeBorder(ObsidianPalette.hairline, lineWidth: 1))

            // Live status + latency
            HStack(spacing: 6) {
                Circle()
                    .fill(status.color)
                    .frame(width: 7, height: 7)
                Text(status.label)
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(status.color)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)

                if let latency = liveLatencyText {
                    Text(latency)
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }

            Spacer(minLength: 4)

            // Assistant, Pop Out, Settings
            HStack(spacing: 6) {
                ObsidianActionButton(title: "Assistant", symbol: "sparkles", tint: ObsidianPalette.cyan, compact: true) {
                    if let onOpenAssistant {
                        onOpenAssistant()
                    } else {
                        MiniAssistantWindowController.shared.toggle()
                    }
                }
                .help("Open or toggle Sherman St Assistant")

                ObsidianActionButton(
                    title: floatingController.isScreenFloating || floatingController.isTerminalFloating ? "Dock" : "Pop Out",
                    symbol: floatingController.isScreenFloating || floatingController.isTerminalFloating ? "pip.exit" : "pip.enter",
                    tint: ObsidianPalette.teal,
                    compact: true
                ) {
                    if isHeadlessSSHTerminalOnly {
                        floatingController.toggleTerminalFloating()
                    } else {
                        floatingController.toggleScreenFloating()
                    }
                }
                .help("Pop out or dock the active viewport")

                ObsidianActionButton(title: "Settings", symbol: "gearshape.fill", tint: .secondary, compact: true) {
                    onOpenSettingsSection(.desktopAppearance)
                }
                .help("Open Sherman St Settings")
            }
        }
        .padding(.horizontal, 12)
        .background(ObsidianPalette.canvas.opacity(0.95))
    }

    private func targetModePill(
        title: String,
        symbol: String,
        tint: Color,
        selected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: symbol)
                    .font(.system(size: 10, weight: .semibold))
                Text(title)
                    .font(.system(size: 10, weight: selected ? .bold : .medium, design: .monospaced))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .foregroundStyle(selected ? tint : Color.secondary.opacity(0.9))
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                Capsule().fill(selected ? tint.opacity(0.20) : Color.clear)
            )
            .overlay(
                Capsule().strokeBorder(selected ? tint.opacity(0.60) : Color.clear, lineWidth: 1)
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
    }

    private var targetStatusSummary: (label: String, color: Color) {
        switch selectedMode {
        case .hostMac:
            if hudController.activeSession != nil {
                return (hudController.isPaused ? "PAUSED" : "SUPERVISED", hudController.isPaused ? ObsidianPalette.amber : ObsidianPalette.emerald)
            }
            return (screenRecordingGranted ? "READY" : "SETUP", screenRecordingGranted ? ObsidianPalette.emerald : ObsidianPalette.amber)
        case .virtualDisplay:
            if virtualDisplayManager.isReady {
                return ("LIVE", ObsidianPalette.emerald)
            }
            return ("OFFLINE", .secondary)
        case .agentVM:
            #if arch(arm64)
            switch agentVMManager.vmState {
            case .running: return ("RUNNING", ObsidianPalette.emerald)
            case .paused: return ("PAUSED", ObsidianPalette.amber)
            case .starting, .stopping: return ("BUSY", ObsidianPalette.cyan)
            default: return ("STOPPED", .secondary)
            }
            #else
            return ("ARM64 REQ", .secondary)
            #endif
        case .remoteSSH:
            guard let mgr = sshConnectionManager else { return ("OFFLINE", .secondary) }
            if !mgr.isConnected { return ("OFFLINE", .secondary) }
            if mgr.displayState == .lockedOrBlanked { return ("LOCKED", ObsidianPalette.amber) }
            if mgr.displayState == .portalConsentRequired { return ("CONSENT", ObsidianPalette.cyan) }
            if isHeadlessSSHTerminalOnly { return ("HEADLESS SSH", ObsidianPalette.teal) }
            return (mgr.isLivePreviewActive ? "LIVE" : "PAUSED", mgr.isLivePreviewActive ? ObsidianPalette.emerald : ObsidianPalette.amber)
        }
    }

    private var liveLatencyText: String? {
        if selectedMode == .remoteSSH, let rtt = sshConnectionManager?.telemetry?.rttMs {
            return String(format: "%.0fms RTT", rtt)
        }
        if selectedMode == .virtualDisplay && virtualDisplayManager.isReady {
            return String(format: "%.0f FPS", virtualDisplayManager.liveFPS)
        }
        if let ms = telemetryModel.latestMCPLatencyMs {
            return String(format: "%.1fms", ms)
        }
        return nil
    }

    // MARK: - Zone 2: Main 2-Column Split (62% Screen / 38% Right Stack)

    private var isHeadlessSSHTerminalOnly: Bool {
        guard selectedMode == .remoteSSH,
              let mgr = sshConnectionManager,
              mgr.isConnected else {
            return false
        }
        return !mgr.capabilities.screen
            && mgr.displayState != .lockedOrBlanked
            && mgr.displayState != .portalConsentRequired
            && !model.showHeadlessScreenPane
    }

    private var mainTwoColumnSplit: some View {
        GeometryReader { geo in
            let totalW = max(720, geo.size.width)
            if isHeadlessSSHTerminalOnly {
                rightTabbedStack(showingHeadlessBanner: true)
                    .frame(width: totalW, height: geo.size.height)
            } else {
                let dividerW: CGFloat = 6
                let usableW = max(320, totalW - dividerW)
                let leftW = max(320, min(usableW * layoutStore.classicSplitMainFraction, usableW - 300))
                let rightW = max(300, usableW - leftW)

                HStack(spacing: 0) {
                    leftLiveScreenPane
                        .frame(width: leftW, height: geo.size.height)

                    verticalColumnDivider(hovered: $model.isMainDividerHovered) { dx in
                        let nextFraction = (leftW + dx) / max(1, usableW)
                        layoutStore.classicSplitMainFraction = Double(nextFraction)
                    } onReset: {
                        layoutStore.classicSplitMainFraction = 0.62
                    }

                    rightTabbedStack(showingHeadlessBanner: false)
                        .frame(width: rightW, height: geo.size.height)
                }
                .coordinateSpace(name: "ClassicSplitHSpace")
            }
        }
    }

    // MARK: - Left Pane: Full-Bleed Live Screen Feed + Minimal Bottom Bar

    private var leftLiveScreenPane: some View {
        let isInteractiveRemote = (
            selectedMode == .remoteSSH
            && sshConnectionManager?.isConnected == true
            && sshConnectionManager?.capabilities.gui == true
            && sshConnectionManager?.displayState == .active
            && screenPreviewModel.displayedFlightFrame == nil
        )
        #if arch(arm64)
        let isInteractiveVM = (
            selectedMode == .agentVM
            && agentVMManager.virtualMachineForDisplay != nil
            && (agentVMManager.vmState == .running || agentVMManager.vmState == .paused)
            && screenPreviewModel.displayedFlightFrame == nil
        )
        #else
        let isInteractiveVM = false
        #endif

        return VStack(spacing: 0) {
            ZStack {
                ObsidianPalette.terminalBg

                if floatingController.isScreenFloating {
                    VStack(spacing: 10) {
                        Image(systemName: "pip.enter")
                            .font(.title2)
                            .foregroundStyle(ObsidianPalette.cyan)
                        Text("Screen Detached to Floating Window")
                            .font(.caption.weight(.semibold))
                        ObsidianActionButton(title: "Dock Screen", tint: ObsidianPalette.cyan, filled: true, compact: true) {
                            floatingController.dockScreen()
                        }
                    }
                } else {
                    liveScreenSurface()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .obsidianContextMenu(
                controller: .shared,
                title: "Live Screen Feed",
                isEnabled: !(isInteractiveRemote || isInteractiveVM)
            ) {
                [
                    .action(id: "split.snap", title: "Save Snapshot to Active Run", symbol: "camera.fill", tint: ObsidianPalette.cyan) {
                        Task {
                            _ = await projectWorkspaceManager.captureAndSaveManualSnapshot(
                                mode: selectedMode,
                                screenPreviewModel: screenPreviewModel,
                                virtualDisplayManager: virtualDisplayManager
                            )
                        }
                    },
                    .action(id: "split.reticle", title: screenPreviewModel.showClickReticle ? "Hide Click Reticle" : "Show Click Reticle", symbol: "scope", isChecked: screenPreviewModel.showClickReticle) {
                        screenPreviewModel.showClickReticle.toggle()
                    },
                    .action(id: "split.float", title: floatingController.isScreenFloating ? "Dock Screen Window" : "Float Screen Window", symbol: "macwindow.on.rectangle") {
                        floatingController.toggleScreenFloating()
                    },
                    .action(id: "split.takeover", title: telemetryModel.isHumanTakeoverActive ? "Hand Back to AI" : "Enter Human Takeover", symbol: "hand.raised.fill", tint: ObsidianPalette.amber) {
                        onToggleTakeover()
                    }
                ]
            }

            if !screenPreviewModel.flightFrames.isEmpty {
                ProFlightReplayDeckView(
                    screenPreviewModel: screenPreviewModel,
                    workspaceManager: projectWorkspaceManager
                )
            }

            minimalScreenBottomBar
                .frame(height: 36)
        }
    }

    private var minimalScreenBottomBar: some View {
        HStack(spacing: 8) {
            // Live / Paused button
            if selectedMode == .remoteSSH, let mgr = sshConnectionManager, mgr.isConnected {
                ObsidianActionButton(
                    title: mgr.isLivePreviewActive ? "Live" : "Paused",
                    symbol: mgr.isLivePreviewActive ? "pause.fill" : "play.fill",
                    tint: mgr.isLivePreviewActive ? ObsidianPalette.emerald : ObsidianPalette.amber,
                    compact: true
                ) {
                    mgr.toggleLivePreview()
                }
            } else if selectedMode == .virtualDisplay {
                ObsidianActionButton(
                    title: virtualDisplayManager.isReady ? "Live" : "Paused",
                    symbol: virtualDisplayManager.isReady ? "stop.fill" : "play.fill",
                    tint: virtualDisplayManager.isReady ? ObsidianPalette.emerald : ObsidianPalette.teal,
                    compact: true
                ) {
                    Task {
                        if virtualDisplayManager.isReady {
                            await virtualDisplayManager.stopVirtualDisplay()
                        } else {
                            await virtualDisplayManager.startVirtualDisplay()
                        }
                    }
                }
            } else {
                Text(selectedMode.displayName)
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(selectedMode.modeAccentColor)
                    .lineLimit(1)
            }

            // Refresh frame
            ObsidianActionButton(title: "Refresh", symbol: "arrow.clockwise", tint: ObsidianPalette.cyan, compact: true) {
                Task {
                    if selectedMode == .virtualDisplay && virtualDisplayManager.isReady {
                        await virtualDisplayManager.refreshCurrentFrame()
                    } else if selectedMode == .remoteSSH {
                        await sshConnectionManager?.capturePreviewFrameOnce()
                    } else {
                        _ = await projectWorkspaceManager.captureAndSaveManualSnapshot(
                            mode: selectedMode,
                            screenPreviewModel: screenPreviewModel,
                            virtualDisplayManager: virtualDisplayManager
                        )
                    }
                }
            }
            .help("Capture or refresh screen frame")

            // Direct input KEYS / CONTROL indicator
            if selectedMode == .remoteSSH, let mgr = sshConnectionManager, mgr.capabilities.gui && mgr.displayState == .active {
                let focused = mgr.isDirectControlKeyboardFocused
                Text(focused ? "KEYS" : "CONTROL")
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundStyle(focused ? ObsidianPalette.emerald : ObsidianPalette.cyan)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background((focused ? ObsidianPalette.emerald : ObsidianPalette.cyan).opacity(0.14), in: Capsule())
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            #if arch(arm64)
            if selectedMode == .agentVM && (agentVMManager.vmState == .running || agentVMManager.vmState == .paused) {
                let focused = agentVMManager.isDirectControlKeyboardFocused
                Text(focused ? "KEYS" : "CONTROL")
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundStyle(focused ? ObsidianPalette.emerald : ObsidianPalette.cyan)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background((focused ? ObsidianPalette.emerald : ObsidianPalette.cyan).opacity(0.14), in: Capsule())
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            #endif

            Spacer(minLength: 4)

            ObsidianActionButton(
                title: telemetryModel.isHumanTakeoverActive ? "Hand Back" : "Take Over",
                symbol: telemetryModel.isHumanTakeoverActive ? "arrow.uturn.forward.circle.fill" : "hand.raised.fill",
                tint: telemetryModel.isHumanTakeoverActive ? ObsidianPalette.emerald : ObsidianPalette.amber,
                filled: true,
                compact: true
            ) {
                onToggleTakeover()
            }

            ObsidianActionButton(
                title: floatingController.isScreenFloating ? "Dock" : "Pop Out",
                symbol: floatingController.isScreenFloating ? "pip.exit" : "pip.enter",
                tint: ObsidianPalette.cyan,
                compact: true
            ) {
                floatingController.toggleScreenFloating()
            }
        }
        .padding(.horizontal, 10)
        .background(ObsidianPalette.canvas.opacity(0.90))
        .overlay(alignment: .top) { Divider().overlay(ObsidianPalette.hairline) }
    }

    // MARK: - Right Pane: Tabbed Stack (Terminal | Files | Runs & Approvals)

    private func rightTabbedStack(showingHeadlessBanner: Bool) -> some View {
        let pendingCount = approvalCenterModel.pendingChallenges.count
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                ObsidianRadioGroup(
                    options: ClassicSplitRightTab.allCases,
                    selection: $model.rightTab,
                    label: { tab in
                        if tab == .runsAndApprovals && pendingCount > 0 {
                            return "Runs & Approvals (\(pendingCount))"
                        }
                        return tab.rawValue
                    },
                    tint: pendingCount > 0 && model.rightTab != .runsAndApprovals ? ObsidianPalette.amber : ObsidianPalette.cyan
                )

                Spacer(minLength: 4)

                if showingHeadlessBanner {
                    ObsidianActionButton(title: "Show Screen", symbol: "display", tint: ObsidianPalette.teal, compact: true) {
                        model.showHeadlessScreenPane = true
                    }
                    .help("Show the Screen / Virtual Desktop setup panel")
                } else if model.showHeadlessScreenPane {
                    ObsidianActionButton(title: "Full Terminal", symbol: "rectangle.expand.vertical", tint: ObsidianPalette.teal, compact: true) {
                        model.showHeadlessScreenPane = false
                    }
                    .help("Auto-hide screen setup for headless terminal-only SSH target")
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(ObsidianPalette.subtleFill)

            if pendingCount > 0 {
                HStack(spacing: 8) {
                    Image(systemName: "hand.raised.fill")
                        .font(.caption)
                        .foregroundStyle(ObsidianPalette.amber)
                    Text("\(pendingCount) approval(s) waiting for confirmation")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Spacer()
                    ObsidianActionButton(title: "Review", tint: ObsidianPalette.amber, filled: true, compact: true) {
                        if let onReviewApproval {
                            onReviewApproval()
                        } else {
                            model.rightTab = .runsAndApprovals
                        }
                    }
                    ObsidianActionButton(title: "Queue", tint: ObsidianPalette.amber, compact: true) {
                        model.rightTab = .runsAndApprovals
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(ObsidianPalette.amber.opacity(0.16))
                .overlay(alignment: .bottom) { Divider().overlay(ObsidianPalette.amber.opacity(0.35)) }
            }

            Divider().overlay(ObsidianPalette.hairline)

            switch model.rightTab {
            case .terminal:
                VStack(spacing: 0) {
                    DesktopSupervisedTerminalStrip(hudController: hudController)
                    Divider().overlay(ObsidianPalette.teal.opacity(0.16))
                    if floatingController.isTerminalFloating {
                        VStack(spacing: 10) {
                            Text("Structured Terminal is detached in its Floating Window.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            ObsidianActionButton(title: "Dock Terminal", tint: ObsidianPalette.cyan, filled: true, compact: true) {
                                floatingController.dockTerminal()
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(ObsidianPalette.terminalBg)
                    } else {
                        LiveTerminalPaneView(
                            liveTerminal: liveTerminalModel,
                            themeStore: themeStore,
                            isCompact: true,
                            isFloating: floatingController.isTerminalFloating,
                            onSaveTranscriptSnapshot: {
                                _ = projectWorkspaceManager.saveTerminalTranscript(
                                    command: liveTerminalModel.commandSummary.isEmpty ? "manual-snapshot" : liveTerminalModel.commandSummary,
                                    exitCode: liveTerminalModel.exitCode ?? 0,
                                    stdout: liveTerminalModel.stdoutText,
                                    stderr: liveTerminalModel.stderrText,
                                    truncated: liveTerminalModel.outputTruncated,
                                    workingDirectory: liveTerminalModel.workingDirectory,
                                    mode: selectedMode
                                )
                            },
                            onToggleFloat: { floatingController.toggleTerminalFloating() }
                        )
                        .background(ObsidianPalette.terminalBg)
                    }
                }

            case .files:
                ProjectsAndFilesModuleView(
                    workspaceManager: projectWorkspaceManager,
                    themeStore: themeStore,
                    selectedMode: selectedMode,
                    sshConnectionManager: sshConnectionManager,
                    onSelectRunForWorkspace: { run in
                        projectWorkspaceManager.loadSelectedRunIntoWorkspace(
                            run: run,
                            telemetryModel: telemetryModel,
                            screenPreviewModel: screenPreviewModel
                        )
                    }
                )

            case .runsAndApprovals:
                ActivityAndApprovalsView(
                    approvalCenterModel: approvalCenterModel,
                    activityLog: activityLog,
                    liveTerminal: liveTerminalModel
                )
            }
        }
        .background(ObsidianPalette.canvas.opacity(0.86))
    }

    // MARK: - Zone 3: Slim Collapsible Bottom Telemetry & Event Log Drawer

    private var bottomTelemetryDrawer: some View {
        let pendingCount = approvalCenterModel.pendingChallenges.count
        return VStack(spacing: 0) {
            HStack(spacing: 10) {
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        model.isBottomDrawerExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: model.isBottomDrawerExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9, weight: .bold))
                        Text("// TELEMETRY & EVENT LOG")
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(ObsidianPalette.cyan)
                            .lineLimit(1)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Text(String(format: "CPU %.0f%%", telemetryModel.cpuUsagePercent))
                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(ObsidianPalette.teal)
                    .lineLimit(1)
                Text(String(format: "RAM %.1f GB", telemetryModel.memoryUsedGB))
                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(ObsidianPalette.cyan)
                    .lineLimit(1)
                if let rtt = sshConnectionManager?.telemetry?.rttMs, selectedMode == .remoteSSH {
                    Text(String(format: "RTT %.0fms", rtt))
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(ObsidianPalette.emerald)
                        .lineLimit(1)
                }

                if let latest = telemetryModel.steps.first {
                    Text("·")
                        .foregroundStyle(.secondary)
                    Text("\(latest.operation) \(latest.targetSummary)")
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                Spacer(minLength: 4)

                if pendingCount > 0 {
                    Text("\(pendingCount) PENDING")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(ObsidianPalette.amber, in: Capsule())
                        .lineLimit(1)
                }

                Text("\(telemetryModel.steps.count) calls")
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 12)
            .frame(height: 30)
            .background(ObsidianPalette.canvas.opacity(0.95))

            if model.isBottomDrawerExpanded {
                Divider().overlay(ObsidianPalette.hairline)
                HStack(spacing: 0) {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            TextField("Filter MCP calls…", text: $model.filterQuery)
                                .textFieldStyle(.plain)
                                .font(.system(size: 10, design: .monospaced))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(ObsidianPalette.terminalBg, in: RoundedRectangle(cornerRadius: 6))
                            ObsidianActionButton(title: "Copy JSON", tint: ObsidianPalette.cyan, compact: true) {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(telemetryModel.exportAllStepsJSON(), forType: .string)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.top, 6)

                        let steps = model.filteredSteps(telemetryModel.steps)
                        if steps.isEmpty {
                            Text("Awaiting MCP tool calls…")
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .padding(10)
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        } else {
                            ScrollView {
                                LazyVStack(spacing: 4) {
                                    ForEach(steps) { step in
                                        let expanded = model.expandedStepIDs.contains(step.id)
                                        Button {
                                            model.toggleStep(step.id)
                                            _ = screenPreviewModel.jumpToStep(step.id)
                                        } label: {
                                            HStack(spacing: 8) {
                                                Text(step.operation)
                                                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                                                    .foregroundStyle(step.status == .failed || step.status == .blocked ? ObsidianPalette.crimson : ObsidianPalette.cyan)
                                                    .lineLimit(1)
                                                Text(step.targetSummary)
                                                    .font(.system(size: 10, design: .monospaced))
                                                    .foregroundStyle(.secondary)
                                                    .lineLimit(expanded ? 4 : 1)
                                                Spacer()
                                                if let ms = step.durationMs {
                                                    Text(String(format: "%.1fms", ms))
                                                        .font(.system(size: 9.5, design: .monospaced))
                                                        .foregroundStyle(.secondary)
                                                }
                                            }
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 4)
                                            .background(ObsidianPalette.subtleFill, in: RoundedRectangle(cornerRadius: 6))
                                            .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                                .padding(.horizontal, 10)
                                .padding(.bottom, 6)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .frame(height: 165)
                .background(ObsidianPalette.terminalBg.opacity(0.85))
            }
        }
    }

    // MARK: - Resizable Divider

    private func verticalColumnDivider(
        hovered: Binding<Bool>,
        onDragDelta: @escaping (CGFloat) -> Void,
        onReset: @escaping () -> Void
    ) -> some View {
        Rectangle()
            .fill(hovered.wrappedValue ? ObsidianPalette.cyan.opacity(0.45) : ObsidianPalette.cyan.opacity(0.16))
            .frame(width: 6)
            .overlay(
                Capsule()
                    .fill(hovered.wrappedValue ? ObsidianPalette.cyan : ObsidianPalette.hairlineStrong)
                    .frame(width: 2, height: 34)
            )
            .contentShape(Rectangle())
            .onHover { isHovered in
                hovered.wrappedValue = isHovered
                if isHovered { NSCursor.resizeLeftRight.set() } else { NSCursor.arrow.set() }
            }
            .onTapGesture(count: 2) { onReset() }
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .named("ClassicSplitHSpace"))
                    .onChanged { value in onDragDelta(value.translation.width) }
            )
            .help("Drag to resize split; double-click to reset to 62% / 38%")
    }
}
