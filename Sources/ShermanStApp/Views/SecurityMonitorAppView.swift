import ShermanStCore
import SwiftUI

enum SecurityMonitorFilter: String, CaseIterable, Identifiable {
    case all = "All"
    case blocked = "Blocked"
    case approvals = "Approvals"
    case killSwitch = "Kill Switch"

    var id: String { rawValue }
}

private struct SecurityFeedEvent: Identifiable {
    let id: UUID
    let timestamp: Date
    let title: String
    let detail: String
    let category: SecurityMonitorFilter
    let severityColor: Color
}

@MainActor
private final class SecurityMonitorViewModel: ObservableObject {
    @Published var filter: SecurityMonitorFilter = .all
}

struct SecurityMonitorAppView: View {
    @ObservedObject var telemetryModel: ExecutionTelemetryModel
    @ObservedObject var activityLog: LocalActivityLog
    @ObservedObject var hudController: SupervisionHUDController
    let approvalCenterModel: LocalApprovalCenterModel
    let onOpenApprovals: () -> Void
    let onOpenAccessControl: () -> Void

    @StateObject private var model = SecurityMonitorViewModel()

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    private var combinedEvents: [SecurityFeedEvent] {
        var events: [SecurityFeedEvent] = []

        for step in telemetryModel.steps where step.status == .blocked || step.status == .failed || step.status == .humanIntervention {
            let lowerOp = step.operation.lowercased()
            let lowerErr = (step.errorMessage ?? "").lowercased()
            let cat: SecurityMonitorFilter = (lowerOp.contains("kill") || lowerErr.contains("kill-switch") || lowerErr.contains("kill switch"))
                ? .killSwitch
                : .blocked
            events.append(SecurityFeedEvent(
                id: step.id,
                timestamp: step.timestamp,
                title: "\(step.operation) · \(step.status.rawValue.uppercased())",
                detail: step.errorMessage ?? step.targetSummary,
                category: cat,
                severityColor: step.status == .humanIntervention ? ObsidianPalette.amber : ObsidianPalette.crimson
            ))
        }

        for entry in activityLog.entries {
            let opLower = entry.operation.lowercased()
            let detailLower = entry.detail.lowercased()
            if entry.outcome == .blocked || entry.outcome == .denied || entry.outcome == .failed {
                let isKill = opLower.contains("kill") || detailLower.contains("kill")
                let isApproval = opLower.contains("approval")
                events.append(SecurityFeedEvent(
                    id: entry.id,
                    timestamp: entry.timestamp,
                    title: "\(entry.operation) [\(entry.outcome.rawValue)]",
                    detail: entry.detail.isEmpty ? entry.targetSummary : "\(entry.targetSummary) — \(entry.detail)",
                    category: isKill ? .killSwitch : (isApproval ? .approvals : .blocked),
                    severityColor: entry.outcome == .denied ? ObsidianPalette.amber : ObsidianPalette.crimson
                ))
            } else if opLower.contains("approval") || opLower.contains("kill") || opLower.contains("grant") {
                let isKill = opLower.contains("kill")
                events.append(SecurityFeedEvent(
                    id: entry.id,
                    timestamp: entry.timestamp,
                    title: "\(entry.operation) [\(entry.outcome.rawValue)]",
                    detail: entry.detail.isEmpty ? entry.targetSummary : "\(entry.targetSummary) — \(entry.detail)",
                    category: isKill ? .killSwitch : .approvals,
                    severityColor: isKill ? ObsidianPalette.crimson : ObsidianPalette.cyan
                ))
            }
        }

        let sorted = events.sorted { $0.timestamp > $1.timestamp }
        guard model.filter != .all else { return sorted }
        return sorted.filter { $0.category == model.filter }
    }

    private var totalBlockCount: Int {
        let stepBlocks = telemetryModel.steps.filter { $0.status == .blocked || $0.status == .failed }.count
        let logBlocks = activityLog.entries.filter { $0.outcome == .blocked || $0.outcome == .denied }.count
        return max(stepBlocks, logBlocks)
    }

