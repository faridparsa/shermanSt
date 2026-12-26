import Darwin
import Foundation
import ShermanStCore

/// Non-secret metadata summary of a configured Agent VM preset (excludes disk binaries, UUIDs, and local paths).
struct ExportedVMPresetMetadata: Codable, Equatable, Sendable {
    var osFamily: String
    var osVersionID: String
    var variant: String
    var cpuCount: Int
    var memorySizeGB: Int
    var diskSizeGB: Int
    var displayWidth: Int
    var displayHeight: Int
}

enum SettingsBundleSheetMode: String, Identifiable {
    case export
    case importFile
    case installCLI
    case naturalLanguageSetup

    var id: String { rawValue }
}

/// Collects real, non-secret persisted settings across Sherman St stores, exports `.ssconfig` /
/// `.ssconfig.enc` bundles, computes import diffs, writes atomic `0600` pre-import rollback
/// snapshots, applies validated imports, and restores previous settings on demand.
///
/// Explicitly excluded (never read, exported, or overwritten):
/// - `DataProtectionKeychainCredentialStore` (API keys, tunnel secrets, HTTP bearer tokens, SSH keys)
/// - `LocalApprovalCenterModel.requireBiometricApproval` (device-local biometric gate)
/// - `CanonicalCommitAuthority` runtime approval challenges and ephemeral supervised leases
/// - Per-pair `sensitiveDataGrants`, VM disk binaries, and macOS TCC permissions
@MainActor
final class SettingsBundleCoordinator: ObservableObject {
    static let shared = SettingsBundleCoordinator()

    static let rollbackFileName = "settings-rollback-latest.ssconfig"
    static let localRollbackFileName = "settings-rollback-local-latest.json"
    static let rollbackHistoryDirectoryName = "rollback-history"
    static let maximumRollbackHistoryCount = 10

    /// Local-only `0600` pre-import rollback snapshot that preserves device-local
    /// `sensitiveDataGrants` alongside the portable sanitized `.ssconfig` envelope.
    /// Never exported or shared.
    struct LocalRollbackSnapshot: Codable, Sendable {
        var createdAt: Date
        var appVersion: String
        var sanitizedBundle: SettingsBundleEnvelope
        var fullConnectionRoutings: [ConnectionRoutingConfig]
        var fullProfiles: [ScopedConnectionTargetProfile]
    }

    @Published private(set) var hasRollbackSnapshot: Bool = false
    @Published private(set) var lastExportMessage: String?
    @Published private(set) var lastImportMessage: String?
    @Published private(set) var lastErrorMessage: String?
    @Published private(set) var missingTCCPermissions: [String] = []
    @Published var activeSheet: SettingsBundleSheetMode?

    private let themeStore: ShermanStThemeStore
    private let backdropStore: BackdropStudioStore
    private let layoutStore: WorkspaceLayoutStore
    private weak var desktopStore: ObsidianDesktopStore?
    private let scopeStore: ScopedProfileStore
    private let appAllowlistStore: AppAllowlistStore
    private let guiPolicyStore: SupervisedGUIPolicyStore
    private let rollbackFileURL: URL
    private let vmRootDirectoryProvider: @MainActor () -> URL
    private let tccStatusProvider: @MainActor () -> (accessibility: Bool, screenRecording: Bool)

