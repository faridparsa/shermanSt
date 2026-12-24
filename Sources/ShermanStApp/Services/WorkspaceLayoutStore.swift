import Foundation
import SwiftUI

enum WorkspaceCanvasMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case obsidianDesktop = "obsidian_desktop"
    case classicSplit = "classic_split"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .obsidianDesktop: return "Obsidian Desktop"
        case .classicSplit: return "Classic Split"
        }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = (try? container.decode(String.self)) ?? ""
        self = WorkspaceCanvasMode(rawValue: raw) ?? .obsidianDesktop
    }
}

enum SpatialNodeID: String, CaseIterable, Identifiable, Codable, Sendable, Hashable {
    case executionStream = "execution_stream"
    case screenFeed = "screen_feed"
    case governanceTelemetry = "governance_telemetry"
    case terminal = "terminal"
    case activityAndApprovals = "activity_and_approvals"
    case accessControl = "access_control"
    case projectsAndFiles = "projects_and_files"
    case quickSettings = "quick_settings"

    var id: String { rawValue }

    static let defaultOpenNodes: [SpatialNodeID] = [
        .executionStream,
        .screenFeed,
        .governanceTelemetry,
        .terminal
    ]

    var isDefaultNode: Bool {
        Self.defaultOpenNodes.contains(self)
    }

    var keyboardShortcutDigit: Int {
        switch self {
        case .executionStream: return 1
        case .screenFeed: return 2
        case .governanceTelemetry: return 3
        case .terminal: return 4
        case .activityAndApprovals: return 5
        case .accessControl: return 6
        case .projectsAndFiles: return 7
        case .quickSettings: return 8
        }
    }

    var title: String {
        switch self {
        case .executionStream: return "// EXECUTION MATRIX"
        case .screenFeed: return "// LIVE SCREEN FEED"
        case .governanceTelemetry: return "// GOVERNANCE & TELEMETRY"
        case .terminal: return "// STRUCTURED TERMINAL"
        case .activityAndApprovals: return "// ACTIVITY & APPROVALS"
        case .accessControl: return "// ACCESS CONTROL"
        case .projectsAndFiles: return "// PROJECTS & FILES"
        case .quickSettings: return "// QUICK SETTINGS"
        }
    }

    var shortLabel: String {
        switch self {
        case .executionStream: return "Matrix"
        case .screenFeed: return "Screen"
        case .governanceTelemetry: return "Telemetry"
        case .terminal: return "Terminal"
        case .activityAndApprovals: return "Activity"
        case .accessControl: return "Access"
        case .projectsAndFiles: return "Projects"
        case .quickSettings: return "Quick Settings"
        }
    }

    var symbolName: String {
        switch self {
        case .executionStream: return "waveform.path.ecg"
        case .screenFeed: return "display"
        case .governanceTelemetry: return "gauge.with.dots.needle.67percent"
        case .terminal: return "terminal"
        case .activityAndApprovals: return "checkmark.shield"
        case .accessControl: return "folder.badge.gearshape"
        case .projectsAndFiles: return "folder.fill.badge.gearshape"
        case .quickSettings: return "slider.horizontal.3"
        }
    }
}

typealias WorkspaceNodeID = SpatialNodeID

struct SpatialNodeFrame: Codable, Equatable, Sendable {
    var x: Double
    var y: Double
    var width: Double
    var height: Double

    static let defaultCanvasFrames: [SpatialNodeID: SpatialNodeFrame] = [
        .executionStream: SpatialNodeFrame(x: 16, y: 14, width: 274, height: 630),
        .screenFeed: SpatialNodeFrame(x: 304, y: 14, width: 590, height: 410),
        .governanceTelemetry: SpatialNodeFrame(x: 908, y: 14, width: 296, height: 410),
        .terminal: SpatialNodeFrame(x: 304, y: 438, width: 900, height: 206),
        .activityAndApprovals: SpatialNodeFrame(x: 240, y: 76, width: 720, height: 500),
        .accessControl: SpatialNodeFrame(x: 260, y: 92, width: 740, height: 510),
        .projectsAndFiles: SpatialNodeFrame(x: 210, y: 72, width: 780, height: 540),
        .quickSettings: SpatialNodeFrame(x: 340, y: 86, width: 540, height: 480)
    ]

    static func minimumSize(for nodeID: SpatialNodeID) -> CGSize {
        switch nodeID {
        case .executionStream: return CGSize(width: 230, height: 240)
        case .screenFeed: return CGSize(width: 320, height: 220)
        case .governanceTelemetry: return CGSize(width: 230, height: 220)
        case .terminal: return CGSize(width: 320, height: 150)
        case .activityAndApprovals: return CGSize(width: 440, height: 320)
        case .accessControl: return CGSize(width: 460, height: 340)
        case .projectsAndFiles: return CGSize(width: 520, height: 360)
        case .quickSettings: return CGSize(width: 380, height: 320)
        }
    }

    static func maximumSize(for nodeID: SpatialNodeID) -> CGSize {
        switch nodeID {
        case .activityAndApprovals, .accessControl, .projectsAndFiles:
            return CGSize(width: 1120, height: 820)
        case .quickSettings:
            return CGSize(width: 760, height: 760)
        default:
            return CGSize(width: 1500, height: 1050)
        }
    }

    static func responsiveCanvasFrames(for viewportSize: CGSize) -> [SpatialNodeID: SpatialNodeFrame] {
        let g = 14.0
        let totalW = max(920.0, viewportSize.width.isFinite ? viewportSize.width : 1220.0)
        // Reserve bottom space for the floating Cyberpunk Module Dock + zoom pill
        let availH = max(520.0, (viewportSize.height.isFinite ? viewportSize.height : 740.0) - 62.0)

        let execW = min(max(230.0, (totalW * 0.225).rounded()), 320.0)
        let execH = max(320.0, availH - (2.0 * g))

        let centerX = g + execW + g
        let rightSpanW = max(540.0, totalW - centerX - g)
        let govW = min(max(240.0, (rightSpanW * 0.30).rounded()), 335.0)
        let screenW = max(300.0, rightSpanW - govW - g)

        let usableRightH = max(390.0, availH - (3.0 * g))
        let topRowH = max(230.0, (usableRightH * 0.65).rounded())
        let termH = max(150.0, usableRightH - topRowH)

        let activityW = min(max(520.0, (totalW * 0.60).rounded()), 780.0)
        let activityH = min(max(360.0, (availH * 0.78).rounded()), 540.0)

        let accessW = min(max(540.0, (totalW * 0.64).rounded()), 820.0)
        let accessH = min(max(380.0, (availH * 0.80).rounded()), 560.0)

        let quickW = min(max(440.0, (totalW * 0.46).rounded()), 580.0)
        let quickH = min(max(360.0, (availH * 0.76).rounded()), 520.0)

        let projectsW = min(max(560.0, (totalW * 0.68).rounded()), 860.0)
        let projectsH = min(max(400.0, (availH * 0.82).rounded()), 580.0)

        return [
            .executionStream: SpatialNodeFrame(x: g, y: g, width: execW, height: execH).clamped(for: .executionStream),
            .screenFeed: SpatialNodeFrame(x: centerX, y: g, width: screenW, height: topRowH).clamped(for: .screenFeed),
            .governanceTelemetry: SpatialNodeFrame(x: centerX + screenW + g, y: g, width: govW, height: topRowH).clamped(for: .governanceTelemetry),
            .terminal: SpatialNodeFrame(x: centerX, y: g + topRowH + g, width: screenW + g + govW, height: termH).clamped(for: .terminal),
            .activityAndApprovals: SpatialNodeFrame(
                x: max(g, ((totalW - activityW) / 2.0).rounded()),
                y: max(g, ((availH - activityH) / 2.0).rounded()),
                width: activityW,
                height: activityH
            ).clamped(for: .activityAndApprovals),
            .accessControl: SpatialNodeFrame(
                x: max(g, ((totalW - accessW) / 2.0).rounded()),
                y: max(g, ((availH - accessH) / 2.0).rounded()),
                width: accessW,
                height: accessH
            ).clamped(for: .accessControl),
            .projectsAndFiles: SpatialNodeFrame(
                x: max(g, ((totalW - projectsW) / 2.0).rounded()),
                y: max(g, ((availH - projectsH) / 2.0).rounded()),
                width: projectsW,
                height: projectsH
            ).clamped(for: .projectsAndFiles),
            .quickSettings: SpatialNodeFrame(
                x: max(g, ((totalW - quickW) / 2.0).rounded()),
                y: max(g, ((availH - quickH) / 2.0).rounded()),
                width: quickW,
                height: quickH
            ).clamped(for: .quickSettings)
        ]
    }

