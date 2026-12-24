import Foundation

// MARK: - Domain & Result Types

/// High-level semantic domain for a natural-language setup prompt.
public enum PolicyTranslationDomain: String, Codable, Equatable, Sendable {
    /// Global app appearance, Atmosphere backdrop, Mini HUD, or theme preferences (never connection/target scoped).
    case visualGlobal
    /// Read-only inspection question answered deterministically from non-secret profile snapshots.
    case readOnlyInspect
    /// Direct or nuanced modification to a `(Connection × Target)` security profile.
    case connectionPolicy
    /// Unclear domain or ambiguous target/intent requiring Layer 2 interpretation.
    case ambiguous
}

/// Output of Layer 1 deterministic translation prior to any on-device LLM fallback.
public enum DeterministicTranslationResult: Equatable, Sendable {
    /// Request resolved completely and deterministically with zero LLM call.
    case resolved(PolicyProposal, domain: PolicyTranslationDomain)
    /// Needs Layer 2 on-device LLM fallback, carrying any deterministically resolved entities.
    case fallback(
        domain: PolicyTranslationDomain,
        resolvedConnectionID: String?,
        resolvedTargetID: String?
    )
}

// MARK: - Layer 1 Deterministic Swift Translator

/// Runs synchronously on macOS 14+ before any Foundation Models call.
/// Handles global visual commands, exact read-only inspection, case-insensitive alias override,
/// and direct imperative profile commands without model hallucination or latency.
public enum DeterministicPolicyTranslator {
    private enum ClausePolarity {
        case enable
        case disable
    }

    public static func translate(
        request: String,
        context: PolicyProposalContext,
        current: SettingsBundlePayload = SettingsBundlePayload()
    ) -> DeterministicTranslationResult {
        let trimmed = request.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .fallback(
                domain: .ambiguous,
                resolvedConnectionID: context.defaultConnectionIDRaw,
                resolvedTargetID: context.defaultTargetIDRaw
            )
        }

        let lowered = trimmed.lowercased()
        let entities = resolveEntities(in: trimmed, lowered: lowered, context: context)
        let domain = classifyDomain(trimmed: trimmed, lowered: lowered, entities: entities)

