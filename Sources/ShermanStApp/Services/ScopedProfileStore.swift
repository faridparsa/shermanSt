import Darwin
import Foundation
import ShermanStCore

/// Observable selection state driving the universal `[ Connection ▾ ] → [ Target ▾ ]`
/// scope pill across Settings and Workspace views.
@MainActor
final class ProfileScopeUIState: ObservableObject {
    static let shared = ProfileScopeUIState()

    nonisolated static let selectedConnectionDefaultsKey = "scopeUI.selectedConnectionID"
    nonisolated static let selectedTargetDefaultsKey = "scopeUI.selectedTargetID"

    @Published var selectedConnectionID: ConnectionID {
        didSet {
            defaults.set(selectedConnectionID.rawValue, forKey: Self.selectedConnectionDefaultsKey)
        }
    }

    @Published var selectedTargetID: TargetID {
        didSet {
            defaults.set(selectedTargetID.rawValue, forKey: Self.selectedTargetDefaultsKey)
        }
    }

    private let defaults: UserDefaults

    init(
        defaults: UserDefaults = .standard,
        initialConnectionID: ConnectionID? = nil,
        initialTargetID: TargetID? = nil
    ) {
        self.defaults = defaults
        let conn: ConnectionID
        if let initialConnectionID {
            conn = initialConnectionID
        } else if let raw = defaults.string(forKey: Self.selectedConnectionDefaultsKey),
                  let parsed = ConnectionID.parse(raw) {
            conn = parsed
        } else {
            conn = .genericDefault
        }

        let target: TargetID
        if let initialTargetID {
            target = initialTargetID
        } else if let raw = defaults.string(forKey: Self.selectedTargetDefaultsKey),
                  let parsed = TargetID.parse(raw) {
            target = parsed
        } else {
            target = .localMac
        }

        self.selectedConnectionID = conn
        self.selectedTargetID = target
    }

    var selectedScopeID: ProfileScopeID {
        ProfileScopeID(connectionID: selectedConnectionID, targetID: selectedTargetID)
    }

    func focus(connectionID: ConnectionID) {
        if selectedConnectionID != connectionID {
            selectedConnectionID = connectionID
        }
    }

    func focus(targetID: TargetID) {
        if selectedTargetID != targetID {
            selectedTargetID = targetID
        }
    }

    func focus(scopeID: ProfileScopeID) {
        focus(connectionID: scopeID.connectionID)
        focus(targetID: scopeID.targetID)
    }
}

/// Legacy v1.1.1 global settings snapshot for one-time v1.2 migration into the
/// initial `(ConnectionID, TargetID)` pair.
struct ScopedProfileLegacySnapshot: Sendable {
    var activeExecutionMode: ExecutionTargetMode
    var activeRemoteSSHProfileID: UUID?
    var activeAgentVMID: UUID?
    var allowedHostApps: [String]
    var allowedRemoteApps: [String]
    var activeProjectSlug: String?
    var terminalSessionDuration: SupervisedTerminalSessionDuration
    var terminalCommandBudget: SupervisedTerminalCommandBudget
    var forwardSSHAgentSocket: Bool
    var loadUserZshStartupFiles: Bool
    var guiSessionDuration: SupervisedGUISessionDuration
    var guiActionBudget: SupervisedGUIActionBudget
    var sensitiveAppIdentifiers: [String]
    var redactNonAllowlistedApps: Bool
    var targetScopedFilesInVM: Bool
    var savedTunnelID: String?
    var mountedVolumeIDs: [String]
    var sensitiveGrants: [PersistedSensitiveGrant]

