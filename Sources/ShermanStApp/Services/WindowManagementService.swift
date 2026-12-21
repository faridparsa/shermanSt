import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import ShermanStCore

struct ManagedWindowDescriptor: Equatable, Sendable {
    let windowID: Int
    let appBundleID: String
    let appName: String
    let pid: pid_t
    let title: String?
    let bounds: CGRect
    let displayID: UInt32
    let isOnVirtualDisplay: Bool
    let isFocused: Bool
    let isMinimized: Bool
    let isRedacted: Bool

    func asJSONDictionary() -> [String: Any] {
        var dict: [String: Any] = [
            "window_id": windowID,
            "app_bundle_id": appBundleID,
            "app_name": appName,
            "bounds": [
                "x": Double(bounds.origin.x),
                "y": Double(bounds.origin.y),
                "width": Double(bounds.width),
                "height": Double(bounds.height)
            ],
            "display_id": Int(displayID),
            "is_on_virtual_display": isOnVirtualDisplay,
            "is_focused": isFocused,
            "is_minimized": isMinimized,
            "is_redacted": isRedacted
        ]
        if let title, !isRedacted {
            dict["title"] = title
        }
        return dict
    }
}

@MainActor
enum WindowManagementService {
    static let hardBlockedQuitBundles: Set<String> = Set([
        "com.apple.finder",
        "com.apple.dock",
        "com.apple.windowmanager",
        "com.apple.loginwindow",
        "com.apple.systemuiserver"
    ]).union(AntiSelfApprovalEvaluator.protectedSystemBundleIdentifiers)

    static func listApplications(
        profile: ScopedConnectionTargetProfile?,
        allowlistStore: AppAllowlistStore,
        sensitivePolicy: SupervisedGUISensitiveAppPolicy,
        virtualDisplayBounds: CGRect?,
        boundPID: pid_t?
    ) -> [[String: Any]] {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let ownBundle = Bundle.main.bundleIdentifier?.lowercased()
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let windowList = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []

        return NSWorkspace.shared.runningApplications
            .filter { app in
                guard app.activationPolicy == .regular, !app.isTerminated else { return false }
                if app.processIdentifier == ownPID { return false }
                if let ownBundle, (app.bundleIdentifier ?? "").lowercased() == ownBundle { return false }
                return true
            }
            .sorted {
                ($0.localizedName ?? $0.bundleIdentifier ?? "")
                    .localizedCaseInsensitiveCompare($1.localizedName ?? $1.bundleIdentifier ?? "") == .orderedAscending
            }
            .map { app in
                let bid = app.bundleIdentifier ?? "pid.\(app.processIdentifier)"
                let name = app.localizedName ?? bid
                let isAllowed: Bool = {
                    if let profile {
                        return profile.isAppAllowed(identifier: bid, name: name)
                    }
                    return allowlistStore.isAllowed(bundleIdentifier: bid)
                }()
                let target = AntiSelfApprovalTarget(
                    bundleIdentifier: bid,
                    processIdentifier: app.processIdentifier,
                    processName: name,
                    windowTitle: nil
                )
                let isSensitive = (sensitivePolicy.escalationReason(for: target) != nil)
                let isFrontmost = (app.processIdentifier == frontPID)

                let displayMode: String = {
                    if boundPID == app.processIdentifier {
                        if let vBounds = virtualDisplayBounds,
                           let win = windowList.first(where: { ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == app.processIdentifier }),
                           let bDict = win[kCGWindowBounds as String] as? NSDictionary,
                           let rect = CGRect(dictionaryRepresentation: bDict as CFDictionary),
                           rect.intersects(vBounds) {
                            return "virtual_display"
                        }
                        return "local_bound"
                    }
                    if let vBounds = virtualDisplayBounds {
                        let onVirtual = windowList.contains { info in
                            guard (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == app.processIdentifier,
                                  let bDict = info[kCGWindowBounds as String] as? NSDictionary,
                                  let rect = CGRect(dictionaryRepresentation: bDict as CFDictionary) else {
                                return false
                            }
                            return rect.width >= 40 && rect.height >= 40 && rect.intersects(vBounds)
                        }
                        if onVirtual { return "virtual_display" }
                    }
                    return "local"
                }()

                return [
                    "bundle_identifier": bid,
                    "name": name,
                    "pid": Int(app.processIdentifier),
                    "is_allowed": isAllowed,
                    "is_sensitive": isSensitive,
                    "is_frontmost": isFrontmost,
                    "display_mode": displayMode
                ]
            }
    }

    static func validateQuitTarget(
        bundleIdentifier: String,
        profile: ScopedConnectionTargetProfile?,
        allowlistStore: AppAllowlistStore
    ) -> Result<NSRunningApplication, NSError> {
        let lower = bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let ownBundle = Bundle.main.bundleIdentifier?.lowercased()
        if lower == ownBundle || hardBlockedQuitBundles.contains(lower) {
            return .failure(NSError(
                domain: "ShermanSt.WindowManagement",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Blocked (Anti-Self-Approval): Quitting '\(bundleIdentifier)' is hard-blocked."]
            ))
        }
        let isAllowed: Bool = {
            if let profile { return profile.isAppAllowed(identifier: bundleIdentifier, name: nil) }
            return allowlistStore.isAllowed(bundleIdentifier: bundleIdentifier)
        }()
        guard isAllowed else {
            return .failure(NSError(
                domain: "ShermanSt.WindowManagement",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Application '\(bundleIdentifier)' is not on Allowed Apps for the active profile."]
            ))
        }
        guard let app = NSWorkspace.shared.runningApplications.first(where: {
            ($0.bundleIdentifier ?? "").caseInsensitiveCompare(bundleIdentifier) == .orderedSame && !$0.isTerminated
        }) else {
            return .failure(NSError(
                domain: "ShermanSt.WindowManagement",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "Application '\(bundleIdentifier)' is not currently running."]
            ))
        }
        if app.processIdentifier == ProcessInfo.processInfo.processIdentifier {
            return .failure(NSError(
                domain: "ShermanSt.WindowManagement",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Blocked (Anti-Self-Approval): Cannot quit Sherman St."]
            ))
        }
        return .success(app)
    }

