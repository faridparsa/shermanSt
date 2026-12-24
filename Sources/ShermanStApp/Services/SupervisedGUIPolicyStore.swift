import AppKit
import Carbon.HIToolbox
import Foundation
import ShermanStCore

/// Arbitrary user-recorded keyboard shortcut persisted as `keyCode` + Carbon/AppKit modifiers.
struct CustomRecordedShortcut: Codable, Equatable, Hashable, Sendable {
    let keyCode: UInt16
    let modifierRawFlags: UInt
    let displaySymbol: String

    static let relevantModifierMask: NSEvent.ModifierFlags = [.control, .option, .shift, .command]

    init(keyCode: UInt16, modifierFlags: NSEvent.ModifierFlags, displaySymbol: String? = nil) {
        let masked = modifierFlags.intersection(Self.relevantModifierMask)
        self.keyCode = keyCode
        self.modifierRawFlags = masked.rawValue
        self.displaySymbol = displaySymbol ?? Self.formatDisplaySymbol(keyCode: keyCode, modifierFlags: masked)
    }

    var modifierFlags: NSEvent.ModifierFlags {
        NSEvent.ModifierFlags(rawValue: modifierRawFlags).intersection(Self.relevantModifierMask)
    }

    var carbonKeyCode: UInt32 {
        UInt32(keyCode)
    }

    var carbonModifiers: UInt32 {
        let flags = modifierFlags
        var mods: UInt32 = 0
        if flags.contains(.control) { mods |= UInt32(controlKey) }
        if flags.contains(.option) { mods |= UInt32(optionKey) }
        if flags.contains(.shift) { mods |= UInt32(shiftKey) }
        if flags.contains(.command) { mods |= UInt32(cmdKey) }
        return mods
    }

    func matches(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(Self.relevantModifierMask)
        return event.keyCode == keyCode && flags == modifierFlags
    }

    static func == (lhs: CustomRecordedShortcut, rhs: CustomRecordedShortcut) -> Bool {
        lhs.keyCode == rhs.keyCode && lhs.modifierRawFlags == rhs.modifierRawFlags
    }

    /// Validates a user-recorded key combination before persisting or registering.
    /// Returns an actionable error string when invalid, or `nil` if valid.
    static func validate(
        keyCode: UInt16,
        modifierFlags: NSEvent.ModifierFlags,
        conflictsWith sibling: CustomRecordedShortcut? = nil
    ) -> String? {
        if keyCode == UInt16(kVK_Escape) {
            return "Recording cancelled or invalid: Escape cannot be bound as a shortcut."
        }
        let masked = modifierFlags.intersection(relevantModifierMask)
        let primaryModifiers: NSEvent.ModifierFlags = [.command, .option, .control]
        if masked.intersection(primaryModifiers).isEmpty {
            return "Shortcut must include at least one modifier key (⌘, ⌥, or ⌃)."
        }

        // Prevent hijacking standard macOS / Sherman St critical app shortcuts.
        if masked == [.command] {
            let reservedCmdKeys: Set<UInt16> = [
                UInt16(kVK_ANSI_Q), // ⌘Q Quit
                UInt16(kVK_ANSI_W), // ⌘W Close
                UInt16(kVK_ANSI_H), // ⌘H Hide
                UInt16(kVK_Tab),    // ⌘Tab App Switcher
                UInt16(kVK_Space),  // ⌘Space Spotlight
                UInt16(kVK_ANSI_Comma) // ⌘, Settings
            ]
            if reservedCmdKeys.contains(keyCode) {
                let sym = formatDisplaySymbol(keyCode: keyCode, modifierFlags: masked)
                return "\(sym) is reserved by macOS or Sherman St. Add ⌥, ⌃, or ⇧."
            }
        }

        let candidate = CustomRecordedShortcut(keyCode: keyCode, modifierFlags: masked)
        if let sibling, candidate == sibling {
            return "\(candidate.displaySymbol) conflicts with the other active Sherman St hotkey."
        }
        return nil
    }

    static func formatDisplaySymbol(keyCode: UInt16, modifierFlags: NSEvent.ModifierFlags) -> String {
        let flags = modifierFlags.intersection(relevantModifierMask)
        var out = ""
        if flags.contains(.control) { out += "⌃" }
        if flags.contains(.option) { out += "⌥" }
        if flags.contains(.shift) { out += "⇧" }
        if flags.contains(.command) { out += "⌘" }
        out += keyLabel(for: keyCode)
        return out
    }