    static func captureFromDefaults(
        _ defaults: UserDefaults = .standard,
        mountedVolumeIDs: [String] = [],
        sensitiveGrants: [PersistedSensitiveGrant] = []
    ) -> ScopedProfileLegacySnapshot {
        let policy = SupervisedGUIPolicyStore(defaults: defaults)
        let appStore = AppAllowlistStore(defaults: defaults)
        let activeProjectRaw = defaults.string(forKey: "workspace.activeProjectSlug")?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let sshIDRaw = defaults.string(forKey: "ssh.selectedProfileID")
        let vmIDRaw = defaults.string(forKey: "agentVM.selectedVMID")
        let tunnelID = defaults.string(forKey: ControlPlaneConnectionManager.savedTunnelIDKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        return ScopedProfileLegacySnapshot(
            activeExecutionMode: policy.executionTargetMode,
            activeRemoteSSHProfileID: sshIDRaw.flatMap(UUID.init(uuidString:)),
            activeAgentVMID: vmIDRaw.flatMap(UUID.init(uuidString:)),
            allowedHostApps: appStore.allowedBundleIdentifiers(),
            allowedRemoteApps: appStore.allowedTargetAppNames(),
            activeProjectSlug: (activeProjectRaw?.isEmpty == false) ? activeProjectRaw : nil,
            terminalSessionDuration: policy.terminalSessionDuration,
            terminalCommandBudget: policy.terminalCommandBudget,
            forwardSSHAgentSocket: defaults.bool(forKey: TerminalExecutionPolicy.forwardSSHAgentSocketKey),
            loadUserZshStartupFiles: defaults.bool(forKey: TerminalExecutionPolicy.loadUserZshStartupFilesKey),
            guiSessionDuration: policy.sessionDuration,
            guiActionBudget: policy.actionBudget,
            sensitiveAppIdentifiers: policy.sensitiveBundleIdentifiers(),
            redactNonAllowlistedApps: policy.redactNonAllowlistedAppsInScreenshots,
            targetScopedFilesInVM: policy.targetScopedFilesInAgentVM,
            savedTunnelID: (tunnelID?.hasPrefix("tunnel_") == true) ? tunnelID : nil,
            mountedVolumeIDs: mountedVolumeIDs,
            sensitiveGrants: sensitiveGrants
        )
    }

    var resolvedLegacyTargetID: TargetID {
        switch activeExecutionMode {
        case .hostMac:
            return .localMac
        case .virtualDisplay:
            return .virtualDisplay
        case .agentVM:
            if let vmID = activeAgentVMID {
                return .agentVM(id: vmID.uuidString.lowercased())
            }
            return .localMac
        case .remoteSSH:
            if let sshID = activeRemoteSSHProfileID {
                return .remoteSSH(id: sshID.uuidString.lowercased())
            }
            return .localMac
        }
    }
}

private struct ScopedProfileRoutingEnvelope: Codable, Equatable, Sendable {
    var schemaVersion: Int
    var migrationVersion: Int
    var connections: [ConnectionRoutingConfig]
}

private final class ScopedProfileBackingStore: @unchecked Sendable {
    private let lock = NSLock()
    private let baseDirectoryURL: URL
    private let routingFileURL: URL
    private let pairsDirectoryURL: URL

    private var lockedRouting: [ConnectionID: ConnectionRoutingConfig] = [:]
    private var lockedProfiles: [ProfileScopeID: ScopedConnectionTargetProfile] = [:]
    private var migrationVersion: Int = 0

    init(
        baseDirectoryURL: URL,
        migrateLegacyDefaults: Bool,
        legacySnapshot: ScopedProfileLegacySnapshot?
    ) {
        self.baseDirectoryURL = baseDirectoryURL
        self.routingFileURL = baseDirectoryURL.appendingPathComponent("routing.json", isDirectory: false)
        self.pairsDirectoryURL = baseDirectoryURL.appendingPathComponent("pairs", isDirectory: true)

        Self.ensurePrivateDirectory(baseDirectoryURL)
        Self.ensurePrivateDirectory(pairsDirectoryURL)

        loadFromDisk()

        if migrateLegacyDefaults && migrationVersion < ScopedProfileStore.currentMigrationVersion {
            let snapshot = legacySnapshot ?? ScopedProfileLegacySnapshot.captureFromDefaults()
            performOneTimeLegacyMigration(snapshot: snapshot)
        }
    }

    func snapshot() -> ([ConnectionID: ConnectionRoutingConfig], [ProfileScopeID: ScopedConnectionTargetProfile]) {
        lock.lock()
        defer { lock.unlock() }
        return (lockedRouting, lockedProfiles)
    }

    func routingConfig(for connectionID: ConnectionID) -> ConnectionRoutingConfig {
        lock.lock()
        var route = lockedRouting[connectionID] ?? ConnectionRoutingConfig(
            connectionID: connectionID,
            mode: .pinned,
            pinnedTargetID: .localMac,
            allowedTargetIDs: [.localMac],
            activeTargetID: .localMac,
            enabled: true
        )
        lock.unlock()
        route.normalize()
        return route
    }

    func profile(for scopeID: ProfileScopeID) -> ScopedConnectionTargetProfile {
        lock.lock()
        let stored = lockedProfiles[scopeID]
        lock.unlock()
        return stored ?? ScopedConnectionTargetProfile.strictDefault(for: scopeID)
    }

    func hasExplicitProfile(for scopeID: ProfileScopeID) -> Bool {
        lock.lock()
        let exists = lockedProfiles[scopeID] != nil
        lock.unlock()
        return exists
    }

    func selectTarget(
        _ targetID: TargetID,
        for connectionID: ConnectionID
    ) -> Result<TargetID, RemoteTargetErrorCode> {
        lock.lock()
        defer { lock.unlock() }
        var route = lockedRouting[connectionID] ?? ConnectionRoutingConfig(connectionID: connectionID)
        route.normalize()
        let result = route.selectTarget(targetID)
        if case .success = result {
            lockedRouting[connectionID] = route
            persistRoutingLocked()
            let targetScope = ProfileScopeID(connectionID: connectionID, targetID: targetID)
            if lockedProfiles[targetScope] == nil {
                let strict = ScopedConnectionTargetProfile.strictDefault(for: targetScope)
                lockedProfiles[targetScope] = strict
                persistProfileLocked(strict)
            }
        }
        return result
    }

    func allRoutingConfigs() -> [ConnectionRoutingConfig] {
        lock.lock()
        defer { lock.unlock() }
        return lockedRouting.values.map { item in
            var copy = item
            copy.normalize()
            return copy
        }.sorted { $0.connectionID.rawValue < $1.connectionID.rawValue }
    }

