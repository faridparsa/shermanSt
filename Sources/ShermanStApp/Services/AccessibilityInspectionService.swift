import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import ShermanStCore

struct AXInspectedElement: Sendable {
    let elementID: String
    let role: String
    let subrole: String?
    let title: String?
    let label: String?
    let valuePreview: String?
    let bounds: CGRect?
    let enabled: Bool
    let focused: Bool
    let editable: Bool
    let isSecure: Bool
    let redacted: Bool
    let actions: [String]

    func asJSONDictionary() -> [String: Any] {
        var dict: [String: Any] = [
            "element_id": elementID,
            "role": role,
            "enabled": enabled,
            "focused": focused,
            "editable": editable,
            "is_secure": isSecure,
            "redacted": redacted,
            "actions": actions
        ]
        if let subrole { dict["subrole"] = subrole }
        if !redacted {
            if let title { dict["title"] = title }
            if let label { dict["label"] = label }
            if !isSecure, let valuePreview { dict["value_preview"] = valuePreview }
        }
        if let bounds {
            dict["bounds"] = [
                "x": Double(bounds.origin.x),
                "y": Double(bounds.origin.y),
                "width": Double(bounds.width),
                "height": Double(bounds.height)
            ]
        }
        return dict
    }
}

struct AXInspectionSnapshot: Sendable {
    let snapshotID: String
    let appBundleID: String
    let appPID: pid_t
    let windowTitle: String?
    let elements: [AXInspectedElement]
    let createdAt: Date
}

struct ResolvedAXElement: Sendable {
    let snapshot: AXInspectionSnapshot
    let element: AXInspectedElement
}

enum AXElementClickDelivery {
    case axPress
    case coordinateCenter(point: CGPoint)
}

@MainActor
final class AccessibilityInspectionService {
    static let shared = AccessibilityInspectionService()
    static let snapshotTTLSeconds: TimeInterval = 60.0
    static let maximumCachedSnapshots = 8

    private var snapshots: [String: AXInspectionSnapshot] = [:]
    private var elementRefsBySnapshot: [String: [String: AXUIElement]] = [:]
    private var snapshotOrder: [String] = []

    private init() {}

    // MARK: - Sanitized Focus Query (Phase 1 A1)

    static func queryFocusedElementInfo(
        for pid: pid_t?,
        sensitivePolicy: SupervisedGUISensitiveAppPolicy
    ) -> FocusedElementInfo? {
        guard DarwinScreenAndGUIDriver.hasAccessibilityPermission else { return nil }
        let targetPID: pid_t
        if let pid, pid > 0 {
            targetPID = pid
        } else if let front = NSWorkspace.shared.frontmostApplication {
            targetPID = front.processIdentifier
        } else {
            return nil
        }

        let ownPID = ProcessInfo.processInfo.processIdentifier
        guard targetPID != ownPID else {
            return FocusedElementInfo(
                role: "AXApplication",
                subrole: nil,
                title: nil,
                isTextInput: false,
                isSecure: false,
                valueLength: nil,
                redacted: true
            )
        }

        let running = NSRunningApplication(processIdentifier: targetPID)
        let targetModel = AntiSelfApprovalTarget(
            bundleIdentifier: running?.bundleIdentifier,
            processIdentifier: targetPID,
            processName: running?.localizedName,
            windowTitle: nil
        )
        if sensitivePolicy.escalationReason(for: targetModel) != nil {
            return FocusedElementInfo(
                role: "AXApplication",
                subrole: nil,
                title: nil,
                isTextInput: false,
                isSecure: false,
                valueLength: nil,
                redacted: true
            )
        }

        let appAX = AXUIElementCreateApplication(targetPID)
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appAX, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let rawFocused = focusedRef else {
            return nil
        }
        let element = unsafeDowncast(rawFocused, to: AXUIElement.self)
        let role = copyStringAttribute(element, attribute: kAXRoleAttribute as CFString)
        let subrole = copyStringAttribute(element, attribute: kAXSubroleAttribute as CFString)
        let isSecure = SkyLightSPI.isSecureTextField(element) || subrole == (kAXSecureTextFieldSubrole as String)
        let title = isSecure ? nil : (
            copyStringAttribute(element, attribute: kAXTitleAttribute as CFString)
                ?? copyStringAttribute(element, attribute: kAXDescriptionAttribute as CFString)
        )

        var valueSettable = DarwinBoolean(false)
        _ = AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &valueSettable)
        let textRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField", "AXSecureTextField"]
        let isTextInput = isSecure || textRoles.contains(role ?? "") || valueSettable.boolValue

