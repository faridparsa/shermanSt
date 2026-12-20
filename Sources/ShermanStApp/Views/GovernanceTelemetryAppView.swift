import AppKit
import ShermanStCore
import SwiftUI
import UniformTypeIdentifiers

enum GovernanceTelemetryTab: String, CaseIterable, Identifiable {
    case overview = "Overview"
    case posture = "Guardrails"
    case latency = "Step Latency"
    case diagnostics = "Diagnostics"

    var id: String { rawValue }

    var symbolName: String {
        switch self {
        case .overview: return "waveform.path.ecg"
        case .posture: return "checkmark.shield"
        case .latency: return "speedometer"
        case .diagnostics: return "wrench.and.screwdriver"
        }
    }
}

@MainActor
private final class GovernanceTelemetryUIModel: ObservableObject {
    @Published var selectedTab: GovernanceTelemetryTab = .overview
    @Published var statusBanner: String? = nil
}

struct GovernanceTelemetryAppView: View {
    @ObservedObject var hudController: SupervisionHUDController
    let policyStore: SupervisedGUIPolicyStore
    @ObservedObject var telemetryModel: ExecutionTelemetryModel
    let screenRecordingGranted: Bool
    let accessibilityGranted: Bool
    #if arch(arm64)
    @ObservedObject var agentVMManager: AgentVMManager
    #endif
    @ObservedObject var virtualDisplayManager: VirtualDisplayManager
    var connectionManager: ControlPlaneConnectionManager? = nil
    var activityLog: LocalActivityLog? = nil
    var onOpenReadinessChecklist: (() -> Void)? = nil
    let onSwitchMode: (ExecutionTargetMode) -> Void

    @StateObject private var uiModel = GovernanceTelemetryUIModel()

    private struct ToolLatencySummary: Identifiable {
        let operation: String
        let count: Int
        let blockedOrFailed: Int
        let avgMs: Double
        let maxMs: Double
        var id: String { operation }
    }

    private var totalSteps: Int { telemetryModel.steps.count }

    private var errorOrBlockCount: Int {
        telemetryModel.steps.filter { $0.status == .blocked || $0.status == .failed }.count
    }

    private var errorRatePercent: Double {
        guard totalSteps > 0 else { return 0 }
        return (Double(errorOrBlockCount) / Double(totalSteps)) * 100.0
    }

    private var stepDurationsMs: [Double] {
        telemetryModel.steps.compactMap { $0.durationMs }.sorted()
    }

    private var toolLatencyBreakdown: [ToolLatencySummary] {
        let grouped = Dictionary(grouping: telemetryModel.steps, by: { $0.operation })
        return grouped.map { op, items in
            let durations = items.compactMap(\.durationMs)
            let avg = durations.isEmpty ? 0 : (durations.reduce(0, +) / Double(durations.count))
            let maxVal = durations.max() ?? 0
            let bad = items.filter { $0.status == .blocked || $0.status == .failed }.count
            return ToolLatencySummary(operation: op, count: items.count, blockedOrFailed: bad, avgMs: avg, maxMs: maxVal)
        }
        .sorted { $0.count > $1.count }
    }