    func allKnownConnectionIDs() -> [ConnectionID] {
        lock.lock()
        defer { lock.unlock() }
        var ids = Set(lockedRouting.keys)
        for key in lockedProfiles.keys {
            ids.insert(key.connectionID)
        }
        return ids.sorted { $0.rawValue < $1.rawValue }
    }

    func updateRouting(_ config: ConnectionRoutingConfig) {
        var copy = config
        copy.normalize()
        lock.lock()
        lockedRouting[copy.connectionID] = copy
        persistRoutingLocked()
        lock.unlock()
    }

    func mutateRouting(for connectionID: ConnectionID, _ body: (inout ConnectionRoutingConfig) -> Void) {
        lock.lock()
        var route = lockedRouting[connectionID] ?? ConnectionRoutingConfig(connectionID: connectionID)
        body(&route)
        route.normalize()
        lockedRouting[connectionID] = route
        persistRoutingLocked()
        lock.unlock()
    }

    func ensurePairProfile(
        for scopeID: ProfileScopeID,
        starterPreset: ProfileStarterPreset?,
        defaultProjectSlug: String?
    ) {
        lock.lock()
        if lockedProfiles[scopeID] == nil {
            let profile: ScopedConnectionTargetProfile
            if let starterPreset {
                profile = ScopedConnectionTargetProfile.fromPreset(
                    starterPreset,
                    for: scopeID,
                    defaultProjectSlug: defaultProjectSlug
                )
            } else {
                profile = ScopedConnectionTargetProfile.strictDefault(for: scopeID)
            }
            lockedProfiles[scopeID] = profile
            persistProfileLocked(profile)
        }
        lock.unlock()
    }

    func updateProfile(_ profile: ScopedConnectionTargetProfile) {
        var updated = profile
        updated.updatedAt = Date()
        lock.lock()
        lockedProfiles[updated.scopeID] = updated
        persistProfileLocked(updated)
        lock.unlock()
    }

    func mutateProfile(
        for scopeID: ProfileScopeID,
        _ body: (inout ScopedConnectionTargetProfile) -> Void
    ) {
        lock.lock()
        var current = lockedProfiles[scopeID] ?? ScopedConnectionTargetProfile.strictDefault(for: scopeID)
        body(&current)
        current.updatedAt = Date()
        lockedProfiles[scopeID] = current
        persistProfileLocked(current)
        lock.unlock()
    }

    func cloneProfile(from source: ProfileScopeID, to destination: ProfileScopeID) {
        lock.lock()
        let src = lockedProfiles[source] ?? ScopedConnectionTargetProfile.strictDefault(for: source)
        let cloned = ScopedConnectionTargetProfile.cloned(from: src, to: destination)
        lockedProfiles[destination] = cloned
        persistProfileLocked(cloned)
        lock.unlock()
    }

    func replaceAll(
        routingConfigs: [ConnectionRoutingConfig],
        profiles: [ScopedConnectionTargetProfile]
    ) {
        replaceRoutings(routingConfigs)
        replaceProfiles(profiles)
    }

    func replaceRoutings(_ routingConfigs: [ConnectionRoutingConfig]) {
        try? replaceRoutingsThrowing(routingConfigs)
    }

    func replaceRoutingsThrowing(_ routingConfigs: [ConnectionRoutingConfig]) throws {
        lock.lock()
        defer { lock.unlock() }
        let previousRouting = lockedRouting
        var nextRouting: [ConnectionID: ConnectionRoutingConfig] = [:]
        for var item in routingConfigs {
            item.normalize()
            nextRouting[item.connectionID] = item
        }
        lockedRouting = nextRouting
        do {
            try persistRoutingThrowingLocked()
        } catch {
            lockedRouting = previousRouting
            throw error
        }
    }

    func replaceProfiles(_ profiles: [ScopedConnectionTargetProfile]) {
        try? replaceProfilesThrowing(profiles)
    }

    func replaceProfilesThrowing(_ profiles: [ScopedConnectionTargetProfile]) throws {
        lock.lock()
        defer { lock.unlock() }
        let previousProfiles = lockedProfiles
        var nextProfiles: [ProfileScopeID: ScopedConnectionTargetProfile] = [:]
        for item in profiles {
            nextProfiles[item.scopeID] = item
        }

        // Persist all incoming profiles BEFORE removing obsolete files or swapping memory state.
        var writtenURLs: [URL] = []
        var backupsByURL: [URL: Data] = [:]
        do {
            Self.ensurePrivateDirectory(pairsDirectoryURL)
            for profile in nextProfiles.values {
                let fileURL = pairsDirectoryURL.appendingPathComponent("\(profile.scopeID.storageKey).json", isDirectory: false)
                if FileManager.default.fileExists(atPath: fileURL.path),
                   let existing = try? Data(contentsOf: fileURL) {
                    backupsByURL[fileURL] = existing
                }
                try persistProfileThrowingLocked(profile)
                writtenURLs.append(fileURL)
            }
        } catch {
            // Roll back any profile files written before the failure.
            for url in writtenURLs {
                if let previousData = backupsByURL[url] {
                    try? Self.writeAtomicPrivateFile(previousData, to: url)
                } else {
                    try? FileManager.default.removeItem(at: url)
                }
            }
            lockedProfiles = previousProfiles
            throw error
        }

        lockedProfiles = nextProfiles

        let activeFileNames = Set(nextProfiles.keys.map { "\($0.storageKey).json" })
        if let existingFiles = try? FileManager.default.contentsOfDirectory(
            at: pairsDirectoryURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) {
            for fileURL in existingFiles where fileURL.pathExtension.lowercased() == "json" {
                if !activeFileNames.contains(fileURL.lastPathComponent) {
                    try? FileManager.default.removeItem(at: fileURL)
                }
            }
        }
    }

