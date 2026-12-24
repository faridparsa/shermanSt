import AppKit
import CoreGraphics
import SwiftUI
import ShermanStCore

@MainActor
final class SupervisionHUDController: ObservableObject {
    @Published private(set) var activeSession: SupervisedGUISessionSnapshot?
    @Published private(set) var activeScopeID: ProfileScopeID? = nil
    @Published private(set) var remainingTimeText: String = "00:00"
    @Published private(set) var lastActionSummary: String = "Supervised GUI session ready"
    @Published private(set) var isPaused: Bool = false
    @Published private(set) var killSwitchSymbol: String = SupervisedGUIPolicyStore.shared.effectiveKillSwitchDisplaySymbol
    @Published private(set) var activeTerminalSession: SupervisedTerminalSessionSnapshot?
    @Published private(set) var activeTerminalScopeID: ProfileScopeID? = nil
    @Published private(set) var terminalRemainingTimeText: String = "00:00"
    @Published private(set) var isTerminalPaused: Bool = false
    @Published private(set) var isRecordingSession: Bool = false
    @Published private(set) var isRecordingAudio: Bool = false
    @Published private(set) var recordingElapsedSeconds: Int = 0

    private let authority: CanonicalCommitAuthority
    private let activityLog: LocalActivityLog
    private var hudPanel: NSPanel?
    private var borderWindow: NSWindow?
    private var clickRingWindows: [NSWindow] = []
    private var countdownTimer: Timer?
    private var globalKeyMonitor: Any?
    private var localKeyMonitor: Any?
    private var shortcutObserver: NSObjectProtocol?
    var onEmergencyKillSwitch: (@Sendable () -> Void)?

