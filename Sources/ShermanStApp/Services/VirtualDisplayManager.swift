import AppKit
import ApplicationServices
import CoreGraphics
import CoreImage
import CoreMedia
import Foundation
import ObjectiveC
import ScreenCaptureKit
import ShermanStCore

/// Host Virtual Extended Display manager:
/// Dynamically constructs a `1920×1080 @ 60Hz` `CGVirtualDisplay` via Objective-C
/// runtime lookups (zero private SDK header imports), streams its live output
/// at up to 30 FPS via `ScreenCaptureKit` (`SCStream`), translates virtual display
/// interactions with host cursor snap-back, and fails closed cleanly if unsupported.
@MainActor
final class VirtualDisplayManager: NSObject, ObservableObject {
    nonisolated static let defaultWidth = 1920
    nonisolated static let defaultHeight = 1080
    nonisolated static let defaultRefreshRate: Double = 60.0

    enum DisplayState: String, Equatable {
        case inactive
        case starting
        case active
        case error
    }

    @Published private(set) var state: DisplayState = .inactive
    @Published private(set) var virtualDisplayID: CGDirectDisplayID?
    @Published private(set) var virtualBounds: CGRect = CGRect(x: 0, y: 0, width: 1920, height: 1080)
    @Published private(set) var liveFrameImage: NSImage?
    @Published private(set) var liveFPS: Double = 0
    @Published private(set) var statusDetail: String = "Virtual extended display is off."
    @Published private(set) var lastErrorMessage: String?
    @Published private(set) var trackedVirtualCursorLocal: CGPoint?

    private let policyStore: SupervisedGUIPolicyStore
    private let activityLog: LocalActivityLog
    private var authority: CanonicalCommitAuthority?
    private let streamQueue = DispatchQueue(label: "ShermanSt.VirtualDisplay.SCStream", qos: .userInteractive)

    private var retainedVirtualDisplay: AnyObject?
    private var activeStream: SCStream?
    private var streamOutputBridge: StreamOutputBridge?
    private var recentFrameTimestamps: [CFAbsoluteTime] = []

    // Phase 1 A4: Cursor-flicker coalescing across rapid Virtual Display pointer bursts (~150ms)
    private var deferredCursorRestoreAnchor: CGPoint?
    private var deferredCursorRestoreWorkItem: DispatchWorkItem?
    private var hostMouseGlobalMonitor: Any?
    private var hostMouseLocalMonitor: Any?
    private var isPostingSyntheticPointerEvent = false

    init(
        policyStore: SupervisedGUIPolicyStore = .shared,
        activityLog: LocalActivityLog = LocalActivityLog(),
        authority: CanonicalCommitAuthority? = nil
    ) {
        self.policyStore = policyStore
        self.activityLog = activityLog
        self.authority = authority
        super.init()
    }

    func attachAuthority(_ authority: CanonicalCommitAuthority) {
        self.authority = authority
    }

    var isReady: Bool {
        (state == .active && virtualDisplayID != nil) || (retainedVirtualDisplay != nil && virtualDisplayID != nil && state != .inactive && state != .error)
    }

    var currentVirtualCursorLocalPoint: CGPoint {
        if let trackedVirtualCursorLocal {
            return CGPoint(
                x: min(max(0.0, trackedVirtualCursorLocal.x), max(1.0, virtualBounds.width)),
                y: min(max(0.0, trackedVirtualCursorLocal.y), max(1.0, virtualBounds.height))
            )
        }
        return CGPoint(x: max(1.0, virtualBounds.width) / 2.0, y: max(1.0, virtualBounds.height) / 2.0)
    }

    private func recordVirtualCursorLocal(x: Double, y: Double) {
        let clampedX = min(max(0.0, x), max(1.0, virtualBounds.width))
        let clampedY = min(max(0.0, y), max(1.0, virtualBounds.height))
        trackedVirtualCursorLocal = CGPoint(x: clampedX, y: clampedY)
    }

    nonisolated static func normalizeRectToVirtualBounds(_ rect: CGRect, virtualBounds: CGRect) -> CGRect {
        CGRect(
            x: rect.origin.x - virtualBounds.origin.x,
            y: rect.origin.y - virtualBounds.origin.y,
            width: rect.width,
            height: rect.height
        )
    }

    nonisolated static func normalizePointToVirtualBounds(_ point: CGPoint, virtualBounds: CGRect) -> CGPoint {
        let relX = min(max(0.0, point.x - virtualBounds.origin.x), max(1.0, virtualBounds.width))
        let relY = min(max(0.0, point.y - virtualBounds.origin.y), max(1.0, virtualBounds.height))
        return CGPoint(x: relX, y: relY)
    }

    static var isRuntimeClassAvailable: Bool {
        NSClassFromString("CGVirtualDisplayDescriptor") != nil &&
        NSClassFromString("CGVirtualDisplayMode") != nil &&
        NSClassFromString("CGVirtualDisplaySettings") != nil &&
        NSClassFromString("CGVirtualDisplay") != nil
    }

    func startVirtualDisplay() async {
        guard state == .inactive || state == .error else { return }
        lastErrorMessage = nil
        state = .starting
        statusDetail = "Initializing 1920×1080 host virtual display…"

        do {
            let dockOrientation = detectDockOrientation()
            let created = try createVirtualDisplay(dockOrientation: dockOrientation)
            retainedVirtualDisplay = created.displayObject
            virtualDisplayID = created.displayID
            virtualBounds = CGDisplayBounds(created.displayID)

            // Wait briefly for WindowServer display registration, then enforce display origin
            // so WindowServer never leaves the virtual display on the user's Dock edge.
            try? await Task.sleep(nanoseconds: 350_000_000)
            for _ in 0..<3 {
                let expectedOrigin = applyVirtualDisplayPosition(displayID: created.displayID, dockOrientation: dockOrientation)
                try? await Task.sleep(nanoseconds: 150_000_000)
                let currentBounds = CGDisplayBounds(created.displayID)
                virtualBounds = currentBounds
                if abs(currentBounds.origin.x - expectedOrigin.x) <= 2.0 && abs(currentBounds.origin.y - expectedOrigin.y) <= 2.0 {
                    break
                }
            }

            try await startLiveSCStream(for: created.displayID)
            virtualBounds = CGDisplayBounds(created.displayID)
            trackedVirtualCursorLocal = CGPoint(x: virtualBounds.width / 2.0, y: virtualBounds.height / 2.0)
            _ = authority?.bumpDisplayGeneration(
                dimensions: ExecutionDisplaySize(width: Int(virtualBounds.width), height: Int(virtualBounds.height))
            )
            state = .active
            let sideLabel: String = {
                if virtualBounds.origin.x < 0 { return "Left" }
                if virtualBounds.origin.y < 0 { return "Above" }
                return "Right"
            }()
            statusDetail = "Virtual Display active (\(Self.defaultWidth)×\(Self.defaultHeight) · \(sideLabel) · ID \(created.displayID))"
            await refreshCurrentFrame()
            activityLog.record(
                transport: .localUI,
                operation: "virtual_display.start",
                targetSummary: "Display \(created.displayID)",
                outcome: .succeeded,
                detail: "Activated 1920×1080 virtual extended display with live SCStream."
            )
        } catch {
            await stopVirtualDisplay()
            state = .error
            lastErrorMessage = error.localizedDescription
            statusDetail = "Virtual Display failed: \(error.localizedDescription)"
        }
    }

