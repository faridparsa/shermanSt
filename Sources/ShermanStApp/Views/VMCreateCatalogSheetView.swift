import AppKit
import ShermanStCore
import SwiftUI
import UniformTypeIdentifiers

#if arch(arm64)
@MainActor
final class VMCreateCatalogViewModel: ObservableObject {
    @Published var step: Int = 1
    @Published var selectedFamily: AgentVMOSFamily = .debian
    @Published var selectedVersionID: String = "debian-12-bookworm"
    @Published var selectedVariant: AgentVMInstallVariant = .minimalCLI
    @Published var vmName: String = "Debian 12 Agent"
    @Published var cpuCount: Int = 2
    @Published var memorySizeGB: Int = 2
    @Published var diskSizeGB: Int = 16
    @Published var rosettaEnabled: Bool = false
    @Published var localSourcePath: String = ""
    @Published var isProvisioningStartedHere: Bool = false

    var selectedEntry: AgentVMOSCatalogEntry {
        AgentVMOSCatalog.entry(for: selectedFamily)
    }

    var selectedVersion: AgentVMOSVersionOption {
        selectedEntry.versions.first(where: { $0.id == selectedVersionID })
            ?? selectedEntry.versions[0]
    }

    var requiresLocalFile: Bool {
        let kind = selectedVersion.installKind
        return kind == .macOSLocalIPSW || kind == .customLocalImage
    }

    var canProceedFromCurrentStep: Bool {
        if step == 2 && requiresLocalFile {
            return !localSourcePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && FileManager.default.fileExists(atPath: localSourcePath)
        }
        return true
    }

    func selectFamily(_ family: AgentVMOSFamily) {
        selectedFamily = family
        let entry = AgentVMOSCatalog.entry(for: family)
        selectedVersionID = entry.versions.first?.id ?? ""
        selectedVariant = entry.supportedVariants.first ?? .minimalCLI
        localSourcePath = ""
        applyRecommendedHardwareAndName()
    }

    func selectVariant(_ variant: AgentVMInstallVariant) {
        selectedVariant = variant
        applyRecommendedHardwareAndName()
    }

    func selectVersion(_ version: AgentVMOSVersionOption) {
        selectedVersionID = version.id
        localSourcePath = ""
        vmName = recommendedVMName()
    }

    func applyRecommendedHardwareAndName() {
        let entry = selectedEntry
        let defaults = entry.defaultHardware(for: selectedVariant)
        let hostCPU = max(2, ProcessInfo.processInfo.activeProcessorCount)
        let hostRAM = max(2, Int(ProcessInfo.processInfo.physicalMemory / 1_073_741_824))
        let clamped = defaults.clamped(for: selectedFamily, hostMaxCPU: hostCPU, hostMaxMemoryGB: hostRAM)
        cpuCount = clamped.cpuCount
        memorySizeGB = clamped.memorySizeGB
        diskSizeGB = clamped.diskSizeGB
        rosettaEnabled = false
        vmName = recommendedVMName()
    }

    func recommendedVMName() -> String {
        switch selectedFamily {
        case .debian:
            return selectedVariant == .desktopGUI ? "Debian Desktop VM" : "Debian CLI Sandbox"
        case .ubuntu:
            return selectedVariant == .desktopGUI ? "Ubuntu Desktop VM" : "Ubuntu CLI Sandbox"
        case .alpine:
            return selectedVariant == .desktopGUI ? "Alpine Desktop VM" : "Alpine Mini Sandbox"
        case .fedora:
            return selectedVariant == .desktopGUI ? "Fedora Desktop VM" : "Fedora CLI Sandbox"
        case .macOS:
            return "macOS Agent VM"
        case .customLinux:
            if !localSourcePath.isEmpty {
                let stem = URL(fileURLWithPath: localSourcePath).deletingPathExtension().lastPathComponent
                return String(stem.prefix(32))
            }
            return "Custom Linux VM"
        }
    }

    func browseLocalImage() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        if selectedVersion.installKind == .macOSLocalIPSW {
            panel.title = "Select macOS Restore Image (.ipsw)"
            panel.allowedContentTypes = [UTType(filenameExtension: "ipsw") ?? .data]
        } else {
            panel.title = "Select ARM64 Linux Image (.iso, .raw, .img)"
            panel.allowedContentTypes = [
                UTType(filenameExtension: "iso") ?? .diskImage,
                UTType(filenameExtension: "raw") ?? .data,
                UTType(filenameExtension: "img") ?? .diskImage,
                .gzip,
                .data
            ]
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        localSourcePath = url.path
        if selectedFamily == .customLinux {
            vmName = recommendedVMName()
        }
    }
}

