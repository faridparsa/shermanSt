import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers
import ShermanStCore

@MainActor
final class AppsSettingsModel: ObservableObject {
    @Published var appRules: [ScopedAppRule] = []
    @Published var allowedBundles: [String] = []
    @Published var allowedRemoteApps: [String] = []
    @Published var allowUnlistedAppLaunch: Bool = false
    @Published var newBundleInput: String = ""
    @Published var sensitiveBundles: [String] = []
    @Published var newSensitiveBundleInput: String = ""
    @Published var selectedDuration: SupervisedGUISessionDuration = .tenMinutes
    @Published var selectedKillSwitch: EmergencyKillSwitchShortcut = .controlOptionK
    @Published var effectiveKillSwitchSymbol: String = SupervisedGUIPolicyStore.shared.effectiveKillSwitchShortcut.displaySymbol
    @Published var selectedActionBudget: SupervisedGUIActionBudget = .unlimited
    @Published var screenCaptureEnabled: Bool = false
    @Published var guiInputEnabled: Bool = false
    @Published var bridgePushEnabled: Bool = false
    @Published var bridgePullEnabled: Bool = false
    @Published var redactNonAllowlistedAppsInScreenshots: Bool = true
    @Published var targetScopedFilesInAgentVM: Bool = true
    @Published var vmHardwareProfile: AgentVMHardwareProfile = AgentVMHardwareProfile()
    @Published var activeScopeID: ProfileScopeID = ProfileScopeUIState.shared.selectedScopeID
    @Published var statusMessage: String?

    private let guiPolicyStore: SupervisedGUIPolicyStore
    private let scopeStore: ScopedProfileStore
    private let scopeState: ProfileScopeUIState
    private var cancellables: Set<AnyCancellable> = []

    init(
        guiPolicyStore: SupervisedGUIPolicyStore = .shared,
        scopeStore: ScopedProfileStore = .shared,
        scopeState: ProfileScopeUIState = .shared
    ) {
        self.guiPolicyStore = guiPolicyStore
        self.scopeStore = scopeStore
        self.scopeState = scopeState

        NotificationCenter.default.publisher(for: ScopedProfileStore.didChangeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.reload()
            }
            .store(in: &cancellables)

        scopeState.$selectedConnectionID
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.reload()
            }
            .store(in: &cancellables)

