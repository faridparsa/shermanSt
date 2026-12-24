import AppKit
import ShermanStCore
import SwiftUI

enum AssistantPresentationMode: Equatable, Sendable {
    case fullWindow
    case compactMini
}

struct ObsidianAuroraBorderOverlay: View {
    @ObservedObject var preferencesStore: AssistantPreferencesStore
    @ObservedObject var backdropStore: BackdropStudioStore
    let cornerRadius: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if preferencesStore.auroraBorderEnabled {
            let shouldAnimate = preferencesStore.auroraAnimateBorder
                && !reduceMotion
                && !backdropStore.config.isPaused
            let colors = preferencesStore.auroraBorderPreset.gradientColors
            let primary = preferencesStore.auroraBorderPreset.primaryColor

            if shouldAnimate {
                TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { context in
                    let angle = Angle.degrees(context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 12.0) * 30.0)
                    auroraStroke(colors: colors, primary: primary, angle: angle)
                }
                .allowsHitTesting(false)
            } else {
                auroraStroke(colors: colors, primary: primary, angle: .degrees(24))
                    .allowsHitTesting(false)
            }
        }
    }

    private func auroraStroke(colors: [Color], primary: Color, angle: Angle) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        return ZStack {
            shape
                .strokeBorder(
                    AngularGradient(colors: colors, center: .center, angle: angle),
                    lineWidth: 2.0
                )
                .blur(radius: 3.0)
                .opacity(0.62)

            shape
                .strokeBorder(
                    AngularGradient(colors: colors, center: .center, angle: angle),
                    lineWidth: 1.25
                )
                .opacity(0.92)
        }
        .shadow(color: primary.opacity(0.24), radius: 10, x: 0, y: 0)
    }
}

/// Shared Obsidian conversational UI backing both the Full Assistant app window
/// and the Menu-Bar Mini Assistant always-on-top panel.
struct AssistantChatView: View {
    @ObservedObject var session: AssistantSessionModel
    @ObservedObject var coordinator: SettingsBundleCoordinator
    @ObservedObject var themeStore: ShermanStThemeStore
    @ObservedObject var preferencesStore: AssistantPreferencesStore
    let mode: AssistantPresentationMode
    var onExpandToFullWindow: (() -> Void)? = nil
    var onAutoDismissMini: (() -> Void)? = nil
    @ObservedObject private var backdropStore = BackdropStudioStore.shared