    func clamped(for nodeID: SpatialNodeID? = nil) -> SpatialNodeFrame {
        let minSize = nodeID.map(Self.minimumSize(for:)) ?? CGSize(width: 220, height: 140)
        let maxSize = nodeID.map(Self.maximumSize(for:)) ?? CGSize(width: 1500, height: 1050)
        return SpatialNodeFrame(
            x: max(-400, min(2600, x.isFinite ? x : 16)),
            y: max(-200, min(1800, y.isFinite ? y : 14)),
            width: max(Double(minSize.width), min(Double(maxSize.width), width.isFinite ? width : Double(minSize.width))),
            height: max(Double(minSize.height), min(Double(maxSize.height), height.isFinite ? height : Double(minSize.height)))
        )
    }
}

enum SpatialSnapLayoutPreset: String, CaseIterable, Identifiable, Codable, Sendable {
    case focus
    case debug
    case monitor
    case fullGrid

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .focus: return "Focus (Large Screen + Matrix)"
        case .debug: return "Debug (Matrix + Screen + Terminal + Projects)"
        case .monitor: return "Monitor (Screen + Telemetry + Activity)"
        case .fullGrid: return "Full Grid (Balanced 4-Quadrant)"
        }
    }

    var shortName: String {
        switch self {
        case .focus: return "Focus"
        case .debug: return "Debug"
        case .monitor: return "Monitor"
        case .fullGrid: return "Full Grid"
        }
    }

    var symbolName: String {
        switch self {
        case .focus: return "macwindow"
        case .debug: return "ladybug"
        case .monitor: return "waveform.path.ecg.rectangle"
        case .fullGrid: return "square.grid.2x2"
        }
    }
}

struct SpatialSnapResult: Equatable, Sendable {
    var frame: SpatialNodeFrame
    var zonePreview: SpatialNodeFrame?
    var snappedToEdgeOrGrid: Bool
}

enum SpatialNodeSnapEngine {
    static func snapMove(
        proposedFrame: SpatialNodeFrame,
        nodeID: SpatialNodeID,
        siblingFrames: [SpatialNodeFrame],
        canvasBounds: CGSize,
        gridSize: Double = 12.0,
        edgeThreshold: Double = 10.0,
        bypassSnapping: Bool = false
    ) -> SpatialSnapResult {
        var clamped = proposedFrame.clamped(for: nodeID)
        guard !bypassSnapping else {
            return SpatialSnapResult(frame: clamped, zonePreview: nil, snappedToEdgeOrGrid: false)
        }

        let safeW = max(920.0, canvasBounds.width.isFinite ? canvasBounds.width : 1220.0)
        let safeH = max(520.0, (canvasBounds.height.isFinite ? canvasBounds.height : 740.0) - 62.0)
        let gutter = 14.0

        // Detect edge/border half-screen or maximize drop-zone preview when dragged flush to outer edges.
        if clamped.y <= 3.0 && clamped.x > 40.0 && (clamped.x + clamped.width) < (safeW - 40.0) {
            let maxZone = SpatialNodeFrame(
                x: gutter,
                y: gutter,
                width: max(320.0, safeW - 2.0 * gutter),
                height: max(220.0, safeH - 2.0 * gutter)
            )
            return SpatialSnapResult(frame: clamped, zonePreview: maxZone, snappedToEdgeOrGrid: true)
        }
        if clamped.x <= 4.0 {
            let leftHalf = SpatialNodeFrame(
                x: gutter,
                y: gutter,
                width: max(300.0, ((safeW - 3.0 * gutter) / 2.0).rounded()),
                height: max(220.0, safeH - 2.0 * gutter)
            )
            return SpatialSnapResult(frame: clamped, zonePreview: leftHalf, snappedToEdgeOrGrid: true)
        }
        if (clamped.x + clamped.width) >= (safeW - 4.0) {
            let halfW = max(300.0, ((safeW - 3.0 * gutter) / 2.0).rounded())
            let rightHalf = SpatialNodeFrame(
                x: gutter + halfW + gutter,
                y: gutter,
                width: max(300.0, safeW - (gutter + halfW + 2.0 * gutter)),
                height: max(220.0, safeH - 2.0 * gutter)
            )
            return SpatialSnapResult(frame: clamped, zonePreview: rightHalf, snappedToEdgeOrGrid: true)
        }

        var candidateXs: [Double] = [gutter, max(gutter, safeW - gutter - clamped.width)]
        var candidateYs: [Double] = [gutter, max(gutter, safeH - gutter - clamped.height)]
        for sibling in siblingFrames {
            candidateXs.append(sibling.x)
            candidateXs.append(sibling.x + sibling.width + gutter)
            candidateXs.append(sibling.x + sibling.width - clamped.width)
            candidateXs.append(sibling.x - gutter - clamped.width)

            candidateYs.append(sibling.y)
            candidateYs.append(sibling.y + sibling.height + gutter)
            candidateYs.append(sibling.y + sibling.height - clamped.height)
            candidateYs.append(sibling.y - gutter - clamped.height)
        }

        var didSnap = false
        if let bestX = candidateXs.min(by: { abs($0 - clamped.x) < abs($1 - clamped.x) }),
           abs(bestX - clamped.x) <= edgeThreshold {
            clamped.x = bestX
            didSnap = true
        } else {
            let gridX = (clamped.x / gridSize).rounded() * gridSize
            if abs(gridX - clamped.x) <= (gridSize * 0.45) {
                clamped.x = gridX
                didSnap = true
            }
        }

        if let bestY = candidateYs.min(by: { abs($0 - clamped.y) < abs($1 - clamped.y) }),
           abs(bestY - clamped.y) <= edgeThreshold {
            clamped.y = bestY
            didSnap = true
        } else {
            let gridY = (clamped.y / gridSize).rounded() * gridSize
            if abs(gridY - clamped.y) <= (gridSize * 0.45) {
                clamped.y = gridY
                didSnap = true
            }
        }

        return SpatialSnapResult(frame: clamped.clamped(for: nodeID), zonePreview: nil, snappedToEdgeOrGrid: didSnap)
    }

