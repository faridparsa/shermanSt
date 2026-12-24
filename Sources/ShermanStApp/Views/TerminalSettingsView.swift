import Combine
import ShermanStCore
import SwiftUI

@MainActor
final class SecuritySettingsModel: ObservableObject {
    @Published var requireBiometricApproval: Bool {
        didSet {
            UserDefaults.standard.set(
                requireBiometricApproval,
                forKey: LocalApprovalCenterModel.requireBiometricApprovalKey
            )
        }
    }

    // Scoped to selected (ConnectionID, TargetID) pair
    @Published var terminalEnabled: Bool = false
    @Published var terminalApprovalRequired: Bool = true
    @Published var loadUserZshStartupFiles: Bool = false
    @Published var forwardSSHAgentSocket: Bool = false
    @Published var terminalSessionDuration: SupervisedTerminalSessionDuration = .perCommand
    @Published var terminalSessionDurationSeconds: Int = 0
    @Published var customTerminalDurationValueText: String = "0"
    @Published var customTerminalDurationUnit: SupervisedDurationUnit = .minutes
    @Published var customTerminalDurationError: String?
    @Published var terminalCommandBudget: SupervisedTerminalCommandBudget = .twentyFive
    @Published var terminalCommandBudgetCount: Int = 25
    @Published var customTerminalBudgetText: String = "25"
    @Published var customTerminalBudgetError: String?

    var selectedTerminalDurationPreset: SupervisedTerminalSessionDuration? {
        SupervisedTerminalSessionDuration(rawValue: terminalSessionDurationSeconds)
    }

    var selectedTerminalBudgetPreset: SupervisedTerminalCommandBudget? {
        SupervisedTerminalCommandBudget(rawValue: terminalCommandBudgetCount)
    }
    @Published var deniedCommandPatterns: [String] = []
    @Published var newDeniedCommandPatternDraft: String = ""

    // Host-wide UI & notification controls
    @Published var approvalNotificationsEnabled: Bool {
        didSet {
            SupervisedGUIPolicyStore.shared.approvalNotificationsEnabled = approvalNotificationsEnabled
        }
    }

    @Published var autoShowMiniHUDOnApproval: Bool {
        didSet {
            SupervisedGUIPolicyStore.shared.autoShowMiniHUDOnApproval = autoShowMiniHUDOnApproval
        }
    }

    @Published var miniHUDAutoShowOnActivity: Bool {
        didSet {
            SupervisedGUIPolicyStore.shared.miniHUDAutoShowOnActivity = miniHUDAutoShowOnActivity
            SupervisedGUIPolicyStore.shared.autoShowMiniHUDOnApproval = miniHUDAutoShowOnActivity
        }
    }

    @Published var miniHUDAutoHideWhenIdle: Bool {
        didSet {
            SupervisedGUIPolicyStore.shared.miniHUDAutoHideWhenIdle = miniHUDAutoHideWhenIdle
        }
    }

    @Published var miniHUDHotkeyShortcut: MiniHUDHotkeyShortcut {
        didSet {
            SupervisedGUIPolicyStore.shared.miniHUDHotkeyShortcut = miniHUDHotkeyShortcut
            effectiveMiniHUDHotkeySymbol = SupervisedGUIPolicyStore.shared.effectiveMiniHUDHotkeySymbol
            refreshMiniHUDConflictWarning()
        }
    }

    @Published var effectiveMiniHUDHotkeySymbol: String
    @Published var miniHUDConflictWarning: String?

    private let scopeStore: ScopedProfileStore
    private let scopeState: ProfileScopeUIState
    private var cancellables: Set<AnyCancellable> = []

