import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import ScreenCaptureKit
import ShermanStCore

struct ScreenCaptureOutput: @unchecked Sendable {
    let base64Data: String
    let mimeType: String
    let displayID: UInt32
    let logicalWidth: Int
    let logicalHeight: Int
    let scaleFactor: Double
    let imageWidth: Int
    let imageHeight: Int
    let redactedWindowCount: Int
    let regionRect: CGRect?
    let cgImage: CGImage?
}

struct WindowInspectionResult: Sendable {
    let hitTarget: AntiSelfApprovalTarget?
    let frontmostTarget: AntiSelfApprovalTarget?
    let antiSelfApprovalBlockReason: String?
    let sensitiveAppReason: String?
    let targetDescription: String

    /// Effective target inspected for the pending action (`hitTarget` for mouse points,
    /// `frontmostTarget` for keyboard events).
    var effectiveTarget: AntiSelfApprovalTarget? {
        hitTarget ?? frontmostTarget
    }

    var effectiveBundleIdentifier: String? {
        effectiveTarget?.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var effectiveAppName: String? {
        effectiveTarget?.processName?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Evaluates whether an already-open window belongs to an application outside
    /// `AppAllowlistStore` (`I_13`). System desktop/Dock/background helpers without
    /// a regular bundle identifier are left exempt unless they identify an app bundle.
    func nonAllowlistedReason(
        using allowlist: AppAllowlistStore,
        ownBundleIdentifier: String? = Bundle.main.bundleIdentifier
    ) -> String? {
        guard let target = effectiveTarget,
              let rawBundle = target.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawBundle.isEmpty else {
            return nil
        }
        let lowered = rawBundle.lowercased()
        if let ownLower = ownBundleIdentifier?.lowercased(), lowered == ownLower {
            return nil
        }
        if Self.nonEscalatedSystemBundles.contains(lowered) {
            return nil
        }
        if allowlist.isAllowed(bundleIdentifier: rawBundle) {
            return nil
        }
        let displayName = target.processName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = (displayName?.isEmpty == false) ? "\(displayName!) (\(rawBundle))" : rawBundle
        return "Target app '\(label)' is not on Allowed Apps allowlist and requires per-action approval."
    }

    static let nonEscalatedSystemBundles: Set<String> = [
        "com.apple.dock",
        "com.apple.windowmanager",
        "com.apple.wallpaper.agent",
        "com.apple.controlcenter",
        "com.apple.notificationcenterui",
        "com.apple.systemuiserver",
        "com.apple.spotlight"
    ]
}

enum DarwinScreenAndGUIDriver {
    static func isNonEscalatedSystemBundle(_ bundleIdentifier: String?) -> Bool {
        guard let raw = bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return false
        }
        return WindowInspectionResult.nonEscalatedSystemBundles.contains(raw.lowercased())
    }
    static var hasScreenRecordingPermission: Bool {
        CGPreflightScreenCaptureAccess()
    }

    static var hasAccessibilityPermission: Bool {
        AXIsProcessTrusted()
    }

    static func requestScreenRecordingPermission() {
        _ = CGRequestScreenCaptureAccess()
    }

    @MainActor
    static func openScreenRecordingSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    @MainActor
    static func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Returns all active display bounds in global top-left Quartz coordinates.
    static func activeDisplayBounds() -> [(id: CGDirectDisplayID, bounds: CGRect)] {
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

    static func isPointWithinDisplayBounds(x: Double, y: Double) -> Bool {
        let point = CGPoint(x: x, y: y)
        return activeDisplayBounds().contains { $0.bounds.contains(point) }
    }

    /// Inspects both the frontmost active application and (when coordinates are supplied)
    /// the topmost non-click-through window containing `(x, y)` via `CGWindowListCopyWindowInfo`.
    @MainActor
    static func inspectTarget(
        at point: CGPoint?,
        sensitivePolicy: SupervisedGUISensitiveAppPolicy,
        ignoredWindowNumbers: Set<Int> = [],
        overrideTarget: AntiSelfApprovalTarget? = nil
    ) -> WindowInspectionResult {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let ownBundle = Bundle.main.bundleIdentifier

        let frontApp = NSWorkspace.shared.frontmostApplication
        let frontTarget: AntiSelfApprovalTarget? = overrideTarget ?? frontApp.map { app in
            AntiSelfApprovalTarget(
                bundleIdentifier: app.bundleIdentifier,
                processIdentifier: app.processIdentifier,
                processName: app.localizedName,
                windowTitle: nil
            )
        }

        var hitTarget: AntiSelfApprovalTarget?
        if let point,
           let windowList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
            for info in windowList {
                if let windowNumber = info[kCGWindowNumber as String] as? Int,
                   ignoredWindowNumbers.contains(windowNumber) {
                    continue
                }
                if let layer = info[kCGWindowLayer as String] as? Int, layer < 0 {
                    continue
                }
                if let alpha = info[kCGWindowAlpha as String] as? Double, alpha <= 0.01 {
                    continue
                }
                guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                      let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                      bounds.contains(point) else {
                    continue
                }
                let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value
                let ownerName = info[kCGWindowOwnerName as String] as? String
                let windowTitle = info[kCGWindowName as String] as? String
                let bundleID = pid.flatMap { NSRunningApplication(processIdentifier: $0)?.bundleIdentifier }

                // Skip full-screen/backdrop system overlays (Dock wallpaper layer, WindowManager backdrop)
                // so coordinate hit-testing resolves to the real application window underneath (e.g. TextEdit).
                let isDesktopBackdropOverlay: Bool = {
                    if let bundleLower = bundleID?.lowercased(),
                       WindowInspectionResult.nonEscalatedSystemBundles.contains(bundleLower) {
                        let emptyTitle = (windowTitle?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                        let isWallpaperTitle = (windowTitle == "Wallpaper" || windowTitle == "Desktop Picture" || windowTitle == "Desktop")
                        let isLargeBackdrop = bounds.width >= 300 && bounds.height >= 200
                        return emptyTitle || isWallpaperTitle || isLargeBackdrop
                    }
                    return false
                }()
                if isDesktopBackdropOverlay {
                    continue
                }

                let candidate = AntiSelfApprovalTarget(
                    bundleIdentifier: bundleID,
                    processIdentifier: pid,
                    processName: ownerName,
                    windowTitle: windowTitle
                )
                hitTarget = candidate
                break
            }
        }

        // Enforce Anti-Self-Approval:
        // - For coordinate-targeted mouse actions (`point != nil`), inspect the actual window
        //   under `(x, y)` so clicking an app on another display (such as Virtual Display) is
        //   never falsely blocked just because Sherman St is focused on the user's main monitor.
        // - For keyboard actions (`point == nil`), inspect the frontmost focused application.
        let hitBlock = hitTarget.flatMap {
            AntiSelfApprovalEvaluator.blockReason(for: $0, ownBundleIdentifier: ownBundle, ownPID: ownPID)
        }
        let frontBlock = frontTarget.flatMap {
            AntiSelfApprovalEvaluator.blockReason(for: $0, ownBundleIdentifier: ownBundle, ownPID: ownPID)
        }
        let blockReason: String? = (point != nil) ? hitBlock : frontBlock

        let hitSensitive = hitTarget.flatMap { sensitivePolicy.escalationReason(for: $0) }
        let frontSensitive = frontTarget.flatMap { sensitivePolicy.escalationReason(for: $0) }
        let sensitiveReason: String? = (point != nil) ? hitSensitive : frontSensitive

        let effectiveTarget = hitTarget ?? frontTarget
        let targetDesc: String
        if let effectiveTarget {
            let appName = effectiveTarget.processName ?? effectiveTarget.bundleIdentifier ?? "unknown app"
            if let title = effectiveTarget.windowTitle, !title.isEmpty {
                targetDesc = "\(appName) (\(title.prefix(40)))"
            } else {
                targetDesc = appName
            }
        } else {
            targetDesc = "Desktop"
        }

        return WindowInspectionResult(
            hitTarget: hitTarget,
            frontmostTarget: frontTarget,
            antiSelfApprovalBlockReason: blockReason,
            sensitiveAppReason: sensitiveReason,
            targetDescription: targetDesc
        )
    }

    // MARK: - Screen Capture (ScreenCaptureKit)

    static func captureScreen(
        displayID: Int?,
        maxWidth: Int,
        format: String,
        sensitivePolicy: SupervisedGUISensitiveAppPolicy,
        allowedBundleIdentifiers: [String] = [],
        redactNonAllowlistedApps: Bool = false,
        region: ScreenRegion? = nil,
        zoom: Double? = nil,
        gridOverlay: Bool = false,
        includeCGImage: Bool = false
    ) async -> Result<ScreenCaptureOutput, NSError> {
        guard hasScreenRecordingPermission else {
            return .failure(NSError(
                domain: "ShermanSt.ScreenCapture",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Screen Recording permission is not granted for Sherman St. Open System Settings → Privacy & Security → Screen Recording and enable Sherman St."]
            ))
        }

        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            let chosenDisplay: SCDisplay?
            if let displayID {
                chosenDisplay = content.displays.first { $0.displayID == CGDirectDisplayID(displayID) }
            } else {
                chosenDisplay = content.displays.first
            }
            guard let display = chosenDisplay else {
                return .failure(NSError(
                    domain: "ShermanSt.ScreenCapture",
                    code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "Requested display was not found among active displays."]
                ))
            }

            let ownPID = ProcessInfo.processInfo.processIdentifier
            let ownBundle = Bundle.main.bundleIdentifier?.lowercased()
            let allowedSet = Set(allowedBundleIdentifiers.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
            let excludedWindows = content.windows.filter { window in
                guard let app = window.owningApplication else { return false }
                if app.processID == ownPID {
                    return true
                }
                let bundle = app.bundleIdentifier.lowercased()
                if let ownBundle, bundle == ownBundle {
                    return true
                }
                if AntiSelfApprovalEvaluator.protectedSystemBundleIdentifiers.contains(bundle) {
                    return true
                }
                if sensitivePolicy.denylistedBundleIdentifiers.contains(bundle) {
                    return true
                }
                let title = (window.title ?? "").lowercased()
                if !title.isEmpty && sensitivePolicy.sensitiveTitleKeywords.contains(where: { title.contains($0) }) {
                    return true
                }
                if redactNonAllowlistedApps && !bundle.isEmpty &&
                    bundle != "com.apple.dock" &&
                    bundle != "com.apple.windowmanager" &&
                    !allowedSet.contains(bundle) {
                    return true
                }
                return false
            }

            let filter = SCContentFilter(display: display, excludingWindows: excludedWindows)
            let logicalWidth = max(1, display.width)
            let logicalHeight = max(1, display.height)
            let fullBounds = CGRect(x: 0, y: 0, width: logicalWidth, height: logicalHeight)

            let selectedDisplayID = display.displayID
            let scaleFactor = await MainActor.run {
                NSScreen.screens.first {
                    ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == selectedDisplayID
                }?.backingScaleFactor ?? 2.0
            }
            let maxNativePixels = min(3840, max(logicalWidth, Int(round(Double(logicalWidth) * Double(scaleFactor)))))

            let config = SCStreamConfiguration()
            let capturedRegionRect: CGRect?
            if let region {
                let intersected = region.cgRect.intersection(fullBounds)
                guard !intersected.isNull, intersected.width >= 1, intersected.height >= 1 else {
                    return .failure(NSError(
                        domain: "ShermanSt.ScreenCapture",
                        code: 5,
                        userInfo: [NSLocalizedDescriptionKey: "COORDINATES_OUT_OF_BOUNDS: Requested capture region falls outside display bounds (\(logicalWidth)x\(logicalHeight))."]
                    ))
                }
                capturedRegionRect = intersected
                config.sourceRect = intersected
                let zoomFactor = min(max(zoom ?? 1.0, 1.0), 4.0)
                let desiredWidth = min(maxWidth, min(3840, max(16, Int(round(intersected.width * zoomFactor)))))
                let desiredHeight = max(16, Int(round(intersected.height * (Double(desiredWidth) / intersected.width))))
                config.width = desiredWidth
                config.height = desiredHeight
            } else {
                capturedRegionRect = nil
                let clampedWidth = min(max(320, maxWidth), maxNativePixels)
                let targetHeight = max(1, Int(round(Double(logicalHeight) * Double(clampedWidth) / Double(logicalWidth))))
                config.width = clampedWidth
                config.height = targetHeight
            }
            config.showsCursor = true
            config.capturesAudio = false

            var cgImage = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            let overlayRect = capturedRegionRect ?? fullBounds
            if gridOverlay, let annotated = drawCoordinateGridOverlay(on: cgImage, logicalOriginRect: overlayRect) {
                cgImage = annotated
            }

            guard let encoded = encodeBoundedImage(cgImage: cgImage, preferredFormat: format) else {
                return .failure(NSError(
                    domain: "ShermanSt.ScreenCapture",
                    code: 3,
                    userInfo: [NSLocalizedDescriptionKey: "Failed to encode captured screenshot within the 1 MiB MCP transport bound."]
                ))
            }

            return .success(ScreenCaptureOutput(
                base64Data: encoded.data.base64EncodedString(),
                mimeType: encoded.mimeType,
                displayID: selectedDisplayID,
                logicalWidth: logicalWidth,
                logicalHeight: logicalHeight,
                scaleFactor: Double(scaleFactor),
                imageWidth: encoded.width,
                imageHeight: encoded.height,
                redactedWindowCount: excludedWindows.count,
                regionRect: capturedRegionRect,
                cgImage: includeCGImage ? cgImage : nil
            ))
        } catch {
            return .failure(NSError(
                domain: "ShermanSt.ScreenCapture",
                code: 4,
                userInfo: [NSLocalizedDescriptionKey: "Screen capture failed: \(error.localizedDescription)"]
            ))
        }
    }

    /// Captures a raw redacted CGImage (for Vision OCR or pixel-delta comparisons) without base64 overhead.
    static func captureRedactedCGImage(
        displayID: Int?,
        maxWidth: Int = 1280,
        sensitivePolicy: SupervisedGUISensitiveAppPolicy,
        allowedBundleIdentifiers: [String] = [],
        redactNonAllowlistedApps: Bool = false,
        region: ScreenRegion? = nil
    ) async -> Result<(cgImage: CGImage, displayID: UInt32, logicalBounds: CGRect, regionRect: CGRect?), NSError> {
        guard hasScreenRecordingPermission else {
            return .failure(NSError(
                domain: "ShermanSt.ScreenCapture",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Screen Recording permission is not granted for Sherman St."]
            ))
        }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            let chosenDisplay: SCDisplay? = displayID.flatMap { id in
                content.displays.first { $0.displayID == CGDirectDisplayID(id) }
            } ?? content.displays.first
            guard let display = chosenDisplay else {
                return .failure(NSError(domain: "ShermanSt.ScreenCapture", code: 2, userInfo: [NSLocalizedDescriptionKey: "Display not found."]))
            }
            let ownPID = ProcessInfo.processInfo.processIdentifier
            let ownBundle = Bundle.main.bundleIdentifier?.lowercased()
            let allowedSet = Set(allowedBundleIdentifiers.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
            let excluded = content.windows.filter { window in
                guard let app = window.owningApplication else { return false }
                if app.processID == ownPID { return true }
                let bundle = app.bundleIdentifier.lowercased()
                if let ownBundle, bundle == ownBundle { return true }
                if AntiSelfApprovalEvaluator.protectedSystemBundleIdentifiers.contains(bundle) { return true }
                if sensitivePolicy.denylistedBundleIdentifiers.contains(bundle) { return true }
                let title = (window.title ?? "").lowercased()
                if !title.isEmpty && sensitivePolicy.sensitiveTitleKeywords.contains(where: { title.contains($0) }) { return true }
                if redactNonAllowlistedApps && !bundle.isEmpty && bundle != "com.apple.dock" && bundle != "com.apple.windowmanager" && !allowedSet.contains(bundle) {
                    return true
                }
                return false
            }
            let filter = SCContentFilter(display: display, excludingWindows: excluded)
            let logicalWidth = max(1, display.width)
            let logicalHeight = max(1, display.height)
            let fullBounds = CGRect(x: 0, y: 0, width: logicalWidth, height: logicalHeight)
            let config = SCStreamConfiguration()
            let regionRect: CGRect?
            if let region {
                let intersected = region.cgRect.intersection(fullBounds)
                guard !intersected.isNull, intersected.width >= 1, intersected.height >= 1 else {
                    return .failure(NSError(domain: "ShermanSt.ScreenCapture", code: 5, userInfo: [NSLocalizedDescriptionKey: "COORDINATES_OUT_OF_BOUNDS: Region is outside display bounds."]))
                }
                regionRect = intersected
                config.sourceRect = intersected
                let w = min(maxWidth, max(16, Int(round(intersected.width))))
                let h = max(16, Int(round(intersected.height * (Double(w) / intersected.width))))
                config.width = w
                config.height = h
            } else {
                regionRect = nil
                let w = min(max(320, maxWidth), logicalWidth)
                let h = max(1, Int(round(Double(logicalHeight) * Double(w) / Double(logicalWidth))))
                config.width = w
                config.height = h
            }
            config.showsCursor = false
            config.capturesAudio = false
            let cgImage = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            return .success((cgImage, display.displayID, fullBounds, regionRect))
        } catch {
            return .failure(NSError(domain: "ShermanSt.ScreenCapture", code: 4, userInfo: [NSLocalizedDescriptionKey: error.localizedDescription]))
        }
    }

    static func drawCoordinateGridOverlay(on image: CGImage, logicalOriginRect: CGRect) -> CGImage? {
        let width = image.width
        let height = image.height
        guard width >= 32, height >= 32,
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return nil
        }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

        let logicalW = max(1.0, Double(logicalOriginRect.width))
        let logicalH = max(1.0, Double(logicalOriginRect.height))
        let stepLogical: Double = (max(logicalW, logicalH) <= 500) ? 50.0 : ((max(logicalW, logicalH) <= 1000) ? 100.0 : 200.0)
        let sx = Double(width) / logicalW
        let sy = Double(height) / logicalH

        ctx.setLineWidth(1.0)
        ctx.setStrokeColor(CGColor(red: 0.22, green: 0.74, blue: 0.97, alpha: 0.42))

        let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsCtx

        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 10, weight: .semibold),
            .foregroundColor: NSColor(calibratedRed: 0.72, green: 0.94, blue: 1.0, alpha: 0.95),
            .backgroundColor: NSColor(calibratedWhite: 0.04, alpha: 0.72)
        ]

        var gx = ceil(Double(logicalOriginRect.minX) / stepLogical) * stepLogical
        while gx < Double(logicalOriginRect.maxX) {
            let px = (gx - Double(logicalOriginRect.minX)) * sx
            ctx.move(to: CGPoint(x: px, y: 0))
            ctx.addLine(to: CGPoint(x: px, y: Double(height)))
            ctx.strokePath()
            let label = "\(Int(gx.rounded()))" as NSString
            label.draw(at: NSPoint(x: min(Double(width) - 34, px + 3), y: Double(height) - 16), withAttributes: attrs)
            gx += stepLogical
        }

        var gy = ceil(Double(logicalOriginRect.minY) / stepLogical) * stepLogical
        while gy < Double(logicalOriginRect.maxY) {
            let pyFromTop = (gy - Double(logicalOriginRect.minY)) * sy
            let cgY = Double(height) - pyFromTop
            ctx.move(to: CGPoint(x: 0, y: cgY))
            ctx.addLine(to: CGPoint(x: Double(width), y: cgY))
            ctx.strokePath()
            let label = "\(Int(gy.rounded()))" as NSString
            label.draw(at: NSPoint(x: 4, y: max(4, cgY - 14)), withAttributes: attrs)
            gy += stepLogical
        }

        NSGraphicsContext.restoreGraphicsState()
        return ctx.makeImage()
    }

    static func computePixelDeltaRatio(before: CGImage?, after: CGImage?) -> Double? {
        guard let before, let after else { return nil }
        let sampleSize = 24
        guard let bBytes = sampleGrayscaleOrRGBA(image: before, width: sampleSize, height: sampleSize),
              let aBytes = sampleGrayscaleOrRGBA(image: after, width: sampleSize, height: sampleSize),
              bBytes.count == aBytes.count, !bBytes.isEmpty else {
            return nil
        }
        var changedPixels = 0
        let totalPixels = sampleSize * sampleSize
        for pixelIndex in 0..<totalPixels {
            let offset = pixelIndex * 4
            let dr = abs(Int(bBytes[offset]) - Int(aBytes[offset]))
            let dg = abs(Int(bBytes[offset + 1]) - Int(aBytes[offset + 1]))
            let db = abs(Int(bBytes[offset + 2]) - Int(aBytes[offset + 2]))
            if (dr + dg + db) > 18 {
                changedPixels += 1
            }
        }
        return Double(changedPixels) / Double(totalPixels)
    }

    private static func sampleGrayscaleOrRGBA(image: CGImage, width: Int, height: Int) -> [UInt8]? {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: &bytes,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return nil
        }
        ctx.interpolationQuality = .low
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return bytes
    }

    static func captureActionPatch(
        displayID: CGDirectDisplayID?,
        logicalLocalPoint: CGPoint,
        boundWindowID: CGWindowID?,
        patchSize: Int = 96
    ) async -> CGImage? {
        guard hasScreenRecordingPermission else { return nil }
        if let boundWindowID, boundWindowID != 0 {
            return await SkyLightSPI.shared.captureWindowCGImage(windowID: boundWindowID)
        }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            let targetID = displayID ?? CGMainDisplayID()
            guard let display = content.displays.first(where: { $0.displayID == targetID }) ?? content.displays.first else {
                return nil
            }
            let half = Double(patchSize) / 2.0
            let full = CGRect(x: 0, y: 0, width: display.width, height: display.height)
            let desired = CGRect(
                x: logicalLocalPoint.x - half,
                y: logicalLocalPoint.y - half,
                width: Double(patchSize),
                height: Double(patchSize)
            ).intersection(full)
            guard !desired.isNull, desired.width >= 4, desired.height >= 4 else { return nil }
            let filter = SCContentFilter(display: display, excludingWindows: [])
            let cfg = SCStreamConfiguration()
            cfg.sourceRect = desired
            cfg.width = 48
            cfg.height = 48
            cfg.showsCursor = false
            cfg.capturesAudio = false
            return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
        } catch {
            return nil
        }
    }

    static func encodeScreenCaptureOutput(
        cgImage: CGImage,
        displayID: CGDirectDisplayID,
        logicalBounds: CGRect,
        regionRect: CGRect?,
        maxWidth: Int,
        format: String,
        zoom: Double?,
        gridOverlay: Bool,
        includeCGImage: Bool
    ) -> ScreenCaptureOutput? {
        var workingImage = cgImage
        if gridOverlay, let annotated = drawCoordinateGridOverlay(on: workingImage, logicalOriginRect: regionRect ?? logicalBounds) {
            workingImage = annotated
        }
        guard let encoded = encodeBoundedImage(cgImage: workingImage, preferredFormat: format) else {
            return nil
        }
        return ScreenCaptureOutput(
            base64Data: encoded.data.base64EncodedString(),
            mimeType: encoded.mimeType,
            displayID: displayID,
            logicalWidth: max(1, Int(logicalBounds.width)),
            logicalHeight: max(1, Int(logicalBounds.height)),
            scaleFactor: 1.0,
            imageWidth: encoded.width,
            imageHeight: encoded.height,
            redactedWindowCount: 0,
            regionRect: regionRect,
            cgImage: includeCGImage ? workingImage : nil
        )
    }

    private static func encodeBoundedImage(
        cgImage: CGImage,
        preferredFormat: String
    ) -> (data: Data, mimeType: String, width: Int, height: Int)? {
        // TunnelPeerControlFrame.maximumPayloadBytes is 1 MiB; keep raw image <= 700 KB
        // so base64 (~933 KB) + JSON metadata fits comfortably inside one frame.
        let maxRawBytes = 700_000
        let rep = NSBitmapImageRep(cgImage: cgImage)

        if preferredFormat == "png" {
            if let png = rep.representation(using: .png, properties: [:]), png.count <= maxRawBytes {
                return (png, "image/png", cgImage.width, cgImage.height)
            }
            // Scale down PNG if oversized, otherwise fall back to JPEG.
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
        if let scaled = resizeCGImage(cgImage, scale: 0.40),
           let jpeg = NSBitmapImageRep(cgImage: scaled).representation(using: .jpeg, properties: [.compressionFactor: 0.35]),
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

    // MARK: - CGEvent GUI Actuation

    static func performClick(x: Double, y: Double, button: String, modifiers: [String]) -> String? {
        guard hasAccessibilityPermission else {
            return "Accessibility permission is not granted for Sherman St. Open System Settings → Privacy & Security → Accessibility and enable Sherman St."
        }
        guard isPointWithinDisplayBounds(x: x, y: y) else {
            return "Target coordinates (\(Int(x)), \(Int(y))) are outside active display bounds."
        }
        let point = CGPoint(x: x, y: y)
        let flags = eventFlags(for: modifiers)
        let source = CGEventSource(stateID: .hidSystemState)
        source?.localEventsSuppressionInterval = 0.0

        guard let move = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left) else {
            return "Unable to construct mouse move event."
        }
        move.post(tap: .cghidEventTap)
        usleep(12_000)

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
            guard let down = CGEvent(mouseEventSource: source, mouseType: downType, mouseCursorPosition: point, mouseButton: cgButton),
                  let up = CGEvent(mouseEventSource: source, mouseType: upType, mouseCursorPosition: point, mouseButton: cgButton) else {
                return "Unable to construct mouse click event."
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
        return nil
    }

    static func performMove(x: Double, y: Double, dwellMs: Int = 0) -> String? {
        guard hasAccessibilityPermission else {
            return "Accessibility permission is not granted for Sherman St. Open System Settings → Privacy & Security → Accessibility and enable Sherman St."
        }
        guard isPointWithinDisplayBounds(x: x, y: y) else {
            return "Target coordinates (\(Int(x)), \(Int(y))) are outside active display bounds."
        }
        let point = CGPoint(x: x, y: y)
        let source = CGEventSource(stateID: .hidSystemState)
        source?.localEventsSuppressionInterval = 0.0
        guard let move = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left) else {
            return "Unable to construct mouse move event."
        }
        move.post(tap: .cghidEventTap)
        if dwellMs > 0 {
            usleep(useconds_t(min(dwellMs, 3_000) * 1_000))
        }
        return nil
    }

    static func performMouseButtonTransition(
        x: Double,
        y: Double,
        button: String,
        modifiers: [String],
        isDown: Bool
    ) -> String? {
        guard hasAccessibilityPermission else {
            return "Accessibility permission is not granted for Sherman St."
        }
        guard isPointWithinDisplayBounds(x: x, y: y) else {
            return "Target coordinates (\(Int(x)), \(Int(y))) are outside active display bounds."
        }
        let point = CGPoint(x: x, y: y)
        let flags = eventFlags(for: modifiers)
        let source = CGEventSource(stateID: .hidSystemState)
        source?.localEventsSuppressionInterval = 0.0
        if isDown, let move = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left) {
            move.post(tap: .cghidEventTap)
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
        guard let ev = CGEvent(mouseEventSource: source, mouseType: eventType, mouseCursorPosition: point, mouseButton: cgButton) else {
            return "Unable to construct mouse button event."
        }
        ev.flags = flags
        if let buttonNumber {
            ev.setIntegerValueField(.mouseEventButtonNumber, value: buttonNumber)
        }
        ev.post(tap: .cghidEventTap)
        return nil
    }

    static func performKeyTransition(key: String, isDown: Bool) -> String? {
        guard hasAccessibilityPermission else {
            return "Accessibility permission is not granted for Sherman St."
        }
        let norm = GUIDestructiveShortcutClassifier.normalizeKey(key)
        let source = CGEventSource(stateID: .hidSystemState)
        source?.localEventsSuppressionInterval = 0.0
        if let modFlag = modifierFlag(for: norm),
           let modKeyCode = modifierKeyCode(for: norm) {
            guard let ev = CGEvent(keyboardEventSource: source, virtualKey: modKeyCode, keyDown: isDown) else {
                return "Unable to construct modifier key event."
            }
            ev.type = .flagsChanged
            ev.flags = isDown ? modFlag : []
            ev.post(tap: .cghidEventTap)
            return nil
        }
        guard let keyCode = virtualKeyCode(for: norm),
              let ev = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: isDown) else {
            return "Unsupported key '\(key)' for key transition."
        }
        ev.post(tap: .cghidEventTap)
        return nil
    }

    @MainActor
    static func performType(text: String, pressEnter: Bool) -> String? {
        guard hasAccessibilityPermission else {
            return "Accessibility permission is not granted for Sherman St. Open System Settings → Privacy & Security → Accessibility and enable Sherman St."
        }
        let source = CGEventSource(stateID: .hidSystemState)
        // For text > 256 chars or containing newlines, use a transient isolated pasteboard + Cmd+V
        // and immediately restore the user's host clipboard contents.
        if text.count > 256 || text.contains("\n") {
            let chunkSize = 16_384
            var offset = text.startIndex
            while offset < text.endIndex {
                let end = text.index(offset, offsetBy: chunkSize, limitedBy: text.endIndex) ?? text.endIndex
                let chunk = String(text[offset..<end])
                if let err = pasteViaTransientPasteboardOnMain(chunk: chunk) {
                    return err
                }
                offset = end
                if offset < text.endIndex {
                    usleep(40_000)
                }
            }
            if pressEnter {
                if let down = CGEvent(keyboardEventSource: source, virtualKey: 36, keyDown: true),
                   let up = CGEvent(keyboardEventSource: source, virtualKey: 36, keyDown: false) {
                    down.flags = []
                    up.flags = []
                    down.post(tap: .cghidEventTap)
                    usleep(4_000)
                    up.post(tap: .cghidEventTap)
                }
            }
            return nil
        }
        if text.count > 200 {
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
                            return "Unable to construct keyboard text event."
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
                        return "Unable to construct Return key event."
                    }
                    down.flags = []
                    up.flags = []
                    down.post(tap: .cghidEventTap)
                    usleep(1_000)
                    up.post(tap: .cghidEventTap)
                    usleep(2_000)
                }
            }
        } else {
            for char in text {
                if char == "\n" || char == "\r" || char == "\r\n" {
                    guard let down = CGEvent(keyboardEventSource: source, virtualKey: 36, keyDown: true),
                          let up = CGEvent(keyboardEventSource: source, virtualKey: 36, keyDown: false) else {
                        return "Unable to construct Return key event."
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
                        return "Unable to construct Tab key event."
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
                    return "Unable to construct keyboard text event."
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
        }
        if pressEnter {
            guard let down = CGEvent(keyboardEventSource: source, virtualKey: 36, keyDown: true),
                  let up = CGEvent(keyboardEventSource: source, virtualKey: 36, keyDown: false) else {
                return "Unable to construct Return key event."
            }
            down.flags = []
            up.flags = []
            down.post(tap: .cghidEventTap)
            usleep(4_000)
            up.post(tap: .cghidEventTap)
        }
        return nil
    }

    @MainActor
    private static func pasteViaTransientPasteboardOnMain(chunk: String) -> String? {
        let pb = NSPasteboard.general
        let savedItems: [[(NSPasteboard.PasteboardType, Data)]] = (pb.pasteboardItems ?? []).map { item in
            item.types.compactMap { type in
                item.data(forType: type).map { (type, $0) }
            }
        }
        pb.prepareForNewContents(with: .currentHostOnly)
        pb.setString(chunk, forType: .string)
        pb.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
        pb.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        pb.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.AutoGeneratedType"))
        defer {
            usleep(65_000)
            pb.prepareForNewContents(with: .currentHostOnly)
            if !savedItems.isEmpty {
                let restoredObjects: [NSPasteboardItem] = savedItems.map { pairs in
                    let item = NSPasteboardItem()
                    for (t, d) in pairs {
                        item.setData(d, forType: t)
                    }
                    return item
                }
                pb.writeObjects(restoredObjects)
            }
        }
        return performHotkey(keys: ["cmd", "v"])
    }

    static func performHotkey(keys: [String]) -> String? {
        guard hasAccessibilityPermission else {
            return "Accessibility permission is not granted for Sherman St. Open System Settings → Privacy & Security → Accessibility and enable Sherman St."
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
                return "Hotkey supports at most one non-modifier key (got multiple: \(keys.joined(separator: "+")))."
            }
        }
        guard let keyName = primaryKey, let keyCode = virtualKeyCode(for: keyName) else {
            return "Unsupported or missing key in hotkey: \(keys.joined(separator: "+"))."
        }
        let flags = eventFlags(for: modifiers)
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: false) else {
            return "Unable to construct hotkey event."
        }
        down.flags = flags
        up.flags = flags
        down.post(tap: .cghidEventTap)
        usleep(12_000)
        up.post(tap: .cghidEventTap)
        return nil
    }

    static func performScroll(x: Double, y: Double, deltaX: Int, deltaY: Int) -> String? {
        guard hasAccessibilityPermission else {
            return "Accessibility permission is not granted for Sherman St. Open System Settings → Privacy & Security → Accessibility and enable Sherman St."
        }
        guard isPointWithinDisplayBounds(x: x, y: y) else {
            return "Target coordinates (\(Int(x)), \(Int(y))) are outside active display bounds."
        }
        let point = CGPoint(x: x, y: y)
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
            return "Unable to construct scroll wheel event."
        }
        scroll.post(tap: .cghidEventTap)
        return nil
    }

    static func performDrag(
        startX: Double,
        startY: Double,
        endX: Double,
        endY: Double,
        button: String,
        durationMs: Int
    ) -> String? {
        performDragPolyline(
            waypoints: [GUIWaypoint(x: startX, y: startY), GUIWaypoint(x: endX, y: endY)],
            button: button,
            durationMs: durationMs,
            interpolation: "linear"
        )
    }

    static func performDragPolyline(
        waypoints: [GUIWaypoint],
        button: String,
        durationMs: Int,
        interpolation: String
    ) -> String? {
        guard hasAccessibilityPermission else {
            return "Accessibility permission is not granted for Sherman St. Open System Settings → Privacy & Security → Accessibility and enable Sherman St."
        }
        guard waypoints.count >= 2 else {
            return "gui.drag requires at least 2 waypoints."
        }
        for wp in waypoints {
            guard isPointWithinDisplayBounds(x: wp.x, y: wp.y) else {
                return "Target drag coordinates (\(Int(wp.x)), \(Int(wp.y))) are outside active display bounds."
            }
        }
        let sampled = GUIDragSplineInterpolator.interpolate(
            waypoints: waypoints,
            interpolation: interpolation,
            durationMs: durationMs
        )
        let startPt = waypoints[0].cgPoint
        let endPt = (sampled.last ?? waypoints[waypoints.count - 1]).cgPoint
        let isRight = button == "right"
        let downType: CGEventType = isRight ? .rightMouseDown : .leftMouseDown
        let dragType: CGEventType = isRight ? .rightMouseDragged : .leftMouseDragged
        let upType: CGEventType = isRight ? .rightMouseUp : .leftMouseUp
        let cgButton: CGMouseButton = isRight ? .right : .left
        let source = CGEventSource(stateID: .hidSystemState)
        source?.localEventsSuppressionInterval = 0.0

        if let move = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: startPt, mouseButton: cgButton) {
            move.post(tap: .cghidEventTap)
            usleep(8_000)
        }
        guard let down = CGEvent(mouseEventSource: source, mouseType: downType, mouseCursorPosition: startPt, mouseButton: cgButton) else {
            return "Unable to construct mouse drag start event."
        }
        down.post(tap: .cghidEventTap)
        // Guarantee >= 12ms between mouseDown and first mouseDragged so short/first strokes never drop.
        usleep(12_000)
        let steps = max(GUIDragSplineInterpolator.minimumSteps, sampled.count)
        let stepMicros = useconds_t(max(4_000, (durationMs * 1_000) / steps))
        for wp in sampled {
            if let drag = CGEvent(mouseEventSource: source, mouseType: dragType, mouseCursorPosition: wp.cgPoint, mouseButton: cgButton) {
                drag.post(tap: .cghidEventTap)
            }
            usleep(stepMicros)
        }
        // Settle >= 15ms before mouseUp so stroke endpoints register cleanly.
        usleep(15_000)
        guard let up = CGEvent(mouseEventSource: source, mouseType: upType, mouseCursorPosition: endPt, mouseButton: cgButton) else {
            return "Unable to construct mouse drag end event."
        }
        up.post(tap: .cghidEventTap)
        return nil
    }

    private static func modifierFlag(for key: String) -> CGEventFlags? {
        switch key {
        case "cmd", "command", "⌘": return .maskCommand
        case "shift", "⇧": return .maskShift
        case "alt", "opt", "option", "⌥": return .maskAlternate
        case "ctrl", "control", "⌃": return .maskControl
        case "fn": return .maskSecondaryFn
        default: return nil
        }
    }

    private static func modifierKeyCode(for key: String) -> CGKeyCode? {
        switch key {
        case "cmd", "command", "⌘": return 55
        case "shift", "⇧": return 56
        case "alt", "opt", "option", "⌥": return 58
        case "ctrl", "control", "⌃": return 59
        case "fn": return 63
        default: return nil
        }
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
