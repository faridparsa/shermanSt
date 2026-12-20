import ShermanStCore
import SwiftUI

enum AppThemePreset: String, CaseIterable, Identifiable, Codable, Sendable {
    case obsidianSpatial = "obsidian_spatial"
    case midnightStudio = "midnight_studio"
    case oceanGlass = "ocean_glass"
    case emeraldOps = "emerald_ops"
    case warmGraphite = "warm_graphite"
    case systemAdaptive = "system_adaptive"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .obsidianSpatial: return "Obsidian Spatial"
        case .midnightStudio: return "Midnight Studio"
        case .oceanGlass: return "Ocean Glass"
        case .emeraldOps: return "Emerald Ops"
        case .warmGraphite: return "Warm Graphite"
        case .systemAdaptive: return "System Adaptive"
        }
    }

    var description: String {
        switch self {
        case .obsidianSpatial: return "Deep #090D12 technical grid & cyan glass"
        case .midnightStudio: return "Deep indigo slate studio backdrop"
        case .oceanGlass: return "Translucent cyan-tinted glass canvas"
        case .emeraldOps: return "Crisp charcoal and dark forest contrast"
        case .warmGraphite: return "Warm obsidian with amber warmth"
        case .systemAdaptive: return "Follows macOS Light / Dark appearance"
        }
    }

    var previewSwatch: Color {
        switch self {
        case .obsidianSpatial: return Color(red: 0.035, green: 0.051, blue: 0.071)
        case .midnightStudio: return Color(red: 0.12, green: 0.13, blue: 0.22)
        case .oceanGlass: return Color(red: 0.08, green: 0.19, blue: 0.25)
        case .emeraldOps: return Color(red: 0.09, green: 0.17, blue: 0.14)
        case .warmGraphite: return Color(red: 0.17, green: 0.15, blue: 0.13)
        case .systemAdaptive: return Color(nsColor: .windowBackgroundColor)
        }
    }

    var preferredColorScheme: ColorScheme? {
        switch self {
        case .systemAdaptive: return nil
        case .obsidianSpatial, .midnightStudio, .oceanGlass, .emeraldOps, .warmGraphite: return .dark
        }
    }
}

enum ThemeAccentPalette: String, CaseIterable, Identifiable, Codable, Sendable {
    case cyan
    case indigo
    case blue
    case teal
    case emerald
    case amber
    case rose
    case purple

    var id: String { rawValue }

    var displayName: String {
        rawValue.capitalized
    }

    var color: Color {
        switch self {
        case .cyan: return Color(red: 0.220, green: 0.741, blue: 0.973) // #38BDF8
        case .indigo: return Color(red: 0.39, green: 0.44, blue: 0.98)
        case .blue: return Color(red: 0.22, green: 0.56, blue: 0.99)
        case .teal: return Color(red: 0.078, green: 0.722, blue: 0.651) // #14B8A6
        case .emerald: return Color(red: 0.063, green: 0.725, blue: 0.506) // #10B981
        case .amber: return Color(red: 0.961, green: 0.620, blue: 0.043) // #F59E0B
        case .rose: return Color(red: 0.94, green: 0.34, blue: 0.48)
        case .purple: return Color(red: 0.68, green: 0.38, blue: 0.95)
        }
    }
}

enum ThemeSurfaceStyle: String, CaseIterable, Identifiable, Codable, Sendable {
    case softGlass = "soft_glass"
    case elevatedCards = "elevated_cards"
    case minimalFlat = "minimal_flat"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .softGlass: return "Soft Glass"
        case .elevatedCards: return "Elevated Cards"
        case .minimalFlat: return "Minimal Flat"
        }
    }
}

enum ThemeCornerStyle: String, CaseIterable, Identifiable, Codable, Sendable {
    case compact
    case smooth
    case rounded

    var id: String { rawValue }

    var displayName: String {
        rawValue.capitalized
    }

    var radius: CGFloat {
        switch self {
        case .compact: return 8
        case .smooth: return 14
        case .rounded: return 20
        }
    }
}

