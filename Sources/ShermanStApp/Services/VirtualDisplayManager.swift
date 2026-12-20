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

    private let policyStore: SupervisedGUIPolicyStore
    private let activityLog: LocalActivityLog
    private var authority: CanonicalCommitAuthority?
    private let streamQueue = DispatchQueue(label: "ShermanSt.VirtualDisplay.SCStream", qos: .userInteractive)

    private var retainedVirtualDisplay: AnyObject?
    private var activeStream: SCStream?
    private var streamOutputBridge: StreamOutputBridge?
    private var recentFrameTimestamps: [CFAbsoluteTime] = []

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
        state == .active && virtualDisplayID != nil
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

    /// Performs click on virtual display coordinates with synthetic mouseMoved pre-hover
    /// and guaranteed decoupled host cursor snap-back via `defer`.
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

        activateSyncFallbackIfShermanFrontmost(at: targetPoint)

        let savedCursor = CGEvent(source: nil)?.location
        CGAssociateMouseAndMouseCursorPosition(0)
        defer {
            if let savedCursor {
                CGWarpMouseCursorPosition(savedCursor)
            }
            CGAssociateMouseAndMouseCursorPosition(1)
        }

        CGWarpMouseCursorPosition(targetPoint)
        if let moved = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: targetPoint, mouseButton: .left) {
            moved.post(tap: .cghidEventTap)
        }
        usleep(9_000)

        let flags = eventFlags(for: modifiers)
        let (downType, upType, cgButton, clicks): (CGEventType, CGEventType, CGMouseButton, Int) = {
            switch button {
            case "right": return (.rightMouseDown, .rightMouseUp, .right, 1)
            case "double": return (.leftMouseDown, .leftMouseUp, .left, 2)
            default: return (.leftMouseDown, .leftMouseUp, .left, 1)
            }
        }()

        for clickIndex in 1...clicks {
            guard let down = CGEvent(mouseEventSource: nil, mouseType: downType, mouseCursorPosition: targetPoint, mouseButton: cgButton),
                  let up = CGEvent(mouseEventSource: nil, mouseType: upType, mouseCursorPosition: targetPoint, mouseButton: cgButton) else {
                return "Unable to construct virtual display mouse click event."
            }
            down.flags = flags
            up.flags = flags
            down.setIntegerValueField(.mouseEventClickState, value: Int64(clickIndex))
            up.setIntegerValueField(.mouseEventClickState, value: Int64(clickIndex))
            down.post(tap: .cghidEventTap)
            usleep(2_000)
            up.post(tap: .cghidEventTap)
            if clickIndex < clicks { usleep(4_000) }
        }
        usleep(12_000)

        return nil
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

        activateSyncFallbackIfShermanFrontmost(at: targetPoint)

        let savedCursor = CGEvent(source: nil)?.location
        CGAssociateMouseAndMouseCursorPosition(0)
        defer {
            if let savedCursor {
                CGWarpMouseCursorPosition(savedCursor)
            }
            CGAssociateMouseAndMouseCursorPosition(1)
        }

        CGWarpMouseCursorPosition(targetPoint)
        if let moved = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: targetPoint, mouseButton: .left) {
            moved.post(tap: .cghidEventTap)
        }
        usleep(9_000)

        guard let scroll = CGEvent(
            scrollWheelEvent2Source: nil,
            units: .pixel,
            wheelCount: 2,
            wheel1: Int32(deltaY),
            wheel2: Int32(deltaX),
            wheel3: 0
        ) else {
            return "Unable to construct virtual display scroll event."
        }
        scroll.location = targetPoint
        scroll.post(tap: .cghidEventTap)
        usleep(12_000)
        return nil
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

    /// Moves the frontmost window of a freshly launched application onto the virtual display bounds via Accessibility.
    func moveApplicationWindowToVirtualDisplay(pid: pid_t) async {
        guard DarwinScreenAndGUIDriver.hasAccessibilityPermission,
              let displayID = virtualDisplayID else { return }
        let bounds = CGDisplayBounds(displayID)
        let targetOrigin = CGPoint(x: bounds.origin.x + 48, y: bounds.origin.y + 48)
        let appElement = AXUIElementCreateApplication(pid)

        for _ in 0..<8 {
            var windowsRef: CFTypeRef?
            let err = AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowsRef)
            if err == .success, let windows = windowsRef as? [AXUIElement], let frontWindow = windows.first {
                var point = targetOrigin
                if let axValue = AXValueCreate(.cgPoint, &point) {
                    _ = AXUIElementSetAttributeValue(frontWindow, kAXPositionAttribute as CFString, axValue)
                }
                return
            }
            try? await Task.sleep(nanoseconds: 180_000_000)
        }
    }

    /// Captures a bounded single frame from the virtual display for `screen.capture`.
    func captureSingleFrame(maxWidth: Int, format: String) async -> Result<ScreenCaptureOutput, NSError> {
        guard let displayID = virtualDisplayID else {
            return .failure(NSError(
                domain: "ShermanSt.VirtualDisplay",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Virtual extended display is not active."]
            ))
        }
        return await DarwinScreenAndGUIDriver.captureScreen(
            displayID: Int(displayID),
            maxWidth: maxWidth,
            format: format,
            sensitivePolicy: policyStore.currentSensitivePolicy(),
            allowedBundleIdentifiers: AppAllowlistStore.shared.allowedBundleIdentifiers(),
            redactNonAllowlistedApps: policyStore.redactNonAllowlistedAppsInScreenshots
        )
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

        let bridge = StreamOutputBridge { [weak self] cgImage in
            Task { @MainActor [weak self] in
                self?.recordStreamFrame(cgImage)
            }
        }
        let stream = SCStream(filter: filter, configuration: config, delegate: nil)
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

private final class StreamOutputBridge: NSObject, SCStreamOutput, @unchecked Sendable {
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private let onFrame: @Sendable (CGImage) -> Void

    init(onFrame: @escaping @Sendable (CGImage) -> Void) {
        self.onFrame = onFrame
        super.init()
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
