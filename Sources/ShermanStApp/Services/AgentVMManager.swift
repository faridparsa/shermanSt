import AppKit
import CryptoKit
import Darwin
import Foundation
import ShermanStCore
import SwiftUI

#if arch(arm64)
@preconcurrency import Virtualization

struct AgentVMStorageVolumeInfo: Equatable, Sendable {
    let path: String
    let volumeName: String
    let availableBytes: Int64?
    let isMounted: Bool
    let isExternalVolume: Bool
    let hasLowFreeSpace: Bool
    let isInstalled: Bool

    var formattedAvailableSpace: String {
        guard let availableBytes else { return "Unavailable" }
        return ByteCountFormatter.string(fromByteCount: availableBytes, countStyle: .file)
    }
}

/// Pure, unit-testable download telemetry snapshot for VM image provisioning.
struct AgentVMDownloadProgressMetrics: Equatable, Sendable {
    let bytesReceived: Int64
    let totalBytesExpected: Int64?
    let bytesPerSecond: Double
    let fractionCompleted: Double
    let estimatedSecondsRemaining: TimeInterval?

    init(
        bytesReceived: Int64,
        totalBytesExpected: Int64?,
        bytesPerSecond: Double
    ) {
        let clampedReceived = max(0, bytesReceived)
        let normalizedTotal: Int64? = (totalBytesExpected ?? 0) > 0 ? totalBytesExpected : nil
        let clampedSpeed = bytesPerSecond.isFinite && bytesPerSecond > 0 ? bytesPerSecond : 0

        self.bytesReceived = clampedReceived
        self.totalBytesExpected = normalizedTotal
        self.bytesPerSecond = clampedSpeed

        if let total = normalizedTotal, total > 0 {
            self.fractionCompleted = min(1.0, max(0.0, Double(clampedReceived) / Double(total)))
            let remainingBytes = max(0, total - clampedReceived)
            if remainingBytes == 0 {
                self.estimatedSecondsRemaining = 0
            } else if clampedSpeed >= 1024 {
                self.estimatedSecondsRemaining = Double(remainingBytes) / clampedSpeed
            } else {
                self.estimatedSecondsRemaining = nil
            }
        } else {
            self.fractionCompleted = 0
            self.estimatedSecondsRemaining = nil
        }
    }

    var percentageText: String {
        "\(Int((fractionCompleted * 100.0).rounded()))%"
    }

    var transferredText: String {
        let receivedStr = ByteCountFormatter.string(fromByteCount: bytesReceived, countStyle: .file)
        if let total = totalBytesExpected, total > 0 {
            let totalStr = ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
            return "\(receivedStr) / \(totalStr)"
        }
        return receivedStr
    }

    var speedText: String {
        guard bytesPerSecond >= 1024 else { return "Calculating…" }
        let rateStr = ByteCountFormatter.string(fromByteCount: Int64(bytesPerSecond.rounded()), countStyle: .file)
        return "\(rateStr)/s"
    }

    var etaText: String {
        guard let eta = estimatedSecondsRemaining else { return "Estimating…" }
        return Self.formatETA(seconds: eta)
    }

    static func formatETA(seconds: TimeInterval) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "Estimating…" }
        let totalSeconds = Int(seconds.rounded())
        if totalSeconds <= 1 {
            return "< 2s left"
        }
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let secs = totalSeconds % 60
        if hours > 0 {
            return String(format: "~%dh %02dm left", hours, minutes)
        }
        if minutes > 0 {
            return String(format: "~%dm %02ds left", minutes, secs)
        }
        return "~\(secs)s left"
    }
}

/// Streams a remote OS image directly into `<destinationURL>.part` on the chosen storage
/// volume (bypassing Macintosh HD's `/var/folders` CFNetwork cache) and reports live progress.
final class AgentVMStreamingDownloader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let destinationURL: URL
    private let partURL: URL
    private let expectedBytesFallback: Int64?
    private let onProgress: @Sendable (AgentVMDownloadProgressMetrics) -> Void

    private let lock = NSLock()
    private var fileHandle: FileHandle?
    private var bytesReceived: Int64 = 0
    private var expectedBytes: Int64 = -1
    private var startTime: CFAbsoluteTime = 0
    private var lastReportTime: CFAbsoluteTime = 0
    private var lastReportBytes: Int64 = 0
    private var smoothedBytesPerSecond: Double = 0
    private var continuation: CheckedContinuation<Void, Error>?
    private var session: URLSession?
    private var dataTask: URLSessionDataTask?
    private var pendingError: Error?
    private var isFinished = false

    init(
        destinationURL: URL,
        expectedBytesFallback: Int64?,
        onProgress: @escaping @Sendable (AgentVMDownloadProgressMetrics) -> Void
    ) {
        self.destinationURL = destinationURL
        self.partURL = destinationURL.appendingPathExtension("part")
        self.expectedBytesFallback = expectedBytesFallback
        self.onProgress = onProgress
        super.init()
    }

    func start(from remoteURL: URL) async throws {
        let fm = FileManager.default
        let parentDir = destinationURL.deletingLastPathComponent()
        try fm.createDirectory(at: parentDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if fm.fileExists(atPath: partURL.path) {
            try fm.removeItem(at: partURL)
        }
        guard fm.createFile(atPath: partURL.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw NSError(
                domain: "ShermanSt.AgentVM",
                code: 14,
                userInfo: [NSLocalizedDescriptionKey: "Unable to create temporary download file on target volume at '\(partURL.path)'."]
            )
        }
        let handle = try FileHandle(forWritingTo: partURL)
        let now = CFAbsoluteTimeGetCurrent()

        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 60 * 60 * 4

        let queue = OperationQueue()
        queue.name = "com.shermanst.vm-download"
        queue.maxConcurrentOperationCount = 1

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            lock.lock()
            self.fileHandle = handle
            self.startTime = now
            self.lastReportTime = now
            self.lastReportBytes = 0
            self.bytesReceived = 0
            self.expectedBytes = expectedBytesFallback ?? -1
            self.smoothedBytesPerSecond = 0
            self.pendingError = nil
            self.isFinished = false
            self.continuation = continuation
            let createdSession = URLSession(configuration: config, delegate: self, delegateQueue: queue)
            self.session = createdSession
            let task = createdSession.dataTask(with: remoteURL)
            self.dataTask = task
            lock.unlock()

            task.resume()
        }
    }

    func cancel() {
        lock.lock()
        let task = dataTask
        lock.unlock()
        task?.cancel()
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            let err = NSError(
                domain: "ShermanSt.AgentVM",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: "OS image download failed with HTTP \(http.statusCode)."]
            )
            lock.lock()
            pendingError = err
            lock.unlock()
            completionHandler(.cancel)
            return
        }

        let contentLength = response.expectedContentLength
        lock.lock()
        if contentLength > 0 {
            expectedBytes = contentLength
        }
        let metrics = AgentVMDownloadProgressMetrics(
            bytesReceived: bytesReceived,
            totalBytesExpected: expectedBytes > 0 ? expectedBytes : nil,
            bytesPerSecond: smoothedBytesPerSecond
        )
        lock.unlock()
        onProgress(metrics)
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        guard let handle = fileHandle, !isFinished else {
            lock.unlock()
            return
        }
        do {
            try handle.write(contentsOf: data)
        } catch {
            pendingError = error
            let task = self.dataTask
            lock.unlock()
            task?.cancel()
            return
        }

        bytesReceived += Int64(data.count)
        let now = CFAbsoluteTimeGetCurrent()
        let interval = now - lastReportTime
        var metricsToReport: AgentVMDownloadProgressMetrics?
        if interval >= 0.20 {
            let deltaBytes = bytesReceived - lastReportBytes
            let instantRate = Double(deltaBytes) / max(0.05, interval)
            let totalElapsed = max(0.05, now - startTime)
            let avgRate = Double(bytesReceived) / totalElapsed
            if smoothedBytesPerSecond <= 0 {
                smoothedBytesPerSecond = avgRate
            } else {
                smoothedBytesPerSecond = 0.35 * instantRate + 0.65 * smoothedBytesPerSecond
            }
            lastReportTime = now
            lastReportBytes = bytesReceived
            metricsToReport = AgentVMDownloadProgressMetrics(
                bytesReceived: bytesReceived,
                totalBytesExpected: expectedBytes > 0 ? expectedBytes : nil,
                bytesPerSecond: smoothedBytesPerSecond
            )
        }
        lock.unlock()

        if let metricsToReport {
            onProgress(metricsToReport)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        guard !isFinished else {
            lock.unlock()
            return
        }
        isFinished = true
        let handle = fileHandle
        fileHandle = nil
        let activeSession = self.session
        self.session = nil
        self.dataTask = nil
        let finalContinuation = self.continuation
        self.continuation = nil
        let capturedError = self.pendingError ?? error
        let finalReceived = self.bytesReceived
        let finalExpected = self.expectedBytes > 0 ? self.expectedBytes : finalReceived
        let finalRate = self.smoothedBytesPerSecond > 0
            ? self.smoothedBytesPerSecond
            : Double(finalReceived) / max(0.05, CFAbsoluteTimeGetCurrent() - startTime)
        lock.unlock()

        try? handle?.close()
        activeSession?.finishTasksAndInvalidate()

        let fm = FileManager.default
        if let capturedError {
            try? fm.removeItem(at: partURL)
            finalContinuation?.resume(throwing: capturedError)
            return
        }

        do {
            if fm.fileExists(atPath: destinationURL.path) {
                try fm.removeItem(at: destinationURL)
            }
            try fm.moveItem(at: partURL, to: destinationURL)
            let finalMetrics = AgentVMDownloadProgressMetrics(
                bytesReceived: finalReceived,
                totalBytesExpected: finalExpected > 0 ? finalExpected : nil,
                bytesPerSecond: finalRate
            )
            onProgress(finalMetrics)
            finalContinuation?.resume(returning: ())
        } catch {
            try? fm.removeItem(at: partURL)
            finalContinuation?.resume(throwing: error)
        }
    }
}

