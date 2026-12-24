import ShermanStCore
import SwiftUI

@MainActor
final class NaturalLanguageSetupSheetModel: ObservableObject {
    @Published var promptText: String = ""
    @Published var isGenerating: Bool = false
    @Published var availability: LocalPolicyBrokerAvailability = .unavailable(reason: "Checking availability…")
    @Published var proposal: PolicyProposal?
    @Published var validationResult: PolicyProposalValidationResult?
    @Published var privilegeExpansionConfirmed: Bool = false
    @Published var errorMessage: String?
    @Published var conversationHistory: [LocalPolicyConversationTurn] = []
    @Published var activeConnectionIDRaw: String?
    @Published var activeTargetIDRaw: String?
    @Published var translationSource: LocalPolicyTranslationSource?
    @Published private(set) var activeConnectionDisplayNames: [String: String] = [:]
    @Published private(set) var activeTargetDisplayNames: [String: String] = [:]

    private let broker: any LocalPolicyBroker

    init(
        broker: any LocalPolicyBroker = makeDefaultLocalPolicyBroker()
    ) {
        self.broker = broker
        self.availability = broker.availability()
        self.activeConnectionIDRaw = nil
        self.activeTargetIDRaw = nil
    }

    func refreshAvailability() {
        availability = broker.availability()
    }

