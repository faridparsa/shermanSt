import AVFoundation
import CoreGraphics
import CoreMedia
import Foundation
import ScreenCaptureKit
import ShermanStCore

enum SessionRecordingError: LocalizedError {
    case alreadyRecording
    case permissionOrDisplayUnavailable(String)
    case writerSetupFailed(String)

    var errorDescription: String? {
        switch self {
        case .alreadyRecording:
            return "A governed screen recording is already active."
        case let .permissionOrDisplayUnavailable(detail):
            return "SCREEN_RECORDING_UNAVAILABLE: \(detail)"
        case let .writerSetupFailed(detail):
            return "RECORDING_WRITER_FAILED: \(detail)"
        }
    }
}

private final class MP4StreamRecorderOutput: NSObject, SCStreamOutput, @unchecked Sendable {
    private let writer: AVAssetWriter
    private let videoInput: AVAssetWriterInput
    private let audioInput: AVAssetWriterInput?
    private let queue: DispatchQueue
    private var hasStartedSession = false
    private var isStopped = false

    init(
        outputURL: URL,
        width: Int,
        height: Int,
        includeAudio: Bool,
        queue: DispatchQueue
    ) throws {
        self.queue = queue
        if FileManager.default.fileExists(atPath: outputURL.path) {
            try? FileManager.default.removeItem(at: outputURL)
        }
        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: max(320, width),
            AVVideoHeightKey: max(240, height)
        ]
        let vInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        vInput.expectsMediaDataInRealTime = true
        guard writer.canAdd(vInput) else {
            throw SessionRecordingError.writerSetupFailed("Cannot attach H.264 video writer input.")
        }
        writer.add(vInput)

        var aInput: AVAssetWriterInput? = nil
        if includeAudio {
            let audioSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 128_000
            ]
            let candidate = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            candidate.expectsMediaDataInRealTime = true
            if writer.canAdd(candidate) {
                writer.add(candidate)
                aInput = candidate
            }
        }

        self.writer = writer
        self.videoInput = vInput
        self.audioInput = aInput
        super.init()

        guard writer.startWriting() else {
            throw SessionRecordingError.writerSetupFailed(writer.error?.localizedDescription ?? "startWriting returned false")
        }
    }

    func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of type: SCStreamOutputType
    ) {
        guard !isStopped, sampleBuffer.isValid else { return }
        switch type {
        case .screen:
            guard let attachmentsArray = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
                  let attachments = attachmentsArray.first,
                  let statusRawValue = attachments[SCStreamFrameInfo.status] as? Int,
                  let status = SCFrameStatus(rawValue: statusRawValue),
                  status == .complete else {
                return
            }
            if !hasStartedSession {
                writer.startSession(atSourceTime: sampleBuffer.presentationTimeStamp)
                hasStartedSession = true
            }
            if videoInput.isReadyForMoreMediaData {
                videoInput.append(sampleBuffer)
            }
        case .audio:
            guard hasStartedSession, let audioInput, audioInput.isReadyForMoreMediaData else { return }
            audioInput.append(sampleBuffer)
        case .microphone:
            break
        @unknown default:
            break
        }
    }

    func finalize() async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                self.isStopped = true
                if !self.hasStartedSession {
                    self.writer.cancelWriting()
                    continuation.resume(returning: false)
                    return
                }
                self.videoInput.markAsFinished()
                self.audioInput?.markAsFinished()
                self.writer.finishWriting {
                    continuation.resume(returning: self.writer.status == .completed)
                }
            }
        }
    }
}

struct SessionRecordingStopResult: Sendable {
    let relativePath: String
    let absolutePath: String
    let byteCount: UInt64
    let durationSeconds: Int
    let includeAudio: Bool
    let targetDescription: String
}

/// Manages locally governed MP4 session recordings (`session.record_start` / `session.record_stop`)
/// saving into the active run's `recordings/` directory and automatically halting on pause, stop,
/// kill-switch (`⌃⌥K`), or `max_duration_seconds`.
@MainActor
final class SessionRecordingService: ObservableObject {
    static let shared = SessionRecordingService()

    @Published private(set) var isRecording: Bool = false
    @Published private(set) var includeAudio: Bool = false
    @Published private(set) var elapsedSeconds: Int = 0
    @Published private(set) var activeMetadata: SessionRecordingMetadata?

