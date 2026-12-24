import AppKit
import Foundation
import ShermanStCore
import SwiftUI
#if arch(arm64)
import Virtualization
#endif

struct StartupReadinessSnapshot: Equatable, Sendable {
    var screenRecordingGranted: Bool = false
    var accessibilityGranted: Bool = false
    var tunnelClientAvailable: Bool = false
    var runtimeKeyPresent: Bool = false
    var tunnelIDConfigured: Bool = false
    var localMCPRunning: Bool = false
    var virtualizationSupported: Bool = false
    var vmStorageMounted: Bool = true
    var vmInstalled: Bool = false
    var vmStoragePath: String = ""

    var requiredPermissionsReady: Bool {
        screenRecordingGranted && accessibilityGranted
    }

    var missingRequiredCount: Int {
        var missing = 0
        if !screenRecordingGranted { missing += 1 }
        if !accessibilityGranted { missing += 1 }
        if !vmStorageMounted { missing += 1 }
        return missing
    }

    func shouldAutoPresentOnLaunch(suppressWhenReady: Bool) -> Bool {
        if !requiredPermissionsReady || !vmStorageMounted {
            return true
        }
        return !suppressWhenReady
    }
}

enum StartupOnboardingTab: String, CaseIterable {
    case setupGuide
    case preflightChecklist

    var title: String {
        switch self {
        case .setupGuide: return "Quick Setup"
        case .preflightChecklist: return "Preflight Checklist"
        }
    }
}

@MainActor
final class StartupReadinessModel: ObservableObject {
    static let suppressWhenReadyKey = "startup.readiness.suppressWhenReady"
    static let hideSetupGuideOnStartupKey = "startup.setupGuide.hideOnStartup"
    static let hasShownFirstLaunchReadinessKey = "startup.readiness.hasShownFirstLaunch"

    @Published var snapshot: StartupReadinessSnapshot = StartupReadinessSnapshot()
    @Published var isPresented: Bool = false
    @Published var preferredOnboardingTab: StartupOnboardingTab = .setupGuide
    @Published var suppressWhenReady: Bool {
        didSet {
            defaults.set(suppressWhenReady, forKey: Self.suppressWhenReadyKey)
        }
    }
    @Published var hideSetupGuideOnStartup: Bool {
        didSet {
            defaults.set(hideSetupGuideOnStartup, forKey: Self.hideSetupGuideOnStartupKey)
        }
    }

