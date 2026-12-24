import AppKit
import Foundation
import ShermanStCore
import SwiftUI

enum ShermanAppKind: String, CaseIterable, Identifiable, Codable, Sendable {
    // Core & Utility Singleton Sherman Apps
    case executionMatrix = "execution_matrix"
    case liveScreenFeed = "live_screen_feed"
    case structuredTerminal = "structured_terminal"
    case governanceTelemetry = "governance_telemetry"
    case activityLog = "activity_log"
    case approvals = "approvals"
    case accessControl = "access_control"
    case projectsAndFiles = "projects_and_files"
    case vmAndDisplayStudio = "vm_and_display_studio"
    case securityMonitor = "security_monitor"
    case promptTestBench = "prompt_test_bench"
    case quickSettings = "quick_settings"
    case atmosphere = "atmosphere"
    case documentationHub = "documentation_hub"
    case assistant = "assistant"
    case settings = "settings"

    // Multi-Instance Document Sherman Apps
    case runReplay = "run_replay"
    case runInspector = "run_inspector"
    case artifactPreview = "artifact_preview"

    var id: String { rawValue }

    static let pinnedDockGroups: [[ShermanAppKind]] = [
        // 1. Live Workspace & Execution
        [.liveScreenFeed, .structuredTerminal, .executionMatrix, .projectsAndFiles],
        // 2. Supervision & Security
        [.approvals, .securityMonitor, .accessControl, .activityLog, .governanceTelemetry],
        // 3. Compute, Testing & Docs
        [.vmAndDisplayStudio, .promptTestBench, .documentationHub],
        // 4. System & Customization
        [.quickSettings, .atmosphere, .assistant, .settings]
    ]

    static let pinnedDockApps: [ShermanAppKind] = pinnedDockGroups.flatMap { $0 }

    var isSingleton: Bool {
        switch self {
        case .runReplay, .runInspector, .artifactPreview:
            return false
        default:
            return true
        }
    }

    var title: String {
        switch self {
        case .executionMatrix: return "Execution Matrix"
        case .liveScreenFeed: return "Live Screen Feed"
        case .structuredTerminal: return "Structured Terminal"
        case .governanceTelemetry: return "Governance & Telemetry"
        case .activityLog: return "Activity Log"
        case .approvals: return "Approvals"
        case .accessControl: return "Access Control"
        case .projectsAndFiles: return "Projects & Files"
        case .vmAndDisplayStudio: return "VM, SSH & Display Studio"
        case .securityMonitor: return "Security Monitor"
        case .promptTestBench: return "Prompt & Test Bench"
        case .quickSettings: return "Quick Settings"
        case .atmosphere: return "Atmosphere"
        case .documentationHub: return "Documentation Hub"
        case .assistant: return "Assistant"
        case .settings: return "Settings"
        case .runReplay: return "Run Replay"
        case .runInspector: return "Run Inspector"
        case .artifactPreview: return "Artifact Preview"
        }
    }

    var symbolName: String {
        switch self {
        case .executionMatrix: return "waveform.path.ecg"
        case .liveScreenFeed: return "display"
        case .structuredTerminal: return "terminal.fill"
        case .governanceTelemetry: return "gauge.with.dots.needle.67percent"
        case .activityLog: return "list.bullet.rectangle.portrait"
        case .approvals: return "checkmark.shield.fill"
        case .accessControl: return "folder.badge.gearshape"
        case .projectsAndFiles: return "folder.fill.badge.gearshape"
        case .vmAndDisplayStudio: return "macpro.gen3"
        case .securityMonitor: return "shield.lefthalf.filled"
        case .promptTestBench: return "text.badge.checkmark"
        case .quickSettings: return "slider.horizontal.3"
        case .atmosphere: return "sparkles"
        case .documentationHub: return "book.pages.fill"
        case .assistant: return "sparkles.rectangle.stack"
        case .settings: return "gearshape.fill"
        case .runReplay: return "play.rectangle.fill"
        case .runInspector: return "doc.text.magnifyingglass"
        case .artifactPreview: return "eye.fill"
        }
    }

    var accentColor: Color {
        switch self {
        case .executionMatrix: return ObsidianPalette.cyan
        case .liveScreenFeed: return ObsidianPalette.cyan
        case .structuredTerminal: return ObsidianPalette.teal
        case .governanceTelemetry: return ObsidianPalette.emerald
        case .activityLog: return Color(red: 0.44, green: 0.68, blue: 0.98)
        case .approvals: return ObsidianPalette.amber
        case .accessControl: return ObsidianPalette.emerald
        case .projectsAndFiles: return ObsidianPalette.teal
        case .vmAndDisplayStudio: return Color(red: 0.56, green: 0.50, blue: 0.98)
        case .securityMonitor: return ObsidianPalette.crimson
        case .promptTestBench: return Color(red: 0.38, green: 0.78, blue: 0.96)
        case .quickSettings: return ObsidianPalette.cyan
        case .atmosphere: return ObsidianPalette.cyan
        case .documentationHub: return ObsidianPalette.cyan
        case .assistant: return ObsidianPalette.cyan
        case .settings: return Color(red: 0.62, green: 0.68, blue: 0.78)
        case .runReplay: return ObsidianPalette.amber
        case .runInspector: return ObsidianPalette.cyan
        case .artifactPreview: return ObsidianPalette.teal
        }
    }

    var defaultSize: CGSize {
        switch self {
        case .executionMatrix: return CGSize(width: 380, height: 580)
        case .liveScreenFeed: return CGSize(width: 680, height: 460)
        case .structuredTerminal: return CGSize(width: 680, height: 300)
        case .governanceTelemetry: return CGSize(width: 400, height: 560)
        case .activityLog: return CGSize(width: 740, height: 480)
        case .approvals: return CGSize(width: 640, height: 520)
        case .accessControl: return CGSize(width: 840, height: 580)
        case .projectsAndFiles: return CGSize(width: 880, height: 580)
        case .vmAndDisplayStudio: return CGSize(width: 840, height: 580)
        case .securityMonitor: return CGSize(width: 760, height: 520)
        case .promptTestBench: return CGSize(width: 760, height: 540)
        case .quickSettings: return CGSize(width: 560, height: 640)
        case .atmosphere: return CGSize(width: 620, height: 580)
        case .documentationHub: return CGSize(width: 920, height: 620)
        case .assistant: return CGSize(width: 680, height: 640)
        case .settings: return CGSize(width: 1060, height: 700)
        case .runReplay: return CGSize(width: 720, height: 520)
        case .runInspector: return CGSize(width: 740, height: 540)
        case .artifactPreview: return CGSize(width: 660, height: 520)
        }
    }

    var minimumSize: CGSize {
        switch self {
        case .executionMatrix:
            return CGSize(width: 280, height: 240)
        case .governanceTelemetry:
            return CGSize(width: 360, height: 460)
        case .structuredTerminal:
            return CGSize(width: 380, height: 190)
        case .liveScreenFeed:
            return CGSize(width: 380, height: 260)
        case .quickSettings:
            return CGSize(width: 500, height: 520)
        case .atmosphere:
            return CGSize(width: 520, height: 480)
        case .artifactPreview:
            return CGSize(width: 500, height: 380)
        case .approvals:
            return CGSize(width: 560, height: 420)
        case .activityLog, .runReplay:
            return CGSize(width: 580, height: 360)
        case .runInspector:
            return CGSize(width: 600, height: 440)
        case .securityMonitor:
            return CGSize(width: 640, height: 420)
        case .promptTestBench:
            return CGSize(width: 640, height: 440)
        case .vmAndDisplayStudio:
            return CGSize(width: 700, height: 460)
        case .accessControl:
            return CGSize(width: 720, height: 460)
        case .projectsAndFiles:
            return CGSize(width: 540, height: 340)
        case .documentationHub:
            return CGSize(width: 740, height: 480)
        case .assistant:
            return CGSize(width: 480, height: 420)
        case .settings:
            return CGSize(width: 880, height: 560)
        }
    }
}

