import AppKit
import SwiftUI
import Darwin
import ShermanStCore

@main
@MainActor
struct ShermanStApp: App {
    private let canonicalAuthority: CanonicalCommitAuthority
    private let grantInventoryModel: SensitiveGrantInventoryModel
    private let approvalCenterModel: LocalApprovalCenterModel
    private let mountedVolumeService: MountedVolumeService?
    private let localOperationService: LocalOperationService?
    private let mountedVolumeBrowserModel: MountedVolumeBrowserModel?
    private let activityLog: LocalActivityLog
    private let liveTerminalModel: LiveTerminalSessionModel
    private let screenPreviewModel: LiveScreenPreviewModel
    private let themeStore: ShermanStThemeStore
    private let layoutStore: WorkspaceLayoutStore
    private let telemetryModel: ExecutionTelemetryModel
    private let projectWorkspaceManager: ProjectWorkspaceManager
    private let desktopStore: ObsidianDesktopStore
    private let benchStore: PromptTestBenchStore
    private let taskCompletionMonitor: TaskCompletionMonitor
    private let virtualDisplayManager: VirtualDisplayManager
    private let sshConnectionManager: SSHGuestConnectionManager
    private let sshDiscoveryService: SSHNetworkDiscoveryService
    #if arch(arm64)
    private let agentVMManager: AgentVMManager
    #endif
    private let hudController: SupervisionHUDController
    private let miniHUDController: MiniSupervisionHUDController
    private let miniHUDHotkeyService: GlobalMiniHUDHotkeyService
    private let assistantHotkeyService: GlobalAssistantHotkeyService
    private let approvalNotificationCoordinator: ApprovalNotificationCoordinator
    private let floatingController: FloatingViewportWindowController
    private let settingsController: SettingsWindowController
    private let docsController: DocumentationWindowController
    private let readinessModel: StartupReadinessModel
    private static let mainWorkspaceWindowID = "main-workspace"
    @Environment(\.openWindow) private var openWindow
    private let toolDispatcher: CanonicalToolDispatcher
    private let connectionManager: ControlPlaneConnectionManager

