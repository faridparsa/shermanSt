import Foundation
import ShermanStCore

func runSupervisedGUISessionChecks() async -> Int {
    var checks = 0
    func check(_ condition: Bool, _ message: String) {
        require(condition, message)
        checks += 1
    }

    let now = Date(timeIntervalSince1970: 1_800_000_000)

    // 1. Duration presets
    check(SupervisedGUISessionDuration.perCommand.rawValue == 0, "Per-command GUI duration equals 0 seconds")
    check(!SupervisedGUISessionDuration.perCommand.isSessionModeEnabled, "Per-command GUI duration disables session mode")
    check(SupervisedGUISessionDuration.fiveMinutes.rawValue == 300, "5-minute duration equals 300 seconds")
    check(SupervisedGUISessionDuration.tenMinutes.rawValue == 600, "10-minute duration equals 600 seconds")
    check(SupervisedGUISessionDuration.fifteenMinutes.rawValue == 900, "15-minute duration equals 900 seconds")
    check(SupervisedGUISessionDuration.thirtyMinutes.rawValue == 1800, "30-minute duration equals 1800 seconds")
    check(SupervisedGUISessionDuration.sixtyMinutes.rawValue == 3600, "60-minute duration equals 3600 seconds")
    check(
        SupervisedGUISessionDuration.allCases.count == 6,
        "SupervisedGUISessionDuration exposes all 6 parity options"
    )

    // 2. CanonicalCommitAuthority hybrid session lifecycle
    let authority = CanonicalCommitAuthority()
    check(authority.guiSessionSnapshot(now: now) == nil, "no GUI session is active initially")

    let perActionDecision = authority.evaluateGUIOperation(
        antiSelfApprovalHit: nil,
        destructiveReason: nil,
        sensitiveAppReason: nil,
        requestedSessionDuration: .perCommand,
        now: now
    )
    if case let .requirePerActionApproval(reason) = perActionDecision {
        check(reason.contains("Per-command"), "Per-command GUI duration escalates directly to individual per-action approval")
    } else {
        require(false, "Expected requirePerActionApproval when GUI duration is .perCommand")
    }

    let initialDecision = authority.evaluateGUIOperation(
        antiSelfApprovalHit: nil,
        destructiveReason: nil,
        sensitiveAppReason: nil,
        requestedSessionDuration: .tenMinutes,
        now: now
    )
    check(initialDecision == .requireSessionApproval(durationSeconds: 600),
          "GUI operation without active session requires session approval")

    // Issue and atomically start approved session
    let binding = ApprovalBinding.supervisedGUISession(
        durationSeconds: 600,
        triggerSummary: "screen.capture on Desktop",
        requestFingerprint: "session-fp-1"
    )
    let requirement = ApprovalRequirement.supervisedGUISession(durationSeconds: 600)
    let challenge = ApprovalChallenge(
        id: "gui-session-1",
        requestID: "req-gui-1",
        requirement: requirement,
        binding: binding,
        issuedAt: now,
        expiresAt: now.addingTimeInterval(60)
    )
    check(authority.issueApproval(challenge, now: now), "supervised GUI session approval challenge issues")
    check(
        authority.startApprovedGUISession(
            approvalID: challenge.id,
            requestID: challenge.requestID,
            binding: binding,
            duration: .tenMinutes,
            now: now
        ) == nil,
        "unapproved session challenge cannot start a GUI session"
    )
    check(authority.approveLocally(id: challenge.id, requestID: challenge.requestID, binding: binding, now: now),
          "local user approves supervised GUI session challenge")
    check(
        authority.startApprovedGUISession(
            approvalID: challenge.id,
            requestID: challenge.requestID,
            binding: binding,
            duration: .fifteenMinutes,
            now: now
        ) == nil,
        "duration mismatch cannot hijack approved GUI session"
    )
    let started = authority.startApprovedGUISession(
        approvalID: challenge.id,
        requestID: challenge.requestID,
        binding: binding,
        duration: .tenMinutes,
        now: now
    )
    check(started != nil && started?.isActiveAndUnpaused(at: now) == true,
          "approved session challenge atomically starts time-boxed in-memory session")
    check(
        authority.startApprovedGUISession(
            approvalID: challenge.id,
            requestID: challenge.requestID,
            binding: binding,
            duration: .tenMinutes,
            now: now
        ) == nil,
        "session approval challenge is strictly one-use"
    )

    // Active session allows routine GUI operations
    if case let .allow(sessionID) = authority.evaluateGUIOperation(
        antiSelfApprovalHit: nil,
        destructiveReason: nil,
        sensitiveAppReason: nil,
        now: now.addingTimeInterval(30)
    ) {
        check(sessionID == started?.sessionID, "routine GUI operation allowed under active session")
    } else {
        check(false, "routine GUI operation allowed under active session")
    }

    // Pause / Resume / Expiration / Kill-Switch
    check(authority.pauseGUISession(now: now.addingTimeInterval(35)), "active GUI session can be paused")
    check(
        authority.evaluateGUIOperation(
            antiSelfApprovalHit: nil,
            destructiveReason: nil,
            sensitiveAppReason: nil,
            now: now.addingTimeInterval(36)
        ) == .sessionPaused,
        "paused GUI session blocks routine GUI actuation"
    )
    check(authority.resumeGUISession(now: now.addingTimeInterval(40)), "paused GUI session can be resumed")
    if case .allow = authority.evaluateGUIOperation(
        antiSelfApprovalHit: nil,
        destructiveReason: nil,
        sensitiveAppReason: nil,
        now: now.addingTimeInterval(41)
    ) {
        check(true, "resumed GUI session allows routine actuation again")
    } else {
        check(false, "resumed GUI session allows routine actuation again")
    }

    // Expiration at exact boundary
    check(authority.guiSessionSnapshot(now: now.addingTimeInterval(600)) == nil,
          "supervised GUI session expires automatically at expiry instant")
    check(
        authority.evaluateGUIOperation(
            antiSelfApprovalHit: nil,
            destructiveReason: nil,
            sensitiveAppReason: nil,
            requestedSessionDuration: .fiveMinutes,
            now: now.addingTimeInterval(601)
        ) == .requireSessionApproval(durationSeconds: 300),
        "expired GUI session requires fresh session approval"
    )

    // Restart session locally, then test Anti-Self-Approval + Escalations + Kill-switch
    let localSession = authority.startLocalGUISession(duration: .fiveMinutes, now: now)
    check(localSession.isActiveAndUnpaused(at: now), "local session starts cleanly")

    // 3. Mandatory Anti-Self-Approval Invariant (Hard Block even during active session!)
    let ownBundle = "local.shermanst.app"
    let ownPID: Int32 = 4242
    let ownPIDTarget = AntiSelfApprovalTarget(bundleIdentifier: "com.other.app", processIdentifier: ownPID, processName: "Helper")
    let ownPIDReason = AntiSelfApprovalEvaluator.blockReason(for: ownPIDTarget, ownBundleIdentifier: ownBundle, ownPID: ownPID)
    check(ownPIDReason != nil, "Anti-Self-Approval blocks own PID")
    if case .hardBlocked = authority.evaluateGUIOperation(
        antiSelfApprovalHit: ownPIDReason,
        destructiveReason: nil,
        sensitiveAppReason: nil,
        now: now
    ) {
        check(true, "own PID hard-blocks even when GUI session is active")
    } else {
        check(false, "own PID hard-blocks even when GUI session is active")
    }

    let ownBundleTarget = AntiSelfApprovalTarget(bundleIdentifier: "LOCAL.SHERMANST.APP", processIdentifier: 9999, processName: "Sherman St")
    check(AntiSelfApprovalEvaluator.blockReason(for: ownBundleTarget, ownBundleIdentifier: ownBundle, ownPID: ownPID) != nil,
          "Anti-Self-Approval blocks own bundle identifier case-insensitively")

    for sysBundle in [
        "com.apple.SecurityAgent",
        "com.apple.CoreServices.UIAgent",
        "com.apple.UserNotificationCenter",
        "com.apple.LocalAuthentication.UIAgent"
    ] {
        let target = AntiSelfApprovalTarget(bundleIdentifier: sysBundle, processIdentifier: 8888, processName: nil)
        check(AntiSelfApprovalEvaluator.blockReason(for: target, ownBundleIdentifier: ownBundle, ownPID: ownPID) != nil,
              "Anti-Self-Approval blocks system prompt bundle \(sysBundle)")
    }
    let secAgentByName = AntiSelfApprovalTarget(bundleIdentifier: nil, processIdentifier: 7777, processName: "SecurityAgent")
    check(AntiSelfApprovalEvaluator.blockReason(for: secAgentByName, ownBundleIdentifier: ownBundle, ownPID: ownPID) != nil,
          "Anti-Self-Approval blocks SecurityAgent by process name")

    let benignTarget = AntiSelfApprovalTarget(bundleIdentifier: "com.apple.Safari", processIdentifier: 5555, processName: "Safari", windowTitle: "Swift Documentation")
    check(AntiSelfApprovalEvaluator.blockReason(for: benignTarget, ownBundleIdentifier: ownBundle, ownPID: ownPID) == nil,
          "Anti-Self-Approval allows benign third-party apps")

    // 4. Destructive Shortcut Classification & Escalation
    for combo in [
        ["cmd", "q"],
        ["⌘", "⌫"],
        ["cmd", "shift", "backspace"],
        ["cmd", "alt", "escape"],
        ["ctrl", "cmd", "q"],
        ["cmd", "shift", "q"],
        ["cmd", "shift", "escape"]
    ] {
        let reason = GUIDestructiveShortcutClassifier.destructiveReason(for: combo)
        check(reason != nil, "destructive shortcut \(combo.joined(separator: "+")) is escalated")
        if case .requirePerActionApproval = authority.evaluateGUIOperation(
            antiSelfApprovalHit: nil,
            destructiveReason: reason,
            sensitiveAppReason: nil,
            now: now
        ) {
            check(true, "destructive shortcut escalates even during active GUI session")
        } else {
            check(false, "destructive shortcut escalates even during active GUI session")
        }
    }
    for benignCombo in [["cmd", "l"], ["cmd", "c"], ["return"], ["escape"]] {
        check(GUIDestructiveShortcutClassifier.destructiveReason(for: benignCombo) == nil,
              "benign shortcut \(benignCombo.joined(separator: "+")) does not escalate")
    }

    // 5. Sensitive-App Policy Escalation
    let sensitivePolicy = SupervisedGUISensitiveAppPolicy()
    for sensitiveBundle in ["com.apple.keychainaccess", "com.1password.1password", "com.bitwarden.desktop"] {
        let target = AntiSelfApprovalTarget(bundleIdentifier: sensitiveBundle, processIdentifier: 6001)
        let reason = sensitivePolicy.escalationReason(for: target)
        check(reason != nil, "sensitive app \(sensitiveBundle) triggers per-action escalation")
        if case .requirePerActionApproval = authority.evaluateGUIOperation(
            antiSelfApprovalHit: nil,
            destructiveReason: nil,
            sensitiveAppReason: reason,
            now: now
        ) {
            check(true, "sensitive app escalates even during active GUI session")
        } else {
            check(false, "sensitive app escalates even during active GUI session")
        }
    }
    let sysPrefsPrivacy = AntiSelfApprovalTarget(bundleIdentifier: "com.apple.systempreferences", processIdentifier: 6002, windowTitle: "Privacy & Security")
    check(sensitivePolicy.escalationReason(for: sysPrefsPrivacy) != nil,
          "System Settings Privacy & Security triggers per-action escalation")
    let bankingWindow = AntiSelfApprovalTarget(bundleIdentifier: "com.apple.Safari", processIdentifier: 6003, windowTitle: "Acme Online Banking - Sign In")
    check(sensitivePolicy.escalationReason(for: bankingWindow) != nil,
          "banking window title triggers per-action escalation")
    check(sensitivePolicy.escalationReason(for: benignTarget) == nil,
          "benign app and window title do not escalate")

    // 6. Emergency Kill-Switch / Stop Session revokes active session AND pending GUI challenges
    let pendingAction = ApprovalChallenge(
        id: "gui-pending-action",
        requestID: "req-gui-pending",
        requirement: .guiAction(summary: "Confirm Quit"),
        binding: .guiAction(action: "gui.hotkey [cmd+q]", targetSummary: "Safari", requestFingerprint: "fp-pending"),
        issuedAt: now,
        expiresAt: now.addingTimeInterval(60)
    )
    check(authority.issueApproval(pendingAction, now: now), "pending GUI escalation challenge issues")
    check(authority.revokeGUISession(), "revokeGUISession succeeds")
    check(authority.guiSessionSnapshot(now: now) == nil, "revokeGUISession clears active session")
    check(!authority.approveLocally(id: pendingAction.id, requestID: pendingAction.requestID, binding: pendingAction.binding, now: now),
          "revokeGUISession invalidates pending GUI challenges")

    // 7. OneUseApprovalLedger well-formedness for GUI bindings
    let ledger = OneUseApprovalLedger()
    let badSession = ApprovalChallenge(
        id: "bad-session",
        requestID: "req-bad-session",
        requirement: .supervisedGUISession(durationSeconds: 300),
        binding: .supervisedGUISession(durationSeconds: 600, triggerSummary: "click", requestFingerprint: "fp"),
        issuedAt: now,
        expiresAt: now.addingTimeInterval(60)
    )
    check(!(await ledger.issue(badSession)), "ledger rejects mismatched GUI session duration requirement/binding")
    let badAction = ApprovalChallenge(
        id: "bad-action",
        requestID: "req-bad-action",
        requirement: .guiAction(summary: "Confirm"),
        binding: .guiAction(action: " ", targetSummary: "Safari", requestFingerprint: "fp"),
        issuedAt: now,
        expiresAt: now.addingTimeInterval(60)
    )
    check(!(await ledger.issue(badAction)), "ledger rejects blank GUI action summary")

    // 8. Per-Session Action Budget Guardrail
    check(SupervisedGUIActionBudget.unlimited.limitCount == nil, "unlimited budget returns nil limitCount")
    check(SupervisedGUIActionBudget.fifteen.limitCount == 15, "fifteen budget equals 15 actions")
    check(SupervisedGUIActionBudget.thirty.limitCount == 30, "thirty budget equals 30 actions")
    check(SupervisedGUIActionBudget.fifty.limitCount == 50, "fifty budget equals 50 actions")

    let budgetAuthority = CanonicalCommitAuthority()
    let budgetedSession = budgetAuthority.startLocalGUISession(
        duration: .tenMinutes,
        actionBudget: 3,
        now: now
    )
    check(budgetedSession.actionBudget == 3 && budgetedSession.actionCount == 0,
          "local GUI session starts with actionCount=0 and budget=3")

    for step in 1...3 {
        let decision = budgetAuthority.evaluateGUIOperation(
            antiSelfApprovalHit: nil,
            destructiveReason: nil,
            sensitiveAppReason: nil,
            actionBudgetLimit: 3,
            consumeActionBudget: true,
            now: now.addingTimeInterval(Double(step))
        )
        check(decision == .allow(sessionID: budgetedSession.sessionID),
              "budgeted GUI operation \(step) of 3 is allowed")
    }

    let exhaustedDecision = budgetAuthority.evaluateGUIOperation(
        antiSelfApprovalHit: nil,
        destructiveReason: nil,
        sensitiveAppReason: nil,
        actionBudgetLimit: 3,
        consumeActionBudget: true,
        now: now.addingTimeInterval(4)
    )
    check(exhaustedDecision == .actionBudgetExhausted(count: 3, limit: 3),
          "4th consecutive GUI action hits actionBudgetExhausted(count: 3, limit: 3) and auto-pauses")
    check(budgetAuthority.guiSessionSnapshot(now: now.addingTimeInterval(4))?.isPaused == true,
          "authority session snapshot is auto-paused after exhausting action budget")

    check(budgetAuthority.resumeGUISession(resetActionCount: false, now: now.addingTimeInterval(5)),
          "resuming without reset returns true")
    check(budgetAuthority.guiSessionSnapshot(now: now.addingTimeInterval(5))?.actionCount == 3,
          "resuming without reset preserves action count (used for human takeover hand-back)")

    check(budgetAuthority.resumeGUISession(resetActionCount: true, now: now.addingTimeInterval(6)),
          "resuming with reset returns true")
    let freshWindowSnapshot = budgetAuthority.guiSessionSnapshot(now: now.addingTimeInterval(6))
    check(freshWindowSnapshot?.actionCount == 0 && freshWindowSnapshot?.isPaused == false,
          "resuming with resetActionCount=true resets action count and grants a fresh window")
    let postResetDecision = budgetAuthority.evaluateGUIOperation(
        antiSelfApprovalHit: nil,
        destructiveReason: nil,
        sensitiveAppReason: nil,
        actionBudgetLimit: 3,
        consumeActionBudget: true,
        now: now.addingTimeInterval(7)
    )
    check(postResetDecision == .allow(sessionID: budgetedSession.sessionID),
          "GUI action after budget reset is allowed again")

    // 9. startApprovedGUISession off-by-one fix (actionCount = 1), pauseReason, & strict post-auto-pause enforcement
    let f24Authority = CanonicalCommitAuthority()
    let f24Binding = ApprovalBinding.supervisedGUISession(
        durationSeconds: 600,
        triggerSummary: "screen.capture",
        requestFingerprint: "f24-budget-fp"
    )
    let f24Challenge = ApprovalChallenge(
        id: "f24-session-1",
        requestID: "f24-req-1",
        requirement: .supervisedGUISession(durationSeconds: 600),
        binding: f24Binding,
        issuedAt: now,
        expiresAt: now.addingTimeInterval(60)
    )
    check(f24Authority.issueApproval(f24Challenge, now: now), "approved budget session challenge issues")
    check(f24Authority.approveLocally(id: f24Challenge.id, requestID: f24Challenge.requestID, binding: f24Binding, now: now),
          "local approval succeeds for budgeted GUI session")
    let f24Started = f24Authority.startApprovedGUISession(
        approvalID: f24Challenge.id,
        requestID: f24Challenge.requestID,
        binding: f24Binding,
        duration: .tenMinutes,
        actionBudget: 15,
        now: now
    )
    check(
        f24Started?.actionCount == 1 && f24Started?.isPaused == false && f24Started?.pauseReason == nil,
        "startApprovedGUISession counts triggering GUI action as 1/N (fixes off-by-one)"
    )

    // Actions 2...15 succeed (actionCount reaches 15)
    for step in 2...15 {
        let d = f24Authority.evaluateGUIOperation(
            antiSelfApprovalHit: nil,
            destructiveReason: nil,
            sensitiveAppReason: nil,
            actionBudgetLimit: 15,
            consumeActionBudget: true,
            now: now.addingTimeInterval(Double(step))
        )
        check(d == .allow(sessionID: f24Started!.sessionID), "approved GUI action \(step)/15 allowed")
    }
    check(f24Authority.guiSessionSnapshot(now: now.addingTimeInterval(15))?.actionCount == 15,
          "actionCount equals exact budget limit 15 after 15th action")

    // Action 16 exhausts budget and atomically pauses with .budgetExhausted
    let f24Exhausted = f24Authority.evaluateGUIOperation(
        antiSelfApprovalHit: nil,
        destructiveReason: nil,
        sensitiveAppReason: nil,
        actionBudgetLimit: 15,
        consumeActionBudget: true,
        now: now.addingTimeInterval(16)
    )
    check(f24Exhausted == .actionBudgetExhausted(count: 15, limit: 15),
          "16th action returns actionBudgetExhausted(count: 15, limit: 15)")
    let f24PausedSnap = f24Authority.guiSessionSnapshot(now: now.addingTimeInterval(16))
    check(
        f24PausedSnap?.isPaused == true && f24PausedSnap?.pauseReason == .budgetExhausted && f24PausedSnap?.actionCount == 15,
        "exhausted GUI session sets isPaused=true and pauseReason=.budgetExhausted"
    )

    // Subsequent calls 17, 18 return .sessionPaused and never execute
    for blockedStep in 17...18 {
        let pausedDecision = f24Authority.evaluateGUIOperation(
            antiSelfApprovalHit: nil,
            destructiveReason: nil,
            sensitiveAppReason: nil,
            actionBudgetLimit: 15,
            consumeActionBudget: true,
            now: now.addingTimeInterval(Double(blockedStep))
        )
        check(pausedDecision == .sessionPaused, "post-exhaustion action \(blockedStep) returns .sessionPaused")
    }
    check(f24Authority.guiSessionSnapshot(now: now.addingTimeInterval(18))?.actionCount == 15,
          "post-exhaustion blocked actions never increment actionCount")

    // Resume with reset grants a fresh 15-action window and clears pauseReason
    check(f24Authority.resumeGUISession(resetActionCount: true, now: now.addingTimeInterval(20)),
          "resumeGUISession(resetActionCount: true) succeeds")
    let f24Resumed = f24Authority.guiSessionSnapshot(now: now.addingTimeInterval(20))
    check(
        f24Resumed?.actionCount == 0 && f24Resumed?.isPaused == false && f24Resumed?.pauseReason == nil,
        "resumed GUI session clears actionCount and pauseReason"
    )
    for freshStep in 1...15 {
        let freshAllowed = f24Authority.evaluateGUIOperation(
            antiSelfApprovalHit: nil,
            destructiveReason: nil,
            sensitiveAppReason: nil,
            actionBudgetLimit: 15,
            consumeActionBudget: true,
            now: now.addingTimeInterval(Double(20 + freshStep))
        )
        check(freshAllowed == .allow(sessionID: f24Started!.sessionID), "post-reset action \(freshStep)/15 allowed")
    }
    let secondExhaustion = f24Authority.evaluateGUIOperation(
        antiSelfApprovalHit: nil,
        destructiveReason: nil,
        sensitiveAppReason: nil,
        actionBudgetLimit: 15,
        consumeActionBudget: true,
        now: now.addingTimeInterval(36)
    )
    check(secondExhaustion == .actionBudgetExhausted(count: 15, limit: 15),
          "fresh 15-action window enforces exact limit again on action 16")

    // 9. AS-04 Custom Numeric Durations (Minutes/Hours/Days) & Custom Budgets in Authority
    check(SupervisedDurationUnit.seconds(for: 2, unit: .hours) == 7200, "2 hours converts to 7200 seconds")
    check(SupervisedDurationUnit.seconds(for: 1, unit: .days) == 86_400, "1 day converts to 86400 seconds")
    check(SupervisedDurationUnit.seconds(for: 999, unit: .days) == SupervisedDurationUnit.maximumDurationSeconds,
          "duration clamps to 30 days maximum")
    let decHours = SupervisedDurationUnit.decompose(seconds: 7200)
    check(decHours.value == 2 && decHours.unit == .hours, "7200 seconds decomposes to 2 hours")
    let decDays = SupervisedDurationUnit.decompose(seconds: 86_400)
    check(decDays.value == 1 && decDays.unit == .days, "86400 seconds decomposes to 1 day")
    check(SupervisedDurationUnit.formatLongDuration(seconds: 7200) == "2 hours", "7200 seconds formats as 2 hours")
    check(SupervisedDurationUnit.formatCompactDuration(seconds: 86_400) == "1d", "86400 seconds compacts to 1d")

    let customAuthority = CanonicalCommitAuthority()
    let guiDecision = customAuthority.evaluateGUIOperation(
        antiSelfApprovalHit: nil,
        destructiveReason: nil,
        sensitiveAppReason: nil,
        requestedDurationSeconds: 7200,
        actionBudgetLimit: 40,
        now: now
    )
    check(guiDecision == .requireSessionApproval(durationSeconds: 7200),
          "evaluateGUIOperation requests custom 7200s GUI session")
    let guiChallenge = ApprovalChallenge(
        id: "custom-gui-2h",
        requestID: "req-custom-gui-2h",
        requirement: .supervisedGUISession(durationSeconds: 7200),
        binding: .supervisedGUISession(durationSeconds: 7200, triggerSummary: "click", requestFingerprint: "fp-gui-2h"),
        issuedAt: now,
        expiresAt: now.addingTimeInterval(60)
    )
    check(customAuthority.issueApproval(guiChallenge, now: now), "custom 7200s GUI approval issues")
    check(customAuthority.approveLocally(id: guiChallenge.id, requestID: guiChallenge.requestID, binding: guiChallenge.binding, now: now),
          "custom 7200s GUI approval approves locally")
    let startedGUI2h = customAuthority.startApprovedGUISession(
        approvalID: guiChallenge.id,
        requestID: guiChallenge.requestID,
        binding: guiChallenge.binding,
        durationSeconds: 7200,
        actionBudget: 40,
        now: now
    )
    check(startedGUI2h != nil && startedGUI2h?.actionBudget == 40 && startedGUI2h?.expiresAt == now.addingTimeInterval(7200),
          "startApprovedGUISession preserves custom 7200s expiry and custom 40 action budget")

    let termDecision = customAuthority.evaluateTerminalOperation(
        requestedDurationSeconds: 86_400,
        commandBudgetLimit: 75,
        now: now
    )
    check(termDecision == .requireSessionApproval(durationSeconds: 86_400),
          "evaluateTerminalOperation requests custom 86400s (1 day) terminal session")
    let termChallenge = ApprovalChallenge(
        id: "custom-term-1d",
        requestID: "req-custom-term-1d",
        requirement: .supervisedTerminalSession(durationSeconds: 86_400),
        binding: .supervisedTerminalSession(durationSeconds: 86_400, triggerSummary: "uname -a", requestFingerprint: "fp-term-1d"),
        issuedAt: now,
        expiresAt: now.addingTimeInterval(60)
    )
    check(customAuthority.issueApproval(termChallenge, now: now), "custom 86400s terminal approval issues")
    check(customAuthority.approveLocally(id: termChallenge.id, requestID: termChallenge.requestID, binding: termChallenge.binding, now: now),
          "custom 86400s terminal approval approves locally")
    let startedTerm1d = customAuthority.startApprovedTerminalSession(
        approvalID: termChallenge.id,
        requestID: termChallenge.requestID,
        binding: termChallenge.binding,
        durationSeconds: 86_400,
        commandBudget: 75,
        now: now
    )
    check(startedTerm1d != nil && startedTerm1d?.commandBudget == 75 && startedTerm1d?.expiresAt == now.addingTimeInterval(86_400),
          "startApprovedTerminalSession preserves custom 86400s expiry and custom 75 command budget")

    return checks
}
