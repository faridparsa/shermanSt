import CommonCrypto
import CryptoKit
import Foundation

// MARK: - Settings Bundle Envelope & Modes

public enum SettingsBundleMode: String, Codable, CaseIterable, Equatable, Sendable {
    case personal
    case preset
}

public enum SettingsBundleSection: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case appearanceAndAtmosphere
    case shortcuts
    case displayAndVMPresets
    case connectionsAndRouting
    case profiles

    public var displayName: String {
        switch self {
        case .appearanceAndAtmosphere: return "Appearance & Atmosphere"
        case .shortcuts: return "Shortcuts"
        case .displayAndVMPresets: return "Display & VM presets"
        case .connectionsAndRouting: return "Connections & target routing"
        case .profiles: return "Per-(Connection × Target) profiles"
        }
    }
}

public enum SettingsBundleImportStrategy: String, Codable, CaseIterable, Equatable, Sendable {
    case merge
    case replace
}

public enum SettingsBundleError: Error, Equatable, Sendable, CustomStringConvertible {
    case unsupportedSchemaVersion(Int)
    case checksumMismatch(expected: String, actual: String)
    case invalidEncryptionEnvelope
    case invalidPassphrase
    case decryptionFailed
    case keyDerivationFailed
    case encodingFailed(String)
    case decodingFailed(String)

    public var description: String {
        switch self {
        case .unsupportedSchemaVersion(let version):
            return "Unsupported .ssconfig schema version: \(version)"
        case .checksumMismatch(let expected, let actual):
            return "Checksum mismatch (expected \(expected), got \(actual))"
        case .invalidEncryptionEnvelope:
            return "Invalid encrypted .ssconfig.enc envelope"
        case .invalidPassphrase:
            return "Passphrase must not be empty"
        case .decryptionFailed:
            return "Decryption failed (wrong passphrase or damaged file)"
        case .keyDerivationFailed:
            return "Key derivation failed"
        case .encodingFailed(let reason):
            return "Failed to encode settings bundle: \(reason)"
        case .decodingFailed(let reason):
            return "Failed to decode settings bundle: \(reason)"
        }
    }
}

// MARK: - Payload & Envelope

public struct SettingsBundlePayload: Codable, Equatable, Sendable {
    public var appearancePreferences: [String: String]
    public var shortcuts: [String: String]
    public var displayAndVMPresets: [String: String]
    public var connectionRoutings: [ConnectionRoutingConfig]
    public var profiles: [ScopedConnectionTargetProfile]

    public init(
        appearancePreferences: [String: String] = [:],
        shortcuts: [String: String] = [:],
        displayAndVMPresets: [String: String] = [:],
        connectionRoutings: [ConnectionRoutingConfig] = [],
        profiles: [ScopedConnectionTargetProfile] = []
    ) {
        self.appearancePreferences = appearancePreferences
        self.shortcuts = shortcuts
        self.displayAndVMPresets = displayAndVMPresets
        self.connectionRoutings = connectionRoutings
        self.profiles = profiles
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        appearancePreferences = try container.decodeIfPresent([String: String].self, forKey: .appearancePreferences) ?? [:]
        shortcuts = try container.decodeIfPresent([String: String].self, forKey: .shortcuts) ?? [:]
        displayAndVMPresets = try container.decodeIfPresent([String: String].self, forKey: .displayAndVMPresets) ?? [:]
        connectionRoutings = try container.decodeIfPresent([ConnectionRoutingConfig].self, forKey: .connectionRoutings) ?? []
        profiles = try container.decodeIfPresent([ScopedConnectionTargetProfile].self, forKey: .profiles) ?? []
    }
}

public struct SettingsBundleEnvelope: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public let schemaVersion: Int
    public let appVersion: String
    public let mode: SettingsBundleMode
    public let createdAt: Date
    public let payloadSha256: String
    public let payload: SettingsBundlePayload

    public init(
        schemaVersion: Int = SettingsBundleEnvelope.currentSchemaVersion,
        appVersion: String,
        mode: SettingsBundleMode,
        createdAt: Date = Date(),
        payloadSha256: String,
        payload: SettingsBundlePayload
    ) {
        self.schemaVersion = schemaVersion
        self.appVersion = appVersion
        self.mode = mode
        self.createdAt = createdAt
        self.payloadSha256 = payloadSha256
        self.payload = payload
    }
}

public struct EncryptedSettingsBundle: Codable, Equatable, Sendable {
    public static let formatIdentifier = "shermanst.ssconfig.enc"
    public static let kdfIdentifier = "PBKDF2-HMAC-SHA256"
    public static let defaultIterations = 210_000

