import Foundation
import ShermanStCore

enum AssistantMessageRole: String, Equatable, Sendable {
    case user
    case assistant
}

enum AssistantProposalCardState: String, Equatable, Sendable {
    case pending
    case applied
    case discarded
    case superseded
    case reverted

    var label: String {
        switch self {
        case .pending: return "Pending"
        case .applied: return "Applied"
        case .discarded: return "Discarded"
        case .superseded: return "Superseded"
        case .reverted: return "Reverted"
        }
    }
}

struct AssistantProposalCard: Identifiable, Equatable, Sendable {
    let id: UUID
    let source: LocalPolicyTranslationSource
    let proposal: PolicyProposal
    let validation: PolicyProposalValidationResult
    var status: AssistantProposalCardState
    var privilegeExpansionConfirmed: Bool
    var statusNote: String?

    var canApply: Bool {
        guard status == .pending,
              validation.isValid,
              !validation.diff.isEmpty else {
            return false
        }
        if validation.diff.hasPrivilegeExpansions && !privilegeExpansionConfirmed {
            return false
        }
        return true
    }
}

struct AssistantActionPlan: Identifiable, Equatable, Sendable {
    let id: UUID
    let steps: [AssistantParsedActionStep]
    let carriedConnectionIDRaw: String?
    let carriedTargetIDRaw: String?
    let carriedProjectName: String?
    var status: AssistantProposalCardState
    var statusNote: String?
    var validation: PolicyProposalValidationResult? = nil
    var privilegeExpansionConfirmed: Bool = false

    var requiresPrivilegeConfirm: Bool {
        validation?.diff.hasPrivilegeExpansions == true
    }

    var canApply: Bool {
        guard status == .pending, !steps.isEmpty else { return false }
        if requiresPrivilegeConfirm && !privilegeExpansionConfirmed { return false }
        if let validation, !validation.isValid { return false }
        return true
    }
}

struct AssistantChatMessage: Identifiable, Equatable, Sendable {
    let id: UUID
    let role: AssistantMessageRole
    let text: String
    let timestamp: Date
    var source: LocalPolicyTranslationSource?
    var readOnlyAnswer: String?
    var card: AssistantProposalCard?
    var actionPlan: AssistantActionPlan? = nil
    var errorText: String?
}

struct AssistantStarterPrompt: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let prompt: String
    let symbol: String
}

/// Shared conversation + `.ssconfig` diff card state backing both the Full Assistant app
/// and the Menu-Bar Mini Assistant panel. Individual translation turns stay stateless.
@MainActor
final class AssistantSessionModel: ObservableObject {
    static let shared = AssistantSessionModel()

    nonisolated static let navigateNotification = Notification.Name("ShermanSt.assistantNavigate")
    nonisolated static let executeActionsNotification = Notification.Name("ShermanSt.assistantExecuteActions")

    static let starterPrompts: [AssistantStarterPrompt] = [
        AssistantStarterPrompt(
            id: "pause-atmosphere",
            title: "Pause Atmosphere",
            prompt: "Pause the Atmosphere background animation.",
            symbol: "sparkles"
        ),
        AssistantStarterPrompt(
            id: "inspect-chatgpt",
            title: "Show ChatGPT's access on This Mac",
            prompt: "What accesses does ChatGPT currently have on This Mac?",
            symbol: "magnifyingglass"
        ),
        AssistantStarterPrompt(
            id: "inspect-claude",
            title: "Show Claude Desktop's access",
            prompt: "What accesses does Claude Desktop have?",
            symbol: "checklist"
        ),
        AssistantStarterPrompt(
            id: "autohide-minihud",
            title: "Auto-hide Mini HUD when idle",
            prompt: "Auto-hide Mini HUD when idle.",
            symbol: "menubar.dock.rectangle"
        )
    ]

    @Published var messages: [AssistantChatMessage] = []
    @Published var promptText: String = ""
    @Published var isGenerating: Bool = false
    @Published var availability: LocalPolicyBrokerAvailability
    @Published var activeConnectionIDRaw: String? = nil
    @Published var activeTargetIDRaw: String? = nil
    @Published var activeProjectName: String? = nil
    @Published var activeRunName: String? = nil
    @Published private(set) var activeConnectionDisplayNames: [String: String] = [:]
    @Published private(set) var activeTargetDisplayNames: [String: String] = [:]
    @Published private(set) var lastAppliedCardID: UUID? = nil
    @Published private(set) var autocompleteState: AssistantAutocompleteState = .natural
    @Published var selectedSuggestionIndex: Int = 0
    @Published var errorMessage: String? = nil

