import AppKit
import ShermanStCore
import SwiftUI
import UniformTypeIdentifiers

enum VMStudioMainTab: String, CaseIterable, Identifiable {
    case vms = "VMs & Lifecycle"
    case virtualDisplay = "Virtual Display"
    case storageAndHardware = "VM Storage & Defaults"

    var id: String { rawValue }
}

enum VMStudioInspectorTab: String, CaseIterable, Identifiable {
    case overview = "Overview & Hardware"
    case snapshots = "Snapshots"
    case serialConsole = "Serial Console"

    var id: String { rawValue }
}

@MainActor
final class VMAndDisplayStudioViewModel: ObservableObject {
    @Published var mainTab: VMStudioMainTab = .vms
    @Published var isShowingCreateSheet: Bool = false
    @Published var inspectorTab: VMStudioInspectorTab = .overview
    @Published var snapshotNameDraft: String = ""
    @Published var hardwareNameDraft: String = ""
    @Published var hardwareCPU: Int = 4
    @Published var hardwareRAMGB: Int = 4
    @Published var hardwareDiskGB: Int = 24
    @Published var hardwareRosetta: Bool = false
    @Published var loadedHardwareVMID: String?
    @Published var confirmDeleteVMID: String?
    @Published var defaultHardwareProfile: AgentVMHardwareProfile = SupervisedGUIPolicyStore.shared.vmHardwareProfile

    var hostMaxCPUCores: Int {
        min(AgentVMHardwareProfile.maximumCPUCores, max(AgentVMHardwareProfile.minimumCPUCores, ProcessInfo.processInfo.activeProcessorCount))
    }

    var hostMaxMemoryGB: Int {
        min(AgentVMHardwareProfile.maximumMemoryGB, max(AgentVMHardwareProfile.minimumMemoryGB, Int(ProcessInfo.processInfo.physicalMemory / 1_073_741_824)))
    }

    func updateDefaultHardwareProfile(_ updated: AgentVMHardwareProfile) {
        SupervisedGUIPolicyStore.shared.vmHardwareProfile = updated
        defaultHardwareProfile = SupervisedGUIPolicyStore.shared.vmHardwareProfile
    }

    #if arch(arm64)
    func syncDraftsIfNeeded(selectedVM: AgentVMManifest?) {
        guard let vm = selectedVM else { return }
        guard loadedHardwareVMID != vm.id else { return }
        loadedHardwareVMID = vm.id
        hardwareNameDraft = vm.name
        hardwareCPU = vm.hardware.cpuCount
        hardwareRAMGB = vm.hardware.memorySizeGB
        hardwareDiskGB = vm.hardware.diskSizeGB
        hardwareRosetta = vm.rosettaEnabled
    }

    func forceSyncDrafts(from vm: AgentVMManifest) {
        loadedHardwareVMID = vm.id
        hardwareNameDraft = vm.name
        hardwareCPU = vm.hardware.cpuCount
        hardwareRAMGB = vm.hardware.memorySizeGB
        hardwareDiskGB = vm.hardware.diskSizeGB
        hardwareRosetta = vm.rosettaEnabled
    }
    #endif
}

/// Dedicated in-desktop Studio app (`// VM & DISPLAY STUDIO`) for managing
/// Host Virtual Extended Display (`CGVirtualDisplay` + `SCStream`) and Multi-VM Multi-OS Sandboxes.
struct VMAndDisplayStudioView: View {
    @ObservedObject var virtualDisplayManager: VirtualDisplayManager
    #if arch(arm64)
    @ObservedObject var agentVMManager: AgentVMManager
    #endif
    @ObservedObject var hudController: SupervisionHUDController
    let selectedMode: ExecutionTargetMode
    let onSwitchMode: (ExecutionTargetMode) -> Void
    let onOpenSettings: (SettingsSection) -> Void
    var onOpenLiveScreenFeed: (() -> Void)? = nil

    @StateObject private var model = VMAndDisplayStudioViewModel()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                headerCard

                ObsidianRadioGroup(
                    options: VMStudioMainTab.allCases,
                    selection: $model.mainTab,
                    label: { $0.rawValue },
                    tint: ObsidianPalette.cyan,
                    equalWidth: true
                )

