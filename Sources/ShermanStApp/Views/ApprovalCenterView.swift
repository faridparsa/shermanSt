import SwiftUI
import ShermanStCore

struct ApprovalCenterView: View {
    let model: LocalApprovalCenterModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "lock.shield.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(ObsidianPalette.cyan)
                        .padding(.top, 1)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("APPROVAL IS NOT EXECUTION")
                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                            .foregroundStyle(ObsidianPalette.cyan)
                        Text("Approving records a short-lived, single-use decision for the exact request and action binding. Protected targets are revalidated immediately before execution.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(ObsidianPalette.cyan.opacity(0.07), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(ObsidianPalette.cyan.opacity(0.24), lineWidth: 1))

                if model.pendingChallenges.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "checkmark.shield")
                            .font(.title2)
                            .foregroundStyle(ObsidianPalette.emerald.opacity(0.8))
                        Text("No Pending Approvals")
                            .font(.caption.weight(.semibold))
                        Text("Requests requiring explicit local confirmation on this Mac appear here in real time.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 320)
                    }
                    .padding(24)
                    .frame(maxWidth: .infinity, minHeight: 160)
                    .background(Color.white.opacity(0.02), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.white.opacity(0.07), lineWidth: 1))
                } else {
                    LazyVStack(spacing: 10) {
                        ForEach(model.pendingChallenges) { challenge in
                            let challengeMeta = model.metadata(for: challenge.id)
                            ApprovalPromptView(
                                challenge: challenge,
                                metadata: challengeMeta,
                                embedded: true,
                                onApprove: {
                                    Task { await model.approve(challengeID: challenge.id) }
                                },
                                onApproveAndAddToAllowlist: challengeMeta?.addToAllowlistAction != nil ? {
                                    Task { await model.approveAndAddToAllowlist(challengeID: challenge.id) }
                                } : nil,
                                onDecline: {
                                    Task { await model.decline(challengeID: challenge.id) }
                                }
                            )
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.black.opacity(0.32), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(ObsidianPalette.amber.opacity(0.40), lineWidth: 1))
                        }
                    }
                }

                if let statusMessage = model.statusMessage {
                    HStack(spacing: 6) {
                        Image(systemName: "info.circle")
                            .font(.caption2)
                            .foregroundStyle(ObsidianPalette.amber)
                        Text(statusMessage)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(ObsidianPalette.amber.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
                }
            }
            .padding(12)
            .padding(.bottom, 76)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(ObsidianPalette.terminalBg.opacity(0.45))
        .task {
            await model.refresh()
        }
    }
}