    private func loadFromDisk() {
        lock.lock()
        defer { lock.unlock() }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        if FileManager.default.fileExists(atPath: routingFileURL.path),
           let data = try? Data(contentsOf: routingFileURL),
           let envelope = try? decoder.decode(ScopedProfileRoutingEnvelope.self, from: data) {
            migrationVersion = envelope.migrationVersion
            var map: [ConnectionID: ConnectionRoutingConfig] = [:]
            for var item in envelope.connections {
                item.normalize()
                map[item.connectionID] = item
            }
            lockedRouting = map
        }

        if let entries = try? FileManager.default.contentsOfDirectory(
            at: pairsDirectoryURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) {
            var loaded: [ProfileScopeID: ScopedConnectionTargetProfile] = [:]
            for url in entries where url.pathExtension.lowercased() == "json" {
                if let data = try? Data(contentsOf: url),
                   let profile = try? decoder.decode(ScopedConnectionTargetProfile.self, from: data) {
                    loaded[profile.scopeID] = profile
                }
            }
            lockedProfiles = loaded
        }
    }

    private func performOneTimeLegacyMigration(snapshot: ScopedProfileLegacySnapshot) {
        lock.lock()
        defer { lock.unlock() }

        let targetID = snapshot.resolvedLegacyTargetID
        var targetConnections: [ConnectionID] = [.genericDefault]
        if let tunnelID = snapshot.savedTunnelID {
            targetConnections.append(.chatGPT(tunnelID: tunnelID))
        }

        for connID in targetConnections {
            let scopeID = ProfileScopeID(connectionID: connID, targetID: targetID)
            if lockedRouting[connID] == nil {
                lockedRouting[connID] = ConnectionRoutingConfig(
                    connectionID: connID,
                    mode: .pinned,
                    pinnedTargetID: targetID,
                    allowedTargetIDs: [targetID],
                    activeTargetID: targetID,
                    enabled: true
                )
            }
            if lockedProfiles[scopeID] == nil {
                var migrated = ScopedConnectionTargetProfile.strictDefault(for: scopeID)
                var rules: [ScopedAppRule] = []
                for bundleID in snapshot.allowedHostApps {
                    rules.append(ScopedAppRule(identifier: bundleID, displayName: bundleID, allowed: true))
                }
                for remoteApp in snapshot.allowedRemoteApps {
                    if !rules.contains(where: { $0.identifier.caseInsensitiveCompare(remoteApp) == .orderedSame }) {
                        rules.append(ScopedAppRule(identifier: remoteApp, displayName: remoteApp, allowed: true))
                    }
                }
                migrated.appRules = rules
                migrated.activeProjectSlug = snapshot.activeProjectSlug
                if let slug = snapshot.activeProjectSlug {
                    migrated.allowedProjectSlugs = [slug]
                }
                migrated.allowedMountedVolumeIDs = snapshot.mountedVolumeIDs
                migrated.readWriteFolders = [NSHomeDirectory()]
                migrated.sensitiveDataGrants = snapshot.sensitiveGrants
                migrated.terminalEnabled = true
                migrated.terminalApprovalRequired = snapshot.terminalSessionDuration == .perCommand
                migrated.terminalSessionDuration = snapshot.terminalSessionDuration.rawValue
                migrated.terminalCommandBudget = snapshot.terminalCommandBudget.rawValue
                migrated.forwardSSHAgentSocket = snapshot.forwardSSHAgentSocket
                migrated.loadUserZshStartupFiles = snapshot.loadUserZshStartupFiles
                migrated.screenCaptureEnabled = true
                migrated.guiInputEnabled = true
                migrated.guiApprovalRequired = snapshot.guiSessionDuration == .perCommand
                migrated.guiSessionDuration = snapshot.guiSessionDuration.rawValue
                migrated.guiActionBudget = snapshot.guiActionBudget.rawValue
                migrated.sensitiveAppIdentifiers = snapshot.sensitiveAppIdentifiers
                migrated.redactNonAllowlistedAppsInScreenshots = snapshot.redactNonAllowlistedApps
                migrated.targetScopedFilesInVM = snapshot.targetScopedFilesInVM
                migrated.bridgePushEnabled = true
                migrated.bridgePullEnabled = true
                migrated.presetOrigin = ProfileStarterPreset.fullSupervisedDesktop.rawValue

                lockedProfiles[scopeID] = migrated
                persistProfileLocked(migrated)
            }
        }

        migrationVersion = ScopedProfileStore.currentMigrationVersion
        persistRoutingLocked()
    }

