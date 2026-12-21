import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import Foundation
import ImageIO
import ScreenCaptureKit
import ShermanStCore
import UniformTypeIdentifiers

/// Dynamic `dlopen`/`dlsym` bridge to private macOS SkyLight, ProcessManager, and Accessibility
/// SPIs that enable zero-interruption background app control (no physical cursor warp, no
/// foreground focus steal, no Space switching).
///
/// Every symbol is resolved dynamically at runtime. If Apple removes or renames a symbol on a
/// future macOS build, `SkyLightSPI.shared.isBackgroundInputAvailable` becomes `false` and the
/// caller fails closed instead of silently hijacking the user's mouse and keyboard.
final class SkyLightSPI: @unchecked Sendable {
    static let shared = SkyLightSPI()

    struct ProcessSerialNumber {
        var highLongOfPSN: UInt32 = 0
        var lowLongOfPSN: UInt32 = 0

        var isZero: Bool { highLongOfPSN == 0 && lowLongOfPSN == 0 }

        static func == (lhs: ProcessSerialNumber, rhs: ProcessSerialNumber) -> Bool {
            lhs.highLongOfPSN == rhs.highLongOfPSN && lhs.lowLongOfPSN == rhs.lowLongOfPSN
        }
    }

    private typealias SLSMainConnectionIDFn = @convention(c) () -> Int32
    private typealias SLPSPostEventRecordToFn = @convention(c) (UnsafeMutableRawPointer, UnsafeMutablePointer<UInt8>) -> Int32
    private typealias SLPSGetFrontProcessFn = @convention(c) (UnsafeMutableRawPointer) -> Int32
    private typealias SLEventPostToPidFn = @convention(c) (pid_t, CGEvent?) -> Void
    private typealias SLSHWCaptureWindowListFn = @convention(c) (Int32, UnsafePointer<CGWindowID>, Int32, UInt32) -> Unmanaged<CFArray>?
    private typealias GetProcessForPIDFn = @convention(c) (pid_t, UnsafeMutableRawPointer) -> Int32
    private typealias AXUIElementGetWindowFn = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError

    private let skyLightHandle: UnsafeMutableRawPointer?
    private let appServicesHandle: UnsafeMutableRawPointer?

    private let mainConnectionIDFn: SLSMainConnectionIDFn?
    private let postEventRecordToFn: SLPSPostEventRecordToFn?
    private let getFrontProcessFn: SLPSGetFrontProcessFn?
    private let eventPostToPidFn: SLEventPostToPidFn?
    private let hwCaptureWindowListFn: SLSHWCaptureWindowListFn?
    private let getProcessForPIDFn: GetProcessForPIDFn?
    private let axUIElementGetWindowFn: AXUIElementGetWindowFn?

    /// Serializes synthetic focus-bursts per target PID so concurrent calls don't interleave.
    private let pidLocksGuard = NSLock()
    private var pidLocks: [pid_t: NSLock] = [:]

    /// Rate-limits `AXManualAccessibility` / `AXEnhancedUserInterface` writes per PID (>2.5s)
    /// so we never reset Chromium's 2.0-second lazy accessibility tree build timer.
    private let axPrimeLock = NSLock()
    private var lastAXPrimeByPID: [pid_t: Date] = [:]

    private let mouseEventNumberLock = NSLock()
    private var mouseEventNumberCounter: Int64 = 1

    /// CGEvent integer field 51 carries target CGWindowID for background scroll events (fields 91/92 are stripped on scroll).
    private static let scrollTargetWindowField = CGEventField(rawValue: 51)!
    private static let mouseWindowUnderPointerField = CGEventField(rawValue: 91)!
    private static let mouseWindowUnderPointerThatCanHandleField = CGEventField(rawValue: 92)!

    private func nextMouseEventNumber() -> Int64 {
        mouseEventNumberLock.lock()
        defer { mouseEventNumberLock.unlock() }
        let current = mouseEventNumberCounter
        mouseEventNumberCounter &+= 1
        return current
    }

    private init() {
        let slHandle = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
        let asHandle = dlopen("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices", RTLD_LAZY)
        self.skyLightHandle = slHandle
        self.appServicesHandle = asHandle

        func resolve<T>(_ handle: UnsafeMutableRawPointer?, _ name: String) -> T? {
            guard let handle, let sym = dlsym(handle, name) else { return nil }
            return unsafeBitCast(sym, to: T.self)
        }

        self.mainConnectionIDFn = resolve(slHandle, "SLSMainConnectionID")
        self.postEventRecordToFn = resolve(slHandle, "SLPSPostEventRecordTo")
        self.getFrontProcessFn = resolve(slHandle, "_SLPSGetFrontProcess") ?? resolve(slHandle, "SLPSGetFrontProcess")
        self.eventPostToPidFn = resolve(slHandle, "SLEventPostToPid")
        self.hwCaptureWindowListFn = resolve(slHandle, "SLSHWCaptureWindowList")
        self.getProcessForPIDFn = resolve(asHandle, "GetProcessForPID")
        self.axUIElementGetWindowFn = resolve(asHandle, "_AXUIElementGetWindow")
    }

    var isBackgroundInputAvailable: Bool {
        postEventRecordToFn != nil && getProcessForPIDFn != nil
    }

    var isHardwareWindowCaptureAvailable: Bool {
        mainConnectionIDFn != nil && hwCaptureWindowListFn != nil
    }

