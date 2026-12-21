import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import ImageIO
import ShermanStCore
import UniformTypeIdentifiers

/// Manages zero-interruption background control of a bound local macOS application across both
/// Local mode (window stays in place on your desktop) and Virtual mode (window moves onto
/// Sherman St's hidden `CGVirtualDisplay`), plus the "Hide Completely" toggle, isolated agent
/// clipboard, visual Agent Cursor overlay, and fail-closed incompatible-app prompt.
@MainActor
final class BackgroundAppSessionManager: ObservableObject {
    static let shared = BackgroundAppSessionManager()

    struct SelectableAppItem: Identifiable, Equatable, Sendable {
        let pid: pid_t
        let bundleIdentifier: String
        let displayName: String

        var id: pid_t { pid }
    }

    struct BoundTargetApp: Identifiable, Equatable, Sendable {
        let pid: pid_t
        let bundleIdentifier: String
        let displayName: String
        var windowID: CGWindowID
        var windowFrame: CGRect
        var originalFrame: CGRect?
        var isParkedOnVirtualDisplay: Bool

        var id: pid_t { pid }

        var isChromiumOrElectron: Bool {
            let lower = bundleIdentifier.lowercased()
            return lower.contains("chrome")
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
        }
    }

    struct IncompatibleAppNotice: Identifiable, Equatable, Sendable {
        let id = UUID()
        let pid: pid_t
        let bundleIdentifier: String
        let displayName: String
        let reason: String
    }

    @Published private(set) var boundApp: BoundTargetApp? = nil
    @Published var hideCompletely: Bool = false
    @Published private(set) var liveBoundWindowImage: NSImage? = nil
    @Published private(set) var liveBoundWindowSize: CGSize = CGSize(width: 1280, height: 800)
    @Published private(set) var agentCursorNormalizedPoint: CGPoint? = nil
    @Published private(set) var agentCursorActionLabel: String? = nil
    @Published private(set) var agentCursorPulseToken: UUID = UUID()
    @Published private(set) var incompatibleAppPrompt: IncompatibleAppNotice? = nil
    @Published private(set) var sharedForegroundOptInBundleIDs: Set<String> = []
    @Published private(set) var statusMessage: String? = nil

    private var previewTask: Task<Void, Never>? = nil
    private var cursorFadeTask: Task<Void, Never>? = nil
    private var agentClipboardText: String = ""

    /// Bundle ID prefixes for OpenGL/Metal/game engines whose event loops ignore per-PID SkyLight events.
    private static let knownIncompatibleBundlePrefixes: [String] = [
        "org.blenderfoundation.blender",
        "com.unity3d.",
        "com.epicgames.",
        "com.valvesoftware.steam",
        "com.blizzard.",
        "com.riotgames."
    ]

    private init() {}

    // MARK: - Running Apps Discovery

    func runningSelectableApps() -> [SelectableAppItem] {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        return NSWorkspace.shared.runningApplications
            .filter { app in
                app.activationPolicy == .regular
                    && app.processIdentifier != ownPID
                    && !app.isTerminated
            }
            .compactMap { app in
                let name = app.localizedName ?? app.bundleIdentifier ?? "App (\(app.processIdentifier))"
                let bid = app.bundleIdentifier ?? "pid.\(app.processIdentifier)"
                return SelectableAppItem(pid: app.processIdentifier, bundleIdentifier: bid, displayName: name)
            }
            .sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }

    // MARK: - App Binding & Window Placement (Local vs Virtual + Hide Completely)

