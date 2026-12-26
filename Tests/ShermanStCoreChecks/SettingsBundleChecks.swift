import Foundation
import ShermanStCore

func runSettingsBundleChecks() -> Int {
    var passed = 0
    func check(_ condition: Bool, _ message: String) {
        require(condition, message)
        passed += 1
    }

    let fixedDate = Date(timeIntervalSince1970: 1_800_000_000)
    let chatScope = ProfileScopeID(
        connectionID: .chatGPT(tunnelID: "tunnel_abcdef0123456789abcdef0123456789"),
        targetID: .remoteSSH(id: "my-private-server.local")
    )
    let localScope = ProfileScopeID(connectionID: .claudeDesktopDefault, targetID: .localMac)

    var richProfile = ScopedConnectionTargetProfile.fromPreset(.workspaceTerminal, for: chatScope, now: fixedDate)
    richProfile.readOnlyFolders = ["/Users/alice/Documents/Notes"]
    richProfile.readWriteFolders = ["/Users/alice/Projects/Demo"]
    richProfile.allowedMountedVolumeIDs = ["VOL-UUID-1234"]
    richProfile.allowedBrowserDomains = ["example.com"]
    richProfile.deniedPathPatterns = ["/Users/alice/.ssh", "*.env"]
    richProfile.forwardSSHAgentSocket = true
    richProfile.sensitiveDataGrants = [
        PersistedSensitiveGrant(
            category: .password,
            rootIdentifier: "folder:deadbeef",
            pathComponents: ["vault"],
            purpose: "test",
            createdAt: fixedDate,
            expiresAt: fixedDate.addingTimeInterval(600)
        )
    ]

    let payload = SettingsBundlePayload(
        appearancePreferences: [
            "atmosphere.enabled": "true",
            "appearance.theme": "midnight",
            "appearance.apiToken": "should-be-stripped",
            "local.lastOpenedPath": "/Users/alice/secret"
        ],
        shortcuts: [
            "hud.toggle": "configurable",
            "auth.password": "must-never-export"
        ],
        displayAndVMPresets: [
            "vm.defaultMemoryGB": "8",
            "ssh.hostname": "private.internal.example",
            "vm.imagePath": "/Users/alice/images/linux.img"
        ],
        connectionRoutings: [
            ConnectionRoutingConfig(
                connectionID: chatScope.connectionID,
                mode: .multiTarget,
                pinnedTargetID: .localMac,
                allowedTargetIDs: [.localMac, chatScope.targetID],
                activeTargetID: chatScope.targetID,
                enabled: true
            )
        ],
        profiles: [richProfile]
    )

    // 1. Personal round-trip + secret/sensitive-grant stripping.
    let personalEnvelope = try! SettingsBundleCodec.buildEnvelope(
        payload: payload,
        mode: .personal,
        appVersion: "1.3.0",
        createdAt: fixedDate
    )
    check(personalEnvelope.payload.appearancePreferences["appearance.apiToken"] == nil, "apiToken stripped in personal export")
    check(personalEnvelope.payload.shortcuts["auth.password"] == nil, "password stripped in personal export")
    check(personalEnvelope.payload.profiles.first?.sensitiveDataGrants.isEmpty == true, "sensitive grants never exported")
    check(personalEnvelope.payload.appearancePreferences["atmosphere.enabled"] == "true", "atmosphere setting preserved")
    check(personalEnvelope.payload.profiles.first?.readWriteFolders == ["/Users/alice/Projects/Demo"], "personal mode preserves folders")

    let encoded = try! SettingsBundleCodec.encode(envelope: personalEnvelope)
    let decoded = try! SettingsBundleCodec.decodeAndVerify(data: encoded)
    check(decoded == personalEnvelope, "personal .ssconfig round-trips cleanly")

    // 2. Preset redaction.
    let presetEnvelope = try! SettingsBundleCodec.buildEnvelope(
        payload: payload,
        mode: .preset,
        appVersion: "1.3.0",
        createdAt: fixedDate
    )
    let presetProfile = presetEnvelope.payload.profiles.first!
    check(presetProfile.readOnlyFolders.isEmpty && presetProfile.readWriteFolders.isEmpty, "preset strips folder paths")
    check(presetProfile.allowedMountedVolumeIDs.isEmpty, "preset strips volume UUIDs")
    check(presetProfile.allowedProjectSlugs.isEmpty && presetProfile.activeProjectSlug == nil, "preset strips project slugs")
    check(!presetProfile.forwardSSHAgentSocket, "preset disables SSH agent forwarding")
    check(presetProfile.scopeID.connectionID.instanceKey == "preset-default", "preset strips tunnel ID")
    check(presetProfile.scopeID.targetID.instanceKey == "preset-host", "preset strips SSH hostname")
    check(presetProfile.allowedBrowserDomains == ["example.com"], "preset preserves non-local browser rules")
    check(presetProfile.deniedPathPatterns == ["*.env"], "preset strips absolute denied paths while keeping globs")
    check(presetEnvelope.payload.appearancePreferences["local.lastOpenedPath"] == nil, "preset strips absolute path preferences")
    check(presetEnvelope.payload.displayAndVMPresets["ssh.hostname"] == nil, "preset strips hostname presets")
    check(presetEnvelope.payload.displayAndVMPresets["vm.imagePath"] == nil, "preset strips image path presets")
    check(presetEnvelope.payload.displayAndVMPresets["vm.defaultMemoryGB"] == "8", "preset keeps safe VM presets")

    // 3. Tamper detection & schema version guard.
    let tamperedString = String(decoding: encoded, as: UTF8.self)
        .replacingOccurrences(of: "\"midnight\"", with: "\"tampered\"")
    do {
        _ = try SettingsBundleCodec.decodeAndVerify(data: Data(tamperedString.utf8))
        check(false, "tampered payload must fail checksum verification")
    } catch let error as SettingsBundleError {
        if case .checksumMismatch = error {
            check(true, "tampered payload rejected with checksumMismatch")
        } else {
            check(false, "expected checksumMismatch, got \(error)")
        }
    } catch {
        check(false, "unexpected error: \(error)")
    }

    let wrongVersionString = String(decoding: encoded, as: UTF8.self)
        .replacingOccurrences(of: "\"schemaVersion\" : 1", with: "\"schemaVersion\" : 99")
    do {
        _ = try SettingsBundleCodec.decodeAndVerify(data: Data(wrongVersionString.utf8))
        check(false, "unsupported schema version must fail closed")
    } catch let error as SettingsBundleError {
        check(error == .unsupportedSchemaVersion(99), "unsupported schema version rejected")
    } catch {
        check(false, "unexpected error: \(error)")
    }

    // 4. Encrypted .ssconfig.enc round-trip + wrong passphrase rejection.
    let encrypted = try! SettingsBundleCodec.encrypt(
        envelope: personalEnvelope,
        passphrase: "correct horse battery staple",
        iterations: 10_000
    )
    let decrypted = try! SettingsBundleCodec.decryptAndVerify(
        encryptedData: encrypted,
        passphrase: "correct horse battery staple"
    )
    check(decrypted == personalEnvelope, "encrypted .ssconfig.enc round-trips cleanly")

    do {
        _ = try SettingsBundleCodec.decryptAndVerify(encryptedData: encrypted, passphrase: "wrong passphrase")
        check(false, "wrong passphrase must fail decryption")
    } catch let error as SettingsBundleError {
        check(error == .decryptionFailed, "wrong passphrase returns decryptionFailed")
    } catch {
        check(false, "unexpected error: \(error)")
    }

    // 5. Diff engine classification (cosmetic, missingPath, privilegeExpansion) + pure apply.
    let currentPayload = SettingsBundlePayload(
        appearancePreferences: ["atmosphere.enabled": "false"],
        profiles: [ScopedConnectionTargetProfile.strictDefault(for: localScope, now: fixedDate)]
    )
    var incomingProfile = ScopedConnectionTargetProfile.strictDefault(for: localScope, now: fixedDate)
    incomingProfile.terminalEnabled = true
    incomingProfile.readWriteFolders = ["/Volumes/MissingDrive/Project"]
    let incomingPayload = SettingsBundlePayload(
        appearancePreferences: ["atmosphere.enabled": "true"],
        profiles: [incomingProfile]
    )

    let diff = SettingsBundleDiffEngine.diff(
        current: currentPayload,
        incoming: incomingPayload,
        sections: [.appearanceAndAtmosphere, .profiles],
        strategy: .merge,
        pathExists: { _ in false }
    )
    check(diff.items.contains { $0.section == .appearanceAndAtmosphere && $0.risk == .cosmetic }, "appearance change classified cosmetic")
    check(diff.hasMissingPaths, "missing folder flagged as missingPath")
    check(diff.hasPrivilegeExpansions, "enabling terminal & write folder flagged as privilegeExpansion")

    let mergedAppearanceOnly = SettingsBundleDiffEngine.apply(
        current: currentPayload,
        incoming: incomingPayload,
        sections: [.appearanceAndAtmosphere],
        strategy: .merge
    )
    check(mergedAppearanceOnly.appearancePreferences["atmosphere.enabled"] == "true", "selected section applied")
    check(mergedAppearanceOnly.profiles.first?.terminalEnabled == false, "unselected section left untouched")

    // 6. NL-05: 0 means Unlimited for budgets, so 0 -> 5 is tightening (not privilegeExpansion) and emits fieldDiffs.
    var unlimitedProfile = ScopedConnectionTargetProfile.strictDefault(for: localScope, now: fixedDate)
    unlimitedProfile.terminalEnabled = true
    unlimitedProfile.guiInputEnabled = true
    unlimitedProfile.guiActionBudget = 0
    unlimitedProfile.terminalCommandBudget = 0
    var tightenedProfile = unlimitedProfile
    tightenedProfile.terminalEnabled = false
    tightenedProfile.guiActionBudget = 5
    let tightenDiff = SettingsBundleDiffEngine.diff(
        current: SettingsBundlePayload(profiles: [unlimitedProfile]),
        incoming: SettingsBundlePayload(profiles: [tightenedProfile]),
        sections: [.profiles],
        strategy: .merge,
        pathExists: { _ in true }
    )
    check(!tightenDiff.hasPrivilegeExpansions, "disabling terminal and capping guiActionBudget 0 -> 5 is NOT privilegeExpansion")
    check(tightenDiff.items.first?.risk == .tightening, "pure profile tightening classifies under .tightening heading")
    check(tightenDiff.items.first?.fieldDiffs.contains("terminalEnabled: true → false") == true, "fieldDiffs records terminalEnabled change")
    check(tightenDiff.items.first?.fieldDiffs.contains("guiActionBudget: 0 (unlimited) → 5 actions / session") == true, "fieldDiffs records guiActionBudget with units")

    // Increasing budget from 5 -> 0 (unlimited) IS a privilegeExpansion.
    let uncapDiff = SettingsBundleDiffEngine.diff(
        current: SettingsBundlePayload(profiles: [tightenedProfile]),
        incoming: SettingsBundlePayload(profiles: [unlimitedProfile]),
        sections: [.profiles],
        strategy: .merge,
        pathExists: { _ in true }
    )
    check(uncapDiff.hasPrivilegeExpansions, "expanding guiActionBudget 5 -> 0 (unlimited) IS privilegeExpansion")

    // 7. PBKDF2 iteration upper bound rejected safely.
    do {
        _ = try SettingsBundleCodec.encrypt(
            envelope: personalEnvelope,
            passphrase: "correct horse battery staple",
            iterations: SettingsBundleCodec.maximumIterations + 1
        )
        check(false, "oversized PBKDF2 iterations must fail encrypt")
    } catch let error as SettingsBundleError {
        check(error == .invalidEncryptionEnvelope, "oversized PBKDF2 iterations returns invalidEncryptionEnvelope")
    } catch {
        check(false, "unexpected error: \(error)")
    }

    return passed
}