    init() {
        NSWindow.allowsAutomaticWindowTabbing = false
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("--shermanst-run-data-protection-keychain-probe") {
            let stage: String
            if arguments.contains("--write") { stage = "write" }
            else if arguments.contains("--verify") { stage = "verify" }
            else if arguments.contains("--denied-group") { stage = "denied-group" }
            else { stage = "unknown" }
            let result = DataProtectionKeychainProbe.run(stage: stage)
            print(result)
            exit(result.hasPrefix("PASS:") ? 0 : 1)
        }
        let liveTunnelSmokeArguments = ProcessInfo.processInfo.arguments
        if liveTunnelSmokeArguments.count == 3,
           liveTunnelSmokeArguments[1] == "--shermanst-run-live-tunnel-smoke",
           liveTunnelSmokeArguments[2].hasPrefix("tunnel_") {
            let requestedTunnelID = liveTunnelSmokeArguments[2]
            Task.detached(priority: .userInitiated) {
                let store = DataProtectionKeychainCredentialStore.activeRuntimeStore()
                guard case .success(true) = store.hasRuntimeKey() else {
                    print("LIVE_SMOKE_BLOCKED_KEYCHAIN_UNAVAILABLE")
                    exit(2)
                }
                let driver = DarwinTunnelClientSupervisorDriver(
                    authority: CanonicalCommitAuthority(),
                    credentialStore: store
                )
                let coordinator = TunnelClientSupervisorCoordinator(
                    tunnelID: requestedTunnelID,
                    generationID: UUID().uuidString.lowercased(),
                    leases: TunnelClientSupervisorLeaseRegistry(),
                    driver: driver
                )
                let result = coordinator.run()
                print("LIVE_SMOKE_RESULT_\(result)")
                exit(result == .cleaned(admissionExit: .peerClosed) ? 0 : 1)
            }
        }
        if arguments.contains("--shermanst-check-runtime-keychain-presence") {
            Task.detached {
                switch DataProtectionKeychainCredentialStore.runtime.hasRuntimeKey() {
                case .success(true):
                    print("RUNTIME_KEY_PRESENT")
                    exit(0)
                case .success(false):
                    print("RUNTIME_KEY_ABSENT")
                    exit(0)
                case .failure(.keychainLockedOrUnavailable):
                    print("KEYCHAIN_LOCKED_OR_UNAVAILABLE")
                    exit(2)
                case .failure(.missingEntitlement):
                    print("KEYCHAIN_ENTITLEMENT_MISSING")
                    exit(3)
                case .failure:
                    print("KEYCHAIN_CHECK_FAILED")
                    exit(1)
                }
            }
        }
        if arguments.contains("--shermanst-run-runtime-keychain-store-checks") {
            let mainThreadResult = DataProtectionKeychainCredentialStore(
                service: "local.shermanst.validation.main-thread-guard"
            ).clearRuntimeKey()
            let mainThreadRejected: Bool
            if case .failure(.mainThreadForbidden) = mainThreadResult { mainThreadRejected = true }
            else { mainThreadRejected = false }
            Task.detached {
                let result = runDataProtectionKeychainCredentialStoreChecks(
                    mainThreadRejectionVerified: mainThreadRejected
                )
                print(result)
                exit(result.hasPrefix("PASS:") ? 0 : 1)
            }
        }
        if arguments.contains("--shermanst-run-runtime-credential-input-validation-checks") {
            let result = runRuntimeCredentialInputValidationChecks()
            print(result)
            exit(result.hasPrefix("PASS:") ? 0 : 1)
        }
        if arguments.contains("--shermanst-prepare-keychain-resign-check") {
            Task.detached {
                let result = runDataProtectionKeychainResignPrepare()
                print(result)
                exit(result.hasPrefix("PASS:") ? 0 : 1)
            }
        }
        if arguments.contains("--shermanst-verify-keychain-resign-check") {
            Task.detached {
                let result = runDataProtectionKeychainResignVerify()
                print(result)
                exit(result.hasPrefix("PASS:") ? 0 : 1)
            }
        }
        if arguments.contains("--shermanst-cleanup-keychain-resign-check") {
            Task.detached {
                let result = runDataProtectionKeychainResignCleanup()
                print(result)
                exit(result.hasPrefix("PASS:") ? 0 : 1)
            }
        }
        #endif
        let authority = CanonicalCommitAuthority()
        canonicalAuthority = authority
        let store = SensitiveGrantStore(authority: authority)
        let grantCoordinator = SensitiveGrantCoordinator(store: store)
        grantInventoryModel = SensitiveGrantInventoryModel(
            store: store,
            coordinator: grantCoordinator
        )

        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--shermanst-run-mount-registry-checks") {
            Task.detached {
                let result = await runMountedVolumeRegistryChecks()
                print(result)
                exit(result.hasPrefix("PASS:") ? 0 : 1)
            }
        }
        if ProcessInfo.processInfo.arguments.contains("--shermanst-run-terminal-tempdir-checks") {
            let result = runTerminalTemporaryDirectoryChecks()
            print(result)
            exit(result.hasPrefix("PASS:") ? 0 : 1)
        }
        if ProcessInfo.processInfo.arguments.contains("--shermanst-run-tunnel-peer-session-checks") {
            let result = runDarwinTunnelPeerSessionDirectoryChecks()
            print(result)
            exit(result.hasPrefix("PASS:") ? 0 : 1)
        }
        if ProcessInfo.processInfo.arguments.contains("--shermanst-run-tunnel-peer-listener-checks") {
            let result = runDarwinTunnelPeerSocketListenerChecks()
            print(result)
            exit(result.hasPrefix("PASS:") ? 0 : 1)
        }
        if ProcessInfo.processInfo.arguments.contains("--shermanst-run-tunnel-peer-inspector-checks") {
            let result = runDarwinTunnelPeerInspectorChecks()
            print(result)
            exit(result.hasPrefix("PASS:") ? 0 : 1)
        }
        if ProcessInfo.processInfo.arguments.contains("--shermanst-run-tunnel-peer-control-channel-checks") {
            let result = runDarwinTunnelPeerControlChannelChecks()
            print(result)
            exit(result.hasPrefix("PASS:") ? 0 : 1)
        }
        if ProcessInfo.processInfo.arguments.contains("--shermanst-run-tunnel-peer-admission-session-checks") {
            let result = runDarwinTunnelPeerAdmissionSessionChecks()
            print(result)
            exit(result.hasPrefix("PASS:") ? 0 : 1)
        }
        if ProcessInfo.processInfo.arguments.contains("--shermanst-run-tunnel-client-supervisor-checks") {
            let result = runTunnelClientSupervisorCoordinatorChecks()
            print(result)
            exit(result.hasPrefix("PASS:") ? 0 : 1)
        }
        if ProcessInfo.processInfo.arguments.contains("--shermanst-run-tunnel-client-supervisor-process-identity-checks") {
            let result = DarwinTunnelClientSupervisorDriver.runProcessIdentityChecks()
            print(result)
            exit(result.hasPrefix("PASS:") ? 0 : 1)
        }
        let supervisorArguments = ProcessInfo.processInfo.arguments
        if supervisorArguments.count == 4,
           supervisorArguments[1] == "--shermanst-run-darwin-supervisor-integration-checks" {
            let result = DarwinTunnelClientSupervisorDriver.runSyntheticIntegrationChecks(
                fakeExecutablePath: supervisorArguments[2],
                expectedSHA256: supervisorArguments[3]
            )
            print(result)
            exit(result.hasPrefix("PASS:") ? 0 : 1)
        }
        if ProcessInfo.processInfo.arguments.contains("--shermanst-run-tunnel-client-spawn-plan-checks") {
            let result = runDarwinTunnelClientSpawnPlanChecks()
            print(result)
            exit(result.hasPrefix("PASS:") ? 0 : 1)
        }
        if ProcessInfo.processInfo.arguments.contains("--shermanst-run-tunnel-runtime-key-fifo-checks") {
            let result = runDarwinTunnelRuntimeKeyFIFOWriterChecks()
            print(result)
            exit(result.hasPrefix("PASS:") ? 0 : 1)
        }
        if ProcessInfo.processInfo.arguments.contains("--shermanst-run-canonical-app-launch-plan-checks") {
            let result = runCanonicalApplicationLaunchPlanChecks()
            print(result)
            exit(result.hasPrefix("PASS:") ? 0 : 1)
        }
        if ProcessInfo.processInfo.arguments.contains("--shermanst-run-canonical-metadata-listing-plan-checks") {
            let result = runCanonicalMetadataListingPlanChecks()
            print(result)
            exit(result.hasPrefix("PASS:") ? 0 : 1)
        }
        if ProcessInfo.processInfo.arguments.contains("--shermanst-run-canonical-metadata-directory-listing-executor-checks") {
            let result = runCanonicalMetadataDirectoryListingExecutorChecks()
            print(result)
            exit(result.hasPrefix("PASS:") ? 0 : 1)
        }
        if ProcessInfo.processInfo.arguments.contains("--shermanst-run-canonical-local-plan-resolver-checks") {
            let result = runCanonicalLocalOperationPlanResolverChecks()
            print(result)
            exit(result.hasPrefix("PASS:") ? 0 : 1)
        }
        if ProcessInfo.processInfo.arguments.contains("--shermanst-run-canonical-local-plan-resolver-integration-checks") {
            Task.detached {
                let result = await runCanonicalLocalOperationPlanResolverIntegrationChecks()
                print(result)
                exit(result.hasPrefix("PASS:") ? 0 : 1)
            }
        }
        if ProcessInfo.processInfo.arguments.contains("--shermanst-run-terminal-supervision-state-checks") {
            let result = runTerminalSupervisionStateChecks()
            print(result)
            exit(result.hasPrefix("PASS:") ? 0 : 1)
        }
        if ProcessInfo.processInfo.arguments.contains("--shermanst-run-terminal-output-capture-checks") {
            let result = runTerminalOutputCaptureChecks()
            print(result)
            exit(result.hasPrefix("PASS:") ? 0 : 1)
        }
        if ProcessInfo.processInfo.arguments.contains("--shermanst-run-terminal-supervision-driver-checks") {
            let result = runTerminalSupervisionDriverChecks()
            print(result)
            exit(result.hasPrefix("PASS:") ? 0 : 1)
        }
        if ProcessInfo.processInfo.arguments.contains("--shermanst-run-terminal-darwin-driver-checks") {
            let result = runDarwinTerminalProcessDriverChecks()
            print(result)
            exit(result.hasPrefix("PASS:") ? 0 : 1)
        }
        if ProcessInfo.processInfo.arguments.contains("--shermanst-run-terminal-darwin-discard-checks") {
            let result = runDarwinTerminalDriverDiscardChecks()
            print(result)
            exit(result.hasPrefix("PASS:") ? 0 : 1)
        }
        if ProcessInfo.processInfo.arguments.contains("--shermanst-run-terminal-darwin-coordinator-integration-checks") {
            let integration = runDarwinTerminalCoordinatorIntegrationChecks()
            let escaped = runDarwinTerminalClosedPipeEscapeChecks()
            print(integration)
            print(escaped)
            exit(integration.hasPrefix("PASS:") && escaped.hasPrefix("PASS:") ? 0 : 1)
        }
        if ProcessInfo.processInfo.arguments.contains("--shermanst-run-terminal-supervision-coordinator-checks") {
            let result = runTerminalSupervisionCoordinatorChecks()
            print(result)
            exit(result.hasPrefix("PASS:") ? 0 : 1)
        }
        if ProcessInfo.processInfo.arguments.contains("--shermanst-run-local-operation-service-checks") {
            Task.detached {
                let result = await runLocalOperationServiceChecks()
                print(result)
                exit(result.hasPrefix("PASS:") ? 0 : 1)
            }
        }
        if ProcessInfo.processInfo.arguments.contains("--shermanst-run-volume-inventory-probe") {
            let result = runMountedVolumeInventoryProbe()
            print(result)
            exit(result.hasPrefix("PASS:") ? 0 : 1)
        }
        if ProcessInfo.processInfo.arguments.contains("--shermanst-run-volume-refresh-probe") {
            Task.detached {
                let result = await runMountedVolumeRefreshProbe()
                print(result)
                exit(result.hasPrefix("PASS:") ? 0 : 1)
            }
        }
        if ProcessInfo.processInfo.arguments.contains("--shermanst-run-volume-enumerator-checks") {
            let result = runMountedVolumeEnumeratorChecks()
            print(result)
            exit(result.hasPrefix("PASS:") ? 0 : 1)
        }
        if ProcessInfo.processInfo.arguments.contains("--shermanst-run-volume-browser-model-checks") {
            Task.detached {
                let result = await runMountedVolumeBrowserModelChecks()
                print(result)
                exit(result.hasPrefix("PASS:") ? 0 : 1)
            }
        }
        if ProcessInfo.processInfo.arguments.contains("--shermanst-run-approval-coordinator-checks-and-exit") {
            Task.detached {
                let result = await runLocalApprovalCoordinatorChecks()
                print(result)
                exit(result.hasPrefix("PASS:") ? 0 : 1)
            }
        }
        if ProcessInfo.processInfo.arguments.contains("--shermanst-run-local-mcp-e2e-checks") {
            Task.detached {
                let result = await runLocalMCPEndToEndChecks()
                print(result)
                exit(result.hasPrefix("PASS:") ? 0 : 1)
            }
        }
        if ProcessInfo.processInfo.arguments.contains("--shermanst-run-latency-benchmarks") {
            Task.detached {
                let (code, jsonOutput) = await runLatencyBenchmarks()
                print(jsonOutput)
                exit(code)
            }
        }
        if ProcessInfo.processInfo.arguments.contains("--shermanst-run-gui-supervision-checks") {
            Task.detached {
                let result = await runGUISupervisionPolicyChecks()
                print(result)
                exit(result.hasPrefix("PASS:") ? 0 : 1)
            }
        }
        if ProcessInfo.processInfo.arguments.contains("--shermanst-run-configurable-apps-terminal-checks") {
            Task.detached {
                let result = await runConfigurableAppsAndTerminalChecks()
                print(result)
                exit(result.hasPrefix("PASS:") ? 0 : 1)
            }
        }
        #endif

        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--shermanst-run-path-resolver-checks") {
            let result = runReadOnlyDescriptorResolverChecks()
            print(result)
            exit(result.hasPrefix("PASS:") ? 0 : 1)
        }
        if ProcessInfo.processInfo.arguments.contains("--shermanst-run-protected-read-descriptor-checks") {
            let result = runProtectedReadDescriptorChecks()
            print(result)
            exit(result.hasPrefix("PASS:") ? 0 : 1)
        }
        if ProcessInfo.processInfo.arguments.contains("--shermanst-run-canonical-protected-read-plan-checks") {
            let result = runCanonicalProtectedReadPlanChecks()
            print(result)
            exit(result.hasPrefix("PASS:") ? 0 : 1)
        }
        if ProcessInfo.processInfo.arguments.contains("--shermanst-run-vm-and-pip-checks") {
            let result = runAgentVMAndFloatingPiPChecks()
            print(result)
            exit(result.hasPrefix("PASS:") ? 0 : 1)
        }
        #endif

        let approvalCoordinator = LocalApprovalCoordinator(
            ledger: OneUseApprovalLedger(authority: authority)
        )
        let localApprovalModel = LocalApprovalCenterModel(coordinator: approvalCoordinator)
        approvalCenterModel = localApprovalModel

        #if DEBUG
        let useSyntheticBrowserFixture = ProcessInfo.processInfo.arguments.contains(
            "--shermanst-ui-test-mounted-volume-browser"
        )
        if useSyntheticBrowserFixture {
            mountedVolumeService = nil
            localOperationService = nil
            mountedVolumeBrowserModel = makeSyntheticMountedVolumeBrowserUIFixture(
                approvalCenterModel: localApprovalModel
            )
        } else {
            let volumeService = MountedVolumeService(authority: authority)
            mountedVolumeService = volumeService
            if let volumeService {
                localOperationService = volumeService.makeLocalOperationService(approvalCenterModel: localApprovalModel)
                let browserModel = MountedVolumeBrowserModel(
                    service: volumeService,
                    approvalCenterModel: localApprovalModel
                )
                mountedVolumeBrowserModel = browserModel
                volumeService.setMountedGenerationRetirementHandler { [weak browserModel] generations in
                    await browserModel?.mountedGenerationsRetired(generations)
                }
                volumeService.start()
            } else {
                localOperationService = nil
                mountedVolumeBrowserModel = nil
            }
        }
        #else
        let volumeService = MountedVolumeService(authority: authority)
        mountedVolumeService = volumeService
        if let volumeService {
            localOperationService = volumeService.makeLocalOperationService(approvalCenterModel: localApprovalModel)
            let browserModel = MountedVolumeBrowserModel(
                service: volumeService,
                approvalCenterModel: localApprovalModel
            )
            mountedVolumeBrowserModel = browserModel
            volumeService.setMountedGenerationRetirementHandler { [weak browserModel] generations in
                await browserModel?.mountedGenerationsRetired(generations)
            }
            volumeService.start()
        } else {
            localOperationService = nil
            mountedVolumeBrowserModel = nil
        }
        #endif

        let log = LocalActivityLog()
        activityLog = log
        let terminalModel = LiveTerminalSessionModel()
        liveTerminalModel = terminalModel
        let previewModel = LiveScreenPreviewModel()
        screenPreviewModel = previewModel
        let theme = ShermanStThemeStore.shared
        themeStore = theme
        let layout = WorkspaceLayoutStore.shared
        layoutStore = layout
        let telemetry = ExecutionTelemetryModel()
        telemetryModel = telemetry
        let workspaceMgr = ProjectWorkspaceManager(activityLog: log)
        projectWorkspaceManager = workspaceMgr
        let desktop = ObsidianDesktopStore()
        desktopStore = desktop
        let bench = PromptTestBenchStore()
        benchStore = bench
        let completionMonitor = TaskCompletionMonitor()
        taskCompletionMonitor = completionMonitor
        completionMonitor.attach(
            approvalCenterModel: localApprovalModel,
            liveTerminalModel: terminalModel,
            projectWorkspaceManager: workspaceMgr
        )
        workspaceMgr.onRunStarted = { [weak telemetry, weak previewModel] _, _ in
            telemetry?.clearSteps()
            previewModel?.clear()
        }
        workspaceMgr.onRunManuallyCompleted = { [weak completionMonitor] run, project in
            completionMonitor?.triggerImmediateRunCompletion(
                projectName: project.name,
                runTitle: run.title,
                stepCount: run.stepCount,
                startedAt: run.startedAt
            )
        }
        let virtualDisplay = VirtualDisplayManager(activityLog: log)
        virtualDisplay.attachAuthority(authority)
        virtualDisplayManager = virtualDisplay
        let sshManager = SSHGuestConnectionManager(authority: authority, activityLog: log)
        sshConnectionManager = sshManager
        let discoveryService = SSHNetworkDiscoveryService()
        sshDiscoveryService = discoveryService
        let hud = SupervisionHUDController(authority: authority, activityLog: log)
        hudController = hud
        let notificationCoordinator = ApprovalNotificationCoordinator()
        approvalNotificationCoordinator = notificationCoordinator
        notificationCoordinator.attach(approvalCenterModel: localApprovalModel) {
            Self.bringMainWorkspaceWindowForward()
        }

        #if arch(arm64)
        let vmManager = AgentVMManager(activityLog: log)
        vmManager.projectWorkspaceManager = workspaceMgr
        agentVMManager = vmManager
        let floating = FloatingViewportWindowController(
            screenPreviewModel: previewModel,
            liveTerminalModel: terminalModel,
            hudController: hud,
            virtualDisplayManager: virtualDisplay,
            agentVMManager: vmManager,
            sshConnectionManager: sshManager,
            telemetryModel: telemetry,
            themeStore: theme
        )
        floatingController = floating
        let dispatcher = CanonicalToolDispatcher(
            authority: authority,
            mountedVolumeService: mountedVolumeService,
            approvalCenterModel: localApprovalModel,
            activityLog: log,
            hudController: hud,
            liveTerminalModel: terminalModel,
            screenPreviewModel: previewModel,
            virtualDisplayManager: virtualDisplay,
            telemetryModel: telemetry,
            projectWorkspaceManager: workspaceMgr,
            taskCompletionMonitor: completionMonitor,
            agentVMManager: vmManager,
            sshConnectionManager: sshManager
        )
        #else
        let floating = FloatingViewportWindowController(
            screenPreviewModel: previewModel,
            liveTerminalModel: terminalModel,
            hudController: hud,
            virtualDisplayManager: virtualDisplay,
            sshConnectionManager: sshManager,
            telemetryModel: telemetry,
            themeStore: theme
        )
        floatingController = floating
        let dispatcher = CanonicalToolDispatcher(
            authority: authority,
            mountedVolumeService: mountedVolumeService,
            approvalCenterModel: localApprovalModel,
            activityLog: log,
            hudController: hud,
            liveTerminalModel: terminalModel,
            screenPreviewModel: previewModel,
            virtualDisplayManager: virtualDisplay,
            telemetryModel: telemetry,
            projectWorkspaceManager: workspaceMgr,
            taskCompletionMonitor: completionMonitor,
            sshConnectionManager: sshManager
        )
        #endif

        hud.onEmergencyKillSwitch = {
            Task {
                await dispatcher.cancelActiveTargetOperations(reason: "kill-switch")
            }
            authority.retireCurrentTargetRoot(invalidatePendingApprovals: true)
        }

        toolDispatcher = dispatcher
        let connManager = ControlPlaneConnectionManager(
            authority: authority,
            dispatcher: dispatcher,
            activityLog: log
        )
        connectionManager = connManager

        #if arch(arm64)
        ScopedProfileStore.shared.configureDisplayNameProviders(
            sshProfiles: { [weak sshManager] in sshManager?.profiles ?? [] },
            agentVMs: { [weak vmManager] in vmManager?.vms ?? [] },
            httpClients: { [weak connManager] in connManager?.namedHTTPClients ?? [] },
            tunnelID: { [weak connManager] in connManager?.tunnelID ?? "" }
        )
        #else
        ScopedProfileStore.shared.configureDisplayNameProviders(
            sshProfiles: { [weak sshManager] in sshManager?.profiles ?? [] },
            agentVMs: { [] },
            httpClients: { [weak connManager] in connManager?.namedHTTPClients ?? [] },
            tunnelID: { [weak connManager] in connManager?.tunnelID ?? "" }
        )
        #endif

        let miniHUD = MiniSupervisionHUDController(
            policyStore: .shared,
            themeStore: theme,
            screenPreviewModel: previewModel,
            virtualDisplayManager: virtualDisplay,
            hudController: hud,
            telemetryModel: telemetry,
            liveTerminalModel: terminalModel,
            projectWorkspaceManager: workspaceMgr,
            connectionManager: connManager,
            activityLog: log,
            taskCompletionMonitor: completionMonitor,
            approvalCenterModel: localApprovalModel,
            onToggleTakeover: {
                let currentMode = SupervisedGUIPolicyStore.shared.executionTargetMode
                if telemetry.isHumanTakeoverActive {
                    telemetry.handBackToAI(
                        mode: currentMode,
                        authority: authority,
                        activityLog: log,
                        hudController: hud
                    )
                } else {
                    telemetry.enterHumanTakeover(
                        mode: currentMode,
                        authority: authority,
                        activityLog: log,
                        hudController: hud
                    )
                }
            },
            onExpandMainWindow: {
                Self.bringMainWorkspaceWindowForward()
            },
            onOpenCompletedRun: {
                Self.bringMainWorkspaceWindowForward()
                let targetRun = workspaceMgr.selectedRun ?? workspaceMgr.activeRun ?? workspaceMgr.runsForActiveProject.first
                if layout.canvasMode == .obsidianDesktop {
                    if let targetRun {
                        desktop.openRunReviewPair(project: workspaceMgr.activeProject, run: targetRun)
                    } else {
                        _ = desktop.openOrFocusApp(.projectsAndFiles)
                    }
                } else {
                    if let targetRun {
                        workspaceMgr.loadSelectedRunIntoWorkspace(
                            run: targetRun,
                            telemetryModel: telemetry,
                            screenPreviewModel: previewModel
                        )
                    }
                    layout.isSplitRightRailVisible = true
                }
            },
            onOpenModule: { node in
                Self.bringMainWorkspaceWindowForward()
                if layout.canvasMode == .obsidianDesktop {
                    let targetKind: ShermanAppKind = switch node {
                    case .executionStream: .executionMatrix
                    case .screenFeed: .liveScreenFeed
                    case .governanceTelemetry: .governanceTelemetry
                    case .terminal: .structuredTerminal
                    case .activityAndApprovals:
                        localApprovalModel.pendingChallenges.isEmpty ? .activityLog : .approvals
                    case .accessControl: .accessControl
                    case .projectsAndFiles: .projectsAndFiles
                    case .quickSettings: .quickSettings
                    }
                    _ = desktop.openOrFocusApp(targetKind)
                } else if node == .projectsAndFiles || node == .activityAndApprovals {
                    layout.isSplitRightRailVisible = true
                }
            }
        )
        miniHUDController = miniHUD
        miniHUDHotkeyService = GlobalMiniHUDHotkeyService {
            miniHUD.toggleFromHotkey()
        }
        MiniAssistantWindowController.shared.configure {
            Self.bringMainWorkspaceWindowForward()
            _ = desktop.openOrFocusApp(.assistant)
        }
        assistantHotkeyService = GlobalAssistantHotkeyService {
            MiniAssistantWindowController.shared.toggle()
        }

        #if arch(arm64)
        settingsController = SettingsWindowController(
            themeStore: theme,
            layoutStore: layout,
            desktopStore: desktop,
            connectionManager: connManager,
            floatingController: floating,
            projectWorkspaceManager: workspaceMgr,
            taskCompletionMonitor: completionMonitor,
            hudController: hud,
            agentVMManager: vmManager,
            sshConnectionManager: sshManager
        )
        #else
        settingsController = SettingsWindowController(
            themeStore: theme,
            layoutStore: layout,
            desktopStore: desktop,
            connectionManager: connManager,
            floatingController: floating,
            projectWorkspaceManager: workspaceMgr,
            taskCompletionMonitor: completionMonitor,
            hudController: hud,
            sshConnectionManager: sshManager
        )
        #endif
        docsController = DocumentationWindowController()
        readinessModel = StartupReadinessModel()

        let adminDeps = AdminCLIRuntimeDeps.shared
        adminDeps.hudController = hud
        adminDeps.connectionManager = connManager
        adminDeps.projectWorkspaceManager = workspaceMgr
        adminDeps.sshConnectionManager = sshManager
        #if arch(arm64)
        adminDeps.agentVMManager = vmManager
        #endif
    }

    private static func bringMainWorkspaceWindowForward() {
        NSApp.unhide(nil)
        NSApp.activate(ignoringOtherApps: true)
        let mainWindow = NSApp.windows.first { $0.canBecomeMain && !($0 is NSPanel) && $0.title == "Sherman St" }
            ?? NSApp.windows.first { $0.canBecomeMain && !($0 is NSPanel) }
        if let mainWindow {
            if mainWindow.isMiniaturized {
                mainWindow.deminiaturize(nil)
            }
            mainWindow.makeKeyAndOrderFront(nil)
        } else {
            NotificationCenter.default.post(name: SpatialCommandNotifications.reopenMainWorkspace, object: nil)
        }
    }

    private func showMainWindow() {
        NSApp.unhide(nil)
        NSApp.activate(ignoringOtherApps: true)
        let mainWindow = NSApp.windows.first { $0.canBecomeMain && !($0 is NSPanel) && $0.title == "Sherman St" }
            ?? NSApp.windows.first { $0.canBecomeMain && !($0 is NSPanel) }
        if let mainWindow {
            if mainWindow.isMiniaturized {
                mainWindow.deminiaturize(nil)
            }
            mainWindow.makeKeyAndOrderFront(nil)
        } else {
            openWindow(id: Self.mainWorkspaceWindowID)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                NSApp.activate(ignoringOtherApps: true)
                let reopened = NSApp.windows.first { $0.canBecomeMain && !($0 is NSPanel) }
                reopened?.makeKeyAndOrderFront(nil)
            }
        }
    }

    private func openSettingsPreferringDesktop(section: SettingsSection?) {
        let hasVisibleMainWindow = NSApp.windows.contains { $0.canBecomeMain && !($0 is NSPanel) && $0.isVisible }
        if layoutStore.canvasMode == .obsidianDesktop && hasVisibleMainWindow {
            Self.bringMainWorkspaceWindowForward()
            desktopStore.openSettings(section: section ?? .desktopAppearance)
        } else {
            settingsController.open(section: section)
        }
    }

    private func toggleHumanTakeover() {
        let mode = SupervisedGUIPolicyStore.shared.executionTargetMode
        if telemetryModel.isHumanTakeoverActive {
            telemetryModel.handBackToAI(
                mode: mode,
                authority: canonicalAuthority,
                activityLog: activityLog,
                hudController: hudController
            )
        } else {
            telemetryModel.enterHumanTakeover(
                mode: mode,
                authority: canonicalAuthority,
                activityLog: activityLog,
                hudController: hudController
            )
        }
    }

    var body: some Scene {
        WindowGroup("Sherman St", id: Self.mainWorkspaceWindowID) {
            #if arch(arm64)
            ShermanStRootView(
                connectionManager: connectionManager,
                activityLog: activityLog,
                liveTerminalModel: liveTerminalModel,
                screenPreviewModel: screenPreviewModel,
                hudController: hudController,
                miniHUDController: miniHUDController,
                approvalNotificationCoordinator: approvalNotificationCoordinator,
                floatingController: floatingController,
                settingsController: settingsController,
                docsController: docsController,
                themeStore: themeStore,
                layoutStore: layoutStore,
                telemetryModel: telemetryModel,
                virtualDisplayManager: virtualDisplayManager,
                agentVMManager: agentVMManager,
                grantInventoryModel: grantInventoryModel,
                approvalCenterModel: approvalCenterModel,
                mountedVolumeBrowserModel: mountedVolumeBrowserModel,
                projectWorkspaceManager: projectWorkspaceManager,
                taskCompletionMonitor: taskCompletionMonitor,
                readinessModel: readinessModel,
                desktopStore: desktopStore,
                benchStore: benchStore,
                sshConnectionManager: sshConnectionManager,
                sshDiscoveryService: sshDiscoveryService,
                onToggleTakeover: { toggleHumanTakeover() }
            )
            .frame(minWidth: 960, minHeight: 620)
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                floatingController.dockAll()
                miniHUDController.hide()
                miniHUDHotkeyService.shutdown()
                assistantHotkeyService.shutdown()
                ObsidianFloatingWindowRegistry.shared.closeAll()
                MiniAssistantWindowController.shared.hide()
                virtualDisplayManager.stopSynchronouslyOnAppTermination()
                agentVMManager.stopSynchronouslyOnAppTermination()
                sshDiscoveryService.stopBonjourBrowse()
                Task {
                    await sshConnectionManager.disconnect()
                    await BrowserDOMBridgeService.shared.terminateAllManagedBrowsers()
                }
                connectionManager.stopHTTPMCP()
                connectionManager.stopLocalMCP()
                AdminPrivilegedConfirmationModel.shared.markInteractiveUIAvailable(false)
                AdminCLISocketServer.shared.stop()
            }
            #else
            ShermanStRootView(
                connectionManager: connectionManager,
                activityLog: activityLog,
                liveTerminalModel: liveTerminalModel,
                screenPreviewModel: screenPreviewModel,
                hudController: hudController,
                miniHUDController: miniHUDController,
                approvalNotificationCoordinator: approvalNotificationCoordinator,
                floatingController: floatingController,
                settingsController: settingsController,
                docsController: docsController,
                themeStore: themeStore,
                layoutStore: layoutStore,
                telemetryModel: telemetryModel,
                virtualDisplayManager: virtualDisplayManager,
                grantInventoryModel: grantInventoryModel,
                approvalCenterModel: approvalCenterModel,
                mountedVolumeBrowserModel: mountedVolumeBrowserModel,
                projectWorkspaceManager: projectWorkspaceManager,
                taskCompletionMonitor: taskCompletionMonitor,
                readinessModel: readinessModel,
                desktopStore: desktopStore,
                benchStore: benchStore,
                sshConnectionManager: sshConnectionManager,
                sshDiscoveryService: sshDiscoveryService,
                onToggleTakeover: { toggleHumanTakeover() }
            )
            .frame(minWidth: 960, minHeight: 620)
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                floatingController.dockAll()
                miniHUDController.hide()
                miniHUDHotkeyService.shutdown()
                assistantHotkeyService.shutdown()
                ObsidianFloatingWindowRegistry.shared.closeAll()
                MiniAssistantWindowController.shared.hide()
                virtualDisplayManager.stopSynchronouslyOnAppTermination()
                sshDiscoveryService.stopBonjourBrowse()
                Task {
                    await sshConnectionManager.disconnect()
                    await BrowserDOMBridgeService.shared.terminateAllManagedBrowsers()
                }
                connectionManager.stopHTTPMCP()
                connectionManager.stopLocalMCP()
                AdminPrivilegedConfirmationModel.shared.markInteractiveUIAvailable(false)
                AdminCLISocketServer.shared.stop()
            }
            #endif
        }
        .defaultSize(width: 1260, height: 820)
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") {
                    openSettingsPreferringDesktop(section: nil)
                }
                .keyboardShortcut(",", modifiers: .command)
            }
            CommandMenu("Supervision") {
                Button(floatingController.isScreenFloating ? "Dock Screen Window" : "Float Screen Window") {
                    floatingController.toggleScreenFloating()
                }
                .keyboardShortcut("f", modifiers: [.command, .shift])

                Button(floatingController.isTerminalFloating ? "Dock Terminal Window" : "Float Terminal Window") {
                    floatingController.toggleTerminalFloating()
                }
                .keyboardShortcut("t", modifiers: [.command, .shift])

                Button("Toggle Mini Floating HUD") {
                    miniHUDController.toggleFromHotkey()
                }

                Divider()

                Button("Take Over / Hand Back to AI") {
                    toggleHumanTakeover()
                }
                .keyboardShortcut("h", modifiers: [.command, .shift])

                Button("Focus Quick Command Bar") {
                    if layoutStore.canvasMode == .obsidianDesktop {
                        desktopStore.isSpotlightOpen.toggle()
                    } else {
                        NotificationCenter.default.post(name: SpatialCommandNotifications.focusCommandBar, object: nil)
                    }
                }
                .keyboardShortcut("k", modifiers: .command)

                Divider()

                Button("Stop Supervised GUI Session") {
                    hudController.stopSession()
                }
            }
            CommandMenu("Workspace") {
                ForEach(Array(ShermanAppKind.pinnedDockGroups.enumerated()), id: \.offset) { groupIdx, group in
                    if groupIdx > 0 {
                        Divider()
                    }
                    ForEach(group) { kind in
                        workspaceMenuButton(for: kind)
                    }
                }

                Divider()

                Button("Toggle Obsidian Desktop / Classic Split") {
                    layoutStore.canvasMode = (layoutStore.canvasMode == .obsidianDesktop) ? .classicSplit : .obsidianDesktop
                }
                .keyboardShortcut("\\", modifiers: .command)
            }

            CommandGroup(replacing: .help) {
                Button("Documentation Hub") {
                    NotificationCenter.default.post(name: SpatialCommandNotifications.openDocumentationHub, object: nil)
                }
                .keyboardShortcut("?", modifiers: .command)

                Button("Quick Setup Guide") {
                    NotificationCenter.default.post(name: SpatialCommandNotifications.openQuickSetupGuide, object: nil)
                }

                Button("System Readiness Checklist…") {
                    NotificationCenter.default.post(name: SpatialCommandNotifications.openStartupReadiness, object: nil)
                }

                Divider()

                Button("Open Docs Folder in Finder") {
                    DocumentationStore.shared.openDocsFolderInFinder()
                }
            }
        }

        MenuBarExtra {
            ShermanStMenuBarContentView(
                connectionManager: connectionManager,
                hudController: hudController,
                floatingController: floatingController,
                miniHUDController: miniHUDController,
                telemetryModel: telemetryModel,
                approvalCenterModel: approvalCenterModel,
                virtualDisplayManager: virtualDisplayManager,
                onShowMainWindow: { showMainWindow() },
                onToggleTakeover: { toggleHumanTakeover() },
                onOpenSettings: { openSettingsPreferringDesktop(section: nil) }
            )
            .onReceive(NotificationCenter.default.publisher(for: SpatialCommandNotifications.reopenMainWorkspace)) { _ in
                showMainWindow()
            }
        } label: {
            ShermanStMenuBarLabelView(
                connectionManager: connectionManager,
                hudController: hudController,
                approvalCenterModel: approvalCenterModel
            )
        }
    }

    @ViewBuilder
    private func workspaceMenuButton(for kind: ShermanAppKind) -> some View {
        let baseButton = Button {
            if layoutStore.canvasMode == .obsidianDesktop {
                _ = desktopStore.openOrFocusApp(kind)
            } else if let legacyNode = Self.legacySpatialNode(for: kind) {
                layoutStore.toggleNode(legacyNode)
            } else {
                _ = desktopStore.openOrFocusApp(kind)
            }
        } label: {
            if desktopStore.isAppOpen(kind) {
                Label(kind.title, systemImage: "checkmark")
            } else {
                Text(kind.title)
            }
        }

        if let digit = Self.workspaceShortcutDigit(for: kind) {
            baseButton.keyboardShortcut(digit, modifiers: .command)
        } else {
            baseButton
        }
    }

    private static func workspaceShortcutDigit(for kind: ShermanAppKind) -> KeyEquivalent? {
        switch kind {
        case .executionMatrix: return "1"
        case .liveScreenFeed: return "2"
        case .governanceTelemetry: return "3"
        case .structuredTerminal: return "4"
        case .activityLog: return "5"
        case .accessControl: return "6"
        case .projectsAndFiles: return "7"
        case .quickSettings: return "8"
        default: return nil
        }
    }

    private static func legacySpatialNode(for kind: ShermanAppKind) -> SpatialNodeID? {
        switch kind {
        case .executionMatrix: return .executionStream
        case .liveScreenFeed: return .screenFeed
        case .governanceTelemetry: return .governanceTelemetry
        case .structuredTerminal: return .terminal
        case .activityLog, .approvals: return .activityAndApprovals
        case .accessControl: return .accessControl
        case .projectsAndFiles: return .projectsAndFiles
        case .quickSettings: return .quickSettings
        default: return nil
        }
    }
}

