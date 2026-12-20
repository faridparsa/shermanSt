import AppKit
import ApplicationServices
import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import ScreenCaptureKit
import ShermanStCore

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

    func unregisterProcess(for operationID: String) {
        lock.lock()
        activeProcesses.removeValue(forKey: operationID)
        lock.unlock()
    }

    func cancelProcess(operationID: String) {
        lock.lock()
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
                case .rpcResponse, .rpcEvent, .fileAck:
                    continue
                }
            }
        }
    }

    static func buildHelloMetadata(session: GuestAgentSessionState) async -> [String: AgentVMJSONValue] {
        let bounds = activeDisplayBounds().first?.bounds ?? CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let axTrusted = AXIsProcessTrusted()
        let screenOK = CGPreflightScreenCaptureAccess()
        return [
            "status": .string("ready"),
            "protocol_version": .int(2),
            "platform": .string("macos"),
            "os": .string("macOS \(ProcessInfo.processInfo.operatingSystemVersionString)"),
            "arch": .string("arm64"),
            "hostname": .string(Host.current().localizedName ?? ProcessInfo.processInfo.hostName),
            "pinned_root_realpath": .string(session.pinnedFS.rootPath),
            "cwd": .string(session.cwd()),
            "has_display": .bool(bounds.width > 0 && bounds.height > 0),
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
                    screen: screenOK,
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
            let bounds = activeDisplayBounds().first?.bounds ?? .zero
            let meta: [String: AgentVMJSONValue] = [
                "os": .string(ProcessInfo.processInfo.operatingSystemVersionString),
                "arch": .string("arm64"),
                "hostname": .string(Host.current().localizedName ?? ProcessInfo.processInfo.hostName),
                "cwd": .string(session.cwd()),
                "pinned_root_realpath": .string(session.pinnedFS.rootPath),
                "cpu_count": .int(ProcessInfo.processInfo.activeProcessorCount),
                "mem_total_bytes": .int(Int(ProcessInfo.processInfo.physicalMemory)),
                "disk_total_bytes": .int(diskTotal),
                "disk_free_bytes": .int(diskFree),
                "uptime_seconds": .double(ProcessInfo.processInfo.systemUptime),
                "has_display": .bool(bounds.width > 0 && bounds.height > 0),
                "logical_width": .int(Int(bounds.width)),
                "logical_height": .int(Int(bounds.height))
            ]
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
            do {
                let res = try session.pinnedFS.readFile(relPath)
                return AgentVMVsockResponse(id: request.id, kind: .result, ok: true, text: res.base64, metadata: res.metadata)
            } catch {
                return AgentVMVsockResponse(id: request.id, kind: .error, ok: false, errorMessage: error.localizedDescription)
            }

        case "file.write":
            guard let relPath = request.arguments["path"]?.stringValue,
                  let content = request.arguments["content"]?.stringValue else {
                return AgentVMVsockResponse(id: request.id, kind: .error, ok: false, errorMessage: "file.write requires path and content.")
            }
            do {
                let meta = try session.pinnedFS.writeFileAtomic(relPath, data: Data(content.utf8))
                return AgentVMVsockResponse(id: request.id, kind: .result, ok: true, text: "written", metadata: meta)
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
                    metadata: ["transfer_id": .string(transferID), "stream_id": .int(Int(xStreamID)), "total_bytes": .int(Int(totalSize))]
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
            let maxWidth = min(max(320, request.arguments["max_width"]?.intValue ?? 1280), 1920)
            let format = request.arguments["format"]?.stringValue == "png" ? "png" : "jpeg"
            return await captureScreen(requestID: request.id, displayID: displayID, maxWidth: maxWidth, format: format)

        case "gui.click":
            guard let x = request.arguments["x"]?.doubleValue,
                  let y = request.arguments["y"]?.doubleValue else {
                return AgentVMVsockResponse(id: request.id, kind: .error, ok: false, errorMessage: "gui.click requires numeric x and y.")
            }
            let button = request.arguments["button"]?.stringValue ?? "left"
            let modifiers = request.arguments["modifiers"]?.arrayValue?.compactMap(\.stringValue) ?? []
            return await performClick(requestID: request.id, x: x, y: y, button: button, modifiers: modifiers)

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
                if let layer = info[kCGWindowLayer as String] as? Int, layer < 0 { continue }
                if let alpha = info[kCGWindowAlpha as String] as? Double, alpha <= 0.01 { continue }
                guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                      let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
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
                if let layer = info[kCGWindowLayer as String] as? Int, layer < 0 { continue }
                if let alpha = info[kCGWindowAlpha as String] as? Double, alpha <= 0.01 { continue }
                guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                      let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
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
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            let chosenDisplay = displayID.flatMap { targetID in
                content.displays.first { $0.displayID == CGDirectDisplayID(targetID) }
            } ?? content.displays.first

            guard let display = chosenDisplay else {
                return AgentVMVsockResponse(id: requestID, kind: .error, ok: false, errorMessage: "No active VM display found.")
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
            let clampedWidth = min(max(320, maxWidth), logicalWidth)
            let targetHeight = max(1, Int(round(Double(logicalHeight) * Double(clampedWidth) / Double(logicalWidth))))

            let config = SCStreamConfiguration()
            config.width = clampedWidth
            config.height = targetHeight
            config.showsCursor = true
            config.capturesAudio = false

            let selectedDisplayID = display.displayID
            let excludedCount = excluded.count
            let cgImage = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            let scaleFactor = await MainActor.run {
                NSScreen.screens.first {
                    ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == selectedDisplayID
                }?.backingScaleFactor ?? 2.0
            }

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

        let (downType, upType, cgButton, clicks): (CGEventType, CGEventType, CGMouseButton, Int) = {
            switch button {
            case "right": return (.rightMouseDown, .rightMouseUp, .right, 1)
            case "double": return (.leftMouseDown, .leftMouseUp, .left, 2)
            default: return (.leftMouseDown, .leftMouseUp, .left, 1)
            }
        }()

        for clickIndex in 1...clicks {
            guard let down = CGEvent(mouseEventSource: nil, mouseType: downType, mouseCursorPosition: point, mouseButton: cgButton),
                  let up = CGEvent(mouseEventSource: nil, mouseType: upType, mouseCursorPosition: point, mouseButton: cgButton) else {
                return AgentVMVsockResponse(id: requestID, kind: .error, ok: false, errorMessage: "Unable to construct mouse click event.")
            }
            down.flags = flags
            up.flags = flags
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
        let wrappedCommand = "\(command)\n__sherman_ec=$?\npwd > '\(escapedTrack)'\nexit $__sherman_ec"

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
            private let maxCaptured = 128 * 1024

            func appendStdout(_ chunk: Data) -> String? {
                lock.lock()
                defer { lock.unlock() }
                if stdoutData.count < maxCaptured {
                    stdoutData.append(chunk.prefix(maxCaptured - stdoutData.count))
                }
                return String(data: chunk, encoding: .utf8)
            }

            func appendStderr(_ chunk: Data) -> String? {
                lock.lock()
                defer { lock.unlock() }
                if stderrData.count < maxCaptured {
                    stderrData.append(chunk.prefix(maxCaptured - stderrData.count))
                }
                return String(data: chunk, encoding: .utf8)
            }

            func snapshot() -> (stdout: String, stderr: String) {
                lock.lock()
                defer { lock.unlock() }
                return (
                    String(data: stdoutData, encoding: .utf8) ?? "",
                    String(data: stderrData, encoding: .utf8) ?? ""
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
        session.unregisterProcess(for: requestID)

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
        return AgentVMVsockResponse(
            id: requestID,
            kind: .result,
            ok: !timedOut && process.terminationStatus == 0,
            text: finalOutput.stdout,
            metadata: [
                "exit_code": .int(Int(process.terminationStatus)),
                "stdout": .string(finalOutput.stdout),
                "stderr": .string(finalOutput.stderr),
                "timed_out": .bool(timedOut),
                "working_directory": .string(resolvedDir)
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
}