    static func snapResize(
        proposedFrame: SpatialNodeFrame,
        nodeID: SpatialNodeID,
        siblingFrames: [SpatialNodeFrame],
        canvasBounds: CGSize,
        gridSize: Double = 12.0,
        edgeThreshold: Double = 9.0,
        bypassSnapping: Bool = false
    ) -> SpatialNodeFrame {
        var clamped = proposedFrame.clamped(for: nodeID)
        guard !bypassSnapping else { return clamped }

        let safeW = max(920.0, canvasBounds.width.isFinite ? canvasBounds.width : 1220.0)
        let safeH = max(520.0, (canvasBounds.height.isFinite ? canvasBounds.height : 740.0) - 62.0)
        let gutter = 14.0

        var rightTargets: [Double] = [safeW - gutter]
        var bottomTargets: [Double] = [safeH - gutter]
        for sibling in siblingFrames {
            rightTargets.append(sibling.x - gutter)
            rightTargets.append(sibling.x + sibling.width)
            bottomTargets.append(sibling.y - gutter)
            bottomTargets.append(sibling.y + sibling.height)
        }

        let currentRight = clamped.x + clamped.width
        if let bestRight = rightTargets.min(by: { abs($0 - currentRight) < abs($1 - currentRight) }),
           abs(bestRight - currentRight) <= edgeThreshold {
            clamped.width = bestRight - clamped.x
        } else {
            clamped.width = (clamped.width / gridSize).rounded() * gridSize
        }

        let currentBottom = clamped.y + clamped.height
        if let bestBottom = bottomTargets.min(by: { abs($0 - currentBottom) < abs($1 - currentBottom) }),
           abs(bestBottom - currentBottom) <= edgeThreshold {
            clamped.height = bestBottom - clamped.y
        } else {
            clamped.height = (clamped.height / gridSize).rounded() * gridSize
        }

        return clamped.clamped(for: nodeID)
    }
}

enum WorkspaceSplitArrangement: String, CaseIterable, Identifiable, Codable, Sendable {
    case screenTopTerminalBottom = "screen_top_terminal_bottom"
    case terminalTopScreenBottom = "terminal_top_screen_bottom"
    case screenLeftTerminalRight = "screen_left_terminal_right"
    case terminalLeftScreenRight = "terminal_left_terminal_right"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .screenTopTerminalBottom: return "Screen Top / Terminal Bottom"
        case .terminalTopScreenBottom: return "Terminal Top / Screen Bottom"
        case .screenLeftTerminalRight: return "Screen Left / Terminal Right"
        case .terminalLeftScreenRight: return "Terminal Left / Screen Right"
        }
    }

    var isHorizontal: Bool {
        self == .screenLeftTerminalRight || self == .terminalLeftScreenRight
    }

    var primaryIsScreen: Bool {
        self == .screenTopTerminalBottom || self == .screenLeftTerminalRight
    }
}

enum WorkspaceModuleID: String, CaseIterable, Identifiable, Codable, Sendable {
    case quickStatusStrip = "quick_status_strip"
    case permissionsBar = "permissions_bar"
    case screenAndTerminalSplit = "screen_and_terminal_split"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .quickStatusStrip: return "Control & Status Bar"
        case .permissionsBar: return "Permissions & Environment Strip"
        case .screenAndTerminalSplit: return "Screen & Terminal Split"
        }
    }
}

struct SavedWorkspaceLayoutProfile: Codable, Equatable, Identifiable, Sendable {
    let id: String
    var name: String
    let isBuiltIn: Bool
    var canvasMode: WorkspaceCanvasMode
    var canvasZoom: Double
    var canvasPanX: Double
    var canvasPanY: Double
    var spatialNodeFrames: [SpatialNodeID: SpatialNodeFrame]
    var spatialNodeOpacities: [SpatialNodeID: Double]
    var collapsedNodes: [SpatialNodeID]
    var lockedNodes: [SpatialNodeID]
    var arrangement: WorkspaceSplitArrangement
    var splitRatio: Double
    var isTerminalCollapsed: Bool
    var moduleOrder: [WorkspaceModuleID]
    var hiddenModules: [WorkspaceModuleID]
    var screenFloating: Bool
    var terminalFloating: Bool
    var screenAlwaysOnTop: Bool
    var screenOpacity: Double
    var terminalAlwaysOnTop: Bool
    var terminalOpacity: Double
    var themePreset: AppThemePreset
    var accentPalette: ThemeAccentPalette