    var body: some View {
        VStack(spacing: 0) {
            statusStrip
            Divider().overlay(ObsidianPalette.crimson.opacity(0.24))

            leasesStrip
            Divider().overlay(ObsidianPalette.hairline)

            filterToolbar
            Divider().overlay(ObsidianPalette.hairline)

            if combinedEvents.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "checkmark.shield.fill")
                        .font(.largeTitle)
                        .foregroundStyle(ObsidianPalette.emerald.opacity(0.8))
                    Text("No Security Incidents or Blocks Recorded")
                        .font(.subheadline.weight(.semibold))
                    Text("Blocked deletions, sensitive-app guardrails, Anti-Self-Approval blocks, approval decisions, and kill-switch events appear here live.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 380)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding()
            } else {
                ScrollView {
                    LazyVStack(spacing: 7) {
                        ForEach(combinedEvents) { event in
                            HStack(alignment: .top, spacing: 9) {
                                Circle()
                                    .fill(event.severityColor)
                                    .frame(width: 7, height: 7)
                                    .padding(.top, 5)
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack {
                                        Text(event.title)
                                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                                            .foregroundStyle(event.severityColor)
                                        Spacer()
                                        Text(Self.timeFormatter.string(from: event.timestamp))
                                            .font(.system(size: 9.5, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                    }
                                    Text(event.detail)
                                        .font(.caption2)
                                        .foregroundStyle(.primary.opacity(0.88))
                                }
                            }
                            .padding(9)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(ObsidianPalette.subtleFill, in: RoundedRectangle(cornerRadius: 8))
                            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(event.severityColor.opacity(0.24), lineWidth: 1))
                        }
                    }
                    .padding(10)
                    .padding(.bottom, 76)
                }
            }
        }
        .background(ObsidianPalette.terminalBg)
    }

    private var statusStrip: some View {
        HStack(spacing: 10) {
            metricBadge(label: "BLOCKS / DENIALS", value: "\(totalBlockCount)", color: totalBlockCount > 0 ? ObsidianPalette.crimson : ObsidianPalette.emerald)
            metricBadge(label: "PENDING APPROVALS", value: "\(approvalCenterModel.pendingChallenges.count)", color: approvalCenterModel.pendingChallenges.isEmpty ? ObsidianPalette.cyan : ObsidianPalette.amber)

            Spacer()

            ObsidianActionButton(
                title: "Access Control",
                symbol: "folder.badge.gearshape",
                tint: ObsidianPalette.emerald,
                compact: true,
                action: onOpenAccessControl
            )
            .help("Open Access Control (Mounted Volumes, Grants & Allowed Apps)")

            ObsidianActionButton(
                title: "Approvals",
                symbol: "checkmark.shield",
                tint: approvalCenterModel.pendingChallenges.isEmpty ? ObsidianPalette.cyan : ObsidianPalette.amber,
                compact: true,
                action: onOpenApprovals
            )
            .help("Open local Approval Queue")

            ObsidianActionButton(
                title: "Kill Switch (\(hudController.killSwitchSymbol))",
                symbol: "xmark.octagon.fill",
                tint: ObsidianPalette.crimson,
                filled: true,
                compact: true
            ) {
                hudController.triggerEmergencyKillSwitch()
            }
            .help("Immediately revoke active GUI & Terminal supervision leases")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(ObsidianPalette.subtleFill)
    }

    private var leasesStrip: some View {
        HStack(spacing: 12) {
            HStack(spacing: 6) {
                Circle()
                    .fill(hudController.activeSession != nil ? (hudController.isPaused ? ObsidianPalette.amber : ObsidianPalette.emerald) : .secondary)
                    .frame(width: 7, height: 7)
                if hudController.activeSession != nil {
                    Text("GUI Lease: \(hudController.isPaused ? "Paused" : "Live") · \(hudController.remainingTimeText)")
                        .font(.system(size: 10, design: .monospaced))
                    ObsidianActionButton(
                        title: hudController.isPaused ? "Resume" : "Pause",
                        symbol: hudController.isPaused ? "play.fill" : "pause.fill",
                        tint: ObsidianPalette.amber,
                        compact: true
                    ) {
                        if hudController.isPaused { hudController.resumeSession() } else { hudController.pauseSession() }
                    }
                    ObsidianActionButton(
                        title: "Stop",
                        symbol: "stop.fill",
                        tint: ObsidianPalette.crimson,
                        compact: true
                    ) {
                        hudController.stopSession()
                    }
                } else {
                    Text("GUI Lease: Inactive")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }

            Divider().frame(height: 16)

            HStack(spacing: 6) {
                Circle()
                    .fill(hudController.activeTerminalSession != nil ? (hudController.isTerminalPaused ? ObsidianPalette.amber : ObsidianPalette.teal) : .secondary)
                    .frame(width: 7, height: 7)
                if hudController.activeTerminalSession != nil {
                    Text("Terminal Lease: \(hudController.isTerminalPaused ? "Paused" : "Live") · \(hudController.terminalRemainingTimeText)")
                        .font(.system(size: 10, design: .monospaced))
                    ObsidianActionButton(
                        title: hudController.isTerminalPaused ? "Resume" : "Pause",
                        symbol: hudController.isTerminalPaused ? "play.fill" : "pause.fill",
                        tint: ObsidianPalette.amber,
                        compact: true
                    ) {
                        if hudController.isTerminalPaused { hudController.resumeTerminalSession() } else { hudController.pauseTerminalSession() }
                    }
                    ObsidianActionButton(
                        title: "Stop",
                        symbol: "stop.fill",
                        tint: ObsidianPalette.crimson,
                        compact: true
                    ) {
                        hudController.stopTerminalSession()
                    }
                } else {
                    Text("Terminal Lease: Inactive")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Color.black.opacity(0.24))
    }

    private var filterToolbar: some View {
        HStack(spacing: 6) {
            ForEach(SecurityMonitorFilter.allCases) { f in
                let selected = (model.filter == f)
                Button {
                    model.filter = f
                } label: {
                    Text(f.rawValue)
                        .font(.system(size: 10, weight: selected ? .bold : .regular, design: .monospaced))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                        .background(selected ? ObsidianPalette.crimson.opacity(0.20) : ObsidianPalette.subtleFill, in: Capsule())
                        .overlay(Capsule().strokeBorder(selected ? ObsidianPalette.crimson.opacity(0.55) : ObsidianPalette.hairline, lineWidth: 1))
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
            }
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    private func metricBadge(label: String, value: String, color: Color) -> some View {
        HStack(spacing: 6) {
            Text(label)
                .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundStyle(color)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(color.opacity(0.10), in: RoundedRectangle(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(color.opacity(0.28), lineWidth: 1))
    }
}
