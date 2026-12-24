import ShermanStCore
import SwiftUI

@MainActor
private final class MissionControlViewModel: ObservableObject {
    @Published var isShowingSaveField: Bool = false
    @Published var newLayoutName: String = ""
}

struct MissionControlOverlayView: View {
    @ObservedObject var desktopStore: ObsidianDesktopStore
    @ObservedObject var telemetryModel: ExecutionTelemetryModel
    @ObservedObject var liveTerminalModel: LiveTerminalSessionModel
    let approvalCenterModel: LocalApprovalCenterModel

    @StateObject private var model = MissionControlViewModel()

    private let columns = [
        GridItem(.adaptive(minimum: 220, maximum: 280), spacing: 16)
    ]

    var body: some View {
        ZStack {
            Color.black.opacity(0.68)
                .ignoresSafeArea()
                .onTapGesture {
                    desktopStore.isMissionControlOpen = false
                }

            VStack(spacing: 18) {
                presetsStrip

                if desktopStore.windows.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "square.grid.3x2")
                            .font(.largeTitle)
                            .foregroundStyle(ObsidianPalette.cyan.opacity(0.7))
                        Text("No Sherman App Windows Open")
                            .font(.headline)
                        Text("Pick a Layout Preset above or launch any Sherman App from the Dock.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVGrid(columns: columns, spacing: 16) {
                            ForEach(desktopStore.windows.sorted { $0.zIndex > $1.zIndex }) { win in
                                missionCard(for: win)
                            }
                        }
                        .padding(24)
                    }
                }
            }
            .padding(.top, 18)
        }
    }

    private var presetsStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                ForEach(ObsidianDesktopLayoutPreset.allCases) { preset in
                    let active = (desktopStore.activePresetID == preset.rawValue)
                    Button {
                        desktopStore.applyPreset(preset)
                    } label: {
                        Label(preset.displayName, systemImage: preset.symbolName)
                            .font(.system(size: 11, weight: .semibold))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(active ? ObsidianPalette.cyan.opacity(0.24) : ObsidianPalette.hoverFill, in: Capsule())
                            .overlay(Capsule().strokeBorder(active ? ObsidianPalette.cyan.opacity(0.7) : ObsidianPalette.hairlineStrong, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }

                ForEach(desktopStore.customLayouts) { custom in
                    let active = (desktopStore.activePresetID == custom.id)
                    HStack(spacing: 4) {
                        Button {
                            desktopStore.applyCustomLayout(id: custom.id)
                        } label: {
                            Text(custom.name)
                                .font(.system(size: 11, weight: .semibold))
                        }
                        .buttonStyle(.plain)

                        Button {
                            desktopStore.deleteCustomLayout(id: custom.id)
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 8.5, weight: .bold))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 11)
                    .padding(.vertical, 6)
                    .background(active ? ObsidianPalette.emerald.opacity(0.22) : ObsidianPalette.hoverFill, in: Capsule())
                    .overlay(Capsule().strokeBorder(active ? ObsidianPalette.emerald.opacity(0.65) : ObsidianPalette.hairlineStrong, lineWidth: 1))
                }

                if model.isShowingSaveField {
                    HStack(spacing: 6) {
                        TextField("Layout name…", text: $model.newLayoutName)
                            .textFieldStyle(.obsidian(accent: ObsidianPalette.emerald, monospaced: false, compact: true))
                            .frame(width: 150)
                        Button("Save") {
                            _ = desktopStore.saveCustomLayout(name: model.newLayoutName)
                            model.newLayoutName = ""
                            model.isShowingSaveField = false
                        }
                        .buttonStyle(.obsidian(tint: ObsidianPalette.emerald, prominent: true, compact: true))
                        .disabled(model.newLayoutName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                } else {
                    Button {
                        model.isShowingSaveField = true
                    } label: {
                        Label("+ Save Current Layout", systemImage: "plus.square.on.square")
                            .font(.system(size: 11, weight: .semibold))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(ObsidianPalette.emerald.opacity(0.16), in: Capsule())
                            .overlay(Capsule().strokeBorder(ObsidianPalette.emerald.opacity(0.45), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 24)
        }
    }

    private func missionCard(for win: DesktopWindowInstance) -> some View {
        let isFocused = (desktopStore.focusedWindowID == win.id && !win.isMinimized)
        let accent = win.appKind.accentColor
        let liveBadge = statusSummary(for: win)

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                Image(systemName: win.appKind.symbolName)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(accent)

                Text(win.title)
                    .font(.caption.weight(.bold))
                    .lineLimit(1)

                Spacer()

                Button {
                    desktopStore.closeWindow(id: win.id)
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Close window")
            }

            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.black.opacity(0.40))
                VStack(spacing: 6) {
                    Image(systemName: win.appKind.symbolName)
                        .font(.title2)
                        .foregroundStyle(accent.opacity(0.85))
                    Text(liveBadge)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 8)
                }
            }
            .frame(height: 112)

            HStack {
                Text(win.isMinimized ? "MINIMIZED" : (isFocused ? "FOCUSED" : "OPEN"))
                    .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(win.isMinimized ? ObsidianPalette.amber : (isFocused ? ObsidianPalette.emerald : .secondary))
                Spacer()
                Text("\(Int(win.frame.width))×\(Int(win.frame.height))")
                    .font(.system(size: 8.5, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .background(ObsidianPalette.canvas.opacity(0.92), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(accent.opacity(isFocused ? 0.78 : 0.30), lineWidth: isFocused ? 1.6 : 1)
        )
        .contentShape(Rectangle())
        .onTapGesture {
            desktopStore.focusWindow(id: win.id)
            desktopStore.isMissionControlOpen = false
        }
    }

    private func statusSummary(for win: DesktopWindowInstance) -> String {
        switch win.appKind {
        case .approvals:
            let count = approvalCenterModel.pendingChallenges.count
            return count > 0 ? "\(count) approval(s) waiting" : "Queue clear"
        case .structuredTerminal:
            return liveTerminalModel.isRunning ? "Running: \(liveTerminalModel.commandSummary)" : "Live stream ready"
        case .executionMatrix:
            return "\(telemetryModel.steps.count) recorded step(s)"
        case .runReplay, .runInspector, .artifactPreview:
            return win.subtitle ?? win.title
        default:
            return "\(Int(win.frame.width))×\(Int(win.frame.height)) window"
        }
    }
}
