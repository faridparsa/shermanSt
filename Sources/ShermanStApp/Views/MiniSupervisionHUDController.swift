import AppKit
import Combine
import Observation
import ShermanStCore
import SwiftUI

private final class DraggableHUDHostingView<Content: View>: NSHostingView<Content> {
    var onHoverChanged: ((Bool) -> Void)?
    private var hoverTrackingArea: NSTrackingArea?

    override var mouseDownCanMoveWindow: Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = hoverTrackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        onHoverChanged?(true)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        onHoverChanged?(false)
    }
}

/// Deterministic, priority-ordered adaptive states for the Context-Aware Mini HUD.
enum MiniHUDContextState: Equatable, Sendable {
    case pendingApproval(pendingCount: Int, firstChallengeID: String)
    case securityAlert(stepID: UUID, operation: String, reason: String, isSessionPaused: Bool)
    case humanTakeover(mode: ExecutionTargetMode)
    case activeGUI(mode: ExecutionTargetMode, isPaused: Bool, remainingTime: String, actionSummary: String)
    case activeTerminal(
        command: String,
        workingDirectoryName: String,
        isRunning: Bool,
        exitCode: Int32?,
        elapsedText: String,
        sessionRemainingText: String?,
        budgetText: String?,
        isSessionPaused: Bool
    )
    case activeFileOrApp(
        stepID: UUID,
        operation: String,
        verb: String,
        targetSummary: String,
        localPath: String?,
        isRunning: Bool
    )
    case taskCompleted(event: TaskCompletionEvent?)
    case standby(
        mode: ExecutionTargetMode,
        localMCPListening: Bool,
        tunnelConnected: Bool,
        killSwitchSymbol: String
    )

    static let securityAlertWindowSeconds: TimeInterval = 6.0
    static let terminalTailWindowSeconds: TimeInterval = 6.0
    static let fileOrAppWindowSeconds: TimeInterval = 4.0
    static let taskCompletedWindowSeconds: TimeInterval = 12.0
    static let standbyAutoHideDelaySeconds: TimeInterval = 2.5

    var priorityRank: Int {
        switch self {
        case .pendingApproval: return 1
        case .securityAlert: return 2
        case .humanTakeover: return 3
        case .activeGUI: return 4
        case .activeTerminal: return 5
        case .activeFileOrApp: return 6
        case .taskCompleted: return 7
        case .standby: return 8
        }
    }

    var isStandby: Bool {
        if case .standby = self { return true }
        return false
    }

    var preferredSize: NSSize {
        switch self {
        case .pendingApproval: return NSSize(width: 356, height: 184)
        case .securityAlert: return NSSize(width: 356, height: 132)
        case .humanTakeover: return NSSize(width: 336, height: 74)
        case .activeGUI: return NSSize(width: 340, height: 210)
        case .activeTerminal: return NSSize(width: 380, height: 210)
        case .activeFileOrApp: return NSSize(width: 340, height: 88)
        case .taskCompleted: return NSSize(width: 356, height: 132)
        case .standby: return NSSize(width: 320, height: 72)
        }
    }

    static func fileOrAppDescriptor(for operation: String) -> (verb: String, symbolName: String)? {
        switch operation {
        case "file.write": return ("Writing", "square.and.pencil")
        case "file.read": return ("Reading", "doc.text.fill")
        case "file.list": return ("Listing", "folder.fill")
        case "file.move_to_trash": return ("Moving to Trash", "trash.fill")
        case "app.open": return ("Opening App", "app.badge.checkmark.fill")
        default: return nil
        }
    }

    /// Pure deterministic context resolver ordered strictly by priority 1...8.
    static func resolve(
        pendingChallengeIDs: [String],
        newestStep: ExecutionTimelineStep?,
        resolvedFileOrAppLocalPath: String?,
        dismissedAlertStepID: UUID?,
        isHumanTakeoverActive: Bool,
        mode: ExecutionTargetMode,
        activeGUISession: SupervisedGUISessionSnapshot?,
        guiRemainingTimeText: String,
        lastGUIActionSummary: String,
        liveTerminalIsRunning: Bool,
        liveTerminalCommand: String,
        liveTerminalWorkingDir: String,
        liveTerminalHasRecentOutput: Bool,
        liveTerminalElapsedSeconds: TimeInterval,
        liveTerminalExitCode: Int32?,
        liveTerminalFinishedAt: Date?,
        activeTerminalSession: SupervisedTerminalSessionSnapshot?,
        terminalRemainingTimeText: String,
        activeCompletionBanner: TaskCompletionEvent?,
        miniHUDCompletionPulseActive: Bool,
        completionVisibleWithinWindow: Bool,
        localMCPListening: Bool,
        tunnelConnected: Bool,
        killSwitchSymbol: String,
        now: Date
    ) -> MiniHUDContextState {
        // 1. Pending Approval (highest priority)
        if let firstID = pendingChallengeIDs.first {
            return .pendingApproval(pendingCount: pendingChallengeIDs.count, firstChallengeID: firstID)
        }

        // 2. Security Alert (~6s transient or until dismissed)
        if let step = newestStep,
           (step.status == .blocked || step.status == .failed),
           step.id != dismissedAlertStepID,
           now.timeIntervalSince(step.timestamp) <= securityAlertWindowSeconds {
            let reason = (step.errorMessage?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap {
                $0.isEmpty ? nil : $0
            } ?? step.responseSummary ?? "Operation rejected by local security policy."
            let anyPaused = (activeGUISession?.isPaused ?? false) || (activeTerminalSession?.isPaused ?? false)
            return .securityAlert(
                stepID: step.id,
                operation: step.operation,
                reason: reason,
                isSessionPaused: anyPaused
            )
        }

        // 3. Human Takeover
        if isHumanTakeoverActive {
            return .humanTakeover(mode: mode)
        }

        // 4. Active GUI Session or In-Flight Screen/GUI Operation
        let hasActiveGUIStep = newestStep?.status == .active
            && (newestStep?.operation.hasPrefix("gui.") == true || newestStep?.operation.hasPrefix("screen.") == true)
        if let guiSession = activeGUISession {
            return .activeGUI(
                mode: mode,
                isPaused: guiSession.isPaused,
                remainingTime: guiRemainingTimeText,
                actionSummary: lastGUIActionSummary
            )
        } else if hasActiveGUIStep, let activeStep = newestStep {
            return .activeGUI(
                mode: mode,
                isPaused: false,
                remainingTime: guiRemainingTimeText,
                actionSummary: "\(activeStep.operation) \(activeStep.targetSummary)"
            )
        }

        // 5. Active Terminal Execution / Recent Session Output
        let recentTerminalOutputActive: Bool = {
            guard activeTerminalSession != nil,
                  liveTerminalHasRecentOutput,
                  let finishedAt = liveTerminalFinishedAt else {
                return false
            }
            return now.timeIntervalSince(finishedAt) <= terminalTailWindowSeconds
        }()
        if liveTerminalIsRunning || recentTerminalOutputActive {
            let trimmedDir = liveTerminalWorkingDir.trimmingCharacters(in: .whitespacesAndNewlines)
            let dirName: String = if trimmedDir.isEmpty {
                "workspace"
            } else if trimmedDir == "/" {
                "/"
            } else {
                URL(fileURLWithPath: trimmedDir).lastPathComponent
            }
            let elapsedText = String(format: "%.1fs", max(0, liveTerminalElapsedSeconds))
            let budgetText = activeTerminalSession?.commandBudget.map {
                "\(activeTerminalSession?.commandCount ?? 0)/\($0)"
            }
            return .activeTerminal(
                command: liveTerminalCommand.isEmpty ? "zsh" : liveTerminalCommand,
                workingDirectoryName: dirName,
                isRunning: liveTerminalIsRunning,
                exitCode: liveTerminalExitCode,
                elapsedText: elapsedText,
                sessionRemainingText: activeTerminalSession != nil ? terminalRemainingTimeText : nil,
                budgetText: budgetText,
                isSessionPaused: activeTerminalSession?.isPaused ?? false
            )
        }

        // 6. Active File or App Operation (~4s after completion)
        if let step = newestStep,
           let descriptor = fileOrAppDescriptor(for: step.operation),
           (step.status == .active || (step.status == .succeeded && now.timeIntervalSince(step.timestamp) <= fileOrAppWindowSeconds)) {
            return .activeFileOrApp(
                stepID: step.id,
                operation: step.operation,
                verb: descriptor.verb,
                targetSummary: step.targetSummary,
                localPath: resolvedFileOrAppLocalPath,
                isRunning: step.status == .active
            )
        }

        // 7. Task Completed (~12s window or until dismissed/hovered)
        if completionVisibleWithinWindow && (activeCompletionBanner != nil || miniHUDCompletionPulseActive) {
            return .taskCompleted(event: activeCompletionBanner)
        }

        // 8. Standby
        return .standby(
            mode: mode,
            localMCPListening: localMCPListening,
            tunnelConnected: tunnelConnected,
            killSwitchSymbol: killSwitchSymbol
        )
    }

    static func shouldAutoHideOnStandby(
        state: MiniHUDContextState,
        autoHideWhenIdle: Bool,
        isManuallySummonedInStandby: Bool,
        isHovered: Bool,
        isVisible: Bool
    ) -> Bool {
        guard state.isStandby,
              isVisible,
              autoHideWhenIdle,
              !isManuallySummonedInStandby,
              !isHovered else {
            return false
        }
        return true
    }
}

/// Intelligent context-aware non-activating Floating Mini HUD (`NSPanel`) visible across
/// macOS Spaces (,, ). Morphs dynamically across
/// pending approvals, security alerts, human takeover, live GUI screen feed, live terminal,
/// file/app operations, calm completion summaries, and auto-hiding standby.
@MainActor
final class MiniSupervisionHUDController: NSObject, ObservableObject, NSWindowDelegate {
    private static let originXKey = "miniHUD.originX"
    private static let originYKey = "miniHUD.originY"