    static func defaultRollbackFileURL() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/ShermanSt", isDirectory: true)
            .appendingPathComponent(rollbackFileName, isDirectory: false)
    }

    init(
        themeStore: ShermanStThemeStore = .shared,
        backdropStore: BackdropStudioStore = .shared,
        layoutStore: WorkspaceLayoutStore = .shared,
        desktopStore: ObsidianDesktopStore? = nil,
        scopeStore: ScopedProfileStore = .shared,
        appAllowlistStore: AppAllowlistStore = .shared,
        guiPolicyStore: SupervisedGUIPolicyStore = .shared,
        rollbackFileURL: URL? = nil,
        vmRootDirectoryProvider: (@MainActor () -> URL)? = nil,
        tccStatusProvider: (@MainActor () -> (accessibility: Bool, screenRecording: Bool))? = nil
    ) {
        self.themeStore = themeStore
        self.backdropStore = backdropStore
        self.layoutStore = layoutStore
        self.desktopStore = desktopStore
        self.scopeStore = scopeStore
        self.appAllowlistStore = appAllowlistStore
        self.guiPolicyStore = guiPolicyStore
        self.rollbackFileURL = rollbackFileURL ?? Self.defaultRollbackFileURL()
        self.vmRootDirectoryProvider = vmRootDirectoryProvider ?? {
            guiPolicyStore.vmStorageDirectoryURL ?? AgentVMPaths.defaultBaseDirectory
        }
        self.tccStatusProvider = tccStatusProvider ?? {
            (
                accessibility: DarwinScreenAndGUIDriver.hasAccessibilityPermission,
                screenRecording: DarwinScreenAndGUIDriver.hasScreenRecordingPermission
            )
        }
        refreshStatus()
    }

    func attach(desktopStore: ObsidianDesktopStore) {
        self.desktopStore = desktopStore
    }

    private var localRollbackFileURL: URL {
        rollbackFileURL.deletingLastPathComponent()
            .appendingPathComponent(Self.localRollbackFileName, isDirectory: false)
    }

    private var rollbackHistoryDirectoryURL: URL {
        rollbackFileURL.deletingLastPathComponent()
            .appendingPathComponent(Self.rollbackHistoryDirectoryName, isDirectory: true)
    }

    func refreshStatus() {
        hasRollbackSnapshot = FileManager.default.fileExists(atPath: localRollbackFileURL.path)
            || FileManager.default.fileExists(atPath: rollbackFileURL.path)
        refreshMissingTCCPermissions()
    }

    func refreshMissingTCCPermissions() {
        let status = tccStatusProvider()
        var missing: [String] = []
        if !status.accessibility {
            missing.append("Accessibility")
        }
        if !status.screenRecording {
            missing.append("Screen Recording")
        }
        missingTCCPermissions = missing
    }

    static var currentAppVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.4.1"
    }

    func buildPolicyProposalContext(
        scopeStore: ScopedProfileStore = .shared,
        scopeUIState _: ProfileScopeUIState = .shared,
        activeConnectionIDRaw: String? = nil,
        activeTargetIDRaw: String? = nil
    ) -> PolicyProposalContext {
        let allConnections = scopeStore.knownConnections(detectedClients: SupportedAIClient.allCases)
        let targets = scopeStore.availableTargets()
        let snapshots = scopeStore.profiles.values
            .sorted { $0.scopeID.rawValue < $1.scopeID.rawValue }
            .map { PolicyProposalProfileSnapshot(from: $0) }

        // NL-10: Prefer real chatGPTTunnel:<tunnelID> over ghost chatGPTTunnel:default when present.
        let hasRealChatGPTTunnel = snapshots.contains {
            $0.connectionIDRaw.hasPrefix("chatGPTTunnel:") && $0.connectionIDRaw != "chatGPTTunnel:default"
        } || allConnections.contains {
            $0.kind == .chatGPTTunnel && $0.instanceKey != "default"
        }
        let hasExplicitDefaultChatGPTProfile = snapshots.contains {
            $0.connectionIDRaw == "chatGPTTunnel:default"
        }
        let connections = allConnections.filter { conn in
            if conn.kind == .chatGPTTunnel && conn.instanceKey == "default" && hasRealChatGPTTunnel && !hasExplicitDefaultChatGPTProfile {
                return false
            }
            return true
        }

        var connectionDisplayNames: [String: String] = [:]
        for conn in connections {
            if conn.kind == .chatGPTTunnel {
                connectionDisplayNames[conn.rawValue] = "ChatGPT"
            } else {
                connectionDisplayNames[conn.rawValue] = scopeStore.shortDisplayName(for: conn)
            }
        }

        var targetDisplayNames: [String: String] = [:]
        for target in targets {
            targetDisplayNames[target.rawValue] = scopeStore.shortDisplayName(for: target)
        }

        var targetAliases: [String: [String]] = [:]
        if let sshProfiles = AdminCLIRuntimeDeps.shared.sshConnectionManager?.profiles {
            for ssh in sshProfiles {
                let targetRaw = TargetID.remoteSSH(id: ssh.id).rawValue
                var aliases: [String] = []
                if !ssh.alias.isEmpty { aliases.append(ssh.alias) }
                if !ssh.host.isEmpty { aliases.append(ssh.host) }
                if !ssh.user.isEmpty && !ssh.host.isEmpty { aliases.append("\(ssh.user)@\(ssh.host)") }
                if !aliases.isEmpty {
                    targetAliases[targetRaw] = aliases
                }
            }
        }
        if let vms = AdminCLIRuntimeDeps.shared.agentVMManager?.vms {
            for vm in vms {
                let targetRaw = TargetID.agentVM(id: vm.id).rawValue
                targetAliases[targetRaw] = [vm.name, vm.osFamily.rawValue, vm.id].filter { !$0.isEmpty }
            }
        }

        return PolicyProposalContext(
            connectionIDs: connections.map(\.rawValue),
            targetIDs: targets.map(\.rawValue),
            defaultConnectionIDRaw: activeConnectionIDRaw,
            defaultTargetIDRaw: activeTargetIDRaw,
            profileSnapshots: snapshots,
            connectionDisplayNames: connectionDisplayNames,
            targetDisplayNames: targetDisplayNames,
            targetAliases: targetAliases,
            currentAppearancePreferences: collectCurrentPayload().appearancePreferences
        )
    }

    static func isEncryptedBundleData(_ data: Data) -> Bool {
        guard let decoded = try? SettingsBundleCodec.makeDecoder().decode(EncryptedSettingsBundle.self, from: data) else {
            return false
        }
        return decoded.format == EncryptedSettingsBundle.formatIdentifier
    }

    // MARK: - Collect Live Non-Secret State

    func collectCurrentPayload() -> SettingsBundlePayload {
        var appearance: [String: String] = [
            "theme.appearanceMode": themeStore.appearanceMode.rawValue,
            "theme.preset": themeStore.themePreset.rawValue,
            "theme.accentPalette": themeStore.accentPalette.rawValue,
            "theme.surfaceStyle": themeStore.surfaceStyle.rawValue,
            "theme.cornerStyle": themeStore.cornerStyle.rawValue,
            "atmosphere.glyphPreset": backdropStore.config.glyphPreset.rawValue,
            "atmosphere.customGlyphRamp": backdropStore.config.customGlyphRamp,
            "atmosphere.colorPreset": backdropStore.config.colorPreset.rawValue,
            "atmosphere.waveSpeed": String(backdropStore.config.waveSpeed),
            "atmosphere.restingOpacity": String(backdropStore.config.restingOpacity),
            "atmosphere.trailDecaySeconds": String(backdropStore.config.trailDecaySeconds),
            "atmosphere.brushRadius": String(backdropStore.config.brushRadius),
            "atmosphere.shockwaveIntensity": String(backdropStore.config.shockwaveIntensity),
            "atmosphere.shockwaveSpeed": String(backdropStore.config.shockwaveSpeed),
            "atmosphere.cellSpacing": String(backdropStore.config.cellSpacing),
            "atmosphere.telemetryReactive": String(backdropStore.config.telemetryReactive),
            "atmosphere.isPaused": String(backdropStore.config.isPaused),
            "workspace.canvasMode": layoutStore.canvasMode.rawValue,
            "workspace.arrangement": layoutStore.arrangement.rawValue,
            "workspace.splitRatio": String(layoutStore.splitRatio),
            "workspace.isTerminalCollapsed": String(layoutStore.isTerminalCollapsed),
            "workspace.activeProfileID": layoutStore.activeProfileID,
            "approvals.systemNotificationsEnabled": String(guiPolicyStore.approvalNotificationsEnabled),
            "approvals.autoShowMiniHUD": String(guiPolicyStore.autoShowMiniHUDOnApproval),
            "miniHUD.autoHideWhenIdle": String(guiPolicyStore.miniHUDAutoHideWhenIdle),
            "miniHUD.autoShowOnActivity": String(guiPolicyStore.miniHUDAutoShowOnActivity)
        ]

        if let desktopStore {
            if ObsidianDesktopLayoutPreset(rawValue: desktopStore.activePresetID) != nil {
                appearance["desktop.activePresetID"] = desktopStore.activePresetID
            }
            if let opacitiesJSON = encodeCompactJSONString(desktopStore.exportRememberedOpacities()) {
                appearance["desktop.rememberedOpacities"] = opacitiesJSON
            }
        }

        var shortcuts: [String: String] = [
            "gui.killSwitchPreset": guiPolicyStore.killSwitchShortcut.rawValue,
            "gui.killSwitchEnabled": String(guiPolicyStore.isKillSwitchHotkeyEnabled),
            "miniHUD.hotkeyPreset": guiPolicyStore.miniHUDHotkeyShortcut.rawValue
        ]
        if let customKill = guiPolicyStore.customKillSwitchShortcut,
           let encodedKill = encodeCompactJSONString(customKill) {
            shortcuts["gui.killSwitchCustom"] = encodedKill
        }
        if let customHUD = guiPolicyStore.customMiniHUDHotkey,
           let encodedHUD = encodeCompactJSONString(customHUD) {
            shortcuts["miniHUD.hotkeyCustom"] = encodedHUD
        }

        let hw = guiPolicyStore.vmHardwareProfile
        var displayAndVM: [String: String] = [
            "execution.targetMode": guiPolicyStore.executionTargetMode.rawValue,
            "vm.defaultCPUCores": String(hw.cpuCount),
            "vm.defaultMemoryGB": String(hw.memorySizeGB),
            "vm.defaultDiskGB": String(hw.diskSizeGB),
            "vm.defaultDisplayWidth": String(hw.displayWidth),
            "vm.defaultDisplayHeight": String(hw.displayHeight),
            "vm.targetScopedFilesInAgentVM": String(guiPolicyStore.targetScopedFilesInAgentVM),
            "gui.redactNonAllowlistedAppsInScreenshots": String(guiPolicyStore.redactNonAllowlistedAppsInScreenshots),
            "gui.sessionDurationSeconds": String(guiPolicyStore.sessionDurationSeconds),
            "gui.actionBudgetLimit": String(guiPolicyStore.actionBudgetCount),
            "terminal.sessionDurationSeconds": String(guiPolicyStore.terminalSessionDurationSeconds),
            "terminal.commandBudgetLimit": String(guiPolicyStore.terminalCommandBudgetCount)
        ]
        if let vmStorage = guiPolicyStore.vmStorageDirectoryURL?.path {
            displayAndVM["vm.storageDirectoryPath"] = vmStorage
        }
        if let denylistJSON = encodeCompactJSONString(guiPolicyStore.sensitiveBundleIdentifiers()) {
            displayAndVM["gui.sensitiveAppDenylist"] = denylistJSON
        }
        if let allowedAppsJSON = encodeCompactJSONString(appAllowlistStore.allowedBundleIdentifiers()) {
            displayAndVM["apps.allowedBundleIdentifiers"] = allowedAppsJSON
        }
        if let allowedRemoteJSON = encodeCompactJSONString(appAllowlistStore.allowedTargetAppNames()) {
            displayAndVM["apps.allowedRemoteAppIdentifiers"] = allowedRemoteJSON
        }

        let vmPresets = collectVMPresetMetadata()
        if !vmPresets.isEmpty, let presetsJSON = encodeCompactJSONString(vmPresets) {
            displayAndVM["vm.configuredPresets"] = presetsJSON
        }

        let routings = scopeStore.allRoutingConfigs()
        let profiles = scopeStore.profiles.values
            .sorted { $0.scopeID.rawValue < $1.scopeID.rawValue }
            .map { profile -> ScopedConnectionTargetProfile in
                var sanitized = profile
                sanitized.sensitiveDataGrants = []
                return sanitized
            }

        return SettingsBundlePayload(
            appearancePreferences: appearance,
            shortcuts: shortcuts,
            displayAndVMPresets: displayAndVM,
            connectionRoutings: routings,
            profiles: profiles
        )
    }

    private func collectVMPresetMetadata() -> [ExportedVMPresetMetadata] {
        let rootDir = vmRootDirectoryProvider()
        guard FileManager.default.fileExists(atPath: AgentVMRegistryStore.indexURL(at: rootDir).path) else {
            return []
        }
        let index = AgentVMRegistryStore.loadOrMigrateIndex(at: rootDir)
        return index.vms.map { manifest in
            ExportedVMPresetMetadata(
                osFamily: manifest.osFamily.rawValue,
                osVersionID: manifest.osVersionID,
                variant: manifest.variant.rawValue,
                cpuCount: manifest.hardware.cpuCount,
                memorySizeGB: manifest.hardware.memorySizeGB,
                diskSizeGB: manifest.hardware.diskSizeGB,
                displayWidth: manifest.hardware.displayWidth,
                displayHeight: manifest.hardware.displayHeight
            )
        }
    }

    // MARK: - Export, Diff Preview, Apply & Rollback

    func exportEnvelope(
        mode: SettingsBundleMode,
        appVersion: String = SettingsBundleCoordinator.currentAppVersion
    ) throws -> SettingsBundleEnvelope {
        let payload = collectCurrentPayload()
        return try SettingsBundleCodec.buildEnvelope(
            payload: payload,
            mode: mode,
            appVersion: appVersion
        )
    }

    func exportData(
        mode: SettingsBundleMode,
        passphrase: String? = nil,
        appVersion: String = SettingsBundleCoordinator.currentAppVersion
    ) throws -> Data {
        let envelope = try exportEnvelope(mode: mode, appVersion: appVersion)
        if let passphrase, !passphrase.isEmpty {
            return try SettingsBundleCodec.encrypt(envelope: envelope, passphrase: passphrase)
        }
        return try SettingsBundleCodec.encode(envelope: envelope, prettyPrinted: true)
    }

    func writeExport(
        to destinationURL: URL,
        mode: SettingsBundleMode,
        passphrase: String? = nil
    ) throws {
        lastErrorMessage = nil
        let data = try exportData(mode: mode, passphrase: passphrase)
        try writePrivateFile(data, to: destinationURL)
        let formatLabel = (passphrase?.isEmpty == false) ? ".ssconfig.enc" : ".ssconfig"
        lastExportMessage = "Exported \(mode.rawValue) bundle (\(formatLabel)) to \(destinationURL.lastPathComponent)."
    }

    func decodeBundle(data: Data, passphrase: String? = nil) throws -> SettingsBundleEnvelope {
        if Self.isEncryptedBundleData(data) {
            guard let passphrase, !passphrase.isEmpty else {
                throw SettingsBundleError.invalidPassphrase
            }
            return try SettingsBundleCodec.decryptAndVerify(encryptedData: data, passphrase: passphrase)
        }
        return try SettingsBundleCodec.decodeAndVerify(data: data)
    }

    func previewImport(
        envelope: SettingsBundleEnvelope,
        sections: Set<SettingsBundleSection>,
        strategy: SettingsBundleImportStrategy
    ) -> SettingsBundleDiff {
        let current = collectCurrentPayload()
        let sanitizedIncoming = SettingsBundleCodec.sanitize(envelope.payload, mode: .personal)
        return SettingsBundleDiffEngine.diff(
            current: current,
            incoming: sanitizedIncoming,
            sections: sections,
            strategy: strategy,
            pathExists: { path in
                FileManager.default.fileExists(atPath: path)
            }
        )
    }

    func applyImport(
        envelope: SettingsBundleEnvelope,
        sections: Set<SettingsBundleSection>,
        strategy: SettingsBundleImportStrategy,
        appVersion: String = SettingsBundleCoordinator.currentAppVersion
    ) throws {
        lastErrorMessage = nil
        guard !sections.isEmpty else { return }

        let current = collectCurrentPayload()
        let fullRoutingsBefore = Array(scopeStore.routingConfigs.values)
        let fullProfilesBefore = Array(scopeStore.profiles.values)

        let rollbackEnvelope = try SettingsBundleCodec.buildEnvelope(
            payload: current,
            mode: .personal,
            appVersion: appVersion
        )
        let rollbackData = try SettingsBundleCodec.encode(envelope: rollbackEnvelope, prettyPrinted: true)
        try writePrivateFile(rollbackData, to: rollbackFileURL)

        let localSnapshot = LocalRollbackSnapshot(
            createdAt: Date(),
            appVersion: appVersion,
            sanitizedBundle: rollbackEnvelope,
            fullConnectionRoutings: fullRoutingsBefore,
            fullProfiles: fullProfilesBefore
        )
        try saveLocalRollbackSnapshot(localSnapshot)
        hasRollbackSnapshot = true

        let sanitizedIncoming = SettingsBundleCodec.sanitize(envelope.payload, mode: .personal)
        let nextPayload = SettingsBundleDiffEngine.apply(
            current: current,
            incoming: sanitizedIncoming,
            sections: sections,
            strategy: strategy
        )

        do {
            try applyPayloadToStoresTransactional(nextPayload, sections: sections)
        } catch {
            // Transactional rollback: restore full pre-import state including local sensitive grants.
            applyAppearancePreferences(current.appearancePreferences)
            applyShortcuts(current.shortcuts)
            applyDisplayAndVMPresets(current.displayAndVMPresets)
            scopeStore.replaceRoutings(fullRoutingsBefore)
            scopeStore.replaceProfiles(fullProfilesBefore)
            lastErrorMessage = "Import failed and was rolled back: \(error.localizedDescription)"
            throw error
        }
        refreshMissingTCCPermissions()
        lastImportMessage = "Applied \(sections.count) section\(sections.count == 1 ? "" : "s") using \(strategy.rawValue) strategy. Rollback snapshot saved."
    }

    func restorePreviousSettings() throws {
        lastErrorMessage = nil
        do {
            if FileManager.default.fileExists(atPath: localRollbackFileURL.path) {
                let data = try Data(contentsOf: localRollbackFileURL)
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                let localSnapshot = try decoder.decode(LocalRollbackSnapshot.self, from: data)
                let allSections = Set(SettingsBundleSection.allCases)
                let sanitized = SettingsBundleCodec.sanitize(localSnapshot.sanitizedBundle.payload, mode: .personal)
                let restoredPayload = SettingsBundleDiffEngine.apply(
                    current: collectCurrentPayload(),
                    incoming: sanitized,
                    sections: allSections,
                    strategy: .replace
                )
                applyAppearancePreferences(restoredPayload.appearancePreferences)
                applyShortcuts(restoredPayload.shortcuts)
                applyDisplayAndVMPresets(restoredPayload.displayAndVMPresets)
                try scopeStore.replaceRoutingsThrowing(localSnapshot.fullConnectionRoutings)
                try scopeStore.replaceProfilesThrowing(localSnapshot.fullProfiles)
                try? FileManager.default.removeItem(at: localRollbackFileURL)
                try? FileManager.default.removeItem(at: rollbackFileURL)
                hasRollbackSnapshot = false
                refreshMissingTCCPermissions()
                lastImportMessage = "Restored settings (including local sensitive grants) from pre-import rollback snapshot."
                return
            }

            guard FileManager.default.fileExists(atPath: rollbackFileURL.path) else {
                hasRollbackSnapshot = false
                throw SettingsBundleError.decodingFailed("No rollback snapshot exists.")
            }
            let data = try Data(contentsOf: rollbackFileURL)
            let rollbackEnvelope = try SettingsBundleCodec.decodeAndVerify(data: data)
            let sanitized = SettingsBundleCodec.sanitize(rollbackEnvelope.payload, mode: .personal)
            let allSections = Set(SettingsBundleSection.allCases)
            let restoredPayload = SettingsBundleDiffEngine.apply(
                current: collectCurrentPayload(),
                incoming: sanitized,
                sections: allSections,
                strategy: .replace
            )
            try applyPayloadToStoresTransactional(restoredPayload, sections: allSections)
            try? FileManager.default.removeItem(at: rollbackFileURL)
            hasRollbackSnapshot = false
            refreshMissingTCCPermissions()
            lastImportMessage = "Restored settings from pre-import rollback snapshot."
        } catch let bundleError as SettingsBundleError {
            lastErrorMessage = bundleError.description
            throw bundleError
        } catch {
            lastErrorMessage = error.localizedDescription
            throw error
        }
    }

    // MARK: - Store Application

    private func applyPayloadToStoresTransactional(
        _ payload: SettingsBundlePayload,
        sections: Set<SettingsBundleSection>
    ) throws {
        if sections.contains(.appearanceAndAtmosphere) {
            applyAppearancePreferences(payload.appearancePreferences)
        }
        if sections.contains(.shortcuts) {
            applyShortcuts(payload.shortcuts)
        }
        if sections.contains(.displayAndVMPresets) {
            applyDisplayAndVMPresets(payload.displayAndVMPresets)
        }
        if sections.contains(.connectionsAndRouting) {
            try scopeStore.replaceRoutingsThrowing(payload.connectionRoutings)
        }
        if sections.contains(.profiles) {
            try scopeStore.replaceProfilesThrowing(payload.profiles)
        }
    }

    private func saveLocalRollbackSnapshot(_ snapshot: LocalRollbackSnapshot) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(snapshot)
        try writePrivateFile(data, to: localRollbackFileURL)

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withDashSeparatorInDate, .withColonSeparatorInTime]
        let stamp = formatter.string(from: snapshot.createdAt).replacingOccurrences(of: ":", with: "-")
        let versionURL = rollbackHistoryDirectoryURL
            .appendingPathComponent("settings-rollback-\(stamp)-\(UUID().uuidString.lowercased().prefix(6)).json", isDirectory: false)
        try writePrivateFile(data, to: versionURL)
        pruneRollbackHistory()
    }

    private func pruneRollbackHistory() {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: rollbackHistoryDirectoryURL,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        let sorted = items
            .filter { $0.pathExtension.lowercased() == "json" }
            .sorted { lhs, rhs in
                let lDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let rDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return lDate > rDate
            }
        if sorted.count > Self.maximumRollbackHistoryCount {
            for oldURL in sorted.dropFirst(Self.maximumRollbackHistoryCount) {
                try? fm.removeItem(at: oldURL)
            }
        }
    }

    func applyAppearancePreferences(_ dict: [String: String]) {
        if let raw = dict["theme.appearanceMode"], let parsed = AppAppearanceMode(rawValue: raw) {
            themeStore.appearanceMode = parsed
        }
        if let raw = dict["theme.preset"], let parsed = AppThemePreset(rawValue: raw) {
            themeStore.themePreset = parsed
        }
        if let raw = dict["theme.accentPalette"], let parsed = ThemeAccentPalette(rawValue: raw) {
            themeStore.accentPalette = parsed
        }
        if let raw = dict["theme.surfaceStyle"], let parsed = ThemeSurfaceStyle(rawValue: raw) {
            themeStore.surfaceStyle = parsed
        }
        if let raw = dict["theme.cornerStyle"], let parsed = ThemeCornerStyle(rawValue: raw) {
            themeStore.cornerStyle = parsed
        }

        var nextBackdrop = backdropStore.config
        if let raw = dict["atmosphere.glyphPreset"], let parsed = BackdropGlyphPreset(rawValue: raw) {
            nextBackdrop.glyphPreset = parsed
        }
        if let ramp = dict["atmosphere.customGlyphRamp"], !ramp.isEmpty {
            nextBackdrop.customGlyphRamp = ramp
        }
        if let raw = dict["atmosphere.colorPreset"], let parsed = BackdropColorPreset(rawValue: raw) {
            nextBackdrop.colorPreset = parsed
        }
        if let raw = dict["atmosphere.waveSpeed"], let val = Double(raw) {
            nextBackdrop.waveSpeed = val
        }
        if let raw = dict["atmosphere.restingOpacity"], let val = Double(raw) {
            nextBackdrop.restingOpacity = val
        }
        if let raw = dict["atmosphere.trailDecaySeconds"], let val = Double(raw) {
            nextBackdrop.trailDecaySeconds = val
        }
        if let raw = dict["atmosphere.brushRadius"], let val = Double(raw) {
            nextBackdrop.brushRadius = val
        }
        if let raw = dict["atmosphere.shockwaveIntensity"], let val = Double(raw) {
            nextBackdrop.shockwaveIntensity = val
        }
        if let raw = dict["atmosphere.shockwaveSpeed"], let val = Double(raw) {
            nextBackdrop.shockwaveSpeed = val
        }
        if let raw = dict["atmosphere.cellSpacing"], let val = Double(raw) {
            nextBackdrop.cellSpacing = val
        }
        if let val = parseBool(dict["atmosphere.telemetryReactive"]) {
            nextBackdrop.telemetryReactive = val
        }
        if let val = parseBool(dict["atmosphere.isPaused"]) {
            nextBackdrop.isPaused = val
        }
        backdropStore.config = nextBackdrop.clamped()

        if let raw = dict["workspace.canvasMode"] {
            layoutStore.canvasMode = WorkspaceCanvasMode(rawValue: raw) ?? .obsidianDesktop
        }
        if let raw = dict["workspace.arrangement"], let parsed = WorkspaceSplitArrangement(rawValue: raw) {
            layoutStore.arrangement = parsed
        }
        if let raw = dict["workspace.splitRatio"], let val = Double(raw) {
            layoutStore.splitRatio = WorkspaceLayoutStore.clampedSplitRatio(val)
        }
        if let val = parseBool(dict["workspace.isTerminalCollapsed"]) {
            layoutStore.isTerminalCollapsed = val
        }
        if let profileID = dict["workspace.activeProfileID"], !profileID.isEmpty {
            layoutStore.activeProfileID = profileID
        }
        if let presetRaw = dict["desktop.activePresetID"],
           let preset = ObsidianDesktopLayoutPreset(rawValue: presetRaw),
           let desktopStore,
           desktopStore.activePresetID != preset.rawValue {
            desktopStore.applyPreset(preset)
        }
        if let rawOpacities = dict["desktop.rememberedOpacities"],
           let decodedOpacities = decodeJSONString([String: Double].self, from: rawOpacities) {
            desktopStore?.applyRememberedOpacities(decodedOpacities)
        }

        if let val = parseBool(dict["approvals.systemNotificationsEnabled"]) {
            guiPolicyStore.approvalNotificationsEnabled = val
        }
        if let val = parseBool(dict["approvals.autoShowMiniHUD"]) {
            guiPolicyStore.autoShowMiniHUDOnApproval = val
        }
        if let val = parseBool(dict["miniHUD.autoHideWhenIdle"]) {
            guiPolicyStore.miniHUDAutoHideWhenIdle = val
        }
        if let val = parseBool(dict["miniHUD.autoShowOnActivity"]) {
            guiPolicyStore.miniHUDAutoShowOnActivity = val
        }
    }

    private func applyShortcuts(_ dict: [String: String]) {
        if let rawEnabled = dict["gui.killSwitchEnabled"], rawEnabled == "false" {
            guiPolicyStore.clearKillSwitchShortcut()
        } else if let rawCustom = dict["gui.killSwitchCustom"],
           let decoded = decodeJSONString(CustomRecordedShortcut.self, from: rawCustom),
           CustomRecordedShortcut.validate(
               keyCode: decoded.keyCode,
               modifierFlags: decoded.modifierFlags,
               conflictsWith: nil
           ) == nil {
            guiPolicyStore.customKillSwitchShortcut = decoded
        } else if let rawPreset = dict["gui.killSwitchPreset"],
                  let parsed = EmergencyKillSwitchShortcut(rawValue: rawPreset) {
            guiPolicyStore.killSwitchShortcut = parsed
        }

        if let rawCustom = dict["miniHUD.hotkeyCustom"],
           let decoded = decodeJSONString(CustomRecordedShortcut.self, from: rawCustom),
           CustomRecordedShortcut.validate(
               keyCode: decoded.keyCode,
               modifierFlags: decoded.modifierFlags,
               conflictsWith: guiPolicyStore.effectiveKillSwitchShortcutForMatching
           ) == nil {
            guiPolicyStore.customMiniHUDHotkey = decoded
        } else if let rawPreset = dict["miniHUD.hotkeyPreset"],
                  let parsed = MiniHUDHotkeyShortcut(rawValue: rawPreset) {
            guiPolicyStore.miniHUDHotkeyShortcut = parsed
        }
    }

    private func applyDisplayAndVMPresets(_ dict: [String: String]) {
        if let raw = dict["execution.targetMode"], let parsed = ExecutionTargetMode(rawValue: raw) {
            guiPolicyStore.executionTargetMode = parsed
        }

        var hw = guiPolicyStore.vmHardwareProfile
        if let raw = dict["vm.defaultCPUCores"], let val = Int(raw) {
            hw.cpuCount = val
        }
        if let raw = dict["vm.defaultMemoryGB"], let val = Int(raw) {
            hw.memorySizeGB = val
        }
        if let raw = dict["vm.defaultDiskGB"], let val = Int(raw) {
            hw.diskSizeGB = val
        }
        if let raw = dict["vm.defaultDisplayWidth"], let val = Int(raw) {
            hw.displayWidth = val
        }
        if let raw = dict["vm.defaultDisplayHeight"], let val = Int(raw) {
            hw.displayHeight = val
        }
        guiPolicyStore.vmHardwareProfile = hw

        if let vmPath = dict["vm.storageDirectoryPath"], !vmPath.isEmpty {
            guiPolicyStore.vmStorageDirectoryURL = URL(fileURLWithPath: vmPath, isDirectory: true)
        } else if !dict.keys.contains("vm.storageDirectoryPath") {
            // Leave existing path intact unless explicitly replaced with empty/nil when replacing.
        }

        if let val = parseBool(dict["vm.targetScopedFilesInAgentVM"]) {
            guiPolicyStore.targetScopedFilesInAgentVM = val
        }
        if let val = parseBool(dict["gui.redactNonAllowlistedAppsInScreenshots"]) {
            guiPolicyStore.redactNonAllowlistedAppsInScreenshots = val
        }
        if let raw = dict["gui.sessionDurationSeconds"], let intVal = Int(raw), intVal >= 0 {
            guiPolicyStore.sessionDurationSeconds = min(intVal, SupervisedDurationUnit.maximumDurationSeconds)
        }
        if let raw = dict["gui.actionBudgetLimit"], let intVal = Int(raw), intVal >= 0 {
            guiPolicyStore.actionBudgetCount = intVal
        }
        if let raw = dict["terminal.sessionDurationSeconds"], let intVal = Int(raw), intVal >= 0 {
            guiPolicyStore.terminalSessionDurationSeconds = min(intVal, SupervisedDurationUnit.maximumDurationSeconds)
        }
        if let raw = dict["terminal.commandBudgetLimit"], let intVal = Int(raw), intVal >= 0 {
            guiPolicyStore.terminalCommandBudgetCount = intVal
        }

        if let raw = dict["gui.sensitiveAppDenylist"],
           let list = decodeJSONString([String].self, from: raw) {
            guiPolicyStore.replaceSensitiveBundleIdentifiers(list)
        }
        if let raw = dict["apps.allowedBundleIdentifiers"],
           let list = decodeJSONString([String].self, from: raw) {
            appAllowlistStore.replaceAllowedBundleIdentifiers(list)
        }
        if let raw = dict["apps.allowedRemoteAppIdentifiers"],
           let list = decodeJSONString([String].self, from: raw) {
            appAllowlistStore.replaceAllowedTargetAppNames(list)
        }
    }

    // MARK: - Helpers

    private func writePrivateFile(_ data: Data, to url: URL) throws {
        let dir = url.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.createDirectory(
                at: dir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }
        let tempURL = dir.appendingPathComponent(".\(url.lastPathComponent).tmp-\(UUID().uuidString.lowercased())")
        do {
            try data.write(to: tempURL, options: [.atomic])
            _ = chmod(tempURL.path, 0o600)
            if FileManager.default.fileExists(atPath: url.path) {
                _ = try FileManager.default.replaceItemAt(url, withItemAt: tempURL)
            } else {
                try FileManager.default.moveItem(at: tempURL, to: url)
            }
            _ = chmod(url.path, 0o600)
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            throw error
        }
    }

    private func encodeCompactJSONString<T: Encodable>(_ value: T) -> String? {
        guard let data = try? SettingsBundleCodec.makeCanonicalEncoder(prettyPrinted: false).encode(value) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    private func decodeJSONString<T: Decodable>(_ type: T.Type, from raw: String) -> T? {
        guard let data = raw.data(using: .utf8) else { return nil }
        return try? SettingsBundleCodec.makeDecoder().decode(type, from: data)
    }

    private func parseBool(_ raw: String?) -> Bool? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else {
            return nil
        }
        if raw == "true" || raw == "1" { return true }
        if raw == "false" || raw == "0" { return false }
        return nil
    }

    static var bundledCLIHelperURL: URL? {
        let candidate = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/shermanst", isDirectory: false)
        if FileManager.default.isExecutableFile(atPath: candidate.path) {
            return candidate
        }
        if let execDir = Bundle.main.executableURL?.deletingLastPathComponent() {
            for candidateName in ["shermanst", "shermanst-cli"] {
                let sibling = execDir.appendingPathComponent(candidateName, isDirectory: false)
                if FileManager.default.isExecutableFile(atPath: sibling.path) {
                    return sibling
                }
            }
        }
        return nil
    }

    func installCLISymlink(to destinationURL: URL) throws -> String {
        lastErrorMessage = nil
        guard let sourceURL = Self.bundledCLIHelperURL else {
            let msg = "Bundled shermanst binary not found in Sherman St.app/Contents/Helpers/shermanst. Run from the built .app bundle."
            lastErrorMessage = msg
            throw SettingsBundleError.decodingFailed(msg)
        }
        let fm = FileManager.default
        let parentDir = destinationURL.deletingLastPathComponent()
        do {
            try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)
            if let existingAttrs = try? fm.attributesOfItem(atPath: destinationURL.path) {
                let fileType = existingAttrs[.type] as? FileAttributeType
                if fileType == .typeSymbolicLink {
                    try fm.removeItem(at: destinationURL)
                } else {
                    let msg = "An existing non-symlink file already exists at \(destinationURL.path). Remove it first or choose another folder."
                    lastErrorMessage = msg
                    throw SettingsBundleError.encodingFailed(msg)
                }
            }
            try fm.createSymbolicLink(at: destinationURL, withDestinationURL: sourceURL)
            let msg = "Installed shermanst CLI link at \(destinationURL.path) -> \(sourceURL.path)"
            lastExportMessage = msg
            return msg
        } catch let bundleErr as SettingsBundleError {
            throw bundleErr
        } catch {
            let msg = "Failed to install CLI link at \(destinationURL.path): \(error.localizedDescription)"
            lastErrorMessage = msg
            throw error
        }
    }
}