/// Directory layout for Sherman St's isolated macOS Agent VM.
struct AgentVMPaths: Sendable {
    static let minimumRecommendedFreeBytes: Int64 = 45 * 1024 * 1024 * 1024

    let baseDirectory: URL

    init(baseDirectory: URL = AgentVMPaths.defaultBaseDirectory) {
        self.baseDirectory = baseDirectory.standardizedFileURL
    }

    static var defaultBaseDirectory: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport
            .appendingPathComponent("ShermanSt", isDirectory: true)
            .appendingPathComponent("AgentVM", isDirectory: true)
            .standardizedFileURL
    }

    static func resolvedBaseDirectory(from policyStore: SupervisedGUIPolicyStore = .shared) -> URL {
        policyStore.vmStorageDirectoryURL ?? defaultBaseDirectory
    }

    var diskURL: URL { baseDirectory.appendingPathComponent("Disk.img") }
    var auxiliaryStorageURL: URL { baseDirectory.appendingPathComponent("AuxiliaryStorage.img") }
    var hardwareModelURL: URL { baseDirectory.appendingPathComponent("HardwareModel.bin") }
    var machineIdentifierURL: URL { baseDirectory.appendingPathComponent("MachineIdentifier.bin") }
    var restoreImageURL: URL { baseDirectory.appendingPathComponent("RestoreImage.ipsw") }
    var sharedDirectoryURL: URL { baseDirectory.appendingPathComponent("Shared", isDirectory: true) }
    var metadataURL: URL { baseDirectory.appendingPathComponent("vm-config.json") }

    var isInstalled: Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: diskURL.path)
            && fm.fileExists(atPath: auxiliaryStorageURL.path)
            && fm.fileExists(atPath: hardwareModelURL.path)
            && fm.fileExists(atPath: machineIdentifierURL.path)
    }

    /// Inspects mount availability, volume name, and free space for `baseDirectory`,
    /// failing cleanly when an external `/Volumes/...` drive is detached.
    func inspectStorageVolume(fm: FileManager = .default) -> AgentVMStorageVolumeInfo {
        let standardized = baseDirectory.standardizedFileURL
        let pathComponents = standardized.pathComponents
        let isVolumesPath = pathComponents.count >= 3 && pathComponents[1] == "Volumes"

        if isVolumesPath {
            let mountRootPath = "/Volumes/\(pathComponents[2])"
            var isDir: ObjCBool = false
            let mountExists = fm.fileExists(atPath: mountRootPath, isDirectory: &isDir) && isDir.boolValue
            // Check mounted volume URLs when possible so unmounted mountpoints in /Volumes fail safely.
            let mountedVolumes = fm.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: []) ?? []
            let matchesMountedVolume = mountedVolumes.contains { $0.standardizedFileURL.path == mountRootPath }
            let isActuallyMounted = mountExists && (mountedVolumes.isEmpty || matchesMountedVolume)
            if !isActuallyMounted {
                return AgentVMStorageVolumeInfo(
                    path: standardized.path,
                    volumeName: pathComponents[2],
                    availableBytes: nil,
                    isMounted: false,
                    isExternalVolume: true,
                    hasLowFreeSpace: false,
                    isInstalled: false
                )
            }
        }

        // Walk up to the nearest existing ancestor directory to query filesystem capacity.
        var probeURL = standardized
        while !fm.fileExists(atPath: probeURL.path), probeURL.path != "/" {
            let parent = probeURL.deletingLastPathComponent()
            if parent.path == probeURL.path { break }
            probeURL = parent
        }

        let keys: Set<URLResourceKey> = [
            .volumeNameKey,
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey,
            .volumeIsInternalKey
        ]
        let values = try? probeURL.resourceValues(forKeys: keys)
        let volumeName = values?.volumeName ?? (isVolumesPath ? pathComponents[2] : "Macintosh HD")
        let importantAvail = values?.volumeAvailableCapacityForImportantUsage
        let fallbackAvail = values?.volumeAvailableCapacity.map { Int64($0) }
        let availableBytes = importantAvail ?? fallbackAvail
        let isExternal = isVolumesPath || (values?.volumeIsInternal == false)
        let lowSpace = availableBytes.map { $0 < Self.minimumRecommendedFreeBytes } ?? false

        return AgentVMStorageVolumeInfo(
            path: standardized.path,
            volumeName: volumeName,
            availableBytes: availableBytes,
            isMounted: true,
            isExternalVolume: isExternal,
            hasLowFreeSpace: lowSpace,
            isInstalled: isInstalled
        )
    }
}

/// Host-side multiplexed `vsock` frame broker connecting `AgentVMManager` to
/// `ShermanStGuestAgent` inside the isolated macOS Agent VM.
final class AgentVMVsockHostBroker: @unchecked Sendable {
    struct PendingCall {
        let onChunk: @Sendable (AgentVMVsockResponse) -> Void
        let continuation: CheckedContinuation<AgentVMVsockResponse, Error>
    }

    private struct PendingUploadAck {
        let onProgress: (@Sendable (UInt64) -> Void)?
        let continuation: CheckedContinuation<AgentVMFileAckPayload, Error>
    }

    private final class DownloadBuffer {
        var data = Data()
        var hasher = SHA256()
        let onProgress: (@Sendable (UInt64) -> Void)?
        let continuation: CheckedContinuation<(data: Data, sha256: String), Error>

        init(
            onProgress: (@Sendable (UInt64) -> Void)?,
            continuation: CheckedContinuation<(data: Data, sha256: String), Error>
        ) {
            self.onProgress = onProgress
            self.continuation = continuation
        }
    }

    private final class VsockConnectionBox: @unchecked Sendable {
        let connection: VZVirtioSocketConnection
        let identifier: ObjectIdentifier
        let fileDescriptor: Int32

        init(_ connection: VZVirtioSocketConnection) {
            self.connection = connection
            self.identifier = ObjectIdentifier(connection)
            self.fileDescriptor = connection.fileDescriptor
        }

        func closeOnMain() {
            DispatchQueue.main.async {
                self.connection.close()
            }
        }
    }

    private let lock = NSLock()
    private var retainedConnection: VsockConnectionBox?
    private var fileDescriptor: Int32 = -1
    private var pendingCalls: [String: PendingCall] = [:]
    private var pendingUploads: [UInt32: PendingUploadAck] = [:]
    private var activeDownloads: [UInt32: DownloadBuffer] = [:]
    private var nextStreamCounter: UInt32 = 100
    private var writeLock = NSLock()
    private var onStateChange: (@Sendable (Bool) -> Void)?

    func setConnectionChangeHandler(_ handler: @escaping @Sendable (Bool) -> Void) {
        lock.lock()
        onStateChange = handler
        lock.unlock()
    }

    var isConnected: Bool {
        lock.lock()
        defer { lock.unlock() }
        return fileDescriptor >= 0 && retainedConnection != nil
    }

