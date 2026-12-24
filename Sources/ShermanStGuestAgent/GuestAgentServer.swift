import AppKit
import ApplicationServices
import CoreGraphics
import CoreMedia
import CoreVideo
import CryptoKit
import Darwin
import Foundation
import IOKit.pwr_mgt
import ScreenCaptureKit
import ShermanStCore
import VideoToolbox

final class GuestVsockChannel: @unchecked Sendable {
    private let readFD: Int32
    private let writeFD: Int32
    private let writeLock = NSLock()
    private let stateLock = NSLock()
    private var useV2Framing: Bool

    init(fd: Int32, defaultV2: Bool = false) {
        self.readFD = fd
        self.writeFD = fd
        self.useV2Framing = defaultV2
    }

    init(readFD: Int32, writeFD: Int32, defaultV2: Bool = true) {
        self.readFD = readFD
        self.writeFD = writeFD
        self.useV2Framing = defaultV2
    }

    func readFrame() -> Result<AgentVMFrame, AgentVMVsockFrameError> {
        switch readExact(count: AgentVMVsockFrameCodec.headerByteCount) {
        case .failure(let error):
            return .failure(error)
        case .success(let header):
            switch AgentVMVsockFrameCodec.v2BodyLength(fromHeader: header) {
            case .failure(let error):
                return .failure(error)
            case .success(let length):
                switch readExact(count: length) {
                case .failure(let error):
                    return .failure(error)
                case .success(let body):
                    if body.first != 0x7B {
                        stateLock.lock()
                        useV2Framing = true
                        stateLock.unlock()
                    }
                    return AgentVMVsockFrameCodec.decodeV2Frame(fromBody: body, legacyDefaultKind: .rpcRequest)
                }
            }
        }
    }

    func sendResponse(_ response: AgentVMVsockResponse, streamID: UInt32 = 0) -> Bool {
        stateLock.lock()
        let v2 = useV2Framing
        stateLock.unlock()
        if v2 {
            let kind: AgentVMFrameKind = (response.kind == .stdoutChunk || response.kind == .stderrChunk)
                ? .rpcEvent
                : .rpcResponse
            guard case .success(let frame) = AgentVMVsockFrameCodec.encodeV2JSON(response, kind: kind, streamID: streamID) else {
                return false
            }
            return writeAll(frame)
        } else {
            guard case .success(let frame) = AgentVMVsockFrameCodec.encodeFrame(response) else {
                return false
            }
            return writeAll(frame)
        }
    }

    func sendV2Frame(_ frame: AgentVMFrame) -> Bool {
        guard case .success(let encoded) = AgentVMVsockFrameCodec.encodeV2Frame(frame) else {
            return false
        }
        return writeAll(encoded)
    }

    func sendV2JSON<T: Encodable>(_ value: T, kind: AgentVMFrameKind, streamID: UInt32 = 0) -> Bool {
        guard case .success(let encoded) = AgentVMVsockFrameCodec.encodeV2JSON(value, kind: kind, streamID: streamID) else {
            return false
        }
        return writeAll(encoded)
    }

    private func readExact(count: Int) -> Result<Data, AgentVMVsockFrameError> {
        var buffer = Data(count: count)
        var offset = 0
        while offset < count {
            let bytesRead: Int = buffer.withUnsafeMutableBytes { rawBuffer in
                guard let base = rawBuffer.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                    return -1
                }
                return Darwin.read(readFD, base.advanced(by: offset), count - offset)
            }
            if bytesRead == 0 {
                return .failure(.truncatedHeader)
            }
            if bytesRead < 0 {
                if errno == EINTR { continue }
                return .failure(.truncatedPayload)
            }
            offset += bytesRead
        }
        return .success(buffer)
    }

    private func writeAll(_ data: Data) -> Bool {
        writeLock.lock()
        defer { writeLock.unlock() }
        var offset = 0
        let total = data.count
        while offset < total {
            let written: Int = data.withUnsafeBytes { rawBuffer in
                guard let base = rawBuffer.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                    return -1
                }
                return Darwin.write(writeFD, base.advanced(by: offset), total - offset)
            }
            if written < 0 {
                if errno == EINTR { continue }
                return false
            }
            if written == 0 {
                return false
            }
            offset += written
        }
        return true
    }
}

final class GuestAgentSessionState: @unchecked Sendable {
    let pinnedFS: GuestPinnedRootFS
    private let lock = NSLock()
    private var currentWorkingDirectory: String
    private var activeProcesses: [String: Process] = [:]
    private var canceledOperations: Set<String> = []

    init(pinnedFS: GuestPinnedRootFS) {
        self.pinnedFS = pinnedFS
        self.currentWorkingDirectory = pinnedFS.rootPath
    }

    func cwd() -> String {
        lock.lock(); defer { lock.unlock() }
        return currentWorkingDirectory
    }

    func updateCWD(_ path: String) {
        lock.lock()
        currentWorkingDirectory = path
        lock.unlock()
    }

    func registerProcess(_ process: Process, for operationID: String) {
        lock.lock()
        activeProcesses[operationID] = process
        lock.unlock()
    }

    func unregisterProcess(for operationID: String) -> Bool {
        lock.lock()
        activeProcesses.removeValue(forKey: operationID)
        let wasCanceled = canceledOperations.remove(operationID) != nil
        lock.unlock()
        return wasCanceled
    }

    func cancelProcess(operationID: String) {
        lock.lock()
        canceledOperations.insert(operationID)
        let proc = activeProcesses[operationID]
        lock.unlock()
        guard let proc, proc.isRunning else { return }
        let pid = proc.processIdentifier
        if pid > 0 {
            _ = Darwin.kill(-pid, SIGINT)
            proc.terminate()
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.35) {
                if proc.isRunning {
                    _ = Darwin.kill(-pid, SIGKILL)
                    _ = Darwin.kill(pid, SIGKILL)
                }
            }
        } else {
            proc.terminate()
        }
    }
}

enum GuestAgentRuntime {
    static func serve(
        fd: Int32,
        pinnedRootURL: URL = FileManager.default.homeDirectoryForCurrentUser,
        emitHelloOnConnect: Bool = false
    ) async {
        let channel = GuestVsockChannel(fd: fd, defaultV2: emitHelloOnConnect)
        await serve(channel: channel, pinnedRootURL: pinnedRootURL, emitHelloOnConnect: emitHelloOnConnect)
    }

    static func serveStdio(pinnedRootURL: URL) async {
        let channel = GuestVsockChannel(readFD: STDIN_FILENO, writeFD: STDOUT_FILENO, defaultV2: true)
        await serve(channel: channel, pinnedRootURL: pinnedRootURL, emitHelloOnConnect: true)
    }

    static func serve(
        channel: GuestVsockChannel,
        pinnedRootURL: URL,
        emitHelloOnConnect: Bool
    ) async {
        defer { MacVideoStreamController.shared.stop() }
        guard let pinnedFS = try? GuestPinnedRootFS(rootURL: pinnedRootURL) else {
            fputs("ShermanStGuestAgent failed to open pinned root at \(pinnedRootURL.path)\n", stderr)
            return
        }
        let session = GuestAgentSessionState(pinnedFS: pinnedFS)
        if emitHelloOnConnect {
            let helloMeta = await buildHelloMetadata(session: session)
            let helloEvent: [String: AgentVMJSONValue] = [
                "kind": .string("hello"),
                "ok": .bool(true),
                "metadata": .object(helloMeta)
            ]
            _ = channel.sendV2JSON(helloEvent, kind: .rpcEvent, streamID: 0)
        }

        while true {
            let readResult = channel.readFrame()
            switch readResult {
            case .failure:
                return
            case .success(let frame):
                switch frame.kind {
                case .rpcCancel:
                    if case .success(let cancelPayload) = AgentVMVsockFrameCodec.decodePayload(AgentVMCancelPayload.self, from: frame.payload) {
                        session.cancelProcess(operationID: cancelPayload.operationID)
                    }
                case .fileChunk:
                    if let ack = pinnedFS.receiveUploadChunk(streamID: frame.streamID, chunk: frame.payload) {
                        _ = channel.sendV2JSON(ack, kind: .fileAck, streamID: frame.streamID)
                    }
                case .rpcRequest:
                    guard case .success(let request) = AgentVMVsockFrameCodec.decodePayload(AgentVMVsockRequest.self, from: frame.payload) else {
                        continue
                    }
                    let capturedStreamID = frame.streamID
                    Task {
                        let response = await handle(request: request, streamID: capturedStreamID, session: session, channel: channel)
                        _ = channel.sendResponse(response, streamID: capturedStreamID)
                    }
                case .rpcResponse, .rpcEvent, .fileAck, .videoFrame:
                    continue
                }
            }
        }
    }

