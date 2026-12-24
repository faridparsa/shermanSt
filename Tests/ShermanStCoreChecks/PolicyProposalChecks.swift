import Foundation
import ShermanStCore

func runPolicyProposalChecks() -> Int {
    var passed = 0
    func check(_ condition: Bool, _ message: String) {
        require(condition, message)
        passed += 1
    }

    let claudeConn = ConnectionID(kind: .claudeDesktop, instanceKey: "default")
    let cursorConn = ConnectionID(kind: .cursor, instanceKey: "default")
    let localTarget = TargetID.localMac
    let scope = ProfileScopeID(connectionID: claudeConn, targetID: localTarget)

    var existingProfile = ScopedConnectionTargetProfile.fromPreset(.workspaceTerminal, for: scope)
    existingProfile.deniedPathPatterns = ["*.pem", "/Users/tester/.ssh"]
    existingProfile.deniedCommandPatterns = ["curl *|sh"]

    let currentPayload = SettingsBundlePayload(
        appearancePreferences: ["theme.preset": "obsidian_spatial"],
        profiles: [existingProfile]
    )

    let context = PolicyProposalContext(
        connectionIDs: [claudeConn.rawValue, cursorConn.rawValue],
        targetIDs: [localTarget.rawValue, TargetID.virtualDisplay.rawValue],
        maxTerminalCommandBudget: 50,
        maxTerminalSessionDuration: 1800,
        maxGUIActionBudget: 30,
        maxGUISessionDuration: 900,
        defaultConnectionIDRaw: claudeConn.rawValue,
        defaultTargetIDRaw: localTarget.rawValue
    )

    // 1. Valid read-only workspace proposal + existing folder.
    let readOnlyProposal = PolicyProposal(
        summary: "Give Claude Desktop read-only access to Demo folder and disable terminal.",
        connectionIDRaw: claudeConn.rawValue,
        targetIDRaw: localTarget.rawValue,
        starterPresetRaw: ProfileStarterPreset.readOnlySafe.rawValue,
        terminalEnabled: false,
        readOnlyFolders: ["/Users/tester/Projects/Demo"],
        appearancePreferences: ["theme.accentPalette": "emerald"]
    )
    let readOnlyResult = PolicyProposalValidator.validate(
        proposal: readOnlyProposal,
        current: currentPayload,
        context: context,
        pathExists: { $0 == "/Users/tester/Projects/Demo" }
    )
    check(readOnlyResult.isValid && readOnlyResult.rejectedReason == nil, "valid read-only proposal succeeds")
    let updatedProfile = readOnlyResult.payloadDelta.profiles.first!
    check(updatedProfile.terminalEnabled == false, "terminalEnabled updated to false")
    check(updatedProfile.readOnlyFolders == ["/Users/tester/Projects/Demo"], "readOnlyFolders populated")
    check(updatedProfile.deniedPathPatterns == existingProfile.deniedPathPatterns, "existing deniedPathPatterns preserved across preset")
    check(updatedProfile.deniedCommandPatterns == existingProfile.deniedCommandPatterns, "existing deniedCommandPatterns preserved across preset")
    check(updatedProfile.sensitiveDataGrants.isEmpty, "sensitiveDataGrants stays empty")
    check(readOnlyResult.payloadDelta.appearancePreferences == ["theme.accentPalette": "emerald"], "safe appearance preference kept")

    // 2. Unknown connection or target rejected when modifying profile.
    let unknownConnProposal = PolicyProposal(
        summary: "Bad connection",
        connectionIDRaw: "generic:nonexistent",
        targetIDRaw: localTarget.rawValue,
        terminalEnabled: true
    )
    let unknownConnResult = PolicyProposalValidator.validate(proposal: unknownConnProposal, current: currentPayload, context: context)
    check(!unknownConnResult.isValid && unknownConnResult.rejectedReason != nil, "unknown connectionID rejected cleanly")
    check(unknownConnResult.payloadDelta.profiles.isEmpty && unknownConnResult.diff.isEmpty, "rejected proposal returns empty delta/diff")

    let unknownTargetProposal = PolicyProposal(
        summary: "Bad target",
        connectionIDRaw: claudeConn.rawValue,
        targetIDRaw: "remote-ssh:unknown-host",
        guiInputEnabled: true
    )
    let unknownTargetResult = PolicyProposalValidator.validate(proposal: unknownTargetProposal, current: currentPayload, context: context)
    check(!unknownTargetResult.isValid && unknownTargetResult.rejectedReason != nil, "unknown targetID rejected cleanly")

    // 3. Path traversal rejection, missingPath detection, budget clamping, secret stripping, and protected app blocking.
    let riskyProposal = PolicyProposal(
        summary: "Enable GUI and terminal with clamped budgets and filtered bad inputs.",
        connectionIDRaw: cursorConn.rawValue,
        targetIDRaw: localTarget.rawValue,
        terminalEnabled: true,
        guiInputEnabled: true,
        terminalCommandBudget: 9999,
        terminalSessionDuration: 86_400,
        guiActionBudget: 500,
        guiSessionDuration: -10,
        allowedAppIdentifiers: ["com.apple.TextEdit", "local.shermanst.app", "com.apple.SecurityAgent"],
        readWriteFolders: ["/Users/tester/../etc", "/Users/tester/MissingWorkDir"],
        allowedBrowserDomains: ["example.com", "*"],
        appearancePreferences: [
            "theme.preset": "midnight_studio",
            "tunnel.apiToken": "secret-leak",
            "unknown.dangerousKey": "value"
        ]
    )
    let riskyResult = PolicyProposalValidator.validate(
        proposal: riskyProposal,
        current: currentPayload,
        context: context,
        pathExists: { _ in false }
    )
    check(riskyResult.isValid, "valid scope with sanitizable items validates with warnings")
    let riskyProfile = riskyResult.payloadDelta.profiles.first!
    check(riskyProfile.terminalCommandBudget == context.maxTerminalCommandBudget, "terminal command budget clamped to context max")
    check(riskyProfile.terminalSessionDuration == context.maxTerminalSessionDuration, "terminal duration clamped to context max")
    check(riskyProfile.guiActionBudget == context.maxGUIActionBudget, "GUI budget clamped to context max")
    check(riskyProfile.guiSessionDuration == 0, "negative GUI duration clamped to 0")
    check(riskyProfile.readWriteFolders == ["/Users/tester/MissingWorkDir"], "path traversal dropped, valid folder kept")
    check(!riskyProfile.appRules.contains(where: { $0.identifier == "local.shermanst.app" }), "own bundle ID blocked from app allowlist")
    check(riskyProfile.appRules.contains(where: { $0.identifier == "com.apple.TextEdit" && $0.allowed }), "valid app identifier retained")
    check(riskyProfile.allowedBrowserDomains == ["example.com"], "wildcard-all browser domain dropped")
    check(riskyResult.payloadDelta.appearancePreferences == ["theme.preset": "midnight_studio"], "secret and unknown appearance keys stripped")
    check(riskyResult.diff.hasMissingPaths, "nonexistent folder flagged as missingPath in diff")
    check(riskyResult.diff.hasPrivilegeExpansions, "widened tools/folders flagged as privilegeExpansion in diff")
    check(riskyResult.droppedItems.count >= 5, "droppedItems records all stripped inputs")

    // 4. Snapshot context construction, read-only answer handling, decodeWarnings propagation, and follow-up scope preservation.
    var snapshotSource = existingProfile
    snapshotSource.sensitiveDataGrants = [
        PersistedSensitiveGrant(
            category: .password,
            rootIdentifier: "folder:secret",
            pathComponents: ["vault"],
            purpose: "test",
            createdAt: Date(),
            expiresAt: Date().addingTimeInterval(600)
        )
    ]
    let snapshot = PolicyProposalProfileSnapshot(from: snapshotSource)
    check(
        snapshot.connectionIDRaw == claudeConn.rawValue &&
        snapshot.targetIDRaw == localTarget.rawValue &&
        snapshot.terminalEnabled == existingProfile.terminalEnabled &&
        snapshot.guiInputEnabled == existingProfile.guiInputEnabled &&
        snapshot.terminalCommandBudget == existingProfile.terminalCommandBudget,
        "PolicyProposalProfileSnapshot captures non-secret profile fields cleanly"
    )

    let snapshotContext = PolicyProposalContext(
        connectionIDs: [claudeConn.rawValue, cursorConn.rawValue],
        targetIDs: [localTarget.rawValue, TargetID.virtualDisplay.rawValue],
        defaultConnectionIDRaw: claudeConn.rawValue,
        defaultTargetIDRaw: localTarget.rawValue,
        profileSnapshots: [snapshot]
    )
    let readOnlyQuestion = PolicyProposal(
        summary: "Current access summary",
        answer: "  Claude Desktop on This Mac has terminal enabled and GUI input disabled.  ",
        connectionIDRaw: claudeConn.rawValue,
        targetIDRaw: localTarget.rawValue,
        decodeWarnings: ["note: sample decode diagnostic"]
    )
    let questionResult = PolicyProposalValidator.validate(
        proposal: readOnlyQuestion,
        current: currentPayload,
        context: snapshotContext
    )
    check(
        questionResult.isValid &&
        questionResult.diff.isEmpty &&
        questionResult.payloadDelta == SettingsBundlePayload() &&
        questionResult.answer == "Claude Desktop on This Mac has terminal enabled and GUI input disabled." &&
        questionResult.warnings.contains("note: sample decode diagnostic"),
        "read-only answer validates with zero changes and forwards answer and decode warnings"
    )

    // Multi-turn follow-up omitting connectionIDRaw/targetIDRaw uses defaultConnectionIDRaw/defaultTargetIDRaw.
    let followUpProposal = PolicyProposal(
        summary: "Disable terminal for active pair",
        terminalEnabled: false
    )
    let followUpResult = PolicyProposalValidator.validate(
        proposal: followUpProposal,
        current: currentPayload,
        context: snapshotContext
    )
    check(
        followUpResult.isValid &&
        followUpResult.payloadDelta.profiles.first?.scopeID == scope &&
        followUpResult.payloadDelta.profiles.first?.terminalEnabled == false,
        "multi-turn follow-up resolves active defaultConnectionIDRaw/defaultTargetIDRaw scope"
    )

    return passed
}