    private var activeStream: SCStream?
    private var activeRecorderOutput: MP4StreamRecorderOutput?
    private var activeFileURL: URL?
    private var activeRelativePath: String?
    private var activeRunID: String?
    private var activeProjectSlug: String?
    private var activeMode: ExecutionTargetMode = .hostMac
    private var activeStartedAt: Date?
    private var activeTargetDescription: String = ""
    private var durationTimerTask: Task<Void, Never>?
    private weak var hudController: SupervisionHUDController?
    private weak var workspaceManager: ProjectWorkspaceManager?
    private weak var activityLog: LocalActivityLog?
    private let writerQueue = DispatchQueue(label: "com.shermanst.recording.writer")

    private init() {}

    func attach(
        hudController: SupervisionHUDController,
        workspaceManager: ProjectWorkspaceManager,
        activityLog: LocalActivityLog
    ) {
        self.hudController = hudController
        self.workspaceManager = workspaceManager
        self.activityLog = activityLog
    }

    func startRecording(
        targetDisplayID: UInt32,
        targetDescription: String,
        mode: ExecutionTargetMode,
        includeAudio: Bool,
        maxDurationSeconds: Int,
        label: String?,
        workspaceManager: ProjectWorkspaceManager,
        hudController: SupervisionHUDController?,
        activityLog: LocalActivityLog
    ) async -> Result<SessionRecordingMetadata, Error> {
        guard !isRecording else {
            return .failure(SessionRecordingError.alreadyRecording)
        }
        guard CGPreflightScreenCaptureAccess() else {
            return .failure(SessionRecordingError.permissionOrDisplayUnavailable("macOS Screen Recording permission is not granted."))
        }

        self.hudController = hudController
        self.workspaceManager = workspaceManager
        self.activityLog = activityLog

        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        } catch {
            return .failure(SessionRecordingError.permissionOrDisplayUnavailable(error.localizedDescription))
        }

        let scDisplay = content.displays.first(where: { $0.displayID == targetDisplayID })
            ?? content.displays.first(where: { $0.displayID == CGMainDisplayID() })
            ?? content.displays.first
        guard let scDisplay else {
            return .failure(SessionRecordingError.permissionOrDisplayUnavailable("No display available for ScreenCaptureKit recording."))
        }

        guard workspaceManager.rootVolumeInfo.isMounted,
              let run = workspaceManager.ensureActiveRun(mode: mode) else {
            return .failure(SessionRecordingError.writerSetupFailed("Active project workspace run directory is unavailable."))
        }

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        let ts = formatter.string(from: Date())
        let labelPart = label.map { "_\(ProjectWorkspaceSecurity.sanitizeSlug($0, fallback: "rec"))" } ?? ""
        let fileName = "rec_\(ts)\(labelPart).mp4"
        let projectSlug = workspaceManager.activeProject.slug
        let relPath = "projects/\(projectSlug)/runs/\(run.folderName)/recordings/\(fileName)"

        let dirURL = workspaceManager.workspaceRootURL
            .appendingPathComponent("projects", isDirectory: true)
            .appendingPathComponent(projectSlug, isDirectory: true)
            .appendingPathComponent("runs", isDirectory: true)
            .appendingPathComponent(run.folderName, isDirectory: true)
            .appendingPathComponent("recordings", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
        } catch {
            return .failure(SessionRecordingError.writerSetupFailed(error.localizedDescription))
        }
        let destURL = dirURL.appendingPathComponent(fileName)

        let filter = SCContentFilter(display: scDisplay, excludingWindows: [])
        let config = SCStreamConfiguration()
        config.width = min(1920, max(640, scDisplay.width))
        config.height = min(1080, max(360, scDisplay.height))
        config.minimumFrameInterval = CMTime(value: 1, timescale: 24)
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.showsCursor = true
        config.capturesAudio = includeAudio

        do {
            let output = try MP4StreamRecorderOutput(
                outputURL: destURL,
                width: config.width,
                height: config.height,
                includeAudio: includeAudio,
                queue: writerQueue
            )
            let stream = SCStream(filter: filter, configuration: config, delegate: nil)
            try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: writerQueue)
            if includeAudio {
                try stream.addStreamOutput(output, type: .audio, sampleHandlerQueue: writerQueue)
            }
            try await stream.startCapture()