    private static func jsonText(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .prettyPrinted]),
              let str = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return str
    }

    static func buildHelloMetadata(session: GuestAgentSessionState) async -> [String: AgentVMJSONValue] {
        let displays = activeDisplayBounds()
        let primaryDisplay = displays.first
        let bounds = primaryDisplay?.bounds ?? .zero
        let isAsleep = primaryDisplay.map { CGDisplayIsAsleep($0.id) != 0 } ?? true
        let axTrusted = AXIsProcessTrusted()
        let screenOK = CGPreflightScreenCaptureAccess()
        var hasDisplay = bounds.width > 0 && bounds.height > 0 && !isAsleep
        if hasDisplay && screenOK {
            if let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) {
                hasDisplay = !content.displays.isEmpty
            }
        }
        let screenReady = hasDisplay && screenOK
        let backend = "macos_sck"
        let displayState = screenReady ? "active" : "locked_or_blanked"
        let displayDetail: String
        if screenReady && axTrusted {
            displayDetail = "macOS interactive desktop active via ScreenCaptureKit + CGEvent."
        } else if screenReady {
            displayDetail = "macOS live screen active. Grant Accessibility to sshd-keygen-wrapper in System Settings → Privacy & Security → Accessibility on the remote Mac to enable remote clicks & typing."
        } else if !screenOK {
            displayDetail = "Grant Screen Recording (and Accessibility for remote input) to sshd-keygen-wrapper in System Settings → Privacy & Security on the remote Mac, then click Reconnect."
        } else {
            displayDetail = "Remote Mac display is asleep or in Dark Wake (or lid closed). Click Wake & Activate Display to wake it."
        }

        return [
            "status": .string("ready"),
            "protocol_version": .int(2),
            "platform": .string("macos"),
            "os": .string("macOS \(ProcessInfo.processInfo.operatingSystemVersionString)"),
            "arch": .string(currentArchitecture()),
            "hostname": .string(Host.current().localizedName ?? ProcessInfo.processInfo.hostName),
            "mac_address": .string(currentPrimaryMACAddress()),
            "pinned_root_realpath": .string(session.pinnedFS.rootPath),
            "cwd": .string(session.cwd()),
            "has_display": .bool(hasDisplay),
            "display_backend": .string(backend),
            "display_state": .string(displayState),
            "display_state_detail": .string(displayDetail),
            "active_desktop_mode": .string("existing"),
            "virtual_desktop_available": .bool(false),
            "accessibility_granted": .bool(axTrusted),
            "screen_recording_granted": .bool(screenOK),
            "logical_width": .int(Int(bounds.width)),
            "logical_height": .int(Int(bounds.height)),
            "guest_pid": .int(Int(ProcessInfo.processInfo.processIdentifier)),
            "os_version": .string(ProcessInfo.processInfo.operatingSystemVersionString),
            "capabilities": .object(
                GuestCapabilities(
                    terminal: true,
                    files: true,
                    screen: screenReady,
                    gui: axTrusted,
                    appOpen: true,
                    clipboard: true
                ).asVMJSONObject()
            )
        ]
    }

    static func handle(
        request: AgentVMVsockRequest,
        streamID: UInt32 = 0,
        session: GuestAgentSessionState,
        channel: GuestVsockChannel
    ) async -> AgentVMVsockResponse {
        switch request.method {
        case "ping", "status", "hello":
            let meta = await buildHelloMetadata(session: session)
            return AgentVMVsockResponse(id: request.id, kind: .result, ok: true, text: "ready", metadata: meta)

        case "telemetry.snapshot":
            let attrs = (try? FileManager.default.attributesOfFileSystem(forPath: session.pinnedFS.rootPath)) ?? [:]
            let diskTotal = (attrs[.systemSize] as? NSNumber)?.intValue ?? 0
            let diskFree = (attrs[.systemFreeSize] as? NSNumber)?.intValue ?? 0
            var meta = await buildHelloMetadata(session: session)
            meta["cpu_count"] = .int(ProcessInfo.processInfo.activeProcessorCount)
            meta["load_1m"] = .double(currentLoad1m())
            meta["mem_total_bytes"] = .int(Int(ProcessInfo.processInfo.physicalMemory))
            meta["mem_used_bytes"] = .int(currentMemoryUsedBytes())
            meta["disk_total_bytes"] = .int(diskTotal)
            meta["disk_free_bytes"] = .int(diskFree)
            meta["uptime_seconds"] = .double(ProcessInfo.processInfo.systemUptime)
            return AgentVMVsockResponse(id: request.id, kind: .result, ok: true, text: "telemetry", metadata: meta)

        case "file.list":
            let relPath = request.arguments["path"]?.stringValue ?? "."
            do {
                let meta = try session.pinnedFS.listDirectory(relPath)
                return AgentVMVsockResponse(id: request.id, kind: .result, ok: true, text: "listed", metadata: meta)
            } catch {
                return AgentVMVsockResponse(id: request.id, kind: .error, ok: false, errorMessage: error.localizedDescription)
            }

        case "file.read":
            guard let relPath = request.arguments["path"]?.stringValue else {
                return AgentVMVsockResponse(id: request.id, kind: .error, ok: false, errorMessage: "file.read requires path.")
            }
            if request.arguments["offset"] != nil || request.arguments["length"] != nil {
                let offset = Int64(max(0, request.arguments["offset"]?.intValue ?? 0))
                let length = min(max(1, request.arguments["length"]?.intValue ?? Wave2FileConstants.defaultChunkReadBytes), Wave2FileConstants.maxChunkReadBytes)
                do {
                    let chunk = try ProjectWorkspaceStore().readFileChunk(rootURL: session.pinnedFS.rootURL, relativePath: relPath, offset: offset, length: length)
                    let b64 = chunk.data.base64EncodedString()
                    let meta: [String: AgentVMJSONValue] = [
                        "path": .string(relPath),
                        "size_bytes": .int(chunk.data.count),
                        "total_size": .int(Int(clamping: chunk.totalSize)),
                        "offset": .int(Int(clamping: chunk.offset)),
                        "eof": .bool(chunk.eof),
                        "content_base64": .string(b64)
                    ]
                    return AgentVMVsockResponse(id: request.id, kind: .result, ok: true, text: b64, metadata: meta)
                } catch {
                    return AgentVMVsockResponse(id: request.id, kind: .error, ok: false, errorMessage: error.localizedDescription)
                }
            }
            do {
                let res = try session.pinnedFS.readFile(relPath)
                return AgentVMVsockResponse(id: request.id, kind: .result, ok: true, text: res.base64, metadata: res.metadata)
            } catch {
                return AgentVMVsockResponse(id: request.id, kind: .error, ok: false, errorMessage: error.localizedDescription)
            }

        case "file.write":
            guard let relPath = request.arguments["path"]?.stringValue else {
                return AgentVMVsockResponse(id: request.id, kind: .error, ok: false, errorMessage: "file.write requires path and content.")
            }
            if request.arguments["content_base64"] != nil || request.arguments["mode"] != nil {
                let bytes: Data
                if let b64 = request.arguments["content_base64"]?.stringValue {
                    guard let decoded = Data(base64Encoded: b64) else {
                        return AgentVMVsockResponse(id: request.id, kind: .error, ok: false, errorMessage: "Invalid base64 payload.")
                    }
                    bytes = decoded
                } else if let txt = request.arguments["content"]?.stringValue {
                    bytes = Data(txt.utf8)
                } else {
                    return AgentVMVsockResponse(id: request.id, kind: .error, ok: false, errorMessage: "file.write requires content.")
                }
                let modeRaw = request.arguments["mode"]?.stringValue ?? "overwrite"
                let mode = FileWriteMode(rawValue: modeRaw) ?? .overwrite
                do {
                    let wr = try ProjectWorkspaceStore().writeFileWithMode(rootURL: session.pinnedFS.rootURL, relativePath: relPath, data: bytes, mode: mode, ensureDirectories: true)
                    let meta: [String: AgentVMJSONValue] = [
                        "path": .string(relPath),
                        "bytes_written": .int(wr.bytesWritten),
                        "total_size": .int(Int(clamping: wr.totalSize)),
                        "sha256": .string(wr.sha256)
                    ]
                    return AgentVMVsockResponse(id: request.id, kind: .result, ok: true, text: "written", metadata: meta)
                } catch ProjectWorkspaceFSError.targetAlreadyExists {
                    return AgentVMVsockResponse(id: request.id, kind: .error, ok: false, errorMessage: "TARGET_ALREADY_EXISTS: '\(relPath)' already exists.")
                } catch {
                    return AgentVMVsockResponse(id: request.id, kind: .error, ok: false, errorMessage: error.localizedDescription)
                }
            }
            guard let content = request.arguments["content"]?.stringValue else {
                return AgentVMVsockResponse(id: request.id, kind: .error, ok: false, errorMessage: "file.write requires path and content.")
            }
            do {
                let meta = try session.pinnedFS.writeFileAtomic(relPath, data: Data(content.utf8))
                return AgentVMVsockResponse(id: request.id, kind: .result, ok: true, text: "written", metadata: meta)
            } catch {
                return AgentVMVsockResponse(id: request.id, kind: .error, ok: false, errorMessage: error.localizedDescription)
            }

        case "file.stat":
            let relPath = request.arguments["path"]?.stringValue ?? "."
            let includeSHA = request.arguments["include_sha256"]?.boolValue ?? false
            do {
                let st = try ProjectWorkspaceStore().statEntry(rootURL: session.pinnedFS.rootURL, relativePath: relPath, includeSHA256: includeSHA)
                var obj: [String: Any] = [
                    "status": "ok",
                    "path": relPath,
                    "exists": st.exists,
                    "kind": st.kind,
                    "size_bytes": st.sizeBytes,
                    "is_read_only_root": false
                ]
                if let mod = st.modifiedAt { obj["modified_at"] = ISO8601DateFormatter().string(from: mod) }
                if let oct = st.permissionsOctal { obj["permissions_octal"] = oct }
                if let sha = st.sha256 { obj["sha256"] = sha }
                let json = Self.jsonText(obj)
                return AgentVMVsockResponse(id: request.id, kind: .result, ok: true, text: json, metadata: nil)
            } catch {
                return AgentVMVsockResponse(id: request.id, kind: .error, ok: false, errorMessage: error.localizedDescription)
            }

        case "file.mkdir":
            guard let relPath = request.arguments["path"]?.stringValue else {
                return AgentVMVsockResponse(id: request.id, kind: .error, ok: false, errorMessage: "file.mkdir requires path.")
            }
            let recursive = request.arguments["recursive"]?.boolValue ?? true
            do {
                try ProjectWorkspaceStore().makeDirectory(rootURL: session.pinnedFS.rootURL, relativePath: relPath, recursive: recursive)
                return AgentVMVsockResponse(id: request.id, kind: .result, ok: true, text: Self.jsonText(["status": "ok", "path": relPath, "recursive": recursive]), metadata: nil)
            } catch {
                return AgentVMVsockResponse(id: request.id, kind: .error, ok: false, errorMessage: error.localizedDescription)
            }

        case "file.copy":
            guard let src = request.arguments["source_path"]?.stringValue,
                  let dst = request.arguments["destination_path"]?.stringValue else {
                return AgentVMVsockResponse(id: request.id, kind: .error, ok: false, errorMessage: "file.copy requires source_path and destination_path.")
            }
            let overwrite = request.arguments["overwrite"]?.boolValue ?? false
            do {
                let store = ProjectWorkspaceStore()
                let data = try store.readFile(rootURL: session.pinnedFS.rootURL, relativePath: src, maxBytes: Wave2FileConstants.maxSingleWriteBytes)
                let wr = try store.writeFileWithMode(rootURL: session.pinnedFS.rootURL, relativePath: dst, data: data, mode: overwrite ? .overwrite : .createExclusive, ensureDirectories: true)
                let json = Self.jsonText(["status": "ok", "source_path": src, "destination_path": dst, "bytes_copied": wr.bytesWritten, "sha256": wr.sha256])
                return AgentVMVsockResponse(id: request.id, kind: .result, ok: true, text: json, metadata: nil)
            } catch ProjectWorkspaceFSError.targetAlreadyExists {
                return AgentVMVsockResponse(id: request.id, kind: .error, ok: false, errorMessage: "TARGET_ALREADY_EXISTS: Destination already exists.")
            } catch {
                return AgentVMVsockResponse(id: request.id, kind: .error, ok: false, errorMessage: error.localizedDescription)
            }

        case "file.rename":
            guard let src = request.arguments["source_path"]?.stringValue,
                  let dst = request.arguments["destination_path"]?.stringValue else {
                return AgentVMVsockResponse(id: request.id, kind: .error, ok: false, errorMessage: "file.rename requires source_path and destination_path.")
            }
            let overwrite = request.arguments["overwrite"]?.boolValue ?? false
            do {
                try ProjectWorkspaceStore().renameOrMoveEntry(rootURL: session.pinnedFS.rootURL, sourceRelativePath: src, destinationRelativePath: dst, overwrite: overwrite)
                return AgentVMVsockResponse(id: request.id, kind: .result, ok: true, text: Self.jsonText(["status": "ok", "source_path": src, "destination_path": dst]), metadata: nil)
            } catch ProjectWorkspaceFSError.targetAlreadyExists {
                return AgentVMVsockResponse(id: request.id, kind: .error, ok: false, errorMessage: "TARGET_ALREADY_EXISTS: Destination already exists.")
            } catch {
                return AgentVMVsockResponse(id: request.id, kind: .error, ok: false, errorMessage: error.localizedDescription)
            }

        case "file.edit":
            guard let relPath = request.arguments["path"]?.stringValue else {
                return AgentVMVsockResponse(id: request.id, kind: .error, ok: false, errorMessage: "file.edit requires path.")
            }
            let expectedSHA = request.arguments["expected_sha256"]?.stringValue
            let mode: FileEditMode
            if let oldText = request.arguments["old_text"]?.stringValue,
               let newText = request.arguments["new_text"]?.stringValue {
                mode = .exactMatch(oldText: oldText, newText: newText, replaceAll: request.arguments["replace_all"]?.boolValue ?? false)
            } else if let sLine = request.arguments["start_line"]?.intValue,
                      let eLine = request.arguments["end_line"]?.intValue,
                      let rep = request.arguments["replacement"]?.stringValue {
                mode = .lineRange(startLine: sLine, endLine: eLine, replacement: rep)
            } else {
                return AgentVMVsockResponse(id: request.id, kind: .error, ok: false, errorMessage: "Invalid file.edit arguments.")
            }
            do {
                let outcome = try ProjectWorkspaceStore().editFileAtomic(rootURL: session.pinnedFS.rootURL, relativePath: relPath, expectedSHA256: expectedSHA, mode: mode)
                let json = Self.jsonText([
                    "status": "ok", "path": relPath, "replacements": outcome.replacements,
                    "lines_before": outcome.linesBefore, "lines_after": outcome.linesAfter,
                    "sha256": outcome.sha256After, "diff_preview": outcome.diffPreview
                ])
                return AgentVMVsockResponse(id: request.id, kind: .result, ok: true, text: json, metadata: nil)
            } catch ProjectWorkspaceFSError.editFailed(let err) {
                return AgentVMVsockResponse(id: request.id, kind: .error, ok: false, errorMessage: err.message)
            } catch {
                return AgentVMVsockResponse(id: request.id, kind: .error, ok: false, errorMessage: error.localizedDescription)
            }

        case "file.search":
            let relPath = request.arguments["path"]?.stringValue ?? "."
            let pattern = request.arguments["pattern"]?.stringValue ?? "*"
            let maxResults = min(max(1, request.arguments["max_results"]?.intValue ?? 100), 500)
            let maxDepth = min(max(1, request.arguments["max_depth"]?.intValue ?? 8), 16)
            do {
                let res = try ProjectWorkspaceStore().searchEntries(rootURL: session.pinnedFS.rootURL, relativePath: relPath, pattern: pattern, maxResults: maxResults, maxDepth: maxDepth)
                let matches = res.matches.map { ["path": $0.path, "kind": $0.kind, "size_bytes": $0.sizeBytes] as [String: Any] }
                let json = Self.jsonText(["status": "ok", "pattern": pattern, "match_count": matches.count, "matches": matches, "truncated": res.truncated])
                return AgentVMVsockResponse(id: request.id, kind: .result, ok: true, text: json, metadata: nil)
            } catch {
                return AgentVMVsockResponse(id: request.id, kind: .error, ok: false, errorMessage: error.localizedDescription)
            }

        case "file.grep":
            guard let query = request.arguments["query"]?.stringValue else {
                return AgentVMVsockResponse(id: request.id, kind: .error, ok: false, errorMessage: "file.grep requires query.")
            }
            let relPath = request.arguments["path"]?.stringValue ?? "."
            let isRegex = request.arguments["is_regex"]?.boolValue ?? false
            let caseInsensitive = request.arguments["case_insensitive"]?.boolValue ?? true
            let filePattern = request.arguments["file_pattern"]?.stringValue
            let maxMatches = min(max(1, request.arguments["max_matches"]?.intValue ?? 100), 500)
            do {
                let res = try ProjectWorkspaceStore().grepEntries(rootURL: session.pinnedFS.rootURL, relativePath: relPath, query: query, isRegex: isRegex, caseInsensitive: caseInsensitive, filePattern: filePattern, maxMatches: maxMatches)
                let matches = res.matches.map { ["path": $0.path, "line_number": $0.lineNumber, "line_preview": $0.linePreview] as [String: Any] }
                let json = Self.jsonText(["status": "ok", "match_count": matches.count, "matches": matches, "skipped_sensitive_files": res.skippedSensitiveFiles, "truncated": res.truncated])
                return AgentVMVsockResponse(id: request.id, kind: .result, ok: true, text: json, metadata: nil)
            } catch {
                return AgentVMVsockResponse(id: request.id, kind: .error, ok: false, errorMessage: error.localizedDescription)
            }

        case "bridge.extract_archive":
            guard let archiveRel = request.arguments["archive_path"]?.stringValue,
                  let targetRel = request.arguments["target_path"]?.stringValue,
                  let _ = try? GuestPinnedRootFS.validateRelativeComponents(archiveRel, allowRootDot: false),
                  let targetComps = try? GuestPinnedRootFS.validateRelativeComponents(targetRel, allowRootDot: true) else {
                return AgentVMVsockResponse(id: request.id, kind: .error, ok: false, errorMessage: "Invalid bridge.extract_archive paths.")
            }
            do {
                let store = ProjectWorkspaceStore()
                let archiveData = try store.readFile(rootURL: session.pinnedFS.rootURL, relativePath: archiveRel, maxBytes: Wave2FileConstants.maxBridgeSyncMaxBytes)
                let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("guest-extract-\(request.id.prefix(10))", isDirectory: true)
                try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
                defer { try? FileManager.default.removeItem(at: tmpDir) }
                let tmpTar = tmpDir.appendingPathComponent("in.tar.gz")
                try archiveData.write(to: tmpTar)
                let unpack = tmpDir.appendingPathComponent("out", isDirectory: true)
                try FileManager.default.createDirectory(at: unpack, withIntermediateDirectories: true)
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
                proc.arguments = ["-xzf", tmpTar.path, "--no-same-owner", "--no-same-permissions", "-C", unpack.path]
                try proc.run()
                proc.waitUntilExit()
                guard proc.terminationStatus == 0 else {
                    return AgentVMVsockResponse(id: request.id, kind: .error, ok: false, errorMessage: "Archive extraction failed.")
                }
                let found = try store.searchEntries(rootURL: unpack, relativePath: ".", pattern: "*", maxResults: 5_000, maxDepth: 16)
                let prefix = targetComps.isEmpty ? "" : (targetComps.joined(separator: "/") + "/")
                for item in found.matches where item.kind == "file" {
                    let fileBytes = try store.readFile(rootURL: unpack, relativePath: item.path, maxBytes: Wave2FileConstants.maxBridgeSyncMaxBytes)
                    try store.writeFileAtomic(rootURL: session.pinnedFS.rootURL, relativePath: prefix + item.path, data: fileBytes, ensureDirectories: true)
                }
                _ = try? session.pinnedFS.moveToTrash(archiveRel)
                return AgentVMVsockResponse(id: request.id, kind: .result, ok: true, text: "extracted", metadata: ["status": .string("ok")])
            } catch {
                return AgentVMVsockResponse(id: request.id, kind: .error, ok: false, errorMessage: error.localizedDescription)
            }

        case "bridge.pack_archive":
            guard let targetRel = request.arguments["target_path"]?.stringValue,
                  let targetComps = try? GuestPinnedRootFS.validateRelativeComponents(targetRel, allowRootDot: true) else {
                return AgentVMVsockResponse(id: request.id, kind: .error, ok: false, errorMessage: "Invalid bridge.pack_archive path.")
            }
            let maxBytes = request.arguments["max_total_bytes"]?.intValue ?? Wave2FileConstants.defaultBridgeSyncMaxBytes
            do {
                let store = ProjectWorkspaceStore()
                let res = try store.searchEntries(rootURL: session.pinnedFS.rootURL, relativePath: targetRel, pattern: "*", maxResults: 5_000, maxDepth: 16)
                let fileItems = res.matches.filter { $0.kind == "file" }
                var totalBytes = 0
                for item in fileItems {
                    totalBytes += Int(clamping: item.sizeBytes)
                    if totalBytes > maxBytes {
                        return AgentVMVsockResponse(id: request.id, kind: .error, ok: false, errorMessage: "PAYLOAD_TOO_LARGE: Directory exceeds max_total_bytes.")
                    }
                }
                let srcURL = targetComps.reduce(session.pinnedFS.rootURL) { $0.appendingPathComponent($1, isDirectory: true) }
                let tmpTar = FileManager.default.temporaryDirectory.appendingPathComponent("guest-pack-\(request.id.prefix(10)).tar.gz")
                defer { try? FileManager.default.removeItem(at: tmpTar) }
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
                proc.arguments = ["-czf", tmpTar.path, "-C", srcURL.path, "."]
                try proc.run()
                proc.waitUntilExit()
                let data = try Data(contentsOf: tmpTar)
                let archiveRel = ".shermanst-tmp-pull-\(request.id.prefix(10)).tar.gz"
                _ = try store.writeFileWithMode(rootURL: session.pinnedFS.rootURL, relativePath: archiveRel, data: data, mode: .overwrite, ensureDirectories: true)
                return AgentVMVsockResponse(
                    id: request.id,
                    kind: .result,
                    ok: true,
                    text: archiveRel,
                    metadata: [
                        "archive_path": .string(archiveRel),
                        "file_count": .int(fileItems.count),
                        "total_bytes": .int(totalBytes)
                    ]
                )
            } catch {
                return AgentVMVsockResponse(id: request.id, kind: .error, ok: false, errorMessage: error.localizedDescription)
            }

        case "file.move_to_trash":
            guard let relPath = request.arguments["path"]?.stringValue else {
                return AgentVMVsockResponse(id: request.id, kind: .error, ok: false, errorMessage: "file.move_to_trash requires path.")
            }
            do {
                let meta = try session.pinnedFS.moveToTrash(relPath)
                return AgentVMVsockResponse(id: request.id, kind: .result, ok: true, text: "trashed", metadata: meta)
            } catch {
                return AgentVMVsockResponse(id: request.id, kind: .error, ok: false, errorMessage: error.localizedDescription)
            }

        case "file.permanent_delete":
            return AgentVMVsockResponse(
                id: request.id,
                kind: .error,
                ok: false,
                errorMessage: ShermanStMCPCatalog.permanentDeleteDisabledMessage
            )

        case "bridge.begin_upload":
            let transferID = request.arguments["transfer_id"]?.stringValue ?? request.id
            let xStreamID = UInt32(max(1, request.arguments["stream_id"]?.intValue ?? Int(streamID)))
            guard let targetPath = request.arguments["target_path"]?.stringValue,
                  let expectedSize = request.arguments["expected_size"]?.intValue,
                  expectedSize >= 0,
                  let expectedSHA = request.arguments["expected_sha256"]?.stringValue,
                  expectedSHA.count == 64 else {
                return AgentVMVsockResponse(id: request.id, kind: .error, ok: false, errorMessage: "bridge.begin_upload requires target_path, expected_size, and 64-char sha256.")
            }
            do {
                if let zeroByteAck = try session.pinnedFS.beginUpload(
                    transferID: transferID,
                    streamID: xStreamID,
                    targetPath: targetPath,
                    expectedSize: UInt64(expectedSize),
                    expectedSHA256: expectedSHA
                ) {
                    _ = channel.sendV2JSON(zeroByteAck, kind: .fileAck, streamID: xStreamID)
                    return AgentVMVsockResponse(
                        id: request.id,
                        kind: zeroByteAck.committed ? .result : .error,
                        ok: zeroByteAck.committed,
                        text: zeroByteAck.committed ? targetPath : nil,
                        errorMessage: zeroByteAck.errorMessage,
                        metadata: ["stream_id": .int(Int(xStreamID))]
                    )
                }
                return AgentVMVsockResponse(
                    id: request.id,
                    kind: .result,
                    ok: true,
                    text: "ready",
                    metadata: ["transfer_id": .string(transferID), "stream_id": .int(Int(xStreamID))]
                )
            } catch {
                return AgentVMVsockResponse(id: request.id, kind: .error, ok: false, errorMessage: error.localizedDescription)
            }

        case "bridge.begin_download":
            let transferID = request.arguments["transfer_id"]?.stringValue ?? request.id
            let xStreamID = UInt32(max(1, request.arguments["stream_id"]?.intValue ?? Int(streamID)))
            guard let targetPath = request.arguments["target_path"]?.stringValue else {
                return AgentVMVsockResponse(id: request.id, kind: .error, ok: false, errorMessage: "bridge.begin_download requires target_path.")
            }
            do {
                let opened = try session.pinnedFS.openDownloadDescriptor(targetPath)
                let fileFD = opened.fd
                let totalSize = opened.totalBytes
                if totalSize > UInt64(ProjectWorkspaceSecurity.maximumBridgeTransferBytes) {
                    _ = Darwin.close(fileFD)
                    return AgentVMVsockResponse(
                        id: request.id,
                        kind: .error,
                        ok: false,
                        errorMessage: "PAYLOAD_TOO_LARGE: Target file '\(opened.canonicalPath)' (\(totalSize) bytes) exceeds \(ProjectWorkspaceSecurity.maximumBridgeTransferBytes) byte bridge limit.",
                        metadata: ["total_bytes": .int(Int(totalSize)), "target_path": .string(opened.canonicalPath)]
                    )
                }
                DispatchQueue.global().async {
                    var hasher = SHA256()
                    var sent: UInt64 = 0
                    var buf = [UInt8](repeating: 0, count: AgentVMVsockFrameCodec.maximumFileChunkBytes)
                    defer { _ = Darwin.close(fileFD) }
                    while true {
                        let n = buf.withUnsafeMutableBytes { Darwin.read(fileFD, $0.baseAddress, AgentVMVsockFrameCodec.maximumFileChunkBytes) }
                        if n < 0 {
                            if errno == EINTR { continue }
                            return
                        }
                        if n == 0 { break }
                        let chunk = Data(buf.prefix(n))
                        hasher.update(data: chunk)
                        sent += UInt64(n)
                        if !channel.sendV2Frame(AgentVMFrame(kind: .fileChunk, streamID: xStreamID, payload: chunk)) {
                            return
                        }
                    }
                    let finalSHA = Data(hasher.finalize()).map { String(format: "%02x", $0) }.joined()
                    let ack = AgentVMFileAckPayload(
                        transferID: transferID,
                        streamID: xStreamID,
                        ackedOffset: sent,
                        totalBytes: totalSize,
                        sha256: finalSHA,
                        committed: true
                    )
                    _ = channel.sendV2JSON(ack, kind: .fileAck, streamID: xStreamID)
                }
                return AgentVMVsockResponse(
                    id: request.id,
                    kind: .result,
                    ok: true,
                    text: "streaming",
                    metadata: [
                        "transfer_id": .string(transferID),
                        "stream_id": .int(Int(xStreamID)),
                        "total_bytes": .int(Int(totalSize)),
                        "target_path": .string(opened.canonicalPath)
                    ]
                )
            } catch {
                return AgentVMVsockResponse(id: request.id, kind: .error, ok: false, errorMessage: error.localizedDescription)
            }

        case "gui.inspect_target":
            let x = request.arguments["x"]?.doubleValue
            let y = request.arguments["y"]?.doubleValue
            let pt = (x != nil && y != nil) ? CGPoint(x: x!, y: y!) : nil
            let inspected = await MainActor.run { inspectTargetMetadata(at: pt) }
            return AgentVMVsockResponse(id: request.id, kind: .result, ok: true, text: inspected.bundleIdentifier ?? inspected.processName ?? "", metadata: [
                "bundle_identifier": .string(inspected.bundleIdentifier ?? ""),
                "process_name": .string(inspected.processName ?? ""),
                "window_title": .string(inspected.windowTitle ?? ""),
                "pid": .int(Int(inspected.processIdentifier ?? 0))
            ])

        case "screen.capture":
            let displayID = request.arguments["display_id"]?.intValue
            let maxWidth = min(max(320, request.arguments["max_width"]?.intValue ?? 1280), 3840)
            let format = request.arguments["format"]?.stringValue == "png" ? "png" : "jpeg"
            return await captureScreen(requestID: request.id, displayID: displayID, maxWidth: maxWidth, format: format)

        case "screen.stream_start":
            guard CGPreflightScreenCaptureAccess() else {
                return AgentVMVsockResponse(
                    id: request.id,
                    kind: .error,
                    ok: false,
                    errorMessage: "DISPLAY_LOCKED: Screen Recording permission is not granted on the remote Mac."
                )
            }
            let fps = min(max(2, request.arguments["fps"]?.intValue ?? 20), 30)
            let maxWidth = min(max(320, request.arguments["max_width"]?.intValue ?? 1280), 1920)
            let quality = min(max(25, request.arguments["quality"]?.intValue ?? 65), 90)
            MacVideoStreamController.shared.start(channel: channel, fps: fps, maxWidth: maxWidth, quality: quality)
            return AgentVMVsockResponse(id: request.id, kind: .result, ok: true, text: "macOS ScreenCaptureKit video stream started.")

        case "screen.stream_stop":
            MacVideoStreamController.shared.stop()
            return AgentVMVsockResponse(id: request.id, kind: .result, ok: true, text: "macOS ScreenCaptureKit video stream stopped.")

        case "display.set_mode":
            let meta = await buildHelloMetadata(session: session)
            return AgentVMVsockResponse(id: request.id, kind: .result, ok: true, text: "macOS uses native Existing Desktop mode.", metadata: meta)

        case "display.wake":
            await wakeDisplay()
            if !CGPreflightScreenCaptureAccess() {
                _ = CGRequestScreenCaptureAccess()
                await openSystemPrivacyPane("x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
            }
            if !AXIsProcessTrusted() {
                let opts = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
                _ = AXIsProcessTrustedWithOptions(opts)
            }
            let meta = await buildHelloMetadata(session: session)
            let screenOK = meta["screen_recording_granted"]?.boolValue ?? false
            let hasDisp = meta["has_display"]?.boolValue ?? false
            if screenOK && hasDisp {
                return AgentVMVsockResponse(id: request.id, kind: .result, ok: true, text: "Remote Mac display active.", metadata: meta)
            }
            return AgentVMVsockResponse(
                id: request.id,
                kind: .error,
                ok: false,
                errorMessage: meta["display_state_detail"]?.stringValue ?? "Remote Mac display unavailable.",
                metadata: meta
            )

        case "gui.click":
            guard let x = request.arguments["x"]?.doubleValue,
                  let y = request.arguments["y"]?.doubleValue else {
                return AgentVMVsockResponse(id: request.id, kind: .error, ok: false, errorMessage: "gui.click requires numeric x and y.")
            }
            let button = request.arguments["button"]?.stringValue ?? "left"
            let modifiers = request.arguments["modifiers"]?.arrayValue?.compactMap(\.stringValue) ?? []
            return await performClick(requestID: request.id, x: x, y: y, button: button, modifiers: modifiers)

        case "gui.drag":
            let button = request.arguments["button"]?.stringValue ?? "left"
            let durationMs = request.arguments["duration_ms"]?.intValue ?? 300
            let interpolation = request.arguments["interpolation"]?.stringValue ?? "linear"
            if let rawPts = request.arguments["points"]?.arrayValue, rawPts.count >= 2 {
                var wps: [GUIWaypoint] = []
                for item in rawPts {
                    if case let .object(obj) = item,
                       let px = obj["x"]?.doubleValue,
                       let py = obj["y"]?.doubleValue {
                        wps.append(GUIWaypoint(x: px, y: py))
                    }
                }
                if wps.count >= 2 {
                    return await performDragPolyline(requestID: request.id, waypoints: wps, button: button, durationMs: durationMs, interpolation: interpolation)
                }
            }
            guard let sx = request.arguments["start_x"]?.doubleValue,
                  let sy = request.arguments["start_y"]?.doubleValue,
                  let ex = request.arguments["end_x"]?.doubleValue,
                  let ey = request.arguments["end_y"]?.doubleValue else {
                return AgentVMVsockResponse(id: request.id, kind: .error, ok: false, errorMessage: "gui.drag requires start_x, start_y, end_x, and end_y or points.")
            }
            return await performDragPolyline(
                requestID: request.id,
                waypoints: [GUIWaypoint(x: sx, y: sy), GUIWaypoint(x: ex, y: ey)],
                button: button,
                durationMs: durationMs,
                interpolation: interpolation
            )

        case "gui.move":
            guard let x = request.arguments["x"]?.doubleValue,
                  let y = request.arguments["y"]?.doubleValue else {
                return AgentVMVsockResponse(id: request.id, kind: .error, ok: false, errorMessage: "gui.move requires numeric x and y.")
            }
            let dwellMs = request.arguments["dwell_ms"]?.intValue ?? 0
            return await performMove(requestID: request.id, x: x, y: y, dwellMs: dwellMs)

        case "gui.mouse_down", "gui.mouse_up":
            guard let x = request.arguments["x"]?.doubleValue,
                  let y = request.arguments["y"]?.doubleValue else {
                return AgentVMVsockResponse(id: request.id, kind: .error, ok: false, errorMessage: "Mouse transition requires numeric x and y.")
            }
            let button = request.arguments["button"]?.stringValue ?? "left"
            let modifiers = request.arguments["modifiers"]?.arrayValue?.compactMap(\.stringValue) ?? []
            return await performMouseTransition(requestID: request.id, x: x, y: y, button: button, modifiers: modifiers, isDown: request.method == "gui.mouse_down")

        case "gui.key_down", "gui.key_up":
            guard let key = request.arguments["key"]?.stringValue, !key.isEmpty else {
                return AgentVMVsockResponse(id: request.id, kind: .error, ok: false, errorMessage: "Key transition requires key.")
            }
            return await performKeyTransition(requestID: request.id, key: key, isDown: request.method == "gui.key_down")

        case "gui.cursor":
            let loc = CGEvent(source: nil)?.location ?? .zero
            return AgentVMVsockResponse(
                id: request.id,
                kind: .result,
                ok: true,
                text: "Cursor at (\(Int(loc.x)), \(Int(loc.y)))",
                metadata: ["x": .double(Double(loc.x)), "y": .double(Double(loc.y)), "display_id": .int(Int(CGMainDisplayID()))]
            )

        case "gui.type":
            guard let text = request.arguments["text"]?.stringValue else {
                return AgentVMVsockResponse(id: request.id, kind: .error, ok: false, errorMessage: "gui.type requires string text.")
            }
            let pressEnter = request.arguments["press_enter"]?.boolValue ?? false
            return await performType(requestID: request.id, text: text, pressEnter: pressEnter)

        case "gui.hotkey":
            let keys = request.arguments["keys"]?.arrayValue?.compactMap(\.stringValue) ?? []
            guard !keys.isEmpty else {
                return AgentVMVsockResponse(id: request.id, kind: .error, ok: false, errorMessage: "gui.hotkey requires non-empty keys array.")
            }
            return await performHotkey(requestID: request.id, keys: keys)

        case "gui.scroll":
            guard let x = request.arguments["x"]?.doubleValue,
                  let y = request.arguments["y"]?.doubleValue else {
                return AgentVMVsockResponse(id: request.id, kind: .error, ok: false, errorMessage: "gui.scroll requires numeric x and y.")
            }
            let deltaX = request.arguments["delta_x"]?.intValue ?? 0
            let deltaY = request.arguments["delta_y"]?.intValue ?? 0
            return await performScroll(requestID: request.id, x: x, y: y, deltaX: deltaX, deltaY: deltaY)

        case "app.open":
            guard let bundleID = request.arguments["bundle_identifier"]?.stringValue, !bundleID.isEmpty else {
                return AgentVMVsockResponse(id: request.id, kind: .error, ok: false, errorMessage: "app.open requires bundle_identifier.")
            }
            return await openApplication(requestID: request.id, bundleIdentifier: bundleID)

        case "app.list":
            let apps = await MainActor.run { () -> [AgentVMJSONValue] in
                NSWorkspace.shared.runningApplications
                    .filter { $0.activationPolicy == .regular }
                    .compactMap { app -> AgentVMJSONValue? in
                        guard let bid = app.bundleIdentifier else { return nil }
                        return .object([
                            "bundle_identifier": .string(bid),
                            "name": .string(app.localizedName ?? bid),
                            "pid": .int(Int(app.processIdentifier)),
                            "is_active": .bool(app.isActive)
                        ])
                    }
            }
            return AgentVMVsockResponse(
                id: request.id,
                kind: .result,
                ok: true,
                text: "Listed \(apps.count) running app(s) inside macOS VM.",
                metadata: ["app_count": .int(apps.count), "applications": .array(apps)]
            )

        case "windows.registry_read":
            return AgentVMVsockResponse(
                id: request.id,
                kind: .error,
                ok: false,
                errorMessage: "UNSUPPORTED_ON_TARGET: windows.registry_read is only supported on Windows targets."
            )

        case "clipboard.set":
            guard let text = request.arguments["text"]?.stringValue else {
                return AgentVMVsockResponse(id: request.id, kind: .error, ok: false, errorMessage: "clipboard.set requires string text.")
            }
            let bounded = AgentVMClipboardPolicy.boundedPlainText(text)
            await MainActor.run {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(bounded, forType: .string)
            }
            return AgentVMVsockResponse(
                id: request.id,
                kind: .result,
                ok: true,
                text: "Pushed \(bounded.utf8.count) byte(s) to VM clipboard.",
                metadata: ["byte_count": .int(bounded.utf8.count)]
            )

        case "clipboard.get":
            let content = await MainActor.run {
                NSPasteboard.general.string(forType: .string) ?? ""
            }
            let bounded = AgentVMClipboardPolicy.boundedPlainText(content)
            return AgentVMVsockResponse(
                id: request.id,
                kind: .result,
                ok: true,
                text: bounded,
                metadata: ["byte_count": .int(bounded.utf8.count)]
            )

        case "terminal.run":
            guard let command = request.arguments["command"]?.stringValue, !command.isEmpty else {
                return AgentVMVsockResponse(id: request.id, kind: .error, ok: false, errorMessage: "terminal.run requires non-empty command.")
            }
            let workingDirectory = request.arguments["working_directory"]?.stringValue
            let timeoutSeconds = min(max(1, request.arguments["timeout_seconds"]?.intValue ?? 60), 300)
            let loadStartup = request.arguments["load_user_zsh_startup_files"]?.boolValue ?? false
            let forwardSSH = request.arguments["forward_ssh_auth_sock"]?.boolValue ?? false
            return await runTerminal(
                requestID: request.id,
                streamID: streamID,
                command: command,
                workingDirectory: workingDirectory,
                timeoutSeconds: timeoutSeconds,
                loadUserZshStartupFiles: loadStartup,
                forwardSSHAuthSock: forwardSSH,
                session: session,
                channel: channel
            )

        default:
            return AgentVMVsockResponse(
                id: request.id,
                kind: .error,
                ok: false,
                errorMessage: "Unsupported guest agent method: \(request.method)"
            )
        }
    }

    // MARK: - Guest Anti-Self-Approval & Target Inspection

    @MainActor
    private static func inspectTargetMetadata(at point: CGPoint?) -> AntiSelfApprovalTarget {
        if let point,
           let windowList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
            for info in windowList {
                if let layer = info[kCGWindowLayer as String] as? Int, layer != 0 { continue }
                if let alpha = info[kCGWindowAlpha as String] as? Double, alpha <= 0.01 { continue }
                guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                      let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                      bounds.width >= 40, bounds.height >= 40,
                      bounds.contains(point) else {
                    continue
                }
                let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value
                let ownerName = info[kCGWindowOwnerName as String] as? String
                let windowTitle = info[kCGWindowName as String] as? String
                let bundleID = pid.flatMap { NSRunningApplication(processIdentifier: $0)?.bundleIdentifier }
                return AntiSelfApprovalTarget(
                    bundleIdentifier: bundleID,
                    processIdentifier: pid,
                    processName: ownerName,
                    windowTitle: windowTitle
                )
            }
        }
        if let frontApp = NSWorkspace.shared.frontmostApplication {
            return AntiSelfApprovalTarget(
                bundleIdentifier: frontApp.bundleIdentifier,
                processIdentifier: frontApp.processIdentifier,
                processName: frontApp.localizedName,
                windowTitle: nil
            )
        }
        return AntiSelfApprovalTarget()
    }

    @MainActor
    private static func inspectAntiSelfApproval(at point: CGPoint?) -> String? {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let ownBundle = Bundle.main.bundleIdentifier

        if let frontApp = NSWorkspace.shared.frontmostApplication {
            let target = AntiSelfApprovalTarget(
                bundleIdentifier: frontApp.bundleIdentifier,
                processIdentifier: frontApp.processIdentifier,
                processName: frontApp.localizedName,
                windowTitle: nil
            )
            if let reason = AntiSelfApprovalEvaluator.blockReason(for: target, ownBundleIdentifier: ownBundle, ownPID: ownPID) {
                return reason
            }
        }

        if let point,
           let windowList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
            for info in windowList {
                if let layer = info[kCGWindowLayer as String] as? Int, layer != 0 { continue }
                if let alpha = info[kCGWindowAlpha as String] as? Double, alpha <= 0.01 { continue }
                guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                      let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                      bounds.width >= 40, bounds.height >= 40,
                      bounds.contains(point) else {
                    continue
                }
                let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value
                let ownerName = info[kCGWindowOwnerName as String] as? String
                let windowTitle = info[kCGWindowName as String] as? String
                let bundleID = pid.flatMap { NSRunningApplication(processIdentifier: $0)?.bundleIdentifier }
                let target = AntiSelfApprovalTarget(
                    bundleIdentifier: bundleID,
                    processIdentifier: pid,
                    processName: ownerName,
                    windowTitle: windowTitle
                )
                return AntiSelfApprovalEvaluator.blockReason(for: target, ownBundleIdentifier: ownBundle, ownPID: ownPID)
            }
        }
        return nil
    }

    // MARK: - Screen Capture

    private static func captureScreen(
        requestID: String,
        displayID: Int?,
        maxWidth: Int,
        format: String
    ) async -> AgentVMVsockResponse {
        guard CGPreflightScreenCaptureAccess() else {
            return AgentVMVsockResponse(
                id: requestID,
                kind: .error,
                ok: false,
                errorMessage: "Screen Recording permission is not granted to ShermanStGuestAgent inside the Agent VM. Enable it in the VM's System Settings → Privacy & Security → Screen Recording."
            )
        }
        do {
            var content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            if content.displays.isEmpty {
                await wakeDisplay()
                content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            }
            let chosenDisplay = displayID.flatMap { targetID in
                content.displays.first { $0.displayID == CGDirectDisplayID(targetID) }
            } ?? content.displays.first

            guard let display = chosenDisplay else {
                return AgentVMVsockResponse(
                    id: requestID,
                    kind: .error,
                    ok: false,
                    errorMessage: "DISPLAY_ASLEEP: Remote Mac display is asleep, in Dark Wake, or lid is closed. Click Wake & Activate Display."
                )
            }

            let ownPID = ProcessInfo.processInfo.processIdentifier
            let ownBundle = Bundle.main.bundleIdentifier?.lowercased()
            let excluded = content.windows.filter { window in
                guard let app = window.owningApplication else { return false }
                if app.processID == ownPID { return true }
                let bundle = app.bundleIdentifier.lowercased()
                if let ownBundle, bundle == ownBundle { return true }
                return AntiSelfApprovalEvaluator.protectedSystemBundleIdentifiers.contains(bundle)
            }

            let filter = SCContentFilter(display: display, excludingWindows: excluded)
            let logicalWidth = max(1, display.width)
            let logicalHeight = max(1, display.height)
            let selectedDisplayID = display.displayID
            let scaleFactor = await MainActor.run {
                NSScreen.screens.first {
                    ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == selectedDisplayID
                }?.backingScaleFactor ?? 2.0
            }
            let maxNativePixels = min(3840, max(logicalWidth, Int(round(Double(logicalWidth) * Double(scaleFactor)))))
            let clampedWidth = min(max(320, maxWidth), maxNativePixels)
            let targetHeight = max(1, Int(round(Double(logicalHeight) * Double(clampedWidth) / Double(logicalWidth))))

            let config = SCStreamConfiguration()
            config.width = clampedWidth
            config.height = targetHeight
            config.showsCursor = true
            config.capturesAudio = false

            let excludedCount = excluded.count
            let cgImage = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)

            guard let encoded = encodeBoundedImage(cgImage: cgImage, preferredFormat: format) else {
                return AgentVMVsockResponse(id: requestID, kind: .error, ok: false, errorMessage: "Failed to encode VM screenshot within 1 MiB transport frame limit.")
            }

            return AgentVMVsockResponse(
                id: requestID,
                kind: .result,
                ok: true,
                imageBase64: encoded.data.base64EncodedString(),
                imageMimeType: encoded.mimeType,
                metadata: [
                    "display_id": .int(Int(selectedDisplayID)),
                    "logical_width": .int(logicalWidth),
                    "logical_height": .int(logicalHeight),
                    "scale_factor": .double(Double(scaleFactor)),
                    "image_width": .int(encoded.width),
                    "image_height": .int(encoded.height),
                    "redacted_window_count": .int(excludedCount)
                ]
            )
        } catch {
            return AgentVMVsockResponse(id: requestID, kind: .error, ok: false, errorMessage: "VM screen capture failed: \(error.localizedDescription)")
        }
    }

    private static func encodeBoundedImage(
        cgImage: CGImage,
        preferredFormat: String
    ) -> (data: Data, mimeType: String, width: Int, height: Int)? {
        let maxRawBytes = 700_000
        let rep = NSBitmapImageRep(cgImage: cgImage)
        if preferredFormat == "png" {
            if let png = rep.representation(using: .png, properties: [:]), png.count <= maxRawBytes {
                return (png, "image/png", cgImage.width, cgImage.height)
            }
            for scale in [0.75, 0.5] {
                if let scaled = resizeCGImage(cgImage, scale: scale),
                   let png = NSBitmapImageRep(cgImage: scaled).representation(using: .png, properties: [:]),
                   png.count <= maxRawBytes {
                    return (png, "image/png", scaled.width, scaled.height)
                }
            }
        }
        for quality in [0.76, 0.58, 0.42, 0.28] {
            if let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: quality]),
               jpeg.count <= maxRawBytes {
                return (jpeg, "image/jpeg", cgImage.width, cgImage.height)
            }
        }
        if let scaled = resizeCGImage(cgImage, scale: 0.65),
           let jpeg = NSBitmapImageRep(cgImage: scaled).representation(using: .jpeg, properties: [.compressionFactor: 0.45]),
           jpeg.count <= maxRawBytes {
            return (jpeg, "image/jpeg", scaled.width, scaled.height)
        }
        return nil
    }

    private static func resizeCGImage(_ image: CGImage, scale: Double) -> CGImage? {
        let newWidth = max(1, Int(Double(image.width) * scale))
        let newHeight = max(1, Int(Double(image.height) * scale))
        guard let colorSpace = image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil,
                width: newWidth,
                height: newHeight,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return nil
        }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: newWidth, height: newHeight))
        return ctx.makeImage()
    }

    // MARK: - GUI Actuation

    private static func performClick(
        requestID: String,
        x: Double,
        y: Double,
        button: String,
        modifiers: [String]
    ) async -> AgentVMVsockResponse {
        guard AXIsProcessTrusted() else {
            return AgentVMVsockResponse(id: requestID, kind: .error, ok: false, errorMessage: "Accessibility permission is not granted to ShermanStGuestAgent inside the Agent VM.")
        }
        let point = CGPoint(x: x, y: y)
        guard activeDisplayBounds().contains(where: { $0.bounds.contains(point) }) else {
            return AgentVMVsockResponse(id: requestID, kind: .error, ok: false, errorMessage: "Target coordinates (\(Int(x)), \(Int(y))) are outside VM display bounds.")
        }
        if let block = await MainActor.run(body: { inspectAntiSelfApproval(at: point) }) {
            return AgentVMVsockResponse(id: requestID, kind: .error, ok: false, errorMessage: block)
        }

        let flags = eventFlags(for: modifiers)
        guard let move = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left) else {
            return AgentVMVsockResponse(id: requestID, kind: .error, ok: false, errorMessage: "Unable to construct mouse move event.")
        }
        move.post(tap: .cghidEventTap)
        usleep(12_000)

        let (downType, upType, cgButton, clicks, buttonNumber): (CGEventType, CGEventType, CGMouseButton, Int, Int64?) = {
            switch button.lowercased() {
            case "right": return (.rightMouseDown, .rightMouseUp, .right, 1, nil)
            case "middle": return (.otherMouseDown, .otherMouseUp, .center, 1, 2)
            case "double": return (.leftMouseDown, .leftMouseUp, .left, 2, nil)
            case "triple": return (.leftMouseDown, .leftMouseUp, .left, 3, nil)
            default: return (.leftMouseDown, .leftMouseUp, .left, 1, nil)
            }
        }()

        for clickIndex in 1...clicks {
            guard let down = CGEvent(mouseEventSource: nil, mouseType: downType, mouseCursorPosition: point, mouseButton: cgButton),
                  let up = CGEvent(mouseEventSource: nil, mouseType: upType, mouseCursorPosition: point, mouseButton: cgButton) else {
                return AgentVMVsockResponse(id: requestID, kind: .error, ok: false, errorMessage: "Unable to construct mouse click event.")
            }
            down.flags = flags
            up.flags = flags
            if let buttonNumber {
                down.setIntegerValueField(.mouseEventButtonNumber, value: buttonNumber)
                up.setIntegerValueField(.mouseEventButtonNumber, value: buttonNumber)
            }
            down.setIntegerValueField(.mouseEventClickState, value: Int64(clickIndex))
            up.setIntegerValueField(.mouseEventClickState, value: Int64(clickIndex))
            down.post(tap: .cghidEventTap)
            usleep(15_000)
            up.post(tap: .cghidEventTap)
            if clickIndex < clicks { usleep(25_000) }
        }
        return AgentVMVsockResponse(id: requestID, kind: .result, ok: true, metadata: ["status": .string("clicked")])
    }

    private static func performType(requestID: String, text: String, pressEnter: Bool) async -> AgentVMVsockResponse {
        guard AXIsProcessTrusted() else {
            return AgentVMVsockResponse(id: requestID, kind: .error, ok: false, errorMessage: "Accessibility permission is not granted to ShermanStGuestAgent inside the Agent VM.")
        }
        if let block = await MainActor.run(body: { inspectAntiSelfApproval(at: nil) }) {
            return AgentVMVsockResponse(id: requestID, kind: .error, ok: false, errorMessage: block)
        }

        let source = CGEventSource(stateID: .hidSystemState)
        let isLong = text.count > 200
        let charPreSleep: useconds_t = isLong ? 500 : 4_000
        let charPostSleep: useconds_t = isLong ? 800 : 6_000

        if isLong {
            let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            for (lineIndex, line) in lines.enumerated() {
                if !line.isEmpty {
                    let utf16 = Array(line.utf16)
                    var offset = 0
                    let batchSize = 20
                    while offset < utf16.count {
                        let end = min(offset + batchSize, utf16.count)
                        var slice = Array(utf16[offset..<end])
                        guard let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
                              let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) else {
                            return AgentVMVsockResponse(id: requestID, kind: .error, ok: false, errorMessage: "Unable to construct keyboard text event.")
                        }
                        down.flags = []
                        up.flags = []
                        down.keyboardSetUnicodeString(stringLength: slice.count, unicodeString: &slice)
                        up.keyboardSetUnicodeString(stringLength: slice.count, unicodeString: &slice)
                        down.post(tap: .cghidEventTap)
                        usleep(1_000)
                        up.post(tap: .cghidEventTap)
                        usleep(2_000)
                        offset = end
                    }
                }
                if lineIndex < lines.count - 1 {
                    guard let down = CGEvent(keyboardEventSource: source, virtualKey: 36, keyDown: true),
                          let up = CGEvent(keyboardEventSource: source, virtualKey: 36, keyDown: false) else {
                        return AgentVMVsockResponse(id: requestID, kind: .error, ok: false, errorMessage: "Unable to construct Return key event.")
                    }
                    down.flags = []
                    up.flags = []
                    down.post(tap: .cghidEventTap)
                    usleep(charPreSleep)
                    up.post(tap: .cghidEventTap)
                    usleep(charPostSleep)
                }
            }
        } else {
            for char in text {
                if char == "\n" || char == "\r" || char == "\r\n" {
                    guard let down = CGEvent(keyboardEventSource: source, virtualKey: 36, keyDown: true),
                          let up = CGEvent(keyboardEventSource: source, virtualKey: 36, keyDown: false) else {
                        return AgentVMVsockResponse(id: requestID, kind: .error, ok: false, errorMessage: "Unable to construct Return key event.")
                    }
                    down.flags = []
                    up.flags = []
                    down.post(tap: .cghidEventTap)
                    usleep(charPreSleep)
                    up.post(tap: .cghidEventTap)
                    usleep(charPostSleep)
                    continue
                }
                if char == "\t" {
                    guard let down = CGEvent(keyboardEventSource: source, virtualKey: 48, keyDown: true),
                          let up = CGEvent(keyboardEventSource: source, virtualKey: 48, keyDown: false) else {
                        return AgentVMVsockResponse(id: requestID, kind: .error, ok: false, errorMessage: "Unable to construct Tab key event.")
                    }
                    down.flags = []
                    up.flags = []
                    down.post(tap: .cghidEventTap)
                    usleep(charPreSleep)
                    up.post(tap: .cghidEventTap)
                    usleep(charPostSleep)
                    continue
                }
                var units = Array(String(char).utf16)
                guard !units.isEmpty else { continue }
                guard let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
                      let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) else {
                    return AgentVMVsockResponse(id: requestID, kind: .error, ok: false, errorMessage: "Unable to construct keyboard text event.")
                }
                down.flags = []
                up.flags = []
                down.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
                up.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
                down.post(tap: .cghidEventTap)
                usleep(charPreSleep)
                up.post(tap: .cghidEventTap)
                usleep(charPostSleep)
            }
        }
        if pressEnter {
            guard let down = CGEvent(keyboardEventSource: source, virtualKey: 36, keyDown: true),
                  let up = CGEvent(keyboardEventSource: source, virtualKey: 36, keyDown: false) else {
                return AgentVMVsockResponse(id: requestID, kind: .error, ok: false, errorMessage: "Unable to construct Return key event.")
            }
            down.flags = []
            up.flags = []
            down.post(tap: .cghidEventTap)
            usleep(4_000)
            up.post(tap: .cghidEventTap)
        }
        return AgentVMVsockResponse(
            id: requestID,
            kind: .result,
            ok: true,
            metadata: ["typed_characters": .int(text.count), "pressed_enter": .bool(pressEnter)]
        )
    }

    private static func performHotkey(requestID: String, keys: [String]) async -> AgentVMVsockResponse {
        guard AXIsProcessTrusted() else {
            return AgentVMVsockResponse(id: requestID, kind: .error, ok: false, errorMessage: "Accessibility permission is not granted to ShermanStGuestAgent inside the Agent VM.")
        }
        if let block = await MainActor.run(body: { inspectAntiSelfApproval(at: nil) }) {
            return AgentVMVsockResponse(id: requestID, kind: .error, ok: false, errorMessage: block)
        }
        var modifiers: [String] = []
        var primaryKey: String?
        for raw in keys {
            let norm = GUIDestructiveShortcutClassifier.normalizeKey(raw)
            if ["cmd", "shift", "alt", "ctrl"].contains(norm) {
                modifiers.append(norm)
            } else if primaryKey == nil {
                primaryKey = norm
            } else {
                return AgentVMVsockResponse(id: requestID, kind: .error, ok: false, errorMessage: "Hotkey supports at most one non-modifier key.")
            }
        }
        guard let keyName = primaryKey, let keyCode = virtualKeyCode(for: keyName) else {
            return AgentVMVsockResponse(id: requestID, kind: .error, ok: false, errorMessage: "Unsupported or missing key in hotkey: \(keys.joined(separator: "+")).")
        }
        let flags = eventFlags(for: modifiers)
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: false) else {
            return AgentVMVsockResponse(id: requestID, kind: .error, ok: false, errorMessage: "Unable to construct hotkey event.")
        }
        down.flags = flags
        up.flags = flags
        down.post(tap: .cghidEventTap)
        usleep(12_000)
        up.post(tap: .cghidEventTap)
        return AgentVMVsockResponse(id: requestID, kind: .result, ok: true, metadata: ["hotkey": .string(keys.joined(separator: "+"))])
    }

    private static func performScroll(requestID: String, x: Double, y: Double, deltaX: Int, deltaY: Int) async -> AgentVMVsockResponse {
        guard AXIsProcessTrusted() else {
            return AgentVMVsockResponse(id: requestID, kind: .error, ok: false, errorMessage: "Accessibility permission is not granted to ShermanStGuestAgent inside the Agent VM.")
        }
        let point = CGPoint(x: x, y: y)
        guard activeDisplayBounds().contains(where: { $0.bounds.contains(point) }) else {
            return AgentVMVsockResponse(id: requestID, kind: .error, ok: false, errorMessage: "Target coordinates (\(Int(x)), \(Int(y))) are outside VM display bounds.")
        }
        if let block = await MainActor.run(body: { inspectAntiSelfApproval(at: point) }) {
            return AgentVMVsockResponse(id: requestID, kind: .error, ok: false, errorMessage: block)
        }
        if let move = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left) {
            move.post(tap: .cghidEventTap)
            usleep(10_000)
        }
        guard let scroll = CGEvent(
            scrollWheelEvent2Source: nil,
            units: .pixel,
            wheelCount: 2,
            wheel1: Int32(deltaY),
            wheel2: Int32(deltaX),
            wheel3: 0
        ) else {
            return AgentVMVsockResponse(id: requestID, kind: .error, ok: false, errorMessage: "Unable to construct scroll wheel event.")
        }
        scroll.post(tap: .cghidEventTap)
        return AgentVMVsockResponse(id: requestID, kind: .result, ok: true, metadata: ["status": .string("scrolled")])
    }

    // MARK: - App Open & Streaming Terminal

    private static func openApplication(requestID: String, bundleIdentifier: String) async -> AgentVMVsockResponse {
        guard let appURL = await MainActor.run(body: {
            NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier)
        }) else {
            return AgentVMVsockResponse(
                id: requestID,
                kind: .error,
                ok: false,
                errorMessage: "Application \(bundleIdentifier) is not installed inside the Agent VM."
            )
        }

        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        do {
            _ = try await NSWorkspace.shared.openApplication(at: appURL, configuration: configuration)
            return AgentVMVsockResponse(
                id: requestID,
                kind: .result,
                ok: true,
                text: appURL.path,
                metadata: [
                    "bundle_identifier": .string(bundleIdentifier),
                    "application_path": .string(appURL.path)
                ]
            )
        } catch {
            return AgentVMVsockResponse(id: requestID, kind: .error, ok: false, errorMessage: error.localizedDescription)
        }
    }

    private static func runTerminal(
        requestID: String,
        streamID: UInt32,
        command: String,
        workingDirectory: String?,
        timeoutSeconds: Int,
        loadUserZshStartupFiles: Bool,
        forwardSSHAuthSock: Bool,
        session: GuestAgentSessionState,
        channel: GuestVsockChannel
    ) async -> AgentVMVsockResponse {
        var resolvedDir = session.cwd()
        if let workingDirectory, !workingDirectory.isEmpty {
            if workingDirectory.hasPrefix("/") {
                resolvedDir = workingDirectory
            } else if let pinned = try? session.pinnedFS.resolveExistingDirectory(workingDirectory) {
                resolvedDir = pinned
            }
        }
        if !FileManager.default.fileExists(atPath: resolvedDir) {
            resolvedDir = session.pinnedFS.rootPath
        }

        let cwdTrackURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(".shermanst.cwd.\(UUID().uuidString.lowercased())")
        let escapedTrack = cwdTrackURL.path.replacingOccurrences(of: "'", with: "'\\''")
        let wrappedCommand = "__shermanst_save_cwd() { pwd > '\(escapedTrack)' 2>/dev/null || true; }\ntrap __shermanst_save_cwd EXIT\n\(command)\n"
        let remoteStartedAtMs = Int64((Date().timeIntervalSince1970 * 1000.0).rounded())

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = loadUserZshStartupFiles ? ["-c", wrappedCommand] : ["-f", "-c", wrappedCommand]
        process.currentDirectoryURL = URL(fileURLWithPath: resolvedDir, isDirectory: true)

        var cleanEnv: [String: String] = [
            "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
            "HOME": FileManager.default.homeDirectoryForCurrentUser.path,
            "LANG": "en_US.UTF-8",
            "LC_ALL": "en_US.UTF-8",
            "TERM": "xterm-256color"
        ]
        if forwardSSHAuthSock, let sock = ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"], !sock.isEmpty {
            cleanEnv["SSH_AUTH_SOCK"] = sock
        }
        process.environment = cleanEnv

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        final class StreamCollector: @unchecked Sendable {
            private let lock = NSLock()
            private var stdoutData = Data()
            private var stderrData = Data()
            private var stdoutTruncated = false
            private var stderrTruncated = false
            private var totalStdoutBytes = 0
            private var totalStderrBytes = 0
            let maxCaptured = 128 * 1024

            func appendStdout(_ chunk: Data) -> String? {
                lock.lock()
                defer { lock.unlock() }
                totalStdoutBytes += chunk.count
                if stdoutData.count < maxCaptured {
                    let remaining = maxCaptured - stdoutData.count
                    if chunk.count > remaining {
                        stdoutTruncated = true
                    }
                    stdoutData.append(chunk.prefix(remaining))
                } else if !chunk.isEmpty {
                    stdoutTruncated = true
                }
                return String(data: chunk, encoding: .utf8)
            }

            func appendStderr(_ chunk: Data) -> String? {
                lock.lock()
                defer { lock.unlock() }
                totalStderrBytes += chunk.count
                if stderrData.count < maxCaptured {
                    let remaining = maxCaptured - stderrData.count
                    if chunk.count > remaining {
                        stderrTruncated = true
                    }
                    stderrData.append(chunk.prefix(remaining))
                } else if !chunk.isEmpty {
                    stderrTruncated = true
                }
                return String(data: chunk, encoding: .utf8)
            }

            private static func decodeCleanUTF8(_ data: Data, truncated: Bool) -> String {
                guard !data.isEmpty else { return "" }
                var end = data.count
                if truncated {
                    var i = max(0, end - 3)
                    while i < end {
                        let b = data[i]
                        if b < 0x80 {
                            i += 1
                            continue
                        }
                        let seqLen: Int
                        if (b & 0xE0) == 0xC0 { seqLen = 2 }
                        else if (b & 0xF0) == 0xE0 { seqLen = 3 }
                        else if (b & 0xF8) == 0xF0 { seqLen = 4 }
                        else {
                            i += 1
                            continue
                        }
                        if i + seqLen > end {
                            end = i
                            break
                        }
                        i += seqLen
                    }
                }
                return String(decoding: data.prefix(end), as: UTF8.self)
            }

            func snapshot() -> (
                stdout: String,
                stderr: String,
                stdoutTruncated: Bool,
                stderrTruncated: Bool,
                totalStdoutBytes: Int,
                totalStderrBytes: Int
            ) {
                lock.lock()
                defer { lock.unlock() }
                return (
                    Self.decodeCleanUTF8(stdoutData, truncated: stdoutTruncated),
                    Self.decodeCleanUTF8(stderrData, truncated: stderrTruncated),
                    stdoutTruncated,
                    stderrTruncated,
                    totalStdoutBytes,
                    totalStderrBytes
                )
            }
        }

        let collector = StreamCollector()
        stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            if let text = collector.appendStdout(chunk), !text.isEmpty {
                _ = channel.sendResponse(AgentVMVsockResponse(
                    id: requestID,
                    kind: .stdoutChunk,
                    ok: true,
                    text: text
                ), streamID: streamID)
            }
        }
        stderrPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            if let text = collector.appendStderr(chunk), !text.isEmpty {
                _ = channel.sendResponse(AgentVMVsockResponse(
                    id: requestID,
                    kind: .stderrChunk,
                    ok: true,
                    text: text
                ), streamID: streamID)
            }
        }

        do {
            try process.run()
        } catch {
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            try? FileManager.default.removeItem(at: cwdTrackURL)
            return AgentVMVsockResponse(id: requestID, kind: .error, ok: false, errorMessage: "Failed to run command in VM: \(error.localizedDescription)")
        }

        session.registerProcess(process, for: requestID)
        let deadline = Date().addingTimeInterval(TimeInterval(timeoutSeconds))
        var timedOut = false
        while process.isRunning {
            if Date() >= deadline {
                timedOut = true
                process.terminate()
                break
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        process.waitUntilExit()
        let wasCanceled = session.unregisterProcess(for: requestID)

        stdoutPipe.fileHandleForReading.readabilityHandler = nil
        stderrPipe.fileHandleForReading.readabilityHandler = nil
        let remainingOut = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        if !remainingOut.isEmpty, let text = collector.appendStdout(remainingOut), !text.isEmpty {
            _ = channel.sendResponse(AgentVMVsockResponse(id: requestID, kind: .stdoutChunk, ok: true, text: text), streamID: streamID)
        }
        let remainingErr = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        if !remainingErr.isEmpty, let text = collector.appendStderr(remainingErr), !text.isEmpty {
            _ = channel.sendResponse(AgentVMVsockResponse(id: requestID, kind: .stderrChunk, ok: true, text: text), streamID: streamID)
        }

        if let nextCWD = (try? String(contentsOf: cwdTrackURL, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !nextCWD.isEmpty,
           FileManager.default.fileExists(atPath: nextCWD) {
            resolvedDir = nextCWD
            session.updateCWD(nextCWD)
        }
        try? FileManager.default.removeItem(at: cwdTrackURL)

        let finalOutput = collector.snapshot()
        let anyTruncated = finalOutput.stdoutTruncated || finalOutput.stderrTruncated
        return AgentVMVsockResponse(
            id: requestID,
            kind: wasCanceled ? .error : .result,
            ok: !wasCanceled,
            text: finalOutput.stdout,
            errorMessage: wasCanceled ? "Command canceled by user." : nil,
            metadata: [
                "exit_code": .int(Int(process.terminationStatus)),
                "stdout": .string(finalOutput.stdout),
                "stderr": .string(finalOutput.stderr),
                "truncated": .bool(anyTruncated),
                "stdout_truncated": .bool(finalOutput.stdoutTruncated),
                "stderr_truncated": .bool(finalOutput.stderrTruncated),
                "total_stdout_bytes": .int(finalOutput.totalStdoutBytes),
                "total_stderr_bytes": .int(finalOutput.totalStderrBytes),
                "capture_limit_bytes": .int(collector.maxCaptured),
                "timed_out": .bool(timedOut),
                "canceled": .bool(wasCanceled),
                "working_directory": .string(resolvedDir),
                "remote_started_at_ms": .int(Int(remoteStartedAtMs))
            ]
        )
    }

    // MARK: - Helpers

    private static func activeDisplayBounds() -> [(id: CGDirectDisplayID, bounds: CGRect)] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else {
            let mainID = CGMainDisplayID()
            return [(mainID, CGDisplayBounds(mainID))]
        }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &displays, &count) == .success else {
            let mainID = CGMainDisplayID()
            return [(mainID, CGDisplayBounds(mainID))]
        }
        return displays.prefix(Int(count)).map { ($0, CGDisplayBounds($0)) }
    }

    private static func eventFlags(for modifiers: [String]) -> CGEventFlags {
        var flags: CGEventFlags = []
        for mod in modifiers {
            switch mod.lowercased() {
            case "cmd", "command", "⌘": flags.insert(.maskCommand)
            case "shift", "⇧": flags.insert(.maskShift)
            case "alt", "opt", "option", "⌥": flags.insert(.maskAlternate)
            case "ctrl", "control", "⌃": flags.insert(.maskControl)
            default: break
            }
        }
        return flags
    }

    private static func virtualKeyCode(for key: String) -> CGKeyCode? {
        let table: [String: CGKeyCode] = [
            "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
            "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17,
            "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26,
            "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35,
            "return": 36, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43,
            "/": 44, "n": 45, "m": 46, ".": 47, "tab": 48, "space": 49, "`": 50,
            "backspace": 51, "escape": 53, "forwarddelete": 117,
            "f17": 64, "f18": 79, "f19": 80, "f20": 90,
            "f5": 96, "f6": 97, "f7": 98, "f3": 99, "f8": 100, "f9": 101,
            "f11": 103, "f13": 105, "f16": 106, "f14": 107, "f10": 109, "f12": 111, "f15": 113,
            "home": 115, "pageup": 116, "f4": 118, "end": 119, "f2": 120, "pagedown": 121, "f1": 122,
            "left": 123, "arrowleft": 123, "leftarrow": 123,
            "right": 124, "arrowright": 124, "rightarrow": 124,
            "down": 125, "arrowdown": 125, "downarrow": 125,
            "up": 126, "arrowup": 126, "uparrow": 126
        ]
        return table[key]
    }

    private static func performDragPolyline(
        requestID: String,
        waypoints: [GUIWaypoint],
        button: String,
        durationMs: Int,
        interpolation: String
    ) async -> AgentVMVsockResponse {
        guard AXIsProcessTrusted() else {
            return AgentVMVsockResponse(id: requestID, kind: .error, ok: false, errorMessage: "Accessibility permission is not granted on the remote Mac.")
        }
        let start = waypoints[0].cgPoint
        if let block = await MainActor.run(body: { inspectAntiSelfApproval(at: start) }) {
            return AgentVMVsockResponse(id: requestID, kind: .error, ok: false, errorMessage: block)
        }
        let sampled = GUIDragSplineInterpolator.interpolate(waypoints: waypoints, interpolation: interpolation, durationMs: durationMs)
        let end = (sampled.last ?? waypoints[waypoints.count - 1]).cgPoint
        let (downType, dragType, upType, cgButton): (CGEventType, CGEventType, CGEventType, CGMouseButton) = {
            switch button.lowercased() {
            case "right": return (.rightMouseDown, .rightMouseDragged, .rightMouseUp, .right)
            case "middle": return (.otherMouseDown, .otherMouseDragged, .otherMouseUp, .center)
            default: return (.leftMouseDown, .leftMouseDragged, .leftMouseUp, .left)
            }
        }()
        CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: start, mouseButton: cgButton)?.post(tap: .cghidEventTap)
        usleep(12_000)
        CGEvent(mouseEventSource: nil, mouseType: downType, mouseCursorPosition: start, mouseButton: cgButton)?.post(tap: .cghidEventTap)
        usleep(12_000)
        let steps = max(GUIDragSplineInterpolator.minimumSteps, sampled.count)
        let stepMicros = useconds_t(max(4_000, (durationMs * 1_000) / steps))
        for wp in sampled {
            CGEvent(mouseEventSource: nil, mouseType: dragType, mouseCursorPosition: wp.cgPoint, mouseButton: cgButton)?.post(tap: .cghidEventTap)
            usleep(stepMicros)
        }
        usleep(15_000)
        CGEvent(mouseEventSource: nil, mouseType: upType, mouseCursorPosition: end, mouseButton: cgButton)?.post(tap: .cghidEventTap)
        return AgentVMVsockResponse(id: requestID, kind: .result, ok: true, metadata: ["status": .string("dragged")])
    }

    private static func performMove(requestID: String, x: Double, y: Double, dwellMs: Int) async -> AgentVMVsockResponse {
        guard AXIsProcessTrusted() else {
            return AgentVMVsockResponse(id: requestID, kind: .error, ok: false, errorMessage: "Accessibility permission is not granted on the remote Mac.")
        }
        let point = CGPoint(x: x, y: y)
        guard activeDisplayBounds().contains(where: { $0.bounds.contains(point) }) else {
            return AgentVMVsockResponse(id: requestID, kind: .error, ok: false, errorMessage: "Target coordinates (\(Int(x)), \(Int(y))) are outside VM display bounds.")
        }
        if let block = await MainActor.run(body: { inspectAntiSelfApproval(at: point) }) {
            return AgentVMVsockResponse(id: requestID, kind: .error, ok: false, errorMessage: block)
        }
        CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
        if dwellMs > 0 { usleep(useconds_t(min(dwellMs, 3_000) * 1_000)) }
        return AgentVMVsockResponse(id: requestID, kind: .result, ok: true, metadata: ["status": .string("moved")])
    }

    private static func performMouseTransition(
        requestID: String,
        x: Double,
        y: Double,
        button: String,
        modifiers: [String],
        isDown: Bool
    ) async -> AgentVMVsockResponse {
        guard AXIsProcessTrusted() else {
            return AgentVMVsockResponse(id: requestID, kind: .error, ok: false, errorMessage: "Accessibility permission is not granted on the remote Mac.")
        }
        let point = CGPoint(x: x, y: y)
        if let block = await MainActor.run(body: { inspectAntiSelfApproval(at: point) }) {
            return AgentVMVsockResponse(id: requestID, kind: .error, ok: false, errorMessage: block)
        }
        let (evType, cgButton, buttonNumber): (CGEventType, CGMouseButton, Int64?) = {
            switch button.lowercased() {
            case "right": return (isDown ? .rightMouseDown : .rightMouseUp, .right, nil)
            case "middle": return (isDown ? .otherMouseDown : .otherMouseUp, .center, 2)
            default: return (isDown ? .leftMouseDown : .leftMouseUp, .left, nil)
            }
        }()
        if isDown {
            CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: cgButton)?.post(tap: .cghidEventTap)
            usleep(8_000)
        }
        guard let ev = CGEvent(mouseEventSource: nil, mouseType: evType, mouseCursorPosition: point, mouseButton: cgButton) else {
            return AgentVMVsockResponse(id: requestID, kind: .error, ok: false, errorMessage: "Unable to construct mouse transition event.")
        }
        ev.flags = eventFlags(for: modifiers)
        if let buttonNumber { ev.setIntegerValueField(.mouseEventButtonNumber, value: buttonNumber) }
        ev.post(tap: .cghidEventTap)
        return AgentVMVsockResponse(id: requestID, kind: .result, ok: true, metadata: ["status": .string(isDown ? "mouse_down" : "mouse_up")])
    }

    private static func performKeyTransition(requestID: String, key: String, isDown: Bool) async -> AgentVMVsockResponse {
        guard AXIsProcessTrusted() else {
            return AgentVMVsockResponse(id: requestID, kind: .error, ok: false, errorMessage: "Accessibility permission is not granted on the remote Mac.")
        }
        if let block = await MainActor.run(body: { inspectAntiSelfApproval(at: nil) }) {
            return AgentVMVsockResponse(id: requestID, kind: .error, ok: false, errorMessage: block)
        }
        let norm = GUIDestructiveShortcutClassifier.normalizeKey(key)
        guard let keyCode = virtualKeyCode(for: norm),
              let ev = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: isDown) else {
            return AgentVMVsockResponse(id: requestID, kind: .error, ok: false, errorMessage: "Unsupported key '\(key)'.")
        }
        ev.post(tap: .cghidEventTap)
        return AgentVMVsockResponse(id: requestID, kind: .result, ok: true, metadata: ["status": .string(isDown ? "key_down" : "key_up")])
    }

    private static func wakeDisplay() async {
        await Task.detached {
            var assertionID: IOPMAssertionID = 0
            _ = IOPMAssertionDeclareUserActivity(
                "Sherman St Remote Wake" as CFString,
                kIOPMUserActiveLocal,
                &assertionID
            )
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
            proc.arguments = ["-u", "-t", "3"]
            proc.standardInput = FileHandle.nullDevice
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            try? proc.run()
            // Don't block full 3s if the display wakes immediately; wait briefly for WindowServer.
            usleep(600_000)
        }.value

        if CGPreflightScreenCaptureAccess() {
            for _ in 0..<6 {
                if let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
                   !content.displays.isEmpty {
                    break
                }
                try? await Task.sleep(nanoseconds: 350_000_000)
            }
        }
    }

    private static func openSystemPrivacyPane(_ urlString: String) async {
        await Task.detached {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            proc.arguments = [urlString]
            proc.standardInput = FileHandle.nullDevice
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            try? proc.run()
            proc.waitUntilExit()
        }.value
    }

    private static func currentArchitecture() -> String {
        #if arch(arm64)
        return "arm64"
        #else
        return "x86_64"
        #endif
    }

    private static func currentLoad1m() -> Double {
        var averages = [Double](repeating: 0.0, count: 3)
        if getloadavg(&averages, 3) > 0 {
            return averages[0]
        }
        return 0.0
    }

    private static func currentMemoryUsedBytes() -> Int {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &stats) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics64(mach_host_self(), HOST_VM_INFO64, intPtr, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        let pageSize = UInt64(getpagesize())
        let usedPages = UInt64(stats.active_count) + UInt64(stats.wire_count) + UInt64(stats.compressor_page_count)
        return Int(min(UInt64(Int.max), usedPages * pageSize))
    }

    private static func currentPrimaryMACAddress() -> String {
        var ifaddrPointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPointer) == 0, let first = ifaddrPointer else {
            return ""
        }
        defer { freeifaddrs(ifaddrPointer) }

        var activeIPv4Interfaces = Set<String>()
        var candidates: [(name: String, mac: String, isUp: Bool)] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }
            guard let addr = current.pointee.ifa_addr else { continue }
            let name = String(cString: current.pointee.ifa_name)
            guard name.hasPrefix("en") else { continue }
            let family = Int32(addr.pointee.sa_family)
            let flags = Int32(current.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0 && (flags & IFF_RUNNING) != 0

            if family == AF_INET, isUp {
                var sin = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                if inet_ntop(AF_INET, &sin.sin_addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil {
                    let ip = buf.withUnsafeBufferPointer { ptr -> String in
                        ptr.baseAddress.map { String(cString: $0) } ?? ""
                    }
                    if !ip.isEmpty && !ip.hasPrefix("127.") && !ip.hasPrefix("169.254.") {
                        activeIPv4Interfaces.insert(name)
                    }
                }
            } else if family == AF_LINK {
                let rawPtr = UnsafeRawPointer(addr)
                let sdl = rawPtr.assumingMemoryBound(to: sockaddr_dl.self).pointee
                let alen = Int(sdl.sdl_alen)
                guard alen == 6 else { continue }
                let nlen = Int(sdl.sdl_nlen)
                let dataOffset = MemoryLayout<sockaddr_dl>.offset(of: \sockaddr_dl.sdl_data) ?? 8
                let macPtr = rawPtr.advanced(by: dataOffset + nlen).assumingMemoryBound(to: UInt8.self)
                let bytes = (0..<6).map { macPtr[$0] }
                if bytes.allSatisfy({ $0 == 0 }) || bytes.allSatisfy({ $0 == 0xFF }) { continue }
                if bytes == [0x02, 0x00, 0x00, 0x00, 0x00, 0x00] { continue }
                let mac = bytes.map { String(format: "%02X", $0) }.joined(separator: ":")
                candidates.append((name: name, mac: mac, isUp: isUp))
            }
        }

        // 1. Prefer an en* interface that actually has an active IPv4 address.
        for preferred in ["en0", "en1"] {
            if activeIPv4Interfaces.contains(preferred),
               let hit = candidates.first(where: { $0.name == preferred }) {
                return hit.mac
            }
        }
        if let activeHit = candidates.first(where: { activeIPv4Interfaces.contains($0.name) }) {
            return activeHit.mac
        }
        // 2. If getifaddrs redacted the MAC on an active IPv4 interface, read it via /sbin/ifconfig.
        for iface in (["en0", "en1"] + activeIPv4Interfaces.sorted()) where activeIPv4Interfaces.contains(iface) {
            if let mac = readMACFromIfconfig(interface: iface) {
                return mac
            }
        }
        // 3. Fallback to any valid en* link address.
        for preferred in ["en0", "en1"] {
            if let hit = candidates.first(where: { $0.name == preferred && $0.isUp }) {
                return hit.mac
            }
        }
        return candidates.first?.mac ?? ""
    }

    private static func readMACFromIfconfig(interface: String) -> String? {
        let proc = Process()
        let pipe = Pipe()
        proc.executableURL = URL(fileURLWithPath: "/sbin/ifconfig")
        proc.arguments = [interface]
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            guard let output = String(data: data, encoding: .utf8) else { return nil }
            for line in output.split(separator: "\n") {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("ether ") {
                    let raw = trimmed.dropFirst("ether ".count).trimmingCharacters(in: .whitespaces).uppercased()
                    if raw.count == 17 && raw != "00:00:00:00:00:00" && raw != "02:00:00:00:00:00" && raw != "FF:FF:FF:FF:FF:FF" {
                        return raw
                    }
                }
            }
        } catch {
            return nil
        }
        return nil
    }
}