    init(authority: CanonicalCommitAuthority, activityLog: LocalActivityLog) {
        self.authority = authority
        self.activityLog = activityLog
        self.shortcutObserver = NotificationCenter.default.addObserver(
            forName: SupervisedGUIPolicyStore.killSwitchDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let updated = SupervisedGUIPolicyStore.shared.effectiveKillSwitchDisplaySymbol
                if self.killSwitchSymbol != updated {
                    self.killSwitchSymbol = updated
                }
            }
        }
    }

    var clickThroughOverlayWindowNumbers: Set<Int> {
        var ids = Set<Int>()
        if let borderWindow {
            ids.insert(borderWindow.windowNumber)
        }
        for ring in clickRingWindows {
            ids.insert(ring.windowNumber)
        }
        return ids
    }

    func installEmergencyKillSwitchMonitor() {
        guard globalKeyMonitor == nil && localKeyMonitor == nil else { return }
        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard Self.isEmergencyKillSwitchEvent(event) else { return }
            Task { @MainActor [weak self] in
                self?.triggerEmergencyKillSwitch()
            }
        }
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if Self.isEmergencyKillSwitchEvent(event) {
                Task { @MainActor [weak self] in
                    self?.triggerEmergencyKillSwitch()
                }
                return nil
            }
            return event
        }
    }

    func uninstallEmergencyKillSwitchMonitor() {
        if let globalKeyMonitor {
            NSEvent.removeMonitor(globalKeyMonitor)
            self.globalKeyMonitor = nil
        }
        if let localKeyMonitor {
            NSEvent.removeMonitor(localKeyMonitor)
            self.localKeyMonitor = nil
        }
    }

    nonisolated private static func isEmergencyKillSwitchEvent(_ event: NSEvent) -> Bool {
        SupervisedGUIPolicyStore.shared.effectiveKillSwitchShortcutForMatching?.matches(event) ?? false
    }

    func syncWithAuthority(scopeID: ProfileScopeID? = nil, actionSummary: String? = nil) {
        let currentSymbol = SupervisedGUIPolicyStore.shared.effectiveKillSwitchDisplaySymbol
        if killSwitchSymbol != currentSymbol {
            killSwitchSymbol = currentSymbol
        }
        if let actionSummary, !actionSummary.isEmpty, lastActionSummary != actionSummary {
            lastActionSummary = actionSummary
        }
        let now = Date()
        let allGUISessions = authority.activeGUISessionsByScope(now: now)
        let resolvedGUIScope = scopeID ?? activeScopeID ?? allGUISessions.keys.first
        let snapshot: SupervisedGUISessionSnapshot?
        if let resolvedGUIScope, let matched = allGUISessions[resolvedGUIScope] {
            snapshot = matched
            activeScopeID = resolvedGUIScope
        } else if let firstPair = allGUISessions.sorted(by: { $0.key.rawValue < $1.key.rawValue }).first {
            snapshot = firstPair.value
            activeScopeID = firstPair.key
        } else {
            snapshot = nil
            activeScopeID = nil
        }
        if activeSession != snapshot {
            activeSession = snapshot
        }
        let paused = snapshot?.isPaused ?? false
        if isPaused != paused {
            isPaused = paused
        }

        let allTerminalSessions = authority.activeTerminalSessionsByScope(now: now)
        let resolvedTermScope = scopeID ?? activeTerminalScopeID ?? allTerminalSessions.keys.first
        let terminalSnapshot: SupervisedTerminalSessionSnapshot?
        if let resolvedTermScope, let matched = allTerminalSessions[resolvedTermScope] {
            terminalSnapshot = matched
            activeTerminalScopeID = resolvedTermScope
        } else if let firstPair = allTerminalSessions.sorted(by: { $0.key.rawValue < $1.key.rawValue }).first {
            terminalSnapshot = firstPair.value
            activeTerminalScopeID = firstPair.key
        } else {
            terminalSnapshot = nil
            activeTerminalScopeID = nil
        }
        if activeTerminalSession != terminalSnapshot {
            activeTerminalSession = terminalSnapshot
        }
        let termPaused = terminalSnapshot?.isPaused ?? false
        if isTerminalPaused != termPaused {
            isTerminalPaused = termPaused
        }
        if let terminalSnapshot {
            let rem = Int(ceil(terminalSnapshot.remainingSeconds(at: now)))
            let formatted = String(format: "%02d:%02d", rem / 60, rem % 60)
            if terminalRemainingTimeText != formatted {
                terminalRemainingTimeText = formatted
            }
        } else if terminalRemainingTimeText != "00:00" {
            terminalRemainingTimeText = "00:00"
        }

        if let snapshot {
            if snapshot.isPaused {
                IsolatedInputHoldReleaser.shared.releaseAllHolds(for: scopeID)
            } else {
                IsolatedInputHoldReleaser.shared.releaseExpiredHolds(now: now)
            }
            updateCountdownText(for: snapshot)
            installEmergencyKillSwitchMonitor()
            showOverlaysIfNeeded()
            startCountdownTimerIfNeeded()
        } else if isRecordingSession {
            if remainingTimeText != "00:00" {
                remainingTimeText = "00:00"
            }
            installEmergencyKillSwitchMonitor()
            showOverlaysIfNeeded()
            startCountdownTimerIfNeeded()
        } else {
            IsolatedInputHoldReleaser.shared.releaseAllHolds(for: scopeID)
            if remainingTimeText != "00:00" {
                remainingTimeText = "00:00"
            }
            uninstallEmergencyKillSwitchMonitor()
            hideOverlays()
            if terminalSnapshot != nil {
                startCountdownTimerIfNeeded()
            } else {
                stopCountdownTimer()
            }
        }
    }

    func updateRecordingStatus(isRecording: Bool, includeAudio: Bool, elapsedSeconds: Int) {
        if isRecordingSession != isRecording { isRecordingSession = isRecording }
        if isRecordingAudio != includeAudio { isRecordingAudio = includeAudio }
        if recordingElapsedSeconds != elapsedSeconds { recordingElapsedSeconds = elapsedSeconds }
        syncWithAuthority()
    }

    func startLocalTerminalSession(scopeID: ProfileScopeID? = nil) {
        let targetScope = scopeID ?? activeTerminalScopeID ?? .defaultScope
        let duration = SupervisedGUIPolicyStore.shared.terminalSessionDuration
        let effectiveDuration: SupervisedTerminalSessionDuration = duration.isSessionModeEnabled ? duration : .tenMinutes
        let budget = SupervisedGUIPolicyStore.shared.terminalCommandBudget.limitCount
        if authority.startLocalTerminalSession(scopeID: targetScope, duration: effectiveDuration, commandBudget: budget, now: Date()) != nil {
            activeTerminalScopeID = targetScope
            activityLog.record(
                transport: .localUI,
                operation: "terminal.session.start",
                targetSummary: effectiveDuration.displayName,
                outcome: .succeeded,
                detail: "User started a \(effectiveDuration.longDisplayName) Supervised Terminal Session.",
                connectionIDRaw: targetScope.connectionID.rawValue,
                connectionDisplayName: targetScope.connectionID.displayName,
                targetIDRaw: targetScope.targetID.rawValue,
                targetDisplayName: targetScope.targetID.displayName
            )
        }
        syncWithAuthority(scopeID: targetScope)
    }

    func pauseTerminalSession(scopeID: ProfileScopeID? = nil) {
        let targetScope = scopeID ?? activeTerminalScopeID ?? .defaultScope
        InteractivePTYSessionManager.shared.terminateAll(for: targetScope)
        if authority.pauseTerminalSession(scopeID: targetScope, now: Date()) {
            activityLog.record(
                transport: .localUI,
                operation: "terminal.session.pause",
                targetSummary: "Terminal Session",
                outcome: .succeeded,
                detail: "User paused Supervised Terminal Session.",
                connectionIDRaw: targetScope.connectionID.rawValue,
                connectionDisplayName: targetScope.connectionID.displayName,
                targetIDRaw: targetScope.targetID.rawValue,
                targetDisplayName: targetScope.targetID.displayName
            )
        }
        syncWithAuthority(scopeID: targetScope)
    }

    func resumeTerminalSession(scopeID: ProfileScopeID? = nil) {
        let targetScope = scopeID ?? activeTerminalScopeID ?? .defaultScope
        if authority.resumeTerminalSession(scopeID: targetScope, now: Date()) {
            activityLog.record(
                transport: .localUI,
                operation: "terminal.session.resume",
                targetSummary: "Terminal Session",
                outcome: .succeeded,
                detail: "User resumed Supervised Terminal Session.",
                connectionIDRaw: targetScope.connectionID.rawValue,
                connectionDisplayName: targetScope.connectionID.displayName,
                targetIDRaw: targetScope.targetID.rawValue,
                targetDisplayName: targetScope.targetID.displayName
            )
        }
        syncWithAuthority(scopeID: targetScope)
    }

    func stopTerminalSession(scopeID: ProfileScopeID? = nil) {
        let targetScope = scopeID ?? activeTerminalScopeID
        if let targetScope {
            InteractivePTYSessionManager.shared.terminateAll(for: targetScope)
        } else {
            InteractivePTYSessionManager.shared.terminateAll()
        }
        if authority.revokeTerminalSession(scopeID: targetScope) {
            activityLog.record(
                transport: .localUI,
                operation: "terminal.session.stop",
                targetSummary: "Terminal Session",
                outcome: .succeeded,
                detail: "User stopped Supervised Terminal Session."
            )
        }
        syncWithAuthority()
    }

    func pauseSession(scopeID: ProfileScopeID? = nil) {
        let targetScope = scopeID ?? activeScopeID ?? .defaultScope
        IsolatedInputHoldReleaser.shared.releaseAllHolds(for: targetScope)
        Task { @MainActor in
            await SessionRecordingService.shared.stopAll(reason: "Session paused")
        }
        if authority.pauseGUISession(scopeID: targetScope, now: Date()) {
            activityLog.record(
                transport: .localUI,
                operation: "gui.session.pause",
                targetSummary: "Supervision HUD",
                outcome: .succeeded,
                detail: "User paused Supervised GUI Session from HUD.",
                connectionIDRaw: targetScope.connectionID.rawValue,
                connectionDisplayName: targetScope.connectionID.displayName,
                targetIDRaw: targetScope.targetID.rawValue,
                targetDisplayName: targetScope.targetID.displayName
            )
        }
        syncWithAuthority(scopeID: targetScope, actionSummary: "Session paused by user")
    }

    func resumeSession(scopeID: ProfileScopeID? = nil) {
        let targetScope = scopeID ?? activeScopeID ?? .defaultScope
        if authority.resumeGUISession(scopeID: targetScope, now: Date()) {
            activityLog.record(
                transport: .localUI,
                operation: "gui.session.resume",
                targetSummary: "Supervision HUD",
                outcome: .succeeded,
                detail: "User resumed Supervised GUI Session from HUD.",
                connectionIDRaw: targetScope.connectionID.rawValue,
                connectionDisplayName: targetScope.connectionID.displayName,
                targetIDRaw: targetScope.targetID.rawValue,
                targetDisplayName: targetScope.targetID.displayName
            )
        }
        syncWithAuthority(scopeID: targetScope, actionSummary: "Session resumed")
    }

    func stopSession(scopeID: ProfileScopeID? = nil) {
        let targetScope = scopeID ?? activeScopeID
        IsolatedInputHoldReleaser.shared.releaseAllHolds(for: targetScope)
        ScopedPortForwardingManager.shared.closeAll(reason: "Supervision session stopped")
        Task { @MainActor in
            await SessionRecordingService.shared.stopAll(reason: "Session stopped")
        }
        let revoked = authority.revokeGUISession(scopeID: targetScope)
        if revoked {
            activityLog.record(
                transport: .localUI,
                operation: "gui.session.stop",
                targetSummary: "Supervision HUD",
                outcome: .succeeded,
                detail: "User stopped Supervised GUI Session."
            )
        }
        syncWithAuthority(actionSummary: "Session stopped")
    }

    func triggerEmergencyKillSwitch() {
        IsolatedInputHoldReleaser.shared.releaseAllHolds(for: nil)
        InteractivePTYSessionManager.shared.terminateAll()
        ScopedPortForwardingManager.shared.closeAll(reason: "Emergency Kill-Switch")
        Task { @MainActor in
            await SessionRecordingService.shared.stopAll(reason: "Emergency Kill-Switch")
            await BrowserDOMBridgeService.shared.terminateAllManagedBrowsers()
        }
        let symbol = SupervisedGUIPolicyStore.shared.effectiveKillSwitchShortcut.displaySymbol
        let revoked = authority.revokeGUISession()
        let revokedTerm = authority.revokeTerminalSession()
        onEmergencyKillSwitch?()
        if revoked || revokedTerm {
            activityLog.record(
                transport: .localUI,
                operation: "gui.kill_switch",
                targetSummary: symbol,
                outcome: .blocked,
                detail: "Emergency kill-switch (\(symbol)) immediately terminated active supervision."
            )
        }
        syncWithAuthority(actionSummary: "Killed via \(symbol)")
    }

    func showActionIndicator(at quartzPoint: CGPoint?, summary: String) {
        syncWithAuthority(actionSummary: summary)
        guard let quartzPoint else { return }
        guard let mainBounds = NSScreen.screens.first?.frame ?? Optional(CGDisplayBounds(CGMainDisplayID())) else {
            return
        }
        let ringSize: CGFloat = 60
        let appKitY = mainBounds.height - quartzPoint.y
        let rect = CGRect(
            x: quartzPoint.x - ringSize / 2,
            y: appKitY - ringSize / 2,
            width: ringSize,
            height: ringSize
        )

        let ringWindow = NSWindow(
            contentRect: rect,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        ringWindow.isOpaque = false
        ringWindow.backgroundColor = .clear
        ringWindow.hasShadow = false
        ringWindow.ignoresMouseEvents = true
        ringWindow.level = .floating
        ringWindow.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        ringWindow.contentView = NSHostingView(rootView: ActionClickRingView())
        ringWindow.orderFrontRegardless()
        clickRingWindows.append(ringWindow)

        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.55
            ringWindow.animator().alphaValue = 0.0
        }, completionHandler: { [weak self, weak ringWindow] in
            Task { @MainActor [weak self, weak ringWindow] in
                guard let ringWindow else { return }
                ringWindow.orderOut(nil)
                self?.clickRingWindows.removeAll { $0 === ringWindow }
            }
        })
    }

    private func startCountdownTimerIfNeeded() {
        guard countdownTimer == nil else { return }
        countdownTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.syncWithAuthority()
            }
        }
    }

    private func stopCountdownTimer() {
        countdownTimer?.invalidate()
        countdownTimer = nil
    }

    private func updateCountdownText(for snapshot: SupervisedGUISessionSnapshot) {
        let remaining = Int(ceil(snapshot.remainingSeconds(at: Date())))
        let mins = remaining / 60
        let secs = remaining % 60
        remainingTimeText = String(format: "%02d:%02d", mins, secs)
    }

    private func showOverlaysIfNeeded() {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }

        if borderWindow == nil {
            let border = NSWindow(
                contentRect: screen.frame,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            border.isOpaque = false
            border.backgroundColor = .clear
            border.hasShadow = false
            border.ignoresMouseEvents = true
            border.level = .floating
            border.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
            border.contentView = NSHostingView(rootView: ScreenEdgeBorderView(controller: self))
            border.orderFrontRegardless()
            borderWindow = border
        }

        if hudPanel == nil {
            let panelWidth: CGFloat = 540
            let panelHeight: CGFloat = 46
            let originX = screen.visibleFrame.midX - panelWidth / 2
            let originY = screen.visibleFrame.maxY - panelHeight - 10
            let panel = NSPanel(
                contentRect: CGRect(x: originX, y: originY, width: panelWidth, height: panelHeight),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = true
            panel.level = .floating
            panel.hidesOnDeactivate = false
            panel.ignoresMouseEvents = false
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
            panel.contentView = NSHostingView(rootView: SupervisionHUDContentView(controller: self))
            panel.orderFrontRegardless()
            hudPanel = panel
        }
    }

    private func hideOverlays() {
        hudPanel?.orderOut(nil)
        hudPanel = nil
        borderWindow?.orderOut(nil)
        borderWindow = nil
    }
}

