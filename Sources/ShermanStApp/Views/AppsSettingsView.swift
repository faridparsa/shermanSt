import AppKit
import SwiftUI
import UniformTypeIdentifiers
import ShermanStCore

@MainActor
final class AppsSettingsModel: ObservableObject {
    @Published var allowedBundles: [String] = []
    @Published var allowedRemoteApps: [String] = []
    @Published var newBundleInput: String = ""
    @Published var sensitiveBundles: [String] = []
    @Published var newSensitiveBundleInput: String = ""
    @Published var selectedDuration: SupervisedGUISessionDuration = .tenMinutes
    @Published var selectedKillSwitch: EmergencyKillSwitchShortcut = .controlOptionK
    @Published var effectiveKillSwitchSymbol: String = SupervisedGUIPolicyStore.shared.effectiveKillSwitchShortcut.displaySymbol
    @Published var selectedActionBudget: SupervisedGUIActionBudget = .unlimited
    @Published var redactNonAllowlistedAppsInScreenshots: Bool = false
    @Published var targetScopedFilesInAgentVM: Bool = true
    @Published var vmHardwareProfile: AgentVMHardwareProfile = AgentVMHardwareProfile()
    @Published var statusMessage: String?

    private let allowlistStore: AppAllowlistStore
    private let guiPolicyStore: SupervisedGUIPolicyStore

    init(
        allowlistStore: AppAllowlistStore = .shared,
        guiPolicyStore: SupervisedGUIPolicyStore = .shared
    ) {
        self.allowlistStore = allowlistStore
        self.guiPolicyStore = guiPolicyStore
        reload()
    }

    func reload() {
        allowedBundles = allowlistStore.allowedBundleIdentifiers()
        allowedRemoteApps = allowlistStore.allowedTargetAppNames()
        sensitiveBundles = guiPolicyStore.sensitiveBundleIdentifiers()
        selectedDuration = guiPolicyStore.sessionDuration
        selectedKillSwitch = guiPolicyStore.killSwitchShortcut
        effectiveKillSwitchSymbol = guiPolicyStore.effectiveKillSwitchShortcut.displaySymbol
        selectedActionBudget = guiPolicyStore.actionBudget
        redactNonAllowlistedAppsInScreenshots = guiPolicyStore.redactNonAllowlistedAppsInScreenshots
        targetScopedFilesInAgentVM = guiPolicyStore.targetScopedFilesInAgentVM
        vmHardwareProfile = guiPolicyStore.vmHardwareProfile
    }

    func addAllowedBundleFromInput() {
        let trimmed = newBundleInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard allowlistStore.addTargetAppIdentifier(trimmed) else {
            statusMessage = "Enter a valid bundle identifier (e.g., com.apple.Safari) or remote app name (e.g., firefox)."
            return
        }
        newBundleInput = ""
        statusMessage = "Added '\(trimmed)' to Sherman St allowlist."
        reload()
    }

    func updateRedactNonAllowlistedApps(_ enabled: Bool) {
        guiPolicyStore.redactNonAllowlistedAppsInScreenshots = enabled
        redactNonAllowlistedAppsInScreenshots = enabled
    }

    func updateTargetScopedFilesInAgentVM(_ enabled: Bool) {
        guiPolicyStore.targetScopedFilesInAgentVM = enabled
        targetScopedFilesInAgentVM = enabled
    }

    func removeAllowedRemoteApp(_ name: String) {
        allowlistStore.removeTargetAppIdentifier(name)
        statusMessage = "Removed '\(name)' from remote/target allowlist."
        reload()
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
              allowlistStore.addBundleIdentifier(bundleID) else {
            statusMessage = "Could not read a valid bundle identifier from '\(url.lastPathComponent)'."
            return
        }
        statusMessage = "Added '\(bundleID)' (\(url.deletingPathExtension().lastPathComponent)) to app.open allowlist."
        reload()
    }

    func removeAllowedBundle(_ bundleID: String) {
        allowlistStore.removeBundleIdentifier(bundleID)
        statusMessage = "Removed '\(bundleID)' from app.open allowlist."
        reload()
    }

    func resetAllowedBundles() {
        allowlistStore.resetAllowlistToDefaults()
        statusMessage = "Restored default app.open allowlist (Finder, TextEdit, Preview, Terminal)."
        reload()
    }