    private let defaults: UserDefaults
    private var timer: Timer?
    private var didEvaluateLaunch = false

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if defaults.object(forKey: Self.suppressWhenReadyKey) == nil {
            self.suppressWhenReady = true
        } else {
            self.suppressWhenReady = defaults.bool(forKey: Self.suppressWhenReadyKey)
        }
        self.hideSetupGuideOnStartup = defaults.bool(forKey: Self.hideSetupGuideOnStartupKey)
    }

    func evaluateOnAppear(
        localMCPRunning: Bool,
        tunnelID: String,
        policyStore: SupervisedGUIPolicyStore = .shared
    ) {
        refreshNow(localMCPRunning: localMCPRunning, tunnelID: tunnelID, policyStore: policyStore) { [weak self] fresh in
            guard let self else { return }
            if !self.didEvaluateLaunch {
                self.didEvaluateLaunch = true
                let isVeryFirstLaunch = !self.defaults.bool(forKey: Self.hasShownFirstLaunchReadinessKey)
                if isVeryFirstLaunch || (!self.hideSetupGuideOnStartup && fresh.shouldAutoPresentOnLaunch(suppressWhenReady: self.suppressWhenReady)) {
                    self.defaults.set(true, forKey: Self.hasShownFirstLaunchReadinessKey)
                    self.preferredOnboardingTab = .setupGuide
                    self.isPresented = true
                }
            }
        }
    }

    func openChecklist(
        localMCPRunning: Bool,
        tunnelID: String,
        policyStore: SupervisedGUIPolicyStore = .shared,
        tab: StartupOnboardingTab = .preflightChecklist
    ) {
        preferredOnboardingTab = tab
        refreshNow(localMCPRunning: localMCPRunning, tunnelID: tunnelID, policyStore: policyStore)
        isPresented = true
    }

    func dismissChecklist() {
        stopAutoRefresh()
        isPresented = false
    }

    func startAutoRefresh(
        localMCPRunningProvider: @escaping @MainActor () -> Bool,
        tunnelIDProvider: @escaping @MainActor () -> String,
        policyStore: SupervisedGUIPolicyStore = .shared
    ) {
        stopAutoRefresh()
        refreshNow(
            localMCPRunning: localMCPRunningProvider(),
            tunnelID: tunnelIDProvider(),
            policyStore: policyStore
        )
        timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isPresented else { return }
                self.refreshNow(
                    localMCPRunning: localMCPRunningProvider(),
                    tunnelID: tunnelIDProvider(),
                    policyStore: policyStore
                )
            }
        }
    }

    func stopAutoRefresh() {
        timer?.invalidate()
        timer = nil
    }

    func refreshNow(
        localMCPRunning: Bool,
        tunnelID: String,
        policyStore: SupervisedGUIPolicyStore = .shared,
        onComplete: (@MainActor (StartupReadinessSnapshot) -> Void)? = nil
    ) {
        let vmBaseURL = AgentVMPaths.resolvedBaseDirectory(from: policyStore)
        let configuredTunnelID = tunnelID.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("tunnel_")

        Task.detached(priority: .userInitiated) {
            let screen = DarwinScreenAndGUIDriver.hasScreenRecordingPermission
            let accessibility = DarwinScreenAndGUIDriver.hasAccessibilityPermission
            let tunnelBinExists = FileManager.default.isExecutableFile(atPath: TunnelClientReleasePin.executablePath)

            let keychainStore = DataProtectionKeychainCredentialStore.activeRuntimeStore()
            let keyPresent: Bool = {
                if case .success(true) = keychainStore.hasRuntimeKey() {
                    return true
                }
                return false
            }()

            #if arch(arm64)
            let storageInfo = AgentVMPaths(baseDirectory: vmBaseURL).inspectStorageVolume()
            let virtSupported = VZVirtualMachine.isSupported
            let vmMounted = storageInfo.isMounted
            let vmInstalled = storageInfo.isInstalled
            let storagePath = storageInfo.path
            #else
            let virtSupported = false
            let vmMounted = true
            let vmInstalled = false
            let storagePath = vmBaseURL.path
            #endif

            let computed = StartupReadinessSnapshot(
                screenRecordingGranted: screen,
                accessibilityGranted: accessibility,
                tunnelClientAvailable: tunnelBinExists,
                runtimeKeyPresent: keyPresent,
                tunnelIDConfigured: configuredTunnelID,
                localMCPRunning: localMCPRunning,
                virtualizationSupported: virtSupported,
                vmStorageMounted: vmMounted,
                vmInstalled: vmInstalled,
                vmStoragePath: storagePath
            )

            await MainActor.run {
                self.snapshot = computed
                onComplete?(computed)
            }
        }
    }
}

/// Minimalist cyberpunk Startup Access & System Readiness Checklist sheet.
struct StartupReadinessView: View {
    @ObservedObject var readinessModel: StartupReadinessModel
    @ObservedObject var themeStore: ShermanStThemeStore
    @ObservedObject var connectionManager: ControlPlaneConnectionManager
    let onOpenSettingsSection: (SettingsSection) -> Void
    var embeddedInOnboardingContainer: Bool = false

    var body: some View {
        Group {
            if embeddedInOnboardingContainer {
                checklistContent
            } else {
                ZStack {
                    ObsidianTechnicalGridBackground(themeStore: themeStore)
                    checklistContent
                        .padding(24)
                }
                .frame(minWidth: 640, idealWidth: 680, minHeight: 480)
                .preferredColorScheme(ShermanStThemeStore.shared.preferredColorScheme)
                .tint(themeStore.accentColor)
                .onAppear {
                    readinessModel.startAutoRefresh(
                        localMCPRunningProvider: { connectionManager.isLocalMCPListening },
                        tunnelIDProvider: { connectionManager.tunnelID }
                    )
                }
                .onDisappear {
                    readinessModel.stopAutoRefresh()
                }
            }
        }
    }