    @Published private(set) var isVisible: Bool = false
    @Published private(set) var contextState: MiniHUDContextState
    @Published private(set) var isHovered: Bool = false
    @Published private(set) var hotkeySymbol: String

    private var panel: NSPanel?
    private var standbyAutoHideTask: Task<Void, Never>?
    private var transientReevalTask: Task<Void, Never>?
    private var isManuallySummonedInStandby: Bool = false
    private var dismissedAlertStepID: UUID?
    private var dismissedCompletionID: UUID?
    private var completionWindowStartedAt: Date?
    private var lastCompletionEventID: UUID?
    private var lastCompletionPulseFlag: Bool = false

    private var cancellables: Set<AnyCancellable> = []
    private var notificationObservers: [NSObjectProtocol] = []

    private let defaults: UserDefaults
    private let policyStore: SupervisedGUIPolicyStore
    private let themeStore: ShermanStThemeStore
    private let screenPreviewModel: LiveScreenPreviewModel
    private let virtualDisplayManager: VirtualDisplayManager
    private let hudController: SupervisionHUDController
    private let telemetryModel: ExecutionTelemetryModel
    private let liveTerminalModel: LiveTerminalSessionModel
    private let projectWorkspaceManager: ProjectWorkspaceManager
    private let connectionManager: ControlPlaneConnectionManager
    private let activityLog: LocalActivityLog
    private let taskCompletionMonitor: TaskCompletionMonitor
    private let approvalCenterModel: LocalApprovalCenterModel
    private let onToggleTakeover: () -> Void
    private let onExpandMainWindow: () -> Void
    private let onOpenCompletedRun: () -> Void
    private let onOpenModule: (SpatialNodeID) -> Void

    init(
        defaults: UserDefaults = .standard,
        policyStore: SupervisedGUIPolicyStore = .shared,
        themeStore: ShermanStThemeStore = .shared,
        screenPreviewModel: LiveScreenPreviewModel,
        virtualDisplayManager: VirtualDisplayManager,
        hudController: SupervisionHUDController,
        telemetryModel: ExecutionTelemetryModel,
        liveTerminalModel: LiveTerminalSessionModel,
        projectWorkspaceManager: ProjectWorkspaceManager,
        connectionManager: ControlPlaneConnectionManager,
        activityLog: LocalActivityLog,
        taskCompletionMonitor: TaskCompletionMonitor,
        approvalCenterModel: LocalApprovalCenterModel,
        onToggleTakeover: @escaping () -> Void,
        onExpandMainWindow: @escaping () -> Void,
        onOpenCompletedRun: @escaping () -> Void = {},
        onOpenModule: @escaping (SpatialNodeID) -> Void = { _ in }
    ) {
        self.defaults = defaults
        self.policyStore = policyStore
        self.themeStore = themeStore
        self.screenPreviewModel = screenPreviewModel
        self.virtualDisplayManager = virtualDisplayManager
        self.hudController = hudController
        self.telemetryModel = telemetryModel
        self.liveTerminalModel = liveTerminalModel
        self.projectWorkspaceManager = projectWorkspaceManager
        self.connectionManager = connectionManager
        self.activityLog = activityLog
        self.taskCompletionMonitor = taskCompletionMonitor
        self.approvalCenterModel = approvalCenterModel
        self.onToggleTakeover = onToggleTakeover
        self.onExpandMainWindow = onExpandMainWindow
        self.onOpenCompletedRun = onOpenCompletedRun
        self.onOpenModule = onOpenModule
        self.hotkeySymbol = policyStore.effectiveMiniHUDHotkeySymbol
        self.contextState = .standby(
            mode: policyStore.executionTargetMode,
            localMCPListening: connectionManager.isLocalMCPListening,
            tunnelConnected: {
                if case .connected = connectionManager.tunnelState { return true }
                return false
            }(),
            killSwitchSymbol: policyStore.effectiveKillSwitchShortcut.displaySymbol
        )
        super.init()
        installObservers()
        refreshContextState(allowAutoShow: false)
    }

