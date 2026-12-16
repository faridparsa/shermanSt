import SwiftUI
import ShermanStCore

/// Reusable local-only approval surface. The parent must supply callbacks that
/// reach the in-process approval coordinator; remote ingress must never receive
/// or invoke the approval callback.
struct ApprovalPromptView: View {
    let challenge: ApprovalChallenge
    let onApprove: () -> Void
    let onDecline: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Label("Local approval required", systemImage: "lock.shield")
                .font(.title2.weight(.semibold))

            Text(title)
                .font(.headline)

            Text(explanation)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            ObsidianGroupCard(title: "Exact action details", tint: ObsidianPalette.amber) {
                VStack(alignment: .leading, spacing: 10) {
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
                        detailRow("Session duration", "\(durationSeconds / 60) minutes (in-memory only)")
                        detailRow("Triggering request", triggerSummary)
                        Text("Allows routine screen capture, clicks, typing, hotkeys, and scrolling during this window. Destructive shortcuts and sensitive apps still prompt per action; Sherman St and macOS security prompts remain hard-blocked. Press \(killSwitchSymbol) anytime to stop.")
                            .font(.caption)
                            .foregroundStyle(.secondary)

                    case let .supervisedTerminalSession(durationSeconds, triggerSummary, _):
                        detailRow("Session duration", "\(durationSeconds / 60) minutes (in-memory only)")
                        if let limit = SupervisedGUIPolicyStore.shared.terminalCommandBudget.limitCount {
                            detailRow("Command budget", "Up to \(limit) non-routine commands before auto-pause")
                        }
                        detailRow("Triggering command", triggerSummary)
                        Text("Allows subsequent non-routine terminal commands to run without re-prompting during this window. Permanent deletion remains hard-blocked and critical security changes still require per-command approval. Pause or stop anytime in Settings, Menu Bar, or Mini HUD.")
                            .font(.caption)
                            .foregroundStyle(.secondary)

                    case let .guiAction(action, targetSummary, _):
                        detailRow("GUI action", action)
                        detailRow("Target", targetSummary)
                        if case let .guiAction(summary) = challenge.requirement {
                            detailRow("Escalation reason", summary)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            HStack {
                Button("Decline", role: .cancel, action: onDecline)
                    .buttonStyle(.obsidian(tint: ObsidianPalette.crimson))
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("Approve this exact action", action: onApprove)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.obsidian(tint: ObsidianPalette.emerald, prominent: true))
            }

            Text("Approval is local, single-use, and expires automatically. Any change to the request or target invalidates it.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(24)
        .frame(maxWidth: 680)
        .background(ObsidianPalette.canvas)
        .preferredColorScheme(.dark)
        .accessibilityElement(children: .contain)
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
            return "Allow this escalated GUI action?"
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
        }
    }

    private var killSwitchSymbol: String {
        SupervisedGUIPolicyStore.shared.killSwitchShortcut.displaySymbol
    }

    @ViewBuilder
    private func detailRow(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            Text(value).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