enum ObsidianPalette {
    static let canvas = Color(red: 0.035, green: 0.051, blue: 0.071)       // #090D12
    static let terminalBg = Color(red: 0.024, green: 0.035, blue: 0.055)   // #06090E
    static let cyan = Color(red: 0.220, green: 0.741, blue: 0.973)         // #38BDF8
    static let amber = Color(red: 0.961, green: 0.620, blue: 0.043)        // #F59E0B
    static let teal = Color(red: 0.078, green: 0.722, blue: 0.651)         // #14B8A6
    static let emerald = Color(red: 0.063, green: 0.725, blue: 0.506)      // #10B981
    static let crimson = Color(red: 0.937, green: 0.267, blue: 0.267)      // #EF4444
}

extension ExecutionTargetMode {
    var modeAccentColor: Color {
        switch self {
        case .hostMac: return ObsidianPalette.amber
        case .virtualDisplay: return ObsidianPalette.teal
        case .agentVM: return ObsidianPalette.cyan
        case .remoteSSH: return ObsidianPalette.emerald
        }
    }
}

@MainActor
final class ShermanStThemeStore: ObservableObject {
    static let themePresetKey = "theme.preset"
    static let accentPaletteKey = "theme.accentPalette"
    static let surfaceStyleKey = "theme.surfaceStyle"
    static let cornerStyleKey = "theme.cornerStyle"

    static let shared = ShermanStThemeStore()

    private let defaults: UserDefaults

    @Published var themePreset: AppThemePreset {
        didSet { defaults.set(themePreset.rawValue, forKey: Self.themePresetKey) }
    }

    @Published var accentPalette: ThemeAccentPalette {
        didSet { defaults.set(accentPalette.rawValue, forKey: Self.accentPaletteKey) }
    }

    @Published var surfaceStyle: ThemeSurfaceStyle {
        didSet { defaults.set(surfaceStyle.rawValue, forKey: Self.surfaceStyleKey) }
    }

    @Published var cornerStyle: ThemeCornerStyle {
        didSet { defaults.set(cornerStyle.rawValue, forKey: Self.cornerStyleKey) }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.themePreset = defaults.string(forKey: Self.themePresetKey)
            .flatMap(AppThemePreset.init(rawValue:)) ?? .obsidianSpatial
        self.accentPalette = defaults.string(forKey: Self.accentPaletteKey)
            .flatMap(ThemeAccentPalette.init(rawValue:)) ?? .cyan
        self.surfaceStyle = defaults.string(forKey: Self.surfaceStyleKey)
            .flatMap(ThemeSurfaceStyle.init(rawValue:)) ?? .softGlass
        self.cornerStyle = defaults.string(forKey: Self.cornerStyleKey)
            .flatMap(ThemeCornerStyle.init(rawValue:)) ?? .smooth
    }

    var accentColor: Color {
        accentPalette.color
    }

    var cornerRadius: CGFloat {
        cornerStyle.radius
    }

    var preferredColorScheme: ColorScheme? {
        themePreset.preferredColorScheme
    }

    var showsTechnicalDotGrid: Bool {
        themePreset == .obsidianSpatial
    }

    var canvasBackground: Color {
        switch themePreset {
        case .obsidianSpatial: return ObsidianPalette.canvas
        case .midnightStudio: return Color(red: 0.08, green: 0.09, blue: 0.14)
        case .oceanGlass: return Color(red: 0.06, green: 0.12, blue: 0.17)
        case .emeraldOps: return Color(red: 0.07, green: 0.11, blue: 0.10)
        case .warmGraphite: return Color(red: 0.11, green: 0.10, blue: 0.09)
        case .systemAdaptive: return Color(nsColor: .windowBackgroundColor)
        }
    }

    var elevatedSurfaceColor: Color {
        switch (themePreset, surfaceStyle) {
        case (.obsidianSpatial, .minimalFlat):
            return Color(red: 0.055, green: 0.078, blue: 0.106).opacity(0.86)
        case (.obsidianSpatial, _):
            return Color(red: 0.063, green: 0.090, blue: 0.125).opacity(0.88)
        case (.systemAdaptive, .minimalFlat):
            return Color(nsColor: .controlBackgroundColor).opacity(0.6)
        case (.systemAdaptive, _):
            return Color(nsColor: .controlBackgroundColor)
        case (_, .minimalFlat):
            return Color.white.opacity(0.03)
        case (_, .softGlass):
            return Color.white.opacity(0.06)
        case (_, .elevatedCards):
            return Color.white.opacity(0.09)
        }
    }