    static func keyLabel(for keyCode: UInt16) -> String {
        switch Int(keyCode) {
        case kVK_ANSI_A: return "A"
        case kVK_ANSI_B: return "B"
        case kVK_ANSI_C: return "C"
        case kVK_ANSI_D: return "D"
        case kVK_ANSI_E: return "E"
        case kVK_ANSI_F: return "F"
        case kVK_ANSI_G: return "G"
        case kVK_ANSI_H: return "H"
        case kVK_ANSI_I: return "I"
        case kVK_ANSI_J: return "J"
        case kVK_ANSI_K: return "K"
        case kVK_ANSI_L: return "L"
        case kVK_ANSI_M: return "M"
        case kVK_ANSI_N: return "N"
        case kVK_ANSI_O: return "O"
        case kVK_ANSI_P: return "P"
        case kVK_ANSI_Q: return "Q"
        case kVK_ANSI_R: return "R"
        case kVK_ANSI_S: return "S"
        case kVK_ANSI_T: return "T"
        case kVK_ANSI_U: return "U"
        case kVK_ANSI_V: return "V"
        case kVK_ANSI_W: return "W"
        case kVK_ANSI_X: return "X"
        case kVK_ANSI_Y: return "Y"
        case kVK_ANSI_Z: return "Z"
        case kVK_ANSI_0: return "0"
        case kVK_ANSI_1: return "1"
        case kVK_ANSI_2: return "2"
        case kVK_ANSI_3: return "3"
        case kVK_ANSI_4: return "4"
        case kVK_ANSI_5: return "5"
        case kVK_ANSI_6: return "6"
        case kVK_ANSI_7: return "7"
        case kVK_ANSI_8: return "8"
        case kVK_ANSI_9: return "9"
        case kVK_ANSI_Period: return "."
        case kVK_ANSI_Comma: return ","
        case kVK_ANSI_Slash: return "/"
        case kVK_ANSI_Backslash: return "\\"
        case kVK_ANSI_Semicolon: return ";"
        case kVK_ANSI_Quote: return "'"
        case kVK_ANSI_LeftBracket: return "["
        case kVK_ANSI_RightBracket: return "]"
        case kVK_ANSI_Minus: return "-"
        case kVK_ANSI_Equal: return "="
        case kVK_ANSI_Grave: return "`"
        case kVK_Space: return "Space"
        case kVK_Return: return "↩"
        case kVK_Tab: return "⇥"
        case kVK_Delete: return "⌫"
        case kVK_ForwardDelete: return "⌦"
        case kVK_LeftArrow: return "←"
        case kVK_RightArrow: return "→"
        case kVK_UpArrow: return "↑"
        case kVK_DownArrow: return "↓"
        case kVK_F1: return "F1"
        case kVK_F2: return "F2"
        case kVK_F3: return "F3"
        case kVK_F4: return "F4"
        case kVK_F5: return "F5"
        case kVK_F6: return "F6"
        case kVK_F7: return "F7"
        case kVK_F8: return "F8"
        case kVK_F9: return "F9"
        case kVK_F10: return "F10"
        case kVK_F11: return "F11"
        case kVK_F12: return "F12"
        default: return "Key\(keyCode)"
        }
    }
}

/// Configurable global shortcut to immediately terminate a Supervised GUI Session.
/// Uses non-Escape defaults so keyboards without a convenient Escape key or apps
/// that intercept Escape can always trigger the emergency kill-switch reliably.
enum EmergencyKillSwitchShortcut: String, CaseIterable, Identifiable, Sendable {
    case controlOptionK = "ctrl_opt_k"
    case optionSpace = "opt_space"
    case commandShiftPeriod = "cmd_shift_period"
    case commandShiftX = "cmd_shift_x"
    case controlShiftK = "ctrl_shift_k"
    case commandOptionK = "cmd_opt_k"

    var id: String { rawValue }

    var displaySymbol: String {
        switch self {
        case .controlOptionK: return "⌃⌥K"
        case .optionSpace: return "⌥Space"
        case .commandShiftPeriod: return "⌘⇧."
        case .commandShiftX: return "⌘⇧X"
        case .controlShiftK: return "⌃⇧K"
        case .commandOptionK: return "⌘⌥K"
        }
    }