    var body: some View {
        VStack(spacing: 0) {
            tabSelectorBar
            Divider().overlay(ObsidianPalette.emerald.opacity(0.22))

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let banner = uiModel.statusBanner {
                        HStack(spacing: 6) {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(ObsidianPalette.emerald)
                            Text(banner)
                                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                            Spacer()
                            Button {
                                uiModel.statusBanner = nil
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 9, weight: .bold))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(8)
                        .background(ObsidianPalette.emerald.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(ObsidianPalette.emerald.opacity(0.35), lineWidth: 1))
                    }

                    switch uiModel.selectedTab {
                    case .overview:
                        overviewSection
                    case .posture:
                        guardrailsMatrixSection
                    case .latency:
                        stepLatencySection
                    case .diagnostics:
                        diagnosticsSection
                    }
                }
                .padding(12)
            }
        }
        .background(ObsidianPalette.terminalBg.opacity(0.82))
    }

    private var tabSelectorBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(GovernanceTelemetryTab.allCases) { tab in
                    let isSelected = uiModel.selectedTab == tab
                    Button {
                        uiModel.selectedTab = tab
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: tab.symbolName)
                                .font(.system(size: 9.5, weight: .bold))
                            Text(tab.rawValue)
                                .font(.system(size: 10, weight: isSelected ? .bold : .medium, design: .monospaced))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        .foregroundStyle(isSelected ? ObsidianPalette.emerald : .secondary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4.5)
                        .contentShape(Rectangle())
                        .background(
                            Capsule()
                                .fill(isSelected ? ObsidianPalette.emerald.opacity(0.16) : Color.white.opacity(0.04))
                        )
                        .overlay(
                            Capsule()
                                .stroke(isSelected ? ObsidianPalette.emerald.opacity(0.55) : Color.white.opacity(0.08), lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
        }
    }

    // MARK: - Tab 1: Overview & Live Metrics

    private var overviewSection: some View {
        let hasActiveGUI = hudController.activeSession != nil
        let hasActiveTerm = hudController.activeTerminalSession != nil
        let leaseText: String = {
            if hasActiveGUI { return hudController.remainingTimeText }
            if hasActiveTerm { return "TERM \(hudController.terminalRemainingTimeText)" }
            return "STANDBY"
        }()
        let leaseColor: Color = hasActiveGUI ? ObsidianPalette.emerald : (hasActiveTerm ? ObsidianPalette.teal : .secondary)
        let resolvedWorkspaceRoot: URL = {
            if let raw = UserDefaults.standard.string(forKey: ProjectWorkspaceManager.workspaceRootDefaultsKey)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !raw.isEmpty {
                return URL(fileURLWithPath: raw, isDirectory: true).standardizedFileURL
            }
            return ProjectWorkspaceStore.defaultWorkspaceRootURL.standardizedFileURL
        }()
        let workspaceVolInfo = WorkspaceRootVolumeInfo.inspect(url: resolvedWorkspaceRoot)
        let connectedClients = connectionManager?.aiConnector.records.filter { $0.configState == .connected }.count ?? 0
        let localHTTPListening = connectionManager?.isHTTPMCPListening ?? false
        let localSocketListening = connectionManager?.isLocalMCPListening ?? false
        let auditEventCount = activityLog?.entries.count ?? totalSteps

        return VStack(alignment: .leading, spacing: 12) {
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 7), GridItem(.flexible(), spacing: 7)], spacing: 7) {
                kpiTile(
                    title: "HOST CPU",
                    value: String(format: "%.1f%%", telemetryModel.cpuUsagePercent),
                    color: telemetryModel.cpuUsagePercent > 80 ? ObsidianPalette.amber : ObsidianPalette.cyan
                )
                kpiTile(
                    title: "HOST RAM",
                    value: String(format: "%.1f / %.0f GB", telemetryModel.memoryUsedGB, telemetryModel.memoryTotalGB),
                    color: ObsidianPalette.teal
                )
                kpiTile(
                    title: "STEPS / ERR",
                    value: "\(totalSteps) · \(String(format: "%.0f%%", errorRatePercent))",
                    color: errorOrBlockCount > 0 ? ObsidianPalette.amber : ObsidianPalette.emerald
                )
                kpiTile(
                    title: "SUPERVISION LEASE",
                    value: leaseText,
                    color: leaseColor
                )
                kpiTile(
                    title: "MCP LATENCY",
                    value: telemetryModel.latestMCPLatencyMs.map { String(format: "%.1f ms", $0) } ?? "--",
                    color: ObsidianPalette.cyan
                )
                kpiTile(
                    title: "WORKSPACE DISK FREE",
                    value: workspaceVolInfo.isMounted ? workspaceVolInfo.formattedAvailableSpace : "UNMOUNTED",
                    color: workspaceVolInfo.isMounted ? ObsidianPalette.emerald : ObsidianPalette.crimson
                )
                kpiTile(
                    title: "ACTIVE TRANSPORTS",
                    value: "\(localSocketListening ? "STDIO " : "")\(localHTTPListening ? "HTTP " : "")\(connectedClients) CLI",
                    color: (localSocketListening || localHTTPListening) ? ObsidianPalette.emerald : .secondary
                )
                kpiTile(
                    title: "AUDIT / NETWORK",
                    value: "\(auditEventCount) events",
                    color: ObsidianPalette.teal
                )
            }

            HStack(spacing: 8) {
                TelemetryGaugeTile(
                    title: "CPU (\(telemetryModel.cpuHistory.count) SAMPLES)",
                    valueText: String(format: "%.1f%%", telemetryModel.cpuUsagePercent),
                    fraction: telemetryModel.cpuUsagePercent / 100.0,
                    sparkline: telemetryModel.cpuHistory,
                    color: ObsidianPalette.cyan
                )
                TelemetryGaugeTile(
                    title: "RAM (\(Int(round(telemetryModel.memoryUsageFraction * 100)))%)",
                    valueText: String(format: "%.1f GB", telemetryModel.memoryUsedGB),
                    fraction: telemetryModel.memoryUsageFraction,
                    sparkline: telemetryModel.memoryHistory,
                    color: ObsidianPalette.teal
                )
            }

            VStack(alignment: .leading, spacing: 7) {
                Text("// EXECUTION TARGET")
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(.secondary)

                ObsidianRadioGroup(
                    options: ExecutionTargetMode.allCases,
                    selection: Binding(
                        get: { policyStore.executionTargetMode },
                        set: { onSwitchMode($0) }
                    ),
                    label: { mode in
                        switch mode {
                        case .hostMac: return "Local Mac"
                        case .virtualDisplay: return "Virtual"
                        case .agentVM: return "Agent VM"
                        case .remoteSSH: return "Remote SSH"
                        }
                    },
                    tint: policyStore.executionTargetMode.modeAccentColor,
                    equalWidth: true
                )
            }
            .padding(10)
            .background(Color.white.opacity(0.03), in: RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).stroke(Color.white.opacity(0.08), lineWidth: 1))

            VStack(alignment: .leading, spacing: 6) {
                Text("// SUBSYSTEM READINGS")
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(.secondary)

                subsystemReadingRow(
                    title: "Screen Recording",
                    badge: screenRecordingGranted ? "GRANTED" : "MISSING",
                    color: screenRecordingGranted ? ObsidianPalette.emerald : ObsidianPalette.amber
                ) {
                    DarwinScreenAndGUIDriver.openScreenRecordingSettings()
                }

                subsystemReadingRow(
                    title: "Accessibility",
                    badge: accessibilityGranted ? "GRANTED" : "MISSING",
                    color: accessibilityGranted ? ObsidianPalette.emerald : ObsidianPalette.amber
                ) {
                    DarwinScreenAndGUIDriver.openAccessibilitySettings()
                }

                if let conn = connectionManager {
                    subsystemReadingRow(
                        title: "Local MCP Stdio",
                        badge: conn.isLocalMCPListening ? "LISTENING (\(conn.localMCPClientCount))" : "STOPPED",
                        color: conn.isLocalMCPListening ? ObsidianPalette.emerald : ObsidianPalette.crimson
                    ) {
                        if conn.isLocalMCPListening { conn.stopLocalMCP() } else { conn.startLocalMCP() }
                    }

                    subsystemReadingRow(
                        title: "Loopback HTTP MCP",
                        badge: conn.isHTTPMCPListening ? "PORT \(conn.httpMCPPort)" : "STOPPED",
                        color: conn.isHTTPMCPListening ? ObsidianPalette.teal : .secondary
                    ) {
                        if conn.isHTTPMCPListening {
                            conn.stopHTTPMCP()
                        } else {
                            Task { await conn.startHTTPMCP() }
                        }
                    }

                    subsystemReadingRow(
                        title: "Connected AI Clients",
                        badge: connectedClients > 0 ? "\(connectedClients) CONFIGURED" : "NONE",
                        color: connectedClients > 0 ? ObsidianPalette.cyan : .secondary
                    ) {
                        conn.aiConnector.scanStatuses()
                    }
                }

                subsystemReadingRow(
                    title: "Virtual Display",
                    badge: virtualDisplayManager.isReady ? String(format: "ACTIVE (%.0f FPS)", virtualDisplayManager.liveFPS) : "OFF",
                    color: virtualDisplayManager.isReady ? ObsidianPalette.teal : .secondary
                ) {
                    onSwitchMode(.virtualDisplay)
                }

                #if arch(arm64)
                let vmStatus: String = {
                    if agentVMManager.guestAgentConnected { return "AGENT READY" }
                    if agentVMManager.isVMRunning { return "RUNNING" }
                    if let active = agentVMManager.activeVM { return active.name }
                    return "NONE"
                }()
                subsystemReadingRow(
                    title: "Active Agent VM",
                    badge: vmStatus,
                    color: agentVMManager.guestAgentConnected ? ObsidianPalette.cyan : (agentVMManager.isVMRunning ? ObsidianPalette.emerald : .secondary)
                ) {
                    onSwitchMode(.agentVM)
                }
                #endif

                let readyDocs = DocumentationStore.shared.documents.count
                let allPerms = screenRecordingGranted && accessibilityGranted
                subsystemReadingRow(
                    title: "Docs & Readiness",
                    badge: "\(readyDocs) GUIDES · \(allPerms ? "READY" : "CHECK")",
                    color: allPerms ? ObsidianPalette.emerald : ObsidianPalette.amber
                ) {
                    if let onOpenReadinessChecklist {
                        onOpenReadinessChecklist()
                    } else {
                        NotificationCenter.default.post(name: SpatialCommandNotifications.openStartupReadiness, object: nil)
                    }
                }
            }
            .padding(10)
            .background(Color.white.opacity(0.03), in: RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).stroke(Color.white.opacity(0.08), lineWidth: 1))

            if let activeSession = hudController.activeSession {
                VStack(alignment: .leading, spacing: 6) {
                    Text("// ACTIVE SUPERVISED GUI LEASE")
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(ObsidianPalette.emerald)
                    HStack {
                        let budgetText = activeSession.actionBudget.map { "\(activeSession.actionCount)/\($0) actions" } ?? "\(activeSession.actionCount)/∞ actions"
                        Text("Remaining: \(hudController.remainingTimeText) · Budget: \(budgetText)")
                            .font(.system(size: 11, design: .monospaced))
                        Spacer()
                        ObsidianActionButton(
                            title: hudController.isPaused ? "Resume" : "Pause",
                            symbol: hudController.isPaused ? "play.fill" : "pause.fill",
                            tint: ObsidianPalette.amber,
                            compact: true
                        ) {
                            if hudController.isPaused { hudController.resumeSession() } else { hudController.pauseSession() }
                        }
                        ObsidianActionButton(title: "Stop", symbol: "stop.fill", tint: ObsidianPalette.crimson, compact: true) {
                            hudController.stopSession()
                        }
                    }
                }
                .padding(10)
                .background(ObsidianPalette.emerald.opacity(0.08), in: RoundedRectangle(cornerRadius: 9))
                .overlay(RoundedRectangle(cornerRadius: 9).stroke(ObsidianPalette.emerald.opacity(0.32), lineWidth: 1))
            }
        }
    }

    private func subsystemReadingRow(title: String, badge: String, color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Circle()
                    .fill(color)
                    .frame(width: 6.5, height: 6.5)
                Text(title)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer(minLength: 6)
                Text(badge)
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .foregroundStyle(color)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(color.opacity(0.14), in: Capsule())
                    .overlay(Capsule().strokeBorder(color.opacity(0.35), lineWidth: 1))
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(Color.white.opacity(0.025), in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Tab 2: Policy Posture & Guardrails Matrix

    private var guardrailsMatrixSection: some View {
        let guiBudgetLimit = policyStore.actionBudget.limitCount
        let guiBudgetText: String = {
            if let snap = hudController.activeSession {
                return (snap.actionBudget ?? guiBudgetLimit).map { "GUI \($0 == 0 ? "∞" : "\($0)") (\(snap.actionCount)/\($0))" } ?? "GUI \(snap.actionCount)/∞"
            }
            return guiBudgetLimit.map { "GUI \($0)" } ?? "GUI ∞"
        }()
        let termBudgetLimit = policyStore.terminalCommandBudget.limitCount
        let termBudgetText = termBudgetLimit.map { "TERM \($0)" } ?? "TERM ∞"
        let sshForward = UserDefaults.standard.bool(forKey: TerminalExecutionPolicy.forwardSSHAgentSocketKey)
        let biometric = UserDefaults.standard.bool(forKey: LocalApprovalCenterModel.requireBiometricApprovalKey)
        let allowedApps = AppAllowlistStore.shared.allowedBundleIdentifiers().count
        let deniedApps = policyStore.sensitiveBundleIdentifiers().count
        let httpRunning = connectionManager?.isHTTPMCPListening ?? false

        return VStack(alignment: .leading, spacing: 7) {
            Text("// SECURITY GUARDRAILS MATRIX")
                .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                .foregroundStyle(ObsidianPalette.emerald)

            guardrailRow(
                name: "CanonicalCommitAuthority",
                detail: "Single linearizable authority for all host, display & VM dispatch",
                status: "ENFORCED",
                color: ObsidianPalette.emerald
            )
            guardrailRow(
                name: "Permanent Deletion Disabled",
                detail: "file.permanent_delete locked to -32601; rm -rf blocked in terminal.run",
                status: "DISABLED",
                color: ObsidianPalette.crimson
            )
            guardrailRow(
                name: "Anti-Self-Approval Gate",
                detail: accessibilityGranted
                    ? "Hard-blocks synthetic input targeting Sherman St, SecurityAgent or TCC prompts"
                    : "Grant macOS Accessibility so CGWindowList hit-testing stays active",
                status: accessibilityGranted ? "ENFORCED" : "LIMITED",
                color: accessibilityGranted ? ObsidianPalette.emerald : ObsidianPalette.amber
            )
            guardrailRow(
                name: "Loopback HTTP Origin & Bearer Auth",
                detail: httpRunning
                    ? "127.0.0.1:\(connectionManager?.httpMCPPort ?? 48765) · 256-bit Bearer + Host/Origin check active"
                    : "Loopback HTTP offline · 256-bit Bearer + DNS-rebinding check armed",
                status: httpRunning ? "ACTIVE" : "ARMED",
                color: httpRunning ? ObsidianPalette.emerald : ObsidianPalette.teal
            )
            guardrailRow(
                name: "Action & Command Budgets",
                detail: "GUI lease: \(policyStore.sessionDuration.displayName) · Terminal lease: \(policyStore.terminalSessionDuration.displayName)",
                status: "\(guiBudgetText) · \(termBudgetText)",
                color: ObsidianPalette.amber
            )
            guardrailRow(
                name: "Emergency Kill-Switch Armed",
                detail: "Global shortcut immediately revokes active GUI & Terminal leases",
                status: "ARMED · \(hudController.killSwitchSymbol)",
                color: ObsidianPalette.crimson
            )
            guardrailRow(
                name: "App Boundary & Denylist",
                detail: "\(allowedApps) allowed apps (app.open) · \(deniedApps) sensitive apps escalated",
                status: "ACTIVE",
                color: ObsidianPalette.cyan
            )
            guardrailRow(
                name: "SSH Agent Forwarding",
                detail: "Opt-in SSH_AUTH_SOCK forwarding into scrubbed zsh runs",
                status: sshForward ? "ENABLED" : "ISOLATED",
                color: sshForward ? ObsidianPalette.amber : ObsidianPalette.emerald
            )
            guardrailRow(
                name: "Biometric Approval Gate",
                detail: "Require Touch ID / device owner authentication before approving challenges",
                status: biometric ? "REQUIRED" : "OPTIONAL",
                color: biometric ? ObsidianPalette.emerald : .secondary
            )
        }
    }

    private func guardrailRow(name: String, detail: String, status: String, color: Color) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Circle()
                .fill(color)
                .frame(width: 7, height: 7)
            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                Text(detail)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 6)
            Text(status)
                .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(color)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(color.opacity(0.14), in: Capsule())
                .overlay(Capsule().stroke(color.opacity(0.35), lineWidth: 1))
        }
        .padding(9)
        .background(Color.white.opacity(0.025), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(color.opacity(0.20), lineWidth: 1))
    }

    // MARK: - Tab 3: Step & Latency Breakdown

    private var stepLatencySection: some View {
        let durations = stepDurationsMs
        let p50 = percentile(sorted: durations, p: 0.50)
        let p95 = percentile(sorted: durations, p: 0.95)
        let maxD = durations.last ?? 0

        return VStack(alignment: .leading, spacing: 10) {
            Text("// STEP LATENCY DISTRIBUTION")
                .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                .foregroundStyle(ObsidianPalette.cyan)

            HStack(spacing: 8) {
                kpiTile(title: "SAMPLES", value: "\(durations.count)", color: ObsidianPalette.cyan)
                kpiTile(title: "P50", value: durations.isEmpty ? "--" : String(format: "%.1fms", p50), color: ObsidianPalette.emerald)
                kpiTile(title: "P95", value: durations.isEmpty ? "--" : String(format: "%.1fms", p95), color: ObsidianPalette.amber)
                kpiTile(title: "MAX", value: durations.isEmpty ? "--" : String(format: "%.1fms", maxD), color: ObsidianPalette.crimson)
            }

            if toolLatencyBreakdown.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "speedometer")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                    Text("No MCP tool steps recorded in buffer yet.")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(20)
                .background(Color.white.opacity(0.025), in: RoundedRectangle(cornerRadius: 9))
            } else {
                VStack(spacing: 6) {
                    ForEach(toolLatencyBreakdown) { row in
                        HStack(spacing: 8) {
                            Text(row.operation)
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                .foregroundStyle(ObsidianPalette.cyan)
                            Spacer()
                            Text("\(row.count)x")
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                .foregroundStyle(.secondary)
                            if row.blockedOrFailed > 0 {
                                Text("\(row.blockedOrFailed) err")
                                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                    .foregroundStyle(ObsidianPalette.crimson)
                            }
                            Text(String(format: "avg %.1fms", row.avgMs))
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(ObsidianPalette.emerald)
                            Text(String(format: "max %.1fms", row.maxMs))
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color.white.opacity(0.03), in: RoundedRectangle(cornerRadius: 7))
                        .overlay(RoundedRectangle(cornerRadius: 7).stroke(Color.white.opacity(0.07), lineWidth: 1))
                    }
                }
            }
        }
    }

    // MARK: - Tab 4: Diagnostics & Export Tools

    private var diagnosticsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("// DIAGNOSTICS & TELEMETRY EXPORT")
                .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                .foregroundStyle(ObsidianPalette.teal)

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Export Telemetry Snapshot (JSON)")
                            .font(.system(size: 11.5, weight: .semibold))
                        Text("Save sanitized step trace & timestamps to a local JSON file.")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    ObsidianActionButton(title: "Export JSON", symbol: "square.and.arrow.up", tint: ObsidianPalette.cyan, compact: true) {
                        exportTelemetrySnapshotJSON()
                    }
                }
                .padding(10)
                .background(Color.white.opacity(0.03), in: RoundedRectangle(cornerRadius: 9))
                .overlay(RoundedRectangle(cornerRadius: 9).stroke(ObsidianPalette.cyan.opacity(0.22), lineWidth: 1))

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Copy Governance Posture Report")
                            .font(.system(size: 11.5, weight: .semibold))
                        Text("Copy live CPU/RAM, permissions, guardrail state, and step stats to Clipboard.")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    ObsidianActionButton(title: "Copy Report", symbol: "doc.on.clipboard", tint: ObsidianPalette.emerald, compact: true) {
                        copyGovernancePostureReport()
                    }
                }
                .padding(10)
                .background(Color.white.opacity(0.03), in: RoundedRectangle(cornerRadius: 9))
                .overlay(RoundedRectangle(cornerRadius: 9).stroke(ObsidianPalette.emerald.opacity(0.22), lineWidth: 1))

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Run System Readiness Check")
                            .font(.system(size: 11.5, weight: .semibold))
                        Text("Inspect Screen Recording, Accessibility, MCP, and Agent VM storage status.")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    ObsidianActionButton(title: "Check Readiness", symbol: "checklist", tint: ObsidianPalette.teal, compact: true) {
                        if let onOpenReadinessChecklist {
                            onOpenReadinessChecklist()
                        } else {
                            NotificationCenter.default.post(name: SpatialCommandNotifications.openStartupReadiness, object: nil)
                        }
                    }
                }
                .padding(10)
                .background(Color.white.opacity(0.03), in: RoundedRectangle(cornerRadius: 9))
                .overlay(RoundedRectangle(cornerRadius: 9).stroke(ObsidianPalette.teal.opacity(0.22), lineWidth: 1))

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Clear Telemetry Step Buffer")
                            .font(.system(size: 11.5, weight: .semibold))
                        Text("Clears the in-memory Execution Matrix step ring buffer (\(totalSteps) steps).")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    ObsidianActionButton(title: "Clear Buffer", symbol: "trash", tint: ObsidianPalette.crimson, compact: true) {
                        telemetryModel.clearSteps()
                        uiModel.statusBanner = "Cleared live telemetry step buffer."
                    }
                }
                .padding(10)
                .background(Color.white.opacity(0.03), in: RoundedRectangle(cornerRadius: 9))
                .overlay(RoundedRectangle(cornerRadius: 9).stroke(ObsidianPalette.crimson.opacity(0.22), lineWidth: 1))
            }
        }
    }

    // MARK: - Helpers

    private func kpiTile(title: String, value: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Text(value)
                .font(.system(size: 11.5, weight: .bold, design: .monospaced))
                .foregroundStyle(color)
                .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(color.opacity(0.09), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .stroke(color.opacity(0.24), lineWidth: 1)
        )
    }

    private func percentile(sorted: [Double], p: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let idx = min(sorted.count - 1, max(0, Int((Double(sorted.count - 1) * p).rounded())))
        return sorted[idx]
    }

    private func exportTelemetrySnapshotJSON() {
        let jsonString = telemetryModel.exportAllStepsJSON()
        guard let data = jsonString.data(using: .utf8) else {
            uiModel.statusBanner = "Unable to serialize telemetry snapshot."
            return
        }
        let panel = NSSavePanel()
        panel.title = "Export Sherman St Telemetry Snapshot"
        panel.nameFieldStringValue = "shermanst-telemetry-\(Int(Date().timeIntervalSince1970)).json"
        panel.allowedContentTypes = [.json]
        if panel.runModal() == .OK, let url = panel.url {
            do {
                try data.write(to: url, options: .atomic)
                uiModel.statusBanner = "Exported telemetry snapshot to \(url.lastPathComponent)"
            } catch {
                uiModel.statusBanner = "Export failed: \(error.localizedDescription)"
            }
        }
    }

    private func copyGovernancePostureReport() {
        let report = """
        Sherman St Governance & Telemetry Report (\(ISO8601DateFormatter().string(from: Date())))
        - Host CPU: \(String(format: "%.1f%%", telemetryModel.cpuUsagePercent))
        - Host RAM: \(String(format: "%.1f / %.0f GB", telemetryModel.memoryUsedGB, telemetryModel.memoryTotalGB))
        - Screen Recording: \(screenRecordingGranted ? "Granted" : "Missing")
        - Accessibility: \(accessibilityGranted ? "Granted" : "Missing")
        - Virtual Display: \(virtualDisplayManager.isReady ? "Active" : "Inactive")
        - Execution Steps: \(totalSteps) total (\(errorOrBlockCount) blocked/failed)
        - MCP Latest Latency: \(telemetryModel.latestMCPLatencyMs.map { String(format: "%.1f ms", $0) } ?? "N/A")
        - Kill-Switch: \(hudController.killSwitchSymbol)
        - file.permanent_delete: DISABLED
        """
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(report, forType: .string)
        uiModel.statusBanner = "Copied governance posture report to clipboard."
    }

    private func statusPill(_ title: String, color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(color)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(color.opacity(0.14), in: Capsule())
                .overlay(Capsule().strokeBorder(color.opacity(0.35), lineWidth: 1))
        }
        .buttonStyle(.plain)
    }
}