    public let format: String
    public let kdf: String
    public let iterations: Int
    public let saltBase64: String
    public let sealedBoxBase64: String

    public init(
        format: String = EncryptedSettingsBundle.formatIdentifier,
        kdf: String = EncryptedSettingsBundle.kdfIdentifier,
        iterations: Int = EncryptedSettingsBundle.defaultIterations,
        saltBase64: String,
        sealedBoxBase64: String
    ) {
        self.format = format
        self.kdf = kdf
        self.iterations = iterations
        self.saltBase64 = saltBase64
        self.sealedBoxBase64 = sealedBoxBase64
    }
}

// MARK: - Codec, Sanitizer & Encryption

public enum SettingsBundleCodec {
    private static let secretKeyFragments: [String] = [
        "token",
        "secret",
        "password",
        "passwd",
        "apikey",
        "api_key",
        "api-key",
        "privatekey",
        "private_key",
        "private-key",
        "bearer",
        "cookie",
        "credential"
    ]

    public static func makeCanonicalEncoder(prettyPrinted: Bool = false) -> JSONEncoder {
        let encoder = JSONEncoder()
        var formatting: JSONEncoder.OutputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        if prettyPrinted {
            formatting.insert(.prettyPrinted)
        }
        encoder.outputFormatting = formatting
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    public static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    public static func payloadDigest(for payload: SettingsBundlePayload) throws -> String {
        do {
            let data = try makeCanonicalEncoder(prettyPrinted: false).encode(payload)
            return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        } catch {
            throw SettingsBundleError.encodingFailed(error.localizedDescription)
        }
    }

    /// Removes secret keys in all modes, and strips machine-specific paths, UUIDs,
    /// tunnel IDs, SSH hostnames, VM IDs, and sensitive grants in `preset` mode.
    public static func sanitize(
        _ payload: SettingsBundlePayload,
        mode: SettingsBundleMode
    ) -> SettingsBundlePayload {
        var result = SettingsBundlePayload(
            appearancePreferences: stripSecretEntries(payload.appearancePreferences),
            shortcuts: stripSecretEntries(payload.shortcuts),
            displayAndVMPresets: stripSecretEntries(payload.displayAndVMPresets),
            connectionRoutings: payload.connectionRoutings,
            profiles: payload.profiles
        )

        // Never persist sensitive grants inside portable backups or presets.
        result.profiles = result.profiles.map { profile in
            var copy = profile
            copy.sensitiveDataGrants = []
            return copy
        }

        guard mode == .preset else {
            return result
        }

        // Preset mode strips machine-local paths, hostnames, and instance identifiers.
        result.displayAndVMPresets = result.displayAndVMPresets.filter { key, value in
            let loweredKey = key.lowercased()
            if loweredKey.contains("path") || loweredKey.contains("host") || loweredKey.contains("uuid") || loweredKey.contains("username") {
                return false
            }
            return !looksLikeAbsolutePath(value)
        }
        result.appearancePreferences = result.appearancePreferences.filter { _, value in
            !looksLikeAbsolutePath(value)
        }

        result.connectionRoutings = result.connectionRoutings.map { routing in
            let conn = sanitizeConnectionID(routing.connectionID)
            let pinned = sanitizeTargetID(routing.pinnedTargetID)
            let allowed = routing.allowedTargetIDs.map(sanitizeTargetID)
            let active = sanitizeTargetID(routing.activeTargetID)
            return ConnectionRoutingConfig(
                connectionID: conn,
                displayName: conn.displayName,
                mode: routing.mode,
                pinnedTargetID: pinned,
                allowedTargetIDs: allowed,
                activeTargetID: active,
                enabled: routing.enabled
            )
        }

        result.profiles = result.profiles.map { profile in
            let newScope = ProfileScopeID(
                connectionID: sanitizeConnectionID(profile.scopeID.connectionID),
                targetID: sanitizeTargetID(profile.scopeID.targetID)
            )
            return ScopedConnectionTargetProfile(
                scopeID: newScope,
                presetOrigin: "preset",
                updatedAt: profile.updatedAt,
                appRules: profile.appRules,
                allowUnlistedAppLaunch: profile.allowUnlistedAppLaunch,
                activeProjectSlug: nil,
                allowedProjectSlugs: [],
                readOnlyFolders: [],
                readWriteFolders: [],
                allowedMountedVolumeIDs: [],
                sensitiveDataGrants: [],
                deniedPathPatterns: profile.deniedPathPatterns.filter { !looksLikeAbsolutePath($0) },
                deniedCommandPatterns: profile.deniedCommandPatterns,
                sensitiveAppIdentifiers: profile.sensitiveAppIdentifiers,
                terminalEnabled: profile.terminalEnabled,
                terminalApprovalRequired: profile.terminalApprovalRequired,
                terminalSessionDuration: profile.terminalSessionDuration,
                terminalCommandBudget: profile.terminalCommandBudget,
                forwardSSHAgentSocket: false,
                loadUserZshStartupFiles: profile.loadUserZshStartupFiles,
                screenCaptureEnabled: profile.screenCaptureEnabled,
                guiInputEnabled: profile.guiInputEnabled,
                guiApprovalRequired: profile.guiApprovalRequired,
                guiSessionDuration: profile.guiSessionDuration,
                guiActionBudget: profile.guiActionBudget,
                redactNonAllowlistedAppsInScreenshots: profile.redactNonAllowlistedAppsInScreenshots,
                targetScopedFilesInVM: profile.targetScopedFilesInVM,
                bridgePushEnabled: profile.bridgePushEnabled,
                bridgePullEnabled: profile.bridgePullEnabled,
                bridgeMaxTransferBytes: profile.bridgeMaxTransferBytes,
                allowedBrowserDomains: profile.allowedBrowserDomains,
                deniedBrowserDomains: profile.deniedBrowserDomains
            )
        }

        return result
    }

    public static func buildEnvelope(
        payload: SettingsBundlePayload,
        mode: SettingsBundleMode,
        appVersion: String,
        createdAt: Date = Date()
    ) throws -> SettingsBundleEnvelope {
        let sanitized = sanitize(payload, mode: mode)
        let digest = try payloadDigest(for: sanitized)
        return SettingsBundleEnvelope(
            schemaVersion: SettingsBundleEnvelope.currentSchemaVersion,
            appVersion: appVersion,
            mode: mode,
            createdAt: createdAt,
            payloadSha256: digest,
            payload: sanitized
        )
    }

    public static func encode(
        envelope: SettingsBundleEnvelope,
        prettyPrinted: Bool = true
    ) throws -> Data {
        do {
            return try makeCanonicalEncoder(prettyPrinted: prettyPrinted).encode(envelope)
        } catch {
            throw SettingsBundleError.encodingFailed(error.localizedDescription)
        }
    }

    public static func decodeAndVerify(data: Data) throws -> SettingsBundleEnvelope {
        let envelope: SettingsBundleEnvelope
        do {
            envelope = try makeDecoder().decode(SettingsBundleEnvelope.self, from: data)
        } catch {
            throw SettingsBundleError.decodingFailed(error.localizedDescription)
        }

        guard envelope.schemaVersion == SettingsBundleEnvelope.currentSchemaVersion else {
            throw SettingsBundleError.unsupportedSchemaVersion(envelope.schemaVersion)
        }

        let actualDigest = try payloadDigest(for: envelope.payload)
        guard actualDigest == envelope.payloadSha256 else {
            throw SettingsBundleError.checksumMismatch(expected: envelope.payloadSha256, actual: actualDigest)
        }

        return envelope
    }

    // MARK: Passphrase Encryption (.ssconfig.enc)

    public static let maximumEnvelopeBytes: Int = 16 * 1_048_576
    public static let minimumIterations: Int = 10_000
    public static let maximumIterations: Int = 2_000_000

    public static func encrypt(
        envelope: SettingsBundleEnvelope,
        passphrase: String,
        iterations: Int = EncryptedSettingsBundle.defaultIterations
    ) throws -> Data {
        guard !passphrase.isEmpty else {
            throw SettingsBundleError.invalidPassphrase
        }
        guard iterations >= minimumIterations,
              iterations <= maximumIterations,
              UInt32(exactly: iterations) != nil else {
            throw SettingsBundleError.invalidEncryptionEnvelope
        }
        let plaintext = try encode(envelope: envelope, prettyPrinted: false)
        guard plaintext.count <= maximumEnvelopeBytes else {
            throw SettingsBundleError.invalidEncryptionEnvelope
        }
        var salt = Data(count: 16)
        let saltStatus = salt.withUnsafeMutableBytes { buffer -> Int32 in
            guard let base = buffer.baseAddress else { return errSecAllocate }
            return SecRandomCopyBytes(kSecRandomDefault, 16, base)
        }
        guard saltStatus == errSecSuccess else {
            throw SettingsBundleError.keyDerivationFailed
        }

        let key = try deriveKey(passphrase: passphrase, salt: salt, iterations: iterations)
        do {
            let sealedBox = try AES.GCM.seal(plaintext, using: key)
            guard let combined = sealedBox.combined else {
                throw SettingsBundleError.encodingFailed("Missing AES-GCM combined representation")
            }
            let wrapped = EncryptedSettingsBundle(
                iterations: iterations,
                saltBase64: salt.base64EncodedString(),
                sealedBoxBase64: combined.base64EncodedString()
            )
            return try makeCanonicalEncoder(prettyPrinted: true).encode(wrapped)
        } catch let err as SettingsBundleError {
            throw err
        } catch {
            throw SettingsBundleError.encodingFailed(error.localizedDescription)
        }
    }

    public static func decryptAndVerify(
        encryptedData: Data,
        passphrase: String
    ) throws -> SettingsBundleEnvelope {
        guard !passphrase.isEmpty else {
            throw SettingsBundleError.invalidPassphrase
        }
        guard encryptedData.count <= maximumEnvelopeBytes else {
            throw SettingsBundleError.invalidEncryptionEnvelope
        }
        let wrapped: EncryptedSettingsBundle
        do {
            wrapped = try makeDecoder().decode(EncryptedSettingsBundle.self, from: encryptedData)
        } catch {
            throw SettingsBundleError.invalidEncryptionEnvelope
        }
        guard wrapped.format == EncryptedSettingsBundle.formatIdentifier,
              wrapped.kdf == EncryptedSettingsBundle.kdfIdentifier,
              wrapped.iterations >= minimumIterations,
              wrapped.iterations <= maximumIterations,
              UInt32(exactly: wrapped.iterations) != nil,
              let salt = Data(base64Encoded: wrapped.saltBase64),
              salt.count == 16,
              let combined = Data(base64Encoded: wrapped.sealedBoxBase64) else {
            throw SettingsBundleError.invalidEncryptionEnvelope
        }

        let key = try deriveKey(passphrase: passphrase, salt: salt, iterations: wrapped.iterations)
        let plaintext: Data
        do {
            let sealedBox = try AES.GCM.SealedBox(combined: combined)
            plaintext = try AES.GCM.open(sealedBox, using: key)
        } catch {
            throw SettingsBundleError.decryptionFailed
        }

        return try decodeAndVerify(data: plaintext)
    }

    private static func deriveKey(
        passphrase: String,
        salt: Data,
        iterations: Int
    ) throws -> SymmetricKey {
        guard iterations >= minimumIterations,
              iterations <= maximumIterations,
              let checkedIterations = UInt32(exactly: iterations) else {
            throw SettingsBundleError.invalidEncryptionEnvelope
        }
        let passwordData = Data(passphrase.utf8)
        var derivedBytes = Data(count: 32)
        let status = derivedBytes.withUnsafeMutableBytes { derivedBuffer in
            salt.withUnsafeBytes { saltBuffer in
                passwordData.withUnsafeBytes { passBuffer in
                    CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2),
                        passBuffer.bindMemory(to: Int8.self).baseAddress,
                        passwordData.count,
                        saltBuffer.bindMemory(to: UInt8.self).baseAddress,
                        salt.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                        checkedIterations,
                        derivedBuffer.bindMemory(to: UInt8.self).baseAddress,
                        32
                    )
                }
            }
        }
        guard status == kCCSuccess else {
            throw SettingsBundleError.keyDerivationFailed
        }
        return SymmetricKey(data: derivedBytes)
    }

    private static func stripSecretEntries(_ dictionary: [String: String]) -> [String: String] {
        dictionary.filter { key, _ in
            let lowered = key.lowercased()
            return !secretKeyFragments.contains(where: { lowered.contains($0) })
        }
    }

    private static func looksLikeAbsolutePath(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix("/") || trimmed.hasPrefix("~/")
    }

    private static func sanitizeConnectionID(_ id: ConnectionID) -> ConnectionID {
        if id.kind == .chatGPTTunnel {
            return ConnectionID(kind: .chatGPTTunnel, instanceKey: "preset-default")
        }
        return id
    }

    private static func sanitizeTargetID(_ id: TargetID) -> TargetID {
        switch id.kind {
        case .localMac:
            return .localMac
        case .virtualDisplay:
            return .virtualDisplay
        case .agentVM:
            return TargetID(kind: .agentVM, instanceKey: "preset-vm")
        case .remoteSSH:
            return TargetID(kind: .remoteSSH, instanceKey: "preset-host")
        }
    }
}

