import SwiftUI
import ShermanStCore

/// Reusable local-only approval surface. The parent must supply callbacks that
/// reach the in-process approval coordinator; remote ingress must never receive
/// or invoke the approval callback.
struct ApprovalPromptView: View {
    let challenge: ApprovalChallenge
    var metadata: ApprovalChallengeUIMetadata? = nil
    var embedded: Bool = false
    let onApprove: () -> Void
    var onApproveAndAddToAllowlist: (() -> Void)? = nil
    let onDecline: () -> Void

    private var shortConnectionLabel: String? {
        if let raw = metadata?.connectionIDRaw, let parsed = ConnectionID.parse(raw) {
            return ScopedProfileStore.shared.shortDisplayName(for: parsed)
        }
        if let name = metadata?.connectionDisplayName, !name.isEmpty {
            return ConnectionID.truncateSingleLine(name, maxLength: 18)
        }
        return nil
    }

    private var shortTargetLabel: String {
        if let raw = metadata?.targetIDRaw, let parsed = TargetID.parse(raw) {
            return ScopedProfileStore.shared.shortDisplayName(for: parsed)
        }
        if let badge = metadata?.executionTargetBadge, !badge.isEmpty {
            return ConnectionID.truncateSingleLine(badge, maxLength: 18)
        }
        return "TARGET"
    }