        switch domain {
        case .visualGlobal:
            if let proposal = parseVisualGlobal(trimmed: trimmed, lowered: lowered, context: context) {
                return .resolved(proposal, domain: .visualGlobal)
            }
            return .fallback(
                domain: .visualGlobal,
                resolvedConnectionID: nil,
                resolvedTargetID: nil
            )

        case .readOnlyInspect:
            let proposal = resolveReadOnlyInspect(
                entities: entities,
                context: context,
                current: current
            )
            return .resolved(proposal, domain: .readOnlyInspect)

        case .connectionPolicy:
            let effectiveConn = effectiveConnectionID(entities: entities, context: context)
            let effectiveTarget = effectiveTargetID(entities: entities, context: context)
            if let proposal = parseConnectionPolicy(
                trimmed: trimmed,
                lowered: lowered,
                connectionIDRaw: effectiveConn,
                targetIDRaw: effectiveTarget,
                context: context
            ) {
                return .resolved(proposal, domain: .connectionPolicy)
            }
            return .fallback(
                domain: .connectionPolicy,
                resolvedConnectionID: effectiveConn,
                resolvedTargetID: effectiveTarget
            )

        case .ambiguous:
            let effectiveConn = effectiveConnectionID(entities: entities, context: context)
            let effectiveTarget = effectiveTargetID(entities: entities, context: context)
            return .fallback(
                domain: .ambiguous,
                resolvedConnectionID: effectiveConn,
                resolvedTargetID: effectiveTarget
            )
        }
    }

    // MARK: - Entity & Alias Resolution

    private struct ResolvedEntities {
        let explicitConnectionID: String?
        let explicitTargetID: String?
        let hasPronounReference: Bool
    }

    private static func resolveEntities(
        in original: String,
        lowered: String,
        context: PolicyProposalContext
    ) -> ResolvedEntities {
        let explicitConn = matchConnectionID(in: original, lowered: lowered, context: context)
        let explicitTarget = matchTargetID(in: original, lowered: lowered, context: context)
        let hasPronoun = containsWholeWord(lowered, word: "it")
            || containsWholeWord(lowered, word: "its")
            || containsWholeWord(lowered, word: "that")
            || containsWholeWord(lowered, word: "same")
            || containsWholeWord(lowered, word: "this connection")
            || lowered.hasPrefix("now ")
            || containsWholeWord(lowered, word: "also")
        return ResolvedEntities(
            explicitConnectionID: explicitConn,
            explicitTargetID: explicitTarget,
            hasPronounReference: hasPronoun
        )
    }

    private static func effectiveConnectionID(
        entities: ResolvedEntities,
        context: PolicyProposalContext
    ) -> String? {
        if let explicit = entities.explicitConnectionID {
            return explicit
        }
        if let active = context.defaultConnectionIDRaw, context.connectionIDs.contains(active) {
            return active
        }
        return nil
    }

    private static func effectiveTargetID(
        entities: ResolvedEntities,
        context: PolicyProposalContext
    ) -> String? {
        if let explicit = entities.explicitTargetID {
            return explicit
        }
        if let active = context.defaultTargetIDRaw, context.targetIDs.contains(active) {
            return active
        }
        return nil
    }

    private static func matchConnectionID(
        in original: String,
        lowered: String,
        context: PolicyProposalContext
    ) -> String? {
        // NL-10: Prefer configured non-default chatGPTTunnel:<instanceKey> IDs over chatGPTTunnel:default.
        let snapshotConnectionIDs = Set(context.profileSnapshots.map(\.connectionIDRaw))
        let realChatGPTTunnels = context.connectionIDs
            .filter { $0.hasPrefix("chatGPTTunnel:") && $0 != "chatGPTTunnel:default" }
            .sorted { lhs, rhs in
                let lhsHasProfile = snapshotConnectionIDs.contains(lhs)
                let rhsHasProfile = snapshotConnectionIDs.contains(rhs)
                if lhsHasProfile != rhsHasProfile {
                    return lhsHasProfile && !rhsHasProfile
                }
                return lhs < rhs
            }
        let preferredChatGPTID = realChatGPTTunnels.first
        let hasRealChatGPTTunnel = preferredChatGPTID != nil

        // Build ordered (alias, connectionID) pairs longest-first.
        var candidates: [(alias: String, id: String)] = []

        for rawID in context.connectionIDs {
            candidates.append((rawID.lowercased(), rawID))
            if rawID == "chatGPTTunnel:default" && hasRealChatGPTTunnel {
                // Do not bind generic "ChatGPT" aliases to ghost chatGPTTunnel:default when a live tunnel exists.
                continue
            }
            if let display = context.connectionDisplayNames[rawID], !display.isEmpty {
                candidates.append((display.lowercased(), rawID))
            }
            if let parsed = ConnectionID.parse(rawID) {
                candidates.append((parsed.kind.displayName.lowercased(), rawID))
                candidates.append((parsed.shortDisplayName.lowercased(), rawID))
                switch parsed.kind {
                case .chatGPTTunnel:
                    let aliasTarget = preferredChatGPTID ?? rawID
                    candidates.append(("chatgpt web", aliasTarget))
                    candidates.append(("chatgpt", aliasTarget))
                    candidates.append(("openai tunnel", aliasTarget))
                    candidates.append(("gpt", aliasTarget))
                case .claudeDesktop:
                    candidates.append(("claude desktop", rawID))
                case .claudeCode:
                    candidates.append(("claude code", rawID))
                case .codex:
                    candidates.append(("chatgpt desktop", rawID))
                    candidates.append(("openai codex", rawID))
                    candidates.append(("codex", rawID))
                case .geminiCLI:
                    candidates.append(("gemini cli", rawID))
                    candidates.append(("gemini", rawID))
                case .cursor:
                    candidates.append(("cursor", rawID))
                case .vsCode:
                    candidates.append(("github copilot", rawID))
                    candidates.append(("vs code", rawID))
                    candidates.append(("vscode", rawID))
                    candidates.append(("copilot", rawID))
                case .windsurf:
                    candidates.append(("windsurf", rawID))
                case .httpMCP:
                    candidates.append(("local http mcp", rawID))
                    candidates.append(("http mcp", rawID))
                    candidates.append(("streamable http", rawID))
                case .genericMCP:
                    candidates.append(("stdio mcp", rawID))
                    candidates.append(("generic mcp", rawID))
                }
            }
        }

        // Generic "claude" falls back to Claude Desktop when present, else Claude Code.
        if let desktopID = context.connectionIDs.first(where: { $0.hasPrefix("claudeDesktop:") }) {
            candidates.append(("claude", desktopID))
        } else if let codeID = context.connectionIDs.first(where: { $0.hasPrefix("claudeCode:") }) {
            candidates.append(("claude", codeID))
        }

        candidates.sort { lhs, rhs in
            if lhs.alias.count != rhs.alias.count {
                return lhs.alias.count > rhs.alias.count
            }
            return lhs.id < rhs.id
        }

        for candidate in candidates where !candidate.alias.isEmpty {
            if containsPhrase(lowered, phrase: candidate.alias) {
                return candidate.id
            }
        }
        return nil
    }

    private static func matchTargetID(
        in original: String,
        lowered: String,
        context: PolicyProposalContext
    ) -> String? {
        var candidates: [(alias: String, id: String)] = []

        for rawID in context.targetIDs {
            candidates.append((rawID.lowercased(), rawID))
            if let display = context.targetDisplayNames[rawID], !display.isEmpty {
                candidates.append((display.lowercased(), rawID))
            }
            for extra in context.targetAliases[rawID] ?? [] {
                let clean = extra.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !clean.isEmpty {
                    candidates.append((clean, rawID))
                }
            }

            if rawID == TargetID.localMac.rawValue {
                for alias in [
                    "this mac",
                    "my computer",
                    "this computer",
                    "my mac",
                    "local mac",
                    "host mac",
                    "locally",
                    "local host",
                    "local"
                ] {
                    candidates.append((alias, rawID))
                }
            } else if rawID == TargetID.virtualDisplay.rawValue {
                for alias in [
                    "virtual display",
                    "virtual extended display",
                    "extended display",
                    "virtual screen"
                ] {
                    candidates.append((alias, rawID))
                }
            } else if let parsed = TargetID.parse(rawID), parsed.instanceKey.count >= 3 {
                candidates.append((parsed.instanceKey.lowercased(), rawID))
            }
        }

        // Only match generic "remote ssh" or "agent vm" if unambiguous (single target of that kind).
        let sshTargets = context.targetIDs.filter { $0.hasPrefix("remoteSSH:") }
        if sshTargets.count == 1, let onlySSH = sshTargets.first {
            candidates.append(("remote ssh", onlySSH))
            candidates.append(("ssh host", onlySSH))
            candidates.append(("ssh", onlySSH))
        }
        let vmTargets = context.targetIDs.filter { $0.hasPrefix("agentVM:") }
        if vmTargets.count == 1, let onlyVM = vmTargets.first {
            candidates.append(("agent vm", onlyVM))
            candidates.append(("vm", onlyVM))
        }

        candidates.sort { lhs, rhs in
            if lhs.alias.count != rhs.alias.count {
                return lhs.alias.count > rhs.alias.count
            }
            return lhs.id < rhs.id
        }

        for candidate in candidates where !candidate.alias.isEmpty {
            if containsPhrase(lowered, phrase: candidate.alias) {
                return candidate.id
            }
        }
        return nil
    }

    // MARK: - Domain Classifier

    private static func classifyDomain(
        trimmed: String,
        lowered: String,
        entities: ResolvedEntities
    ) -> PolicyTranslationDomain {
        let visualSignals = [
            "atmosphere",
            "background animation",
            "background motion",
            "animation on the background",
            "pause animation",
            "resume animation",
            "start animation",
            "stop animation",
            "turn on animation",
            "turn off animation",
            "backdrop",
            "glyph",
            "wave speed",
            "resting opacity",
            "trail decay",
            "brush radius",
            "shockwave",
            "telemetry reactive",
            "telemetry reactivity",
            "mini hud",
            "minihud",
            "mini-hud",
            "obsidian spatial",
            "midnight studio",
            "ocean glass",
            "emerald ops",
            "warm graphite",
            "system adaptive",
            "accent palette",
            "corner style",
            "surface style",
            "color preset",
            "light mode",
            "dark mode",
            "light theme",
            "dark theme",
            "system appearance",
            "system mode",
            "system theme",
            "appearance mode"
        ]
        let policySignals = [
            "terminal",
            "shell",
            "gui",
            "screen capture",
            "screen recording",
            "screenshot",
            "mouse",
            "keyboard",
            "bridge",
            "folder",
            "directory",
            "path",
            "domain",
            "browser",
            "budget",
            "actions",
            "commands",
            "starter preset",
            "read-only safe",
            "coding workspace",
            "full supervised",
            "strict default",
            "access",
            "accesses",
            "permission",
            "permissions"
        ]

        let hasVisualSignal = visualSignals.contains { lowered.contains($0) }
            || ((containsWholeWord(lowered, word: "theme") || containsWholeWord(lowered, word: "accent"))
                && entities.explicitConnectionID == nil)
        let hasPolicySignal = policySignals.contains { lowered.contains($0) }
            || entities.explicitConnectionID != nil

        if hasVisualSignal && !hasPolicySignal {
            return .visualGlobal
        }

        let imperativeVerbs = [
            "enable ",
            "disable ",
            "turn on",
            "turn off",
            "grant ",
            "revoke ",
            "give ",
            "allow ",
            "deny ",
            "block ",
            "cap ",
            "limit ",
            "set ",
            "change ",
            "update ",
            "switch ",
            "add ",
            "remove ",
            "pause ",
            "resume ",
            "apply ",
            "lock ",
            "make "
        ]
        let hasImperative = imperativeVerbs.contains { verb in
            lowered.hasPrefix(verb) || lowered.contains(" \(verb)") || lowered.contains(", \(verb)")
        }

        let inspectPrefixes = [
            "what ",
            "which ",
            "who ",
            "does ",
            "do ",
            "is ",
            "are ",
            "show me ",
            "show current",
            "show accesses",
            "show permissions",
            "inspect ",
            "list ",
            "check ",
            "tell me what",
            "summarize "
        ]
        let inspectSignals = [
            "what access",
            "what accesses",
            "what permission",
            "what permissions",
            "currently have",
            "current access",
            "current permissions",
            "what is allowed",
            "what's allowed",
            "can it ",
            "does it have"
        ]
        let startsWithInspect = inspectPrefixes.contains { lowered.hasPrefix($0) }
        let hasInspectPhrase = inspectSignals.contains { lowered.contains($0) }

        if !hasImperative && (startsWithInspect || hasInspectPhrase || (trimmed.hasSuffix("?") && hasPolicySignal)) {
            return .readOnlyInspect
        }

        if hasPolicySignal || entities.explicitTargetID != nil || (entities.hasPronounReference && hasImperative) {
            return .connectionPolicy
        }

        return .ambiguous
    }

    // MARK: - Domain 1: Global Visual / UX Translator

    private static func parseVisualGlobal(
        trimmed: String,
        lowered: String,
        context: PolicyProposalContext
    ) -> PolicyProposal? {
        var prefs: [String: String] = [:]
        var notes: [String] = []
        let clauses = splitClauses(lowered)

        for clause in clauses {
            let neg = hasNegativePolarity(clause)
            let pos = hasPositivePolarity(clause)

            if clause.contains("telemetry") {
                if neg {
                    prefs["atmosphere.telemetryReactive"] = "false"
                    notes.append("Turn off Atmosphere telemetry reactivity")
                } else if pos {
                    prefs["atmosphere.telemetryReactive"] = "true"
                    notes.append("Enable Atmosphere telemetry reactivity")
                }
            }

            if clause.contains("atmosphere")
                || clause.contains("background animation")
                || clause.contains("background motion")
                || clause.contains("animation")
                || clause.contains("backdrop")
                || clause.contains("wave") {
                let pauseRequested = containsWholeWord(clause, word: "pause")
                    || containsWholeWord(clause, word: "stop")
                    || containsWholeWord(clause, word: "freeze")
                    || containsWholeWord(clause, word: "halt")
                    || ((clause.contains("turn off") || containsWholeWord(clause, word: "disable") || clause.contains("shut off"))
                        && !clause.contains("telemetry"))
                let resumeRequested = containsWholeWord(clause, word: "resume")
                    || containsWholeWord(clause, word: "unpause")
                    || containsWholeWord(clause, word: "start")
                    || containsWholeWord(clause, word: "play")
                    || containsWholeWord(clause, word: "animate")
                    || ((clause.contains("turn on") || containsWholeWord(clause, word: "enable") || clause.contains("switch on"))
                        && !clause.contains("telemetry"))

                if pauseRequested && !resumeRequested {
                    prefs["atmosphere.isPaused"] = "true"
                    notes.append("Pause Atmosphere background animation")
                } else if resumeRequested && !pauseRequested {
                    prefs["atmosphere.isPaused"] = "false"
                    notes.append("Resume Atmosphere background animation")
                }
            }

            if clause.contains("mini hud") || clause.contains("minihud") || clause.contains("mini-hud") {
                if clause.contains("idle") || clause.contains("auto-hide") || clause.contains("auto hide") || clause.contains("autohide") {
                    if neg {
                        prefs["miniHUD.autoHideWhenIdle"] = "false"
                        notes.append("Disable Mini HUD auto-hide when idle")
                    } else {
                        prefs["miniHUD.autoHideWhenIdle"] = "true"
                        notes.append("Auto-hide Mini HUD when idle")
                    }
                } else if clause.contains("activity") || clause.contains("auto-show") || clause.contains("auto show") {
                    if neg {
                        prefs["miniHUD.autoShowOnActivity"] = "false"
                        notes.append("Disable Mini HUD auto-show on activity")
                    } else if pos {
                        prefs["miniHUD.autoShowOnActivity"] = "true"
                        notes.append("Auto-show Mini HUD on activity")
                    }
                }
            }

            if clause.contains("notification") {
                if neg {
                    prefs["approvals.systemNotificationsEnabled"] = "false"
                    notes.append("Disable system approval notifications")
                } else if pos {
                    prefs["approvals.systemNotificationsEnabled"] = "true"
                    notes.append("Enable system approval notifications")
                }
            }

            let themeMap: [(String, String, String)] = [
                ("obsidian spatial", "obsidian_spatial", "Obsidian Spatial"),
                ("midnight studio", "midnight_studio", "Midnight Studio"),
                ("ocean glass", "ocean_glass", "Ocean Glass"),
                ("emerald ops", "emerald_ops", "Emerald Ops"),
                ("warm graphite", "warm_graphite", "Warm Graphite"),
                ("system adaptive", "system_adaptive", "System Adaptive")
            ]
            for (phrase, raw, label) in themeMap where clause.contains(phrase) {
                prefs["theme.preset"] = raw
                notes.append("Switch theme to \(label)")
            }

            if clause.contains("light mode") || clause.contains("light theme") || clause.contains("light appearance") {
                prefs["theme.appearanceMode"] = "light"
                notes.append("Switch appearance mode to Light")
            } else if clause.contains("dark mode") || clause.contains("dark theme") || clause.contains("dark appearance") {
                prefs["theme.appearanceMode"] = "dark"
                notes.append("Switch appearance mode to Dark")
            } else if clause.contains("system appearance") || clause.contains("system mode") || clause.contains("system theme") || clause.contains("follow system") {
                prefs["theme.appearanceMode"] = "system"
                notes.append("Switch appearance mode to System")
            }

            if clause.contains("accent") || clause.contains("palette") {
                for accent in ["cyan", "indigo", "blue", "teal", "emerald", "amber", "rose", "purple"] where containsWholeWord(clause, word: accent) {
                    prefs["theme.accentPalette"] = accent
                    notes.append("Set accent palette to \(accent)")
                }
            }
        }

        // Only keep keys explicitly permitted by context.allowedAppearanceKeys.
        let filtered = prefs.filter { context.allowedAppearanceKeys.contains($0.key) }
        guard !filtered.isEmpty else {
            return nil
        }

        let summary = notes.isEmpty
            ? "Update global appearance preferences"
            : notes.joined(separator: "; ")

        return PolicyProposal(
            summary: summary,
            answer: nil,
            connectionIDRaw: nil,
            targetIDRaw: nil,
            appearancePreferences: filtered
        )
    }

    // MARK: - Domain 2: Read-Only Inspector

    private static func resolveReadOnlyInspect(
        entities: ResolvedEntities,
        context: PolicyProposalContext,
        current: SettingsBundlePayload
    ) -> PolicyProposal {
        // Merge snapshots passed in context with any profiles in `current`.
        var snapshotMap: [String: PolicyProposalProfileSnapshot] = [:]
        for profile in current.profiles {
            snapshotMap[profile.scopeID.rawValue] = PolicyProposalProfileSnapshot(from: profile)
        }
        for snap in context.profileSnapshots {
            let key = "\(snap.connectionIDRaw)|\(snap.targetIDRaw)"
            snapshotMap[key] = snap
        }

        let targetConn = entities.explicitConnectionID ?? context.defaultConnectionIDRaw
        let explicitTarget = entities.explicitTargetID

        func displayConn(_ raw: String) -> String {
            if let mapped = context.connectionDisplayNames[raw], !mapped.isEmpty {
                return mapped
            }
            return ConnectionID.parse(raw)?.displayName ?? raw
        }

        func displayTarget(_ raw: String) -> String {
            if let mapped = context.targetDisplayNames[raw], !mapped.isEmpty {
                return mapped
            }
            return TargetID.parse(raw)?.displayName ?? raw
        }

        // Case A: Connection + explicit target -> precise single-pair readout.
        if let connID = targetConn, let targetID = explicitTarget {
            let key = "\(connID)|\(targetID)"
            let snap = snapshotMap[key]
            let body = formatSingleSnapshot(
                connectionName: displayConn(connID),
                targetName: displayTarget(targetID),
                snapshot: snap
            )
            return PolicyProposal(
                summary: "Inspect current access for \(displayConn(connID)) on \(displayTarget(targetID))",
                answer: body,
                connectionIDRaw: connID,
                targetIDRaw: targetID
            )
        }

        // Case B: Connection known, target NOT named -> inspect across every configured target.
        if let connID = targetConn {
            let targetList = context.targetIDs
            var lines: [String] = []
            lines.append("Current accesses for \(displayConn(connID)) across configured targets:")
            if targetList.isEmpty {
                lines.append("• No execution targets are currently configured.")
            } else {
                for tID in targetList {
                    let key = "\(connID)|\(tID)"
                    lines.append("• \(displayTarget(tID)): \(formatCompactSnapshotSummary(snapshotMap[key]))")
                }
            }
            return PolicyProposal(
                summary: "Inspect current accesses for \(displayConn(connID)) across all targets",
                answer: lines.joined(separator: "\n"),
                connectionIDRaw: connID,
                targetIDRaw: nil
            )
        }

        // Case C: Target named without connection, or neither specified -> summarize configured profiles + active targets.
        var lines: [String] = []
        if let targetID = explicitTarget {
            lines.append("Configured connection profiles for \(displayTarget(targetID)):")
            let matching = context.connectionIDs.compactMap { cID -> (String, PolicyProposalProfileSnapshot)? in
                guard let snap = snapshotMap["\(cID)|\(targetID)"] else { return nil }
                return (cID, snap)
            }
            if matching.isEmpty {
                lines.append("• All connections are currently at strict default (locked) on \(displayTarget(targetID)).")
            } else {
                for (cID, snap) in matching {
                    lines.append("• \(displayConn(cID)): \(formatCompactSnapshotSummary(snap))")
                }
            }
            return PolicyProposal(
                summary: "Inspect profiles for \(displayTarget(targetID))",
                answer: lines.joined(separator: "\n"),
                connectionIDRaw: nil,
                targetIDRaw: targetID
            )
        }

        // Neither connection nor target explicitly named.
        let unlocked = snapshotMap.values.filter { snap in
            snap.terminalEnabled || snap.screenCaptureEnabled || snap.guiInputEnabled
                || snap.bridgePushEnabled || snap.bridgePullEnabled
                || !snap.allowedAppIdentifiers.isEmpty || !snap.readOnlyFolders.isEmpty
                || !snap.readWriteFolders.isEmpty || !snap.allowedBrowserDomains.isEmpty
        }.sorted { "\($0.connectionIDRaw)|\($0.targetIDRaw)" < "\($1.connectionIDRaw)|\($1.targetIDRaw)" }

        if unlocked.isEmpty {
            let targetsSummary = context.targetIDs.map(displayTarget).joined(separator: ", ")
            let text = targetsSummary.isEmpty
                ? "All configured connection profiles are currently at strict default (locked)."
                : "All configured connection profiles are currently at strict default (locked). Configured targets: \(targetsSummary)."
            return PolicyProposal(
                summary: "Inspect active profile permissions",
                answer: text,
                connectionIDRaw: nil,
                targetIDRaw: nil
            )
        }

        lines.append("Profiles with granted capabilities:")
        for snap in unlocked {
            lines.append("• \(displayConn(snap.connectionIDRaw)) → \(displayTarget(snap.targetIDRaw)): \(formatCompactSnapshotSummary(snap))")
        }
        return PolicyProposal(
            summary: "Inspect unlocked connection profiles",
            answer: lines.joined(separator: "\n"),
            connectionIDRaw: nil,
            targetIDRaw: nil
        )
    }

    private static func formatTerminalBudgetText(_ budget: Int) -> String {
        budget == 0 ? "0 (unlimited)" : "\(budget) commands / session"
    }

    private static func formatGUIBudgetText(_ budget: Int) -> String {
        budget == 0 ? "0 (unlimited)" : "\(budget) actions / session"
    }

    private static func formatDurationText(_ seconds: Int) -> String {
        if seconds == 0 { return "per-action" }
        if seconds % 60 == 0 { return "\(seconds / 60)m" }
        return "\(seconds)s"
    }

    private static func formatCompactSnapshotSummary(_ snap: PolicyProposalProfileSnapshot?) -> String {
        guard let snap else {
            return "Strict default (all execution, capture, GUI, bridge, folders, and apps locked)"
        }
        var parts: [String] = []
        parts.append(
            snap.terminalEnabled
                ? "Terminal On (budget: \(formatTerminalBudgetText(snap.terminalCommandBudget)), \(formatDurationText(snap.terminalSessionDuration)), \(snap.terminalApprovalRequired ? "approval required" : "auto"))"
                : "Terminal Off"
        )
        parts.append(snap.screenCaptureEnabled ? "Screen Capture On" : "Screen Capture Off")
        parts.append(
            snap.guiInputEnabled
                ? "GUI Input On (budget: \(formatGUIBudgetText(snap.guiActionBudget)), \(formatDurationText(snap.guiSessionDuration)), \(snap.guiApprovalRequired ? "approval required" : "auto"))"
                : "GUI Input Off"
        )
        if snap.bridgePushEnabled || snap.bridgePullEnabled {
            parts.append("Bridge Push:\(snap.bridgePushEnabled ? "On" : "Off") Pull:\(snap.bridgePullEnabled ? "On" : "Off")")
        } else {
            parts.append("Bridge Off")
        }
        if !snap.allowedAppIdentifiers.isEmpty {
            parts.append("Apps: \(snap.allowedAppIdentifiers.joined(separator: ", "))")
        }
        if !snap.readWriteFolders.isEmpty {
            parts.append("RW Folders: \(snap.readWriteFolders.joined(separator: ", "))")
        }
        if !snap.readOnlyFolders.isEmpty {
            parts.append("RO Folders: \(snap.readOnlyFolders.joined(separator: ", "))")
        }
        if !snap.allowedBrowserDomains.isEmpty {
            parts.append("Domains: \(snap.allowedBrowserDomains.joined(separator: ", "))")
        }
        return parts.joined(separator: " | ")
    }

    private static func formatSingleSnapshot(
        connectionName: String,
        targetName: String,
        snapshot: PolicyProposalProfileSnapshot?
    ) -> String {
        guard let snap = snapshot else {
            return """
            \(connectionName) on \(targetName): Strict default (locked)
            • Terminal: Disabled (approval required)
            • Screen Capture: Disabled
            • GUI Control: Disabled (approval required)
            • File Bridge: Push Off, Pull Off
            • Allowed Apps: none
            • Folders: none
            • Browser Domains: none
            """
        }

        let appsText = snap.allowedAppIdentifiers.isEmpty ? "none" : snap.allowedAppIdentifiers.joined(separator: ", ")
        let roText = snap.readOnlyFolders.isEmpty ? "none" : snap.readOnlyFolders.joined(separator: ", ")
        let rwText = snap.readWriteFolders.isEmpty ? "none" : snap.readWriteFolders.joined(separator: ", ")
        let domainText = snap.allowedBrowserDomains.isEmpty ? "none" : snap.allowedBrowserDomains.joined(separator: ", ")

        return """
        \(connectionName) on \(targetName):
        • Terminal: \(snap.terminalEnabled ? "Enabled" : "Disabled") (budget: \(formatTerminalBudgetText(snap.terminalCommandBudget)), session: \(formatDurationText(snap.terminalSessionDuration)), approval: \(snap.terminalApprovalRequired ? "required" : "auto"))
        • Screen Capture: \(snap.screenCaptureEnabled ? "Enabled" : "Disabled")
        • GUI Control: \(snap.guiInputEnabled ? "Enabled" : "Disabled") (budget: \(formatGUIBudgetText(snap.guiActionBudget)), session: \(formatDurationText(snap.guiSessionDuration)), approval: \(snap.guiApprovalRequired ? "required" : "auto"))
        • File Bridge: Push \(snap.bridgePushEnabled ? "Enabled" : "Disabled"), Pull \(snap.bridgePullEnabled ? "Enabled" : "Disabled")
        • Allowed Apps: \(appsText)
        • Read-Only Folders: \(roText)
        • Read-Write Folders: \(rwText)
        • Browser Domains: \(domainText)
        """
    }

    // MARK: - Domain 3: Direct Imperative Policy Translator

    private static func parseConnectionPolicy(
        trimmed: String,
        lowered: String,
        connectionIDRaw: String?,
        targetIDRaw: String?,
        context: PolicyProposalContext
    ) -> PolicyProposal? {
        guard let connID = connectionIDRaw,
              let targetID = targetIDRaw,
              context.connectionIDs.contains(connID),
              context.targetIDs.contains(targetID) else {
            return nil
        }

        var proposal = PolicyProposal(
            summary: "",
            answer: nil,
            connectionIDRaw: connID,
            targetIDRaw: targetID
        )
        var summaryParts: [String] = []
        var didExtractAnyChange = false

        // 1. Starter preset phrases
        let presetMap: [(String, String, String)] = [
            ("strict default", ProfileStarterPreset.strictDefault.rawValue, "Apply Strict Default preset"),
            ("lock everything", ProfileStarterPreset.strictDefault.rawValue, "Apply Strict Default preset"),
            ("lock down", ProfileStarterPreset.strictDefault.rawValue, "Apply Strict Default preset"),
            ("read-only safe", ProfileStarterPreset.readOnlySafe.rawValue, "Apply Read-Only Safe preset"),
            ("read only safe", ProfileStarterPreset.readOnlySafe.rawValue, "Apply Read-Only Safe preset"),
            ("workspace terminal", ProfileStarterPreset.workspaceTerminal.rawValue, "Apply Workspace & Terminal preset"),
            ("coding workspace", ProfileStarterPreset.workspaceTerminal.rawValue, "Apply Workspace & Terminal preset"),
            ("full supervised desktop", ProfileStarterPreset.fullSupervisedDesktop.rawValue, "Apply Full Supervised Desktop preset"),
            ("full supervised", ProfileStarterPreset.fullSupervisedDesktop.rawValue, "Apply Full Supervised Desktop preset")
        ]
        for (phrase, raw, note) in presetMap where lowered.contains(phrase) {
            proposal.starterPresetRaw = raw
            summaryParts.append(note)
            didExtractAnyChange = true
            break
        }

        // 2. Parse original-case clauses in parallel with lowercased clauses (needed for folder paths / app names).
        let originalClauses = splitClauses(trimmed)
        let loweredClauses = originalClauses.map { $0.lowercased() }
        var inheritedPolarity: ClausePolarity?

        for (origClause, clause) in zip(originalClauses, loweredClauses) {
            let explicitNeg = hasNegativePolarity(clause)
            let explicitPos = hasPositivePolarity(clause)
            let hasBudgetVerb = containsBudgetVerb(clause)
            let hasApprovalSpec = clause.contains("approval") || clause.contains("auto-approve")

            let effectiveNeg: Bool
            let effectivePos: Bool
            if explicitNeg {
                effectiveNeg = true
                effectivePos = false
                inheritedPolarity = .disable
            } else if explicitPos {
                effectiveNeg = false
                effectivePos = true
                inheritedPolarity = .enable
            } else if !hasBudgetVerb && !hasApprovalSpec, let inherited = inheritedPolarity {
                effectiveNeg = (inherited == .disable)
                effectivePos = (inherited == .enable)
            } else {
                effectiveNeg = false
                effectivePos = false
            }

            // Terminal clauses (use whole-word app checks so "approval" does not match "app")
            let mentionsAppWord = containsWholeWord(clause, word: "app")
                || containsWholeWord(clause, word: "apps")
                || containsWholeWord(clause, word: "application")
                || containsWholeWord(clause, word: "applications")
            let mentionsTerminal = containsWholeWord(clause, word: "terminal")
                || containsWholeWord(clause, word: "shell")
                || clause.contains("command execution")
                || containsWholeWord(clause, word: "commands")
            let explicitTerminalGrant = (explicitPos && (mentionsTerminal || clause.contains("terminal access")))
                || clause.contains("terminal access")
            if mentionsTerminal && !mentionsAppWord {
                if let cap = extractBudgetCap(in: clause) {
                    proposal.terminalCommandBudget = cap
                    summaryParts.append(cap == 0 ? "Set terminal budget to 0 (unlimited)" : "Cap terminal commands at \(cap) commands / session")
                    didExtractAnyChange = true
                }
                if let secs = extractSessionDurationSeconds(in: clause) {
                    proposal.terminalSessionDuration = secs
                    summaryParts.append("Set terminal session to \(formatDurationText(secs))")
                    didExtractAnyChange = true
                }
                if clause.contains("no approval") || clause.contains("without approval") || clause.contains("auto-approve") {
                    proposal.terminalApprovalRequired = false
                    summaryParts.append("Allow terminal without per-action approval")
                    didExtractAnyChange = true
                } else if clause.contains("require approval")
                            || clause.contains("with approval")
                            || clause.contains("approval required")
                            || clause.contains("requiring approval") {
                    proposal.terminalApprovalRequired = true
                    summaryParts.append("Require terminal approval")
                    didExtractAnyChange = true
                }
                if effectiveNeg && !hasBudgetVerb && !clause.contains("without approval") && !clause.contains("no approval") {
                    proposal.terminalEnabled = false
                    summaryParts.append("Disable terminal")
                    didExtractAnyChange = true
                } else if explicitTerminalGrant || (effectivePos && !hasBudgetVerb) {
                    proposal.terminalEnabled = true
                    summaryParts.append("Enable terminal")
                    didExtractAnyChange = true
                }
            }

            // Screen capture clauses
            let mentionsScreen = clause.contains("screen capture")
                || clause.contains("screen recording")
                || containsWholeWord(clause, word: "screenshot")
                || containsWholeWord(clause, word: "screenshots")
            if mentionsScreen {
                if effectiveNeg {
                    proposal.screenCaptureEnabled = false
                    summaryParts.append("Disable screen capture")
                    didExtractAnyChange = true
                } else if effectivePos {
                    proposal.screenCaptureEnabled = true
                    summaryParts.append("Enable screen capture")
                    didExtractAnyChange = true
                }
            }

            // GUI control clauses
            let explicitGUIGrant = explicitPos && (clause.contains("gui access") || clause.contains("gui control") || clause.contains("gui input") || containsWholeWord(clause, word: "gui"))
            let mentionsGUI = containsWholeWord(clause, word: "gui")
                || clause.contains("gui control")
                || clause.contains("gui input")
                || clause.contains("gui actions")
                || clause.contains("mouse")
                || clause.contains("keyboard")
                || clause.contains("ui control")
            if mentionsGUI {
                if let cap = extractBudgetCap(in: clause) {
                    proposal.guiActionBudget = cap
                    summaryParts.append(cap == 0 ? "Set GUI budget to 0 (unlimited)" : "Cap GUI actions at \(cap) actions / session")
                    didExtractAnyChange = true
                }
                if let secs = extractSessionDurationSeconds(in: clause) {
                    proposal.guiSessionDuration = secs
                    summaryParts.append("Set GUI session to \(formatDurationText(secs))")
                    didExtractAnyChange = true
                }
                if clause.contains("no approval") || clause.contains("without approval") || clause.contains("auto-approve") {
                    proposal.guiApprovalRequired = false
                    summaryParts.append("Allow GUI without per-action approval")
                    didExtractAnyChange = true
                } else if clause.contains("require approval")
                            || clause.contains("with approval")
                            || clause.contains("approval required")
                            || clause.contains("requiring approval") {
                    proposal.guiApprovalRequired = true
                    summaryParts.append("Require GUI approval")
                    didExtractAnyChange = true
                }
                if effectiveNeg && !hasBudgetVerb && !clause.contains("without approval") && !clause.contains("no approval") {
                    proposal.guiInputEnabled = false
                    summaryParts.append("Disable GUI control")
                    didExtractAnyChange = true
                } else if (explicitGUIGrant && !hasBudgetVerb) || (effectivePos && !hasBudgetVerb) {
                    proposal.guiInputEnabled = true
                    summaryParts.append("Enable GUI control")
                    didExtractAnyChange = true
                }
            }

            // Bridge clauses
            if containsWholeWord(clause, word: "bridge") {
                let mentionsPush = containsWholeWord(clause, word: "push")
                let mentionsPull = containsWholeWord(clause, word: "pull")
                if effectiveNeg {
                    if mentionsPush || !mentionsPull { proposal.bridgePushEnabled = false }
                    if mentionsPull || !mentionsPush { proposal.bridgePullEnabled = false }
                    summaryParts.append("Disable file bridge")
                    didExtractAnyChange = true
                } else if effectivePos {
                    if mentionsPush || !mentionsPull { proposal.bridgePushEnabled = true }
                    if mentionsPull || !mentionsPush { proposal.bridgePullEnabled = true }
                    summaryParts.append("Enable file bridge")
                    didExtractAnyChange = true
                }
            }

            // Folder path clauses (both valid paths and traversal candidates so validator catches unsafe paths).
            let paths = extractPathCandidates(in: origClause)
            if !paths.isEmpty {
                let isReadWrite = clause.contains("read-write")
                    || clause.contains("read/write")
                    || clause.contains("writable")
                    || clause.contains("write access")
                    || clause.contains("edit access")
                for path in paths {
                    if isReadWrite {
                        if !proposal.readWriteFolders.contains(path) {
                            proposal.readWriteFolders.append(path)
                        }
                        summaryParts.append("Allow read-write folder \(path)")
                    } else {
                        if !proposal.readOnlyFolders.contains(path) {
                            proposal.readOnlyFolders.append(path)
                        }
                        summaryParts.append("Allow read-only folder \(path)")
                    }
                    didExtractAnyChange = true
                }
            }

            // Browser domain clauses
            if clause.contains("domain") || clause.contains("browser") || clause.contains("website") || clause.contains("site") {
                let domains = extractDomainCandidates(in: clause)
                for domain in domains {
                    if !proposal.allowedBrowserDomains.contains(domain) {
                        proposal.allowedBrowserDomains.append(domain)
                    }
                    summaryParts.append("Allow browser domain \(domain)")
                    didExtractAnyChange = true
                }
            }

            // App allowlist clauses (require explicit app wording so "Terminal access" / "approval" never triggers apps)
            if mentionsAppWord || containsWholeWord(clause, word: "launch") {
                let apps = extractAppIdentifiers(in: origClause, lowered: clause)
                for app in apps {
                    if !proposal.allowedAppIdentifiers.contains(app) {
                        proposal.allowedAppIdentifiers.append(app)
                    }
                    summaryParts.append("Allow app \(app)")
                    didExtractAnyChange = true
                }
            }
        }

        guard didExtractAnyChange else {
            return nil
        }

        let connLabel = context.connectionDisplayNames[connID] ?? connID
        let targetLabel = context.targetDisplayNames[targetID] ?? targetID
        proposal.summary = "\(connLabel) on \(targetLabel): " + summaryParts.joined(separator: ", ")
        return proposal
    }

    // MARK: - Token & Pattern Helpers

    private static func splitClauses(_ text: String) -> [String] {
        // Replace separators with a marker outside slashes/paths.
        var normalized = text
        for sep in [";", ", and ", " and ", " then ", ", "] {
            normalized = normalized.replacingOccurrences(of: sep, with: "\u{001F}", options: .caseInsensitive)
        }
        return normalized
            .split(separator: "\u{001F}")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private static func containsWholeWord(_ text: String, word: String) -> Bool {
        let escaped = NSRegularExpression.escapedPattern(for: word.lowercased())
        let pattern = "(?<![a-z0-9])\(escaped)(?![a-z0-9])"
        return text.range(of: pattern, options: .regularExpression) != nil
    }

    private static func containsPhrase(_ text: String, phrase: String) -> Bool {
        let escaped = NSRegularExpression.escapedPattern(for: phrase.lowercased())
        let pattern = "(?<![a-z0-9])\(escaped)(?![a-z0-9])"
        return text.range(of: pattern, options: .regularExpression) != nil
    }

    private static func hasPositivePolarity(_ clause: String) -> Bool {
        let verbs = ["enable", "grant", "give", "allow", "turn on", "activate", "unpause", "resume", "start", "auto-hide", "auto hide", "set"]
        return verbs.contains { containsPhrase(clause, phrase: $0) }
    }

    private static func hasNegativePolarity(_ clause: String) -> Bool {
        let verbs = ["disable", "revoke", "remove", "turn off", "disallow", "deny", "block", "pause", "stop", "don't", "do not", "never"]
        return verbs.contains { containsPhrase(clause, phrase: $0) }
    }

    private static func containsBudgetVerb(_ clause: String) -> Bool {
        let verbs = ["cap", "limit", "max", "budget", "at most", "unlimited"]
        return verbs.contains { containsPhrase(clause, phrase: $0) }
    }

    private static func extractBudgetCap(in clause: String) -> Int? {
        if containsWholeWord(clause, word: "unlimited") && (clause.contains("budget") || clause.contains("action") || clause.contains("command") || containsWholeWord(clause, word: "cap")) {
            return 0
        }
        // Explicit count + unit phrases like "20 commands" or "15 actions" work with or without "cap/limit/budget".
        let explicitUnitPattern = #"\b(\d+)\s+(?:actions|action|commands|command)\b"#
        if let regex = try? NSRegularExpression(pattern: explicitUnitPattern, options: []),
           let match = regex.firstMatch(in: clause, options: [], range: NSRange(clause.startIndex..., in: clause)),
           match.numberOfRanges > 1,
           let numRange = Range(match.range(at: 1), in: clause),
           let value = Int(clause[numRange]) {
            return value
        }
        guard containsBudgetVerb(clause) || clause.contains("budget") else {
            return nil
        }
        // Ignore duration numbers like "10-minute" when looking for action/command caps.
        let pattern = #"(?:cap|limit|budget|max|at most)[^0-9]{0,24}\b(\d+)\b(?!\s*-?\s*(?:minute|minutes|min|m|hour|hours|hr|day|days|d|second|seconds|sec|s)\b)"#
        if let regex = try? NSRegularExpression(pattern: pattern, options: []),
           let match = regex.firstMatch(in: clause, options: [], range: NSRange(clause.startIndex..., in: clause)),
           match.numberOfRanges > 1,
           let numRange = Range(match.range(at: 1), in: clause),
           let value = Int(clause[numRange]) {
            return value
        }
        return nil
    }

    private static func extractSessionDurationSeconds(in clause: String) -> Int? {
        if clause.contains("per-action") || clause.contains("per action") || clause.contains("per-command") || clause.contains("per command") {
            return 0
        }
        let dayPattern = #"\b(\d+)\s*-?\s*(?:days|day|d)\b"#
        if let regex = try? NSRegularExpression(pattern: dayPattern, options: []),
           let match = regex.firstMatch(in: clause, options: [], range: NSRange(clause.startIndex..., in: clause)),
           let numRange = Range(match.range(at: 1), in: clause),
           let days = Int(clause[numRange]) {
            return days * 86_400
        }
        let minutePattern = #"\b(\d+)\s*-?\s*(?:minutes|minute|mins|min)\b"#
        if let regex = try? NSRegularExpression(pattern: minutePattern, options: []),
           let match = regex.firstMatch(in: clause, options: [], range: NSRange(clause.startIndex..., in: clause)),
           let numRange = Range(match.range(at: 1), in: clause),
           let mins = Int(clause[numRange]) {
            return mins * 60
        }
        let hourPattern = #"\b(\d+)\s*-?\s*(?:hours|hour|hrs|hr)\b"#
        if let regex = try? NSRegularExpression(pattern: hourPattern, options: []),
           let match = regex.firstMatch(in: clause, options: [], range: NSRange(clause.startIndex..., in: clause)),
           let numRange = Range(match.range(at: 1), in: clause),
           let hrs = Int(clause[numRange]) {
            return hrs * 3600
        }
        let secPattern = #"\b(\d+)\s*-?\s*(?:seconds|second|secs|sec)\b"#
        if let regex = try? NSRegularExpression(pattern: secPattern, options: []),
           let match = regex.firstMatch(in: clause, options: [], range: NSRange(clause.startIndex..., in: clause)),
           let numRange = Range(match.range(at: 1), in: clause),
           let secs = Int(clause[numRange]) {
            return secs
        }
        return nil
    }

    private static func extractPathCandidates(in clause: String) -> [String] {
        let pattern = #"(?:~\/|\/|\.\.\/|\.\/)[^\s,;\"']+"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else {
            return []
        }
        let matches = regex.matches(in: clause, options: [], range: NSRange(clause.startIndex..., in: clause))
        var results: [String] = []
        for match in matches {
            if let range = Range(match.range, in: clause) {
                var token = String(clause[range])
                while let last = token.last, last == "." || last == ")" || last == "]" {
                    // Preserve `..` or trailing file extension only if not sentence-ending punctuation
                    if token.hasSuffix("..") { break }
                    token.removeLast()
                }
                if !token.isEmpty && !results.contains(token) {
                    results.append(token)
                }
            }
        }
        return results
    }

    private static func extractDomainCandidates(in clause: String) -> [String] {
        let pattern = #"(?:\*\.)?[a-z0-9][a-z0-9.-]*\.[a-z]{2,}"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else {
            return []
        }
        let matches = regex.matches(in: clause, options: [], range: NSRange(clause.startIndex..., in: clause))
        var results: [String] = []
        for match in matches {
            if let range = Range(match.range, in: clause) {
                let candidate = String(clause[range])
                if !results.contains(candidate) {
                    results.append(candidate)
                }
            }
        }
        return results
    }

    private static func extractAppIdentifiers(in origClause: String, lowered: String) -> [String] {
        var results: [String] = []
        let bundlePattern = #"\b[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+){2,}\b"#
        if let regex = try? NSRegularExpression(pattern: bundlePattern, options: []) {
            for match in regex.matches(in: origClause, options: [], range: NSRange(origClause.startIndex..., in: origClause)) {
                if let range = Range(match.range, in: origClause) {
                    let id = String(origClause[range])
                    if !results.contains(id) {
                        results.append(id)
                    }
                }
            }
        }
        let commonApps: [(String, String)] = [
            ("google chrome", "com.google.Chrome"),
            ("safari", "com.apple.Safari"),
            ("textedit", "com.apple.TextEdit"),
            ("finder", "com.apple.finder"),
            ("notes", "com.apple.Notes"),
            ("preview", "com.apple.Preview"),
            ("xcode", "com.apple.dt.Xcode"),
            ("slack", "com.tinyspeck.slackmacgap")
        ]
        for (name, bundleID) in commonApps where containsPhrase(lowered, phrase: name) {
            if !results.contains(bundleID) {
                results.append(bundleID)
            }
        }
        return results
    }

    // MARK: - NL-13 Navigation & Natural Action Command Resolvers

    /// Maps everyday navigation phrasings ("open telemetry", "show live event log",
    /// "allowed apps under access control", "check apple fm", etc.) deterministically
    /// into canonical `.` `AssistantNavigationTarget` destinations with zero LLM latency.
    public static func resolveNavigationIntent(in request: String) -> AssistantNavigationTarget? {
        let trimmed = request.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("/") else { return nil }
        if trimmed.hasPrefix(".") {
            return AssistantNavigationTarget(rawValue: trimmed.lowercased())
        }

        let lowered = trimmed.lowercased()
            .replacingOccurrences(of: "’", with: "'")
            .replacingOccurrences(of: "?", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // Handle "check for update(s)" explicitly before the "for " duration guard rejects it.
        let strippedForUpdate = lowered
            .replacingOccurrences(of: "please ", with: "")
            .replacingOccurrences(of: "can you ", with: "")
            .replacingOccurrences(of: "could you ", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if strippedForUpdate == "check for updates" || strippedForUpdate == "check for update" {
            return .settingsUpdates
        }

        // Guard against policy-mutation or inspection sentences that happen to contain words like "terminal" or "gui".
        let mutatingOrInspectGuards = [
            "allow ", "grant ", "give ", "enable ", "disable ", "turn on", "turn off",
            "revoke ", "deny ", "block ", "cap ", "limit ", "budget", "for ", "minutes",
            "hour", "hours", "commands", "actions", "what access", "what permission",
            "currently have", "switch to virtual", "change mode", "create a", "create project",
            "start a run", "start run", "export the latest run", "export run"
        ]
        if mutatingOrInspectGuards.contains(where: { lowered.contains($0) }) {
            return nil
        }

        // Reject bare "turn on/off animation" or atmosphere toggles (those belong to /atmosphere or visualGlobal).
        if lowered.contains("animation") || lowered.contains("motion") || lowered.contains("pause ") || lowered.contains("resume ") {
            return nil
        }

        let navVerbs = [
            "open ", "show ", "view ", "go to ", "goto ", "navigate to ", "take me to ",
            "bring up ", "pull up ", "jump to ", "display ", "check ", "launch ", "focus ",
            "where is ", "where are ", "find "
        ]
        let hasNavVerb = navVerbs.contains { lowered.hasPrefix($0) }
        // Strip leading polite filler / nav verb to inspect the noun phrase directly.
        var targetPhrase = lowered
        for filler in ["please ", "can you ", "could you "] {
            if targetPhrase.hasPrefix(filler) {
                targetPhrase = String(targetPhrase.dropFirst(filler.count))
            }
        }
        for verb in navVerbs {
            if targetPhrase.hasPrefix(verb) {
                targetPhrase = String(targetPhrase.dropFirst(verb.count))
                break
            }
        }
        for lead in ["the ", "my ", "me ", "up "] {
            if targetPhrase.hasPrefix(lead) {
                targetPhrase = String(targetPhrase.dropFirst(lead.count))
            }
        }
        targetPhrase = targetPhrase.trimmingCharacters(in: .whitespacesAndNewlines)

        // Most specific deep settings sub-tabs first.
        let orderedMappings: [(phrases: [String], target: AssistantNavigationTarget)] = [
            (["allowed apps", "allowed applications", "app allowlist", "app allow list", "approved apps", "allowed apps under access control", "apps allowlist"], .settingsAllowedApps),
            (["backup settings", "backups", "backup", "backup and transfer", "backup & transfer", "export settings", "import config", "import settings", "export config", "ssconfig", "restore settings", "settings backup"], .settingsBackups),
            (["assistant settings", "apple fm", "apple intelligence", "foundation models", "mini assistant settings", "assistant preferences", "assistant config"], .settingsAssistant),
            (["terminal settings", "shell settings", "terminal supervision", "command supervision", "shell config", "terminal config"], .settingsShell),
            (["gui settings", "gui supervision", "gui config", "mouse settings", "automation settings"], .settingsGUI),
            (["screen settings", "virtual display settings", "display settings", "screen capture settings", "vm settings"], .settingsScreen),
            (["shortcut settings", "shortcuts", "hotkeys", "hotkey settings", "keybindings", "keyboard shortcuts", "mini hud settings", "security settings"], .settingsShortcuts),
            (["layout settings", "layouts manager", "layouts settings", "saved layouts", "custom layouts", "layout manager", "layouts"], .settingsLayouts),
            (["update settings", "updates", "check for updates", "software updates", "release updates", "app update"], .settingsUpdates),
            (["appearance", "appearance settings", "theme settings", "themes", "theme", "desktop appearance", "desktop & appearance", "colors", "accent color"], .settingsAppearance),
            (["atmosphere settings", "atmosphere", "background studio", "backdrop studio"], .settingsAtmosphere),
            (["connection settings", "tunnel settings", "connections settings", "mcp settings", "openai tunnel", "connections & tunnel"], .settingsConnections),
            (["profile settings", "profiles", "connection profiles", "scope settings", "per-connection profiles"], .settingsProfiles),
            (["access control", "access settings", "permissions", "grants", "folders and drives", "folders & drives", "mounted volumes", "sensitive grants", "access"], .settingsAccess),
            (["settings", "preferences", "prefs", "configuration", "config", "options"], .settings),
            (["activity log", "audit log", "activity", "command history", "audit trail"], .activity),
            (["security monitor", "security", "security status", "threats", "kill switch monitor"], .security),
            (["documentation hub", "documentation", "docs", "user guide", "guides", "manual"], .docs),
            (["system readiness", "readiness", "readiness check", "permissions check", "tcc check"], .readiness),
            (["mission control", "overview", "all windows", "expose"], .mission),
            (["spotlight", "spotlight search", "quick search", "search"], .spotlight),
            (["mini assistant", "floating assistant", "assistant panel"], .mini),
            (["mini hud", "floating hud", "hud overlay"], .hud),
            (["close all windows", "close all", "dismiss all windows"], .closeAll),
            (["close window", "close this window", "close this", "close"], .close),
            (["minimize window", "minimize this window", "minimize this", "minimize"], .minimize),
            (["tile left", "snap left", "left half", "move left"], .tileLeft),
            (["tile right", "snap right", "right half", "move right"], .tileRight),
            (["center window", "center this window", "center"], .center),
            (["zoom window", "maximize window", "maximize", "restore window", "zoom"], .zoom),
            (["telemetry", "metrics", "governance", "governance & telemetry", "governance and telemetry", "live event log", "event log", "system metrics", "cpu usage", "ram usage", "performance"], .telemetry),
            (["execution matrix", "matrix", "tool matrix", "tool calls", "live tools", "call stream"], .matrix),
            (["live screen feed", "screen feed", "live feed", "viewport", "screen viewport", "feed"], .feed),
            (["structured terminal", "terminal", "shell", "console", "terminal window", "live terminal"], .terminal),
            (["approvals", "approval queue", "pending approvals", "approval center"], .approvals),
            (["projects and files", "projects & files", "projects", "runs", "project browser"], .projects),
            (["files", "artifacts", "file browser", "project files"], .files),
            (["connections", "mcp connections", "ai connections", "tunnel"], .connections),
            (["assistant", "sherman assistant", "chat", "ai assistant"], .assistant)
        ]

        for entry in orderedMappings {
            for phrase in entry.phrases {
                if targetPhrase == phrase || (hasNavVerb && containsPhrase(targetPhrase, phrase: phrase)) {
                    return entry.target
                }
            }
        }
        return nil
    }

    /// Maps everyday imperative natural-language phrases into canonical `/` `AssistantParsedActionStep`
    /// chains so `/target`, `/atmosphere`, `/project`, `/run`, and `/scope` work identically from NL or CLI.
    public static func resolveNaturalActionCommand(
        in request: String,
        context: PolicyProposalContext
    ) -> [AssistantParsedActionStep]? {
        let trimmed = request.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("/"), !trimmed.hasPrefix(".") else {
            return nil
        }
        let lowered = trimmed.lowercased()

        // 1. Atmosphere on/off (fixes "Turn on the animation on the background", "start background motion", etc.)
        if lowered.contains("atmosphere") || lowered.contains("background animation") || lowered.contains("background motion") || lowered.contains("animation on the background") || (lowered.contains("animation") && !lowered.contains("gui")) {
            let wantsOff = containsWholeWord(lowered, word: "pause")
                || containsWholeWord(lowered, word: "stop")
                || containsWholeWord(lowered, word: "freeze")
                || containsWholeWord(lowered, word: "halt")
                || containsPhrase(lowered, phrase: "turn off")
                || containsWholeWord(lowered, word: "disable")
            let wantsOn = containsWholeWord(lowered, word: "resume")
                || containsWholeWord(lowered, word: "unpause")
                || containsWholeWord(lowered, word: "start")
                || containsWholeWord(lowered, word: "play")
                || containsPhrase(lowered, phrase: "turn on")
                || containsWholeWord(lowered, word: "enable")
            if wantsOn != wantsOff && !lowered.contains("telemetry") {
                let onFlag = wantsOn
                return [
                    AssistantParsedActionStep(
                        id: "nl-atmosphere",
                        rawSegment: "/atmosphere \(onFlag ? "on" : "off")",
                        command: .setAtmosphere(enabled: onFlag),
                        effectiveConnectionIDRaw: nil,
                        effectiveTargetIDRaw: nil,
                        effectiveProjectName: nil,
                        displaySummary: onFlag ? "Resume Atmosphere animation" : "Pause Atmosphere animation"
                    )
                ]
            }
        }

        // 1b. Appearance mode (system / dark / light)
        if lowered.contains("light mode") || lowered.contains("light theme") || lowered.contains("light appearance") {
            return [
                AssistantParsedActionStep(
                    id: "nl-appearance-light",
                    rawSegment: "/appearance light",
                    command: .setAppearanceMode("light"),
                    effectiveConnectionIDRaw: nil,
                    effectiveTargetIDRaw: nil,
                    effectiveProjectName: nil,
                    displaySummary: "Set appearance mode to Light"
                )
            ]
        }
        if lowered.contains("dark mode") || lowered.contains("dark theme") || lowered.contains("dark appearance") {
            return [
                AssistantParsedActionStep(
                    id: "nl-appearance-dark",
                    rawSegment: "/appearance dark",
                    command: .setAppearanceMode("dark"),
                    effectiveConnectionIDRaw: nil,
                    effectiveTargetIDRaw: nil,
                    effectiveProjectName: nil,
                    displaySummary: "Set appearance mode to Dark"
                )
            ]
        }
        if lowered.contains("system appearance") || lowered.contains("system mode") || lowered.contains("system theme") || lowered.contains("follow system") {
            return [
                AssistantParsedActionStep(
                    id: "nl-appearance-system",
                    rawSegment: "/appearance system",
                    command: .setAppearanceMode("system"),
                    effectiveConnectionIDRaw: nil,
                    effectiveTargetIDRaw: nil,
                    effectiveProjectName: nil,
                    displaySummary: "Set appearance mode to System"
                )
            ]
        }

        // 2. Execution target mode switch ("change mode to virtual screen", "use local mac", "switch to agent vm", etc.)
        let modeTriggers = [
            "change mode to ", "switch mode to ", "set mode to ", "switch target to ",
            "change target to ", "switch to ", "change to ", "use "
        ]
        if let trigger = modeTriggers.first(where: { lowered.hasPrefix($0) }) {
            let rest = String(lowered.dropFirst(trigger.count)).trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
            let modeSynonyms: [(String, AssistantTargetMode)] = [
                ("virtual display", .virtualDisplay),
                ("virtual screen", .virtualDisplay),
                ("virtual extended display", .virtualDisplay),
                ("extended display", .virtualDisplay),
                ("local mac", .localMac),
                ("this mac", .localMac),
                ("my mac", .localMac),
                ("host mac", .localMac),
                ("agent vm", .agentVM),
                ("isolated vm", .agentVM),
                ("macos vm", .agentVM),
                ("linux vm", .agentVM),
                ("remote ssh", .ssh),
                ("ssh host", .ssh),
                ("ssh", .ssh),
                ("windows", .windows)
            ]
            for (phrase, mode) in modeSynonyms where rest == phrase || rest == "the \(phrase)" || rest == "mode \(phrase)" {
                return [
                    AssistantParsedActionStep(
                        id: "nl-target-\(mode.rawValue)",
                        rawSegment: "/target \(mode.rawValue)",
                        command: .setTargetMode(mode),
                        effectiveConnectionIDRaw: context.defaultConnectionIDRaw,
                        effectiveTargetIDRaw: context.defaultTargetIDRaw,
                        effectiveProjectName: nil,
                        displaySummary: "Switch target mode to \(mode.displayName)"
                    )
                ]
            }
        }

        // 3. Project create / switch ("create a new project called X", "use project Y", "switch to project Y")
        let createPatterns = [
            #"^(?:please\s+)?create\s+(?:a\s+)?(?:new\s+)?project\s+(?:called|named)\s+["']?([^"'.]+?)["']?\.?$"#,
            #"^(?:please\s+)?new\s+project\s+(?:called|named\s+)?["']?([^"'.]+?)["']?\.?$"#,
            #"^(?:please\s+)?create\s+(?:a\s+)?(?:new\s+)?project\s+["']?([a-zA-Z0-9][a-zA-Z0-9._ -]{0,60})["']?\.?$"#
        ]
        for pat in createPatterns {
            if let regex = try? NSRegularExpression(pattern: pat, options: [.caseInsensitive]),
               let match = regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
               let range = Range(match.range(at: 1), in: trimmed) {
                let name = String(trimmed[range]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !name.isEmpty {
                    return [
                        AssistantParsedActionStep(
                            id: "nl-project-create",
                            rawSegment: "/project create \(name)",
                            command: .createProject(name: name),
                            effectiveConnectionIDRaw: context.defaultConnectionIDRaw,
                            effectiveTargetIDRaw: context.defaultTargetIDRaw,
                            effectiveProjectName: name,
                            displaySummary: "Create project '\(name)'"
                        )
                    ]
                }
            }
        }

        let useProjPatterns = [
            #"^(?:please\s+)?(?:use|switch\s+to|select)\s+(?:the\s+)?project\s+["']?([^"'.]+?)["']?\.?$"#
        ]
        for pat in useProjPatterns {
            if let regex = try? NSRegularExpression(pattern: pat, options: [.caseInsensitive]),
               let match = regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
               let range = Range(match.range(at: 1), in: trimmed) {
                let name = String(trimmed[range]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !name.isEmpty {
                    return [
                        AssistantParsedActionStep(
                            id: "nl-project-use",
                            rawSegment: "/project use \(name)",
                            command: .useProject(name: name),
                            effectiveConnectionIDRaw: context.defaultConnectionIDRaw,
                            effectiveTargetIDRaw: context.defaultTargetIDRaw,
                            effectiveProjectName: name,
                            displaySummary: "Use project '\(name)'"
                        )
                    ]
                }
            }
        }

        // 4. Run start / export ("start a run", "start a new run named Y", "export the latest run", "export run as json")
        let runNamedPattern = #"^(?:please\s+)?start\s+(?:a\s+)?(?:new\s+)?run\s+(?:called|named)\s+["']?([^"'.]+?)["']?\.?$"#
        if let regex = try? NSRegularExpression(pattern: runNamedPattern, options: [.caseInsensitive]),
           let match = regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
           let range = Range(match.range(at: 1), in: trimmed) {
            let name = String(trimmed[range]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty {
                return [
                    AssistantParsedActionStep(
                        id: "nl-run-start-named",
                        rawSegment: "/run start \(name)",
                        command: .startRun(name: name),
                        effectiveConnectionIDRaw: context.defaultConnectionIDRaw,
                        effectiveTargetIDRaw: context.defaultTargetIDRaw,
                        effectiveProjectName: nil,
                        displaySummary: "Start run '\(name)'"
                    )
                ]
            }
        }
        let unnamedRunPhrases = ["start a run", "start a new run", "start run", "new run", "begin a run", "begin run"]
        let cleanedRun = lowered.trimmingCharacters(in: CharacterSet(charactersIn: ".! "))
        if unnamedRunPhrases.contains(cleanedRun) {
            return [
                AssistantParsedActionStep(
                    id: "nl-run-start",
                    rawSegment: "/run start",
                    command: .startRun(name: nil),
                    effectiveConnectionIDRaw: context.defaultConnectionIDRaw,
                    effectiveTargetIDRaw: context.defaultTargetIDRaw,
                    effectiveProjectName: nil,
                    displaySummary: "Start new run"
                )
            ]
        }

        let exportPatterns = [
            #"^(?:please\s+)?export\s+(?:the\s+)?(?:latest|current|active|last)?\s*run(?:\s+(?:as|to|in)\s+([a-zA-Z0-9]+))?\.?$"#
        ]
        for pat in exportPatterns {
            if let regex = try? NSRegularExpression(pattern: pat, options: [.caseInsensitive]),
               let match = regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)) {
                var fmt: String? = nil
                if match.numberOfRanges > 1, let r = Range(match.range(at: 1), in: trimmed) {
                    let cand = String(trimmed[r]).lowercased()
                    if AssistantCommandParser.supportedExportFormats.contains(cand) {
                        fmt = cand
                    }
                }
                let label = fmt?.uppercased() ?? "PDF"
                return [
                    AssistantParsedActionStep(
                        id: "nl-run-export",
                        rawSegment: fmt.map { "/run export \($0)" } ?? "/run export",
                        command: .exportRun(format: fmt),
                        effectiveConnectionIDRaw: context.defaultConnectionIDRaw,
                        effectiveTargetIDRaw: context.defaultTargetIDRaw,
                        effectiveProjectName: nil,
                        displaySummary: "Export run (\(label))"
                    )
                ]
            }
        }

        // 4b. Emergency stop, status, help, reconnect, disconnect, clear, reset, mode, layout, opacity
        let cleanExact = lowered.trimmingCharacters(in: CharacterSet(charactersIn: ".!? "))
        if ["emergency stop", "kill switch", "stop everything", "halt everything", "panic stop", "pause all sessions"].contains(cleanExact) {
            return [
                AssistantParsedActionStep(
                    id: "nl-stop",
                    rawSegment: "/stop",
                    command: .emergencyStop,
                    effectiveConnectionIDRaw: nil,
                    effectiveTargetIDRaw: nil,
                    effectiveProjectName: nil,
                    displaySummary: "Emergency stop / pause supervised execution"
                )
            ]
        }
        if ["status", "show status", "what is the status", "what's the status", "current status", "system status"].contains(cleanExact) {
            return [
                AssistantParsedActionStep(
                    id: "nl-status",
                    rawSegment: "/status",
                    command: .showStatus,
                    effectiveConnectionIDRaw: nil,
                    effectiveTargetIDRaw: nil,
                    effectiveProjectName: nil,
                    displaySummary: "Show current Sherman St status",
                    isStateMutating: false
                )
            ]
        }
        if ["help", "show help", "commands", "list commands", "what commands", "what can you do", "cheat sheet", "command list"].contains(cleanExact) {
            return [
                AssistantParsedActionStep(
                    id: "nl-help",
                    rawSegment: "/help",
                    command: .showHelp,
                    effectiveConnectionIDRaw: nil,
                    effectiveTargetIDRaw: nil,
                    effectiveProjectName: nil,
                    displaySummary: "Show / and . command cheat sheet",
                    isStateMutating: false
                )
            ]
        }
        if ["reconnect", "reconnect ssh", "reconnect remote", "reconnect target", "try reconnecting"].contains(cleanExact) {
            return [
                AssistantParsedActionStep(
                    id: "nl-reconnect",
                    rawSegment: "/reconnect",
                    command: .reconnect,
                    effectiveConnectionIDRaw: context.defaultConnectionIDRaw,
                    effectiveTargetIDRaw: context.defaultTargetIDRaw,
                    effectiveProjectName: nil,
                    displaySummary: "Reconnect active remote target"
                )
            ]
        }
        if ["disconnect", "disconnect ssh", "disconnect remote", "disconnect target", "drop connection"].contains(cleanExact) {
            return [
                AssistantParsedActionStep(
                    id: "nl-disconnect",
                    rawSegment: "/disconnect",
                    command: .disconnect,
                    effectiveConnectionIDRaw: context.defaultConnectionIDRaw,
                    effectiveTargetIDRaw: context.defaultTargetIDRaw,
                    effectiveProjectName: nil,
                    displaySummary: "Disconnect active remote target"
                )
            ]
        }
        if ["clear context", "clear scope", "reset scope", "clear active context"].contains(cleanExact) {
            return [
                AssistantParsedActionStep(
                    id: "nl-clear",
                    rawSegment: "/clear",
                    command: .clearContext(includeChat: false),
                    effectiveConnectionIDRaw: nil,
                    effectiveTargetIDRaw: nil,
                    effectiveProjectName: nil,
                    displaySummary: "Clear active scope, project & run context",
                    isStateMutating: false
                )
            ]
        }
        if ["clear chat", "clear conversation", "clear history", "clear messages"].contains(cleanExact) {
            return [
                AssistantParsedActionStep(
                    id: "nl-clear-chat",
                    rawSegment: "/clear chat",
                    command: .clearContext(includeChat: true),
                    effectiveConnectionIDRaw: nil,
                    effectiveTargetIDRaw: nil,
                    effectiveProjectName: nil,
                    displaySummary: "Clear conversation & active context",
                    isStateMutating: false
                )
            ]
        }
        if ["reset opacity", "reset window opacity", "reset window opacities", "reset opacities"].contains(cleanExact) {
            return [
                AssistantParsedActionStep(
                    id: "nl-reset-opacity",
                    rawSegment: "/reset opacity",
                    command: .resetTarget("opacity"),
                    effectiveConnectionIDRaw: nil,
                    effectiveTargetIDRaw: nil,
                    effectiveProjectName: nil,
                    displaySummary: "Reset all window opacities"
                )
            ]
        }
        if ["reset layout", "reset desktop layout", "default layout", "restore default layout"].contains(cleanExact) {
            return [
                AssistantParsedActionStep(
                    id: "nl-reset-layout",
                    rawSegment: "/reset layout",
                    command: .resetTarget("layout"),
                    effectiveConnectionIDRaw: nil,
                    effectiveTargetIDRaw: nil,
                    effectiveProjectName: nil,
                    displaySummary: "Reset desktop layout to default"
                )
            ]
        }
        if lowered.contains("classic split") || lowered.contains("split mode") || lowered.contains("split view") {
            return [
                AssistantParsedActionStep(
                    id: "nl-mode-split",
                    rawSegment: "/mode split",
                    command: .setWorkspaceMode("split"),
                    effectiveConnectionIDRaw: nil,
                    effectiveTargetIDRaw: nil,
                    effectiveProjectName: nil,
                    displaySummary: "Switch to Classic Split"
                )
            ]
        }
        if lowered.contains("obsidian desktop") || lowered.contains("obsidian mode") || lowered.contains("desktop mode") {
            return [
                AssistantParsedActionStep(
                    id: "nl-mode-obsidian",
                    rawSegment: "/mode obsidian",
                    command: .setWorkspaceMode("obsidian"),
                    effectiveConnectionIDRaw: nil,
                    effectiveTargetIDRaw: nil,
                    effectiveProjectName: nil,
                    displaySummary: "Switch to Obsidian Desktop"
                )
            ]
        }
        let layoutPhrases: [(phrases: [String], key: String)] = [
            (["assistant focus", "assistant layout"], "assistant-focus"),
            (["remote ops", "remote layout", "ssh layout"], "remote-ops"),
            (["all in one", "all-in-one", "command layout"], "all-in-one"),
            (["gui supervision layout", "supervision layout"], "gui-supervision"),
            (["coding layout", "code layout"], "coding"),
            (["security audit", "audit layout", "security layout"], "security-audit"),
            (["run review", "review layout"], "run-review"),
            (["sherman default", "default desktop layout"], "sherman-default")
        ]
        for entry in layoutPhrases {
            if entry.phrases.contains(where: { lowered.contains($0) }) {
                return [
                    AssistantParsedActionStep(
                        id: "nl-layout-\(entry.key)",
                        rawSegment: "/layout \(entry.key)",
                        command: .setLayout(presetKey: entry.key),
                        effectiveConnectionIDRaw: nil,
                        effectiveTargetIDRaw: nil,
                        effectiveProjectName: nil,
                        displaySummary: "Switch layout to \(entry.key)"
                    )
                ]
            }
        }
        let opacityPattern = #"(?:set\s+)?opacity\s+(?:to\s+)?(\d{2,3})\s*%?"#
        if let regex = try? NSRegularExpression(pattern: opacityPattern, options: [.caseInsensitive]),
           let match = regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
           let r = Range(match.range(at: 1), in: trimmed),
           let pct = Int(trimmed[r]), pct >= 35 && pct <= 100 {
            return [
                AssistantParsedActionStep(
                    id: "nl-opacity",
                    rawSegment: "/opacity \(pct)",
                    command: .setOpacity(percent: pct),
                    effectiveConnectionIDRaw: nil,
                    effectiveTargetIDRaw: nil,
                    effectiveProjectName: nil,
                    displaySummary: "Set focused window opacity to \(pct)%"
                )
            ]
        }

        // 5. Scope switch ("switch to ChatGPT on Local Mac", "use Claude with Agent VM")
        let scopeTriggers = ["switch to ", "use ", "select ", "scope to "]
        if let trigger = scopeTriggers.first(where: { lowered.hasPrefix($0) }),
           !lowered.contains("terminal") && !lowered.contains("shell") && !lowered.contains("gui") {
            let rest = String(lowered.dropFirst(trigger.count))
            for sep in [" on ", " with ", " -> ", " → "] {
                if let r = rest.range(of: sep) {
                    let left = String(rest[..<r.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                    let right = String(rest[r.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
                    if let connID = AssistantCommandParser.resolveConnectionByLabel(left, context: context),
                       let targetID = AssistantCommandParser.resolveTargetByLabel(right, context: context) {
                        let cl = context.connectionDisplayNames[connID] ?? connID
                        let tl = context.targetDisplayNames[targetID] ?? targetID
                        return [
                            AssistantParsedActionStep(
                                id: "nl-scope",
                                rawSegment: "/scope \(cl) -> \(tl)",
                                command: .setScope(connectionIDRaw: connID, targetIDRaw: targetID),
                                effectiveConnectionIDRaw: connID,
                                effectiveTargetIDRaw: targetID,
                                effectiveProjectName: nil,
                                displaySummary: "Set scope to \(cl) → \(tl)"
                            )
                        ]
                    }
                }
            }
        }

        return nil
    }
}