    init(
        id: String,
        name: String,
        isBuiltIn: Bool,
        canvasMode: WorkspaceCanvasMode = .obsidianDesktop,
        canvasZoom: Double = 1.0,
        canvasPanX: Double = 0.0,
        canvasPanY: Double = 0.0,
        spatialNodeFrames: [SpatialNodeID: SpatialNodeFrame] = SpatialNodeFrame.defaultCanvasFrames,
        spatialNodeOpacities: [SpatialNodeID: Double] = [:],
        collapsedNodes: [SpatialNodeID] = [],
        lockedNodes: [SpatialNodeID] = [],
        arrangement: WorkspaceSplitArrangement,
        splitRatio: Double,
        isTerminalCollapsed: Bool,
        moduleOrder: [WorkspaceModuleID],
        hiddenModules: [WorkspaceModuleID],
        screenFloating: Bool,
        terminalFloating: Bool,
        screenAlwaysOnTop: Bool,
        screenOpacity: Double,
        terminalAlwaysOnTop: Bool,
        terminalOpacity: Double,
        themePreset: AppThemePreset,
        accentPalette: ThemeAccentPalette
    ) {
        self.id = id
        self.name = name
        self.isBuiltIn = isBuiltIn
        self.canvasMode = canvasMode
        self.canvasZoom = canvasZoom
        self.canvasPanX = canvasPanX
        self.canvasPanY = canvasPanY
        self.spatialNodeFrames = spatialNodeFrames
        self.spatialNodeOpacities = spatialNodeOpacities
        self.collapsedNodes = collapsedNodes
        self.lockedNodes = lockedNodes
        self.arrangement = arrangement
        self.splitRatio = splitRatio
        self.isTerminalCollapsed = isTerminalCollapsed
        self.moduleOrder = moduleOrder
        self.hiddenModules = hiddenModules
        self.screenFloating = screenFloating
        self.terminalFloating = terminalFloating
        self.screenAlwaysOnTop = screenAlwaysOnTop
        self.screenOpacity = screenOpacity
        self.terminalAlwaysOnTop = terminalAlwaysOnTop
        self.terminalOpacity = terminalOpacity
        self.themePreset = themePreset
        self.accentPalette = accentPalette
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        isBuiltIn = try c.decode(Bool.self, forKey: .isBuiltIn)
        canvasMode = try c.decodeIfPresent(WorkspaceCanvasMode.self, forKey: .canvasMode) ?? .obsidianDesktop
        canvasZoom = try c.decodeIfPresent(Double.self, forKey: .canvasZoom) ?? 1.0
        canvasPanX = try c.decodeIfPresent(Double.self, forKey: .canvasPanX) ?? 0.0
        canvasPanY = try c.decodeIfPresent(Double.self, forKey: .canvasPanY) ?? 0.0
        spatialNodeFrames = try c.decodeIfPresent([SpatialNodeID: SpatialNodeFrame].self, forKey: .spatialNodeFrames) ?? SpatialNodeFrame.defaultCanvasFrames
        spatialNodeOpacities = try c.decodeIfPresent([SpatialNodeID: Double].self, forKey: .spatialNodeOpacities) ?? [:]
        collapsedNodes = try c.decodeIfPresent([SpatialNodeID].self, forKey: .collapsedNodes) ?? []
        lockedNodes = try c.decodeIfPresent([SpatialNodeID].self, forKey: .lockedNodes) ?? []
        arrangement = try c.decode(WorkspaceSplitArrangement.self, forKey: .arrangement)
        splitRatio = try c.decode(Double.self, forKey: .splitRatio)
        isTerminalCollapsed = try c.decode(Bool.self, forKey: .isTerminalCollapsed)
        moduleOrder = try c.decode([WorkspaceModuleID].self, forKey: .moduleOrder)
        hiddenModules = try c.decode([WorkspaceModuleID].self, forKey: .hiddenModules)
        screenFloating = try c.decode(Bool.self, forKey: .screenFloating)
        terminalFloating = try c.decode(Bool.self, forKey: .terminalFloating)
        screenAlwaysOnTop = try c.decode(Bool.self, forKey: .screenAlwaysOnTop)
        screenOpacity = try c.decode(Double.self, forKey: .screenOpacity)
        terminalAlwaysOnTop = try c.decode(Bool.self, forKey: .terminalAlwaysOnTop)
        terminalOpacity = try c.decode(Double.self, forKey: .terminalOpacity)
        themePreset = try c.decode(AppThemePreset.self, forKey: .themePreset)
        accentPalette = try c.decode(ThemeAccentPalette.self, forKey: .accentPalette)
    }

    static let builtInProfiles: [SavedWorkspaceLayoutProfile] = [
        SavedWorkspaceLayoutProfile(
            id: "builtin.default_stack",
            name: "Obsidian Spatial",
            isBuiltIn: true,
            canvasMode: .obsidianDesktop,
            arrangement: .screenTopTerminalBottom,
            splitRatio: WorkspaceLayoutStore.defaultSplitRatio,
            isTerminalCollapsed: false,
            moduleOrder: WorkspaceModuleID.allCases,
            hiddenModules: [],
            screenFloating: false,
            terminalFloating: false,
            screenAlwaysOnTop: true,
            screenOpacity: 0.95,
            terminalAlwaysOnTop: true,
            terminalOpacity: 0.95,
            themePreset: .obsidianSpatial,
            accentPalette: .cyan
        ),
        SavedWorkspaceLayoutProfile(
            id: "builtin.classic_stack",
            name: "Classic 72/28 Split",
            isBuiltIn: true,
            canvasMode: .classicSplit,
            arrangement: .screenTopTerminalBottom,
            splitRatio: WorkspaceLayoutStore.defaultSplitRatio,
            isTerminalCollapsed: false,
            moduleOrder: WorkspaceModuleID.allCases,
            hiddenModules: [],
            screenFloating: false,
            terminalFloating: false,
            screenAlwaysOnTop: true,
            screenOpacity: 0.95,
            terminalAlwaysOnTop: true,
            terminalOpacity: 0.95,
            themePreset: .obsidianSpatial,
            accentPalette: .cyan
        ),
        SavedWorkspaceLayoutProfile(
            id: "builtin.side_by_side",
            name: "Side-by-Side",
            isBuiltIn: true,
            canvasMode: .classicSplit,
            arrangement: .screenLeftTerminalRight,
            splitRatio: 0.64,
            isTerminalCollapsed: false,
            moduleOrder: WorkspaceModuleID.allCases,
            hiddenModules: [],
            screenFloating: false,
            terminalFloating: false,
            screenAlwaysOnTop: true,
            screenOpacity: 0.95,
            terminalAlwaysOnTop: true,
            terminalOpacity: 0.95,
            themePreset: .emeraldOps,
            accentPalette: .emerald
        ),
        SavedWorkspaceLayoutProfile(
            id: "builtin.corner_pip_focus",
            name: "Corner PiP Focus",
            isBuiltIn: true,
            canvasMode: .obsidianDesktop,
            arrangement: .screenTopTerminalBottom,
            splitRatio: WorkspaceLayoutStore.defaultSplitRatio,
            isTerminalCollapsed: false,
            moduleOrder: WorkspaceModuleID.allCases,
            hiddenModules: [.permissionsBar],
            screenFloating: true,
            terminalFloating: true,
            screenAlwaysOnTop: true,
            screenOpacity: 0.92,
            terminalAlwaysOnTop: true,
            terminalOpacity: 0.92,
            themePreset: .oceanGlass,
            accentPalette: .teal
        )
    ]
}

@MainActor
final class WorkspaceLayoutStore: ObservableObject {
    nonisolated static let defaultSplitRatio: Double = 0.72
    nonisolated static let minimumSplitRatio: Double = 0.45
    nonisolated static let maximumSplitRatio: Double = 0.85
    nonisolated static let minimumCanvasZoom: Double = 0.65
    nonisolated static let maximumCanvasZoom: Double = 1.50

    static let canvasModeKey = "workspace.layout.canvasMode"
    static let didMigrateToObsidianDesktopKey = "workspace.layout.didMigrateToObsidianDesktopV1"
    static let canvasZoomKey = "workspace.layout.canvasZoom"
    static let canvasPanXKey = "workspace.layout.canvasPanX"
    static let canvasPanYKey = "workspace.layout.canvasPanY"
    static let spatialNodeFramesKey = "workspace.layout.spatialNodeFrames"
    static let openSpatialNodesKey = "workspace.layout.openSpatialNodes"
    static let nodeZOrderKey = "workspace.layout.nodeZOrder"
    static let spatialNodeOpacitiesKey = "workspace.layout.spatialNodeOpacities"
    static let collapsedNodesKey = "workspace.layout.collapsedNodes"
    static let lockedNodesKey = "workspace.layout.lockedNodes"
    static let hasCustomizedSpatialLayoutKey = "workspace.layout.hasCustomizedSpatialLayout"
    static let splitLeftFractionKey = "workspace.layout.splitLeftFraction"
    static let splitRightFractionKey = "workspace.layout.splitRightFraction"
    static let splitLeftBottomFractionKey = "workspace.layout.splitLeftBottomFraction"
    static let classicSplitMainFractionKey = "workspace.layout.classicSplitMainFraction"
    static let splitRightRailVisibleKey = "workspace.layout.splitRightRailVisible"
    static let arrangementKey = "workspace.layout.arrangement"
    static let splitRatioKey = "workspace.layout.splitRatio"
    static let terminalCollapsedKey = "workspace.layout.isTerminalCollapsed"
    static let moduleOrderKey = "workspace.layout.moduleOrder"
    static let hiddenModulesKey = "workspace.layout.hiddenModules"
    static let savedProfilesKey = "workspace.layout.savedProfiles"
    static let activeProfileIDKey = "workspace.layout.activeProfileID"