    init(
        scopeStore: ScopedProfileStore = .shared,
        scopeState: ProfileScopeUIState = .shared
    ) {
        self.scopeStore = scopeStore
        self.scopeState = scopeState
        self.requireBiometricApproval = UserDefaults.standard.bool(
            forKey: LocalApprovalCenterModel.requireBiometricApprovalKey
        )
        self.approvalNotificationsEnabled = SupervisedGUIPolicyStore.shared.approvalNotificationsEnabled
        self.autoShowMiniHUDOnApproval = SupervisedGUIPolicyStore.shared.autoShowMiniHUDOnApproval
        self.miniHUDAutoShowOnActivity = SupervisedGUIPolicyStore.shared.miniHUDAutoShowOnActivity
        self.miniHUDAutoHideWhenIdle = SupervisedGUIPolicyStore.shared.miniHUDAutoHideWhenIdle
        self.miniHUDHotkeyShortcut = SupervisedGUIPolicyStore.shared.miniHUDHotkeyShortcut
        self.effectiveMiniHUDHotkeySymbol = SupervisedGUIPolicyStore.shared.effectiveMiniHUDHotkeySymbol
        refreshMiniHUDConflictWarning()

        NotificationCenter.default.publisher(for: ScopedProfileStore.didChangeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.reloadScopedFields()
            }
            .store(in: &cancellables)

        scopeState.$selectedConnectionID
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.reloadScopedFields()
            }
            .store(in: &cancellables)

