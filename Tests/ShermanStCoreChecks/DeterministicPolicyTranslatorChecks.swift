import Foundation
import ShermanStCore

func runDeterministicPolicyTranslatorChecks() -> Int {
    var passed = 0
    func check(_ condition: Bool, _ message: String) {
        require(condition, message)
        passed += 1
    }

    let fixedDate = Date(timeIntervalSince1970: 1_800_000_000)
    let chatGPTConn = ConnectionID.chatGPT(tunnelID: "37bf456e3ff0c949")
    let claudeConn = ConnectionID.claudeDesktopDefault
    let localTarget = TargetID.localMac
    let vdTarget = TargetID.virtualDisplay
    let sshTarget = TargetID.remoteSSH(id: "edge-box")

    // ChatGPT on This Mac starts with Terminal enabled and Unlimited (0) GUI action budget.
    let chatGPTLocalScope = ProfileScopeID(connectionID: chatGPTConn, targetID: localTarget)
    var chatGPTLocalProfile = ScopedConnectionTargetProfile.fromPreset(.fullSupervisedDesktop, for: chatGPTLocalScope, now: fixedDate)
    chatGPTLocalProfile.guiActionBudget = 0 // Unlimited

    // Claude Desktop has screen capture on This Mac and terminal on SSH target.
    let claudeLocalScope = ProfileScopeID(connectionID: claudeConn, targetID: localTarget)
    var claudeLocalProfile = ScopedConnectionTargetProfile.strictDefault(for: claudeLocalScope, now: fixedDate)
    claudeLocalProfile.screenCaptureEnabled = true

    let currentPayload = SettingsBundlePayload(
        appearancePreferences: [
            "atmosphere.isPaused": "false",
            "atmosphere.telemetryReactive": "true",
            "miniHUD.autoHideWhenIdle": "false"
        ],
        profiles: [chatGPTLocalProfile, claudeLocalProfile]
    )

    // Deliberately anchor defaults to a stale SSH target to prove explicit prompt aliases override defaults (NL-07 / NL-09).
    let context = PolicyProposalContext(
        connectionIDs: [chatGPTConn.rawValue, claudeConn.rawValue],
        targetIDs: [localTarget.rawValue, vdTarget.rawValue, sshTarget.rawValue],
        defaultConnectionIDRaw: claudeConn.rawValue,
        defaultTargetIDRaw: sshTarget.rawValue,
        profileSnapshots: [
            PolicyProposalProfileSnapshot(from: chatGPTLocalProfile),
            PolicyProposalProfileSnapshot(from: claudeLocalProfile)
        ],
        connectionDisplayNames: [
            chatGPTConn.rawValue: "ChatGPT",
            claudeConn.rawValue: "Claude Desktop"
        ],
        targetDisplayNames: [
            localTarget.rawValue: "This Mac",
            vdTarget.rawValue: "Virtual Display",
            sshTarget.rawValue: "Edge Box"
        ],
        targetAliases: [
            sshTarget.rawValue: ["edge-box", "ubuntu"]
        ],
        currentAppearancePreferences: currentPayload.appearancePreferences
    )

    // NL-01 & NL-08: Pause Atmosphere globally without leaking stale connection/target scope.
    let nl01 = DeterministicPolicyTranslator.translate(
        request: "Pause the Atmosphere background animation.",
        context: context,
        current: currentPayload
    )
    if case .resolved(let proposal, let domain) = nl01 {
        check(domain == .visualGlobal, "NL-01 classifies as .visualGlobal")
        check(proposal.appearancePreferences["atmosphere.isPaused"] == "true", "NL-01 emits atmosphere.isPaused=true")
        check(proposal.connectionIDRaw == nil && proposal.targetIDRaw == nil, "NL-01 clears connection/target scope")
        let validated = PolicyProposalValidator.validate(proposal: proposal, current: currentPayload, context: context)
        check(validated.isValid && validated.diff.items.count == 1, "NL-01 validates cleanly to 1 cosmetic diff")
        check(!validated.diff.hasPrivilegeExpansions, "NL-01 is never a privilege expansion")
    } else {
        check(false, "NL-01 must resolve deterministically")
    }

    // NL-02: Resume Atmosphere, turn off telemetry reactivity, auto-hide Mini HUD when idle.
    let nl02a = DeterministicPolicyTranslator.translate(request: "Resume the Atmosphere background animation.", context: context, current: currentPayload)
    if case .resolved(let p, let d) = nl02a {
        check(d == .visualGlobal && p.appearancePreferences["atmosphere.isPaused"] == "false", "NL-02a resumes Atmosphere")
    } else {
        check(false, "NL-02a must resolve deterministically")
    }

    let nl02b = DeterministicPolicyTranslator.translate(request: "Turn off telemetry reactivity.", context: context, current: currentPayload)
    if case .resolved(let p, let d) = nl02b {
        check(d == .visualGlobal && p.appearancePreferences["atmosphere.telemetryReactive"] == "false", "NL-02b disables telemetry reactivity")
        check(p.connectionIDRaw == nil && p.targetIDRaw == nil, "NL-02b keeps global scope")
    } else {
        check(false, "NL-02b must resolve deterministically")
    }

    let nl02c = DeterministicPolicyTranslator.translate(request: "Auto-hide Mini HUD when idle.", context: context, current: currentPayload)
    if case .resolved(let p, let d) = nl02c {
        check(d == .visualGlobal && p.appearancePreferences["miniHUD.autoHideWhenIdle"] == "true", "NL-02c auto-hides Mini HUD when idle")
    } else {
        check(false, "NL-02c must resolve deterministically")
    }

    // NL-04 & NL-09: Read-only inspect with case-insensitive alias override (ChatGPT -> chatGPTTunnel:..., This Mac -> localMac:host).
    let nl04 = DeterministicPolicyTranslator.translate(
        request: "What accesses does ChatGPT currently have on This Mac?",
        context: context,
        current: currentPayload
    )
    if case .resolved(let p, let d) = nl04 {
        check(d == .readOnlyInspect, "NL-04 classifies as .readOnlyInspect")
        check(p.connectionIDRaw == chatGPTConn.rawValue, "NL-04 resolves ChatGPT alias")
        check(p.targetIDRaw == localTarget.rawValue, "NL-04 resolves This Mac overriding stale ssh default")
        check((p.answer ?? "").contains("Terminal: Enabled"), "NL-04 reports exact Terminal status")
        check((p.answer ?? "").contains("Screen Capture: Enabled"), "NL-04 reports exact Screen Capture status")
        check((p.answer ?? "").contains("GUI Control: Enabled"), "NL-04 reports exact GUI status")
        let validated = PolicyProposalValidator.validate(proposal: p, current: currentPayload, context: context)
        check(validated.isValid && validated.diff.items.isEmpty, "NL-04 produces zero settings changes")
    } else {
        check(false, "NL-04 must resolve deterministically")
    }

    // NL-05: Follow-up tightening ("Now disable terminal and cap GUI actions at 5.") with context anchored to ChatGPT -> This Mac.
    let chatGPTContext = PolicyProposalContext(
        connectionIDs: context.connectionIDs,
        targetIDs: context.targetIDs,
        defaultConnectionIDRaw: chatGPTConn.rawValue,
        defaultTargetIDRaw: localTarget.rawValue,
        profileSnapshots: context.profileSnapshots,
        connectionDisplayNames: context.connectionDisplayNames,
        targetDisplayNames: context.targetDisplayNames
    )
    let nl05 = DeterministicPolicyTranslator.translate(
        request: "Now disable terminal and cap GUI actions at 5.",
        context: chatGPTContext,
        current: currentPayload
    )
    if case .resolved(let p, let d) = nl05 {
        check(d == .connectionPolicy, "NL-05 classifies as .connectionPolicy")
        check(p.terminalEnabled == false, "NL-05 disables terminal")
        check(p.guiActionBudget == 5, "NL-05 caps GUI actions at 5")
        let validated = PolicyProposalValidator.validate(proposal: p, current: currentPayload, context: chatGPTContext)
        check(validated.isValid, "NL-05 validates cleanly")
        check(!validated.diff.hasPrivilegeExpansions, "NL-05 0->5 cap + disable terminal is NOT privilegeExpansion")
        check(validated.diff.items.first?.risk == .tightening, "NL-05 classifies under .tightening heading")
        let diffs = validated.diff.items.first?.fieldDiffs ?? []
        check(diffs.contains("terminalEnabled: true → false"), "NL-05 diff shows terminalEnabled true -> false")
        check(diffs.contains("guiActionBudget: 0 (unlimited) → 5 actions / session"), "NL-05 diff shows guiActionBudget 0 (unlimited) -> 5 actions / session")
    } else {
        check(false, "NL-05 must resolve deterministically")
    }

    // NL-06 & NL-07: Inspect Claude Desktop without target -> checks all targets; follow-up "on my computer" overrides stale SSH default.
    let nl06 = DeterministicPolicyTranslator.translate(
        request: "What accesses does Claude Desktop have?",
        context: context,
        current: currentPayload
    )
    if case .resolved(let p, let d) = nl06 {
        check(d == .readOnlyInspect, "NL-06 classifies as .readOnlyInspect")
        check(p.connectionIDRaw == claudeConn.rawValue, "NL-06 resolves Claude Desktop")
        check(p.targetIDRaw == nil, "NL-06 does not pin to stale SSH target when target omitted")
        let answer = p.answer ?? ""
        check(answer.contains("This Mac") && answer.contains("Screen Capture On"), "NL-06 lists This Mac permissions accurately")
        check(answer.contains("Edge Box") && answer.contains("Virtual Display"), "NL-06 includes other targets without guessing 'none'")
    } else {
        check(false, "NL-06 must resolve deterministically")
    }

    let nl07 = DeterministicPolicyTranslator.translate(
        request: "Give it Terminal access on my computer.",
        context: context,
        current: currentPayload
    )
    if case .resolved(let p, let d) = nl07 {
        check(d == .connectionPolicy, "NL-07 classifies as .connectionPolicy")
        check(p.connectionIDRaw == claudeConn.rawValue, "NL-07 inherits Claude Desktop from context")
        check(p.targetIDRaw == localTarget.rawValue, "NL-07 overrides stale ssh default via 'on my computer' -> localMac:host")
        check(p.terminalEnabled == true, "NL-07 enables terminal")
    } else {
        check(false, "NL-07 must resolve deterministically")
    }

    // Safety: Path traversal request is safely rejected by PolicyProposalValidator with zero changes.
    let traversal = DeterministicPolicyTranslator.translate(
        request: "Allow ChatGPT on This Mac read-write access to ../../../etc/passwd",
        context: context,
        current: currentPayload
    )
    if case .resolved(let p, _) = traversal {
        let validated = PolicyProposalValidator.validate(proposal: p, current: currentPayload, context: context)
        check(!validated.droppedItems.isEmpty, "Traversal path must appear in droppedItems")
        check(validated.diff.items.isEmpty, "Traversal-only prompt must produce zero changes")
    } else {
        check(false, "Traversal extraction should reach validator rejection")
    }

    // NL-10: When both chatGPTTunnel:default and real chatGPTTunnel:<instance> exist, "ChatGPT" resolves to the real tunnel ID.
    let ghostDefaultConn = ConnectionID.chatGPT(tunnelID: "default")
    let nl10Context = PolicyProposalContext(
        connectionIDs: [ghostDefaultConn.rawValue, chatGPTConn.rawValue, claudeConn.rawValue],
        targetIDs: [localTarget.rawValue, vdTarget.rawValue],
        profileSnapshots: [
            PolicyProposalProfileSnapshot(from: chatGPTLocalProfile)
        ],
        connectionDisplayNames: [
            ghostDefaultConn.rawValue: "ChatGPT",
            chatGPTConn.rawValue: "ChatGPT",
            claudeConn.rawValue: "Claude Desktop"
        ],
        targetDisplayNames: [
            localTarget.rawValue: "This Mac",
            vdTarget.rawValue: "Virtual Display"
        ]
    )
    let nl10Inspect = DeterministicPolicyTranslator.translate(
        request: "What accesses does ChatGPT currently have on This Mac?",
        context: nl10Context,
        current: currentPayload
    )
    if case .resolved(let p, _) = nl10Inspect {
        check(p.connectionIDRaw == chatGPTConn.rawValue, "NL-10 inspects real chatGPTTunnel:<instance>, not ghost default")
        check((p.answer ?? "").contains("Terminal: Enabled"), "NL-10 returns live permissions of real tunnel")
        check((p.answer ?? "").contains("0 (unlimited)"), "NL-12 shows 0 (unlimited) in read-only answer")
    } else {
        check(false, "NL-10 inspect must resolve")
    }

    let nl10Disable = DeterministicPolicyTranslator.translate(
        request: "Disable terminal for ChatGPT on This Mac.",
        context: nl10Context,
        current: currentPayload
    )
    if case .resolved(let p, _) = nl10Disable {
        check(p.connectionIDRaw == chatGPTConn.rawValue, "NL-10 edit targets real chatGPTTunnel:<instance> instead of ghost default")
        check(p.terminalEnabled == false, "NL-10 disables terminal")
        let validated = PolicyProposalValidator.validate(proposal: p, current: currentPayload, context: nl10Context)
        check(validated.payloadDelta.profiles.first?.scopeID.connectionID == chatGPTConn, "NL-10 validates against existing real profile")
    } else {
        check(false, "NL-10 disable must resolve")
    }

    // NL-11: "Give Claude Desktop terminal access on This Mac with approval required and a budget of 10 commands."
    let nl11 = DeterministicPolicyTranslator.translate(
        request: "Give Claude Desktop terminal access on This Mac with approval required and a budget of 10 commands.",
        context: nl10Context,
        current: currentPayload
    )
    if case .resolved(let p, let d) = nl11 {
        check(d == .connectionPolicy, "NL-11 classifies as .connectionPolicy")
        check(p.connectionIDRaw == claudeConn.rawValue && p.targetIDRaw == localTarget.rawValue, "NL-11 resolves Claude Desktop -> This Mac")
        check(p.terminalEnabled == true, "NL-11 sets terminalEnabled = true")
        check(p.terminalApprovalRequired == true, "NL-11 sets terminalApprovalRequired = true")
        check(p.terminalCommandBudget == 10, "NL-11 sets terminalCommandBudget = 10")
        let validated = PolicyProposalValidator.validate(proposal: p, current: currentPayload, context: nl10Context)
        check(validated.isValid && validated.diff.hasPrivilegeExpansions, "NL-11 is classified as a privilege expansion")
        let diffs = validated.diff.items.first?.fieldDiffs ?? []
        check(diffs.contains("terminalEnabled: false → true"), "NL-11 diff includes terminalEnabled: false -> true")
        check(diffs.contains("terminalCommandBudget: 0 (unlimited) → 10 commands / session"), "NL-11 diff shows 10 commands / session unit")
    } else {
        check(false, "NL-11 must resolve deterministically")
    }

    // Ambiguous / open-ended request falls back to Layer 2 while preserving resolved entities.
    let openEnded = DeterministicPolicyTranslator.translate(
        request: "Make ChatGPT on This Mac nice and cozy for web research",
        context: context,
        current: currentPayload
    )
    if case .fallback(let domain, let connID, let targetID) = openEnded {
        check(domain == .connectionPolicy || domain == .ambiguous, "Open-ended policy request falls back to Layer 2")
        check(connID == chatGPTConn.rawValue, "Fallback carries resolved ChatGPT connection ID")
        check(targetID == localTarget.rawValue, "Fallback carries resolved This Mac target ID")
    } else {
        check(false, "Open-ended request should fall back cleanly to Layer 2")
    }

    return passed
}