    private func persistRoutingLocked() {
        try? persistRoutingThrowingLocked()
    }

    private func persistRoutingThrowingLocked() throws {
        Self.ensurePrivateDirectory(baseDirectoryURL)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let envelope = ScopedProfileRoutingEnvelope(
            schemaVersion: ScopedProfileStore.currentSchemaVersion,
            migrationVersion: migrationVersion,
            connections: lockedRouting.values.sorted { $0.connectionID.rawValue < $1.connectionID.rawValue }
        )
        let data = try encoder.encode(envelope)
        try Self.writeAtomicPrivateFile(data, to: routingFileURL)
    }

    private func persistProfileLocked(_ profile: ScopedConnectionTargetProfile) {
        try? persistProfileThrowingLocked(profile)
    }

    private func persistProfileThrowingLocked(_ profile: ScopedConnectionTargetProfile) throws {
        Self.ensurePrivateDirectory(pairsDirectoryURL)
        let fileURL = pairsDirectoryURL.appendingPathComponent("\(profile.scopeID.storageKey).json", isDirectory: false)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(profile)
        try Self.writeAtomicPrivateFile(data, to: fileURL)
    }

    private static func ensurePrivateDirectory(_ url: URL) {
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            try? fm.createDirectory(
                at: url,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }
        _ = chmod(url.path, 0o700)
    }

    private static func writeAtomicPrivateFile(_ data: Data, to url: URL) throws {
        let tempURL = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).tmp-\(UUID().uuidString.lowercased())")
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
}

/// Manages per-`(ConnectionID, TargetID)` isolated permission profiles and
/// per-connection destination routing rules (`~/Library/Application Support/ShermanSt/profiles/`).
///
/// New `(ConnectionID, TargetID)` pairs start locked (`strictDefault`) unless
/// created via an explicit starter preset or clone. Reads are lock-synchronized
/// so the `CanonicalToolDispatcher` actor can resolve active routing and
/// permissions deterministically without blocking the main thread.
@MainActor
final class ScopedProfileStore: ObservableObject {
    static let shared = ScopedProfileStore()

    nonisolated static let currentSchemaVersion = 1
    nonisolated static let currentMigrationVersion = 2
    nonisolated static let didChangeNotification = Notification.Name("ShermanSt.scopedProfileStoreDidChange")

    @Published private(set) var revision: UInt64 = 0
    @Published private(set) var routingConfigs: [ConnectionID: ConnectionRoutingConfig] = [:]
    @Published private(set) var profiles: [ProfileScopeID: ScopedConnectionTargetProfile] = [:]

    private let backing: ScopedProfileBackingStore
    private var sshProfilesProvider: (@MainActor () -> [SSHTargetProfile])?
    private var agentVMsProvider: (@MainActor () -> [AgentVMManifest])?
    private var httpClientsProvider: (@MainActor () -> [NamedHTTPMCPClient])?
    private var tunnelIDProvider: (@MainActor () -> String)?

    func configureDisplayNameProviders(
        sshProfiles: @escaping @MainActor () -> [SSHTargetProfile],
        agentVMs: @escaping @MainActor () -> [AgentVMManifest],
        httpClients: @escaping @MainActor () -> [NamedHTTPMCPClient],
        tunnelID: @escaping @MainActor () -> String
    ) {
        self.sshProfilesProvider = sshProfiles
        self.agentVMsProvider = agentVMs
        self.httpClientsProvider = httpClients
        self.tunnelIDProvider = tunnelID
    }

    static func defaultBaseDirectoryURL() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/ShermanSt/profiles", isDirectory: true)
    }

    init(
        baseDirectoryURL: URL? = nil,
        migrateLegacyDefaults: Bool = true,
        legacySnapshot: ScopedProfileLegacySnapshot? = nil
    ) {
        self.backing = ScopedProfileBackingStore(
            baseDirectoryURL: baseDirectoryURL ?? Self.defaultBaseDirectoryURL(),
            migrateLegacyDefaults: migrateLegacyDefaults,
            legacySnapshot: legacySnapshot
        )
        publishLockedSnapshotOnMain()
    }

    // MARK: - Nonisolated Thread-Safe Reads (Dispatcher & Listeners)

    nonisolated func routingConfig(for connectionID: ConnectionID) -> ConnectionRoutingConfig {
        backing.routingConfig(for: connectionID)
    }

    nonisolated func activeTargetID(for connectionID: ConnectionID) -> TargetID {
        backing.routingConfig(for: connectionID).activeTargetID
    }

    nonisolated func activeScopeID(for connectionID: ConnectionID) -> ProfileScopeID {
        ProfileScopeID(connectionID: connectionID, targetID: activeTargetID(for: connectionID))
    }

    nonisolated func profile(for scopeID: ProfileScopeID) -> ScopedConnectionTargetProfile {
        backing.profile(for: scopeID)
    }

    nonisolated func hasExplicitProfile(for scopeID: ProfileScopeID) -> Bool {
        backing.hasExplicitProfile(for: scopeID)
    }