    private var fullScopeTooltip: String {
        if let rawScope = metadata?.profileScopeIDRaw, let scope = ProfileScopeID.parse(rawScope) {
            return ScopedProfileStore.shared.fullScopeLabel(for: scope)
        }
        let c = metadata?.connectionDisplayName ?? "Connection"
        let t = metadata?.executionTargetBadge ?? "Target"
        return "\(c) → \(t)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: embedded ? 10 : 12) {
            // Zone 1: Top Header
            HStack(spacing: 8) {
                Label("Local approval required", systemImage: "lock.shield")
                    .font(embedded ? .headline.weight(.semibold) : .title3.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 8)
                if let connName = shortConnectionLabel {
                    let badgeTint = targetBadgeTint
                    Text("\(connName) → \(shortTargetLabel)")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundStyle(badgeTint)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(badgeTint.opacity(0.16), in: Capsule())
                        .overlay(Capsule().stroke(badgeTint.opacity(0.55), lineWidth: 1))
                        .help(fullScopeTooltip)
                } else if let badge = metadata?.executionTargetBadge, !badge.isEmpty {
                    let badgeTint = targetBadgeTint
                    Text(shortTargetLabel)
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundStyle(badgeTint)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(badgeTint.opacity(0.16), in: Capsule())
                        .overlay(Capsule().stroke(badgeTint.opacity(0.55), lineWidth: 1))
                        .help(badge)
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.headline)
                    .fixedSize(horizontal: false, vertical: true)

                Text(explanation)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            // Zone 2: Bounded Scrollable Exact Action Details
            let detailsCard = ObsidianGroupCard(title: "Exact action details", tint: ObsidianPalette.amber) {
                VStack(alignment: .leading, spacing: 8) {
                    if shortConnectionLabel != nil {
                        detailRow("AI Connection", shortConnectionLabel ?? "")
                    }
                    if metadata?.executionTargetBadge != nil || metadata?.targetIDRaw != nil {
                        detailRow("Execution Target", shortTargetLabel)
                    }
                    switch challenge.binding {
                    case let .deletionManifest(_, itemCount, totalBytes, targetSummaries):
                        Label("\(itemCount) item(s)", systemImage: "doc.on.doc")
                        Label(ByteCountFormatter.string(fromByteCount: Int64(clamping: totalBytes), countStyle: .file),
                              systemImage: "externaldrive")
                        Text("Targets")
                            .font(.subheadline.weight(.semibold))
                        ScrollView {
                            VStack(alignment: .leading, spacing: 5) {
                                ForEach(Array(targetSummaries.enumerated()), id: \.offset) { _, target in
                                    Text(target)
                                        .font(.system(.caption, design: .monospaced))
                                        .textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                        }
                        .frame(maxHeight: 180)
                        Text("Permanent deletion cannot be recovered from Trash.")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.red)

                    case let .criticalSetting(name, requestedValueSummary, _):
                        detailRow("Setting", name)
                        detailRow("Requested change", requestedValueSummary)

                    case .uncertainDestructiveAction:
                        if case let .uncertainDestructiveEffect(summary) = challenge.requirement {
                            detailRow("Uncertain effect", summary)
                        }
                        Text("The effect could not be safely determined. Review before proceeding.")
                            .font(.caption)
                            .foregroundStyle(.secondary)

                    case let .secretDisclosure(secretReference, secretRevision, destination, purpose):
                        detailRow("Secret reference", secretReference)
                        detailRow("Secret revision", secretRevision)
                        detailRow("Destination", destination)
                        detailRow("Purpose", purpose)
                        Text("The secret value is intentionally not shown. This approval covers only this one disclosure.")
                            .font(.caption)
                            .foregroundStyle(.secondary)

                    case let .supervisedGUISession(durationSeconds, triggerSummary, _):
                        detailRow("Session duration", "\(SupervisedDurationUnit.formatLongDuration(seconds: durationSeconds)) (in-memory only)")
                        detailRow("Triggering request", triggerSummary)
                        Text("Allows routine screen capture, clicks, typing, hotkeys, and scrolling during this window. Destructive shortcuts and sensitive apps still prompt per action; Sherman St and macOS security prompts remain hard-blocked. Press \(killSwitchSymbol) anytime to stop.")
                            .font(.caption)
                            .foregroundStyle(.secondary)

                    case let .supervisedTerminalSession(durationSeconds, triggerSummary, _):
                        detailRow("Session duration", "\(SupervisedDurationUnit.formatLongDuration(seconds: durationSeconds)) (in-memory only)")
                        let scopedLimit = metadata?.profileScopeIDRaw.flatMap { ProfileScopeID.parse($0) }.map {
                            ScopedProfileStore.shared.profile(for: $0).terminalCommandBudget
                        } ?? SupervisedGUIPolicyStore.shared.terminalCommandBudgetCount
                        if scopedLimit > 0 {
                            detailRow("Command budget", "Up to \(scopedLimit) non-routine commands before auto-pause")
                        }
                        detailRow("Triggering command", triggerSummary)
                        Text("Allows subsequent non-routine terminal commands to run without re-prompting during this window. Permanent deletion remains hard-blocked and critical security changes still require per-command approval. Pause or stop anytime in Settings, Menu Bar, or Mini HUD.")
                            .font(.caption)
                            .foregroundStyle(.secondary)

                    case let .guiAction(action, targetSummary, _):
                        detailRow("GUI action", action)
                        detailRow("Target", targetSummary)
                        if let nonAllowed = metadata?.nonAllowlistedIdentifier, !nonAllowed.isEmpty {
                            detailRow("Non-Allowlisted App", "\(metadata?.nonAllowlistedAppName ?? nonAllowed) (\(nonAllowed))")
                        }
                        if case let .guiAction(summary) = challenge.requirement {
                            detailRow("Escalation reason", summary)
                        }

                    case let .bridgeTransfer(direction, sourceSHA256, sourceSize, targetID, targetPath, purpose):
                        let friendlyTarget = metadata?.executionTargetBadge ?? ScopedProfileStore.shared.shortDisplayName(forTargetRawID: targetID)
                        detailRow("Direction", direction == "push" ? "Mac → Target (\(friendlyTarget))" : "Target (\(friendlyTarget)) → Mac")
                        detailRow("Target path", targetPath)
                        detailRow("Size", ByteCountFormatter.string(fromByteCount: Int64(clamping: sourceSize), countStyle: .file))
                        detailRow("SHA-256", sourceSHA256)
                        detailRow("Purpose", purpose)
                        Text("Cross-boundary transfer is verified end-to-end by SHA-256 before atomic commit.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if embedded {
                detailsCard
            } else {
                ScrollView(.vertical, showsIndicators: true) {
                    detailsCard
                }
                .frame(maxHeight: 260)
            }

            // Zone 3: Pinned Footer Action Bar (always visible)
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    Button("Deny", role: .cancel, action: onDecline)
                        .buttonStyle(.obsidian(tint: ObsidianPalette.crimson))
                        .keyboardShortcut(.cancelAction)
                    Spacer()
                    if let addAndAllow = onApproveAndAddToAllowlist,
                       metadata?.addToAllowlistAction != nil {
                        Button("Allow Once", action: onApprove)
                            .buttonStyle(.obsidian(tint: ObsidianPalette.cyan))
                        Button("Allow & Add to Allowlist", action: addAndAllow)
                            .keyboardShortcut(.defaultAction)
                            .buttonStyle(.obsidian(tint: ObsidianPalette.emerald, prominent: true))
                    } else {
                        Button("Approve this exact action", action: onApprove)
                            .keyboardShortcut(.defaultAction)
                            .buttonStyle(.obsidian(tint: ObsidianPalette.emerald, prominent: true))
                    }
                }

                Text("Approval is local, single-use, and expires automatically. Any change to the request or target invalidates it.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(embedded ? 4 : 18)
        .frame(maxWidth: embedded ? .infinity : 640)
        .background(embedded ? Color.clear : ObsidianPalette.canvas.opacity(0.96))
        .preferredColorScheme(ShermanStThemeStore.shared.preferredColorScheme)
        .accessibilityElement(children: .contain)
    }

    private var targetBadgeTint: Color {
        switch metadata?.executionTargetTintKey {
        case "teal": return ObsidianPalette.teal
        case "cyan": return ObsidianPalette.cyan
        case "emerald": return ObsidianPalette.emerald
        default: return ObsidianPalette.amber
        }
    }

    private var title: String {
        switch challenge.requirement {
        case .permanentDeletion: return "Permanently delete the listed items?"
        case let .criticalSecuritySetting(setting): return "Change \(setting)?"
        case .uncertainDestructiveEffect: return "Review a potentially destructive action"
        case .secretDisclosure: return "Disclose one protected secret?"
        case let .supervisedGUISession(durationSeconds):
            return "Start a \(durationSeconds / 60)-minute Supervised GUI Session?"
        case let .supervisedTerminalSession(durationSeconds):
            return "Start a \(durationSeconds / 60)-minute Supervised Terminal Session?"
        case .guiAction:
            return metadata?.nonAllowlistedIdentifier != nil
                ? "Allow interaction with non-allowlisted open app?"
                : "Allow this escalated GUI action?"
        case let .bridgeTransfer(direction, targetID, _, _):
            let friendlyTarget = metadata?.executionTargetBadge ?? ScopedProfileStore.shared.shortDisplayName(forTargetRawID: targetID)
            return direction == "push"
                ? "Send file from Mac to \(friendlyTarget)?"
                : "Pull file from \(friendlyTarget) to Mac?"
        }
    }

    private var explanation: String {
        switch challenge.requirement {
        case .permanentDeletion:
            return "The following enumerated target set is covered by this approval. No additional items may be included."
        case .criticalSecuritySetting:
            return "This change affects a critical macOS security setting and requires your explicit local confirmation."
        case let .uncertainDestructiveEffect(summary):
            return summary
        case .secretDisclosure:
            return "This authorizes only the identified secret, destination, and purpose. Ongoing access grants do not authorize disclosure."
        case .supervisedGUISession:
            return "Grants time-boxed visual supervision for GUI and screen tools with a live floating HUD and \(killSwitchSymbol) emergency kill-switch."
        case .supervisedTerminalSession:
            return "Grants time-boxed supervision for non-routine terminal commands without per-command prompts. Permanent deletion stays blocked and critical security changes still prompt per command."
        case let .guiAction(summary):
            return summary
        case let .bridgeTransfer(_, _, _, purpose):
            return "Explicit cross-boundary file transfer requested: \(purpose)"
        }
    }

    private var killSwitchSymbol: String {
        SupervisedGUIPolicyStore.shared.effectiveKillSwitchDisplaySymbol
    }

    @ViewBuilder
    private func detailRow(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            Text(value).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