    func toggle() {
        toggleFromHotkey()
    }

    func toggleFromHotkey() {
        refreshContextState(allowAutoShow: false)
        if isVisible {
            hide()
        } else {
            if contextState.isStandby {
                isManuallySummonedInStandby = true
            }
            show()
        }
    }

    func show() {
        standbyAutoHideTask?.cancel()
        standbyAutoHideTask = nil
        let targetSize = contextState.preferredSize

        if let panel {
            resizePanelPreservingTopEdge(panel, to: targetSize)
            panel.orderFrontRegardless()
            isVisible = true
            scheduleAutoHideIfNeeded(for: contextState)
            return
        }

        let origin = resolvedInitialOrigin(for: targetSize)
        let created = NSPanel(
            contentRect: NSRect(origin: origin, size: targetSize),
            styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        created.level = .floating
        created.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        created.backgroundColor = .clear
        created.isOpaque = false
        created.hasShadow = true
        created.isMovableByWindowBackground = true
        created.isReleasedWhenClosed = false
        created.delegate = self

        let content = MiniSupervisionHUDView(
            controller: self,
            policyStore: policyStore,
            themeStore: themeStore,
            screenPreviewModel: screenPreviewModel,
            virtualDisplayManager: virtualDisplayManager,
            hudController: hudController,
            telemetryModel: telemetryModel,
            liveTerminalModel: liveTerminalModel,
            connectionManager: connectionManager,
            taskCompletionMonitor: taskCompletionMonitor,
            approvalCenterModel: approvalCenterModel
        )
        let hostingView = DraggableHUDHostingView(rootView: content)
        hostingView.onHoverChanged = { [weak self] hovering in
            Task { @MainActor [weak self] in
                self?.setHovered(hovering)
            }
        }
        created.contentView = hostingView
        created.orderFrontRegardless()
        panel = created
        isVisible = true
        scheduleAutoHideIfNeeded(for: contextState)
    }

    func hide() {
        standbyAutoHideTask?.cancel()
        standbyAutoHideTask = nil
        transientReevalTask?.cancel()
        transientReevalTask = nil
        isManuallySummonedInStandby = false
        isHovered = false
        if let panel {
            saveTopLeftAnchoredOrigin(for: panel)
            panel.orderOut(nil)
        }
        isVisible = false
    }

    func setHovered(_ hovering: Bool) {
        guard isHovered != hovering else { return }
        isHovered = hovering
        if hovering {
            standbyAutoHideTask?.cancel()
            standbyAutoHideTask = nil
            transientReevalTask?.cancel()
            transientReevalTask = nil
        } else {
            // Give a fresh grace window if completion card was hovered past 12s.
            if case .taskCompleted = contextState {
                completionWindowStartedAt = Date()
            }
            refreshContextState(allowAutoShow: false)
        }
    }

    func dismissSecurityAlert(stepID: UUID) {
        dismissedAlertStepID = stepID
        activityLog.record(
            transport: .localUI,
            operation: "mini_hud.security_alert.dismissed",
            targetSummary: stepID.uuidString.lowercased(),
            outcome: .succeeded,
            detail: "Operator dismissed Mini HUD security alert"
        )
        refreshContextState(allowAutoShow: false)
    }

    func dismissCompletionCard() {
        if let banner = taskCompletionMonitor.activeCompletionBanner {
            dismissedCompletionID = banner.id
        }
        completionWindowStartedAt = nil
        taskCompletionMonitor.dismissBanner()
        refreshContextState(allowAutoShow: false)
    }

    func openCompletedRunAction() {
        if let banner = taskCompletionMonitor.activeCompletionBanner {
            dismissedCompletionID = banner.id
        }
        completionWindowStartedAt = nil
        taskCompletionMonitor.dismissBanner()
        onOpenCompletedRun()
        refreshContextState(allowAutoShow: false)
    }

    func openModuleAction(_ node: SpatialNodeID) {
        onOpenModule(node)
    }

    func triggerTakeoverAction() {
        onToggleTakeover()
    }

    func expandMainWindowAction() {
        onExpandMainWindow()
    }

    func revealLocalPathInFinder(_ path: String) {
        let url = URL(fileURLWithPath: path)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    /// Kept for compatibility with `ShermanStRootView` and existing tests.
    func handlePendingChallengesChanged(hasPending: Bool) {
        refreshContextState(allowAutoShow: hasPending || policyStore.miniHUDAutoShowOnActivity)
    }

    func refreshContextState(allowAutoShow: Bool = true, now: Date = Date()) {
        hotkeySymbol = policyStore.effectiveMiniHUDHotkeySymbol

        let banner = taskCompletionMonitor.activeCompletionBanner
        let pulse = taskCompletionMonitor.miniHUDCompletionPulseActive
        if let banner, banner.id != lastCompletionEventID {
            lastCompletionEventID = banner.id
            completionWindowStartedAt = now
        } else if !lastCompletionPulseFlag && pulse {
            completionWindowStartedAt = now
        } else if banner == nil && !pulse {
            completionWindowStartedAt = nil
            lastCompletionEventID = nil
        }
        lastCompletionPulseFlag = pulse

        let completionNotDismissed = (banner == nil || banner?.id != dismissedCompletionID)
        let completionWithinWindow: Bool = {
            guard completionNotDismissed, (banner != nil || pulse) else { return false }
            if isHovered { return true }
            let start = completionWindowStartedAt ?? banner?.completedAt ?? now
            return now.timeIntervalSince(start) <= MiniHUDContextState.taskCompletedWindowSeconds
        }()

        let newestStep = telemetryModel.steps.first
        let localPath = newestStep.flatMap { extractLocalPath(for: $0) }
        let tunnelConnected: Bool = {
            if case .connected = connectionManager.tunnelState { return true }
            return false
        }()

        let resolved = MiniHUDContextState.resolve(
            pendingChallengeIDs: approvalCenterModel.pendingChallenges.map(\.id),
            newestStep: newestStep,
            resolvedFileOrAppLocalPath: localPath,
            dismissedAlertStepID: dismissedAlertStepID,
            isHumanTakeoverActive: telemetryModel.isHumanTakeoverActive,
            mode: policyStore.executionTargetMode,
            activeGUISession: hudController.activeSession,
            guiRemainingTimeText: hudController.remainingTimeText,
            lastGUIActionSummary: hudController.lastActionSummary,
            liveTerminalIsRunning: liveTerminalModel.isRunning,
            liveTerminalCommand: liveTerminalModel.commandSummary,
            liveTerminalWorkingDir: liveTerminalModel.workingDirectory,
            liveTerminalHasRecentOutput: liveTerminalModel.hasContent,
            liveTerminalElapsedSeconds: liveTerminalModel.elapsedSeconds,
            liveTerminalExitCode: liveTerminalModel.exitCode,
            liveTerminalFinishedAt: liveTerminalModel.finishedAt,
            activeTerminalSession: hudController.activeTerminalSession,
            terminalRemainingTimeText: hudController.terminalRemainingTimeText,
            activeCompletionBanner: banner,
            miniHUDCompletionPulseActive: pulse,
            completionVisibleWithinWindow: completionWithinWindow,
            localMCPListening: connectionManager.isLocalMCPListening,
            tunnelConnected: tunnelConnected,
            killSwitchSymbol: hudController.killSwitchSymbol,
            now: now
        )

        let stateChanged = resolved != contextState
        let wasStandby = contextState.isStandby
        if stateChanged {
            contextState = resolved
        }

        if !resolved.isStandby {
            // Whenever real work/alert/approval becomes active, clear standby manual pin so
            // when the task later finishes into standby it resumes normal auto-hide behavior.
            isManuallySummonedInStandby = false
            standbyAutoHideTask?.cancel()
            standbyAutoHideTask = nil

            let shouldAutoShow: Bool = {
                guard allowAutoShow && !isVisible else { return false }
                switch resolved {
                case .pendingApproval:
                    return policyStore.autoShowMiniHUDOnApproval || policyStore.miniHUDAutoShowOnActivity
                case .securityAlert, .humanTakeover, .activeGUI, .activeTerminal, .activeFileOrApp, .taskCompleted:
                    return policyStore.miniHUDAutoShowOnActivity
                case .standby:
                    return false
                }
            }()

            if shouldAutoShow {
                show()
            } else if isVisible, let panel {
                resizePanelPreservingTopEdge(panel, to: resolved.preferredSize)
                if wasStandby || stateChanged {
                    panel.orderFrontRegardless()
                }
            }
        } else {
            if isVisible, let panel {
                resizePanelPreservingTopEdge(panel, to: resolved.preferredSize)
            }
            scheduleAutoHideIfNeeded(for: resolved)
        }

        scheduleTransientReevaluationIfNeeded(for: resolved, newestStep: newestStep, now: now)
    }

    func windowDidMove(_ notification: Notification) {
        guard let movedPanel = notification.object as? NSPanel,
              movedPanel === panel else { return }
        saveTopLeftAnchoredOrigin(for: movedPanel)
    }

    private func installObservers() {
        let scheduleRefresh: () -> Void = { [weak self] in
            Task { @MainActor [weak self] in
                self?.refreshContextState(allowAutoShow: true)
            }
        }

        observeApprovalChallenges()
        telemetryModel.objectWillChange
            .sink { _ in scheduleRefresh() }
            .store(in: &cancellables)
        liveTerminalModel.objectWillChange
            .sink { _ in scheduleRefresh() }
            .store(in: &cancellables)
        hudController.objectWillChange
            .sink { _ in scheduleRefresh() }
            .store(in: &cancellables)
        taskCompletionMonitor.objectWillChange
            .sink { _ in scheduleRefresh() }
            .store(in: &cancellables)
        connectionManager.objectWillChange
            .sink { _ in scheduleRefresh() }
            .store(in: &cancellables)

        let nc = NotificationCenter.default
        let names: [Notification.Name] = [
            SupervisedGUIPolicyStore.executionTargetModeDidChangeNotification,
            SupervisedGUIPolicyStore.killSwitchDidChangeNotification,
            SupervisedGUIPolicyStore.miniHUDHotkeyDidChangeNotification,
            SupervisedGUIPolicyStore.miniHUDSettingsDidChangeNotification
        ]
        for name in names {
            notificationObservers.append(
                nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.refreshContextState(allowAutoShow: false)
                    }
                }
            )
        }
    }