@MainActor
private struct ShermanStMenuBarLabelView: View {
    @ObservedObject var connectionManager: ControlPlaneConnectionManager
    @ObservedObject var hudController: SupervisionHUDController
    let approvalCenterModel: LocalApprovalCenterModel

    private var isEndpointLive: Bool {
        if connectionManager.isLocalMCPListening { return true }
        if case .connected = connectionManager.tunnelState { return true }
        return false
    }

    private var statusColor: NSColor {
        if !approvalCenterModel.pendingChallenges.isEmpty {
            return .systemOrange
        }
        if hudController.isPaused {
            return .systemRed
        }
        if hudController.activeSession != nil || isEndpointLive {
            return .systemGreen
        }
        return .systemGray
    }

    private func coloredStatusDot(_ color: NSColor) -> NSImage {
        let size = NSSize(width: 8, height: 8)
        let image = NSImage(size: size, flipped: false) { rect in
            color.setFill()
            NSBezierPath(ovalIn: rect).fill()
            return true
        }
        image.isTemplate = false
        return image
    }

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "shield.lefthalf.filled")
            Image(nsImage: coloredStatusDot(statusColor))
        }
    }
}

@MainActor
private struct ShermanStMenuBarContentView: View {
    @ObservedObject var connectionManager: ControlPlaneConnectionManager
    @ObservedObject var hudController: SupervisionHUDController
    @ObservedObject var floatingController: FloatingViewportWindowController
    @ObservedObject var miniHUDController: MiniSupervisionHUDController
    @ObservedObject var telemetryModel: ExecutionTelemetryModel
    let approvalCenterModel: LocalApprovalCenterModel
    @ObservedObject var virtualDisplayManager: VirtualDisplayManager
    let onShowMainWindow: () -> Void
    let onToggleTakeover: () -> Void
    let onOpenSettings: () -> Void