    func bindApp(
        pid: pid_t,
        virtualDisplayManager: VirtualDisplayManager?,
        isVirtualMode: Bool
    ) async {
        if let existing = boundApp, existing.pid != pid {
            await unbindApp(restoreWindow: true)
        }
        guard let running = NSRunningApplication(processIdentifier: pid), !running.isTerminated else {
            statusMessage = "Selected app is no longer running."
            return
        }

        // Apps hidden with Cmd+H reject key-window records; unhide via AX/NSRunningApplication first.
        if running.isHidden {
            running.unhide()
            try? await Task.sleep(nanoseconds: 80_000_000)
        }

        let displayName = running.localizedName ?? running.bundleIdentifier ?? "App"
        let bundleID = running.bundleIdentifier ?? "pid.\(pid)"
        SkyLightSPI.shared.primeAccessibilityIfNeeded(pid: pid, bundleIdentifier: bundleID)

        let windowInfo = SkyLightSPI.primaryWindow(for: pid)
        let originalFrame = windowInfo?.bounds
        let wid = windowInfo?.windowID ?? 0

        var bound = BoundTargetApp(
            pid: pid,
            bundleIdentifier: bundleID,
            displayName: displayName,
            windowID: wid,
            windowFrame: originalFrame ?? CGRect(x: 0, y: 0, width: 1280, height: 800),
            originalFrame: originalFrame,
            isParkedOnVirtualDisplay: false
        )

        let shouldParkOnVirtual = isVirtualMode || hideCompletely
        if shouldParkOnVirtual, let vdm = virtualDisplayManager {
            if !vdm.isReady {
                await vdm.startVirtualDisplay()
            }
            await vdm.moveApplicationWindowToVirtualDisplay(pid: pid)
            try? await Task.sleep(nanoseconds: 120_000_000)
            if let refreshed = SkyLightSPI.primaryWindow(for: pid) {
                bound.windowID = refreshed.windowID
                bound.windowFrame = refreshed.bounds
            }
            bound.isParkedOnVirtualDisplay = true
        }

        self.boundApp = bound
        self.incompatibleAppPrompt = nil
        self.statusMessage = shouldParkOnVirtual
            ? "\(displayName) bound on hidden Virtual Display (zero-interruption mode)."
            : "\(displayName) bound in place (background mode — your mouse & keyboard stay free)."

        if isKnownIncompatible(bundleIdentifier: bundleID), !isOptedIntoSharedForeground(bundleID: bundleID) {
            self.incompatibleAppPrompt = IncompatibleAppNotice(
                pid: pid,
                bundleIdentifier: bundleID,
                displayName: displayName,
                reason: "\(displayName) uses a custom 3D/game event loop that ignores background per-PID input."
            )
        }

        startLiveWindowPreviewLoop()
    }

    func unbindApp(restoreWindow: Bool = true) async {
        stopLiveWindowPreviewLoop()
        if restoreWindow, let current = boundApp, current.isParkedOnVirtualDisplay, let orig = current.originalFrame {
            Self.restoreWindowFrame(pid: current.pid, frame: orig)
        }
        boundApp = nil
        liveBoundWindowImage = nil
        incompatibleAppPrompt = nil
        agentCursorNormalizedPoint = nil
        agentCursorActionLabel = nil
        statusMessage = nil
    }

    func setHideCompletely(
        _ hidden: Bool,
        virtualDisplayManager: VirtualDisplayManager?,
        isVirtualMode: Bool
    ) async {
        hideCompletely = hidden
        guard var current = boundApp else { return }

        if hidden {
            guard let vdm = virtualDisplayManager else { return }
            if !vdm.isReady {
                await vdm.startVirtualDisplay()
            }
            if !current.isParkedOnVirtualDisplay {
                if let latest = SkyLightSPI.primaryWindow(for: current.pid) {
                    current.originalFrame = latest.bounds
                }
                await vdm.moveApplicationWindowToVirtualDisplay(pid: current.pid)
                try? await Task.sleep(nanoseconds: 120_000_000)
                if let moved = SkyLightSPI.primaryWindow(for: current.pid) {
                    current.windowID = moved.windowID
                    current.windowFrame = moved.bounds
                }
                current.isParkedOnVirtualDisplay = true
                boundApp = current
            }
            statusMessage = "\(current.displayName) hidden completely on offscreen Virtual Display."
        } else if !isVirtualMode {
            // In Local mode, turning off Hide Completely restores the app back to its original desktop position.
            if current.isParkedOnVirtualDisplay, let orig = current.originalFrame {
                Self.restoreWindowFrame(pid: current.pid, frame: orig)
                try? await Task.sleep(nanoseconds: 100_000_000)
                if let restored = SkyLightSPI.primaryWindow(for: current.pid) {
                    current.windowID = restored.windowID
                    current.windowFrame = restored.bounds
                }
                current.isParkedOnVirtualDisplay = false
                boundApp = current
            }
            statusMessage = "\(current.displayName) restored to your desktop (background control still active)."
        }
    }

    func refreshBoundAppWindowMetadata() -> BoundTargetApp? {
        guard var current = boundApp else { return nil }
        guard let running = NSRunningApplication(processIdentifier: current.pid), !running.isTerminated else {
            boundApp = nil
            stopLiveWindowPreviewLoop()
            return nil
        }
        if let info = SkyLightSPI.primaryWindow(for: current.pid) {
            current.windowID = info.windowID
            current.windowFrame = info.bounds
            boundApp = current
        }
        return current
    }

    // MARK: - Incompatible App Opt-In (Fail Closed, Never Silently Hijack)

