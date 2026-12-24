import AppKit
import ShermanStCore
import SwiftUI

enum AppAppearanceMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case system
    case dark
    case light

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .system: return "System"
        case .dark: return "Dark"
        case .light: return "Light"
        }
    }

    var preferredColorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .dark: return .dark
        case .light: return .light
        }
    }

    var nsAppearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .dark: return NSAppearance(named: .darkAqua)
        case .light: return NSAppearance(named: .aqua)
        }
    }
}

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
    static func adaptive(name: String, dark: NSColor, light: NSColor) -> Color {
        Color(nsColor: NSColor(name: NSColor.Name("ShermanSt.\(name)")) { appearance in
            let match = appearance.bestMatch(from: [.aqua, .darkAqua])
            return match == .aqua ? light : dark
        })
    }

    // Surfaces & Backgrounds (Dark preserves exact original hex values)
    static let canvas = adaptive(
        name: "canvas",
        dark: NSColor(red: 0.035, green: 0.051, blue: 0.071, alpha: 1.0),       // #090D12
        light: NSColor(red: 0.957, green: 0.965, blue: 0.976, alpha: 1.0)       // #F4F6F9
    )
    static let terminalBg = adaptive(
        name: "terminalBg",
        dark: NSColor(red: 0.024, green: 0.035, blue: 0.055, alpha: 1.0),       // #06090E
        light: NSColor(red: 0.933, green: 0.949, blue: 0.965, alpha: 1.0)       // #EEF2F6
    )
    static let elevatedSurface = adaptive(
        name: "elevatedSurface",
        dark: NSColor(red: 0.063, green: 0.090, blue: 0.125, alpha: 0.88),
        light: NSColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.94)
    )

    // Semantic Text
    static let primaryText = adaptive(
        name: "primaryText",
        dark: NSColor(white: 1.0, alpha: 0.94),
        light: NSColor(red: 0.059, green: 0.090, blue: 0.165, alpha: 1.0)       // #0F172A
    )
    static let secondaryText = adaptive(
        name: "secondaryText",
        dark: NSColor(white: 1.0, alpha: 0.68),
        light: NSColor(red: 0.278, green: 0.333, blue: 0.412, alpha: 1.0)       // #475569
    )
    static let tertiaryText = adaptive(
        name: "tertiaryText",
        dark: NSColor(white: 1.0, alpha: 0.45),
        light: NSColor(red: 0.392, green: 0.455, blue: 0.545, alpha: 1.0)       // #64748B
    )

    // Semantic Hairlines & Fills
    static let hairline = adaptive(
        name: "hairline",
        dark: NSColor(white: 1.0, alpha: 0.10),
        light: NSColor(red: 0.059, green: 0.090, blue: 0.165, alpha: 0.10)
    )
    static let hairlineStrong = adaptive(
        name: "hairlineStrong",
        dark: NSColor(white: 1.0, alpha: 0.18),
        light: NSColor(red: 0.059, green: 0.090, blue: 0.165, alpha: 0.18)
    )
    static let subtleFill = adaptive(
        name: "subtleFill",
        dark: NSColor(white: 1.0, alpha: 0.05),
        light: NSColor(red: 0.059, green: 0.090, blue: 0.165, alpha: 0.045)
    )
    static let hoverFill = adaptive(
        name: "hoverFill",
        dark: NSColor(white: 1.0, alpha: 0.10),
        light: NSColor(red: 0.059, green: 0.090, blue: 0.165, alpha: 0.08)
    )
    static let pressedFill = adaptive(
        name: "pressedFill",
        dark: NSColor(white: 1.0, alpha: 0.15),
        light: NSColor(red: 0.059, green: 0.090, blue: 0.165, alpha: 0.13)
    )
    static let cardShadow = adaptive(
        name: "cardShadow",
        dark: NSColor(white: 0.0, alpha: 0.52),
        light: NSColor(red: 0.059, green: 0.090, blue: 0.165, alpha: 0.14)
    )

    // Accent Hues (Dark preserves exact original hex; Light tuned for >=4.5:1 contrast)
    static let cyan = adaptive(
        name: "cyan",
        dark: NSColor(red: 0.220, green: 0.741, blue: 0.973, alpha: 1.0),       // #38BDF8
        light: NSColor(red: 0.008, green: 0.518, blue: 0.780, alpha: 1.0)       // #0284C7
    )
    static let amber = adaptive(
        name: "amber",
        dark: NSColor(red: 0.961, green: 0.620, blue: 0.043, alpha: 1.0),       // #F59E0B
        light: NSColor(red: 0.706, green: 0.325, blue: 0.035, alpha: 1.0)       // #B45309
    )
    static let teal = adaptive(
        name: "teal",
        dark: NSColor(red: 0.078, green: 0.722, blue: 0.651, alpha: 1.0),       // #14B8A6
        light: NSColor(red: 0.059, green: 0.463, blue: 0.431, alpha: 1.0)       // #0F766E
    )
    static let emerald = adaptive(
        name: "emerald",
        dark: NSColor(red: 0.063, green: 0.725, blue: 0.506, alpha: 1.0),       // #10B981
        light: NSColor(red: 0.016, green: 0.471, blue: 0.341, alpha: 1.0)       // #047857
    )
    static let crimson = adaptive(
        name: "crimson",
        dark: NSColor(red: 0.937, green: 0.267, blue: 0.267, alpha: 1.0),       // #EF4444
        light: NSColor(red: 0.863, green: 0.149, blue: 0.149, alpha: 1.0)       // #DC2626
    )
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
    static let appearanceModeKey = "theme.appearanceMode"
    static let themePresetKey = "theme.preset"
    static let accentPaletteKey = "theme.accentPalette"
    static let surfaceStyleKey = "theme.surfaceStyle"
    static let cornerStyleKey = "theme.cornerStyle"

    static let shared = ShermanStThemeStore()

    private let defaults: UserDefaults

    @Published var appearanceMode: AppAppearanceMode {
        didSet {
            defaults.set(appearanceMode.rawValue, forKey: Self.appearanceModeKey)
            if defaults === UserDefaults.standard {
                applySystemAppearance()
            }
        }
    }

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
        self.appearanceMode = defaults.string(forKey: Self.appearanceModeKey)
            .flatMap(AppAppearanceMode.init(rawValue:)) ?? .dark
        self.themePreset = defaults.string(forKey: Self.themePresetKey)
            .flatMap(AppThemePreset.init(rawValue:)) ?? .obsidianSpatial
        self.accentPalette = defaults.string(forKey: Self.accentPaletteKey)
            .flatMap(ThemeAccentPalette.init(rawValue:)) ?? .cyan
        self.surfaceStyle = defaults.string(forKey: Self.surfaceStyleKey)
            .flatMap(ThemeSurfaceStyle.init(rawValue:)) ?? .softGlass
        self.cornerStyle = defaults.string(forKey: Self.cornerStyleKey)
            .flatMap(ThemeCornerStyle.init(rawValue:)) ?? .smooth
        if defaults === UserDefaults.standard {
            applySystemAppearance()
        }
    }

    func applySystemAppearance() {
        NSApp?.appearance = appearanceMode.nsAppearance
    }

    var accentColor: Color {
        accentPalette.color
    }

    var cornerRadius: CGFloat {
        cornerStyle.radius
    }

    var preferredColorScheme: ColorScheme? {
        appearanceMode.preferredColorScheme
    }

    var showsTechnicalDotGrid: Bool {
        themePreset == .obsidianSpatial
    }

    var canvasBackground: Color {
        switch themePreset {
        case .obsidianSpatial:
            return ObsidianPalette.canvas
        case .midnightStudio:
            return ObsidianPalette.adaptive(
                name: "canvasMidnightStudio",
                dark: NSColor(red: 0.08, green: 0.09, blue: 0.14, alpha: 1.0),
                light: NSColor(red: 0.935, green: 0.942, blue: 0.975, alpha: 1.0)
            )
        case .oceanGlass:
            return ObsidianPalette.adaptive(
                name: "canvasOceanGlass",
                dark: NSColor(red: 0.06, green: 0.12, blue: 0.17, alpha: 1.0),
                light: NSColor(red: 0.922, green: 0.958, blue: 0.978, alpha: 1.0)
            )
        case .emeraldOps:
            return ObsidianPalette.adaptive(
                name: "canvasEmeraldOps",
                dark: NSColor(red: 0.07, green: 0.11, blue: 0.10, alpha: 1.0),
                light: NSColor(red: 0.925, green: 0.962, blue: 0.948, alpha: 1.0)
            )
        case .warmGraphite:
            return ObsidianPalette.adaptive(
                name: "canvasWarmGraphite",
                dark: NSColor(red: 0.11, green: 0.10, blue: 0.09, alpha: 1.0),
                light: NSColor(red: 0.965, green: 0.952, blue: 0.935, alpha: 1.0)
            )
        case .systemAdaptive:
            return Color(nsColor: .windowBackgroundColor)
        }
    }

    var elevatedSurfaceColor: Color {
        switch (themePreset, surfaceStyle) {
        case (.obsidianSpatial, .minimalFlat):
            return ObsidianPalette.elevatedSurface.opacity(0.86)
        case (.obsidianSpatial, _):
            return ObsidianPalette.elevatedSurface
        case (.systemAdaptive, .minimalFlat):
            return Color(nsColor: .controlBackgroundColor).opacity(0.6)
        case (.systemAdaptive, _):
            return Color(nsColor: .controlBackgroundColor)
        case (_, .minimalFlat):
            return ObsidianPalette.subtleFill
        case (_, .softGlass):
            return ObsidianPalette.hoverFill.opacity(0.75)
        case (_, .elevatedCards):
            return ObsidianPalette.hoverFill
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
            return ObsidianPalette.hairline
        case (_, .softGlass):
            return ObsidianPalette.hairlineStrong
        case (_, .elevatedCards):
            return accentColor.opacity(0.28)
        }
    }

    func resetDefaults() {
        appearanceMode = .dark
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
