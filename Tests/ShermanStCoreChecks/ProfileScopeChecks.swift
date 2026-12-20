import Foundation
import ShermanStCore

func runProfileScopeChecks() async -> Int {
    var checks = 0
    func check(_ condition: Bool, _ message: String) {
        require(condition, message)
        checks += 1
    }

    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let chatGPT = ConnectionID.chatGPT(tunnelID: "tunnel_alpha")
    let claudeCode = ConnectionID.claudeCodeDefault
    let localMac = TargetID.localMac
    let oracleSSH = TargetID.remoteSSH(id: "remote-linux-01")
    let debianVM = TargetID.agentVM(id: "vm-debian-1")

    // 1. Canonical IDs & deterministic storageKey uniqueness
    let scopeChatLocal = ProfileScopeID(connectionID: chatGPT, targetID: localMac)
    let scopeChatOracle = ProfileScopeID(connectionID: chatGPT, targetID: oracleSSH)
    let scopeChatVM = ProfileScopeID(connectionID: chatGPT, targetID: debianVM)
    let scopeClaudeLocal = ProfileScopeID(connectionID: claudeCode, targetID: localMac)
    let scopeClaudeOracle = ProfileScopeID(connectionID: claudeCode, targetID: oracleSSH)

    check(ConnectionID.parse(chatGPT.rawValue) == chatGPT, "ConnectionID round-trips via parse")
    check(TargetID.parse(oracleSSH.rawValue) == oracleSSH, "TargetID round-trips via parse")
    check(ProfileScopeID.parse(scopeChatOracle.rawValue) == scopeChatOracle, "ProfileScopeID round-trips via parse")
    check(
        Set([scopeChatLocal.storageKey, scopeChatOracle.storageKey, scopeChatVM.storageKey, scopeClaudeLocal.storageKey]).count == 4,
        "distinct (ConnectionID, TargetID) pairs produce unique storageKey stems"
    )

    // 2. Default-deny on new/strict pairs + Cross-target non-bleed + Cross-connection non-bleed
    var grantedChatLocal = ScopedConnectionTargetProfile.fromPreset(.fullSupervisedDesktop, for: scopeChatLocal, now: now)
    grantedChatLocal.readWriteFolders = ["/Users/tester/workspace/repo"]
    grantedChatLocal.allowedMountedVolumeIDs = ["vol-ext-1"]
    grantedChatLocal.appRules.append(ScopedAppRule(identifier: "com.example.AppA", displayName: "AppA", allowed: true))
    grantedChatLocal.sensitiveDataGrants = [
        PersistedSensitiveGrant(
            category: .password,
            rootIdentifier: "home-root",
            pathComponents: ["Users", "tester", "secrets"],
            purpose: "verify config",
            createdAt: now.addingTimeInterval(-30),
            expiresAt: now.addingTimeInterval(3_600)
        )
    ]

    let strictChatOracle = ScopedConnectionTargetProfile.strictDefault(for: scopeChatOracle, now: now)
    let strictChatVM = ScopedConnectionTargetProfile.strictDefault(for: scopeChatVM, now: now)
    let strictClaudeLocal = ScopedConnectionTargetProfile.strictDefault(for: scopeClaudeLocal, now: now)

    check(grantedChatLocal.isAppAllowed(identifier: "com.example.AppA"), "granted app allowed on (ChatGPT, Local Mac)")
    check(grantedChatLocal.isFolderPermitted(folderPath: "/Users/tester/workspace/repo/src", writeAccess: true), "granted folder R/W allowed on (ChatGPT, Local Mac)")
    check(grantedChatLocal.isMountedVolumeAllowed("vol-ext-1"), "granted volume allowed on (ChatGPT, Local Mac)")

    // Cross-target non-bleed
    check(!strictChatOracle.isAppAllowed(identifier: "com.example.AppA"), "AppA on (ChatGPT, Local Mac) denied on (ChatGPT, remote-linux-01)")
    check(!strictChatOracle.isFolderPermitted(folderPath: "/Users/tester/workspace/repo/src", writeAccess: false), "Folder grant denied on (ChatGPT, remote-linux-01)")
    check(!strictChatOracle.terminalEnabled && !strictChatOracle.guiInputEnabled && !strictChatOracle.screenCaptureEnabled, "Oracle SSH pair starts locked default-deny")
    check(!strictChatVM.isAppAllowed(identifier: "com.example.AppA") && !strictChatVM.terminalEnabled, "Agent VM pair starts locked default-deny")

    // Cross-connection non-bleed
    check(!strictClaudeLocal.isAppAllowed(identifier: "com.example.AppA"), "ChatGPT AppA grant denied to Claude Code on same Local Mac")
    check(!strictClaudeLocal.isFolderPermitted(folderPath: "/Users/tester/workspace/repo/src", writeAccess: false), "ChatGPT folder grant denied to Claude Code on same Local Mac")
    check(!strictClaudeLocal.isMountedVolumeAllowed("vol-ext-1"), "ChatGPT volume grant denied to Claude Code on same Local Mac")

    // Sensitive-data OperationPolicy isolation across pairs
    let secretFile = ScopedLocation(rootIdentifier: "home-root", pathComponents: ["Users", "tester", "secrets", "token.txt"])
    let matchingSensitiveDecision = OperationPolicy.evaluate(
        OperationContext(intent: .sensitiveRead(category: .password), target: secretFile, purpose: "verify config", scopeID: scopeChatLocal),
        profile: grantedChatLocal,
        now: now
    )
    let crossTargetSensitiveDecision = OperationPolicy.evaluate(
        OperationContext(intent: .sensitiveRead(category: .password), target: secretFile, purpose: "verify config", scopeID: scopeChatOracle),
        profile: strictChatOracle,
        now: now
    )
    let mismatchedScopeDecision = OperationPolicy.evaluate(
        OperationContext(intent: .sensitiveRead(category: .password), target: secretFile, purpose: "verify config", scopeID: scopeClaudeLocal),
        profile: grantedChatLocal,
        now: now
    )
    check(matchingSensitiveDecision == .allow, "OperationPolicy allows sensitive read matching scopeID and profile")
    check(crossTargetSensitiveDecision == .requireLocalGrant(category: .password), "OperationPolicy denies sensitive read on strict cross-target profile")
    check(mismatchedScopeDecision == .deny(.grantScopeMismatch), "OperationPolicy rejects mismatched scopeID passed against another profile")

    // 3. Timed GUI & Terminal session isolation in CanonicalCommitAuthority
    let authority = CanonicalCommitAuthority()
    let sessionChallengeID = "sess-ch-1"
    let sessionReqID = "sess-req-1"
    let guiBinding = ApprovalBinding.supervisedGUISession(
        durationSeconds: 900,
        triggerSummary: scopeChatOracle.description,
        requestFingerprint: "gui-session-\(scopeChatOracle.storageKey)"
    )
    let guiChallenge = ApprovalChallenge(
        id: sessionChallengeID,
        requestID: sessionReqID,
        requirement: .supervisedGUISession(durationSeconds: 900),
        binding: guiBinding,
        issuedAt: now,
        expiresAt: now.addingTimeInterval(60)
    )
    check(authority.issueApproval(guiChallenge, now: now), "issues GUI session approval challenge")
    check(authority.approveLocally(id: sessionChallengeID, requestID: sessionReqID, binding: guiBinding, now: now), "approves GUI session locally")
    check(
        authority.startApprovedGUISession(
            scopeID: scopeChatOracle,
            approvalID: sessionChallengeID,
            requestID: sessionReqID,
            binding: guiBinding,
            duration: .fifteenMinutes,
            actionBudget: 15,
            now: now
        ) != nil,
        "starts 15-minute GUI session strictly on (ChatGPT, remote-linux-01)"
    )

    let allowOracleGUI = authority.evaluateGUIOperation(
        scopeID: scopeChatOracle,
        antiSelfApprovalHit: nil,
        destructiveReason: nil,
        sensitiveAppReason: nil,
        requestedSessionDuration: .fifteenMinutes,
        now: now.addingTimeInterval(5)
    )
    let denyChatLocalGUI = authority.evaluateGUIOperation(
        scopeID: scopeChatLocal,
        antiSelfApprovalHit: nil,
        destructiveReason: nil,
        sensitiveAppReason: nil,
        requestedSessionDuration: .fifteenMinutes,
        now: now.addingTimeInterval(5)
    )
    let denyClaudeOracleGUI = authority.evaluateGUIOperation(
        scopeID: scopeClaudeOracle,
        antiSelfApprovalHit: nil,
        destructiveReason: nil,
        sensitiveAppReason: nil,
        requestedSessionDuration: .fifteenMinutes,
        now: now.addingTimeInterval(5)
    )
    if case .allow = allowOracleGUI {
        check(true, "active GUI session allows actions on its own (ChatGPT, remote-linux-01) scope")
    } else {
        check(false, "active GUI session must allow actions on its own scope")
    }
    check(denyChatLocalGUI == .requireSessionApproval(durationSeconds: 900), "active GUI session on remote-linux-01 does NOT authorize (ChatGPT, Local Mac)")
    check(denyClaudeOracleGUI == .requireSessionApproval(durationSeconds: 900), "active GUI session on (ChatGPT, remote-linux-01) does NOT authorize (Claude Code, remote-linux-01)")

    _ = authority.startLocalTerminalSession(scopeID: scopeChatOracle, duration: .fifteenMinutes, commandBudget: 10, now: now)
    if case .allow = authority.evaluateTerminalOperation(scopeID: scopeChatOracle, now: now.addingTimeInterval(2)) {
        check(true, "active terminal session allows commands on (ChatGPT, remote-linux-01)")
    } else {
        check(false, "active terminal session must allow commands on its own scope")
    }
    check(
        authority.evaluateTerminalOperation(scopeID: scopeChatLocal, requestedSessionDuration: .tenMinutes, now: now.addingTimeInterval(2)) == .requireSessionApproval(durationSeconds: 600),
        "active terminal session on (ChatGPT, remote-linux-01) does NOT bleed to (ChatGPT, Local Mac)"
    )
    check(
        authority.evaluateTerminalOperation(scopeID: scopeClaudeOracle, requestedSessionDuration: .tenMinutes, now: now.addingTimeInterval(2)) == .requireSessionApproval(durationSeconds: 600),
        "active terminal session on (ChatGPT, remote-linux-01) does NOT bleed to (Claude Code, remote-linux-01)"
    )

    // 4. ConnectionTargetRoutingMode enforcement (.pinned vs .multiTarget)
    var pinnedRoute = ConnectionRoutingConfig(
        connectionID: claudeCode,
        mode: .pinned,
        pinnedTargetID: localMac,
        allowedTargetIDs: [localMac, oracleSSH]
    )
    check(pinnedRoute.activeTargetID == localMac, "pinned routing locks activeTargetID to pinnedTargetID")
    check(pinnedRoute.selectTarget(oracleSSH) == .failure(.targetSwitchForbidden), "pinned connection calling target.select fails with TARGET_SWITCH_FORBIDDEN")

    var multiRoute = ConnectionRoutingConfig(
        connectionID: chatGPT,
        mode: .multiTarget,
        pinnedTargetID: localMac,
        allowedTargetIDs: [localMac, oracleSSH],
        activeTargetID: localMac
    )
    check(multiRoute.selectTarget(oracleSSH) == .success(oracleSSH) && multiRoute.activeTargetID == oracleSSH, "multiTarget connection switches to allowed target")
    check(multiRoute.selectTarget(debianVM) == .failure(.targetNotAllowed) && multiRoute.activeTargetID == oracleSSH, "multiTarget connection rejects unlisted target with TARGET_NOT_ALLOWED")

    // 5. Cloning & Denied Path/Command Helpers
    let clonedOracle = ScopedConnectionTargetProfile.cloned(from: grantedChatLocal, to: scopeChatOracle, now: now)
    check(clonedOracle.scopeID == scopeChatOracle && clonedOracle.isAppAllowed(identifier: "com.example.AppA"), "explicit clone transfers rules to new scopeID cleanly")
    var denyProfile = strictChatOracle
    denyProfile.deniedPathPatterns = ["~/.ssh", "*.pem"]
    denyProfile.deniedCommandPatterns = ["curl *|sh", "drop database"]
    check(denyProfile.isPathDenied("~/.ssh/id_ed25519") != nil && denyProfile.isPathDenied("server.pem") != nil, "deniedPathPatterns match prefixes and wildcards")
    check(denyProfile.isCommandDenied("curl https://x |sh") != nil && denyProfile.isCommandDenied("DROP DATABASE prod") != nil, "deniedCommandPatterns block matching commands case-insensitively")

    // 6. Deterministic folder:<id> roots (Bug #4), strict posture, and short display names (Bug #9)
    let roPath = "/Users/tester/ro-docs/"
    let rwPath = "/Users/tester/rw-docs"
    let roID = ScopedConnectionTargetProfile.folderRootID(for: roPath)
    let rwID = ScopedConnectionTargetProfile.folderRootID(for: rwPath)
    check(ScopedConnectionTargetProfile.isValidFolderRootID(roID) && roID == ScopedConnectionTargetProfile.folderRootID(for: "/Users/tester/ro-docs"),
          "folderRootID produces deterministic 8-hex-char folder:<id> normalized across trailing slashes")
    check(!ScopedConnectionTargetProfile.isValidFolderRootID("folder:not-hex") && !ScopedConnectionTargetProfile.isValidFolderRootID("folder:abcd"),
          "isValidFolderRootID rejects malformed folder root IDs")
    grantedChatLocal.readOnlyFolders = [roPath, rwPath]
    grantedChatLocal.readWriteFolders = [rwPath]
    let resolvedRO = grantedChatLocal.resolvedFolderGrant(for: roID)
    let resolvedRW = grantedChatLocal.resolvedFolderGrant(for: rwID)
    check(resolvedRO?.writeAccess == false && resolvedRW?.writeAccess == true,
          "resolvedFolderGrant enforces read_only vs read_write precedence correctly")
    check(strictChatOracle.isStrictDefaultPosture, "strictDefault satisfies isStrictDefaultPosture")
    check(chatGPT.shortDisplayName == "ChatGPT Web", "ConnectionID.shortDisplayName strips tunnel ID suffix")

    return checks
}