    func isKnownIncompatible(bundleIdentifier: String) -> Bool {
        let lower = bundleIdentifier.lowercased()
        return Self.knownIncompatibleBundlePrefixes.contains { lower.hasPrefix($0) }
    }

    func isOptedIntoSharedForeground(bundleID: String) -> Bool {
        sharedForegroundOptInBundleIDs.contains(bundleID.lowercased())
    }

    func approveSharedForegroundForPromptedApp() {
        guard let prompt = incompatibleAppPrompt else { return }
        sharedForegroundOptInBundleIDs.insert(prompt.bundleIdentifier.lowercased())
        incompatibleAppPrompt = nil
        statusMessage = "\(prompt.displayName) switched to Shared Mouse & Keyboard (foreground) mode for this session."
    }

    func dismissIncompatiblePrompt() {
        incompatibleAppPrompt = nil
    }

    func revokeSharedForeground(bundleID: String) {
        sharedForegroundOptInBundleIDs.remove(bundleID.lowercased())
    }

    /// Returns an error string if the app cannot be driven in background and has not opted into shared foreground.
    func checkBackgroundCompatibility(pid: pid_t, bundleID: String, displayName: String) -> String? {
        if isOptedIntoSharedForeground(bundleID: bundleID) {
            return nil
        }
        if !SkyLightSPI.shared.isBackgroundInputAvailable {
            incompatibleAppPrompt = IncompatibleAppNotice(
                pid: pid,
                bundleIdentifier: bundleID,
                displayName: displayName,
                reason: "macOS SkyLight background dispatch symbols are unavailable on this OS build."
            )
            return "BACKGROUND_INPUT_REQUIRES_CONFIRMATION: Background input is unavailable on this macOS build. Approve Shared Mouse & Keyboard mode in Sherman St to continue."
        }
        if isKnownIncompatible(bundleIdentifier: bundleID) {
            incompatibleAppPrompt = IncompatibleAppNotice(
                pid: pid,
                bundleIdentifier: bundleID,
                displayName: displayName,
                reason: "\(displayName) ignores background per-PID events and requires Shared Mouse & Keyboard (foreground) mode."
            )
            return "BACKGROUND_INPUT_REQUIRES_CONFIRMATION: \(displayName) does not accept background input. Ask the user to approve Shared Mouse & Keyboard mode in Sherman St."
        }
        return nil
    }

    // MARK: - Background Input Dispatch for Bound App

    func performBoundClick(
        windowLocalX: Double,
        windowLocalY: Double,
        button: String,
        modifiers: [String]
    ) -> String? {
        guard let target = refreshBoundAppWindowMetadata() else {
            return "No bound application is active."
        }
        if let block = checkBackgroundCompatibility(pid: target.pid, bundleID: target.bundleIdentifier, displayName: target.displayName) {
            return block
        }

        let globalPoint = CGPoint(
            x: target.windowFrame.origin.x + windowLocalX,
            y: target.windowFrame.origin.y + windowLocalY
        )

        recordAgentCursor(
            normalizedX: target.windowFrame.width > 0 ? windowLocalX / target.windowFrame.width : 0.5,
            normalizedY: target.windowFrame.height > 0 ? windowLocalY / target.windowFrame.height : 0.5,
            label: "\(button.capitalized) Click"
        )

        if isOptedIntoSharedForeground(bundleID: target.bundleIdentifier) {
            NSRunningApplication(processIdentifier: target.pid)?.activate(options: [])
            return DarwinScreenAndGUIDriver.performClick(
                x: Double(globalPoint.x),
                y: Double(globalPoint.y),
                button: button,
                modifiers: modifiers
            )
        }

        SkyLightSPI.shared.primeAccessibilityIfNeeded(pid: target.pid, bundleIdentifier: target.bundleIdentifier)
        return SkyLightSPI.shared.postBackgroundClick(
            pid: target.pid,
            windowID: target.windowID,
            globalPoint: globalPoint,
            button: button,
            modifiers: modifiers,
            isChromiumOrElectron: target.isChromiumOrElectron
        )
    }

