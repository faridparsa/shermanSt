import SwiftUI

@MainActor
private final class ActivityFilterModel: ObservableObject {
    @Published var selectedOutcome: ActivityOutcome? = nil
    @Published var selectedConnectionID: String? = nil
    @Published var selectedTargetID: String? = nil
}

struct ActivityView: View {
    @ObservedObject var activityLog: LocalActivityLog
    @ObservedObject var liveTerminal: LiveTerminalSessionModel
    @StateObject private var filterModel = ActivityFilterModel()

    private var availableConnections: [(raw: String, label: String)] {
        var seen = Set<String>()
        var result: [(raw: String, label: String)] = []
        for e in activityLog.entries {
            if let raw = e.connectionIDRaw, seen.insert(raw).inserted {
                result.append((raw, e.connectionDisplayName ?? raw))
            }
        }
        return result.sorted { $0.label < $1.label }
    }

    private var availableTargets: [(raw: String, label: String)] {
        var seen = Set<String>()
        var result: [(raw: String, label: String)] = []
        for e in activityLog.entries {
            if let raw = e.targetIDRaw, seen.insert(raw).inserted {
                result.append((raw, e.targetDisplayName ?? raw))
            }
        }
        return result.sorted { $0.label < $1.label }
    }

    private var filteredEntries: [LocalActivityEntry] {
        activityLog.entries.filter { entry in
            if let selectedOutcome = filterModel.selectedOutcome, entry.outcome != selectedOutcome {
                return false
            }
            if let conn = filterModel.selectedConnectionID, entry.connectionIDRaw != conn {
                return false
            }
            if let tgt = filterModel.selectedTargetID, entry.targetIDRaw != tgt {
                return false
            }
            return true
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                outcomePill(title: "All", isSelected: filterModel.selectedOutcome == nil, tint: ObsidianPalette.cyan) {
                    filterModel.selectedOutcome = nil
                }
                ForEach(ActivityOutcome.allCases, id: \.self) { outcome in
                    outcomePill(
                        title: outcome.rawValue,
                        isSelected: filterModel.selectedOutcome == outcome,
                        tint: color(for: outcome)
                    ) {
                        filterModel.selectedOutcome = outcome
                    }
                }

                if !availableConnections.isEmpty {
                    let connTitle = filterModel.selectedConnectionID.flatMap { raw in
                        availableConnections.first(where: { $0.raw == raw })?.label
                    } ?? "All Connections"
                    ObsidianDropdownMenuButton(
                        title: connTitle,
                        symbol: "cable.connector",
                        tint: ObsidianPalette.teal,
                        compact: true,
                        menuTitle: "Filter by Connection",
                        minWidth: 210
                    ) {
                        var items: [ObsidianContextMenuItem] = [
                            .action(id: "act.conn.all", title: "All Connections", isChecked: filterModel.selectedConnectionID == nil) {
                                filterModel.selectedConnectionID = nil
                            }
                        ]
                        for item in availableConnections {
                            items.append(
                                .action(id: "act.conn.\(item.raw)", title: item.label, isChecked: filterModel.selectedConnectionID == item.raw) {
                                    filterModel.selectedConnectionID = item.raw
                                }
                            )
                        }
                        return items
                    }
                }

                if !availableTargets.isEmpty {
                    let tgtTitle = filterModel.selectedTargetID.flatMap { raw in
                        availableTargets.first(where: { $0.raw == raw })?.label
                    } ?? "All Targets"
                    ObsidianDropdownMenuButton(
                        title: tgtTitle,
                        symbol: "desktopcomputer",
                        tint: ObsidianPalette.amber,
                        compact: true,
                        menuTitle: "Filter by Target",
                        minWidth: 200
                    ) {
                        var items: [ObsidianContextMenuItem] = [
                            .action(id: "act.tgt.all", title: "All Targets", isChecked: filterModel.selectedTargetID == nil) {
                                filterModel.selectedTargetID = nil
                            }
                        ]
                        for item in availableTargets {
                            items.append(
                                .action(id: "act.tgt.\(item.raw)", title: item.label, isChecked: filterModel.selectedTargetID == item.raw) {
                                    filterModel.selectedTargetID = item.raw
                                }
                            )
                        }
                        return items
                    }
                }

                Spacer()

                Button {
                    activityLog.clear()
                } label: {
                    Label("Clear", systemImage: "trash")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                }
                .buttonStyle(.obsidian(compact: true))
                .disabled(activityLog.entries.isEmpty)
                .help("Clear local activity audit entries from this session")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color.white.opacity(0.02))

            if liveTerminal.hasContent {
                Divider().overlay(Color.white.opacity(0.08))
                liveTerminalDrawer
            }

            Divider().overlay(Color.white.opacity(0.08))

            if filteredEntries.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.title2)
                        .foregroundStyle(ObsidianPalette.cyan.opacity(0.72))
                    Text(activityLog.entries.isEmpty ? "No Activity Yet" : "No Matching Entries")
                        .font(.caption.weight(.semibold))
                    Text(
                        activityLog.entries.isEmpty
                            ? "Completed, denied, and blocked MCP operations stream here without exposing secrets."
                            : "Try switching the outcome filter above."
                    )
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 320)
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(filteredEntries) { entry in
                            let tint = color(for: entry.outcome)
                            HStack(alignment: .top, spacing: 10) {
                                Image(systemName: entry.outcome.symbol)
                                    .foregroundStyle(tint)
                                    .font(.system(size: 13))
                                    .padding(.top, 2)

                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 6) {
                                        Text(entry.operation)
                                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                                            .foregroundStyle(ObsidianPalette.cyan)
                                        Text(entry.outcome.rawValue.uppercased())
                                            .font(.system(size: 8, weight: .bold, design: .monospaced))
                                            .foregroundStyle(tint)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(tint.opacity(0.14), in: Capsule())
                                        Text(entry.transport.rawValue)
                                            .font(.system(size: 9, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                        if let connLabel = entry.connectionDisplayName ?? entry.connectionIDRaw,
                                           let tgtLabel = entry.targetDisplayName ?? entry.targetIDRaw {
                                            Text("\(connLabel) → \(tgtLabel)")
                                                .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                                                .lineLimit(1)
                                                .fixedSize(horizontal: true, vertical: false)
                                                .foregroundStyle(ObsidianPalette.teal)
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(ObsidianPalette.teal.opacity(0.14), in: Capsule())
                                        }
                                        Spacer()
                                        Text(entry.timestamp.formatted(date: .omitted, time: .standard))
                                            .font(.system(size: 9, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                    }
                                    if entry.targetSummary != "-" {
                                        Text(entry.targetSummary)
                                            .font(.system(size: 10, design: .monospaced))
                                            .foregroundStyle(.primary.opacity(0.92))
                                            .textSelection(.enabled)
                                    }
                                    Text(entry.detail)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .padding(9)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.black.opacity(0.28), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(tint.opacity(0.22), lineWidth: 1))
                        }
                    }
                    .padding(10)
                    .padding(.bottom, 76)
                }
            }
        }
        .background(ObsidianPalette.terminalBg.opacity(0.45))
    }

    private func outcomePill(title: String, isSelected: Bool, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 9, weight: isSelected ? .bold : .medium, design: .monospaced))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(isSelected ? tint : .secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .contentShape(Rectangle())
                .background(isSelected ? tint.opacity(0.15) : Color.white.opacity(0.03), in: Capsule())
                .overlay(Capsule().strokeBorder(isSelected ? tint.opacity(0.42) : Color.white.opacity(0.08), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .help("Filter activity log by \(title)")
    }

    private var liveTerminalDrawer: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Label("// LIVE TERMINAL", systemImage: "terminal")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(ObsidianPalette.cyan)

                Text(liveTerminal.isRunning ? "RUNNING" : (liveTerminal.exitCode.map { "EXIT \($0)" } ?? "DONE"))
                    .font(.system(size: 8, weight: .bold, design: .monospaced))
                    .foregroundStyle(liveTerminal.isRunning ? ObsidianPalette.emerald : .secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background((liveTerminal.isRunning ? ObsidianPalette.emerald : Color.secondary).opacity(0.16), in: Capsule())

                Text(String(format: "%.1fs", liveTerminal.elapsedSeconds))
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(.secondary)

                if !liveTerminal.workingDirectory.isEmpty {
                    Text(liveTerminal.workingDirectory)
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer()

                if liveTerminal.isRunning {
                    Button("Stop", role: .destructive) {
                        liveTerminal.stopRunningCommand()
                    }
                    .buttonStyle(.obsidian(tint: ObsidianPalette.crimson, prominent: true, compact: true))
                } else {
                    Button("Clear") {
                        liveTerminal.clear()
                    }
                    .buttonStyle(.obsidian(compact: true))
                }
            }

            Text("$ \(liveTerminal.commandSummary)")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.primary)
                .lineLimit(2)
                .textSelection(.enabled)

            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    if !liveTerminal.stdoutText.isEmpty {
                        Text(liveTerminal.stdoutText)
                            .font(.system(size: 10, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    if !liveTerminal.stderrText.isEmpty {
                        Text(liveTerminal.stderrText)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(ObsidianPalette.amber)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    if liveTerminal.stdoutText.isEmpty && liveTerminal.stderrText.isEmpty {
                        Text(liveTerminal.isRunning ? "Waiting for output…" : "(no output)")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(8)
            }
            .frame(maxHeight: 140)
            .background(ObsidianPalette.terminalBg, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.white.opacity(0.08), lineWidth: 1))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Color.white.opacity(0.02))
    }

    private func color(for outcome: ActivityOutcome) -> Color {
        switch outcome {
        case .succeeded: return ObsidianPalette.emerald
        case .denied: return ObsidianPalette.amber
        case .blocked: return ObsidianPalette.crimson
        case .failed: return ObsidianPalette.amber
        }
    }
}