// MARK: - Diff & Pure Apply Engine

public enum SettingsChangeRisk: String, Codable, CaseIterable, Equatable, Sendable {
    case cosmetic
    case tightening
    case missingPath
    case privilegeExpansion
}

public struct SettingsDiffItem: Equatable, Sendable {
    public let section: SettingsBundleSection
    public let key: String
    public let risk: SettingsChangeRisk
    public let summary: String
    public let fieldDiffs: [String]

    public init(
        section: SettingsBundleSection,
        key: String,
        risk: SettingsChangeRisk,
        summary: String,
        fieldDiffs: [String] = []
    ) {
        self.section = section
        self.key = key
        self.risk = risk
        self.summary = summary
        self.fieldDiffs = fieldDiffs
    }
}

public struct SettingsBundleDiff: Equatable, Sendable {
    public let items: [SettingsDiffItem]

    public init(items: [SettingsDiffItem]) {
        self.items = items
    }

    public var hasPrivilegeExpansions: Bool {
        items.contains { $0.risk == .privilegeExpansion }
    }

    public var hasMissingPaths: Bool {
        items.contains { $0.risk == .missingPath }
    }

    public var isEmpty: Bool {
        items.isEmpty
    }
}

public enum SettingsBundleDiffEngine {
    public static func diff(
        current: SettingsBundlePayload,
        incoming: SettingsBundlePayload,
        sections: Set<SettingsBundleSection>,
        strategy: SettingsBundleImportStrategy,
        pathExists: (String) -> Bool = { _ in true }
    ) -> SettingsBundleDiff {
        var items: [SettingsDiffItem] = []

        if sections.contains(.appearanceAndAtmosphere) {
            items.append(contentsOf: diffDictionary(
                section: .appearanceAndAtmosphere,
                current: current.appearancePreferences,
                incoming: incoming.appearancePreferences,
                strategy: strategy
            ))
        }

        if sections.contains(.shortcuts) {
            items.append(contentsOf: diffDictionary(
                section: .shortcuts,
                current: current.shortcuts,
                incoming: incoming.shortcuts,
                strategy: strategy
            ))
        }

        if sections.contains(.displayAndVMPresets) {
            items.append(contentsOf: diffDictionary(
                section: .displayAndVMPresets,
                current: current.displayAndVMPresets,
                incoming: incoming.displayAndVMPresets,
                strategy: strategy
            ))
        }

        if sections.contains(.connectionsAndRouting) {
            items.append(contentsOf: diffRoutings(
                current: current.connectionRoutings,
                incoming: incoming.connectionRoutings,
                strategy: strategy
            ))
        }

        if sections.contains(.profiles) {
            items.append(contentsOf: diffProfiles(
                current: current.profiles,
                incoming: incoming.profiles,
                strategy: strategy,
                pathExists: pathExists
            ))
        }

        return SettingsBundleDiff(items: items)
    }