        scopeState.$selectedTargetID
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.reload()
            }
            .store(in: &cancellables)

        reload()
    }

    func reload() {
        let scopeID = scopeState.selectedScopeID
        activeScopeID = scopeID
        let profile = scopeStore.profile(for: scopeID)

        appRules = profile.appRules.filter(\.allowed)
        allowedBundles = profile.appRules.filter { $0.allowed && AppAllowlistStore.isValidBundleIdentifier($0.identifier) }.map(\.identifier)
        allowedRemoteApps = profile.appRules.filter { $0.allowed && !AppAllowlistStore.isValidBundleIdentifier($0.identifier) }.map(\.identifier)
        allowUnlistedAppLaunch = profile.allowUnlistedAppLaunch
        sensitiveBundles = profile.sensitiveAppIdentifiers
        selectedDuration = SupervisedGUISessionDuration(rawValue: profile.guiSessionDuration) ?? .perCommand
        selectedActionBudget = SupervisedGUIActionBudget(rawValue: profile.guiActionBudget) ?? .fifteen
        screenCaptureEnabled = profile.screenCaptureEnabled
        guiInputEnabled = profile.guiInputEnabled
        bridgePushEnabled = profile.bridgePushEnabled
        bridgePullEnabled = profile.bridgePullEnabled
        redactNonAllowlistedAppsInScreenshots = profile.redactNonAllowlistedAppsInScreenshots
        targetScopedFilesInAgentVM = profile.targetScopedFilesInVM

        // Host-wide controls
        selectedKillSwitch = guiPolicyStore.killSwitchShortcut
        effectiveKillSwitchSymbol = guiPolicyStore.effectiveKillSwitchShortcut.displaySymbol
        vmHardwareProfile = guiPolicyStore.vmHardwareProfile
    }

    func addAllowedBundleFromInput() {
        let trimmed = newBundleInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard AppAllowlistStore.isValidBundleIdentifier(trimmed) || AppAllowlistStore.isValidTargetAppName(trimmed) else {
            statusMessage = "Enter a valid bundle identifier (e.g., com.apple.Safari) or remote app name (e.g., firefox)."
            return
        }
        let scope = scopeState.selectedScopeID
        scopeStore.mutateProfile(for: scope) { profile in
            if let idx = profile.appRules.firstIndex(where: { $0.identifier.caseInsensitiveCompare(trimmed) == .orderedSame }) {
                profile.appRules[idx].allowed = true
            } else {
                profile.appRules.append(ScopedAppRule(identifier: trimmed, displayName: displayLabelOnly(for: trimmed), allowed: true))
            }
        }
        newBundleInput = ""
        statusMessage = "Added '\(trimmed)' to \(scope.targetID.displayName) allowlist."
        reload()
    }

    func setAllowUnlistedAppLaunch(_ enabled: Bool) {
        let scope = scopeState.selectedScopeID
        scopeStore.mutateProfile(for: scope) { profile in
            profile.allowUnlistedAppLaunch = enabled
        }
        allowUnlistedAppLaunch = enabled
    }

    func setWindowPlacement(_ placement: String, for identifier: String) {
        let scope = scopeState.selectedScopeID
        scopeStore.mutateProfile(for: scope) { profile in
            for idx in profile.appRules.indices where profile.appRules[idx].identifier.caseInsensitiveCompare(identifier) == .orderedSame {
                profile.appRules[idx].windowPlacement = placement
                profile.appRules[idx].hideCompletely = (placement == "hidden_mode")
            }
        }
        reload()
    }

    func setScreenCaptureEnabled(_ enabled: Bool) {
        let scope = scopeState.selectedScopeID
        scopeStore.mutateProfile(for: scope) { profile in
            profile.screenCaptureEnabled = enabled
        }
        screenCaptureEnabled = enabled
    }

    func setGUIInputEnabled(_ enabled: Bool) {
        let scope = scopeState.selectedScopeID
        scopeStore.mutateProfile(for: scope) { profile in
            profile.guiInputEnabled = enabled
        }
        guiInputEnabled = enabled
    }

    func setBridgePushEnabled(_ enabled: Bool) {
        let scope = scopeState.selectedScopeID
        scopeStore.mutateProfile(for: scope) { profile in
            profile.bridgePushEnabled = enabled
        }
        bridgePushEnabled = enabled
    }

    func setBridgePullEnabled(_ enabled: Bool) {
        let scope = scopeState.selectedScopeID
        scopeStore.mutateProfile(for: scope) { profile in
            profile.bridgePullEnabled = enabled
        }
        bridgePullEnabled = enabled
    }

    func updateRedactNonAllowlistedApps(_ enabled: Bool) {
        let scope = scopeState.selectedScopeID
        scopeStore.mutateProfile(for: scope) { profile in
            profile.redactNonAllowlistedAppsInScreenshots = enabled
        }
        redactNonAllowlistedAppsInScreenshots = enabled
    }

    func updateTargetScopedFilesInAgentVM(_ enabled: Bool) {
        let scope = scopeState.selectedScopeID
        scopeStore.mutateProfile(for: scope) { profile in
            profile.targetScopedFilesInVM = enabled
        }
        targetScopedFilesInAgentVM = enabled
    }

    func removeAllowedRemoteApp(_ name: String) {
        removeAllowedBundle(name)
    }

    func pickApplicationForAllowlist() {
        let panel = NSOpenPanel()
        panel.title = "Choose Application to Allow for app.open"
        panel.allowedContentTypes = [.applicationBundle]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let bundleID = Bundle(url: url)?.bundleIdentifier,
              AppAllowlistStore.isValidBundleIdentifier(bundleID) else {
            statusMessage = "Could not read a valid bundle identifier from '\(url.lastPathComponent)'."
            return
        }
        let appName = url.deletingPathExtension().lastPathComponent
        let scope = scopeState.selectedScopeID
        scopeStore.mutateProfile(for: scope) { profile in
            if let idx = profile.appRules.firstIndex(where: { $0.identifier.caseInsensitiveCompare(bundleID) == .orderedSame }) {
                let existing = profile.appRules[idx]
                profile.appRules[idx] = ScopedAppRule(
                    identifier: existing.identifier,
                    displayName: appName,
                    allowed: true,
                    windowPlacement: existing.windowPlacement,
                    hideCompletely: existing.hideCompletely
                )
            } else {
                profile.appRules.append(ScopedAppRule(identifier: bundleID, displayName: appName, allowed: true))
            }
        }
        statusMessage = "Added '\(bundleID)' (\(appName)) to pair app.open allowlist."
        reload()
    }

    func removeAllowedBundle(_ bundleID: String) {
        let scope = scopeState.selectedScopeID
        scopeStore.mutateProfile(for: scope) { profile in
            profile.appRules.removeAll { $0.identifier.caseInsensitiveCompare(bundleID) == .orderedSame }
        }
        statusMessage = "Removed '\(bundleID)' from pair app.open allowlist."
        reload()
    }

    func resetAllowedBundles() {
        let scope = scopeState.selectedScopeID
        scopeStore.mutateProfile(for: scope) { profile in
            if scope.targetID.kind == .localMac || scope.targetID.kind == .virtualDisplay {
                profile.appRules = [
                    ScopedAppRule(identifier: "com.apple.finder", displayName: "Finder"),
                    ScopedAppRule(identifier: "com.apple.TextEdit", displayName: "TextEdit"),
                    ScopedAppRule(identifier: "com.apple.Preview", displayName: "Preview"),
                    ScopedAppRule(identifier: "com.apple.Terminal", displayName: "Terminal")
                ]
            } else {
                profile.appRules = []
            }
        }
        statusMessage = "Restored starter app.open allowlist for active pair."
        reload()
    }

    func updateSessionDuration(_ duration: SupervisedGUISessionDuration) {
        let scope = scopeState.selectedScopeID
        scopeStore.mutateProfile(for: scope) { profile in
            profile.guiSessionDuration = duration.rawValue
            profile.guiApprovalRequired = (duration == .perCommand) || profile.guiApprovalRequired
        }
        selectedDuration = duration
    }

    func updateKillSwitchShortcut(_ shortcut: EmergencyKillSwitchShortcut) {
        guiPolicyStore.killSwitchShortcut = shortcut
        selectedKillSwitch = shortcut
        effectiveKillSwitchSymbol = guiPolicyStore.effectiveKillSwitchShortcut.displaySymbol
        statusMessage = "Host-wide emergency kill-switch set to \(shortcut.displayName)."
    }

    func updateCustomKillSwitchShortcut(_ recorded: CustomRecordedShortcut) {
        guiPolicyStore.customKillSwitchShortcut = recorded
        effectiveKillSwitchSymbol = recorded.displaySymbol
        statusMessage = "Host-wide emergency kill-switch set to \(recorded.displaySymbol)."
    }

    func resetKillSwitchToDefault() {
        guiPolicyStore.resetKillSwitchToDefault()
        selectedKillSwitch = .controlOptionK
        effectiveKillSwitchSymbol = guiPolicyStore.effectiveKillSwitchShortcut.displaySymbol
        statusMessage = "Host-wide emergency kill-switch reset to ⌃⌥K."
    }

    func updateActionBudget(_ budget: SupervisedGUIActionBudget) {
        let scope = scopeState.selectedScopeID
        scopeStore.mutateProfile(for: scope) { profile in
            profile.guiActionBudget = budget.rawValue
        }
        selectedActionBudget = budget
        statusMessage = "Pair GUI action cap set to \(budget.displayName)."
    }

    var hostMaxCPUCores: Int {
        min(AgentVMHardwareProfile.maximumCPUCores, max(AgentVMHardwareProfile.minimumCPUCores, ProcessInfo.processInfo.activeProcessorCount))
    }

    var hostMaxMemoryGB: Int {
        min(AgentVMHardwareProfile.maximumMemoryGB, max(AgentVMHardwareProfile.minimumMemoryGB, Int(ProcessInfo.processInfo.physicalMemory / 1_073_741_824)))
    }

    func updateVMHardwareProfile(_ updated: AgentVMHardwareProfile) {
        guiPolicyStore.vmHardwareProfile = updated
        vmHardwareProfile = guiPolicyStore.vmHardwareProfile
    }

    func addSensitiveBundleFromInput() {
        let trimmed = newSensitiveBundleInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard AppAllowlistStore.isValidBundleIdentifier(trimmed) else {
            statusMessage = "Enter a valid reverse-DNS bundle identifier for the sensitive-app denylist."
            return
        }
        let scope = scopeState.selectedScopeID
        scopeStore.mutateProfile(for: scope) { profile in
            if !profile.sensitiveAppIdentifiers.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) {
                profile.sensitiveAppIdentifiers.append(trimmed.lowercased())
            }
        }
        newSensitiveBundleInput = ""
        statusMessage = "Added '\(trimmed)' to pair sensitive-app denylist."
        reload()
    }

    func removeSensitiveBundle(_ bundleID: String) {
        let scope = scopeState.selectedScopeID
        scopeStore.mutateProfile(for: scope) { profile in
            profile.sensitiveAppIdentifiers.removeAll { $0.caseInsensitiveCompare(bundleID) == .orderedSame }
        }
        statusMessage = "Removed '\(bundleID)' from pair sensitive-app denylist."
        reload()
    }

    func resetSensitiveBundles() {
        let scope = scopeState.selectedScopeID
        scopeStore.mutateProfile(for: scope) { profile in
            profile.sensitiveAppIdentifiers = SupervisedGUISensitiveAppPolicy.defaultSensitiveBundleIdentifiers
        }
        statusMessage = "Restored default sensitive-app denylist for active pair."
        reload()
    }

    func displayName(for bundleID: String) -> String {
        if let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            let appName = appURL.deletingPathExtension().lastPathComponent
            return "\(appName) (\(bundleID))"
        }
        return bundleID
    }

    private func displayLabelOnly(for identifier: String) -> String {
        if let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier) {
            return appURL.deletingPathExtension().lastPathComponent
        }
        return identifier
    }

    static func placementDisplayName(_ raw: String) -> String {
        switch raw {
        case "hidden_mode": return "Hidden Mode"
        case "virtual_display": return "Virtual Display"
        default: return "Stay in Place"
        }
    }
}

