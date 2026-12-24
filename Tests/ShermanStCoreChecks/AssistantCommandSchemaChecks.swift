import Foundation
import ShermanStCore

func runAssistantCommandSchemaChecks() -> Int {
    var passed = 0
    func assertCheck(_ condition: @autoclosure () -> Bool, _ message: String) {
        if !condition() {
            fatalError("FAIL [AssistantCommandSchemaChecks]: \(message)")
        }
        passed += 1
    }

    let chatGPTID = "chatGPTTunnel:tunnel_live1234"
    let claudeID = "claudeDesktop:default"
    let sshID = "remoteSSH:pi-lab"
    let context = PolicyProposalContext(
        connectionIDs: [claudeID, "chatGPTTunnel:default", chatGPTID],
        targetIDs: [TargetID.localMac.rawValue, TargetID.virtualDisplay.rawValue, sshID],
        profileSnapshots: [
            PolicyProposalProfileSnapshot(
                connectionIDRaw: chatGPTID,
                targetIDRaw: TargetID.localMac.rawValue,
                terminalEnabled: true,
                terminalApprovalRequired: true,
                terminalCommandBudget: 25,
                terminalSessionDuration: 3600,
                screenCaptureEnabled: false,
                guiInputEnabled: false,
                guiApprovalRequired: true,
                guiActionBudget: 15,
                guiSessionDuration: 600,
                bridgePushEnabled: false,
                bridgePullEnabled: false
            )
        ],
        connectionDisplayNames: [
            claudeID: "Claude Desktop",
            "chatGPTTunnel:default": "ChatGPT",
            chatGPTID: "ChatGPT"
        ],
        targetDisplayNames: [
            TargetID.localMac.rawValue: "This Mac",
            TargetID.virtualDisplay.rawValue: "Virtual Display",
            sshID: "pi-lab"
        ],
        targetAliases: [
            sshID: ["raspberry pi", "pi"]
        ]
    )

    // 1. Strict prefix separation: `.` commands never mutate state, cannot mix with `/`
    for target in AssistantNavigationTarget.allCases {
        assertCheck(!target.isStateMutating, "Navigation target \(target.rawValue) must never be mutating")
        if case .navigation(let parsed) = AssistantCommandParser.parse(target.rawValue, context: context) {
            assertCheck(parsed == target, "Expected \(target.rawValue) to parse as .navigation(\(target))")
        } else {
            assertCheck(false, "Failed parsing navigation target \(target.rawValue)")
        }
    }
    if case .error(let err) = AssistantCommandParser.parse(".telemetry /shell on", context: context) {
        assertCheck(err.message.contains("mix"), "Mixing `.` and `/` must return clear error")
    } else {
        assertCheck(false, "Expected error when mixing `.` and `/`")
    }

    // 2. Unknown `.` command returns structured suggestions
    if case .error(let err) = AssistantCommandParser.parse(".settings.unknown", context: context) {
        assertCheck(err.missingSlot == "<view>", "Unknown `.` command must identify <view> slot")
        assertCheck(!err.expectedValues.isEmpty, "Unknown `.` command must return expected values")
    } else {
        assertCheck(false, "Expected error for unknown `.` command")
    }

    // 3. Chained `/` commands carry scope and project context left-to-right
    let chain = "/scope ChatGPT -> Local Mac /shell on for 60m limit 10 /project use test /run start"
    if case .actions(let steps, let carriedConn, let carriedTarget, let carriedProj) = AssistantCommandParser.parse(chain, context: context) {
        assertCheck(steps.count == 4, "Expected 4 steps in chained prompt, got \(steps.count)")
        assertCheck(carriedConn == chatGPTID, "Expected active ChatGPT tunnel ID, got \(carriedConn ?? "nil")")
        assertCheck(carriedTarget == TargetID.localMac.rawValue, "Expected Local Mac target carried forward")
        assertCheck(carriedProj == "test", "Expected project 'test' carried forward")

        assertCheck(steps[0].command == .setScope(connectionIDRaw: chatGPTID, targetIDRaw: TargetID.localMac.rawValue), "Step 0 should be /scope")
        assertCheck(steps[1].command == .configureShell(enabled: true, durationSeconds: 3600, commandLimit: 10), "Step 1 should be /shell on for 60m limit 10")
        assertCheck(steps[1].effectiveConnectionIDRaw == chatGPTID && steps[1].effectiveTargetIDRaw == TargetID.localMac.rawValue, "Step 1 must inherit carried scope")
        assertCheck(steps[2].command == .useProject(name: "test"), "Step 2 should be /project use test")
        assertCheck(steps[3].command == .startRun(name: nil), "Step 3 should be unnamed /run start")
        assertCheck(steps[3].effectiveProjectName == "test", "Step 3 must inherit carried project")
    } else {
        assertCheck(false, "Failed parsing chained `/` command")
    }

    // 4. Optional vs required arguments (`/run start` named & unnamed, `/project create`, `/run export`)
    if case .actions(let steps, _, _, let proj) = AssistantCommandParser.parse("/project create my-proj /run start smoke-1", context: context) {
        assertCheck(steps.count == 2, "Expected 2 steps for create + named run start")
        assertCheck(proj == "my-proj", "Expected carried project 'my-proj'")
        assertCheck(steps[0].command == .createProject(name: "my-proj"), "Expected createProject")
        assertCheck(steps[1].command == .startRun(name: "smoke-1"), "Expected named startRun")
    } else {
        assertCheck(false, "Failed parsing /project create + /run start smoke-1")
    }

    if case .actions(let steps, _, _, _) = AssistantCommandParser.parse("/run export json", context: context) {
        assertCheck(steps.count == 1 && steps[0].command == .exportRun(format: "json"), "Expected /run export json")
    } else {
        assertCheck(false, "Failed parsing /run export json")
    }

    // 5. Missing/invalid slot diagnostics
    if case .error(let err) = AssistantCommandParser.parse("/shell", context: context) {
        assertCheck(err.missingSlot == "<on|off>", "Missing /shell arg should name <on|off>")
    } else {
        assertCheck(false, "Expected error for bare /shell")
    }
    if case .error(let err) = AssistantCommandParser.parse("/shell on for", context: context) {
        assertCheck(err.missingSlot == "<duration>", "Missing /shell for value should name <duration>")
    } else {
        assertCheck(false, "Expected error for /shell on for")
    }
    if case .error(let err) = AssistantCommandParser.parse("/shell on limit nope", context: context) {
        assertCheck(err.missingSlot == "<count>", "Invalid /shell limit should name <count>")
    } else {
        assertCheck(false, "Expected error for /shell on limit nope")
    }
    if case .error(let err) = AssistantCommandParser.parse("/target invalid-mode", context: context) {
        assertCheck(err.missingSlot == "<mode>", "Invalid /target should name <mode>")
    } else {
        assertCheck(false, "Expected error for /target invalid-mode")
    }
    if case .error(let err) = AssistantCommandParser.parse("/run export bmp", context: context) {
        assertCheck(err.missingSlot == "<format>", "Invalid /run export format should name <format>")
    } else {
        assertCheck(false, "Expected error for /run export bmp")
    }

    // 6. Autocomplete state & guided slot advancement
    let dotAuto = AssistantCommandAutocomplete.inspect(input: ".", context: context, projectNames: ["alpha", "beta"])
    assertCheck(dotAuto.prefixKind == .viewDot && dotAuto.isPopupVisible, "Typing `.` must trigger view autocomplete")

    let slashAuto = AssistantCommandAutocomplete.inspect(input: "/", context: context, projectNames: ["alpha", "beta"])
    assertCheck(slashAuto.prefixKind == .actionSlash && slashAuto.suggestions.count == AssistantActionCommandName.allCases.count, "Typing `/` must list all action commands")

    let connAuto = AssistantCommandAutocomplete.inspect(input: "/scope ", context: context, projectNames: ["alpha"])
    assertCheck(connAuto.nextSlot == "<connection>", "Expected <connection> slot after `/scope `")
    assertCheck(connAuto.suggestions.contains(where: { $0.title == "ChatGPT" }), "Expected ChatGPT suggestion")

    let targetAuto = AssistantCommandAutocomplete.inspect(input: "/scope ChatGPT -> ", context: context, projectNames: ["alpha"])
    assertCheck(targetAuto.nextSlot == "<target>", "Expected <target> slot after picking connection")
    assertCheck(targetAuto.selectedConnectionIDRaw == chatGPTID, "Expected resolved active ChatGPT connection ID")
    assertCheck(targetAuto.suggestions.first?.id == TargetID.localMac.rawValue || targetAuto.suggestions.first?.subtitle == TargetID.localMac.rawValue, "Paired target should sort first")

    let projAuto = AssistantCommandAutocomplete.inspect(input: "/project use ", context: context, projectNames: ["alpha", "beta"])
    assertCheck(projAuto.nextSlot == "<existing>" && projAuto.suggestions.count == 2, "Expected dynamic project list suggestions")

    // 7. NL-13 Regression Fixes in Layer 1
    let atmoPhrases: [(String, Bool)] = [
        ("Turn on the animation on the background", true),
        ("resume atmosphere", true),
        ("start background motion", true),
        ("pause animation", false)
    ]
    for (phrase, expectedOn) in atmoPhrases {
        let actions = DeterministicPolicyTranslator.resolveNaturalActionCommand(in: phrase, context: context)
        assertCheck(actions?.first?.command == .setAtmosphere(enabled: expectedOn), "NL-13 atmosphere action failed for '\(phrase)'")
        if case .resolved(let prop, let domain) = DeterministicPolicyTranslator.translate(request: phrase, context: context) {
            assertCheck(domain == .visualGlobal, "Expected .visualGlobal for '\(phrase)'")
            assertCheck(prop.appearancePreferences["atmosphere.isPaused"] == (expectedOn ? "false" : "true"), "Expected atmosphere.isPaused toggle for '\(phrase)'")
        } else {
            assertCheck(false, "DeterministicPolicyTranslator.translate failed for '\(phrase)'")
        }
    }

    let navMatrix: [(String, AssistantNavigationTarget)] = [
        ("Open Telemetry", .telemetry),
        ("show telemetry", .telemetry),
        ("view metrics", .telemetry),
        ("show live event log", .telemetry),
        ("open terminal", .terminal),
        ("show shell", .terminal),
        ("open live feed", .feed),
        ("show screen feed", .feed),
        ("open files", .files),
        ("open approvals", .approvals),
        ("open execution matrix", .matrix),
        ("open projects", .projects),
        ("open connections", .connections),
        ("open settings", .settings),
        ("open backup settings", .settingsBackups),
        ("export settings", .settingsBackups),
        ("import config", .settingsBackups),
        ("open allowed apps", .settingsAllowedApps),
        ("allowed apps under access control", .settingsAllowedApps),
        ("open access control", .settingsAccess),
        ("open terminal settings", .settingsShell),
        ("open gui settings", .settingsGUI),
        ("open assistant settings", .settingsAssistant),
        ("check apple fm", .settingsAssistant),
        ("open appearance", .settingsAppearance),
        ("open shortcuts", .settingsShortcuts),
        ("open profiles", .settingsProfiles)
    ]
    for (phrase, expected) in navMatrix {
        let got = DeterministicPolicyTranslator.resolveNavigationIntent(in: phrase)
        assertCheck(got == expected, "Navigation mismatch for '\(phrase)': expected \(expected.rawValue), got \(got?.rawValue ?? "nil")")
    }

    let modeMatrix: [(String, AssistantTargetMode)] = [
        ("Change mode to virtual screen", .virtualDisplay),
        ("switch to virtual display", .virtualDisplay),
        ("use local mac", .localMac),
        ("switch to agent vm", .agentVM),
        ("use ssh", .ssh),
        ("switch to windows", .windows)
    ]
    for (phrase, expectedMode) in modeMatrix {
        let actions = DeterministicPolicyTranslator.resolveNaturalActionCommand(in: phrase, context: context)
        assertCheck(actions?.first?.command == .setTargetMode(expectedMode), "Mode mismatch for '\(phrase)'")
    }

    // 8. Layer 1 everyday policy, project, run, and scope phrases
    if case .resolved(let pShell, .connectionPolicy) = DeterministicPolicyTranslator.translate(
        request: "allow ChatGPT terminal for 2 hours with 20 commands on Local Mac",
        context: context
    ) {
        assertCheck(pShell.terminalEnabled == true && pShell.terminalSessionDuration == 7200 && pShell.terminalCommandBudget == 20, "Shell 2h / 20 commands failed")
    } else {
        assertCheck(false, "Expected Layer 1 resolution for shell duration+budget")
    }

    if case .resolved(let pGUI, .connectionPolicy) = DeterministicPolicyTranslator.translate(
        request: "set ChatGPT gui budget to 15 actions on Local Mac",
        context: context
    ) {
        assertCheck(pGUI.guiActionBudget == 15, "Expected GUI budget 15")
    } else {
        assertCheck(false, "Expected Layer 1 resolution for GUI budget")
    }

    let projCreate = DeterministicPolicyTranslator.resolveNaturalActionCommand(in: "create a new project called demo-app", context: context)
    assertCheck(projCreate?.first?.command == .createProject(name: "demo-app"), "Project create NL failed")

    let runNamed = DeterministicPolicyTranslator.resolveNaturalActionCommand(in: "start a new run named baseline", context: context)
    assertCheck(runNamed?.first?.command == .startRun(name: "baseline"), "Named run start NL failed")

    let runUnnamed = DeterministicPolicyTranslator.resolveNaturalActionCommand(in: "start a run", context: context)
    assertCheck(runUnnamed?.first?.command == .startRun(name: nil), "Unnamed run start NL failed")

    let runExport = DeterministicPolicyTranslator.resolveNaturalActionCommand(in: "export the latest run", context: context)
    assertCheck(runExport?.first?.command == .exportRun(format: nil), "Run export NL failed")

    let scopeSwitch = DeterministicPolicyTranslator.resolveNaturalActionCommand(in: "switch to ChatGPT on Local Mac", context: context)
    assertCheck(scopeSwitch?.first?.command == .setScope(connectionIDRaw: chatGPTID, targetIDRaw: TargetID.localMac.rawValue), "Scope switch NL failed")

    // 9. Appearance mode command, autocomplete, and Layer 1 NL synonyms
    for modeStr in ["system", "dark", "light"] {
        if case .actions(let steps, _, _, _) = AssistantCommandParser.parse("/appearance \(modeStr)", context: context) {
            assertCheck(steps.count == 1 && steps[0].command == .setAppearanceMode(modeStr), "Expected /appearance \(modeStr)")
        } else {
            assertCheck(false, "Failed parsing /appearance \(modeStr)")
        }
    }
    if case .error(let err) = AssistantCommandParser.parse("/appearance neon", context: context) {
        assertCheck(err.missingSlot == "<system|dark|light>", "Invalid /appearance should name <system|dark|light>")
    } else {
        assertCheck(false, "Expected error for /appearance neon")
    }
    let appAuto = AssistantCommandAutocomplete.inspect(input: "/appearance ", context: context)
    assertCheck(appAuto.nextSlot == "<system|dark|light>" && appAuto.suggestions.count == 3, "Expected 3 /appearance suggestions")

    let appearanceNL: [(String, String)] = [
        ("switch to light mode", "light"),
        ("turn on dark mode", "dark"),
        ("use system appearance", "system"),
        ("light theme", "light"),
        ("dark theme", "dark")
    ]
    for (phrase, expectedMode) in appearanceNL {
        let steps = DeterministicPolicyTranslator.resolveNaturalActionCommand(in: phrase, context: context)
        assertCheck(steps?.first?.command == .setAppearanceMode(expectedMode), "Appearance NL action failed for '\(phrase)'")
        if case .resolved(let prop, .visualGlobal) = DeterministicPolicyTranslator.translate(request: phrase, context: context) {
            assertCheck(prop.appearancePreferences["theme.appearanceMode"] == expectedMode, "Expected theme.appearanceMode=\(expectedMode) for '\(phrase)'")
        } else {
            assertCheck(false, "DeterministicPolicyTranslator.translate failed for '\(phrase)'")
        }
    }

    // 10. Expanded commands: window management, layouts, mode, opacity, clear, reset, stop, status, help, reconnect/disconnect
    if case .actions(let steps, _, _, _) = AssistantCommandParser.parse("/shell off", context: context) {
        assertCheck(steps.count == 1 && steps[0].command == .configureShell(enabled: false, durationSeconds: nil, commandLimit: nil), "/shell off must not require duration or limit")
    } else {
        assertCheck(false, "Failed parsing /shell off")
    }
    if case .actions(let steps, _, _, _) = AssistantCommandParser.parse("/gui off", context: context) {
        assertCheck(steps.count == 1 && steps[0].command == .configureGUI(enabled: false, durationSeconds: nil, actionLimit: nil), "/gui off must not require duration or limit")
    } else {
        assertCheck(false, "Failed parsing /gui off")
    }
    let shellOffAuto = AssistantCommandAutocomplete.inspect(input: "/shell off", context: context)
    assertCheck(shellOffAuto.suggestions.isEmpty, "/shell off autocomplete should not suggest duration or limit")

    let singleTokenExpectations: [(String, AssistantActionCommand)] = [
        ("/clear", .clearContext(includeChat: false)),
        ("/clear chat", .clearContext(includeChat: true)),
        ("/reconnect", .reconnect),
        ("/disconnect", .disconnect),
        ("/stop", .emergencyStop),
        ("/status", .showStatus),
        ("/help", .showHelp),
        ("/layout assistant-focus", .setLayout(presetKey: "assistant-focus")),
        ("/layout remote-ops", .setLayout(presetKey: "remote-ops")),
        ("/layout all-in-one", .setLayout(presetKey: "all-in-one")),
        ("/mode split", .setWorkspaceMode("split")),
        ("/mode obsidian", .setWorkspaceMode("obsidian")),
        ("/opacity 85", .setOpacity(percent: 85)),
        ("/opacity reset", .setOpacity(percent: nil)),
        ("/reset opacity", .resetTarget("opacity")),
        ("/reset layout", .resetTarget("layout"))
    ]
    for (cmdStr, expectedCmd) in singleTokenExpectations {
        if case .actions(let steps, _, _, _) = AssistantCommandParser.parse(cmdStr, context: context) {
            assertCheck(steps.count == 1 && steps[0].command == expectedCmd, "Mismatch parsing '\(cmdStr)'")
        } else {
            assertCheck(false, "Failed parsing '\(cmdStr)'")
        }
    }

    // Chained single-token command followed by another command
    if case .actions(let steps, _, _, _) = AssistantCommandParser.parse("/reconnect /status", context: context) {
        assertCheck(steps.count == 2 && steps[0].command == .reconnect && steps[1].command == .showStatus, "Expected chained /reconnect /status")
    } else {
        assertCheck(false, "Failed parsing chained /reconnect /status")
    }

    // Autocomplete checks for new commands
    assertCheck(AssistantCommandAutocomplete.inspect(input: "/layout ", context: context).suggestions.count == 8, "Expected 8 /layout preset suggestions")
    assertCheck(AssistantCommandAutocomplete.inspect(input: "/mode ", context: context).suggestions.count == 2, "Expected 2 /mode suggestions")
    assertCheck(AssistantCommandAutocomplete.inspect(input: "/opacity ", context: context).suggestions.count == 6, "Expected 6 /opacity suggestions")
    assertCheck(AssistantCommandAutocomplete.inspect(input: "/reset ", context: context).suggestions.count == 2, "Expected 2 /reset suggestions")
    assertCheck(AssistantCommandAutocomplete.inspect(input: "/clear ", context: context).suggestions.count == 2, "Expected 2 /clear suggestions")

    // Expanded NL navigation & action checks
    let newNavMatrix: [(String, AssistantNavigationTarget)] = [
        ("open layouts", .settingsLayouts),
        ("check for updates", .settingsUpdates),
        ("open activity log", .activity),
        ("open security monitor", .security),
        ("open docs", .docs),
        ("open system readiness", .readiness),
        ("mission control", .mission),
        ("spotlight", .spotlight),
        ("mini assistant", .mini),
        ("mini hud", .hud),
        ("close window", .close),
        ("close all windows", .closeAll),
        ("minimize window", .minimize),
        ("tile left", .tileLeft),
        ("tile right", .tileRight),
        ("center window", .center),
        ("maximize window", .zoom)
    ]
    for (phrase, expected) in newNavMatrix {
        let got = DeterministicPolicyTranslator.resolveNavigationIntent(in: phrase)
        assertCheck(got == expected, "New nav mismatch for '\(phrase)': expected \(expected.rawValue), got \(got?.rawValue ?? "nil")")
    }

    let newActionNL: [(String, AssistantActionCommand)] = [
        ("emergency stop", .emergencyStop),
        ("show status", .showStatus),
        ("list commands", .showHelp),
        ("reconnect ssh", .reconnect),
        ("disconnect remote", .disconnect),
        ("clear context", .clearContext(includeChat: false)),
        ("clear chat", .clearContext(includeChat: true)),
        ("reset opacity", .resetTarget("opacity")),
        ("reset layout", .resetTarget("layout")),
        ("switch to classic split", .setWorkspaceMode("split")),
        ("obsidian desktop", .setWorkspaceMode("obsidian")),
        ("assistant focus", .setLayout(presetKey: "assistant-focus")),
        ("set opacity to 80%", .setOpacity(percent: 80))
    ]
    for (phrase, expectedCmd) in newActionNL {
        let steps = DeterministicPolicyTranslator.resolveNaturalActionCommand(in: phrase, context: context)
        assertCheck(steps?.first?.command == expectedCmd, "New NL action mismatch for '\(phrase)'")
    }

    // 11. Negative tests: open-ended/ambiguous phrases must fall through cleanly to Layer 2
    let fallbackPhrases = [
        "help me design a safe workflow for quarterly tax prep",
        "why is the sky blue",
        "tell me something funny about robots"
    ]
    for phrase in fallbackPhrases {
        assertCheck(DeterministicPolicyTranslator.resolveNavigationIntent(in: phrase) == nil, "False-positive nav match for '\(phrase)'")
        assertCheck(DeterministicPolicyTranslator.resolveNaturalActionCommand(in: phrase, context: context) == nil, "False-positive action match for '\(phrase)'")
        if case .fallback = DeterministicPolicyTranslator.translate(request: phrase, context: context) {
            passed += 1
        } else {
            assertCheck(false, "Expected Layer 2 fallback for '\(phrase)'")
        }
    }

    return passed
}