        scopeState.$selectedTargetID
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.reloadScopedFields()
            }
            .store(in: &cancellables)

        reloadScopedFields()
    }

    func reloadScopedFields() {
        let profile = scopeStore.profile(for: scopeState.selectedScopeID)
        terminalEnabled = profile.terminalEnabled
        terminalApprovalRequired = profile.terminalApprovalRequired
        loadUserZshStartupFiles = profile.loadUserZshStartupFiles
        forwardSSHAgentSocket = profile.forwardSSHAgentSocket
        terminalSessionDurationSeconds = max(0, profile.terminalSessionDuration)
        terminalSessionDuration = SupervisedTerminalSessionDuration(rawValue: terminalSessionDurationSeconds) ?? .perCommand
        let parsedDraft = Int(customTerminalDurationValueText.trimmingCharacters(in: .whitespacesAndNewlines))
        let draftSeconds = parsedDraft.map { SupervisedDurationUnit.seconds(for: $0, unit: customTerminalDurationUnit) }
        if draftSeconds != terminalSessionDurationSeconds {
            let decomposed = SupervisedDurationUnit.decompose(seconds: terminalSessionDurationSeconds)
            customTerminalDurationValueText = String(decomposed.value)
            customTerminalDurationUnit = decomposed.unit
        }
        customTerminalDurationError = nil

        terminalCommandBudgetCount = max(0, profile.terminalCommandBudget)
        terminalCommandBudget = SupervisedTerminalCommandBudget(rawValue: terminalCommandBudgetCount) ?? .twentyFive
        if Int(customTerminalBudgetText.trimmingCharacters(in: .whitespacesAndNewlines)) != terminalCommandBudgetCount {
            customTerminalBudgetText = String(terminalCommandBudgetCount)
        }
        customTerminalBudgetError = nil
        deniedCommandPatterns = profile.deniedCommandPatterns
    }

    func setTerminalEnabled(_ enabled: Bool) {
        scopeStore.mutateProfile(for: scopeState.selectedScopeID) { $0.terminalEnabled = enabled }
        terminalEnabled = enabled
    }

    func setTerminalApprovalRequired(_ required: Bool) {
        scopeStore.mutateProfile(for: scopeState.selectedScopeID) { $0.terminalApprovalRequired = required }
        terminalApprovalRequired = required
    }

    func setLoadUserZshStartupFiles(_ enabled: Bool) {
        scopeStore.mutateProfile(for: scopeState.selectedScopeID) { $0.loadUserZshStartupFiles = enabled }
        loadUserZshStartupFiles = enabled
    }

    func setForwardSSHAgentSocket(_ enabled: Bool) {
        scopeStore.mutateProfile(for: scopeState.selectedScopeID) { $0.forwardSSHAgentSocket = enabled }
        forwardSSHAgentSocket = enabled
    }

    func setTerminalSessionDuration(_ duration: SupervisedTerminalSessionDuration) {
        applyTerminalDurationSeconds(duration.rawValue)
    }

    func setCustomTerminalDurationUnit(_ unit: SupervisedDurationUnit) {
        customTerminalDurationUnit = unit
        _ = applyCustomTerminalDurationFromInput()
    }

    @discardableResult
    func applyCustomTerminalDurationFromInput() -> Bool {
        let trimmed = customTerminalDurationValueText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value = Int(trimmed), value >= 0 else {
            customTerminalDurationError = "Enter a whole number ≥ 0 (0 = Per-command)."
            return false
        }
        let seconds = SupervisedDurationUnit.seconds(for: value, unit: customTerminalDurationUnit)
        customTerminalDurationError = nil
        applyTerminalDurationSeconds(seconds, preserveUnit: true)
        return true
    }

    func applyTerminalDurationSeconds(_ rawSeconds: Int, preserveUnit: Bool = false) {
        let clamped = min(max(0, rawSeconds), SupervisedDurationUnit.maximumDurationSeconds)
        scopeStore.mutateProfile(for: scopeState.selectedScopeID) {
            $0.terminalSessionDuration = clamped
            $0.terminalApprovalRequired = (clamped == 0) || $0.terminalApprovalRequired
        }
        terminalSessionDurationSeconds = clamped
        terminalSessionDuration = SupervisedTerminalSessionDuration(rawValue: clamped) ?? .perCommand
        if !preserveUnit {
            let decomposed = SupervisedDurationUnit.decompose(seconds: clamped)
            customTerminalDurationValueText = String(decomposed.value)
            customTerminalDurationUnit = decomposed.unit
        }
    }

    func setTerminalCommandBudget(_ budget: SupervisedTerminalCommandBudget) {
        applyTerminalCommandBudgetCount(budget.rawValue)
    }

    @discardableResult
    func applyCustomTerminalBudgetFromInput() -> Bool {
        let trimmed = customTerminalBudgetText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let count = Int(trimmed), count >= 0 else {
            customTerminalBudgetError = "Enter a whole number ≥ 0 (0 = Unlimited)."
            return false
        }
        customTerminalBudgetError = nil
        applyTerminalCommandBudgetCount(min(count, 100_000))
        return true
    }

    func applyTerminalCommandBudgetCount(_ rawCount: Int) {
        let clamped = max(0, min(rawCount, 100_000))
        scopeStore.mutateProfile(for: scopeState.selectedScopeID) {
            $0.terminalCommandBudget = clamped
        }
        terminalCommandBudgetCount = clamped
        terminalCommandBudget = SupervisedTerminalCommandBudget(rawValue: clamped) ?? .twentyFive
        if Int(customTerminalBudgetText.trimmingCharacters(in: .whitespacesAndNewlines)) != clamped {
            customTerminalBudgetText = String(clamped)
        }
    }

    func addDeniedCommandPattern() {
        let trimmed = newDeniedCommandPatternDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        scopeStore.mutateProfile(for: scopeState.selectedScopeID) { profile in
            if !profile.deniedCommandPatterns.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) {
                profile.deniedCommandPatterns.append(trimmed)
            }
        }
        newDeniedCommandPatternDraft = ""
        reloadScopedFields()
    }

    func removeDeniedCommandPattern(_ pattern: String) {
        scopeStore.mutateProfile(for: scopeState.selectedScopeID) { profile in
            profile.deniedCommandPatterns.removeAll { $0 == pattern }
        }
        reloadScopedFields()
    }

    func updateCustomMiniHUDHotkey(_ recorded: CustomRecordedShortcut) {
        SupervisedGUIPolicyStore.shared.customMiniHUDHotkey = recorded
        effectiveMiniHUDHotkeySymbol = recorded.displaySymbol
        refreshMiniHUDConflictWarning()
    }

    func resetMiniHUDHotkeyToDefault() {
        SupervisedGUIPolicyStore.shared.resetMiniHUDHotkeyToDefault()
        miniHUDHotkeyShortcut = .controlOptionM
        effectiveMiniHUDHotkeySymbol = SupervisedGUIPolicyStore.shared.effectiveMiniHUDHotkeySymbol
        refreshMiniHUDConflictWarning()
    }

    func clearMiniHUDHotkey() {
        SupervisedGUIPolicyStore.shared.clearMiniHUDHotkey()
        miniHUDHotkeyShortcut = .disabled
        effectiveMiniHUDHotkeySymbol = "Off"
        refreshMiniHUDConflictWarning()
    }

    func refreshMiniHUDConflictWarning() {
        effectiveMiniHUDHotkeySymbol = SupervisedGUIPolicyStore.shared.effectiveMiniHUDHotkeySymbol
        let killSwitch = SupervisedGUIPolicyStore.shared.effectiveKillSwitchShortcutForMatching
        if let activeMini = SupervisedGUIPolicyStore.shared.effectiveMiniHUDHotkey,
           let killSwitch,
           activeMini == killSwitch {
            miniHUDConflictWarning = "\(activeMini.displaySymbol) conflicts with Emergency Kill-Switch (\(killSwitch.displaySymbol)). Choose a different hotkey so both stay active."
        } else {
            miniHUDConflictWarning = nil
        }
    }
}

