import AppKit
import Foundation

enum ReplayPlaybackSpeed: Double, CaseIterable, Identifiable {
    case halfX = 0.5
    case oneX = 1.0
    case twoX = 2.0
    case fourX = 4.0

    var id: Double { rawValue }

    var label: String {
        switch self {
        case .halfX: return "0.5x"
        case .oneX: return "1x"
        case .twoX: return "2x"
        case .fourX: return "4x"
        }
    }

    var timerIntervalSeconds: TimeInterval {
        0.9 / rawValue
    }
}

struct CapturedFlightFrame: Identifiable {
    let id: UUID
    let stepID: UUID?
    let image: NSImage
    let sourceLabel: String
    let logicalWidth: Int
    let logicalHeight: Int
    let clickPoint: CGPoint?
    let actionLabel: String
    let timestamp: Date
    let savedRelativePath: String?
}

/// Bounded 30-frame Flight Recorder + Pro Replay Deck state (, ).
@MainActor
final class LiveScreenPreviewModel: ObservableObject {
    static let maximumFlightFrames = 30

    @Published private(set) var latestImage: NSImage?
    @Published private(set) var latestSourceLabel: String = ""
    @Published private(set) var latestResolutionText: String = ""
    @Published private(set) var lastCapturedAt: Date?
    @Published private(set) var flightFrames: [CapturedFlightFrame] = []
    @Published private(set) var inspectedRunTitle: String? = nil
    @Published var selectedFlightFrameIndex: Int? = nil

    @Published var isPlayingReplay: Bool = false
    @Published var playbackSpeed: ReplayPlaybackSpeed = .oneX
    @Published var isLooping: Bool = true
    @Published var showClickReticle: Bool = true
    @Published var snapshotToastMessage: String?

    private var liveFlightFramesBackup: [CapturedFlightFrame]? = nil
    private var playbackTimer: Timer?
    private var toastResetTimer: Timer?

    func recordCapture(
        base64Data: String,
        sourceLabel: String,
        logicalWidth: Int,
        logicalHeight: Int,
        stepID: UUID? = nil,
        clickPoint: CGPoint? = nil,
        actionLabel: String = "screen.capture",
        savedRelativePath: String? = nil
    ) {
        guard let data = Data(base64Encoded: base64Data),
              let image = NSImage(data: data) else {
            return
        }
        recordCapturedImage(
            image,
            sourceLabel: sourceLabel,
            logicalWidth: logicalWidth,
            logicalHeight: logicalHeight,
            stepID: stepID,
            clickPoint: clickPoint,
            actionLabel: actionLabel,
            savedRelativePath: savedRelativePath
        )
    }

    func recordCapturedImage(
        _ image: NSImage,
        sourceLabel: String,
        logicalWidth: Int,
        logicalHeight: Int,
        stepID: UUID? = nil,
        clickPoint: CGPoint? = nil,
        actionLabel: String = "screen.capture",
        savedRelativePath: String? = nil
    ) {
        if inspectedRunTitle != nil {
            flightFrames = liveFlightFramesBackup ?? []
            liveFlightFramesBackup = nil
            inspectedRunTitle = nil
            selectedFlightFrameIndex = nil
            pausePlayback()
        }
        let now = Date()
        latestImage = image
        latestSourceLabel = sourceLabel
        latestResolutionText = "\(logicalWidth)×\(logicalHeight)"
        lastCapturedAt = now

        let entry = CapturedFlightFrame(
            id: UUID(),
            stepID: stepID,
            image: image,
            sourceLabel: sourceLabel,
            logicalWidth: logicalWidth,
            logicalHeight: logicalHeight,
            clickPoint: clickPoint,
            actionLabel: actionLabel,
            timestamp: now,
            savedRelativePath: savedRelativePath
        )
        flightFrames.append(entry)
        if flightFrames.count > Self.maximumFlightFrames {
            flightFrames.removeFirst(flightFrames.count - Self.maximumFlightFrames)
            if let idx = selectedFlightFrameIndex {
                let shifted = idx - 1
                selectedFlightFrameIndex = shifted >= 0 ? shifted : 0
            }
        }
    }