struct AllowedAppsSectionView: View {
    @ObservedObject var model: AppsSettingsModel

    var body: some View {
        ObsidianGroupCard(title: "Allowed Applications (app.open) · Active Pair", tint: ObsidianPalette.emerald) {
            Text("Scoped strictly to the selected (Connection, Target) pair. Configure per-app window placement or choose whether unlisted apps require manual allowlisting.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Allow Unlisted Apps on This Target")
                        .font(.caption.weight(.semibold))
                    Text("When off (recommended), only explicitly listed applications below can launch via app.open.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                ObsidianToggleSwitch(
                    isOn: Binding(
                        get: { model.allowUnlistedAppLaunch },
                        set: { model.setAllowUnlistedAppLaunch($0) }
                    ),
                    tint: ObsidianPalette.amber
                )
            }
            .padding(8)
            .background(Color.white.opacity(0.025), in: RoundedRectangle(cornerRadius: 8))

            if model.appRules.isEmpty {
                Text("No applications are currently allowlisted for this pair.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(model.appRules) { rule in
                    HStack(spacing: 8) {
                        Text(model.displayName(for: rule.identifier))
                            .font(.system(size: 11, design: .monospaced))
                            .lineLimit(1)
                        Spacer()

                        ObsidianDropdownMenuButton(
                            title: AppsSettingsModel.placementDisplayName(rule.windowPlacement),
                            symbol: "macwindow",
                            tint: ObsidianPalette.cyan,
                            compact: true,
                            menuTitle: "Window Placement",
                            minWidth: 190
                        ) {
                            [
                                .action(
                                    id: "wp.stay.\(rule.identifier)",
                                    title: "Stay in Place",
                                    symbol: "macwindow",
                                    isChecked: rule.windowPlacement == "stay_in_place"
                                ) {
                                    model.setWindowPlacement("stay_in_place", for: rule.identifier)
                                },
                                .action(
                                    id: "wp.hidden.\(rule.identifier)",
                                    title: "Hidden Mode",
                                    symbol: "eye.slash",
                                    isChecked: rule.windowPlacement == "hidden_mode"
                                ) {
                                    model.setWindowPlacement("hidden_mode", for: rule.identifier)
                                },
                                .action(
                                    id: "wp.vdisp.\(rule.identifier)",
                                    title: "Virtual Display",
                                    symbol: "display.2",
                                    isChecked: rule.windowPlacement == "virtual_display"
                                ) {
                                    model.setWindowPlacement("virtual_display", for: rule.identifier)
                                }
                            ]
                        }

                        Button(role: .destructive) {
                            model.removeAllowedBundle(rule.identifier)
                        } label: {
                            Image(systemName: "trash")
                                .foregroundStyle(ObsidianPalette.crimson)
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .focusEffectDisabled()
                    }
                    .padding(.vertical, 3)
                }
            }

            HStack(spacing: 8) {
                TextField("Bundle ID (e.g., com.apple.Safari) or app name", text: $model.newBundleInput)
                    .textFieldStyle(.obsidian(accent: ObsidianPalette.emerald))
                ObsidianActionButton(title: "Add", symbol: "plus", tint: ObsidianPalette.emerald, filled: true, compact: true) {
                    model.addAllowedBundleFromInput()
                }
                .disabled(model.newBundleInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                ObsidianActionButton(title: "Choose App…", symbol: "app.badge", tint: ObsidianPalette.cyan, compact: true) {
                    model.pickApplicationForAllowlist()
                }
                ObsidianActionButton(title: "Reset", tint: .secondary, compact: true) {
                    model.resetAllowedBundles()
                }
            }
        }
    }
}

struct AppsSettingsView: View {
    @StateObject private var model = AppsSettingsModel()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                ProfileScopeSelectorBar()
                AllowedAppsSectionView(model: model)