    var displayName: String {
        switch self {
        case .controlOptionK: return "⌃⌥K (Control + Option + K)"
        case .optionSpace: return "⌥Space (Option + Space)"
        case .commandShiftPeriod: return "⌘⇧. (Command + Shift + Period)"
        case .commandShiftX: return "⌘⇧X (Command + Shift + X)"
        case .controlShiftK: return "⌃⇧K (Control + Shift + K)"
        case .commandOptionK: return "⌘⌥K (Command + Option + K)"
        }
    }

    var keyCode: UInt16 {
        switch self {
        case .controlOptionK, .controlShiftK, .commandOptionK: return 40 // k
        case .optionSpace: return 49 // Space
        case .commandShiftPeriod: return 47 // .
        case .commandShiftX: return 7 // x
        }
    }

    var modifierFlags: NSEvent.ModifierFlags {
        switch self {
        case .controlOptionK: return [.control, .option]
        case .optionSpace: return [.option]
        case .commandShiftPeriod, .commandShiftX: return [.command, .shift]
        case .controlShiftK: return [.control, .shift]
        case .commandOptionK: return [.command, .option]
        }
    }

    func matches(_ event: NSEvent) -> Bool {
        let relevant: NSEvent.ModifierFlags = [.command, .shift, .option, .control]
        let flags = event.modifierFlags.intersection(relevant)
        return event.keyCode == keyCode && flags == modifierFlags
    }
}

/// Configurable universal system-wide shortcut to summon or dismiss the Context-Aware Mini HUD
/// from any macOS Space or foreground application.
enum MiniHUDHotkeyShortcut: String, CaseIterable, Identifiable, Sendable {
    case controlOptionM = "ctrl_opt_m"
    case optionSpace = "opt_space"
    case commandShiftM = "cmd_shift_m"
    case controlOptionSpace = "ctrl_opt_space"
    case optionShiftSpace = "opt_shift_space"
    case disabled = "disabled"

    var id: String { rawValue }

    var isEnabled: Bool { self != .disabled }

    var displaySymbol: String {
        switch self {
        case .controlOptionM: return "⌃⌥M"
        case .optionSpace: return "⌥Space"
        case .commandShiftM: return "⌘⇧M"
        case .controlOptionSpace: return "⌃⌥Space"
        case .optionShiftSpace: return "⌥⇧Space"
        case .disabled: return "Off"
        }
    }

    var displayName: String {
        switch self {
        case .controlOptionM: return "⌃⌥M (Control + Option + M)"
        case .optionSpace: return "⌥Space (Option + Space)"
        case .commandShiftM: return "⌘⇧M (Command + Shift + M)"
        case .controlOptionSpace: return "⌃⌥Space (Control + Option + Space)"
        case .optionShiftSpace: return "⌥⇧Space (Option + Shift + Space)"
        case .disabled: return "Off (Disabled)"
        }
    }

    var keyCode: UInt16? {
        switch self {
        case .controlOptionM, .commandShiftM: return UInt16(kVK_ANSI_M)
        case .optionSpace, .controlOptionSpace, .optionShiftSpace: return UInt16(kVK_Space)
        case .disabled: return nil
        }
    }

    var modifierFlags: NSEvent.ModifierFlags {
        switch self {
        case .controlOptionM, .controlOptionSpace: return [.control, .option]
        case .optionSpace: return [.option]
        case .commandShiftM: return [.command, .shift]
        case .optionShiftSpace: return [.option, .shift]
        case .disabled: return []
        }
    }

    var carbonKeyCode: UInt32? {
        keyCode.map(UInt32.init)
    }

    var carbonModifiers: UInt32? {
        switch self {
        case .controlOptionM, .controlOptionSpace:
            return UInt32(controlKey | optionKey)
        case .optionSpace:
            return UInt32(optionKey)
        case .commandShiftM:
            return UInt32(cmdKey | shiftKey)
        case .optionShiftSpace:
            return UInt32(optionKey | shiftKey)
        case .disabled:
            return nil
        }
    }

    func conflicts(with killSwitch: EmergencyKillSwitchShortcut) -> Bool {
        guard self != .disabled, let keyCode else { return false }
        return keyCode == killSwitch.keyCode && modifierFlags == killSwitch.modifierFlags
    }
}

