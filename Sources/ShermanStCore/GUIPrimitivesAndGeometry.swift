import CoreGraphics
import Foundation

/// Logical rectangular screen region (top-left origin, logical pixels).
public struct ScreenRegion: Codable, Equatable, Hashable, Sendable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public var isValid: Bool {
        x.isFinite && y.isFinite && width.isFinite && height.isFinite &&
            width >= 1 && height >= 1 &&
            width <= 16_384 && height <= 16_384 &&
            abs(x) <= 32_768 && abs(y) <= 32_768
    }

    public var cgRect: CGRect {
        CGRect(x: x, y: y, width: width, height: height)
    }

    public func asJSONDictionary() -> [String: Any] {
        [
            "x": x,
            "y": y,
            "width": width,
            "height": height
        ]
    }
}

/// Finite 2D coordinate waypoint for `gui.drag`.
public struct GUIWaypoint: Codable, Equatable, Hashable, Sendable {
    public let x: Double
    public let y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }

    public var isValid: Bool {
        x.isFinite && y.isFinite && abs(x) <= 32_768 && abs(y) <= 32_768
    }

    public var cgPoint: CGPoint {
        CGPoint(x: x, y: y)
    }
}

/// Accessibility selector for `gui.click_element` and `gui.type_element`.
public struct GUIElementSelector: Codable, Equatable, Hashable, Sendable {
    public let role: String?
    public let titleContains: String?
    public let labelContains: String?
    public let index: Int?

    public init(
        role: String? = nil,
        titleContains: String? = nil,
        labelContains: String? = nil,
        index: Int? = nil
    ) {
        self.role = role
        self.titleContains = titleContains
        self.labelContains = labelContains
        self.index = index
    }

    public var hasCriteria: Bool {
        !(role?.isEmpty ?? true) ||
            !(titleContains?.isEmpty ?? true) ||
            !(labelContains?.isEmpty ?? true) ||
            index != nil
    }
}

/// Captured frame metadata tracked in a bounded per-session ring buffer for `capture_id`-pinned coordinates.
public struct ScreenCaptureRecord: Codable, Equatable, Sendable {
    public let captureID: String
    public let displayID: UInt32
    public let logicalBounds: CGRect
    public let imageWidth: Int
    public let imageHeight: Int
    public let regionRect: CGRect?
    public let displayGeneration: UInt64
    public let timestamp: Date

    public init(
        captureID: String,
        displayID: UInt32,
        logicalBounds: CGRect,
        imageWidth: Int,
        imageHeight: Int,
        regionRect: CGRect?,
        displayGeneration: UInt64,
        timestamp: Date = Date()
    ) {
        self.captureID = captureID
        self.displayID = displayID
        self.logicalBounds = logicalBounds
        self.imageWidth = imageWidth
        self.imageHeight = imageHeight
        self.regionRect = regionRect
        self.displayGeneration = displayGeneration
        self.timestamp = timestamp
    }
}

public enum CoordinateResolutionResult: Equatable, Sendable {
    case resolved(x: Double, y: Double, pinnedGeneration: UInt64?, warning: String?)
    case invalidCaptureID(String)
}

/// Bounded ring buffer (max 16 captures per session scope) mapping `capture_id` to exact geometry.
public final class CaptureMetadataRingBuffer: @unchecked Sendable {
    public static let capacityPerSession = 16

    private let lock = NSLock()
    private var recordsByScope: [ProfileScopeID: [ScreenCaptureRecord]] = [:]

    public init() {}

    public func record(_ entry: ScreenCaptureRecord, for scopeID: ProfileScopeID) {
        lock.lock()
        defer { lock.unlock() }
        var list = recordsByScope[scopeID] ?? []
        list.removeAll { $0.captureID == entry.captureID }
        list.append(entry)
        if list.count > Self.capacityPerSession {
            list.removeFirst(list.count - Self.capacityPerSession)
        }
        recordsByScope[scopeID] = list
    }

    public func lookup(captureID: String, for scopeID: ProfileScopeID) -> ScreenCaptureRecord? {
        lock.lock()
        defer { lock.unlock() }
        return recordsByScope[scopeID]?.last(where: { $0.captureID == captureID })
    }

    public func latest(for scopeID: ProfileScopeID) -> ScreenCaptureRecord? {
        lock.lock()
        defer { lock.unlock() }
        return recordsByScope[scopeID]?.last
    }

    public func latestFullScreen(for scopeID: ProfileScopeID) -> ScreenCaptureRecord? {
        lock.lock()
        defer { lock.unlock() }
        return recordsByScope[scopeID]?.last(where: { $0.regionRect == nil })
    }