    private func lock(for pid: pid_t) -> NSLock {
        pidLocksGuard.lock()
        defer { pidLocksGuard.unlock() }
        if let existing = pidLocks[pid] {
            return existing
        }
        let created = NSLock()
        pidLocks[pid] = created
        return created
    }

    func psn(for pid: pid_t) -> ProcessSerialNumber? {
        guard let fn = getProcessForPIDFn else { return nil }
        var psn = ProcessSerialNumber()
        let status = fn(pid, &psn)
        guard status == 0, !psn.isZero else { return nil }
        return psn
    }

    func frontmostPSN() -> ProcessSerialNumber? {
        guard let fn = getFrontProcessFn else { return nil }
        var psn = ProcessSerialNumber()
        let status = fn(&psn)
        guard status == 0, !psn.isZero else { return nil }
        return psn
    }

    func windowID(for element: AXUIElement) -> CGWindowID? {
        guard let fn = axUIElementGetWindowFn else { return nil }
        var wid: CGWindowID = 0
        let err = fn(element, &wid)
        guard err == .success, wid != 0 else { return nil }
        return wid
    }

    // MARK: - Synthetic Focus Without Raising (SkyLight SLPSPostEventRecordTo)

    private func postSyntheticActivate(psn: ProcessSerialNumber) {
        guard let fn = postEventRecordToFn else { return }
        var target = psn
        var bytes = [UInt8](repeating: 0, count: 0xF8)
        bytes[0x04] = 0xF8
        bytes[0x08] = 0x0D
        bytes[0x8A] = 0x01
        _ = bytes.withUnsafeMutableBufferPointer { buf in
            fn(&target, buf.baseAddress!)
        }
    }

    private func postMakeKeyWindow(psn: ProcessSerialNumber, windowID: CGWindowID) {
        guard let fn = postEventRecordToFn, windowID != 0 else { return }
        var target = psn
        var widLE = windowID.littleEndian
        let widBytes = withUnsafeBytes(of: &widLE) { Array($0) }

        for phase: UInt8 in [0x01, 0x02] {
            var bytes = [UInt8](repeating: 0, count: 0xF8)
            bytes[0x04] = 0xF8
            bytes[0x08] = phase
            bytes[0x3A] = 0x10
            for idx in 0x20..<0x30 {
                bytes[idx] = 0xFF
            }
            for idx in 0..<min(4, widBytes.count) {
                bytes[0x3C + idx] = widBytes[idx]
            }
            _ = bytes.withUnsafeMutableBufferPointer { buf in
                fn(&target, buf.baseAddress!)
            }
        }
    }

    /// Tears down synthetic activation ONLY if SkyLight confirms the target did not become the
    /// genuine frontmost process, preventing the AppKit 1,050 ms zombie-app stall.
    private func postSyntheticDeactivateIfNotFrontmost(psn: ProcessSerialNumber) {
        guard let fn = postEventRecordToFn else { return }
        if let front = frontmostPSN(), front == psn {
            return
        }
        var target = psn
        var bytes = [UInt8](repeating: 0, count: 0xF8)
        bytes[0x04] = 0xF8
        bytes[0x08] = 0x0D
        bytes[0x8A] = 0x02
        _ = bytes.withUnsafeMutableBufferPointer { buf in
            fn(&target, buf.baseAddress!)
        }
    }

    /// Executes an input burst inside a serialized synthetic key-window handshake for `pid`/`windowID`.
    private func withSyntheticKeyWindow<T>(
        pid: pid_t,
        windowID: CGWindowID,
        settleMicroseconds: useconds_t = 10_000,
        body: () -> T
    ) -> T {
        let pidLock = lock(for: pid)
        pidLock.lock()
        defer { pidLock.unlock() }

        guard let targetPSN = psn(for: pid) else {
            return body()
        }
        let wasFrontmost = frontmostPSN().map { $0 == targetPSN } ?? false

        if !wasFrontmost {
            postSyntheticActivate(psn: targetPSN)
        }
        if windowID != 0 {
            postMakeKeyWindow(psn: targetPSN, windowID: windowID)
        }
        if settleMicroseconds > 0 {
            usleep(settleMicroseconds)
        }

        let result = body()

        if !wasFrontmost {
            if settleMicroseconds > 0 {
                usleep(settleMicroseconds)
            }
            postSyntheticDeactivateIfNotFrontmost(psn: targetPSN)
        }
        return result
    }

    // MARK: - Chromium / Electron Accessibility Priming (Rate-Limited >2.5s)

    func primeAccessibilityIfNeeded(pid: pid_t, bundleIdentifier: String?) {
        let lower = (bundleIdentifier ?? "").lowercased()
        let isChromiumLike = lower.contains("chrome")
            || lower.contains("chromium")
            || lower.contains("brave")
            || lower.contains("arc")
            || lower.contains("edge")
            || lower.contains("electron")
            || lower.contains("vscode")
            || lower.contains("cursor")
            || lower.contains("slack")
            || lower.contains("discord")
            || lower.contains("notion")
            || lower.contains("figma")
        guard isChromiumLike else { return }

        let now = Date()
        axPrimeLock.lock()
        if let last = lastAXPrimeByPID[pid], now.timeIntervalSince(last) < 2.6 {
            axPrimeLock.unlock()
            return
        }
        lastAXPrimeByPID[pid] = now
        axPrimeLock.unlock()

        let appEl = AXUIElementCreateApplication(pid)
        _ = AXUIElementSetAttributeValue(appEl, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        _ = AXUIElementSetAttributeValue(appEl, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        // Querying AXRole immediately wakes Chromium's initial web AX tree (~20 ms vs 2,000 ms).
        var roleRef: CFTypeRef?
        _ = AXUIElementCopyAttributeValue(appEl, kAXRoleAttribute as CFString, &roleRef)
    }

    // MARK: - Secure / Password Field Fail-Closed Guard

    static func isSecureTextField(_ element: AXUIElement) -> Bool {
        var subroleRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subroleRef) == .success,
           let subrole = subroleRef as? String,
           subrole == (kAXSecureTextFieldSubrole as String) {
            return true
        }
        var roleRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleRef) == .success,
           let role = roleRef as? String,
           role.lowercased().contains("secure") {
            return true
        }
        return false
    }