final class MacVideoStreamController: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    static let shared = MacVideoStreamController()

    private static let h264Magic: [UInt8] = [0x48, 0x32, 0x36, 0x34] // "H264"

    private let lock = NSLock()
    private let sampleQueue = DispatchQueue(label: "shermanst.guest.scstream.video", qos: .userInitiated)
    private var generation: UInt64 = 0
    private var startupTask: Task<Void, Never>?
    private var fallbackTask: Task<Void, Never>?
    private var activeStream: SCStream?
    private var compressionSession: VTCompressionSession?
    private var activeChannel: GuestVsockChannel?
    private var logicalWidth: Int = 1440
    private var logicalHeight: Int = 900
    private var targetFPS: Int = 30
    private var needsKeyframe: Bool = true
    private var sequence: UInt32 = 0

    func start(channel: GuestVsockChannel, fps: Int, maxWidth: Int, quality: Int) {
        stop()
        let clampedFPS = min(max(5, fps), 60)
        let clampedMaxWidth = min(max(320, maxWidth), 2560)
        let clampedQuality = min(max(25, quality), 95)

        lock.lock()
        generation &+= 1
        let currentGen = generation
        activeChannel = channel
        targetFPS = clampedFPS
        needsKeyframe = true
        lock.unlock()

        let task = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            let startedHardware = await self.startHardwareH264Stream(
                generation: currentGen,
                channel: channel,
                fps: clampedFPS,
                maxWidth: clampedMaxWidth,
                quality: clampedQuality
            )
            if !startedHardware && !Task.isCancelled {
                self.startJPEGFallbackLoop(
                    generation: currentGen,
                    channel: channel,
                    fps: min(clampedFPS, 20),
                    maxWidth: min(clampedMaxWidth, 1280),
                    quality: clampedQuality
                )
            }
        }

        lock.lock()
        startupTask = task
        lock.unlock()
    }

    func stop() {
        lock.lock()
        generation &+= 1
        let existingStartup = startupTask
        let existingFallback = fallbackTask
        let existingStream = activeStream
        let existingSession = compressionSession
        startupTask = nil
        fallbackTask = nil
        activeStream = nil
        compressionSession = nil
        activeChannel = nil
        lock.unlock()

        existingStartup?.cancel()
        existingFallback?.cancel()
        if let existingStream {
            Task.detached {
                try? await existingStream.stopCapture()
            }
        }
        if let existingSession {
            VTCompressionSessionInvalidate(existingSession)
        }
    }

    private func isCurrentGeneration(_ gen: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return generation == gen
    }

    private func nextSequence() -> UInt32 {
        lock.lock()
        defer { lock.unlock() }
        sequence &+= 1
        return sequence
    }

    private func startHardwareH264Stream(
        generation gen: UInt64,
        channel: GuestVsockChannel,
        fps: Int,
        maxWidth: Int,
        quality: Int
    ) async -> Bool {
        guard CGPreflightScreenCaptureAccess() else { return false }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard !Task.isCancelled, isCurrentGeneration(gen),
                  let display = content.displays.first else {
                return false
            }

            let ownPID = ProcessInfo.processInfo.processIdentifier
            let ownBundle = Bundle.main.bundleIdentifier?.lowercased()
            let excluded = content.windows.filter { window in
                guard let app = window.owningApplication else { return false }
                if app.processID == ownPID { return true }
                let bundle = app.bundleIdentifier.lowercased()
                if let ownBundle, bundle == ownBundle { return true }
                return AntiSelfApprovalEvaluator.protectedSystemBundleIdentifiers.contains(bundle)
            }

            let filter = SCContentFilter(display: display, excludingWindows: excluded)
            let dispLogicalW = max(1, display.width)
            let dispLogicalH = max(1, display.height)
            let encodeWidth = max(320, min(maxWidth, dispLogicalW) & ~1)
            let encodeHeight = max(2, Int(round(Double(dispLogicalH) * Double(encodeWidth) / Double(dispLogicalW))) & ~1)

            guard let session = createH264CompressionSession(
                width: Int32(encodeWidth),
                height: Int32(encodeHeight),
                fps: fps,
                quality: quality
            ) else {
                return false
            }

            let config = SCStreamConfiguration()
            config.width = encodeWidth
            config.height = encodeHeight
            config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
            config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            config.queueDepth = 3
            config.showsCursor = true
            config.capturesAudio = false

            let stream = SCStream(filter: filter, configuration: config, delegate: self)
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)

            let registered = lock.withLock { () -> Bool in
                guard self.generation == gen else {
                    return false
                }
                self.logicalWidth = dispLogicalW
                self.logicalHeight = dispLogicalH
                self.compressionSession = session
                self.activeStream = stream
                self.activeChannel = channel
                self.needsKeyframe = true
                return true
            }
            guard registered else {
                VTCompressionSessionInvalidate(session)
                return false
            }

            try await stream.startCapture()
            return true
        } catch {
            let staleSession: VTCompressionSession? = lock.withLock {
                guard self.generation == gen else { return nil }
                let existing = self.compressionSession
                self.compressionSession = nil
                self.activeStream = nil
                return existing
            }
            if let staleSession {
                VTCompressionSessionInvalidate(staleSession)
            }
            return false
        }
    }

    private func createH264CompressionSession(
        width: Int32,
        height: Int32,
        fps: Int,
        quality: Int
    ) -> VTCompressionSession? {
        var sessionOut: VTCompressionSession?
        let encoderSpec: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true
        ]
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: width,
            height: height,
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: encoderSpec as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &sessionOut
        )
        guard status == noErr, let session = sessionOut else {
            return nil
        }

        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_Main_AutoLevel)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: (fps * 2) as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: 2.0 as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: fps as CFNumber)

        let targetBitrate = max(1_500_000, min(8_000_000, quality * 60_000))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: targetBitrate as CFNumber)
        let bytesPerSec = max(250_000, (targetBitrate / 8) * 2)
        let dataRateLimits: [CFNumber] = [bytesPerSec as CFNumber, 1.0 as CFNumber]
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits, value: dataRateLimits as CFArray)

        VTCompressionSessionPrepareToEncodeFrames(session)
        return session
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, CMSampleBufferIsValid(sampleBuffer) else { return }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
           let rawStatus = attachments.first?[.status] as? Int,
           let frameStatus = SCFrameStatus(rawValue: rawStatus),
           frameStatus != .complete {
            return
        }

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        lock.lock()
        guard let session = compressionSession,
              let channel = activeChannel,
              activeStream === stream else {
            lock.unlock()
            return
        }
        let gen = generation
        let dispW = logicalWidth
        let dispH = logicalHeight
        let fps = targetFPS
        let forceKey = needsKeyframe
        if needsKeyframe {
            needsKeyframe = false
        }
        lock.unlock()

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let duration = CMTime(value: 1, timescale: CMTimeScale(max(1, fps)))
        let frameProps: CFDictionary? = forceKey
            ? ([kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary)
            : nil

        _ = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: pts,
            duration: duration,
            frameProperties: frameProps,
            infoFlagsOut: nil
        ) { [weak self] status, _, encodedSampleBuffer in
            guard status == noErr,
                  let encodedSampleBuffer,
                  let self,
                  self.isCurrentGeneration(gen) else {
                return
            }
            self.emitEncodedH264Sample(
                encodedSampleBuffer,
                logicalWidth: dispW,
                logicalHeight: dispH,
                channel: channel
            )
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        lock.lock()
        let isCurrent = (activeStream === stream)
        let gen = generation
        let channel = activeChannel
        let fps = targetFPS
        if isCurrent {
            if let session = compressionSession {
                VTCompressionSessionInvalidate(session)
                compressionSession = nil
            }
            activeStream = nil
        }
        lock.unlock()

        if isCurrent, let channel {
            startJPEGFallbackLoop(generation: gen, channel: channel, fps: min(fps, 15), maxWidth: 1280, quality: 65)
        }
    }

    private func emitEncodedH264Sample(
        _ sampleBuffer: CMSampleBuffer,
        logicalWidth: Int,
        logicalHeight: Int,
        channel: GuestVsockChannel
    ) {
        guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
        let totalLength = CMBlockBufferGetDataLength(blockBuffer)
        guard totalLength > 0 else { return }

        let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]]
        let notSync = (attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false
        let isKeyframe = !notSync

        var spsData = Data()
        var ppsData = Data()
        if isKeyframe, let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer) {
            var spsPtr: UnsafePointer<UInt8>?
            var spsSize: Int = 0
            var ppsPtr: UnsafePointer<UInt8>?
            var ppsSize: Int = 0
            let spsStatus = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                formatDesc,
                parameterSetIndex: 0,
                parameterSetPointerOut: &spsPtr,
                parameterSetSizeOut: &spsSize,
                parameterSetCountOut: nil,
                nalUnitHeaderLengthOut: nil
            )
            let ppsStatus = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                formatDesc,
                parameterSetIndex: 1,
                parameterSetPointerOut: &ppsPtr,
                parameterSetSizeOut: &ppsSize,
                parameterSetCountOut: nil,
                nalUnitHeaderLengthOut: nil
            )
            if spsStatus == noErr, ppsStatus == noErr,
               let spsPtr, let ppsPtr,
               spsSize > 0, spsSize <= Int(UInt16.max),
               ppsSize > 0, ppsSize <= Int(UInt16.max) {
                spsData = Data(bytes: spsPtr, count: spsSize)
                ppsData = Data(bytes: ppsPtr, count: ppsSize)
            } else {
                return
            }
        }

        var avccData = Data(count: totalLength)
        let copyStatus = avccData.withUnsafeMutableBytes { rawBuf -> OSStatus in
            guard let base = rawBuf.baseAddress else { return -1 }
            return CMBlockBufferCopyDataBytes(blockBuffer, atOffset: 0, dataLength: totalLength, destination: base)
        }
        guard copyStatus == kCMBlockBufferNoErr else { return }

        let totalPayloadSize = 8 + 9 + spsData.count + ppsData.count + avccData.count
        guard totalPayloadSize <= AgentVMVsockFrameCodec.maximumPayloadBytes else { return }

        let seq = nextSequence()
        var payload = Data(capacity: totalPayloadSize)
        let w = UInt16(clamping: logicalWidth)
        let h = UInt16(clamping: logicalHeight)
        payload.append(UInt8((w >> 8) & 0xFF))
        payload.append(UInt8(w & 0xFF))
        payload.append(UInt8((h >> 8) & 0xFF))
        payload.append(UInt8(h & 0xFF))
        payload.append(UInt8((seq >> 24) & 0xFF))
        payload.append(UInt8((seq >> 16) & 0xFF))
        payload.append(UInt8((seq >> 8) & 0xFF))
        payload.append(UInt8(seq & 0xFF))

        payload.append(contentsOf: Self.h264Magic)
        payload.append(isKeyframe ? 0x01 : 0x00)
        let spsLen = UInt16(spsData.count)
        let ppsLen = UInt16(ppsData.count)
        payload.append(UInt8((spsLen >> 8) & 0xFF))
        payload.append(UInt8(spsLen & 0xFF))
        payload.append(UInt8((ppsLen >> 8) & 0xFF))
        payload.append(UInt8(ppsLen & 0xFF))
        payload.append(spsData)
        payload.append(ppsData)
        payload.append(avccData)

        if !channel.sendV2Frame(AgentVMFrame(kind: .videoFrame, streamID: 0, payload: payload)) {
            stop()
        }
    }

    private func startJPEGFallbackLoop(
        generation gen: UInt64,
        channel: GuestVsockChannel,
        fps: Int,
        maxWidth: Int,
        quality: Int
    ) {
        let intervalNS = UInt64(max(50_000_000, 1_000_000_000 / max(1, fps)))
        let compression = min(max(0.25, Double(quality) / 100.0), 0.90)
        let task = Task.detached(priority: .userInitiated) { [weak self] in
            var lastHash: Data?
            var lastSentAt = Date.distantPast
            while !Task.isCancelled {
                guard let self, self.isCurrentGeneration(gen) else { break }
                let tickStart = CFAbsoluteTimeGetCurrent()
                if let frame = await Self.captureVideoFrame(maxWidth: maxWidth, compression: compression) {
                    let digest = Data(Insecure.MD5.hash(data: frame.jpeg))
                    let now = Date()
                    if digest != lastHash || now.timeIntervalSince(lastSentAt) >= 3.0 {
                        lastHash = digest
                        lastSentAt = now
                        let seq = self.nextSequence()
                        var payload = Data(capacity: 8 + frame.jpeg.count)
                        let w = UInt16(clamping: frame.logicalWidth)
                        let h = UInt16(clamping: frame.logicalHeight)
                        payload.append(UInt8((w >> 8) & 0xFF))
                        payload.append(UInt8(w & 0xFF))
                        payload.append(UInt8((h >> 8) & 0xFF))
                        payload.append(UInt8(h & 0xFF))
                        payload.append(UInt8((seq >> 24) & 0xFF))
                        payload.append(UInt8((seq >> 16) & 0xFF))
                        payload.append(UInt8((seq >> 8) & 0xFF))
                        payload.append(UInt8(seq & 0xFF))
                        payload.append(frame.jpeg)
                        if payload.count <= AgentVMVsockFrameCodec.maximumPayloadBytes {
                            if !channel.sendV2Frame(AgentVMFrame(kind: .videoFrame, streamID: 0, payload: payload)) {
                                break
                            }
                        }
                    }
                } else {
                    try? await Task.sleep(nanoseconds: 250_000_000)
                }
                let elapsedNS = UInt64(max(0.0, (CFAbsoluteTimeGetCurrent() - tickStart) * 1_000_000_000.0))
                if elapsedNS < intervalNS {
                    try? await Task.sleep(nanoseconds: intervalNS - elapsedNS)
                }
            }
        }
        lock.lock()
        if generation == gen {
            fallbackTask = task
        } else {
            task.cancel()
        }
        lock.unlock()
    }

    private static func captureVideoFrame(maxWidth: Int, compression: Double) async -> (logicalWidth: Int, logicalHeight: Int, jpeg: Data)? {
        guard CGPreflightScreenCaptureAccess() else { return nil }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let display = content.displays.first else { return nil }
            let ownPID = ProcessInfo.processInfo.processIdentifier
            let ownBundle = Bundle.main.bundleIdentifier?.lowercased()
            let excluded = content.windows.filter { window in
                guard let app = window.owningApplication else { return false }
                if app.processID == ownPID { return true }
                let bundle = app.bundleIdentifier.lowercased()
                if let ownBundle, bundle == ownBundle { return true }
                return AntiSelfApprovalEvaluator.protectedSystemBundleIdentifiers.contains(bundle)
            }
            let filter = SCContentFilter(display: display, excludingWindows: excluded)
            let logicalWidth = max(1, display.width)
            let logicalHeight = max(1, display.height)
            let clampedWidth = min(max(320, maxWidth), logicalWidth)
            let targetHeight = max(2, Int(round(Double(logicalHeight) * Double(clampedWidth) / Double(logicalWidth))) & ~1)

            let config = SCStreamConfiguration()
            config.width = clampedWidth
            config.height = targetHeight
            config.showsCursor = true
            config.capturesAudio = false

            let cgImage = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            let rep = NSBitmapImageRep(cgImage: cgImage)
            guard let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: compression]),
                  !jpeg.isEmpty,
                  jpeg.count <= AgentVMVsockFrameCodec.maximumPayloadBytes - 8 else {
                return nil
            }
            return (logicalWidth, logicalHeight, jpeg)
        } catch {
            return nil
        }
    }
}