                switch model.mainTab {
                case .vms:
                    #if arch(arm64)
                    multiVMManagerCard
                    #else
                    Text("Apple Silicon arm64 is required for Agent VMs.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    #endif

                case .virtualDisplay:
                    virtualDisplayCard

                case .storageAndHardware:
                    #if arch(arm64)
                    vmStorageAndDefaultsSection
                    #else
                    Text("Apple Silicon arm64 is required for Agent VM storage.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    #endif
                }
            }
            .padding(14)
        }
        .background(ObsidianPalette.terminalBg)
        #if arch(arm64)
        .onAppear {
            if agentVMManager.requestOpenCreateVMSheet {
                agentVMManager.requestOpenCreateVMSheet = false
                model.isShowingCreateSheet = true
            }
            model.syncDraftsIfNeeded(selectedVM: agentVMManager.selectedVM)
        }
        .onChange(of: agentVMManager.requestOpenCreateVMSheet) { _, requested in
            if requested {
                agentVMManager.requestOpenCreateVMSheet = false
                model.isShowingCreateSheet = true
            }
        }
        .onChange(of: agentVMManager.selectedVMID) { _, _ in
            if let vm = agentVMManager.selectedVM {
                model.forceSyncDrafts(from: vm)
            }
        }
        .sheet(isPresented: $model.isShowingCreateSheet) {
            VMCreateCatalogSheetView(
                agentVMManager: agentVMManager,
                onDismiss: { model.isShowingCreateSheet = false }
            )
        }
        #endif
    }

    private var headerCard: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("// ISOLATED EXECUTION & DISPLAY ENVIRONMENTS")
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundStyle(ObsidianPalette.teal)
                Text("Switch host routing or manage isolated macOS & native ARM64 Linux sandboxes.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            HStack(spacing: 6) {
                ForEach(ExecutionTargetMode.allCases, id: \.self) { mode in
                    let isSelected = (mode == selectedMode)
                    let symbol: String = {
                        switch mode {
                        case .hostMac: return "laptopcomputer"
                        case .virtualDisplay: return "display.2"
                        case .agentVM: return "server.rack"
                        case .remoteSSH: return "network"
                        }
                    }()
                    Button {
                        onSwitchMode(mode)
                    } label: {
                        Label(mode.displayName, systemImage: symbol)
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .buttonStyle(.obsidian(tint: mode.modeAccentColor, prominent: isSelected, compact: true))
                }
            }
        }
        .padding(12)
        .background(ObsidianPalette.canvas.opacity(0.72), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(ObsidianPalette.teal.opacity(0.28), lineWidth: 1)
        )
    }

    private var virtualDisplayCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "display.2")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(ObsidianPalette.teal)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text("// VIRTUAL EXTENDED DISPLAY (CGVirtualDisplay + SCStream)")
                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                        ObsidianMicroTipButton(
                            title: "Virtual Display Dock Alignment",
                            summary: "Places your 1920×1080 virtual monitor on the opposite edge of your active macOS Dock so WindowServer keeps the Dock on your main screen, with <6 ms cursor snap-back.",
                            guideFileName: "04-execution-modes.md",
                            sectionHeading: "Virtual Display Dock Alignment Note",
                            tint: ObsidianPalette.teal
                        )
                    }
                    Text("Secondary 1920x1080 HiDPI display on host with <15ms cursor snap-back.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    if virtualDisplayManager.isReady || virtualDisplayManager.state == .starting {
                        Task { await virtualDisplayManager.stopVirtualDisplay() }
                    } else {
                        Task { await virtualDisplayManager.startVirtualDisplay() }
                    }
                } label: {
                    Label(
                        virtualDisplayManager.isReady || virtualDisplayManager.state == .starting ? "Stop Display" : "Create Virtual Display",
                        systemImage: virtualDisplayManager.isReady || virtualDisplayManager.state == .starting ? "stop.fill" : "plus.rectangle.on.rectangle"
                    )
                    .font(.caption2.weight(.semibold))
                }
                .buttonStyle(.obsidian(tint: (virtualDisplayManager.isReady || virtualDisplayManager.state == .starting) ? ObsidianPalette.crimson : ObsidianPalette.teal, prominent: true, compact: true))
            }

            HStack(spacing: 8) {
                ObsidianStudioMetricPill(
                    label: "STATUS",
                    value: virtualDisplayManager.isReady ? "ACTIVE (\(String(format: "%.1f", virtualDisplayManager.liveFPS)) FPS)" : (virtualDisplayManager.state == .starting ? "STARTING…" : "INACTIVE"),
                    color: virtualDisplayManager.isReady ? ObsidianPalette.emerald : (virtualDisplayManager.state == .starting ? ObsidianPalette.amber : .secondary)
                )
                ObsidianStudioMetricPill(
                    label: "RESOLUTION",
                    value: "\(Int(virtualDisplayManager.virtualBounds.width))x\(Int(virtualDisplayManager.virtualBounds.height))",
                    color: ObsidianPalette.teal
                )
                ObsidianStudioMetricPill(
                    label: "DISPLAY ID",
                    value: virtualDisplayManager.virtualDisplayID.map { String($0) } ?? "--",
                    color: ObsidianPalette.cyan
                )
                Spacer()
                Button("Open macOS Displays") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.Displays-Settings.extension") {
                        NSWorkspace.shared.open(url)
                    }
                }
                .buttonStyle(.obsidian(compact: true))
            }
        }
        .padding(12)
        .background(ObsidianPalette.canvas.opacity(0.65), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(ObsidianPalette.teal.opacity(0.25), lineWidth: 1)
        )
    }

    #if arch(arm64)
    private var vmStorageAndDefaultsSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    TintedIconBadge(systemName: "externaldrive.fill.badge.checkmark", color: ObsidianPalette.cyan, size: 28)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("// AGENT VM STORAGE LOCATION")
                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                            .foregroundStyle(ObsidianPalette.cyan)
                        Text("Store or load isolated macOS & ARM64 Linux sandboxes on your internal drive or an external SSD (/Volumes/...).")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(agentVMManager.storageInfo.isExternalVolume ? "EXTERNAL DRIVE" : "INTERNAL DISK")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundStyle(ObsidianPalette.cyan)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(ObsidianPalette.cyan.opacity(0.16), in: Capsule())
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text(agentVMManager.storageInfo.path)
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                    HStack(spacing: 12) {
                        Label("Volume: \(agentVMManager.storageInfo.volumeName)", systemImage: "internaldrive")
                        Label(
                            "Available: \(agentVMManager.storageInfo.formattedAvailableSpace)",
                            systemImage: agentVMManager.storageInfo.hasLowFreeSpace ? "exclamationmark.triangle.fill" : "checkmark.circle"
                        )
                        .foregroundStyle(agentVMManager.storageInfo.hasLowFreeSpace ? ObsidianPalette.amber : .secondary)
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(ObsidianPalette.terminalBg, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.white.opacity(0.08), lineWidth: 1))

                if !agentVMManager.storageInfo.isMounted {
                    Label("Drive '\(agentVMManager.storageInfo.volumeName)' is currently unmounted. Connect it or select another location.", systemImage: "exclamationmark.octagon.fill")
                        .font(.caption)
                        .foregroundStyle(ObsidianPalette.crimson)
                } else if agentVMManager.storageInfo.hasLowFreeSpace {
                    Label("Less than 45 GB free on '\(agentVMManager.storageInfo.volumeName)'. Installing a fresh macOS VM typically requires at least 45 GB.", systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(ObsidianPalette.amber)
                }

                HStack(spacing: 10) {
                    ObsidianActionButton(title: "Choose Location…", symbol: "folder", tint: ObsidianPalette.cyan, filled: true, compact: true) {
                        agentVMManager.chooseStorageLocation()
                    }
                    .disabled(agentVMManager.virtualMachineForDisplay != nil)

                    ObsidianActionButton(title: "Open Folder", symbol: "arrow.up.right.square", tint: ObsidianPalette.teal, compact: true) {
                        if agentVMManager.storageInfo.isMounted {
                            try? FileManager.default.createDirectory(at: agentVMManager.paths.baseDirectory, withIntermediateDirectories: true)
                            NSWorkspace.shared.open(agentVMManager.paths.baseDirectory)
                        }
                    }
                    .disabled(!agentVMManager.storageInfo.isMounted)

                    ObsidianActionButton(title: "Use Default Location", tint: .secondary, compact: true) {
                        agentVMManager.resetStorageDirectoryToDefault()
                    }
                    .disabled(agentVMManager.virtualMachineForDisplay != nil)
                }
            }
            .padding(12)
            .background(ObsidianPalette.canvas.opacity(0.65), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(ObsidianPalette.cyan.opacity(0.25), lineWidth: 1))

            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    TintedIconBadge(systemName: "cpu.fill", color: ObsidianPalette.teal, size: 28)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("// DEFAULT NEW-VM HARDWARE PROFILE & LIFECYCLE")
                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                            .foregroundStyle(ObsidianPalette.teal)
                        Text("Default CPU, RAM & disk size applied when provisioning new macOS or Linux VMs (`AF_VSOCK` port \(AgentVMVsockFrameCodec.defaultPort)).")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(agentVMManager.vmState.displayTitle)
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundStyle(agentVMManager.isVMRunning ? ObsidianPalette.emerald : .secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background((agentVMManager.isVMRunning ? ObsidianPalette.emerald : Color.secondary).opacity(0.16), in: Capsule())
                }

                HStack(spacing: 14) {
                    defaultStepperMetric(
                        label: "DEFAULT CPU",
                        valueText: "\(model.defaultHardwareProfile.cpuCount) vCPUs",
                        canDecrement: model.defaultHardwareProfile.cpuCount > AgentVMHardwareProfile.minimumCPUCores,
                        canIncrement: model.defaultHardwareProfile.cpuCount < model.hostMaxCPUCores,
                        onDecrement: {
                            var copy = model.defaultHardwareProfile
                            copy.cpuCount -= 1
                            model.updateDefaultHardwareProfile(copy)
                        },
                        onIncrement: {
                            var copy = model.defaultHardwareProfile
                            copy.cpuCount += 1
                            model.updateDefaultHardwareProfile(copy)
                        }
                    )

                    defaultStepperMetric(
                        label: "DEFAULT RAM",
                        valueText: "\(model.defaultHardwareProfile.memorySizeGB) GB",
                        canDecrement: model.defaultHardwareProfile.memorySizeGB > AgentVMHardwareProfile.minimumMemoryGB,
                        canIncrement: model.defaultHardwareProfile.memorySizeGB < model.hostMaxMemoryGB,
                        onDecrement: {
                            var copy = model.defaultHardwareProfile
                            copy.memorySizeGB -= 1
                            model.updateDefaultHardwareProfile(copy)
                        },
                        onIncrement: {
                            var copy = model.defaultHardwareProfile
                            copy.memorySizeGB += 1
                            model.updateDefaultHardwareProfile(copy)
                        }
                    )

                    defaultStepperMetric(
                        label: "DEFAULT DISK",
                        valueText: "\(model.defaultHardwareProfile.diskSizeGB) GB",
                        canDecrement: model.defaultHardwareProfile.diskSizeGB >= AgentVMHardwareProfile.minimumDiskGB + 5,
                        canIncrement: model.defaultHardwareProfile.diskSizeGB + 5 <= AgentVMHardwareProfile.maximumDiskGB,
                        onDecrement: {
                            var copy = model.defaultHardwareProfile
                            copy.diskSizeGB -= 5
                            model.updateDefaultHardwareProfile(copy)
                        },
                        onIncrement: {
                            var copy = model.defaultHardwareProfile
                            copy.diskSizeGB += 5
                            model.updateDefaultHardwareProfile(copy)
                        }
                    )
                }

                HStack(spacing: 10) {
                    if agentVMManager.isVMRunning {
                        ObsidianActionButton(title: "Pause VM", symbol: "pause.fill", tint: ObsidianPalette.amber, compact: true) {
                            Task { await agentVMManager.pauseVM() }
                        }
                        ObsidianActionButton(title: "Stop VM", symbol: "stop.fill", tint: ObsidianPalette.crimson, compact: true) {
                            Task { await agentVMManager.stopVM(force: false) }
                        }
                    } else if agentVMManager.isVMInstalled {
                        ObsidianActionButton(title: "Start Selected VM", symbol: "play.fill", tint: ObsidianPalette.emerald, filled: true, compact: true) {
                            Task { await agentVMManager.startVM() }
                        }
                        ObsidianActionButton(title: "Create Another VM…", symbol: "plus", tint: ObsidianPalette.cyan, compact: true) {
                            model.isShowingCreateSheet = true
                        }
                    } else {
                        ObsidianActionButton(title: "Browse OS Catalog & Create VM…", symbol: "sparkles", tint: ObsidianPalette.cyan, filled: true, compact: true) {
                            model.isShowingCreateSheet = true
                        }
                        .disabled(!agentVMManager.storageInfo.isMounted || !agentVMManager.isSupportedOnHost)
                    }
                }
            }
            .padding(12)
            .background(ObsidianPalette.canvas.opacity(0.65), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(ObsidianPalette.teal.opacity(0.25), lineWidth: 1))
        }
    }

    private func defaultStepperMetric(
        label: String,
        valueText: String,
        canDecrement: Bool,
        canIncrement: Bool,
        onDecrement: @escaping () -> Void,
        onIncrement: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label)
                .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                .foregroundStyle(.secondary)
            HStack(spacing: 6) {
                Text(valueText)
                    .font(.system(size: 11.5, weight: .bold, design: .monospaced))
                Spacer()
                ObsidianActionButton(title: "-", tint: .secondary, compact: true, action: onDecrement)
                    .disabled(!canDecrement)
                ObsidianActionButton(title: "+", tint: ObsidianPalette.cyan, compact: true, action: onIncrement)
                    .disabled(!canIncrement)
            }
        }
        .padding(9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ObsidianPalette.terminalBg, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.white.opacity(0.08), lineWidth: 1))
    }

    private var multiVMManagerCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: "server.rack")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(ObsidianPalette.cyan)
                VStack(alignment: .leading, spacing: 2) {
                    Text("// MULTI-VM SANDBOX LIBRARY (macOS + ARM64 LINUX)")
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                    Text("\(agentVMManager.storageInfo.volumeName) · \(agentVMManager.storageInfo.formattedAvailableSpace) free · \(agentVMManager.paths.baseDirectory.path)")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()

                Button {
                    agentVMManager.chooseStorageLocation()
                } label: {
                    Label("Storage…", systemImage: "externaldrive.badge.plus")
                        .font(.caption2)
                }
                .buttonStyle(.obsidian(tint: ObsidianPalette.teal, compact: true))
                .disabled(agentVMManager.virtualMachineForDisplay != nil)

                Button {
                    model.isShowingCreateSheet = true
                } label: {
                    Label("+ New VM", systemImage: "plus")
                        .font(.caption2.weight(.semibold))
                }
                .buttonStyle(.obsidian(tint: ObsidianPalette.emerald, prominent: true, compact: true))
                .disabled(agentVMManager.virtualMachineForDisplay != nil)
            }

            if agentVMManager.vms.isEmpty {
                emptyVMLibraryCard
            } else {
                HStack(alignment: .top, spacing: 12) {
                    vmLibrarySidebar
                        .frame(width: 245)

                    if let selected = agentVMManager.selectedVM {
                        selectedVMInspector(vm: selected)
                            .frame(maxWidth: .infinity)
                    }
                }
            }
        }
        .padding(12)
        .background(ObsidianPalette.canvas.opacity(0.65), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(ObsidianPalette.cyan.opacity(0.25), lineWidth: 1)
        )
    }

    private var emptyVMLibraryCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("No Agent VMs installed in '\(agentVMManager.storageInfo.volumeName)' yet.")
                .font(.caption.weight(.semibold))
            Text("Create a lightweight Debian, Ubuntu, Alpine, or Fedora ARM64 sandbox with zero-wizard cloud-init, boot a custom Linux .iso, or install Apple-signed macOS.")
                .font(.caption2)
                .foregroundStyle(.secondary)
            HStack(spacing: 8) {
                Button {
                    model.isShowingCreateSheet = true
                } label: {
                    Label("Browse OS Catalog & Create VM…", systemImage: "sparkles")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, prominent: true, compact: true))

                Button("VM Settings…") {
                    onOpenSettings(.guiAndVM)
                }
                .buttonStyle(.obsidian(compact: true))
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ObsidianPalette.terminalBg, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(ObsidianPalette.cyan.opacity(0.18), lineWidth: 1))
    }

    private var vmLibrarySidebar: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("SAVED VMS (\(agentVMManager.vms.count))")
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .foregroundStyle(.secondary)

            ForEach(agentVMManager.vms) { vm in
                let isSelected = agentVMManager.selectedVMID == vm.id
                let isRunning = agentVMManager.runningVMID == vm.id && agentVMManager.vmState == .running
                let isPaused = agentVMManager.runningVMID == vm.id && agentVMManager.vmState == .paused

                Button {
                    agentVMManager.selectVM(id: vm.id)
                    model.forceSyncDrafts(from: vm)
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(isRunning ? ObsidianPalette.emerald : (isPaused ? ObsidianPalette.amber : (isSelected ? ObsidianPalette.cyan : Color.secondary.opacity(0.4))))
                                .frame(width: 7, height: 7)
                            Image(systemName: vm.osFamily.sfSymbol)
                                .font(.caption)
                                .foregroundStyle(ObsidianPalette.cyan)
                            Text(vm.name)
                                .font(.system(size: 11.5, weight: .semibold))
                                .lineLimit(1)
                            Spacer()
                        }
                        HStack(spacing: 5) {
                            Text(vm.osVersionLabel)
                            Text("·")
                            Text(vm.variant.displayName)
                        }
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                        Text("\(vm.hardware.cpuCount)c · \(vm.hardware.memorySizeGB)GB · \(vm.hardware.diskSizeGB)GB\(vm.snapshots.isEmpty ? "" : " · \(vm.snapshots.count) snap")")
                            .font(.system(size: 9, design: .monospaced))
                            .foregroundStyle(ObsidianPalette.teal.opacity(0.9))
                    }
                    .padding(9)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        (isSelected ? ObsidianPalette.cyan : Color.white).opacity(isSelected ? 0.14 : 0.04),
                        in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .strokeBorder(isSelected ? ObsidianPalette.cyan.opacity(0.55) : Color.white.opacity(0.09), lineWidth: 1)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func selectedVMInspector(vm: AgentVMManifest) -> some View {
        let isThisRunning = agentVMManager.runningVMID == vm.id && agentVMManager.vmState == .running
        let isThisPaused = agentVMManager.runningVMID == vm.id && agentVMManager.vmState == .paused
        let isAnyBusy = agentVMManager.virtualMachineForDisplay != nil
            || agentVMManager.vmState == .downloadingRestoreImage
            || agentVMManager.vmState == .installingMacOS

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: vm.osFamily.sfSymbol)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(ObsidianPalette.cyan)
                VStack(alignment: .leading, spacing: 2) {
                    Text(vm.name)
                        .font(.system(size: 13, weight: .bold))
                    Text("\(vm.osVersionLabel) · \(vm.variant.displayName) · \(vm.bootMode.displayName)")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                Spacer()

                if isThisRunning {
                    Button {
                        Task { await agentVMManager.pauseVM() }
                    } label: {
                        Label("Pause", systemImage: "pause.fill")
                            .font(.caption2.weight(.semibold))
                    }
                    .buttonStyle(.obsidian(tint: ObsidianPalette.amber, compact: true))

                    Button {
                        Task { await agentVMManager.stopVM(force: false) }
                    } label: {
                        Label("Stop", systemImage: "stop.fill")
                            .font(.caption2.weight(.semibold))
                    }
                    .buttonStyle(.obsidian(tint: ObsidianPalette.crimson, compact: true))
                } else if isThisPaused {
                    Button {
                        Task { await agentVMManager.resumeVM() }
                    } label: {
                        Label("Resume", systemImage: "play.fill")
                            .font(.caption2.weight(.semibold))
                    }
                    .buttonStyle(.obsidian(tint: ObsidianPalette.emerald, prominent: true, compact: true))

                    Button {
                        Task { await agentVMManager.stopVM(force: false) }
                    } label: {
                        Label("Stop", systemImage: "stop.fill")
                            .font(.caption2.weight(.semibold))
                    }
                    .buttonStyle(.obsidian(tint: ObsidianPalette.crimson, compact: true))
                } else {
                    Button {
                        Task { await agentVMManager.startVM(id: vm.id) }
                    } label: {
                        Label("Start VM", systemImage: "play.fill")
                            .font(.caption2.weight(.semibold))
                    }
                    .buttonStyle(.obsidian(tint: ObsidianPalette.emerald, prominent: true, compact: true))
                    .disabled(isAnyBusy || !agentVMManager.storageInfo.isMounted)
                }

                if let onOpenLiveScreenFeed {
                    Button {
                        onOpenLiveScreenFeed()
                    } label: {
                        Label("Display", systemImage: "display")
                            .font(.caption2)
                    }
                    .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, compact: true))
                }
            }

            if !agentVMManager.statusDetail.isEmpty {
                Text(agentVMManager.statusDetail)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            if let err = agentVMManager.lastErrorMessage, !err.isEmpty {
                Text(err)
                    .font(.caption2)
                    .foregroundStyle(ObsidianPalette.crimson)
            }

            // Tab selector
            HStack(spacing: 6) {
                ForEach(VMStudioInspectorTab.allCases) { tab in
                    if tab == .serialConsole && vm.bootMode != .linuxEFI {
                        EmptyView()
                    } else {
                        let active = model.inspectorTab == tab
                        Button(tab.rawValue) {
                            model.inspectorTab = tab
                        }
                        .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, prominent: active, compact: true))
                    }
                }
                Spacer()

                Button {
                    Task { _ = await agentVMManager.cloneVM(id: vm.id) }
                } label: {
                    Label("Clone", systemImage: "doc.on.doc")
                        .font(.caption2)
                }
                .buttonStyle(.obsidian(compact: true))
                .disabled(isAnyBusy)

                if model.confirmDeleteVMID == vm.id {
                    Button("Confirm Delete", role: .destructive) {
                        model.confirmDeleteVMID = nil
                        Task { await agentVMManager.deleteVM(id: vm.id) }
                    }
                    .buttonStyle(.obsidian(tint: ObsidianPalette.crimson, prominent: true, compact: true))
                    Button("Cancel") {
                        model.confirmDeleteVMID = nil
                    }
                    .buttonStyle(.obsidian(compact: true))
                } else {
                    Button(role: .destructive) {
                        model.confirmDeleteVMID = vm.id
                    } label: {
                        Label("Delete", systemImage: "trash")
                            .font(.caption2)
                    }
                    .buttonStyle(.obsidian(tint: ObsidianPalette.crimson, compact: true))
                    .disabled(isAnyBusy)
                }
            }

            Divider().overlay(Color.white.opacity(0.08))

            switch model.inspectorTab {
            case .overview:
                overviewAndHardwareTab(vm: vm, isVMRunning: isThisRunning || isThisPaused)
            case .snapshots:
                snapshotsTab(vm: vm, isVMRunning: isThisRunning || isThisPaused)
            case .serialConsole:
                serialConsoleTab(vm: vm)
            }
        }
        .padding(12)
        .background(ObsidianPalette.terminalBg, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(ObsidianPalette.cyan.opacity(0.22), lineWidth: 1))
    }

    private func overviewAndHardwareTab(vm: AgentVMManifest, isVMRunning: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                ObsidianStudioMetricPill(
                    label: "VSOCK AGENT",
                    value: agentVMManager.guestAgentConnected && agentVMManager.runningVMID == vm.id ? "CONNECTED" : "WAITING",
                    color: agentVMManager.guestAgentConnected && agentVMManager.runningVMID == vm.id ? ObsidianPalette.emerald : .secondary
                )
                ObsidianStudioMetricPill(
                    label: "GUI INPUT",
                    value: agentVMManager.guestAccessibilityGranted && agentVMManager.runningVMID == vm.id ? "READY" : (vm.variant == .minimalCLI ? "CLI ONLY" : "PENDING"),
                    color: agentVMManager.guestAccessibilityGranted && agentVMManager.runningVMID == vm.id ? ObsidianPalette.emerald : .secondary
                )
                ObsidianStudioMetricPill(
                    label: "GUEST OS",
                    value: agentVMManager.runningVMID == vm.id && !agentVMManager.guestOSVersion.isEmpty ? agentVMManager.guestOSVersion : vm.osFamily.shortName,
                    color: ObsidianPalette.cyan
                )
                Spacer()
            }

            HStack(spacing: 8) {
                Button {
                    try? agentVMManager.stageSharedGuestTools(into: agentVMManager.vmDirectoryURL(for: vm).appendingPathComponent("Shared", isDirectory: true))
                } label: {
                    Label("Stage Guest Tools", systemImage: "square.and.arrow.down")
                        .font(.caption2)
                }
                .buttonStyle(.obsidian(compact: true))

                Button {
                    NSWorkspace.shared.open(agentVMManager.vmDirectoryURL(for: vm).appendingPathComponent("Shared", isDirectory: true))
                } label: {
                    Label("Open Shared Folder", systemImage: "folder")
                        .font(.caption2)
                }
                .buttonStyle(.obsidian(compact: true))

                if agentVMManager.guestAgentConnected && agentVMManager.runningVMID == vm.id {
                    Button("Push Clipboard →") {
                        Task { _ = await agentVMManager.pushClipboardToVM() }
                    }
                    .buttonStyle(.obsidian(compact: true))

                    Button("← Pull Clipboard") {
                        Task { _ = await agentVMManager.pullClipboardFromVM() }
                    }
                    .buttonStyle(.obsidian(compact: true))
                }
                Spacer()
            }

            if vm.osFamily.isLinux {
                LinuxGuestAgentGuideCard(
                    agentVMManager: agentVMManager,
                    preferRootSharedFolder: false,
                    isCompact: true
                )
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("HARDWARE & CONFIGURATION")
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundStyle(.secondary)

                HStack(spacing: 8) {
                    TextField("VM Name", text: $model.hardwareNameDraft)
                        .textFieldStyle(ObsidianTextFieldStyle())
                    Text("CPU:")
                        .font(.caption2)
                    Text("\(model.hardwareCPU)")
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                    Button("-") { model.hardwareCPU = max(AgentVMHardwareProfile.minimumCPUCores, model.hardwareCPU - 1) }
                        .buttonStyle(.obsidian(compact: true))
                    Button("+") { model.hardwareCPU = min(AgentVMHardwareProfile.maximumCPUCores, model.hardwareCPU + 1) }
                        .buttonStyle(.obsidian(compact: true))

                    Text("RAM:")
                        .font(.caption2)
                    Text("\(model.hardwareRAMGB) GB")
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                    Button("-") { model.hardwareRAMGB = max(AgentVMHardwareProfile.minimumMemoryGB, model.hardwareRAMGB - 1) }
                        .buttonStyle(.obsidian(compact: true))
                    Button("+") { model.hardwareRAMGB = min(AgentVMHardwareProfile.maximumMemoryGB, model.hardwareRAMGB + 1) }
                        .buttonStyle(.obsidian(compact: true))
                }
                .disabled(isVMRunning)

                HStack(spacing: 8) {
                    Text("Disk Quota: \(model.hardwareDiskGB) GB")
                        .font(.system(size: 10, design: .monospaced))
                    Button("+8 GB") { model.hardwareDiskGB = min(AgentVMHardwareProfile.maximumDiskGB, model.hardwareDiskGB + 8) }
                        .buttonStyle(.obsidian(compact: true))
                        .disabled(isVMRunning)

                    if vm.osFamily.isLinux {
                        HStack(spacing: 6) {
                            ObsidianToggleSwitch(isOn: $model.hardwareRosetta, tint: ObsidianPalette.teal)
                            Text("Rosetta x86_64")
                                .font(.caption2)
                        }
                        .disabled(isVMRunning)
                    }

                    Spacer()

                    Button("Apply Changes") {
                        let updated = AgentVMHardwareProfile(
                            cpuCount: model.hardwareCPU,
                            memorySizeGB: model.hardwareRAMGB,
                            diskSizeGB: model.hardwareDiskGB,
                            displayWidth: vm.hardware.displayWidth,
                            displayHeight: vm.hardware.displayHeight
                        )
                        agentVMManager.updateVMHardware(
                            vmID: vm.id,
                            name: model.hardwareNameDraft,
                            hardware: updated,
                            rosettaEnabled: model.hardwareRosetta
                        )
                    }
                    .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, prominent: true, compact: true))
                    .disabled(isVMRunning)
                }

                if vm.bootMode == .linuxEFI {
                    HStack(spacing: 8) {
                        Image(systemName: "opticaldisc")
                            .foregroundStyle(ObsidianPalette.teal)
                        Text(vm.attachedISOPath.map { "Attached ISO: \(URL(fileURLWithPath: $0).lastPathComponent)" } ?? "No custom ISO attached")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer()
                        Button("Attach ISO…") {
                            let panel = NSOpenPanel()
                            panel.canChooseFiles = true
                            panel.canChooseDirectories = false
                            panel.allowedContentTypes = [UTType(filenameExtension: "iso") ?? .diskImage]
                            if panel.runModal() == .OK, let url = panel.url {
                                agentVMManager.attachISO(to: vm.id, url: url)
                            }
                        }
                        .buttonStyle(.obsidian(compact: true))
                        .disabled(isVMRunning)

                        if vm.attachedISOPath != nil {
                            Button("Eject ISO") {
                                agentVMManager.ejectISO(from: vm.id)
                            }
                            .buttonStyle(.obsidian(tint: ObsidianPalette.amber, compact: true))
                            .disabled(isVMRunning)
                        }
                    }
                }
            }
            .padding(10)
            .background(ObsidianPalette.canvas.opacity(0.45), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Color.white.opacity(0.08), lineWidth: 1))
        }
    }

    private func snapshotsTab(vm: AgentVMManifest, isVMRunning: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                TextField("Snapshot name (e.g., Clean Base)", text: $model.snapshotNameDraft)
                    .textFieldStyle(ObsidianTextFieldStyle())
                Button {
                    let name = model.snapshotNameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                    let resolved = name.isEmpty ? "Snapshot \(vm.snapshots.count + 1)" : name
                    model.snapshotNameDraft = ""
                    Task { _ = await agentVMManager.createSnapshot(vmID: vm.id, name: resolved) }
                } label: {
                    Label("Take APFS Snapshot", systemImage: "camera.aperture")
                        .font(.caption2.weight(.semibold))
                }
                .buttonStyle(.obsidian(tint: ObsidianPalette.emerald, prominent: true, compact: true))
                .disabled(isVMRunning)
            }

            if vm.snapshots.isEmpty {
                Text("No snapshots yet. Stop the VM and click Take APFS Snapshot for instant zero-copy rollback.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 8)
            } else {
                ForEach(vm.snapshots) { snap in
                    HStack(spacing: 10) {
                        Image(systemName: "clock.arrow.circlepath")
                            .foregroundStyle(ObsidianPalette.cyan)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(snap.name)
                                .font(.caption.weight(.semibold))
                            Text("\(snap.createdAt.formatted(date: .abbreviated, time: .shortened)) · \(ByteCountFormatter.string(fromByteCount: snap.sizeBytes, countStyle: .file))")
                                .font(.system(size: 9, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Restore") {
                            Task { _ = await agentVMManager.restoreSnapshot(vmID: vm.id, snapshotID: snap.id) }
                        }
                        .buttonStyle(.obsidian(tint: ObsidianPalette.amber, compact: true))

                        Button(role: .destructive) {
                            agentVMManager.deleteSnapshot(vmID: vm.id, snapshotID: snap.id)
                        } label: {
                            Image(systemName: "trash")
                                .font(.caption2)
                        }
                        .buttonStyle(.obsidian(tint: ObsidianPalette.crimson, compact: true))
                    }
                    .padding(8)
                    .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.white.opacity(0.08), lineWidth: 1))
                }
            }
        }
    }

    private func serialConsoleTab(vm: AgentVMManifest) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("VIRTIO SERIAL CONSOLE (\(vm.name.uppercased()))")
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(agentVMManager.serialConsoleLog, forType: .string)
                }
                .buttonStyle(.obsidian(compact: true))
                Button("Clear") {
                    agentVMManager.clearSerialConsoleLog()
                }
                .buttonStyle(.obsidian(compact: true))
            }

            ScrollView {
                Text(agentVMManager.serialConsoleLog.isEmpty ? "Serial console log will stream here when the Linux VM boots…" : agentVMManager.serialConsoleLog)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(agentVMManager.serialConsoleLog.isEmpty ? .secondary : ObsidianPalette.emerald.opacity(0.92))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .padding(10)
            }
            .frame(minHeight: 190, maxHeight: 280)
            .background(Color.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(ObsidianPalette.cyan.opacity(0.18), lineWidth: 1))
        }
    }
    #endif
}

private struct ObsidianStudioMetricPill: View {
    let label: String
    let value: String
    let color: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label)
                .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(color)
                .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(color.opacity(0.28), lineWidth: 1))
    }
}