/// Locally persisted configuration for Supervised GUI Automation:
/// - Time-boxed session duration (5, 10, or 15 minutes; default 10 minutes)
/// - Configurable global emergency kill-switch shortcut (default `⌃⌥K`)
/// - Configurable sensitive-app denylist (always prompting per-action)
final class SupervisedGUIPolicyStore: @unchecked Sendable {
    static let sessionDurationDefaultsKey = "gui.sessionDurationSeconds"
    static let sensitiveAppDenylistDefaultsKey = "gui.sensitiveAppDenylist"
    static let killSwitchShortcutDefaultsKey = "gui.killSwitchShortcut"
    static let killSwitchCustomShortcutDefaultsKey = "gui.killSwitchCustomShortcut"
    static let killSwitchEnabledDefaultsKey = "gui.killSwitchEnabled"
    static let killSwitchDidChangeNotification = Notification.Name("ShermanSt.killSwitchShortcutDidChange")
    static let miniHUDCustomHotkeyDefaultsKey = "miniHUD.customHotkeyShortcut"
    static let executionTargetModeDefaultsKey = "gui.executionTargetMode"
    static let executionTargetModeDidChangeNotification = Notification.Name("ShermanSt.executionTargetModeDidChange")
    static let vmHardwareProfileDefaultsKey = "vm.hardwareProfile"
    static let vmStorageDirectoryDefaultsKey = "vm.storageDirectoryPath"
    static let vmStorageDirectoryDidChangeNotification = Notification.Name("ShermanSt.vmStorageDirectoryDidChange")
    static let actionBudgetDefaultsKey = "gui.actionBudgetLimit"
    static let terminalSessionDurationDefaultsKey = "terminal.sessionDurationSeconds"
    static let terminalCommandBudgetDefaultsKey = "terminal.commandBudgetLimit"
    static let approvalNotificationsEnabledDefaultsKey = "approvals.systemNotificationsEnabled"
    static let autoShowMiniHUDOnApprovalDefaultsKey = "approvals.autoShowMiniHUD"
    static let miniHUDHotkeyShortcutDefaultsKey = "miniHUD.hotkeyShortcut"
    static let miniHUDHotkeyDidChangeNotification = Notification.Name("ShermanSt.miniHUDHotkeyDidChange")
    static let miniHUDAutoHideWhenIdleDefaultsKey = "miniHUD.autoHideWhenIdle"
    static let miniHUDAutoShowOnActivityDefaultsKey = "miniHUD.autoShowOnActivity"
    static let miniHUDSettingsDidChangeNotification = Notification.Name("ShermanSt.miniHUDSettingsDidChange")
    static let redactNonAllowlistedAppsDefaultsKey = "gui.redactNonAllowlistedAppsInScreenshots"
    static let targetScopedFilesInAgentVMDefaultsKey = "vm.targetScopedFilesInAgentVM"
    static let guiPolicyDidChangeNotification = Notification.Name("ShermanSt.guiPolicyDidChange")

    static let shared = SupervisedGUIPolicyStore()

    private let defaults: UserDefaults
    private let lock = NSLock()

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var sessionDurationSeconds: Int {
        get {
            lock.lock(); defer { lock.unlock() }
            if defaults.object(forKey: Self.sessionDurationDefaultsKey) == nil {
                return SupervisedGUISessionDuration.tenMinutes.rawValue
            }
            return max(0, defaults.integer(forKey: Self.sessionDurationDefaultsKey))
        }
        set {
            lock.lock(); defer { lock.unlock() }
            defaults.set(max(0, newValue), forKey: Self.sessionDurationDefaultsKey)
        }
    }

    var sessionDuration: SupervisedGUISessionDuration {
        get {
            SupervisedGUISessionDuration(rawValue: sessionDurationSeconds) ?? .tenMinutes
        }
        set {
            sessionDurationSeconds = newValue.rawValue
        }
    }

    var actionBudgetCount: Int {
        get {
            lock.lock(); defer { lock.unlock() }
            return max(0, defaults.integer(forKey: Self.actionBudgetDefaultsKey))
        }
        set {
            lock.lock(); defer { lock.unlock() }
            defaults.set(max(0, newValue), forKey: Self.actionBudgetDefaultsKey)
        }
    }

    var actionBudget: SupervisedGUIActionBudget {
        get {
            SupervisedGUIActionBudget(rawValue: actionBudgetCount) ?? .unlimited
        }
        set {
            actionBudgetCount = newValue.rawValue
        }
    }