                ObsidianGroupCard(title: "Supervised GUI Automation (Active Pair)", tint: ObsidianPalette.amber) {
                    HStack(spacing: 14) {
                        HStack(spacing: 8) {
                            Text("Screen Capture")
                                .font(.caption.weight(.semibold))
                            ObsidianToggleSwitch(
                                isOn: Binding(
                                    get: { model.screenCaptureEnabled },
                                    set: { model.setScreenCaptureEnabled($0) }
                                ),
                                tint: ObsidianPalette.cyan
                            )
                        }
                        HStack(spacing: 8) {
                            Text("GUI Input")
                                .font(.caption.weight(.semibold))
                            ObsidianToggleSwitch(
                                isOn: Binding(
                                    get: { model.guiInputEnabled },
                                    set: { model.setGUIInputEnabled($0) }
                                ),
                                tint: ObsidianPalette.amber
                            )
                        }
                        Spacer()
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("SESSION DURATION")
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(.secondary)
                        ObsidianRadioGroup(
                            options: SupervisedGUISessionDuration.allCases,
                            selection: Binding(
                                get: { model.selectedDuration },
                                set: { model.updateSessionDuration($0) }
                            ),
                            label: { $0.displayName },
                            tint: ObsidianPalette.amber
                        )
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("HOST-WIDE EMERGENCY KILL-SWITCH")
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(.secondary)
                        ObsidianShortcutRecorderButton(
                            title: nil,
                            currentSymbol: model.effectiveKillSwitchSymbol,
                            defaultSymbol: EmergencyKillSwitchShortcut.controlOptionK.displaySymbol,
                            tint: ObsidianPalette.crimson,
                            menuController: .shared,
                            conflictsWith: { SupervisedGUIPolicyStore.shared.effectiveMiniHUDHotkey },
                            onRecord: { model.updateCustomKillSwitchShortcut($0) },
                            onReset: { model.resetKillSwitchToDefault() }
                        )
                    }
                }