struct DesktopRunReference: Codable, Equatable, Hashable, Sendable {
    let projectID: String
    let projectSlug: String
    let projectName: String
    let runID: String
    let runFolderName: String
    var runTitle: String
}

struct DesktopWindowInstance: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let appKind: ShermanAppKind
    var title: String
    var subtitle: String?
    var frame: SpatialNodeFrame
    var savedNormalFrame: SpatialNodeFrame?
    var isMinimized: Bool
    var isZoomed: Bool
    var isShaded: Bool
    var isLocked: Bool
    var opacity: Double
    var zIndex: Int
    var runRef: DesktopRunReference?
    var artifactRelativePath: String?

    enum CodingKeys: String, CodingKey {
        case id
        case appKind
        case title
        case subtitle
        case frame
        case savedNormalFrame
        case isMinimized
        case isZoomed
        case isShaded
        case isLocked
        case opacity
        case zIndex
        case runRef
        case artifactRelativePath
    }

    init(
        id: UUID = UUID(),
        appKind: ShermanAppKind,
        title: String? = nil,
        subtitle: String? = nil,
        frame: SpatialNodeFrame,
        savedNormalFrame: SpatialNodeFrame? = nil,
        isMinimized: Bool = false,
        isZoomed: Bool = false,
        isShaded: Bool = false,
        isLocked: Bool = false,
        opacity: Double = 0.96,
        zIndex: Int = 1,
        runRef: DesktopRunReference? = nil,
        artifactRelativePath: String? = nil
    ) {
        self.id = id
        self.appKind = appKind
        self.title = title ?? appKind.title
        self.subtitle = subtitle
        self.frame = frame
        self.savedNormalFrame = savedNormalFrame
        self.isMinimized = isMinimized
        self.isZoomed = isZoomed
        self.isShaded = isShaded
        self.isLocked = isLocked
        self.opacity = min(max(opacity, 0.35), 1.0)
        self.zIndex = zIndex
        self.runRef = runRef
        self.artifactRelativePath = artifactRelativePath
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(UUID.self, forKey: .id)
        self.appKind = try container.decode(ShermanAppKind.self, forKey: .appKind)
        self.title = try container.decode(String.self, forKey: .title)
        self.subtitle = try container.decodeIfPresent(String.self, forKey: .subtitle)
        self.frame = try container.decode(SpatialNodeFrame.self, forKey: .frame)
        self.savedNormalFrame = try container.decodeIfPresent(SpatialNodeFrame.self, forKey: .savedNormalFrame)
        self.isMinimized = try container.decodeIfPresent(Bool.self, forKey: .isMinimized) ?? false
        self.isZoomed = try container.decodeIfPresent(Bool.self, forKey: .isZoomed) ?? false
        self.isShaded = try container.decodeIfPresent(Bool.self, forKey: .isShaded) ?? false
        self.isLocked = try container.decodeIfPresent(Bool.self, forKey: .isLocked) ?? false
        let decodedOpacity = try container.decodeIfPresent(Double.self, forKey: .opacity) ?? 0.96
        self.opacity = min(max(decodedOpacity, 0.35), 1.0)
        self.zIndex = try container.decodeIfPresent(Int.self, forKey: .zIndex) ?? 1
        self.runRef = try container.decodeIfPresent(DesktopRunReference.self, forKey: .runRef)
        self.artifactRelativePath = try container.decodeIfPresent(String.self, forKey: .artifactRelativePath)
    }
}

enum DesktopTileEdge: String, Sendable {
    case left
    case right
}

enum DesktopTileZoneKind: String, Equatable, Sendable {
    case left
    case right
    case zoom
}

struct DesktopTileZone: Equatable, Sendable {
    let kind: DesktopTileZoneKind
    let frame: SpatialNodeFrame
}

enum ObsidianDesktopLayoutPreset: String, CaseIterable, Identifiable, Codable, Sendable {
    case shermanDefault = "preset.sherman_default"
    case guiSupervision = "preset.gui_supervision"
    case assistantFocus = "preset.assistant_focus"
    case remoteOps = "preset.remote_ops"
    case allInOneCommand = "preset.all_in_one_command"
    case coding = "preset.coding"
    case securityAudit = "preset.security_audit"
    case runReview = "preset.run_review"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .shermanDefault: return "Sherman Default"
        case .guiSupervision: return "GUI Supervision"
        case .assistantFocus: return "Assistant Focus"
        case .remoteOps: return "Remote Ops"
        case .allInOneCommand: return "All-In-One Command"
        case .coding: return "Coding"
        case .securityAudit: return "Security Audit"
        case .runReview: return "Run Review"
        }
    }

    var symbolName: String {
        switch self {
        case .shermanDefault: return "macwindow.on.rectangle"
        case .guiSupervision: return "display.and.arrow.down"
        case .assistantFocus: return "sparkles.rectangle.stack"
        case .remoteOps: return "network.badge.shield.half.filled"
        case .allInOneCommand: return "square.grid.2x2"
        case .coding: return "chevron.left.forwardslash.chevron.right"
        case .securityAudit: return "lock.shield"
        case .runReview: return "play.rectangle.on.rectangle"
        }
    }
}

struct SavedObsidianDesktopLayout: Codable, Identifiable, Equatable, Sendable {
    let id: String
    var name: String
    var description: String?
    var windows: [DesktopWindowInstance]
    var createdAt: Date
    var updatedAt: Date?
}

/// High-frequency transient drag/resize state decoupled from `ObsidianDesktopStore`
/// so moving or resizing one window never triggers redraws of sibling windows, the Dock, or Menu Bar.
@MainActor
final class DesktopWindowInteractionModel: ObservableObject {
    @Published var activeDragWindowID: UUID? = nil
    @Published var transientFrame: SpatialNodeFrame? = nil
    @Published var liveDropZonePreview: DesktopTileZone? = nil

    func beginOrUpdate(windowID: UUID, frame: SpatialNodeFrame, dropZone: DesktopTileZone? = nil) {
        activeDragWindowID = windowID
        transientFrame = frame
        liveDropZonePreview = dropZone
    }

    func clear() {
        activeDragWindowID = nil
        transientFrame = nil
        liveDropZonePreview = nil
    }
}

enum DesktopSnapEngine {
    static let headerHeight: Double = 36.0

    static func clampedFrame(
        _ frame: SpatialNodeFrame,
        for kind: ShermanAppKind,
        in bounds: CGSize
    ) -> SpatialNodeFrame {
        let minSz = kind.minimumSize
        let actualW = bounds.width.isFinite && bounds.width > 120 ? bounds.width : 1260.0
        let actualH = bounds.height.isFinite && bounds.height > 120 ? bounds.height : 740.0
        let maxW = max(240.0, actualW - 16.0)
        let maxH = max(180.0, actualH - 16.0)
        let effectiveMinW = min(minSz.width, maxW)
        let effectiveMinH = min(minSz.height, maxH)
        let width = min(max(frame.width, effectiveMinW), maxW)
        let height = min(max(frame.height, effectiveMinH), maxH)
        let x = min(max(frame.x, 8.0), max(8.0, actualW - width - 8.0))
        let y = min(max(frame.y, 8.0), max(8.0, actualH - height - 8.0))
        return SpatialNodeFrame(x: x, y: y, width: width, height: height)
    }