    func acceptConnection(_ connection: VZVirtioSocketConnection) {
        let box = VsockConnectionBox(connection)
        let fd = box.fileDescriptor
        let expectedID = box.identifier
        lock.lock()
        let oldCalls = pendingCalls
        pendingCalls.removeAll()
        let oldUploads = pendingUploads
        pendingUploads.removeAll()
        let oldDownloads = activeDownloads
        activeDownloads.removeAll()
        retainedConnection = box
        fileDescriptor = fd
        let stateCallback = onStateChange
        lock.unlock()

        let replacedError = NSError(
            domain: "ShermanSt.AgentVM",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: "Guest agent vsock connection was replaced."]
        )
        for (_, call) in oldCalls { call.continuation.resume(throwing: replacedError) }
        for (_, up) in oldUploads { up.continuation.resume(throwing: replacedError) }
        for (_, dl) in oldDownloads { dl.continuation.resume(throwing: replacedError) }
        stateCallback?(true)

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.readLoop(expectedConnectionID: expectedID, fd: fd)
        }
    }

    func disconnect(reason: String = "Guest agent disconnected.") {
        lock.lock()
        let connBox = retainedConnection
        retainedConnection = nil
        fileDescriptor = -1
        let calls = pendingCalls
        pendingCalls.removeAll()
        let uploads = pendingUploads
        pendingUploads.removeAll()
        let downloads = activeDownloads
        activeDownloads.removeAll()
        let stateCallback = onStateChange
        lock.unlock()

        connBox?.closeOnMain()
        let err = NSError(
            domain: "ShermanSt.AgentVM",
            code: 2,
            userInfo: [NSLocalizedDescriptionKey: reason]
        )
        for (_, call) in calls { call.continuation.resume(throwing: err) }
        for (_, up) in uploads { up.continuation.resume(throwing: err) }
        for (_, dl) in downloads { dl.continuation.resume(throwing: err) }
        stateCallback?(false)
    }

    func send(
        request: AgentVMVsockRequest,
        timeoutSeconds: Int,
        onChunk: @escaping @Sendable (AgentVMVsockResponse) -> Void
    ) async throws -> AgentVMVsockResponse {
        guard case .success(let frame) = AgentVMVsockFrameCodec.encodeFrame(request) else {
            throw NSError(
                domain: "ShermanSt.AgentVM",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "Failed to encode VM guest agent request frame."]
            )
        }

        return try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            let currentFD = fileDescriptor
            guard currentFD >= 0, retainedConnection != nil else {
                lock.unlock()
                continuation.resume(throwing: NSError(
                    domain: "ShermanSt.AgentVM",
                    code: 4,
                    userInfo: [NSLocalizedDescriptionKey: "ShermanStGuestAgent is not connected over vsock."]
                ))
                return
            }
            pendingCalls[request.id] = PendingCall(onChunk: onChunk, continuation: continuation)
            lock.unlock()

            writeLock.lock()
            let writeOK = Self.writeAll(frame, to: currentFD)
            writeLock.unlock()

            if !writeOK {
                lock.lock()
                let removed = pendingCalls.removeValue(forKey: request.id)
                lock.unlock()
                removed?.continuation.resume(throwing: NSError(
                    domain: "ShermanSt.AgentVM",
                    code: 5,
                    userInfo: [NSLocalizedDescriptionKey: "Failed writing vsock request to Agent VM."]
                ))
                return
            }

            let timeoutNS = UInt64(max(5, timeoutSeconds)) * 1_000_000_000
            Task.detached { [weak self] in
                try? await Task.sleep(nanoseconds: timeoutNS)
                self?.failTimedOutCall(id: request.id, timeoutSeconds: timeoutSeconds)
            }
        }
    }

    func sendCancel(operationID: String, reason: String = "kill-switch") {
        let cancelPayload = AgentVMCancelPayload(operationID: operationID, reason: reason)
        guard case .success(let wire) = AgentVMVsockFrameCodec.encodeV2JSON(cancelPayload, kind: .rpcCancel, streamID: 0) else {
            return
        }
        lock.lock()
        let fd = fileDescriptor
        lock.unlock()
        guard fd >= 0 else { return }
        writeLock.lock()
        _ = Self.writeAll(wire, to: fd)
        writeLock.unlock()
    }

    private func withStateLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    private func withWriteLock<T>(_ body: () -> T) -> T {
        writeLock.lock()
        defer { writeLock.unlock() }
        return body()
    }

    func pushBinaryData(
        _ data: Data,
        transferID: String,
        targetPath: String,
        expectedSHA256: String,
        onProgress: (@Sendable (UInt64) -> Void)? = nil
    ) async throws -> AgentVMFileAckPayload {
        guard data.count <= ProjectWorkspaceSecurity.maximumBridgeTransferBytes else {
            throw NSError(
                domain: "ShermanSt.AgentVM",
                code: 34,
                userInfo: [NSLocalizedDescriptionKey: "\(RemoteTargetErrorCode.payloadTooLarge.rawValue): Transfer size (\(data.count) bytes) exceeds \(ProjectWorkspaceSecurity.maximumBridgeTransferBytes) byte bridge limit."]
            )
        }
        let streamID = withStateLock { () -> UInt32 in
            nextStreamCounter &+= 1
            if nextStreamCounter < 100 { nextStreamCounter = 100 }
            return nextStreamCounter
        }

        let req = AgentVMVsockRequest(
            id: UUID().uuidString.lowercased(),
            method: "bridge.begin_upload",
            arguments: [
                "transfer_id": .string(transferID),
                "stream_id": .int(Int(streamID)),
                "target_path": .string(targetPath),
                "expected_size": .int(data.count),
                "expected_sha256": .string(expectedSHA256)
            ]
        )
        let beginResp = try await send(request: req, timeoutSeconds: 30) { _ in }
        guard beginResp.ok else {
            throw NSError(domain: "ShermanSt.AgentVM", code: 30, userInfo: [NSLocalizedDescriptionKey: beginResp.errorMessage ?? "VM bridge.begin_upload failed."])
        }

        let ack: AgentVMFileAckPayload = try await withCheckedThrowingContinuation { continuation in
            let canQueue = withStateLock { () -> Bool in
                let fd = fileDescriptor
                guard fd >= 0, retainedConnection != nil else { return false }
                pendingUploads[streamID] = PendingUploadAck(onProgress: onProgress, continuation: continuation)
                return true
            }
            guard canQueue else {
                continuation.resume(throwing: NSError(domain: "ShermanSt.AgentVM", code: 4, userInfo: [NSLocalizedDescriptionKey: "VM vsock disconnected."]))
                return
            }

            Task.detached { [weak self] in
                guard let self else { return }
                var offset = 0
                let chunkLimit = AgentVMVsockFrameCodec.maximumFileChunkBytes
                while offset < data.count {
                    let end = min(offset + chunkLimit, data.count)
                    let chunk = Data(data[offset..<end])
                    guard case .success(let wire) = AgentVMVsockFrameCodec.encodeV2Frame(AgentVMFrame(kind: .fileChunk, streamID: streamID, payload: chunk)) else {
                        break
                    }
                    let currentFD = self.withStateLock { self.fileDescriptor }
                    guard currentFD >= 0 else { break }
                    let ok = self.withWriteLock { Self.writeAll(wire, to: currentFD) }
                    if !ok {
                        let removed = self.withStateLock { self.pendingUploads.removeValue(forKey: streamID) }
                        removed?.continuation.resume(throwing: NSError(domain: "ShermanSt.AgentVM", code: 31, userInfo: [NSLocalizedDescriptionKey: "Failed streaming chunk over vsock."]))
                        return
                    }
                    offset = end
                    onProgress?(UInt64(offset))
                }
            }
        }
        guard ack.committed else {
            throw NSError(domain: "ShermanSt.AgentVM", code: 32, userInfo: [NSLocalizedDescriptionKey: ack.errorMessage ?? "VM upload SHA-256 commit failed."])
        }
        return ack
    }

    func pullBinaryData(
        transferID: String,
        targetPath: String,
        onProgress: (@Sendable (UInt64) -> Void)? = nil
    ) async throws -> (data: Data, sha256: String) {
        let streamID = withStateLock { () -> UInt32 in
            nextStreamCounter &+= 1
            if nextStreamCounter < 100 { nextStreamCounter = 100 }
            return nextStreamCounter
        }

        return try await withCheckedThrowingContinuation { continuation in
            withStateLock {
                activeDownloads[streamID] = DownloadBuffer(onProgress: onProgress, continuation: continuation)
            }

            Task { [weak self] in
                guard let self else { return }
                do {
                    let req = AgentVMVsockRequest(
                        id: UUID().uuidString.lowercased(),
                        method: "bridge.begin_download",
                        arguments: [
                            "transfer_id": .string(transferID),
                            "stream_id": .int(Int(streamID)),
                            "target_path": .string(targetPath)
                        ]
                    )
                    let resp = try await self.send(request: req, timeoutSeconds: 60) { _ in }
                    if !resp.ok {
                        let dl = self.withStateLock { self.activeDownloads.removeValue(forKey: streamID) }
                        let rawMsg = resp.errorMessage ?? "VM bridge.begin_download failed."
                        let classified = RemoteTargetErrorCode.classify(errorMessage: rawMsg)
                        let formatted = rawMsg.hasPrefix("\(classified.rawValue):") ? rawMsg : "\(classified.rawValue): \(rawMsg)"
                        dl?.continuation.resume(throwing: NSError(domain: "ShermanSt.AgentVM", code: 33, userInfo: [NSLocalizedDescriptionKey: formatted]))
                    } else if let totalBytes = resp.metadata?["total_bytes"]?.intValue ?? resp.metadata?["size"]?.intValue,
                              totalBytes > ProjectWorkspaceSecurity.maximumBridgeTransferBytes {
                        let dl = self.withStateLock { self.activeDownloads.removeValue(forKey: streamID) }
                        dl?.continuation.resume(throwing: NSError(
                            domain: "ShermanSt.AgentVM",
                            code: 34,
                            userInfo: [NSLocalizedDescriptionKey: "\(RemoteTargetErrorCode.payloadTooLarge.rawValue): Remote VM file (\(totalBytes) bytes) exceeds \(ProjectWorkspaceSecurity.maximumBridgeTransferBytes) byte bridge limit."]
                        ))
                    }
                } catch {
                    let dl = self.withStateLock { self.activeDownloads.removeValue(forKey: streamID) }
                    dl?.continuation.resume(throwing: error)
                }
            }
        }
    }

    private func failTimedOutCall(id: String, timeoutSeconds: Int) {
        lock.lock()
        let call = pendingCalls.removeValue(forKey: id)
        lock.unlock()
        call?.continuation.resume(throwing: NSError(
            domain: "ShermanSt.AgentVM",
            code: 6,
            userInfo: [NSLocalizedDescriptionKey: "Timed out after \(timeoutSeconds)s waiting for ShermanStGuestAgent inside VM."]
        ))
    }

    private func readLoop(expectedConnectionID: ObjectIdentifier, fd: Int32) {
        while true {
            guard case .success(let header) = Self.readExact(count: AgentVMVsockFrameCodec.headerByteCount, from: fd),
                  case .success(let length) = AgentVMVsockFrameCodec.v2BodyLength(fromHeader: header),
                  case .success(let body) = Self.readExact(count: length, from: fd),
                  case .success(let frame) = AgentVMVsockFrameCodec.decodeV2Frame(fromBody: body, legacyDefaultKind: .rpcResponse) else {
                break
            }

            switch frame.kind {
            case .rpcResponse, .rpcEvent:
                guard case .success(let response) = AgentVMVsockFrameCodec.decodePayload(AgentVMVsockResponse.self, from: frame.payload) else {
                    continue
                }
                if response.kind == .stdoutChunk || response.kind == .stderrChunk {
                    lock.lock()
                    let call = pendingCalls[response.id]
                    lock.unlock()
                    call?.onChunk(response)
                } else {
                    lock.lock()
                    let call = pendingCalls.removeValue(forKey: response.id)
                    lock.unlock()
                    call?.continuation.resume(returning: response)
                }

            case .fileChunk:
                lock.lock()
                let dl = activeDownloads[frame.streamID]
                lock.unlock()
                if let dl {
                    dl.data.append(frame.payload)
                    dl.hasher.update(data: frame.payload)
                    dl.onProgress?(UInt64(dl.data.count))
                }

            case .fileAck:
                guard case .success(let ack) = AgentVMVsockFrameCodec.decodePayload(AgentVMFileAckPayload.self, from: frame.payload) else {
                    continue
                }
                lock.lock()
                let uploadPending = (ack.committed || ack.errorMessage != nil)
                    ? pendingUploads.removeValue(forKey: frame.streamID)
                    : pendingUploads[frame.streamID]
                let downloadBuffer = (ack.committed || ack.errorMessage != nil)
                    ? activeDownloads.removeValue(forKey: frame.streamID)
                    : nil
                lock.unlock()

                if let uploadPending {
                    if ack.committed || ack.errorMessage != nil {
                        uploadPending.continuation.resume(returning: ack)
                    } else {
                        uploadPending.onProgress?(ack.ackedOffset)
                    }
                }
                if let downloadBuffer {
                    let computedSHA = Data(downloadBuffer.hasher.finalize()).map { String(format: "%02x", $0) }.joined()
                    if !ack.committed {
                        downloadBuffer.continuation.resume(throwing: NSError(domain: "ShermanSt.AgentVM", code: 34, userInfo: [NSLocalizedDescriptionKey: ack.errorMessage ?? "VM bridge pull aborted."]))
                    } else if let expected = ack.sha256?.lowercased(), expected != computedSHA {
                        downloadBuffer.continuation.resume(throwing: NSError(domain: "ShermanSt.AgentVM", code: 35, userInfo: [NSLocalizedDescriptionKey: "SHA256_MISMATCH on pulled VM file."]))
                    } else {
                        downloadBuffer.continuation.resume(returning: (downloadBuffer.data, computedSHA))
                    }
                }

            case .rpcRequest, .rpcCancel, .videoFrame:
                continue
            }
        }

        lock.lock()
        let isSameConnection = (retainedConnection?.identifier == expectedConnectionID)
        lock.unlock()
        if isSameConnection {
            disconnect(reason: "ShermanStGuestAgent closed vsock channel.")
        }
    }

    private static func readExact(count: Int, from fd: Int32) -> Result<Data, AgentVMVsockFrameError> {
        var buffer = Data(count: count)
        var offset = 0
        while offset < count {
            let remaining = count - offset
            let n = buffer.withUnsafeMutableBytes { raw in
                guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return -1 }
                return Darwin.read(fd, base.advanced(by: offset), remaining)
            }
            if n == 0 { return .failure(.truncatedHeader) }
            if n < 0 {
                if errno == EINTR { continue }
                return .failure(.truncatedPayload)
            }
            offset += n
        }
        return .success(buffer)
    }

    private static func writeAll(_ data: Data, to fd: Int32) -> Bool {
        var offset = 0
        let total = data.count
        while offset < total {
            let remaining = total - offset
            let n = data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return -1 }
                return Darwin.write(fd, base.advanced(by: offset), remaining)
            }
            if n < 0 {
                if errno == EINTR { continue }
                return false
            }
            if n == 0 { return false }
            offset += n
        }
        return true
    }
}

