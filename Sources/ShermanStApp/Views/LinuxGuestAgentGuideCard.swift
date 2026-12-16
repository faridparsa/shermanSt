import AppKit
import SwiftUI

#if arch(arm64)
@MainActor
final class LinuxGuestAgentGuideCardState: ObservableObject {
    @Published var copiedCommandFeedback: Bool = false
    private var resetTask: Task<Void, Never>?

    func triggerCopiedFeedback() {
        resetTask?.cancel()
        copiedCommandFeedback = true
        resetTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            self?.copiedCommandFeedback = false
        }
    }
}

/// Compact Obsidian-styled Linux Guest Agent setup guide and action bar shown when
/// creating, configuring, or waiting on an ARM64 Linux Agent VM.
struct LinuxGuestAgentGuideCard: View {
    @ObservedObject var agentVMManager: AgentVMManager
    var preferRootSharedFolder: Bool = false
    var isCompact: Bool = false
    @StateObject private var cardState = LinuxGuestAgentGuideCardState()

    var body: some View {
        VStack(alignment: .leading, spacing: isCompact ? 7 : 9) {
            HStack(spacing: 8) {
                Image(systemName: "terminal.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(ObsidianPalette.teal)
                Text("// LINUX GUEST AGENT SETUP")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(ObsidianPalette.teal)
                ObsidianMicroTipButton(
                    title: "Linux VM Guest Agent",
                    summary: "Finish setting up your Linux distro account and desktop first, then mount shermanst-shared and run install-guest-agent.sh. Install scrot + xdotool in an X11 session for GUI actions.",
                    guideFileName: "LINUX_VM_SETUP.md",
                    sectionHeading: "Step 3",
                    tint: ObsidianPalette.teal
                )
                Spacer()
                Text("AF_VSOCK :5050")
                    .font(.system(size: 9, weight: .semibold, design: .monospaced))
                    .foregroundStyle(ObsidianPalette.cyan)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(ObsidianPalette.cyan.opacity(0.12), in: Capsule())
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("1. Install & finish setting up your preferred Linux distro first (user account, desktop environment, plus `scrot` + `xdotool` on X11 if you want GUI automation).")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text("2. Once Linux is ready, copy Sherman St's guest agent files (`shermanst-guest-agent.py` & `install-guest-agent.sh`) into the VM—or mount `shermanst-shared`—and run the installer:")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Text(AgentVMManager.linuxGuestAgentInstallCommand)
                .font(.system(size: 9.5, design: .monospaced))
                .foregroundStyle(ObsidianPalette.emerald.opacity(0.95))
                .textSelection(.enabled)
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(ObsidianPalette.teal.opacity(0.22), lineWidth: 1)
                )

            HStack(spacing: 8) {
                Button {
                    _ = agentVMManager.stageLinuxGuestAgentFiles(preferRootPaths: preferRootSharedFolder)
                } label: {
                    Label("Open Agent Files", systemImage: "folder")
                        .font(.caption2.weight(.semibold))
                }
                .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, compact: true))
                .help("Stage shermanst-guest-agent.py & install-guest-agent.sh in the VM shared folder and open it in Finder")

                Button {
                    _ = agentVMManager.exportLinuxGuestAgentFiles()
                } label: {
                    Label("Save Agent Files…", systemImage: "square.and.arrow.down")
                        .font(.caption2.weight(.semibold))
                }
                .buttonStyle(.obsidian(tint: ObsidianPalette.teal, compact: true))
                .help("Save shermanst-guest-agent.py and install-guest-agent.sh to a chosen Mac folder")

                Button {
                    agentVMManager.copyLinuxGuestAgentInstallCommand()
                    cardState.triggerCopiedFeedback()
                } label: {
                    Label(
                        cardState.copiedCommandFeedback ? "Copied!" : "Copy Install Command",
                        systemImage: cardState.copiedCommandFeedback ? "checkmark.circle.fill" : "doc.on.doc"
                    )
                    .font(.caption2.weight(.semibold))
                }
                .buttonStyle(.obsidian(
                    tint: cardState.copiedCommandFeedback ? ObsidianPalette.emerald : ObsidianPalette.amber,
                    prominent: cardState.copiedCommandFeedback,
                    compact: true
                ))
                .help("Copy the Linux virtiofs mount and guest agent install command to the clipboard")

                Spacer(minLength: 0)
            }
        }
        .padding(isCompact ? 9 : 11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ObsidianPalette.canvas.opacity(0.75), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(ObsidianPalette.teal.opacity(0.32), lineWidth: 1)
        )
    }
}
#endif