    static func tiledFrame(edge: DesktopTileEdge, in bounds: CGSize, gutter: Double = 10.0) -> SpatialNodeFrame {
        let safeW = max(640.0, bounds.width.isFinite ? bounds.width : 1260.0)
        let safeH = max(420.0, bounds.height.isFinite ? bounds.height : 740.0)
        let halfW = ((safeW - 3.0 * gutter) / 2.0).rounded()
        switch edge {
        case .left:
            return SpatialNodeFrame(x: gutter, y: gutter, width: halfW, height: safeH - 2.0 * gutter)
        case .right:
            return SpatialNodeFrame(x: gutter + halfW + gutter, y: gutter, width: safeW - (gutter + halfW + 2.0 * gutter), height: safeH - 2.0 * gutter)
        }
    }

    static func zoomedFrame(in bounds: CGSize, gutter: Double = 10.0) -> SpatialNodeFrame {
        let safeW = max(640.0, bounds.width.isFinite ? bounds.width : 1260.0)
        let safeH = max(420.0, bounds.height.isFinite ? bounds.height : 740.0)
        return SpatialNodeFrame(x: gutter, y: gutter, width: safeW - 2.0 * gutter, height: safeH - 2.0 * gutter)
    }

    static func detectEdgeDropZone(
        cursorPoint: CGPoint?,
        proposedOrigin: CGPoint,
        proposedWidth: Double,
        in bounds: CGSize
    ) -> DesktopTileZone? {
        let safeW = max(640.0, bounds.width.isFinite ? bounds.width : 1260.0)
        if let cursor = cursorPoint {
            if cursor.x <= 12.0 {
                return DesktopTileZone(kind: .left, frame: tiledFrame(edge: .left, in: bounds))
            }
            if cursor.x >= safeW - 12.0 {
                return DesktopTileZone(kind: .right, frame: tiledFrame(edge: .right, in: bounds))
            }
            if cursor.y <= 10.0 {
                return DesktopTileZone(kind: .zoom, frame: zoomedFrame(in: bounds))
            }
        }
        if proposedOrigin.x <= 6.0 {
            return DesktopTileZone(kind: .left, frame: tiledFrame(edge: .left, in: bounds))
        }
        if proposedOrigin.x + proposedWidth >= safeW - 6.0 {
            return DesktopTileZone(kind: .right, frame: tiledFrame(edge: .right, in: bounds))
        }
        if proposedOrigin.y <= 6.0 {
            return DesktopTileZone(kind: .zoom, frame: zoomedFrame(in: bounds))
        }
        return nil
    }
}

/// Manages the Obsidian macOS Desktop window collection, z-ordering, presets,
/// persistent per-app frame/opacity memory, editable custom layouts, Spotlight/Mission Control
/// overlays, and multi-instance Run Review & Artifact Preview document windows (, ).
@MainActor
final class ObsidianDesktopStore: ObservableObject {
    static let windowsDefaultsKey = "obsidianDesktop.windows.v1"
    static let activePresetDefaultsKey = "obsidianDesktop.activePresetID.v1"
    static let customLayoutsDefaultsKey = "obsidianDesktop.customLayouts.v1"
    static let rememberedFramesDefaultsKey = "obsidianDesktop.rememberedFrames.v1"
    static let rememberedOpacitiesDefaultsKey = "obsidianDesktop.rememberedOpacities.v1"

    @Published private(set) var windows: [DesktopWindowInstance]
    @Published private(set) var focusedWindowID: UUID?
    @Published var isSpotlightOpen: Bool = false
    @Published var isMissionControlOpen: Bool = false
    @Published var isAboutPresented: Bool = false
    @Published var requestedSettingsSection: SettingsSection = .desktopAppearance
    @Published var requestedStudioTab: VMStudioMainTab? = nil
    @Published private(set) var customLayouts: [SavedObsidianDesktopLayout]
    @Published private(set) var activePresetID: String
    @Published private(set) var rememberedFrames: [String: SpatialNodeFrame]
    @Published private(set) var rememberedOpacities: [String: Double]

    var desktopBounds: CGSize = CGSize(width: 1260, height: 740)

    private let defaults: UserDefaults
    private var topZIndex: Int = 1

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults

        if let rawPreset = defaults.string(forKey: Self.activePresetDefaultsKey), !rawPreset.isEmpty {
            self.activePresetID = rawPreset
        } else {
            self.activePresetID = ObsidianDesktopLayoutPreset.shermanDefault.rawValue
        }

        if let data = defaults.data(forKey: Self.customLayoutsDefaultsKey),
           let decoded = try? JSONDecoder().decode([SavedObsidianDesktopLayout].self, from: data) {
            self.customLayouts = decoded
        } else {
            self.customLayouts = []
        }

        if let data = defaults.data(forKey: Self.rememberedFramesDefaultsKey),
           let decoded = try? JSONDecoder().decode([String: SpatialNodeFrame].self, from: data) {
            self.rememberedFrames = decoded
        } else {
            self.rememberedFrames = [:]
        }

        if let data = defaults.data(forKey: Self.rememberedOpacitiesDefaultsKey),
           let decoded = try? JSONDecoder().decode([String: Double].self, from: data) {
            self.rememberedOpacities = decoded
        } else {
            self.rememberedOpacities = [:]
        }