    var terminalSessionDurationSeconds: Int {
        get {
            lock.lock(); defer { lock.unlock() }
            if defaults.object(forKey: Self.terminalSessionDurationDefaultsKey) == nil {
                return SupervisedTerminalSessionDuration.tenMinutes.rawValue
            }
            return max(0, defaults.integer(forKey: Self.terminalSessionDurationDefaultsKey))
        }
        set {
            lock.lock(); defer { lock.unlock() }
            defaults.set(max(0, newValue), forKey: Self.terminalSessionDurationDefaultsKey)
        }
    }

    var terminalSessionDuration: SupervisedTerminalSessionDuration {
        get {
            SupervisedTerminalSessionDuration(rawValue: terminalSessionDurationSeconds) ?? .tenMinutes
        }
        set {
            terminalSessionDurationSeconds = newValue.rawValue
        }
    }

    var terminalCommandBudgetCount: Int {
        get {
            lock.lock(); defer { lock.unlock() }
            return max(0, defaults.integer(forKey: Self.terminalCommandBudgetDefaultsKey))
        }
        set {
            lock.lock(); defer { lock.unlock() }
            defaults.set(max(0, newValue), forKey: Self.terminalCommandBudgetDefaultsKey)
        }
    }

    var terminalCommandBudget: SupervisedTerminalCommandBudget {
        get {
            SupervisedTerminalCommandBudget(rawValue: terminalCommandBudgetCount) ?? .unlimited
        }
        set {
            terminalCommandBudgetCount = newValue.rawValue
        }
    }

    var approvalNotificationsEnabled: Bool {
        get {
            lock.lock(); defer { lock.unlock() }
            if defaults.object(forKey: Self.approvalNotificationsEnabledDefaultsKey) == nil {
                return true
            }
            return defaults.bool(forKey: Self.approvalNotificationsEnabledDefaultsKey)
        }
        set {
            lock.lock(); defer { lock.unlock() }
            defaults.set(newValue, forKey: Self.approvalNotificationsEnabledDefaultsKey)
        }
    }

    var autoShowMiniHUDOnApproval: Bool {
        get {
            lock.lock(); defer { lock.unlock() }
            if defaults.object(forKey: Self.autoShowMiniHUDOnApprovalDefaultsKey) == nil {
                return true
            }
            return defaults.bool(forKey: Self.autoShowMiniHUDOnApprovalDefaultsKey)
        }
        set {
            lock.lock()
            defaults.set(newValue, forKey: Self.autoShowMiniHUDOnApprovalDefaultsKey)
            lock.unlock()
            NotificationCenter.default.post(name: Self.miniHUDSettingsDidChangeNotification, object: nil)
        }
    }

    var miniHUDHotkeyShortcut: MiniHUDHotkeyShortcut {
        get {
            lock.lock(); defer { lock.unlock() }
            if let raw = defaults.string(forKey: Self.miniHUDHotkeyShortcutDefaultsKey),
               let parsed = MiniHUDHotkeyShortcut(rawValue: raw) {
                return parsed
            }
            return .controlOptionM
        }
        set {
            lock.lock()
            defaults.set(newValue.rawValue, forKey: Self.miniHUDHotkeyShortcutDefaultsKey)
            defaults.removeObject(forKey: Self.miniHUDCustomHotkeyDefaultsKey)
            lock.unlock()
            NotificationCenter.default.post(name: Self.miniHUDHotkeyDidChangeNotification, object: nil)
        }
    }

    var customMiniHUDHotkey: CustomRecordedShortcut? {
        get {
            lock.lock(); defer { lock.unlock() }
            guard let data = defaults.data(forKey: Self.miniHUDCustomHotkeyDefaultsKey) else { return nil }
            return try? JSONDecoder().decode(CustomRecordedShortcut.self, from: data)
        }
        set {
            lock.lock()
            if let newValue, let encoded = try? JSONEncoder().encode(newValue) {
                defaults.set(encoded, forKey: Self.miniHUDCustomHotkeyDefaultsKey)
                defaults.set("custom", forKey: Self.miniHUDHotkeyShortcutDefaultsKey)
            } else {
                defaults.removeObject(forKey: Self.miniHUDCustomHotkeyDefaultsKey)
            }
            lock.unlock()
            NotificationCenter.default.post(name: Self.miniHUDHotkeyDidChangeNotification, object: nil)
        }
    }