    private var lastContext: PolicyProposalContext? = nil
    private var promptHistory: [String] = []
    private var historyIndex: Int? = nil
    private var historyDraft: String = ""
    private var projectNamesProvider: (@MainActor () -> [String])? = nil
    private let broker: any LocalPolicyBroker
    private let preferencesStore: AssistantPreferencesStore

    init(
        broker: any LocalPolicyBroker = makeDefaultLocalPolicyBroker(),
        preferencesStore: AssistantPreferencesStore = .shared
    ) {
        self.broker = broker
        self.preferencesStore = preferencesStore
        self.availability = broker.availability()
    }

    func refreshAvailability() {
        availability = broker.availability()
    }

    func configureProjectNamesProvider(_ provider: @escaping @MainActor () -> [String]) {
        projectNamesProvider = provider
    }

    func syncActiveProjectContext(projectName: String?, runName: String?) {
        activeProjectName = projectName
        activeRunName = runName
    }

    func refreshAutocomplete(
        coordinator: SettingsBundleCoordinator = .shared,
        scopeStore: ScopedProfileStore = .shared,
        scopeUIState: ProfileScopeUIState = .shared
    ) {
        let trimmed = promptText.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("/") || trimmed.hasPrefix(".") else {
            if autocompleteState != .natural {
                autocompleteState = .natural
                selectedSuggestionIndex = 0
            }
            return
        }
        let ctx: PolicyProposalContext
        if let cached = lastContext {
            ctx = cached
        } else {
            ctx = coordinator.buildPolicyProposalContext(
                scopeStore: scopeStore,
                scopeUIState: scopeUIState,
                activeConnectionIDRaw: activeConnectionIDRaw,
                activeTargetIDRaw: activeTargetIDRaw
            )
            lastContext = ctx
            activeConnectionDisplayNames = ctx.connectionDisplayNames
            activeTargetDisplayNames = ctx.targetDisplayNames
        }
        let projectNames = projectNamesProvider?() ?? []
        let next = AssistantCommandAutocomplete.inspect(
            input: promptText,
            context: ctx,
            projectNames: projectNames
        )
        autocompleteState = next
        if next.suggestions.isEmpty {
            selectedSuggestionIndex = 0
        } else if selectedSuggestionIndex >= next.suggestions.count {
            selectedSuggestionIndex = 0
        }
    }

    func moveSuggestionSelection(delta: Int) {
        let count = autocompleteState.suggestions.count
        guard count > 0 else { return }
        selectedSuggestionIndex = (selectedSuggestionIndex + delta + count) % count
    }

    func acceptSuggestion(
        _ suggestion: AssistantCommandSuggestion,
        coordinator: SettingsBundleCoordinator = .shared
    ) {
        promptText = suggestion.insertText
        selectedSuggestionIndex = 0
        refreshAutocomplete(coordinator: coordinator)
    }

    @discardableResult
    func acceptHighlightedSuggestion(coordinator: SettingsBundleCoordinator = .shared) -> Bool {
        let list = autocompleteState.suggestions
        guard autocompleteState.isPopupVisible, !list.isEmpty else { return false }
        let idx = min(max(0, selectedSuggestionIndex), list.count - 1)
        acceptSuggestion(list[idx], coordinator: coordinator)
        return true
    }

