import CoreGraphics
import Foundation
import ShermanStCore

#if DEBUG
func runGUISupervisionPolicyChecks() async -> String {
    var passed = 0
    var failures: [String] = []
    func check(_ condition: Bool, _ name: String) {
        if condition { passed += 1 } else { failures.append(name) }
    }

    // 1. Display bounds & coordinate validation
    let displays = DarwinScreenAndGUIDriver.activeDisplayBounds()
    check(!displays.isEmpty, "at least one active display bound is reported")
    if let primary = displays.first {
        check(
            DarwinScreenAndGUIDriver.isPointWithinDisplayBounds(x: Double(primary.bounds.midX), y: Double(primary.bounds.midY)),
            "center of primary display is within bounds"
        )
    }
    check(!DarwinScreenAndGUIDriver.isPointWithinDisplayBounds(x: -99_999, y: -99_999),
          "far-out-of-bounds coordinates are rejected")

    // 2. Window inspection & Anti-Self-Approval checks
    let ownPID = ProcessInfo.processInfo.processIdentifier
    let ownBundle = Bundle.main.bundleIdentifier
    let selfHit = AntiSelfApprovalTarget(bundleIdentifier: ownBundle, processIdentifier: ownPID, processName: "ShermanSt")
    check(AntiSelfApprovalEvaluator.blockReason(for: selfHit, ownBundleIdentifier: ownBundle, ownPID: ownPID) != nil,
          "App-target Anti-Self-Approval blocks own PID/bundle")
    let secAgentHit = AntiSelfApprovalTarget(bundleIdentifier: "com.apple.SecurityAgent", processIdentifier: 999_999, processName: "SecurityAgent")
    check(AntiSelfApprovalEvaluator.blockReason(for: secAgentHit, ownBundleIdentifier: ownBundle, ownPID: ownPID) != nil,
          "App-target Anti-Self-Approval blocks SecurityAgent")

    let liveInspect = await MainActor.run {
        DarwinScreenAndGUIDriver.inspectTarget(at: nil, sensitivePolicy: SupervisedGUISensitiveAppPolicy())
    }
    check(!liveInspect.targetDescription.isEmpty, "live target inspection returns a non-empty summary")

    // Bug #6: Dock / WindowManager / SystemUI bundles must never raise non-allowlisted escalations
    check(
        DarwinScreenAndGUIDriver.isNonEscalatedSystemBundle("com.apple.dock") &&
        DarwinScreenAndGUIDriver.isNonEscalatedSystemBundle("com.apple.windowmanager") &&
        DarwinScreenAndGUIDriver.isNonEscalatedSystemBundle("com.apple.wallpaper.agent") &&
        !DarwinScreenAndGUIDriver.isNonEscalatedSystemBundle("com.apple.TextEdit") &&
        !DarwinScreenAndGUIDriver.isNonEscalatedSystemBundle(nil),
        "nonEscalatedSystemBundles includes Dock/WindowManager/Wallpaper and excludes user apps"
    )
    let dockHitInspect = WindowInspectionResult(
        hitTarget: AntiSelfApprovalTarget(bundleIdentifier: "com.apple.dock", processIdentifier: 222, processName: "Dock", windowTitle: nil),
        frontmostTarget: nil,
        antiSelfApprovalBlockReason: nil,
        sensitiveAppReason: nil,
        targetDescription: "Dock"
    )
    check(
        dockHitInspect.nonAllowlistedReason(using: AppAllowlistStore(), ownBundleIdentifier: ownBundle) == nil,
        "Dock hit never triggers spurious non-allowlisted-app escalation"
    )

    // 3. SupervisedGUIPolicyStore persistence & sanitization
    let suiteName = "local.shermanst.gui-policy.\(UUID().uuidString)"
    if let defaults = UserDefaults(suiteName: suiteName) {
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = SupervisedGUIPolicyStore(defaults: defaults)
        check(defaults.object(forKey: SupervisedGUIPolicyStore.sessionDurationDefaultsKey) == nil, "GUI session duration key starts unset")
        check(store.sessionDuration == .tenMinutes, "GUI session duration defaults to 10 minutes when unset")
        store.sessionDuration = .perCommand
        check(store.sessionDuration == .perCommand && defaults.integer(forKey: SupervisedGUIPolicyStore.sessionDurationDefaultsKey) == 0,
              "GUI session duration persists explicit 0 as .perCommand")
        store.sessionDuration = .fiveMinutes
        check(store.sessionDuration == .fiveMinutes, "GUI session duration persists 5-minute choice")
        store.sessionDuration = .fifteenMinutes
        check(store.sessionDuration == .fifteenMinutes, "GUI session duration persists 15-minute choice")
        store.sessionDuration = .thirtyMinutes
        check(store.sessionDuration == .thirtyMinutes, "GUI session duration persists 30-minute choice")
        store.sessionDuration = .sixtyMinutes
        check(store.sessionDuration == .sixtyMinutes, "GUI session duration persists 60-minute choice")

        let defaultDenylist = store.sensitiveBundleIdentifiers()
        check(defaultDenylist.contains("com.apple.keychainaccess"), "default sensitive denylist includes Keychain Access")
        check(defaultDenylist.contains("com.1password.1password"), "default sensitive denylist includes 1Password")
        check(!store.addSensitiveBundleIdentifier("invalid bundle"), "malformed sensitive bundle ID rejected")
        check(store.addSensitiveBundleIdentifier("com.example.BankingApp"), "valid sensitive bundle ID added")
        check(store.sensitiveBundleIdentifiers().contains("com.example.BankingApp"), "added sensitive bundle ID persists")
        store.removeSensitiveBundleIdentifier("com.example.BankingApp")
        check(!store.sensitiveBundleIdentifiers().contains("com.example.BankingApp"), "removed sensitive bundle ID disappears")
        store.resetSensitiveDenylistToDefaults()
        check(store.sensitiveBundleIdentifiers().count == SupervisedGUISensitiveAppPolicy.defaultSensitiveBundleIdentifiers.count,
              "resetSensitiveDenylistToDefaults restores defaults")
    } else {
        check(false, "ephemeral UserDefaults suite created for GUI policy checks")
    }

    // 4. CanonicalToolDispatcher out-of-bounds rejection & HUD kill-switch integration
    let authority = CanonicalCommitAuthority()
    let approvalModel = await MainActor.run {
        LocalApprovalCenterModel(coordinator: LocalApprovalCoordinator(ledger: OneUseApprovalLedger(authority: authority)))
    }
    let activityLog = await MainActor.run { LocalActivityLog() }
    let hud = await MainActor.run { SupervisionHUDController(authority: authority, activityLog: activityLog) }
    let dispatcher = CanonicalToolDispatcher(
        authority: authority,
        mountedVolumeService: nil,
        approvalCenterModel: approvalModel,
        activityLog: activityLog,
        hudController: hud
    )

    let outOfBoundsClick: [String: Any] = [
        "jsonrpc": "2.0",
        "id": "oob-1",
        "method": "tools/call",
        "params": [
            "_meta": [
                "io.modelcontextprotocol/protocolVersion": CanonicalMCPRequestAdmission.protocolVersion,
                "io.modelcontextprotocol/clientCapabilities": [String: Any]()
            ],
            "name": "gui.click",
            "arguments": ["x": -99_999, "y": -99_999]
        ]
    ]
    let oobData = (try? JSONSerialization.data(withJSONObject: outOfBoundsClick)) ?? Data()
    let oobResp = await dispatcher.dispatchRawToolCall(oobData, transport: .localStdio)
    check(oobResp.status == "tool_error", "dispatcher rejects out-of-bounds gui.click")
    let oobLogged = await MainActor.run {
        activityLog.entries.contains { $0.operation == "gui.click" && $0.outcome == .blocked }
    }
    check(oobLogged, "out-of-bounds gui.click is logged as blocked in LocalActivityLog")

    // Kill-switch test via HUDController + IsolatedInputHoldTracker auto-release
    _ = authority.startLocalGUISession(duration: .fiveMinutes, now: Date())
    _ = IsolatedInputHoldTracker.shared.recordMouseDown(scopeID: .defaultScope, button: "left", x: 100, y: 100, targetMode: .hostMac, maxHoldSeconds: 15.0)
    _ = IsolatedInputHoldTracker.shared.recordKeyDown(scopeID: .defaultScope, key: "shift", targetMode: .hostMac, maxHoldSeconds: 15.0)
    await MainActor.run {
        hud.syncWithAuthority(actionSummary: "test")
    }
    check(authority.guiSessionSnapshot(now: Date()) != nil, "local GUI session active before kill-switch")
    await MainActor.run {
        hud.triggerEmergencyKillSwitch()
    }
    check(authority.guiSessionSnapshot(now: Date()) == nil, "HUD emergency kill-switch revokes active session")
    check(IsolatedInputHoldTracker.shared.activeHolds().isEmpty, "HUD emergency kill-switch releases all active input holds")
    let killLogged = await MainActor.run {
        activityLog.entries.contains { $0.operation == "gui.kill_switch" && $0.outcome == .blocked }
    }
    check(killLogged, "HUD emergency kill-switch records audit entry")

    // WindowManagementService excludes Sherman St PID & hard-blocks quitting Sherman St / Finder
    let windowList = await MainActor.run {
        WindowManagementService.listWindows(
            appBundleID: nil,
            includeMinimized: true,
            virtualDisplayID: nil,
            virtualDisplayBounds: nil,
            sensitivePolicy: SupervisedGUISensitiveAppPolicy()
        )
    }
    check(!windowList.contains(where: { $0.pid == ownPID }), "WindowManagementService excludes Sherman St's own PID")
    let finderQuitBlocked = await MainActor.run {
        if case .failure = WindowManagementService.validateQuitTarget(bundleIdentifier: "com.apple.finder", profile: nil, allowlistStore: AppAllowlistStore.shared) {
            return true
        }
        return false
    }
    check(finderQuitBlocked, "WindowManagementService hard-blocks quitting Finder")

    // clipboard.read(scope: 'host') escalates for explicit one-use local approval even inside active session
    _ = authority.startLocalGUISession(duration: .fiveMinutes, now: Date())
    let scopedProfileStore = await MainActor.run {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("shermanst-clip-\(UUID().uuidString.lowercased())", isDirectory: true)
        let s = ScopedProfileStore(baseDirectoryURL: dir, migrateLegacyDefaults: false)
        s.applyPreset(.fullSupervisedDesktop, to: ProfileScopeID(connectionID: .genericDefault, targetID: .localMac))
        return s
    }
    let clipDispatcher = CanonicalToolDispatcher(
        authority: authority,
        mountedVolumeService: nil,
        approvalCenterModel: approvalModel,
        activityLog: activityLog,
        hudController: hud,
        scopedProfileStore: scopedProfileStore
    )
    let declineTask = Task { @MainActor in
        for _ in 0..<40 {
            if let ch = approvalModel.pendingChallenges.first {
                await approvalModel.decline(challengeID: ch.id)
                return true
            }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        return false
    }
    let hostClipReq: [String: Any] = [
        "jsonrpc": "2.0",
        "id": "clip-host-1",
        "method": "tools/call",
        "params": [
            "_meta": [
                "io.modelcontextprotocol/protocolVersion": CanonicalMCPRequestAdmission.protocolVersion,
                "io.modelcontextprotocol/clientCapabilities": [String: Any]()
            ],
            "name": "clipboard.read",
            "arguments": ["scope": "host"]
        ]
    ]
    let hostClipData = (try? JSONSerialization.data(withJSONObject: hostClipReq)) ?? Data()
    let hostClipResp = await clipDispatcher.dispatchRawToolCall(hostClipData, transport: .localStdio, connectionID: .genericDefault)
    let declinedChallenge = await declineTask.value
    check(declinedChallenge && hostClipResp.status == "tool_error", "clipboard.read(scope:'host') escalates for explicit local approval and fails closed on decline")
    _ = authority.revokeGUISession()

    if failures.isEmpty {
        return "PASS: \(passed) GUI supervision policy checks"
    }
    return "FAIL: \(failures.count) GUI supervision policy checks failed: \(failures.joined(separator: "; "))"
}

func runConfigurableAppsAndTerminalChecks() async -> String {
    var passed = 0
    var failures: [String] = []
    func check(_ condition: Bool, _ name: String) {
        if condition { passed += 1 } else { failures.append(name) }
    }

    // 1. Configurable AppAllowlistStore
    let appSuite = "local.shermanst.app-allowlist.\(UUID().uuidString)"
    if let defaults = UserDefaults(suiteName: appSuite) {
        defer { defaults.removePersistentDomain(forName: appSuite) }
        let store = AppAllowlistStore(defaults: defaults)
        check(store.allowedBundleIdentifiers() == AppAllowlistStore.defaultAllowedBundleIdentifiers,
              "AppAllowlistStore defaults to Finder, TextEdit, Preview, Terminal")
        check(store.isAllowed(bundleIdentifier: "com.apple.finder"), "Finder allowed by default")
        check(!store.isAllowed(bundleIdentifier: "com.apple.Safari"), "Safari not allowed by default")
        check(!store.addBundleIdentifier("not a bundle id"), "malformed bundle ID rejected")
        check(store.addBundleIdentifier("com.apple.Safari"), "valid Safari bundle ID added")
        check(store.isAllowed(bundleIdentifier: "com.apple.Safari"), "added Safari bundle ID allowed")
        check(store.isAllowed(bundleIdentifier: "COM.APPLE.SAFARI"), "bundle allowlist lookup is case-insensitive")
        store.removeBundleIdentifier("com.apple.Safari")
        check(!store.isAllowed(bundleIdentifier: "com.apple.Safari"), "removed Safari bundle ID disallowed")
        store.removeBundleIdentifier("com.apple.finder")
        store.resetAllowlistToDefaults()
        check(store.allowedBundleIdentifiers() == AppAllowlistStore.defaultAllowedBundleIdentifiers,
              "resetAllowlistToDefaults restores default 4 apps")
    } else {
        check(false, "ephemeral UserDefaults suite created for app allowlist checks")
    }

    // 2. TerminalExecutionPolicy (.zshenv + opt-in SSH_AUTH_SOCK + secret scrubbing)
    let termSuite = "local.shermanst.term-policy.\(UUID().uuidString)"
    if let defaults = UserDefaults(suiteName: termSuite) {
        defer { defaults.removePersistentDomain(forName: termSuite) }
        check(TerminalExecutionPolicy.startupMode(defaults: defaults) == .clean,
              "terminal startup mode defaults to clean (-f)")
        check(TerminalExecutionPolicy.zshArguments(for: "pwd", defaults: defaults) == ["-f", "-c", "pwd"],
              "default zsh arguments include -f")

        defaults.set(true, forKey: TerminalExecutionPolicy.loadUserZshStartupFilesKey)
        check(TerminalExecutionPolicy.startupMode(defaults: defaults) == .userZshEnvironment,
              "enabled .zshenv toggle switches startup mode")
        check(TerminalExecutionPolicy.zshArguments(for: "pwd", defaults: defaults) == ["-c", "unset SSH_AUTH_SOCK\npwd"],
              "enabled .zshenv with SSH forwarding OFF omits -f and unsets SSH_AUTH_SOCK before command")

        let fakeHostEnv = [
            "SSH_AUTH_SOCK": "/private/tmp/com.apple.launchd.abc/Listeners",
            "OPENAI_API_KEY": "sk-test-must-never-leak",
            "CONTROL_PLANE_API_KEY": "cp-test-must-never-leak"
        ]
        let defaultEnv = TerminalExecutionPolicy.buildSubprocessEnvironment(
            homeDirectory: "/Users/tester",
            isolatedTempDirectory: "/private/tmp/isolated",
            defaults: defaults,
            hostEnvironment: fakeHostEnv
        )
        check(defaultEnv["SSH_AUTH_SOCK"] == nil, "SSH_AUTH_SOCK is scrubbed when forwarding is OFF even if .zshenv is ON")
        check(defaultEnv["OPENAI_API_KEY"] == nil && defaultEnv["CONTROL_PLANE_API_KEY"] == nil,
              "API keys are scrubbed in default env")

        defaults.set(true, forKey: TerminalExecutionPolicy.forwardSSHAgentSocketKey)
        check(TerminalExecutionPolicy.zshArguments(for: "pwd", defaults: defaults) == ["-c", "pwd"],
              "enabled .zshenv with SSH forwarding ON preserves clean -c command without unset")
        let forwardedEnv = TerminalExecutionPolicy.buildSubprocessEnvironment(
            homeDirectory: "/Users/tester",
            isolatedTempDirectory: "/private/tmp/isolated",
            defaults: defaults,
            hostEnvironment: fakeHostEnv
        )
        check(forwardedEnv["SSH_AUTH_SOCK"] == "/private/tmp/com.apple.launchd.abc/Listeners",
              "opt-in SSH_AUTH_SOCK forwards absolute socket path when enabled")
        check(forwardedEnv["OPENAI_API_KEY"] == nil && forwardedEnv["CONTROL_PLANE_API_KEY"] == nil,
              "API keys remain scrubbed even when SSH_AUTH_SOCK forwarding is enabled")

        let relativeSockEnv = TerminalExecutionPolicy.buildSubprocessEnvironment(
            homeDirectory: "/Users/tester",
            isolatedTempDirectory: "/private/tmp/isolated",
            defaults: defaults,
            hostEnvironment: ["SSH_AUTH_SOCK": "relative/socket.sock"]
        )
        check(relativeSockEnv["SSH_AUTH_SOCK"] == nil,
              "relative SSH_AUTH_SOCK path is rejected")
    } else {
        check(false, "ephemeral UserDefaults suite created for terminal policy checks")
    }

    // 3. Tunnel ID key unification & LiveTerminalSessionModel
    check(ControlPlaneConnectionManager.savedTunnelIDKey == "connection.tunnelID",
          "ControlPlaneConnectionManager uses unified connection.tunnelID key")
    let liveTerm = await MainActor.run { LiveTerminalSessionModel() }
    await MainActor.run {
        liveTerm.begin(command: "echo hi", workingDirectory: "/tmp") {}
        liveTerm.appendStdout("hi\n")
        liveTerm.finish(exitCode: 0, truncated: false)
    }
    let termText = await MainActor.run { liveTerm.stdoutText }
    let termExit = await MainActor.run { liveTerm.exitCode }
    check(termText == "hi\n" && termExit == 0, "LiveTerminalSessionModel captures stdout and exit code")

    // 4. Pass 4: Post-approval GUI target reinspection, legacy op allowlist, peer helper check, CDP WS check
    let baselineTarget = CanonicalToolDispatcher.ApprovedGUITargetSnapshot(
        targetIDRaw: "localMac:host",
        isRemoteTarget: false,
        targetDescription: "TextEdit",
        appIdentifier: "com.apple.TextEdit",
        appName: "TextEdit",
        appPID: 1001,
        windowTitle: "Notes.txt",
        frontmostBundleID: "com.apple.TextEdit",
        frontmostPID: 1001,
        wasSensitiveApp: false
    )
    check(CanonicalToolDispatcher.ApprovedGUITargetSnapshot.driftReason(approved: baselineTarget, current: baselineTarget) == nil,
          "unchanged GUI target passes post-approval reinspection")
    let swappedApp = CanonicalToolDispatcher.ApprovedGUITargetSnapshot(
        targetIDRaw: "localMac:host",
        isRemoteTarget: false,
        targetDescription: "Terminal",
        appIdentifier: "com.apple.Terminal",
        appName: "Terminal",
        appPID: 2002,
        windowTitle: "Notes.txt",
        frontmostBundleID: "com.apple.Terminal",
        frontmostPID: 2002,
        wasSensitiveApp: false
    )
    check(CanonicalToolDispatcher.ApprovedGUITargetSnapshot.driftReason(approved: baselineTarget, current: swappedApp) != nil,
          "swapped app aborts GUI action after approval")
    let swappedWindow = CanonicalToolDispatcher.ApprovedGUITargetSnapshot(
        targetIDRaw: "localMac:host",
        isRemoteTarget: false,
        targetDescription: "TextEdit",
        appIdentifier: "com.apple.TextEdit",
        appName: "TextEdit",
        appPID: 1001,
        windowTitle: "Secrets.txt",
        frontmostBundleID: "com.apple.TextEdit",
        frontmostPID: 1001,
        wasSensitiveApp: false
    )
    check(CanonicalToolDispatcher.ApprovedGUITargetSnapshot.driftReason(approved: baselineTarget, current: swappedWindow) != nil,
          "changed window title aborts GUI action after approval")
    let becameSensitive = CanonicalToolDispatcher.ApprovedGUITargetSnapshot(
        targetIDRaw: "localMac:host",
        isRemoteTarget: false,
        targetDescription: "TextEdit",
        appIdentifier: "com.apple.TextEdit",
        appName: "TextEdit",
        appPID: 1001,
        windowTitle: "Notes.txt",
        frontmostBundleID: "com.apple.TextEdit",
        frontmostPID: 1001,
        wasSensitiveApp: true
    )
    check(CanonicalToolDispatcher.ApprovedGUITargetSnapshot.driftReason(approved: baselineTarget, current: becameSensitive) != nil,
          "newly sensitive app aborts GUI action after approval")

    let trashPayload = #"{"params":{"name":"file.move_to_trash"}}"#.data(using: .utf8)!
    let permDelPayload = #"{"params":{"name":"file.permanent_delete"}}"#.data(using: .utf8)!
    let unknownPayload = #"{"params":{"name":"evil.unlisted_op"}}"#.data(using: .utf8)!
    check(DarwinTunnelPeerAdmissionSession.isAllowedLegacyCatalogOperation(in: trashPayload),
          "legacy bypass allows file.move_to_trash")
    check(!DarwinTunnelPeerAdmissionSession.isAllowedLegacyCatalogOperation(in: permDelPayload),
          "legacy bypass rejects file.permanent_delete")
    check(!DarwinTunnelPeerAdmissionSession.isAllowedLegacyCatalogOperation(in: unknownPayload),
          "legacy bypass rejects unknown operations")

    check(!DarwinLocalMCPPeerListener.isTrustedMCPHelperPath("/usr/bin/python3"),
          "non-MCP helper executable is rejected for clientIdentity")
    check(!DarwinLocalMCPPeerListener.isTrustedMCPHelperPath("/tmp/evil/ShermanStMCPServer"),
          "spoofed ShermanStMCPServer path is rejected for clientIdentity")

    check(BrowserDOMBridgeService.isAllowedLoopbackCDPWebSocketURL("ws://127.0.0.1:9222/devtools/page/ABC", expectedPort: 9222),
          "loopback CDP ws URL on expected port is allowed")
    check(!BrowserDOMBridgeService.isAllowedLoopbackCDPWebSocketURL("ws://evil.example:9222/devtools/page/ABC", expectedPort: 9222),
          "non-loopback CDP ws URL is rejected")
    check(!BrowserDOMBridgeService.isAllowedLoopbackCDPWebSocketURL("ws://127.0.0.1:9999/devtools/page/ABC", expectedPort: 9222),
          "mismatched-port CDP ws URL is rejected")
    check(!BrowserDOMBridgeService.isAllowedLoopbackCDPWebSocketURL("wss://127.0.0.1:9222/devtools/page/ABC", expectedPort: 9222),
          "non-ws CDP scheme is rejected")
    check(!BrowserDOMBridgeService.isAllowedLoopbackCDPWebSocketURL("ws://user:pass@127.0.0.1:9222/devtools/page/ABC", expectedPort: 9222),
          "userinfo CDP ws URL is rejected")

    if failures.isEmpty {
        return "PASS: \(passed) configurable apps & terminal policy checks"
    }
    return "FAIL: \(failures.count) configurable apps & terminal policy checks failed: \(failures.joined(separator: "; "))"
}
#endif
