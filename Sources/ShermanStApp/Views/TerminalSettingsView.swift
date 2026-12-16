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

    @Published var forwardSSHAgentSocket: Bool {
        didSet {
            UserDefaults.standard.set(
                forwardSSHAgentSocket,
                forKey: TerminalExecutionPolicy.forwardSSHAgentSocketKey
            )
        }
    }

    @Published var terminalSessionDuration: SupervisedTerminalSessionDuration {
        didSet {
            SupervisedGUIPolicyStore.shared.terminalSessionDuration = terminalSessionDuration
        }
    }

    @Published var terminalCommandBudget: SupervisedTerminalCommandBudget {
        didSet {
            SupervisedGUIPolicyStore.shared.terminalCommandBudget = terminalCommandBudget
        }
    }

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

    init() {
        self.requireBiometricApproval = UserDefaults.standard.bool(
            forKey: LocalApprovalCenterModel.requireBiometricApprovalKey
        )
        self.forwardSSHAgentSocket = UserDefaults.standard.bool(
            forKey: TerminalExecutionPolicy.forwardSSHAgentSocketKey
        )
        self.terminalSessionDuration = SupervisedGUIPolicyStore.shared.terminalSessionDuration
        self.terminalCommandBudget = SupervisedGUIPolicyStore.shared.terminalCommandBudget
        self.approvalNotificationsEnabled = SupervisedGUIPolicyStore.shared.approvalNotificationsEnabled
        self.autoShowMiniHUDOnApproval = SupervisedGUIPolicyStore.shared.autoShowMiniHUDOnApproval
        self.miniHUDAutoShowOnActivity = SupervisedGUIPolicyStore.shared.miniHUDAutoShowOnActivity
        self.miniHUDAutoHideWhenIdle = SupervisedGUIPolicyStore.shared.miniHUDAutoHideWhenIdle
        self.miniHUDHotkeyShortcut = SupervisedGUIPolicyStore.shared.miniHUDHotkeyShortcut
        self.effectiveMiniHUDHotkeySymbol = SupervisedGUIPolicyStore.shared.effectiveMiniHUDHotkeySymbol
        refreshMiniHUDConflictWarning()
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
        let killSwitch = SupervisedGUIPolicyStore.shared.effectiveKillSwitchShortcut
        if let activeMini = SupervisedGUIPolicyStore.shared.effectiveMiniHUDHotkey,
           activeMini == killSwitch {
            miniHUDConflictWarning = "\(activeMini.displaySymbol) conflicts with Emergency Kill-Switch (\(killSwitch.displaySymbol)). Choose a different hotkey so both stay active."
        } else {
            miniHUDConflictWarning = nil
        }
    }
}

struct TerminalSettingsView: View {
    @AppStorage("terminal.loadUserZshStartupFiles")
    private var loadUserZshStartupFiles = false
    @StateObject private var securityModel = SecuritySettingsModel()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                ObsidianGroupCard(title: "Terminal", tint: ObsidianPalette.cyan) {
                    VStack(alignment: .leading, spacing: 10) {
                        Toggle("Load user Zsh environment (.zshenv)", isOn: $loadUserZshStartupFiles)
                            .toggleStyle(.obsidian(tint: ObsidianPalette.cyan))
                            .accessibilityIdentifier("terminalSettings.loadUserZshStartupFiles")

                        Text(loadUserZshStartupFiles
                             ? "When Terminal execution is connected, Sherman St will run your .zshenv before each command. This is arbitrary user code: it can perform unrelated side effects, change PATH, or define functions that shadow commands. Command classification cannot verify what a shadowing function will do. Non-interactive commands do not load .zprofile, .zshrc, or .zlogin."
                             : "Default: use /bin/zsh -f with an explicitly constructed environment. User .zshenv is skipped.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)

                        Divider().overlay(Color.white.opacity(0.08))

                        Toggle(
                            "Forward macOS SSH agent (SSH_AUTH_SOCK) to approved terminal commands",
                            isOn: $securityModel.forwardSSHAgentSocket
                        )
                        .toggleStyle(.obsidian(tint: ObsidianPalette.amber))
                        .accessibilityIdentifier("terminalSettings.forwardSSHAgentSocket")

                        Text(securityModel.forwardSSHAgentSocket
                             ? "Warning: Commands run via terminal.run will receive SSH_AUTH_SOCK and can use keys unlocked in your macOS ssh-agent for remote git/SSH authentication (private key bytes remain in ssh-agent). Control-plane API keys remain scrubbed."
                             : "Default (off): SSH_AUTH_SOCK is scrubbed from supervised terminal subprocesses.")
                            .font(.callout)
                            .foregroundStyle(securityModel.forwardSSHAgentSocket ? ObsidianPalette.amber : .secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                ObsidianGroupCard(title: "Security", tint: ObsidianPalette.emerald) {
                    VStack(alignment: .leading, spacing: 10) {
                        Toggle(
                            "Require Touch ID / macOS authentication to approve requests",
                            isOn: $securityModel.requireBiometricApproval
                        )
                        .toggleStyle(.obsidian(tint: ObsidianPalette.emerald))
                        .accessibilityIdentifier("securitySettings.requireBiometricApproval")

                        Text(securityModel.requireBiometricApproval
                             ? "Approving sensitive-data disclosures or non-routine terminal commands in Approvals requires Touch ID or your macOS account password via LocalAuthentication."
                             : "Default: local approvals in Sherman St confirm on click without prompting for Touch ID or your macOS account password.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                ObsidianGroupCard(title: "Approval Notifications & Mini HUD", tint: ObsidianPalette.teal) {
                    VStack(alignment: .leading, spacing: 10) {
                        Toggle("Show macOS notification banners when an approval is pending", isOn: $securityModel.approvalNotificationsEnabled)
                            .toggleStyle(.obsidian(tint: ObsidianPalette.teal))
                        Toggle("Auto-show Mini HUD on AI activity & approvals", isOn: $securityModel.miniHUDAutoShowOnActivity)
                            .toggleStyle(.obsidian(tint: ObsidianPalette.teal))
                        Toggle("Auto-hide Mini HUD when standby / idle", isOn: $securityModel.miniHUDAutoHideWhenIdle)
                            .toggleStyle(.obsidian(tint: ObsidianPalette.teal))

                        Divider().overlay(Color.white.opacity(0.08))

                        Text("Universal Mini HUD Hotkey")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        ObsidianShortcutRecorderButton(
                            title: nil,
                            currentSymbol: securityModel.effectiveMiniHUDHotkeySymbol,
                            defaultSymbol: MiniHUDHotkeyShortcut.controlOptionM.displaySymbol,
                            tint: ObsidianPalette.teal,
                            menuController: .shared,
                            conflictsWith: { SupervisedGUIPolicyStore.shared.effectiveKillSwitchShortcut },
                            onRecord: { securityModel.updateCustomMiniHUDHotkey($0) },
                            onReset: { securityModel.resetMiniHUDHotkeyToDefault() },
                            onClear: { securityModel.clearMiniHUDHotkey() }
                        )
                        if let conflict = securityModel.miniHUDConflictWarning {
                            Text(conflict)
                                .font(.callout)
                                .foregroundStyle(ObsidianPalette.amber)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            .padding(20)
        }
        .background(ObsidianPalette.canvas)
        .preferredColorScheme(.dark)
        .onReceive(NotificationCenter.default.publisher(for: SupervisedGUIPolicyStore.killSwitchDidChangeNotification)) { _ in
            securityModel.refreshMiniHUDConflictWarning()
        }
        .frame(width: 520)
    }
}