                SensitiveAppDenylistSectionView(model: model)

                if let message = model.statusMessage {
                    ObsidianGroupCard(title: "Status", tint: ObsidianPalette.teal) {
                        Text(message)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(20)
            .padding(.bottom, 76)
        }
        .frame(maxWidth: 700)
        .background(ObsidianPalette.canvas)
        .preferredColorScheme(.dark)
        .onAppear {
            model.reload()
        }
    }
}

/// Reusable Obsidian card for managing the Sensitive-App GUI Denylist inside
/// Access Control / Settings scoped to the active `(Connection, Target)` pair.
struct SensitiveAppDenylistSectionView: View {
    @ObservedObject var model: AppsSettingsModel

    var body: some View {
        ObsidianGroupCard(title: "Sensitive-App Denylist (Pair-Scoped Always Ask)", tint: ObsidianPalette.crimson) {
            Text("Interactions targeting these bundle IDs, System Settings Privacy & Security, or banking/password dialogs always require explicit per-action approval on this pair. Sherman St itself and macOS SecurityAgent/TCC dialogs remain hard-blocked.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            VStack(spacing: 6) {
                ForEach(model.sensitiveBundles, id: \.self) { bundleID in
                    HStack(spacing: 8) {
                        Image(systemName: "hand.raised.shield.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(ObsidianPalette.crimson)
                        Text(bundleID)
                            .font(.system(size: 11.5, design: .monospaced))
                        Spacer()
                        ObsidianActionButton(title: "Remove", symbol: "trash", tint: ObsidianPalette.crimson, compact: true) {
                            model.removeSensitiveBundle(bundleID)
                        }
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 6)
                    .background(Color.white.opacity(0.03), in: RoundedRectangle(cornerRadius: 7))
                }
            }

            HStack(spacing: 8) {
                TextField("Bundle ID (e.g. com.agilebits.onepassword7)", text: $model.newSensitiveBundleInput)
                    .textFieldStyle(.obsidian(accent: ObsidianPalette.amber))
                ObsidianActionButton(title: "Add App", symbol: "plus", tint: ObsidianPalette.amber, filled: true, compact: true) {
                    model.addSensitiveBundleFromInput()
                }
                .disabled(model.newSensitiveBundleInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                ObsidianActionButton(title: "Reset Defaults", tint: .secondary, compact: true) {
                    model.resetSensitiveBundles()
                }
            }

            if let message = model.statusMessage, !message.isEmpty {
                Text(message)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(ObsidianPalette.teal)
            }
        }
    }
}