/// Manages lifecycle, IPSW provisioning, VirtioFS shared staging, and `vsock`
/// tool dispatch for Sherman St's isolated macOS Agent VM.
@MainActor
final class AgentVMManager: NSObject, ObservableObject {
    enum VMState: String, Equatable {
        case notInstalled
        case downloadingRestoreImage
        case installingMacOS
        case stopped
        case starting
        case running
        case paused
        case stopping
        case error

        var displayTitle: String {
            switch self {
            case .notInstalled: return "Not Installed"
            case .downloadingRestoreImage: return "Downloading OS Image…"
            case .installingMacOS: return "Installing OS…"
            case .stopped: return "Stopped"
            case .starting: return "Starting…"
            case .running: return "Running"
            case .paused: return "Paused"
            case .stopping: return "Stopping…"
            case .error: return "Error"
            }
        }
    }

    @Published var vmState: VMState = .notInstalled
    @Published var provisioningPhaseTitle: String = ""
    @Published var statusDetail: String = ""
    @Published var progressFraction: Double = 0
    @Published var downloadProgressMetrics: AgentVMDownloadProgressMetrics?
    @Published var guestAgentConnected: Bool = false
    @Published var guestAccessibilityGranted: Bool = false
    @Published var guestScreenRecordingGranted: Bool = false
    @Published var guestOSVersion: String = ""
    @Published var lastErrorMessage: String?
    @Published var clipboardStatusMessage: String?
    @Published var virtualMachineForDisplay: VZVirtualMachine?
    @Published var captureSystemKeysInView: Bool = false
    @Published var isDirectControlKeyboardFocused: Bool = false
    @Published var paths: AgentVMPaths
    @Published var storageInfo: AgentVMStorageVolumeInfo
    @Published var vms: [AgentVMManifest] = []
    @Published var selectedVMID: String?
    @Published var runningVMID: String?
    @Published var serialConsoleLog: String = ""
    @Published var requestOpenCreateVMSheet: Bool = false

    let hasPinnedTestPaths: Bool
    let policyStore: SupervisedGUIPolicyStore
    let activityLog: LocalActivityLog
    let broker = AgentVMVsockHostBroker()
    weak var projectWorkspaceManager: ProjectWorkspaceManager? {
        didSet {
            handleActiveProjectChanged()
        }
    }

    var socketListener: VZVirtioSocketListener?
    var activeDownloader: AgentVMStreamingDownloader?
    var installerObservation: NSKeyValueObservation?
    var storageObserver: NSObjectProtocol?
    var projectObserver: NSObjectProtocol?
    var serialStdoutPipe: Pipe?
    var serialStdinPipe: Pipe?
    var isProvisioningCancelled = false

    init(
        paths: AgentVMPaths? = nil,
        policyStore: SupervisedGUIPolicyStore = .shared,
        activityLog: LocalActivityLog = LocalActivityLog()
    ) {
        let resolved = paths ?? AgentVMPaths(baseDirectory: AgentVMPaths.resolvedBaseDirectory(from: policyStore))
        self.hasPinnedTestPaths = (paths != nil)
        self.paths = resolved
        self.storageInfo = resolved.inspectStorageVolume()
        self.policyStore = policyStore
        self.activityLog = activityLog
        super.init()

        if !hasPinnedTestPaths {
            storageObserver = NotificationCenter.default.addObserver(
                forName: SupervisedGUIPolicyStore.vmStorageDirectoryDidChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.reloadStoragePath()
                }
            }
        }