struct TerminalSettingsView: View {
    @StateObject private var securityModel = SecuritySettingsModel()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                ProfileScopeSelectorBar()

                ObsidianGroupCard(title: "Terminal (Active Pair)", tint: ObsidianPalette.cyan) {
                    VStack(alignment: .leading, spacing: 10) {
                        Toggle(
                            "Enable terminal.run for active (Connection, Target) pair",
                            isOn: Binding(
                                get: { securityModel.terminalEnabled },
                                set: { securityModel.setTerminalEnabled($0) }
                            )
                        )
                        .toggleStyle(.obsidian(tint: ObsidianPalette.emerald))

                        Toggle(
                            "Require local approval for non-routine commands",
                            isOn: Binding(
                                get: { securityModel.terminalApprovalRequired },
                                set: { securityModel.setTerminalApprovalRequired($0) }
                            )
                        )
                        .toggleStyle(.obsidian(tint: ObsidianPalette.amber))

                        Toggle(
                            "Load user Zsh environment (.zshenv)",
                            isOn: Binding(
                                get: { securityModel.loadUserZshStartupFiles },
                                set: { securityModel.setLoadUserZshStartupFiles($0) }
                            )
                        )
                        .toggleStyle(.obsidian(tint: ObsidianPalette.cyan))
                        .accessibilityIdentifier("terminalSettings.loadUserZshStartupFiles")

                        Divider().overlay(ObsidianPalette.hairline)

                        Toggle(
                            "Forward macOS SSH agent (SSH_AUTH_SOCK) to approved terminal commands",
                            isOn: Binding(
                                get: { securityModel.forwardSSHAgentSocket },
                                set: { securityModel.setForwardSSHAgentSocket($0) }
                            )
                        )
                        .toggleStyle(.obsidian(tint: ObsidianPalette.amber))
                        .accessibilityIdentifier("terminalSettings.forwardSSHAgentSocket")
                    }
                }

                ObsidianGroupCard(title: "Host-Wide Security & Mini HUD", tint: ObsidianPalette.emerald) {
                    VStack(alignment: .leading, spacing: 10) {
                        Toggle(
                            "Require Touch ID / macOS authentication to approve requests",
                            isOn: $securityModel.requireBiometricApproval
                        )
                        .toggleStyle(.obsidian(tint: ObsidianPalette.emerald))
                        .accessibilityIdentifier("securitySettings.requireBiometricApproval")

                        Toggle("Show macOS notification banners when an approval is pending", isOn: $securityModel.approvalNotificationsEnabled)
                            .toggleStyle(.obsidian(tint: ObsidianPalette.teal))
                        Toggle("Auto-show Mini HUD on AI activity & approvals", isOn: $securityModel.miniHUDAutoShowOnActivity)
                            .toggleStyle(.obsidian(tint: ObsidianPalette.teal))
                        Toggle("Auto-hide Mini HUD when standby / idle", isOn: $securityModel.miniHUDAutoHideWhenIdle)
                            .toggleStyle(.obsidian(tint: ObsidianPalette.teal))

                        Divider().overlay(ObsidianPalette.hairline)

                        Text("Universal Mini HUD Hotkey")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        ObsidianShortcutRecorderButton(
                            title: nil,
                            currentSymbol: securityModel.effectiveMiniHUDHotkeySymbol,
                            defaultSymbol: MiniHUDHotkeyShortcut.controlOptionM.displaySymbol,
                            tint: ObsidianPalette.teal,
                            menuController: .shared,
                            conflictsWith: { SupervisedGUIPolicyStore.shared.effectiveKillSwitchShortcutForMatching },
                            onRecord: { securityModel.updateCustomMiniHUDHotkey($0) },
                            onReset: { securityModel.resetMiniHUDHotkeyToDefault() },
                            onClear: { securityModel.clearMiniHUDHotkey() }
                        )
                    }
                }
            }
            .padding(20)
            .padding(.bottom, 76)
        }
        .frame(maxWidth: 660)
        .background(ObsidianPalette.canvas)
        .preferredColorScheme(ShermanStThemeStore.shared.preferredColorScheme)
        .onAppear {
            securityModel.reloadScopedFields()
        }
    }
}