    static let shared = WorkspaceLayoutStore()

    private let defaults: UserDefaults

    @Published var canvasMode: WorkspaceCanvasMode {
        didSet { defaults.set(canvasMode.rawValue, forKey: Self.canvasModeKey) }
    }

    @Published var canvasZoom: Double {
        didSet {
            let clamped = Self.clampedCanvasZoom(canvasZoom)
            if clamped != canvasZoom {
                canvasZoom = clamped
                return
            }
            defaults.set(clamped, forKey: Self.canvasZoomKey)
        }
    }

    @Published var canvasPanX: Double {
        didSet { defaults.set(canvasPanX, forKey: Self.canvasPanXKey) }
    }

    @Published var canvasPanY: Double {
        didSet { defaults.set(canvasPanY, forKey: Self.canvasPanYKey) }
    }

    @Published var spatialNodeFrames: [SpatialNodeID: SpatialNodeFrame] {
        didSet {
            if let data = try? JSONEncoder().encode(spatialNodeFrames) {
                defaults.set(data, forKey: Self.spatialNodeFramesKey)
            }
        }
    }

    @Published var openSpatialNodes: Set<SpatialNodeID> {
        didSet {
            defaults.set(openSpatialNodes.map(\.rawValue).sorted(), forKey: Self.openSpatialNodesKey)
        }
    }

    @Published var nodeZOrder: [SpatialNodeID] {
        didSet {
            let sanitized = Self.sanitizeZOrder(nodeZOrder)
            if sanitized != nodeZOrder {
                nodeZOrder = sanitized
                return
            }
            defaults.set(sanitized.map(\.rawValue), forKey: Self.nodeZOrderKey)
        }
    }

    @Published var hasCustomizedSpatialLayout: Bool {
        didSet { defaults.set(hasCustomizedSpatialLayout, forKey: Self.hasCustomizedSpatialLayoutKey) }
    }

    @Published var spatialNodeOpacities: [SpatialNodeID: Double] {
        didSet {
            if let data = try? JSONEncoder().encode(spatialNodeOpacities) {
                defaults.set(data, forKey: Self.spatialNodeOpacitiesKey)
            }
        }
    }

    @Published var collapsedNodes: Set<SpatialNodeID> {
        didSet {
            defaults.set(collapsedNodes.map(\.rawValue).sorted(), forKey: Self.collapsedNodesKey)
        }
    }

    @Published var lockedNodes: Set<SpatialNodeID> {
        didSet {
            defaults.set(lockedNodes.map(\.rawValue).sorted(), forKey: Self.lockedNodesKey)
        }
    }

    @Published var maximizedNodeID: SpatialNodeID? = nil

    @Published var splitLeftColumnFraction: Double {
        didSet {
            let clamped = min(max(splitLeftColumnFraction, 0.16), 0.38)
            if clamped != splitLeftColumnFraction { splitLeftColumnFraction = clamped; return }
            defaults.set(clamped, forKey: Self.splitLeftFractionKey)
        }
    }

    @Published var splitRightColumnFraction: Double {
        didSet {
            let clamped = min(max(splitRightColumnFraction, 0.18), 0.42)
            if clamped != splitRightColumnFraction { splitRightColumnFraction = clamped; return }
            defaults.set(clamped, forKey: Self.splitRightFractionKey)
        }
    }

    @Published var splitLeftBottomFraction: Double {
        didSet {
            let clamped = min(max(splitLeftBottomFraction, 0.22), 0.65)
            if clamped != splitLeftBottomFraction { splitLeftBottomFraction = clamped; return }
            defaults.set(clamped, forKey: Self.splitLeftBottomFractionKey)
        }
    }

    @Published var classicSplitMainFraction: Double {
        didSet {
            let clamped = min(max(classicSplitMainFraction, 0.38), 0.78)
            if clamped != classicSplitMainFraction { classicSplitMainFraction = clamped; return }
            defaults.set(clamped, forKey: Self.classicSplitMainFractionKey)
        }
    }

    @Published var isSplitRightRailVisible: Bool {
        didSet { defaults.set(isSplitRightRailVisible, forKey: Self.splitRightRailVisibleKey) }
    }

    @Published var arrangement: WorkspaceSplitArrangement {
        didSet { defaults.set(arrangement.rawValue, forKey: Self.arrangementKey) }
    }

    @Published var splitRatio: Double {
        didSet {
            let clamped = Self.clampedSplitRatio(splitRatio)
            if clamped != splitRatio {
                splitRatio = clamped
                return
            }
            defaults.set(clamped, forKey: Self.splitRatioKey)
        }
    }

    @Published var isTerminalCollapsed: Bool {
        didSet { defaults.set(isTerminalCollapsed, forKey: Self.terminalCollapsedKey) }
    }

    @Published var moduleOrder: [WorkspaceModuleID] {
        didSet {
            let sanitized = Self.sanitizeModuleOrder(moduleOrder)
            if sanitized != moduleOrder {
                moduleOrder = sanitized
                return
            }
            defaults.set(sanitized.map(\.rawValue), forKey: Self.moduleOrderKey)
        }
    }

    @Published var hiddenModules: [WorkspaceModuleID] {
        didSet {
            // screenAndTerminalSplit cannot be completely hidden so workspace stays usable.
            let filtered = hiddenModules.filter { $0 != .screenAndTerminalSplit }
            if filtered != hiddenModules {
                hiddenModules = filtered
                return
            }
            defaults.set(filtered.map(\.rawValue), forKey: Self.hiddenModulesKey)
        }
    }

    @Published private(set) var customProfiles: [SavedWorkspaceLayoutProfile] {
        didSet {
            if let data = try? JSONEncoder().encode(customProfiles) {
                defaults.set(data, forKey: Self.savedProfilesKey)
            }
        }
    }

    @Published var activeProfileID: String {
        didSet { defaults.set(activeProfileID, forKey: Self.activeProfileIDKey) }
    }

    @Published var isEditingLayout: Bool = false
    var lastKnownViewportSize: CGSize?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if !defaults.bool(forKey: Self.didMigrateToObsidianDesktopKey) {
            self.canvasMode = .obsidianDesktop
            defaults.set(WorkspaceCanvasMode.obsidianDesktop.rawValue, forKey: Self.canvasModeKey)
            defaults.set(true, forKey: Self.didMigrateToObsidianDesktopKey)
        } else {
            self.canvasMode = defaults.string(forKey: Self.canvasModeKey)
                .flatMap(WorkspaceCanvasMode.init(rawValue:)) ?? .obsidianDesktop
        }

