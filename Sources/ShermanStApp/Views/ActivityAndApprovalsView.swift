import SwiftUI

@MainActor
private final class ActivityAndApprovalsModel: ObservableObject {
    enum Tab: String, CaseIterable, Identifiable {
        case approvals = "Approvals"
        case activityLog = "Activity Log"

        var id: String { rawValue }

        var symbolName: String {
            switch self {
            case .approvals: return "checkmark.shield"
            case .activityLog: return "clock.arrow.circlepath"
            }
        }
    }

    @Published var selectedTab: Tab = .approvals
}

struct ActivityAndApprovalsView: View {
    let approvalCenterModel: LocalApprovalCenterModel
    @ObservedObject var activityLog: LocalActivityLog
    @ObservedObject var liveTerminal: LiveTerminalSessionModel
    @StateObject private var model = ActivityAndApprovalsModel()

    var body: some View {
        let pendingCount = approvalCenterModel.pendingChallenges.count
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.shield")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(pendingCount > 0 ? ObsidianPalette.amber : ObsidianPalette.cyan)
                    Text("// ACTIVITY & APPROVALS")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(pendingCount > 0 ? ObsidianPalette.amber : ObsidianPalette.cyan)
                    Spacer()
                    Text("\(activityLog.entries.count) EVENTS")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: 6) {
                    ForEach(ActivityAndApprovalsModel.Tab.allCases) { tab in
                        let isSelected = (model.selectedTab == tab)
                        let tint = (tab == .approvals && pendingCount > 0) ? ObsidianPalette.amber : ObsidianPalette.cyan
                        Button {
                            model.selectedTab = tab
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: tab.symbolName)
                                    .font(.system(size: 10))
                                Text(tab.rawValue)
                                    .font(.system(size: 10, weight: isSelected ? .bold : .medium, design: .monospaced))
                                if tab == .approvals && pendingCount > 0 {
                                    Text("\(pendingCount)")
                                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                                        .foregroundStyle(.black)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(ObsidianPalette.amber, in: Capsule())
                                }
                            }
                            .foregroundStyle(isSelected ? tint : .secondary)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .contentShape(Rectangle())
                            .background(isSelected ? tint.opacity(0.14) : ObsidianPalette.subtleFill, in: Capsule())
                            .overlay(
                                Capsule().strokeBorder(
                                    isSelected ? tint.opacity(0.45) : ObsidianPalette.hoverFill,
                                    lineWidth: 1
                                )
                            )
                        }
                        .buttonStyle(.plain)
                        .help("Switch to \(tab.rawValue)")
                    }
                    Spacer()
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(ObsidianPalette.subtleFill)

            Divider()
                .overlay(ObsidianPalette.cyan.opacity(0.18))

            switch model.selectedTab {
            case .approvals:
                ApprovalCenterView(model: approvalCenterModel)
            case .activityLog:
                ActivityView(activityLog: activityLog, liveTerminal: liveTerminal)
            }
        }
        .background(ObsidianPalette.canvas.opacity(0.65))
        .onChange(of: approvalCenterModel.pendingChallenges.count) { _, newCount in
            if newCount > 0 {
                model.selectedTab = .approvals
            }
        }
    }
}
