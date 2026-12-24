import AppKit
import SwiftUI

/// Pro Flight Replay Deck rendered beneath `// LIVE SCREEN FEED` in both
/// Spatial Canvas and Split View Pro Cockpit.
struct ProFlightReplayDeckView: View {
    @ObservedObject var screenPreviewModel: LiveScreenPreviewModel
    @ObservedObject var workspaceManager: ProjectWorkspaceManager

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    var body: some View {
        let frames = screenPreviewModel.flightFrames
        let count = frames.count
        let currentIdx = screenPreviewModel.selectedFlightFrameIndex ?? max(0, count - 1)
        let activeFrame: CapturedFlightFrame? = (count > 0 && currentIdx < count) ? frames[currentIdx] : nil

        VStack(spacing: 6) {
            // Top transport & status strip
            HStack(spacing: 6) {
                Button {
                    screenPreviewModel.stepBackward()
                } label: {
                    Image(systemName: "backward.frame.fill")
                }
                .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, compact: true))
                .disabled(count == 0)
                .help("Previous replay frame (Left Arrow)")

                Button {
                    screenPreviewModel.togglePlayback()
                } label: {
                    Image(systemName: screenPreviewModel.isPlayingReplay ? "pause.fill" : "play.fill")
                }
                .buttonStyle(.obsidian(tint: screenPreviewModel.isPlayingReplay ? ObsidianPalette.amber : ObsidianPalette.cyan, prominent: true, compact: true))
                .disabled(count == 0)
                .help(screenPreviewModel.isPlayingReplay ? "Pause replay (Space)" : "Play replay frames (Space)")

                Button {
                    screenPreviewModel.stepForward()
                } label: {
                    Image(systemName: "forward.frame.fill")
                }
                .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, compact: true))
                .disabled(count == 0)
                .help("Next replay frame (Right Arrow)")

                // Playback speed selector
                ObsidianDropdownMenuButton(
                    title: screenPreviewModel.playbackSpeed.label,
                    showChevron: false,
                    tint: ObsidianPalette.cyan,
                    compact: true,
                    menuTitle: "Playback Speed",
                    minWidth: 140
                ) {
                    ReplayPlaybackSpeed.allCases.map { speed in
                        .action(
                            id: "speed.\(speed.rawValue)",
                            title: speed.label,
                            tint: ObsidianPalette.cyan,
                            isChecked: screenPreviewModel.playbackSpeed == speed
                        ) {
                            screenPreviewModel.updatePlaybackSpeed(speed)
                        }
                    }
                }
                .help("Select replay playback speed (0.5x, 1x, 2x, 4x)")

                Button {
                    screenPreviewModel.isLooping.toggle()
                } label: {
                    Image(systemName: "repeat")
                }
                .buttonStyle(.obsidian(tint: screenPreviewModel.isLooping ? ObsidianPalette.emerald : .secondary, compact: true))
                .help("Loop back to frame 1 when replay reaches the end")

                Button {
                    screenPreviewModel.showClickReticle.toggle()
                } label: {
                    Image(systemName: "scope")
                }
                .buttonStyle(.obsidian(tint: screenPreviewModel.showClickReticle ? ObsidianPalette.cyan : .secondary, compact: true))
                .help("Show or hide coordinate click/scroll reticle markers on replay frames")

                Spacer(minLength: 4)

                if let activeFrame {
                    Text("\(currentIdx + 1) / \(count)")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(ObsidianPalette.cyan)
                        .help("Current replay step index out of buffered frames")

                    Text(Self.timeFormatter.string(from: activeFrame.timestamp))
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(.secondary)

                    Text(activeFrame.actionLabel)
                        .font(.system(size: 9, weight: .semibold, design: .monospaced))
                        .lineLimit(1)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(ObsidianPalette.hoverFill, in: Capsule())
                        .help("Operation recorded for this frame: \(activeFrame.actionLabel)")

                    if let savedRel = activeFrame.savedRelativePath {
                        Button {
                            workspaceManager.openManagedEntryInDefaultApp(relativePath: savedRel)
                        } label: {
                            Image(systemName: "arrow.up.right.square")
                        }
                        .buttonStyle(.obsidian(tint: ObsidianPalette.teal, compact: true))
                        .help("Open saved screenshot in default macOS app (\(savedRel))")

                        Button {
                            workspaceManager.revealInFinder(relativePath: savedRel)
                        } label: {
                            Image(systemName: "folder")
                        }
                        .buttonStyle(.obsidian(tint: .secondary, compact: true))
                        .help("Reveal saved screenshot file in Finder")
                    }
                }

                Button("LIVE") {
                    screenPreviewModel.returnToLive()
                }
                .buttonStyle(.obsidian(tint: screenPreviewModel.selectedFlightFrameIndex == nil ? ObsidianPalette.emerald : ObsidianPalette.amber, prominent: true, compact: true))
                .help("Exit replay and return to live screen feed (Esc)")
            }

            // Horizontally scrollable filmstrip of captured frames
            if count > 0 {
                ScrollViewReader { scrollProxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(Array(frames.enumerated()), id: \.element.id) { idx, frame in
                                let isSelected = (screenPreviewModel.selectedFlightFrameIndex == idx)
                                Button {
                                    screenPreviewModel.pausePlayback()
                                    screenPreviewModel.selectFrame(at: idx)
                                } label: {
                                    VStack(spacing: 2) {
                                        Image(nsImage: frame.image)
                                            .resizable()
                                            .aspectRatio(contentMode: .fill)
                                            .frame(width: 56, height: 34)
                                            .clipped()
                                            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                                            .overlay(
                                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                                    .strokeBorder(
                                                        isSelected ? ObsidianPalette.cyan : ObsidianPalette.hairlineStrong,
                                                        lineWidth: isSelected ? 2 : 1
                                                    )
                                            )
                                        Text("#\(idx + 1)")
                                            .font(.system(size: 8, weight: isSelected ? .bold : .medium, design: .monospaced))
                                            .foregroundStyle(isSelected ? ObsidianPalette.cyan : .secondary)
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .id(frame.id)
                                .help("Jump to frame #\(idx + 1): \(frame.actionLabel) at \(Self.timeFormatter.string(from: frame.timestamp))")
                            }
                        }
                        .padding(.horizontal, 2)
                    }
                    .frame(height: 50)
                    .onChange(of: screenPreviewModel.selectedFlightFrameIndex) { _, newIdx in
                        if let newIdx, newIdx >= 0 && newIdx < frames.count {
                            withAnimation(.easeOut(duration: 0.14)) {
                                scrollProxy.scrollTo(frames[newIdx].id, anchor: .center)
                            }
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color.black.opacity(0.32))
        .overlay(alignment: .top) {
            Divider().overlay(ObsidianPalette.cyan.opacity(0.18))
        }
    }
}