        projectObserver = NotificationCenter.default.addObserver(
            forName: ProjectWorkspaceManager.activeProjectDidChangeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.handleActiveProjectChanged()
                }
            } else {
                Task { @MainActor [weak self] in
                    self?.handleActiveProjectChanged()
                }
            }
        }

        broker.setConnectionChangeHandler { [weak self] connected in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.guestAgentConnected = connected
                if !connected {
                    self.guestAccessibilityGranted = false
                    self.guestScreenRecordingGranted = false
                } else {
                    await self.refreshGuestCapabilities()
                }
            }
        }
        reloadMultiVMLibrary(migrateLegacy: !hasPinnedTestPaths)
        refreshInstallationStatus()
    }

    var isSupportedOnHost: Bool {
        VZVirtualMachine.isSupported
    }

    var selectedVM: AgentVMManifest? {
        if let selectedVMID, let exact = vms.first(where: { $0.id == selectedVMID }) {
            return exact
        }
        return vms.first
    }

    var runningVM: AgentVMManifest? {
        guard let runningVMID else { return nil }
        return vms.first(where: { $0.id == runningVMID })
    }

    var activeVM: AgentVMManifest? {
        runningVM ?? selectedVM
    }

    var activeVMPaths: AgentVMPaths {
        if let vm = activeVM {
            return AgentVMPaths(baseDirectory: AgentVMRegistryStore.vmDirectoryURL(slug: vm.slug, at: paths.baseDirectory))
        }
        return paths
    }

    var isVMInstalled: Bool {
        guard storageInfo.isMounted else { return false }
        if let vm = selectedVM {
            let vmPaths = AgentVMPaths(baseDirectory: AgentVMRegistryStore.vmDirectoryURL(slug: vm.slug, at: paths.baseDirectory))
            return vmPaths.isInstalled(for: vm.bootMode) || paths.isInstalled
        }
        return paths.isInstalled
    }

    var isVMRunning: Bool {
        vmState == .running
    }

    var sharedHelperInstructions: String {
        if activeVM?.osFamily.isLinux == true {
            return "Mount VirtioFS inside Linux (sudo mount -t virtiofs shermanst-shared /mnt/shermanst-shared) and run /mnt/shermanst-shared/install-guest-agent.sh."
        }
        return "Inside the VM, open Finder → Network/Shared or /Volumes/My Shared Files/shermanst-shared and run ShermanStGuestAgent.command, then grant Accessibility + Screen Recording inside the VM."
    }

    func reloadStoragePath() {
        guard !hasPinnedTestPaths else {
            reloadMultiVMLibrary(migrateLegacy: false)
            refreshInstallationStatus()
            return
        }
        guard virtualMachineForDisplay == nil else {
            storageInfo = paths.inspectStorageVolume()
            return
        }
        let resolved = AgentVMPaths(baseDirectory: AgentVMPaths.resolvedBaseDirectory(from: policyStore))
        paths = resolved
        lastErrorMessage = nil
        reloadMultiVMLibrary(migrateLegacy: true)
        refreshInstallationStatus()
    }

    func chooseStorageLocation() {
        guard virtualMachineForDisplay == nil,
              vmState != .downloadingRestoreImage,
              vmState != .installingMacOS else {
            lastErrorMessage = "Stop or cancel the active Agent VM before changing storage location."
            return
        }
        let panel = NSOpenPanel()
        panel.title = "Choose Agent VM Storage Location"
        panel.message = "Select a folder on your Mac or an external drive (/Volumes/...) to store or load an isolated Agent VM."
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = FileManager.default.fileExists(atPath: "/Volumes")
            ? URL(fileURLWithPath: "/Volumes", isDirectory: true)
            : paths.baseDirectory.deletingLastPathComponent()

        guard panel.runModal() == .OK, let selectedURL = panel.url else { return }
        setStorageDirectory(selectedURL)
    }

    func setStorageDirectory(_ url: URL) {
        guard virtualMachineForDisplay == nil else {
            lastErrorMessage = "Stop the running Agent VM before changing storage location."
            return
        }
        policyStore.vmStorageDirectoryURL = url.standardizedFileURL
        reloadStoragePath()
    }

    func resetStorageDirectoryToDefault() {
        guard virtualMachineForDisplay == nil else {
            lastErrorMessage = "Stop the running Agent VM before changing storage location."
            return
        }
        policyStore.vmStorageDirectoryURL = nil
        reloadStoragePath()
    }

    func refreshInstallationStatus() {
        let inspected = paths.inspectStorageVolume()
        storageInfo = inspected
        if virtualMachineForDisplay != nil { return }
        if !inspected.isMounted {
            vmState = .stopped
            statusDetail = "External drive '\(inspected.volumeName)' is not mounted. Connect the drive or choose another storage location."
        } else if let selected = selectedVM {
            let vmPaths = AgentVMPaths(baseDirectory: AgentVMRegistryStore.vmDirectoryURL(slug: selected.slug, at: paths.baseDirectory))
            if vmPaths.isInstalled(for: selected.bootMode) {
                vmState = .stopped
                statusDetail = "\(selected.name) (\(selected.osVersionLabel)) on \(inspected.volumeName) is ready to start."
            } else {
                vmState = .notInstalled
                statusDetail = "\(selected.name) files missing on \(inspected.volumeName)."
            }
        } else if inspected.isInstalled {
            vmState = .stopped
            statusDetail = "Isolated macOS Agent VM found on \(inspected.volumeName) and ready to start."
        } else {
            vmState = .notInstalled
            statusDetail = "Create a macOS or Linux Agent VM on \(inspected.volumeName)."
        }
    }

    // MARK: - Provisioning (Download IPSW + Install macOS)

    func startProvisioning() async {
        let defaultEntry = AgentVMOSCatalog.entry(for: .macOS)
        let defaultVersion = defaultEntry.versions.first ?? AgentVMOSVersionOption(
            id: "macos-latest-ipsw",
            versionLabel: "Latest Supported macOS",
            downloadURLString: nil,
            estimatedDownloadMB: 14_500,
            installKind: .macOSLatestIPSW,
            notes: ""
        )
        await createAndProvisionVM(
            name: "macOS Agent VM",
            osFamily: .macOS,
            version: defaultVersion,
            variant: .macOSStandard,
            hardware: policyStore.vmHardwareProfile,
            rosettaEnabled: false,
            localSourceURL: nil
        )
    }

    func provisionLegacySingleMacOSVMForFallback() async {
        guard isSupportedOnHost else {
            vmState = .error
            lastErrorMessage = "Apple Virtualization.framework requires Apple Silicon macOS with virtualization support."
            return
        }
        let currentStorage = paths.inspectStorageVolume()
        storageInfo = currentStorage
        guard currentStorage.isMounted else {
            vmState = .error
            let msg = "Storage volume '\(currentStorage.volumeName)' is not mounted. Connect the drive or choose a different VM location."
            lastErrorMessage = msg
            statusDetail = msg
            return
        }
        guard vmState == .notInstalled || vmState == .stopped || vmState == .error else { return }

        isProvisioningCancelled = false
        lastErrorMessage = nil
        progressFraction = 0

        do {
            try FileManager.default.createDirectory(at: paths.baseDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try stageSharedGuestTools()

            vmState = .downloadingRestoreImage
            statusDetail = "Fetching latest supported macOS restore image metadata…"

            let restoreImage: VZMacOSRestoreImage
            if FileManager.default.fileExists(atPath: paths.restoreImageURL.path),
               let existing = try? await loadRestoreImage(at: paths.restoreImageURL) {
                restoreImage = existing
                progressFraction = 0.35
                statusDetail = "Using cached macOS restore image…"
            } else {
                let latest = try await fetchLatestRestoreImage()
                if isProvisioningCancelled {
                    refreshInstallationStatus()
                    return
                }
                statusDetail = "Downloading macOS restore image (\(latest.buildVersion))…"
                try await downloadRestoreImage(from: latest.url, to: paths.restoreImageURL)
                if isProvisioningCancelled {
                    refreshInstallationStatus()
                    return
                }
                restoreImage = try await loadRestoreImage(at: paths.restoreImageURL)
            }

            guard let requirements = restoreImage.mostFeaturefulSupportedConfiguration else {
                throw NSError(
                    domain: "ShermanSt.AgentVM",
                    code: 10,
                    userInfo: [NSLocalizedDescriptionKey: "No supported macOS VM hardware configuration found in restore image."]
                )
            }

            guard requirements.hardwareModel.isSupported else {
                throw NSError(
                    domain: "ShermanSt.AgentVM",
                    code: 11,
                    userInfo: [NSLocalizedDescriptionKey: "Downloaded restore image hardware model is not supported on this Mac."]
                )
            }

            try requirements.hardwareModel.dataRepresentation.write(to: paths.hardwareModelURL, options: .atomic)
            let machineID = VZMacMachineIdentifier()
            try machineID.dataRepresentation.write(to: paths.machineIdentifierURL, options: .atomic)

            let auxStorage = try VZMacAuxiliaryStorage(
                creatingStorageAt: paths.auxiliaryStorageURL,
                hardwareModel: requirements.hardwareModel,
                options: [.allowOverwrite]
            )
            _ = auxStorage

            let profile = effectiveProfile(satisfying: requirements)
            try Self.createSparseDiskImage(at: paths.diskURL, bytes: profile.diskBytes)
            try JSONEncoder().encode(profile).write(to: paths.metadataURL, options: .atomic)

            let vmConfig = try Self.buildVirtualMachineConfiguration(
                hardwareModel: requirements.hardwareModel,
                machineIdentifier: machineID,
                auxiliaryStorageURL: paths.auxiliaryStorageURL,
                diskURL: paths.diskURL,
                sharedDirectoryURL: paths.sharedDirectoryURL,
                profile: profile
            )
            try vmConfig.validate()

            let vm = VZVirtualMachine(configuration: vmConfig)
            vm.delegate = self
            virtualMachineForDisplay = vm

            vmState = .installingMacOS
            progressFraction = 0
            statusDetail = "Installing macOS into isolated Agent VM disk image…"

            try await installMacOS(vm: vm, restoreImageURL: paths.restoreImageURL)

            // Clean up large IPSW after successful install to save ~14 GB disk space.
            try? FileManager.default.removeItem(at: paths.restoreImageURL)

            if vm.state == .running {
                configureVsockListener(on: vm)
                vmState = .running
                statusDetail = "Agent VM installed and running. Complete macOS Setup Assistant inside the VM."
            } else {
                virtualMachineForDisplay = nil
                vmState = .stopped
                statusDetail = "macOS installation complete. Click Start VM to boot your Agent VM."
            }
            activityLog.record(
                transport: .localUI,
                operation: "agent_vm.provision",
                targetSummary: "Agent VM",
                outcome: .succeeded,
                detail: "profile=\(profile.cpuCount)c/\(profile.memorySizeGB)GB/\(profile.diskSizeGB)GB"
            )
        } catch {
            virtualMachineForDisplay = nil
            vmState = .error
            lastErrorMessage = error.localizedDescription
            statusDetail = "Agent VM setup failed: \(error.localizedDescription)"
        }
    }

    func cancelProvisioning() {
        isProvisioningCancelled = true
        activeDownloader?.cancel()
        activeDownloader = nil
        installerObservation?.invalidate()
        installerObservation = nil
        downloadProgressMetrics = nil
        provisioningPhaseTitle = ""
        statusDetail = "Provisioning cancelled."
        refreshInstallationStatus()
    }

    // MARK: - VM Lifecycle

    func startVM() async {
        await startVM(id: selectedVM?.id)
    }

    func startVM(id targetID: String?) async {
        if let targetID, targetID != selectedVMID {
            guard virtualMachineForDisplay == nil else {
                lastErrorMessage = "Stop '\(runningVM?.name ?? "current VM")' before starting another VM."
                return
            }
            selectVM(id: targetID)
        }
        guard virtualMachineForDisplay == nil else {
            if vmState != .running { return }
            return
        }
        guard isSupportedOnHost else {
            vmState = .error
            lastErrorMessage = "Virtualization is unsupported on this host."
            return
        }
        let currentStorage = paths.inspectStorageVolume()
        storageInfo = currentStorage
        guard currentStorage.isMounted else {
            vmState = .error
            let msg = "External drive '\(currentStorage.volumeName)' is not mounted. Reconnect '\(currentStorage.volumeName)' or select another VM location."
            lastErrorMessage = msg
            statusDetail = msg
            return
        }

        if let manifest = selectedVM {
            if manifest.bootMode == .linuxEFI {
                await startLinuxVM(manifest: manifest)
                return
            }
            let vmPaths = AgentVMPaths(baseDirectory: AgentVMRegistryStore.vmDirectoryURL(slug: manifest.slug, at: paths.baseDirectory))
            await startMacOSVM(manifest: manifest, vmPaths: vmPaths)
            return
        }

        guard paths.isInstalled else {
            refreshInstallationStatus()
            return
        }
        await startMacOSVM(manifest: nil, vmPaths: paths)
    }

    private func startMacOSVM(manifest: AgentVMManifest?, vmPaths: AgentVMPaths) async {
        guard vmPaths.isInstalled else {
            refreshInstallationStatus()
            return
        }
        guard vmState == .stopped || vmState == .error else { return }

        lastErrorMessage = nil
        vmState = .starting
        statusDetail = "Booting \(manifest?.name ?? "isolated macOS Agent VM")…"

        do {
            try stageSharedGuestTools()
            let hardwareData = try Data(contentsOf: vmPaths.hardwareModelURL)
            let machineData = try Data(contentsOf: vmPaths.machineIdentifierURL)
            guard let hardwareModel = VZMacHardwareModel(dataRepresentation: hardwareData),
                  hardwareModel.isSupported,
                  let machineIdentifier = VZMacMachineIdentifier(dataRepresentation: machineData) else {
                throw NSError(
                    domain: "ShermanSt.AgentVM",
                    code: 12,
                    userInfo: [NSLocalizedDescriptionKey: "Stored Agent VM hardware model or machine identifier is invalid or unsupported."]
                )
            }

            let profile = manifest?.hardware ?? policyStore.vmHardwareProfile
            let projectSharedURL = projectWorkspaceManager?.mountedProjectSharedDirectoryURL
            let vmConfig = try Self.buildVirtualMachineConfiguration(
                hardwareModel: hardwareModel,
                machineIdentifier: machineIdentifier,
                auxiliaryStorageURL: vmPaths.auxiliaryStorageURL,
                diskURL: vmPaths.diskURL,
                sharedDirectoryURL: vmPaths.sharedDirectoryURL,
                projectSharedDirectoryURL: projectSharedURL,
                profile: profile
            )
            try vmConfig.validate()

            let vm = VZVirtualMachine(configuration: vmConfig)
            vm.delegate = self
            configureVsockListener(on: vm)
            virtualMachineForDisplay = vm
            runningVMID = manifest?.id

            try await startVirtualMachine(vm)
            vmState = .running
            markVMStarted(id: manifest?.id)
            statusDetail = guestAgentConnected ? "\(manifest?.name ?? "Agent VM") running · Guest Agent connected" : "\(manifest?.name ?? "Agent VM") running · Waiting for ShermanStGuestAgent on vsock"
        } catch {
            virtualMachineForDisplay = nil
            runningVMID = nil
            vmState = .error
            lastErrorMessage = error.localizedDescription
            statusDetail = "Unable to start Agent VM: \(error.localizedDescription)"
        }
    }

    func pauseVM() async {
        guard let vm = virtualMachineForDisplay, vm.canPause else { return }
        do {
            try await pauseVirtualMachine(vm)
            vmState = .paused
            statusDetail = "Agent VM paused."
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    func resumeVM() async {
        guard let vm = virtualMachineForDisplay, vm.canResume else { return }
        do {
            try await resumeVirtualMachine(vm)
            vmState = .running
            statusDetail = guestAgentConnected ? "Agent VM running · Guest Agent connected" : "Agent VM resumed."
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    func stopVM(force: Bool = false) async {
        guard let vm = virtualMachineForDisplay else {
            refreshInstallationStatus()
            return
        }
        vmState = .stopping
        statusDetail = force ? "Stopping Agent VM immediately…" : "Requesting graceful macOS VM shutdown…"
        broker.disconnect(reason: "Agent VM stopping.")

        if !force && vm.canRequestStop {
            do {
                try vm.requestStop()
                // Wait briefly for graceful shutdown; fall back only if force requested.
                for _ in 0..<20 {
                    if vm.state == .stopped { break }
                    try? await Task.sleep(nanoseconds: 250_000_000)
                }
            } catch {
                lastErrorMessage = error.localizedDescription
            }
        }

        if (force || vm.state != .stopped), vm.canStop {
            do {
                try await forceStopVirtualMachine(vm)
            } catch {
                lastErrorMessage = error.localizedDescription
            }
        }

        if vm.state == .stopped {
            teardownRunningVMState()
        }
    }

    func stopSynchronouslyOnAppTermination() {
        broker.disconnect(reason: "Host app terminating.")
        guard let vm = virtualMachineForDisplay else { return }
        if vm.canRequestStop {
            try? vm.requestStop()
        } else if vm.canStop {
            vm.stop { _ in }
        }
    }

    func deleteVMStorage() async {
        if let selected = selectedVM {
            await deleteVM(id: selected.id)
            return
        }
        if virtualMachineForDisplay != nil {
            await stopVM(force: true)
        }
        let vmFiles = [
            paths.diskURL,
            paths.auxiliaryStorageURL,
            paths.hardwareModelURL,
            paths.machineIdentifierURL,
            paths.restoreImageURL,
            paths.sharedDirectoryURL,
            paths.metadataURL
        ]
        for fileURL in vmFiles where FileManager.default.fileExists(atPath: fileURL.path) {
            try? FileManager.default.removeItem(at: fileURL)
        }
        lastErrorMessage = nil
        progressFraction = 0
        refreshInstallationStatus()
    }

    static let linuxGuestAgentInstallCommand =
        "sudo mkdir -p /mnt/shermanst-shared && sudo mount -t virtiofs shermanst-shared /mnt/shermanst-shared && sudo /mnt/shermanst-shared/install-guest-agent.sh"

    func stageSharedGuestTools() throws {
        let targetShared = activeVMPaths.sharedDirectoryURL
        try stageSharedGuestTools(into: targetShared)
    }

    @discardableResult
    func stageLinuxGuestAgentFiles(preferRootPaths: Bool = false, openInFinder: Bool = true) -> URL? {
        let targetShared = preferRootPaths ? paths.sharedDirectoryURL : activeVMPaths.sharedDirectoryURL
        do {
            try FileManager.default.createDirectory(
                at: targetShared,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o755]
            )
            try LinuxGuestAgentScript.writeFiles(to: targetShared)
            if openInFinder {
                NSWorkspace.shared.open(targetShared)
            }
            return targetShared
        } catch {
            lastErrorMessage = "Unable to stage Linux guest agent files: \(error.localizedDescription)"
            return nil
        }
    }

    @discardableResult
    func exportLinuxGuestAgentFiles() -> URL? {
        let panel = NSOpenPanel()
        panel.title = "Save Linux Guest Agent Files"
        panel.message = "Choose a folder on your Mac (e.g., Downloads) to save shermanst-guest-agent.py and install-guest-agent.sh."
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser

        guard panel.runModal() == .OK, let destinationFolder = panel.url else { return nil }
        do {
            try LinuxGuestAgentScript.writeFiles(to: destinationFolder)
            let pyURL = destinationFolder.appendingPathComponent(LinuxGuestAgentScript.fileName)
            let shURL = destinationFolder.appendingPathComponent(LinuxGuestAgentScript.installerFileName)
            NSWorkspace.shared.activateFileViewerSelecting([pyURL, shURL])
            activityLog.record(
                transport: .localUI,
                operation: "agent_vm.export_linux_agent",
                targetSummary: destinationFolder.lastPathComponent,
                outcome: .succeeded,
                detail: "Exported shermanst-guest-agent.py and install-guest-agent.sh."
            )
            return destinationFolder
        } catch {
            lastErrorMessage = "Unable to export Linux guest agent files: \(error.localizedDescription)"
            return nil
        }
    }

    func copyLinuxGuestAgentInstallCommand() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(Self.linuxGuestAgentInstallCommand, forType: .string)
    }

    func stageSharedGuestTools(into sharedDir: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: sharedDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

        try LinuxGuestAgentScript.writeFiles(to: sharedDir)

        let binaryDest = sharedDir.appendingPathComponent("ShermanStGuestAgent")
        if let helperURL = Self.locateHostGuestAgentBinary() {
            if fm.fileExists(atPath: binaryDest.path) {
                try? fm.removeItem(at: binaryDest)
            }
            try fm.copyItem(at: helperURL, to: binaryDest)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binaryDest.path)
        }

        let launcherScript = """
        #!/bin/zsh
        set -euo pipefail
        DIR="$(cd "$(dirname "$0")" && pwd)"
        LOCAL_BIN="$HOME/.local/bin"
        mkdir -p "$LOCAL_BIN"
        cp "$DIR/ShermanStGuestAgent" "$LOCAL_BIN/ShermanStGuestAgent"
        chmod +x "$LOCAL_BIN/ShermanStGuestAgent"
        echo "Starting ShermanStGuestAgent on vsock port \(AgentVMVsockFrameCodec.defaultPort)..."
        echo "Grant Accessibility & Screen Recording to ShermanStGuestAgent when prompted."
        exec "$LOCAL_BIN/ShermanStGuestAgent" --port \(AgentVMVsockFrameCodec.defaultPort)
        """
        let commandURL = sharedDir.appendingPathComponent("ShermanStGuestAgent.command")
        try launcherScript.write(to: commandURL, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: commandURL.path)
    }

    // MARK: - Guest Tool Execution Over vsock

    func refreshGuestCapabilities() async {
        guard guestAgentConnected else { return }
        let request = AgentVMVsockRequest(id: UUID().uuidString, method: "ping")
        do {
            let response = try await broker.send(request: request, timeoutSeconds: 8) { _ in }
            if response.ok, let meta = response.metadata {
                guestAccessibilityGranted = meta["accessibility_granted"]?.boolValue ?? false
                guestScreenRecordingGranted = meta["screen_recording_granted"]?.boolValue ?? false
                guestOSVersion = meta["os_version"]?.stringValue ?? ""
                if vmState == .running {
                    statusDetail = "Agent VM running · Guest Agent connected"
                }
            }
        } catch {
            // Keep state accurate if ping fails.
        }
    }

    func pushClipboardToVM() async -> Bool {
        guard let hostText = NSPasteboard.general.string(forType: .string), !hostText.isEmpty else {
            clipboardStatusMessage = "Host clipboard has no plain text to push."
            return false
        }
        let bounded = AgentVMClipboardPolicy.boundedPlainText(hostText)
        do {
            let response = try await dispatchGuestTool(
                method: "clipboard.set",
                arguments: ["text": .string(bounded)],
                timeoutSeconds: 8
            )
            if response.ok {
                clipboardStatusMessage = "Pushed \(bounded.utf8.count) byte(s) → VM clipboard."
                activityLog.record(
                    transport: .localUI,
                    operation: "vm.clipboard.push",
                    targetSummary: "Host → Agent VM",
                    outcome: .succeeded,
                    detail: "Explicitly pushed \(bounded.utf8.count) byte(s) to VM clipboard."
                )
                return true
            } else {
                clipboardStatusMessage = response.errorMessage ?? "Clipboard push failed."
                return false
            }
        } catch {
            clipboardStatusMessage = error.localizedDescription
            return false
        }
    }

    func pullClipboardFromVM() async -> Bool {
        do {
            let response = try await dispatchGuestTool(
                method: "clipboard.get",
                arguments: [:],
                timeoutSeconds: 8
            )
            guard response.ok else {
                clipboardStatusMessage = response.errorMessage ?? "Clipboard pull failed."
                return false
            }
            let text = response.text ?? ""
            let bounded = AgentVMClipboardPolicy.boundedPlainText(text)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(bounded, forType: .string)
            clipboardStatusMessage = "Pulled \(bounded.utf8.count) byte(s) ← VM clipboard."
            activityLog.record(
                transport: .localUI,
                operation: "vm.clipboard.pull",
                targetSummary: "Agent VM → Host",
                outcome: .succeeded,
                detail: "Explicitly pulled \(bounded.utf8.count) byte(s) from VM clipboard."
            )
            return true
        } catch {
            clipboardStatusMessage = error.localizedDescription
            return false
        }
    }

    func dispatchGuestTool(
        id: String = UUID().uuidString.lowercased(),
        method: String,
        arguments: [String: AgentVMJSONValue],
        timeoutSeconds: Int,
        onStdoutChunk: (@Sendable (String) -> Void)? = nil,
        onStderrChunk: (@Sendable (String) -> Void)? = nil
    ) async throws -> AgentVMVsockResponse {
        guard vmState == .running, virtualMachineForDisplay?.state == .running else {
            throw NSError(
                domain: "ShermanSt.AgentVM",
                code: 20,
                userInfo: [NSLocalizedDescriptionKey: "Agent VM is not running."]
            )
        }
        guard guestAgentConnected else {
            throw NSError(
                domain: "ShermanSt.AgentVM",
                code: 21,
                userInfo: [NSLocalizedDescriptionKey: "ShermanStGuestAgent is not connected over vsock (port \(AgentVMVsockFrameCodec.defaultPort))."]
            )
        }

        let request = AgentVMVsockRequest(
            id: id,
            method: method,
            arguments: arguments
        )
        return try await broker.send(request: request, timeoutSeconds: timeoutSeconds) { chunk in
            guard let text = chunk.text, !text.isEmpty else { return }
            if chunk.kind == .stdoutChunk {
                onStdoutChunk?(text)
            } else if chunk.kind == .stderrChunk {
                onStderrChunk?(text)
            }
        }
    }

    func pushBinaryData(
        _ data: Data,
        transferID: String,
        targetPath: String,
        expectedSHA256: String,
        onProgress: (@Sendable (UInt64) -> Void)? = nil
    ) async throws -> AgentVMFileAckPayload {
        guard vmState == .running, guestAgentConnected else {
            throw NSError(domain: "ShermanSt.AgentVM", code: 21, userInfo: [NSLocalizedDescriptionKey: "Agent VM guest agent is not connected."])
        }
        return try await broker.pushBinaryData(
            data,
            transferID: transferID,
            targetPath: targetPath,
            expectedSHA256: expectedSHA256,
            onProgress: onProgress
        )
    }

    func pullBinaryData(
        transferID: String,
        targetPath: String,
        onProgress: (@Sendable (UInt64) -> Void)? = nil
    ) async throws -> (data: Data, sha256: String) {
        guard vmState == .running, guestAgentConnected else {
            throw NSError(domain: "ShermanSt.AgentVM", code: 21, userInfo: [NSLocalizedDescriptionKey: "Agent VM guest agent is not connected."])
        }
        return try await broker.pullBinaryData(transferID: transferID, targetPath: targetPath, onProgress: onProgress)
    }

    func cancelGuestOperation(operationID: String, reason: String = "kill-switch") {
        broker.sendCancel(operationID: operationID, reason: reason)
    }

    // MARK: - Direct Interactive Input Helpers (Fallback / Guest Agent)

    func sendDirectClick(logicalPoint: CGPoint, button: String = "left") async {
        guard vmState == .running, guestAgentConnected else { return }
        _ = try? await dispatchGuestTool(
            method: "gui.click",
            arguments: [
                "x": .double(Double(Int(logicalPoint.x.rounded()))),
                "y": .double(Double(Int(logicalPoint.y.rounded()))),
                "button": .string(button)
            ],
            timeoutSeconds: 8
        )
    }

    func sendDirectDrag(from startLogicalPoint: CGPoint, to endLogicalPoint: CGPoint, button: String = "left") async {
        guard vmState == .running, guestAgentConnected else { return }
        _ = try? await dispatchGuestTool(
            method: "gui.drag",
            arguments: [
                "start_x": .double(Double(Int(startLogicalPoint.x.rounded()))),
                "start_y": .double(Double(Int(startLogicalPoint.y.rounded()))),
                "end_x": .double(Double(Int(endLogicalPoint.x.rounded()))),
                "end_y": .double(Double(Int(endLogicalPoint.y.rounded()))),
                "button": .string(button)
            ],
            timeoutSeconds: 10
        )
    }

    func sendDirectScroll(logicalPoint: CGPoint, deltaX: Int, deltaY: Int) async {
        guard (deltaX != 0 || deltaY != 0), vmState == .running, guestAgentConnected else { return }
        _ = try? await dispatchGuestTool(
            method: "gui.scroll",
            arguments: [
                "x": .double(Double(Int(logicalPoint.x.rounded()))),
                "y": .double(Double(Int(logicalPoint.y.rounded()))),
                "delta_x": .int(deltaX),
                "delta_y": .int(deltaY)
            ],
            timeoutSeconds: 8
        )
    }

    func sendDirectType(text: String, pressEnter: Bool = false) async {
        guard (!text.isEmpty || pressEnter), vmState == .running, guestAgentConnected else { return }
        _ = try? await dispatchGuestTool(
            method: "gui.type",
            arguments: [
                "text": .string(text),
                "press_enter": .bool(pressEnter)
            ],
            timeoutSeconds: 10
        )
    }

    func sendDirectHotkey(keys: [String]) async {
        guard !keys.isEmpty, vmState == .running, guestAgentConnected else { return }
        _ = try? await dispatchGuestTool(
            method: "gui.hotkey",
            arguments: [
                "keys": .array(keys.map { .string($0) })
            ],
            timeoutSeconds: 8
        )
    }

    // MARK: - Configuration & Helpers

    static func locateHostGuestAgentBinary() -> URL? {
        let bundled = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Helpers/ShermanStGuestAgent")
        if FileManager.default.isExecutableFile(atPath: bundled.path) {
            return bundled
        }
        let adjacent = Bundle.main.executableURL?
            .deletingLastPathComponent()
            .appendingPathComponent("ShermanStGuestAgent")
        if let adjacent, FileManager.default.isExecutableFile(atPath: adjacent.path) {
            return adjacent
        }
        return nil
    }

    static func buildVirtualMachineConfiguration(
        hardwareModel: VZMacHardwareModel,
        machineIdentifier: VZMacMachineIdentifier,
        auxiliaryStorageURL: URL,
        diskURL: URL,
        sharedDirectoryURL: URL,
        projectSharedDirectoryURL: URL? = nil,
        profile: AgentVMHardwareProfile
    ) throws -> VZVirtualMachineConfiguration {
        let platform = VZMacPlatformConfiguration()
        platform.hardwareModel = hardwareModel
        platform.machineIdentifier = machineIdentifier
        platform.auxiliaryStorage = VZMacAuxiliaryStorage(url: auxiliaryStorageURL)

        let config = VZVirtualMachineConfiguration()
        config.platform = platform
        config.bootLoader = VZMacOSBootLoader()

        let hostCPU = max(2, ProcessInfo.processInfo.activeProcessorCount)
        let hostRAMGB = max(2, Int(ProcessInfo.processInfo.physicalMemory / 1_073_741_824))
        let safe = profile.clamped(hostMaxCPU: hostCPU, hostMaxMemoryGB: hostRAMGB)

        config.cpuCount = max(VZVirtualMachineConfiguration.minimumAllowedCPUCount, min(safe.cpuCount, VZVirtualMachineConfiguration.maximumAllowedCPUCount))
        config.memorySize = max(VZVirtualMachineConfiguration.minimumAllowedMemorySize, min(safe.memoryBytes, VZVirtualMachineConfiguration.maximumAllowedMemorySize))

        let displayConfig = VZMacGraphicsDisplayConfiguration(
            widthInPixels: safe.displayWidth,
            heightInPixels: safe.displayHeight,
            pixelsPerInch: AgentVMHardwareProfile.defaultPixelsPerInch
        )
        let graphics = VZMacGraphicsDeviceConfiguration()
        graphics.displays = [displayConfig]
        config.graphicsDevices = [graphics]

        let diskAttachment = try VZDiskImageStorageDeviceAttachment(url: diskURL, readOnly: false)
        config.storageDevices = [VZVirtioBlockDeviceConfiguration(attachment: diskAttachment)]

        let network = VZVirtioNetworkDeviceConfiguration()
        network.attachment = VZNATNetworkDeviceAttachment()
        config.networkDevices = [network]

        config.pointingDevices = [
            VZUSBScreenCoordinatePointingDeviceConfiguration(),
            VZMacTrackpadConfiguration()
        ]
        config.keyboards = [VZUSBKeyboardConfiguration()]
        config.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]
        config.socketDevices = [VZVirtioSocketDeviceConfiguration()]

        let fsConfig = VZVirtioFileSystemDeviceConfiguration(tag: VZVirtioFileSystemDeviceConfiguration.macOSGuestAutomountTag)
        var directories: [String: VZSharedDirectory] = [
            "shermanst-shared": VZSharedDirectory(url: sharedDirectoryURL, readOnly: false)
        ]
        if let projectSharedDirectoryURL {
            directories["shermanst-project-shared"] = VZSharedDirectory(url: projectSharedDirectoryURL, readOnly: false)
        }
        fsConfig.share = VZMultipleDirectoryShare(directories: directories)
        config.directorySharingDevices = [fsConfig]

        return config
    }

    static func createSparseDiskImage(at url: URL, bytes: UInt64) throws {
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
        let fd = Darwin.open(url.path, O_RDWR | O_CREAT | O_TRUNC, 0o600)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "Unable to create VM disk image."])
        }
        defer { Darwin.close(fd) }
        guard Darwin.ftruncate(fd, off_t(bytes)) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "Unable to size VM disk image."])
        }
    }

    func effectiveProfile(satisfying requirements: VZMacOSConfigurationRequirements) -> AgentVMHardwareProfile {
        var profile = policyStore.vmHardwareProfile
        profile.cpuCount = max(profile.cpuCount, Int(requirements.minimumSupportedCPUCount))
        let minRAMGB = Int(ceil(Double(requirements.minimumSupportedMemorySize) / 1_073_741_824.0))
        profile.memorySizeGB = max(profile.memorySizeGB, minRAMGB)
        let hostCPU = max(2, ProcessInfo.processInfo.activeProcessorCount)
        let hostRAMGB = max(2, Int(ProcessInfo.processInfo.physicalMemory / 1_073_741_824))
        return profile.clamped(for: .macOS, hostMaxCPU: hostCPU, hostMaxMemoryGB: hostRAMGB)
    }

    func configureVsockListener(on vm: VZVirtualMachine) {
        let listener = VZVirtioSocketListener()
        listener.delegate = self
        self.socketListener = listener
        for device in vm.socketDevices {
            if let virtioSocket = device as? VZVirtioSocketDevice {
                virtioSocket.setSocketListener(listener, forPort: AgentVMVsockFrameCodec.defaultPort)
            }
        }
    }

    func teardownRunningVMState() {
        broker.disconnect(reason: "Agent VM stopped.")
        closeSerialConsolePipes()
        if let vm = virtualMachineForDisplay {
            for device in vm.socketDevices {
                if let virtioSocket = device as? VZVirtioSocketDevice {
                    virtioSocket.removeSocketListener(forPort: AgentVMVsockFrameCodec.defaultPort)
                }
            }
        }
        socketListener = nil
        virtualMachineForDisplay = nil
        runningVMID = nil
        guestAgentConnected = false
        guestAccessibilityGranted = false
        guestScreenRecordingGranted = false
        isDirectControlKeyboardFocused = false
        refreshInstallationStatus()
    }

    // MARK: - Async Obj-C Wrappers

    private struct RestoreImageBox: @unchecked Sendable {
        let image: VZMacOSRestoreImage
    }

    func fetchLatestRestoreImage() async throws -> VZMacOSRestoreImage {
        let boxed: RestoreImageBox = try await withCheckedThrowingContinuation { continuation in
            VZMacOSRestoreImage.fetchLatestSupported { result in
                switch result {
                case .success(let img):
                    continuation.resume(returning: RestoreImageBox(image: img))
                case .failure(let error):
                    continuation.resume(throwing: error)
                }
            }
        }
        return boxed.image
    }

    func loadRestoreImage(at url: URL) async throws -> VZMacOSRestoreImage {
        let boxed: RestoreImageBox = try await withCheckedThrowingContinuation { continuation in
            VZMacOSRestoreImage.load(from: url) { result in
                switch result {
                case .success(let img):
                    continuation.resume(returning: RestoreImageBox(image: img))
                case .failure(let error):
                    continuation.resume(throwing: error)
                }
            }
        }
        return boxed.image
    }

    func downloadRestoreImage(
        from remoteURL: URL,
        to localURL: URL,
        expectedBytesFallback: Int64? = nil
    ) async throws {
        downloadProgressMetrics = AgentVMDownloadProgressMetrics(
            bytesReceived: 0,
            totalBytesExpected: expectedBytesFallback,
            bytesPerSecond: 0
        )
        let downloader = AgentVMStreamingDownloader(
            destinationURL: localURL,
            expectedBytesFallback: expectedBytesFallback
        ) { [weak self] metrics in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.downloadProgressMetrics = metrics
                self.progressFraction = metrics.fractionCompleted
            }
        }
        activeDownloader = downloader
        defer {
            activeDownloader = nil
            downloadProgressMetrics = nil
        }
        try await downloader.start(from: remoteURL)
    }

    func installMacOS(vm: VZVirtualMachine, restoreImageURL: URL) async throws {
        let installer = VZMacOSInstaller(virtualMachine: vm, restoringFromImageAt: restoreImageURL)
        installerObservation = installer.progress.observe(\.fractionCompleted, options: [.new]) { [weak self] progress, _ in
            Task { @MainActor [weak self] in
                self?.progressFraction = progress.fractionCompleted
            }
        }
        defer {
            installerObservation?.invalidate()
            installerObservation = nil
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            installer.install { result in
                continuation.resume(with: result)
            }
        }
    }

    func startVirtualMachine(_ vm: VZVirtualMachine) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            vm.start { result in
                continuation.resume(with: result)
            }
        }
    }

    private func pauseVirtualMachine(_ vm: VZVirtualMachine) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            vm.pause { result in
                continuation.resume(with: result)
            }
        }
    }

    private func resumeVirtualMachine(_ vm: VZVirtualMachine) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            vm.resume { result in
                continuation.resume(with: result)
            }
        }
    }

    private func forceStopVirtualMachine(_ vm: VZVirtualMachine) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            vm.stop { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: ())
                }
            }
        }
    }
}