    public func clear(for scopeID: ProfileScopeID? = nil) {
        lock.lock()
        defer { lock.unlock() }
        if let scopeID {
            recordsByScope.removeValue(forKey: scopeID)
        } else {
            recordsByScope.removeAll()
        }
    }

    /// Maps input coordinates (`logical`, `image`, or `normalized_1000`) to display-local logical coordinates.
    /// When `captureID` is provided in `image` or `normalized_1000` space, scales strictly against that
    /// capture's exact image size and optional cropped `regionRect` so zoomed/cropped captures never drift.
    public func resolveCoordinates(
        rawX: Double,
        rawY: Double,
        coordinateSpace: String,
        captureID: String?,
        scopeID: ProfileScopeID,
        fallbackLogicalWidth: Double = 1920,
        fallbackLogicalHeight: Double = 1080,
        fallbackDisplayGeneration: UInt64? = nil
    ) -> CoordinateResolutionResult {
        lock.lock()
        let records = recordsByScope[scopeID] ?? []
        lock.unlock()

        if let captureID {
            guard let pinned = records.last(where: { $0.captureID == captureID }) else {
                return .invalidCaptureID("CAPTURE_NOT_FOUND: Unknown or evicted capture_id '\(captureID)'. Take a fresh screen.capture first.")
            }
            let targetRect = pinned.regionRect ?? CGRect(
                x: 0,
                y: 0,
                width: max(1, pinned.logicalBounds.width),
                height: max(1, pinned.logicalBounds.height)
            )
            switch coordinateSpace {
            case "image":
                let iw = Double(max(1, pinned.imageWidth))
                let ih = Double(max(1, pinned.imageHeight))
                let lx = targetRect.origin.x + (rawX / iw) * targetRect.width
                let ly = targetRect.origin.y + (rawY / ih) * targetRect.height
                return .resolved(x: lx, y: ly, pinnedGeneration: pinned.displayGeneration, warning: nil)
            case "normalized_1000":
                let lx = targetRect.origin.x + (rawX / 1000.0) * targetRect.width
                let ly = targetRect.origin.y + (rawY / 1000.0) * targetRect.height
                return .resolved(x: lx, y: ly, pinnedGeneration: pinned.displayGeneration, warning: nil)
            default:
                return .resolved(x: rawX, y: rawY, pinnedGeneration: pinned.displayGeneration, warning: nil)
            }
        }

        let mostRecent = records.last
        let latestFull = records.last(where: { $0.regionRect == nil }) ?? mostRecent
        let hasRecentRegionCapture = (mostRecent?.regionRect != nil)

        switch coordinateSpace {
        case "image":
            guard let ref = latestFull, ref.imageWidth > 0, ref.imageHeight > 0 else {
                return .resolved(x: rawX, y: rawY, pinnedGeneration: fallbackDisplayGeneration, warning: nil)
            }
            let refRect = ref.regionRect ?? CGRect(
                x: 0,
                y: 0,
                width: max(1, ref.logicalBounds.width),
                height: max(1, ref.logicalBounds.height)
            )
            let warning = hasRecentRegionCapture
                ? "capture_id omitted; scaled against latest capture"
                : nil
            let lx = refRect.origin.x + (rawX / Double(ref.imageWidth)) * refRect.width
            let ly = refRect.origin.y + (rawY / Double(ref.imageHeight)) * refRect.height
            return .resolved(x: lx, y: ly, pinnedGeneration: ref.displayGeneration, warning: warning)
        case "normalized_1000":
            let refW = latestFull.map { max(1, Double($0.logicalBounds.width)) } ?? max(1, fallbackLogicalWidth)
            let refH = latestFull.map { max(1, Double($0.logicalBounds.height)) } ?? max(1, fallbackLogicalHeight)
            let gen = latestFull?.displayGeneration ?? fallbackDisplayGeneration
            let warning = hasRecentRegionCapture
                ? "capture_id omitted; scaled against latest capture"
                : nil
            return .resolved(
                x: (rawX / 1000.0) * refW,
                y: (rawY / 1000.0) * refH,
                pinnedGeneration: gen,
                warning: warning
            )
        default:
            return .resolved(
                x: rawX,
                y: rawY,
                pinnedGeneration: mostRecent?.displayGeneration ?? fallbackDisplayGeneration,
                warning: nil
            )
        }
    }
}