    var canGenerate: Bool {
        !isGenerating &&
        !promptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var canApply: Bool {
        guard let result = validationResult,
              result.isValid,
              !result.diff.isEmpty else {
            return false
        }
        if result.diff.hasPrivilegeExpansions && !privilegeExpansionConfirmed {
            return false
        }
        return true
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

    func clearConversation() {
        conversationHistory.removeAll()
        proposal = nil
        validationResult = nil
        privilegeExpansionConfirmed = false
        errorMessage = nil
        promptText = ""
        activeConnectionIDRaw = nil
        activeTargetIDRaw = nil
        translationSource = nil
    }

    func generate(
        coordinator: SettingsBundleCoordinator,
        scopeStore: ScopedProfileStore = .shared,
        scopeUIState: ProfileScopeUIState = .shared
    ) async {
        errorMessage = nil
        proposal = nil
        validationResult = nil
        privilegeExpansionConfirmed = false
        translationSource = nil
        refreshAvailability()

        let submittedPrompt = promptText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !submittedPrompt.isEmpty else { return }

        isGenerating = true
        defer { isGenerating = false }

        let context = coordinator.buildPolicyProposalContext(
            scopeStore: scopeStore,
            scopeUIState: scopeUIState,
            activeConnectionIDRaw: activeConnectionIDRaw,
            activeTargetIDRaw: activeTargetIDRaw
        )
        activeConnectionDisplayNames = context.connectionDisplayNames
        activeTargetDisplayNames = context.targetDisplayNames
        let current = coordinator.collectCurrentPayload()

        do {
            let result = try await broker.proposeWithSource(
                request: submittedPrompt,
                history: conversationHistory,
                context: context,
                current: current
            )
            let generated = result.proposal
            let validated = PolicyProposalValidator.validate(
                proposal: generated,
                current: current,
                context: context
            )
            self.proposal = generated
            self.validationResult = validated
            self.translationSource = result.source
            if let rejected = validated.rejectedReason {
                self.errorMessage = rejected
            } else {
                // Update active follow-up scope when this turn resolved a concrete connection/target.
                if let profile = validated.payloadDelta.profiles.first {
                    activeConnectionIDRaw = profile.scopeID.connectionID.rawValue
                    activeTargetIDRaw = profile.scopeID.targetID.rawValue
                } else {
                    let prevConn = activeConnectionIDRaw
                    let nextConn = generated.connectionIDRaw?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let nextTarget = generated.targetIDRaw?.trimmingCharacters(in: .whitespacesAndNewlines)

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

                let turnSummary = validated.answer ?? (generated.summary.isEmpty ? "Evaluated proposal" : generated.summary)
                conversationHistory.append(
                    LocalPolicyConversationTurn(
                        userRequest: submittedPrompt,
                        assistantSummary: turnSummary,
                        activeConnectionIDRaw: activeConnectionIDRaw,
                        activeTargetIDRaw: activeTargetIDRaw
                    )
                )
                if conversationHistory.count > 6 {
                    conversationHistory.removeFirst(conversationHistory.count - 6)
                }
            }
        } catch {
            self.errorMessage = error.localizedDescription
        }
    }

    func apply(coordinator: SettingsBundleCoordinator) -> Bool {
        guard let result = validationResult, result.isValid, !result.diff.isEmpty else {
            return false
        }
        do {
            let envelope = try SettingsBundleCodec.buildEnvelope(
                payload: result.payloadDelta,
                mode: .personal,
                appVersion: SettingsBundleCoordinator.currentAppVersion
            )
            var sections = Set<SettingsBundleSection>()
            if !result.payloadDelta.appearancePreferences.isEmpty {
                sections.insert(.appearanceAndAtmosphere)
            }
            if !result.payloadDelta.profiles.isEmpty {
                sections.insert(.profiles)
            }
            guard !sections.isEmpty else { return false }

            try coordinator.applyImport(
                envelope: envelope,
                sections: sections,
                strategy: .merge
            )
            return true
        } catch let bundleErr as SettingsBundleError {
            errorMessage = bundleErr.description
            return false
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }
}

struct NaturalLanguageSetupSheet: View {
    @ObservedObject var coordinator: SettingsBundleCoordinator
    @ObservedObject var themeStore: ShermanStThemeStore
    var onClose: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss

    @StateObject private var model: NaturalLanguageSetupSheetModel

    private func closeWindow() {
        if let onClose { onClose() } else { dismiss() }
    }

    init(
        coordinator: SettingsBundleCoordinator,
        themeStore: ShermanStThemeStore,
        onClose: (() -> Void)? = nil,
        broker: any LocalPolicyBroker = makeDefaultLocalPolicyBroker()
    ) {
        self.coordinator = coordinator
        self.themeStore = themeStore
        self.onClose = onClose
        _model = StateObject(wrappedValue: NaturalLanguageSetupSheetModel(broker: broker))
    }

    var body: some View {
        ZStack {
            ObsidianTechnicalGridBackground(themeStore: themeStore)

            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 12) {
                    TintedIconBadge(systemName: "apple.intelligence", color: ObsidianPalette.cyan, size: 32)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("// ON-DEVICE AI SETUP ASSISTANT")
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(ObsidianPalette.cyan)
                        Text("Natural-Language Setup")
                            .font(.title3.weight(.semibold))
                    }
                    Spacer()
                    if !model.conversationHistory.isEmpty || model.proposal != nil || !model.promptText.isEmpty || model.activeConnectionIDRaw != nil {
                        ObsidianActionButton(title: "Clear Conversation", symbol: "arrow.counterclockwise", tint: ObsidianPalette.amber, compact: true) {
                            model.clearConversation()
                        }
                    }
                    if onClose == nil {
                        ObsidianActionButton(title: "Close", tint: .secondary, compact: true) {
                            closeWindow()
                        }
                    }
                }

                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if case .unavailable(let reason) = model.availability {
                            ThemedSurfaceCard(themeStore: themeStore, borderOverride: ObsidianPalette.amber.opacity(0.45)) {
                                HStack(alignment: .top, spacing: 10) {
                                    Image(systemName: "info.circle.fill")
                                        .foregroundStyle(ObsidianPalette.amber)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text("Instant Local Parser Active (Apple Intelligence Unavailable)")
                                            .font(.subheadline.weight(.semibold))
                                        Text("Direct commands, visual toggles, and permission questions still work immediately. Open-ended reasoning requires Apple Intelligence: \(reason)")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                    Spacer()
                                }
                            }
                        }

                        ThemedSurfaceCard(themeStore: themeStore) {
                            VStack(alignment: .leading, spacing: 10) {
                                HStack(spacing: 8) {
                                    Text("ASK OR DESCRIBE SETUP IN PLAIN ENGLISH")
                                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    if let scopeLabel = model.activeScopeDisplayLabel {
                                        Text("SCOPE: \(scopeLabel)")
                                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                                            .foregroundStyle(ObsidianPalette.teal)
                                            .lineLimit(1)
                                            .padding(.horizontal, 7)
                                            .padding(.vertical, 2)
                                            .background(ObsidianPalette.teal.opacity(0.12), in: Capsule())
                                            .overlay(Capsule().stroke(ObsidianPalette.teal.opacity(0.32), lineWidth: 1))
                                            .help(model.activeScopeRawTooltip ?? scopeLabel)
                                    }
                                }

                                Text("Examples: \"What accesses does Claude Desktop have on This Mac?\", \"Pause the Atmosphere background animation.\", or follow up with \"now disable terminal for it\".")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)

                                TextEditor(text: $model.promptText)
                                    .font(.system(size: 12))
                                    .scrollContentBackground(.hidden)
                                    .padding(8)
                                    .frame(minHeight: 72, maxHeight: 104)
                                    .background(ObsidianPalette.terminalBg, in: RoundedRectangle(cornerRadius: 8))
                                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(ObsidianPalette.cyan.opacity(0.32), lineWidth: 1))

                                HStack {
                                    Text(model.conversationHistory.isEmpty
                                         ? "Runs strictly offline. No secrets or Keychain items are shared with the model."
                                         : "Follow-up turns (\(model.conversationHistory.count)) preserve active scope; every edit requires review below.")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    ObsidianActionButton(
                                        title: model.isGenerating ? "Generating…" : "Generate Proposal",
                                        symbol: "sparkles",
                                        tint: ObsidianPalette.cyan,
                                        filled: true
                                    ) {
                                        Task {
                                            await model.generate(coordinator: coordinator)
                                        }
                                    }
                                    .disabled(!model.canGenerate)
                                }
                            }
                        }

                        if let err = model.errorMessage {
                            HStack(spacing: 8) {
                                Image(systemName: "xmark.octagon.fill")
                                    .foregroundStyle(ObsidianPalette.crimson)
                                Text(err)
                                    .font(.caption)
                                    .foregroundStyle(ObsidianPalette.crimson)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(ObsidianPalette.crimson.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
                            .overlay(RoundedRectangle(cornerRadius: 8).stroke(ObsidianPalette.crimson.opacity(0.35), lineWidth: 1))
                        }

                        if let validation = model.validationResult, let answer = validation.answer {
                            readOnlyAnswerCard(answer)
                        }

                        if let proposal = model.proposal, let validation = model.validationResult {
                            proposalSummaryCard(proposal, validation: validation)
                            if validation.isValid {
                                diffPreviewCard(validation.diff)
                            }
                        }
                    }
                }

                HStack(spacing: 10) {
                    if let validation = model.validationResult, validation.isValid, validation.diff.hasPrivilegeExpansions {
                        Button {
                            model.privilegeExpansionConfirmed.toggle()
                        } label: {
                            HStack(spacing: 7) {
                                Image(systemName: model.privilegeExpansionConfirmed ? "checkmark.square.fill" : "square")
                                    .foregroundStyle(model.privilegeExpansionConfirmed ? ObsidianPalette.amber : .secondary)
                                Text("Confirm privilege expansions")
                                    .font(.caption.weight(.semibold))
                                    .lineLimit(1)
                            }
                            .fixedSize(horizontal: true, vertical: false)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .focusEffectDisabled()
                    }
                    Spacer()
                    ObsidianActionButton(title: "Cancel", tint: .secondary) {
                        closeWindow()
                    }
                    ObsidianActionButton(
                        title: "Apply Proposal",
                        symbol: "checkmark.shield.fill",
                        tint: (model.validationResult?.diff.hasPrivilegeExpansions == true) ? ObsidianPalette.amber : ObsidianPalette.emerald,
                        filled: true
                    ) {
                        if model.apply(coordinator: coordinator) {
                            closeWindow()
                        }
                    }
                    .disabled(!model.canApply)
                }
            }
            .padding(20)
        }
        .frame(minWidth: 560, idealWidth: 700, maxWidth: .infinity, minHeight: 500, idealHeight: 650, maxHeight: .infinity)
        .preferredColorScheme(ShermanStThemeStore.shared.preferredColorScheme)
        .onAppear {
            model.refreshAvailability()
        }
    }