    var effectiveMiniHUDHotkey: CustomRecordedShortcut? {
        if let custom = customMiniHUDHotkey {
            return custom
        }
        let preset = miniHUDHotkeyShortcut
        guard preset.isEnabled, let keyCode = preset.keyCode else { return nil }
        return CustomRecordedShortcut(keyCode: keyCode, modifierFlags: preset.modifierFlags, displaySymbol: preset.displaySymbol)
    }

    var effectiveMiniHUDHotkeySymbol: String {
        effectiveMiniHUDHotkey?.displaySymbol ?? "Off"
    }

    func resetMiniHUDHotkeyToDefault() {
        miniHUDHotkeyShortcut = .controlOptionM
    }

    func clearMiniHUDHotkey() {
        miniHUDHotkeyShortcut = .disabled
    }

    var miniHUDAutoHideWhenIdle: Bool {
        get {
            lock.lock(); defer { lock.unlock() }
            if defaults.object(forKey: Self.miniHUDAutoHideWhenIdleDefaultsKey) == nil {
                return true
            }
            return defaults.bool(forKey: Self.miniHUDAutoHideWhenIdleDefaultsKey)
        }
        set {
            lock.lock()
            defaults.set(newValue, forKey: Self.miniHUDAutoHideWhenIdleDefaultsKey)
            lock.unlock()
            NotificationCenter.default.post(name: Self.miniHUDSettingsDidChangeNotification, object: nil)
        }
    }

    var miniHUDAutoShowOnActivity: Bool {
        get {
            lock.lock(); defer { lock.unlock() }
            if defaults.object(forKey: Self.miniHUDAutoShowOnActivityDefaultsKey) == nil {
                return true
            }
            return defaults.bool(forKey: Self.miniHUDAutoShowOnActivityDefaultsKey)
        }
        set {
            lock.lock()
            defaults.set(newValue, forKey: Self.miniHUDAutoShowOnActivityDefaultsKey)
            lock.unlock()
            NotificationCenter.default.post(name: Self.miniHUDSettingsDidChangeNotification, object: nil)
        }
    }

    var isKillSwitchHotkeyEnabled: Bool {
        get {
            lock.lock(); defer { lock.unlock() }
            if defaults.object(forKey: Self.killSwitchEnabledDefaultsKey) == nil {
                return true
            }
            return defaults.bool(forKey: Self.killSwitchEnabledDefaultsKey)
        }
        set {
            lock.lock()
            defaults.set(newValue, forKey: Self.killSwitchEnabledDefaultsKey)
            lock.unlock()
            NotificationCenter.default.post(name: Self.killSwitchDidChangeNotification, object: nil)
        }
    }

    var killSwitchShortcut: EmergencyKillSwitchShortcut {
        get {
            lock.lock(); defer { lock.unlock() }
            if let raw = defaults.string(forKey: Self.killSwitchShortcutDefaultsKey),
               let parsed = EmergencyKillSwitchShortcut(rawValue: raw) {
                return parsed
            }
            return .controlOptionK
        }
        set {
            lock.lock()
            defaults.set(newValue.rawValue, forKey: Self.killSwitchShortcutDefaultsKey)
            defaults.removeObject(forKey: Self.killSwitchCustomShortcutDefaultsKey)
            defaults.set(true, forKey: Self.killSwitchEnabledDefaultsKey)
            lock.unlock()
            NotificationCenter.default.post(name: Self.killSwitchDidChangeNotification, object: nil)
        }
    }

    var customKillSwitchShortcut: CustomRecordedShortcut? {
        get {
            lock.lock(); defer { lock.unlock() }
            guard let data = defaults.data(forKey: Self.killSwitchCustomShortcutDefaultsKey) else { return nil }
            return try? JSONDecoder().decode(CustomRecordedShortcut.self, from: data)
        }
        set {
            lock.lock()
            if let newValue, let encoded = try? JSONEncoder().encode(newValue) {
                defaults.set(encoded, forKey: Self.killSwitchCustomShortcutDefaultsKey)
                defaults.set(true, forKey: Self.killSwitchEnabledDefaultsKey)
            } else {
                defaults.removeObject(forKey: Self.killSwitchCustomShortcutDefaultsKey)
            }
            lock.unlock()
            NotificationCenter.default.post(name: Self.killSwitchDidChangeNotification, object: nil)
        }
    }