    public static func apply(
        current: SettingsBundlePayload,
        incoming: SettingsBundlePayload,
        sections: Set<SettingsBundleSection>,
        strategy: SettingsBundleImportStrategy
    ) -> SettingsBundlePayload {
        var next = current

        if sections.contains(.appearanceAndAtmosphere) {
            next.appearancePreferences = applyDictionary(
                current: current.appearancePreferences,
                incoming: incoming.appearancePreferences,
                strategy: strategy
            )
        }
        if sections.contains(.shortcuts) {
            next.shortcuts = applyDictionary(
                current: current.shortcuts,
                incoming: incoming.shortcuts,
                strategy: strategy
            )
        }
        if sections.contains(.displayAndVMPresets) {
            next.displayAndVMPresets = applyDictionary(
                current: current.displayAndVMPresets,
                incoming: incoming.displayAndVMPresets,
                strategy: strategy
            )
        }
        if sections.contains(.connectionsAndRouting) {
            switch strategy {
            case .replace:
                next.connectionRoutings = incoming.connectionRoutings
            case .merge:
                var byID = Dictionary(uniqueKeysWithValues: current.connectionRoutings.map { ($0.connectionID, $0) })
                for item in incoming.connectionRoutings {
                    byID[item.connectionID] = item
                }
                next.connectionRoutings = byID.values.sorted { $0.connectionID.rawValue < $1.connectionID.rawValue }
            }
        }
        if sections.contains(.profiles) {
            switch strategy {
            case .replace:
                next.profiles = incoming.profiles
            case .merge:
                var byScope = Dictionary(uniqueKeysWithValues: current.profiles.map { ($0.scopeID, $0) })
                for item in incoming.profiles {
                    byScope[item.scopeID] = item
                }
                next.profiles = byScope.values.sorted { $0.scopeID.rawValue < $1.scopeID.rawValue }
            }
        }

        return next
    }