    private var isEndpointLive: Bool {
        if connectionManager.isLocalMCPListening { return true }
        if case .connected = connectionManager.tunnelState { return true }
        return false
    }

    private var statusTitle: String {
        if !approvalCenterModel.pendingChallenges.isEmpty {
            return "Approval Pending (\(approvalCenterModel.pendingChallenges.count))"
        }
        if hudController.isPaused {
            return "Supervision Paused"
        }
        if hudController.activeSession != nil {
            return "GUI Session Live · \(hudController.remainingTimeText)"
        }
        if hudController.activeTerminalSession != nil {
            return hudController.isTerminalPaused
                ? "Terminal Paused · \(hudController.terminalRemainingTimeText)"
                : "Terminal Session Live · \(hudController.terminalRemainingTimeText)"
        }
        if isEndpointLive {
            return "Control Plane Ready"
        }
        return "Offline"
    }

    var body: some View {
        Text("Sherman St · \(statusTitle)")
            .font(.headline)

        Divider()

        Button("Show Sherman St") {
            onShowMainWindow()
        }

        let miniHUDLabelSuffix = miniHUDController.hotkeySymbol == "Off"
            ? ""
            : " (\(miniHUDController.hotkeySymbol))"
        Button((miniHUDController.isVisible ? "Hide Mini Floating HUD" : "Show Mini Floating HUD") + miniHUDLabelSuffix) {
            miniHUDController.toggleFromHotkey()
        }

        Button(floatingController.isScreenFloating ? "Dock Screen Window (⌘⇧F)" : "Float Screen Window (⌘⇧F)") {
            floatingController.toggleScreenFloating()
        }

        Button(floatingController.isTerminalFloating ? "Dock Terminal Window (⌘⇧T)" : "Float Terminal Window (⌘⇧T)") {
            floatingController.toggleTerminalFloating()
        }

        Divider()

        Menu("Execution Mode") {
            ForEach(ExecutionTargetMode.allCases) { mode in
                Button {
                    SupervisedGUIPolicyStore.shared.executionTargetMode = mode
                    if mode == .virtualDisplay && !virtualDisplayManager.isReady {
                        Task { await virtualDisplayManager.startVirtualDisplay() }
                    }
                } label: {
                    if SupervisedGUIPolicyStore.shared.executionTargetMode == mode {
                        Label(mode.displayName, systemImage: "checkmark")
                    } else {
                        Text(mode.displayName)
                    }
                }
            }
        }

        Button(telemetryModel.isHumanTakeoverActive ? "Hand Back to AI (⌘⇧H)" : "Take Over Control (⌘⇧H)") {
            onToggleTakeover()
        }

        if hudController.activeSession != nil {
            Button("Emergency Stop GUI Session (\(SupervisedGUIPolicyStore.shared.killSwitchShortcut.displaySymbol))") {
                hudController.stopSession()
            }
        }

        if hudController.activeTerminalSession != nil {
            Button(hudController.isTerminalPaused ? "Resume Terminal Session" : "Pause Terminal Session") {
                if hudController.isTerminalPaused {
                    hudController.resumeTerminalSession()
                } else {
                    hudController.pauseTerminalSession()
                }
            }
            Button("Stop Terminal Session") {
                hudController.stopTerminalSession()
            }
        }

        Divider()

        Button("Documentation Hub (⌘?)") {
            NotificationCenter.default.post(name: SpatialCommandNotifications.openDocumentationHub, object: nil)
        }

        Button("Quick Setup Guide…") {
            NotificationCenter.default.post(name: SpatialCommandNotifications.openQuickSetupGuide, object: nil)
        }

        Button("Settings…") {
            onOpenSettings()
        }

        Button("Quit Sherman St") {
            NSApp.terminate(nil)
        }
    }
}