    nonisolated func selectTarget(
        _ targetID: TargetID,
        for connectionID: ConnectionID
    ) -> Result<TargetID, RemoteTargetErrorCode> {
        let result = backing.selectTarget(targetID, for: connectionID)
        if case .success = result {
            Task { @MainActor [weak self] in
                self?.publishLockedSnapshotOnMain()
            }
        }
        return result
    }

    nonisolated func allRoutingConfigs() -> [ConnectionRoutingConfig] {
        backing.allRoutingConfigs()
    }

    // MARK: - Connection & Target Discovery

    func knownConnections(
        detectedClients: [SupportedAIClient],
        httpClients: [NamedHTTPMCPClient]? = nil,
        tunnelID: String? = nil
    ) -> [ConnectionID] {
        let resolvedHTTP = httpClients ?? httpClientsProvider?() ?? []
        let resolvedTunnel = tunnelID ?? tunnelIDProvider?() ?? ""
        var ordered: [ConnectionID] = []
        var seen = Set<ConnectionID>()

        func appendUnique(_ id: ConnectionID) {
            if seen.insert(id).inserted {
                ordered.append(id)
            }
        }

        appendUnique(.genericDefault)
        appendUnique(.httpDefault)

        let trimmedTunnel = resolvedTunnel.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedTunnel.hasPrefix("tunnel_") {
            appendUnique(.chatGPT(tunnelID: trimmedTunnel))
        }

        for client in detectedClients {
            if let parsed = ConnectionID.parse(client.defaultConnectionIDRawValue) {
                appendUnique(parsed)
            }
        }

        for httpClient in resolvedHTTP {
            appendUnique(httpClient.connectionID)
        }

        for id in backing.allKnownConnectionIDs() {
            appendUnique(id)
        }

        return ordered
    }

    func availableTargets(
        sshProfiles: [SSHTargetProfile]? = nil,
        agentVMs: [AgentVMManifest]? = nil
    ) -> [TargetID] {
        let resolvedSSH = sshProfiles ?? sshProfilesProvider?() ?? []
        let resolvedVMs = agentVMs ?? agentVMsProvider?() ?? []
        var ordered: [TargetID] = [.localMac, .virtualDisplay]
        var seen = Set<TargetID>(ordered)

        for vm in resolvedVMs.sorted(by: { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }) {
            let id = TargetID.agentVM(id: vm.id)
            if seen.insert(id).inserted { ordered.append(id) }
        }
        for ssh in resolvedSSH.sorted(by: { $0.alias.localizedCaseInsensitiveCompare($1.alias) == .orderedAscending }) {
            let id = TargetID.remoteSSH(id: ssh.id)
            if seen.insert(id).inserted { ordered.append(id) }
        }
        return ordered
    }

    func displayName(
        for targetID: TargetID,
        sshProfiles: [SSHTargetProfile]? = nil,
        agentVMs: [AgentVMManifest]? = nil
    ) -> String {
        shortDisplayName(for: targetID, sshProfiles: sshProfiles, agentVMs: agentVMs)
    }

    func fullDisplayName(
        for targetID: TargetID,
        sshProfiles: [SSHTargetProfile]? = nil,
        agentVMs: [AgentVMManifest]? = nil
    ) -> String {
        let resolvedSSH = sshProfiles ?? sshProfilesProvider?() ?? []
        let resolvedVMs = agentVMs ?? agentVMsProvider?() ?? []
        switch targetID.kind {
        case .localMac:
            return "This Mac (Local Host)"
        case .virtualDisplay:
            return "Virtual Display"
        case .agentVM:
            if let vm = resolvedVMs.first(where: { TargetID.agentVM(id: $0.id) == targetID }) {
                return "\(vm.name) (\(vm.osFamily.displayName))"
            }
            return "Agent VM (\(targetID.instanceKey.prefix(8)))"
        case .remoteSSH:
            if let ssh = resolvedSSH.first(where: { TargetID.remoteSSH(id: $0.id) == targetID }) {
                let userHost = "\(ssh.user)@\(ssh.host)"
                let alias = ssh.alias.trimmingCharacters(in: .whitespacesAndNewlines)
                if !alias.isEmpty && alias != userHost {
                    return "\(alias) (\(userHost))"
                }
                return userHost
            }
            return "SSH (\(targetID.instanceKey.prefix(8)))"
        }
    }

    func shortDisplayName(
        for targetID: TargetID,
        sshProfiles: [SSHTargetProfile]? = nil,
        agentVMs: [AgentVMManifest]? = nil
    ) -> String {
        let resolvedSSH = sshProfiles ?? sshProfilesProvider?() ?? []
        let resolvedVMs = agentVMs ?? agentVMsProvider?() ?? []
        switch targetID.kind {
        case .localMac:
            return "This Mac"
        case .virtualDisplay:
            return "Virtual Display"
        case .agentVM:
            if let vm = resolvedVMs.first(where: { TargetID.agentVM(id: $0.id) == targetID }) {
                return ConnectionID.truncateSingleLine(vm.name, maxLength: 18)
            }
            return "VM (\(targetID.instanceKey.prefix(6)))"
        case .remoteSSH:
            if let ssh = resolvedSSH.first(where: { TargetID.remoteSSH(id: $0.id) == targetID }) {
                let rawLabel = ssh.alias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? ssh.host
                    : ssh.alias
                return ConnectionID.truncateSingleLine(rawLabel, maxLength: 18)
            }
            return "SSH (\(targetID.instanceKey.prefix(6)))"
        }
    }

