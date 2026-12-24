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
    var sshConnectionManager: SSHGuestConnectionManager? = nil
    var projectWorkspaceManager: ProjectWorkspaceManager? = nil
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
                            .focusEffectDisabled()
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
                .padding(.bottom, 76)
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
                                .fill(isSelected ? ObsidianPalette.emerald.opacity(0.16) : ObsidianPalette.subtleFill)
                        )
                        .overlay(
                            Capsule()
                                .stroke(isSelected ? ObsidianPalette.emerald.opacity(0.55) : ObsidianPalette.hairline, lineWidth: 1)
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
        let activeMode = policyStore.executionTargetMode

        return VStack(alignment: .leading, spacing: 12) {
            activeTargetTelemetryCard(mode: activeMode)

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
                        case .hostMac: return "Local"
                        case .virtualDisplay: return "Virtual"
                        case .agentVM: return "VM"
                        case .remoteSSH: return "SSH"
                        }
                    },
                    tint: policyStore.executionTargetMode.modeAccentColor,
                    equalWidth: true
                )
            }
            .padding(10)
            .background(ObsidianPalette.subtleFill, in: RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).stroke(ObsidianPalette.hairline, lineWidth: 1))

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

                    let tunnelColor: Color = {
                        switch conn.tunnelState {
                        case .connected: return ObsidianPalette.emerald
                        case .connecting, .paused: return ObsidianPalette.amber
                        case .error: return ObsidianPalette.crimson
                        case .disconnected: return .secondary
                        }
                    }()
                    subsystemReadingRow(
                        title: "OpenAI Secure Tunnel",
                        badge: conn.tunnelState.badgeTitle.uppercased(),
                        color: tunnelColor
                    ) {
                        NotificationCenter.default.post(name: SpatialCommandNotifications.openStartupReadiness, object: nil)
                    }

                    subsystemReadingRow(
                        title: "Connected AI Clients",
                        badge: connectedClients > 0 ? "\(connectedClients) CONFIGURED" : "NONE",
                        color: connectedClients > 0 ? ObsidianPalette.cyan : .secondary
                    ) {
                        conn.aiConnector.scanStatuses()
                    }
                }

                if let sshManager = sshConnectionManager {
                    RemoteSSHSubsystemRow(sshManager: sshManager) {
                        onSwitchMode(.remoteSSH)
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

                if let workspaceManager = projectWorkspaceManager {
                    ActiveProjectSubsystemRow(workspaceManager: workspaceManager)
                }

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
            .background(ObsidianPalette.subtleFill, in: RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).stroke(ObsidianPalette.hairline, lineWidth: 1))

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

    @ViewBuilder
    private func activeTargetTelemetryCard(mode: ExecutionTargetMode) -> some View {
        switch mode {
        case .remoteSSH:
            if let sshManager = sshConnectionManager {
                ActiveSSHTargetTelemetryCard(sshManager: sshManager)
            } else {
                activeTargetHeaderCard(
                    label: "REMOTE SSH",
                    accent: ObsidianPalette.emerald,
                    subtitle: "SSH target manager unavailable in this view."
                )
            }
        case .agentVM:
            #if arch(arm64)
            let vm = agentVMManager.activeVM
            let vmBadge: String = {
                if agentVMManager.guestAgentConnected { return "AGENT READY" }
                if agentVMManager.isVMRunning { return "RUNNING" }
                return vm != nil ? "STOPPED" : "NOT CREATED"
            }()
            let vmColor: Color = agentVMManager.guestAgentConnected
                ? ObsidianPalette.emerald
                : (agentVMManager.isVMRunning ? ObsidianPalette.cyan : .secondary)
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 6) {
                    Circle().fill(vmColor).frame(width: 7, height: 7)
                    Text("// ACTIVE TARGET · AGENT VM")
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(ObsidianPalette.cyan)
                    Spacer()
                    Text(vmBadge)
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundStyle(vmColor)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(vmColor.opacity(0.14), in: Capsule())
                        .overlay(Capsule().strokeBorder(vmColor.opacity(0.35), lineWidth: 1))
                }
                if let vm {
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6)], spacing: 6) {
                        kpiTile(title: "VM PROFILE", value: vm.name, color: ObsidianPalette.cyan)
                        kpiTile(title: "GUEST OS", value: vm.osFamily.displayName, color: ObsidianPalette.teal)
                        kpiTile(title: "ALLOCATION", value: "\(vm.hardware.cpuCount)C · \(vm.hardware.memorySizeGB)GB · \(vm.hardware.diskSizeGB)GB", color: ObsidianPalette.emerald)
                        kpiTile(
                            title: "STORAGE FREE",
                            value: agentVMManager.storageInfo.isMounted ? agentVMManager.storageInfo.formattedAvailableSpace : "UNMOUNTED",
                            color: agentVMManager.storageInfo.isMounted ? ObsidianPalette.emerald : ObsidianPalette.crimson
                        )
                    }
                } else {
                    Text("No Agent VM configured yet. Open VM, SSH & Display Studio to create one.")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(10)
            .background(ObsidianPalette.cyan.opacity(0.06), in: RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).stroke(ObsidianPalette.cyan.opacity(0.28), lineWidth: 1))
            #else
            activeTargetHeaderCard(
                label: "AGENT VM",
                accent: ObsidianPalette.cyan,
                subtitle: "Apple Silicon arm64 required for local Virtualization.framework VMs."
            )
            #endif
        case .virtualDisplay:
            let vdColor: Color = virtualDisplayManager.isReady ? ObsidianPalette.teal : .secondary
            let bounds = virtualDisplayManager.virtualBounds
            let resText = (bounds.width > 0 && bounds.height > 0) ? "\(Int(bounds.width))×\(Int(bounds.height))" : "1920×1080"
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 6) {
                    Circle().fill(vdColor).frame(width: 7, height: 7)
                    Text("// ACTIVE TARGET · VIRTUAL DISPLAY")
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(ObsidianPalette.teal)
                    Spacer()
                    ObsidianActionButton(
                        title: virtualDisplayManager.isReady ? "Stop" : "Start",
                        symbol: virtualDisplayManager.isReady ? "stop.fill" : "play.fill",
                        tint: virtualDisplayManager.isReady ? ObsidianPalette.crimson : ObsidianPalette.teal,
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
                }
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6)], spacing: 6) {
                    kpiTile(title: "DISPLAY STATE", value: virtualDisplayManager.isReady ? "ACTIVE" : "OFFLINE", color: vdColor)
                    kpiTile(title: "FRAME RATE", value: virtualDisplayManager.isReady ? String(format: "%.0f FPS", virtualDisplayManager.liveFPS) : "--", color: ObsidianPalette.cyan)
                    kpiTile(title: "RESOLUTION", value: resText, color: ObsidianPalette.emerald)
                    kpiTile(title: "SNAP-BACK", value: "SUB-6MS", color: ObsidianPalette.teal)
                }
            }
            .padding(10)
            .background(ObsidianPalette.teal.opacity(0.06), in: RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).stroke(ObsidianPalette.teal.opacity(0.28), lineWidth: 1))
        case .hostMac:
            let permsReady = screenRecordingGranted && accessibilityGranted
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Circle().fill(ObsidianPalette.amber).frame(width: 7, height: 7)
                    Text("// ACTIVE TARGET · LOCAL MAC")
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(ObsidianPalette.amber)
                    Spacer()
                    Text(permsReady ? "READY" : "PERMS NEEDED")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundStyle(permsReady ? ObsidianPalette.emerald : ObsidianPalette.amber)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background((permsReady ? ObsidianPalette.emerald : ObsidianPalette.amber).opacity(0.14), in: Capsule())
                        .overlay(Capsule().strokeBorder((permsReady ? ObsidianPalette.emerald : ObsidianPalette.amber).opacity(0.35), lineWidth: 1))
                }
                Text("Direct macOS host execution · CPU \(String(format: "%.1f%%", telemetryModel.cpuUsagePercent)) · RAM \(String(format: "%.1f / %.0f GB", telemetryModel.memoryUsedGB, telemetryModel.memoryTotalGB))")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .padding(10)
            .background(ObsidianPalette.amber.opacity(0.06), in: RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).stroke(ObsidianPalette.amber.opacity(0.26), lineWidth: 1))
        }
    }

    private func activeTargetHeaderCard(label: String, accent: Color, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("// ACTIVE TARGET · \(label)")
                .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                .foregroundStyle(accent)
            Text(subtitle)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(accent.opacity(0.06), in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).stroke(accent.opacity(0.25), lineWidth: 1))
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
            .background(ObsidianPalette.subtleFill, in: RoundedRectangle(cornerRadius: 7))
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
                detail: "Single linearizable authority for all host, display, VM & SSH dispatch",
                status: "ENFORCED",
                color: ObsidianPalette.emerald
            )
            guardrailRow(
                name: "Permanent Deletion Disabled",
                detail: "file.permanent_delete locked to -32601; rm -rf blocked in terminal.run",
                status: "DISABLED",
                color: ObsidianPalette.crimson
            )
            if let sshManager = sshConnectionManager {
                RemoteSSHGuardrailRow(sshManager: sshManager)
            }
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
        .background(ObsidianPalette.subtleFill, in: RoundedRectangle(cornerRadius: 8))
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
                .background(ObsidianPalette.subtleFill, in: RoundedRectangle(cornerRadius: 9))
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
                        .background(ObsidianPalette.subtleFill, in: RoundedRectangle(cornerRadius: 7))
                        .overlay(RoundedRectangle(cornerRadius: 7).stroke(ObsidianPalette.hairline, lineWidth: 1))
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
                .background(ObsidianPalette.subtleFill, in: RoundedRectangle(cornerRadius: 9))
                .overlay(RoundedRectangle(cornerRadius: 9).stroke(ObsidianPalette.cyan.opacity(0.22), lineWidth: 1))

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Copy Governance Posture Report")
                            .font(.system(size: 11.5, weight: .semibold))
                        Text("Copy active target, CPU/RAM, SSH/VM state, permissions, guardrails, and step stats.")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    ObsidianActionButton(title: "Copy Report", symbol: "doc.on.clipboard", tint: ObsidianPalette.emerald, compact: true) {
                        copyGovernancePostureReport()
                    }
                }
                .padding(10)
                .background(ObsidianPalette.subtleFill, in: RoundedRectangle(cornerRadius: 9))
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
                .background(ObsidianPalette.subtleFill, in: RoundedRectangle(cornerRadius: 9))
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
                .background(ObsidianPalette.subtleFill, in: RoundedRectangle(cornerRadius: 9))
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
        let sshSummary: String = {
            guard let ssh = sshConnectionManager else { return "Unavailable" }
            if let profile = ssh.selectedProfile {
                if ssh.isConnected, let tel = ssh.telemetry {
                    let rttText = tel.rttMs.map { String(format: "%.0fms", $0) } ?? "--"
                    return "\(profile.alias) (Connected · \(ssh.displayBackend.badgeLabel) · Load \(String(format: "%.2f", tel.load1m))/\(tel.cpuCount)C · RAM \(tel.memorySummary) · Disk \(tel.diskFreeSummary) free · RTT \(rttText))"
                }
                return "\(profile.alias) (\(ssh.connectionState.statusLabel))"
            }
            return "No target selected"
        }()

        let vmSummary: String = {
            #if arch(arm64)
            if agentVMManager.guestAgentConnected { return "\(agentVMManager.activeVM?.name ?? "VM") (Agent Ready)" }
            if agentVMManager.isVMRunning { return "\(agentVMManager.activeVM?.name ?? "VM") (Running)" }
            return agentVMManager.activeVM.map { "\($0.name) (Stopped)" } ?? "None"
            #else
            return "Unavailable (non-arm64)"
            #endif
        }()

        let mcpSummary: String = {
            guard let conn = connectionManager else { return "N/A" }
            let stdio = conn.isLocalMCPListening ? "Stdio(\(conn.localMCPClientCount))" : "Stdio(Off)"
            let http = conn.isHTTPMCPListening ? "HTTP(:\(conn.httpMCPPort))" : "HTTP(Off)"
            let tunnel = "Tunnel(\(conn.tunnelState.badgeTitle))"
            return "\(stdio) · \(http) · \(tunnel)"
        }()

        let report = """
        Sherman St Governance & Telemetry Report (\(ISO8601DateFormatter().string(from: Date())))
        - Active Execution Target: \(policyStore.executionTargetMode.displayName)
        - Host CPU: \(String(format: "%.1f%%", telemetryModel.cpuUsagePercent))
        - Host RAM: \(String(format: "%.1f / %.0f GB", telemetryModel.memoryUsedGB, telemetryModel.memoryTotalGB))
        - Screen Recording: \(screenRecordingGranted ? "Granted" : "Missing")
        - Accessibility: \(accessibilityGranted ? "Granted" : "Missing")
        - Virtual Display: \(virtualDisplayManager.isReady ? String(format: "Active (%.0f FPS)", virtualDisplayManager.liveFPS) : "Inactive")
        - Agent VM: \(vmSummary)
        - Remote SSH: \(sshSummary)
        - MCP Transports: \(mcpSummary)
        - Execution Steps: \(totalSteps) total (\(errorOrBlockCount) blocked/failed)
        - MCP Latest Latency: \(telemetryModel.latestMCPLatencyMs.map { String(format: "%.1f ms", $0) } ?? "N/A")
        - Kill-Switch: \(hudController.killSwitchSymbol)
        - file.permanent_delete: DISABLED
        """
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(report, forType: .string)
        uiModel.statusBanner = "Copied governance posture report to clipboard."
    }
}