    private func readOnlyAnswerCard(_ answer: String) -> some View {
        ThemedSurfaceCard(themeStore: themeStore, borderOverride: ObsidianPalette.teal.opacity(0.45)) {
            VStack(alignment: .leading, spacing: 8) {
                Text("// CURRENT ANSWER (READ-ONLY)")
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(ObsidianPalette.teal)
                Text(answer)
                    .font(.subheadline)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
    }

    private func proposalSummaryCard(_ proposal: PolicyProposal, validation: PolicyProposalValidationResult) -> some View {
        ThemedSurfaceCard(themeStore: themeStore, borderOverride: ObsidianPalette.cyan.opacity(0.35)) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text("// PROPOSED SUMMARY")
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(ObsidianPalette.cyan)
                    Spacer()
                    if let source = model.translationSource {
                        let badgeTint = source == .deterministic ? ObsidianPalette.emerald : ObsidianPalette.cyan
                        Text(source.badgeLabel.uppercased())
                            .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(badgeTint)
                            .lineLimit(1)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(badgeTint.opacity(0.14), in: Capsule())
                            .overlay(Capsule().stroke(badgeTint.opacity(0.34), lineWidth: 1))
                    }
                }
                Text(proposal.summary.isEmpty ? "Validated policy proposal" : proposal.summary)
                    .font(.subheadline.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)

                if let note = proposal.note, !note.isEmpty {
                    Text(note)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if !validation.warnings.isEmpty || !validation.droppedItems.isEmpty {
                    Divider().overlay(ObsidianPalette.hairline)
                    ForEach(Array(validation.warnings.enumerated()), id: \.offset) { _, warning in
                        Text("Warning: \(warning)")
                            .font(.caption)
                            .foregroundStyle(ObsidianPalette.amber)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if !validation.droppedItems.isEmpty {
                        Text("Filtered out by validator: \(validation.droppedItems.joined(separator: ", "))")
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    private func diffPreviewCard(_ diff: SettingsBundleDiff) -> some View {
        ThemedSurfaceCard(themeStore: themeStore) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("// VALIDATED DIFF PREVIEW")
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(ObsidianPalette.emerald)
                    Spacer()
                    Text("\(diff.items.count) change\(diff.items.count == 1 ? "" : "s")")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(.secondary)
                }

                if diff.isEmpty {
                    Text("0 changes — read-only answer or settings already match this proposal.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    diffGroup("Privilege Expansions", tint: ObsidianPalette.crimson, items: diff.items.filter { $0.risk == .privilegeExpansion })
                    diffGroup("Tightening / Limits", tint: ObsidianPalette.teal, items: diff.items.filter { $0.risk == .tightening })
                    diffGroup("Missing Local Paths", tint: ObsidianPalette.amber, items: diff.items.filter { $0.risk == .missingPath })
                    diffGroup("Preferences & Cosmetic Changes", tint: ObsidianPalette.cyan, items: diff.items.filter { $0.risk == .cosmetic })
                }
            }
        }
    }

    @ViewBuilder
    private func diffGroup(_ title: String, tint: Color, items: [SettingsDiffItem]) -> some View {
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text("\(title.uppercased()) (\(items.count))")
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundStyle(tint)
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    VStack(alignment: .leading, spacing: 3) {
                        Text("[\(item.section.displayName)] \(item.summary) (\(displayKeyLabel(item.key)))")
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                            .help(item.key)
                        ForEach(Array(item.fieldDiffs.enumerated()), id: \.offset) { _, line in
                            Text("• \(line)")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(tint.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
                }
            }
        }
    }

    private func displayKeyLabel(_ rawKey: String) -> String {
        guard let scope = ProfileScopeID.parse(rawKey) else {
            return rawKey
        }
        let conn = model.activeConnectionDisplayNames[scope.connectionID.rawValue]
            ?? scope.connectionID.shortDisplayName
        let target = model.activeTargetDisplayNames[scope.targetID.rawValue]
            ?? scope.targetID.displayName
        return "\(conn) → \(target)"
    }
}