    func performBoundScroll(
        windowLocalX: Double,
        windowLocalY: Double,
        deltaX: Int,
        deltaY: Int
    ) -> String? {
        guard let target = refreshBoundAppWindowMetadata() else {
            return "No bound application is active."
        }
        if let block = checkBackgroundCompatibility(pid: target.pid, bundleID: target.bundleIdentifier, displayName: target.displayName) {
            return block
        }

        let globalPoint = CGPoint(
            x: target.windowFrame.origin.x + windowLocalX,
            y: target.windowFrame.origin.y + windowLocalY
        )

        recordAgentCursor(
            normalizedX: target.windowFrame.width > 0 ? windowLocalX / target.windowFrame.width : 0.5,
            normalizedY: target.windowFrame.height > 0 ? windowLocalY / target.windowFrame.height : 0.5,
            label: "Scroll"
        )

        if isOptedIntoSharedForeground(bundleID: target.bundleIdentifier) {
            NSRunningApplication(processIdentifier: target.pid)?.activate(options: [])
            return DarwinScreenAndGUIDriver.performScroll(
                x: Double(globalPoint.x),
                y: Double(globalPoint.y),
                deltaX: deltaX,
                deltaY: deltaY
            )
        }

        return SkyLightSPI.shared.postBackgroundScroll(
            pid: target.pid,
            windowID: target.windowID,
            globalPoint: globalPoint,
            deltaX: deltaX,
            deltaY: deltaY
        )
    }

    func performBoundDrag(
        windowLocalStartX: Double,
        windowLocalStartY: Double,
        windowLocalEndX: Double,
        windowLocalEndY: Double,
        button: String,
        durationMs: Int
    ) -> String? {
        guard let target = refreshBoundAppWindowMetadata() else {
            return "No bound application is active."
        }
        if let block = checkBackgroundCompatibility(pid: target.pid, bundleID: target.bundleIdentifier, displayName: target.displayName) {
            return block
        }
        let startGlobal = CGPoint(x: target.windowFrame.origin.x + windowLocalStartX, y: target.windowFrame.origin.y + windowLocalStartY)
        let endGlobal = CGPoint(x: target.windowFrame.origin.x + windowLocalEndX, y: target.windowFrame.origin.y + windowLocalEndY)

        recordAgentCursor(
            normalizedX: target.windowFrame.width > 0 ? windowLocalEndX / target.windowFrame.width : 0.5,
            normalizedY: target.windowFrame.height > 0 ? windowLocalEndY / target.windowFrame.height : 0.5,
            label: "Drag"
        )

        if isOptedIntoSharedForeground(bundleID: target.bundleIdentifier) {
            NSRunningApplication(processIdentifier: target.pid)?.activate(options: [])
            return DarwinScreenAndGUIDriver.performDrag(
                startX: Double(startGlobal.x),
                startY: Double(startGlobal.y),
                endX: Double(endGlobal.x),
                endY: Double(endGlobal.y),
                button: button,
                durationMs: durationMs
            )
        }

        SkyLightSPI.shared.primeAccessibilityIfNeeded(pid: target.pid, bundleIdentifier: target.bundleIdentifier)
        return SkyLightSPI.shared.postBackgroundDragPolyline(
            pid: target.pid,
            windowID: target.windowID,
            globalPoints: [startGlobal, endGlobal],
            button: button,
            durationMs: durationMs,
            interpolation: "linear"
        )
    }

    func performBoundMove(windowLocalX: Double, windowLocalY: Double, dwellMs: Int) -> String? {
        guard let target = refreshBoundAppWindowMetadata() else {
            return "No bound application is active."
        }
        if let block = checkBackgroundCompatibility(pid: target.pid, bundleID: target.bundleIdentifier, displayName: target.displayName) {
            return block
        }
        let globalPoint = CGPoint(x: target.windowFrame.origin.x + windowLocalX, y: target.windowFrame.origin.y + windowLocalY)
        recordAgentCursor(
            normalizedX: target.windowFrame.width > 0 ? windowLocalX / target.windowFrame.width : 0.5,
            normalizedY: target.windowFrame.height > 0 ? windowLocalY / target.windowFrame.height : 0.5,
            label: "Hover"
        )
        if isOptedIntoSharedForeground(bundleID: target.bundleIdentifier) {
            NSRunningApplication(processIdentifier: target.pid)?.activate(options: [])
            return DarwinScreenAndGUIDriver.performMove(x: Double(globalPoint.x), y: Double(globalPoint.y), dwellMs: dwellMs)
        }
        return SkyLightSPI.shared.postBackgroundMove(pid: target.pid, windowID: target.windowID, globalPoint: globalPoint, dwellMs: dwellMs)
    }