    private func observeApprovalChallenges() {
        withObservationTracking {
            _ = approvalCenterModel.pendingChallenges
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.refreshContextState(allowAutoShow: true)
                self?.observeApprovalChallenges()
            }
        }
    }

    private func scheduleAutoHideIfNeeded(for state: MiniHUDContextState) {
        guard MiniHUDContextState.shouldAutoHideOnStandby(
            state: state,
            autoHideWhenIdle: policyStore.miniHUDAutoHideWhenIdle,
            isManuallySummonedInStandby: isManuallySummonedInStandby,
            isHovered: isHovered,
            isVisible: isVisible
        ) else {
            standbyAutoHideTask?.cancel()
            standbyAutoHideTask = nil
            return
        }

        guard standbyAutoHideTask == nil else { return }
        standbyAutoHideTask = Task { @MainActor [weak self] in
            let ns = UInt64(MiniHUDContextState.standbyAutoHideDelaySeconds * 1_000_000_000)
            try? await Task.sleep(nanoseconds: ns)
            guard let self, !Task.isCancelled else { return }
            self.standbyAutoHideTask = nil
            self.refreshContextState(allowAutoShow: false)
            if MiniHUDContextState.shouldAutoHideOnStandby(
                state: self.contextState,
                autoHideWhenIdle: self.policyStore.miniHUDAutoHideWhenIdle,
                isManuallySummonedInStandby: self.isManuallySummonedInStandby,
                isHovered: self.isHovered,
                isVisible: self.isVisible
            ) {
                self.hide()
            }
        }
    }