@MainActor
private final class RootApprovalPresentationState: ObservableObject {
    @Published var suppressApprovalSheet: Bool = false
}

private struct ShermanStRootView: View {
    let connectionManager: ControlPlaneConnectionManager
    let activityLog: LocalActivityLog
    let liveTerminalModel: LiveTerminalSessionModel
    let screenPreviewModel: LiveScreenPreviewModel
    let hudController: SupervisionHUDController
    let miniHUDController: MiniSupervisionHUDController
    let approvalNotificationCoordinator: ApprovalNotificationCoordinator
    @ObservedObject var floatingController: FloatingViewportWindowController
    let settingsController: SettingsWindowController
    let docsController: DocumentationWindowController
    @ObservedObject var themeStore: ShermanStThemeStore
    @ObservedObject var layoutStore: WorkspaceLayoutStore
    let telemetryModel: ExecutionTelemetryModel
    let virtualDisplayManager: VirtualDisplayManager
    #if arch(arm64)
    let agentVMManager: AgentVMManager
    #endif
    let grantInventoryModel: SensitiveGrantInventoryModel
    let approvalCenterModel: LocalApprovalCenterModel
    let mountedVolumeBrowserModel: MountedVolumeBrowserModel?
    @ObservedObject var projectWorkspaceManager: ProjectWorkspaceManager
    @ObservedObject var taskCompletionMonitor: TaskCompletionMonitor
    @ObservedObject var readinessModel: StartupReadinessModel
    @ObservedObject var desktopStore: ObsidianDesktopStore
    @ObservedObject var benchStore: PromptTestBenchStore
    @ObservedObject var sshConnectionManager: SSHGuestConnectionManager
    let sshDiscoveryService: SSHNetworkDiscoveryService
    let onToggleTakeover: () -> Void