    func performBoundDragPolyline(
        windowLocalPoints: [GUIWaypoint],
        button: String,
        durationMs: Int,
        interpolation: String
    ) -> String? {
        guard let target = refreshBoundAppWindowMetadata() else {
            return "No bound application is active."
        }
        if let block = checkBackgroundCompatibility(pid: target.pid, bundleID: target.bundleIdentifier, displayName: target.displayName) {
            return block
        }
        let globalWaypoints = windowLocalPoints.map {
            GUIWaypoint(x: Double(target.windowFrame.origin.x) + $0.x, y: Double(target.windowFrame.origin.y) + $0.y)
        }
        if let last = windowLocalPoints.last {
            recordAgentCursor(
                normalizedX: target.windowFrame.width > 0 ? last.x / Double(target.windowFrame.width) : 0.5,
                normalizedY: target.windowFrame.height > 0 ? last.y / Double(target.windowFrame.height) : 0.5,
                label: "Drag"
            )
        }
        if isOptedIntoSharedForeground(bundleID: target.bundleIdentifier) {
            NSRunningApplication(processIdentifier: target.pid)?.activate(options: [])
            return DarwinScreenAndGUIDriver.performDragPolyline(
                waypoints: globalWaypoints,
                button: button,
                durationMs: durationMs,
                interpolation: interpolation
            )
        }
        SkyLightSPI.shared.primeAccessibilityIfNeeded(pid: target.pid, bundleIdentifier: target.bundleIdentifier)
        return SkyLightSPI.shared.postBackgroundDragPolyline(
            pid: target.pid,
            windowID: target.windowID,
            globalPoints: globalWaypoints.map(\.cgPoint),
            button: button,
            durationMs: durationMs,
            interpolation: interpolation
        )
    }

    func performBoundMouseTransition(
        windowLocalX: Double,
        windowLocalY: Double,
        button: String,
        modifiers: [String],
        isDown: Bool
    ) -> String? {
        guard let target = refreshBoundAppWindowMetadata() else {
            return "No bound application is active."
        }
        if let block = checkBackgroundCompatibility(pid: target.pid, bundleID: target.bundleIdentifier, displayName: target.displayName) {
            return block
        }
        let globalPoint = CGPoint(x: target.windowFrame.origin.x + windowLocalX, y: target.windowFrame.origin.y + windowLocalY)
        if isOptedIntoSharedForeground(bundleID: target.bundleIdentifier) {
            NSRunningApplication(processIdentifier: target.pid)?.activate(options: [])
            return DarwinScreenAndGUIDriver.performMouseButtonTransition(
                x: Double(globalPoint.x),
                y: Double(globalPoint.y),
                button: button,
                modifiers: modifiers,
                isDown: isDown
            )
        }
        return SkyLightSPI.shared.postBackgroundMouseTransition(
            pid: target.pid,
            windowID: target.windowID,
            globalPoint: globalPoint,
            button: button,
            modifiers: modifiers,
            isDown: isDown
        )
    }

    func performBoundKeyTransition(key: String, isDown: Bool) -> String? {
        guard let target = refreshBoundAppWindowMetadata() else {
            return "No bound application is active."
        }
        if let block = checkBackgroundCompatibility(pid: target.pid, bundleID: target.bundleIdentifier, displayName: target.displayName) {
            return block
        }
        if isOptedIntoSharedForeground(bundleID: target.bundleIdentifier) {
            NSRunningApplication(processIdentifier: target.pid)?.activate(options: [])
            return DarwinScreenAndGUIDriver.performKeyTransition(key: key, isDown: isDown)
        }
        return SkyLightSPI.shared.postBackgroundKeyTransition(pid: target.pid, windowID: target.windowID, key: key, isDown: isDown)
    }