            let now = Date()
            let metadata = SessionRecordingMetadata(
                recordingID: UUID().uuidString.lowercased(),
                includeAudio: includeAudio,
                startedAt: now,
                maxDurationSeconds: maxDurationSeconds,
                relativePath: relPath,
                targetDescription: targetDescription
            )
            self.activeStream = stream
            self.activeRecorderOutput = output
            self.activeFileURL = destURL
            self.activeRelativePath = relPath
            self.activeRunID = run.id
            self.activeProjectSlug = projectSlug
            self.activeMode = mode
            self.activeStartedAt = now
            self.activeTargetDescription = targetDescription
            self.isRecording = true
            self.includeAudio = includeAudio
            self.elapsedSeconds = 0
            self.activeMetadata = metadata
            hudController?.updateRecordingStatus(isRecording: true, includeAudio: includeAudio, elapsedSeconds: 0)

            startDurationMonitor(maxDurationSeconds: maxDurationSeconds)
            return .success(metadata)
        } catch {
            return .failure(error)
        }
    }

    func stopRecording(reason: String = "Manual stop") async -> SessionRecordingStopResult? {
        guard isRecording else { return nil }
        durationTimerTask?.cancel()
        durationTimerTask = nil

        let stream = activeStream
        let output = activeRecorderOutput
        let fileURL = activeFileURL
        let relPath = activeRelativePath ?? ""
        let startedAt = activeStartedAt ?? Date()
        let audioFlag = includeAudio
        let targetDesc = activeTargetDescription

        activeStream = nil
        activeRecorderOutput = nil
        activeFileURL = nil
        activeRelativePath = nil
        activeStartedAt = nil
        isRecording = false
        includeAudio = false
        elapsedSeconds = 0
        activeMetadata = nil
        hudController?.updateRecordingStatus(isRecording: false, includeAudio: false, elapsedSeconds: 0)

        if let stream {
            try? await stream.stopCapture()
        }
        _ = await output?.finalize()

        var byteCount: UInt64 = 0
        if let fileURL,
           let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
           let size = attrs[.size] as? NSNumber {
            byteCount = size.uint64Value
        }

        if let ws = workspaceManager,
           let projectSlug = activeProjectSlug,
           let runID = activeRunID,
           var run = ws.run(withID: runID, projectSlug: projectSlug) {
            run.artifactCount += 1
            try? ws.store.updateRun(run, projectSlug: projectSlug, in: ws.workspaceRootURL)
            ws.refreshActiveListings()
        }
        activeRunID = nil
        activeProjectSlug = nil

        let duration = max(0, Int(Date().timeIntervalSince(startedAt)))
        activityLog?.record(
            transport: .localUI,
            operation: "session.record_stop",
            targetSummary: targetDesc.isEmpty ? "Recording" : targetDesc,
            outcome: .succeeded,
            detail: "Stopped screen recording (\(reason); \(duration)s, \(byteCount) bytes, saved \(relPath))."
        )

        return SessionRecordingStopResult(
            relativePath: relPath,
            absolutePath: fileURL?.path ?? "",
            byteCount: byteCount,
            durationSeconds: duration,
            includeAudio: audioFlag,
            targetDescription: targetDesc
        )
    }

    func stopAll(reason: String) async {
        _ = await stopRecording(reason: reason)
    }

    private func startDurationMonitor(maxDurationSeconds: Int) {
        durationTimerTask?.cancel()
        durationTimerTask = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled, self.isRecording {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard !Task.isCancelled, self.isRecording else { break }
                if let started = self.activeStartedAt {
                    let elapsed = max(0, Int(Date().timeIntervalSince(started)))
                    self.elapsedSeconds = elapsed
                    self.hudController?.updateRecordingStatus(
                        isRecording: true,
                        includeAudio: self.includeAudio,
                        elapsedSeconds: elapsed
                    )
                    if elapsed >= maxDurationSeconds {
                        _ = await self.stopRecording(reason: "Max duration (\(maxDurationSeconds)s) reached")
                        break
                    }
                }
            }
        }
    }
}
