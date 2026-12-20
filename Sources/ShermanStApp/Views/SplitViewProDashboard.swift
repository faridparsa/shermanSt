import AppKit
import ShermanStCore
import SwiftUI

enum SplitLeftDrawerTab: String, CaseIterable, Identifiable {
    case telemetry = "Telemetry"
    case access = "Access"
    case quickSettings = "Quick"

    var id: String { rawValue }
}

enum SplitRightInspectorTab: String, CaseIterable, Identifiable {
    case projects = "Projects & Files"
    case activity = "Activity & Approvals"

    var id: String { rawValue }
}

@MainActor
final class SplitViewCockpitModel: ObservableObject {
    @Published var leftDrawerTab: SplitLeftDrawerTab = .telemetry
    @Published var rightInspectorTab: SplitRightInspectorTab = .projects
    @Published var filterQuery: String = ""
    @Published var expandedStepIDs: Set<UUID> = []
    @Published var isLeftDividerHovered: Bool = false
    @Published var isRightDividerHovered: Bool = false
    @Published var isLeftVertDividerHovered: Bool = false
    @Published var isCenterVertDividerHovered: Bool = false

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

/// Intentional 3-column Pro Engineering Cockpit for Split View mode:
/// - Left column: Execution Matrix + tabbed Governance/Access/Quick Settings drawer
/// - Center column: Live Screen Feed + Pro Flight Replay Deck + Structured Live Terminal
/// - Right column: Collapsible Inspector Rail (`// PROJECTS & FILES` & `// ACTIVITY & APPROVALS`)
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
    @ViewBuilder let liveScreenSurface: () -> AnyView

    @StateObject private var model = SplitViewCockpitModel()

    var body: some View {
        VStack(spacing: 0) {
            cockpitTelemetryStrip
            Divider().overlay(ObsidianPalette.cyan.opacity(0.22))

            GeometryReader { geo in
                let totalW = max(920, geo.size.width)
                let showRight = layoutStore.isSplitRightRailVisible
                let dividerW: CGFloat = 6
                let usableW = totalW - dividerW * (showRight ? 2 : 1)
                let leftW = max(210, min(usableW * layoutStore.splitLeftColumnFraction, usableW * 0.42))
                let rightW = showRight ? max(250, min(usableW * layoutStore.splitRightColumnFraction, usableW * 0.45)) : 0
                let centerW = max(320, usableW - leftW - rightW)

                HStack(spacing: 0) {
                    leftColumn(height: geo.size.height)
                        .frame(width: leftW, height: geo.size.height)

                    verticalColumnDivider(hovered: $model.isLeftDividerHovered) { dx in
                        let newLeft = (leftW + dx) / max(1, usableW)
                        layoutStore.splitLeftColumnFraction = Double(newLeft)
                    } onReset: {
                        layoutStore.resetSplitColumnFractions()
                    }

                    centerColumn(height: geo.size.height)
                        .frame(width: centerW, height: geo.size.height)

                    if showRight {
                        verticalColumnDivider(hovered: $model.isRightDividerHovered) { dx in
                            let newRight = (rightW - dx) / max(1, usableW)
                            layoutStore.splitRightColumnFraction = Double(newRight)
                        } onReset: {
                            layoutStore.resetSplitColumnFractions()
                        }

                        rightInspectorColumn
                            .frame(width: rightW, height: geo.size.height)
                    }
                }
                .coordinateSpace(name: "SplitCockpitHSpace")
            }
        }
        .background(themeStore.canvasBackground)
    }

    // MARK: - Top Cockpit Strip