    private static func applyDictionary(
        current: [String: String],
        incoming: [String: String],
        strategy: SettingsBundleImportStrategy
    ) -> [String: String] {
        switch strategy {
        case .replace:
            return incoming
        case .merge:
            var merged = current
            for (k, v) in incoming {
                merged[k] = v
            }
            return merged
        }
    }

    private static func diffDictionary(
        section: SettingsBundleSection,
        current: [String: String],
        incoming: [String: String],
        strategy: SettingsBundleImportStrategy
    ) -> [SettingsDiffItem] {
        var items: [SettingsDiffItem] = []
        let keys = Set(incoming.keys).union(strategy == .replace ? Set(current.keys) : [])
        for key in keys.sorted() {
            let oldVal = current[key]
            let newVal = incoming[key]
            guard oldVal != newVal else { continue }
            if let newVal, oldVal == nil {
                items.append(SettingsDiffItem(
                    section: section,
                    key: key,
                    risk: .cosmetic,
                    summary: "Add \(key) = \(newVal)",
                    fieldDiffs: ["\(key): <unset> → \(newVal)"]
                ))
            } else if newVal == nil {
                items.append(SettingsDiffItem(
                    section: section,
                    key: key,
                    risk: .cosmetic,
                    summary: "Remove \(key)",
                    fieldDiffs: ["\(key): \(oldVal ?? "<unset>") → <removed>"]
                ))
            } else {
                items.append(SettingsDiffItem(
                    section: section,
                    key: key,
                    risk: .cosmetic,
                    summary: "Update \(key)",
                    fieldDiffs: ["\(key): \(oldVal ?? "<unset>") → \(newVal ?? "<unset>")"]
                ))
            }
        }
        return items
    }