    nonisolated static func isStandardManagedWindow(
        layer: Int?,
        alpha: Double?,
        bounds: CGRect,
        isOnScreen: Bool,
        includeMinimized: Bool
    ) -> Bool {
        guard (layer ?? 0) == 0 else { return false }
        if let alpha, alpha <= 0.01 { return false }
        guard bounds.width >= 40, bounds.height >= 40 else { return false }
        if !isOnScreen && !includeMinimized { return false }
        return true
    }

    nonisolated static func rankWindowDescriptors(
        _ windows: [ManagedWindowDescriptor],
        titleContains: String?
    ) -> [ManagedWindowDescriptor] {
        let needle = titleContains?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        return windows.sorted { lhs, rhs in
            if !needle.isEmpty {
                let lTitleMatch = !lhs.isRedacted && (lhs.title ?? "").lowercased().contains(needle)
                let rTitleMatch = !rhs.isRedacted && (rhs.title ?? "").lowercased().contains(needle)
                if lTitleMatch != rTitleMatch { return lTitleMatch }
            }
            if lhs.isMinimized != rhs.isMinimized {
                return !lhs.isMinimized
            }
            let lHasTitle = !lhs.isRedacted && !(lhs.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let rHasTitle = !rhs.isRedacted && !(rhs.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if lHasTitle != rHasTitle {
                return lHasTitle
            }
            let lArea = lhs.bounds.width * lhs.bounds.height
            let rArea = rhs.bounds.width * rhs.bounds.height
            if abs(lArea - rArea) > 100.0 {
                return lArea > rArea
            }
            return lhs.windowID < rhs.windowID
        }
    }

    static func listWindows(
        appBundleID: String?,
        includeMinimized: Bool,
        virtualDisplayID: CGDirectDisplayID?,
        virtualDisplayBounds: CGRect?,
        sensitivePolicy: SupervisedGUISensitiveAppPolicy
    ) -> [ManagedWindowDescriptor] {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let ownBundle = Bundle.main.bundleIdentifier?.lowercased()
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let displayList = DarwinScreenAndGUIDriver.activeDisplayBounds()

        let options: CGWindowListOption = includeMinimized
            ? [.excludeDesktopElements]
            : [.optionOnScreenOnly, .excludeDesktopElements]
        let windowInfoList = (CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]]) ?? []

        var result: [ManagedWindowDescriptor] = []
        var seenWindowIDs = Set<Int>()
        var focusedSeenForFrontPID = false

        for info in windowInfoList {
            let layer = info[kCGWindowLayer as String] as? Int
            let alpha = info[kCGWindowAlpha as String] as? Double
            guard let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  pid != ownPID,
                  let wid = (info[kCGWindowNumber as String] as? NSNumber)?.intValue, wid > 0,
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary) else {
                continue
            }
            let isOnScreen = (info[kCGWindowIsOnscreen as String] as? Bool) ?? true
            guard Self.isStandardManagedWindow(
                layer: layer,
                alpha: alpha,
                bounds: rect,
                isOnScreen: isOnScreen,
                includeMinimized: includeMinimized
            ) else {
                continue
            }

            let app = NSRunningApplication(processIdentifier: pid)
            let bundleID = app?.bundleIdentifier ?? "pid.\(pid)"
            let bundleLower = bundleID.lowercased()
            if let ownBundle, bundleLower == ownBundle { continue }
            if AntiSelfApprovalEvaluator.protectedSystemBundleIdentifiers.contains(bundleLower) { continue }
            if WindowInspectionResult.nonEscalatedSystemBundles.contains(bundleLower) { continue }
            if let filter = appBundleID, bundleID.caseInsensitiveCompare(filter) != .orderedSame { continue }

            let appName = app?.localizedName ?? (info[kCGWindowOwnerName as String] as? String) ?? bundleID
            let rawTitle = info[kCGWindowName as String] as? String
            let isMinimized = !isOnScreen
            if isMinimized && (rawTitle?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) {
                // Skip non-onscreen untitled proxy surfaces that apps leave hidden behind real windows.
                continue
            }
            let target = AntiSelfApprovalTarget(
                bundleIdentifier: bundleID,
                processIdentifier: pid,
                processName: appName,
                windowTitle: rawTitle
            )
            let isSensitive = (sensitivePolicy.escalationReason(for: target) != nil)

            let matchedDisplayID: UInt32 = {
                if let vID = virtualDisplayID, let vBounds = virtualDisplayBounds, rect.intersects(vBounds) {
                    return vID
                }
                if let hit = displayList.first(where: { $0.bounds.intersects(rect) }) {
                    return hit.id
                }
                return CGMainDisplayID()
            }()
            let onVirtual = (virtualDisplayID != nil && matchedDisplayID == virtualDisplayID)

            let isFocused: Bool = {
                guard pid == frontPID, !isMinimized, !focusedSeenForFrontPID else { return false }
                focusedSeenForFrontPID = true
                return true
            }()

            seenWindowIDs.insert(wid)
            result.append(ManagedWindowDescriptor(
                windowID: wid,
                appBundleID: bundleID,
                appName: appName,
                pid: pid,
                title: isSensitive ? nil : rawTitle,
                bounds: rect,
                displayID: matchedDisplayID,
                isOnVirtualDisplay: onVirtual,
                isFocused: isFocused,
                isMinimized: isMinimized,
                isRedacted: isSensitive
            ))
        }
        return result
    }

    static func matchesWindowTitleQuery(
        query: String,
        virtualDisplayID: CGDirectDisplayID?,
        virtualDisplayBounds: CGRect?,
        sensitivePolicy: SupervisedGUISensitiveAppPolicy
    ) -> ManagedWindowDescriptor? {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return nil }
        let windows = listWindows(
            appBundleID: nil,
            includeMinimized: false,
            virtualDisplayID: virtualDisplayID,
            virtualDisplayBounds: virtualDisplayBounds,
            sensitivePolicy: sensitivePolicy
        )
        return windows.first { win in
            guard !win.isRedacted, let title = win.title else { return false }
            return title.lowercased().contains(q)
        }
    }

    // MARK: - Window Mutation Actions (focus / move / resize / minimize)

    static func resolveAllowlistedAXWindow(
        windowID: Int?,
        appBundleID: String?,
        titleContains: String?,
        profile: ScopedConnectionTargetProfile?,
        allowlistStore: AppAllowlistStore,
        sensitivePolicy: SupervisedGUISensitiveAppPolicy,
        virtualDisplayID: CGDirectDisplayID?,
        virtualDisplayBounds: CGRect?
    ) -> Result<(app: NSRunningApplication, window: AXUIElement, descriptor: ManagedWindowDescriptor), NSError> {
        guard DarwinScreenAndGUIDriver.hasAccessibilityPermission else {
            return .failure(NSError(
                domain: "ShermanSt.WindowManagement",
                code: 10,
                userInfo: [NSLocalizedDescriptionKey: "Accessibility permission is not granted for Sherman St."]
            ))
        }

        let windows = listWindows(
            appBundleID: appBundleID,
            includeMinimized: true,
            virtualDisplayID: virtualDisplayID,
            virtualDisplayBounds: virtualDisplayBounds,
            sensitivePolicy: sensitivePolicy
        )

        let matched: ManagedWindowDescriptor? = {
            if let windowID {
                return windows.first { $0.windowID == windowID }
            }
            let ranked = Self.rankWindowDescriptors(windows, titleContains: titleContains)
            if let titleContains, !titleContains.isEmpty {
                let needle = titleContains.lowercased()
                return ranked.first { !$0.isRedacted && ($0.title ?? "").lowercased().contains(needle) }
            }
            return ranked.first
        }()

        guard let descriptor = matched else {
            return .failure(NSError(
                domain: "ShermanSt.WindowManagement",
                code: 11,
                userInfo: [NSLocalizedDescriptionKey: "WINDOW_NOT_FOUND: No matching window found for target selector."]
            ))
        }

        let ownPID = ProcessInfo.processInfo.processIdentifier
        guard descriptor.pid != ownPID, !descriptor.isRedacted else {
            return .failure(NSError(
                domain: "ShermanSt.WindowManagement",
                code: 12,
                userInfo: [NSLocalizedDescriptionKey: "Blocked: Target window is protected or sensitive."]
            ))
        }

        let isAllowed: Bool = {
            if let profile {
                return profile.isAppAllowed(identifier: descriptor.appBundleID, name: descriptor.appName)
            }
            return allowlistStore.isAllowed(bundleIdentifier: descriptor.appBundleID)
        }()
        guard isAllowed else {
            return .failure(NSError(
                domain: "ShermanSt.WindowManagement",
                code: 13,
                userInfo: [NSLocalizedDescriptionKey: "Application '\(descriptor.appBundleID)' is not on Allowed Apps for this profile."]
            ))
        }

        guard let app = NSRunningApplication(processIdentifier: descriptor.pid), !app.isTerminated else {
            return .failure(NSError(
                domain: "ShermanSt.WindowManagement",
                code: 14,
                userInfo: [NSLocalizedDescriptionKey: "Target application process is no longer running."]
            ))
        }

        let appAX = AXUIElementCreateApplication(descriptor.pid)
        var windowsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appAX, kAXWindowsAttribute as CFString, &windowsRef) == .success,
              let axWindows = windowsRef as? [AXUIElement], !axWindows.isEmpty else {
            return .failure(NSError(
                domain: "ShermanSt.WindowManagement",
                code: 15,
                userInfo: [NSLocalizedDescriptionKey: "Target application exposes no Accessibility windows."]
            ))
        }

        let chosenAX: AXUIElement = {
            let candidates = axWindows.filter { el in
                let subrole = axString(el, attribute: kAXSubroleAttribute as CFString) ?? ""
                return subrole == (kAXStandardWindowSubrole as String) || subrole == (kAXDialogSubrole as String)
            }
            let pool = candidates.isEmpty ? axWindows : candidates
            if let matchedByFrame = pool.min(by: { lhs, rhs in
                frameDistance(axBounds(lhs), target: descriptor.bounds) <
                    frameDistance(axBounds(rhs), target: descriptor.bounds)
            }),
               frameDistance(axBounds(matchedByFrame), target: descriptor.bounds) <= 12.0 {
                return matchedByFrame
            }
            if let title = descriptor.title, !title.isEmpty {
                if let exact = pool.first(where: { axTitle($0) == title }) {
                    return exact
                }
            }
            return pool[0]
        }()

        return .success((app, chosenAX, descriptor))
    }

    static func focusWindow(app: NSRunningApplication, window: AXUIElement) -> Bool {
        if app.isHidden { app.unhide() }
        var minRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(window, kAXMinimizedAttribute as CFString, &minRef) == .success,
           let isMin = minRef as? Bool, isMin {
            _ = AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        }
        let raiseOK = (AXUIElementPerformAction(window, kAXRaiseAction as CFString) == .success)
        let mainOK = (AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue) == .success)
        _ = AXUIElementSetAttributeValue(window, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        let activated = app.activate(options: [.activateAllWindows]) || app.activate(options: []) || app.isActive
        return activated || raiseOK || mainOK || app.isActive
    }

    static func moveWindow(
        app: NSRunningApplication,
        window: AXUIElement,
        x: Double?,
        y: Double?,
        destination: String?,
        virtualDisplayManager: VirtualDisplayManager?
    ) async -> Result<CGPoint, NSError> {
        if destination == "virtual_display" {
            guard let vdm = virtualDisplayManager, vdm.isReady else {
                return .failure(NSError(
                    domain: "ShermanSt.WindowManagement",
                    code: 20,
                    userInfo: [NSLocalizedDescriptionKey: "Virtual Display is not active."]
                ))
            }
            await vdm.moveApplicationWindowToVirtualDisplay(pid: app.processIdentifier)
            let vOrigin = vdm.virtualBounds.origin
            return .success(CGPoint(x: vOrigin.x + 48, y: vOrigin.y + 48))
        }

        if destination == "local" {
            let mainFrame = CGDisplayBounds(CGMainDisplayID())
            var origin = CGPoint(x: mainFrame.minX + 80, y: mainFrame.minY + 80)
            if let posVal = AXValueCreate(.cgPoint, &origin) {
                let err = AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, posVal)
                if err == .success {
                    return .success(origin)
                }
            }
            return .failure(NSError(
                domain: "ShermanSt.WindowManagement",
                code: 21,
                userInfo: [NSLocalizedDescriptionKey: "Accessibility refused moving window to main display."]
            ))
        }

        guard let x, let y else {
            return .failure(NSError(
                domain: "ShermanSt.WindowManagement",
                code: 22,
                userInfo: [NSLocalizedDescriptionKey: "Target coordinates x and y are required when destination is omitted."]
            ))
        }
        var pt = CGPoint(x: x, y: y)
        guard let posVal = AXValueCreate(.cgPoint, &pt),
              AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, posVal) == .success else {
            return .failure(NSError(
                domain: "ShermanSt.WindowManagement",
                code: 23,
                userInfo: [NSLocalizedDescriptionKey: "Unable to set window position via Accessibility."]
            ))
        }
        return .success(pt)
    }

    static func resizeWindow(
        window: AXUIElement,
        descriptor: ManagedWindowDescriptor,
        width: Double,
        height: Double
    ) -> Result<CGSize, NSError> {
        let displayBounds = CGDisplayBounds(descriptor.displayID)
        let clampedW = min(max(100.0, width), max(100.0, Double(displayBounds.width)))
        let clampedH = min(max(100.0, height), max(100.0, Double(displayBounds.height)))
        var size = CGSize(width: clampedW, height: clampedH)
        guard let sizeVal = AXValueCreate(.cgSize, &size),
              AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, sizeVal) == .success else {
            return .failure(NSError(
                domain: "ShermanSt.WindowManagement",
                code: 24,
                userInfo: [NSLocalizedDescriptionKey: "Unable to resize window via Accessibility."]
            ))
        }
        return .success(size)
    }

    static func minimizeWindow(window: AXUIElement, minimized: Bool) -> Bool {
        AXUIElementSetAttributeValue(
            window,
            kAXMinimizedAttribute as CFString,
            minimized ? kCFBooleanTrue : kCFBooleanFalse
        ) == .success
    }

    private static func axTitle(_ element: AXUIElement) -> String? {
        axString(element, attribute: kAXTitleAttribute as CFString)
    }

    private static func axString(_ element: AXUIElement, attribute: CFString) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &ref) == .success else {
            return nil
        }
        return ref as? String
    }

    private static func axBounds(_ element: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
              let rawPos = posRef, CFGetTypeID(rawPos) == AXValueGetTypeID(),
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let rawSize = sizeRef, CFGetTypeID(rawSize) == AXValueGetTypeID() else {
            return nil
        }
        var pt = CGPoint.zero
        var sz = CGSize.zero
        guard AXValueGetValue(unsafeDowncast(rawPos, to: AXValue.self), .cgPoint, &pt),
              AXValueGetValue(unsafeDowncast(rawSize, to: AXValue.self), .cgSize, &sz) else {
            return nil
        }
        return CGRect(origin: pt, size: sz)
    }

    private static func frameDistance(_ bounds: CGRect?, target: CGRect) -> CGFloat {
        guard let b = bounds else { return 1_000_000 }
        return abs(b.minX - target.minX) + abs(b.minY - target.minY) + abs(b.width - target.width) + abs(b.height - target.height)
    }
}