// MARK: - Reactive Sub-Observers for Optional Managers

private struct ActiveSSHTargetTelemetryCard: View {
    @ObservedObject var sshManager: SSHGuestConnectionManager

    var body: some View {
        let profile = sshManager.selectedProfile
        let connected = sshManager.isConnected
        let tel = sshManager.telemetry
        let statusColor: Color = connected ? ObsidianPalette.emerald : ObsidianPalette.amber

        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Circle().fill(statusColor).frame(width: 7, height: 7)
                Text("// ACTIVE TARGET · REMOTE SSH")
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(ObsidianPalette.emerald)
                Spacer()
                if let profile {
                    ObsidianActionButton(
                        title: connected ? "Disconnect" : "Connect",
                        symbol: connected ? "bolt.slash.fill" : "bolt.fill",
                        tint: connected ? ObsidianPalette.crimson : ObsidianPalette.emerald,
                        compact: true
                    ) {
                        Task {
                            if connected {
                                await sshManager.disconnect()
                            } else {
                                await sshManager.connectSelectedTarget()
                            }
                        }
                    }
                    .help("\(connected ? "Disconnect from" : "Connect to") \(profile.alias)")
                }
            }

            if let profile {
                HStack(spacing: 6) {
                    Text(profile.alias)
                        .font(.system(size: 11.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(profile.userAtHost)
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 4)
                    Text(connected ? sshManager.displayBackend.badgeLabel : sshManager.connectionState.statusLabel.uppercased())
                        .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(statusColor)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(statusColor.opacity(0.14), in: Capsule())
                        .overlay(Capsule().strokeBorder(statusColor.opacity(0.35), lineWidth: 1))
                }

                if connected, let tel {
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6)], spacing: 6) {
                        sshMiniTile(title: "REMOTE LOAD", value: String(format: "%.2f · %dC", tel.load1m, tel.cpuCount), color: ObsidianPalette.cyan)
                        sshMiniTile(title: "REMOTE RAM", value: tel.memorySummary, color: ObsidianPalette.teal)
                        sshMiniTile(title: "DISK FREE", value: tel.diskFreeSummary, color: ObsidianPalette.emerald)
                        sshMiniTile(title: "SSH RTT", value: tel.rttMs.map { String(format: "%.0f ms", $0) } ?? "--", color: (tel.rttMs ?? 0) > 150 ? ObsidianPalette.amber : ObsidianPalette.cyan)
                    }