    // MARK: - Background Click (SLEventPostToPid + Optional Chromium Primer)

    func postBackgroundClick(
        pid: pid_t,
        windowID: CGWindowID,
        globalPoint: CGPoint,
        button: String,
        modifiers: [String],
        isChromiumOrElectron: Bool
    ) -> String? {
        guard AXIsProcessTrusted() else {
            return "Accessibility permission is not granted to Sherman St."
        }
        guard isBackgroundInputAvailable else {
            return "BACKGROUND_INPUT_UNAVAILABLE: SkyLight background event dispatch is unavailable on this macOS version."
        }

        let lowerButton = button.lowercased()
        let (downType, upType, mouseButton, clicks, buttonNumber): (CGEventType, CGEventType, CGMouseButton, Int, Int64?) = {
            switch lowerButton {
            case "right": return (.rightMouseDown, .rightMouseUp, .right, 1, nil)
            case "middle": return (.otherMouseDown, .otherMouseUp, .center, 1, 2)
            case "double": return (.leftMouseDown, .leftMouseUp, .left, 2, nil)
            case "triple": return (.leftMouseDown, .leftMouseUp, .left, 3, nil)
            default: return (.leftMouseDown, .leftMouseUp, .left, 1, nil)
            }
        }()
        let flags = Self.eventFlags(for: modifiers)

        let stampWindow: (CGEvent) -> Void = { event in
            guard windowID != 0 else { return }
            event.setIntegerValueField(Self.scrollTargetWindowField, value: Int64(windowID))
            event.setIntegerValueField(Self.mouseWindowUnderPointerField, value: Int64(windowID))
            event.setIntegerValueField(Self.mouseWindowUnderPointerThatCanHandleField, value: Int64(windowID))
        }

        return withSyntheticKeyWindow(pid: pid, windowID: windowID, settleMicroseconds: 10_000) {
            let source = CGEventSource(stateID: .privateState)
            // Decoy primer click at (-1, -1) ticks Chromium's user-activation gate without hitting any window.
            if isChromiumOrElectron,
               let pDown = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: CGPoint(x: -1, y: -1), mouseButton: .left),
               let pUp = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: CGPoint(x: -1, y: -1), mouseButton: .left) {
                let primerNum = nextMouseEventNumber()
                pDown.setIntegerValueField(.mouseEventNumber, value: primerNum)
                pUp.setIntegerValueField(.mouseEventNumber, value: primerNum)
                stampWindow(pDown)
                stampWindow(pUp)
                pDown.postToPid(pid)
                pUp.postToPid(pid)
                usleep(10_000)
            }