/// Pure sign translator for `gui.scroll`.
/// Quartz pixel scroll semantics: `delta_y < 0` scrolls DOWN (content up), `delta_y > 0` scrolls UP.
public enum GUIScrollTranslator {
    public static func resolve(
        direction: String?,
        amount: Int?,
        deltaX: Int?,
        deltaY: Int?
    ) -> (deltaX: Int, deltaY: Int)? {
        if let direction {
            let clamped = min(max(amount ?? 5, 1), 100)
            switch direction {
            case "down":
                return (deltaX: deltaX ?? 0, deltaY: -clamped)
            case "up":
                return (deltaX: deltaX ?? 0, deltaY: clamped)
            case "right":
                return (deltaX: -clamped, deltaY: deltaY ?? 0)
            case "left":
                return (deltaX: clamped, deltaY: deltaY ?? 0)
            default:
                return nil
            }
        }
        guard let deltaY else { return nil }
        return (deltaX: deltaX ?? 0, deltaY: deltaY)
    }
}

/// Generates interpolated drag trajectories for linear polylines and Catmull-Rom smooth curves.
public enum GUIDragSplineInterpolator {
    public static let minimumSteps = 6
    public static let maximumSteps = 120

    public static func interpolate(
        waypoints: [GUIWaypoint],
        interpolation: String,
        durationMs: Int
    ) -> [GUIWaypoint] {
        guard waypoints.count >= 2 else { return waypoints }
        let targetTotalSteps = min(maximumSteps, max(minimumSteps, durationMs / 12))

        if interpolation == "smooth", waypoints.count >= 2 {
            var sampled: [GUIWaypoint] = []
            let spanCount = waypoints.count - 1
            let stepsPerSpan = max(3, (targetTotalSteps + spanCount - 1) / spanCount)
            for i in 0..<spanCount {
                let p0 = waypoints[max(0, i - 1)]
                let p1 = waypoints[i]
                let p2 = waypoints[i + 1]
                let p3 = waypoints[min(waypoints.count - 1, i + 2)]
                let startStep = (i == 0) ? 1 : 1
                for step in startStep...stepsPerSpan {
                    let t = Double(step) / Double(stepsPerSpan)
                    let pt = catmullRom(p0: p0, p1: p1, p2: p2, p3: p3, t: t)
                    sampled.append(pt)
                }
            }
            if let last = waypoints.last {
                if sampled.isEmpty {
                    sampled.append(last)
                } else {
                    sampled[sampled.count - 1] = last
                }
            }
            return sampled
        }

        // Linear polyline interpolation preserving segment proportions and >= minimumSteps.
        var segmentLengths: [Double] = []
        segmentLengths.reserveCapacity(waypoints.count - 1)
        var totalLength = 0.0
        for idx in 0..<(waypoints.count - 1) {
            let dx = waypoints[idx + 1].x - waypoints[idx].x
            let dy = waypoints[idx + 1].y - waypoints[idx].y
            let len = hypot(dx, dy)
            segmentLengths.append(len)
            totalLength += len
        }

        var result: [GUIWaypoint] = []
        let spans = waypoints.count - 1
        for idx in 0..<spans {
            let start = waypoints[idx]
            let end = waypoints[idx + 1]
            let ratio = totalLength > 0 ? (segmentLengths[idx] / totalLength) : (1.0 / Double(spans))
            let segSteps = max(1, Int(round(Double(targetTotalSteps) * ratio)))
            for s in 1...segSteps {
                let t = Double(s) / Double(segSteps)
                result.append(GUIWaypoint(
                    x: start.x + (end.x - start.x) * t,
                    y: start.y + (end.y - start.y) * t
                ))
            }
        }
        while result.count < minimumSteps, let last = waypoints.last, let first = waypoints.first {
            // Subdivide between first and last for very tiny/degenerate drags so >= 6 steps are guaranteed.
            result.removeAll(keepingCapacity: true)
            for s in 1...minimumSteps {
                let t = Double(s) / Double(minimumSteps)
                result.append(GUIWaypoint(
                    x: first.x + (last.x - first.x) * t,
                    y: first.y + (last.y - first.y) * t
                ))
            }
        }
        if let last = waypoints.last, !result.isEmpty {
            result[result.count - 1] = last
        }
        return result
    }

    private static func catmullRom(
        p0: GUIWaypoint,
        p1: GUIWaypoint,
        p2: GUIWaypoint,
        p3: GUIWaypoint,
        t: Double
    ) -> GUIWaypoint {
        let t2 = t * t
        let t3 = t2 * t
        let x = 0.5 * (
            (2.0 * p1.x) +
            (-p0.x + p2.x) * t +
            (2.0 * p0.x - 5.0 * p1.x + 4.0 * p2.x - p3.x) * t2 +
            (-p0.x + 3.0 * p1.x - 3.0 * p2.x + p3.x) * t3
        )
        let y = 0.5 * (
            (2.0 * p1.y) +
            (-p0.y + p2.y) * t +
            (2.0 * p0.y - 5.0 * p1.y + 4.0 * p2.y - p3.y) * t2 +
            (-p0.y + 3.0 * p1.y - 3.0 * p2.y + p3.y) * t3
        )
        return GUIWaypoint(x: x, y: y)
    }
}