private struct SupervisionHUDContentView: View {
    @ObservedObject var controller: SupervisionHUDController

    var body: some View {
        HStack(spacing: 12) {
            if controller.isRecordingSession {
                HStack(spacing: 5) {
                    Circle()
                        .fill(ObsidianPalette.crimson)
                        .frame(width: 8, height: 8)
                    Text(controller.isRecordingAudio ? "REC + AUDIO" : "REC")
                        .font(.caption.weight(.bold).monospaced())
                        .foregroundStyle(ObsidianPalette.crimson)
                        .lineLimit(1)
                    Text(String(format: "%02d:%02d", controller.recordingElapsedSeconds / 60, controller.recordingElapsedSeconds % 60))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(ObsidianPalette.crimson.opacity(0.16), in: Capsule())
                .overlay(Capsule().strokeBorder(ObsidianPalette.crimson.opacity(0.55), lineWidth: 1))
            }

            Circle()
                .fill(controller.isPaused ? Color.orange : Color.green)
                .frame(width: 10, height: 10)

            Text(controller.activeSession == nil && controller.isRecordingSession ? "RECORDING" : (controller.isPaused ? "PAUSED" : "GUI LIVE"))
                .font(.caption.weight(.bold).monospaced())
                .foregroundStyle(controller.isPaused ? .orange : (controller.isRecordingSession && controller.activeSession == nil ? ObsidianPalette.crimson : .green))
                .lineLimit(1)

            if controller.activeSession != nil {
                Text(controller.remainingTimeText)
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.primary)
            }

            Divider()
                .frame(height: 18)

            Text(controller.lastActionSummary)
                .font(.caption.monospaced())
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: 210, alignment: .leading)

            Spacer(minLength: 4)

            if controller.isRecordingSession {
                Button("Stop Rec") {
                    Task { @MainActor in
                        _ = await SessionRecordingService.shared.stopRecording(reason: "Stopped from HUD")
                    }
                }
                .buttonStyle(.obsidian(tint: ObsidianPalette.crimson, compact: true))
            }

            if controller.activeSession != nil {
                if controller.isPaused {
                    Button("Resume") {
                        controller.resumeSession()
                    }
                    .buttonStyle(.obsidian(tint: ObsidianPalette.emerald, prominent: true, compact: true))
                } else {
                    Button("Pause") {
                        controller.pauseSession()
                    }
                    .buttonStyle(.obsidian(tint: ObsidianPalette.amber, compact: true))
                }

                Button("Stop") {
                    controller.stopSession()
                }
                .buttonStyle(.obsidian(tint: ObsidianPalette.crimson, prominent: true, compact: true))
            }

            Text(controller.killSwitchSymbol)
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(ObsidianPalette.canvas.opacity(0.90), in: Capsule())
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(controller.isPaused ? ObsidianPalette.amber.opacity(0.65) : ObsidianPalette.emerald.opacity(0.65), lineWidth: 1.5)
        )
        .preferredColorScheme(ShermanStThemeStore.shared.preferredColorScheme)
    }
}

private struct ScreenEdgeBorderView: View {
    @ObservedObject var controller: SupervisionHUDController

    var body: some View {
        RoundedRectangle(cornerRadius: 10)
            .strokeBorder(
                controller.isPaused ? Color.orange.opacity(0.45) : Color.green.opacity(0.45),
                lineWidth: 4
            )
            .ignoresSafeArea()
    }
}

private struct ActionClickRingView: View {
    var body: some View {
        ZStack {
            Circle()
                .fill(Color.accentColor.opacity(0.20))
            Circle()
                .strokeBorder(Color.accentColor, lineWidth: 3)
        }
        .padding(4)
    }
}
