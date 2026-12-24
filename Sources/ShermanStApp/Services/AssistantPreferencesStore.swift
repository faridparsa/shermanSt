import AppKit
import Foundation
import SwiftUI

enum AssistantAuroraPreset: String, CaseIterable, Identifiable, Codable, Sendable {
    case cyanTeal = "cyan_teal"
    case auroraViolet = "aurora_violet"
    case emeraldPulse = "emerald_pulse"
    case solarAmber = "solar_amber"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .cyanTeal: return "Cyan & Teal"
        case .auroraViolet: return "Aurora Violet"
        case .emeraldPulse: return "Emerald Pulse"
        case .solarAmber: return "Solar Amber"
        }
    }

    var primaryColor: Color {
        switch self {
        case .cyanTeal: return ObsidianPalette.cyan
        case .auroraViolet: return Color(red: 0.56, green: 0.44, blue: 0.98)
        case .emeraldPulse: return ObsidianPalette.emerald
        case .solarAmber: return ObsidianPalette.amber
        }
    }

    var gradientColors: [Color] {
        switch self {
        case .cyanTeal:
            return [
                ObsidianPalette.cyan,
                ObsidianPalette.teal,
                Color(red: 0.28, green: 0.56, blue: 0.98),
                ObsidianPalette.emerald,
                ObsidianPalette.cyan
            ]
        case .auroraViolet:
            return [
                Color(red: 0.56, green: 0.44, blue: 0.98),
                ObsidianPalette.cyan,
                Color(red: 0.88, green: 0.36, blue: 0.72),
                ObsidianPalette.teal,
                Color(red: 0.56, green: 0.44, blue: 0.98)
            ]
        case .emeraldPulse:
            return [
                ObsidianPalette.emerald,
                ObsidianPalette.teal,
                ObsidianPalette.cyan,
                Color(red: 0.22, green: 0.84, blue: 0.62),
                ObsidianPalette.emerald
            ]
        case .solarAmber:
            return [
                ObsidianPalette.amber,
                Color(red: 0.98, green: 0.42, blue: 0.38),
                ObsidianPalette.cyan,
                ObsidianPalette.amber
            ]
        }
    }
}

/// Persisted preferences for the Standalone Assistant App and Menu-Bar Mini Assistant.
/// Global shortcut defaults to unbound (`nil`) with zero hardcoded key strings.
@MainActor
final class AssistantPreferencesStore: ObservableObject {
    static let shared = AssistantPreferencesStore()

    nonisolated static let customHotkeyDefaultsKey = "assistant.customHotkeyData"
    nonisolated static let stayOpenAfterApplyDefaultsKey = "assistant.miniStayOpenAfterApply"
    nonisolated static let showMenuBarIconDefaultsKey = "assistant.showMenuBarIcon"
    nonisolated static let auroraBorderEnabledDefaultsKey = "assistant.auroraBorderEnabled"
    nonisolated static let auroraBorderPresetDefaultsKey = "assistant.auroraBorderPreset"
    nonisolated static let auroraAnimateBorderDefaultsKey = "assistant.auroraAnimateBorder"
    nonisolated static let assistantHotkeyDidChangeNotification = Notification.Name("ShermanSt.assistantHotkeyDidChange")

    private let defaults: UserDefaults

    @Published var customHotkey: CustomRecordedShortcut? {
        didSet {
            if let customHotkey, let encoded = try? JSONEncoder().encode(customHotkey) {
                defaults.set(encoded, forKey: Self.customHotkeyDefaultsKey)
            } else {
                defaults.removeObject(forKey: Self.customHotkeyDefaultsKey)
            }
            NotificationCenter.default.post(name: Self.assistantHotkeyDidChangeNotification, object: nil)
        }
    }

    @Published var miniAssistantStayOpenAfterApply: Bool {
        didSet {
            defaults.set(miniAssistantStayOpenAfterApply, forKey: Self.stayOpenAfterApplyDefaultsKey)
        }
    }

    @Published var showMenuBarAssistantIcon: Bool {
        didSet {
            defaults.set(showMenuBarAssistantIcon, forKey: Self.showMenuBarIconDefaultsKey)
        }
    }

    @Published var auroraBorderEnabled: Bool {
        didSet {
            defaults.set(auroraBorderEnabled, forKey: Self.auroraBorderEnabledDefaultsKey)
        }
    }

    @Published var auroraBorderPreset: AssistantAuroraPreset {
        didSet {
            defaults.set(auroraBorderPreset.rawValue, forKey: Self.auroraBorderPresetDefaultsKey)
        }
    }

    @Published var auroraAnimateBorder: Bool {
        didSet {
            defaults.set(auroraAnimateBorder, forKey: Self.auroraAnimateBorderDefaultsKey)
        }
    }

    @Published var hotkeyRegistrationError: String? = nil

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults

        if let data = defaults.data(forKey: Self.customHotkeyDefaultsKey),
           let decoded = try? JSONDecoder().decode(CustomRecordedShortcut.self, from: data) {
            self.customHotkey = decoded
        } else {
            self.customHotkey = nil
        }

        if defaults.object(forKey: Self.stayOpenAfterApplyDefaultsKey) != nil {
            self.miniAssistantStayOpenAfterApply = defaults.bool(forKey: Self.stayOpenAfterApplyDefaultsKey)
        } else {
            self.miniAssistantStayOpenAfterApply = true
        }

        if defaults.object(forKey: Self.showMenuBarIconDefaultsKey) != nil {
            self.showMenuBarAssistantIcon = defaults.bool(forKey: Self.showMenuBarIconDefaultsKey)
        } else {
            self.showMenuBarAssistantIcon = true
        }

        if defaults.object(forKey: Self.auroraBorderEnabledDefaultsKey) != nil {
            self.auroraBorderEnabled = defaults.bool(forKey: Self.auroraBorderEnabledDefaultsKey)
        } else {
            self.auroraBorderEnabled = true
        }

        if let presetRaw = defaults.string(forKey: Self.auroraBorderPresetDefaultsKey),
           let parsed = AssistantAuroraPreset(rawValue: presetRaw) {
            self.auroraBorderPreset = parsed
        } else {
            self.auroraBorderPreset = .cyanTeal
        }

        if defaults.object(forKey: Self.auroraAnimateBorderDefaultsKey) != nil {
            self.auroraAnimateBorder = defaults.bool(forKey: Self.auroraAnimateBorderDefaultsKey)
        } else {
            self.auroraAnimateBorder = true
        }
    }

    var effectiveHotkeyDisplaySymbol: String {
        customHotkey?.displaySymbol ?? "Unbound"
    }

    func updateCustomHotkey(_ recorded: CustomRecordedShortcut) {
        customHotkey = recorded
    }

    func clearCustomHotkey() {
        customHotkey = nil
    }
}