    private var cockpitTelemetryStrip: some View {
        let snapshot = hudController.activeSession
        let pendingCount = approvalCenterModel.pendingChallenges.count
        return HStack(spacing: 12) {
            HStack(spacing: 5) {
                Circle()
                    .fill(selectedMode.modeAccentColor)
                    .frame(width: 7, height: 7)
                Text(selectedMode.displayName)
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(selectedMode.modeAccentColor)
            }
            .help("Active execution tier: \(selectedMode.subtitle)")

            Text("·").foregroundStyle(.secondary)

            HStack(spacing: 5) {
                Image(systemName: "folder.fill")
                    .font(.caption2)
                    .foregroundStyle(ObsidianPalette.emerald)
                Text(projectWorkspaceManager.activeProject.name)
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                if let run = projectWorkspaceManager.activeRun {
                    Text("/ \(run.title) (\(run.stepCount)s)")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }
            .help("Active Project & Run directory")

            Spacer()

            HStack(spacing: 10) {
                Text(connectionManager.isLocalMCPListening ? "MCP: ON" : "MCP: OFF")
                    .foregroundStyle(connectionManager.isLocalMCPListening ? ObsidianPalette.emerald : .secondary)
                    .help("Direct Local MCP socket listener state")
                Text("TUNNEL: \(connectionManager.tunnelState.badgeTitle.uppercased())")
                    .foregroundStyle(ObsidianPalette.cyan)
                    .help("OpenAI Secure MCP Tunnel state")
                if let snapshot {
                    Text(hudController.isPaused ? "PAUSED \(hudController.remainingTimeText)" : "LIVE \(hudController.remainingTimeText)")
                        .foregroundStyle(hudController.isPaused ? ObsidianPalette.crimson : ObsidianPalette.emerald)
                        .help("Supervised GUI session remaining time (actions: \(snapshot.actionCount))")
                }
                Text("CPU \(String(format: "%.0f%%", telemetryModel.cpuUsagePercent))")
                    .foregroundStyle(ObsidianPalette.teal)
                    .help("Real-time macOS host CPU load")
            }
            .font(.system(size: 10, weight: .semibold, design: .monospaced))

            Button {
                layoutStore.isSplitRightRailVisible.toggle()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: layoutStore.isSplitRightRailVisible ? "sidebar.right" : "sidebar.left")
                        .font(.caption2)
                    Text(layoutStore.isSplitRightRailVisible ? "Hide Inspector" : "Inspector")
                        .font(.caption2.weight(.semibold))
                    if pendingCount > 0 {
                        Text("\(pendingCount)")
                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(ObsidianPalette.amber, in: Capsule())
                    }
                }
            }
            .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, compact: true))
            .help("Toggle the collapsible right Inspector Rail (// PROJECTS & FILES and // ACTIVITY & APPROVALS)")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color.black.opacity(0.28))
    }

    // MARK: - Left Column: Matrix + Tabbed Drawers

    private func leftColumn(height: CGFloat) -> some View {
        let usableH = max(300, height - 6)
        let bottomH = max(140, min(usableH * layoutStore.splitLeftBottomFraction, usableH - 160))
        let topH = max(160, usableH - bottomH)

        return VStack(spacing: 0) {
            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    Image(systemName: "waveform.path.ecg")
                        .font(.caption2)
                        .foregroundStyle(ObsidianPalette.cyan)
                    Text("// EXECUTION MATRIX")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(ObsidianPalette.cyan)
                    Spacer()
                    Text("\(telemetryModel.steps.count)")
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(.secondary)
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(telemetryModel.exportAllStepsJSON(), forType: .string)
                    } label: {
                        Image(systemName: "doc.on.doc")
                            .font(.caption2)
                    }
                    .buttonStyle(.borderless)
                    .help("Copy all Execution Matrix steps as JSON")
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color.white.opacity(0.03))

                if let runTitle = telemetryModel.inspectedRunTitle {
                    HStack(spacing: 6) {
                        Image(systemName: "clock.arrow.circlepath")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(ObsidianPalette.amber)
                        Text("RUN: \(runTitle)")
                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                            .foregroundStyle(ObsidianPalette.amber)
                            .lineLimit(1)
                        Spacer()
                        Button("Live") {
                            telemetryModel.exitRunInspection()
                            screenPreviewModel.returnToLive()
                        }
                        .buttonStyle(.obsidian(tint: ObsidianPalette.emerald, prominent: true, compact: true))
                        .help("Return Execution Matrix & Live Screen Feed to live telemetry")
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(ObsidianPalette.amber.opacity(0.12))
                }

                TextField("Filter operations…", text: $model.filterQuery)
                    .textFieldStyle(.plain)
                    .font(.system(size: 10, design: .monospaced))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(Color.black.opacity(0.25))
                    .help("Filter execution timeline steps live")

                Divider().overlay(Color.white.opacity(0.08))

                let steps = model.filteredSteps(telemetryModel.steps)
                if steps.isEmpty {
                    VStack(spacing: 6) {
                        Text("Awaiting MCP Steps")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 5) {
                            ForEach(steps) { step in
                                let expanded = model.expandedStepIDs.contains(step.id)
                                Button {
                                    model.toggleStep(step.id)
                                    _ = screenPreviewModel.jumpToStep(step.id)
                                } label: {
                                    VStack(alignment: .leading, spacing: 3) {
                                        HStack {
                                            Text(step.operation)
                                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                                .foregroundStyle(step.status == .failed || step.status == .blocked ? ObsidianPalette.crimson : ObsidianPalette.cyan)
                                            Spacer()
                                            if let ms = step.durationMs {
                                                Text(String(format: "%.1fms", ms))
                                                    .font(.system(size: 9, design: .monospaced))
                                                    .foregroundStyle(.secondary)
                                            }
                                        }
                                        Text(step.targetSummary)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(expanded ? 4 : 1)
                                        if expanded {
                                            if let args = step.requestArgumentsJSON, !args.isEmpty {
                                                Text(args)
                                                    .font(.system(size: 9, design: .monospaced))
                                                    .foregroundStyle(.primary.opacity(0.85))
                                                    .textSelection(.enabled)
                                            }
                                            if let err = step.errorMessage, !err.isEmpty {
                                                Text(err)
                                                    .font(.system(size: 9, design: .monospaced))
                                                    .foregroundStyle(ObsidianPalette.crimson)
                                            }
                                        }
                                    }
                                    .padding(7)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(Rectangle())
                                    .background(Color.white.opacity(0.03), in: RoundedRectangle(cornerRadius: 7))
                                    .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.white.opacity(0.07), lineWidth: 1))
                                }
                                .buttonStyle(.plain)
                                .help("Click to inspect step debug details and sync Replay Deck")
                                .obsidianContextMenu(controller: .shared, title: step.operation) {
                                    [
                                        .action(id: "split.jump.\(step.id)", title: "Jump Replay to Step", symbol: "play.fill", tint: ObsidianPalette.cyan) {
                                            _ = screenPreviewModel.jumpToStep(step.id)
                                        },
                                        .action(id: "split.json.\(step.id)", title: "Copy Step JSON", symbol: "doc.on.doc") {
                                            NSPasteboard.general.clearContents()
                                            NSPasteboard.general.setString(step.exportJSONString(), forType: .string)
                                        }
                                    ]
                                }
                            }
                        }
                        .padding(8)
                    }
                }
            }
            .frame(height: topH)

            horizontalRowDivider(hovered: $model.isLeftVertDividerHovered) { dy in
                let newBottom = (bottomH - dy) / max(1, usableH)
                layoutStore.splitLeftBottomFraction = Double(newBottom)
            } onReset: {
                layoutStore.splitLeftBottomFraction = 0.38
            }

            VStack(spacing: 0) {
                HStack(spacing: 4) {
                    ForEach(SplitLeftDrawerTab.allCases) { tab in
                        let selected = model.leftDrawerTab == tab
                        Button {
                            model.leftDrawerTab = tab
                        } label: {
                            Text(tab.rawValue)
                                .font(.system(size: 10, weight: selected ? .bold : .medium, design: .monospaced))
                                .foregroundStyle(selected ? ObsidianPalette.cyan : .secondary)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .contentShape(Rectangle())
                                .background(selected ? ObsidianPalette.cyan.opacity(0.14) : Color.clear, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .help("Show \(tab.rawValue) drawer")
                    }
                    Spacer()
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(Color.white.opacity(0.03))

                Divider().overlay(Color.white.opacity(0.08))

                switch model.leftDrawerTab {
                case .telemetry:
                    splitTelemetryDrawer
                case .access:
                    if let mountedVolumeBrowserModel {
                        AccessView(mountedVolumeBrowserModel: mountedVolumeBrowserModel, grantInventoryModel: grantInventoryModel)
                    } else {
                        SensitiveGrantInventoryView(model: grantInventoryModel)
                    }
                case .quickSettings:
                    SpatialQuickSettingsModuleView(
                        themeStore: themeStore,
                        policyStore: policyStore,
                        floatingController: floatingController,
                        projectWorkspaceManager: projectWorkspaceManager,
                        taskCompletionMonitor: taskCompletionMonitor,
                        selectedMode: selectedMode,
                        onSwitchMode: onSwitchMode,
                        onOpenFullSettings: { onOpenSettingsSection(.desktopAppearance) }
                    )
                }
            }
            .frame(height: bottomH)
        }
        .coordinateSpace(name: "SplitLeftVSpace")
        .background(ObsidianPalette.canvas.opacity(0.85))
    }

    private var splitTelemetryDrawer: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("CPU")
                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                            .foregroundStyle(.secondary)
                        Text(String(format: "%.1f%%", telemetryModel.cpuUsagePercent))
                            .font(.system(size: 13, weight: .bold, design: .monospaced))
                            .foregroundStyle(ObsidianPalette.cyan)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .background(Color.white.opacity(0.03), in: RoundedRectangle(cornerRadius: 8))

                    VStack(alignment: .leading, spacing: 2) {
                        Text("MEMORY")
                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                            .foregroundStyle(.secondary)
                        Text(String(format: "%.1f GB", telemetryModel.memoryUsedGB))
                            .font(.system(size: 13, weight: .bold, design: .monospaced))
                            .foregroundStyle(ObsidianPalette.teal)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .background(Color.white.opacity(0.03), in: RoundedRectangle(cornerRadius: 8))
                }

                HStack(spacing: 6) {
                    Button {
                        DarwinScreenAndGUIDriver.openScreenRecordingSettings()
                    } label: {
                        Text("Screen: \(screenRecordingGranted ? "ON" : "OFF")")
                    }
                    .buttonStyle(.obsidian(tint: screenRecordingGranted ? ObsidianPalette.emerald : ObsidianPalette.amber, compact: true))
                    .help("Open macOS Screen Recording privacy settings")

                    Button {
                        DarwinScreenAndGUIDriver.openAccessibilitySettings()
                    } label: {
                        Text("Accessibility: \(accessibilityGranted ? "ON" : "OFF")")
                    }
                    .buttonStyle(.obsidian(tint: accessibilityGranted ? ObsidianPalette.emerald : ObsidianPalette.amber, compact: true))
                    .help("Open macOS Accessibility privacy settings")
                }

                #if arch(arm64)
                VStack(alignment: .leading, spacing: 3) {
                    Text("AGENT VM")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundStyle(.secondary)
                    Text("\(agentVMManager.vmState.displayTitle) · \(agentVMManager.guestAgentConnected ? "Guest Connected" : "Guest Offline")")
                        .font(.caption2)
                        .foregroundStyle(agentVMManager.guestAgentConnected ? ObsidianPalette.emerald : .secondary)
                }
                #endif
            }
            .padding(10)
        }
    }

    // MARK: - Center Column: Live Screen + Replay Deck + Live Terminal

    private func centerColumn(height: CGFloat) -> some View {
        let collapsed = layoutStore.isTerminalCollapsed
        let usableH = max(300, height - 6)
        let screenH = collapsed ? max(220, height - 34) : max(220, usableH * layoutStore.splitRatio)
        let termH = collapsed ? 34 : max(120, usableH - screenH)

        return VStack(spacing: 0) {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Text("// LIVE SCREEN FEED")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(ObsidianPalette.cyan)
                    Spacer()

                    Button {
                        Task {
                            _ = await projectWorkspaceManager.captureAndSaveManualSnapshot(
                                mode: selectedMode,
                                screenPreviewModel: screenPreviewModel,
                                virtualDisplayManager: virtualDisplayManager
                            )
                        }
                    } label: {
                        Label("Save Snapshot", systemImage: "camera.fill")
                    }
                    .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, compact: true))
                    .help("Capture current screen frame into active run screenshots/ folder")

                    Button(action: onToggleTakeover) {
                        Label(
                            telemetryModel.isHumanTakeoverActive ? "Hand Back" : "Take Over",
                            systemImage: telemetryModel.isHumanTakeoverActive ? "arrow.uturn.forward.circle.fill" : "hand.raised.fill"
                        )
                    }
                    .buttonStyle(.obsidian(tint: telemetryModel.isHumanTakeoverActive ? ObsidianPalette.emerald : ObsidianPalette.amber, prominent: true, compact: true))
                    .help("Toggle Human Takeover (⌘⇧H)")

                    Button {
                        floatingController.toggleScreenFloating()
                    } label: {
                        Image(systemName: floatingController.isScreenFloating ? "pip.exit" : "pip.enter")
                    }
                    .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, compact: true))
                    .help("Float / Dock Screen PiP (⌘⇧F)")
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color.white.opacity(0.03))

                if let toast = screenPreviewModel.snapshotToastMessage {
                    HStack {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(ObsidianPalette.emerald)
                        Text(toast).font(.system(size: 10, weight: .semibold, design: .monospaced)).foregroundStyle(ObsidianPalette.emerald)
                        Spacer()
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 3)
                    .background(ObsidianPalette.emerald.opacity(0.10))
                }

                let isInteractiveRemoteDesktopActive = selectedMode == .remoteSSH
                    && sshConnectionManager?.isConnected == true
                    && sshConnectionManager?.capabilities.gui == true
                    && sshConnectionManager?.displayState == .active
                    && screenPreviewModel.displayedFlightFrame == nil
                liveScreenSurface()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .obsidianContextMenu(
                        controller: .shared,
                        title: "Live Screen Feed",
                        isEnabled: !isInteractiveRemoteDesktopActive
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
                            .action(id: "split.float", title: floatingController.isScreenFloating ? "Dock Screen Window" : "Float Screen Window", shortcut: "⌘⇧F", symbol: "macwindow.on.rectangle") {
                                floatingController.toggleScreenFloating()
                            },
                            .action(id: "split.takeover", title: telemetryModel.isHumanTakeoverActive ? "Hand Back to AI" : "Enter Human Takeover", shortcut: "⌘⇧H", symbol: "hand.raised.fill", tint: ObsidianPalette.amber) {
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
            }
            .frame(height: screenH)

            if !collapsed {
                horizontalRowDivider(hovered: $model.isCenterVertDividerHovered) { dy in
                    let nextRatio = (screenH + dy) / max(1, usableH)
                    layoutStore.splitRatio = Double(nextRatio)
                } onReset: {
                    layoutStore.splitRatio = WorkspaceLayoutStore.defaultSplitRatio
                }
            }

            terminalCockpitPane(collapsed: collapsed)
                .frame(height: termH)
        }
        .coordinateSpace(name: "SplitCenterVSpace")
    }

    private func terminalCockpitPane(collapsed: Bool) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        layoutStore.isTerminalCollapsed.toggle()
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: collapsed ? "chevron.right" : "chevron.down")
                            .font(.caption2)
                        Text("// STRUCTURED TERMINAL")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundStyle(ObsidianPalette.cyan)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(collapsed ? "Expand live terminal drawer" : "Collapse live terminal drawer")

                if liveTerminalModel.isRunning {
                    Text(liveTerminalModel.commandSummary)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer()

                Button {
                    _ = projectWorkspaceManager.saveTerminalTranscript(
                        command: liveTerminalModel.commandSummary.isEmpty ? "manual-snapshot" : liveTerminalModel.commandSummary,
                        exitCode: liveTerminalModel.exitCode ?? 0,
                        stdout: liveTerminalModel.stdoutText,
                        stderr: liveTerminalModel.stderrText,
                        truncated: liveTerminalModel.outputTruncated,
                        workingDirectory: liveTerminalModel.workingDirectory,
                        mode: selectedMode
                    )
                } label: {
                    Image(systemName: "tray.and.arrow.down")
                }
                .buttonStyle(.obsidian(tint: ObsidianPalette.teal, compact: true))
                .disabled(!liveTerminalModel.hasContent)
                .help("Save current terminal output snapshot into active run terminal/ logs")

                Button {
                    floatingController.toggleTerminalFloating()
                } label: {
                    Image(systemName: floatingController.isTerminalFloating ? "pip.exit" : "pip.enter")
                }
                .buttonStyle(.obsidian(tint: ObsidianPalette.teal, compact: true))
                .help("Float or Dock Terminal Picture-in-Picture window (⌘⇧T)")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color.white.opacity(0.03))

            if !collapsed {
                if floatingController.isTerminalFloating {
                    HStack {
                        Text("Live Terminal is detached in its Floating PiP window.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Button("Dock (⌘⇧T)") { floatingController.dockTerminal() }
                            .controlSize(.mini)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(ObsidianPalette.terminalBg)
                } else {
                    LiveTerminalPaneView(
                        liveTerminal: liveTerminalModel,
                        themeStore: themeStore,
                        isCompact: true,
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
                }
            }
        }
    }

    // MARK: - Right Inspector Rail

    private var rightInspectorColumn: some View {
        let pending = approvalCenterModel.pendingChallenges.count
        return VStack(spacing: 0) {
            HStack(spacing: 6) {
                ForEach(SplitRightInspectorTab.allCases) { tab in
                    let isSelected = (model.rightInspectorTab == tab)
                    Button {
                        model.rightInspectorTab = tab
                    } label: {
                        HStack(spacing: 4) {
                            Text(tab == .projects ? "// PROJECTS & FILES" : "// ACTIVITY")
                                .font(.system(size: 10, weight: isSelected ? .bold : .medium, design: .monospaced))
                            if tab == .activity && pending > 0 {
                                Text("\(pending)")
                                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                                    .foregroundStyle(.black)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(ObsidianPalette.amber, in: Capsule())
                            }
                        }
                        .foregroundStyle(isSelected ? ObsidianPalette.cyan : .secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .contentShape(Rectangle())
                        .background(isSelected ? ObsidianPalette.cyan.opacity(0.14) : Color.clear, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .help(tab == .projects ? "Inspect projects, runs, screenshots, and files" : "View pending approval queue and audit log")
                }
                Spacer()
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(Color.white.opacity(0.03))

            Divider().overlay(Color.white.opacity(0.08))

            switch model.rightInspectorTab {
            case .projects:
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
            case .activity:
                ActivityAndApprovalsView(
                    approvalCenterModel: approvalCenterModel,
                    activityLog: activityLog,
                    liveTerminal: liveTerminalModel
                )
            }
        }
        .background(ObsidianPalette.canvas.opacity(0.85))
    }

    // MARK: - Resizable Shared Dividers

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
                    .fill(hovered.wrappedValue ? ObsidianPalette.cyan : Color.white.opacity(0.25))
                    .frame(width: 2, height: 34)
            )
            .contentShape(Rectangle())
            .onHover { isHovered in
                hovered.wrappedValue = isHovered
                if isHovered { NSCursor.resizeLeftRight.set() } else { NSCursor.arrow.set() }
            }
            .onTapGesture(count: 2) { onReset() }
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .named("SplitCockpitHSpace"))
                    .onChanged { value in onDragDelta(value.translation.width) }
            )
            .help("Drag to resize column; double-click to reset split widths")
    }

    private func horizontalRowDivider(
        hovered: Binding<Bool>,
        onDragDelta: @escaping (CGFloat) -> Void,
        onReset: @escaping () -> Void
    ) -> some View {
        Rectangle()
            .fill(hovered.wrappedValue ? ObsidianPalette.cyan.opacity(0.45) : ObsidianPalette.cyan.opacity(0.16))
            .frame(height: 6)
            .overlay(
                Capsule()
                    .fill(hovered.wrappedValue ? ObsidianPalette.cyan : Color.white.opacity(0.25))
                    .frame(width: 34, height: 2)
            )
            .contentShape(Rectangle())
            .onHover { isHovered in
                hovered.wrappedValue = isHovered
                if isHovered { NSCursor.resizeUpDown.set() } else { NSCursor.arrow.set() }
            }
            .onTapGesture(count: 2) { onReset() }
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .named("SplitCenterVSpace"))
                    .onChanged { value in onDragDelta(value.translation.height) }
            )
            .help("Drag to resize vertical split; double-click to reset")
    }
}
