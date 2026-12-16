import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import Foundation
import ScreenCaptureKit
import ShermanStCore

final class GuestVsockChannel: @unchecked Sendable {
    private let fd: Int32
    private let writeLock = NSLock()

    init(fd: Int32) {
        self.fd = fd
    }

    func readRequest() -> Result<AgentVMVsockRequest, AgentVMVsockFrameError> {
        switch readExact(count: AgentVMVsockFrameCodec.headerByteCount) {
        case .failure(let error):
            return .failure(error)
        case .success(let header):
            switch AgentVMVsockFrameCodec.payloadLength(fromHeader: header) {
            case .failure(let error):
                return .failure(error)
            case .success(let length):
                switch readExact(count: length) {
                case .failure(let error):
                    return .failure(error)
                case .success(let payload):
                    return AgentVMVsockFrameCodec.decodePayload(AgentVMVsockRequest.self, from: payload)
                }
            }
        }
    }

    func sendResponse(_ response: AgentVMVsockResponse) -> Bool {
        guard case .success(let frame) = AgentVMVsockFrameCodec.encodeFrame(response) else {
            return false
        }
        return writeAll(frame)
    }

    private func readExact(count: Int) -> Result<Data, AgentVMVsockFrameError> {
        var buffer = Data(count: count)
        var offset = 0
        while offset < count {
            let bytesRead: Int = buffer.withUnsafeMutableBytes { rawBuffer in
                guard let base = rawBuffer.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                    return -1
                }
                return Darwin.read(fd, base.advanced(by: offset), count - offset)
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
                return Darwin.write(fd, base.advanced(by: offset), total - offset)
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

enum GuestAgentRuntime {
    static func serve(fd: Int32) async {
        let channel = GuestVsockChannel(fd: fd)
        while true {
            let readResult = channel.readRequest()
            switch readResult {
            case .failure:
                return
            case .success(let request):
                let response = await handle(request: request, channel: channel)
                if !channel.sendResponse(response) {
                    return
                }
            }
        }
    }

    static func handle(request: AgentVMVsockRequest, channel: GuestVsockChannel) async -> AgentVMVsockResponse {
        switch request.method {
        case "ping", "status":
            let bounds = activeDisplayBounds().first?.bounds ?? CGRect(x: 0, y: 0, width: 1920, height: 1080)
            let meta: [String: AgentVMJSONValue] = [
                "status": .string("ready"),
                "accessibility_granted": .bool(AXIsProcessTrusted()),
                "screen_recording_granted": .bool(CGPreflightScreenCaptureAccess()),
                "logical_width": .int(Int(bounds.width)),
                "logical_height": .int(Int(bounds.height)),
                "guest_pid": .int(Int(ProcessInfo.processInfo.processIdentifier)),
                "os_version": .string(ProcessInfo.processInfo.operatingSystemVersionString)
            ]
            return AgentVMVsockResponse(id: request.id, kind: .result, ok: true, text: "ready", metadata: meta)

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
                command: command,
                workingDirectory: workingDirectory,
                timeoutSeconds: timeoutSeconds,
                loadUserZshStartupFiles: loadStartup,
                forwardSSHAuthSock: forwardSSH,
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

    // MARK: - Guest Anti-Self-Approval Inspection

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
        for char in text {
            if char == "\n" || char == "\r" || char == "\r\n" {
                guard let down = CGEvent(keyboardEventSource: source, virtualKey: 36, keyDown: true),
                      let up = CGEvent(keyboardEventSource: source, virtualKey: 36, keyDown: false) else {
                    return AgentVMVsockResponse(id: requestID, kind: .error, ok: false, errorMessage: "Unable to construct Return key event.")
                }
                down.flags = []
                up.flags = []
                down.post(tap: .cghidEventTap)
                usleep(4_000)
                up.post(tap: .cghidEventTap)
                usleep(6_000)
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
                usleep(4_000)
                up.post(tap: .cghidEventTap)
                usleep(6_000)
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
            usleep(4_000)
            up.post(tap: .cghidEventTap)
            usleep(6_000)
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
        command: String,
        workingDirectory: String?,
        timeoutSeconds: Int,
        loadUserZshStartupFiles: Bool,
        forwardSSHAuthSock: Bool,
        channel: GuestVsockChannel
    ) async -> AgentVMVsockResponse {
        let resolvedDir: String
        if let workingDirectory, !workingDirectory.isEmpty {
            resolvedDir = workingDirectory
        } else {
            resolvedDir = FileManager.default.homeDirectoryForCurrentUser.path
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = loadUserZshStartupFiles ? ["-c", command] : ["-f", "-c", command]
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
                ))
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
                ))
            }
        }

        do {
            try process.run()
        } catch {
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            return AgentVMVsockResponse(id: requestID, kind: .error, ok: false, errorMessage: "Failed to run command in VM: \(error.localizedDescription)")
        }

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

        stdoutPipe.fileHandleForReading.readabilityHandler = nil
        stderrPipe.fileHandleForReading.readabilityHandler = nil
        let remainingOut = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        if !remainingOut.isEmpty, let text = collector.appendStdout(remainingOut), !text.isEmpty {
            _ = channel.sendResponse(AgentVMVsockResponse(id: requestID, kind: .stdoutChunk, ok: true, text: text))
        }
        let remainingErr = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        if !remainingErr.isEmpty, let text = collector.appendStderr(remainingErr), !text.isEmpty {
            _ = channel.sendResponse(AgentVMVsockResponse(id: requestID, kind: .stderrChunk, ok: true, text: text))
        }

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
            "left": 123, "right": 124, "down": 125, "up": 126
        ]
        return table[key]
    }
}