    private var checklistContent: some View {
        VStack(alignment: .leading, spacing: 16) {
            if !embeddedInOnboardingContainer {
                // Header
                HStack(spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill((readinessModel.snapshot.requiredPermissionsReady ? ObsidianPalette.emerald : ObsidianPalette.amber).opacity(0.18))
                            .frame(width: 40, height: 40)
                        Image(systemName: readinessModel.snapshot.requiredPermissionsReady ? "checkmark.shield.fill" : "exclamationmark.shield.fill")
                            .font(.title3)
                            .foregroundStyle(readinessModel.snapshot.requiredPermissionsReady ? ObsidianPalette.emerald : ObsidianPalette.amber)
                    }
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder((readinessModel.snapshot.requiredPermissionsReady ? ObsidianPalette.emerald : ObsidianPalette.amber).opacity(0.45), lineWidth: 1)
                    )

                    VStack(alignment: .leading, spacing: 2) {
                        Text("// SYSTEM READINESS CHECKLIST")
                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                            .foregroundStyle(ObsidianPalette.cyan)
                        Text("Access & Control Plane Preflight")
                            .font(.title3.weight(.semibold))
                    }

                    Spacer()

                    Button {
                        readinessModel.refreshNow(
                            localMCPRunning: connectionManager.isLocalMCPListening,
                            tunnelID: connectionManager.tunnelID
                        )
                    } label: {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, compact: true))
                }
            }

            // 4 Real-Time Preflight Cards
                VStack(spacing: 10) {
                    readinessCard(
                        icon: "record.circle",
                        title: "Screen Recording Permission",
                        subtitle: readinessModel.snapshot.screenRecordingGranted
                            ? "Granted (CGPreflightScreenCaptureAccess). Live ScreenCaptureKit feeds & screenshots enabled."
                            : "Required for screen.capture and Virtual Display SCStream video.",
                        statusText: readinessModel.snapshot.screenRecordingGranted ? "GRANTED" : "MISSING",
                        statusColor: readinessModel.snapshot.screenRecordingGranted ? ObsidianPalette.emerald : ObsidianPalette.amber
                    ) {
                        if !readinessModel.snapshot.screenRecordingGranted {
                            Button("Request") {
                                DarwinScreenAndGUIDriver.requestScreenRecordingPermission()
                            }
                            .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, compact: true))
                            Button("Open Settings") {
                                DarwinScreenAndGUIDriver.openScreenRecordingSettings()
                            }
                            .buttonStyle(.obsidian(tint: ObsidianPalette.amber, prominent: true, compact: true))
                        }
                    }

                    readinessCard(
                        icon: "cursorarrow.click.2",
                        title: "Accessibility Permission",
                        subtitle: readinessModel.snapshot.accessibilityGranted
                            ? "Granted (AXIsProcessTrusted). Window hit-testing, Virtual Display placement & pointer control enabled."
                            : "Required for gui.click, gui.type, gui.hotkey, gui.scroll & Anti-Self-Approval hit-testing.",
                        statusText: readinessModel.snapshot.accessibilityGranted ? "GRANTED" : "MISSING",
                        statusColor: readinessModel.snapshot.accessibilityGranted ? ObsidianPalette.emerald : ObsidianPalette.amber
                    ) {
                        if !readinessModel.snapshot.accessibilityGranted {
                            Button("Open Settings") {
                                DarwinScreenAndGUIDriver.openAccessibilitySettings()
                            }
                            .buttonStyle(.obsidian(tint: ObsidianPalette.amber, prominent: true, compact: true))
                        }
                    }

                    let mcpTunnelReady = readinessModel.snapshot.localMCPRunning
                        || (readinessModel.snapshot.tunnelClientAvailable && readinessModel.snapshot.runtimeKeyPresent && readinessModel.snapshot.tunnelIDConfigured)
                    readinessCard(
                        icon: "antenna.radiowaves.left.and.right",
                        title: "Local MCP & OpenAI Tunnel Readiness",
                        subtitle: mcpSummaryText,
                        statusText: mcpTunnelReady ? "READY" : (readinessModel.snapshot.tunnelClientAvailable ? "STANDBY" : "LOCAL ONLY"),
                        statusColor: mcpTunnelReady ? ObsidianPalette.emerald : ObsidianPalette.cyan
                    ) {
                        if !connectionManager.isLocalMCPListening {
                            Button("Start Local MCP") {
                                connectionManager.startLocalMCP()
                            }
                            .buttonStyle(.obsidian(tint: ObsidianPalette.emerald, compact: true))
                        }
                        Button("Connection…") {
                            readinessModel.dismissChecklist()
                            onOpenSettingsSection(.connection)
                        }
                        .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, compact: true))
                    }

                    let vmReady = readinessModel.snapshot.virtualizationSupported && readinessModel.snapshot.vmStorageMounted
                    readinessCard(
                        icon: "desktopcomputer",
                        title: "Agent VM Storage & Virtualization",
                        subtitle: vmSummaryText,
                        statusText: !readinessModel.snapshot.vmStorageMounted
                            ? "UNMOUNTED"
                            : (readinessModel.snapshot.vmInstalled ? "VM INSTALLED" : (vmReady ? "SUPPORTED" : "HOST ONLY")),
                        statusColor: !readinessModel.snapshot.vmStorageMounted
                            ? ObsidianPalette.crimson
                            : (vmReady ? ObsidianPalette.emerald : ObsidianPalette.amber)
                    ) {
                        Button("VM Storage…") {
                            readinessModel.dismissChecklist()
                            onOpenSettingsSection(.guiAndVM)
                        }
                        .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, compact: true))
                    }
                }

                Divider()
                    .overlay(ObsidianPalette.cyan.opacity(0.22))

                HStack {
                    Toggle("Don't show automatically when all required permissions are granted", isOn: $readinessModel.suppressWhenReady)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .toggleStyle(.obsidian(tint: ObsidianPalette.emerald))

                    Spacer()

                    Button(readinessModel.snapshot.requiredPermissionsReady ? "All Systems Ready — Enter Workspace" : "Skip for Now — Enter Workspace") {
                        readinessModel.dismissChecklist()
                    }
                    .buttonStyle(.obsidian(
                        tint: readinessModel.snapshot.requiredPermissionsReady ? ObsidianPalette.emerald : ObsidianPalette.cyan,
                        prominent: true
                    ))
                    .keyboardShortcut(.defaultAction)
                }
            }
    }

    private var mcpSummaryText: String {
        let localPart = connectionManager.isLocalMCPListening ? "Local MCP live" : "Local MCP idle"
        let clientPart = readinessModel.snapshot.tunnelClientAvailable ? "tunnel-client present" : "tunnel-client not installed"
        let keyPart = readinessModel.snapshot.runtimeKeyPresent ? "runtime key stored" : "no runtime key"
        return "\(localPart) · \(clientPart) · \(keyPart)"
    }

    private var vmSummaryText: String {
        if !readinessModel.snapshot.vmStorageMounted {
            return "Configured VM drive is currently unmounted: \(readinessModel.snapshot.vmStoragePath)"
        }
        let virt = readinessModel.snapshot.virtualizationSupported ? "Apple Silicon Virtualization supported" : "Virtualization unsupported"
        let install = readinessModel.snapshot.vmInstalled ? "Agent VM installed" : "VM not provisioned yet"
        return "\(virt) · \(install)"
    }

    @ViewBuilder
    private func readinessCard<Actions: View>(
        icon: String,
        title: String,
        subtitle: String,
        statusText: String,
        statusColor: Color,
        @ViewBuilder actions: () -> Actions
    ) -> some View {
        HStack(spacing: 12) {
            TintedIconBadge(systemName: icon, color: statusColor, size: 30)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                    Text(statusText)
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundStyle(statusColor)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(statusColor.opacity(0.16), in: Capsule())
                        .overlay(Capsule().strokeBorder(statusColor.opacity(0.45), lineWidth: 1))
                }
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 8)

            HStack(spacing: 6) {
                actions()
            }
        }
        .padding(12)
        .background(ObsidianPalette.subtleFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .background(.ultraThinMaterial.opacity(0.45), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(statusColor.opacity(0.28), lineWidth: 1)
        )
    }
}