    func shortDisplayName(forTargetRawID raw: String) -> String {
        if let parsed = TargetID.parse(raw) {
            return shortDisplayName(for: parsed)
        }
        return ConnectionID.truncateSingleLine(raw, maxLength: 20)
    }

    func displayName(
        for connectionID: ConnectionID,
        httpClients: [NamedHTTPMCPClient]? = nil
    ) -> String {
        shortDisplayName(for: connectionID, httpClients: httpClients)
    }

    func fullDisplayName(
        for connectionID: ConnectionID,
        httpClients: [NamedHTTPMCPClient]? = nil
    ) -> String {
        let resolvedHTTP = httpClients ?? httpClientsProvider?() ?? []
        if connectionID.kind == .httpMCP,
           let matched = resolvedHTTP.first(where: { $0.connectionID == connectionID }) {
            return "\(matched.label) (\(connectionID.rawValue))"
        }
        return connectionID.displayName
    }

    func shortDisplayName(
        for connectionID: ConnectionID,
        httpClients: [NamedHTTPMCPClient]? = nil
    ) -> String {
        let resolvedHTTP = httpClients ?? httpClientsProvider?() ?? []
        if connectionID.kind == .httpMCP,
           let matched = resolvedHTTP.first(where: { $0.connectionID == connectionID }) {
            return ConnectionID.truncateSingleLine(matched.label, maxLength: 18)
        }
        return connectionID.shortDisplayName
    }

    func shortScopeLabel(
        for scopeID: ProfileScopeID,
        sshProfiles: [SSHTargetProfile]? = nil,
        agentVMs: [AgentVMManifest]? = nil,
        httpClients: [NamedHTTPMCPClient]? = nil
    ) -> String {
        "\(shortDisplayName(for: scopeID.connectionID, httpClients: httpClients)) → \(shortDisplayName(for: scopeID.targetID, sshProfiles: sshProfiles, agentVMs: agentVMs))"
    }

    func fullScopeLabel(
        for scopeID: ProfileScopeID,
        sshProfiles: [SSHTargetProfile]? = nil,
        agentVMs: [AgentVMManifest]? = nil,
        httpClients: [NamedHTTPMCPClient]? = nil
    ) -> String {
        "\(fullDisplayName(for: scopeID.connectionID, httpClients: httpClients)) → \(fullDisplayName(for: scopeID.targetID, sshProfiles: sshProfiles, agentVMs: agentVMs))"
    }

    // MARK: - Routing & Profile Mutations (@MainActor)

    func updateRouting(_ config: ConnectionRoutingConfig) {
        backing.updateRouting(config)
        publishLockedSnapshotOnMain()
    }

    func setRoutingMode(_ mode: ConnectionTargetRoutingMode, for connectionID: ConnectionID) {
        backing.mutateRouting(for: connectionID) { route in
            route.mode = mode
            if mode == .pinned {
                route.pinnedTargetID = route.activeTargetID
            } else if !route.allowedTargetIDs.contains(route.activeTargetID) {
                route.allowedTargetIDs.append(route.activeTargetID)
            }
        }
        publishLockedSnapshotOnMain()
    }

    func setPinnedTarget(_ targetID: TargetID, for connectionID: ConnectionID) {
        backing.mutateRouting(for: connectionID) { route in
            route.mode = .pinned
            route.pinnedTargetID = targetID
            route.activeTargetID = targetID
            if !route.allowedTargetIDs.contains(targetID) {
                route.allowedTargetIDs.append(targetID)
            }
        }
        let scope = ProfileScopeID(connectionID: connectionID, targetID: targetID)
        backing.ensurePairProfile(for: scope, starterPreset: nil, defaultProjectSlug: nil)
        publishLockedSnapshotOnMain()
    }

    func setConnectionEnabled(_ enabled: Bool, for connectionID: ConnectionID) {
        backing.mutateRouting(for: connectionID) { route in
            route.enabled = enabled
        }
        publishLockedSnapshotOnMain()
    }

    func setTargetAllowed(
        _ targetID: TargetID,
        allowed: Bool,
        for connectionID: ConnectionID,
        starterPreset: ProfileStarterPreset? = nil,
        defaultProjectSlug: String? = nil
    ) {
        backing.mutateRouting(for: connectionID) { route in
            if allowed {
                if !route.allowedTargetIDs.contains(targetID) {
                    route.allowedTargetIDs.append(targetID)
                }
                if route.mode == .pinned {
                    route.pinnedTargetID = targetID
                    route.activeTargetID = targetID
                }
            } else {
                route.allowedTargetIDs.removeAll { $0 == targetID }
                if route.allowedTargetIDs.isEmpty {
                    route.allowedTargetIDs = [.localMac]
                }
                if route.pinnedTargetID == targetID {
                    route.pinnedTargetID = route.allowedTargetIDs[0]
                }
                if route.activeTargetID == targetID {
                    route.activeTargetID = route.allowedTargetIDs[0]
                }
            }
        }
        if allowed {
            let scope = ProfileScopeID(connectionID: connectionID, targetID: targetID)
            backing.ensurePairProfile(
                for: scope,
                starterPreset: starterPreset,
                defaultProjectSlug: defaultProjectSlug
            )
        }
        publishLockedSnapshotOnMain()
    }