    private func scheduleTransientReevaluationIfNeeded(
        for state: MiniHUDContextState,
        newestStep: ExecutionTimelineStep?,
        now: Date
    ) {
        transientReevalTask?.cancel()
        transientReevalTask = nil

        guard !isHovered else { return }

        let delaySeconds: TimeInterval? = {
            switch state {
            case .securityAlert:
                guard let step = newestStep else { return nil }
                return max(0.2, MiniHUDContextState.securityAlertWindowSeconds - now.timeIntervalSince(step.timestamp) + 0.1)
            case .activeFileOrApp(_, _, _, _, _, isRunning: false):
                guard let step = newestStep else { return nil }
                return max(0.2, MiniHUDContextState.fileOrAppWindowSeconds - now.timeIntervalSince(step.timestamp) + 0.1)
            case .activeTerminal(_, _, isRunning: false, _, _, _, _, _):
                guard let finished = liveTerminalModel.finishedAt else { return nil }
                return max(0.2, MiniHUDContextState.terminalTailWindowSeconds - now.timeIntervalSince(finished) + 0.1)
            case .taskCompleted(let event):
                let start = completionWindowStartedAt ?? event?.completedAt ?? now
                return max(0.2, MiniHUDContextState.taskCompletedWindowSeconds - now.timeIntervalSince(start) + 0.1)
            default:
                return nil
            }
        }()

        guard let delaySeconds else { return }
        transientReevalTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delaySeconds * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            self.transientReevalTask = nil
            self.refreshContextState(allowAutoShow: false)
        }
    }

    private func extractLocalPath(for step: ExecutionTimelineStep) -> String? {
        guard let rawJSON = step.requestArgumentsJSON,
              let data = rawJSON.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }

        if let directPath = obj["path"] as? String,
           directPath.hasPrefix("/"),
           FileManager.default.fileExists(atPath: directPath) {
            return directPath
        }

        if let rel = (obj["relative_path"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rel.isEmpty,
           !rel.contains("..") {
            let rootID = (obj["root_id"] as? String)?.lowercased() ?? ""
            let baseURL: URL = (rootID == "project")
                ? projectWorkspaceManager.activeProjectDirectoryURL
                : projectWorkspaceManager.workspaceRootURL
            let candidate = baseURL.appendingPathComponent(rel).standardizedFileURL
            if FileManager.default.fileExists(atPath: candidate.path) {
                return candidate.path
            }
        }
        return nil
    }

    private func resizePanelPreservingTopEdge(_ panel: NSPanel, to newSize: NSSize) {
        let current = panel.frame
        guard abs(current.width - newSize.width) > 0.5 || abs(current.height - newSize.height) > 0.5 else {
            return
        }
        let topY = current.maxY
        let rightEdgeDelta = newSize.width - current.width
        var newX = current.origin.x
        var newY = topY - newSize.height

        if let screen = panel.screen ?? NSScreen.main {
            let visible = screen.visibleFrame.insetBy(dx: 8, dy: 8)
            if newX + newSize.width > visible.maxX {
                newX = max(visible.minX, min(visible.maxX - newSize.width, current.origin.x - rightEdgeDelta))
            }
            if newX < visible.minX {
                newX = visible.minX
            }
            if newY < visible.minY {
                newY = visible.minY
            }
            if newY + newSize.height > visible.maxY {
                newY = max(visible.minY, visible.maxY - newSize.height)
            }
        }

        let newFrame = NSRect(x: newX, y: newY, width: newSize.width, height: newSize.height)
        panel.setFrame(newFrame, display: true, animate: true)
    }

    private func saveTopLeftAnchoredOrigin(for panel: NSPanel) {
        let compactHeight = MiniHUDContextState.standby(
            mode: .hostMac,
            localMCPListening: false,
            tunnelConnected: false,
            killSwitchSymbol: ""
        ).preferredSize.height
        let topY = panel.frame.maxY
        let compactOrigin = NSPoint(x: panel.frame.origin.x, y: topY - compactHeight)
        defaults.set(Double(compactOrigin.x), forKey: Self.originXKey)
        defaults.set(Double(compactOrigin.y), forKey: Self.originYKey)
    }

    private func resolvedInitialOrigin(for size: NSSize) -> NSPoint {
        let fallbackScreen = NSScreen.main?.visibleFrame ?? NSRect(x: 80, y: 80, width: 1280, height: 800)
        let compactHeight = MiniHUDContextState.standby(
            mode: .hostMac,
            localMCPListening: false,
            tunnelConnected: false,
            killSwitchSymbol: ""
        ).preferredSize.height

        if defaults.object(forKey: Self.originXKey) != nil && defaults.object(forKey: Self.originYKey) != nil {
            let x = defaults.double(forKey: Self.originXKey)
            let savedCompactY = defaults.double(forKey: Self.originYKey)
            let topY = savedCompactY + compactHeight
            let candidate = NSRect(origin: NSPoint(x: x, y: topY - size.height), size: size)
            if let screen = NSScreen.screens.first(where: { $0.visibleFrame.intersects(candidate) }) {
                let visible = screen.visibleFrame.insetBy(dx: 8, dy: 8)
                let clampedX = min(max(candidate.origin.x, visible.minX), max(visible.minX, visible.maxX - size.width))
                let clampedY = min(max(candidate.origin.y, visible.minY), max(visible.minY, visible.maxY - size.height))
                return NSPoint(x: clampedX, y: clampedY)
            }
        }
        return NSPoint(
            x: fallbackScreen.maxX - size.width - 20,
            y: fallbackScreen.maxY - size.height - 20
        )
    }
}

private struct MiniSupervisionHUDView: View {
    @ObservedObject var controller: MiniSupervisionHUDController
    let policyStore: SupervisedGUIPolicyStore
    @ObservedObject var themeStore: ShermanStThemeStore
    @ObservedObject var screenPreviewModel: LiveScreenPreviewModel
    @ObservedObject var virtualDisplayManager: VirtualDisplayManager
    @ObservedObject var hudController: SupervisionHUDController
    @ObservedObject var telemetryModel: ExecutionTelemetryModel
    @ObservedObject var liveTerminalModel: LiveTerminalSessionModel
    @ObservedObject var connectionManager: ControlPlaneConnectionManager
    @ObservedObject var taskCompletionMonitor: TaskCompletionMonitor
    let approvalCenterModel: LocalApprovalCenterModel

