import AppKit
import Foundation
import ShermanStCore
import UserNotifications

struct TaskCompletionEvent: Identifiable, Equatable, Sendable {
    let id = UUID()
    let projectName: String
    let runTitle: String
    let stepCount: Int
    let durationSeconds: TimeInterval
    let completedAt: Date

    var formattedDuration: String {
        if durationSeconds < 1 {
            return String(format: "%.0fms", durationSeconds * 1000)
        }
        if durationSeconds < 60 {
            return String(format: "%.1fs", durationSeconds)
        }
        let mins = Int(durationSeconds) / 60
        let secs = Int(durationSeconds) % 60
        return String(format: "%dm %02ds", mins, secs)
    }
}

/// Detects when an active AI tool burst finishes across Local MCP or OpenAI Secure Tunnel
/// without fabricated timers. Emits non-blocking in-app toast, optional
/// `UNUserNotificationCenter` notification, Mini HUD emerald pulse, and background Dock attention.
@MainActor
final class TaskCompletionMonitor: ObservableObject {
    static let cooldownDefaultsKey = "taskCompletion.idleCooldownSeconds"
    static let chimeDefaultsKey = "taskCompletion.playChime"
    static let systemNotificationDefaultsKey = "taskCompletion.systemNotificationsEnabled"
    static let cooldownOptions: [Double] = [3, 5, 8, 15, 30]

    @Published private(set) var inFlightToolCalls: Int = 0
    @Published private(set) var activeBurstStepCount: Int = 0
    @Published private(set) var burstStartedAt: Date?
    @Published private(set) var lastToolCompletedAt: Date?
    @Published private(set) var activeCompletionBanner: TaskCompletionEvent?
    @Published private(set) var miniHUDCompletionPulseActive: Bool = false

    @Published var idleCooldownSeconds: Double {
        didSet {
            defaults.set(idleCooldownSeconds, forKey: Self.cooldownDefaultsKey)
        }
    }
    @Published var playCompletionChime: Bool {
        didSet {
            defaults.set(playCompletionChime, forKey: Self.chimeDefaultsKey)
        }
    }
    @Published var systemNotificationsEnabled: Bool {
        didSet {
            defaults.set(systemNotificationsEnabled, forKey: Self.systemNotificationDefaultsKey)
        }
    }

    private let defaults: UserDefaults
    private var alreadyNotifiedForBurst: Bool = false
    private var hasRequestedNotificationAuth: Bool = false
    private var cooldownTimer: Timer?
    private var pulseResetTimer: Timer?