    @StateObject private var approvalPresentation = RootApprovalPresentationState()
    @ObservedObject private var adminConfirmationModel = AdminPrivilegedConfirmationModel.shared

    private var activeApprovalSheetBinding: Binding<ApprovalChallenge?> {
        Binding(
            get: {
                guard !approvalPresentation.suppressApprovalSheet else { return nil }
                return approvalCenterModel.pendingChallenges.first
            },
            set: { newValue in
                if newValue == nil {
                    approvalPresentation.suppressApprovalSheet = true
                }
            }
        )
    }

    private var readinessSheetBinding: Binding<Bool> {
        Binding(
            get: {
                readinessModel.isPresented && activeApprovalSheetBinding.wrappedValue == nil
            },
            set: { newValue in
                if !newValue {
                    readinessModel.dismissChecklist()
                } else {
                    readinessModel.isPresented = true
                }
            }
        )
    }

    var body: some View {
        Group {
            #if arch(arm64)
            WorkspaceView(
                connectionManager: connectionManager,
                hudController: hudController,
                liveTerminalModel: liveTerminalModel,
                screenPreviewModel: screenPreviewModel,
                floatingController: floatingController,
                miniHUDController: miniHUDController,
                themeStore: themeStore,
                layoutStore: layoutStore,
                telemetryModel: telemetryModel,
                virtualDisplayManager: virtualDisplayManager,
                agentVMManager: agentVMManager,
                approvalCenterModel: approvalCenterModel,
                activityLog: activityLog,
                grantInventoryModel: grantInventoryModel,
                mountedVolumeBrowserModel: mountedVolumeBrowserModel,
                projectWorkspaceManager: projectWorkspaceManager,
                taskCompletionMonitor: taskCompletionMonitor,
                readinessModel: readinessModel,
                desktopStore: desktopStore,
                benchStore: benchStore,
                sshConnectionManager: sshConnectionManager,
                openApprovalsTab: {
                    if layoutStore.canvasMode == .obsidianDesktop {
                        _ = desktopStore.openOrFocusApp(.approvals)
                    } else {
                        layoutStore.isSplitRightRailVisible = true
                    }
                },
                reviewPendingApprovalSheet: { approvalPresentation.suppressApprovalSheet = false },
                onToggleTakeover: onToggleTakeover,
                openSettingsSection: { section in
                    if layoutStore.canvasMode == .obsidianDesktop {
                        desktopStore.openSettings(section: section)
                    } else {
                        settingsController.open(section: section)
                    }
                }
            )
            #else
            WorkspaceView(
                connectionManager: connectionManager,
                hudController: hudController,
                liveTerminalModel: liveTerminalModel,
                screenPreviewModel: screenPreviewModel,
                floatingController: floatingController,
                miniHUDController: miniHUDController,
                themeStore: themeStore,
                layoutStore: layoutStore,
                telemetryModel: telemetryModel,
                virtualDisplayManager: virtualDisplayManager,
                approvalCenterModel: approvalCenterModel,
                activityLog: activityLog,
                grantInventoryModel: grantInventoryModel,
                mountedVolumeBrowserModel: mountedVolumeBrowserModel,
                projectWorkspaceManager: projectWorkspaceManager,
                taskCompletionMonitor: taskCompletionMonitor,
                readinessModel: readinessModel,
                desktopStore: desktopStore,
                benchStore: benchStore,
                sshConnectionManager: sshConnectionManager,
                openApprovalsTab: {
                    if layoutStore.canvasMode == .obsidianDesktop {
                        _ = desktopStore.openOrFocusApp(.approvals)
                    } else {
                        layoutStore.isSplitRightRailVisible = true
                    }
                },
                reviewPendingApprovalSheet: { approvalPresentation.suppressApprovalSheet = false },
                onToggleTakeover: onToggleTakeover,
                openSettingsSection: { section in
                    if layoutStore.canvasMode == .obsidianDesktop {
                        desktopStore.openSettings(section: section)
                    } else {
                        settingsController.open(section: section)
                    }
                }
            )
            #endif
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(themeStore.canvasBackground)
        .preferredColorScheme(themeStore.preferredColorScheme)
        .tint(themeStore.accentColor)
        .onAppear {
            connectionManager.startLocalMCPIfAutoStartEnabled()
            AdminPrivilegedConfirmationModel.shared.markInteractiveUIAvailable(true)
            _ = AdminCLISocketServer.shared.start()
            readinessModel.evaluateOnAppear(
                localMCPRunning: connectionManager.isLocalMCPListening,
                tunnelID: connectionManager.tunnelID
            )
            GitHubReleaseUpdateChecker.shared.maybeRunDailyAutoCheckIfOptedIn()
        }
        .onReceive(NotificationCenter.default.publisher(for: SpatialCommandNotifications.openStartupReadiness)) { _ in
            readinessModel.openChecklist(
                localMCPRunning: connectionManager.isLocalMCPListening,
                tunnelID: connectionManager.tunnelID,
                tab: .preflightChecklist
            )
        }
        .onReceive(NotificationCenter.default.publisher(for: SpatialCommandNotifications.openQuickSetupGuide)) { _ in
            readinessModel.openChecklist(
                localMCPRunning: connectionManager.isLocalMCPListening,
                tunnelID: connectionManager.tunnelID,
                tab: .setupGuide
            )
        }
        .onReceive(NotificationCenter.default.publisher(for: SpatialCommandNotifications.openDocumentationHub)) { _ in
            openDocumentationHubPreferringDesktop()
        }
        .onReceive(NotificationCenter.default.publisher(for: SpatialCommandNotifications.openVMAndDisplayStudio)) { _ in
            _ = desktopStore.openOrFocusApp(.vmAndDisplayStudio)
        }
        .onAppear {
            NSWindow.allowsAutomaticWindowTabbing = false
            Self.stripWindowTabbingMenuItems()
            if NSApp.applicationIconImage == nil,
               let iconURL = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
               let iconImg = NSImage(contentsOf: iconURL) {
                NSApp.applicationIconImage = iconImg
            }
        }
        .onChange(of: readinessSheetBinding.wrappedValue) { _, shouldShow in
            if shouldShow {
                ObsidianFloatingWindowRegistry.shared.present(
                    id: "readiness-checklist",
                    title: "Quick Setup & Readiness",
                    subtitle: "UTILITY WINDOW",
                    symbolName: "checklist",
                    accentColor: ObsidianPalette.cyan,
                    defaultSize: CGSize(width: 760, height: 660),
                    minSize: CGSize(width: 680, height: 540),
                    onDidClose: {
                        readinessModel.dismissChecklist()
                    }
                ) { _ in
                    MinimalSetupGuideView(
                        readinessModel: readinessModel,
                        themeStore: themeStore,
                        connectionManager: connectionManager,
                        aiConnector: connectionManager.aiConnector,
                        policyStore: SupervisedGUIPolicyStore.shared,
                        telemetryModel: telemetryModel,
                        onSwitchMode: { mode in
                            SupervisedGUIPolicyStore.shared.executionTargetMode = mode
                            if mode == .virtualDisplay && !virtualDisplayManager.isReady {
                                Task { await virtualDisplayManager.startVirtualDisplay() }
                            }
                        },
                        onOpenSettingsSection: { section in
                            if layoutStore.canvasMode == .obsidianDesktop {
                                desktopStore.openSettings(section: section)
                            } else {
                                settingsController.open(section: section)
                            }
                        },
                        onOpenDocumentationHub: {
                            openDocumentationHubPreferringDesktop()
                        }
                    )
                }
            } else {
                ObsidianFloatingWindowRegistry.shared.close(id: "readiness-checklist")
            }
        }
        .onChange(of: sshConnectionManager.isOnboardingSheetPresented) { _, presented in
            if presented {
                ObsidianFloatingWindowRegistry.shared.present(
                    id: "ssh-onboarding",
                    title: "Remote SSH Setup",
                    subtitle: "UTILITY WINDOW",
                    symbolName: "network",
                    accentColor: ObsidianPalette.teal,
                    defaultSize: CGSize(width: 720, height: 660),
                    minSize: CGSize(width: 600, height: 520),
                    onDidClose: {
                        sshConnectionManager.isOnboardingSheetPresented = false
                    }
                ) { _ in
                    SSHOnboardingSheetView(
                        connectionManager: sshConnectionManager,
                        discoveryService: sshDiscoveryService,
                        policyStore: SupervisedGUIPolicyStore.shared,
                        themeStore: themeStore,
                        editingProfile: sshConnectionManager.editingProfileForOnboarding,
                        onDismiss: {
                            sshConnectionManager.isOnboardingSheetPresented = false
                        }
                    )
                }
            } else {
                ObsidianFloatingWindowRegistry.shared.close(id: "ssh-onboarding")
            }
        }
        .onChange(of: activeApprovalSheetBinding.wrappedValue?.id) { _, activeID in
            if activeID != nil {
                ObsidianFloatingWindowRegistry.shared.present(
                    id: "approval-challenge",
                    title: "Local Approval Required",
                    subtitle: "ALWAYS ON TOP",
                    symbolName: "hand.raised.fill",
                    accentColor: ObsidianPalette.amber,
                    defaultSize: CGSize(width: 620, height: 480),
                    minSize: CGSize(width: 540, height: 380),
                    onDidClose: {
                        approvalPresentation.suppressApprovalSheet = true
                    }
                ) { _ in
                    FloatingApprovalPromptHost(
                        approvalCenterModel: approvalCenterModel,
                        approvalPresentation: approvalPresentation,
                        themeStore: themeStore
                    )
                }
            } else {
                ObsidianFloatingWindowRegistry.shared.close(id: "approval-challenge")
            }
        }
        .onChange(of: adminConfirmationModel.activeRequest?.id) { _, reqID in
            if reqID != nil {
                ObsidianFloatingWindowRegistry.shared.present(
                    id: "admin-cli-confirm",
                    title: "Admin CLI Confirmation",
                    subtitle: "ALWAYS ON TOP",
                    symbolName: "terminal.fill",
                    accentColor: ObsidianPalette.amber,
                    defaultSize: CGSize(width: 560, height: 390),
                    minSize: CGSize(width: 480, height: 330),
                    onDidClose: {
                        if let current = adminConfirmationModel.activeRequest {
                            adminConfirmationModel.resolve(requestID: current.id, approved: false)
                        }
                    }
                ) { _ in
                    if let request = adminConfirmationModel.activeRequest {
                        AdminCLIPrivilegeConfirmationSheet(
                            request: request,
                            themeStore: themeStore,
                            onConfirm: {
                                adminConfirmationModel.resolve(requestID: request.id, approved: true)
                            },
                            onDecline: {
                                adminConfirmationModel.resolve(requestID: request.id, approved: false)
                            }
                        )
                    }
                }
            } else {
                ObsidianFloatingWindowRegistry.shared.close(id: "admin-cli-confirm")
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: AdminCLISocketServer.confirmationRequestedNotification)) { _ in
            NSApp.activate(ignoringOtherApps: true)
            let mainWindow = NSApp.windows.first { $0.canBecomeMain && !($0 is NSPanel) }
                ?? NSApp.mainWindow
                ?? NSApp.windows.first
            mainWindow?.makeKeyAndOrderFront(nil)
            NSApp.requestUserAttention(.criticalRequest)
        }
        .onChange(of: approvalCenterModel.pendingChallenges.map(\.id)) { oldIDs, newIDs in
            approvalNotificationCoordinator.syncNotifications(with: approvalCenterModel.pendingChallenges)
            miniHUDController.handlePendingChallengesChanged(hasPending: !newIDs.isEmpty)

            guard let newFirst = newIDs.first, newFirst != oldIDs.first else { return }
            approvalPresentation.suppressApprovalSheet = false

            let useMiniHUDInBackground = !NSApp.isActive && SupervisedGUIPolicyStore.shared.autoShowMiniHUDOnApproval
            if useMiniHUDInBackground {
                NSApp.requestUserAttention(.informationalRequest)
            } else {
                NSApp.activate(ignoringOtherApps: true)
                let mainWindow = NSApp.windows.first { $0.canBecomeMain && !($0 is NSPanel) }
                    ?? NSApp.mainWindow
                    ?? NSApp.windows.first
                mainWindow?.makeKeyAndOrderFront(nil)
                NSApp.requestUserAttention(.criticalRequest)
            }
        }
    }

    private func openDocumentationHubPreferringDesktop() {
        let hasVisibleMainWindow = NSApp.windows.contains { $0.canBecomeMain && !($0 is NSPanel) && $0.isVisible }
        if layoutStore.canvasMode == .obsidianDesktop && hasVisibleMainWindow {
            _ = desktopStore.openOrFocusApp(.documentationHub)
        } else {
            docsController.open(
                docStore: .shared,
                themeStore: themeStore,
                onOpenSetupGuide: {
                    NotificationCenter.default.post(name: SpatialCommandNotifications.openQuickSetupGuide, object: nil)
                },
                onOpenSettingsSection: { section in
                    if layoutStore.canvasMode == .obsidianDesktop {
                        desktopStore.openSettings(section: section)
                    } else {
                        settingsController.open(section: section)
                    }
                },
                onOpenStudio: {
                    _ = desktopStore.openOrFocusApp(.vmAndDisplayStudio)
                }
            )
        }
    }

    private static func stripWindowTabbingMenuItems() {
        DispatchQueue.main.async {
            guard let viewSubmenu = NSApp.mainMenu?.item(withTitle: "View")?.submenu else { return }
            let tabbingTitles: Set<String> = [
                "Show Tab Bar",
                "Hide Tab Bar",
                "Show All Tabs",
                "Show Next Tab",
                "Show Previous Tab",
                "Move Tab to New Window",
                "Merge All Windows"
            ]
            for item in viewSubmenu.items where tabbingTitles.contains(item.title) {
                viewSubmenu.removeItem(item)
            }
        }
    }
}

private struct FloatingApprovalPromptHost: View {
    let approvalCenterModel: LocalApprovalCenterModel
    @ObservedObject var approvalPresentation: RootApprovalPresentationState
    @ObservedObject var themeStore: ShermanStThemeStore

