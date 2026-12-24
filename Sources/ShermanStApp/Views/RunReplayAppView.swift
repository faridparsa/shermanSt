import AppKit
import ShermanStCore
import SwiftUI

struct RunReplayFrame: Identifiable, Equatable {
    let id: UUID
    let relativePath: String
    let filename: String
    let image: NSImage
    let logicalWidth: Int
    let logicalHeight: Int
    let clickPoint: CGPoint?
    let actionLabel: String
    let timestamp: Date
}

/// Strictly isolated per-window Run Replay session controller.
/// Never mutates `LiveScreenPreviewModel` or `ExecutionTelemetryModel`.
@MainActor
final class RunReplaySessionModel: ObservableObject {
    @Published private(set) var activeRunRef: DesktopRunReference?
    @Published private(set) var frames: [RunReplayFrame] = []
    @Published var currentIndex: Int = 0
    @Published private(set) var isPlaying: Bool = false
    @Published var playbackSpeed: ReplayPlaybackSpeed = .oneX
    @Published var isLooping: Bool = true
    @Published var showClickReticle: Bool = true
    @Published private(set) var isLoaded: Bool = false

    private var timer: Timer?

    init(runRef: DesktopRunReference? = nil) {
        self.activeRunRef = runRef
    }

    var currentFrame: RunReplayFrame? {
        guard currentIndex >= 0, currentIndex < frames.count else { return nil }
        return frames[currentIndex]
    }

    func load(runRef: DesktopRunReference, using manager: ProjectWorkspaceManager) {
        stopPlayback()
        self.activeRunRef = runRef
        self.currentIndex = 0

        let traceSteps = manager.loadRunTrace(
            projectSlug: runRef.projectSlug,
            runFolderName: runRef.runFolderName
        )?.steps ?? []

        let entries = manager.listRunSubfolderEntries(
            projectSlug: runRef.projectSlug,
            runFolderName: runRef.runFolderName,
            subfolder: "screenshots"
        )
        .filter { entry in
            let lower = entry.name.lowercased()
            return entry.kind == .file && (lower.hasSuffix(".png") || lower.hasSuffix(".jpg") || lower.hasSuffix(".jpeg"))
        }
        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }

        var built: [RunReplayFrame] = []
        built.reserveCapacity(entries.count)
        for entry in entries {
            guard let data = manager.readManagedEntryData(relativePath: entry.relativePath, maxBytes: 8 * 1_048_576),
                  let image = NSImage(data: data) else {
                continue
            }
            let matchedStep = traceSteps.min {
                abs($0.timestamp.timeIntervalSince(entry.modifiedAt)) < abs($1.timestamp.timeIntervalSince(entry.modifiedAt))
            }
            let withinDelta = matchedStep.map { abs($0.timestamp.timeIntervalSince(entry.modifiedAt)) <= 6.0 } ?? false
            let pt: CGPoint? = {
                guard withinDelta,
                      let x = matchedStep?.clickPointX,
                      let y = matchedStep?.clickPointY else { return nil }
                return CGPoint(x: x, y: y)
            }()
            let label = withinDelta ? (matchedStep?.operation ?? entry.name) : entry.name

            built.append(RunReplayFrame(
                id: UUID(),
                relativePath: entry.relativePath,
                filename: entry.name,
                image: image,
                logicalWidth: Int(max(1, image.size.width)),
                logicalHeight: Int(max(1, image.size.height)),
                clickPoint: pt,
                actionLabel: label,
                timestamp: entry.modifiedAt
            ))
        }

        self.frames = built
        self.isLoaded = true
    }

    func stepBackward() {
        stopPlayback()
        guard !frames.isEmpty else { return }
        if currentIndex > 0 {
            currentIndex -= 1
        } else if isLooping {
            currentIndex = frames.count - 1
        }
    }

    func stepForward() {
        stopPlayback()
        guard !frames.isEmpty else { return }
        if currentIndex + 1 < frames.count {
            currentIndex += 1
        } else if isLooping {
            currentIndex = 0
        }
    }

    func togglePlayback() {
        if isPlaying {
            stopPlayback()
        } else {
            startPlayback()
        }
    }

    func startPlayback() {
        guard !frames.isEmpty else { return }
        if currentIndex >= frames.count - 1 {
            currentIndex = 0
        }
        isPlaying = true
        scheduleTimer()
    }

    func stopPlayback() {
        isPlaying = false
        timer?.invalidate()
        timer = nil
    }

    func setSpeed(_ speed: ReplayPlaybackSpeed) {
        playbackSpeed = speed
        if isPlaying {
            scheduleTimer()
        }
    }

    private func scheduleTimer() {
        timer?.invalidate()
        let interval = playbackSpeed.timerIntervalSeconds
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isPlaying, !self.frames.isEmpty else { return }
                if self.currentIndex + 1 < self.frames.count {
                    self.currentIndex += 1
                } else if self.isLooping {
                    self.currentIndex = 0
                } else {
                    self.stopPlayback()
                }
            }
        }
    }
}