    private weak var approvalCenterModel: LocalApprovalCenterModel?
    private weak var liveTerminalModel: LiveTerminalSessionModel?
    private weak var projectWorkspaceManager: ProjectWorkspaceManager?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let storedCooldown = defaults.object(forKey: Self.cooldownDefaultsKey) != nil
            ? defaults.double(forKey: Self.cooldownDefaultsKey)
            : 8.0
        self.idleCooldownSeconds = min(max(1.0, storedCooldown), 120.0)
        self.playCompletionChime = defaults.object(forKey: Self.chimeDefaultsKey) != nil
            ? defaults.bool(forKey: Self.chimeDefaultsKey)
            : true
        self.systemNotificationsEnabled = defaults.object(forKey: Self.systemNotificationDefaultsKey) != nil
            ? defaults.bool(forKey: Self.systemNotificationDefaultsKey)
            : true
    }

    func attach(
        approvalCenterModel: LocalApprovalCenterModel,
        liveTerminalModel: LiveTerminalSessionModel,
        projectWorkspaceManager: ProjectWorkspaceManager
    ) {
        self.approvalCenterModel = approvalCenterModel
        self.liveTerminalModel = liveTerminalModel
        self.projectWorkspaceManager = projectWorkspaceManager
    }

    /// Pure deterministic idle-burst completion predicate (unit-tested in App checks).
    nonisolated static func evaluateIdleCompletion(
        inFlightToolCalls: Int,
        hasPendingApprovals: Bool,
        isTerminalRunning: Bool,
        burstStepCount: Int,
        lastToolCompletedAt: Date?,
        now: Date,
        cooldownSeconds: Double,
        alreadyNotifiedForBurst: Bool
    ) -> Bool {
        guard inFlightToolCalls <= 0,
              !hasPendingApprovals,
              !isTerminalRunning,
              burstStepCount > 0,
              !alreadyNotifiedForBurst,
              let lastToolCompletedAt else {
            return false
        }
        return now.timeIntervalSince(lastToolCompletedAt) >= max(0.5, cooldownSeconds)
    }

    nonisolated static let sessionRotationIdleGapSeconds: TimeInterval = 300.0

    /// Pure deterministic predicate deciding whether a new tool burst should auto-rotate
    /// to a fresh run. Prevents mid-task run splitting during short LLM thinking/writing
    /// pauses (which fire the 8s completion banner) by requiring either no active run or an
    /// idle gap of at least `minimumIdleGapSeconds` (default 5 minutes) since the last tool.
    nonisolated static func shouldAutoRotateRunForNewBurst(
        hasActiveRun: Bool,
        lastToolCompletedAt: Date?,
        now: Date,
        minimumIdleGapSeconds: TimeInterval = sessionRotationIdleGapSeconds
    ) -> Bool {
        guard hasActiveRun else { return true }
        guard let lastToolCompletedAt else { return false }
        return now.timeIntervalSince(lastToolCompletedAt) >= minimumIdleGapSeconds
    }

    /// Called when an MCP tool call enters `CanonicalToolDispatcher`.
    /// Returns `true` when this call begins a distinct new task burst after idle/completion.
    @discardableResult
    func beginToolCall(mode: ExecutionTargetMode, now: Date = Date()) -> Bool {
        let startingFreshBurst = (inFlightToolCalls == 0 && (burstStartedAt == nil || alreadyNotifiedForBurst))
        cooldownTimer?.invalidate()
        cooldownTimer = nil
        if startingFreshBurst {
            let hasActiveRun = projectWorkspaceManager?.activeRun?.status == .active
            let shouldRotate = Self.shouldAutoRotateRunForNewBurst(
                hasActiveRun: hasActiveRun,
                lastToolCompletedAt: lastToolCompletedAt,
                now: now
            )
            burstStartedAt = now
            activeBurstStepCount = 0
            alreadyNotifiedForBurst = false
            if shouldRotate {
                projectWorkspaceManager?.startNewRunForNewAISessionIfConfigured(mode: mode)
            } else {
                _ = projectWorkspaceManager?.ensureActiveRun(mode: mode)
            }
        }
        inFlightToolCalls += 1
        return startingFreshBurst
    }

    func endToolCall() {
        inFlightToolCalls = max(0, inFlightToolCalls - 1)
        activeBurstStepCount += 1
        lastToolCompletedAt = Date()
        scheduleCooldownEvaluation()
    }

    func dismissBanner() {
        activeCompletionBanner = nil
        miniHUDCompletionPulseActive = false
        pulseResetTimer?.invalidate()
        pulseResetTimer = nil
    }

    func triggerImmediateRunCompletion(
        projectName: String,
        runTitle: String,
        stepCount: Int,
        startedAt: Date
    ) {
        cooldownTimer?.invalidate()
        cooldownTimer = nil
        alreadyNotifiedForBurst = true
        let event = TaskCompletionEvent(
            projectName: projectName,
            runTitle: runTitle,
            stepCount: max(stepCount, activeBurstStepCount),
            durationSeconds: max(0.1, Date().timeIntervalSince(startedAt)),
            completedAt: Date()
        )
        emitCompletion(event: event)
        activeBurstStepCount = 0
        burstStartedAt = nil
    }

    private func scheduleCooldownEvaluation() {
        cooldownTimer?.invalidate()
        let interval = max(1.0, idleCooldownSeconds)
        cooldownTimer = Timer.scheduledTimer(withTimeInterval: min(1.5, interval), repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.pollCooldownCompletion()
            }
        }
    }

    private func pollCooldownCompletion() {
        let pendingApprovals = !(approvalCenterModel?.pendingChallenges.isEmpty ?? true)
        let terminalRunning = liveTerminalModel?.isRunning ?? false
        let now = Date()

        guard Self.evaluateIdleCompletion(
            inFlightToolCalls: inFlightToolCalls,
            hasPendingApprovals: pendingApprovals,
            isTerminalRunning: terminalRunning,
            burstStepCount: activeBurstStepCount,
            lastToolCompletedAt: lastToolCompletedAt,
            now: now,
            cooldownSeconds: idleCooldownSeconds,
            alreadyNotifiedForBurst: alreadyNotifiedForBurst
        ) else {
            return
        }

        cooldownTimer?.invalidate()
        cooldownTimer = nil
        alreadyNotifiedForBurst = true

        let projectName = projectWorkspaceManager?.activeProject.name ?? "Inbox"
        let runTitle = projectWorkspaceManager?.activeRun?.title ?? "Active Session"
        let duration = burstStartedAt.map { now.timeIntervalSince($0) } ?? 0.5
        let event = TaskCompletionEvent(
            projectName: projectName,
            runTitle: runTitle,
            stepCount: activeBurstStepCount,
            durationSeconds: duration,
            completedAt: now
        )
        emitCompletion(event: event)
        activeBurstStepCount = 0
        burstStartedAt = nil
    }

    private func emitCompletion(event: TaskCompletionEvent) {
        activeCompletionBanner = event
        miniHUDCompletionPulseActive = true

        pulseResetTimer?.invalidate()
        pulseResetTimer = Timer.scheduledTimer(withTimeInterval: 6.0, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.miniHUDCompletionPulseActive = false
            }
        }

        if playCompletionChime {
            NSSound(named: NSSound.Name("Glass"))?.play()
        }

        if let app = NSApp, !app.isActive {
            app.requestUserAttention(.informationalRequest)
        }

        if systemNotificationsEnabled && Bundle.main.bundleURL.pathExtension == "app" {
            postSystemNotification(for: event)
        }
    }

    private func postSystemNotification(for event: TaskCompletionEvent) {
        let center = UNUserNotificationCenter.current()
        if !hasRequestedNotificationAuth {
            hasRequestedNotificationAuth = true
            center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
        }
        let content = UNMutableNotificationContent()
        content.title = "Sherman St — AI Task Finished"
        content.body = "\(event.projectName) · \(event.runTitle): \(event.stepCount) steps completed in \(event.formattedDuration)."
        if playCompletionChime {
            content.sound = .default
        }
        let request = UNNotificationRequest(
            identifier: "shermanst.completion.\(event.id.uuidString.lowercased())",
            content: content,
            trigger: nil
        )
        center.add(request) { _ in }
    }
}