    var body: some View {
        VStack(spacing: 0) {
            if mode == .fullWindow {
                fullWindowHeader
                Divider().overlay(ObsidianPalette.hairline)
            }

            if case .unavailable(let reason) = session.availability {
                HStack(spacing: 8) {
                    Image(systemName: "info.circle.fill")
                        .font(.caption)
                        .foregroundStyle(ObsidianPalette.amber)
                    Text("Instant local commands active • On-device AI fallback unavailable: \(reason)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(ObsidianPalette.amber.opacity(0.08))
                .overlay(alignment: .bottom) {
                    Rectangle().fill(ObsidianPalette.amber.opacity(0.22)).frame(height: 1)
                }
            }

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        if session.messages.isEmpty {
                            emptyStarterView
                        } else {
                            ForEach(session.messages) { msg in
                                messageRow(msg)
                                    .id(msg.id)
                            }
                        }
                        Color.clear
                            .frame(height: 1)
                            .id("assistant-bottom-anchor")
                    }
                    .padding(mode == .compactMini ? 12 : 16)
                }
                .onChange(of: session.messages.count) { _, _ in
                    withAnimation(.easeOut(duration: 0.18)) {
                        proxy.scrollTo("assistant-bottom-anchor", anchor: .bottom)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider().overlay(ObsidianPalette.hairline)

            composerArea
        }
        .background(ObsidianPalette.canvas.opacity(mode == .compactMini ? 0.96 : 0.72))
        .overlay {
            if mode == .fullWindow {
                ObsidianAuroraBorderOverlay(
                    preferencesStore: preferencesStore,
                    backdropStore: backdropStore,
                    cornerRadius: 10
                )
                .padding(2)
            }
        }
        .preferredColorScheme(ShermanStThemeStore.shared.preferredColorScheme)
        .onAppear {
            session.refreshAvailability()
        }
    }

    // MARK: - Header

    private var fullWindowHeader: some View {
        HStack(spacing: 10) {
            TintedIconBadge(systemName: "sparkles.rectangle.stack", color: ObsidianPalette.cyan, size: 28)
            VStack(alignment: .leading, spacing: 1) {
                Text("// ON-DEVICE ASSISTANT")
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundStyle(ObsidianPalette.cyan)
                Text("Inspect accesses, toggle visuals, or stage validated .ssconfig diffs.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            if !session.messages.isEmpty || session.activeConnectionIDRaw != nil || !session.promptText.isEmpty {
                ObsidianActionButton(
                    title: "Clear Conversation",
                    symbol: "arrow.counterclockwise",
                    tint: ObsidianPalette.amber,
                    compact: true
                ) {
                    session.clearConversation()
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(ObsidianPalette.terminalBg.opacity(0.82))
    }

    // MARK: - Empty Starter Prompts

    private var emptyStarterView: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Ask Sherman St")
                    .font(mode == .compactMini ? .subheadline.weight(.semibold) : .title3.weight(.semibold))
                Text(mode == .compactMini
                     ? "Type a command or question below to inspect access or stage validated changes."
                     : "Runs offline: Layer 1 handles common commands and lookups deterministically; Layer 2 handles open-ended setup on supported Apple Intelligence Macs.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if mode == .fullWindow {
                VStack(alignment: .leading, spacing: 8) {
                    Text("TRY A STARTER PROMPT")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundStyle(.secondary)

                    ForEach(AssistantSessionModel.starterPrompts) { starter in
                        Button {
                            Task {
                                await session.runStarterPrompt(starter, coordinator: coordinator)
                            }
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: starter.symbol)
                                    .font(.caption)
                                    .foregroundStyle(ObsidianPalette.cyan)
                                    .frame(width: 16)
                                Text(starter.title)
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Spacer()
                                Image(systemName: "arrow.up.right")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .background(ObsidianPalette.subtleFill, in: RoundedRectangle(cornerRadius: 8))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8)
                                    .strokeBorder(ObsidianPalette.cyan.opacity(0.22), lineWidth: 1)
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .focusEffectDisabled()
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }

    // MARK: - Chat Timeline Rows

    @ViewBuilder
    private func messageRow(_ msg: AssistantChatMessage) -> some View {
        if msg.role == .user {
            HStack {
                Spacer(minLength: 44)
                Text(msg.text)
                    .font(mode == .compactMini ? .caption : .subheadline)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(ObsidianPalette.cyan.opacity(0.20), in: RoundedRectangle(cornerRadius: 12))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12)
                            .strokeBorder(ObsidianPalette.cyan.opacity(0.42), lineWidth: 1)
                    )
                    .textSelection(.enabled)
            }
        } else {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(ObsidianPalette.cyan)
                    Text("Sherman Assistant")
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.secondary)

                    if let source = msg.source {
                        let tint = source == .deterministic ? ObsidianPalette.emerald : ObsidianPalette.cyan
                        Text(source.badgeLabel.uppercased())
                            .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(tint)
                            .lineLimit(1)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(tint.opacity(0.14), in: Capsule())
                            .overlay(Capsule().strokeBorder(tint.opacity(0.32), lineWidth: 1))
                    }
                    Spacer()
                }

                if let errText = msg.errorText, !errText.isEmpty {
                    HStack(alignment: .top, spacing: 7) {
                        Image(systemName: "xmark.octagon.fill")
                            .font(.caption)
                            .foregroundStyle(ObsidianPalette.crimson)
                        Text(errText)
                            .font(.caption)
                            .foregroundStyle(ObsidianPalette.crimson)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(9)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(ObsidianPalette.crimson.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(ObsidianPalette.crimson.opacity(0.34), lineWidth: 1))
                } else {
                    Text(msg.text)
                        .font(mode == .compactMini ? .caption.weight(.medium) : .subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let answer = msg.readOnlyAnswer, !answer.isEmpty {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("// READ-ONLY ACCESS SNAPSHOT")
                            .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(ObsidianPalette.teal)
                        Text(answer)
                            .font(mode == .compactMini ? .caption2.monospaced() : .caption.monospaced())
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(ObsidianPalette.terminalBg.opacity(0.85), in: RoundedRectangle(cornerRadius: 9))
                    .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(ObsidianPalette.teal.opacity(0.32), lineWidth: 1))
                }

                if let card = msg.card {
                    proposalCardView(card, messageID: msg.id)
                }

                if let plan = msg.actionPlan {
                    actionPlanCardView(plan, messageID: msg.id)
                }
            }
            .padding(11)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(ObsidianPalette.terminalBg.opacity(0.72), in: RoundedRectangle(cornerRadius: 11))
            .overlay(
                RoundedRectangle(cornerRadius: 11)
                    .strokeBorder(ObsidianPalette.hairline, lineWidth: 1)
            )
        }
    }

    // MARK: - Inline .ssconfig Diff Card

    private func proposalCardView(_ card: AssistantProposalCard, messageID: UUID) -> some View {
        let statusTint: Color = {
            switch card.status {
            case .pending: return ObsidianPalette.cyan
            case .applied: return ObsidianPalette.emerald
            case .discarded: return .secondary
            case .superseded: return ObsidianPalette.amber
            case .reverted: return ObsidianPalette.teal
            }
        }()

        return VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Text("// .SSCONFIG CHANGE CARD")
                    .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(statusTint)
                Spacer()
                Text(card.status.label.uppercased())
                    .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(statusTint)
                    .lineLimit(1)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(statusTint.opacity(0.14), in: Capsule())
                    .overlay(Capsule().strokeBorder(statusTint.opacity(0.36), lineWidth: 1))
            }

            if !card.validation.warnings.isEmpty {
                ForEach(Array(card.validation.warnings.enumerated()), id: \.offset) { _, warning in
                    Text("Warning: \(warning)")
                        .font(.caption2)
                        .foregroundStyle(ObsidianPalette.amber)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            let diff = card.validation.diff
            VStack(alignment: .leading, spacing: 6) {
                diffGroupSection(
                    title: "Privilege Expansions",
                    tint: ObsidianPalette.crimson,
                    items: diff.items.filter { $0.risk == .privilegeExpansion }
                )
                diffGroupSection(
                    title: "Tightening / Limits",
                    tint: ObsidianPalette.teal,
                    items: diff.items.filter { $0.risk == .tightening }
                )
                diffGroupSection(
                    title: "Missing Local Paths",
                    tint: ObsidianPalette.amber,
                    items: diff.items.filter { $0.risk == .missingPath }
                )
                diffGroupSection(
                    title: "Preferences & Cosmetic Changes",
                    tint: ObsidianPalette.cyan,
                    items: diff.items.filter { $0.risk == .cosmetic }
                )
            }

            if card.status == .pending && diff.hasPrivilegeExpansions {
                Button {
                    session.togglePrivilegeExpansionConfirmed(forMessageID: messageID)
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: card.privilegeExpansionConfirmed ? "checkmark.square.fill" : "square")
                            .foregroundStyle(card.privilegeExpansionConfirmed ? ObsidianPalette.amber : .secondary)
                        Text("Confirm privilege expansions")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
            }

            if let note = card.statusNote, !note.isEmpty {
                Text(note)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 8) {
                if card.status == .pending {
                    ObsidianActionButton(
                        title: "Apply",
                        symbol: "checkmark.shield.fill",
                        tint: diff.hasPrivilegeExpansions ? ObsidianPalette.amber : ObsidianPalette.emerald,
                        filled: true,
                        compact: true
                    ) {
                        _ = session.applyCard(
                            messageID: messageID,
                            coordinator: coordinator,
                            isMiniContext: (mode == .compactMini),
                            onAutoDismissMini: onAutoDismissMini
                        )
                    }
                    .disabled(!card.canApply)

                    ObsidianActionButton(
                        title: "Discard",
                        symbol: "xmark",
                        tint: .secondary,
                        compact: true
                    ) {
                        session.discardCard(messageID: messageID)
                    }
                } else if card.status == .applied && card.id == session.lastAppliedCardID {
                    ObsidianActionButton(
                        title: "Revert",
                        symbol: "arrow.uturn.backward.circle",
                        tint: ObsidianPalette.amber,
                        filled: true,
                        compact: true
                    ) {
                        _ = session.revertCard(messageID: messageID, coordinator: coordinator)
                    }
                    .disabled(!coordinator.hasRollbackSnapshot)
                }
                Spacer()
            }
        }
        .padding(10)
        .background(ObsidianPalette.terminalBg.opacity(0.76), in: RoundedRectangle(cornerRadius: 9))
        .overlay(
            RoundedRectangle(cornerRadius: 9)
                .strokeBorder(statusTint.opacity(0.32), lineWidth: 1)
        )
    }

    @ViewBuilder
    private func diffGroupSection(title: String, tint: Color, items: [SettingsDiffItem]) -> some View {
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text("\(title.uppercased()) (\(items.count))")
                    .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(tint)

                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    VStack(alignment: .leading, spacing: 2) {
                        Text("[\(item.section.displayName)] \(item.summary) (\(displayKeyLabel(item.key)))")
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                            .help(item.key)
                        ForEach(Array(item.fieldDiffs.enumerated()), id: \.offset) { _, line in
                            Text("• \(line)")
                                .font(.system(size: 9.5, design: .monospaced))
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
        let conn = session.activeConnectionDisplayNames[scope.connectionID.rawValue]
            ?? scope.connectionID.shortDisplayName
        let target = session.activeTargetDisplayNames[scope.targetID.rawValue]
            ?? scope.targetID.displayName
        return "\(conn) → \(target)"
    }

    // MARK: - Inline `/` Action Plan Card

    private func actionPlanCardView(_ plan: AssistantActionPlan, messageID: UUID) -> some View {
        let statusTint: Color = {
            switch plan.status {
            case .pending: return ObsidianPalette.cyan
            case .applied: return ObsidianPalette.emerald
            case .discarded: return .secondary
            case .superseded: return ObsidianPalette.amber
            case .reverted: return ObsidianPalette.teal
            }
        }()

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("// ACTION PLAN (\(plan.steps.count) \(plan.steps.count == 1 ? "STEP" : "STEPS"))")
                    .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(statusTint)
                Spacer()
                Text(plan.status.label.uppercased())
                    .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(statusTint)
                    .lineLimit(1)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(statusTint.opacity(0.14), in: Capsule())
                    .overlay(Capsule().strokeBorder(statusTint.opacity(0.36), lineWidth: 1))
            }

            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(plan.steps.enumerated()), id: \.element.id) { idx, step in
                    HStack(alignment: .top, spacing: 6) {
                        Text("\(idx + 1).")
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(ObsidianPalette.cyan)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(step.displaySummary)
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                            Text(step.rawSegment)
                                .font(.system(size: 9, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        Spacer(minLength: 4)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(ObsidianPalette.subtleFill, in: RoundedRectangle(cornerRadius: 6))
                }
            }

            if let diff = plan.validation?.diff, !diff.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    diffGroupSection(
                        title: "Privilege Expansions",
                        tint: ObsidianPalette.crimson,
                        items: diff.items.filter { $0.risk == .privilegeExpansion }
                    )
                    diffGroupSection(
                        title: "Tightening / Limits",
                        tint: ObsidianPalette.teal,
                        items: diff.items.filter { $0.risk == .tightening }
                    )
                    diffGroupSection(
                        title: "Preferences & Cosmetic Changes",
                        tint: ObsidianPalette.cyan,
                        items: diff.items.filter { $0.risk == .cosmetic }
                    )
                }
            }

            if plan.status == .pending && plan.requiresPrivilegeConfirm {
                Button {
                    session.toggleActionPlanPrivilegeConfirmed(forMessageID: messageID)
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: plan.privilegeExpansionConfirmed ? "checkmark.square.fill" : "square")
                            .foregroundStyle(plan.privilegeExpansionConfirmed ? ObsidianPalette.amber : .secondary)
                        Text("Confirm privilege expansions")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
            }

            if let note = plan.statusNote, !note.isEmpty {
                Text(note)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if plan.status == .pending {
                HStack(spacing: 8) {
                    ObsidianActionButton(
                        title: "Apply",
                        symbol: "checkmark.shield.fill",
                        tint: plan.requiresPrivilegeConfirm ? ObsidianPalette.amber : ObsidianPalette.emerald,
                        filled: true,
                        compact: true
                    ) {
                        _ = session.applyActionPlan(
                            messageID: messageID,
                            coordinator: coordinator,
                            isMiniContext: (mode == .compactMini),
                            onAutoDismissMini: onAutoDismissMini
                        )
                    }
                    .disabled(!plan.canApply)

                    ObsidianActionButton(
                        title: "Discard",
                        symbol: "xmark",
                        tint: .secondary,
                        compact: true
                    ) {
                        session.discardActionPlan(messageID: messageID)
                    }
                    Spacer()
                }
            }
        }
        .padding(10)
        .background(ObsidianPalette.terminalBg.opacity(0.76), in: RoundedRectangle(cornerRadius: 9))
        .overlay(
            RoundedRectangle(cornerRadius: 9)
                .strokeBorder(statusTint.opacity(0.32), lineWidth: 1)
        )
    }

    // MARK: - Composer, Autocomplete Popup & Live Schema Breadcrumb

    private var composerArea: some View {
        VStack(alignment: .leading, spacing: 7) {
            if session.autocompleteState.isPopupVisible {
                autocompletePopupView(session.autocompleteState)
            }

            schemaBreadcrumbStrip

            HStack(alignment: .bottom, spacing: 8) {
                TextField(
                    "Type / for actions, . for views, or ask…",
                    text: $session.promptText,
                    axis: .vertical
                )
                .lineLimit(1...4)
                .textFieldStyle(.obsidian(accent: ObsidianPalette.cyan, monospaced: false))
                .onChange(of: session.promptText) { _, _ in
                    session.refreshAutocomplete(coordinator: coordinator)
                }
                .onKeyPress(.upArrow) {
                    if session.autocompleteState.isPopupVisible {
                        session.moveSuggestionSelection(delta: -1)
                        return .handled
                    }
                    return session.navigatePromptHistory(delta: -1) ? .handled : .ignored
                }
                .onKeyPress(.downArrow) {
                    if session.autocompleteState.isPopupVisible {
                        session.moveSuggestionSelection(delta: 1)
                        return .handled
                    }
                    return session.navigatePromptHistory(delta: 1) ? .handled : .ignored
                }
                .onKeyPress(.escape) {
                    if session.autocompleteState.isPopupVisible {
                        session.dismissAutocomplete()
                        return .handled
                    }
                    if !session.promptText.isEmpty {
                        session.promptText = ""
                        return .handled
                    }
                    return .ignored
                }
                .onKeyPress(.tab) {
                    guard session.autocompleteState.isPopupVisible else { return .ignored }
                    return session.acceptHighlightedSuggestion(coordinator: coordinator) ? .handled : .ignored
                }
                .onKeyPress(phases: .down) { press in
                    guard press.key == .return else { return .ignored }
                    if press.modifiers.contains(.shift) {
                        return .ignored
                    }
                    if session.autocompleteState.isPopupVisible && !session.autocompleteState.suggestions.isEmpty {
                        let list = session.autocompleteState.suggestions
                        let idx = min(max(0, session.selectedSuggestionIndex), list.count - 1)
                        let picked = list[idx]
                        if !picked.isFinalStep || session.promptText.trimmingCharacters(in: .whitespaces) != picked.insertText.trimmingCharacters(in: .whitespaces) {
                            session.acceptSuggestion(picked, coordinator: coordinator)
                            return .handled
                        }
                    }
                    guard session.canSend else { return .handled }
                    Task {
                        await session.sendPrompt(coordinator: coordinator)
                    }
                    return .handled
                }
                .onSubmit {
                    guard session.canSend else { return }
                    Task {
                        await session.sendPrompt(coordinator: coordinator)
                    }
                }

                ObsidianActionButton(
                    title: session.isGenerating ? "Thinking…" : "Send",
                    symbol: "arrow.up.circle.fill",
                    tint: ObsidianPalette.cyan,
                    filled: true,
                    compact: true
                ) {
                    Task {
                        await session.sendPrompt(coordinator: coordinator)
                    }
                }
                .disabled(!session.canSend)
            }

            if mode == .compactMini && (!session.messages.isEmpty || session.activeConnectionIDRaw != nil) {
                HStack {
                    Button {
                        session.clearConversation()
                    } label: {
                        Text("Clear Conversation")
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .foregroundStyle(ObsidianPalette.amber)
                            .lineLimit(1)
                    }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                    Spacer()
                }
            }
        }
        .padding(mode == .compactMini ? 11 : 14)
        .background(ObsidianPalette.terminalBg.opacity(0.82))
    }

    private func prefixTooltip(for kind: AssistantCommandPrefixKind) -> String {
        switch kind {
        case .actionSlash:
            return "Action mode (/): changes settings, scopes, projects, or runs."
        case .viewDot:
            return "View mode (.): opens windows and Settings tabs without changing settings."
        case .natural:
            return "Chat mode: natural language (Layer 1 rules, then Apple Foundation Models)."
        }
    }

    private var schemaBreadcrumbStrip: some View {
        let state = session.autocompleteState
        let prefixTint: Color = {
            switch state.prefixKind {
            case .actionSlash: return ObsidianPalette.cyan
            case .viewDot: return ObsidianPalette.emerald
            case .natural: return .secondary
            }
        }()

        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                Text(state.prefixKind.badgeLabel)
                    .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(prefixTint)
                    .lineLimit(1)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(prefixTint.opacity(0.14), in: Capsule())
                    .overlay(Capsule().strokeBorder(prefixTint.opacity(0.32), lineWidth: 1))
                    .help(prefixTooltip(for: state.prefixKind))

                if let scopeLabel = session.activeScopeDisplayLabel {
                    HStack(spacing: 4) {
                        Text(scopeLabel)
                            .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(ObsidianPalette.teal)
                            .lineLimit(1)
                        Button {
                            session.clearScope()
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 10))
                                .foregroundStyle(ObsidianPalette.teal.opacity(0.85))
                        }
                        .buttonStyle(.plain)
                        .focusEffectDisabled()
                        .help("Clear follow-up scope")
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(ObsidianPalette.teal.opacity(0.14), in: Capsule())
                    .overlay(Capsule().strokeBorder(ObsidianPalette.teal.opacity(0.30), lineWidth: 1))
                    .help(session.activeScopeRawTooltip ?? scopeLabel)
                }

                if let proj = session.activeProjectName, !proj.isEmpty {
                    let runSuffix = session.activeRunName.map { " / \($0)" } ?? ""
                    Text("PROJ: \(proj)\(runSuffix)")
                        .font(.system(size: 8.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(ObsidianPalette.emerald)
                        .lineLimit(1)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(ObsidianPalette.emerald.opacity(0.12), in: Capsule())
                        .overlay(Capsule().strokeBorder(ObsidianPalette.emerald.opacity(0.28), lineWidth: 1))
                }

                if let slot = state.nextSlot, !slot.isEmpty {
                    let cmdLabel = state.activeCommandName.map { "\($0) " } ?? ""
                    Text("NEXT: \(cmdLabel)\(slot)")
                        .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(ObsidianPalette.amber)
                        .lineLimit(1)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(ObsidianPalette.amber.opacity(0.12), in: Capsule())
                        .overlay(Capsule().strokeBorder(ObsidianPalette.amber.opacity(0.30), lineWidth: 1))
                }
            }
        }
    }

    @ViewBuilder
    private func autocompletePopupView(_ state: AssistantAutocompleteState) -> some View {
        let accent = state.prefixKind == .viewDot ? ObsidianPalette.emerald : ObsidianPalette.cyan
        if mode == .compactMini {
            // Minimal single-row picker for Mini Assistant
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    ForEach(Array(state.suggestions.prefix(8).enumerated()), id: \.element.id) { idx, item in
                        let isSelected = (idx == session.selectedSuggestionIndex)
                        Button {
                            session.acceptSuggestion(item, coordinator: coordinator)
                        } label: {
                            Text(item.title)
                                .font(.system(size: 9.5, weight: isSelected ? .bold : .medium, design: .monospaced))
                                .foregroundStyle(isSelected ? .black : accent)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(
                                    isSelected ? accent : accent.opacity(0.12),
                                    in: Capsule()
                                )
                                .overlay(
                                    Capsule().strokeBorder(accent.opacity(isSelected ? 0.9 : 0.30), lineWidth: 1)
                                )
                        }
                        .buttonStyle(.plain)
                        .focusEffectDisabled()
                    }
                }
            }
        } else {
            VStack(alignment: .leading, spacing: 2) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(state.suggestions.prefix(10).enumerated()), id: \.element.id) { idx, item in
                            let isSelected = (idx == session.selectedSuggestionIndex)
                            Button {
                                session.acceptSuggestion(item, coordinator: coordinator)
                            } label: {
                                HStack(spacing: 8) {
                                    Text(item.badge)
                                        .font(.system(size: 8, weight: .bold, design: .monospaced))
                                        .foregroundStyle(isSelected ? .black : accent)
                                        .lineLimit(1)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 2)
                                        .background(isSelected ? accent : accent.opacity(0.14), in: Capsule())

                                    Text(item.title)
                                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)

                                    Text(item.subtitle)
                                        .font(.system(size: 9.5))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.tail)

                                    Spacer(minLength: 4)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(
                                    isSelected ? accent.opacity(0.18) : Color.clear,
                                    in: RoundedRectangle(cornerRadius: 6)
                                )
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .focusEffectDisabled()
                        }
                    }
                    .padding(5)
                }
                .frame(maxHeight: 196)
            }
            .background(ObsidianPalette.canvas.opacity(0.96), in: RoundedRectangle(cornerRadius: 9))
            .overlay(
                RoundedRectangle(cornerRadius: 9)
                    .strokeBorder(accent.opacity(0.32), lineWidth: 1)
            )
        }
    }
}