    var borderStrokeColor: Color {
        switch (themePreset, surfaceStyle) {
        case (.obsidianSpatial, .minimalFlat):
            return ObsidianPalette.cyan.opacity(0.14)
        case (.obsidianSpatial, _):
            return ObsidianPalette.cyan.opacity(0.25)
        case (.systemAdaptive, _):
            return Color.primary.opacity(surfaceStyle == .minimalFlat ? 0.08 : 0.13)
        case (_, .minimalFlat):
            return Color.white.opacity(0.07)
        case (_, .softGlass):
            return Color.white.opacity(0.14)
        case (_, .elevatedCards):
            return accentColor.opacity(0.28)
        }
    }

    func resetDefaults() {
        themePreset = .obsidianSpatial
        accentPalette = .cyan
        surfaceStyle = .softGlass
        cornerStyle = .smooth
    }
}

/// Precision precision dot-grid + faint crosshair alignment markers for Obsidian Spatial backdrop.
struct ObsidianTechnicalGridBackground: View {
    @ObservedObject var themeStore: ShermanStThemeStore

    var body: some View {
        ZStack {
            themeStore.canvasBackground

            if themeStore.showsTechnicalDotGrid {
                Canvas { context, size in
                    let spacing: CGFloat = 24
                    let dotColor = Color(red: 0.220, green: 0.741, blue: 0.973, opacity: 0.085)
                    let crosshairColor = Color(red: 0.220, green: 0.741, blue: 0.973, opacity: 0.14)

                    var y: CGFloat = 12
                    var row = 0
                    while y < size.height {
                        var x: CGFloat = 12
                        var col = 0
                        while x < size.width {
                            if row % 6 == 0 && col % 6 == 0 {
                                var hPath = Path()
                                hPath.move(to: CGPoint(x: x - 4, y: y))
                                hPath.addLine(to: CGPoint(x: x + 4, y: y))
                                context.stroke(hPath, with: .color(crosshairColor), lineWidth: 0.75)

                                var vPath = Path()
                                vPath.move(to: CGPoint(x: x, y: y - 4))
                                vPath.addLine(to: CGPoint(x: x, y: y + 4))
                                context.stroke(vPath, with: .color(crosshairColor), lineWidth: 0.75)
                            } else {
                                context.fill(
                                    Path(ellipseIn: CGRect(x: x - 0.85, y: y - 0.85, width: 1.7, height: 1.7)),
                                    with: .color(dotColor)
                                )
                            }
                            x += spacing
                            col += 1
                        }
                        y += spacing
                        row += 1
                    }
                }
                .allowsHitTesting(false)
            }
        }
    }
}

struct TintedIconBadge: View {
    let systemName: String
    let color: Color
    var size: CGFloat = 28

    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: size * 0.48, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(
                LinearGradient(
                    colors: [color, color.opacity(0.72)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                in: RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
            )
    }
}

struct ThemedSurfaceCard<Content: View>: View {
    @ObservedObject var themeStore: ShermanStThemeStore
    let borderOverride: Color?
    let content: Content

    init(
        themeStore: ShermanStThemeStore = .shared,
        borderOverride: Color? = nil,
        @ViewBuilder content: () -> Content
    ) {
        self.themeStore = themeStore
        self.borderOverride = borderOverride
        self.content = content()
    }

    var body: some View {
        content
            .padding(16)
            .background(
                RoundedRectangle(cornerRadius: themeStore.cornerRadius, style: .continuous)
                    .fill(themeStore.elevatedSurfaceColor)
            )
            .background(
                RoundedRectangle(cornerRadius: themeStore.cornerRadius, style: .continuous)
                    .fill(.ultraThinMaterial.opacity(themeStore.themePreset == .obsidianSpatial ? 0.45 : 0.2))
            )
            .overlay(
                RoundedRectangle(cornerRadius: themeStore.cornerRadius, style: .continuous)
                    .strokeBorder(borderOverride ?? themeStore.borderStrokeColor, lineWidth: 1)
            )
            .shadow(
                color: Color.black.opacity(themeStore.themePreset == .obsidianSpatial ? 0.34 : (themeStore.surfaceStyle == .elevatedCards ? 0.22 : 0.0)),
                radius: themeStore.themePreset == .obsidianSpatial ? 14 : (themeStore.surfaceStyle == .elevatedCards ? 10 : 0),
                y: themeStore.themePreset == .obsidianSpatial ? 6 : (themeStore.surfaceStyle == .elevatedCards ? 4 : 0)
            )
    }
}
