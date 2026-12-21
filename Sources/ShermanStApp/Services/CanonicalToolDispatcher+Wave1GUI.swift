import AppKit
import CoreGraphics
import Foundation
import ShermanStCore

extension CanonicalToolDispatcher {

    // MARK: - Phase 1 & 2 Helper Utilities

    func doubleArgument(_ value: Any?, min: Double, max: Double) -> Double? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite,
              number.doubleValue >= min,
              number.doubleValue <= max else { return nil }
        return number.doubleValue
    }

    func parseScreenRegion(_ value: Any?) -> ScreenRegion? {
        guard let dict = value as? [String: Any],
              Set(dict.keys) == Set(["x", "y", "width", "height"]),
              let x = coordinateArgument(dict["x"]),
              let y = coordinateArgument(dict["y"]),
              let width = doubleArgument(dict["width"], min: 1, max: 16_384),
              let height = doubleArgument(dict["height"], min: 1, max: 16_384) else {
            return nil
        }
        let region = ScreenRegion(x: x, y: y, width: width, height: height)
        return region.isValid ? region : nil
    }

    func parseElementSelector(_ value: Any?) -> GUIElementSelector? {
        guard let dict = value as? [String: Any],
              Set(dict.keys).isSubset(of: Set(["role", "title_contains", "label_contains", "index"])) else {
            return nil
        }
        let role: String? = (dict["role"] as? String).flatMap { s in
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return (!t.isEmpty && t.count <= 64 && !s.contains("\0")) ? t : nil
        }
        if dict["role"] != nil && role == nil { return nil }

        let titleContains: String? = (dict["title_contains"] as? String).flatMap { s in
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return (!t.isEmpty && t.count <= 256 && !s.contains("\0")) ? t : nil
        }
        if dict["title_contains"] != nil && titleContains == nil { return nil }

        let labelContains: String? = (dict["label_contains"] as? String).flatMap { s in
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return (!t.isEmpty && t.count <= 256 && !s.contains("\0")) ? t : nil
        }
        if dict["label_contains"] != nil && labelContains == nil { return nil }

        let index: Int?
        if let rawIdx = dict["index"] {
            guard let parsed = integerArgument(rawIdx, min: 0, max: 500) else { return nil }
            index = parsed
        } else {
            index = nil
        }
        let sel = GUIElementSelector(role: role, titleContains: titleContains, labelContains: labelContains, index: index)
        return sel.hasCriteria ? sel : nil
    }

    func recordCapturedFrameMetadata(
        displayID: UInt32,
        logicalBounds: CGRect,
        imageWidth: Int,
        imageHeight: Int,
        regionRect: CGRect?,
        displayGeneration: UInt64
    ) -> String {
        let captureID = "cap-\(UUID().uuidString.lowercased().prefix(10))"
        let scopeID = ScopedDispatchContext.current?.scopeID ?? .defaultScope
        captureMetadataBuffer.record(
            ScreenCaptureRecord(
                captureID: captureID,
                displayID: displayID,
                logicalBounds: logicalBounds,
                imageWidth: imageWidth,
                imageHeight: imageHeight,
                regionRect: regionRect,
                displayGeneration: displayGeneration
            ),
            for: scopeID
        )
        return captureID
    }

    func resolveCoordinatesWithCapture(
        rawX: Double,
        rawY: Double,
        coordinateSpace: String,
        captureID: String?
    ) -> CoordinateResolutionResult {
        let scopeID = ScopedDispatchContext.current?.scopeID ?? .defaultScope
        let fallbackDim = authority.displayStateSnapshot().dimensions
        let fbW = Double(lastScreenCaptureDimensions?.logicalWidth ?? fallbackDim?.width ?? 1920)
        let fbH = Double(lastScreenCaptureDimensions?.logicalHeight ?? fallbackDim?.height ?? 1080)
        return captureMetadataBuffer.resolveCoordinates(
            rawX: rawX,
            rawY: rawY,
            coordinateSpace: coordinateSpace,
            captureID: captureID,
            scopeID: scopeID,
            fallbackLogicalWidth: fbW,
            fallbackLogicalHeight: fbH,
            fallbackDisplayGeneration: lastScreenCaptureDimensions?.displayGeneration
        )
    }

    func buildGUIActionFeedback(
        targetPID: pid_t?,
        windowActivated: Bool,
        beforePatch: CGImage?,
        afterPatch: CGImage?,
        isTyping: Bool
    ) async -> GUIActionFeedback {
        let sensitivePolicy = await MainActor.run { currentScopeSensitivePolicy() }
        let focused = await MainActor.run {
            AccessibilityInspectionService.queryFocusedElementInfo(
                for: targetPID,
                sensitivePolicy: sensitivePolicy
            )
        }
        let delta = DarwinScreenAndGUIDriver.computePixelDeltaRatio(before: beforePatch, after: afterPatch)
        let hint: String = {
            if isTyping {
                return (focused?.isTextInput ?? false) ? "text_entered" : "typed_without_text_focus"
            }
            if windowActivated && (delta ?? 0.0) < 0.02 {
                return "window_activated_only"
            }
            if let delta {
                return delta >= 0.005 ? "changed" : "no_visual_change"
            }
            return windowActivated ? "window_activated_only" : "changed"
        }()
        return GUIActionFeedback(
            focusedElement: focused,
            windowActivated: windowActivated,
            pixelDeltaRatio: delta,
            effectHint: hint
        )
    }

    @MainActor
    func currentScopeSensitivePolicy() -> SupervisedGUISensitiveAppPolicy {
        if let profile = ScopedDispatchContext.current?.profile {
            return SupervisedGUISensitiveAppPolicy(denylistedBundleIdentifiers: profile.sensitiveAppIdentifiers)
        }
        return guiPolicyStore.currentSensitivePolicy()
    }

    @MainActor
    func currentScopeAllowlistSet() -> (allowed: Set<String>, allowUnlisted: Bool) {
        if let profile = ScopedDispatchContext.current?.profile {
            let ids = Set(profile.appRules.filter(\.allowed).map { $0.identifier.lowercased() })
            return (ids, profile.allowUnlistedAppLaunch)
        }
        return (Set(appAllowlistStore.allowedBundleIdentifiers().map { $0.lowercased() }), false)
    }

    private func unsupportedOnRemoteTargetResponse(operation: String, routing: AgentVMRoutingDecision) async -> ToolDispatchResponse {
        let modeName = (routing == .dispatchToGuestVM) ? "Agent VM" : "Remote SSH"
        let msg = "UNSUPPORTED_ON_TARGET: '\(operation)' requires macOS native Accessibility / Vision / Window services which are not yet supported on \(modeName). Use screen.capture + gui.click/gui.type or terminal.run on this target."
        await record(transport: .localUI, operation: operation, target: modeName, outcome: .blocked, detail: msg)
        return .error(msg)
    }

    private func currentExecutionTargetString(_ routing: AgentVMRoutingDecision, hasBound: Bool) -> String {
        switch routing {
        case .dispatchToVirtualDisplay: return "virtual_display"
        case .dispatchToGuestVM: return "agent_vm"
        case .dispatchToRemoteSSH: return "remote_ssh"
        default: return hasBound ? "local_background_app" : "host_mac"
        }
    }

    private func preferredTargetPID(targetIsVirtualDisplay: Bool) async -> pid_t? {
        await MainActor.run {
            if targetIsVirtualDisplay {
                return virtualDisplayManager?.frontmostWindowOnVirtualDisplay()?.pid
            }
            if let bound = BackgroundAppSessionManager.shared.boundApp {
                return bound.pid
            }
            return NSWorkspace.shared.frontmostApplication?.processIdentifier
        }
    }

    // MARK: - Phase 2: gui.inspect, gui.click_element, gui.type_element

    func handleGUIInspect(
        operationID: String,
        arguments: [String: Any],
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        guard Set(arguments.keys).isSubset(of: Set(["app_bundle_id", "window_title", "max_depth", "max_elements", "interactive_only", "region"])) else {
            return .error("Invalid gui.inspect arguments.")
        }
        let appBundleID = arguments["app_bundle_id"].flatMap { boundedString($0, max: 255) }
        if arguments["app_bundle_id"] != nil && appBundleID == nil {
            return .error("Invalid app_bundle_id for gui.inspect.")
        }
        let windowTitle = arguments["window_title"].flatMap { boundedString($0, max: 256) }
        let maxDepth = arguments["max_depth"].flatMap { integerArgument($0, min: 1, max: 10) } ?? 5
        if arguments["max_depth"] != nil && arguments["max_depth"].flatMap({ integerArgument($0, min: 1, max: 10) }) == nil {
            return .error("Invalid max_depth for gui.inspect (1...10).")
        }
        let maxElements = arguments["max_elements"].flatMap { integerArgument($0, min: 1, max: 300) } ?? 120
        if arguments["max_elements"] != nil && arguments["max_elements"].flatMap({ integerArgument($0, min: 1, max: 300) }) == nil {
            return .error("Invalid max_elements for gui.inspect (1...300).")
        }
        let interactiveOnly = arguments["interactive_only"].flatMap { booleanArgument($0) } ?? true
        if arguments["interactive_only"] != nil && arguments["interactive_only"].flatMap({ booleanArgument($0) }) == nil {
            return .error("Invalid interactive_only flag for gui.inspect.")
        }
        let region: ScreenRegion?
        if let rawRegion = arguments["region"] {
            guard let parsed = parseScreenRegion(rawRegion) else {
                return .error("Invalid region for gui.inspect.")
            }
            region = parsed
        } else {
            region = nil
        }

        let routing = await evaluateRouting(for: .guiInspect)
        if case let .failClosed(reason) = routing {
            return .error(reason)
        }
        if routing == .dispatchToGuestVM || routing == .dispatchToRemoteSSH {
            if let denial = await authorizeGUIAction(
                operationID: operationID,
                operationName: "gui.inspect",
                actionSummary: "gui.inspect (\(appBundleID ?? "active app"))",
                point: nil,
                checkAntiSelfApproval: false,
                destructiveReason: nil,
                isVirtualDisplay: false,
                transport: transport
            ) {
                return .error(denial)
            }
            return await dispatchForwardedGuestJSON(
                operation: "gui.inspect",
                operationID: operationID,
                arguments: arguments,
                isRemoteSSH: (routing == .dispatchToRemoteSSH),
                targetLabel: appBundleID ?? "active",
                transport: transport
            )
        }
        let isVirtual = (routing == .dispatchToVirtualDisplay)

        if let denial = await authorizeGUIAction(
            operationID: operationID,
            operationName: "gui.inspect",
            actionSummary: "gui.inspect (\(appBundleID ?? "active app"))",
            point: nil,
            checkAntiSelfApproval: true,
            destructiveReason: nil,
            isVirtualDisplay: isVirtual,
            transport: transport
        ) {
            return .error(denial)
        }

        let (vBoundsOpt, vDisplayIDOpt): (CGRect?, CGDirectDisplayID?) = await MainActor.run {
            guard isVirtual, let vdm = virtualDisplayManager, vdm.isReady else { return (nil, nil) }
            return (vdm.virtualBounds, vdm.virtualDisplayID)
        }
        let effectiveAXRegion: ScreenRegion? = {
            guard let region else { return nil }
            if let vb = vBoundsOpt {
                return ScreenRegion(
                    x: region.x + Double(vb.origin.x),
                    y: region.y + Double(vb.origin.y),
                    width: region.width,
                    height: region.height
                )
            }
            return region
        }()

        let preferredPID = await preferredTargetPID(targetIsVirtualDisplay: isVirtual)
        let result = await MainActor.run { () -> Result<AXInspectionSnapshot, NSError> in
            let sensitivePolicy = currentScopeSensitivePolicy()
            let (allowedSet, allowUnlisted) = currentScopeAllowlistSet()
            return AccessibilityInspectionService.shared.inspect(
                appBundleID: appBundleID,
                windowTitle: windowTitle,
                maxDepth: maxDepth,
                maxElements: maxElements,
                interactiveOnly: interactiveOnly,
                region: effectiveAXRegion,
                preferredPID: preferredPID,
                sensitivePolicy: sensitivePolicy,
                allowedBundleIDs: allowedSet,
                allowUnlisted: allowUnlisted
            )
        }

        switch result {
        case let .failure(error):
            await record(transport: transport, operation: "gui.inspect", target: appBundleID ?? "active", outcome: .blocked, detail: error.localizedDescription)
            return .error(error.localizedDescription)
        case let .success(snap):
            let serializedElements: [[String: Any]] = snap.elements.map { el in
                var dict = el.asJSONDictionary()
                if let vb = vBoundsOpt, let b = el.bounds {
                    let rel = VirtualDisplayManager.normalizeRectToVirtualBounds(b, virtualBounds: vb)
                    dict["bounds"] = [
                        "x": Double(rel.origin.x),
                        "y": Double(rel.origin.y),
                        "width": Double(rel.width),
                        "height": Double(rel.height)
                    ]
                }
                return dict
            }
            var payload: [String: Any] = [
                "status": "ok",
                "snapshot_id": snap.snapshotID,
                "app_bundle_id": snap.appBundleID,
                "element_count": serializedElements.count,
                "elements": serializedElements
            ]
            if let vDisplayIDOpt {
                payload["display_id"] = Int(vDisplayIDOpt)
                payload["coordinate_space"] = "virtual_display"
            }
            if let title = snap.windowTitle { payload["window_title"] = title }
            let jsonData = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .prettyPrinted])) ?? Data()
            await record(transport: transport, operation: "gui.inspect", target: snap.appBundleID, outcome: .succeeded, detail: "Inspected \(snap.elements.count) AX element(s) (\(snap.snapshotID)).")
            return .ok(String(data: jsonData, encoding: .utf8) ?? "{}")
        }
    }

    func handleGUIClickElement(
        operationID: String,
        stepID: UUID? = nil,
        arguments: [String: Any],
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        guard Set(arguments.keys).isSubset(of: Set(["element_id", "snapshot_id", "selector", "button", "fallback_to_center_click"])) else {
            return .error("Invalid gui.click_element arguments.")
        }
        let elementID = arguments["element_id"].flatMap { boundedString($0, max: 64) }
        let snapshotID = arguments["snapshot_id"].flatMap { boundedString($0, max: 64) }
        let selector: GUIElementSelector?
        if let rawSel = arguments["selector"] {
            guard let parsed = parseElementSelector(rawSel) else {
                return .error("Invalid selector for gui.click_element.")
            }
            selector = parsed
        } else {
            selector = nil
        }
        guard elementID != nil || selector != nil else {
            return .error("gui.click_element requires element_id or selector.")
        }
        let button: String
        if let rawBtn = arguments["button"] {
            guard let v = rawBtn as? String, ["left", "right", "double"].contains(v) else {
                return .error("Invalid button for gui.click_element.")
            }
            button = v
        } else {
            button = "left"
        }
        let fallbackToCenter = arguments["fallback_to_center_click"].flatMap { booleanArgument($0) } ?? true

        let routing = await evaluateRouting(for: .guiClickElement)
        if case let .failClosed(reason) = routing { return .error(reason) }
        if routing == .dispatchToGuestVM || routing == .dispatchToRemoteSSH {
            let isRemote = (routing == .dispatchToRemoteSSH)
            if let denial = await authorizeGUIAction(
                operationID: operationID,
                operationName: "gui.click_element",
                actionSummary: "gui.click_element (\(elementID ?? selector?.titleContains ?? "selector"))",
                point: nil,
                checkAntiSelfApproval: false,
                destructiveReason: nil,
                isVirtualDisplay: false,
                transport: transport
            ) {
                return .error(denial)
            }
            return await dispatchForwardedGuestJSON(
                operation: "gui.click_element",
                operationID: operationID,
                arguments: arguments,
                isRemoteSSH: isRemote,
                targetLabel: elementID ?? "selector",
                transport: transport
            )
        }
        let isVirtual = (routing == .dispatchToVirtualDisplay)

        if let denial = await authorizeGUIAction(
            operationID: operationID,
            operationName: "gui.click_element",
            actionSummary: "gui.click_element (\(elementID ?? selector?.titleContains ?? "selector"))",
            point: nil,
            checkAntiSelfApproval: true,
            destructiveReason: nil,
            isVirtualDisplay: isVirtual,
            transport: transport
        ) {
            return .error(denial)
        }

        let preferredPID = await preferredTargetPID(targetIsVirtualDisplay: isVirtual)
        let resolved = await MainActor.run { () -> Result<ResolvedAXElement, NSError> in
            let sensitivePolicy = currentScopeSensitivePolicy()
            let (allowedSet, allowUnlisted) = currentScopeAllowlistSet()
            return AccessibilityInspectionService.shared.resolveElement(
                snapshotID: snapshotID,
                elementID: elementID,
                selector: selector,
                fallbackBundleID: nil,
                preferredPID: preferredPID,
                sensitivePolicy: sensitivePolicy,
                allowedBundleIDs: allowedSet,
                allowUnlisted: allowUnlisted
            )
        }

        let snap: AXInspectionSnapshot
        let elem: AXInspectedElement
        switch resolved {
        case let .failure(err):
            await record(transport: transport, operation: "gui.click_element", target: elementID ?? "selector", outcome: .failed, detail: err.localizedDescription)
            return .error(err.localizedDescription)
        case let .success(found):
            snap = found.snapshot
            elem = found.element
        }

        var methodUsed = "ax_press"
        var actionPoint = elem.bounds.map { CGPoint(x: $0.midX, y: $0.midY) } ?? .zero
        var didDeliver = false

        if button == "left" && elem.actions.contains("AXPress") {
            let sid = snap.snapshotID
            let eid = elem.elementID
            didDeliver = await MainActor.run {
                AccessibilityInspectionService.shared.performAXPress(snapshotID: sid, elementID: eid)
            }
        }

        if !didDeliver {
            guard fallbackToCenter, let bounds = elem.bounds, bounds.width > 0, bounds.height > 0 else {
                return .error("ELEMENT_ACTION_FAILED: AXPress unavailable or failed for '\(elem.elementID)' and center-click fallback disabled or missing bounds.")
            }
            methodUsed = "center_click"
            actionPoint = CGPoint(x: bounds.midX, y: bounds.midY)
            if isVirtual {
                if let vBounds = await MainActor.run(body: { virtualDisplayManager?.virtualBounds }),
                   vBounds.contains(actionPoint) {
                    let localX = Double(actionPoint.x - vBounds.minX)
                    let localY = Double(actionPoint.y - vBounds.minY)
                    if let fail = await MainActor.run(body: {
                        virtualDisplayManager?.performClickWithCursorSnapBack(localX: localX, localY: localY, button: button, modifiers: [])
                    }) {
                        return .error(fail)
                    }
                    didDeliver = true
                }
            } else if let bound = await MainActor.run(body: { BackgroundAppSessionManager.shared.boundApp }), bound.pid == snap.appPID {
                let localX = Double(actionPoint.x - bound.windowFrame.origin.x)
                let localY = Double(actionPoint.y - bound.windowFrame.origin.y)
                if let fail = await MainActor.run(body: {
                    BackgroundAppSessionManager.shared.performBoundClick(windowLocalX: localX, windowLocalY: localY, button: button, modifiers: [])
                }) {
                    return .error(fail)
                }
                didDeliver = true
            }
            if !didDeliver {
                if let fail = DarwinScreenAndGUIDriver.performClick(x: Double(actionPoint.x), y: Double(actionPoint.y), button: button, modifiers: []) {
                    return .error(fail)
                }
                didDeliver = true
            }
        }

        var extra: [String: Any] = [
            "element_id": elem.elementID,
            "snapshot_id": snap.snapshotID,
            "delivery": methodUsed,
            "button": button
        ]
        let feedback = await buildGUIActionFeedback(targetPID: snap.appPID, windowActivated: false, beforePatch: nil, afterPatch: nil, isTyping: false)
        feedback.mergeInto(&extra)
        let hasBound = await MainActor.run { BackgroundAppSessionManager.shared.boundApp != nil }
        let (targetSize, targetDisplayID, reportedPoint): (CGSize, CGDirectDisplayID, CGPoint) = await MainActor.run {
            if isVirtual, let vdm = virtualDisplayManager, vdm.isReady {
                let relPt = VirtualDisplayManager.normalizePointToVirtualBounds(actionPoint, virtualBounds: vdm.virtualBounds)
                return (vdm.virtualBounds.size, vdm.virtualDisplayID ?? CGMainDisplayID(), relPt)
            }
            return (NSScreen.main?.frame.size ?? CGSize(width: 1920, height: 1080), CGMainDisplayID(), actionPoint)
        }
        if isVirtual {
            extra["coordinate_space"] = "virtual_display"
        }
        await recordReticleAndFlightFrame(localPoint: reportedPoint, logicalSize: targetSize, sourceLabel: isVirtual ? "VIRTUAL DISPLAY" : "LOCAL MAC", actionLabel: "gui.click_element \(elem.elementID)", stepID: stepID, snapshotImage: nil)
        await record(transport: transport, operation: "gui.click_element", target: "\(snap.appBundleID) \(elem.elementID)", outcome: .succeeded, detail: "Activated '\(elem.elementID)' via \(methodUsed).")
        return .ok(structuredGUIActionJSON(
            action: "gui.click_element",
            x: Double(reportedPoint.x),
            y: Double(reportedPoint.y),
            extra: extra,
            executionTarget: currentExecutionTargetString(routing, hasBound: hasBound),
            displayID: Int(targetDisplayID),
            logicalWidth: Int(targetSize.width),
            logicalHeight: Int(targetSize.height),
            focusedApp: snap.appBundleID
        ))
    }

    func handleGUITypeElement(
        operationID: String,
        arguments: [String: Any],
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        guard Set(arguments.keys).isSubset(of: Set(["element_id", "snapshot_id", "selector", "text", "clear_first", "press_enter"])),
              let text = boundedString(arguments["text"], max: CanonicalMCPRequestAdmission.maximumGUITypeLength) else {
            return .error("Invalid gui.type_element arguments: non-empty text (max 65,536 chars) required.")
        }
        let elementID = arguments["element_id"].flatMap { boundedString($0, max: 64) }
        let snapshotID = arguments["snapshot_id"].flatMap { boundedString($0, max: 64) }
        let selector: GUIElementSelector?
        if let rawSel = arguments["selector"] {
            guard let parsed = parseElementSelector(rawSel) else { return .error("Invalid selector for gui.type_element.") }
            selector = parsed
        } else {
            selector = nil
        }
        guard elementID != nil || selector != nil else {
            return .error("gui.type_element requires element_id or selector.")
        }
        let clearFirst = arguments["clear_first"].flatMap { booleanArgument($0) } ?? false
        let pressEnter = arguments["press_enter"].flatMap { booleanArgument($0) } ?? false

        let routing = await evaluateRouting(for: .guiTypeElement)
        if case let .failClosed(reason) = routing { return .error(reason) }
        if routing == .dispatchToGuestVM || routing == .dispatchToRemoteSSH {
            let isRemote = (routing == .dispatchToRemoteSSH)
            if let denial = await authorizeGUIAction(
                operationID: operationID,
                operationName: "gui.type_element",
                actionSummary: "gui.type_element (\(text.count) chars)",
                point: nil,
                checkAntiSelfApproval: false,
                destructiveReason: nil,
                isVirtualDisplay: false,
                transport: transport
            ) {
                return .error(denial)
            }
            return await dispatchForwardedGuestJSON(
                operation: "gui.type_element",
                operationID: operationID,
                arguments: arguments,
                isRemoteSSH: isRemote,
                targetLabel: elementID ?? "selector",
                transport: transport
            )
        }
        let isVirtual = (routing == .dispatchToVirtualDisplay)

        if let denial = await authorizeGUIAction(
            operationID: operationID,
            operationName: "gui.type_element",
            actionSummary: "gui.type_element (\(text.count) chars)",
            point: nil,
            checkAntiSelfApproval: true,
            destructiveReason: nil,
            isVirtualDisplay: isVirtual,
            transport: transport
        ) {
            return .error(denial)
        }

        let preferredPID = await preferredTargetPID(targetIsVirtualDisplay: isVirtual)
        let resolved = await MainActor.run { () -> Result<ResolvedAXElement, NSError> in
            let sensitivePolicy = currentScopeSensitivePolicy()
            let (allowedSet, allowUnlisted) = currentScopeAllowlistSet()
            return AccessibilityInspectionService.shared.resolveElement(
                snapshotID: snapshotID,
                elementID: elementID,
                selector: selector,
                fallbackBundleID: nil,
                preferredPID: preferredPID,
                sensitivePolicy: sensitivePolicy,
                allowedBundleIDs: allowedSet,
                allowUnlisted: allowUnlisted
            )
        }
        let snap: AXInspectionSnapshot
        let elem: AXInspectedElement
        switch resolved {
        case let .failure(err):
            await record(transport: transport, operation: "gui.type_element", target: elementID ?? "selector", outcome: .failed, detail: err.localizedDescription)
            return .error(err.localizedDescription)
        case let .success(found):
            snap = found.snapshot
            elem = found.element
        }

        let sid = snap.snapshotID
        let eid = elem.elementID
        let focusedViaAX = await MainActor.run {
            AccessibilityInspectionService.shared.focusAndOptionallyClear(snapshotID: sid, elementID: eid, clearFirst: clearFirst)
        }
        if !focusedViaAX, let bounds = elem.bounds, bounds.width > 0, bounds.height > 0 {
            if isVirtual {
                if let vBounds = await MainActor.run(body: { virtualDisplayManager?.virtualBounds }),
                   vBounds.contains(CGPoint(x: bounds.midX, y: bounds.midY)) {
                    let lx = Double(bounds.midX - vBounds.minX)
                    let ly = Double(bounds.midY - vBounds.minY)
                    _ = await MainActor.run {
                        virtualDisplayManager?.performClickWithCursorSnapBack(localX: lx, localY: ly, button: "left", modifiers: [])
                    }
                }
            } else {
                _ = DarwinScreenAndGUIDriver.performClick(x: Double(bounds.midX), y: Double(bounds.midY), button: "left", modifiers: [])
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }

        if let boundTarget = await MainActor.run(body: { BackgroundAppSessionManager.shared.boundApp }), boundTarget.pid == snap.appPID {
            if let fail = await MainActor.run(body: { BackgroundAppSessionManager.shared.performBoundType(text: text, pressEnter: pressEnter) }) {
                return .error(fail)
            }
        } else if isVirtual {
            if let fail = await MainActor.run(body: { virtualDisplayManager?.performBackgroundTypeOnVirtualDisplay(text: text, pressEnter: pressEnter) }) {
                return .error(fail)
            }
        } else {
            if let fail = await MainActor.run(body: { DarwinScreenAndGUIDriver.performType(text: text, pressEnter: pressEnter) }) {
                return .error(fail)
            }
        }

        var extra: [String: Any] = [
            "element_id": elem.elementID,
            "snapshot_id": snap.snapshotID,
            "typed_chars": text.count,
            "clear_first": clearFirst,
            "press_enter": pressEnter
        ]
        let feedback = await buildGUIActionFeedback(targetPID: snap.appPID, windowActivated: false, beforePatch: nil, afterPatch: nil, isTyping: true)
        feedback.mergeInto(&extra)
        let hasBound = await MainActor.run { BackgroundAppSessionManager.shared.boundApp != nil }
        let elemCenter = CGPoint(x: elem.bounds?.midX ?? 0, y: elem.bounds?.midY ?? 0)
        let (targetSize, targetDisplayID, reportedPoint): (CGSize, CGDirectDisplayID, CGPoint) = await MainActor.run {
            if isVirtual, let vdm = virtualDisplayManager, vdm.isReady {
                let rel = (elem.bounds != nil)
                    ? VirtualDisplayManager.normalizePointToVirtualBounds(elemCenter, virtualBounds: vdm.virtualBounds)
                    : .zero
                return (vdm.virtualBounds.size, vdm.virtualDisplayID ?? CGMainDisplayID(), rel)
            }
            return (NSScreen.main?.frame.size ?? CGSize(width: 1920, height: 1080), CGMainDisplayID(), elemCenter)
        }
        if isVirtual {
            extra["coordinate_space"] = "virtual_display"
        }
        // Never log typed text contents in LocalActivityLog.
        await record(transport: transport, operation: "gui.type_element", target: "\(snap.appBundleID) \(elem.elementID)", outcome: .succeeded, detail: "Entered \(text.count) character(s) into \(elem.elementID).")
        return .ok(structuredGUIActionJSON(
            action: "gui.type_element",
            x: Double(reportedPoint.x),
            y: Double(reportedPoint.y),
            extra: extra,
            executionTarget: currentExecutionTargetString(routing, hasBound: hasBound),
            displayID: Int(targetDisplayID),
            logicalWidth: Int(targetSize.width),
            logicalHeight: Int(targetSize.height),
            focusedApp: snap.appBundleID
        ))
    }

    // MARK: - Phase 2: screen.ocr & screen.wait_for

    func handleScreenOCR(
        operationID: String,
        arguments: [String: Any],
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        guard Set(arguments.keys).isSubset(of: Set(["display_id", "region", "recognition_level", "languages"])) else {
            return .error("Invalid screen.ocr arguments.")
        }
        let displayID: Int? = arguments["display_id"].flatMap { integerArgument($0, min: 0, max: Int(UInt32.max)) }
        let region: ScreenRegion? = arguments["region"].flatMap { parseScreenRegion($0) }
        if arguments["region"] != nil && region == nil {
            return .error("Invalid region for screen.ocr.")
        }
        let level: String = (arguments["recognition_level"] as? String) ?? "accurate"
        guard level == "fast" || level == "accurate" else {
            return .error("Invalid recognition_level for screen.ocr (expected 'fast' or 'accurate').")
        }
        let languages: [String]? = arguments["languages"] as? [String]

        let routing = await evaluateRouting(for: .screenOCR)
        if case let .failClosed(reason) = routing { return .error(reason) }
        if routing == .dispatchToGuestVM || routing == .dispatchToRemoteSSH {
            return await unsupportedOnRemoteTargetResponse(operation: "screen.ocr", routing: routing)
        }
        let isVirtual = (routing == .dispatchToVirtualDisplay)

        if let denial = await authorizeGUIAction(
            operationID: operationID,
            operationName: "screen.ocr",
            actionSummary: "screen.ocr (\(level))",
            point: nil,
            checkAntiSelfApproval: false,
            destructiveReason: nil,
            isVirtualDisplay: isVirtual,
            transport: transport
        ) {
            return .error(denial)
        }

        let effectiveDisplayID: Int?
        if isVirtual {
            guard let vID = await MainActor.run(body: { virtualDisplayManager?.virtualDisplayID }) else {
                return .error("Virtual Display is not active.")
            }
            effectiveDisplayID = Int(vID)
        } else {
            effectiveDisplayID = displayID
        }

        let (sensitivePolicy, allowedIDs, redactNonAllowed) = await MainActor.run { () -> (SupervisedGUISensitiveAppPolicy, [String], Bool) in
            let sp = currentScopeSensitivePolicy()
            let (allowed, _) = currentScopeAllowlistSet()
            let redact = ScopedDispatchContext.current?.profile.redactNonAllowlistedAppsInScreenshots
                ?? guiPolicyStore.redactNonAllowlistedAppsInScreenshots
            return (sp, Array(allowed), redact)
        }

        let rawCapture = await DarwinScreenAndGUIDriver.captureRedactedCGImage(
            displayID: effectiveDisplayID,
            maxWidth: 1920,
            sensitivePolicy: sensitivePolicy,
            allowedBundleIdentifiers: allowedIDs,
            redactNonAllowlistedApps: redactNonAllowed,
            region: region
        )
        switch rawCapture {
        case let .failure(err):
            await record(transport: transport, operation: "screen.ocr", target: "Display", outcome: .failed, detail: err.localizedDescription)
            return .error(err.localizedDescription)
        case let .success(cap):
            let logicalRect = cap.regionRect ?? cap.logicalBounds
            let ocrRes = await VisionOCRService.recognizeText(
                in: cap.cgImage,
                logicalRect: logicalRect,
                recognitionLevel: level,
                languages: languages
            )
            switch ocrRes {
            case let .failure(err):
                return .error(err.localizedDescription)
            case let .success(blocks):
                let gen = authority.displayStateSnapshot().generation
                let capID = recordCapturedFrameMetadata(
                    displayID: cap.displayID,
                    logicalBounds: cap.logicalBounds,
                    imageWidth: cap.cgImage.width,
                    imageHeight: cap.cgImage.height,
                    regionRect: cap.regionRect,
                    displayGeneration: gen
                )
                let payload: [String: Any] = [
                    "status": "ok",
                    "capture_id": capID,
                    "display_id": Int(cap.displayID),
                    "recognition_level": level,
                    "block_count": blocks.count,
                    "text_blocks": blocks.map { $0.asJSONDictionary() }
                ]
                let data = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .prettyPrinted])) ?? Data()
                await record(transport: transport, operation: "screen.ocr", target: "Display \(cap.displayID)", outcome: .succeeded, detail: "Recognized \(blocks.count) text block(s) on-device via Vision.")
                return .ok(String(data: data, encoding: .utf8) ?? "{}")
            }
        }
    }

    func handleScreenWaitFor(
        operationID: String,
        arguments: [String: Any],
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        guard Set(arguments.keys).isSubset(of: Set(["condition", "query", "region", "timeout_seconds", "poll_interval_ms"])),
              let condition = arguments["condition"] as? String,
              ["text", "element", "pixel_change", "window_title"].contains(condition) else {
            return .error("Invalid screen.wait_for arguments.")
        }
        let query = arguments["query"].flatMap { boundedString($0, max: 512) }
        if condition != "pixel_change" && (query?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) {
            return .error("screen.wait_for requires non-empty query for condition '\(condition)'.")
        }
        let region: ScreenRegion? = arguments["region"].flatMap { parseScreenRegion($0) }
        if arguments["region"] != nil && region == nil {
            return .error("Invalid region for screen.wait_for.")
        }
        let timeoutSeconds = arguments["timeout_seconds"].flatMap { doubleArgument($0, min: 0.5, max: 30.0) } ?? 10.0
        let pollIntervalMs = arguments["poll_interval_ms"].flatMap { integerArgument($0, min: 200, max: 5_000) } ?? 400

        let routing = await evaluateRouting(for: .screenWaitFor)
        if case let .failClosed(reason) = routing { return .error(reason) }
        if (routing == .dispatchToGuestVM || routing == .dispatchToRemoteSSH) && condition != "pixel_change" {
            return await unsupportedOnRemoteTargetResponse(operation: "screen.wait_for(\(condition))", routing: routing)
        }
        let isVirtual = (routing == .dispatchToVirtualDisplay)

        if let denial = await authorizeGUIAction(
            operationID: operationID,
            operationName: "screen.wait_for",
            actionSummary: "screen.wait_for \(condition)",
            point: nil,
            checkAntiSelfApproval: false,
            destructiveReason: nil,
            isAgentVM: (routing == .dispatchToGuestVM),
            isRemoteSSH: (routing == .dispatchToRemoteSSH),
            isVirtualDisplay: isVirtual,
            transport: transport
        ) {
            return .error(denial)
        }

        let startAt = Date()
        let deadline = startAt.addingTimeInterval(timeoutSeconds)
        let activeScopeID = ScopedDispatchContext.current?.scopeID ?? .defaultScope
        var baselineRemoteBase64: String?
        var baselinePatch: CGImage?
        let targetDisplayID: Int? = isVirtual
            ? await MainActor.run { virtualDisplayManager?.virtualDisplayID.map { Int($0) } }
            : nil

        let (sensitivePolicy, allowedIDs, redactNonAllowed) = await MainActor.run { () -> (SupervisedGUISensitiveAppPolicy, [String], Bool) in
            let sp = currentScopeSensitivePolicy()
            let (allowed, _) = currentScopeAllowlistSet()
            let redact = ScopedDispatchContext.current?.profile.redactNonAllowlistedAppsInScreenshots
                ?? guiPolicyStore.redactNonAllowlistedAppsInScreenshots
            return (sp, Array(allowed), redact)
        }

        while Date() < deadline {
            if let snap = authority.guiSessionSnapshot(scopeID: activeScopeID), snap.isPaused {
                return .error("Supervised GUI session paused during screen.wait_for.")
            }

            switch condition {
            case "pixel_change":
                if routing == .dispatchToGuestVM || routing == .dispatchToRemoteSSH {
                    if let resp = try? await dispatchTargetRPC(
                        method: "screen.capture",
                        arguments: ["max_width": .int(640), "format": .string("jpeg")],
                        isRemoteSSH: (routing == .dispatchToRemoteSSH),
                        timeoutSeconds: 10
                    ), resp.ok, let b64 = resp.imageBase64 {
                        if let base = baselineRemoteBase64 {
                            if b64 != base {
                                let elapsedMs = Int(Date().timeIntervalSince(startAt) * 1000.0)
                                return waitForSuccessJSON(matched: true, elapsedMs: elapsedMs, detail: ["condition": "pixel_change"])
                            }
                        } else {
                            baselineRemoteBase64 = b64
                        }
                    }
                } else if case let .success(cap) = await DarwinScreenAndGUIDriver.captureRedactedCGImage(
                    displayID: targetDisplayID,
                    maxWidth: 640,
                    sensitivePolicy: sensitivePolicy,
                    allowedBundleIdentifiers: allowedIDs,
                    redactNonAllowlistedApps: redactNonAllowed,
                    region: region
                ) {
                    if let baselinePatch,
                       let delta = DarwinScreenAndGUIDriver.computePixelDeltaRatio(before: baselinePatch, after: cap.cgImage),
                       delta >= 0.01 {
                        let elapsedMs = Int(Date().timeIntervalSince(startAt) * 1000.0)
                        return waitForSuccessJSON(matched: true, elapsedMs: elapsedMs, detail: ["condition": "pixel_change", "pixel_delta_ratio": delta])
                    } else if baselinePatch == nil {
                        baselinePatch = cap.cgImage
                    }
                }

            case "text":
                if let q = query,
                   case let .success(cap) = await DarwinScreenAndGUIDriver.captureRedactedCGImage(
                    displayID: targetDisplayID,
                    maxWidth: 1280,
                    sensitivePolicy: sensitivePolicy,
                    allowedBundleIdentifiers: allowedIDs,
                    redactNonAllowlistedApps: redactNonAllowed,
                    region: region
                   ),
                   case let .success(blocks) = await VisionOCRService.recognizeText(
                    in: cap.cgImage,
                    logicalRect: cap.regionRect ?? cap.logicalBounds,
                    recognitionLevel: "fast",
                    languages: nil
                   ),
                   let match = VisionOCRService.firstMatchingBlock(in: blocks, query: q) {
                    let elapsedMs = Int(Date().timeIntervalSince(startAt) * 1000.0)
                    return waitForSuccessJSON(matched: true, elapsedMs: elapsedMs, detail: match.asJSONDictionary())
                }

            case "element":
                if let q = query {
                    let preferredPID = await preferredTargetPID(targetIsVirtualDisplay: isVirtual)
                    let found: AXInspectedElement? = await MainActor.run {
                        let (allowedSet, allowUnlisted) = currentScopeAllowlistSet()
                        if case let .success(axSnap) = AccessibilityInspectionService.shared.inspect(
                            appBundleID: nil,
                            windowTitle: nil,
                            maxDepth: 5,
                            maxElements: 120,
                            interactiveOnly: false,
                            region: region,
                            preferredPID: preferredPID,
                            sensitivePolicy: sensitivePolicy,
                            allowedBundleIDs: allowedSet,
                            allowUnlisted: allowUnlisted
                        ) {
                            return AccessibilityInspectionService.matchesWaitQuery(snapshot: axSnap, query: q)
                        }
                        return nil
                    }
                    if let found {
                        let elapsedMs = Int(Date().timeIntervalSince(startAt) * 1000.0)
                        return waitForSuccessJSON(matched: true, elapsedMs: elapsedMs, detail: found.asJSONDictionary())
                    }
                }

            case "window_title":
                if let q = query {
                    let matchedWin: ManagedWindowDescriptor? = await MainActor.run {
                        WindowManagementService.matchesWindowTitleQuery(
                            query: q,
                            virtualDisplayID: virtualDisplayManager?.virtualDisplayID,
                            virtualDisplayBounds: virtualDisplayManager?.virtualBounds,
                            sensitivePolicy: sensitivePolicy
                        )
                    }
                    if let matchedWin {
                        let elapsedMs = Int(Date().timeIntervalSince(startAt) * 1000.0)
                        return waitForSuccessJSON(matched: true, elapsedMs: elapsedMs, detail: matchedWin.asJSONDictionary())
                    }
                }

            default:
                break
            }

            try? await Task.sleep(nanoseconds: UInt64(pollIntervalMs) * 1_000_000)
        }

        let elapsedMs = Int(Date().timeIntervalSince(startAt) * 1000.0)
        await record(transport: transport, operation: "screen.wait_for", target: condition, outcome: .succeeded, detail: "screen.wait_for(\(condition)) timed out after \(elapsedMs)ms (matched=false).")
        return waitForSuccessJSON(matched: false, elapsedMs: elapsedMs, detail: ["condition": condition])
    }

    private func waitForSuccessJSON(matched: Bool, elapsedMs: Int, detail: [String: Any]) -> ToolDispatchResponse {
        let payload: [String: Any] = [
            "status": "ok",
            "matched": matched,
            "elapsed_ms": elapsedMs,
            "match_detail": detail
        ]
        let data = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .prettyPrinted])) ?? Data()
        return .ok(String(data: data, encoding: .utf8) ?? "{}")
    }

    // MARK: - Phase 3: gui.move, gui.mouse_down, gui.mouse_up, gui.key_down, gui.key_up, gui.cursor

    func handleGUIMove(
        operationID: String,
        stepID: UUID? = nil,
        arguments: [String: Any],
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        guard Set(arguments.keys).isSubset(of: Set(["x", "y", "dwell_ms", "coordinate_space", "capture_id", "display_generation"])),
              let rawX = coordinateArgument(arguments["x"]),
              let rawY = coordinateArgument(arguments["y"]) else {
            return .error("Invalid gui.move arguments: finite x and y required.")
        }
        let coordinateSpace = (arguments["coordinate_space"] as? String) ?? "logical"
        guard ["logical", "image", "normalized_1000"].contains(coordinateSpace) else {
            return .error("Invalid coordinate_space for gui.move.")
        }
        let captureID = arguments["capture_id"].flatMap { boundedString($0, max: 64) }
        let dwellMs = arguments["dwell_ms"].flatMap { integerArgument($0, min: 0, max: 3_000) } ?? 0

        let x: Double
        let y: Double
        let pinnedGen: UInt64?
        let warning: String?
        switch resolveCoordinatesWithCapture(rawX: rawX, rawY: rawY, coordinateSpace: coordinateSpace, captureID: captureID) {
        case let .resolved(rx, ry, pGen, warn):
            x = rx; y = ry; pinnedGen = pGen; warning = warn
        case let .invalidCaptureID(err):
            return .error(err)
        }

        let suppliedGen = arguments["display_generation"].flatMap { integerArgument($0, min: 1, max: Int.max) }.map(UInt64.init)
        if case let .failClosed(_, _, _, reason) = authority.validateDisplayCoordinates(x: x, y: y, expectedDisplayGeneration: suppliedGen ?? pinnedGen) {
            return .error(reason)
        }

        let routing = await evaluateRouting(for: .guiMove)
        if case let .failClosed(reason) = routing { return .error(reason) }
        let targetIsAgentVM = (routing == .dispatchToGuestVM)
        let targetIsRemoteSSH = (routing == .dispatchToRemoteSSH)
        let targetIsVirtual = (routing == .dispatchToVirtualDisplay)

        let authPoint: CGPoint
        if targetIsVirtual {
            guard let mapped = await MainActor.run(body: { () -> CGPoint? in
                guard let vdm = virtualDisplayManager, vdm.isLocalPointWithinVirtualBounds(x: x, y: y) else { return nil }
                return vdm.globalQuartzPoint(localX: x, localY: y)
            }) else {
                return .error("\(RemoteTargetErrorCode.coordinatesOutOfBounds.rawValue): Coordinates outside virtual display bounds.")
            }
            authPoint = mapped
        } else {
            if !targetIsAgentVM && !targetIsRemoteSSH && !DarwinScreenAndGUIDriver.isPointWithinDisplayBounds(x: x, y: y) {
                return .error("\(RemoteTargetErrorCode.coordinatesOutOfBounds.rawValue): Coordinates outside active display bounds.")
            }
            authPoint = CGPoint(x: x, y: y)
        }

        if let denial = await authorizeGUIAction(
            operationID: operationID,
            operationName: "gui.move",
            actionSummary: "gui.move (\(Int(x)), \(Int(y)))",
            point: authPoint,
            checkAntiSelfApproval: true,
            destructiveReason: nil,
            isAgentVM: targetIsAgentVM,
            isRemoteSSH: targetIsRemoteSSH,
            isVirtualDisplay: targetIsVirtual,
            transport: transport
        ) {
            return .error(denial)
        }

        if targetIsRemoteSSH {
            let resp = await dispatchSimpleGUIActionToRemoteSSH(
                method: "gui.move",
                operation: "gui.move",
                targetSummary: "Remote SSH (\(Int(x)), \(Int(y)))",
                arguments: ["x": .double(x), "y": .double(y), "dwell_ms": .int(dwellMs)],
                successText: "Moved pointer to (\(Int(x)), \(Int(y))) on Remote SSH.",
                summary: "SSH gui.move (\(Int(x)), \(Int(y)))",
                transport: transport
            )
            return resp
        }
        if targetIsAgentVM {
            return await dispatchSimpleGUIActionToAgentVM(
                method: "gui.move",
                operation: "gui.move",
                targetSummary: "VM (\(Int(x)), \(Int(y)))",
                arguments: ["x": .double(x), "y": .double(y), "dwell_ms": .int(dwellMs)],
                successText: "Moved pointer to (\(Int(x)), \(Int(y))) inside Agent VM.",
                summary: "VM gui.move (\(Int(x)), \(Int(y)))",
                transport: transport
            )
        }

        var extra: [String: Any] = ["dwell_ms": dwellMs]
        if let warning { extra["coordinate_warning"] = warning }
        if targetIsVirtual {
            if let fail = await MainActor.run(body: { virtualDisplayManager?.performMoveWithCursorSnapBack(localX: x, localY: y, dwellMs: dwellMs) }) {
                return .error(fail)
            }
            let (vBounds, vID) = await MainActor.run {
                (virtualDisplayManager?.virtualBounds ?? CGRect(x: 0, y: 0, width: 1920, height: 1080), virtualDisplayManager?.virtualDisplayID ?? CGMainDisplayID())
            }
            await record(transport: transport, operation: "gui.move", target: "VirtualDisplay (\(Int(x)), \(Int(y)))", outcome: .succeeded, detail: "Hovered pointer on Virtual Display.")
            return .ok(structuredGUIActionJSON(action: "gui.move", x: x, y: y, extra: extra, executionTarget: "virtual_display", displayID: Int(vID), logicalWidth: Int(vBounds.width), logicalHeight: Int(vBounds.height), focusedApp: "virtual_display"))
        }

        if let boundTarget = await MainActor.run(body: { BackgroundAppSessionManager.shared.boundApp }) {
            if let fail = await MainActor.run(body: { BackgroundAppSessionManager.shared.performBoundMove(windowLocalX: x, windowLocalY: y, dwellMs: dwellMs) }) {
                return .error(fail)
            }
            let boundSize = await MainActor.run { BackgroundAppSessionManager.shared.liveBoundWindowSize }
            await record(transport: transport, operation: "gui.move", target: boundTarget.displayName, outcome: .succeeded, detail: "Moved background hover pointer in \(boundTarget.displayName).")
            return .ok(structuredGUIActionJSON(action: "gui.move", x: x, y: y, extra: extra, executionTarget: "local_background_app", displayID: Int(CGMainDisplayID()), logicalWidth: Int(boundSize.width), logicalHeight: Int(boundSize.height), focusedApp: boundTarget.displayName))
        }

        if let fail = DarwinScreenAndGUIDriver.performMove(x: x, y: y, dwellMs: dwellMs) {
            return .error(fail)
        }
        let (hostSize, hostDisplayID) = await MainActor.run {
            (NSScreen.main?.frame.size ?? CGSize(width: 1920, height: 1080), CGMainDisplayID())
        }
        let focused = await sanitizedFocusedAppLabel(at: authPoint, fallback: nil)
        await record(transport: transport, operation: "gui.move", target: "(\(Int(x)), \(Int(y)))", outcome: .succeeded, detail: "Moved pointer to (\(Int(x)), \(Int(y))).")
        return .ok(structuredGUIActionJSON(action: "gui.move", x: x, y: y, extra: extra, executionTarget: "host_mac", displayID: Int(hostDisplayID), logicalWidth: Int(hostSize.width), logicalHeight: Int(hostSize.height), focusedApp: focused))
    }

    func handleGUIMouseTransition(
        operationID: String,
        arguments: [String: Any],
        isDown: Bool,
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        let opName = isDown ? "gui.mouse_down" : "gui.mouse_up"
        let allowedKeys = isDown
            ? Set(["x", "y", "button", "modifiers", "max_hold_seconds", "coordinate_space", "capture_id", "display_generation"])
            : Set(["x", "y", "button", "modifiers", "coordinate_space", "capture_id", "display_generation"])
        guard Set(arguments.keys).isSubset(of: allowedKeys),
              let rawX = coordinateArgument(arguments["x"]),
              let rawY = coordinateArgument(arguments["y"]) else {
            return .error("Invalid \(opName) arguments.")
        }
        let coordinateSpace = (arguments["coordinate_space"] as? String) ?? "logical"
        let captureID = arguments["capture_id"].flatMap { boundedString($0, max: 64) }
        let button = (arguments["button"] as? String) ?? "left"
        guard ["left", "right", "middle"].contains(button) else {
            return .error("Invalid button for \(opName).")
        }
        let modifiers = (arguments["modifiers"] as? [String]) ?? []
        let maxHoldSeconds = isDown ? arguments["max_hold_seconds"].flatMap { doubleArgument($0, min: 0.1, max: 30.0) } : nil

        let x: Double
        let y: Double
        let pinnedGen: UInt64?
        switch resolveCoordinatesWithCapture(rawX: rawX, rawY: rawY, coordinateSpace: coordinateSpace, captureID: captureID) {
        case let .resolved(rx, ry, pGen, _): x = rx; y = ry; pinnedGen = pGen
        case let .invalidCaptureID(err): return .error(err)
        }
        let suppliedGen = arguments["display_generation"].flatMap { integerArgument($0, min: 1, max: Int.max) }.map(UInt64.init)
        if case let .failClosed(_, _, _, reason) = authority.validateDisplayCoordinates(x: x, y: y, expectedDisplayGeneration: suppliedGen ?? pinnedGen) {
            return .error(reason)
        }

        let routing = await evaluateRouting(for: isDown ? .guiMouseDown : .guiMouseUp)
        if case let .failClosed(reason) = routing { return .error(reason) }
        let targetIsAgentVM = (routing == .dispatchToGuestVM)
        let targetIsRemoteSSH = (routing == .dispatchToRemoteSSH)
        let targetIsVirtual = (routing == .dispatchToVirtualDisplay)

        let authPoint: CGPoint
        if targetIsVirtual {
            guard let mapped = await MainActor.run(body: { virtualDisplayManager?.globalQuartzPoint(localX: x, localY: y) }) else {
                return .error("\(RemoteTargetErrorCode.coordinatesOutOfBounds.rawValue): Coordinates outside virtual display bounds.")
            }
            authPoint = mapped
        } else {
            authPoint = CGPoint(x: x, y: y)
        }

        if let denial = await authorizeGUIAction(
            operationID: operationID,
            operationName: opName,
            actionSummary: "\(opName) \(button) (\(Int(x)), \(Int(y)))",
            point: authPoint,
            checkAntiSelfApproval: true,
            destructiveReason: nil,
            isAgentVM: targetIsAgentVM,
            isRemoteSSH: targetIsRemoteSSH,
            isVirtualDisplay: targetIsVirtual,
            transport: transport
        ) {
            return .error(denial)
        }

        let scopeID = ScopedDispatchContext.current?.scopeID ?? .defaultScope
        let mode = ScopedDispatchContext.current?.targetID.executionTargetMode ?? .hostMac
        let boundPID = await MainActor.run { BackgroundAppSessionManager.shared.boundApp?.pid }

        if targetIsRemoteSSH {
            return await dispatchSimpleGUIActionToRemoteSSH(
                method: opName,
                operation: opName,
                targetSummary: "Remote SSH (\(Int(x)), \(Int(y)))",
                arguments: ["x": .double(x), "y": .double(y), "button": .string(button), "modifiers": .array(modifiers.map(AgentVMJSONValue.string))],
                successText: "\(opName) [\(button)] on Remote SSH.",
                summary: "SSH \(opName)",
                transport: transport
            )
        }
        if targetIsAgentVM {
            return await dispatchSimpleGUIActionToAgentVM(
                method: opName,
                operation: opName,
                targetSummary: "VM (\(Int(x)), \(Int(y)))",
                arguments: ["x": .double(x), "y": .double(y), "button": .string(button), "modifiers": .array(modifiers.map(AgentVMJSONValue.string))],
                successText: "\(opName) [\(button)] inside Agent VM.",
                summary: "VM \(opName)",
                transport: transport
            )
        }

        let fail: String?
        if targetIsVirtual {
            fail = await MainActor.run { virtualDisplayManager?.performMouseTransitionWithCursorSnapBack(localX: x, localY: y, button: button, modifiers: modifiers, isDown: isDown) }
        } else if boundPID != nil {
            fail = await MainActor.run { BackgroundAppSessionManager.shared.performBoundMouseTransition(windowLocalX: x, windowLocalY: y, button: button, modifiers: modifiers, isDown: isDown) }
        } else {
            fail = DarwinScreenAndGUIDriver.performMouseButtonTransition(x: x, y: y, button: button, modifiers: modifiers, isDown: isDown)
        }
        if let fail {
            await record(transport: transport, operation: opName, target: "(\(Int(x)), \(Int(y)))", outcome: .failed, detail: fail)
            return .error(fail)
        }

        if isDown {
            let rec = IsolatedInputHoldTracker.shared.recordMouseDown(
                scopeID: scopeID,
                button: button,
                x: x,
                y: y,
                targetMode: mode,
                boundPID: boundPID,
                maxHoldSeconds: maxHoldSeconds
            )
            await MainActor.run { IsolatedInputHoldReleaser.shared.ensureSweeperRunning() }
            await record(transport: transport, operation: opName, target: "\(button) (\(Int(x)), \(Int(y)))", outcome: .succeeded, detail: "Held mouse button '\(button)' (auto-release at \(ISO8601DateFormatter().string(from: rec.expiresAt))).")
            return .ok("{\"status\":\"ok\",\"action\":\"\(opName)\",\"button\":\"\(button)\",\"max_hold_seconds\":\(IsolatedInputHoldTracker.clampedDuration(maxHoldSeconds))}")
        } else {
            _ = IsolatedInputHoldTracker.shared.removeMouseDown(scopeID: scopeID, button: button)
            await record(transport: transport, operation: opName, target: "\(button) (\(Int(x)), \(Int(y)))", outcome: .succeeded, detail: "Released mouse button '\(button)'.")
            return .ok("{\"status\":\"ok\",\"action\":\"\(opName)\",\"button\":\"\(button)\"}")
        }
    }

    func handleGUIKeyTransition(
        operationID: String,
        arguments: [String: Any],
        isDown: Bool,
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        let opName = isDown ? "gui.key_down" : "gui.key_up"
        guard let rawKey = boundedString(arguments["key"], max: 32) else {
            return .error("Invalid \(opName) arguments: key required.")
        }
        let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let maxHoldSeconds = isDown ? arguments["max_hold_seconds"].flatMap { doubleArgument($0, min: 0.1, max: 30.0) } : nil

        let routing = await evaluateRouting(for: isDown ? .guiKeyDown : .guiKeyUp)
        if case let .failClosed(reason) = routing { return .error(reason) }
        let targetIsAgentVM = (routing == .dispatchToGuestVM)
        let targetIsRemoteSSH = (routing == .dispatchToRemoteSSH)
        let targetIsVirtual = (routing == .dispatchToVirtualDisplay)

        if let denial = await authorizeGUIAction(
            operationID: operationID,
            operationName: opName,
            actionSummary: "\(opName) [\(key)]",
            point: nil,
            checkAntiSelfApproval: true,
            destructiveReason: nil,
            isAgentVM: targetIsAgentVM,
            isRemoteSSH: targetIsRemoteSSH,
            isVirtualDisplay: targetIsVirtual,
            transport: transport
        ) {
            return .error(denial)
        }

        let scopeID = ScopedDispatchContext.current?.scopeID ?? .defaultScope
        let mode = ScopedDispatchContext.current?.targetID.executionTargetMode ?? .hostMac
        let boundPID = await MainActor.run { BackgroundAppSessionManager.shared.boundApp?.pid }

        if targetIsRemoteSSH {
            return await dispatchSimpleGUIActionToRemoteSSH(method: opName, operation: opName, targetSummary: "Remote SSH [\(key)]", arguments: ["key": .string(key)], successText: "\(opName) [\(key)] on Remote SSH.", summary: "SSH \(opName)", transport: transport)
        }
        if targetIsAgentVM {
            return await dispatchSimpleGUIActionToAgentVM(method: opName, operation: opName, targetSummary: "VM [\(key)]", arguments: ["key": .string(key)], successText: "\(opName) [\(key)] inside Agent VM.", summary: "VM \(opName)", transport: transport)
        }

        let fail: String?
        if targetIsVirtual {
            fail = await MainActor.run { virtualDisplayManager?.performKeyTransitionOnVirtualDisplay(key: key, isDown: isDown) }
        } else if boundPID != nil {
            fail = await MainActor.run { BackgroundAppSessionManager.shared.performBoundKeyTransition(key: key, isDown: isDown) }
        } else {
            fail = DarwinScreenAndGUIDriver.performKeyTransition(key: key, isDown: isDown)
        }
        if let fail {
            await record(transport: transport, operation: opName, target: key, outcome: .failed, detail: fail)
            return .error(fail)
        }

        if isDown {
            let rec = IsolatedInputHoldTracker.shared.recordKeyDown(scopeID: scopeID, key: key, targetMode: mode, boundPID: boundPID, maxHoldSeconds: maxHoldSeconds)
            await MainActor.run { IsolatedInputHoldReleaser.shared.ensureSweeperRunning() }
            await record(transport: transport, operation: opName, target: key, outcome: .succeeded, detail: "Held key '\(key)' (auto-release at \(ISO8601DateFormatter().string(from: rec.expiresAt))).")
            return .ok("{\"status\":\"ok\",\"action\":\"\(opName)\",\"key\":\"\(key)\",\"max_hold_seconds\":\(IsolatedInputHoldTracker.clampedDuration(maxHoldSeconds))}")
        } else {
            _ = IsolatedInputHoldTracker.shared.removeKeyDown(scopeID: scopeID, key: key)
            await record(transport: transport, operation: opName, target: key, outcome: .succeeded, detail: "Released key '\(key)'.")
            return .ok("{\"status\":\"ok\",\"action\":\"\(opName)\",\"key\":\"\(key)\"}")
        }
    }

    func handleGUICursor(
        operationID: String,
        arguments: [String: Any],
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        guard arguments.isEmpty else { return .error("gui.cursor takes no arguments.") }
        let routing = await evaluateRouting(for: .guiCursor)
        if case let .failClosed(reason) = routing { return .error(reason) }
        if routing == .dispatchToGuestVM {
            return await dispatchSimpleGUIActionToAgentVM(method: "gui.cursor", operation: "gui.cursor", targetSummary: "Agent VM", arguments: [:], successText: "Cursor queried.", summary: "VM gui.cursor", transport: transport)
        }
        if routing == .dispatchToRemoteSSH {
            return await dispatchSimpleGUIActionToRemoteSSH(method: "gui.cursor", operation: "gui.cursor", targetSummary: "Remote SSH", arguments: [:], successText: "Cursor queried.", summary: "SSH gui.cursor", transport: transport)
        }
        let isVirtual = (routing == .dispatchToVirtualDisplay)

        if let denial = await authorizeGUIAction(
            operationID: operationID,
            operationName: "gui.cursor",
            actionSummary: "gui.cursor (query)",
            point: nil,
            checkAntiSelfApproval: false,
            destructiveReason: nil,
            isVirtualDisplay: isVirtual,
            transport: transport
        ) {
            return .error(denial)
        }

        let data: Data = await MainActor.run {
            let sensitivePolicy = currentScopeSensitivePolicy()
            if isVirtual, let vdm = virtualDisplayManager, vdm.isReady, let vID = vdm.virtualDisplayID {
                let localLoc = vdm.currentVirtualCursorLocalPoint
                let globalLoc = vdm.globalQuartzPoint(localX: Double(localLoc.x), localY: Double(localLoc.y), clampAwayFromDock: false)
                    ?? CGPoint(x: vdm.virtualBounds.midX, y: vdm.virtualBounds.midY)
                let inspection = DarwinScreenAndGUIDriver.inspectTarget(at: globalLoc, sensitivePolicy: sensitivePolicy)
                let redacted = (inspection.antiSelfApprovalBlockReason != nil) || (inspection.sensitiveAppReason != nil)
                let windowUnderCursor: [String: Any] = [
                    "app_bundle_id": redacted ? "<redacted>" : (inspection.hitTarget?.bundleIdentifier ?? ""),
                    "title_redacted": redacted
                ]
                let payload: [String: Any] = [
                    "status": "ok",
                    "x": Double(localLoc.x),
                    "y": Double(localLoc.y),
                    "display_id": Int(vID),
                    "is_virtual_display": true,
                    "coordinate_space": "virtual_display",
                    "window_under_cursor": windowUnderCursor
                ]
                return (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .prettyPrinted])) ?? Data()
            }

            let loc = CGEvent(source: nil)?.location ?? .zero
            let vID = virtualDisplayManager?.virtualDisplayID
            let vBounds = virtualDisplayManager?.virtualBounds ?? .zero
            let isOnVirtual = (virtualDisplayManager?.isReady == true) && vBounds.contains(loc)
            let activeDisp = DarwinScreenAndGUIDriver.activeDisplayBounds().first(where: { $0.bounds.contains(loc) })?.id ?? CGMainDisplayID()
            let inspection = DarwinScreenAndGUIDriver.inspectTarget(at: loc, sensitivePolicy: sensitivePolicy)
            let redacted = (inspection.antiSelfApprovalBlockReason != nil) || (inspection.sensitiveAppReason != nil)
            let windowUnderCursor: [String: Any] = [
                "app_bundle_id": redacted ? "<redacted>" : (inspection.hitTarget?.bundleIdentifier ?? ""),
                "title_redacted": redacted
            ]
            let displayLoc = isOnVirtual
                ? VirtualDisplayManager.normalizePointToVirtualBounds(loc, virtualBounds: vBounds)
                : loc
            var payload: [String: Any] = [
                "status": "ok",
                "x": Double(displayLoc.x),
                "y": Double(displayLoc.y),
                "display_id": Int(isOnVirtual ? (vID ?? activeDisp) : activeDisp),
                "is_virtual_display": isOnVirtual,
                "window_under_cursor": windowUnderCursor
            ]
            if isOnVirtual {
                payload["coordinate_space"] = "virtual_display"
            }
            return (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .prettyPrinted])) ?? Data()
        }
        return .ok(String(data: data, encoding: .utf8) ?? "{}")
    }
}