    var effectiveKillSwitchShortcut: CustomRecordedShortcut {
        if let custom = customKillSwitchShortcut {
            return custom
        }
        let preset = killSwitchShortcut
        return CustomRecordedShortcut(keyCode: preset.keyCode, modifierFlags: preset.modifierFlags, displaySymbol: preset.displaySymbol)
    }

    var effectiveKillSwitchShortcutForMatching: CustomRecordedShortcut? {
        guard isKillSwitchHotkeyEnabled else { return nil }
        return effectiveKillSwitchShortcut
    }

    var effectiveKillSwitchDisplaySymbol: String {
        isKillSwitchHotkeyEnabled ? effectiveKillSwitchShortcut.displaySymbol : "Off"
    }

    func resetKillSwitchToDefault() {
        killSwitchShortcut = .controlOptionK
    }

    func clearKillSwitchShortcut() {
        lock.lock()
        defaults.set(false, forKey: Self.killSwitchEnabledDefaultsKey)
        defaults.removeObject(forKey: Self.killSwitchCustomShortcutDefaultsKey)
        lock.unlock()
        NotificationCenter.default.post(name: Self.killSwitchDidChangeNotification, object: nil)
    }

    var executionTargetMode: ExecutionTargetMode {
        get {
            lock.lock(); defer { lock.unlock() }
            if let raw = defaults.string(forKey: Self.executionTargetModeDefaultsKey),
               let parsed = ExecutionTargetMode(rawValue: raw) {
                return parsed
            }
            return .hostMac
        }
        set {
            lock.lock()
            let previousRaw = defaults.string(forKey: Self.executionTargetModeDefaultsKey)
            defaults.set(newValue.rawValue, forKey: Self.executionTargetModeDefaultsKey)
            lock.unlock()
            if previousRaw != newValue.rawValue {
                NotificationCenter.default.post(name: Self.executionTargetModeDidChangeNotification, object: nil)
            }
        }
    }

    var vmHardwareProfile: AgentVMHardwareProfile {
        get {
            lock.lock(); defer { lock.unlock() }
            let hostCPU = max(2, ProcessInfo.processInfo.activeProcessorCount)
            let hostRAMGB = max(4, Int(ProcessInfo.processInfo.physicalMemory / 1_073_741_824))
            if let data = defaults.data(forKey: Self.vmHardwareProfileDefaultsKey),
               let decoded = try? JSONDecoder().decode(AgentVMHardwareProfile.self, from: data) {
                return decoded.clamped(hostMaxCPU: hostCPU, hostMaxMemoryGB: hostRAMGB)
            }
            return AgentVMHardwareProfile().clamped(hostMaxCPU: hostCPU, hostMaxMemoryGB: hostRAMGB)
        }
        set {
            let hostCPU = max(2, ProcessInfo.processInfo.activeProcessorCount)
            let hostRAMGB = max(4, Int(ProcessInfo.processInfo.physicalMemory / 1_073_741_824))
            let clamped = newValue.clamped(hostMaxCPU: hostCPU, hostMaxMemoryGB: hostRAMGB)
            lock.lock()
            if let data = try? JSONEncoder().encode(clamped) {
                defaults.set(data, forKey: Self.vmHardwareProfileDefaultsKey)
            }
            lock.unlock()
        }
    }

    /// Optional user-selected directory for Agent VM disk and platform state (e.g., an external `/Volumes/...` drive).
    /// When `nil`, `AgentVMPaths.defaultBaseDirectory` is used.
    var vmStorageDirectoryURL: URL? {
        get {
            lock.lock(); defer { lock.unlock() }
            guard let raw = defaults.string(forKey: Self.vmStorageDirectoryDefaultsKey)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty else {
                return nil
            }
            return URL(fileURLWithPath: raw, isDirectory: true).standardizedFileURL
        }
        set {
            let standardized = newValue?.standardizedFileURL.path
            lock.lock()
            let previous = defaults.string(forKey: Self.vmStorageDirectoryDefaultsKey)
            if let standardized, !standardized.isEmpty {
                defaults.set(standardized, forKey: Self.vmStorageDirectoryDefaultsKey)
            } else {
                defaults.removeObject(forKey: Self.vmStorageDirectoryDefaultsKey)
            }
            lock.unlock()
            if previous != standardized {
                NotificationCenter.default.post(name: Self.vmStorageDirectoryDidChangeNotification, object: nil)
            }
        }
    }