        if let data = defaults.data(forKey: Self.windowsDefaultsKey),
           let decoded = try? JSONDecoder().decode([DesktopWindowInstance].self, from: data),
           !decoded.isEmpty {
            self.windows = decoded
            let maxZ = decoded.map(\.zIndex).max() ?? 1
            self.topZIndex = maxZ
            self.focusedWindowID = decoded.filter { !$0.isMinimized }.max(by: { $0.zIndex < $1.zIndex })?.id
        } else {
            let initial = Self.buildPresetWindows(.shermanDefault, in: CGSize(width: 1260, height: 740))
            self.windows = initial
            self.topZIndex = initial.map(\.zIndex).max() ?? 1
            self.focusedWindowID = initial.first(where: { $0.appKind == .liveScreenFeed })?.id ?? initial.last?.id
        }
    }

    var focusedWindow: DesktopWindowInstance? {
        guard let focusedWindowID else { return nil }
        return windows.first(where: { $0.id == focusedWindowID && !$0.isMinimized })
    }

    var openVisibleWindows: [DesktopWindowInstance] {
        windows.filter { !$0.isMinimized }.sorted { $0.zIndex < $1.zIndex }
    }

    var dynamicDockWindows: [DesktopWindowInstance] {
        windows.filter { !$0.appKind.isSingleton || $0.isMinimized }
            .sorted { a, b in
                if a.appKind.isSingleton != b.appKind.isSingleton {
                    return !a.appKind.isSingleton
                }
                return a.title.localizedCaseInsensitiveCompare(b.title) == .orderedAscending
            }
    }

    func isAppOpen(_ kind: ShermanAppKind) -> Bool {
        windows.contains(where: { $0.appKind == kind })
    }

    // MARK: - Open & Focus

    @discardableResult
    func openOrFocusApp(_ kind: ShermanAppKind) -> DesktopWindowInstance {
        if kind.isSingleton, let idx = windows.firstIndex(where: { $0.appKind == kind }) {
            if windows[idx].isMinimized {
                windows[idx].isMinimized = false
            }
            focusWindow(id: windows[idx].id)
            return windows[idx]
        }

        let size = kind.defaultSize
        let offset = Double(windows.count % 7) * 26.0
        let rawOriginX = max(16.0, ((desktopBounds.width - size.width) / 2.0).rounded() + offset - 60.0)
        let rawOriginY = max(16.0, ((desktopBounds.height - size.height) / 2.0).rounded() + offset - 40.0)
        let preferredFrame = rememberedFrames[kind.rawValue]
            ?? SpatialNodeFrame(x: rawOriginX, y: rawOriginY, width: size.width, height: size.height)
        let frame = DesktopSnapEngine.clampedFrame(
            preferredFrame,
            for: kind,
            in: desktopBounds
        )
        let restoredOpacity = min(max(rememberedOpacities[kind.rawValue] ?? 0.96, 0.35), 1.0)
        topZIndex += 1
        let created = DesktopWindowInstance(
            appKind: kind,
            title: kind.title,
            frame: frame,
            opacity: restoredOpacity,
            zIndex: topZIndex
        )
        windows.append(created)
        focusedWindowID = created.id
        isMissionControlOpen = false
        rememberSingletonState(for: created)
        persistWindows()
        return created
    }

    static let accessTabDidChangeNotification = Notification.Name("ShermanSt.accessTabDidChange")

    func openSettings(section: SettingsSection) {
        requestedSettingsSection = section
        _ = openOrFocusApp(.settings)
    }

    func openAccess(tabRaw: String) {
        _ = openOrFocusApp(.accessControl)
        NotificationCenter.default.post(
            name: Self.accessTabDidChangeNotification,
            object: nil,
            userInfo: ["tabRaw": tabRaw]
        )
    }

    func navigate(to target: AssistantNavigationTarget) {
        switch target {
        case .terminal:
            _ = openOrFocusApp(.structuredTerminal)
        case .feed:
            _ = openOrFocusApp(.liveScreenFeed)
        case .telemetry:
            _ = openOrFocusApp(.governanceTelemetry)
        case .files, .projects:
            _ = openOrFocusApp(.projectsAndFiles)
        case .approvals:
            _ = openOrFocusApp(.approvals)
        case .connections, .settingsConnections:
            openSettings(section: .connection)
        case .matrix:
            _ = openOrFocusApp(.executionMatrix)
        case .assistant:
            _ = openOrFocusApp(.assistant)
        case .settings, .settingsAppearance:
            openSettings(section: .desktopAppearance)
        case .settingsBackups:
            openSettings(section: .backupAndTransfer)
        case .settingsAccess, .settingsProfiles:
            openAccess(tabRaw: "Folders & Drives")
        case .settingsAllowedApps:
            openAccess(tabRaw: "Allowed Apps")
        case .settingsShell:
            openSettings(section: .terminalSupervision)
        case .settingsGUI, .settingsScreen:
            openSettings(section: .guiAndVM)
        case .settingsAssistant:
            openSettings(section: .assistantSettings)
        case .settingsAtmosphere:
            _ = openOrFocusApp(.atmosphere)
        case .settingsShortcuts:
            openSettings(section: .miniHUDAndSecurity)
        case .settingsLayouts:
            openSettings(section: .layouts)
        case .settingsUpdates:
            openSettings(section: .updates)
        case .activity:
            _ = openOrFocusApp(.activityLog)
        case .security:
            _ = openOrFocusApp(.securityMonitor)
        case .docs:
            _ = openOrFocusApp(.documentationHub)
        case .readiness:
            NotificationCenter.default.post(name: SpatialCommandNotifications.openStartupReadiness, object: nil)
        case .mission:
            isMissionControlOpen.toggle()
        case .spotlight:
            isSpotlightOpen.toggle()
        case .mini:
            MiniAssistantWindowController.shared.toggle()
        case .hud:
            break
        case .close:
            if let id = focusedWindowID {
                closeWindow(id: id)
            }
        case .closeAll:
            closeAllWindows()
        case .minimize:
            if let id = focusedWindowID {
                minimizeWindow(id: id)
            }
        case .tileLeft:
            if let id = focusedWindowID {
                tileWindow(id: id, edge: .left, desktopBounds: desktopBounds)
            }
        case .tileRight:
            if let id = focusedWindowID {
                tileWindow(id: id, edge: .right, desktopBounds: desktopBounds)
            }
        case .center:
            if let id = focusedWindowID {
                centerWindow(id: id, desktopBounds: desktopBounds)
            }
        case .zoom:
            if let id = focusedWindowID {
                toggleZoomWindow(id: id, desktopBounds: desktopBounds)
            }
        }
    }

    func openStudio(tab: VMStudioMainTab) {
        requestedStudioTab = tab
        _ = openOrFocusApp(.vmAndDisplayStudio)
    }

    @discardableResult
    func openRunReplay(project: ShermanProject, run: ShermanRun) -> DesktopWindowInstance {
        openRunDocumentWindow(kind: .runReplay, project: project, run: run, edgeHint: .left)
    }

    @discardableResult
    func openRunInspector(project: ShermanProject, run: ShermanRun) -> DesktopWindowInstance {
        openRunDocumentWindow(kind: .runInspector, project: project, run: run, edgeHint: .right)
    }

    func openRunReviewPair(project: ShermanProject, run: ShermanRun) {
        let replay = openRunReplay(project: project, run: run)
        let inspector = openRunInspector(project: project, run: run)
        tileWindow(id: replay.id, edge: .left, desktopBounds: desktopBounds)
        tileWindow(id: inspector.id, edge: .right, desktopBounds: desktopBounds)
        focusWindow(id: replay.id)
    }

    @discardableResult
    func openArtifactPreview(relativePath: String, title: String) -> DesktopWindowInstance {
        if let idx = windows.firstIndex(where: { $0.appKind == .artifactPreview && $0.artifactRelativePath == relativePath }) {
            if windows[idx].isMinimized {
                windows[idx].isMinimized = false
            }
            focusWindow(id: windows[idx].id)
            return windows[idx]
        }

        let size = ShermanAppKind.artifactPreview.defaultSize
        let offset = Double(windows.filter { $0.appKind == .artifactPreview }.count % 6) * 28.0
        let frame = DesktopSnapEngine.clampedFrame(
            SpatialNodeFrame(
                x: max(20.0, ((desktopBounds.width - size.width) / 2.0) + offset),
                y: max(20.0, ((desktopBounds.height - size.height) / 2.0) + offset),
                width: size.width,
                height: size.height
            ),
            for: .artifactPreview,
            in: desktopBounds
        )
        topZIndex += 1
        let instance = DesktopWindowInstance(
            appKind: .artifactPreview,
            title: title,
            subtitle: relativePath,
            frame: frame,
            zIndex: topZIndex,
            artifactRelativePath: relativePath
        )
        windows.append(instance)
        focusedWindowID = instance.id
        isMissionControlOpen = false
        persistWindows()
        return instance
    }

    private func openRunDocumentWindow(
        kind: ShermanAppKind,
        project: ShermanProject,
        run: ShermanRun,
        edgeHint: DesktopTileEdge
    ) -> DesktopWindowInstance {
        if let idx = windows.firstIndex(where: {
            $0.appKind == kind &&
            $0.runRef?.projectSlug == project.slug &&
            $0.runRef?.runID == run.id
        }) {
            if windows[idx].isMinimized {
                windows[idx].isMinimized = false
            }
            windows[idx].subtitle = "\(project.name) · \(run.title)"
            focusWindow(id: windows[idx].id)
            return windows[idx]
        }

        let size = kind.defaultSize
        let offset = Double(windows.filter { !$0.appKind.isSingleton }.count % 5) * 24.0
        let xOrigin: Double = (edgeHint == .left)
            ? 24.0 + offset
            : max(40.0, desktopBounds.width - size.width - 24.0 - offset)
        let frame = DesktopSnapEngine.clampedFrame(
            SpatialNodeFrame(x: xOrigin, y: 26.0 + offset, width: size.width, height: size.height),
            for: kind,
            in: desktopBounds
        )
        let runRef = DesktopRunReference(
            projectID: project.id,
            projectSlug: project.slug,
            projectName: project.name,
            runID: run.id,
            runFolderName: run.folderName,
            runTitle: run.title
        )
        topZIndex += 1
        let instance = DesktopWindowInstance(
            appKind: kind,
            title: "\(kind.title) — \(run.title)",
            subtitle: "\(project.name) · \(run.folderName)",
            frame: frame,
            zIndex: topZIndex,
            runRef: runRef
        )
        windows.append(instance)
        focusedWindowID = instance.id
        isMissionControlOpen = false
        persistWindows()
        return instance
    }

    // MARK: - Window Lifecycle

    func focusWindow(id: UUID) {
        guard let idx = windows.firstIndex(where: { $0.id == id }) else { return }
        var changed = false
        if windows[idx].isMinimized {
            windows[idx].isMinimized = false
            changed = true
        }
        if focusedWindowID != id || windows[idx].zIndex < topZIndex {
            topZIndex += 1
            windows[idx].zIndex = topZIndex
            focusedWindowID = id
            changed = true
        }
        if changed {
            persistWindows()
        }
    }

    func focusNextWindow() {
        let visible = openVisibleWindows
        guard visible.count > 1 else {
            if let only = visible.first {
                focusWindow(id: only.id)
            }
            return
        }
        if let focusedWindowID,
           let idx = visible.firstIndex(where: { $0.id == focusedWindowID }) {
            let prevIdx = (idx - 1 + visible.count) % visible.count
            focusWindow(id: visible[prevIdx].id)
        } else if let first = visible.first {
            focusWindow(id: first.id)
        }
    }

    func minimizeWindow(id: UUID) {
        guard let idx = windows.firstIndex(where: { $0.id == id }) else { return }
        windows[idx].isMinimized = true
        if focusedWindowID == id {
            focusedWindowID = openVisibleWindows.last?.id
        }
        persistWindows()
    }

    func restoreWindow(id: UUID) {
        focusWindow(id: id)
    }

    func closeWindow(id: UUID) {
        if let closed = windows.first(where: { $0.id == id }) {
            rememberSingletonState(for: closed)
        }
        windows.removeAll { $0.id == id }
        if focusedWindowID == id {
            focusedWindowID = openVisibleWindows.last?.id
        }
        persistWindows()
    }

    func closeAllWindows() {
        for win in windows {
            rememberSingletonState(for: win)
        }
        windows.removeAll()
        focusedWindowID = nil
        persistWindows()
    }

    func setWindowOpacity(_ opacity: Double, for id: UUID) {
        guard let idx = windows.firstIndex(where: { $0.id == id }) else { return }
        windows[idx].opacity = min(max(opacity, 0.35), 1.0)
        rememberSingletonState(for: windows[idx])
        persistWindows()
    }

    func toggleShadeWindow(id: UUID) {
        guard let idx = windows.firstIndex(where: { $0.id == id }) else { return }
        windows[idx].isShaded.toggle()
        focusWindow(id: id)
        persistWindows()
    }

    func toggleLockWindow(id: UUID) {
        guard let idx = windows.firstIndex(where: { $0.id == id }) else { return }
        windows[idx].isLocked.toggle()
        persistWindows()
    }

    func toggleZoomWindow(id: UUID, desktopBounds: CGSize? = nil) {
        guard let idx = windows.firstIndex(where: { $0.id == id }) else { return }
        guard !windows[idx].isLocked else { return }
        let bounds = desktopBounds ?? self.desktopBounds
        if windows[idx].isShaded {
            windows[idx].isShaded = false
        }
        if windows[idx].isZoomed, let normal = windows[idx].savedNormalFrame {
            windows[idx].frame = DesktopSnapEngine.clampedFrame(normal, for: windows[idx].appKind, in: bounds)
            windows[idx].savedNormalFrame = nil
            windows[idx].isZoomed = false
        } else {
            windows[idx].savedNormalFrame = windows[idx].frame
            windows[idx].frame = DesktopSnapEngine.zoomedFrame(in: bounds)
            windows[idx].isZoomed = true
        }
        rememberSingletonState(for: windows[idx])
        focusWindow(id: id)
        persistWindows()
    }

    func tileWindow(id: UUID, edge: DesktopTileEdge, desktopBounds: CGSize? = nil) {
        guard let idx = windows.firstIndex(where: { $0.id == id }) else { return }
        guard !windows[idx].isLocked else { return }
        let bounds = desktopBounds ?? self.desktopBounds
        if !windows[idx].isZoomed && windows[idx].savedNormalFrame == nil {
            windows[idx].savedNormalFrame = windows[idx].frame
        }
        let target = DesktopSnapEngine.tiledFrame(edge: edge, in: bounds)
        windows[idx].frame = DesktopSnapEngine.clampedFrame(target, for: windows[idx].appKind, in: bounds)
        windows[idx].isZoomed = false
        windows[idx].isMinimized = false
        windows[idx].isShaded = false
        rememberSingletonState(for: windows[idx])
        focusWindow(id: id)
        persistWindows()
    }

    func centerWindow(id: UUID, desktopBounds: CGSize? = nil) {
        guard let idx = windows.firstIndex(where: { $0.id == id }) else { return }
        guard !windows[idx].isLocked else { return }
        let bounds = desktopBounds ?? self.desktopBounds
        var current = windows[idx].frame
        current.x = max(12.0, ((bounds.width - current.width) / 2.0).rounded())
        current.y = max(12.0, ((bounds.height - current.height) / 2.0).rounded())
        windows[idx].frame = DesktopSnapEngine.clampedFrame(current, for: windows[idx].appKind, in: bounds)
        windows[idx].isZoomed = false
        rememberSingletonState(for: windows[idx])
        focusWindow(id: id)
        persistWindows()
    }

    func cascadeWindows(desktopBounds: CGSize? = nil) {
        let bounds = desktopBounds ?? self.desktopBounds
        var step = 0
        for idx in windows.indices {
            guard !windows[idx].isMinimized else { continue }
            guard !windows[idx].isLocked else { continue }
            let kind = windows[idx].appKind
            let sz = kind.defaultSize
            let offset = Double(step % 8) * 30.0
            let raw = SpatialNodeFrame(
                x: 24.0 + offset,
                y: 18.0 + offset,
                width: min(sz.width, max(kind.minimumSize.width, bounds.width - 80.0)),
                height: min(sz.height, max(kind.minimumSize.height, bounds.height - 60.0))
            )
            windows[idx].frame = DesktopSnapEngine.clampedFrame(raw, for: kind, in: bounds)
            windows[idx].isZoomed = false
            windows[idx].isShaded = false
            windows[idx].savedNormalFrame = nil
            topZIndex += 1
            windows[idx].zIndex = topZIndex
            rememberSingletonState(for: windows[idx])
            step += 1
        }
        focusedWindowID = openVisibleWindows.last?.id
        persistWindows()
    }

    func commitFrame(_ frame: SpatialNodeFrame, for id: UUID) {
        guard let idx = windows.firstIndex(where: { $0.id == id }) else { return }
        guard !windows[idx].isLocked else { return }
        windows[idx].frame = DesktopSnapEngine.clampedFrame(frame, for: windows[idx].appKind, in: desktopBounds)
        windows[idx].isZoomed = false
        rememberSingletonState(for: windows[idx])
        persistWindows()
    }

    static let defaultWindowOpacity: Double = 0.96

    func clearRememberedWindowPositions() {
        rememberedFrames.removeAll()
        rememberedOpacities.removeAll()
        defaults.removeObject(forKey: Self.rememberedFramesDefaultsKey)
        defaults.removeObject(forKey: Self.rememberedOpacitiesDefaultsKey)
    }

    func resetAllWindowOpacities() {
        rememberedOpacities.removeAll()
        defaults.removeObject(forKey: Self.rememberedOpacitiesDefaultsKey)
        for idx in windows.indices {
            windows[idx].opacity = Self.defaultWindowOpacity
        }
        persistWindows()
    }

    func exportRememberedOpacities() -> [String: Double] {
        var combined = rememberedOpacities
        for win in windows {
            combined[win.appKind.rawValue] = min(max(win.opacity, 0.35), 1.0)
        }
        return combined.mapValues { min(max($0, 0.35), 1.0) }
    }

    func applyRememberedOpacities(_ map: [String: Double]) {
        var sanitized: [String: Double] = [:]
        for (rawKind, rawVal) in map where ShermanAppKind(rawValue: rawKind) != nil {
            guard rawVal.isFinite else { continue }
            sanitized[rawKind] = min(max(rawVal, 0.35), 1.0)
        }
        rememberedOpacities = sanitized
        if let encoded = try? JSONEncoder().encode(sanitized) {
            defaults.set(encoded, forKey: Self.rememberedOpacitiesDefaultsKey)
        }
        for idx in windows.indices {
            let kindKey = windows[idx].appKind.rawValue
            windows[idx].opacity = sanitized[kindKey] ?? Self.defaultWindowOpacity
        }
        persistWindows()
    }

    // MARK: - Presets & Editable Custom Layouts

    func applyPreset(_ preset: ObsidianDesktopLayoutPreset, desktopBounds: CGSize? = nil) {
        let bounds = desktopBounds ?? self.desktopBounds
        self.desktopBounds = bounds
        let rebuilt = Self.buildPresetWindows(preset, in: bounds)
        windows = rebuilt
        topZIndex = rebuilt.map(\.zIndex).max() ?? 1
        focusedWindowID = rebuilt.last?.id
        activePresetID = preset.rawValue
        defaults.set(activePresetID, forKey: Self.activePresetDefaultsKey)
        isMissionControlOpen = false
        for win in rebuilt {
            rememberSingletonState(for: win)
        }
        persistWindows()
    }

    func resetDefaultLayout(desktopBounds: CGSize? = nil) {
        applyPreset(.shermanDefault, desktopBounds: desktopBounds)
    }

    @discardableResult
    func saveCustomLayout(name: String, description: String? = nil) -> SavedObsidianDesktopLayout? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let now = Date()
        let layout = SavedObsidianDesktopLayout(
            id: "custom.\(UUID().uuidString.lowercased().prefix(8))",
            name: String(trimmed.prefix(40)),
            description: description?.trimmingCharacters(in: .whitespacesAndNewlines),
            windows: windows,
            createdAt: now,
            updatedAt: now
        )
        customLayouts.append(layout)
        activePresetID = layout.id
        persistCustomLayouts()
        defaults.set(activePresetID, forKey: Self.activePresetDefaultsKey)
        return layout
    }

    func renameCustomLayout(id: String, newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let idx = customLayouts.firstIndex(where: { $0.id == id }) else { return }
        customLayouts[idx].name = String(trimmed.prefix(40))
        customLayouts[idx].updatedAt = Date()
        persistCustomLayouts()
    }

    func updateCustomLayoutFromCurrent(id: String) {
        guard let idx = customLayouts.firstIndex(where: { $0.id == id }) else { return }
        customLayouts[idx].windows = windows
        customLayouts[idx].updatedAt = Date()
        activePresetID = id
        defaults.set(activePresetID, forKey: Self.activePresetDefaultsKey)
        persistCustomLayouts()
    }

    @discardableResult
    func duplicateCustomLayout(id: String) -> SavedObsidianDesktopLayout? {
        guard let source = customLayouts.first(where: { $0.id == id }) else { return nil }
        let now = Date()
        let copy = SavedObsidianDesktopLayout(
            id: "custom.\(UUID().uuidString.lowercased().prefix(8))",
            name: String("\(source.name) Copy".prefix(40)),
            description: source.description,
            windows: source.windows,
            createdAt: now,
            updatedAt: now
        )
        customLayouts.append(copy)
        persistCustomLayouts()
        return copy
    }

    @discardableResult
    func clonePresetAsCustomLayout(_ preset: ObsidianDesktopLayoutPreset, named customName: String? = nil) -> SavedObsidianDesktopLayout {
        let now = Date()
        let presetWindows = Self.buildPresetWindows(preset, in: desktopBounds)
        let title = (customName?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? "\(preset.displayName) Custom"
        let copy = SavedObsidianDesktopLayout(
            id: "custom.\(UUID().uuidString.lowercased().prefix(8))",
            name: String(title.prefix(40)),
            description: "Cloned from \(preset.displayName)",
            windows: presetWindows,
            createdAt: now,
            updatedAt: now
        )
        customLayouts.append(copy)
        persistCustomLayouts()
        return copy
    }

    func toggleApp(_ kind: ShermanAppKind, inCustomLayout id: String) {
        guard kind.isSingleton,
              let idx = customLayouts.firstIndex(where: { $0.id == id }) else { return }
        if let existingIdx = customLayouts[idx].windows.firstIndex(where: { $0.appKind == kind }) {
            customLayouts[idx].windows.remove(at: existingIdx)
        } else {
            let sz = kind.defaultSize
            let offset = Double(customLayouts[idx].windows.count % 6) * 24.0
            let nextZ = (customLayouts[idx].windows.map(\.zIndex).max() ?? 0) + 1
            let frame = DesktopSnapEngine.clampedFrame(
                rememberedFrames[kind.rawValue]
                    ?? SpatialNodeFrame(x: 32.0 + offset, y: 24.0 + offset, width: sz.width, height: sz.height),
                for: kind,
                in: desktopBounds
            )
            customLayouts[idx].windows.append(
                DesktopWindowInstance(
                    appKind: kind,
                    title: kind.title,
                    frame: frame,
                    opacity: rememberedOpacities[kind.rawValue] ?? 0.96,
                    zIndex: nextZ
                )
            )
        }
        customLayouts[idx].updatedAt = Date()
        persistCustomLayouts()
    }

    func applyCustomLayout(id: String) {
        guard let layout = customLayouts.first(where: { $0.id == id }) else { return }
        windows = layout.windows.map { win in
            var copy = win
            copy.frame = DesktopSnapEngine.clampedFrame(win.frame, for: win.appKind, in: desktopBounds)
            return copy
        }
        topZIndex = windows.map(\.zIndex).max() ?? 1
        focusedWindowID = openVisibleWindows.last?.id
        activePresetID = layout.id
        isMissionControlOpen = false
        defaults.set(activePresetID, forKey: Self.activePresetDefaultsKey)
        persistWindows()
    }

    func deleteCustomLayout(id: String) {
        customLayouts.removeAll { $0.id == id }
        if activePresetID == id {
            activePresetID = ObsidianDesktopLayoutPreset.shermanDefault.rawValue
            defaults.set(activePresetID, forKey: Self.activePresetDefaultsKey)
        }
        persistCustomLayouts()
    }

    /// Bottom clearance reserved for the floating Obsidian Dock (~74pt tall + 10pt bottom margin) plus a 12pt gap.
    static let presetDockClearance: Double = 96.0

    static func presetUsableBounds(in bounds: CGSize) -> CGSize {
        let w = max(920.0, bounds.width.isFinite ? bounds.width : 1260.0)
        let rawH = max(560.0, bounds.height.isFinite ? bounds.height : 740.0)
        return CGSize(width: w, height: max(420.0, rawH - presetDockClearance))
    }

    static func buildPresetWindows(_ preset: ObsidianDesktopLayoutPreset, in bounds: CGSize) -> [DesktopWindowInstance] {
        let usable = presetUsableBounds(in: bounds)
        let w = usable.width
        let h = usable.height
        let g = 12.0
        let clampBounds = usable

        switch preset {
        case .shermanDefault:
            let usableW = w - 4.0 * g
            let leftW = max(280.0, min(320.0, (usableW * 0.19).rounded()))
            let centerDesired = max(380.0, (usableW * 0.42).rounded())
            let rightW = max(ShermanAppKind.projectsAndFiles.minimumSize.width, (usableW - leftW - centerDesired).rounded())
            let centerW = max(380.0, usableW - leftW - rightW)

            let centerX = g + leftW + g
            let rightX = centerX + centerW + g

            let fullColH = h - 2.0 * g
            let usableH = h - 3.0 * g
            let screenH = max(230.0, (usableH * 0.60).rounded())
            let termH = max(160.0, usableH - screenH)

            return [
                DesktopWindowInstance(
                    appKind: .executionMatrix,
                    frame: DesktopSnapEngine.clampedFrame(SpatialNodeFrame(x: g, y: g, width: leftW, height: fullColH), for: .executionMatrix, in: clampBounds),
                    opacity: 0.96,
                    zIndex: 1
                ),
                DesktopWindowInstance(
                    appKind: .structuredTerminal,
                    frame: DesktopSnapEngine.clampedFrame(SpatialNodeFrame(x: centerX, y: g + screenH + g, width: centerW, height: termH), for: .structuredTerminal, in: clampBounds),
                    opacity: 0.96,
                    zIndex: 2
                ),
                DesktopWindowInstance(
                    appKind: .projectsAndFiles,
                    frame: DesktopSnapEngine.clampedFrame(SpatialNodeFrame(x: rightX, y: g, width: rightW, height: fullColH), for: .projectsAndFiles, in: clampBounds),
                    opacity: 0.96,
                    zIndex: 3
                ),
                DesktopWindowInstance(
                    appKind: .liveScreenFeed,
                    frame: DesktopSnapEngine.clampedFrame(SpatialNodeFrame(x: centerX, y: g, width: centerW, height: screenH), for: .liveScreenFeed, in: clampBounds),
                    opacity: 1.0,
                    zIndex: 4
                )
            ]

        case .guiSupervision:
            let leftW = max(280.0, min(320.0, (w * 0.23).rounded()))
            let rightW = max(280.0, min(330.0, (w * 0.24).rounded()))
            let centerW = max(380.0, w - leftW - rightW - 4.0 * g)
            let centerX = g + leftW + g
            let rightX = centerX + centerW + g
            let usableH = h - 3.0 * g
            let screenH = max(230.0, (usableH * 0.62).rounded())
            let termH = max(160.0, usableH - screenH)
            return [
                DesktopWindowInstance(
                    appKind: .executionMatrix,
                    frame: DesktopSnapEngine.clampedFrame(SpatialNodeFrame(x: g, y: g, width: leftW, height: h - 2.0 * g), for: .executionMatrix, in: clampBounds),
                    zIndex: 1
                ),
                DesktopWindowInstance(
                    appKind: .structuredTerminal,
                    frame: DesktopSnapEngine.clampedFrame(SpatialNodeFrame(x: centerX, y: g + screenH + g, width: centerW, height: termH), for: .structuredTerminal, in: clampBounds),
                    zIndex: 2
                ),
                DesktopWindowInstance(
                    appKind: .governanceTelemetry,
                    frame: DesktopSnapEngine.clampedFrame(SpatialNodeFrame(x: rightX, y: g, width: rightW, height: h - 2.0 * g), for: .governanceTelemetry, in: clampBounds),
                    zIndex: 3
                ),
                DesktopWindowInstance(
                    appKind: .liveScreenFeed,
                    frame: DesktopSnapEngine.clampedFrame(SpatialNodeFrame(x: centerX, y: g, width: centerW, height: screenH), for: .liveScreenFeed, in: clampBounds),
                    zIndex: 4
                )
            ]

        case .assistantFocus:
            let leftW = max(380.0, ((w - 3.0 * g) * 0.58).rounded())
            let rightW = max(340.0, w - leftW - 3.0 * g)
            let rightX = g + leftW + g
            let usableH = h - 3.0 * g
            let screenH = max(230.0, (usableH * 0.58).rounded())
            let termH = max(160.0, usableH - screenH)
            return [
                DesktopWindowInstance(
                    appKind: .liveScreenFeed,
                    frame: DesktopSnapEngine.clampedFrame(SpatialNodeFrame(x: g, y: g, width: leftW, height: screenH), for: .liveScreenFeed, in: clampBounds),
                    opacity: 1.0,
                    zIndex: 1
                ),
                DesktopWindowInstance(
                    appKind: .structuredTerminal,
                    frame: DesktopSnapEngine.clampedFrame(SpatialNodeFrame(x: g, y: g + screenH + g, width: leftW, height: termH), for: .structuredTerminal, in: clampBounds),
                    opacity: 0.96,
                    zIndex: 2
                ),
                DesktopWindowInstance(
                    appKind: .assistant,
                    frame: DesktopSnapEngine.clampedFrame(SpatialNodeFrame(x: rightX, y: g, width: rightW, height: h - 2.0 * g), for: .assistant, in: clampBounds),
                    opacity: 0.98,
                    zIndex: 3
                )
            ]

        case .remoteOps:
            let leftW = max(380.0, ((w - 3.0 * g) * 0.62).rounded())
            let rightW = max(300.0, w - leftW - 3.0 * g)
            let rightX = g + leftW + g
            let usableH = h - 3.0 * g
            let screenH = max(240.0, (usableH * 0.62).rounded())
            let termH = max(160.0, usableH - screenH)
            return [
                DesktopWindowInstance(
                    appKind: .liveScreenFeed,
                    frame: DesktopSnapEngine.clampedFrame(SpatialNodeFrame(x: g, y: g, width: leftW, height: screenH), for: .liveScreenFeed, in: clampBounds),
                    opacity: 1.0,
                    zIndex: 1
                ),
                DesktopWindowInstance(
                    appKind: .structuredTerminal,
                    frame: DesktopSnapEngine.clampedFrame(SpatialNodeFrame(x: g, y: g + screenH + g, width: leftW, height: termH), for: .structuredTerminal, in: clampBounds),
                    opacity: 0.96,
                    zIndex: 2
                ),
                DesktopWindowInstance(
                    appKind: .governanceTelemetry,
                    frame: DesktopSnapEngine.clampedFrame(SpatialNodeFrame(x: rightX, y: g, width: rightW, height: h - 2.0 * g), for: .governanceTelemetry, in: clampBounds),
                    opacity: 0.96,
                    zIndex: 3
                )
            ]

        case .allInOneCommand:
            let usableW = w - 4.0 * g
            let leftW = max(260.0, min(300.0, (usableW * 0.21).rounded()))
            let rightW = max(320.0, min(380.0, (usableW * 0.28).rounded()))
            let centerW = max(380.0, usableW - leftW - rightW)
            let centerX = g + leftW + g
            let rightX = centerX + centerW + g
            let usableH = h - 3.0 * g
            let screenH = max(230.0, (usableH * 0.60).rounded())
            let termH = max(160.0, usableH - screenH)
            return [
                DesktopWindowInstance(
                    appKind: .executionMatrix,
                    frame: DesktopSnapEngine.clampedFrame(SpatialNodeFrame(x: g, y: g, width: leftW, height: h - 2.0 * g), for: .executionMatrix, in: clampBounds),
                    opacity: 0.96,
                    zIndex: 1
                ),
                DesktopWindowInstance(
                    appKind: .liveScreenFeed,
                    frame: DesktopSnapEngine.clampedFrame(SpatialNodeFrame(x: centerX, y: g, width: centerW, height: screenH), for: .liveScreenFeed, in: clampBounds),
                    opacity: 1.0,
                    zIndex: 2
                ),
                DesktopWindowInstance(
                    appKind: .structuredTerminal,
                    frame: DesktopSnapEngine.clampedFrame(SpatialNodeFrame(x: centerX, y: g + screenH + g, width: centerW, height: termH), for: .structuredTerminal, in: clampBounds),
                    opacity: 0.96,
                    zIndex: 3
                ),
                DesktopWindowInstance(
                    appKind: .assistant,
                    frame: DesktopSnapEngine.clampedFrame(SpatialNodeFrame(x: rightX, y: g, width: rightW, height: h - 2.0 * g), for: .assistant, in: clampBounds),
                    opacity: 0.98,
                    zIndex: 4
                )
            ]

        case .coding:
            let leftW = max(280.0, (w * 0.25).rounded())
            let rightW = max(420.0, w - leftW - 3.0 * g)
            let rightX = g + leftW + g
            let usableH = h - 3.0 * g
            let topH = max(210.0, (usableH * 0.56).rounded())
            let bottomH = max(170.0, usableH - topH)
            return [
                DesktopWindowInstance(
                    appKind: .executionMatrix,
                    frame: DesktopSnapEngine.clampedFrame(SpatialNodeFrame(x: g, y: g, width: leftW, height: h - 2.0 * g), for: .executionMatrix, in: clampBounds),
                    zIndex: 1
                ),
                DesktopWindowInstance(
                    appKind: .projectsAndFiles,
                    frame: DesktopSnapEngine.clampedFrame(SpatialNodeFrame(x: rightX, y: g, width: rightW, height: topH), for: .projectsAndFiles, in: clampBounds),
                    zIndex: 2
                ),
                DesktopWindowInstance(
                    appKind: .structuredTerminal,
                    frame: DesktopSnapEngine.clampedFrame(SpatialNodeFrame(x: rightX, y: g + topH + g, width: rightW, height: bottomH), for: .structuredTerminal, in: clampBounds),
                    zIndex: 3
                )
            ]

        case .securityAudit:
            let colW = max(380.0, ((w - 3.0 * g) / 2.0).rounded())
            let rowH = max(200.0, ((h - 3.0 * g) / 2.0).rounded())
            return [
                DesktopWindowInstance(
                    appKind: .securityMonitor,
                    frame: DesktopSnapEngine.clampedFrame(SpatialNodeFrame(x: g, y: g, width: colW, height: rowH), for: .securityMonitor, in: clampBounds),
                    zIndex: 1
                ),
                DesktopWindowInstance(
                    appKind: .approvals,
                    frame: DesktopSnapEngine.clampedFrame(SpatialNodeFrame(x: g + colW + g, y: g, width: colW, height: rowH), for: .approvals, in: clampBounds),
                    zIndex: 2
                ),
                DesktopWindowInstance(
                    appKind: .activityLog,
                    frame: DesktopSnapEngine.clampedFrame(SpatialNodeFrame(x: g, y: g + rowH + g, width: colW, height: rowH), for: .activityLog, in: clampBounds),
                    zIndex: 3
                ),
                DesktopWindowInstance(
                    appKind: .accessControl,
                    frame: DesktopSnapEngine.clampedFrame(SpatialNodeFrame(x: g + colW + g, y: g + rowH + g, width: colW, height: rowH), for: .accessControl, in: clampBounds),
                    zIndex: 4
                )
            ]

        case .runReview:
            let usableH = h - 3.0 * g
            let topH = max(190.0, (usableH * 0.44).rounded())
            let bottomH = max(210.0, usableH - topH)
            let halfW = max(380.0, ((w - 3.0 * g) / 2.0).rounded())
            return [
                DesktopWindowInstance(
                    appKind: .projectsAndFiles,
                    frame: DesktopSnapEngine.clampedFrame(SpatialNodeFrame(x: g, y: g, width: w - 2.0 * g, height: topH), for: .projectsAndFiles, in: clampBounds),
                    zIndex: 1
                ),
                DesktopWindowInstance(
                    appKind: .runReplay,
                    title: "Run Replay",
                    subtitle: "Select or double-click any Run in Projects & Files",
                    frame: DesktopSnapEngine.clampedFrame(SpatialNodeFrame(x: g, y: g + topH + g, width: halfW, height: bottomH), for: .runReplay, in: clampBounds),
                    zIndex: 2
                ),
                DesktopWindowInstance(
                    appKind: .runInspector,
                    title: "Run Inspector",
                    subtitle: "Select or double-click any Run in Projects & Files",
                    frame: DesktopSnapEngine.clampedFrame(SpatialNodeFrame(x: g + halfW + g, y: g + topH + g, width: w - (2.0 * g + halfW + g), height: bottomH), for: .runInspector, in: clampBounds),
                    zIndex: 3
                )
            ]
        }
    }

    private func rememberSingletonState(for instance: DesktopWindowInstance) {
        guard instance.appKind.isSingleton else { return }
        let frameToSave = instance.savedNormalFrame ?? instance.frame
        rememberedFrames[instance.appKind.rawValue] = frameToSave
        rememberedOpacities[instance.appKind.rawValue] = instance.opacity
        if let fData = try? JSONEncoder().encode(rememberedFrames) {
            defaults.set(fData, forKey: Self.rememberedFramesDefaultsKey)
        }
        if let oData = try? JSONEncoder().encode(rememberedOpacities) {
            defaults.set(oData, forKey: Self.rememberedOpacitiesDefaultsKey)
        }
    }

    private func persistWindows() {
        if let data = try? JSONEncoder().encode(windows) {
            defaults.set(data, forKey: Self.windowsDefaultsKey)
        }
    }

    private func persistCustomLayouts() {
        if let data = try? JSONEncoder().encode(customLayouts) {
            defaults.set(data, forKey: Self.customLayoutsDefaultsKey)
        }
    }
}