    func updateSessionDuration(_ duration: SupervisedGUISessionDuration) {
        guiPolicyStore.sessionDuration = duration
        selectedDuration = duration
    }

    func updateKillSwitchShortcut(_ shortcut: EmergencyKillSwitchShortcut) {
        guiPolicyStore.killSwitchShortcut = shortcut
        selectedKillSwitch = shortcut
        effectiveKillSwitchSymbol = guiPolicyStore.effectiveKillSwitchShortcut.displaySymbol
        statusMessage = "Emergency kill-switch set to \(shortcut.displayName)."
    }

    func updateCustomKillSwitchShortcut(_ recorded: CustomRecordedShortcut) {
        guiPolicyStore.customKillSwitchShortcut = recorded
        effectiveKillSwitchSymbol = recorded.displaySymbol
        statusMessage = "Emergency kill-switch set to \(recorded.displaySymbol)."
    }

    func resetKillSwitchToDefault() {
        guiPolicyStore.resetKillSwitchToDefault()
        selectedKillSwitch = .controlOptionK
        effectiveKillSwitchSymbol = guiPolicyStore.effectiveKillSwitchShortcut.displaySymbol
        statusMessage = "Emergency kill-switch reset to ⌃⌥K."
    }

    func updateActionBudget(_ budget: SupervisedGUIActionBudget) {
        guiPolicyStore.actionBudget = budget
        selectedActionBudget = budget
        statusMessage = "Per-session GUI action cap set to \(budget.displayName)."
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
        guard guiPolicyStore.addSensitiveBundleIdentifier(trimmed) else {
            statusMessage = "Enter a valid reverse-DNS bundle identifier for the sensitive-app denylist."
            return
        }
        newSensitiveBundleInput = ""
        statusMessage = "Added '\(trimmed)' to GUI sensitive-app denylist."
        reload()
    }

    func removeSensitiveBundle(_ bundleID: String) {
        guiPolicyStore.removeSensitiveBundleIdentifier(bundleID)
        statusMessage = "Removed '\(bundleID)' from GUI sensitive-app denylist."
        reload()
    }

    func resetSensitiveBundles() {
        guiPolicyStore.resetSensitiveDenylistToDefaults()
        statusMessage = "Restored default sensitive-app denylist."
        reload()
    }

    func displayName(for bundleID: String) -> String {
        if let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            let appName = appURL.deletingPathExtension().lastPathComponent
            return "\(appName) (\(bundleID))"
        }
        return bundleID
    }
}

struct AllowedAppsSectionView: View {
    @ObservedObject var model: AppsSettingsModel

    var body: some View {
        ObsidianGroupCard(title: "Allowed Applications (app.open)", tint: ObsidianPalette.emerald) {
            Text("Only applications listed here can be launched via MCP `app.open`. Changes persist locally.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if model.allowedBundles.isEmpty {
                Text("No applications are currently allowlisted. `app.open` will reject all launches.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(model.allowedBundles, id: \.self) { bundleID in
                    HStack {
                        Text(model.displayName(for: bundleID))
                            .font(.system(size: 11.5, design: .monospaced))
                        Spacer()
                        Button(role: .destructive) {
                            model.removeAllowedBundle(bundleID)
                        } label: {
                            Image(systemName: "trash")
                                .foregroundStyle(ObsidianPalette.crimson)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.vertical, 2)
                }
            }

            if !model.allowedRemoteApps.isEmpty {
                Divider().overlay(Color.white.opacity(0.08))
                Text("REMOTE / LINUX TARGET APPS")
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(.secondary)
                ForEach(model.allowedRemoteApps, id: \.self) { appName in
                    HStack {
                        Text(appName)
                            .font(.system(size: 11.5, design: .monospaced))
                        Spacer()
                        Button(role: .destructive) {
                            model.removeAllowedRemoteApp(appName)
                        } label: {
                            Image(systemName: "trash")
                                .foregroundStyle(ObsidianPalette.crimson)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.vertical, 2)
                }
            }

            HStack(spacing: 8) {
                TextField("Bundle ID (e.g., com.apple.Safari) or app name", text: $model.newBundleInput)
                    .textFieldStyle(.obsidian(accent: ObsidianPalette.emerald))
                Button("Add") {
                    model.addAllowedBundleFromInput()
                }
                .buttonStyle(.obsidian(tint: ObsidianPalette.emerald, prominent: true, compact: true))
                .disabled(model.newBundleInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("Choose App…") {
                    model.pickApplicationForAllowlist()
                }
                .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, compact: true))
                Button("Reset Defaults") {
                    model.resetAllowedBundles()
                }
                .buttonStyle(.obsidian(tint: .secondary, compact: true))
            }
        }
    }
}

struct AppsSettingsView: View {
    @StateObject private var model = AppsSettingsModel()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                AllowedAppsSectionView(model: model)