    func performBoundType(text: String, pressEnter: Bool) -> String? {
        guard let target = refreshBoundAppWindowMetadata() else {
            return "No bound application is active."
        }
        if let block = checkBackgroundCompatibility(pid: target.pid, bundleID: target.bundleIdentifier, displayName: target.displayName) {
            return block
        }

        recordAgentCursor(
            normalizedX: Double(agentCursorNormalizedPoint?.x ?? 0.5),
            normalizedY: Double(agentCursorNormalizedPoint?.y ?? 0.5),
            label: "Type (\(text.count)c)"
        )

        if isOptedIntoSharedForeground(bundleID: target.bundleIdentifier) {
            NSRunningApplication(processIdentifier: target.pid)?.activate(options: [])
            return DarwinScreenAndGUIDriver.performType(text: text, pressEnter: pressEnter)
        }

        // Sandboxed Open/Save panels drop postToPid; handle filename entry via AXValue when a sheet is present.
        if tryTypeIntoSandboxedOpenSaveSheet(pid: target.pid, text: text, pressEnter: pressEnter) {
            return nil
        }

        // Fast multiline / long-payload path (>200 chars or multiline): paste via isolated
        // pasteboard markers (TransientType/ConcealedType/AutoGeneratedType) + background Cmd+V.
        if text.count > 200 || text.contains("\n") {
            let pb = NSPasteboard.general
            let savedString = pb.string(forType: .string)
            pb.prepareForNewContents(with: .currentHostOnly)
            pb.setString(text, forType: .string)
            pb.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
            pb.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
            pb.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.AutoGeneratedType"))

            let pasteErr = SkyLightSPI.shared.postBackgroundHotkey(
                pid: target.pid,
                windowID: target.windowID,
                keys: ["cmd", "v"]
            )
            usleep(60_000)
            pb.prepareForNewContents(with: .currentHostOnly)
            if let savedString {
                pb.setString(savedString, forType: .string)
            }
            if pasteErr == nil {
                if pressEnter {
                    _ = SkyLightSPI.shared.postBackgroundHotkey(
                        pid: target.pid,
                        windowID: target.windowID,
                        keys: ["return"]
                    )
                }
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

    func performBoundHotkey(keys: [String]) -> String? {
        guard let target = refreshBoundAppWindowMetadata() else {
            return "No bound application is active."
        }
        if let block = checkBackgroundCompatibility(pid: target.pid, bundleID: target.bundleIdentifier, displayName: target.displayName) {
            return block
        }

        recordAgentCursor(
            normalizedX: Double(agentCursorNormalizedPoint?.x ?? 0.5),
            normalizedY: Double(agentCursorNormalizedPoint?.y ?? 0.5),
            label: keys.joined(separator: "+")
        )

        if isOptedIntoSharedForeground(bundleID: target.bundleIdentifier) {
            NSRunningApplication(processIdentifier: target.pid)?.activate(options: [])
            return DarwinScreenAndGUIDriver.performHotkey(keys: keys)
        }

        return SkyLightSPI.shared.postBackgroundHotkey(
            pid: target.pid,
            windowID: target.windowID,
            keys: keys
        )
    }

    // MARK: - Bound Window Capture

    func captureBoundWindow(
        maxWidth: Int,
        format: String,
        region: ScreenRegion? = nil,
        zoom: Double? = nil,
        gridOverlay: Bool = false
    ) async -> Result<ScreenCaptureOutput, NSError> {
        guard let target = refreshBoundAppWindowMetadata(), target.windowID != 0 else {
            return .failure(NSError(
                domain: "ShermanSt.BackgroundApp",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Bound application window is no longer available."]
            ))
        }
        guard var cgImage = await SkyLightSPI.shared.captureWindowCGImage(windowID: target.windowID) else {
            return .failure(NSError(
                domain: "ShermanSt.BackgroundApp",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Unable to capture window for \(target.displayName). Ensure Screen Recording permission is granted."]
            ))
        }

        let logicalW = max(1, Int(target.windowFrame.width))
        let logicalH = max(1, Int(target.windowFrame.height))
        let fullBounds = CGRect(x: 0, y: 0, width: logicalW, height: logicalH)
        let capturedRegionRect: CGRect?
        if let region {
            let intersected = region.cgRect.intersection(fullBounds)
            guard !intersected.isNull, intersected.width >= 1, intersected.height >= 1 else {
                return .failure(NSError(
                    domain: "ShermanSt.BackgroundApp",
                    code: 5,
                    userInfo: [NSLocalizedDescriptionKey: "COORDINATES_OUT_OF_BOUNDS: Region is outside bound window dimensions (\(logicalW)x\(logicalH))."]
                ))
            }
            capturedRegionRect = intersected
            let pxScaleX = Double(cgImage.width) / Double(logicalW)
            let pxScaleY = Double(cgImage.height) / Double(logicalH)
            let pxRect = CGRect(
                x: (intersected.origin.x * pxScaleX).rounded(),
                y: (intersected.origin.y * pxScaleY).rounded(),
                width: max(1, (intersected.width * pxScaleX).rounded()),
                height: max(1, (intersected.height * pxScaleY).rounded())
            )
            if let cropped = cgImage.cropping(to: pxRect) {
                cgImage = cropped
            }
        } else {
            capturedRegionRect = nil
        }

        let clampedMaxWidth = min(max(320, maxWidth), 1920)
        var scaledImage: CGImage
        let targetPixelWidth: Int
        if let capturedRegionRect {
            let z = min(max(zoom ?? 1.0, 1.0), 4.0)
            targetPixelWidth = min(clampedMaxWidth, max(16, Int(round(capturedRegionRect.width * z))))
        } else {
            targetPixelWidth = clampedMaxWidth
        }
        if cgImage.width != targetPixelWidth && (cgImage.width > targetPixelWidth || zoom != nil) {
            let scale = Double(targetPixelWidth) / Double(max(1, cgImage.width))
            scaledImage = Self.resizeCGImage(cgImage, scale: scale) ?? cgImage
        } else {
            scaledImage = cgImage
        }

        if gridOverlay, let annotated = DarwinScreenAndGUIDriver.drawCoordinateGridOverlay(
            on: scaledImage,
            logicalOriginRect: capturedRegionRect ?? fullBounds
        ) {
            scaledImage = annotated
        }

        let isPNG = format.lowercased() == "png"
        let uti: CFString = isPNG ? UTType.png.identifier as CFString : UTType.jpeg.identifier as CFString
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, uti, 1, nil) else {
            return .failure(NSError(
                domain: "ShermanSt.BackgroundApp",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "Failed to encode bound window image."]
            ))
        }
        let props: [CFString: Any] = isPNG ? [:] : [kCGImageDestinationLossyCompressionQuality: 0.78]
        CGImageDestinationAddImage(dest, scaledImage, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            return .failure(NSError(
                domain: "ShermanSt.BackgroundApp",
                code: 4,
                userInfo: [NSLocalizedDescriptionKey: "Failed to finalize bound window image."]
            ))
        }

        let scaleFactor = logicalW > 0 ? Double(scaledImage.width) / Double(logicalW) : 1.0
        return .success(ScreenCaptureOutput(
            base64Data: (data as Data).base64EncodedString(),
            mimeType: isPNG ? "image/png" : "image/jpeg",
            displayID: CGMainDisplayID(),
            logicalWidth: logicalW,
            logicalHeight: logicalH,
            scaleFactor: scaleFactor,
            imageWidth: scaledImage.width,
            imageHeight: scaledImage.height,
            redactedWindowCount: 0,
            regionRect: capturedRegionRect,
            cgImage: scaledImage
        ))
    }

    // MARK: - Isolated Agent Clipboard

    func setAgentClipboard(_ text: String) {
        agentClipboardText = text
    }

    func getAgentClipboard() -> String {
        agentClipboardText
    }

    /// Pastes `text` into the bound app without polluting the user's clipboard or triggering clipboard managers.
    func pasteIntoBoundApp(_ text: String) async -> String? {
        guard let target = refreshBoundAppWindowMetadata() else {
            return "No bound application is active."
        }
        agentClipboardText = text

        let pb = NSPasteboard.general
        let savedString = pb.string(forType: .string)

        pb.prepareForNewContents(with: .currentHostOnly)
        pb.setString(text, forType: .string)
        pb.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
        pb.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        pb.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.AutoGeneratedType"))

        let failure = SkyLightSPI.shared.postBackgroundHotkey(pid: target.pid, windowID: target.windowID, keys: ["cmd", "v"])

        // Give the target app ~180 ms to consume Cmd+V before restoring the user's clipboard.
        try? await Task.sleep(nanoseconds: 180_000_000)
        pb.prepareForNewContents(with: .currentHostOnly)
        if let savedString {
            pb.setString(savedString, forType: .string)
        }
        return failure
    }

    // MARK: - Agent Cursor Overlay

    func recordAgentCursor(normalizedX: Double, normalizedY: Double, label: String) {
        let clampedX = min(max(0.0, normalizedX), 1.0)
        let clampedY = min(max(0.0, normalizedY), 1.0)
        agentCursorNormalizedPoint = CGPoint(x: clampedX, y: clampedY)
        agentCursorActionLabel = label
        agentCursorPulseToken = UUID()

        cursorFadeTask?.cancel()
        cursorFadeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_800_000_000)
            guard !Task.isCancelled else { return }
            self?.agentCursorActionLabel = nil
        }
    }

    // MARK: - Live Bound Window Preview Loop

    private func startLiveWindowPreviewLoop() {
        previewTask?.cancel()
        previewTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, let target = self.refreshBoundAppWindowMetadata(), target.windowID != 0 else {
                    break
                }
                if let cgImage = await SkyLightSPI.shared.captureWindowCGImage(windowID: target.windowID) {
                    self.liveBoundWindowImage = NSImage(
                        cgImage: cgImage,
                        size: NSSize(width: cgImage.width, height: cgImage.height)
                    )
                    self.liveBoundWindowSize = target.windowFrame.size
                }
                try? await Task.sleep(nanoseconds: 90_000_000) // ~11 fps smooth live preview
            }
        }
    }

    private func stopLiveWindowPreviewLoop() {
        previewTask?.cancel()
        previewTask = nil
    }

    // MARK: - Sandboxed Open/Save Panel AX Fallback

    private func tryTypeIntoSandboxedOpenSaveSheet(pid: pid_t, text: String, pressEnter: Bool) -> Bool {
        let appEl = AXUIElementCreateApplication(pid)
        var focusedWinRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute as CFString, &focusedWinRef) == .success,
              let focusedWin = focusedWinRef else {
            return false
        }
        let winEl = focusedWin as! AXUIElement
        var sheetsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(winEl, "AXSheets" as CFString, &sheetsRef) == .success,
              let sheets = sheetsRef as? [AXUIElement],
              let sheet = sheets.first else {
            return false
        }

        // Locate the filename text field inside the sheet without touching any secure field.
        if let textField = findFirstWritableTextField(in: sheet, depth: 0) {
            if SkyLightSPI.isSecureTextField(textField) {
                return false
            }
            _ = AXUIElementSetAttributeValue(textField, kAXValueAttribute as CFString, text as CFTypeRef)
            if pressEnter, let okButton = findButton(in: sheet, matchingIdentifiers: ["OKButton", "Save", "Open"], depth: 0) {
                _ = AXUIElementPerformAction(okButton, kAXPressAction as CFString)
            }
            return true
        }
        return false
    }

    private func findFirstWritableTextField(in element: AXUIElement, depth: Int) -> AXUIElement? {
        guard depth <= 6 else { return nil }
        var roleRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleRef) == .success,
           let role = roleRef as? String,
           (role == (kAXTextFieldRole as String) || role == (kAXComboBoxRole as String)),
           !SkyLightSPI.isSecureTextField(element) {
            return element
        }
        var childrenRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenRef) == .success,
              let children = childrenRef as? [AXUIElement] else {
            return nil
        }
        for child in children {
            if let hit = findFirstWritableTextField(in: child, depth: depth + 1) {
                return hit
            }
        }
        return nil
    }

    private func findButton(in element: AXUIElement, matchingIdentifiers: [String], depth: Int) -> AXUIElement? {
        guard depth <= 6 else { return nil }
        var roleRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleRef) == .success,
           let role = roleRef as? String,
           role == (kAXButtonRole as String) {
            var idRef: CFTypeRef?
            let ident = (AXUIElementCopyAttributeValue(element, kAXIdentifierAttribute as CFString, &idRef) == .success) ? (idRef as? String ?? "") : ""
            var titleRef: CFTypeRef?
            let title = (AXUIElementCopyAttributeValue(element, kAXTitleAttribute as CFString, &titleRef) == .success) ? (titleRef as? String ?? "") : ""
            if matchingIdentifiers.contains(where: { ident == $0 || title.caseInsensitiveCompare($0) == .orderedSame }) {
                return element
            }
        }
        var childrenRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenRef) == .success,
              let children = childrenRef as? [AXUIElement] else {
            return nil
        }
        for child in children {
            if let hit = findButton(in: child, matchingIdentifiers: matchingIdentifiers, depth: depth + 1) {
                return hit
            }
        }
        return nil
    }

    // MARK: - Window Frame Restoration & Image Resize Helpers

    private static func restoreWindowFrame(pid: pid_t, frame: CGRect) {
        let appEl = AXUIElementCreateApplication(pid)
        var windowsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &windowsRef) == .success,
              let windows = windowsRef as? [AXUIElement],
              let frontWindow = windows.first else {
            return
        }
        var origin = frame.origin
        if let posVal = AXValueCreate(.cgPoint, &origin) {
            _ = AXUIElementSetAttributeValue(frontWindow, kAXPositionAttribute as CFString, posVal)
        }
        var size = frame.size
        if let sizeVal = AXValueCreate(.cgSize, &size) {
            _ = AXUIElementSetAttributeValue(frontWindow, kAXSizeAttribute as CFString, sizeVal)
        }
    }

    private static func resizeCGImage(_ image: CGImage, scale: Double) -> CGImage? {
        let newW = max(2, Int(round(Double(image.width) * scale)))
        let newH = max(2, Int(round(Double(image.height) * scale)))
        guard let srgb = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: nil,
                  width: newW,
                  height: newH,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: srgb,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return nil
        }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: newW, height: newH))
        return ctx.makeImage()
    }
}
