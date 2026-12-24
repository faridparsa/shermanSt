import CoreGraphics
import Foundation
import ShermanStCore

func runGUIPrimitivesAndGeometryChecks() -> Int {
    var count = 0

    func check(_ condition: Bool, _ name: String) {
        require(condition, "GUIPrimitivesAndGeometry: \(name)")
        count += 1
    }

    // 1. Catalog completeness (40 tools, sign docs, direction sugar, polyline drag, region/grid_overlay)
    let defs = ShermanStMCPCatalog.v1ToolDefinitions
    let names = defs.compactMap { $0["name"] as? String }
    let requiredWave1: [String] = [
        "gui.inspect", "gui.click_element", "gui.type_element",
        "screen.ocr", "screen.wait_for",
        "app.list", "app.quit",
        "window.list", "window.focus", "window.move", "window.resize", "window.minimize",
        "gui.move", "gui.mouse_down", "gui.mouse_up", "gui.key_down", "gui.key_up", "gui.cursor",
        "clipboard.read", "clipboard.write"
    ]
    check(names.count == 62 && Set(names).count == 62, "ShermanStMCPCatalog exposes 62 unique governed tools")
    check(!names.contains("file.permanent_delete"), "file.permanent_delete stays omitted")
    for req in requiredWave1 {
        check(names.contains(req), "catalog contains Wave 1 tool '\(req)'")
    }

    if let scrollDef = defs.first(where: { ($0["name"] as? String) == "gui.scroll" }),
       let desc = scrollDef["description"] as? String,
       let schema = scrollDef["inputSchema"] as? [String: Any],
       let props = schema["properties"] as? [String: Any] {
        check(desc.contains("delta_y < 0") && desc.contains("delta_y > 0"), "gui.scroll explicitly documents sign semantics")
        check(props["direction"] != nil && props["amount"] != nil && props["capture_id"] != nil, "gui.scroll schema exposes direction, amount, and capture_id")
    } else {
        check(false, "gui.scroll schema exists cleanly")
    }

    if let dragDef = defs.first(where: { ($0["name"] as? String) == "gui.drag" }),
       let schema = dragDef["inputSchema"] as? [String: Any],
       let props = schema["properties"] as? [String: Any] {
        check(props["points"] != nil && props["interpolation"] != nil && props["capture_id"] != nil, "gui.drag schema exposes polyline points, interpolation, and capture_id")
    } else {
        check(false, "gui.drag schema exists cleanly")
    }

    if let capDef = defs.first(where: { ($0["name"] as? String) == "screen.capture" }),
       let schema = capDef["inputSchema"] as? [String: Any],
       let props = schema["properties"] as? [String: Any] {
        check(props["region"] != nil && props["zoom"] != nil && props["grid_overlay"] != nil && props["resolution"] != nil, "screen.capture schema exposes region, zoom, grid_overlay, and resolution")
    } else {
        check(false, "screen.capture schema exists cleanly")
    }

    // 2. capture_id coordinate scaling isolation (region capture vs full capture)
    let ring = CaptureMetadataRingBuffer()
    let scopeA = ProfileScopeID(connectionID: .claudeCodeDefault, targetID: .localMac)
    let fullCap = ScreenCaptureRecord(
        captureID: "cap-full-1",
        displayID: 1,
        logicalBounds: CGRect(x: 0, y: 0, width: 1920, height: 1080),
        imageWidth: 960,
        imageHeight: 540,
        regionRect: nil,
        displayGeneration: 4
    )
    let regionCap = ScreenCaptureRecord(
        captureID: "cap-reg-2",
        displayID: 1,
        logicalBounds: CGRect(x: 0, y: 0, width: 1920, height: 1080),
        imageWidth: 400,
        imageHeight: 200,
        regionRect: CGRect(x: 500, y: 300, width: 200, height: 100),
        displayGeneration: 4
    )
    ring.record(fullCap, for: scopeA)
    ring.record(regionCap, for: scopeA)

    let pinnedRegionRes = ring.resolveCoordinates(
        rawX: 200, rawY: 100, coordinateSpace: "image", captureID: "cap-reg-2", scopeID: scopeA
    )
    check(
        pinnedRegionRes == .resolved(x: 600, y: 350, pinnedGeneration: 4, warning: nil),
        "capture_id pinned to cropped region scales image center (200,100) exactly to logical center (600,350)"
    )

    let pinnedFullRes = ring.resolveCoordinates(
        rawX: 480, rawY: 270, coordinateSpace: "image", captureID: "cap-full-1", scopeID: scopeA
    )
    check(
        pinnedFullRes == .resolved(x: 960, y: 540, pinnedGeneration: 4, warning: nil),
        "prior full-screen capture_id remains unperturbed after subsequent region capture"
    )

    let unpinnedRes = ring.resolveCoordinates(
        rawX: 480, rawY: 270, coordinateSpace: "image", captureID: nil, scopeID: scopeA
    )
    if case let .resolved(ux, uy, _, warning) = unpinnedRes {
        check(abs(ux - 960) < 0.01 && abs(uy - 540) < 0.01 && warning?.contains("capture_id omitted") == true,
              "omitted capture_id after region capture falls back to latest full-screen capture with warning")
    } else {
        check(false, "omitted capture_id resolves cleanly")
    }

    check(
        ring.resolveCoordinates(rawX: 10, rawY: 10, coordinateSpace: "image", captureID: "cap-missing", scopeID: scopeA) ==
            .invalidCaptureID("CAPTURE_NOT_FOUND: Unknown or evicted capture_id 'cap-missing'. Take a fresh screen.capture first."),
        "unknown capture_id fails closed cleanly"
    )

    for i in 1...18 {
        ring.record(
            ScreenCaptureRecord(
                captureID: "cap-ring-\(i)", displayID: 1,
                logicalBounds: CGRect(x: 0, y: 0, width: 1000, height: 1000),
                imageWidth: 1000, imageHeight: 1000, regionRect: nil, displayGeneration: UInt64(i)
            ),
            for: scopeA
        )
    }
    check(ring.lookup(captureID: "cap-ring-1", for: scopeA) == nil && ring.lookup(captureID: "cap-ring-18", for: scopeA) != nil,
          "capture ring buffer bounds capacity to 16 per scope")

    // 3. GUIScrollTranslator explicit sign & direction sugar
    check(GUIScrollTranslator.resolve(direction: "down", amount: 12, deltaX: nil, deltaY: nil)! == (0, -12), "scroll down produces negative deltaY")
    check(GUIScrollTranslator.resolve(direction: "up", amount: 8, deltaX: nil, deltaY: nil)! == (0, 8), "scroll up produces positive deltaY")
    check(GUIScrollTranslator.resolve(direction: "right", amount: 15, deltaX: nil, deltaY: nil)! == (-15, 0), "scroll right produces negative deltaX")
    check(GUIScrollTranslator.resolve(direction: "left", amount: 250, deltaX: nil, deltaY: nil)! == (100, 0), "scroll clamps direction amount to 100")
    check(GUIScrollTranslator.resolve(direction: nil, amount: nil, deltaX: nil, deltaY: -40)! == (0, -40), "raw delta_y preserves backward compatibility")

    // 4. GUIDragSplineInterpolator Catmull-Rom smooth curve & short-stroke guarantees
    let shortLine = GUIDragSplineInterpolator.interpolate(
        waypoints: [GUIWaypoint(x: 100, y: 100), GUIWaypoint(x: 105, y: 102)],
        interpolation: "linear",
        durationMs: 50
    )
    check(shortLine.count >= GUIDragSplineInterpolator.minimumSteps, "short drag guarantees >= 6 interpolated steps")

    let circleWaypoints: [GUIWaypoint] = [
        GUIWaypoint(x: 200, y: 100),
        GUIWaypoint(x: 300, y: 200),
        GUIWaypoint(x: 200, y: 300),
        GUIWaypoint(x: 100, y: 200),
        GUIWaypoint(x: 200, y: 100)
    ]
    let smoothCircle = GUIDragSplineInterpolator.interpolate(waypoints: circleWaypoints, interpolation: "smooth", durationMs: 600)
    check(smoothCircle.count >= 12 && smoothCircle.last == circleWaypoints.last, "Catmull-Rom smooth curve generates smooth circle waypoints preserving end point")

    // 5. IsolatedInputHoldTracker auto-release safety (timeout, stop, kill-switch)
    let holdTracker = IsolatedInputHoldTracker()
    let now = Date(timeIntervalSince1970: 1_900_000_000)
    check(IsolatedInputHoldTracker.clampedDuration(nil) == 15.0 && IsolatedInputHoldTracker.clampedDuration(999) == 30.0,
          "hold tracker defaults max_hold_seconds to 15s and caps at 30s")
    let scopeB = ProfileScopeID(connectionID: .cursorDefault, targetID: .virtualDisplay)
    holdTracker.recordMouseDown(scopeID: scopeA, button: "left", x: 10, y: 20, targetMode: .hostMac, maxHoldSeconds: 5.0, now: now)
    holdTracker.recordKeyDown(scopeID: scopeB, key: "shift", targetMode: .virtualDisplay, maxHoldSeconds: 20.0, now: now)
    let expiredAt6s = holdTracker.drainExpiredHolds(now: now.addingTimeInterval(6.0))
    check(expiredAt6s.count == 1 && expiredAt6s[0].scopeID == scopeA, "expired holds drain automatically after bounded timeout")
    check(holdTracker.activeHolds().count == 1 && holdTracker.activeHolds(for: scopeB).count == 1, "unexpired hold in another scope stays active")
    let emergencyDrained = holdTracker.drainAllHolds(for: nil)
    check(emergencyDrained.count == 1 && holdTracker.activeHolds().isEmpty, "global kill-switch drain releases all held buttons/keys across scopes")

    // 6. IsolatedAgentClipboardStore per-(Connection x Target) isolation
    let clipboard = IsolatedAgentClipboardStore()
    clipboard.write("alpha-clipboard", scopeID: scopeA)
    clipboard.write("beta-clipboard", scopeID: scopeB)
    check(clipboard.read(scopeID: scopeA) == "alpha-clipboard" && clipboard.read(scopeID: scopeB) == "beta-clipboard",
          "agent clipboard isolates values per (Connection x Target) profile")
    let emptyScope = ProfileScopeID(connectionID: .httpDefault, targetID: .localMac)
    check(clipboard.read(scopeID: emptyScope) == "", "unread scope starts empty without leaking other scopes")

    // 7. AXSecureTextField & GUIActionFeedback redaction + trace sanitization
    let secureFocus = FocusedElementInfo(role: "AXTextField", subrole: "AXSecureTextField", title: "Master Password", isTextInput: true, isSecure: true, valueLength: 42, redacted: true)
    let secureJSON = secureFocus.asJSONDictionary()
    check(secureFocus.valueLength == nil && secureJSON["value_length"] == nil && secureJSON["title"] == nil && (secureJSON["is_secure"] as? Bool) == true,
          "FocusedElementInfo strips value_length and title for AXSecureTextField")

    let traceClip = ProjectWorkspaceSecurity.sanitizeTraceArguments(
        operation: "clipboard.write",
        rawArgumentsJSON: "{\"text\":\"secret-paste-123\",\"scope\":\"agent\"}"
    ) ?? ""
    let traceTypeEl = ProjectWorkspaceSecurity.sanitizeTraceArguments(
        operation: "gui.type_element",
        rawArgumentsJSON: "{\"text\":\"super-secret-password\",\"element_id\":\"el-0001\"}"
    ) ?? ""
    check(!traceClip.contains("secret-paste-123") && !traceTypeEl.contains("super-secret-password") && traceTypeEl.contains("<redacted "),
          "trace sanitization redacts clipboard.write and gui.type_element text payloads")

    return count
}