            if let move = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: globalPoint, mouseButton: mouseButton) {
                stampWindow(move)
                move.postToPid(pid)
            }

            for clickIndex in 1...clicks {
                guard let down = CGEvent(mouseEventSource: source, mouseType: downType, mouseCursorPosition: globalPoint, mouseButton: mouseButton),
                      let up = CGEvent(mouseEventSource: source, mouseType: upType, mouseCursorPosition: globalPoint, mouseButton: mouseButton) else {
                    return "Unable to construct background mouse click event."
                }
                let eventNum = nextMouseEventNumber()
                down.flags = flags
                up.flags = flags
                if let buttonNumber {
                    down.setIntegerValueField(.mouseEventButtonNumber, value: buttonNumber)
                    up.setIntegerValueField(.mouseEventButtonNumber, value: buttonNumber)
                }
                down.setIntegerValueField(.mouseEventNumber, value: eventNum)
                up.setIntegerValueField(.mouseEventNumber, value: eventNum)
                down.setIntegerValueField(.mouseEventClickState, value: Int64(clickIndex))
                up.setIntegerValueField(.mouseEventClickState, value: Int64(clickIndex))
                stampWindow(down)
                stampWindow(up)
                down.postToPid(pid)
                usleep(8_000)
                up.postToPid(pid)
                if clickIndex < clicks {
                    usleep(40_000)
                }
            }
            return nil
        }
    }

    func postBackgroundMove(
        pid: pid_t,
        windowID: CGWindowID,
        globalPoint: CGPoint,
        dwellMs: Int
    ) -> String? {
        guard AXIsProcessTrusted() else {
            return "Accessibility permission is not granted to Sherman St."
        }
        guard isBackgroundInputAvailable else {
            return "BACKGROUND_INPUT_UNAVAILABLE: SkyLight background event dispatch is unavailable on this macOS version."
        }
        return withSyntheticKeyWindow(pid: pid, windowID: windowID, settleMicroseconds: 4_000) {
            let source = CGEventSource(stateID: .privateState)
            guard let move = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: globalPoint, mouseButton: .left) else {
                return "Unable to construct background move event."
            }
            if windowID != 0 {
                move.setIntegerValueField(Self.scrollTargetWindowField, value: Int64(windowID))
                move.setIntegerValueField(Self.mouseWindowUnderPointerField, value: Int64(windowID))
                move.setIntegerValueField(Self.mouseWindowUnderPointerThatCanHandleField, value: Int64(windowID))
            }
            move.postToPid(pid)
            if dwellMs > 0 {
                usleep(useconds_t(min(dwellMs, 3_000) * 1_000))
            }
            return nil
        }
    }

    func postBackgroundMouseTransition(
        pid: pid_t,
        windowID: CGWindowID,
        globalPoint: CGPoint,
        button: String,
        modifiers: [String],
        isDown: Bool
    ) -> String? {
        guard AXIsProcessTrusted() else {
            return "Accessibility permission is not granted to Sherman St."
        }
        guard isBackgroundInputAvailable else {
            return "BACKGROUND_INPUT_UNAVAILABLE: SkyLight background event dispatch is unavailable on this macOS version."
        }
        let lower = button.lowercased()
        let (evType, mouseButton, buttonNumber): (CGEventType, CGMouseButton, Int64?) = {
            switch lower {
            case "right": return (isDown ? .rightMouseDown : .rightMouseUp, .right, nil)
            case "middle": return (isDown ? .otherMouseDown : .otherMouseUp, .center, 2)
            default: return (isDown ? .leftMouseDown : .leftMouseUp, .left, nil)
            }
        }()
        let flags = Self.eventFlags(for: modifiers)
        return withSyntheticKeyWindow(pid: pid, windowID: windowID, settleMicroseconds: 6_000) {
            let source = CGEventSource(stateID: .privateState)
            guard let ev = CGEvent(mouseEventSource: source, mouseType: evType, mouseCursorPosition: globalPoint, mouseButton: mouseButton) else {
                return "Unable to construct background mouse transition event."
            }
            ev.flags = flags
            if let buttonNumber {
                ev.setIntegerValueField(.mouseEventButtonNumber, value: buttonNumber)
            }
            if windowID != 0 {
                ev.setIntegerValueField(Self.scrollTargetWindowField, value: Int64(windowID))
                ev.setIntegerValueField(Self.mouseWindowUnderPointerField, value: Int64(windowID))
                ev.setIntegerValueField(Self.mouseWindowUnderPointerThatCanHandleField, value: Int64(windowID))
            }
            ev.postToPid(pid)
            return nil
        }
    }

    func postBackgroundKeyTransition(
        pid: pid_t,
        windowID: CGWindowID,
        key: String,
        isDown: Bool
    ) -> String? {
        guard AXIsProcessTrusted() else {
            return "Accessibility permission is not granted to Sherman St."
        }
        guard isBackgroundInputAvailable else {
            return "BACKGROUND_INPUT_UNAVAILABLE: SkyLight background event dispatch is unavailable on this macOS version."
        }
        let norm = key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let modInfo: (CGKeyCode, CGEventFlags)? = {
            switch norm {
            case "cmd", "command", "⌘": return (55, .maskCommand)
            case "shift", "⇧": return (56, .maskShift)
            case "alt", "opt", "option", "⌥": return (58, .maskAlternate)
            case "ctrl", "control", "⌃": return (59, .maskControl)
            case "fn": return (63, .maskSecondaryFn)
            default: return nil
            }
        }()
        return withSyntheticKeyWindow(pid: pid, windowID: windowID, settleMicroseconds: 6_000) {
            let source = CGEventSource(stateID: .privateState)
            if let (modCode, modFlag) = modInfo {
                guard let ev = CGEvent(keyboardEventSource: source, virtualKey: modCode, keyDown: isDown) else {
                    return "Unable to construct background modifier event."
                }
                ev.type = .flagsChanged
                ev.flags = isDown ? modFlag : []
                ev.postToPid(pid)
                return nil
            }
            guard let keyCode = Self.virtualKeyCode(for: norm),
                  let ev = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: isDown) else {
                return "Unsupported key '\(key)'."
            }
            ev.postToPid(pid)
            return nil
        }
    }

    func postBackgroundDragPolyline(
        pid: pid_t,
        windowID: CGWindowID,
        globalPoints: [CGPoint],
        button: String,
        durationMs: Int,
        interpolation: String
    ) -> String? {
        guard AXIsProcessTrusted() else {
            return "Accessibility permission is not granted to Sherman St."
        }
        guard isBackgroundInputAvailable else {
            return "BACKGROUND_INPUT_UNAVAILABLE: SkyLight background event dispatch is unavailable on this macOS version."
        }
        guard globalPoints.count >= 2 else {
            return "gui.drag requires at least 2 points."
        }
        let waypoints = globalPoints.map { GUIWaypoint(x: Double($0.x), y: Double($0.y)) }
        let sampled = GUIDragSplineInterpolator.interpolate(
            waypoints: waypoints,
            interpolation: interpolation,
            durationMs: durationMs
        )
        let isRight = button.lowercased() == "right"
        let downType: CGEventType = isRight ? .rightMouseDown : .leftMouseDown
        let dragType: CGEventType = isRight ? .rightMouseDragged : .leftMouseDragged
        let upType: CGEventType = isRight ? .rightMouseUp : .leftMouseUp
        let mouseButton: CGMouseButton = isRight ? .right : .left
        let startGlobalPoint = globalPoints[0]
        let endGlobalPoint = (sampled.last.map(\.cgPoint)) ?? globalPoints[globalPoints.count - 1]

        let stampWindow: (CGEvent) -> Void = { event in
            guard windowID != 0 else { return }
            event.setIntegerValueField(Self.scrollTargetWindowField, value: Int64(windowID))
            event.setIntegerValueField(Self.mouseWindowUnderPointerField, value: Int64(windowID))
            event.setIntegerValueField(Self.mouseWindowUnderPointerThatCanHandleField, value: Int64(windowID))
        }

        return withSyntheticKeyWindow(pid: pid, windowID: windowID, settleMicroseconds: 10_000) {
            let source = CGEventSource(stateID: .privateState)
            let eventNum = nextMouseEventNumber()
            if let move = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: startGlobalPoint, mouseButton: mouseButton) {
                stampWindow(move)
                move.postToPid(pid)
            }
            guard let down = CGEvent(mouseEventSource: source, mouseType: downType, mouseCursorPosition: startGlobalPoint, mouseButton: mouseButton) else {
                return "Unable to construct background drag start event."
            }
            down.setIntegerValueField(.mouseEventNumber, value: eventNum)
            stampWindow(down)
            down.postToPid(pid)
            usleep(12_000)
            let steps = max(GUIDragSplineInterpolator.minimumSteps, sampled.count)
            let stepMicros = useconds_t(max(4_000, (durationMs * 1_000) / steps))
            for wp in sampled {
                if let drag = CGEvent(mouseEventSource: source, mouseType: dragType, mouseCursorPosition: wp.cgPoint, mouseButton: mouseButton) {
                    drag.setIntegerValueField(.mouseEventNumber, value: eventNum)
                    stampWindow(drag)
                    drag.postToPid(pid)
                }
                usleep(stepMicros)
            }
            usleep(15_000)
            guard let up = CGEvent(mouseEventSource: source, mouseType: upType, mouseCursorPosition: endGlobalPoint, mouseButton: mouseButton) else {
                return "Unable to construct background drag end event."
            }
            up.setIntegerValueField(.mouseEventNumber, value: eventNum)
            stampWindow(up)
            up.postToPid(pid)
            return nil
        }
    }

    func postBackgroundDrag(
        pid: pid_t,
        windowID: CGWindowID,
        startGlobalPoint: CGPoint,
        endGlobalPoint: CGPoint,
        button: String,
        durationMs: Int
    ) -> String? {
        guard AXIsProcessTrusted() else {
            return "Accessibility permission is not granted to Sherman St."
        }
        guard isBackgroundInputAvailable else {
            return "BACKGROUND_INPUT_UNAVAILABLE: SkyLight background event dispatch is unavailable on this macOS version."
        }
        let isRight = button.lowercased() == "right"
        let downType: CGEventType = isRight ? .rightMouseDown : .leftMouseDown
        let dragType: CGEventType = isRight ? .rightMouseDragged : .leftMouseDragged
        let upType: CGEventType = isRight ? .rightMouseUp : .leftMouseUp
        let mouseButton: CGMouseButton = isRight ? .right : .left

        let stampWindow: (CGEvent) -> Void = { event in
            guard windowID != 0 else { return }
            event.setIntegerValueField(Self.scrollTargetWindowField, value: Int64(windowID))
            event.setIntegerValueField(Self.mouseWindowUnderPointerField, value: Int64(windowID))
            event.setIntegerValueField(Self.mouseWindowUnderPointerThatCanHandleField, value: Int64(windowID))
        }

        return withSyntheticKeyWindow(pid: pid, windowID: windowID, settleMicroseconds: 10_000) {
            let source = CGEventSource(stateID: .privateState)
            let eventNum = nextMouseEventNumber()
            if let move = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: startGlobalPoint, mouseButton: mouseButton) {
                stampWindow(move)
                move.postToPid(pid)
            }
            guard let down = CGEvent(mouseEventSource: source, mouseType: downType, mouseCursorPosition: startGlobalPoint, mouseButton: mouseButton) else {
                return "Unable to construct background drag start event."
            }
            down.setIntegerValueField(.mouseEventNumber, value: eventNum)
            stampWindow(down)
            down.postToPid(pid)
            let steps = min(20, max(8, durationMs / 20))
            let stepMicros = useconds_t(max(4_000, (durationMs * 1_000) / steps))
            for step in 1...steps {
                let t = Double(step) / Double(steps)
                let pt = CGPoint(
                    x: startGlobalPoint.x + (endGlobalPoint.x - startGlobalPoint.x) * t,
                    y: startGlobalPoint.y + (endGlobalPoint.y - startGlobalPoint.y) * t
                )
                if let drag = CGEvent(mouseEventSource: source, mouseType: dragType, mouseCursorPosition: pt, mouseButton: mouseButton) {
                    drag.setIntegerValueField(.mouseEventNumber, value: eventNum)
                    stampWindow(drag)
                    drag.postToPid(pid)
                }
                usleep(stepMicros)
            }
            guard let up = CGEvent(mouseEventSource: source, mouseType: upType, mouseCursorPosition: endGlobalPoint, mouseButton: mouseButton) else {
                return "Unable to construct background drag end event."
            }
            up.setIntegerValueField(.mouseEventNumber, value: eventNum)
            stampWindow(up)
            up.postToPid(pid)
            return nil
        }
    }

    // MARK: - Background Scroll (CGEvent Field 51 + Window Hit Fields)

    func postBackgroundScroll(
        pid: pid_t,
        windowID: CGWindowID,
        globalPoint: CGPoint,
        deltaX: Int,
        deltaY: Int
    ) -> String? {
        guard AXIsProcessTrusted() else {
            return "Accessibility permission is not granted to Sherman St."
        }
        let stampWindow: (CGEvent) -> Void = { event in
            guard windowID != 0 else { return }
            event.setIntegerValueField(Self.scrollTargetWindowField, value: Int64(windowID))
            event.setIntegerValueField(Self.mouseWindowUnderPointerField, value: Int64(windowID))
            event.setIntegerValueField(Self.mouseWindowUnderPointerThatCanHandleField, value: Int64(windowID))
        }
        return withSyntheticKeyWindow(pid: pid, windowID: windowID, settleMicroseconds: 8_000) {
            let source = CGEventSource(stateID: .privateState)
            if let move = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: globalPoint, mouseButton: .left) {
                stampWindow(move)
                move.postToPid(pid)
            }
            guard let scroll = CGEvent(
                scrollWheelEvent2Source: source,
                units: .pixel,
                wheelCount: 2,
                wheel1: Int32(deltaY),
                wheel2: Int32(deltaX),
                wheel3: 0
            ) else {
                return "Unable to construct background scroll event."
            }
            scroll.location = globalPoint
            stampWindow(scroll)
            scroll.postToPid(pid)
            return nil
        }
    }

    // MARK: - Background Typing (CGEvent.postToPid inside Synthetic Key-Window Burst)

    func postBackgroundType(
        pid: pid_t,
        windowID: CGWindowID,
        text: String,
        pressEnter: Bool
    ) -> String? {
        guard AXIsProcessTrusted() else {
            return "Accessibility permission is not granted to Sherman St."
        }
        guard isBackgroundInputAvailable else {
            return "BACKGROUND_INPUT_UNAVAILABLE: SkyLight background keyboard dispatch is unavailable on this macOS version."
        }

        return withSyntheticKeyWindow(pid: pid, windowID: windowID, settleMicroseconds: 10_000) {
            let source = CGEventSource(stateID: .privateState)
            for char in text {
                if char == "\n" || char == "\r" || char == "\r\n" {
                    guard let down = CGEvent(keyboardEventSource: source, virtualKey: 36, keyDown: true),
                          let up = CGEvent(keyboardEventSource: source, virtualKey: 36, keyDown: false) else {
                        return "Unable to construct Return key event."
                    }
                    down.flags = []
                    up.flags = []
                    down.postToPid(pid)
                    usleep(4_000)
                    up.postToPid(pid)
                    usleep(4_000)
                    continue
                }
                if char == "\t" {
                    guard let down = CGEvent(keyboardEventSource: source, virtualKey: 48, keyDown: true),
                          let up = CGEvent(keyboardEventSource: source, virtualKey: 48, keyDown: false) else {
                        return "Unable to construct Tab key event."
                    }
                    down.flags = []
                    up.flags = []
                    down.postToPid(pid)
                    usleep(4_000)
                    up.postToPid(pid)
                    usleep(4_000)
                    continue
                }
                var units = Array(String(char).utf16)
                guard !units.isEmpty else { continue }
                guard let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
                      let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) else {
                    return "Unable to construct keyboard text event."
                }
                down.flags = []
                up.flags = []
                down.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
                up.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
                down.postToPid(pid)
                usleep(3_000)
                up.postToPid(pid)
                usleep(3_000)
            }
            if pressEnter {
                guard let down = CGEvent(keyboardEventSource: source, virtualKey: 36, keyDown: true),
                      let up = CGEvent(keyboardEventSource: source, virtualKey: 36, keyDown: false) else {
                    return "Unable to construct Return key event."
                }
                down.flags = []
                up.flags = []
                down.postToPid(pid)
                usleep(4_000)
                up.postToPid(pid)
            }
            return nil
        }
    }

    // MARK: - Background Hotkey (AX Menu Bar for Cmd+Shortcuts + CGEvent.postToPid Fallback)

    func postBackgroundHotkey(
        pid: pid_t,
        windowID: CGWindowID,
        keys: [String]
    ) -> String? {
        guard AXIsProcessTrusted() else {
            return "Accessibility permission is not granted to Sherman St."
        }
        var modifiers: [String] = []
        var primaryKey: String?
        for raw in keys {
            let norm = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if ["cmd", "command", "⌘", "shift", "⇧", "alt", "opt", "option", "⌥", "ctrl", "control", "⌃"].contains(norm) {
                modifiers.append(norm)
            } else if primaryKey == nil {
                primaryKey = norm
            } else {
                return "Hotkey supports at most one non-modifier key."
            }
        }
        guard let keyName = primaryKey else {
            return "Missing primary key in hotkey."
        }

        // For single-character Cmd+<key> menu shortcuts (Cmd+A/C/V/X/Z/S/W/T/N/R),
        // AppKit ignores background NSMenu key equivalents, so fire AXPress on the menu item first.
        let hasCmd = modifiers.contains(where: { ["cmd", "command", "⌘"].contains($0) })
        if hasCmd, keyName.count == 1, fireAXMenuShortcut(pid: pid, cmdChar: keyName.uppercased(), modifiers: modifiers) {
            return nil
        }

        guard let keyCode = Self.virtualKeyCode(for: keyName) else {
            return "Unsupported key in hotkey: \(keyName)."
        }
        let flags = Self.eventFlags(for: modifiers)
        return withSyntheticKeyWindow(pid: pid, windowID: windowID, settleMicroseconds: 10_000) {
            let source = CGEventSource(stateID: .privateState)
            guard let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
                  let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) else {
                return "Unable to construct hotkey event."
            }
            down.flags = flags
            up.flags = flags
            down.postToPid(pid)
            usleep(10_000)
            up.postToPid(pid)
            return nil
        }
    }

    /// Walks the target app's AX menu bar and fires `AXPress` on the menu item matching `cmdChar` + `modifiers`.
    private func fireAXMenuShortcut(pid: pid_t, cmdChar: String, modifiers: [String]) -> Bool {
        let appElement = AXUIElementCreateApplication(pid)
        var menuBarRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXMenuBarAttribute as CFString, &menuBarRef) == .success,
              let menuBar = menuBarRef else {
            return false
        }
        let expectedModMask = Self.axMenuModifierMask(for: modifiers)
        let menuBarElement = menuBar as! AXUIElement
        return searchAndPressMenuItem(in: menuBarElement, cmdChar: cmdChar, expectedModMask: expectedModMask, depth: 0)
    }

    private func searchAndPressMenuItem(
        in element: AXUIElement,
        cmdChar: String,
        expectedModMask: Int,
        depth: Int
    ) -> Bool {
        guard depth <= 4 else { return false }
        var childrenRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenRef) == .success,
              let children = childrenRef as? [AXUIElement] else {
            return false
        }
        for child in children {
            var cmdCharRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(child, "AXMenuItemCmdChar" as CFString, &cmdCharRef) == .success,
               let itemChar = cmdCharRef as? String,
               itemChar.uppercased() == cmdChar {
                var modRef: CFTypeRef?
                let itemMod: Int
                if AXUIElementCopyAttributeValue(child, "AXMenuItemCmdModifiers" as CFString, &modRef) == .success,
                   let num = modRef as? NSNumber {
                    itemMod = num.intValue
                } else {
                    itemMod = 0 // 0 means Command-only in AXMenuItemCmdModifiers
                }
                var enabledRef: CFTypeRef?
                let isEnabled: Bool
                if AXUIElementCopyAttributeValue(child, kAXEnabledAttribute as CFString, &enabledRef) == .success,
                   let b = enabledRef as? Bool {
                    isEnabled = b
                } else {
                    isEnabled = true
                }
                if itemMod == expectedModMask && isEnabled {
                    if AXUIElementPerformAction(child, kAXPressAction as CFString) == .success {
                        return true
                    }
                }
            }
            if searchAndPressMenuItem(in: child, cmdChar: cmdChar, expectedModMask: expectedModMask, depth: depth + 1) {
                return true
            }
        }
        return false
    }

    // MARK: - Hardware Per-Window Capture (SLSHWCaptureWindowList + sRGB + SCK Fallback)

    func captureWindowCGImage(windowID: CGWindowID) async -> CGImage? {
        guard windowID != 0 else { return nil }
        if let mainCIDFn = mainConnectionIDFn, let captureFn = hwCaptureWindowListFn {
            let cid = mainCIDFn()
            var wid = windowID
            // kCGSWindowCaptureNominalResolution (0x0200) | kCGSWindowCaptureIgnoreGlobalClipShape (0x0800)
            let options: UInt32 = 0x0200 | 0x0800
            if let unmanaged = captureFn(cid, &wid, 1, options) {
                let array = unmanaged.takeRetainedValue() as [AnyObject]
                if let first = array.first, CFGetTypeID(first) == CGImage.typeID {
                    let img = first as! CGImage
                    return Self.normalizeToSRGBIfNeeded(img)
                }
            }
        }

        // Fallback to ScreenCaptureKit desktop-independent window capture.
        guard CGPreflightScreenCaptureAccess() else { return nil }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            guard let scWindow = content.windows.first(where: { $0.windowID == windowID }) else {
                return nil
            }
            let filter = SCContentFilter(desktopIndependentWindow: scWindow)
            let config = SCStreamConfiguration()
            config.width = max(2, Int(scWindow.frame.width))
            config.height = max(2, Int(scWindow.frame.height))
            config.showsCursor = false
            config.capturesAudio = false
            return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        } catch {
            return nil
        }
    }

    private static func normalizeToSRGBIfNeeded(_ image: CGImage) -> CGImage {
        guard let srgb = CGColorSpace(name: CGColorSpace.sRGB) else { return image }
        if image.colorSpace?.name == CGColorSpace.sRGB {
            return image
        }
        let width = image.width
        let height = image.height
        guard width > 0, height > 0,
              let ctx = CGContext(
                  data: nil,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: srgb,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return image
        }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage() ?? image
    }

    // MARK: - Window Hit Testing on Any Display

    static func windowInfo(at globalPoint: CGPoint, excludingPID: pid_t = ProcessInfo.processInfo.processIdentifier) -> (pid: pid_t, windowID: CGWindowID, bundleID: String?, ownerName: String, bounds: CGRect)? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        for info in list {
            if let alpha = info[kCGWindowAlpha as String] as? Double, alpha <= 0.01 {
                continue
            }
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                  let pidInt = info[kCGWindowOwnerPID as String] as? Int32,
                  pidInt != excludingPID,
                  let wid = info[kCGWindowNumber as String] as? CGWindowID,
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: boundsDict),
                  rect.width >= 40, rect.height >= 40,
                  rect.contains(globalPoint) else {
                continue
            }
            let owner = (info[kCGWindowOwnerName as String] as? String) ?? "App"
            let windowTitle = info[kCGWindowName as String] as? String
            let bundleID = NSRunningApplication(processIdentifier: pidInt)?.bundleIdentifier
            if let bundleLower = bundleID?.lowercased(),
               WindowInspectionResult.nonEscalatedSystemBundles.contains(bundleLower) {
                let emptyTitle = (windowTitle?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                let isWallpaper = (windowTitle == "Wallpaper" || windowTitle == "Desktop Picture" || windowTitle == "Desktop")
                let isLargeBackdrop = rect.width >= 300 && rect.height >= 200
                if emptyTitle || isWallpaper || isLargeBackdrop {
                    continue
                }
            }
            return (pid: pidInt, windowID: wid, bundleID: bundleID, ownerName: owner, bounds: rect)
        }
        return nil
    }

    static func primaryWindow(for pid: pid_t) -> (windowID: CGWindowID, bounds: CGRect, title: String)? {
        guard let list = CGWindowListCopyWindowInfo([.excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        var best: (windowID: CGWindowID, bounds: CGRect, title: String, area: CGFloat)?
        for info in list {
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                  let ownerPID = info[kCGWindowOwnerPID as String] as? Int32,
                  ownerPID == pid,
                  let wid = info[kCGWindowNumber as String] as? CGWindowID,
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: boundsDict),
                  rect.width >= 60, rect.height >= 40 else {
                continue
            }
            let area = rect.width * rect.height
            let title = (info[kCGWindowName as String] as? String) ?? ""
            if best == nil || area > best!.area {
                best = (wid, rect, title, area)
            }
        }
        return best.map { ($0.windowID, $0.bounds, $0.title) }
    }

    // MARK: - Key / Modifier Helpers

    private static func eventFlags(for modifiers: [String]) -> CGEventFlags {
        var flags: CGEventFlags = []
        for mod in modifiers {
            switch mod.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "cmd", "command", "⌘": flags.insert(.maskCommand)
            case "shift", "⇧": flags.insert(.maskShift)
            case "alt", "opt", "option", "⌥": flags.insert(.maskAlternate)
            case "ctrl", "control", "⌃": flags.insert(.maskControl)
            default: break
            }
        }
        return flags
    }

    private static func axMenuModifierMask(for modifiers: [String]) -> Int {
        // AXMenuItemCmdModifiers bitmask: 0 = Cmd only, 1 = Shift+Cmd, 2 = Opt+Cmd, 4 = Ctrl+Cmd
        var mask = 0
        for mod in modifiers {
            switch mod.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "shift", "⇧": mask |= 1
            case "alt", "opt", "option", "⌥": mask |= 2
            case "ctrl", "control", "⌃": mask |= 4
            default: break
            }
        }
        return mask
    }

    private static func virtualKeyCode(for key: String) -> CGKeyCode? {
        switch key.lowercased() {
        case "a": return 0
        case "s": return 1
        case "d": return 2
        case "f": return 3
        case "h": return 4
        case "g": return 5
        case "z": return 6
        case "x": return 7
        case "c": return 8
        case "v": return 9
        case "b": return 11
        case "q": return 12
        case "w": return 13
        case "e": return 14
        case "r": return 15
        case "y": return 16
        case "t": return 17
        case "1": return 18
        case "2": return 19
        case "3": return 20
        case "4": return 21
        case "6": return 22
        case "5": return 23
        case "=": return 24
        case "9": return 25
        case "7": return 26
        case "-": return 27
        case "8": return 28
        case "0": return 29
        case "]": return 30
        case "o": return 31
        case "u": return 32
        case "[": return 33
        case "i": return 34
        case "p": return 35
        case "return", "enter": return 36
        case "l": return 37
        case "j": return 38
        case "'": return 39
        case "k": return 40
        case ";": return 41
        case "\\": return 42
        case ",": return 43
        case "/": return 44
        case "n": return 45
        case "m": return 46
        case ".": return 47
        case "tab": return 48
        case "space": return 49
        case "`": return 50
        case "delete", "backspace": return 51
        case "escape", "esc": return 53
        case "forwarddelete": return 117
        case "home": return 115
        case "pageup": return 116
        case "end": return 119
        case "pagedown": return 121
        case "f1": return 122
        case "f2": return 120
        case "f3": return 99
        case "f4": return 118
        case "f5": return 96
        case "f6": return 97
        case "f7": return 98
        case "f8": return 100
        case "f9": return 101
        case "f10": return 109
        case "f11": return 103
        case "f12": return 111
        case "f13": return 105
        case "f14": return 107
        case "f15": return 113
        case "f16": return 106
        case "f17": return 64
        case "f18": return 79
        case "f19": return 80
        case "f20": return 90
        case "left", "arrowleft", "leftarrow": return 123
        case "right", "arrowright", "rightarrow": return 124
        case "down", "arrowdown", "downarrow": return 125
        case "up", "arrowup", "uparrow": return 126
        default: return nil
        }
    }
}