/// Sanitized AX focused-element summary returned in `GUIActionFeedback`.
/// `value_length` is strictly omitted whenever `is_secure == true`.
public struct FocusedElementInfo: Codable, Equatable, Sendable {
    public let role: String?
    public let subrole: String?
    public let title: String?
    public let isTextInput: Bool
    public let isSecure: Bool
    public let valueLength: Int?
    public let redacted: Bool

    public init(
        role: String?,
        subrole: String?,
        title: String?,
        isTextInput: Bool,
        isSecure: Bool,
        valueLength: Int?,
        redacted: Bool
    ) {
        self.role = role
        self.subrole = subrole
        self.title = redacted ? nil : title
        self.isTextInput = isTextInput
        self.isSecure = isSecure
        self.valueLength = (isSecure || redacted) ? nil : valueLength
        self.redacted = redacted
    }

    public func asJSONDictionary() -> [String: Any] {
        var dict: [String: Any] = [
            "is_text_input": isTextInput,
            "is_secure": isSecure,
            "redacted": redacted
        ]
        if let role { dict["role"] = role }
        if let subrole { dict["subrole"] = subrole }
        if !redacted, let title { dict["title"] = title }
        if !isSecure && !redacted, let valueLength {
            dict["value_length"] = valueLength
        }
        return dict
    }
}

/// Structured post-action feedback attached to GUI mutation tool responses.
public struct GUIActionFeedback: Codable, Equatable, Sendable {
    public let focusedElement: FocusedElementInfo?
    public let windowActivated: Bool
    public let pixelDeltaRatio: Double?
    public let effectHint: String

    public init(
        focusedElement: FocusedElementInfo?,
        windowActivated: Bool,
        pixelDeltaRatio: Double?,
        effectHint: String
    ) {
        self.focusedElement = focusedElement
        self.windowActivated = windowActivated
        self.pixelDeltaRatio = pixelDeltaRatio
        self.effectHint = effectHint
    }

    public func mergeInto(_ dictionary: inout [String: Any]) {
        if let focusedElement {
            dictionary["focused_element"] = focusedElement.asJSONDictionary()
        }
        dictionary["window_activated"] = windowActivated
        if let pixelDeltaRatio {
            dictionary["pixel_delta_ratio"] = (pixelDeltaRatio * 10_000).rounded() / 10_000
        }
        dictionary["effect_hint"] = effectHint
    }
}

/// Tracks active held mouse buttons (`gui.mouse_down`) and held keys (`gui.key_down`)
/// with bounded hold timeouts and deterministic bulk drainage on pause/stop/kill-switch.
public final class IsolatedInputHoldTracker: @unchecked Sendable {
    public static let shared = IsolatedInputHoldTracker()
    public static let defaultMaxHoldSeconds: TimeInterval = 15.0
    public static let hardMaxHoldSeconds: TimeInterval = 30.0

    public enum HoldKind: Equatable, Sendable {
        case mouseButton(button: String, x: Double, y: Double, targetMode: ExecutionTargetMode, boundPID: Int32?)
        case key(key: String, targetMode: ExecutionTargetMode, boundPID: Int32?)
    }

    public struct ActiveHoldRecord: Equatable, Sendable {
        public let id: String
        public let scopeID: ProfileScopeID
        public let kind: HoldKind
        public let acquiredAt: Date
        public let expiresAt: Date

        public init(
            id: String,
            scopeID: ProfileScopeID,
            kind: HoldKind,
            acquiredAt: Date,
            expiresAt: Date
        ) {
            self.id = id
            self.scopeID = scopeID
            self.kind = kind
            self.acquiredAt = acquiredAt
            self.expiresAt = expiresAt
        }
    }

    private let lock = NSLock()
    private var holds: [ActiveHoldRecord] = []

    public init() {}

    public static func clampedDuration(_ requested: Double?) -> TimeInterval {
        guard let requested, requested.isFinite else { return defaultMaxHoldSeconds }
        return min(max(requested, 0.1), hardMaxHoldSeconds)
    }

