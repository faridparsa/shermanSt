import AppKit
import ShermanStCore
import SwiftUI

@MainActor
private final class MenuBarAnchorStore: ObservableObject {
    @Published var anchors: [String: CGFloat] = [:]
}

@MainActor
private final class DesktopDropZoneOverlayHost: ObservableObject {
    // Hosts reference for isolated drop zone overlay updates
}

struct ObsidianDesktopView: View {
    @ObservedObject var desktopStore: ObsidianDesktopStore
    @ObservedObject var themeStore: ShermanStThemeStore
    @ObservedObject var layoutStore: WorkspaceLayoutStore
    let telemetryModel: ExecutionTelemetryModel
    let screenPreviewModel: LiveScreenPreviewModel
    let liveTerminalModel: LiveTerminalSessionModel
    let hudController: SupervisionHUDController
    let miniHUDController: MiniSupervisionHUDController
    let connectionManager: ControlPlaneConnectionManager
    let floatingController: FloatingViewportWindowController
    let virtualDisplayManager: VirtualDisplayManager
    #if arch(arm64)
    let agentVMManager: AgentVMManager
    #endif
    let approvalCenterModel: LocalApprovalCenterModel
    let activityLog: LocalActivityLog
    let grantInventoryModel: SensitiveGrantInventoryModel
    let mountedVolumeBrowserModel: MountedVolumeBrowserModel?
    let projectWorkspaceManager: ProjectWorkspaceManager
    let taskCompletionMonitor: TaskCompletionMonitor
    let benchStore: PromptTestBenchStore
    let readinessModel: StartupReadinessModel
    let backdropStore: BackdropStudioStore = .shared
    var sshConnectionManager: SSHGuestConnectionManager? = nil
    let policyStore: SupervisedGUIPolicyStore
    let selectedMode: ExecutionTargetMode
    let screenRecordingGranted: Bool
    let accessibilityGranted: Bool
    let onSwitchMode: (ExecutionTargetMode) -> Void
    let onToggleTakeover: () -> Void
    let onRunSlashCommand: (String) -> Void
    let onOpenReadinessChecklist: () -> Void
    let connectionPopoverBuilder: () -> AnyView

    @StateObject private var spatialInteraction = SpatialNodeInteractionModel()
    @StateObject private var windowInteraction = DesktopWindowInteractionModel()
    @StateObject private var embeddedSettingsState = SettingsContentState()
    @ObservedObject private var menuController = ObsidianMenuOverlayController.shared
    @StateObject private var menuAnchors = MenuBarAnchorStore()