    func sensitiveBundleIdentifiers() -> [String] {
        lock.lock(); defer { lock.unlock() }
        guard defaults.object(forKey: Self.sensitiveAppDenylistDefaultsKey) != nil,
              let saved = defaults.stringArray(forKey: Self.sensitiveAppDenylistDefaultsKey) else {
            return SupervisedGUISensitiveAppPolicy.defaultSensitiveBundleIdentifiers
        }
        return Self.sanitizeBundleList(saved)
    }

    @discardableResult
    func addSensitiveBundleIdentifier(_ bundleID: String) -> Bool {
        let trimmed = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard AppAllowlistStore.isValidBundleIdentifier(trimmed) else { return false }
        lock.lock(); defer { lock.unlock() }
        var current = currentDenylistLocked()
        if !current.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            current.append(trimmed)
        }
        defaults.set(Self.sanitizeBundleList(current), forKey: Self.sensitiveAppDenylistDefaultsKey)
        return true
    }

    func removeSensitiveBundleIdentifier(_ bundleID: String) {
        let trimmed = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        lock.lock(); defer { lock.unlock() }
        var current = currentDenylistLocked()
        current.removeAll { $0.caseInsensitiveCompare(trimmed) == .orderedSame }
        defaults.set(Self.sanitizeBundleList(current), forKey: Self.sensitiveAppDenylistDefaultsKey)
    }

    func resetSensitiveDenylistToDefaults() {
        lock.lock(); defer { lock.unlock() }
        defaults.removeObject(forKey: Self.sensitiveAppDenylistDefaultsKey)
    }

    func replaceSensitiveBundleIdentifiers(_ bundleIdentifiers: [String]) {
        lock.lock(); defer { lock.unlock() }
        defaults.set(Self.sanitizeBundleList(bundleIdentifiers), forKey: Self.sensitiveAppDenylistDefaultsKey)
    }

    func currentSensitivePolicy() -> SupervisedGUISensitiveAppPolicy {
        SupervisedGUISensitiveAppPolicy(denylistedBundleIdentifiers: sensitiveBundleIdentifiers())
    }

    var redactNonAllowlistedAppsInScreenshots: Bool {
        get {
            lock.lock(); defer { lock.unlock() }
            guard defaults.object(forKey: Self.redactNonAllowlistedAppsDefaultsKey) != nil else {
                return false
            }
            return defaults.bool(forKey: Self.redactNonAllowlistedAppsDefaultsKey)
        }
        set {
            lock.lock()
            defaults.set(newValue, forKey: Self.redactNonAllowlistedAppsDefaultsKey)
            lock.unlock()
            NotificationCenter.default.post(name: Self.guiPolicyDidChangeNotification, object: nil)
        }
    }

    var targetScopedFilesInAgentVM: Bool {
        get {
            lock.lock(); defer { lock.unlock() }
            guard defaults.object(forKey: Self.targetScopedFilesInAgentVMDefaultsKey) != nil else {
                return true
            }
            return defaults.bool(forKey: Self.targetScopedFilesInAgentVMDefaultsKey)
        }
        set {
            lock.lock()
            defaults.set(newValue, forKey: Self.targetScopedFilesInAgentVMDefaultsKey)
            lock.unlock()
            NotificationCenter.default.post(name: Self.guiPolicyDidChangeNotification, object: nil)
        }
    }

    private func currentDenylistLocked() -> [String] {
        guard defaults.object(forKey: Self.sensitiveAppDenylistDefaultsKey) != nil,
              let saved = defaults.stringArray(forKey: Self.sensitiveAppDenylistDefaultsKey) else {
            return SupervisedGUISensitiveAppPolicy.defaultSensitiveBundleIdentifiers
        }
        return Self.sanitizeBundleList(saved)
    }

    private static func sanitizeBundleList(_ raw: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for entry in raw {
            let trimmed = entry.trimmingCharacters(in: .whitespacesAndNewlines)
            guard AppAllowlistStore.isValidBundleIdentifier(trimmed) else { continue }
            if seen.insert(trimmed.lowercased()).inserted {
                result.append(trimmed)
            }
        }
        return result
    }
}