    private static func diffRoutings(
        current: [ConnectionRoutingConfig],
        incoming: [ConnectionRoutingConfig],
        strategy: SettingsBundleImportStrategy
    ) -> [SettingsDiffItem] {
        var items: [SettingsDiffItem] = []
        let currentMap = Dictionary(uniqueKeysWithValues: current.map { ($0.connectionID, $0) })
        let incomingMap = Dictionary(uniqueKeysWithValues: incoming.map { ($0.connectionID, $0) })
        let allIDs = Set(incomingMap.keys).union(strategy == .replace ? Set(currentMap.keys) : [])

        for id in allIDs.sorted(by: { $0.rawValue < $1.rawValue }) {
            let old = currentMap[id]
            let new = incomingMap[id]
            guard old != new else { continue }

            guard let new else {
                items.append(SettingsDiffItem(section: .connectionsAndRouting, key: id.rawValue, risk: .cosmetic, summary: "Remove connection routing"))
                continue
            }
            guard let old else {
                let risk: SettingsChangeRisk = new.enabled ? .privilegeExpansion : .cosmetic
                items.append(SettingsDiffItem(section: .connectionsAndRouting, key: id.rawValue, risk: risk, summary: new.enabled ? "Add enabled connection" : "Add disabled connection"))
                continue
            }

            let widened = (!old.enabled && new.enabled)
                || (old.mode == .pinned && new.mode == .multiTarget)
                || !Set(new.allowedTargetIDs).isSubset(of: Set(old.allowedTargetIDs))
            items.append(SettingsDiffItem(
                section: .connectionsAndRouting,
                key: id.rawValue,
                risk: widened ? .privilegeExpansion : .cosmetic,
                summary: widened ? "Expand connection target routing" : "Update connection routing"
            ))
        }
        return items
    }

    private static func diffProfiles(
        current: [ScopedConnectionTargetProfile],
        incoming: [ScopedConnectionTargetProfile],
        strategy: SettingsBundleImportStrategy,
        pathExists: (String) -> Bool
    ) -> [SettingsDiffItem] {
        var items: [SettingsDiffItem] = []
        let currentMap = Dictionary(uniqueKeysWithValues: current.map { ($0.scopeID, $0) })
        let incomingMap = Dictionary(uniqueKeysWithValues: incoming.map { ($0.scopeID, $0) })
        let allScopes = Set(incomingMap.keys).union(strategy == .replace ? Set(currentMap.keys) : [])

        for scope in allScopes.sorted(by: { $0.rawValue < $1.rawValue }) {
            let old = currentMap[scope]
            let new = incomingMap[scope]
            guard old != new else { continue }

            guard let new else {
                items.append(SettingsDiffItem(section: .profiles, key: scope.rawValue, risk: .cosmetic, summary: "Remove profile"))
                continue
            }

            for folder in (new.readWriteFolders + new.readOnlyFolders) where !pathExists(folder) {
                items.append(SettingsDiffItem(
                    section: .profiles,
                    key: "\(scope.rawValue):\(folder)",
                    risk: .missingPath,
                    summary: "Missing local folder path: \(folder)"
                ))
            }

            let baseline = old ?? .strictDefault(for: scope, now: new.updatedAt)
            let fieldDiffs = profileFieldDiffs(from: baseline, to: new)
            if isPrivilegeExpansion(from: baseline, to: new) {
                items.append(SettingsDiffItem(
                    section: .profiles,
                    key: scope.rawValue,
                    risk: .privilegeExpansion,
                    summary: old == nil ? "Add profile with granted access" : "Expand profile permissions",
                    fieldDiffs: fieldDiffs
                ))
            } else {
                items.append(SettingsDiffItem(
                    section: .profiles,
                    key: scope.rawValue,
                    risk: .tightening,
                    summary: old == nil ? "Add locked profile" : "Tighten or update profile",
                    fieldDiffs: fieldDiffs
                ))
            }
        }

        return items
    }