    var body: some View {
        ZStack {
            ObsidianPalette.canvas
            if themeStore.showsTechnicalDotGrid {
                ObsidianTechnicalGridBackground(themeStore: themeStore)
            }

            if let challenge = approvalCenterModel.pendingChallenges.first {
                VStack(alignment: .leading, spacing: 10) {
                    if approvalCenterModel.pendingChallenges.count > 1 {
                        Text("\(approvalCenterModel.pendingChallenges.count) approvals queued — reviewing first")
                            .font(.system(.caption, design: .monospaced).weight(.semibold))
                            .lineLimit(1)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(ObsidianPalette.amber.opacity(0.20), in: Capsule())
                            .overlay(Capsule().stroke(ObsidianPalette.amber.opacity(0.45), lineWidth: 1))
                    }
                    let challengeMeta = approvalCenterModel.metadata(for: challenge.id)
                    ApprovalPromptView(
                        challenge: challenge,
                        metadata: challengeMeta,
                        embedded: false,
                        onApprove: {
                            Task { await approvalCenterModel.approve(challengeID: challenge.id) }
                        },
                        onApproveAndAddToAllowlist: challengeMeta?.addToAllowlistAction != nil ? {
                            Task { await approvalCenterModel.approveAndAddToAllowlist(challengeID: challenge.id) }
                        } : nil,
                        onDecline: {
                            Task { await approvalCenterModel.decline(challengeID: challenge.id) }
                        }
                    )
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .stroke(ObsidianPalette.amber.opacity(0.35), lineWidth: 1)
                    )
                }
                .padding(16)
            }
        }
        .frame(minWidth: 540, maxWidth: .infinity, minHeight: 340, maxHeight: .infinity)
        .preferredColorScheme(themeStore.preferredColorScheme)
        .tint(themeStore.accentColor)
        .onChange(of: approvalCenterModel.pendingChallenges.isEmpty) { _, isEmpty in
            if isEmpty {
                ObsidianFloatingWindowRegistry.shared.close(id: "approval-challenge")
            }
        }
    }
}