    func updateProfile(_ profile: ScopedConnectionTargetProfile) {
        backing.updateProfile(profile)
        publishLockedSnapshotOnMain()
    }

    func mutateProfile(
        for scopeID: ProfileScopeID,
        _ body: (inout ScopedConnectionTargetProfile) -> Void
    ) {
        backing.mutateProfile(for: scopeID, body)
        publishLockedSnapshotOnMain()
    }

    func applyPreset(
        _ preset: ProfileStarterPreset,
        to scopeID: ProfileScopeID,
        defaultProjectSlug: String? = nil
    ) {
        let generated = ScopedConnectionTargetProfile.fromPreset(
            preset,
            for: scopeID,
            defaultProjectSlug: defaultProjectSlug
        )
        updateProfile(generated)
    }

    func cloneProfile(from source: ProfileScopeID, to destination: ProfileScopeID) {
        backing.cloneProfile(from: source, to: destination)
        publishLockedSnapshotOnMain()
    }

    func resetToStrict(scopeID: ProfileScopeID) {
        let strict = ScopedConnectionTargetProfile.strictDefault(for: scopeID)
        updateProfile(strict)
    }

    func replaceAll(
        routingConfigs: [ConnectionRoutingConfig],
        profiles: [ScopedConnectionTargetProfile]
    ) {
        backing.replaceAll(routingConfigs: routingConfigs, profiles: profiles)
        publishLockedSnapshotOnMain()
    }

    func replaceRoutings(_ routingConfigs: [ConnectionRoutingConfig]) {
        backing.replaceRoutings(routingConfigs)
        publishLockedSnapshotOnMain()
    }

    func replaceRoutingsThrowing(_ routingConfigs: [ConnectionRoutingConfig]) throws {
        try backing.replaceRoutingsThrowing(routingConfigs)
        publishLockedSnapshotOnMain()
    }

    func replaceProfiles(_ profiles: [ScopedConnectionTargetProfile]) {
        backing.replaceProfiles(profiles)
        publishLockedSnapshotOnMain()
    }

    func replaceProfilesThrowing(_ profiles: [ScopedConnectionTargetProfile]) throws {
        try backing.replaceProfilesThrowing(profiles)
        publishLockedSnapshotOnMain()
    }

    func postureSummary(for scopeID: ProfileScopeID) -> (label: String, isStrict: Bool) {
        let p = profile(for: scopeID)
        let defaultSensitiveCount = Set(SupervisedGUISensitiveAppPolicy.defaultSensitiveBundleIdentifiers).count
        let hasReducedSensitiveApps = !p.sensitiveAppIdentifiers.isEmpty
            && p.sensitiveAppIdentifiers.count < defaultSensitiveCount
        let hasCustomGrants = !p.readWriteFolders.isEmpty
            || !p.readOnlyFolders.isEmpty
            || !p.allowedMountedVolumeIDs.isEmpty
            || !p.allowedProjectSlugs.isEmpty
            || !p.appRules.filter(\.allowed).isEmpty
            || p.allowUnlistedAppLaunch
            || !p.sensitiveDataGrants.isEmpty
            || p.terminalEnabled
            || p.screenCaptureEnabled
            || p.guiInputEnabled
            || p.bridgePushEnabled
            || p.bridgePullEnabled
            || hasReducedSensitiveApps

        if !hasCustomGrants {
            return ("Strict Default", true)
        }
        var parts: [String] = []
        let appCount = p.appRules.filter(\.allowed).count
        if appCount > 0 || p.allowUnlistedAppLaunch {
            parts.append(p.allowUnlistedAppLaunch ? "Apps: Any" : "Apps: \(appCount)")
        }
        if !p.allowedProjectSlugs.isEmpty {
            parts.append("Projects: \(p.allowedProjectSlugs.count)")
        }
        let folderCount = p.readOnlyFolders.count + p.readWriteFolders.count
        if folderCount > 0 {
            parts.append("Folders: \(folderCount)")
        }
        if p.terminalEnabled {
            parts.append(p.terminalApprovalRequired ? "Term: Ask" : "Term: Timed")
        }
        if p.guiInputEnabled {
            parts.append("GUI: On")
        } else if p.screenCaptureEnabled {
            parts.append("Screen")
        }
        return (parts.isEmpty ? "Custom" : parts.joined(separator: " · "), false)
    }

    private func publishLockedSnapshotOnMain() {
        let (nextRouting, nextProfiles) = backing.snapshot()
        routingConfigs = nextRouting
        profiles = nextProfiles
        revision &+= 1
        NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
    }
}