    @discardableResult
    public func recordMouseDown(
        scopeID: ProfileScopeID,
        button: String,
        x: Double,
        y: Double,
        targetMode: ExecutionTargetMode,
        boundPID: Int32? = nil,
        maxHoldSeconds: Double? = nil,
        now: Date = Date()
    ) -> ActiveHoldRecord {
        let duration = Self.clampedDuration(maxHoldSeconds)
        let rec = ActiveHoldRecord(
            id: "mouse:\(button.lowercased())",
            scopeID: scopeID,
            kind: .mouseButton(button: button.lowercased(), x: x, y: y, targetMode: targetMode, boundPID: boundPID),
            acquiredAt: now,
            expiresAt: now.addingTimeInterval(duration)
        )
        lock.lock()
        holds.removeAll { $0.scopeID == scopeID && $0.id == rec.id }
        holds.append(rec)
        lock.unlock()
        return rec
    }

    @discardableResult
    public func removeMouseDown(scopeID: ProfileScopeID, button: String) -> ActiveHoldRecord? {
        let keyID = "mouse:\(button.lowercased())"
        lock.lock()
        defer { lock.unlock() }
        guard let idx = holds.firstIndex(where: { $0.scopeID == scopeID && $0.id == keyID }) else {
            return nil
        }
        return holds.remove(at: idx)
    }

    @discardableResult
    public func recordKeyDown(
        scopeID: ProfileScopeID,
        key: String,
        targetMode: ExecutionTargetMode,
        boundPID: Int32? = nil,
        maxHoldSeconds: Double? = nil,
        now: Date = Date()
    ) -> ActiveHoldRecord {
        let normKey = GUIDestructiveShortcutClassifier.normalizeKey(key)
        let duration = Self.clampedDuration(maxHoldSeconds)
        let rec = ActiveHoldRecord(
            id: "key:\(normKey)",
            scopeID: scopeID,
            kind: .key(key: normKey, targetMode: targetMode, boundPID: boundPID),
            acquiredAt: now,
            expiresAt: now.addingTimeInterval(duration)
        )
        lock.lock()
        holds.removeAll { $0.scopeID == scopeID && $0.id == rec.id }
        holds.append(rec)
        lock.unlock()
        return rec
    }

    @discardableResult
    public func removeKeyDown(scopeID: ProfileScopeID, key: String) -> ActiveHoldRecord? {
        let normKey = GUIDestructiveShortcutClassifier.normalizeKey(key)
        let keyID = "key:\(normKey)"
        lock.lock()
        defer { lock.unlock() }
        guard let idx = holds.firstIndex(where: { $0.scopeID == scopeID && $0.id == keyID }) else {
            return nil
        }
        return holds.remove(at: idx)
    }

    public func drainExpiredHolds(now: Date = Date()) -> [ActiveHoldRecord] {
        lock.lock()
        defer { lock.unlock() }
        let expired = holds.filter { $0.expiresAt <= now }
        holds.removeAll { $0.expiresAt <= now }
        return expired
    }

    public func drainAllHolds(for scopeID: ProfileScopeID? = nil) -> [ActiveHoldRecord] {
        lock.lock()
        defer { lock.unlock() }
        if let scopeID {
            let matched = holds.filter { $0.scopeID == scopeID }
            holds.removeAll { $0.scopeID == scopeID }
            return matched
        }
        let all = holds
        holds.removeAll()
        return all
    }

    public func activeHolds(for scopeID: ProfileScopeID? = nil) -> [ActiveHoldRecord] {
        lock.lock()
        defer { lock.unlock() }
        if let scopeID {
            return holds.filter { $0.scopeID == scopeID }
        }
        return holds
    }
}

/// Isolated per-`(ConnectionID, TargetID)` in-memory agent clipboard (`scope: "agent"`).
/// Never accesses the host user's macOS pasteboard.
public final class IsolatedAgentClipboardStore: @unchecked Sendable {
    public static let shared = IsolatedAgentClipboardStore()
    public static let maximumTextLength = 65_536

    private let lock = NSLock()
    private var entries: [ProfileScopeID: String] = [:]

    public init() {}

    public func read(scopeID: ProfileScopeID) -> String {
        lock.lock()
        defer { lock.unlock() }
        return entries[scopeID] ?? ""
    }

    @discardableResult
    public func write(_ text: String, scopeID: ProfileScopeID) -> Int {
        let bounded = text.count > Self.maximumTextLength
            ? String(text.prefix(Self.maximumTextLength))
            : text
        lock.lock()
        entries[scopeID] = bounded
        lock.unlock()
        return bounded.utf8.count
    }

    public func clear(scopeID: ProfileScopeID? = nil) {
        lock.lock()
        defer { lock.unlock() }
        if let scopeID {
            entries.removeValue(forKey: scopeID)
        } else {
            entries.removeAll()
        }
    }
}