                    let capTags = capabilitySummary(for: sshManager.capabilities)

                    HStack(spacing: 6) {
                        Text("CAPS: \(capTags)")
                            .font(.system(size: 9, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Text(tel.pinnedRootRealpath)
                            .font(.system(size: 9, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.head)
                    }
                } else if !connected {
                    Text("Pinned root: \(profile.pinnedRemoteRoot) · Default desktop: \(profile.preferredDesktopMode.shortLabel)")
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            } else {
                Text("No Remote SSH target selected. Add one in VM, SSH & Display Studio.")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(10)
        .background(ObsidianPalette.emerald.opacity(0.06), in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).stroke(ObsidianPalette.emerald.opacity(0.28), lineWidth: 1))
    }

    private func capabilitySummary(for caps: GuestCapabilities) -> String {
        var tags: [String] = []
        if caps.terminal { tags.append("TERM") }
        if caps.files { tags.append("FILES") }
        if caps.screen { tags.append("SCREEN") }
        if caps.gui { tags.append("GUI") }
        if caps.clipboard { tags.append("CLIP") }
        return tags.isEmpty ? "NONE" : tags.joined(separator: " · ")
    }

    private func sshMiniTile(title: String, value: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Text(value)
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundStyle(color)
                .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4.5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(color.opacity(0.09), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).stroke(color.opacity(0.24), lineWidth: 1))
    }
}