        if defaults.object(forKey: Self.canvasZoomKey) != nil {
            self.canvasZoom = Self.clampedCanvasZoom(defaults.double(forKey: Self.canvasZoomKey))
        } else {
            self.canvasZoom = 1.0
        }
        self.canvasPanX = defaults.object(forKey: Self.canvasPanXKey) != nil ? defaults.double(forKey: Self.canvasPanXKey) : 0
        self.canvasPanY = defaults.object(forKey: Self.canvasPanYKey) != nil ? defaults.double(forKey: Self.canvasPanYKey) : 0

        if let frameData = defaults.data(forKey: Self.spatialNodeFramesKey),
           let decodedFrames = try? JSONDecoder().decode([SpatialNodeID: SpatialNodeFrame].self, from: frameData),
           !decodedFrames.isEmpty {
            var merged = SpatialNodeFrame.defaultCanvasFrames
            for (nodeID, frame) in decodedFrames {
                merged[nodeID] = frame.clamped(for: nodeID)
            }
            self.spatialNodeFrames = merged
        } else {
            self.spatialNodeFrames = SpatialNodeFrame.defaultCanvasFrames
        }

        if let rawOpen = defaults.stringArray(forKey: Self.openSpatialNodesKey) {
            let decodedOpen = Set(rawOpen.compactMap(SpatialNodeID.init(rawValue:)))
            self.openSpatialNodes = decodedOpen.isEmpty ? Set(SpatialNodeID.defaultOpenNodes) : decodedOpen
        } else {
            self.openSpatialNodes = Set(SpatialNodeID.defaultOpenNodes)
        }

        let rawZOrder = defaults.stringArray(forKey: Self.nodeZOrderKey)?.compactMap(SpatialNodeID.init(rawValue:)) ?? SpatialNodeID.allCases
        self.nodeZOrder = Self.sanitizeZOrder(rawZOrder)
        self.hasCustomizedSpatialLayout = defaults.bool(forKey: Self.hasCustomizedSpatialLayoutKey)

        if let opData = defaults.data(forKey: Self.spatialNodeOpacitiesKey),
           let decodedOp = try? JSONDecoder().decode([SpatialNodeID: Double].self, from: opData) {
            self.spatialNodeOpacities = decodedOp.mapValues { min(max($0, 0.35), 1.0) }
        } else {
            self.spatialNodeOpacities = [:]
        }

        if let rawCollapsed = defaults.stringArray(forKey: Self.collapsedNodesKey) {
            self.collapsedNodes = Set(rawCollapsed.compactMap(SpatialNodeID.init(rawValue:)))
        } else {
            self.collapsedNodes = []
        }

        if let rawLocked = defaults.stringArray(forKey: Self.lockedNodesKey) {
            self.lockedNodes = Set(rawLocked.compactMap(SpatialNodeID.init(rawValue:)))
        } else {
            self.lockedNodes = []
        }

        self.splitLeftColumnFraction = defaults.object(forKey: Self.splitLeftFractionKey) != nil
            ? min(max(defaults.double(forKey: Self.splitLeftFractionKey), 0.16), 0.38)
            : 0.24
        self.splitRightColumnFraction = defaults.object(forKey: Self.splitRightFractionKey) != nil
            ? min(max(defaults.double(forKey: Self.splitRightFractionKey), 0.18), 0.42)
            : 0.27
        self.splitLeftBottomFraction = defaults.object(forKey: Self.splitLeftBottomFractionKey) != nil
            ? min(max(defaults.double(forKey: Self.splitLeftBottomFractionKey), 0.22), 0.65)
            : 0.38
        self.classicSplitMainFraction = defaults.object(forKey: Self.classicSplitMainFractionKey) != nil
            ? min(max(defaults.double(forKey: Self.classicSplitMainFractionKey), 0.38), 0.78)
            : 0.62
        self.isSplitRightRailVisible = defaults.object(forKey: Self.splitRightRailVisibleKey) != nil
            ? defaults.bool(forKey: Self.splitRightRailVisibleKey)
            : true

        self.arrangement = defaults.string(forKey: Self.arrangementKey)
            .flatMap(WorkspaceSplitArrangement.init(rawValue:)) ?? .screenTopTerminalBottom

        if defaults.object(forKey: Self.splitRatioKey) != nil {
            self.splitRatio = Self.clampedSplitRatio(defaults.double(forKey: Self.splitRatioKey))
        } else {
            self.splitRatio = Self.defaultSplitRatio
        }

        self.isTerminalCollapsed = defaults.bool(forKey: Self.terminalCollapsedKey)

        let rawOrder = defaults.stringArray(forKey: Self.moduleOrderKey)?.compactMap(WorkspaceModuleID.init(rawValue:)) ?? WorkspaceModuleID.allCases
        self.moduleOrder = Self.sanitizeModuleOrder(rawOrder)

        let rawHidden = defaults.stringArray(forKey: Self.hiddenModulesKey)?.compactMap(WorkspaceModuleID.init(rawValue:)) ?? []
        self.hiddenModules = rawHidden.filter { $0 != .screenAndTerminalSplit }

        if let data = defaults.data(forKey: Self.savedProfilesKey),
           let decoded = try? JSONDecoder().decode([SavedWorkspaceLayoutProfile].self, from: data) {
            self.customProfiles = decoded.filter { !$0.isBuiltIn }
        } else {
            self.customProfiles = []
        }