    var body: some View {
        GeometryReader { rootGeo in
            ZStack(alignment: .topLeading) {
                VStack(spacing: 0) {
                    ObsidianMenuBarView(
                        desktopStore: desktopStore,
                        layoutStore: layoutStore,
                        menuController: menuController,
                        connectionManager: connectionManager,
                        hudController: hudController,
                        miniHUDController: miniHUDController,
                        projectWorkspaceManager: projectWorkspaceManager,
                        approvalCenterModel: approvalCenterModel,
                        selectedMode: selectedMode,
                        onSwitchMode: onSwitchMode,
                        onOpenReadinessChecklist: onOpenReadinessChecklist,
                        connectionPopoverBuilder: connectionPopoverBuilder,
                        sshConnectionManager: sshConnectionManager,
                        agentVMManager: agentVMManager
                    )
                    .zIndex(15_000)

                    DesktopPendingApprovalBanner(
                        approvalCenterModel: approvalCenterModel,
                        desktopStore: desktopStore
                    )

                    DesktopTaskCompletionBanner(
                        taskCompletionMonitor: taskCompletionMonitor,
                        projectWorkspaceManager: projectWorkspaceManager,
                        desktopStore: desktopStore
                    )

                    // Desktop Surface Canvas + Floating Windows + Dock + Overlays
                    GeometryReader { desktopGeo in
                        let desktopSize = desktopGeo.size
                        ZStack(alignment: .topLeading) {
                            InteractiveDesktopBackgroundView(store: backdropStore)
                                .frame(width: desktopSize.width, height: desktopSize.height)

                            // Passive telemetry bridge so CPU/MCP updates modulate backdrop without redrawing desktop
                            BackdropTelemetryObserverBridge(
                                telemetryModel: telemetryModel,
                                store: backdropStore
                            )

                            // Transparent hit surface for right-click Obsidian desktop context menu
                            Color.clear
                                .frame(width: desktopSize.width, height: desktopSize.height)
                                .contentShape(Rectangle())
                                .obsidianContextMenu(
                                    controller: menuController,
                                    title: "Sherman OS Desktop"
                                ) {
                                    desktopContextMenuItems
                                }

                            DesktopDropZonePreviewOverlay(interactionModel: windowInteraction)

                            // Open Visible Sherman App Windows (stable identity order; zIndex handles stacking without reordering ForEach)
                            ForEach(desktopStore.windows.filter { !$0.isMinimized }, id: \.id) { instance in
                                ObsidianDesktopWindowView(
                                    window: instance,
                                    isFocused: desktopStore.focusedWindowID == instance.id,
                                    desktopBounds: desktopSize,
                                    interactionModel: windowInteraction,
                                    menuController: menuController,
                                    onFocus: {
                                        menuController.dismissAll()
                                        desktopStore.focusWindow(id: instance.id)
                                    },
                                    onCommitFrame: { committed in
                                        desktopStore.commitFrame(committed, for: instance.id)
                                    },
                                    onClose: { desktopStore.closeWindow(id: instance.id) },
                                    onMinimize: { desktopStore.minimizeWindow(id: instance.id) },
                                    onToggleZoom: { desktopStore.toggleZoomWindow(id: instance.id, desktopBounds: desktopSize) },
                                    onToggleShade: { desktopStore.toggleShadeWindow(id: instance.id) },
                                    onToggleLock: { desktopStore.toggleLockWindow(id: instance.id) },
                                    onSetOpacity: { desktopStore.setWindowOpacity($0, for: instance.id) },
                                    onTileLeft: { desktopStore.tileWindow(id: instance.id, edge: .left, desktopBounds: desktopSize) },
                                    onTileRight: { desktopStore.tileWindow(id: instance.id, edge: .right, desktopBounds: desktopSize) },
                                    onCenter: { desktopStore.centerWindow(id: instance.id, desktopBounds: desktopSize) }
                                ) {
                                    windowBodyContent(for: instance)
                                }
                            }

                            // Bottom Obsidian Dock
                            VStack {
                                Spacer()
                                ObsidianDockView(
                                    desktopStore: desktopStore,
                                    menuController: menuController,
                                    telemetryModel: telemetryModel,
                                    activityLog: activityLog,
                                    approvalCenterModel: approvalCenterModel
                                )
                                .padding(.bottom, 10)
                            }
                            .frame(width: desktopSize.width, height: desktopSize.height)
                            .zIndex(10_000)

                            if desktopStore.isMissionControlOpen {
                                MissionControlOverlayView(
                                    desktopStore: desktopStore,
                                    telemetryModel: telemetryModel,
                                    liveTerminalModel: liveTerminalModel,
                                    approvalCenterModel: approvalCenterModel
                                )
                                .frame(width: desktopSize.width, height: desktopSize.height)
                                .zIndex(20_000)
                            }

                            if desktopStore.isSpotlightOpen {
                                ShermanSpotlightView(
                                    desktopStore: desktopStore,
                                    projectWorkspaceManager: projectWorkspaceManager,
                                    onSelectResult: { handleSpotlightResult($0) }
                                )
                                .frame(width: desktopSize.width, height: desktopSize.height)
                                .zIndex(21_000)
                            }
                        }
                        .frame(width: desktopSize.width, height: desktopSize.height)
                        .coordinateSpace(name: "obsidianDesktopCanvas")
                        .background(
                            DesktopPointerAndFocusMonitorBridge(
                                desktopStore: desktopStore,
                                backdropStore: backdropStore,
                                menuController: menuController,
                                sshConnectionManager: sshConnectionManager,
                                agentVMManager: {
                                    #if arch(arm64)
                                    return agentVMManager
                                    #else
                                    return nil
                                    #endif
                                }()
                            )
                        )
                        .onAppear {
                            desktopStore.desktopBounds = desktopSize
                        }
                        .onChange(of: desktopSize) { _, newSize in
                            desktopStore.desktopBounds = newSize
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()
                }
                .background(ObsidianDesktopHostProbeView(controller: menuController))

                // Top Menu Bar Obsidian Dropdown Overlay
                if let activeBarID = menuController.openMenuBarDropdownID {
                    let barMenuItems = ObsidianMenuBarView(
                        desktopStore: desktopStore,
                        layoutStore: layoutStore,
                        menuController: menuController,
                        connectionManager: connectionManager,
                        hudController: hudController,
                        miniHUDController: miniHUDController,
                        projectWorkspaceManager: projectWorkspaceManager,
                        approvalCenterModel: approvalCenterModel,
                        selectedMode: selectedMode,
                        onSwitchMode: onSwitchMode,
                        onOpenReadinessChecklist: onOpenReadinessChecklist,
                        connectionPopoverBuilder: connectionPopoverBuilder,
                        sshConnectionManager: sshConnectionManager,
                        agentVMManager: agentVMManager
                    ).dropdownItems(for: activeBarID)

                    if !barMenuItems.isEmpty {
                        Color.black.opacity(0.001)
                            .frame(width: rootGeo.size.width, height: rootGeo.size.height)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                menuController.dismissAll()
                            }
                            .zIndex(25_000)

                        let anchorX = max(8, min(rootGeo.size.width - 250, menuAnchors.anchors[activeBarID] ?? 12))
                        ObsidianMenuPanelView(
                            title: nil,
                            items: barMenuItems,
                            minWidth: 230,
                            onDismiss: { menuController.dismissAll() }
                        )
                        .offset(x: anchorX, y: 31)
                        .zIndex(25_010)
                    }
                }

                // Obsidian Right-Click Context Menu Overlay
                ObsidianContextMenuOverlay(
                    controller: menuController,
                    containerSize: rootGeo.size
                )
            }
            .coordinateSpace(name: "obsidianDesktopRoot")
            .onPreferenceChange(ObsidianMenuBarAnchorKey.self) { updated in
                if !updated.isEmpty {
                    menuAnchors.anchors.merge(updated, uniquingKeysWith: { $1 })
                }
            }
        }
        .preferredColorScheme(ShermanStThemeStore.shared.preferredColorScheme)
        .onChange(of: desktopStore.requestedSettingsSection) { _, newSection in
            embeddedSettingsState.selectedSection = newSection
        }
        .onAppear {
            AssistantSessionModel.shared.configureProjectNamesProvider {
                projectWorkspaceManager.projects.map(\.name)
            }
            AssistantSessionModel.shared.syncActiveProjectContext(
                projectName: projectWorkspaceManager.activeProject.name,
                runName: projectWorkspaceManager.activeRun?.title
            )
        }
        .onReceive(NotificationCenter.default.publisher(for: AssistantSessionModel.navigateNotification)) { note in
            guard let raw = note.userInfo?["targetRaw"] as? String,
                  let target = AssistantNavigationTarget(rawValue: raw) else {
                return
            }
            if target == .hud {
                miniHUDController.toggleFromHotkey()
            } else {
                desktopStore.navigate(to: target)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: AssistantSessionModel.executeActionsNotification)) { note in
            guard let steps = note.userInfo?["steps"] as? [AssistantParsedActionStep] else {
                return
            }
            for step in steps {
                switch step.command {
                case .setScope(let connRaw, let targetRaw), .connect(let connRaw, let targetRaw):
                    if let conn = ConnectionID.parse(connRaw), let tgt = TargetID.parse(targetRaw) {
                        ProfileScopeUIState.shared.focus(scopeID: ProfileScopeID(connectionID: conn, targetID: tgt))
                    }
                case .reconnect:
                    if let ssh = sshConnectionManager, let profile = ssh.selectedProfile {
                        Task { await ssh.connect(profile: profile, focusInUI: false) }
                    }
                case .disconnect:
                    if let ssh = sshConnectionManager {
                        Task { await ssh.disconnect(targetID: ssh.selectedProfile?.id) }
                    }
                case .setTargetMode(let mode):
                    if let execMode = ExecutionTargetMode(rawValue: mode.executionTargetModeRaw) {
                        SupervisedGUIPolicyStore.shared.executionTargetMode = execMode
                    }
                case .createProject(let name):
                    if let created = projectWorkspaceManager.createProject(name: name) {
                        projectWorkspaceManager.selectProject(id: created.id)
                    }
                case .useProject(let name):
                    let needle = name.lowercased()
                    if let match = projectWorkspaceManager.projects.first(where: {
                        $0.name.lowercased() == needle || $0.slug.lowercased() == needle
                    }) {
                        projectWorkspaceManager.selectProject(id: match.id)
                    } else if let match = projectWorkspaceManager.projects.first(where: {
                        $0.name.lowercased().contains(needle)
                    }) {
                        projectWorkspaceManager.selectProject(id: match.id)
                    }
                case .startRun(let optionalName):
                    _ = projectWorkspaceManager.startNewRun(title: optionalName)
                case .exportRun:
                    desktopStore.navigate(to: .projects)
                case .setLayout(let presetKey):
                    let map: [String: ObsidianDesktopLayoutPreset] = [
                        "sherman-default": .shermanDefault,
                        "gui-supervision": .guiSupervision,
                        "assistant-focus": .assistantFocus,
                        "remote-ops": .remoteOps,
                        "all-in-one": .allInOneCommand,
                        "coding": .coding,
                        "security-audit": .securityAudit,
                        "run-review": .runReview
                    ]
                    if let preset = map[presetKey] {
                        desktopStore.applyPreset(preset)
                    }
                case .setWorkspaceMode(let modeKey):
                    layoutStore.canvasMode = (modeKey == "split") ? .classicSplit : .obsidianDesktop
                case .setOpacity(let percent):
                    if let pct = percent {
                        if let focusedID = desktopStore.focusedWindowID {
                            desktopStore.setWindowOpacity(Double(pct) / 100.0, for: focusedID)
                        }
                    } else {
                        desktopStore.resetAllWindowOpacities()
                    }
                case .resetTarget(let target):
                    if target == "opacity" {
                        desktopStore.resetAllWindowOpacities()
                    } else if target == "layout" {
                        desktopStore.resetDefaultLayout()
                    }
                case .emergencyStop:
                    hudController.triggerEmergencyKillSwitch()
                case .configureShell, .configureGUI, .setAtmosphere, .setAppearanceMode, .clearContext, .showStatus, .showHelp:
                    break
                }
            }
            AssistantSessionModel.shared.syncActiveProjectContext(
                projectName: projectWorkspaceManager.activeProject.name,
                runName: projectWorkspaceManager.activeRun?.title
            )
        }
        .onChange(of: desktopStore.isAboutPresented) { _, presented in
            if presented {
                ObsidianFloatingWindowRegistry.shared.present(
                    id: "about-shermanst",
                    title: "About Sherman St",
                    subtitle: "OBSIDIAN OS",
                    symbolName: "shield.lefthalf.filled",
                    accentColor: ObsidianPalette.cyan,
                    defaultSize: CGSize(width: 540, height: 460),
                    minSize: CGSize(width: 460, height: 380),
                    onDidClose: {
                        if desktopStore.isAboutPresented {
                            desktopStore.isAboutPresented = false
                        }
                    }
                ) { closeFn in
                    aboutShermanStContent(onClose: closeFn)
                }
            } else {
                ObsidianFloatingWindowRegistry.shared.close(id: "about-shermanst")
            }
        }
    }

    // MARK: - Window Bodies

    @ViewBuilder
    private func windowBodyContent(for instance: DesktopWindowInstance) -> some View {
        switch instance.appKind {
        case .executionMatrix:
            LiveExecutionMatrixContentView(
                telemetryModel: telemetryModel,
                screenPreviewModel: screenPreviewModel,
                projectWorkspaceManager: projectWorkspaceManager,
                interactionModel: spatialInteraction,
                onRunSlashCommand: onRunSlashCommand
            )

        case .liveScreenFeed:
            #if arch(arm64)
            LiveScreenFeedContentView(
                selectedMode: selectedMode,
                virtualDisplayManager: virtualDisplayManager,
                agentVMManager: agentVMManager,
                sshConnectionManager: sshConnectionManager,
                screenPreviewModel: screenPreviewModel,
                floatingController: floatingController,
                projectWorkspaceManager: projectWorkspaceManager,
                telemetryModel: telemetryModel,
                showReplayDeck: false,
                onToggleTakeover: onToggleTakeover,
                onOpenSettingsSection: { desktopStore.openSettings(section: $0) },
                onOpenSSHStudio: { desktopStore.openStudio(tab: .remoteSSH) }
            )
            #else
            LiveScreenFeedContentView(
                selectedMode: selectedMode,
                virtualDisplayManager: virtualDisplayManager,
                sshConnectionManager: sshConnectionManager,
                screenPreviewModel: screenPreviewModel,
                floatingController: floatingController,
                projectWorkspaceManager: projectWorkspaceManager,
                telemetryModel: telemetryModel,
                showReplayDeck: false,
                onToggleTakeover: onToggleTakeover,
                onOpenSettingsSection: { desktopStore.openSettings(section: $0) },
                onOpenSSHStudio: { desktopStore.openStudio(tab: .remoteSSH) }
            )
            #endif

        case .structuredTerminal:
            VStack(spacing: 0) {
                DesktopSupervisedTerminalStrip(hudController: hudController)
                Divider().overlay(ObsidianPalette.teal.opacity(0.18))
                LiveTerminalPaneView(
                    liveTerminal: liveTerminalModel,
                    themeStore: themeStore,
                    isCompact: false,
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
            }
            .background(ObsidianPalette.terminalBg)

        case .governanceTelemetry:
            #if arch(arm64)
            GovernanceTelemetryAppView(
                hudController: hudController,
                policyStore: policyStore,
                telemetryModel: telemetryModel,
                screenRecordingGranted: screenRecordingGranted,
                accessibilityGranted: accessibilityGranted,
                agentVMManager: agentVMManager,
                virtualDisplayManager: virtualDisplayManager,
                connectionManager: connectionManager,
                activityLog: activityLog,
                sshConnectionManager: sshConnectionManager,
                projectWorkspaceManager: projectWorkspaceManager,
                onOpenReadinessChecklist: onOpenReadinessChecklist,
                onSwitchMode: onSwitchMode
            )
            #else
            GovernanceTelemetryAppView(
                hudController: hudController,
                policyStore: policyStore,
                telemetryModel: telemetryModel,
                screenRecordingGranted: screenRecordingGranted,
                accessibilityGranted: accessibilityGranted,
                virtualDisplayManager: virtualDisplayManager,
                connectionManager: connectionManager,
                activityLog: activityLog,
                sshConnectionManager: sshConnectionManager,
                projectWorkspaceManager: projectWorkspaceManager,
                onOpenReadinessChecklist: onOpenReadinessChecklist,
                onSwitchMode: onSwitchMode
            )
            #endif

        case .activityLog:
            ActivityView(activityLog: activityLog, liveTerminal: liveTerminalModel)
                .background(ObsidianPalette.terminalBg)

        case .approvals:
            ApprovalCenterView(model: approvalCenterModel)
                .background(ObsidianPalette.terminalBg)

        case .accessControl:
            if let mountedVolumeBrowserModel {
                AccessView(
                    mountedVolumeBrowserModel: mountedVolumeBrowserModel,
                    grantInventoryModel: grantInventoryModel,
                    projectWorkspaceManager: projectWorkspaceManager
                )
            } else {
                SensitiveGrantInventoryView(model: grantInventoryModel)
            }

        case .projectsAndFiles:
            #if arch(arm64)
            ProjectsAndFilesModuleView(
                workspaceManager: projectWorkspaceManager,
                themeStore: themeStore,
                selectedMode: selectedMode,
                agentVMManager: agentVMManager,
                sshConnectionManager: sshConnectionManager,
                onOpenRunReviewPair: { proj, run in
                    desktopStore.openRunReviewPair(project: proj, run: run)
                },
                onOpenRunReplay: { proj, run in
                    desktopStore.openRunReplay(project: proj, run: run)
                },
                onOpenRunInspector: { proj, run in
                    desktopStore.openRunInspector(project: proj, run: run)
                },
                onOpenArtifactPreview: { relPath, title in
                    _ = desktopStore.openArtifactPreview(relativePath: relPath, title: title)
                }
            )
            #else
            ProjectsAndFilesModuleView(
                workspaceManager: projectWorkspaceManager,
                themeStore: themeStore,
                selectedMode: selectedMode,
                sshConnectionManager: sshConnectionManager,
                onOpenRunReviewPair: { proj, run in
                    desktopStore.openRunReviewPair(project: proj, run: run)
                },
                onOpenRunReplay: { proj, run in
                    desktopStore.openRunReplay(project: proj, run: run)
                },
                onOpenRunInspector: { proj, run in
                    desktopStore.openRunInspector(project: proj, run: run)
                },
                onOpenArtifactPreview: { relPath, title in
                    _ = desktopStore.openArtifactPreview(relativePath: relPath, title: title)
                }
            )
            #endif

        case .vmAndDisplayStudio:
            #if arch(arm64)
            VMAndDisplayStudioView(
                virtualDisplayManager: virtualDisplayManager,
                agentVMManager: agentVMManager,
                hudController: hudController,
                sshConnectionManager: sshConnectionManager,
                desktopStore: desktopStore,
                selectedMode: selectedMode,
                onSwitchMode: onSwitchMode,
                onOpenSettings: { desktopStore.openSettings(section: $0) },
                onOpenLiveScreenFeed: { _ = desktopStore.openOrFocusApp(.liveScreenFeed) }
            )
            #else
            VMAndDisplayStudioView(
                virtualDisplayManager: virtualDisplayManager,
                hudController: hudController,
                sshConnectionManager: sshConnectionManager,
                desktopStore: desktopStore,
                selectedMode: selectedMode,
                onSwitchMode: onSwitchMode,
                onOpenSettings: { desktopStore.openSettings(section: $0) },
                onOpenLiveScreenFeed: { _ = desktopStore.openOrFocusApp(.liveScreenFeed) }
            )
            #endif

        case .securityMonitor:
            SecurityMonitorAppView(
                telemetryModel: telemetryModel,
                activityLog: activityLog,
                hudController: hudController,
                approvalCenterModel: approvalCenterModel,
                onOpenApprovals: { _ = desktopStore.openOrFocusApp(.approvals) },
                onOpenAccessControl: { _ = desktopStore.openOrFocusApp(.accessControl) }
            )

        case .promptTestBench:
            PromptTestBenchAppView(
                benchStore: benchStore,
                workspaceManager: projectWorkspaceManager,
                onOpenRunInspector: { runRef in
                    let proj = projectWorkspaceManager.projects.first(where: { $0.slug == runRef.projectSlug }) ?? projectWorkspaceManager.activeProject
                    let fakeRun = ShermanRun(
                        id: runRef.runID,
                        folderName: runRef.runFolderName,
                        projectID: proj.id,
                        title: runRef.runTitle,
                        mode: selectedMode
                    )
                    _ = desktopStore.openRunInspector(project: proj, run: fakeRun)
                }
            )

        case .quickSettings:
            SpatialQuickSettingsModuleView(
                themeStore: themeStore,
                policyStore: policyStore,
                floatingController: floatingController,
                projectWorkspaceManager: projectWorkspaceManager,
                taskCompletionMonitor: taskCompletionMonitor,
                selectedMode: selectedMode,
                onSwitchMode: onSwitchMode,
                onOpenFullSettings: { desktopStore.openSettings(section: .desktopAppearance) }
            )

        case .atmosphere:
            AtmosphereAppView(store: backdropStore)

        case .documentationHub:
            DocumentationHubView(
                docStore: DocumentationStore.shared,
                themeStore: themeStore,
                onOpenSetupGuide: {
                    NotificationCenter.default.post(name: SpatialCommandNotifications.openQuickSetupGuide, object: nil)
                },
                onOpenSettingsSection: { section in
                    desktopStore.openSettings(section: section)
                },
                onOpenStudio: {
                    _ = desktopStore.openOrFocusApp(.vmAndDisplayStudio)
                }
            )

        case .assistant:
            AssistantChatView(
                session: AssistantSessionModel.shared,
                coordinator: SettingsBundleCoordinator.shared,
                themeStore: themeStore,
                preferencesStore: AssistantPreferencesStore.shared,
                mode: .fullWindow
            )

        case .settings:
            #if arch(arm64)
            SettingsAppContentView(
                contentState: embeddedSettingsState,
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
                sshConnectionManager: sshConnectionManager
            )
            #else
            SettingsAppContentView(
                contentState: embeddedSettingsState,
                themeStore: themeStore,
                layoutStore: layoutStore,
                desktopStore: desktopStore,
                backdropStore: backdropStore,
                connectionManager: connectionManager,
                floatingController: floatingController,
                projectWorkspaceManager: projectWorkspaceManager,
                taskCompletionMonitor: taskCompletionMonitor,
                hudController: hudController,
                sshConnectionManager: sshConnectionManager
            )
            #endif

        case .runReplay:
            RunReplayAppView(
                initialRunRef: instance.runRef,
                workspaceManager: projectWorkspaceManager,
                onOpenRunInspector: { ref in
                    let proj = projectWorkspaceManager.projects.first(where: { $0.slug == ref.projectSlug }) ?? projectWorkspaceManager.activeProject
                    let run = ShermanRun(id: ref.runID, folderName: ref.runFolderName, projectID: proj.id, title: ref.runTitle, mode: selectedMode)
                    _ = desktopStore.openRunInspector(project: proj, run: run)
                },
                onOpenArtifactPreview: { rel, title in
                    _ = desktopStore.openArtifactPreview(relativePath: rel, title: title)
                },
                onOpenProjectsAndFiles: {
                    _ = desktopStore.openOrFocusApp(.projectsAndFiles)
                }
            )
            .id(instance.id)

        case .runInspector:
            RunInspectorAppView(
                initialRunRef: instance.runRef,
                workspaceManager: projectWorkspaceManager,
                onOpenRunReplay: { ref in
                    let proj = projectWorkspaceManager.projects.first(where: { $0.slug == ref.projectSlug }) ?? projectWorkspaceManager.activeProject
                    let run = ShermanRun(id: ref.runID, folderName: ref.runFolderName, projectID: proj.id, title: ref.runTitle, mode: selectedMode)
                    _ = desktopStore.openRunReplay(project: proj, run: run)
                },
                onOpenArtifactPreview: { rel, title in
                    _ = desktopStore.openArtifactPreview(relativePath: rel, title: title)
                },
                onOpenProjectsAndFiles: {
                    _ = desktopStore.openOrFocusApp(.projectsAndFiles)
                }
            )
            .id(instance.id)

        case .artifactPreview:
            if let rel = instance.artifactRelativePath {
                ArtifactPreviewAppView(relativePath: rel, workspaceManager: projectWorkspaceManager)
                    .id(instance.id)
            } else {
                Text("No file attached to Preview window.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    // MARK: - Desktop Context Menu, Spotlight Dispatch & About Sheet

    private var desktopContextMenuItems: [ObsidianContextMenuItem] {
        var items: [ObsidianContextMenuItem] = [
            .action(id: "desk.atmosphere", title: "Open Atmosphere…", symbol: "sparkles", tint: ObsidianPalette.cyan) {
                _ = desktopStore.openOrFocusApp(.atmosphere)
            },
            .action(id: "desk.pulse", title: "Emit Backdrop Pulse", symbol: "waveform.path.ecg", tint: ObsidianPalette.teal) {
                backdropStore.emitCenterPulse()
            },
            .divider(id: "desk.div1"),
            .action(id: "desk.spotlight", title: "Open Spotlight", shortcut: "⌘K", symbol: "magnifyingglass") {
                desktopStore.isSpotlightOpen = true
            },
            .action(id: "desk.mc", title: "Mission Control", shortcut: "⌘⇧E", symbol: "square.grid.3x2") {
                desktopStore.isMissionControlOpen = true
            },
            .action(id: "desk.cascade", title: "Cascade Windows", symbol: "rectangle.stack", isDisabled: desktopStore.openVisibleWindows.isEmpty) {
                desktopStore.cascadeWindows()
            },
            .divider(id: "desk.div2"),
            .section(id: "desk.secPreset", title: "Apply Layout Preset")
        ]
        for preset in ObsidianDesktopLayoutPreset.allCases {
            items.append(
                .action(
                    id: "desk.preset.\(preset.rawValue)",
                    title: preset.displayName,
                    symbol: preset.symbolName,
                    isChecked: desktopStore.activePresetID == preset.rawValue
                ) {
                    desktopStore.applyPreset(preset)
                }
            )
        }
        items.append(.divider(id: "desk.div3"))
        items.append(.action(id: "desk.closeAll", title: "Close All Windows", symbol: "xmark.square", isDestructive: true, isDisabled: desktopStore.windows.isEmpty) {
            desktopStore.closeAllWindows()
        })
        items.append(.action(id: "desk.settings", title: "Desktop & Appearance Settings…", symbol: "gearshape.fill") {
            desktopStore.openSettings(section: .desktopAppearance)
        })
        return items
    }

    private func handleSpotlightResult(_ result: SpotlightSearchResult) {
        switch result.payload {
        case .app(let kind):
            _ = desktopStore.openOrFocusApp(kind)
        case .run(let ref):
            let proj = projectWorkspaceManager.projects.first(where: { $0.slug == ref.projectSlug }) ?? projectWorkspaceManager.activeProject
            let run = ShermanRun(id: ref.runID, folderName: ref.runFolderName, projectID: proj.id, title: ref.runTitle, mode: selectedMode)
            desktopStore.openRunReviewPair(project: proj, run: run)
        case .artifact(let relativePath, let title):
            _ = desktopStore.openArtifactPreview(relativePath: relativePath, title: title)
        case .doc(let fileName, let sectionHeading, _):
            DocumentationStore.shared.openGuide(fileName: fileName, sectionHeading: sectionHeading, presentHub: true)
        case .executionMode(let mode):
            onSwitchMode(mode)
        case .preset(let preset):
            desktopStore.applyPreset(preset)
        case .quickAction(let action):
            switch action {
            case .toggleGUISession:
                if hudController.activeSession != nil { hudController.stopSession() } else { _ = desktopStore.openOrFocusApp(.governanceTelemetry) }
            case .toggleTerminalSession:
                if hudController.activeTerminalSession != nil { hudController.stopTerminalSession() } else { hudController.startLocalTerminalSession() }
            case .toggleMiniHUD:
                miniHUDController.toggleFromHotkey()
            case .toggleMissionControl:
                desktopStore.isMissionControlOpen.toggle()
            case .openQuickSetupGuide:
                NotificationCenter.default.post(name: SpatialCommandNotifications.openQuickSetupGuide, object: nil)
            case .openDocumentationHub:
                NotificationCenter.default.post(name: SpatialCommandNotifications.openDocumentationHub, object: nil)
            case .openReadinessChecklist:
                onOpenReadinessChecklist()
            case .triggerKillSwitch:
                hudController.triggerEmergencyKillSwitch()
            }
        }
    }

    private func aboutShermanStContent(onClose: @escaping () -> Void) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 12) {
                    TintedIconBadge(systemName: "shield.lefthalf.filled", color: ObsidianPalette.cyan, size: 46)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Sherman St · Obsidian OS")
                            .font(.title3.weight(.bold))
                        Text("Native macOS 14.0+ arm64 Security-First AI Control Plane")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Divider().overlay(ObsidianPalette.cyan.opacity(0.22))

                VStack(alignment: .leading, spacing: 9) {
                    aboutFeatureRow(
                        symbol: "point.3.connected.trianglepath.dotted",
                        tint: ObsidianPalette.cyan,
                        title: "Tri-Transport MCP & AI Connections Hub",
                        detail: "Local Unix Stdio (`--local-mode`), loopback HTTP/SSE with DNS-rebinding protection & Bearer auth, and OpenAI Secure MCP Tunnel."
                    )
                    aboutFeatureRow(
                        symbol: "book.pages.fill",
                        tint: ObsidianPalette.emerald,
                        title: "Minimal 4-Step Onboarding & Searchable Docs Hub",
                        detail: "Single-source Markdown user guides bundled inside Sherman St with ranked search and contextual `?` deep links."
                    )
                    aboutFeatureRow(
                        symbol: "display.2",
                        tint: ObsidianPalette.teal,
                        title: "Three-Tier Execution Spectrum",
                        detail: "Local Mac, Host Virtual Extended Display (`CGVirtualDisplay` + sub-6ms snap-back), and Multi-VM Apple Silicon `Virtualization.framework` Studio (macOS + ARM64 Linux with native QCOW2 conversion over `AF_VSOCK`)."
                    )
                    aboutFeatureRow(
                        symbol: "checkmark.shield.fill",
                        tint: ObsidianPalette.amber,
                        title: "Hardened Containment & Audit Lifecycle",
                        detail: "Descriptor-pinned `O_NOFOLLOW` roots, linearizable `CanonicalCommitAuthority`, Anti-Self-Approval, Managed Projects & Runs lifecycle, and interactive Atmosphere desktop."
                    )
                }

                HStack {
                    Spacer()
                    ObsidianActionButton(title: "Done", tint: ObsidianPalette.cyan, filled: true) {
                        desktopStore.isAboutPresented = false
                        onClose()
                    }
                }
            }
            .padding(24)
        }
        .background(ObsidianPalette.canvas)
        .preferredColorScheme(ShermanStThemeStore.shared.preferredColorScheme)
    }

    private func aboutFeatureRow(symbol: String, tint: Color, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 24, height: 24)
                .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.caption.weight(.semibold))
                Text(detail)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

// MARK: - Isolated Sub-Observers (Zero Root Desktop Re-renders)

private struct DesktopDropZonePreviewOverlay: View {
    @ObservedObject var interactionModel: DesktopWindowInteractionModel

    var body: some View {
        if let zone = interactionModel.liveDropZonePreview?.frame {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(ObsidianPalette.cyan.opacity(0.14))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(ObsidianPalette.cyan.opacity(0.75), lineWidth: 2)
                )
                .frame(width: zone.width, height: zone.height)
                .offset(x: zone.x, y: zone.y)
                .allowsHitTesting(false)
                .zIndex(9_000)
        }
    }
}

private struct DesktopPendingApprovalBanner: View {
    let approvalCenterModel: LocalApprovalCenterModel
    let desktopStore: ObsidianDesktopStore

    var body: some View {
        if !approvalCenterModel.pendingChallenges.isEmpty {
            HStack(spacing: 10) {
                Image(systemName: "hand.raised.fill")
                    .foregroundStyle(ObsidianPalette.amber)
                Text("\(approvalCenterModel.pendingChallenges.count) pending approval request(s) waiting for local review.")
                    .font(.caption.weight(.semibold))
                Spacer()
                ObsidianActionButton(title: "Open Approvals App", symbol: "checkmark.shield", tint: ObsidianPalette.amber, filled: true, compact: true) {
                    _ = desktopStore.openOrFocusApp(.approvals)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 5)
            .background(ObsidianPalette.amber.opacity(0.14))
            .overlay(alignment: .bottom) { Divider().overlay(ObsidianPalette.amber.opacity(0.32)) }
        }
    }
}

private struct DesktopTaskCompletionBanner: View {
    @ObservedObject var taskCompletionMonitor: TaskCompletionMonitor
    let projectWorkspaceManager: ProjectWorkspaceManager
    let desktopStore: ObsidianDesktopStore

    var body: some View {
        if let completion = taskCompletionMonitor.activeCompletionBanner {
            HStack(spacing: 10) {
                Image(systemName: "checkmark.seal.fill")
                    .foregroundStyle(ObsidianPalette.emerald)
                Text("AI Task Finished · \(completion.projectName) / \(completion.runTitle) — \(completion.stepCount) steps in \(completion.formattedDuration)")
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                Spacer()
                ObsidianActionButton(title: "Inspect Run", symbol: "play.rectangle", tint: ObsidianPalette.emerald, filled: true, compact: true) {
                    if let run = projectWorkspaceManager.runsForActiveProject.first(where: { $0.title == completion.runTitle })
                        ?? projectWorkspaceManager.selectedRun
                        ?? projectWorkspaceManager.activeRun {
                        desktopStore.openRunReviewPair(project: projectWorkspaceManager.activeProject, run: run)
                    } else {
                        _ = desktopStore.openOrFocusApp(.projectsAndFiles)
                    }
                    taskCompletionMonitor.dismissBanner()
                }
                ObsidianActionButton(title: "Dismiss", tint: .secondary, compact: true) {
                    taskCompletionMonitor.dismissBanner()
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 5)
            .background(ObsidianPalette.emerald.opacity(0.14))
            .overlay(alignment: .bottom) { Divider().overlay(ObsidianPalette.emerald.opacity(0.32)) }
        }
    }
}

struct DesktopSupervisedTerminalStrip: View {
    @ObservedObject var hudController: SupervisionHUDController

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(hudController.activeTerminalSession != nil ? (hudController.isTerminalPaused ? ObsidianPalette.amber : ObsidianPalette.emerald) : .secondary)
                .frame(width: 6, height: 6)
            if let termSession = hudController.activeTerminalSession {
                let budget = termSession.commandBudget.map { " · \(termSession.commandCount)/\($0) cmds" } ?? " · \(termSession.commandCount) cmds"
                Text("Supervised Terminal Session: \(hudController.isTerminalPaused ? "Paused" : "Live") · \(hudController.terminalRemainingTimeText)\(budget)")
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                Spacer()
                ObsidianActionButton(
                    title: hudController.isTerminalPaused ? "Resume" : "Pause",
                    tint: ObsidianPalette.amber,
                    compact: true
                ) {
                    if hudController.isTerminalPaused { hudController.resumeTerminalSession() } else { hudController.pauseTerminalSession() }
                }
                ObsidianActionButton(title: "Stop", tint: ObsidianPalette.crimson, compact: true) {
                    hudController.stopTerminalSession()
                }
            } else {
                Text("Per-command terminal approval mode (start a session for frictionless commands)")
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                Spacer()
                ObsidianActionButton(title: "Start Session", symbol: "play.fill", tint: ObsidianPalette.teal, compact: true) {
                    hudController.startLocalTerminalSession()
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(ObsidianPalette.subtleFill)
    }
}

// MARK: - Single Desktop-Level Event Monitor (Click-to-Focus + Backdrop Trail/Pulse + Shortcuts)

private struct DesktopPointerAndFocusMonitorBridge: NSViewRepresentable {
    let desktopStore: ObsidianDesktopStore
    let backdropStore: BackdropStudioStore
    let menuController: ObsidianMenuOverlayController
    let sshConnectionManager: SSHGuestConnectionManager?
    #if arch(arm64)
    let agentVMManager: AgentVMManager?
    #else
    let agentVMManager: AnyObject?
    #endif

    func makeCoordinator() -> Coordinator {
        Coordinator(
            desktopStore: desktopStore,
            backdropStore: backdropStore,
            menuController: menuController,
            sshConnectionManager: sshConnectionManager,
            agentVMManager: agentVMManager
        )
    }

    func makeNSView(context: Context) -> DesktopEventProbeNSView {
        let view = DesktopEventProbeNSView()
        context.coordinator.attach(to: view)
        return view
    }

    func updateNSView(_ nsView: DesktopEventProbeNSView, context: Context) {
        context.coordinator.sshConnectionManager = sshConnectionManager
        context.coordinator.agentVMManager = agentVMManager
        context.coordinator.attach(to: nsView)
    }

    static func dismantleNSView(_ nsView: DesktopEventProbeNSView, coordinator: Coordinator) {
        coordinator.detach()
    }

    @MainActor
    final class Coordinator {
        let desktopStore: ObsidianDesktopStore
        let backdropStore: BackdropStudioStore
        let menuController: ObsidianMenuOverlayController
        weak var sshConnectionManager: SSHGuestConnectionManager?
        #if arch(arm64)
        weak var agentVMManager: AgentVMManager?
        #else
        weak var agentVMManager: AnyObject?
        #endif

        private weak var hostView: DesktopEventProbeNSView?
        private var token: Any?

        #if arch(arm64)
        init(
            desktopStore: ObsidianDesktopStore,
            backdropStore: BackdropStudioStore,
            menuController: ObsidianMenuOverlayController,
            sshConnectionManager: SSHGuestConnectionManager?,
            agentVMManager: AgentVMManager?
        ) {
            self.desktopStore = desktopStore
            self.backdropStore = backdropStore
            self.menuController = menuController
            self.sshConnectionManager = sshConnectionManager
            self.agentVMManager = agentVMManager
        }
        #else
        init(
            desktopStore: ObsidianDesktopStore,
            backdropStore: BackdropStudioStore,
            menuController: ObsidianMenuOverlayController,
            sshConnectionManager: SSHGuestConnectionManager?,
            agentVMManager: AnyObject?
        ) {
            self.desktopStore = desktopStore
            self.backdropStore = backdropStore
            self.menuController = menuController
            self.sshConnectionManager = sshConnectionManager
            self.agentVMManager = agentVMManager
        }
        #endif

        func attach(to view: DesktopEventProbeNSView) {
            self.hostView = view
            guard token == nil else { return }
            token = NSEvent.addLocalMonitorForEvents(
                matching: [.mouseMoved, .leftMouseDown, .keyDown]
            ) { [weak self] event in
                guard let self else { return event }
                return self.handleEvent(event)
            }
        }

        func detach() {
            if let token {
                NSEvent.removeMonitor(token)
                self.token = nil
            }
        }

        private func handleEvent(_ event: NSEvent) -> NSEvent? {
            guard let hostView,
                  let window = hostView.window,
                  event.window === window else {
                return event
            }

            switch event.type {
            case .mouseMoved:
                if let point = convertToCanvasTopDown(event.locationInWindow, hostView: hostView) {
                    backdropStore.recordPointerMove(at: point)
                } else {
                    backdropStore.clearPointerHover()
                }
                return event

            case .leftMouseDown:
                if window.attachedSheet == nil,
                   !desktopStore.isSpotlightOpen,
                   !desktopStore.isMissionControlOpen,
                   !menuController.isAnyMenuOpen,
                   let point = convertToCanvasTopDown(event.locationInWindow, hostView: hostView) {
                    backdropStore.emitShockwave(at: point, strength: 1.0)
                    // Exclude only the centered Dock pill bounding box (never the full bottom width).
                    let estimatedDockWidth = min(
                        hostView.bounds.width * 0.88,
                        CGFloat(15 + max(0, desktopStore.dynamicDockWindows.count)) * 45.0 + 42.0
                    )
                    let dockMinX = (hostView.bounds.width - estimatedDockWidth) * 0.5
                    let dockMaxX = dockMinX + estimatedDockWidth
                    let inDockRect = (point.y >= hostView.bounds.height - 68.0) && (point.x >= dockMinX && point.x <= dockMaxX)
                    // Single desktop-level click-to-focus: reverse z-order hit-test, skipping redundant focus calls.
                    if !inDockRect,
                       let hit = desktopStore.openVisibleWindows.last(where: { win in
                           let h = win.isShaded ? DesktopSnapEngine.headerHeight : win.frame.height
                           let rect = CGRect(x: win.frame.x, y: win.frame.y, width: win.frame.width, height: h)
                           return rect.contains(point)
                       }) {
                        if desktopStore.focusedWindowID != hit.id {
                            desktopStore.focusWindow(id: hit.id)
                        }
                    }
                    // Dismiss stray blue system focus rectangles when clicking outside text editors or direct VM/SSH surfaces.
                    let hitNSView = window.contentView?.hitTest(event.locationInWindow)
                    let isTextInput = (hitNSView is NSTextView) || (hitNSView is NSTextField)
                    let isDirectControlHit = DirectControlFocusHelper.isDirectControlView(hitNSView)
                    if !isDirectControlHit {
                        sshConnectionManager?.isDirectControlKeyboardFocused = false
                        #if arch(arm64)
                        agentVMManager?.isDirectControlKeyboardFocused = false
                        #endif
                    }
                    if !isTextInput && !isDirectControlHit {
                        DispatchQueue.main.async { [weak window] in
                            guard let window else { return }
                            if !(window.firstResponder is NSTextView)
                                && !(window.firstResponder is NSTextField)
                                && !DirectControlFocusHelper.isDirectControlResponder(window.firstResponder) {
                                if window.firstResponder !== window {
                                    window.makeFirstResponder(nil)
                                }
                            }
                        }
                    }
                }
                return event

            case .keyDown:
                guard window.attachedSheet == nil else { return event }
                return handleKeyDown(event, window: window)

            default:
                return event
            }
        }

        private func convertToCanvasTopDown(_ locationInWindow: NSPoint, hostView: NSView) -> CGPoint? {
            let local = hostView.convert(locationInWindow, from: nil)
            let yTop = hostView.isFlipped ? local.y : (hostView.bounds.height - local.y)
            guard local.x >= 0, local.x <= hostView.bounds.width,
                  yTop >= 0, yTop <= hostView.bounds.height else {
                return nil
            }
            return CGPoint(x: local.x, y: yTop)
        }

        private func handleKeyDown(_ event: NSEvent, window: NSWindow) -> NSEvent? {
            let vmFocused: Bool = {
                #if arch(arm64)
                return agentVMManager?.isDirectControlKeyboardFocused == true
                #else
                return false
                #endif
            }()
            if sshConnectionManager?.isDirectControlKeyboardFocused == true
                || vmFocused
                || DirectControlFocusHelper.isDirectControlResponder(window.firstResponder) {
                return event
            }
            let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
            let isTypingInText = (window.firstResponder is NSTextView) || (window.firstResponder is NSTextField)

            if event.keyCode == 53 && modifiers.isEmpty { // Esc
                if menuController.isAnyMenuOpen {
                    menuController.dismissAll()
                    return nil
                }
                if desktopStore.isSpotlightOpen {
                    desktopStore.isSpotlightOpen = false
                    return nil
                }
                if desktopStore.isMissionControlOpen {
                    desktopStore.isMissionControlOpen = false
                    return nil
                }
                return event
            }

            guard !isTypingInText else { return event }

            switch (event.keyCode, modifiers) {
            case (13, .command): // ⌘W Close focused Sherman App window
                if let focused = desktopStore.focusedWindowID {
                    desktopStore.closeWindow(id: focused)
                    return nil
                }
                return event
            case (46, .command): // ⌘M Minimize focused Sherman App window
                if let focused = desktopStore.focusedWindowID {
                    desktopStore.minimizeWindow(id: focused)
                    return nil
                }
                return event
            case (43, .command): // ⌘, Open Settings app
                _ = desktopStore.openOrFocusApp(.settings)
                return nil
            case (14, [.command, .shift]): // ⌘⇧E Mission Control
                menuController.dismissAll()
                desktopStore.isMissionControlOpen.toggle()
                return nil
            case (50, .command): // ⌘` Cycle windows
                desktopStore.focusNextWindow()
                return nil
            default:
                return event
            }
        }
    }
}

private final class DesktopEventProbeNSView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