    var body: some View {
        let state = controller.contextState
        let size = state.preferredSize

        Group {
            switch state {
            case .pendingApproval(let pendingCount, _):
                pendingApprovalCard(pendingCount: pendingCount)
            case .securityAlert(let stepID, let operation, let reason, let isSessionPaused):
                securityAlertCard(stepID: stepID, operation: operation, reason: reason, isSessionPaused: isSessionPaused)
            case .humanTakeover(let mode):
                humanTakeoverPill(mode: mode)
            case .activeGUI(let mode, let isPaused, let remainingTime, let actionSummary):
                activeGUICard(mode: mode, isPaused: isPaused, remainingTime: remainingTime, actionSummary: actionSummary)
            case .activeTerminal(let command, let workingDirName, let isRunning, let exitCode, let elapsedText, let sessionRemaining, let budgetText, let isSessionPaused):
                activeTerminalCard(
                    command: command,
                    workingDirName: workingDirName,
                    isRunning: isRunning,
                    exitCode: exitCode,
                    elapsedText: elapsedText,
                    sessionRemaining: sessionRemaining,
                    budgetText: budgetText,
                    isSessionPaused: isSessionPaused
                )
            case .activeFileOrApp(_, let operation, let verb, let targetSummary, let localPath, let isRunning):
                activeFileOrAppCard(operation: operation, verb: verb, targetSummary: targetSummary, localPath: localPath, isRunning: isRunning)
            case .taskCompleted(let event):
                taskCompletedCard(event: event)
            case .standby(let mode, let localMCP, let tunnel, let killSwitch):
                standbyPill(mode: mode, localMCP: localMCP, tunnel: tunnel, killSwitch: killSwitch)
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .background(ObsidianPalette.canvas.opacity(0.95), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(accentColor(for: state).opacity(borderOpacity(for: state)), lineWidth: borderWidth(for: state))
        )
        .shadow(color: accentColor(for: state).opacity(shadowOpacity(for: state)), radius: 10)
        .preferredColorScheme(ShermanStThemeStore.shared.preferredColorScheme)
        .animation(.spring(response: 0.28, dampingFraction: 0.84), value: state)
        .help("Sherman St Adaptive Mini HUD (\(controller.hotkeySymbol)) — drag to reposition; hover pauses auto-hide")
    }

    // MARK: - 1. Pending Approval

    @ViewBuilder
    private func pendingApprovalCard(pendingCount: Int) -> some View {
        let pendingChallenge = approvalCenterModel.pendingChallenges.first
        let uiMeta = pendingChallenge.flatMap { approvalCenterModel.metadata(for: $0.id) }
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "lock.shield.fill")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(ObsidianPalette.amber)
                if let challenge = pendingChallenge {
                    Text(ApprovalNotificationCoordinator.compactTitle(for: challenge))
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .lineLimit(1)
                } else {
                    Text("APPROVAL REQUIRED")
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                }
                Spacer()
                if let connName = uiMeta?.connectionDisplayName, !connName.isEmpty {
                    let targetLabel = uiMeta?.executionTargetBadge ?? "TARGET"
                    Text("\(connName) → \(targetLabel)")
                        .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(ObsidianPalette.cyan)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(ObsidianPalette.cyan.opacity(0.14), in: Capsule())
                        .lineLimit(1)
                } else if let badge = uiMeta?.executionTargetBadge {
                    Text(badge)
                        .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(ObsidianPalette.cyan)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(ObsidianPalette.cyan.opacity(0.14), in: Capsule())
                        .lineLimit(1)
                }
                if pendingCount > 1 {
                    Text("+\(pendingCount - 1) queued")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundStyle(ObsidianPalette.amber)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(ObsidianPalette.amber.opacity(0.18), in: Capsule())
                }
            }

            if let challenge = pendingChallenge {
                Text(ApprovalNotificationCoordinator.compactBody(for: challenge))
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .background(Color.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                HStack(spacing: 6) {
                    Button {
                        Task { await approvalCenterModel.decline(challengeID: challenge.id) }
                    } label: {
                        Label("Decline", systemImage: "xmark")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .buttonStyle(.obsidian(tint: ObsidianPalette.crimson, compact: true))
                    .help("Decline this operation")

                    Button {
                        controller.openModuleAction(.activityAndApprovals)
                    } label: {
                        Label("Inspect", systemImage: "doc.text.magnifyingglass")
                            .font(.system(size: 11))
                    }
                    .buttonStyle(.obsidian(compact: true))
                    .help("Open Activity & Approvals in Sherman St")

                    Spacer()

                    if uiMeta?.addToAllowlistAction != nil {
                        Button {
                            Task { await approvalCenterModel.approve(challengeID: challenge.id) }
                        } label: {
                            Text("Allow Once")
                                .font(.system(size: 10.5, weight: .semibold))
                        }
                        .buttonStyle(.obsidian(tint: ObsidianPalette.amber, compact: true))
                        .help("Approve this single action without adding to allowlist")

                        Button {
                            Task { await approvalCenterModel.approveAndAddToAllowlist(challengeID: challenge.id) }
                        } label: {
                            Text("Allow & Add")
                                .font(.system(size: 10.5, weight: .semibold))
                        }
                        .buttonStyle(.obsidian(tint: ObsidianPalette.emerald, prominent: true, compact: true))
                        .help("Approve and add this app to Sherman St's Allowlist")
                    } else {
                        Button {
                            Task { await approvalCenterModel.approve(challengeID: challenge.id) }
                        } label: {
                            Label("Approve", systemImage: "checkmark")
                                .font(.system(size: 11, weight: .semibold))
                        }
                        .buttonStyle(.obsidian(tint: ObsidianPalette.emerald, prominent: true, compact: true))
                        .help("Approve this operation locally")
                    }
                }
            }
        }
    }

    // MARK: - 2. Security Alert

    private func securityAlertCard(stepID: UUID, operation: String, reason: String, isSessionPaused: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                Image(systemName: "shield.slash.fill")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(ObsidianPalette.crimson)
                Text("SECURITY ALERT · \(operation)")
                    .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(ObsidianPalette.crimson)
                    .lineLimit(1)
                Spacer()
                Button {
                    controller.dismissSecurityAlert(stepID: stepID)
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Dismiss alert")
            }

            Text(reason)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(.primary.opacity(0.9))
                .lineLimit(2)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(ObsidianPalette.crimson.opacity(0.12), in: RoundedRectangle(cornerRadius: 7, style: .continuous))

            HStack(spacing: 8) {
                Button {
                    controller.openModuleAction(.activityAndApprovals)
                } label: {
                    Label("Inspect in Sherman St", systemImage: "magnifyingglass")
                        .font(.system(size: 10.5, weight: .semibold))
                }
                .buttonStyle(.obsidian(tint: ObsidianPalette.crimson, prominent: true, compact: true))
                .help("Open Activity & Approvals in Sherman St")

                if isSessionPaused {
                    Button("Resume") {
                        if hudController.isPaused { hudController.resumeSession() }
                        if hudController.isTerminalPaused { hudController.resumeTerminalSession() }
                        controller.dismissSecurityAlert(stepID: stepID)
                    }
                    .buttonStyle(.obsidian(tint: ObsidianPalette.emerald, compact: true))
                    .help("Resume paused supervision session")
                }

                Spacer()

                Button("Dismiss") {
                    controller.dismissSecurityAlert(stepID: stepID)
                }
                .buttonStyle(.obsidian(compact: true))
                .help("Dismiss this security alert")
            }
        }
    }

    // MARK: - 3. Human Takeover