        let valueLength: Int?
        if isSecure {
            valueLength = nil
        } else if let strVal = copyStringAttribute(element, attribute: kAXValueAttribute as CFString) {
            valueLength = strVal.count
        } else {
            valueLength = nil
        }

        return FocusedElementInfo(
            role: role,
            subrole: subrole,
            title: title,
            isTextInput: isTextInput,
            isSecure: isSecure,
            valueLength: valueLength,
            redacted: isSecure
        )
    }

    // MARK: - Live AX Hierarchy Inspection (gui.inspect)

    func inspect(
        appBundleID: String?,
        windowTitle: String?,
        maxDepth: Int,
        maxElements: Int,
        interactiveOnly: Bool,
        region: ScreenRegion?,
        preferredPID: pid_t?,
        sensitivePolicy: SupervisedGUISensitiveAppPolicy,
        allowedBundleIDs: Set<String>,
        allowUnlisted: Bool
    ) -> Result<AXInspectionSnapshot, NSError> {
        pruneExpiredSnapshots()

        guard DarwinScreenAndGUIDriver.hasAccessibilityPermission else {
            return .failure(NSError(
                domain: "ShermanSt.Accessibility",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Accessibility permission is not granted for Sherman St. Open System Settings → Privacy & Security → Accessibility."]
            ))
        }

        let targetApp: NSRunningApplication
        if let appBundleID {
            let trimmed = appBundleID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let found = NSWorkspace.shared.runningApplications.first(where: {
                ($0.bundleIdentifier ?? "").caseInsensitiveCompare(trimmed) == .orderedSame && !$0.isTerminated
            }) else {
                return .failure(NSError(
                    domain: "ShermanSt.Accessibility",
                    code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "Application '\(trimmed)' is not currently running."]
                ))
            }
            targetApp = found
        } else if let preferredPID,
                  let found = NSRunningApplication(processIdentifier: preferredPID),
                  !found.isTerminated {
            targetApp = found
        } else if let front = NSWorkspace.shared.frontmostApplication,
                  front.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            targetApp = front
        } else {
            return .failure(NSError(
                domain: "ShermanSt.Accessibility",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "No non-Sherman-St target application is focused or bound. Pass app_bundle_id or bind an app first."]
            ))
        }

        let ownPID = ProcessInfo.processInfo.processIdentifier
        let ownBundle = Bundle.main.bundleIdentifier
        let targetInfo = AntiSelfApprovalTarget(
            bundleIdentifier: targetApp.bundleIdentifier,
            processIdentifier: targetApp.processIdentifier,
            processName: targetApp.localizedName,
            windowTitle: nil
        )
        if let hardBlock = AntiSelfApprovalEvaluator.blockReason(
            for: targetInfo,
            ownBundleIdentifier: ownBundle,
            ownPID: ownPID
        ) {
            return .failure(NSError(
                domain: "ShermanSt.Accessibility",
                code: 4,
                userInfo: [NSLocalizedDescriptionKey: "Blocked (Anti-Self-Approval): \(hardBlock)"]
            ))
        }
        if let sensitiveReason = sensitivePolicy.escalationReason(for: targetInfo) {
            return .failure(NSError(
                domain: "ShermanSt.Accessibility",
                code: 5,
                userInfo: [NSLocalizedDescriptionKey: "REDACTED_SENSITIVE_APP: Inspection blocked for sensitive app (\(sensitiveReason))."]
            ))
        }
        let bid = targetApp.bundleIdentifier ?? "pid.\(targetApp.processIdentifier)"
        if !allowUnlisted && !allowedBundleIDs.isEmpty && !allowedBundleIDs.contains(bid.lowercased()) {
            return .failure(NSError(
                domain: "ShermanSt.Accessibility",
                code: 6,
                userInfo: [NSLocalizedDescriptionKey: "Application '\(bid)' is not on Allowed Apps for the active profile."]
            ))
        }

        SkyLightSPI.shared.primeAccessibilityIfNeeded(pid: targetApp.processIdentifier, bundleIdentifier: bid)
        let appAX = AXUIElementCreateApplication(targetApp.processIdentifier)

        var windowsRef: CFTypeRef?
        _ = AXUIElementCopyAttributeValue(appAX, kAXWindowsAttribute as CFString, &windowsRef)
        let windows = (windowsRef as? [AXUIElement]) ?? []
        let matchingWindows: [AXUIElement]
        if let windowTitle, !windowTitle.isEmpty {
            let needle = windowTitle.lowercased()
            matchingWindows = windows.filter {
                (Self.copyStringAttribute($0, attribute: kAXTitleAttribute as CFString) ?? "")
                    .lowercased()
                    .contains(needle)
            }
        } else if let focusedWin = Self.copyElementAttribute(appAX, attribute: kAXFocusedWindowAttribute as CFString) {
            matchingWindows = [focusedWin] + windows.filter { $0 != focusedWin }
        } else {
            matchingWindows = windows
        }

        let rootsToWalk = matchingWindows.isEmpty ? [appAX] : [matchingWindows[0]]
        let resolvedTitle = matchingWindows.first.flatMap {
            Self.copyStringAttribute($0, attribute: kAXTitleAttribute as CFString)
        }

        var collectedElements: [AXInspectedElement] = []
        var refMap: [String: AXUIElement] = [:]
        var visitedCount = 0
        let visitBudget = max(maxElements * 5, 400)

        for root in rootsToWalk {
            walkAXTree(
                element: root,
                depth: 0,
                maxDepth: maxDepth,
                maxElements: maxElements,
                interactiveOnly: interactiveOnly,
                region: region,
                visitedCount: &visitedCount,
                visitBudget: visitBudget,
                collected: &collectedElements,
                refMap: &refMap
            )
            if collectedElements.count >= maxElements { break }
        }

        let snapshotID = "ax-\(UUID().uuidString.lowercased().prefix(12))"
        let snapshot = AXInspectionSnapshot(
            snapshotID: snapshotID,
            appBundleID: bid,
            appPID: targetApp.processIdentifier,
            windowTitle: resolvedTitle,
            elements: collectedElements,
            createdAt: Date()
        )
        cacheSnapshot(snapshot, refs: refMap)
        return .success(snapshot)
    }

    func resolveElement(
        snapshotID: String?,
        elementID: String?,
        selector: GUIElementSelector?,
        fallbackBundleID: String?,
        preferredPID: pid_t?,
        sensitivePolicy: SupervisedGUISensitiveAppPolicy,
        allowedBundleIDs: Set<String>,
        allowUnlisted: Bool
    ) -> Result<ResolvedAXElement, NSError> {
        pruneExpiredSnapshots()

        if let elementID, let snapshotID {
            if let snap = snapshots[snapshotID],
               let item = snap.elements.first(where: { $0.elementID == elementID }),
               elementRefsBySnapshot[snapshotID]?[elementID] != nil {
                return .success(ResolvedAXElement(snapshot: snap, element: item))
            }
            return .failure(NSError(
                domain: "ShermanSt.Accessibility",
                code: 10,
                userInfo: [NSLocalizedDescriptionKey: "ELEMENT_NOT_FOUND: snapshot_id '\(snapshotID)' / element_id '\(elementID)' is missing or expired (TTL 60s). Call gui.inspect again."]
            ))
        }

        if let elementID {
            for id in snapshotOrder.reversed() {
                if let snap = snapshots[id],
                   let item = snap.elements.first(where: { $0.elementID == elementID }),
                   elementRefsBySnapshot[id]?[elementID] != nil {
                    return .success(ResolvedAXElement(snapshot: snap, element: item))
                }
            }
            return .failure(NSError(
                domain: "ShermanSt.Accessibility",
                code: 10,
                userInfo: [NSLocalizedDescriptionKey: "ELEMENT_NOT_FOUND: element_id '\(elementID)' was not found in recent snapshots. Call gui.inspect first."]
            ))
        }

        guard let selector else {
            return .failure(NSError(
                domain: "ShermanSt.Accessibility",
                code: 11,
                userInfo: [NSLocalizedDescriptionKey: "Either element_id or selector must be provided."]
            ))
        }

        let targetSnap: AXInspectionSnapshot
        if let snapshotID, let existing = snapshots[snapshotID] {
            targetSnap = existing
        } else {
            switch inspect(
                appBundleID: fallbackBundleID,
                windowTitle: nil,
                maxDepth: 6,
                maxElements: 180,
                interactiveOnly: false,
                region: nil,
                preferredPID: preferredPID,
                sensitivePolicy: sensitivePolicy,
                allowedBundleIDs: allowedBundleIDs,
                allowUnlisted: allowUnlisted
            ) {
            case let .success(fresh): targetSnap = fresh
            case let .failure(err): return .failure(err)
            }
        }

        let matches = targetSnap.elements.filter { el in
            Self.elementMatchesSelector(el, selector: selector)
        }
        let idx = selector.index ?? 0
        guard idx >= 0 && idx < matches.count,
              elementRefsBySnapshot[targetSnap.snapshotID]?[matches[idx].elementID] != nil else {
            return .failure(NSError(
                domain: "ShermanSt.Accessibility",
                code: 12,
                userInfo: [NSLocalizedDescriptionKey: "ELEMENT_NOT_FOUND: No UI element matched selector at index \(idx)."]
            ))
        }
        return .success(ResolvedAXElement(snapshot: targetSnap, element: matches[idx]))
    }

    static func matchesWaitQuery(snapshot: AXInspectionSnapshot, query: String) -> AXInspectedElement? {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return nil }
        return snapshot.elements.first { el in
            guard !el.redacted else { return false }
            let fields = [el.title, el.label, el.valuePreview, el.role]
            return fields.contains { ($0 ?? "").lowercased().contains(q) }
        }
    }

    func performAXPress(snapshotID: String, elementID: String) -> Bool {
        guard let ref = elementRefsBySnapshot[snapshotID]?[elementID] else { return false }
        return AXUIElementPerformAction(ref, kAXPressAction as CFString) == .success
    }

    func focusAndOptionallyClear(snapshotID: String, elementID: String, clearFirst: Bool) -> Bool {
        guard let ref = elementRefsBySnapshot[snapshotID]?[elementID] else { return false }
        let focused = (AXUIElementSetAttributeValue(ref, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success)
        if clearFirst && !SkyLightSPI.isSecureTextField(ref) {
            _ = AXUIElementSetAttributeValue(ref, kAXValueAttribute as CFString, "" as CFTypeRef)
        }
        return focused
    }

    // MARK: - Private Tree Traversal & Caching

    private func walkAXTree(
        element: AXUIElement,
        depth: Int,
        maxDepth: Int,
        maxElements: Int,
        interactiveOnly: Bool,
        region: ScreenRegion?,
        visitedCount: inout Int,
        visitBudget: Int,
        collected: inout [AXInspectedElement],
        refMap: inout [String: AXUIElement]
    ) {
        guard depth <= maxDepth,
              collected.count < maxElements,
              visitedCount < visitBudget else { return }
        visitedCount += 1

        let role = Self.copyStringAttribute(element, attribute: kAXRoleAttribute as CFString) ?? "AXUnknown"
        let subrole = Self.copyStringAttribute(element, attribute: kAXSubroleAttribute as CFString)
        let isSecure = SkyLightSPI.isSecureTextField(element) || subrole == (kAXSecureTextFieldSubrole as String)
        let title = isSecure ? nil : Self.copyStringAttribute(element, attribute: kAXTitleAttribute as CFString)
        let label = isSecure ? nil : (
            Self.copyStringAttribute(element, attribute: kAXDescriptionAttribute as CFString)
                ?? Self.copyStringAttribute(element, attribute: "AXHelp" as CFString)
        )
        let valuePreview: String?
        if isSecure {
            valuePreview = nil
        } else if let rawVal = Self.copyStringAttribute(element, attribute: kAXValueAttribute as CFString), !rawVal.isEmpty {
            valuePreview = rawVal.count > 120 ? String(rawVal.prefix(120)) : rawVal
        } else {
            valuePreview = nil
        }

        let bounds = Self.readAXFrame(element)
        if let region, let bounds, !bounds.intersects(region.cgRect) {
            return
        }

        var enabledBool = true
        var enabledRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXEnabledAttribute as CFString, &enabledRef) == .success,
           let flag = enabledRef as? Bool {
            enabledBool = flag
        }

        var focusedBool = false
        var focusedRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXFocusedAttribute as CFString, &focusedRef) == .success,
           let flag = focusedRef as? Bool {
            focusedBool = flag
        }

        var valueSettable = DarwinBoolean(false)
        _ = AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &valueSettable)
        let editable = valueSettable.boolValue || Self.editableRoles.contains(role)

        var actionsArrayRef: CFArray?
        _ = AXUIElementCopyActionNames(element, &actionsArrayRef)
        let actions = (actionsArrayRef as? [String]) ?? []

        let isInteractive = editable || !actions.isEmpty || Self.interactiveRoles.contains(role) || isSecure
        if (!interactiveOnly || isInteractive) && (bounds == nil || (bounds!.width >= 1 && bounds!.height >= 1)) {
            let elemID = String(format: "el-%04d", collected.count + 1)
            let summary = AXInspectedElement(
                elementID: elemID,
                role: role,
                subrole: subrole,
                title: title,
                label: label,
                valuePreview: valuePreview,
                bounds: bounds,
                enabled: enabledBool,
                focused: focusedBool,
                editable: editable,
                isSecure: isSecure,
                redacted: isSecure,
                actions: actions
            )
            collected.append(summary)
            refMap[elemID] = element
        }

        guard depth < maxDepth, collected.count < maxElements else { return }
        var childrenRef: CFTypeRef?
        let childStatus = AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenRef)
        if childStatus == .success, let children = childrenRef as? [AXUIElement] {
            for child in children {
                walkAXTree(
                    element: child,
                    depth: depth + 1,
                    maxDepth: maxDepth,
                    maxElements: maxElements,
                    interactiveOnly: interactiveOnly,
                    region: region,
                    visitedCount: &visitedCount,
                    visitBudget: visitBudget,
                    collected: &collected,
                    refMap: &refMap
                )
                if collected.count >= maxElements || visitedCount >= visitBudget {
                    break
                }
            }
        }
    }

    private func cacheSnapshot(_ snapshot: AXInspectionSnapshot, refs: [String: AXUIElement]) {
        snapshots[snapshot.snapshotID] = snapshot
        elementRefsBySnapshot[snapshot.snapshotID] = refs
        snapshotOrder.removeAll { $0 == snapshot.snapshotID }
        snapshotOrder.append(snapshot.snapshotID)
        while snapshotOrder.count > Self.maximumCachedSnapshots {
            let oldest = snapshotOrder.removeFirst()
            snapshots.removeValue(forKey: oldest)
            elementRefsBySnapshot.removeValue(forKey: oldest)
        }
    }

    private func pruneExpiredSnapshots() {
        let cutoff = Date().addingTimeInterval(-Self.snapshotTTLSeconds)
        let expiredIDs = snapshots.values.filter { $0.createdAt < cutoff }.map(\.snapshotID)
        for id in expiredIDs {
            snapshots.removeValue(forKey: id)
            elementRefsBySnapshot.removeValue(forKey: id)
            snapshotOrder.removeAll { $0 == id }
        }
    }

    private static func elementMatchesSelector(_ el: AXInspectedElement, selector: GUIElementSelector) -> Bool {
        if el.redacted && (selector.titleContains != nil || selector.labelContains != nil) {
            return false
        }
        if let role = selector.role?.trimmingCharacters(in: .whitespacesAndNewlines), !role.isEmpty {
            if el.role.caseInsensitiveCompare(role) != .orderedSame {
                return false
            }
        }
        if let titleNeedle = selector.titleContains?.trimmingCharacters(in: .whitespacesAndNewlines), !titleNeedle.isEmpty {
            guard let title = el.title, title.lowercased().contains(titleNeedle.lowercased()) else {
                return false
            }
        }
        if let labelNeedle = selector.labelContains?.trimmingCharacters(in: .whitespacesAndNewlines), !labelNeedle.isEmpty {
            let combined = [el.label, el.title].compactMap { $0 }.joined(separator: " ")
            guard combined.lowercased().contains(labelNeedle.lowercased()) else {
                return false
            }
        }
        return true
    }

    private static let editableRoles: Set<String> = [
        "AXTextField", "AXTextArea", "AXComboBox", "AXSearchField", "AXSecureTextField"
    ]

    private static let interactiveRoles: Set<String> = [
        "AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton",
        "AXTab", "AXLink", "AXSlider", "AXIncrementor", "AXTextField", "AXTextArea",
        "AXComboBox", "AXSearchField", "AXSecureTextField", "AXDisclosureTriangle",
        "AXMenuItem", "AXSwitch", "AXToolbar"
    ]

    private static func copyStringAttribute(_ element: AXUIElement, attribute: CFString) -> String? {
        var valueRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &valueRef) == .success,
              let str = valueRef as? String else {
            return nil
        }
        return str
    }

    private static func copyElementAttribute(_ element: AXUIElement, attribute: CFString) -> AXUIElement? {
        var valueRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &valueRef) == .success,
              let raw = valueRef else {
            return nil
        }
        return unsafeDowncast(raw, to: AXUIElement.self)
    }

    private static func readAXFrame(_ element: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let rawPos = posRef, let rawSize = sizeRef,
              CFGetTypeID(rawPos) == AXValueGetTypeID(),
              CFGetTypeID(rawSize) == AXValueGetTypeID() else {
            return nil
        }
        var pt = CGPoint.zero
        var sz = CGSize.zero
        let posAX = unsafeDowncast(rawPos, to: AXValue.self)
        let sizeAX = unsafeDowncast(rawSize, to: AXValue.self)
        guard AXValueGetValue(posAX, .cgPoint, &pt),
              AXValueGetValue(sizeAX, .cgSize, &sz) else {
            return nil
        }
        return CGRect(origin: pt, size: sz)
    }
}