    private static func isBudgetExpanded(old: Int, new: Int) -> Bool {
        guard old != new else { return false }
        // In Sherman St, 0 denotes an unlimited action/command budget; finite caps are stricter.
        if new == 0 { return true }
        if old == 0 { return false }
        return new > old
    }

    private static func formatTerminalBudget(_ value: Int) -> String {
        value == 0 ? "0 (unlimited)" : "\(value) commands / session"
    }

    private static func formatGUIBudget(_ value: Int) -> String {
        value == 0 ? "0 (unlimited)" : "\(value) actions / session"
    }

    private static func formatDuration(_ seconds: Int) -> String {
        seconds == 0 ? "0s (per-action)" : "\(seconds)s"
    }

    private static func profileFieldDiffs(
        from old: ScopedConnectionTargetProfile,
        to new: ScopedConnectionTargetProfile
    ) -> [String] {
        var diffs: [String] = []
        if old.terminalEnabled != new.terminalEnabled {
            diffs.append("terminalEnabled: \(old.terminalEnabled) → \(new.terminalEnabled)")
        }
        if old.terminalApprovalRequired != new.terminalApprovalRequired {
            diffs.append("terminalApprovalRequired: \(old.terminalApprovalRequired) → \(new.terminalApprovalRequired)")
        }
        if old.terminalCommandBudget != new.terminalCommandBudget {
            diffs.append("terminalCommandBudget: \(formatTerminalBudget(old.terminalCommandBudget)) → \(formatTerminalBudget(new.terminalCommandBudget))")
        }
        if old.terminalSessionDuration != new.terminalSessionDuration {
            diffs.append("terminalSessionDuration: \(formatDuration(old.terminalSessionDuration)) → \(formatDuration(new.terminalSessionDuration))")
        }
        if old.forwardSSHAgentSocket != new.forwardSSHAgentSocket {
            diffs.append("forwardSSHAgentSocket: \(old.forwardSSHAgentSocket) → \(new.forwardSSHAgentSocket)")
        }
        if old.loadUserZshStartupFiles != new.loadUserZshStartupFiles {
            diffs.append("loadUserZshStartupFiles: \(old.loadUserZshStartupFiles) → \(new.loadUserZshStartupFiles)")
        }
        if old.screenCaptureEnabled != new.screenCaptureEnabled {
            diffs.append("screenCaptureEnabled: \(old.screenCaptureEnabled) → \(new.screenCaptureEnabled)")
        }
        if old.guiInputEnabled != new.guiInputEnabled {
            diffs.append("guiInputEnabled: \(old.guiInputEnabled) → \(new.guiInputEnabled)")
        }
        if old.guiApprovalRequired != new.guiApprovalRequired {
            diffs.append("guiApprovalRequired: \(old.guiApprovalRequired) → \(new.guiApprovalRequired)")
        }
        if old.guiActionBudget != new.guiActionBudget {
            diffs.append("guiActionBudget: \(formatGUIBudget(old.guiActionBudget)) → \(formatGUIBudget(new.guiActionBudget))")
        }
        if old.guiSessionDuration != new.guiSessionDuration {
            diffs.append("guiSessionDuration: \(formatDuration(old.guiSessionDuration)) → \(formatDuration(new.guiSessionDuration))")
        }
        if old.redactNonAllowlistedAppsInScreenshots != new.redactNonAllowlistedAppsInScreenshots {
            diffs.append("redactNonAllowlistedAppsInScreenshots: \(old.redactNonAllowlistedAppsInScreenshots) → \(new.redactNonAllowlistedAppsInScreenshots)")
        }
        if old.bridgePushEnabled != new.bridgePushEnabled {
            diffs.append("bridgePushEnabled: \(old.bridgePushEnabled) → \(new.bridgePushEnabled)")
        }
        if old.bridgePullEnabled != new.bridgePullEnabled {
            diffs.append("bridgePullEnabled: \(old.bridgePullEnabled) → \(new.bridgePullEnabled)")
        }
        if old.bridgeMaxTransferBytes != new.bridgeMaxTransferBytes {
            diffs.append("bridgeMaxTransferBytes: \(old.bridgeMaxTransferBytes) → \(new.bridgeMaxTransferBytes)")
        }
        if old.allowUnlistedAppLaunch != new.allowUnlistedAppLaunch {
            diffs.append("allowUnlistedAppLaunch: \(old.allowUnlistedAppLaunch) → \(new.allowUnlistedAppLaunch)")
        }

        let oldApps = Set(old.appRules.filter(\.allowed).map(\.identifier))
        let newApps = Set(new.appRules.filter(\.allowed).map(\.identifier))
        for added in newApps.subtracting(oldApps).sorted() {
            diffs.append("allowedApps: + \(added)")
        }
        for removed in oldApps.subtracting(newApps).sorted() {
            diffs.append("allowedApps: - \(removed)")
        }

        let oldRO = Set(old.readOnlyFolders)
        let newRO = Set(new.readOnlyFolders)
        for added in newRO.subtracting(oldRO).sorted() {
            diffs.append("readOnlyFolders: + \(added)")
        }
        for removed in oldRO.subtracting(newRO).sorted() {
            diffs.append("readOnlyFolders: - \(removed)")
        }

        let oldRW = Set(old.readWriteFolders)
        let newRW = Set(new.readWriteFolders)
        for added in newRW.subtracting(oldRW).sorted() {
            diffs.append("readWriteFolders: + \(added)")
        }
        for removed in oldRW.subtracting(newRW).sorted() {
            diffs.append("readWriteFolders: - \(removed)")
        }

        let oldDomains = Set(old.allowedBrowserDomains)
        let newDomains = Set(new.allowedBrowserDomains)
        for added in newDomains.subtracting(oldDomains).sorted() {
            diffs.append("allowedBrowserDomains: + \(added)")
        }
        for removed in oldDomains.subtracting(newDomains).sorted() {
            diffs.append("allowedBrowserDomains: - \(removed)")
        }

        if old.sensitiveDataGrants.count != new.sensitiveDataGrants.count {
            diffs.append("sensitiveDataGrantsCount: \(old.sensitiveDataGrants.count) → \(new.sensitiveDataGrants.count)")
        }
        return diffs
    }