    private func humanTakeoverPill(mode: ExecutionTargetMode) -> some View {
        HStack(spacing: 10) {
            ZStack {
                Circle()
                    .fill(ObsidianPalette.amber.opacity(0.18))
                    .frame(width: 34, height: 34)
                Image(systemName: "hand.raised.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(ObsidianPalette.amber)
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text("Human Takeover Active")
                        .font(.system(size: 11.5, weight: .bold))
                        .foregroundStyle(ObsidianPalette.amber)
                    Text(mode.displayName.uppercased())
                        .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                Text("AI GUI input paused · \(hudController.killSwitchSymbol) stops anytime")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            Button {
                controller.triggerTakeoverAction()
            } label: {
                Label("Hand Back to AI", systemImage: "arrow.uturn.forward.circle.fill")
                    .font(.system(size: 10.5, weight: .semibold))
            }
            .buttonStyle(.obsidian(tint: ObsidianPalette.emerald, prominent: true, compact: true))
            .help("Resume AI GUI supervision and log hand-back (⌘⇧H)")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - 4. Active GUI Live Screen Feed

    private func activeGUICard(
        mode: ExecutionTargetMode,
        isPaused: Bool,
        remainingTime: String,
        actionSummary: String
    ) -> some View {
        let previewImage: NSImage? = (mode == .virtualDisplay)
            ? (virtualDisplayManager.liveFrameImage ?? screenPreviewModel.latestImage)
            : screenPreviewModel.latestImage

        return VStack(spacing: 7) {
            GeometryReader { geo in
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.black.opacity(0.65))

                    if let previewImage {
                        Image(nsImage: previewImage)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(maxWidth: geo.size.width, maxHeight: geo.size.height)
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    } else {
                        VStack(spacing: 4) {
                            Image(systemName: mode.sfSymbol)
                                .font(.title3)
                                .foregroundStyle(mode.modeAccentColor)
                            Text("Waiting for \(mode.displayName) frame…")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }

                    if let reticle = telemetryModel.activeReticle,
                       reticle.logicalSize.width > 1,
                       reticle.logicalSize.height > 1 {
                        let normX = min(max(reticle.point.x / reticle.logicalSize.width, 0), 1)
                        let normY = min(max(reticle.point.y / reticle.logicalSize.height, 0), 1)
                        let rx = normX * geo.size.width
                        let ry = normY * geo.size.height
                        ZStack {
                            Circle()
                                .stroke(ObsidianPalette.cyan.opacity(0.9), lineWidth: 1.8)
                                .frame(width: 22, height: 22)
                            Circle()
                                .fill(ObsidianPalette.cyan)
                                .frame(width: 5, height: 5)
                        }
                        .position(x: rx, y: ry)
                        .allowsHitTesting(false)
                    }
                }
                .overlay(alignment: .topLeading) {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(isPaused ? ObsidianPalette.amber : ObsidianPalette.emerald)
                            .frame(width: 6, height: 6)
                        if let scope = hudController.activeScopeID {
                            Text("\(scope.connectionID.displayName) → \(scope.targetID.displayName)".uppercased())
                                .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                                .lineLimit(1)
                        } else {
                            Text(mode.displayName.uppercased())
                                .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                        }
                        Text(isPaused ? "PAUSED · \(remainingTime)" : remainingTime)
                            .font(.system(size: 8.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(ObsidianPalette.canvas.opacity(0.84), in: Capsule())
                    .padding(6)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(mode.modeAccentColor.opacity(0.35), lineWidth: 1)
            )

            HStack(spacing: 6) {
                Text(actionSummary)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 4)

                Button {
                    if isPaused { hudController.resumeSession() } else { hudController.pauseSession() }
                } label: {
                    Image(systemName: isPaused ? "play.fill" : "pause.fill")
                        .font(.system(size: 10))
                }
                .buttonStyle(.obsidian(tint: isPaused ? ObsidianPalette.emerald : ObsidianPalette.amber, compact: true))
                .help(isPaused ? "Resume Supervised GUI Session" : "Pause Supervised GUI Session")

                Button {
                    controller.triggerTakeoverAction()
                } label: {
                    Image(systemName: "hand.raised.fill")
                        .font(.system(size: 10))
                }
                .buttonStyle(.obsidian(tint: ObsidianPalette.amber, compact: true))
                .help("Take Over GUI control (⌘⇧H)")

                Button {
                    hudController.stopSession()
                } label: {
                    Image(systemName: "stop.fill")
                        .font(.system(size: 10))
                }
                .buttonStyle(.obsidian(tint: ObsidianPalette.crimson, compact: true))
                .help("Stop Supervised GUI Session (\(hudController.killSwitchSymbol))")

                Button {
                    controller.openModuleAction(.screenFeed)
                } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 10))
                }
                .buttonStyle(.obsidian(compact: true))
                .help("Expand Sherman St to Live Screen Feed")
            }
        }
    }

    // MARK: - 5. Active Terminal Card

    private func activeTerminalCard(
        command: String,
        workingDirName: String,
        isRunning: Bool,
        exitCode: Int32?,
        elapsedText: String,
        sessionRemaining: String?,
        budgetText: String?,
        isSessionPaused: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Image(systemName: "terminal.fill")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(ObsidianPalette.teal)
                Text(command)
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.tail)
                if let termScope = hudController.activeTerminalScopeID {
                    Text("\(termScope.connectionID.displayName) → \(termScope.targetID.displayName)")
                        .font(.system(size: 8, weight: .bold, design: .monospaced))
                        .foregroundStyle(ObsidianPalette.teal)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(ObsidianPalette.teal.opacity(0.14), in: Capsule())
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                Text(workingDirName)
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Text(isRunning ? elapsedText : (exitCode == 0 ? "exit 0 · \(elapsedText)" : "exit \(exitCode ?? -1)"))
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundStyle(isRunning ? ObsidianPalette.teal : (exitCode == 0 ? ObsidianPalette.emerald : ObsidianPalette.crimson))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(ObsidianPalette.hoverFill, in: Capsule())
            }

            ScrollViewReader { proxy in
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: 3) {
                        if !liveTerminalModel.stdoutText.isEmpty {
                            Text(String(liveTerminalModel.stdoutText.suffix(2_400)))
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(ObsidianPalette.primaryText)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                        }
                        if !liveTerminalModel.stderrText.isEmpty {
                            Text(String(liveTerminalModel.stderrText.suffix(1_200)))
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(ObsidianPalette.crimson.opacity(0.95))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                        }
                        if liveTerminalModel.stdoutText.isEmpty && liveTerminalModel.stderrText.isEmpty {
                            Text(isRunning ? "Streaming output…" : "No terminal output produced.")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                        Color.clear
                            .frame(height: 1)
                            .id("mini-hud-terminal-tail")
                    }
                    .padding(7)
                }
                .onChange(of: liveTerminalModel.stdoutText.count + liveTerminalModel.stderrText.count) { _, _ in
                    proxy.scrollTo("mini-hud-terminal-tail", anchor: .bottom)
                }
                .onAppear {
                    proxy.scrollTo("mini-hud-terminal-tail", anchor: .bottom)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(red: 0.024, green: 0.035, blue: 0.055), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(ObsidianPalette.teal.opacity(0.28), lineWidth: 1)
            )

            HStack(spacing: 6) {
                if let sessionRemaining {
                    let budgetSuffix = budgetText.map { " · \($0) cmds" } ?? ""
                    Text(isSessionPaused ? "Paused \(sessionRemaining)\(budgetSuffix)" : "Session \(sessionRemaining)\(budgetSuffix)")
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(isSessionPaused ? ObsidianPalette.amber : .secondary)
                        .lineLimit(1)
                } else {
                    Text(isRunning ? "Process live" : "Process finished")
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                }

                Spacer()

                if isRunning {
                    Button {
                        liveTerminalModel.stopRunningCommand()
                    } label: {
                        Label("Stop Process", systemImage: "stop.fill")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .buttonStyle(.obsidian(tint: ObsidianPalette.crimson, prominent: true, compact: true))
                    .help("Terminate the running terminal command")
                }

                if hudController.activeTerminalSession != nil {
                    Button {
                        if isSessionPaused { hudController.resumeTerminalSession() } else { hudController.pauseTerminalSession() }
                    } label: {
                        Image(systemName: isSessionPaused ? "play.fill" : "pause.fill")
                            .font(.system(size: 10))
                    }
                    .buttonStyle(.obsidian(tint: ObsidianPalette.teal, compact: true))
                    .help(isSessionPaused ? "Resume Supervised Terminal Session" : "Pause Supervised Terminal Session")
                }

                Button {
                    controller.openModuleAction(.terminal)
                } label: {
                    Label("Open Terminal", systemImage: "arrow.up.right.square")
                        .font(.system(size: 10, weight: .semibold))
                }
                .buttonStyle(.obsidian(compact: true))
                .help("Open Structured Terminal inside Sherman St")
            }
        }
    }

    // MARK: - 6. Active File or App Card

    private func activeFileOrAppCard(
        operation: String,
        verb: String,
        targetSummary: String,
        localPath: String?,
        isRunning: Bool
    ) -> some View {
        let symbol = MiniHUDContextState.fileOrAppDescriptor(for: operation)?.symbolName ?? "doc.fill"
        let accent = Color(red: 0.44, green: 0.56, blue: 0.98)

        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(accent)
                Text("\(verb)…")
                    .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(accent)
                Text(targetSummary)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                if isRunning {
                    ProgressView()
                        .controlSize(.mini)
                } else {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(ObsidianPalette.emerald)
                }
            }

            HStack(spacing: 8) {
                if let localPath {
                    Text(URL(fileURLWithPath: localPath).lastPathComponent)
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                } else {
                    Text(operation)
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if let localPath {
                    Button {
                        controller.revealLocalPathInFinder(localPath)
                    } label: {
                        Label("Reveal in Finder", systemImage: "folder")
                            .font(.system(size: 10))
                    }
                    .buttonStyle(.obsidian(compact: true))
                    .help("Reveal this file in macOS Finder")
                }
                Button {
                    controller.openModuleAction(.projectsAndFiles)
                } label: {
                    Label("Open Projects & Files", systemImage: "folder.fill.badge.gearshape")
                        .font(.system(size: 10, weight: .semibold))
                }
                .buttonStyle(.obsidian(tint: accent, prominent: true, compact: true))
                .help("Open // PROJECTS & FILES in Sherman St")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
    }

    // MARK: - 7. Task Completed Card

    private func taskCompletedCard(event: TaskCompletionEvent?) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "checkmark.seal.fill")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(ObsidianPalette.emerald)
                Text("AI TASK COMPLETED")
                    .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(ObsidianPalette.emerald)
                Spacer()
                Button {
                    controller.dismissCompletionCard()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Dismiss completion notice")
            }

            if let event {
                VStack(alignment: .leading, spacing: 3) {
                    Text("\(event.projectName) · \(event.runTitle)")
                        .font(.system(size: 11.5, weight: .semibold))
                        .lineLimit(1)
                    Text("\(event.stepCount) steps completed in \(event.formattedDuration)")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(ObsidianPalette.emerald.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            } else {
                Text("Run finished cleanly. Inspect screenshots, trace.json, and logs in Sherman St.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            }

            HStack(spacing: 8) {
                Button {
                    controller.openCompletedRunAction()
                } label: {
                    Label("Open Run in Sherman St", systemImage: "play.rectangle.on.rectangle")
                        .font(.system(size: 10.5, weight: .semibold))
                }
                .buttonStyle(.obsidian(tint: ObsidianPalette.emerald, prominent: true, compact: true))
                .help("Load completed run into Execution Matrix & Replay Deck")

                Spacer()

                Button("Dismiss") {
                    controller.dismissCompletionCard()
                }
                .buttonStyle(.obsidian(compact: true))
                .help("Dismiss completion notice")
            }
        }
    }

    // MARK: - 8. Standby Quick-Status Pill

    private func standbyPill(
        mode: ExecutionTargetMode,
        localMCP: Bool,
        tunnel: Bool,
        killSwitch: String
    ) -> some View {
        let connectionSummary: String = switch (localMCP, tunnel) {
        case (true, true): "Local MCP + Tunnel Live"
        case (true, false): "Local MCP Ready"
        case (false, true): "OpenAI Tunnel Connected"
        case (false, false): "Endpoints Idle"
        }

        return HStack(spacing: 10) {
            ZStack {
                Circle()
                    .fill((localMCP || tunnel) ? ObsidianPalette.cyan.opacity(0.16) : ObsidianPalette.hoverFill)
                    .frame(width: 34, height: 34)
                Image(systemName: mode.sfSymbol)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(mode.modeAccentColor)
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Circle()
                        .fill((localMCP || tunnel) ? ObsidianPalette.emerald : .secondary)
                        .frame(width: 6, height: 6)
                    Text(mode.displayName.uppercased())
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(mode.modeAccentColor)
                    if policyStore.effectiveMiniHUDHotkey != nil {
                        Text(controller.hotkeySymbol)
                            .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(ObsidianPalette.hoverFill, in: Capsule())
                    }
                }
                Text("\(connectionSummary) · Kill \(killSwitch)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            Button {
                controller.expandMainWindowAction()
            } label: {
                Text("Open")
                    .font(.system(size: 10.5, weight: .semibold))
            }
            .buttonStyle(.obsidian(tint: mode.modeAccentColor, prominent: true, compact: true))
            .help("Open Sherman St workspace")

            Button {
                controller.hide()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10))
            }
            .buttonStyle(.obsidian(compact: true))
            .help("Hide Mini HUD (\(controller.hotkeySymbol))")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Appearance Helpers

    private func accentColor(for state: MiniHUDContextState) -> Color {
        switch state {
        case .pendingApproval, .humanTakeover: return ObsidianPalette.amber
        case .securityAlert: return ObsidianPalette.crimson
        case .activeGUI(let mode, let isPaused, _, _):
            return isPaused ? ObsidianPalette.amber : (mode == .hostMac ? ObsidianPalette.amber : ObsidianPalette.cyan)
        case .activeTerminal(_, _, _, _, _, _, _, let isPaused):
            return isPaused ? ObsidianPalette.amber : ObsidianPalette.teal
        case .activeFileOrApp:
            return Color(red: 0.44, green: 0.56, blue: 0.98)
        case .taskCompleted:
            return ObsidianPalette.emerald
        case .standby:
            return ObsidianPalette.cyan
        }
    }

    private func borderOpacity(for state: MiniHUDContextState) -> Double {
        switch state {
        case .pendingApproval, .securityAlert, .taskCompleted: return 0.85
        case .standby: return 0.28
        default: return 0.62
        }
    }

    private func borderWidth(for state: MiniHUDContextState) -> CGFloat {
        switch state {
        case .pendingApproval, .securityAlert, .taskCompleted: return 1.6
        default: return 1.0
        }
    }

    private func shadowOpacity(for state: MiniHUDContextState) -> Double {
        switch state {
        case .pendingApproval, .securityAlert, .taskCompleted: return 0.32
        case .standby: return 0.08
        default: return 0.20
        }
    }
}