private struct RemoteSSHSubsystemRow: View {
    @ObservedObject var sshManager: SSHGuestConnectionManager
    let onTap: () -> Void

    var body: some View {
        let badge: String = {
            if sshManager.isConnected, let profile = sshManager.selectedProfile {
                if let rtt = sshManager.telemetry?.rttMs {
                    return "\(profile.alias) · \(String(format: "%.0fms", rtt))"
                }
                return "\(profile.alias) · LIVE"
            }
            if let profile = sshManager.selectedProfile {
                return "\(profile.alias) · OFF"
            }
            return "NONE"
        }()
        let color: Color = sshManager.isConnected ? ObsidianPalette.emerald : .secondary

        Button(action: onTap) {
            HStack(spacing: 8) {
                Circle().fill(color).frame(width: 6.5, height: 6.5)
                Text("Remote SSH Target")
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
            .background(ObsidianPalette.subtleFill, in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct ActiveProjectSubsystemRow: View {
    @ObservedObject var workspaceManager: ProjectWorkspaceManager

    var body: some View {
        let projName = workspaceManager.activeProject.name
        let runCount = workspaceManager.runsForActiveProject.count

        HStack(spacing: 8) {
            Circle().fill(ObsidianPalette.cyan).frame(width: 6.5, height: 6.5)
            Text("Active Project & Runs")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
            Spacer(minLength: 6)
            Text("\(projName) · \(runCount) RUN\(runCount == 1 ? "" : "S")")
                .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                .lineLimit(1)
                .foregroundStyle(ObsidianPalette.cyan)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(ObsidianPalette.cyan.opacity(0.14), in: Capsule())
                .overlay(Capsule().strokeBorder(ObsidianPalette.cyan.opacity(0.35), lineWidth: 1))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(ObsidianPalette.subtleFill, in: RoundedRectangle(cornerRadius: 7))
    }
}

private struct RemoteSSHGuardrailRow: View {
    @ObservedObject var sshManager: SSHGuestConnectionManager

    var body: some View {
        let connected = sshManager.isConnected
        let color: Color = connected ? ObsidianPalette.emerald : ObsidianPalette.teal
        let detail: String = {
            if connected, let tel = sshManager.telemetry {
                return "Hardened OpenSSH stdio · app-private known_hosts TOFU · O_NOFOLLOW root: \(tel.pinnedRootRealpath)"
            }
            return "Hardened OpenSSH stdio · app-private known_hosts TOFU · O_NOFOLLOW pinned remote root"
        }()

        HStack(alignment: .center, spacing: 10) {
            Circle().fill(color).frame(width: 7, height: 7)
            VStack(alignment: .leading, spacing: 2) {
                Text("Remote SSH Zero-Trust Containment")
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                Text(detail)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 6)
            Text(connected ? "ACTIVE" : "ARMED")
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
        .background(ObsidianPalette.subtleFill, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(color.opacity(0.20), lineWidth: 1))
    }
}