struct RunReplayAppView: View {
    let initialRunRef: DesktopRunReference?
    @ObservedObject var workspaceManager: ProjectWorkspaceManager
    let onOpenRunInspector: (DesktopRunReference) -> Void
    let onOpenArtifactPreview: (String, String) -> Void
    let onOpenProjectsAndFiles: () -> Void

    @StateObject private var sessionModel = RunReplaySessionModel()

    private static let frameTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider().overlay(ObsidianPalette.amber.opacity(0.22))

            if let runRef = sessionModel.activeRunRef {
                if sessionModel.frames.isEmpty {
                    emptyFramesView(runRef: runRef)
                } else {
                    stageViewport
                    Divider().overlay(ObsidianPalette.hairline)
                    playbackControlsBar
                    Divider().overlay(ObsidianPalette.hairline)
                    filmstripBar
                }
            } else {
                runChooserView
            }
        }
        .background(ObsidianPalette.terminalBg)
        .onAppear {
            if let initialRunRef, sessionModel.activeRunRef?.runID != initialRunRef.runID {
                sessionModel.load(runRef: initialRunRef, using: workspaceManager)
            }
        }
        .onDisappear {
            sessionModel.stopPlayback()
        }
    }

    private var headerBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "play.rectangle.fill")
                .font(.caption)
                .foregroundStyle(ObsidianPalette.amber)

            if let ref = sessionModel.activeRunRef {
                VStack(alignment: .leading, spacing: 1) {
                    Text(ref.runTitle)
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                    Text("\(ref.projectName) · \(sessionModel.frames.count) frames")
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            } else {
                Text("Select a Run to Replay")
                    .font(.caption.weight(.semibold))
            }

            Spacer()

            if let ref = sessionModel.activeRunRef {
                Button {
                    sessionModel.load(runRef: ref, using: workspaceManager)
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, compact: true))
                .help("Reload screenshots for this run")

                if let frame = sessionModel.currentFrame {
                    Button {
                        onOpenArtifactPreview(frame.relativePath, frame.filename)
                    } label: {
                        Label("Preview", systemImage: "eye")
                    }
                    .buttonStyle(.obsidian(tint: ObsidianPalette.teal, compact: true))
                    .help("Open current frame in Artifact Preview")

                    Button {
                        workspaceManager.revealInFinder(relativePath: frame.relativePath)
                    } label: {
                        Image(systemName: "folder")
                    }
                    .buttonStyle(.obsidian(tint: .secondary, compact: true))
                    .help("Reveal current screenshot in Finder")
                }

                Button {
                    onOpenRunInspector(ref)
                } label: {
                    Label("Run Inspector", systemImage: "doc.text.magnifyingglass")
                }
                .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, prominent: true, compact: true))
                .help("Open synchronized Run Inspector for trace, terminal logs, and artifacts")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(ObsidianPalette.subtleFill)
    }

    @ViewBuilder
    private var stageViewport: some View {
        if let frame = sessionModel.currentFrame {
            GeometryReader { geo in
                ZStack {
                    Color.black.opacity(0.45)

                    Image(nsImage: frame.image)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(maxWidth: geo.size.width - 16, maxHeight: geo.size.height - 16)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                    if sessionModel.showClickReticle,
                       let pt = frame.clickPoint,
                       frame.logicalWidth > 0,
                       frame.logicalHeight > 0 {
                        let nx = min(max(0, pt.x / Double(frame.logicalWidth)), 1)
                        let ny = min(max(0, pt.y / Double(frame.logicalHeight)), 1)
                        ReticleCrosshairBadge(label: frame.actionLabel)
                            .position(x: geo.size.width * nx, y: geo.size.height * ny)
                            .allowsHitTesting(false)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay(alignment: .topLeading) {
                    HStack(spacing: 6) {
                        Text(frame.actionLabel)
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(ObsidianPalette.amber, in: Capsule())

                        Text(Self.frameTimeFormatter.string(from: frame.timestamp))
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Color.black.opacity(0.72), in: Capsule())
                    }
                    .padding(10)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var playbackControlsBar: some View {
        HStack(spacing: 8) {
            Button {
                sessionModel.stepBackward()
            } label: {
                Image(systemName: "backward.frame.fill")
            }
            .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, compact: true))
            .help("Previous frame (←)")

            Button {
                sessionModel.togglePlayback()
            } label: {
                Label(sessionModel.isPlaying ? "Pause" : "Play", systemImage: sessionModel.isPlaying ? "pause.fill" : "play.fill")
            }
            .buttonStyle(.obsidian(tint: sessionModel.isPlaying ? ObsidianPalette.amber : ObsidianPalette.emerald, prominent: true, compact: true))
            .help("Play / Pause replay (Space)")

            Button {
                sessionModel.stepForward()
            } label: {
                Image(systemName: "forward.frame.fill")
            }
            .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, compact: true))
            .help("Next frame (→)")

            Text("Frame \(sessionModel.currentIndex + 1) / \(sessionModel.frames.count)")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.secondary)

            Spacer()

            ObsidianSegmentedControl(
                options: ReplayPlaybackSpeed.allCases,
                selection: Binding(
                    get: { sessionModel.playbackSpeed },
                    set: { sessionModel.setSpeed($0) }
                ),
                label: { $0.label },
                tint: ObsidianPalette.cyan
            )
            .frame(width: 176)
            .help("Adjust replay playback speed")

            Toggle("Loop", isOn: $sessionModel.isLooping)
                .toggleStyle(.obsidian(tint: ObsidianPalette.emerald))
                .font(.caption2)
                .help("Loop back to frame 1 when replay reaches the end")

            Toggle("Reticle", isOn: $sessionModel.showClickReticle)
                .toggleStyle(.obsidian(tint: ObsidianPalette.cyan))
                .font(.caption2)
                .help("Show or hide recorded pointer click reticle overlay")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(ObsidianPalette.subtleFill)
    }

    private var filmstripBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(Array(sessionModel.frames.enumerated()), id: \.element.id) { idx, frame in
                    let isSelected = (idx == sessionModel.currentIndex)
                    Button {
                        sessionModel.stopPlayback()
                        sessionModel.currentIndex = idx
                    } label: {
                        VStack(spacing: 2) {
                            Image(nsImage: frame.image)
                                .resizable()
                                .aspectRatio(contentMode: .fill)
                                .frame(width: 64, height: 40)
                                .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                                        .strokeBorder(isSelected ? ObsidianPalette.amber : ObsidianPalette.hairlineStrong, lineWidth: isSelected ? 2 : 1)
                                )
                            Text("#\(idx + 1)")
                                .font(.system(size: 8.5, weight: isSelected ? .bold : .regular, design: .monospaced))
                                .foregroundStyle(isSelected ? ObsidianPalette.amber : .secondary)
                        }
                    }
                    .buttonStyle(.plain)
                    .help("Jump to frame #\(idx + 1): \(frame.filename)")
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
        .frame(height: 68)
        .background(Color.black.opacity(0.28))
    }

    private func emptyFramesView(runRef: DesktopRunReference) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "photo.on.rectangle.angled")
                .font(.largeTitle)
                .foregroundStyle(ObsidianPalette.amber.opacity(0.75))
            Text("No Saved Screenshots for '\(runRef.runTitle)'")
                .font(.headline)
            Text("Screenshots captured via screen.capture or Save Snapshot during this run appear here automatically without disturbing Live Screen Feed.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)
            Button("Open Run Inspector") {
                onOpenRunInspector(runRef)
            }
            .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, prominent: true, compact: true))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
    }

    private var runChooserView: some View {
        let allRuns = workspaceManager.allProjectRuns()
        return VStack(spacing: 10) {
            if allRuns.isEmpty {
                Text("No saved runs found yet. Start or complete a run in Projects & Files.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("Open Projects & Files", action: onOpenProjectsAndFiles)
                    .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, prominent: true, compact: true))
            } else {
                Text("Choose a saved run to open in Run Replay:")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.top, 12)

                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(allRuns, id: \.run.id) { item in
                            let ref = DesktopRunReference(
                                projectID: item.project.id,
                                projectSlug: item.project.slug,
                                projectName: item.project.name,
                                runID: item.run.id,
                                runFolderName: item.run.folderName,
                                runTitle: item.run.title
                            )
                            Button {
                                sessionModel.load(runRef: ref, using: workspaceManager)
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(item.run.title)
                                            .font(.caption.weight(.semibold))
                                        Text("\(item.project.name) · \(item.run.stepCount) steps · \(item.run.folderName)")
                                            .font(.system(size: 9.5, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Image(systemName: "play.circle.fill")
                                        .foregroundStyle(ObsidianPalette.amber)
                                }
                                .padding(9)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                                .background(ObsidianPalette.subtleFill, in: RoundedRectangle(cornerRadius: 8))
                                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(ObsidianPalette.hairline, lineWidth: 1))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.bottom, 12)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