// MARK: - Menu-Bar Always-On-Top Mini Assistant Window Controller

@MainActor
final class MiniAssistantWindowController: NSObject, ObservableObject, NSWindowDelegate {
    static let shared = MiniAssistantWindowController()
    private static let autosaveKey = "ShermanSt.MiniAssistantWindowFrame"

    @Published private(set) var isVisible: Bool = false
    private var window: NSWindow?
    private var onOpenFullAssistant: (@MainActor () -> Void)?

    func configure(onOpenFullAssistant: @escaping @MainActor () -> Void) {
        self.onOpenFullAssistant = onOpenFullAssistant
    }

    func toggle() {
        if isVisible {
            hide()
        } else {
            show()
        }
    }

    func show() {
        if window == nil {
            createWindow()
        }
        guard let window else { return }
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        isVisible = true
    }

    func hide() {
        window?.orderOut(nil)
        isVisible = false
    }

    func expandToFullAssistant() {
        hide()
        onOpenFullAssistant?()
    }

    func windowWillClose(_ notification: Notification) {
        isVisible = false
    }

    private func createWindow() {
        let size = CGSize(width: 420, height: 480)
        let screenVisible = NSScreen.main?.visibleFrame ?? NSRect(x: 80, y: 80, width: 1280, height: 800)
        let defaultOrigin = NSPoint(
            x: max(screenVisible.minX + 12, screenVisible.maxX - size.width - 24),
            y: max(screenVisible.minY + 12, screenVisible.maxY - size.height - 44)
        )

        let win = NSWindow(
            contentRect: NSRect(origin: defaultOrigin, size: size),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.title = "Sherman Mini Assistant"
        win.titlebarAppearsTransparent = true
        win.titleVisibility = .hidden
        win.standardWindowButton(.closeButton)?.isHidden = true
        win.standardWindowButton(.miniaturizeButton)?.isHidden = true
        win.standardWindowButton(.zoomButton)?.isHidden = true
        win.isMovable = true
        win.isMovableByWindowBackground = false
        win.isOpaque = false
        win.backgroundColor = .clear
        win.hasShadow = true
        win.level = .floating
        win.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        win.isReleasedWhenClosed = false
        win.minSize = CGSize(width: 340, height: 340)
        win.setFrameAutosaveName(Self.autosaveKey)
        win.delegate = self

        let hideAction: @MainActor () -> Void = { [weak self] in self?.hide() }
        let expandAction: @MainActor () -> Void = { [weak self] in self?.expandToFullAssistant() }

        let rootView = ZStack {
            ObsidianPalette.canvas
            VStack(spacing: 0) {
                ObsidianFloatingWindowTitleBar(
                    title: "Mini Assistant",
                    subtitle: "ALWAYS ON TOP",
                    symbolName: "sparkles.rectangle.stack",
                    accentColor: ObsidianPalette.cyan,
                    onClose: hideAction
                ) {
                    ObsidianActionButton(
                        title: "Open Full Window",
                        symbol: "arrow.up.left.and.arrow.down.right",
                        tint: ObsidianPalette.cyan,
                        compact: true
                    ) {
                        expandAction()
                    }
                }

                AssistantChatView(
                    session: AssistantSessionModel.shared,
                    coordinator: SettingsBundleCoordinator.shared,
                    themeStore: ShermanStThemeStore.shared,
                    preferencesStore: AssistantPreferencesStore.shared,
                    mode: .compactMini,
                    onExpandToFullWindow: expandAction,
                    onAutoDismissMini: hideAction
                )
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(ObsidianPalette.cyan.opacity(0.28), lineWidth: 1)
        )
        .overlay(
            ObsidianAuroraBorderOverlay(
                preferencesStore: AssistantPreferencesStore.shared,
                backdropStore: BackdropStudioStore.shared,
                cornerRadius: 14
            )
        )
        .preferredColorScheme(ShermanStThemeStore.shared.preferredColorScheme)

        let hosting = NSHostingView(rootView: rootView)
        hosting.sizingOptions = []
        win.contentView = hosting
        win.minSize = CGSize(width: 340, height: 340)
        self.window = win
    }
}