extension AgentVMManager: VZVirtioSocketListenerDelegate {
    nonisolated func listener(
        _ listener: VZVirtioSocketListener,
        shouldAcceptNewConnection connection: VZVirtioSocketConnection,
        from socketDevice: VZVirtioSocketDevice
    ) -> Bool {
        broker.acceptConnection(connection)
        return true
    }
}

extension AgentVMManager: VZVirtualMachineDelegate {
    nonisolated func guestDidStop(_ virtualMachine: VZVirtualMachine) {
        Task { @MainActor [weak self] in
            self?.teardownRunningVMState()
        }
    }

    nonisolated func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: Error) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.lastErrorMessage = error.localizedDescription
            self.teardownRunningVMState()
            self.vmState = .error
            self.statusDetail = "Agent VM stopped with error: \(error.localizedDescription)"
        }
    }
}

/// Interactive host display view embedding Apple's `VZVirtualMachineView` inside a
/// focus-aware container so clicks, right-clicks, drags, scroll, typing, and hotkeys
/// stay routed cleanly to the VM without parent monitors stripping first responder.
final class AgentVMDisplayContainerNSView: NSView {
    let vzView = VZVirtualMachineView()
    var onFocusChanged: ((Bool) -> Void)?
    nonisolated(unsafe) private var clickMonitorToken: Any?
    private var isCurrentlyFocused: Bool = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        vzView.translatesAutoresizingMaskIntoConstraints = false
        vzView.automaticallyReconfiguresDisplay = true
        addSubview(vzView)
        NSLayoutConstraint.activate([
            vzView.leadingAnchor.constraint(equalTo: leadingAnchor),
            vzView.trailingAnchor.constraint(equalTo: trailingAnchor),
            vzView.topAnchor.constraint(equalTo: topAnchor),
            vzView.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        if let token = clickMonitorToken {
            NSEvent.removeMonitor(token)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        installClickMonitorIfNeeded()
        syncResponderFocus()
    }

    private func installClickMonitorIfNeeded() {
        if let token = clickMonitorToken {
            NSEvent.removeMonitor(token)
            clickMonitorToken = nil
        }
        guard window != nil else { return }
        clickMonitorToken = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] event in
            guard let self, let win = self.window, event.window === win else {
                return event
            }
            let pt = self.convert(event.locationInWindow, from: nil)
            let inside = self.bounds.contains(pt)
            if inside {
                if !self.isCurrentlyFocused {
                    self.isCurrentlyFocused = true
                    let cb = self.onFocusChanged
                    DispatchQueue.main.async { cb?(true) }
                }
                // Ensure VZVirtualMachineView acquires keyboard focus even on right-click or first click.
                if (win.firstResponder as? NSView)?.isDescendant(of: self.vzView) != true {
                    win.makeFirstResponder(self.vzView)
                }
            } else if self.isCurrentlyFocused {
                self.isCurrentlyFocused = false
                let cb = self.onFocusChanged
                DispatchQueue.main.async { cb?(false) }
            }
            return event
        }
    }