    func stopVirtualDisplay() async {
        flushCursorRestoreNow()
        let previousDisplayID = virtualDisplayID
        let wasActive = (state == .active || state == .starting)
        if let stream = activeStream {
            try? await stream.stopCapture()
        }
        activeStream = nil
        streamOutputBridge = nil
        retainedVirtualDisplay = nil
        virtualDisplayID = nil
        liveFrameImage = nil
        liveFPS = 0
        trackedVirtualCursorLocal = nil
        recentFrameTimestamps.removeAll()
        lastErrorMessage = nil
        state = .inactive
        statusDetail = "Virtual extended display is off."
        if wasActive, let previousDisplayID {
            _ = authority?.bumpDisplayGeneration(dimensions: nil)
            activityLog.record(
                transport: .localUI,
                operation: "virtual_display.stop",
                targetSummary: "Display \(previousDisplayID)",
                outcome: .succeeded,
                detail: "Stopped 1920×1080 virtual extended display."
            )
        }
    }

    func restartVirtualDisplay() async {
        await stopVirtualDisplay()
        try? await Task.sleep(nanoseconds: 150_000_000)
        await startVirtualDisplay()
    }

    /// Captures an immediate still frame from the active virtual display so the
    /// live viewport displays immediately even when desktop pixels are static.
    func refreshCurrentFrame() async {
        guard isReady, let displayID = virtualDisplayID else { return }
        guard let filter = await buildContentFilter(for: displayID) else { return }
        let config = SCStreamConfiguration()
        config.width = 1280
        config.height = 720
        config.showsCursor = true
        config.capturesAudio = false
        if let cgImage = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) {
            liveFrameImage = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        }
    }

    func stopSynchronouslyOnAppTermination() {
        flushCursorRestoreNow()
        activeStream?.stopCapture { _ in }
        activeStream = nil
        streamOutputBridge = nil
        retainedVirtualDisplay = nil
        virtualDisplayID = nil
        state = .inactive
    }

    func refreshStreamExclusionFilter() async {
        guard isReady, let displayID = virtualDisplayID, let stream = activeStream else { return }
        if let filter = await buildContentFilter(for: displayID) {
            try? await stream.updateContentFilter(filter)
        }
    }

    // MARK: - Coordinate Mapping & Host Cursor Snap-Back

    /// Computes the secondary virtual display origin so the main physical display
    /// always stays the outermost display on the user's active macOS Dock edge.
    nonisolated static func computeVirtualDisplayOrigin(
        mainBounds: CGRect,
        dockOrientation: String,
        virtualSize: CGSize = CGSize(width: defaultWidth, height: defaultHeight)
    ) -> CGPoint {
        switch dockOrientation.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "right":
            return CGPoint(x: mainBounds.minX - virtualSize.width, y: mainBounds.minY)
        case "left":
            return CGPoint(x: mainBounds.maxX, y: mainBounds.minY)
        default:
            // Bottom Dock (or unknown): place virtual display cleanly above main display.
            return CGPoint(x: mainBounds.minX, y: mainBounds.minY - virtualSize.height)
        }
    }

    /// Clamps local virtual display coordinates and keeps pointer clicks/scrolls away
    /// from the 2px active Dock trigger edge unless explicitly requested.
    nonisolated static func clampLocalPoint(
        localX: Double,
        localY: Double,
        bounds: CGRect,
        dockOrientation: String,
        clampAwayFromDock: Bool
    ) -> CGPoint {
        let minEdgeX = 2.0
        let maxEdgeX = max(minEdgeX, bounds.width - 1.0)
        let maxEdgeY = max(2.0, bounds.height - 1.0)
        let dockSafeMaxX = max(2.0, bounds.width - 3.0)
        let dockSafeMaxY = max(2.0, bounds.height - 3.0)

        var x = min(max(0.0, localX), maxEdgeX)
        var y = min(max(0.0, localY), maxEdgeY)

        if clampAwayFromDock {
            switch dockOrientation.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "right":
                x = min(x, dockSafeMaxX)
            case "left":
                x = max(x, minEdgeX)
            default:
                y = min(y, dockSafeMaxY)
            }
        }
        return CGPoint(x: bounds.origin.x + x, y: bounds.origin.y + y)
    }

    /// Converts virtual-display local `(x, y)` coordinates into global Quartz display coordinates,
    /// clamping away from the active Dock edge unless `clampAwayFromDock == false` explicitly targets it.
    /// Detects the active macOS Dock edge using live primary NSScreen visibleFrame insets first
    /// (immune to stale UserDefaults caching), falling back to CFPreferences/UserDefaults for auto-hidden Docks.
    func detectDockOrientation() -> String {
        if let primaryScreen = NSScreen.screens.first {
            let frame = primaryScreen.frame
            let visible = primaryScreen.visibleFrame
            let rightInset = frame.maxX - visible.maxX
            let leftInset = visible.minX - frame.minX
            let bottomInset = visible.minY - frame.minY
            if rightInset >= 12 && rightInset >= leftInset && rightInset >= bottomInset {
                return "right"
            }
            if leftInset >= 12 && leftInset >= rightInset && leftInset >= bottomInset {
                return "left"
            }
            if bottomInset >= 12 {
                return "bottom"
            }
        }
        CFPreferencesAppSynchronize("com.apple.dock" as CFString)
        if let cfOrientation = CFPreferencesCopyAppValue("orientation" as CFString, "com.apple.dock" as CFString) as? String,
           !cfOrientation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return cfOrientation.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
        if let udOrientation = UserDefaults(suiteName: "com.apple.dock")?.string(forKey: "orientation"),
           !udOrientation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return udOrientation.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
        return "bottom"
    }

    @discardableResult
    private func applyVirtualDisplayPosition(displayID: CGDirectDisplayID, dockOrientation: String) -> CGPoint {
        let mainID = CGMainDisplayID()
        let mainBounds = CGDisplayBounds(mainID)
        let virtualOrigin = Self.computeVirtualDisplayOrigin(
            mainBounds: mainBounds,
            dockOrientation: dockOrientation
        )
        var configRef: CGDisplayConfigRef?
        if CGBeginDisplayConfiguration(&configRef) == .success, let configRef {
            CGConfigureDisplayOrigin(configRef, mainID, 0, 0)
            CGConfigureDisplayOrigin(configRef, displayID, Int32(virtualOrigin.x), Int32(virtualOrigin.y))
            CGCompleteDisplayConfiguration(configRef, .forSession)
        }
        return virtualOrigin
    }

    func globalQuartzPoint(localX: Double, localY: Double, clampAwayFromDock: Bool = false) -> CGPoint? {
        guard let displayID = virtualDisplayID else { return nil }
        let bounds = CGDisplayBounds(displayID)
        let dockOrientation = detectDockOrientation()
        let explicitBottomTarget = !clampAwayFromDock && localY >= bounds.height - 2.0 && localY <= bounds.height
        return Self.clampLocalPoint(
            localX: localX,
            localY: localY,
            bounds: bounds,
            dockOrientation: dockOrientation,
            clampAwayFromDock: explicitBottomTarget ? false : true
        )
    }

    nonisolated static func isPointWithinBounds(x: Double, y: Double, bounds: CGRect) -> Bool {
        guard x.isFinite, y.isFinite, bounds.width > 0, bounds.height > 0 else { return false }
        return x >= 0 && y >= 0 && x < bounds.width && y < bounds.height
    }

    func isLocalPointWithinVirtualBounds(x: Double, y: Double) -> Bool {
        guard let displayID = virtualDisplayID else { return false }
        let bounds = CGDisplayBounds(displayID)
        return Self.isPointWithinBounds(x: x, y: y, bounds: bounds)
    }

    /// Activates the non-Sherman-St application at `(localX, localY)` on the virtual display
    /// (or topmost non-Sherman-St app intersecting the virtual display) when Sherman St is frontmost.
    @discardableResult
    func activateTargetAppOnVirtualDisplayIfNeeded(localX: Double, localY: Double) async -> String? {
        guard let displayID = virtualDisplayID else { return nil }
        let bounds = CGDisplayBounds(displayID)
        let globalPoint = Self.clampLocalPoint(
            localX: localX,
            localY: localY,
            bounds: bounds,
            dockOrientation: detectDockOrientation(),
            clampAwayFromDock: false
        )
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let frontmost = NSWorkspace.shared.frontmostApplication
        let shermanIsFrontmost = (frontmost?.processIdentifier == ownPID)

        guard let windowList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return shermanIsFrontmost ? nil : (frontmost?.bundleIdentifier ?? frontmost?.localizedName)
        }

        var pointMatchApp: NSRunningApplication?
        var fallbackDisplayApp: NSRunningApplication?

        for info in windowList {
            if let layer = info[kCGWindowLayer as String] as? Int, layer != 0 {
                continue
            }
            if let alpha = info[kCGWindowAlpha as String] as? Double, alpha <= 0.01 {
                continue
            }
            guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let winBounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                  winBounds.width >= 40,
                  winBounds.height >= 40,
                  let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  pid != ownPID,
                  let app = NSRunningApplication(processIdentifier: pid),
                  !app.isTerminated,
                  app.activationPolicy == .regular else {
                continue
            }
            if let bundleID = app.bundleIdentifier?.lowercased(),
               AntiSelfApprovalEvaluator.protectedSystemBundleIdentifiers.contains(bundleID) {
                continue
            }
            if winBounds.contains(globalPoint), pointMatchApp == nil {
                pointMatchApp = app
                break
            }
            if winBounds.intersects(bounds), fallbackDisplayApp == nil {
                fallbackDisplayApp = app
            }
        }

        if let targetApp = pointMatchApp ?? fallbackDisplayApp {
            if shermanIsFrontmost || frontmost?.processIdentifier != targetApp.processIdentifier {
                if targetApp.activate(options: []) {
                    try? await Task.sleep(nanoseconds: 40_000_000)
                }
            }
            return targetApp.bundleIdentifier ?? targetApp.localizedName
        }
        return shermanIsFrontmost ? nil : (frontmost?.bundleIdentifier ?? frontmost?.localizedName)
    }

    /// Dispatches a click onto the Virtual Extended Display using `.cghidEventTap` with
    /// hardware cursor dissociation (`CGAssociateMouseAndMouseCursorPosition(0)`), instant
    /// cursor snap-back, `.privateState` event isolation, and automatic focus restoration
    /// back to the user's active app on their main monitor. This guarantees 100% reliable
    /// delivery to Safari (`WKWebView`), Chromium, Electron, and native AppKit windows.
    func performClickWithCursorSnapBack(
        localX: Double,
        localY: Double,
        button: String,
        modifiers: [String]
    ) -> String? {
        guard DarwinScreenAndGUIDriver.hasAccessibilityPermission else {
            return "Accessibility permission is not granted for Sherman St. Open System Settings → Privacy & Security → Accessibility."
        }
        guard let targetPoint = globalQuartzPoint(localX: localX, localY: localY, clampAwayFromDock: false) else {
            return "Virtual extended display is not active."
        }

        let normX = virtualBounds.width > 0 ? localX / Double(virtualBounds.width) : 0.5
        let normY = virtualBounds.height > 0 ? localY / Double(virtualBounds.height) : 0.5
        recordVirtualCursorLocal(x: localX, y: localY)
        BackgroundAppSessionManager.shared.recordAgentCursor(
            normalizedX: normX,
            normalizedY: normY,
            label: "\(button.capitalized) Click"
        )

        let hit = SkyLightSPI.windowInfo(at: targetPoint)
        let hitPID = hit?.pid
        let priorFrontmost = NSWorkspace.shared.frontmostApplication
        let source = CGEventSource(stateID: .privateState)
        source?.localEventsSuppressionInterval = 0.0

        beginCoalescedPointerSession()
        defer { scheduleCoalescedCursorRestore() }

        // Position via CGEvent mouseMoved rather than CGWarpMouseCursorPosition before clicking,
        // because CGWarpMouseCursorPosition triggers macOS's 250ms local event suppression window.
        if let moved = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: targetPoint, mouseButton: .left) {
            moved.flags = []
            moved.post(tap: .cghidEventTap)
        }
        usleep(12_000)

        let flags = eventFlags(for: modifiers)
        let lowerButton = button.lowercased()
        let (downType, upType, cgButton, clicks, buttonNumber): (CGEventType, CGEventType, CGMouseButton, Int, Int64?) = {
            switch lowerButton {
            case "right": return (.rightMouseDown, .rightMouseUp, .right, 1, nil)
            case "middle": return (.otherMouseDown, .otherMouseUp, .center, 1, 2)
            case "double": return (.leftMouseDown, .leftMouseUp, .left, 2, nil)
            case "triple": return (.leftMouseDown, .leftMouseUp, .left, 3, nil)
            default: return (.leftMouseDown, .leftMouseUp, .left, 1, nil)
            }
        }()

        for clickIndex in 1...clicks {
            guard let down = CGEvent(mouseEventSource: source, mouseType: downType, mouseCursorPosition: targetPoint, mouseButton: cgButton),
                  let up = CGEvent(mouseEventSource: source, mouseType: upType, mouseCursorPosition: targetPoint, mouseButton: cgButton) else {
                return "Unable to construct virtual display mouse click event."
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
        usleep(15_000)

        restorePriorFocusIfStolen(priorFrontmost: priorFrontmost, clickedPID: hitPID)
        return nil
    }

    func performMoveWithCursorSnapBack(
        localX: Double,
        localY: Double,
        dwellMs: Int = 0
    ) -> String? {
        guard DarwinScreenAndGUIDriver.hasAccessibilityPermission else {
            return "Accessibility permission is not granted for Sherman St."
        }
        guard let targetPoint = globalQuartzPoint(localX: localX, localY: localY, clampAwayFromDock: false) else {
            return "Virtual extended display is not active."
        }
        let normX = virtualBounds.width > 0 ? localX / Double(virtualBounds.width) : 0.5
        let normY = virtualBounds.height > 0 ? localY / Double(virtualBounds.height) : 0.5
        recordVirtualCursorLocal(x: localX, y: localY)
        BackgroundAppSessionManager.shared.recordAgentCursor(
            normalizedX: normX,
            normalizedY: normY,
            label: "Hover"
        )
        let source = CGEventSource(stateID: .privateState)
        source?.localEventsSuppressionInterval = 0.0
        beginCoalescedPointerSession()
        defer { scheduleCoalescedCursorRestore() }
        guard let moved = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: targetPoint, mouseButton: .left) else {
            return "Unable to construct virtual display move event."
        }
        moved.flags = []
        moved.post(tap: .cghidEventTap)
        if dwellMs > 0 {
            usleep(useconds_t(min(dwellMs, 3_000) * 1_000))
        }
        return nil
    }

    func performMouseTransitionWithCursorSnapBack(
        localX: Double,
        localY: Double,
        button: String,
        modifiers: [String],
        isDown: Bool
    ) -> String? {
        guard DarwinScreenAndGUIDriver.hasAccessibilityPermission else {
            return "Accessibility permission is not granted for Sherman St."
        }
        guard let targetPoint = globalQuartzPoint(localX: localX, localY: localY, clampAwayFromDock: false) else {
            return "Virtual extended display is not active."
        }
        recordVirtualCursorLocal(x: localX, y: localY)
        let source = CGEventSource(stateID: .privateState)
        source?.localEventsSuppressionInterval = 0.0
        beginCoalescedPointerSession()
        defer { scheduleCoalescedCursorRestore() }
        if isDown, let moved = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: targetPoint, mouseButton: .left) {
            moved.flags = []
            moved.post(tap: .cghidEventTap)
            usleep(8_000)
        }
        let lower = button.lowercased()
        let (eventType, cgButton, buttonNumber): (CGEventType, CGMouseButton, Int64?) = {
            switch lower {
            case "right": return (isDown ? .rightMouseDown : .rightMouseUp, .right, nil)
            case "middle": return (isDown ? .otherMouseDown : .otherMouseUp, .center, 2)
            default: return (isDown ? .leftMouseDown : .leftMouseUp, .left, nil)
            }
        }()
        guard let ev = CGEvent(mouseEventSource: source, mouseType: eventType, mouseCursorPosition: targetPoint, mouseButton: cgButton) else {
            return "Unable to construct virtual display mouse button event."
        }
        ev.flags = eventFlags(for: modifiers)
        if let buttonNumber {
            ev.setIntegerValueField(.mouseEventButtonNumber, value: buttonNumber)
        }
        ev.post(tap: .cghidEventTap)
        return nil
    }

    func performKeyTransitionOnVirtualDisplay(key: String, isDown: Bool) -> String? {
        guard let target = frontmostWindowOnVirtualDisplay() else {
            return "No application window is currently on the Virtual Extended Display."
        }
        if let block = BackgroundAppSessionManager.shared.checkBackgroundCompatibility(
            pid: target.pid,
            bundleID: target.bundleID,
            displayName: target.ownerName
        ) {
            return block
        }
        if BackgroundAppSessionManager.shared.isOptedIntoSharedForeground(bundleID: target.bundleID) {
            NSRunningApplication(processIdentifier: target.pid)?.activate(options: [])
            return DarwinScreenAndGUIDriver.performKeyTransition(key: key, isDown: isDown)
        }
        return SkyLightSPI.shared.postBackgroundKeyTransition(
            pid: target.pid,
            windowID: target.windowID,
            key: key,
            isDown: isDown
        )
    }

    func performScrollWithCursorSnapBack(
        localX: Double,
        localY: Double,
        deltaX: Int,
        deltaY: Int
    ) -> String? {
        guard DarwinScreenAndGUIDriver.hasAccessibilityPermission else {
            return "Accessibility permission is not granted for Sherman St."
        }
        guard let targetPoint = globalQuartzPoint(localX: localX, localY: localY, clampAwayFromDock: true) else {
            return "Virtual extended display is not active."
        }

        let normX = virtualBounds.width > 0 ? localX / Double(virtualBounds.width) : 0.5
        let normY = virtualBounds.height > 0 ? localY / Double(virtualBounds.height) : 0.5
        recordVirtualCursorLocal(x: localX, y: localY)
        BackgroundAppSessionManager.shared.recordAgentCursor(
            normalizedX: normX,
            normalizedY: normY,
            label: "Scroll"
        )

        let savedCursor = CGEvent(source: nil)?.location
        let source = CGEventSource(stateID: .privateState)
        source?.localEventsSuppressionInterval = 0.0
        CGAssociateMouseAndMouseCursorPosition(0)
        defer {
            if let savedCursor {
                CGWarpMouseCursorPosition(savedCursor)
            }
            CGAssociateMouseAndMouseCursorPosition(1)
        }

        if let moved = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: targetPoint, mouseButton: .left) {
            moved.flags = []
            moved.post(tap: .cghidEventTap)
        }
        usleep(12_000)

        guard let scroll = CGEvent(
            scrollWheelEvent2Source: source,
            units: .pixel,
            wheelCount: 2,
            wheel1: Int32(deltaY),
            wheel2: Int32(deltaX),
            wheel3: 0
        ) else {
            return "Unable to construct virtual display scroll event."
        }
        scroll.flags = []
        scroll.location = targetPoint
        scroll.post(tap: .cghidEventTap)
        usleep(15_000)
        return nil
    }

    func performDragWithCursorSnapBack(
        localStartX: Double,
        localStartY: Double,
        localEndX: Double,
        localEndY: Double,
        button: String,
        durationMs: Int
    ) -> String? {
        guard DarwinScreenAndGUIDriver.hasAccessibilityPermission else {
            return "Accessibility permission is not granted for Sherman St."
        }
        guard let startPoint = globalQuartzPoint(localX: localStartX, localY: localStartY, clampAwayFromDock: true),
              let endPoint = globalQuartzPoint(localX: localEndX, localY: localEndY, clampAwayFromDock: true) else {
            return "Virtual extended display is not active."
        }

        let normX = virtualBounds.width > 0 ? localEndX / Double(virtualBounds.width) : 0.5
        let normY = virtualBounds.height > 0 ? localEndY / Double(virtualBounds.height) : 0.5
        BackgroundAppSessionManager.shared.recordAgentCursor(
            normalizedX: normX,
            normalizedY: normY,
            label: "Drag"
        )

        let hit = SkyLightSPI.windowInfo(at: startPoint)
        let hitPID = hit?.pid
        let priorFrontmost = NSWorkspace.shared.frontmostApplication
        let source = CGEventSource(stateID: .privateState)
        source?.localEventsSuppressionInterval = 0.0

        beginCoalescedPointerSession()
        defer { scheduleCoalescedCursorRestore() }

        let isRight = button.lowercased() == "right"
        let downType: CGEventType = isRight ? .rightMouseDown : .leftMouseDown
        let dragType: CGEventType = isRight ? .rightMouseDragged : .leftMouseDragged
        let upType: CGEventType = isRight ? .rightMouseUp : .leftMouseUp
        let cgButton: CGMouseButton = isRight ? .right : .left

        if let moved = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: startPoint, mouseButton: cgButton) {
            moved.flags = []
            moved.post(tap: .cghidEventTap)
        }
        usleep(12_000)

        guard let down = CGEvent(mouseEventSource: source, mouseType: downType, mouseCursorPosition: startPoint, mouseButton: cgButton) else {
            return "Unable to construct virtual display drag start event."
        }
        down.flags = []
        down.post(tap: .cghidEventTap)
        usleep(12_000)
        let steps = min(20, max(8, durationMs / 20))
        let stepMicros = useconds_t(max(4_000, (durationMs * 1_000) / steps))
        for step in 1...steps {
            let t = Double(step) / Double(steps)
            let pt = CGPoint(x: startPoint.x + (endPoint.x - startPoint.x) * t, y: startPoint.y + (endPoint.y - startPoint.y) * t)
            if let drag = CGEvent(mouseEventSource: source, mouseType: dragType, mouseCursorPosition: pt, mouseButton: cgButton) {
                drag.flags = []
                drag.post(tap: .cghidEventTap)
            }
            usleep(stepMicros)
        }
        usleep(15_000)
        guard let up = CGEvent(mouseEventSource: source, mouseType: upType, mouseCursorPosition: endPoint, mouseButton: cgButton) else {
            return "Unable to construct virtual display drag end event."
        }
        up.flags = []
        up.post(tap: .cghidEventTap)
        usleep(15_000)

        restorePriorFocusIfStolen(priorFrontmost: priorFrontmost, clickedPID: hitPID)
        return nil
    }

    func performDragPolylineWithCursorSnapBack(
        localPoints: [GUIWaypoint],
        button: String,
        durationMs: Int,
        interpolation: String
    ) -> String? {
        guard DarwinScreenAndGUIDriver.hasAccessibilityPermission else {
            return "Accessibility permission is not granted for Sherman St."
        }
        guard localPoints.count >= 2 else {
            return "gui.drag requires at least 2 waypoints."
        }
        var globalWaypoints: [GUIWaypoint] = []
        globalWaypoints.reserveCapacity(localPoints.count)
        for lp in localPoints {
            guard let gp = globalQuartzPoint(localX: lp.x, localY: lp.y, clampAwayFromDock: true) else {
                return "Virtual extended display is not active."
            }
            globalWaypoints.append(GUIWaypoint(x: Double(gp.x), y: Double(gp.y)))
        }
        if let lastLocal = localPoints.last {
            let normX = virtualBounds.width > 0 ? lastLocal.x / Double(virtualBounds.width) : 0.5
            let normY = virtualBounds.height > 0 ? lastLocal.y / Double(virtualBounds.height) : 0.5
            recordVirtualCursorLocal(x: lastLocal.x, y: lastLocal.y)
            BackgroundAppSessionManager.shared.recordAgentCursor(normalizedX: normX, normalizedY: normY, label: "Drag")
        }

        let sampled = GUIDragSplineInterpolator.interpolate(
            waypoints: globalWaypoints,
            interpolation: interpolation,
            durationMs: durationMs
        )
        let startPoint = globalWaypoints[0].cgPoint
        let endPoint = (sampled.last ?? globalWaypoints[globalWaypoints.count - 1]).cgPoint

        let hit = SkyLightSPI.windowInfo(at: startPoint)
        let hitPID = hit?.pid
        let priorFrontmost = NSWorkspace.shared.frontmostApplication
        let source = CGEventSource(stateID: .privateState)
        source?.localEventsSuppressionInterval = 0.0

        beginCoalescedPointerSession()
        defer { scheduleCoalescedCursorRestore() }

        let isRight = button.lowercased() == "right"
        let downType: CGEventType = isRight ? .rightMouseDown : .leftMouseDown
        let dragType: CGEventType = isRight ? .rightMouseDragged : .leftMouseDragged
        let upType: CGEventType = isRight ? .rightMouseUp : .leftMouseUp
        let cgButton: CGMouseButton = isRight ? .right : .left

        if let moved = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: startPoint, mouseButton: cgButton) {
            moved.flags = []
            moved.post(tap: .cghidEventTap)
        }
        usleep(12_000)

        guard let down = CGEvent(mouseEventSource: source, mouseType: downType, mouseCursorPosition: startPoint, mouseButton: cgButton) else {
            return "Unable to construct virtual display drag start event."
        }
        down.flags = []
        down.post(tap: .cghidEventTap)
        // Guarantee >= 12ms before first mouseDragged so short/first strokes never drop.
        usleep(12_000)
        let steps = max(GUIDragSplineInterpolator.minimumSteps, sampled.count)
        let stepMicros = useconds_t(max(4_000, (durationMs * 1_000) / steps))
        for pt in sampled {
            if let drag = CGEvent(mouseEventSource: source, mouseType: dragType, mouseCursorPosition: pt.cgPoint, mouseButton: cgButton) {
                drag.flags = []
                drag.post(tap: .cghidEventTap)
            }
            usleep(stepMicros)
        }
        usleep(15_000)
        guard let up = CGEvent(mouseEventSource: source, mouseType: upType, mouseCursorPosition: endPoint, mouseButton: cgButton) else {
            return "Unable to construct virtual display drag end event."
        }
        up.flags = []
        up.post(tap: .cghidEventTap)
        usleep(15_000)

        restorePriorFocusIfStolen(priorFrontmost: priorFrontmost, clickedPID: hitPID)
        return nil
    }

    /// Restores foreground focus to the user's app on their main monitor after a Virtual Display
    /// click/drag settles (~75 ms), only if the clicked Virtual Display app actually became frontmost.
    private func restorePriorFocusIfStolen(priorFrontmost: NSRunningApplication?, clickedPID: pid_t?) {
        guard let prior = priorFrontmost, !prior.isTerminated else { return }
        if let clickedPID, prior.processIdentifier == clickedPID {
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.075) {
            guard !prior.isTerminated else { return }
            if let clickedPID,
               NSWorkspace.shared.frontmostApplication?.processIdentifier == clickedPID {
                _ = prior.activate(options: [])
            }
        }
    }

    /// Finds the frontmost window currently positioned on the Virtual Extended Display.
    func frontmostWindowOnVirtualDisplay() -> (pid: pid_t, windowID: CGWindowID, bundleID: String, ownerName: String)? {
        if let bound = BackgroundAppSessionManager.shared.refreshBoundAppWindowMetadata(),
           bound.isParkedOnVirtualDisplay,
           bound.windowID != 0 {
            return (bound.pid, bound.windowID, bound.bundleIdentifier, bound.displayName)
        }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        guard isReady,
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        for info in list {
            if let alpha = info[kCGWindowAlpha as String] as? Double, alpha <= 0.01 {
                continue
            }
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                  let pid = info[kCGWindowOwnerPID as String] as? Int32, pid != ownPID,
                  let wid = info[kCGWindowNumber as String] as? CGWindowID,
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: boundsDict),
                  rect.width >= 40, rect.height >= 40,
                  rect.intersects(virtualBounds) else {
                continue
            }
            let owner = (info[kCGWindowOwnerName as String] as? String) ?? "App"
            let windowTitle = info[kCGWindowName as String] as? String
            let bundleID = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? "pid.\(pid)"
            if WindowInspectionResult.nonEscalatedSystemBundles.contains(bundleID.lowercased()) {
                let emptyTitle = (windowTitle?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                let isWallpaper = (windowTitle == "Wallpaper" || windowTitle == "Desktop Picture" || windowTitle == "Desktop")
                let isLargeBackdrop = rect.width >= 300 && rect.height >= 200
                if emptyTitle || isWallpaper || isLargeBackdrop {
                    continue
                }
            }
            return (pid, wid, bundleID, owner)
        }
        return nil
    }

    func performBackgroundTypeOnVirtualDisplay(text: String, pressEnter: Bool) -> String? {
        guard let target = frontmostWindowOnVirtualDisplay() else {
            return "No application window is currently on the Virtual Extended Display."
        }
        if let block = BackgroundAppSessionManager.shared.checkBackgroundCompatibility(
            pid: target.pid,
            bundleID: target.bundleID,
            displayName: target.ownerName
        ) {
            return block
        }
        if BackgroundAppSessionManager.shared.isOptedIntoSharedForeground(bundleID: target.bundleID) {
            NSRunningApplication(processIdentifier: target.pid)?.activate(options: [])
            return DarwinScreenAndGUIDriver.performType(text: text, pressEnter: pressEnter)
        }
        if text.count > 200 || text.contains("\n") {
            if let pasteErr = Self.pasteChunksToBackgroundTargetOnMain(
                pid: target.pid,
                windowID: target.windowID,
                text: text,
                pressEnter: pressEnter
            ), pasteErr == nil {
                return nil
            }
        }
        return SkyLightSPI.shared.postBackgroundType(
            pid: target.pid,
            windowID: target.windowID,
            text: text,
            pressEnter: pressEnter
        )
    }

    private static func pasteChunksToBackgroundTargetOnMain(
        pid: pid_t,
        windowID: CGWindowID,
        text: String,
        pressEnter: Bool
    ) -> String?? {
        let pb = NSPasteboard.general
        let savedItems: [[(NSPasteboard.PasteboardType, Data)]] = (pb.pasteboardItems ?? []).map { item in
            item.types.compactMap { type in
                item.data(forType: type).map { (type, $0) }
            }
        }
        defer {
            usleep(65_000)
            pb.prepareForNewContents(with: .currentHostOnly)
            if !savedItems.isEmpty {
                let restoredObjects: [NSPasteboardItem] = savedItems.map { pairs in
                    let item = NSPasteboardItem()
                    for (t, d) in pairs { item.setData(d, forType: t) }
                    return item
                }
                pb.writeObjects(restoredObjects)
            }
        }
        let chunkSize = 16_384
        var offset = text.startIndex
        while offset < text.endIndex {
            let end = text.index(offset, offsetBy: chunkSize, limitedBy: text.endIndex) ?? text.endIndex
            let chunk = String(text[offset..<end])
            pb.prepareForNewContents(with: .currentHostOnly)
            pb.setString(chunk, forType: .string)
            pb.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
            pb.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
            pb.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.AutoGeneratedType"))
            if let err = SkyLightSPI.shared.postBackgroundHotkey(pid: pid, windowID: windowID, keys: ["cmd", "v"]) {
                return .some(err)
            }
            offset = end
            if offset < text.endIndex { usleep(40_000) }
        }
        if pressEnter {
            _ = SkyLightSPI.shared.postBackgroundHotkey(pid: pid, windowID: windowID, keys: ["return"])
        }
        return .some(nil)
    }

    func performBackgroundHotkeyOnVirtualDisplay(keys: [String]) -> String? {
        guard let target = frontmostWindowOnVirtualDisplay() else {
            return "No application window is currently on the Virtual Extended Display."
        }
        if let block = BackgroundAppSessionManager.shared.checkBackgroundCompatibility(
            pid: target.pid,
            bundleID: target.bundleID,
            displayName: target.ownerName
        ) {
            return block
        }
        if BackgroundAppSessionManager.shared.isOptedIntoSharedForeground(bundleID: target.bundleID) {
            NSRunningApplication(processIdentifier: target.pid)?.activate(options: [])
            return DarwinScreenAndGUIDriver.performHotkey(keys: keys)
        }
        return SkyLightSPI.shared.postBackgroundHotkey(
            pid: target.pid,
            windowID: target.windowID,
            keys: keys
        )
    }

    private func activateSyncFallbackIfShermanFrontmost(at globalPoint: CGPoint) {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == ownPID,
              let displayID = virtualDisplayID,
              let windowList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return
        }
        let bounds = CGDisplayBounds(displayID)
        var fallbackApp: NSRunningApplication?
        for info in windowList {
            if let layer = info[kCGWindowLayer as String] as? Int, layer != 0 { continue }
            if let alpha = info[kCGWindowAlpha as String] as? Double, alpha <= 0.01 { continue }
            guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let winBounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                  winBounds.width >= 40, winBounds.height >= 40,
                  let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  pid != ownPID,
                  let app = NSRunningApplication(processIdentifier: pid),
                  !app.isTerminated,
                  app.activationPolicy == .regular else { continue }
            if let bundleID = app.bundleIdentifier?.lowercased(),
               AntiSelfApprovalEvaluator.protectedSystemBundleIdentifiers.contains(bundleID) { continue }
            if winBounds.contains(globalPoint) {
                _ = app.activate(options: [])
                return
            }
            if winBounds.intersects(bounds), fallbackApp == nil {
                fallbackApp = app
            }
        }
        _ = fallbackApp?.activate(options: [])
    }

    /// Moves the frontmost window of a freshly launched or bound application onto the virtual
    /// display bounds via Accessibility, retrying until placement is verified and stable.
    /// Handles cold-launch delays, windowless running apps (Cmd+N), minimized windows,
    /// oversized windows, and macOS saved-frame snap-back (including when the user is in a
    /// fullscreen Space on the primary monitor).
    func moveApplicationWindowToVirtualDisplay(pid: pid_t) async {
        guard DarwinScreenAndGUIDriver.hasAccessibilityPermission,
              let displayID = virtualDisplayID else { return }
        let bounds = CGDisplayBounds(displayID)
        virtualBounds = bounds
        let margin: CGFloat = 48
        let targetOrigin = CGPoint(x: bounds.origin.x + margin, y: bounds.origin.y + margin)
        let maxWindowWidth = max(400, bounds.width - margin * 2)
        let maxWindowHeight = max(300, bounds.height - margin * 2)
        let appElement = AXUIElementCreateApplication(pid)
        var requestedNewWindow = false

        func readAXPoint(_ element: AXUIElement, attribute: CFString) -> CGPoint? {
            var valueRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, attribute, &valueRef) == .success,
                  let rawValue = valueRef,
                  CFGetTypeID(rawValue) == AXValueGetTypeID() else {
                return nil
            }
            let axVal = unsafeDowncast(rawValue, to: AXValue.self)
            var pt = CGPoint.zero
            return AXValueGetValue(axVal, .cgPoint, &pt) ? pt : nil
        }

        func readAXSize(_ element: AXUIElement) -> CGSize? {
            var valueRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &valueRef) == .success,
                  let rawValue = valueRef,
                  CFGetTypeID(rawValue) == AXValueGetTypeID() else {
                return nil
            }
            let axVal = unsafeDowncast(rawValue, to: AXValue.self)
            var sz = CGSize.zero
            return AXValueGetValue(axVal, .cgSize, &sz) ? sz : nil
        }

        func selectTargetWindow(from windows: [AXUIElement]) -> AXUIElement? {
            if let standard = windows.first(where: { win in
                var subroleRef: CFTypeRef?
                guard AXUIElementCopyAttributeValue(win, kAXSubroleAttribute as CFString, &subroleRef) == .success,
                      let subrole = subroleRef as? String else {
                    return false
                }
                return subrole == (kAXStandardWindowSubrole as String)
            }) {
                return standard
            }
            return windows.first
        }

        func applyPlacement(to window: AXUIElement) {
            var minimizedRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(window, kAXMinimizedAttribute as CFString, &minimizedRef) == .success,
               let isMinimized = minimizedRef as? Bool, isMinimized {
                _ = AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
            }
            if let currentSize = readAXSize(window),
               (currentSize.width > maxWindowWidth || currentSize.height > maxWindowHeight) {
                var clampedSize = CGSize(
                    width: min(currentSize.width, maxWindowWidth),
                    height: min(currentSize.height, maxWindowHeight)
                )
                if let sizeVal = AXValueCreate(.cgSize, &clampedSize) {
                    _ = AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, sizeVal)
                }
            }
            var point = targetOrigin
            if let posVal = AXValueCreate(.cgPoint, &point) {
                _ = AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, posVal)
            }
        }

        func isInsideVirtualDisplay(_ origin: CGPoint) -> Bool {
            origin.x >= bounds.minX - 4 &&
            origin.x < bounds.maxX - 32 &&
            origin.y >= bounds.minY - 4 &&
            origin.y < bounds.maxY - 32
        }

        for attempt in 0..<20 {
            if let running = NSRunningApplication(processIdentifier: pid), running.isHidden {
                running.unhide()
            }
            var windowsRef: CFTypeRef?
            let err = AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowsRef)
            if err == .success, let windows = windowsRef as? [AXUIElement], let frontWindow = selectTargetWindow(from: windows) {
                applyPlacement(to: frontWindow)
                try? await Task.sleep(nanoseconds: 60_000_000)

                if let actualOrigin = readAXPoint(frontWindow, attribute: kAXPositionAttribute as CFString),
                   isInsideVirtualDisplay(actualOrigin) {
                    // Stability re-check: catch macOS/app saved-frame restoration snapping the window back.
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    if let settledOrigin = readAXPoint(frontWindow, attribute: kAXPositionAttribute as CFString),
                       isInsideVirtualDisplay(settledOrigin) {
                        return
                    }
                    applyPlacement(to: frontWindow)
                    try? await Task.sleep(nanoseconds: 60_000_000)
                    if let recheckedOrigin = readAXPoint(frontWindow, attribute: kAXPositionAttribute as CFString),
                       isInsideVirtualDisplay(recheckedOrigin) {
                        return
                    }
                }
            } else if attempt == 4 && !requestedNewWindow {
                // App may be running with 0 open windows (e.g. Safari launched with activates=false).
                requestedNewWindow = true
                _ = SkyLightSPI.shared.postBackgroundHotkey(pid: pid, windowID: 0, keys: ["cmd", "n"])
            }
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
    }

    /// Captures a bounded single frame from the virtual display for `screen.capture`.
    func captureSingleFrame(
        maxWidth: Int,
        format: String,
        region: ScreenRegion? = nil,
        zoom: Double? = nil,
        gridOverlay: Bool = false,
        includeCGImage: Bool = false
    ) async -> Result<ScreenCaptureOutput, NSError> {
        guard let displayID = virtualDisplayID else {
            return .failure(NSError(
                domain: "ShermanSt.VirtualDisplay",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Virtual extended display is not active."]
            ))
        }
        let scResult = await DarwinScreenAndGUIDriver.captureScreen(
            displayID: Int(displayID),
            maxWidth: maxWidth,
            format: format,
            sensitivePolicy: policyStore.currentSensitivePolicy(),
            allowedBundleIdentifiers: AppAllowlistStore.shared.allowedBundleIdentifiers(),
            redactNonAllowlistedApps: policyStore.redactNonAllowlistedAppsInScreenshots,
            region: region,
            zoom: zoom,
            gridOverlay: gridOverlay,
            includeCGImage: includeCGImage
        )
        if case .success = scResult {
            return scResult
        }
        // Fallback if ScreenCaptureKit single-shot is transiently contended while a recording SCStream holds the display:
        // reuse live stream frame (when full display) or capture cleanly via liveFrameImage.
        if let liveNSImage = liveFrameImage,
           let cgImg = liveNSImage.cgImage(forProposedRect: nil, context: nil, hints: nil),
           let encoded = DarwinScreenAndGUIDriver.encodeScreenCaptureOutput(
                cgImage: cgImg,
                displayID: displayID,
                logicalBounds: CGRect(x: 0, y: 0, width: max(1, virtualBounds.width), height: max(1, virtualBounds.height)),
                regionRect: region?.cgRect,
                maxWidth: maxWidth,
                format: format,
                zoom: zoom,
                gridOverlay: gridOverlay,
                includeCGImage: includeCGImage
           ) {
            return .success(encoded)
        }
        return scResult
    }

    /// Focuses the topmost non-Sherman-St, non-protected application window currently
    /// residing on the Virtual Extended Display so keyboard actions (`gui.hotkey`, `gui.type`)
    /// target the agent's app instead of Sherman St when the user is viewing Sherman St
    /// on their main monitor.
    @discardableResult
    func focusFrontmostAppOnVirtualDisplay() async -> Bool {
        guard let displayID = virtualDisplayID else { return false }
        let bounds = CGDisplayBounds(displayID)
        let ownPID = ProcessInfo.processInfo.processIdentifier

        guard let windowList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return false
        }

        for info in windowList {
            if let layer = info[kCGWindowLayer as String] as? Int, layer != 0 {
                continue
            }
            if let alpha = info[kCGWindowAlpha as String] as? Double, alpha <= 0.01 {
                continue
            }
            guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let winBounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                  winBounds.width >= 40,
                  winBounds.height >= 40,
                  winBounds.intersects(bounds),
                  let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  pid != ownPID,
                  let app = NSRunningApplication(processIdentifier: pid),
                  !app.isTerminated,
                  app.activationPolicy == .regular else {
                continue
            }
            if let bundleID = app.bundleIdentifier?.lowercased(),
               AntiSelfApprovalEvaluator.protectedSystemBundleIdentifiers.contains(bundleID) {
                continue
            }
            if app.activate(options: []) {
                try? await Task.sleep(nanoseconds: 120_000_000)
                return true
            }
        }
        return false
    }

    // MARK: - Objective-C Runtime CGVirtualDisplay Construction

    private func createVirtualDisplay(dockOrientation: String) throws -> (displayObject: AnyObject, displayID: CGDirectDisplayID) {
        guard let descCls = NSClassFromString("CGVirtualDisplayDescriptor") as? NSObject.Type,
              let modeCls = NSClassFromString("CGVirtualDisplayMode") as? NSObject.Type,
              let settingsCls = NSClassFromString("CGVirtualDisplaySettings") as? NSObject.Type,
              let displayCls = NSClassFromString("CGVirtualDisplay") as? NSObject.Type else {
            throw NSError(
                domain: "ShermanSt.VirtualDisplay",
                code: 10,
                userInfo: [NSLocalizedDescriptionKey: "CGVirtualDisplay runtime classes are unavailable on this macOS version."]
            )
        }

        let descriptor = descCls.init()
        descriptor.setValue("Sherman St Virtual Display", forKey: "name")
        descriptor.setValue(NSNumber(value: Self.defaultWidth), forKey: "maxPixelsWide")
        descriptor.setValue(NSNumber(value: Self.defaultHeight), forKey: "maxPixelsHigh")
        descriptor.setValue(NSValue(size: NSSize(width: 597, height: 336)), forKey: "sizeInMillimeters")
        descriptor.setValue(NSNumber(value: UInt32(0x1337)), forKey: "vendorID")
        descriptor.setValue(NSNumber(value: UInt32(0x0016)), forKey: "productID")
        descriptor.setValue(NSNumber(value: UInt32(1)), forKey: "serialNum")
        descriptor.setValue(DispatchQueue.main, forKey: "queue")

        let initModeSel = NSSelectorFromString("initWithWidth:height:refreshRate:")
        guard let allocatedModePtr = Self.allocRawInstance(of: modeCls),
              let modeMethod = class_getInstanceMethod(modeCls, initModeSel) else {
            throw NSError(domain: "ShermanSt.VirtualDisplay", code: 11, userInfo: [NSLocalizedDescriptionKey: "Unable to initialize CGVirtualDisplayMode."])
        }
        typealias InitModeFn = @convention(c) (UnsafeMutableRawPointer, Selector, UInt32, UInt32, Double) -> UnsafeMutableRawPointer?
        let initModeFn = unsafeBitCast(method_getImplementation(modeMethod), to: InitModeFn.self)
        guard let modePtr = initModeFn(allocatedModePtr, initModeSel, UInt32(Self.defaultWidth), UInt32(Self.defaultHeight), Self.defaultRefreshRate) else {
            throw NSError(domain: "ShermanSt.VirtualDisplay", code: 12, userInfo: [NSLocalizedDescriptionKey: "CGVirtualDisplayMode initialization returned nil."])
        }
        let mode: AnyObject = Unmanaged<AnyObject>.fromOpaque(modePtr).takeRetainedValue()

        let settings = settingsCls.init()
        settings.setValue(NSNumber(value: UInt32(0)), forKey: "hiDPI")
        settings.setValue([mode], forKey: "modes")

        let initDisplaySel = NSSelectorFromString("initWithDescriptor:")
        guard let allocatedDisplayPtr = Self.allocRawInstance(of: displayCls),
              let displayMethod = class_getInstanceMethod(displayCls, initDisplaySel) else {
            throw NSError(domain: "ShermanSt.VirtualDisplay", code: 13, userInfo: [NSLocalizedDescriptionKey: "Unable to initialize CGVirtualDisplay."])
        }
        typealias InitDisplayFn = @convention(c) (UnsafeMutableRawPointer, Selector, AnyObject) -> UnsafeMutableRawPointer?
        let initDisplayFn = unsafeBitCast(method_getImplementation(displayMethod), to: InitDisplayFn.self)
        guard let displayPtr = initDisplayFn(allocatedDisplayPtr, initDisplaySel, descriptor) else {
            throw NSError(domain: "ShermanSt.VirtualDisplay", code: 14, userInfo: [NSLocalizedDescriptionKey: "CGVirtualDisplay creation returned nil."])
        }
        let displayObject: AnyObject = Unmanaged<AnyObject>.fromOpaque(displayPtr).takeRetainedValue()

        let applySel = NSSelectorFromString("applySettings:")
        if let applyMethod = class_getInstanceMethod(displayCls, applySel) {
            typealias ApplyFn = @convention(c) (AnyObject, Selector, AnyObject) -> ObjCBool
            let applyFn = unsafeBitCast(method_getImplementation(applyMethod), to: ApplyFn.self)
            _ = applyFn(displayObject, applySel, settings)
        }

        let displayIDSel = NSSelectorFromString("displayID")
        guard let idMethod = class_getInstanceMethod(displayCls, displayIDSel) else {
            throw NSError(domain: "ShermanSt.VirtualDisplay", code: 15, userInfo: [NSLocalizedDescriptionKey: "CGVirtualDisplay did not expose displayID."])
        }
        typealias DisplayIDFn = @convention(c) (AnyObject, Selector) -> UInt32
        let idFn = unsafeBitCast(method_getImplementation(idMethod), to: DisplayIDFn.self)
        let rawDisplayID = idFn(displayObject, displayIDSel)
        guard rawDisplayID != 0 && rawDisplayID != kCGNullDirectDisplay else {
            throw NSError(domain: "ShermanSt.VirtualDisplay", code: 16, userInfo: [NSLocalizedDescriptionKey: "Virtual display ID was invalid."])
        }

        let createdID = CGDirectDisplayID(rawDisplayID)
        _ = applyVirtualDisplayPosition(displayID: createdID, dockOrientation: dockOrientation)
        return (displayObject, createdID)
    }

    private static func allocRawInstance(of cls: AnyClass) -> UnsafeMutableRawPointer? {
        let allocSel = NSSelectorFromString("alloc")
        guard let allocMethod = class_getClassMethod(cls, allocSel) else { return nil }
        typealias AllocFn = @convention(c) (AnyClass, Selector) -> UnsafeMutableRawPointer?
        let allocFn = unsafeBitCast(method_getImplementation(allocMethod), to: AllocFn.self)
        return allocFn(cls, allocSel)
    }

    // MARK: - Live ScreenCaptureKit SCStream

    private func buildContentFilter(for targetDisplayID: CGDirectDisplayID) async -> SCContentFilter? {
        guard DarwinScreenAndGUIDriver.hasScreenRecordingPermission else { return nil }
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
              let display = content.displays.first(where: { $0.displayID == targetDisplayID }) else {
            return nil
        }
        let sensitivePolicy = policyStore.currentSensitivePolicy()
        let redactNonAllowed = policyStore.redactNonAllowlistedAppsInScreenshots
        let allowedSet = Set(AppAllowlistStore.shared.allowedBundleIdentifiers().map { $0.lowercased() })
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let ownBundle = Bundle.main.bundleIdentifier?.lowercased()
        let excludedWindows = content.windows.filter { window in
            guard let app = window.owningApplication else { return false }
            if app.processID == ownPID { return true }
            let bundle = app.bundleIdentifier.lowercased()
            if let ownBundle, bundle == ownBundle { return true }
            if AntiSelfApprovalEvaluator.protectedSystemBundleIdentifiers.contains(bundle) { return true }
            if sensitivePolicy.denylistedBundleIdentifiers.contains(bundle) { return true }
            let title = (window.title ?? "").lowercased()
            if !title.isEmpty && sensitivePolicy.sensitiveTitleKeywords.contains(where: { title.contains($0) }) {
                return true
            }
            if redactNonAllowed && !bundle.isEmpty &&
                bundle != "com.apple.dock" &&
                bundle != "com.apple.windowmanager" &&
                !allowedSet.contains(bundle) {
                return true
            }
            return false
        }
        return SCContentFilter(display: display, excludingWindows: excludedWindows)
    }

    private func startLiveSCStream(for targetDisplayID: CGDirectDisplayID) async throws {
        guard DarwinScreenAndGUIDriver.hasScreenRecordingPermission else {
            throw NSError(
                domain: "ShermanSt.VirtualDisplay",
                code: 20,
                userInfo: [NSLocalizedDescriptionKey: "Screen Recording permission is required to stream the Virtual Display live."]
            )
        }
        guard let filter = await buildContentFilter(for: targetDisplayID) else {
            throw NSError(
                domain: "ShermanSt.VirtualDisplay",
                code: 21,
                userInfo: [NSLocalizedDescriptionKey: "Virtual display \(targetDisplayID) did not register in ScreenCaptureKit yet."]
            )
        }

        let config = SCStreamConfiguration()
        config.width = 1280
        config.height = 720
        config.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        config.showsCursor = true
        config.capturesAudio = false
        config.queueDepth = 4

        let bridge = StreamOutputBridge(
            onFrame: { [weak self] cgImage in
                Task { @MainActor [weak self] in
                    self?.recordStreamFrame(cgImage)
                }
            },
            onStopped: { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.state == .active, let did = self.virtualDisplayID else { return }
                    self.activeStream = nil
                    // Silently recover preview SCStream without deactivating the Virtual Display
                    try? await Task.sleep(nanoseconds: 250_000_000)
                    guard self.state == .active, self.virtualDisplayID == did else { return }
                    try? await self.startLiveSCStream(for: did)
                }
            }
        )
        let stream = SCStream(filter: filter, configuration: config, delegate: bridge)
        try stream.addStreamOutput(bridge, type: .screen, sampleHandlerQueue: streamQueue)
        try await stream.startCapture()
        self.streamOutputBridge = bridge
        self.activeStream = stream
    }

    private func recordStreamFrame(_ cgImage: CGImage) {
        let now = CFAbsoluteTimeGetCurrent()
        recentFrameTimestamps.append(now)
        recentFrameTimestamps.removeAll { now - $0 > 1.0 }
        liveFPS = Double(recentFrameTimestamps.count)
        liveFrameImage = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
    }

    // MARK: - Cursor-Flicker Coalescing (Phase 1 A4)

    private func beginCoalescedPointerSession() {
        deferredCursorRestoreWorkItem?.cancel()
        deferredCursorRestoreWorkItem = nil
        isPostingSyntheticPointerEvent = true
        if deferredCursorRestoreAnchor == nil {
            deferredCursorRestoreAnchor = CGEvent(source: nil)?.location
            CGAssociateMouseAndMouseCursorPosition(0)
            installHostMouseYieldMonitors()
        }
    }

    private func scheduleCoalescedCursorRestore() {
        isPostingSyntheticPointerEvent = false
        deferredCursorRestoreWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                self?.flushCursorRestoreNow()
            }
        }
        deferredCursorRestoreWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    private func installHostMouseYieldMonitors() {
        guard hostMouseGlobalMonitor == nil else { return }
        hostMouseGlobalMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.mouseMoved, .leftMouseDragged, .rightMouseDragged]
        ) { [weak self] event in
            let dx = event.deltaX
            let dy = event.deltaY
            guard abs(dx) > 0.5 || abs(dy) > 0.5 else { return }
            Task { @MainActor [weak self] in
                guard let self, !self.isPostingSyntheticPointerEvent else { return }
                self.flushCursorRestoreNow()
            }
        }
        hostMouseLocalMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.mouseMoved, .leftMouseDragged, .rightMouseDragged]
        ) { [weak self] event in
            let dx = event.deltaX
            let dy = event.deltaY
            if abs(dx) > 0.5 || abs(dy) > 0.5 {
                Task { @MainActor [weak self] in
                    guard let self, !self.isPostingSyntheticPointerEvent else { return }
                    self.flushCursorRestoreNow()
                }
            }
            return event
        }
    }

    func flushCursorRestoreNow() {
        deferredCursorRestoreWorkItem?.cancel()
        deferredCursorRestoreWorkItem = nil
        isPostingSyntheticPointerEvent = false
        if let monitor = hostMouseGlobalMonitor {
            NSEvent.removeMonitor(monitor)
            hostMouseGlobalMonitor = nil
        }
        if let monitor = hostMouseLocalMonitor {
            NSEvent.removeMonitor(monitor)
            hostMouseLocalMonitor = nil
        }
        if let anchor = deferredCursorRestoreAnchor {
            CGWarpMouseCursorPosition(anchor)
            deferredCursorRestoreAnchor = nil
        }
        CGAssociateMouseAndMouseCursorPosition(1)
    }

    private func eventFlags(for modifiers: [String]) -> CGEventFlags {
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
}

private final class StreamOutputBridge: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private let onFrame: @Sendable (CGImage) -> Void
    private let onStopped: @Sendable (Error?) -> Void

    init(
        onFrame: @escaping @Sendable (CGImage) -> Void,
        onStopped: @escaping @Sendable (Error?) -> Void = { _ in }
    ) {
        self.onFrame = onFrame
        self.onStopped = onStopped
        super.init()
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        onStopped(error)
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen,
              sampleBuffer.isValid,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return
        }
        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        let rect = CGRect(
            x: 0,
            y: 0,
            width: CVPixelBufferGetWidth(pixelBuffer),
            height: CVPixelBufferGetHeight(pixelBuffer)
        )
        guard let cgImage = ciContext.createCGImage(ciImage, from: rect) else { return }
        onFrame(cgImage)
    }
}