        self.activeProfileID = defaults.string(forKey: Self.activeProfileIDKey) ?? "builtin.default_stack"
    }

    var allProfiles: [SavedWorkspaceLayoutProfile] {
        SavedWorkspaceLayoutProfile.builtInProfiles + customProfiles
    }

    static func clampedSplitRatio(_ value: Double) -> Double {
        guard value.isFinite else { return defaultSplitRatio }
        return min(max(value, minimumSplitRatio), maximumSplitRatio)
    }

    static func clampedCanvasZoom(_ value: Double) -> Double {
        guard value.isFinite else { return 1.0 }
        return min(max(value, minimumCanvasZoom), maximumCanvasZoom)
    }

    private static func sanitizeZOrder(_ order: [SpatialNodeID]) -> [SpatialNodeID] {
        var result: [SpatialNodeID] = []
        for item in order where !result.contains(item) {
            result.append(item)
        }
        for item in SpatialNodeID.allCases where !result.contains(item) {
            result.append(item)
        }
        return result
    }

    func frame(for node: SpatialNodeID) -> SpatialNodeFrame {
        spatialNodeFrames[node] ?? SpatialNodeFrame.defaultCanvasFrames[node] ?? SpatialNodeFrame(x: 20, y: 20, width: 320, height: 220)
    }

    func setFrame(_ frame: SpatialNodeFrame, for node: SpatialNodeID, markCustomized: Bool = true) {
        spatialNodeFrames[node] = frame.clamped(for: node)
        if markCustomized && !hasCustomizedSpatialLayout {
            hasCustomizedSpatialLayout = true
        }
    }

    func isNodeOpen(_ node: SpatialNodeID) -> Bool {
        openSpatialNodes.contains(node)
    }

    func setNodeOpen(_ node: SpatialNodeID, isOpen: Bool) {
        if isOpen {
            openSpatialNodes.insert(node)
            bringToFront(node)
        } else {
            // Keep screenFeed open if it would leave the entire canvas blank, otherwise allow closing.
            if openSpatialNodes.count > 1 || node != .screenFeed {
                openSpatialNodes.remove(node)
            }
        }
    }

    func toggleNode(_ node: SpatialNodeID) {
        setNodeOpen(node, isOpen: !isNodeOpen(node))
    }

    func bringToFront(_ node: SpatialNodeID) {
        var updated = nodeZOrder.filter { $0 != node }
        updated.append(node)
        nodeZOrder = updated
    }

    func zIndex(for node: SpatialNodeID) -> Double {
        guard let idx = nodeZOrder.firstIndex(of: node) else { return 0 }
        // Keep secondary overlay windows slightly biased only when raised in z-order.
        return Double(idx)
    }

    func snapNodesToGrid(in viewportSize: CGSize? = nil) {
        let targetSize = viewportSize ?? lastKnownViewportSize
        if let targetSize, targetSize.width >= 600, targetSize.height >= 400 {
            spatialNodeFrames = SpatialNodeFrame.responsiveCanvasFrames(for: targetSize)
        } else {
            spatialNodeFrames = SpatialNodeFrame.defaultCanvasFrames
        }
        maximizedNodeID = nil
        canvasZoom = 1.0
        canvasPanX = 0.0
        canvasPanY = 0.0
        hasCustomizedSpatialLayout = false
    }

    func nodeOpacity(for nodeID: SpatialNodeID) -> Double {
        let raw = spatialNodeOpacities[nodeID] ?? 1.0
        return min(max(raw.isFinite ? raw : 1.0, 0.35), 1.0)
    }

    func setNodeOpacity(_ opacity: Double, for nodeID: SpatialNodeID) {
        let clamped = min(max(opacity.isFinite ? opacity : 1.0, 0.35), 1.0)
        spatialNodeOpacities[nodeID] = clamped
    }

    func isNodeCollapsed(_ nodeID: SpatialNodeID) -> Bool {
        collapsedNodes.contains(nodeID)
    }

    func toggleNodeCollapsed(_ nodeID: SpatialNodeID) {
        if collapsedNodes.contains(nodeID) {
            collapsedNodes.remove(nodeID)
        } else {
            collapsedNodes.insert(nodeID)
        }
    }

    func isNodeLocked(_ nodeID: SpatialNodeID) -> Bool {
        lockedNodes.contains(nodeID)
    }

    func toggleNodeLocked(_ nodeID: SpatialNodeID) {
        if lockedNodes.contains(nodeID) {
            lockedNodes.remove(nodeID)
        } else {
            lockedNodes.insert(nodeID)
        }
    }

    func toggleNodeMaximized(_ nodeID: SpatialNodeID) {
        if maximizedNodeID == nodeID {
            maximizedNodeID = nil
        } else {
            maximizedNodeID = nodeID
            collapsedNodes.remove(nodeID)
            openSpatialNodes.insert(nodeID)
            bringToFront(nodeID)
        }
    }

    func resetFrame(for nodeID: SpatialNodeID, in viewportSize: CGSize? = nil) {
        let size = viewportSize ?? lastKnownViewportSize
        let targetFrames = (size != nil && size!.width >= 600 && size!.height >= 400)
            ? SpatialNodeFrame.responsiveCanvasFrames(for: size!)
            : SpatialNodeFrame.defaultCanvasFrames
        if let reset = targetFrames[nodeID] {
            setFrame(reset, for: nodeID)
        }
    }

    func applySnapLayout(_ preset: SpatialSnapLayoutPreset, in viewportSize: CGSize? = nil) {
        let size = viewportSize ?? lastKnownViewportSize ?? CGSize(width: 1260, height: 820)
        let g = 14.0
        let totalW = max(920.0, size.width.isFinite ? size.width : 1260.0)
        let availH = max(520.0, (size.height.isFinite ? size.height : 820.0) - 62.0)

        var frames = SpatialNodeFrame.responsiveCanvasFrames(for: CGSize(width: totalW, height: availH + 62.0))
        switch preset {
        case .focus:
            let execW = min(max(240.0, (totalW * 0.22).rounded()), 300.0)
            let screenW = max(460.0, totalW - execW - 3.0 * g)
            let screenH = max(320.0, availH - 2.0 * g)
            frames[.executionStream] = SpatialNodeFrame(x: g, y: g, width: execW, height: screenH).clamped(for: .executionStream)
            frames[.screenFeed] = SpatialNodeFrame(x: g + execW + g, y: g, width: screenW, height: screenH).clamped(for: .screenFeed)
            openSpatialNodes = [.executionStream, .screenFeed]

        case .debug:
            let leftW = min(max(240.0, (totalW * 0.22).rounded()), 310.0)
            let rightW = min(max(300.0, (totalW * 0.30).rounded()), 420.0)
            let midW = max(340.0, totalW - leftW - rightW - 4.0 * g)
            let midTopH = max(240.0, ((availH - 3.0 * g) * 0.62).rounded())
            let midBotH = max(150.0, (availH - 3.0 * g) - midTopH)
            frames[.executionStream] = SpatialNodeFrame(x: g, y: g, width: leftW, height: availH - 2.0 * g).clamped(for: .executionStream)
            frames[.screenFeed] = SpatialNodeFrame(x: g + leftW + g, y: g, width: midW, height: midTopH).clamped(for: .screenFeed)
            frames[.terminal] = SpatialNodeFrame(x: g + leftW + g, y: g + midTopH + g, width: midW, height: midBotH).clamped(for: .terminal)
            frames[.projectsAndFiles] = SpatialNodeFrame(x: g + leftW + g + midW + g, y: g, width: rightW, height: availH - 2.0 * g).clamped(for: .projectsAndFiles)
            openSpatialNodes = [.executionStream, .screenFeed, .terminal, .projectsAndFiles]

        case .monitor:
            let rightW = min(max(260.0, (totalW * 0.30).rounded()), 380.0)
            let screenW = max(460.0, totalW - rightW - 3.0 * g)
            let halfH = max(220.0, ((availH - 3.0 * g) * 0.48).rounded())
            let botH = max(220.0, (availH - 3.0 * g) - halfH)
            frames[.screenFeed] = SpatialNodeFrame(x: g, y: g, width: screenW, height: availH - 2.0 * g).clamped(for: .screenFeed)
            frames[.governanceTelemetry] = SpatialNodeFrame(x: g + screenW + g, y: g, width: rightW, height: halfH).clamped(for: .governanceTelemetry)
            frames[.activityAndApprovals] = SpatialNodeFrame(x: g + screenW + g, y: g + halfH + g, width: rightW, height: botH).clamped(for: .activityAndApprovals)
            openSpatialNodes = [.screenFeed, .governanceTelemetry, .activityAndApprovals]

        case .fullGrid:
            let halfW = max(320.0, ((totalW - 3.0 * g) / 2.0).rounded())
            let rightW = max(320.0, totalW - halfW - 3.0 * g)
            let topH = max(220.0, ((availH - 3.0 * g) * 0.56).rounded())
            let botH = max(160.0, (availH - 3.0 * g) - topH)
            frames[.executionStream] = SpatialNodeFrame(x: g, y: g, width: halfW, height: topH).clamped(for: .executionStream)
            frames[.screenFeed] = SpatialNodeFrame(x: g + halfW + g, y: g, width: rightW, height: topH).clamped(for: .screenFeed)
            frames[.terminal] = SpatialNodeFrame(x: g, y: g + topH + g, width: halfW, height: botH).clamped(for: .terminal)
            frames[.governanceTelemetry] = SpatialNodeFrame(x: g + halfW + g, y: g + topH + g, width: rightW, height: botH).clamped(for: .governanceTelemetry)
            openSpatialNodes = [.executionStream, .screenFeed, .terminal, .governanceTelemetry]
        }

        spatialNodeFrames = frames
        collapsedNodes.removeAll()
        maximizedNodeID = nil
        canvasZoom = 1.0
        canvasPanX = 0.0
        canvasPanY = 0.0
        hasCustomizedSpatialLayout = true
    }

    func resetSplitColumnFractions() {
        splitLeftColumnFraction = 0.24
        splitRightColumnFraction = 0.27
        splitLeftBottomFraction = 0.38
        classicSplitMainFraction = 0.62
        splitRatio = Self.defaultSplitRatio
    }

    func autoFitIfNeeded(for viewportSize: CGSize) {
        guard viewportSize.width >= 600, viewportSize.height >= 400 else { return }
        lastKnownViewportSize = viewportSize
        if !hasCustomizedSpatialLayout {
            let fitted = SpatialNodeFrame.responsiveCanvasFrames(for: viewportSize)
            if fitted != spatialNodeFrames {
                spatialNodeFrames = fitted
            }
        }
    }

    private static func sanitizeModuleOrder(_ order: [WorkspaceModuleID]) -> [WorkspaceModuleID] {
        var result: [WorkspaceModuleID] = []
        for item in order where !result.contains(item) {
            result.append(item)
        }
        for item in WorkspaceModuleID.allCases where !result.contains(item) {
            result.append(item)
        }
        return result
    }

    func moveModule(_ module: WorkspaceModuleID, offset: Int) {
        guard let index = moduleOrder.firstIndex(of: module) else { return }
        let target = index + offset
        guard target >= 0 && target < moduleOrder.count else { return }
        var updated = moduleOrder
        let item = updated.remove(at: index)
        updated.insert(item, at: target)
        moduleOrder = updated
    }

    func isModuleVisible(_ module: WorkspaceModuleID) -> Bool {
        if module == .screenAndTerminalSplit { return true }
        return !hiddenModules.contains(module)
    }

    func setModuleVisible(_ module: WorkspaceModuleID, visible: Bool) {
        guard module != .screenAndTerminalSplit else { return }
        if visible {
            hiddenModules.removeAll { $0 == module }
        } else if !hiddenModules.contains(module) {
            hiddenModules.append(module)
        }
    }

    @discardableResult
    func saveCurrentLayout(
        named rawName: String,
        floatingController: FloatingViewportWindowController?,
        themeStore: ShermanStThemeStore
    ) -> SavedWorkspaceLayoutProfile? {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let profile = SavedWorkspaceLayoutProfile(
            id: "custom.\(UUID().uuidString.lowercased())",
            name: String(trimmed.prefix(40)),
            isBuiltIn: false,
            canvasMode: canvasMode,
            canvasZoom: canvasZoom,
            canvasPanX: canvasPanX,
            canvasPanY: canvasPanY,
            spatialNodeFrames: spatialNodeFrames,
            spatialNodeOpacities: spatialNodeOpacities,
            collapsedNodes: Array(collapsedNodes).sorted { $0.rawValue < $1.rawValue },
            lockedNodes: Array(lockedNodes).sorted { $0.rawValue < $1.rawValue },
            arrangement: arrangement,
            splitRatio: splitRatio,
            isTerminalCollapsed: isTerminalCollapsed,
            moduleOrder: moduleOrder,
            hiddenModules: hiddenModules,
            screenFloating: floatingController?.isScreenFloating ?? false,
            terminalFloating: floatingController?.isTerminalFloating ?? false,
            screenAlwaysOnTop: floatingController?.screenAlwaysOnTop ?? true,
            screenOpacity: floatingController?.screenOpacity ?? FloatingViewportPreferences.defaultOpacity,
            terminalAlwaysOnTop: floatingController?.terminalAlwaysOnTop ?? true,
            terminalOpacity: floatingController?.terminalOpacity ?? FloatingViewportPreferences.defaultOpacity,
            themePreset: themeStore.themePreset,
            accentPalette: themeStore.accentPalette
        )
        customProfiles.removeAll { $0.name.caseInsensitiveCompare(profile.name) == .orderedSame }
        customProfiles.append(profile)
        activeProfileID = profile.id
        return profile
    }

    func applyProfile(
        _ profile: SavedWorkspaceLayoutProfile,
        floatingController: FloatingViewportWindowController?,
        themeStore: ShermanStThemeStore
    ) {
        canvasMode = profile.canvasMode
        canvasZoom = Self.clampedCanvasZoom(profile.canvasZoom)
        canvasPanX = profile.canvasPanX
        canvasPanY = profile.canvasPanY
        spatialNodeFrames = profile.spatialNodeFrames
        spatialNodeOpacities = profile.spatialNodeOpacities
        collapsedNodes = Set(profile.collapsedNodes)
        lockedNodes = Set(profile.lockedNodes)
        maximizedNodeID = nil
        arrangement = profile.arrangement
        splitRatio = Self.clampedSplitRatio(profile.splitRatio)
        isTerminalCollapsed = profile.isTerminalCollapsed
        moduleOrder = Self.sanitizeModuleOrder(profile.moduleOrder)
        hiddenModules = profile.hiddenModules.filter { $0 != .screenAndTerminalSplit }
        themeStore.themePreset = profile.themePreset
        themeStore.accentPalette = profile.accentPalette

        if let floatingController {
            floatingController.screenAlwaysOnTop = profile.screenAlwaysOnTop
            floatingController.screenOpacity = profile.screenOpacity
            floatingController.terminalAlwaysOnTop = profile.terminalAlwaysOnTop
            floatingController.terminalOpacity = profile.terminalOpacity
            if profile.screenFloating {
                floatingController.floatScreen()
            } else {
                floatingController.dockScreen()
            }
            if profile.terminalFloating {
                floatingController.floatTerminal()
            } else {
                floatingController.dockTerminal()
            }
        }
        activeProfileID = profile.id
    }

    func deleteCustomProfile(id: String) {
        customProfiles.removeAll { $0.id == id }
        if activeProfileID == id {
            activeProfileID = "builtin.default_stack"
        }
    }

    func resetToDefault(
        floatingController: FloatingViewportWindowController?,
        themeStore: ShermanStThemeStore
    ) {
        if let defaultProfile = SavedWorkspaceLayoutProfile.builtInProfiles.first {
            applyProfile(defaultProfile, floatingController: floatingController, themeStore: themeStore)
        }
    }
}
