import AppKit
import ShermanStCore
import SwiftUI

@MainActor
private final class MinimalSetupGuideViewModel: ObservableObject {
    @Published var gatekeeperExpanded: Bool = false
    @Published var copiedQuarantineCommand: Bool = false
    @Published var copiedTestPrompt: Bool = false
    @Published var selectedMode: ExecutionTargetMode = .hostMac
    private var feedbackTask: Task<Void, Never>?

    var installedAppBundlePath: String {
        let path = Bundle.main.bundlePath
        if path.hasSuffix(".app"),
           !path.contains("/.build/"),
           !path.contains("/DerivedData/") {
            return path
        }
        return "/Applications/Sherman St.app"
    }

    var quarantineClearCommand: String {
        "xattr -dr com.apple.quarantine \"\(installedAppBundlePath)\""
    }

    func copyQuarantineCommand() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(quarantineClearCommand, forType: .string)
        copiedQuarantineCommand = true
        scheduleClear()
    }

    func copyPrompt(_ prompt: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(prompt, forType: .string)
        copiedTestPrompt = true
        scheduleClear()
    }

    private func scheduleClear() {
        feedbackTask?.cancel()
        feedbackTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            self?.copiedQuarantineCommand = false
            self?.copiedTestPrompt = false
        }
    }
}

/// NŪS-inspired minimal 4-step setup guide paired with live
/// auto-detection badges, Gatekeeper micro-tip, AI quick-connect, and full skip support.
struct MinimalSetupGuideView: View {
    @ObservedObject var readinessModel: StartupReadinessModel
    @ObservedObject var themeStore: ShermanStThemeStore
    @ObservedObject var connectionManager: ControlPlaneConnectionManager
    @ObservedObject var aiConnector: AIClientAutoConnectorService
    let policyStore: SupervisedGUIPolicyStore
    @ObservedObject var telemetryModel: ExecutionTelemetryModel
    let onSwitchMode: (ExecutionTargetMode) -> Void
    let onOpenSettingsSection: (SettingsSection) -> Void
    let onOpenDocumentationHub: () -> Void

    @StateObject private var model = MinimalSetupGuideViewModel()

    private var hasConnectedAI: Bool {
        if aiConnector.records.contains(where: { $0.configState == .connected }) { return true }
        if connectionManager.isHTTPMCPListening { return true }
        if case .connected = connectionManager.tunnelState { return true }
        return false
    }

    private var connectedClientName: String {
        if let firstConnected = aiConnector.records.first(where: { $0.configState == .connected }) {
            return firstConnected.client.displayName
        }
        if case .connected = connectionManager.tunnelState {
            return "ChatGPT Web"
        }
        if connectionManager.isHTTPMCPListening {
            return "Local HTTP MCP client"
        }
        return "your connected AI client"
    }

    private var hasVerifiedExecution: Bool {
        !telemetryModel.steps.isEmpty
    }