    var canSend: Bool {
        !isGenerating && !promptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var activeScopeDisplayLabel: String? {
        guard let conn = activeConnectionIDRaw, !conn.isEmpty else {
            return nil
        }
        let connLabel = activeConnectionDisplayNames[conn] ?? ConnectionID.parse(conn)?.shortDisplayName ?? conn
        if let target = activeTargetIDRaw, !target.isEmpty {
            let targetLabel = activeTargetDisplayNames[target] ?? TargetID.parse(target)?.displayName ?? target
            return "\(connLabel) → \(targetLabel)"
        }
        return connLabel
    }

    var activeScopeRawTooltip: String? {
        guard let conn = activeConnectionIDRaw, !conn.isEmpty else { return nil }
        if let target = activeTargetIDRaw, !target.isEmpty {
            return "\(conn) → \(target)"
        }
        return conn
    }

    func clearScope() {
        activeConnectionIDRaw = nil
        activeTargetIDRaw = nil
    }

    func clearConversation() {
        messages.removeAll()
        promptText = ""
        historyIndex = nil
        historyDraft = ""
        activeConnectionIDRaw = nil
        activeTargetIDRaw = nil
        lastAppliedCardID = nil
        autocompleteState = .natural
        selectedSuggestionIndex = 0
        errorMessage = nil
    }

    func dismissAutocomplete() {
        autocompleteState = .natural
        selectedSuggestionIndex = 0
    }

    func navigatePromptHistory(delta: Int) -> Bool {
        guard !promptHistory.isEmpty else { return false }
        if delta < 0 {
            if let current = historyIndex {
                let next = max(0, current - 1)
                historyIndex = next
                promptText = promptHistory[next]
            } else {
                historyDraft = promptText
                let next = promptHistory.count - 1
                historyIndex = next
                promptText = promptHistory[next]
            }
            return true
        } else if delta > 0 {
            guard let current = historyIndex else { return false }
            if current + 1 < promptHistory.count {
                let next = current + 1
                historyIndex = next
                promptText = promptHistory[next]
            } else {
                historyIndex = nil
                promptText = historyDraft
            }
            return true
        }
        return false
    }

    func runStarterPrompt(
        _ starter: AssistantStarterPrompt,
        coordinator: SettingsBundleCoordinator,
        scopeStore: ScopedProfileStore = .shared,
        scopeUIState: ProfileScopeUIState = .shared
    ) async {
        promptText = starter.prompt
        await sendPrompt(coordinator: coordinator, scopeStore: scopeStore, scopeUIState: scopeUIState)
    }

    func sendPrompt(
        coordinator: SettingsBundleCoordinator,
        scopeStore: ScopedProfileStore = .shared,
        scopeUIState: ProfileScopeUIState = .shared
    ) async {
        errorMessage = nil
        refreshAvailability()

        let submitted = promptText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !submitted.isEmpty, !isGenerating else { return }

        promptText = ""
        historyIndex = nil
        historyDraft = ""
        if promptHistory.last != submitted {
            promptHistory.append(submitted)
            if promptHistory.count > 50 {
                promptHistory.removeFirst(promptHistory.count - 50)
            }
        }
        autocompleteState = .natural
        selectedSuggestionIndex = 0
        isGenerating = true
        defer { isGenerating = false }

        let userMessage = AssistantChatMessage(
            id: UUID(),
            role: .user,
            text: submitted,
            timestamp: Date()
        )
        messages.append(userMessage)

        let context = coordinator.buildPolicyProposalContext(
            scopeStore: scopeStore,
            scopeUIState: scopeUIState,
            activeConnectionIDRaw: activeConnectionIDRaw,
            activeTargetIDRaw: activeTargetIDRaw
        )
        lastContext = context
        activeConnectionDisplayNames = context.connectionDisplayNames
        activeTargetDisplayNames = context.targetDisplayNames
        let current = coordinator.collectCurrentPayload()

        // 1. Explicit `/` or `.` two-prefix CLI commands
        if submitted.hasPrefix("/") || submitted.hasPrefix(".") {
            switch AssistantCommandParser.parse(submitted, context: context) {
            case .navigation(let target):
                handleNavigationTarget(target)
                return

            case .actions(let steps, let carriedConn, let carriedTarget, let carriedProject):
                stageActionPlan(
                    steps: steps,
                    carriedConn: carriedConn,
                    carriedTarget: carriedTarget,
                    carriedProject: carriedProject,
                    context: context,
                    current: current
                )
                return

            case .error(let parseErr):
                let detail = parseErr.expectedValues.isEmpty
                    ? "\(parseErr.message)\n\(parseErr.hint)"
                    : "\(parseErr.message)\n\(parseErr.hint)\nExpected: \(parseErr.expectedValues.joined(separator: ", "))"
                errorMessage = parseErr.message
                messages.append(
                    AssistantChatMessage(
                        id: UUID(),
                        role: .assistant,
                        text: parseErr.missingSlot.map { "Missing or invalid slot `\($0)`" } ?? "Command error",
                        timestamp: Date(),
                        source: .deterministic,
                        readOnlyAnswer: nil,
                        card: nil,
                        errorText: detail
                    )
                )
                return

            case .notACommand:
                break
            }
        }

        // 2. Layer 1 natural-language navigation intents (pure UI, executes immediately)
        if let navTarget = DeterministicPolicyTranslator.resolveNavigationIntent(in: submitted) {
            handleNavigationTarget(navTarget)
            return
        }

        // 3. Layer 1 natural-language action commands (/target, /project, /run, /scope).
        //    Pure `.setAtmosphere` / `.setAppearanceMode` NL phrases flow through
        //    `broker.proposeWithSource` so they produce full `.ssconfig` `AssistantProposalCard` items.
        if let nlSteps = DeterministicPolicyTranslator.resolveNaturalActionCommand(in: submitted, context: context),
           !nlSteps.isEmpty,
           !nlSteps.allSatisfy({
               switch $0.command {
               case .setAtmosphere, .setAppearanceMode: return true
               default: return false
               }
           }) {
            let last = nlSteps[nlSteps.count - 1]
            stageActionPlan(
                steps: nlSteps,
                carriedConn: last.effectiveConnectionIDRaw,
                carriedTarget: last.effectiveTargetIDRaw,
                carriedProject: last.effectiveProjectName,
                context: context,
                current: current
            )
            return
        }

        do {
            // Keep each broker turn stateless (pass empty conversation history).
            let result = try await broker.proposeWithSource(
                request: submitted,
                history: [],
                context: context,
                current: current
            )
            let generated = result.proposal
            let validated = PolicyProposalValidator.validate(
                proposal: generated,
                current: current,
                context: context
            )

            if let rejected = validated.rejectedReason {
                let errMsg = AssistantChatMessage(
                    id: UUID(),
                    role: .assistant,
                    text: "Could not prepare that change.",
                    timestamp: Date(),
                    source: result.source,
                    readOnlyAnswer: validated.answer,
                    card: nil,
                    errorText: rejected
                )
                messages.append(errMsg)
                errorMessage = rejected
                return
            }

            updateScopeFromTurn(proposal: generated, validated: validated, context: context)

            // Transition any prior pending card to .superseded when a new actionable proposal arrives.
            let hasDiff = !validated.diff.isEmpty
            if hasDiff {
                supersedePendingCards()
            }

            let card: AssistantProposalCard? = hasDiff ? AssistantProposalCard(
                id: UUID(),
                source: result.source,
                proposal: generated,
                validation: validated,
                status: .pending,
                privilegeExpansionConfirmed: false,
                statusNote: nil
            ) : nil

            let summaryText: String
            if let answer = validated.answer, !answer.isEmpty, !hasDiff {
                summaryText = generated.summary.isEmpty ? "Current configuration readout" : generated.summary
            } else if hasDiff {
                summaryText = generated.summary.isEmpty ? "Prepared validated settings change" : generated.summary
            } else {
                summaryText = generated.summary.isEmpty
                    ? "Settings already match this request (0 changes)."
                    : "\(generated.summary) (0 changes)"
            }

            let assistantMessage = AssistantChatMessage(
                id: UUID(),
                role: .assistant,
                text: summaryText,
                timestamp: Date(),
                source: result.source,
                readOnlyAnswer: validated.answer,
                card: card,
                errorText: nil
            )
            messages.append(assistantMessage)
        } catch {
            let errText = error.localizedDescription
            errorMessage = errText
            messages.append(
                AssistantChatMessage(
                    id: UUID(),
                    role: .assistant,
                    text: "Unable to process request.",
                    timestamp: Date(),
                    source: nil,
                    readOnlyAnswer: nil,
                    card: nil,
                    errorText: errText
                )
            )
        }
    }

    func setPrivilegeExpansionConfirmed(_ confirmed: Bool, forMessageID messageID: UUID) {
        guard let idx = messages.firstIndex(where: { $0.id == messageID }),
              var card = messages[idx].card,
              card.status == .pending else {
            return
        }
        card.privilegeExpansionConfirmed = confirmed
        messages[idx].card = card
    }

    func togglePrivilegeExpansionConfirmed(forMessageID messageID: UUID) {
        guard let idx = messages.firstIndex(where: { $0.id == messageID }),
              let card = messages[idx].card,
              card.status == .pending else {
            return
        }
        setPrivilegeExpansionConfirmed(!card.privilegeExpansionConfirmed, forMessageID: messageID)
    }

    @discardableResult
    func applyCard(
        messageID: UUID,
        coordinator: SettingsBundleCoordinator,
        isMiniContext: Bool = false,
        onAutoDismissMini: (() -> Void)? = nil
    ) -> Bool {
        guard let idx = messages.firstIndex(where: { $0.id == messageID }),
              var card = messages[idx].card,
              card.canApply else {
            return false
        }

        do {
            let envelope = try SettingsBundleCodec.buildEnvelope(
                payload: card.validation.payloadDelta,
                mode: .personal,
                appVersion: SettingsBundleCoordinator.currentAppVersion
            )
            var sections = Set<SettingsBundleSection>()
            if !card.validation.payloadDelta.appearancePreferences.isEmpty {
                sections.insert(.appearanceAndAtmosphere)
            }
            if !card.validation.payloadDelta.profiles.isEmpty {
                sections.insert(.profiles)
            }
            guard !sections.isEmpty else { return false }

            try coordinator.applyImport(
                envelope: envelope,
                sections: sections,
                strategy: .merge
            )

            card.status = .applied
            card.statusNote = "Applied with 0600 pre-import rollback snapshot."
            messages[idx].card = card
            lastAppliedCardID = card.id
            errorMessage = nil

            if isMiniContext && !preferencesStore.miniAssistantStayOpenAfterApply {
                onAutoDismissMini?()
            }
            return true
        } catch let bundleErr as SettingsBundleError {
            errorMessage = bundleErr.description
            messages[idx].errorText = bundleErr.description
            return false
        } catch {
            errorMessage = error.localizedDescription
            messages[idx].errorText = error.localizedDescription
            return false
        }
    }

    func discardCard(messageID: UUID) {
        guard let idx = messages.firstIndex(where: { $0.id == messageID }),
              var card = messages[idx].card,
              card.status == .pending else {
            return
        }
        card.status = .discarded
        card.statusNote = "Discarded without applying changes."
        messages[idx].card = card
    }

    @discardableResult
    func revertCard(messageID: UUID, coordinator: SettingsBundleCoordinator) -> Bool {
        guard let idx = messages.firstIndex(where: { $0.id == messageID }),
              var card = messages[idx].card,
              card.status == .applied,
              card.id == lastAppliedCardID else {
            return false
        }

        do {
            try coordinator.restorePreviousSettings()
            card.status = .reverted
            card.statusNote = "Reverted to pre-apply configuration."
            messages[idx].card = card
            lastAppliedCardID = nil
            errorMessage = nil
            return true
        } catch {
            errorMessage = error.localizedDescription
            messages[idx].errorText = error.localizedDescription
            return false
        }
    }

    // MARK: - Helpers

    private func handleNavigationTarget(_ target: AssistantNavigationTarget) {
        NotificationCenter.default.post(
            name: Self.navigateNotification,
            object: nil,
            userInfo: ["targetRaw": target.rawValue]
        )
        messages.append(
            AssistantChatMessage(
                id: UUID(),
                role: .assistant,
                text: "Opened \(target.displayName) (\(target.rawValue)).",
                timestamp: Date(),
                source: .deterministic
            )
        )
    }

    private func stageActionPlan(
        steps: [AssistantParsedActionStep],
        carriedConn: String?,
        carriedTarget: String?,
        carriedProject: String?,
        context: PolicyProposalContext,
        current: SettingsBundlePayload
    ) {
        // Immediate non-mutating / utility commands bypass the diff confirmation card.
        if steps.count == 1 {
            switch steps[0].command {
            case .showHelp:
                let actionLines = AssistantActionCommandName.allCases.map { "• `\($0.syntax)` — \($0.subtitle)" }
                let viewLines = AssistantNavigationTarget.allCases.map { "• `\($0.rawValue)` — \($0.displayName)" }
                let text = "Actions (`/`):\n" + actionLines.joined(separator: "\n") + "\n\nViews & Window Controls (`.`):\n" + viewLines.joined(separator: "\n")
                messages.append(
                    AssistantChatMessage(
                        id: UUID(),
                        role: .assistant,
                        text: "Available Sherman St commands",
                        timestamp: Date(),
                        source: .deterministic,
                        readOnlyAnswer: text
                    )
                )
                return
            case .showStatus:
                let mode = SupervisedGUIPolicyStore.shared.executionTargetMode.displayName
                let scopeText = activeScopeDisplayLabel ?? "None (global)"
                let projText = activeProjectName ?? "None"
                let runText = activeRunName ?? "None"
                let appearance = ShermanStThemeStore.shared.appearanceMode.displayName
                let text = """
                • Mode: \(mode)
                • Appearance: \(appearance)
                • Active Scope: \(scopeText)
                • Project: \(projText)
                • Active Run: \(runText)
                • Apple FM (Layer 2): \(availability.isAvailable ? "Ready" : "Unavailable")
                """
                messages.append(
                    AssistantChatMessage(
                        id: UUID(),
                        role: .assistant,
                        text: "Current Sherman St status",
                        timestamp: Date(),
                        source: .deterministic,
                        readOnlyAnswer: text
                    )
                )
                return
            case .clearContext(let includeChat):
                if includeChat {
                    clearConversation()
                } else {
                    clearScope()
                    activeProjectName = nil
                    activeRunName = nil
                    messages.append(
                        AssistantChatMessage(
                            id: UUID(),
                            role: .assistant,
                            text: "Cleared active scope, project, and run context.",
                            timestamp: Date(),
                            source: .deterministic
                        )
                    )
                }
                return
            default:
                break
            }
        }

        supersedePendingCards()

        // Compile any `/shell`, `/gui`, or `/atmosphere` steps into a validated `.ssconfig` diff preview.
        var combinedProposal: PolicyProposal? = nil
        var prefs: [String: String] = [:]
        var summaryParts: [String] = []

        for step in steps {
            summaryParts.append(step.displaySummary)
            switch step.command {
            case .setAtmosphere(let enabled):
                prefs["atmosphere.isPaused"] = enabled ? "false" : "true"
            case .setAppearanceMode(let modeRaw):
                prefs["theme.appearanceMode"] = modeRaw
            case .configureShell(let enabled, let durationSeconds, let commandLimit):
                let c = step.effectiveConnectionIDRaw ?? carriedConn
                let t = step.effectiveTargetIDRaw ?? carriedTarget
                var p = combinedProposal ?? PolicyProposal(summary: "", connectionIDRaw: c, targetIDRaw: t)
                p.connectionIDRaw = c
                p.targetIDRaw = t
                p.terminalEnabled = enabled
                if let durationSeconds { p.terminalSessionDuration = durationSeconds }
                if let commandLimit { p.terminalCommandBudget = commandLimit }
                combinedProposal = p
            case .configureGUI(let enabled, let durationSeconds, let actionLimit):
                let c = step.effectiveConnectionIDRaw ?? carriedConn
                let t = step.effectiveTargetIDRaw ?? carriedTarget
                var p = combinedProposal ?? PolicyProposal(summary: "", connectionIDRaw: c, targetIDRaw: t)
                p.connectionIDRaw = c
                p.targetIDRaw = t
                p.guiInputEnabled = enabled
                if let durationSeconds { p.guiSessionDuration = durationSeconds }
                if let actionLimit { p.guiActionBudget = actionLimit }
                combinedProposal = p
            default:
                break
            }
        }

        if !prefs.isEmpty {
            var p = combinedProposal ?? PolicyProposal(summary: "", connectionIDRaw: nil, targetIDRaw: nil)
            p.appearancePreferences.merge(prefs) { _, new in new }
            combinedProposal = p
        }

        var validated: PolicyProposalValidationResult? = nil
        if var p = combinedProposal {
            p.summary = summaryParts.joined(separator: " → ")
            let v = PolicyProposalValidator.validate(proposal: p, current: current, context: context)
            if let rejected = v.rejectedReason {
                errorMessage = rejected
                messages.append(
                    AssistantChatMessage(
                        id: UUID(),
                        role: .assistant,
                        text: "Could not stage action plan.",
                        timestamp: Date(),
                        source: .deterministic,
                        errorText: rejected
                    )
                )
                return
            }
            validated = v
        }

        let plan = AssistantActionPlan(
            id: UUID(),
            steps: steps,
            carriedConnectionIDRaw: carriedConn,
            carriedTargetIDRaw: carriedTarget,
            carriedProjectName: carriedProject,
            status: .pending,
            statusNote: "Review and Apply to execute \(steps.count) step\(steps.count == 1 ? "" : "s") left-to-right.",
            validation: validated,
            privilegeExpansionConfirmed: false
        )
        messages.append(
            AssistantChatMessage(
                id: UUID(),
                role: .assistant,
                text: "Prepared \(steps.count)-step action plan",
                timestamp: Date(),
                source: .deterministic,
                actionPlan: plan
            )
        )
    }

    func toggleActionPlanPrivilegeConfirmed(forMessageID messageID: UUID) {
        guard let idx = messages.firstIndex(where: { $0.id == messageID }),
              var plan = messages[idx].actionPlan,
              plan.status == .pending else { return }
        plan.privilegeExpansionConfirmed.toggle()
        messages[idx].actionPlan = plan
    }

    @discardableResult
    func applyActionPlan(
        messageID: UUID,
        coordinator: SettingsBundleCoordinator,
        isMiniContext: Bool = false,
        onAutoDismissMini: (() -> Void)? = nil
    ) -> Bool {
        guard let idx = messages.firstIndex(where: { $0.id == messageID }),
              var plan = messages[idx].actionPlan,
              plan.canApply else {
            return false
        }

        if let validation = plan.validation, !validation.diff.isEmpty {
            do {
                let envelope = try SettingsBundleCodec.buildEnvelope(
                    payload: validation.payloadDelta,
                    mode: .personal,
                    appVersion: SettingsBundleCoordinator.currentAppVersion
                )
                var sections = Set<SettingsBundleSection>()
                if !validation.payloadDelta.appearancePreferences.isEmpty {
                    sections.insert(.appearanceAndAtmosphere)
                }
                if !validation.payloadDelta.profiles.isEmpty {
                    sections.insert(.profiles)
                }
                if !sections.isEmpty {
                    try coordinator.applyImport(envelope: envelope, sections: sections, strategy: .merge)
                }
            } catch {
                errorMessage = error.localizedDescription
                messages[idx].errorText = error.localizedDescription
                return false
            }
        }

        if let c = plan.carriedConnectionIDRaw { activeConnectionIDRaw = c }
        if let t = plan.carriedTargetIDRaw { activeTargetIDRaw = t }
        if let p = plan.carriedProjectName { activeProjectName = p }

        NotificationCenter.default.post(
            name: Self.executeActionsNotification,
            object: nil,
            userInfo: ["steps": plan.steps]
        )

        plan.status = .applied
        plan.statusNote = "Executed \(plan.steps.count) step\(plan.steps.count == 1 ? "" : "s")."
        messages[idx].actionPlan = plan
        errorMessage = nil

        if isMiniContext && !preferencesStore.miniAssistantStayOpenAfterApply {
            onAutoDismissMini?()
        }
        return true
    }

    func discardActionPlan(messageID: UUID) {
        guard let idx = messages.firstIndex(where: { $0.id == messageID }),
              var plan = messages[idx].actionPlan,
              plan.status == .pending else { return }
        plan.status = .discarded
        plan.statusNote = "Discarded without executing."
        messages[idx].actionPlan = plan
    }

    private func supersedePendingCards() {
        for idx in messages.indices {
            if var card = messages[idx].card, card.status == .pending {
                card.status = .superseded
                card.statusNote = "Superseded by newer proposal."
                messages[idx].card = card
            }
            if var plan = messages[idx].actionPlan, plan.status == .pending {
                plan.status = .superseded
                plan.statusNote = "Superseded by newer action plan."
                messages[idx].actionPlan = plan
            }
        }
    }

    private func updateScopeFromTurn(
        proposal: PolicyProposal,
        validated: PolicyProposalValidationResult,
        context: PolicyProposalContext
    ) {
        if let profile = validated.payloadDelta.profiles.first {
            activeConnectionIDRaw = profile.scopeID.connectionID.rawValue
            activeTargetIDRaw = profile.scopeID.targetID.rawValue
            return
        }

        // Visual-global changes intentionally carry nil scope and never inherit active scope.
        let isPureVisual = !proposal.appearancePreferences.isEmpty
            && proposal.connectionIDRaw == nil
            && proposal.targetIDRaw == nil
            && proposal.answer == nil
        if isPureVisual {
            return
        }

        let prevConn = activeConnectionIDRaw
        let nextConn = proposal.connectionIDRaw?.trimmingCharacters(in: .whitespacesAndNewlines)
        let nextTarget = proposal.targetIDRaw?.trimmingCharacters(in: .whitespacesAndNewlines)

        if let c = nextConn, !c.isEmpty, context.connectionIDs.contains(c) {
            activeConnectionIDRaw = c
            if let t = nextTarget, !t.isEmpty, context.targetIDs.contains(t) {
                activeTargetIDRaw = t
            } else if prevConn != c {
                activeTargetIDRaw = nil
            }
        } else if let t = nextTarget, !t.isEmpty, context.targetIDs.contains(t) {
            activeTargetIDRaw = t
        }
    }
}