    var displayedFlightFrame: CapturedFlightFrame? {
        guard let idx = selectedFlightFrameIndex,
              idx >= 0,
              idx < flightFrames.count else {
            return nil
        }
        return flightFrames[idx]
    }

    var isInReplayMode: Bool {
        displayedFlightFrame != nil
    }

    func showToast(_ message: String) {
        snapshotToastMessage = message
        toastResetTimer?.invalidate()
        toastResetTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.snapshotToastMessage = nil
            }
        }
    }

    @discardableResult
    func jumpToStep(_ stepID: UUID) -> Bool {
        pausePlayback()
        if let idx = flightFrames.lastIndex(where: { $0.stepID == stepID }) {
            selectedFlightFrameIndex = idx
            return true
        }
        return false
    }

    func selectFrame(at index: Int) {
        guard index >= 0 && index < flightFrames.count else { return }
        selectedFlightFrameIndex = index
    }

    func stepBackward() {
        pausePlayback()
        guard !flightFrames.isEmpty else { return }
        if let current = selectedFlightFrameIndex {
            selectedFlightFrameIndex = max(0, current - 1)
        } else {
            selectedFlightFrameIndex = max(0, flightFrames.count - 1)
        }
    }

    func stepForward() {
        pausePlayback()
        guard !flightFrames.isEmpty else { return }
        if let current = selectedFlightFrameIndex {
            selectedFlightFrameIndex = min(flightFrames.count - 1, current + 1)
        } else {
            selectedFlightFrameIndex = 0
        }
    }

    func togglePlayback() {
        if isPlayingReplay {
            pausePlayback()
        } else {
            startPlayback()
        }
    }

    func startPlayback() {
        guard !flightFrames.isEmpty else { return }
        if selectedFlightFrameIndex == nil || selectedFlightFrameIndex == flightFrames.count - 1 {
            selectedFlightFrameIndex = 0
        }
        isPlayingReplay = true
        schedulePlaybackTimer()
    }

    func pausePlayback() {
        isPlayingReplay = false
        playbackTimer?.invalidate()
        playbackTimer = nil
    }

    func updatePlaybackSpeed(_ speed: ReplayPlaybackSpeed) {
        playbackSpeed = speed
        if isPlayingReplay {
            schedulePlaybackTimer()
        }
    }

    /// Loads saved screenshots from a historical project run into the Pro Flight Replay Deck,
    /// preserving live session frames so clicking Live restores the live feed.
    func loadSavedRunFrames(runTitle: String, frames: [CapturedFlightFrame]) {
        pausePlayback()
        if inspectedRunTitle == nil {
            liveFlightFramesBackup = flightFrames
        }
        flightFrames = frames
        inspectedRunTitle = runTitle
        if !frames.isEmpty {
            selectedFlightFrameIndex = 0
            showToast("Loaded \(runTitle) (\(frames.count) screenshot\(frames.count == 1 ? "" : "s"))")
        } else {
            selectedFlightFrameIndex = nil
            showToast("Loaded \(runTitle) (no saved screenshots)")
        }
    }

    func returnToLive() {
        pausePlayback()
        if inspectedRunTitle != nil {
            flightFrames = liveFlightFramesBackup ?? []
            liveFlightFramesBackup = nil
            inspectedRunTitle = nil
        }
        selectedFlightFrameIndex = nil
    }

    private func schedulePlaybackTimer() {
        playbackTimer?.invalidate()
        playbackTimer = Timer.scheduledTimer(withTimeInterval: playbackSpeed.timerIntervalSeconds, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.advanceReplayTick()
            }
        }
    }

    private func advanceReplayTick() {
        guard isPlayingReplay, !flightFrames.isEmpty else {
            pausePlayback()
            return
        }
        let current = selectedFlightFrameIndex ?? 0
        if current + 1 < flightFrames.count {
            selectedFlightFrameIndex = current + 1
        } else if isLooping {
            selectedFlightFrameIndex = 0
        } else {
            pausePlayback()
        }
    }

    func clear() {
        pausePlayback()
        latestImage = nil
        latestSourceLabel = ""
        latestResolutionText = ""
        lastCapturedAt = nil
        flightFrames.removeAll()
        liveFlightFramesBackup = nil
        inspectedRunTitle = nil
        selectedFlightFrameIndex = nil
    }
}