    var body: some View {
        ZStack {
            ObsidianTechnicalGridBackground(themeStore: themeStore)

            VStack(alignment: .leading, spacing: 14) {
                headerBar

                if readinessModel.preferredOnboardingTab == .preflightChecklist {
                    StartupReadinessView(
                        readinessModel: readinessModel,
                        themeStore: themeStore,
                        connectionManager: connectionManager,
                        onOpenSettingsSection: onOpenSettingsSection,
                        embeddedInOnboardingContainer: true
                    )
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            step1PermissionsCard
                            step2ConnectAICard
                            step3ExecutionModeCard
                            step4VerificationCard
                        }
                        .padding(.vertical, 2)
                    }

                    Divider().overlay(ObsidianPalette.cyan.opacity(0.20))
                    footerBar
                }
            }
            .padding(22)
        }
        .frame(minWidth: 680, idealWidth: 740, maxWidth: .infinity, minHeight: 540, maxHeight: .infinity)
        .preferredColorScheme(ShermanStThemeStore.shared.preferredColorScheme)
        .tint(themeStore.accentColor)
        .onAppear {
            model.selectedMode = policyStore.executionTargetMode
            aiConnector.scanStatuses()
            readinessModel.startAutoRefresh(
                localMCPRunningProvider: { connectionManager.isLocalMCPListening },
                tunnelIDProvider: { connectionManager.tunnelID }
            )
        }
        .onDisappear {
            readinessModel.stopAutoRefresh()
        }
    }

    // MARK: - Top Header & Mode Switcher (4-Step Guide vs Detailed Preflight)

    private var headerBar: some View {
        HStack(spacing: 12) {
            TintedIconBadge(
                systemName: readinessModel.snapshot.requiredPermissionsReady ? "checkmark.shield.fill" : "sparkles",
                color: readinessModel.snapshot.requiredPermissionsReady ? ObsidianPalette.emerald : ObsidianPalette.cyan,
                size: 38
            )

            VStack(alignment: .leading, spacing: 2) {
                Text("// QUICK SETUP GUIDE")
                    .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(ObsidianPalette.cyan)
                Text("Get Running in 4 Steps")
                    .font(.title3.weight(.bold))
            }

            Spacer()

            HStack(spacing: 4) {
                ForEach(StartupOnboardingTab.allCases, id: \.self) { tab in
                    let active = (readinessModel.preferredOnboardingTab == tab)
                    ObsidianActionButton(
                        title: tab.title,
                        symbol: tab == .setupGuide ? "list.number" : "checklist",
                        tint: ObsidianPalette.cyan,
                        filled: active,
                        compact: true
                    ) {
                        readinessModel.preferredOnboardingTab = tab
                    }
                }
            }
        }
    }

    // MARK: - Step 1: macOS Permissions + Collapsible Gatekeeper Tip

    private var step1PermissionsCard: some View {
        let ready = readinessModel.snapshot.requiredPermissionsReady
        return stepCard(
            number: "1",
            title: "macOS Permissions",
            completed: ready,
            statusBadge: ready ? "READY" : "ACTION NEEDED",
            tint: ready ? ObsidianPalette.emerald : ObsidianPalette.amber
        ) {
            HStack(spacing: 8) {
                permissionPill(
                    name: "Accessibility",
                    granted: readinessModel.snapshot.accessibilityGranted,
                    actionTitle: "Open Settings"
                ) {
                    DarwinScreenAndGUIDriver.openAccessibilitySettings()
                }

                permissionPill(
                    name: "Screen Recording",
                    granted: readinessModel.snapshot.screenRecordingGranted,
                    actionTitle: "Open Settings"
                ) {
                    DarwinScreenAndGUIDriver.openScreenRecordingSettings()
                }
            }

            Text("Accessibility enables Anti-Self-Approval & GUI control. Screen Recording enables captures & Virtual Display (Quit & Reopen after toggling ON).")
                .font(.caption2)
                .foregroundStyle(.secondary)

            Button {
                model.gatekeeperExpanded.toggle()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: model.gatekeeperExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .bold))
                    Text("Blocked by macOS Gatekeeper on first open?")
                        .font(.caption2.weight(.semibold))
                }
                .foregroundStyle(ObsidianPalette.cyan)
            }
            .buttonStyle(.plain)

            if model.gatekeeperExpanded {
                VStack(alignment: .leading, spacing: 6) {
                    Text("1. Click Done (never Trash) on the Gatekeeper dialog.\n2. Open System Settings → Privacy & Security → Security → click Open Anyway.\n3. Or clear the download quarantine attribute in Terminal:")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    HStack(spacing: 8) {
                        Text(model.quarantineClearCommand)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(ObsidianPalette.emerald)
                            .textSelection(.enabled)
                        Spacer()
                        ObsidianActionButton(
                            title: model.copiedQuarantineCommand ? "Copied!" : "Copy",
                            symbol: model.copiedQuarantineCommand ? "checkmark" : "doc.on.doc",
                            tint: model.copiedQuarantineCommand ? ObsidianPalette.emerald : ObsidianPalette.cyan,
                            compact: true
                        ) {
                            model.copyQuarantineCommand()
                        }
                    }
                    .padding(7)
                    .background(Color.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .padding(8)
                .background(ObsidianPalette.subtleFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
        }
    }

    private func permissionPill(
        name: String,
        granted: Bool,
        actionTitle: String,
        action: @escaping () -> Void
    ) -> some View {
        let color = granted ? ObsidianPalette.emerald : ObsidianPalette.amber
        return HStack(spacing: 8) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(name)
                .font(.caption.weight(.semibold))
            Text(granted ? "GRANTED" : "MISSING")
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .foregroundStyle(color)
            Spacer(minLength: 4)
            if !granted {
                ObsidianActionButton(title: actionTitle, tint: ObsidianPalette.amber, filled: true, compact: true, action: action)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity)
        .background(ObsidianPalette.subtleFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(color.opacity(0.30), lineWidth: 1))
    }

    // MARK: - Step 2: Connect an AI Model

    private var step2ConnectAICard: some View {
        let quickClients = aiConnector.records.filter { rec in
            rec.configState == .connected || rec.isInstalledOnHost
        }
        let displayRecords = quickClients.isEmpty ? Array(aiConnector.records.prefix(3)) : Array(quickClients.prefix(4))

        return stepCard(
            number: "2",
            title: "Connect an AI Model",
            completed: hasConnectedAI,
            statusBadge: hasConnectedAI ? "CONNECTED" : "OPTIONAL",
            tint: hasConnectedAI ? ObsidianPalette.emerald : ObsidianPalette.cyan
        ) {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(displayRecords) { rec in
                    HStack(spacing: 8) {
                        Image(systemName: rec.client.sfSymbol)
                            .font(.caption)
                            .foregroundStyle(rec.configState == .connected ? ObsidianPalette.emerald : ObsidianPalette.cyan)
                        Text(rec.client.displayName)
                            .font(.caption.weight(.semibold))
                        if rec.isInstalledOnHost && rec.configState != .connected {
                            Text("Detected")
                                .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                                .foregroundStyle(ObsidianPalette.amber)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(ObsidianPalette.amber.opacity(0.14), in: Capsule())
                        }
                        Spacer()
                        if rec.configState == .connected {
                            Text("CONNECTED")
                                .font(.system(size: 9, weight: .bold, design: .monospaced))
                                .foregroundStyle(ObsidianPalette.emerald)
                        } else {
                            ObsidianActionButton(
                                title: rec.configState == .staleBinaryPath ? "Update Path" : "Connect",
                                symbol: "bolt.fill",
                                tint: ObsidianPalette.cyan,
                                compact: true
                            ) {
                                _ = aiConnector.connect(client: rec.client)
                            }
                        }
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(ObsidianPalette.subtleFill, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                }

                HStack(spacing: 8) {
                    ObsidianActionButton(title: "Open Full Connections Hub…", symbol: "slider.horizontal.3", tint: ObsidianPalette.cyan, compact: true) {
                        readinessModel.dismissChecklist()
                        onOpenSettingsSection(.connection)
                    }
                    if !connectionManager.isLocalMCPListening {
                        ObsidianActionButton(title: "Start Local MCP", symbol: "play.fill", tint: ObsidianPalette.emerald, compact: true) {
                            connectionManager.startLocalMCP()
                        }
                    }
                }
            }
        }
    }

    // MARK: - Step 3: Choose Execution Mode

    private var step3ExecutionModeCard: some View {
        let mode = model.selectedMode
        return stepCard(
            number: "3",
            title: "Choose Execution Mode",
            completed: true,
            statusBadge: mode.displayName.uppercased(),
            tint: mode.modeAccentColor
        ) {
            HStack(spacing: 8) {
                ForEach(ExecutionTargetMode.allCases) { option in
                    let selected = (option == mode)
                    Button {
                        model.selectedMode = option
                        onSwitchMode(option)
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 5) {
                                Circle()
                                    .fill(selected ? option.modeAccentColor : Color.secondary.opacity(0.4))
                                    .frame(width: 6, height: 6)
                                Text(option.displayName)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.primary)
                            }
                            Text(modeHint(option))
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            (selected ? option.modeAccentColor : Color.white).opacity(selected ? 0.14 : 0.03),
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(selected ? option.modeAccentColor.opacity(0.55) : ObsidianPalette.hairline, lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func modeHint(_ mode: ExecutionTargetMode) -> String {
        switch mode {
        case .hostMac: return "Direct supervision on your main desktop."
        case .virtualDisplay: return "Private 1920×1080 display with <6ms cursor snap-back."
        case .agentVM: return "Isolated macOS or ARM64 Linux sandbox."
        case .remoteSSH: return "Hardened OpenSSH target (Raspberry Pi / Linux server)."
        }
    }

    // MARK: - Step 4: First Verification Test

    private var step4VerificationCard: some View {
        let testPrompt = "Using the sherman-st MCP tools, list the files in my active workspace project with file.list, write a short greeting to shared/hello.md with file.write, and report what you wrote."
        return stepCard(
            number: "4",
            title: "First Verification Test",
            completed: hasVerifiedExecution,
            statusBadge: hasVerifiedExecution ? "VERIFIED" : "TRY IT",
            tint: hasVerifiedExecution ? ObsidianPalette.emerald : ObsidianPalette.teal
        ) {
            Text("Paste this starter prompt into \(connectedClientName) to see live Execution Matrix + Approvals in action:")
                .font(.caption2)
                .foregroundStyle(.secondary)

            HStack(spacing: 8) {
                Text(testPrompt)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.primary.opacity(0.92))
                    .textSelection(.enabled)
                Spacer(minLength: 6)
                ObsidianActionButton(
                    title: model.copiedTestPrompt ? "Copied!" : "Copy Prompt",
                    symbol: model.copiedTestPrompt ? "checkmark" : "doc.on.doc",
                    tint: model.copiedTestPrompt ? ObsidianPalette.emerald : ObsidianPalette.teal,
                    compact: true
                ) {
                    model.copyPrompt(testPrompt)
                }
            }
            .padding(9)
            .background(Color.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(ObsidianPalette.teal.opacity(0.25), lineWidth: 1))
        }
    }

    // MARK: - Footer

    private var footerBar: some View {
        HStack(spacing: 10) {
            Toggle("Don't show on startup", isOn: $readinessModel.hideSetupGuideOnStartup)
                .font(.caption)
                .foregroundStyle(.secondary)
                .toggleStyle(.obsidian(tint: ObsidianPalette.emerald))

            Spacer()

            ObsidianActionButton(
                title: "Documentation Hub",
                symbol: "book.pages",
                tint: ObsidianPalette.cyan,
                compact: true
            ) {
                readinessModel.dismissChecklist()
                onOpenDocumentationHub()
            }

            ObsidianActionButton(
                title: readinessModel.snapshot.requiredPermissionsReady ? "Enter Sherman OS" : "I know my way around — Skip",
                symbol: readinessModel.snapshot.requiredPermissionsReady ? "checkmark" : "forward.fill",
                tint: readinessModel.snapshot.requiredPermissionsReady ? ObsidianPalette.emerald : ObsidianPalette.cyan,
                filled: true
            ) {
                readinessModel.dismissChecklist()
            }
        }
    }

    // MARK: - Shared Card Container

    private func stepCard<Content: View>(
        number: String,
        title: String,
        completed: Bool,
        statusBadge: String,
        tint: Color,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(number)
                    .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(completed ? ObsidianPalette.emerald : tint)
                    .frame(width: 20, height: 20)
                    .background((completed ? ObsidianPalette.emerald : tint).opacity(0.18), in: Circle())
                    .overlay(Circle().strokeBorder((completed ? ObsidianPalette.emerald : tint).opacity(0.5), lineWidth: 1))

                Text(title)
                    .font(.subheadline.weight(.semibold))

                Spacer()

                HStack(spacing: 4) {
                    if completed {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 10))
                    }
                    Text(statusBadge)
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                }
                .foregroundStyle(tint)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(tint.opacity(0.14), in: Capsule())
                .overlay(Capsule().strokeBorder(tint.opacity(0.40), lineWidth: 1))
            }

            content()
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ObsidianPalette.subtleFill, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(tint.opacity(0.28), lineWidth: 1)
        )
    }
}