    func syncResponderFocus() {
        guard let win = window else { return }
        let responderView = win.firstResponder as? NSView
        let nowFocused = responderView?.isDescendant(of: self) == true
        if nowFocused != isCurrentlyFocused {
            isCurrentlyFocused = nowFocused
            let cb = onFocusChanged
            DispatchQueue.main.async { cb?(nowFocused) }
        }
    }
}

struct AgentVMDisplayView: NSViewRepresentable {
    let virtualMachine: VZVirtualMachine?
    let capturesSystemKeys: Bool
    var onFocusChanged: ((Bool) -> Void)? = nil

    func makeNSView(context: Context) -> AgentVMDisplayContainerNSView {
        let container = AgentVMDisplayContainerNSView()
        container.vzView.automaticallyReconfiguresDisplay = true
        container.vzView.capturesSystemKeys = capturesSystemKeys
        container.vzView.virtualMachine = virtualMachine
        container.onFocusChanged = onFocusChanged
        return container
    }

    func updateNSView(_ nsView: AgentVMDisplayContainerNSView, context: Context) {
        if nsView.vzView.virtualMachine !== virtualMachine {
            nsView.vzView.virtualMachine = virtualMachine
        }
        if nsView.vzView.capturesSystemKeys != capturesSystemKeys {
            nsView.vzView.capturesSystemKeys = capturesSystemKeys
        }
        nsView.vzView.automaticallyReconfiguresDisplay = true
        nsView.onFocusChanged = onFocusChanged
    }
}