    private static func isPrivilegeExpansion(
        from old: ScopedConnectionTargetProfile,
        to new: ScopedConnectionTargetProfile
    ) -> Bool {
        if (!old.allowUnlistedAppLaunch && new.allowUnlistedAppLaunch)
            || (!old.terminalEnabled && new.terminalEnabled)
            || (old.terminalApprovalRequired && !new.terminalApprovalRequired)
            || (!old.forwardSSHAgentSocket && new.forwardSSHAgentSocket)
            || (!old.loadUserZshStartupFiles && new.loadUserZshStartupFiles)
            || (!old.screenCaptureEnabled && new.screenCaptureEnabled)
            || (!old.guiInputEnabled && new.guiInputEnabled)
            || (old.guiApprovalRequired && !new.guiApprovalRequired)
            || (old.redactNonAllowlistedAppsInScreenshots && !new.redactNonAllowlistedAppsInScreenshots)
            || (!old.bridgePushEnabled && new.bridgePushEnabled)
            || (!old.bridgePullEnabled && new.bridgePullEnabled) {
            return true
        }

        if isBudgetExpanded(old: old.terminalCommandBudget, new: new.terminalCommandBudget)
            || new.terminalSessionDuration > old.terminalSessionDuration
            || isBudgetExpanded(old: old.guiActionBudget, new: new.guiActionBudget)
            || new.guiSessionDuration > old.guiSessionDuration
            || new.bridgeMaxTransferBytes > old.bridgeMaxTransferBytes {
            return true
        }

        let oldAllowedApps = Set(old.appRules.filter(\.allowed).map { $0.identifier.lowercased() })
        let newAllowedApps = Set(new.appRules.filter(\.allowed).map { $0.identifier.lowercased() })
        if !newAllowedApps.isSubset(of: oldAllowedApps) {
            return true
        }

        if !Set(new.readWriteFolders).isSubset(of: Set(old.readWriteFolders))
            || !Set(new.readOnlyFolders).isSubset(of: Set(old.readOnlyFolders))
            || !Set(new.allowedMountedVolumeIDs).isSubset(of: Set(old.allowedMountedVolumeIDs))
            || !Set(new.allowedProjectSlugs).isSubset(of: Set(old.allowedProjectSlugs))
            || !Set(new.allowedBrowserDomains).isSubset(of: Set(old.allowedBrowserDomains))
            || new.sensitiveDataGrants.count > old.sensitiveDataGrants.count {
            return true
        }

        return false
    }
}