                ObsidianGroupCard(title: "Supervised GUI Automation", tint: ObsidianPalette.amber) {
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
                        Text("EMERGENCY KILL-SWITCH")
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

                    Text("Approved GUI sessions live only in memory and automatically expire after this duration, or immediately on Quit, Stop Session, or Emergency Kill-Switch (\(model.effectiveKillSwitchSymbol)).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                SensitiveAppDenylistSectionView(model: model)

                ObsidianGroupCard(title: "Isolated macOS Agent VM", tint: ObsidianPalette.cyan) {
                    Stepper(
                        value: Binding(
                            get: { model.vmHardwareProfile.cpuCount },
                            set: { newVal in
                                var copy = model.vmHardwareProfile
                                copy.cpuCount = newVal
                                model.updateVMHardwareProfile(copy)
                            }
                        ),
                        in: AgentVMHardwareProfile.minimumCPUCores...model.hostMaxCPUCores
                    ) {
                        Text("CPU Cores: \(model.vmHardwareProfile.cpuCount) vCPUs")
                    }

                    Stepper(
                        value: Binding(
                            get: { model.vmHardwareProfile.memorySizeGB },
                            set: { newVal in
                                var copy = model.vmHardwareProfile
                                copy.memorySizeGB = newVal
                                model.updateVMHardwareProfile(copy)
                            }
                        ),
                        in: AgentVMHardwareProfile.minimumMemoryGB...model.hostMaxMemoryGB,
                        step: 1
                    ) {
                        Text("Memory: \(model.vmHardwareProfile.memorySizeGB) GB RAM")
                    }

                    Stepper(
                        value: Binding(
                            get: { model.vmHardwareProfile.diskSizeGB },
                            set: { newVal in
                                var copy = model.vmHardwareProfile
                                copy.diskSizeGB = newVal
                                model.updateVMHardwareProfile(copy)
                            }
                        ),
                        in: AgentVMHardwareProfile.minimumDiskGB...AgentVMHardwareProfile.maximumDiskGB,
                        step: 5
                    ) {
                        Text("Initial Sparse Disk Size: \(model.vmHardwareProfile.diskSizeGB) GB")
                    }

                    Text("Changes apply on next VM creation or reboot (sparse disk size applies when provisioning a new Agent VM). Traffic routes privately over Virtio `AF_VSOCK` port \(AgentVMVsockFrameCodec.defaultPort).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    #if arch(arm64)
                    HStack {
                        Button("Open VM Storage Folder") {
                            let base = AgentVMPaths().baseDirectory
                            try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
                            NSWorkspace.shared.open(base)
                        }
                        .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, compact: true))
                    }
                    #endif
                }

                if let message = model.statusMessage {
                    ObsidianGroupCard(title: "Status", tint: ObsidianPalette.teal) {
                        Text(message)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(20)
        }
        .frame(maxWidth: 660)
        .background(ObsidianPalette.canvas)
        .preferredColorScheme(.dark)
        .onAppear {
            model.reload()
        }
    }
}

/// Reusable Obsidian card for managing the Sensitive-App GUI Denylist inside
/// Access Control (relocation from Settings).
struct SensitiveAppDenylistSectionView: View {
    @ObservedObject var model: AppsSettingsModel

    var body: some View {
        ObsidianGroupCard(title: "Sensitive-App Denylist (Always Prompts Per Action)", tint: ObsidianPalette.crimson) {
            Text("Interactions targeting these bundle IDs, System Settings Privacy & Security, or banking/password dialogs always require explicit per-action approval even during an active GUI session. Sherman St itself and macOS SecurityAgent/TCC dialogs remain hard-blocked.")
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