/// Interactive Agent VM viewport surface with focus-border feedback and guest-agent fallback overlay.
struct AgentVMLiveViewportCard: View {
    @ObservedObject var agentVMManager: AgentVMManager
    let isHumanTakeoverActive: Bool

    var body: some View {
        ZStack {
            Color.black

            if let vm = agentVMManager.virtualMachineForDisplay,
               agentVMManager.vmState == .running || agentVMManager.vmState == .paused {
                let effectiveCaptureKeys = agentVMManager.captureSystemKeysInView
                    || agentVMManager.isDirectControlKeyboardFocused
                    || isHumanTakeoverActive
                AgentVMDisplayView(
                    virtualMachine: vm,
                    capturesSystemKeys: effectiveCaptureKeys,
                    onFocusChanged: { focused in
                        agentVMManager.isDirectControlKeyboardFocused = focused
                    }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay {
                    if agentVMManager.isDirectControlKeyboardFocused {
                        Rectangle()
                            .stroke(ObsidianPalette.emerald.opacity(0.65), lineWidth: 1.5)
                            .allowsHitTesting(false)
                    }
                }
                .overlay(alignment: .bottomLeading) {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(agentVMManager.isDirectControlKeyboardFocused ? ObsidianPalette.emerald : ObsidianPalette.cyan)
                            .frame(width: 6, height: 6)
                        Text(agentVMManager.isDirectControlKeyboardFocused ? "VM KEYS" : "VM CONTROL")
                            .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(agentVMManager.isDirectControlKeyboardFocused ? ObsidianPalette.emerald : ObsidianPalette.cyan)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(ObsidianPalette.canvas.opacity(0.84), in: Capsule())
                    .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
                    .padding(8)
                    .allowsHitTesting(false)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
#endif