struct VMCreateCatalogSheetView: View {
    @ObservedObject var agentVMManager: AgentVMManager
    let onDismiss: () -> Void
    @StateObject private var model = VMCreateCatalogViewModel()

    private var maxHostCPU: Int {
        max(2, min(AgentVMHardwareProfile.maximumCPUCores, ProcessInfo.processInfo.activeProcessorCount))
    }

    private var maxHostRAMGB: Int {
        max(2, min(AgentVMHardwareProfile.maximumMemoryGB, Int(ProcessInfo.processInfo.physicalMemory / 1_073_741_824)))
    }

    private var minDiskGB: Int {
        model.selectedFamily == .macOS ? AgentVMHardwareProfile.macOSMinimumDiskGB : AgentVMHardwareProfile.minimumDiskGB
    }

    private var isInstalling: Bool {
        agentVMManager.vmState == .downloadingRestoreImage || agentVMManager.vmState == .installingMacOS
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerBar
            Divider().overlay(ObsidianPalette.cyan.opacity(0.20))

            if isInstalling || model.isProvisioningStartedHere {
                provisioningProgressBody
            } else {
                stepBody
                Divider().overlay(ObsidianPalette.cyan.opacity(0.16))
                footerBar
            }
        }
        .frame(minWidth: 600, idealWidth: 680, maxWidth: .infinity, minHeight: 500, idealHeight: 560, maxHeight: .infinity)
        .background(ObsidianPalette.canvas)
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(ObsidianPalette.cyan.opacity(0.28), lineWidth: 1)
        )
        .preferredColorScheme(ShermanStThemeStore.shared.preferredColorScheme)
        .onAppear {
            model.applyRecommendedHardwareAndName()
        }
        .onChange(of: agentVMManager.vmState) { _, nextState in
            if model.isProvisioningStartedHere && (nextState == .stopped || nextState == .running) {
                model.isProvisioningStartedHere = false
                onDismiss()
            }
        }
    }

    private var headerBar: some View {
        HStack(spacing: 12) {
            Image(systemName: "plus.rectangle.on.folder.fill")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(ObsidianPalette.cyan)
            VStack(alignment: .leading, spacing: 2) {
                Text("// NEW ISOLATED AGENT VM")
                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                Text("Native Apple Silicon Virtualization · Zero External Dependencies")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            HStack(spacing: 6) {
                stepBadge(index: 1, title: "OS")
                stepBadge(index: 2, title: "Version & Mode")
                stepBadge(index: 3, title: "Hardware")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(ObsidianPalette.canvas.opacity(0.8))
    }

    private func stepBadge(index: Int, title: String) -> some View {
        let active = model.step == index
        let done = model.step > index
        let color = active ? ObsidianPalette.cyan : (done ? ObsidianPalette.emerald : Color.secondary)
        return HStack(spacing: 4) {
            Text("\(index)")
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .frame(width: 15, height: 15)
                .background(color.opacity(active ? 0.28 : 0.14), in: Circle())
            Text(title)
                .font(.system(size: 10, weight: active ? .bold : .medium))
        }
        .foregroundStyle(active || done ? ObsidianPalette.primaryText : Color.secondary)
        .padding(.horizontal, 7)
        .padding(.vertical, 4)
        .background(color.opacity(active ? 0.14 : 0.05), in: Capsule())
        .overlay(Capsule().strokeBorder(color.opacity(active ? 0.45 : 0.15), lineWidth: 1))
    }

    @ViewBuilder
    private var stepBody: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                switch model.step {
                case 1:
                    step1CatalogGrid
                case 2:
                    step2VersionAndVariant
                default:
                    step3HardwareAndSummary
                }
            }
            .padding(16)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var step1CatalogGrid: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("SELECT OPERATING SYSTEM")
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundStyle(.secondary)

            LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                ForEach(AgentVMOSCatalog.entries) { entry in
                    let isSelected = model.selectedFamily == entry.osFamily
                    let tint = color(forKey: entry.osFamily.accentColorKey)
                    Button {
                        model.selectFamily(entry.osFamily)
                    } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 8) {
                                Image(systemName: entry.osFamily.sfSymbol)
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(tint)
                                    .frame(width: 26, height: 26)
                                    .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(entry.title)
                                        .font(.system(size: 12, weight: .semibold))
                                        .lineLimit(1)
                                    Text(entry.subtitle)
                                        .font(.system(size: 9, design: .monospaced))
                                        .foregroundStyle(tint)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 0)
                            }
                            Text(entry.summary)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.leading)
                                .lineLimit(2)
                        }
                        .padding(11)
                        .frame(maxWidth: .infinity, minHeight: 92, alignment: .topLeading)
                        .background(
                            (isSelected ? tint : Color.white).opacity(isSelected ? 0.14 : 0.04),
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(isSelected ? tint.opacity(0.65) : ObsidianPalette.hairlineStrong, lineWidth: 1)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var step2VersionAndVariant: some View {
        let entry = model.selectedEntry
        return VStack(alignment: .leading, spacing: 14) {
            Text("CHOOSE VERSION FOR \(entry.title.uppercased())")
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundStyle(.secondary)

            VStack(spacing: 8) {
                ForEach(entry.versions) { version in
                    let isSelected = model.selectedVersionID == version.id
                    Button {
                        model.selectVersion(version)
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(isSelected ? ObsidianPalette.cyan : .secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(version.versionLabel)
                                    .font(.system(size: 12, weight: .semibold))
                                Text(version.notes)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if version.estimatedDownloadMB > 0 {
                                Text("~\(formattedMB(version.estimatedDownloadMB))")
                                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(ObsidianPalette.teal)
                            } else {
                                Text("LOCAL FILE")
                                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                                    .foregroundStyle(ObsidianPalette.amber)
                            }
                        }
                        .padding(10)
                        .background(
                            (isSelected ? ObsidianPalette.cyan : Color.white).opacity(isSelected ? 0.12 : 0.04),
                            in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .strokeBorder(isSelected ? ObsidianPalette.cyan.opacity(0.55) : ObsidianPalette.hairline, lineWidth: 1)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }

            if model.requiresLocalFile {
                VStack(alignment: .leading, spacing: 6) {
                    Text("SOURCE IMAGE FILE")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(.secondary)
                    HStack(spacing: 8) {
                        TextField(
                            model.selectedVersion.installKind == .macOSLocalIPSW
                                ? "/path/to/UniversalMac.ipsw"
                                : "/path/to/linux-arm64.iso or .raw/.img",
                            text: $model.localSourcePath
                        )
                        .textFieldStyle(ObsidianTextFieldStyle(monospaced: true))

                        Button {
                            model.browseLocalImage()
                        } label: {
                            Label("Choose File…", systemImage: "folder")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, prominent: true, compact: true))
                    }
                }
                .padding(11)
                .background(ObsidianPalette.canvas.opacity(0.7), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(ObsidianPalette.amber.opacity(0.32), lineWidth: 1))
            }

            if entry.supportedVariants.count > 1 {
                VStack(alignment: .leading, spacing: 8) {
                    Text("ENVIRONMENT PROFILE")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(.secondary)
                    HStack(spacing: 10) {
                        ForEach(entry.supportedVariants) { variant in
                            let selected = model.selectedVariant == variant
                            Button {
                                model.selectVariant(variant)
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 6) {
                                        Image(systemName: variant == .minimalCLI ? "terminal.fill" : "macwindow.on.rectangle")
                                            .foregroundStyle(selected ? ObsidianPalette.cyan : .secondary)
                                        Text(variant.displayName)
                                            .font(.system(size: 12, weight: .semibold))
                                        Spacer()
                                    }
                                    Text(variant.subtitle)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .multilineTextAlignment(.leading)
                                }
                                .padding(10)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(
                                    (selected ? ObsidianPalette.cyan : Color.white).opacity(selected ? 0.14 : 0.04),
                                    in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                                        .strokeBorder(selected ? ObsidianPalette.cyan.opacity(0.55) : ObsidianPalette.hairline, lineWidth: 1)
                                )
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            if model.selectedFamily.isLinux {
                LinuxGuestAgentGuideCard(
                    agentVMManager: agentVMManager,
                    preferRootSharedFolder: true,
                    isCompact: true
                )
            }
        }
    }

    private var step3HardwareAndSummary: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                Text("VM NAME & IDENTIFIER")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(.secondary)
                TextField("Agent VM Name", text: $model.vmName)
                    .textFieldStyle(ObsidianTextFieldStyle())
            }

            VStack(alignment: .leading, spacing: 10) {
                Text("HARDWARE RESOURCES")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(.secondary)

                hardwareStepperRow(
                    title: "CPU Cores",
                    valueText: "\(model.cpuCount) vCPU",
                    onDecrement: { model.cpuCount = max(AgentVMHardwareProfile.minimumCPUCores, model.cpuCount - 1) },
                    onIncrement: { model.cpuCount = min(maxHostCPU, model.cpuCount + 1) }
                )

                hardwareStepperRow(
                    title: "Memory (RAM)",
                    valueText: "\(model.memorySizeGB) GB",
                    onDecrement: { model.memorySizeGB = max(AgentVMHardwareProfile.minimumMemoryGB, model.memorySizeGB - 1) },
                    onIncrement: { model.memorySizeGB = min(maxHostRAMGB, model.memorySizeGB + (model.memorySizeGB >= 8 ? 2 : 1)) }
                )

                hardwareStepperRow(
                    title: "Sparse Disk Quota",
                    valueText: "\(model.diskSizeGB) GB",
                    onDecrement: { model.diskSizeGB = max(minDiskGB, model.diskSizeGB - 4) },
                    onIncrement: { model.diskSizeGB = min(AgentVMHardwareProfile.maximumDiskGB, model.diskSizeGB + 8) }
                )

                if model.selectedEntry.supportsRosetta {
                    HStack(spacing: 8) {
                        ObsidianToggleSwitch(isOn: $model.rosettaEnabled, tint: ObsidianPalette.teal)
                        Text("Enable Rosetta x86_64 Linux Binary Support (if installed on host)")
                            .font(.caption)
                    }
                }
            }
            .padding(12)
            .background(ObsidianPalette.canvas.opacity(0.65), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(ObsidianPalette.hairline, lineWidth: 1))

            HStack(spacing: 10) {
                Image(systemName: agentVMManager.storageInfo.isExternalVolume ? "externaldrive.fill" : "internaldrive.fill")
                    .foregroundStyle(agentVMManager.storageInfo.isMounted ? ObsidianPalette.emerald : ObsidianPalette.crimson)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Target Storage: \(agentVMManager.storageInfo.volumeName) · \(agentVMManager.storageInfo.formattedAvailableSpace) free")
                        .font(.system(size: 11, weight: .semibold))
                    Text(agentVMManager.paths.baseDirectory.path)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
            }
            .padding(10)
            .background(ObsidianPalette.terminalBg, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(ObsidianPalette.cyan.opacity(0.22), lineWidth: 1))

            if model.selectedFamily.isLinux {
                LinuxGuestAgentGuideCard(
                    agentVMManager: agentVMManager,
                    preferRootSharedFolder: true,
                    isCompact: true
                )
            }
        }
    }

    private func hardwareStepperRow(
        title: String,
        valueText: String,
        onDecrement: @escaping () -> Void,
        onIncrement: @escaping () -> Void
    ) -> some View {
        HStack {
            Text(title)
                .font(.caption.weight(.medium))
            Spacer()
            Text(valueText)
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundStyle(ObsidianPalette.cyan)
                .frame(minWidth: 72, alignment: .trailing)
            Button("-", action: onDecrement)
                .buttonStyle(.obsidian(compact: true))
            Button("+", action: onIncrement)
                .buttonStyle(.obsidian(compact: true))
        }
    }

    private var footerBar: some View {
        HStack(spacing: 10) {
            Button("Cancel") {
                onDismiss()
            }
            .buttonStyle(.obsidian(compact: true))

            Spacer()

            if model.step > 1 {
                Button("Back") {
                    model.step -= 1
                }
                .buttonStyle(.obsidian(compact: true))
            }

            if model.step < 3 {
                Button("Next") {
                    model.step += 1
                }
                .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, prominent: true, compact: true))
                .disabled(!model.canProceedFromCurrentStep)
            } else {
                Button {
                    startCreation()
                } label: {
                    Label("Create & Install VM", systemImage: "arrow.down.circle.fill")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.obsidian(tint: ObsidianPalette.emerald, prominent: true, compact: true))
                .disabled(!agentVMManager.storageInfo.isMounted)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(ObsidianPalette.canvas.opacity(0.7))
    }

    private var provisioningProgressBody: some View {
        let clampedProgress = min(1.0, max(0.0, agentVMManager.progressFraction))
        let percentageLabel = "\(Int((clampedProgress * 100.0).rounded()))%"
        let phaseTitle = agentVMManager.provisioningPhaseTitle.isEmpty
            ? agentVMManager.vmState.displayTitle
            : agentVMManager.provisioningPhaseTitle

        return VStack(alignment: .leading, spacing: 14) {
            Spacer()
            HStack(alignment: .center, spacing: 10) {
                if isInstalling {
                    ProgressView()
                        .controlSize(.regular)
                } else if agentVMManager.lastErrorMessage != nil {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 18))
                        .foregroundStyle(ObsidianPalette.crimson)
                } else {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 18))
                        .foregroundStyle(ObsidianPalette.emerald)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(phaseTitle.uppercased())
                        .font(.system(size: 12, weight: .bold, design: .monospaced))
                        .foregroundStyle(agentVMManager.lastErrorMessage != nil ? ObsidianPalette.crimson : ObsidianPalette.cyan)
                    Text(agentVMManager.statusDetail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer()
                if isInstalling {
                    Text(percentageLabel)
                        .font(.system(size: 18, weight: .bold, design: .monospaced))
                        .foregroundStyle(ObsidianPalette.cyan)
                }
            }

            ProgressView(value: clampedProgress)
                .tint(ObsidianPalette.cyan)

            if let metrics = agentVMManager.downloadProgressMetrics {
                HStack(spacing: 10) {
                    downloadTelemetryPill(label: "DOWNLOADED", value: metrics.transferredText, tint: ObsidianPalette.cyan)
                    downloadTelemetryPill(label: "SPEED", value: metrics.speedText, tint: ObsidianPalette.teal)
                    downloadTelemetryPill(label: "TIME REMAINING", value: metrics.etaText, tint: ObsidianPalette.emerald)
                }
            }

            HStack(spacing: 8) {
                Image(systemName: agentVMManager.storageInfo.isExternalVolume ? "externaldrive.fill" : "internaldrive.fill")
                    .font(.caption)
                    .foregroundStyle(ObsidianPalette.teal)
                Text("Writing directly to \(agentVMManager.storageInfo.volumeName) (\(agentVMManager.storageInfo.formattedAvailableSpace) free) · No Macintosh HD temp cache")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(ObsidianPalette.terminalBg, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(ObsidianPalette.cyan.opacity(0.18), lineWidth: 1))

            if let err = agentVMManager.lastErrorMessage, !err.isEmpty {
                Text(err)
                    .font(.caption2)
                    .foregroundStyle(ObsidianPalette.crimson)
                    .textSelection(.enabled)
            }

            HStack {
                Button("Cancel Provisioning", role: .destructive) {
                    agentVMManager.cancelProvisioning()
                    model.isProvisioningStartedHere = false
                }
                .buttonStyle(.obsidian(tint: ObsidianPalette.crimson, compact: true))

                Spacer()

                if !isInstalling {
                    Button("Close") {
                        model.isProvisioningStartedHere = false
                        onDismiss()
                    }
                    .buttonStyle(.obsidian(compact: true))
                }
            }
            Spacer()
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func downloadTelemetryPill(label: String, value: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(tint)
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ObsidianPalette.subtleFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(tint.opacity(0.28), lineWidth: 1))
    }

    private func startCreation() {
        model.isProvisioningStartedHere = true
        let hw = AgentVMHardwareProfile(
            cpuCount: model.cpuCount,
            memorySizeGB: model.memorySizeGB,
            diskSizeGB: model.diskSizeGB,
            displayWidth: model.selectedVariant == .minimalCLI ? 1280 : 1920,
            displayHeight: model.selectedVariant == .minimalCLI ? 800 : 1080
        )
        let sourceURL = model.localSourcePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? nil
            : URL(fileURLWithPath: model.localSourcePath)

        Task {
            await agentVMManager.createAndProvisionVM(
                name: model.vmName,
                osFamily: model.selectedFamily,
                version: model.selectedVersion,
                variant: model.selectedVariant,
                hardware: hw,
                rosettaEnabled: model.rosettaEnabled,
                localSourceURL: sourceURL
            )
        }
    }

    private func formattedMB(_ mb: Int) -> String {
        if mb >= 1000 {
            return String(format: "%.1f GB", Double(mb) / 1024.0)
        }
        return "\(mb) MB"
    }

    private func color(forKey key: String) -> Color {
        switch key {
        case "crimson": return ObsidianPalette.crimson
        case "amber": return ObsidianPalette.amber
        case "teal": return ObsidianPalette.teal
        case "indigo": return Color.indigo
        case "emerald": return ObsidianPalette.emerald
        default: return ObsidianPalette.cyan
        }
    }
}
#endif
