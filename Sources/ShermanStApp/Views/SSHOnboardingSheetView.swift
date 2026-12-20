import SwiftUI
import ShermanStCore

@MainActor
final class SSHOnboardingViewModel: ObservableObject {
    enum WizardStep: Int, CaseIterable {
        case targetAndHostKey = 1
        case authentication = 2
        case pinnedRootAndBootstrap = 3

        var title: String {
            switch self {
            case .targetAndHostKey: return "1. Target & Host Key"
            case .authentication: return "2. Dedicated Auth"
            case .pinnedRootAndBootstrap: return "3. Pin & Bootstrap"
            }
        }
    }

    @Published var step: WizardStep = .targetAndHostKey
    @Published var targetID: String = UUID().uuidString.lowercased()
    @Published var alias: String = ""
    @Published var endpointInput: String = ""
    @Published var authMethod: SSHAuthMethod = .dedicatedKey
    @Published var passwordInput: String = ""
    @Published var pinnedRemoteRoot: String = "~/shermanst-workspace"

    @Published var scannedHostKey: SSHHostKeyAndCredentialManager.ScannedHostKey?
    @Published var hostKeyPinned: Bool = false
    @Published var dedicatedPublicKey: String = ""
    @Published var authVerified: Bool = false
    @Published var bootstrapLog: [String] = []
    @Published var isBusy: Bool = false
    @Published var errorMessage: String?
    @Published var copiedKeyPulse: Bool = false

    func reset(from existingProfile: SSHTargetProfile? = nil) {
        step = .targetAndHostKey
        targetID = existingProfile?.id ?? UUID().uuidString.lowercased()
        alias = existingProfile?.alias ?? ""
        endpointInput = existingProfile.map { $0.port == 22 ? $0.userAtHost : "\($0.userAtHost):\($0.port)" } ?? ""
        authMethod = existingProfile?.authMethod ?? .dedicatedKey
        passwordInput = ""
        pinnedRemoteRoot = existingProfile?.pinnedRemoteRoot ?? "~/shermanst-workspace"
        scannedHostKey = nil
        hostKeyPinned = existingProfile?.hostKeySHA256 != nil
        dedicatedPublicKey = ""
        authVerified = false
        bootstrapLog = []
        errorMessage = nil
    }

    func applyDiscoveredTarget(_ target: DiscoveredSSHHost) {
        alias = target.alias
        let userPrefix = target.user.map { "\($0)@" } ?? ""
        let portSuffix = target.port == 22 ? "" : ":\(target.port)"
        endpointInput = "\(userPrefix)\(target.host)\(portSuffix)"
        scannedHostKey = nil
        hostKeyPinned = false
        errorMessage = nil
    }

    func currentEndpoint() -> (user: String, host: String, port: Int)? {
        SSHTargetProfile.parseEndpoint(endpointInput)
    }

    func scanHostKey() async {
        guard let parsed = currentEndpoint() else {
            errorMessage = "Enter target as user@host or user@host:port."
            return
        }
        isBusy = true
        errorMessage = nil
        defer { isBusy = false }
        do {
            let scanned = try await SSHHostKeyAndCredentialManager.scanHostKey(host: parsed.host, port: parsed.port)
            scannedHostKey = scanned
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func pinHostKeyAndAdvance() async {
        guard let parsed = currentEndpoint() else {
            errorMessage = "Enter a valid user@host target first."
            return
        }
        if scannedHostKey == nil {
            await scanHostKey()
        }
        guard let scanned = scannedHostKey else { return }
        do {
            try SSHHostKeyAndCredentialManager.pinKnownHost(
                entryLine: scanned.hostEntryLine,
                host: parsed.host,
                port: parsed.port
            )
            hostKeyPinned = true
            errorMessage = nil
            if authMethod == .dedicatedKey {
                await prepareDedicatedKey()
            }
            step = .authentication
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func prepareDedicatedKey() async {
        do {
            let keyPair = try await SSHHostKeyAndCredentialManager.ensureDedicatedED25519Key(targetID: targetID)
            dedicatedPublicKey = keyPair.publicKeyContent
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func installDedicatedKeyWithPassword() async {
        guard let parsed = currentEndpoint() else {
            errorMessage = "Missing user@host endpoint."
            return
        }
        guard !passwordInput.isEmpty else {
            errorMessage = "Enter the remote password once to install the dedicated public key."
            return
        }
        isBusy = true
        errorMessage = nil
        let secret = passwordInput
        passwordInput = "" // Wipe password from UI state immediately.
        defer { isBusy = false }
        do {
            let keyPair = try await SSHHostKeyAndCredentialManager.ensureDedicatedED25519Key(targetID: targetID)
            let tempProfile = SSHTargetProfile(
                id: targetID,
                alias: alias.isEmpty ? parsed.host : alias,
                user: parsed.user,
                host: parsed.host,
                port: parsed.port,
                authMethod: .dedicatedKey
            )
            try await SSHHostKeyAndCredentialManager.installPublicKeyViaOneTimePassword(
                profile: tempProfile,
                publicKeyContent: keyPair.publicKeyContent,
                oneTimePassword: secret
            )
            authMethod = .dedicatedKey
            authVerified = true
            step = .pinnedRootAndBootstrap
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func testKeylessOrTailscaleSSH() async {
        guard let parsed = currentEndpoint() else {
            errorMessage = "Missing user@host endpoint."
            return
        }
        isBusy = true
        errorMessage = nil
        defer { isBusy = false }
        do {
            let keyURL = SSHHostKeyAndCredentialManager.privateKeyURL(for: targetID)
            let hasDedicated = FileManager.default.fileExists(atPath: keyURL.path)
            let useIdentity = (authMethod == .dedicatedKey && hasDedicated) ? keyURL.path : nil
            let tempProfile = SSHTargetProfile(
                id: targetID,
                alias: alias.isEmpty ? parsed.host : alias,
                user: parsed.user,
                host: parsed.host,
                port: parsed.port,
                authMethod: authMethod
            )
            let args = SSHGuestTransport.hardenedSSHArguments(
                profile: tempProfile,
                knownHostsPath: SSHHostKeyAndCredentialManager.knownHostsURL.path,
                privateKeyPath: useIdentity,
                remoteCommand: "uname -sm && echo SHERMANST_SSH_OK"
            )
            let probe = try await SSHGuestTransport.runOneShotSSH(
                arguments: args,
                stdinData: nil
            )
            guard probe.exitCode == 0, probe.stdout.contains("SHERMANST_SSH_OK") else {
                let classified = SSHGuestTransport.classifySSHFailure(stderr: probe.stderr, exitCode: probe.exitCode)
                errorMessage = "\(classified.code.rawValue): \(classified.message)"
                return
            }
            authVerified = true
            step = .pinnedRootAndBootstrap
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func bootstrapAndConnect(
        connectionManager: SSHGuestConnectionManager,
        policyStore: SupervisedGUIPolicyStore,
        onCompleted: @escaping () -> Void
    ) async {
        guard let parsed = currentEndpoint() else {
            errorMessage = "Invalid user@host endpoint."
            return
        }
        let cleanedRoot = pinnedRemoteRoot.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanedRoot.isEmpty else {
            errorMessage = "Remote pinned root path is required."
            return
        }

        isBusy = true
        errorMessage = nil
        bootstrapLog = [
            "Creating profile '\(alias.isEmpty ? parsed.host : alias)'...",
            "Deploying shermanst-guest-agent.py (SHA-256 \(LinuxGuestAgentScript.agentSHA256.prefix(12))…)..."
        ]
        let profile = SSHTargetProfile(
            id: targetID,
            alias: alias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? parsed.host : alias.trimmingCharacters(in: .whitespacesAndNewlines),
            user: parsed.user,
            host: parsed.host,
            port: parsed.port,
            authMethod: authMethod,
            pinnedRemoteRoot: cleanedRoot,
            hostKeySHA256: scannedHostKey?.sha256Fingerprint
        )
        connectionManager.saveProfile(profile, select: true)
        await connectionManager.connect(profile: profile)
        isBusy = false

        switch connectionManager.connectionState {
        case .connected:
            bootstrapLog.append("Connected & verified \(connectionManager.capabilities.summaryBadge).")
            policyStore.executionTargetMode = .remoteSSH
            onCompleted()
        case let .error(code, message):
            bootstrapLog.append("Failed (\(code.rawValue)): \(message)")
            errorMessage = "\(code.rawValue): \(message)"
        default:
            errorMessage = "Remote SSH connection did not reach connected state."
        }
    }
}

struct SSHOnboardingSheetView: View {
    @ObservedObject var connectionManager: SSHGuestConnectionManager
    @ObservedObject var discoveryService: SSHNetworkDiscoveryService
    let policyStore: SupervisedGUIPolicyStore
    @ObservedObject var themeStore: ShermanStThemeStore
    @StateObject private var model = SSHOnboardingViewModel()
    let editingProfile: SSHTargetProfile?
    let onDismiss: () -> Void

    var body: some View {
        ZStack {
            ObsidianPalette.canvas.ignoresSafeArea()
            if themeStore.showsTechnicalDotGrid {
                ObsidianTechnicalGridBackground(themeStore: themeStore)
            }

            VStack(alignment: .leading, spacing: 14) {
                headerBar
                stepProgressBar

                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        switch model.step {
                        case .targetAndHostKey:
                            step1DiscoveryAndHostKey
                        case .authentication:
                            step2Authentication
                        case .pinnedRootAndBootstrap:
                            step3PinnedRootAndBootstrap
                        }
                    }
                }

                if let err = model.errorMessage {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(ObsidianPalette.crimson)
                        Text(err)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(ObsidianPalette.crimson)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(ObsidianPalette.crimson.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(ObsidianPalette.crimson.opacity(0.45), lineWidth: 1))
                }

                footerControls
            }
            .padding(20)
        }
        .frame(width: 660, height: 610)
        .preferredColorScheme(.dark)
        .onAppear {
            model.reset(from: editingProfile)
            Task { await discoveryService.refreshAllSources() }
        }
        .onDisappear {
            discoveryService.stopBonjourBrowse()
        }
    }

    private var headerBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "network.badge.shield.half.filled")
                .font(.title3.weight(.semibold))
                .foregroundStyle(ObsidianPalette.emerald)
            VStack(alignment: .leading, spacing: 2) {
                Text("// REMOTE SSH TARGET ONBOARDING")
                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                    .foregroundStyle(ObsidianPalette.emerald)
                Text("Zero-trust hardened OpenSSH · App-private known_hosts · Pinned remote root")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                onDismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.bold))
            }
            .buttonStyle(.obsidian(compact: true))
        }
    }

    private var stepProgressBar: some View {
        HStack(spacing: 8) {
            ForEach(SSHOnboardingViewModel.WizardStep.allCases, id: \.rawValue) { wizardStep in
                let isCurrent = model.step == wizardStep
                let isDone = model.step.rawValue > wizardStep.rawValue
                Button {
                    model.step = wizardStep
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: isDone ? "checkmark.circle.fill" : "circle.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(isDone ? ObsidianPalette.emerald : (isCurrent ? ObsidianPalette.cyan : .secondary))
                        Text(wizardStep.title)
                            .font(.system(size: 11, weight: isCurrent ? .bold : .medium, design: .monospaced))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity)
                    .background(
                        RoundedRectangle(cornerRadius: 8)
                            .fill(isCurrent ? ObsidianPalette.cyan.opacity(0.14) : Color.white.opacity(0.05))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(isCurrent ? ObsidianPalette.cyan.opacity(0.65) : Color.white.opacity(0.14), lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var step1DiscoveryAndHostKey: some View {
        VStack(alignment: .leading, spacing: 12) {
            ObsidianGroupCard(title: "Discovered Devices & SSH Hosts", tint: ObsidianPalette.cyan) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(discoveryService.isScanning ? "Scanning Bonjour (_ssh._tcp), Tailscale & ~/.ssh/config…" : "Ready")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button {
                            Task { await discoveryService.refreshAllSources() }
                        } label: {
                            Label("Rescan", systemImage: "arrow.clockwise")
                                .font(.caption2.weight(.semibold))
                        }
                        .buttonStyle(.obsidian(compact: true))
                    }

                    if discoveryService.discoveredHosts.isEmpty {
                        Text("No LAN or Tailscale targets detected automatically — enter user@host[:port] below.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 6)
                    } else {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(discoveryService.discoveredHosts) { item in
                                    Button {
                                        model.applyDiscoveredTarget(item)
                                    } label: {
                                        VStack(alignment: .leading, spacing: 3) {
                                            HStack(spacing: 5) {
                                                Image(systemName: "network")
                                                    .font(.caption2)
                                                    .foregroundStyle(ObsidianPalette.emerald)
                                                Text(item.alias)
                                                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                                    .lineLimit(1)
                                            }
                                            Text("\(item.user.map { "\($0)@" } ?? "")\(item.host)\(item.port == 22 ? "" : ":\(item.port)")")
                                                .font(.system(size: 10, design: .monospaced))
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                            Text(item.source.badgeLabel)
                                                .font(.system(size: 9, weight: .bold, design: .monospaced))
                                                .foregroundStyle(ObsidianPalette.cyan)
                                        }
                                        .padding(8)
                                        .background(Color.black.opacity(0.32), in: RoundedRectangle(cornerRadius: 8))
                                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.white.opacity(0.14), lineWidth: 1))
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                }
            }

            ObsidianGroupCard(title: "Target Endpoint & TOFU Host Key", tint: ObsidianPalette.emerald) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Display Alias")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                            TextField("e.g. Raspberry Pi 5", text: $model.alias)
                                .textFieldStyle(.plain)
                                .font(.system(size: 12, design: .monospaced))
                                .padding(8)
                                .background(ObsidianPalette.terminalBg, in: RoundedRectangle(cornerRadius: 7))
                                .overlay(RoundedRectangle(cornerRadius: 7).stroke(Color.white.opacity(0.14), lineWidth: 1))
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            Text("SSH Endpoint (user@host[:port])")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                            TextField("pi@192.168.1.42", text: $model.endpointInput)
                                .textFieldStyle(.plain)
                                .font(.system(size: 12, design: .monospaced))
                                .padding(8)
                                .background(ObsidianPalette.terminalBg, in: RoundedRectangle(cornerRadius: 7))
                                .overlay(RoundedRectangle(cornerRadius: 7).stroke(Color.white.opacity(0.14), lineWidth: 1))
                        }
                    }

                    HStack {
                        Button {
                            Task { await model.scanHostKey() }
                        } label: {
                            Label(model.isBusy ? "Scanning…" : "Inspect Host Fingerprint", systemImage: "key.viewfinder")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, compact: true))
                        .disabled(model.isBusy)

                        if model.hostKeyPinned {
                            Label("Pinned in App-Private known_hosts", systemImage: "checkmark.seal.fill")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(ObsidianPalette.emerald)
                        }
                    }

                    if let key = model.scannedHostKey {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("\(key.keyType.uppercased()) · Trust On First Use Verification")
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                .foregroundStyle(ObsidianPalette.amber)
                            Text(key.sha256Fingerprint)
                                .font(.system(size: 11, design: .monospaced))
                                .textSelection(.enabled)
                        }
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
                    }
                }
            }
        }
    }

    private var step2Authentication: some View {
        ObsidianGroupCard(title: "Dedicated Non-Interactive Authentication", tint: ObsidianPalette.cyan) {
            VStack(alignment: .leading, spacing: 12) {
                ObsidianRadioGroup(
                    options: SSHAuthMethod.allCases,
                    selection: $model.authMethod,
                    label: { $0.displayName },
                    tint: ObsidianPalette.cyan
                )

                if model.authMethod == .dedicatedKey {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Sherman St uses a dedicated ED25519 identity stored inside App Support (`0600`) with `IdentitiesOnly=yes` and `BatchMode=yes`. Choose either 1-time password enrollment or paste the public key into `~/.ssh/authorized_keys`.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)

                        HStack(spacing: 8) {
                            SecureField("Remote password (one-time SSH_ASKPASS install only; never saved)", text: $model.passwordInput)
                                .textFieldStyle(.plain)
                                .font(.system(size: 12, design: .monospaced))
                                .padding(8)
                                .background(ObsidianPalette.terminalBg, in: RoundedRectangle(cornerRadius: 7))
                                .overlay(RoundedRectangle(cornerRadius: 7).stroke(Color.white.opacity(0.14), lineWidth: 1))

                            Button {
                                Task { await model.installDedicatedKeyWithPassword() }
                            } label: {
                                Label(model.isBusy ? "Installing…" : "Install Key Once", systemImage: "key.fill")
                                    .font(.caption.weight(.semibold))
                            }
                            .buttonStyle(.obsidian(tint: ObsidianPalette.emerald, prominent: true, compact: true))
                            .disabled(model.isBusy || model.passwordInput.isEmpty)
                        }

                        if !model.dedicatedPublicKey.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Text("Dedicated Public Key (`~/.ssh/authorized_keys`)")
                                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    Button {
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString(model.dedicatedPublicKey, forType: .string)
                                        model.copiedKeyPulse = true
                                    } label: {
                                        Label(model.copiedKeyPulse ? "Copied" : "Copy Public Key", systemImage: "doc.on.doc")
                                            .font(.caption2.weight(.semibold))
                                    }
                                    .buttonStyle(.obsidian(compact: true))
                                }
                                Text(model.dedicatedPublicKey)
                                    .font(.system(size: 10, design: .monospaced))
                                    .textSelection(.enabled)
                                    .lineLimit(3)
                            }
                            .padding(8)
                            .background(Color.black.opacity(0.32), in: RoundedRectangle(cornerRadius: 8))
                        }
                    }
                } else {
                    Text(model.authMethod == .tailscaleSSH
                         ? "Uses Tailscale SSH authentication without storing private keys on your Mac."
                         : "Uses your OpenSSH existing key configuration under hardened BatchMode=yes.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                HStack {
                    Button {
                        Task { await model.testKeylessOrTailscaleSSH() }
                    } label: {
                        Label(model.isBusy ? "Testing…" : "Test Non-Interactive SSH", systemImage: "bolt.shield.fill")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, compact: true))
                    .disabled(model.isBusy)

                    if model.authVerified {
                        Label("SSH Verified", systemImage: "checkmark.circle.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(ObsidianPalette.emerald)
                    }
                }
            }
        }
    }

    private var step3PinnedRootAndBootstrap: some View {
        ObsidianGroupCard(title: "Remote Pinned Workspace & Agent Bootstrap", tint: ObsidianPalette.emerald) {
            VStack(alignment: .leading, spacing: 10) {
                Text("All Remote SSH `file.*` operations stay strictly inside this remote folder via `O_NOFOLLOW` descriptor pinning (`file.permanent_delete` remains disabled).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                VStack(alignment: .leading, spacing: 4) {
                    Text("Pinned Remote Root Directory")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                    TextField("~/shermanst-workspace", text: $model.pinnedRemoteRoot)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12, design: .monospaced))
                        .padding(8)
                        .background(ObsidianPalette.terminalBg, in: RoundedRectangle(cornerRadius: 7))
                        .overlay(RoundedRectangle(cornerRadius: 7).stroke(Color.white.opacity(0.14), lineWidth: 1))
                }

                if !model.bootstrapLog.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(model.bootstrapLog, id: \.self) { line in
                            Text("• \(line)")
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
                }
            }
        }
    }

    private var footerControls: some View {
        HStack {
            if model.step != .targetAndHostKey {
                Button("Back") {
                    if let prev = SSHOnboardingViewModel.WizardStep(rawValue: model.step.rawValue - 1) {
                        model.step = prev
                    }
                }
                .buttonStyle(.obsidian(compact: true))
            }

            Spacer()

            switch model.step {
            case .targetAndHostKey:
                Button {
                    Task { await model.pinHostKeyAndAdvance() }
                } label: {
                    Label(model.isBusy ? "Scanning…" : "Pin Host Key & Continue", systemImage: "arrow.right")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.obsidian(tint: ObsidianPalette.emerald, prominent: true, compact: true))
                .disabled(model.isBusy || model.currentEndpoint() == nil)

            case .authentication:
                Button {
                    model.step = .pinnedRootAndBootstrap
                } label: {
                    Label("Continue", systemImage: "arrow.right")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, prominent: true, compact: true))
                .disabled(model.isBusy)

            case .pinnedRootAndBootstrap:
                Button {
                    Task {
                        await model.bootstrapAndConnect(
                            connectionManager: connectionManager,
                            policyStore: policyStore,
                            onCompleted: onDismiss
                        )
                    }
                } label: {
                    Label(model.isBusy ? "Connecting…" : "Bootstrap Agent & Connect", systemImage: "play.fill")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.obsidian(tint: ObsidianPalette.emerald, prominent: true, compact: true))
                .disabled(model.isBusy)
            }
        }
    }
}

/// Capability-adaptive Remote SSH Live Viewport Card:
/// - Disconnected / empty -> onboarding CTA & saved profiles
/// - Connected headless (`capabilities.screen == false`) -> live /proc + statvfs telemetry dashboard (zero fake frames)
/// - Connected X11 desktop (`capabilities.screen == true`) -> live captured stream + telemetry strip
struct RemoteSSHLiveViewportCard: View {
    @ObservedObject var sshConnectionManager: SSHGuestConnectionManager
    @ObservedObject var screenPreviewModel: LiveScreenPreviewModel
    @ObservedObject var telemetryModel: ExecutionTelemetryModel

    var body: some View {
        ZStack {
            ObsidianPalette.terminalBg

            if !sshConnectionManager.isConnected {
                disconnectedOrConnectingCard
            } else if !sshConnectionManager.capabilities.screen {
                headlessTelemetryDashboard
            } else {
                desktopStreamSurface
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var disconnectedOrConnectingCard: some View {
        VStack(spacing: 14) {
            TintedIconBadge(systemName: "network.badge.shield.half.filled", color: ObsidianPalette.emerald, size: 46)

            Text(sshConnectionManager.selectedProfile.map { "Remote SSH · \($0.alias)" } ?? "Remote SSH Execution")
                .font(.headline)

            Text(sshConnectionManager.connectionState.statusLabel)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(statusColor)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 460)

            HStack(spacing: 10) {
                if let selected = sshConnectionManager.selectedProfile {
                    Button {
                        Task { await sshConnectionManager.connect(profile: selected) }
                    } label: {
                        Label("Connect \(selected.alias)", systemImage: "bolt.fill")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.obsidian(tint: ObsidianPalette.emerald, prominent: true, compact: true))
                    .disabled(sshConnectionManager.connectionState == .connecting)
                }

                Button {
                    sshConnectionManager.openOnboarding(editing: nil)
                } label: {
                    Label(sshConnectionManager.profiles.isEmpty ? "Setup Remote SSH Target…" : "Add / Manage Target…", systemImage: "plus.circle")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, compact: true))
            }

            if sshConnectionManager.profiles.count > 1 {
                HStack(spacing: 6) {
                    ForEach(sshConnectionManager.profiles) { profile in
                        Button {
                            Task {
                                await sshConnectionManager.selectProfile(id: profile.id)
                                await sshConnectionManager.connect(profile: profile)
                            }
                        } label: {
                            Text(profile.alias)
                                .font(.system(size: 10, design: .monospaced))
                        }
                        .buttonStyle(.obsidian(
                            tint: profile.id == sshConnectionManager.selectedTargetID ? ObsidianPalette.emerald : .secondary,
                            prominent: profile.id == sshConnectionManager.selectedTargetID,
                            compact: true
                        ))
                    }
                }
            }
        }
        .padding(24)
    }

    private var headlessTelemetryDashboard: some View {
        let profile = sshConnectionManager.selectedProfile
        let stats = sshConnectionManager.telemetry
        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Circle()
                    .fill(ObsidianPalette.emerald)
                    .frame(width: 8, height: 8)
                Text("// HEADLESS REMOTE SSH TARGET · NO X11 DISPLAY")
                    .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(ObsidianPalette.emerald)
                Spacer()
                Text(sshConnectionManager.capabilities.summaryBadge)
                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(ObsidianPalette.emerald.opacity(0.16), in: Capsule())
            }

            if let profile {
                HStack(spacing: 16) {
                    statBlock(title: "ENDPOINT", value: "\(profile.userAtHost):\(profile.port)")
                    statBlock(title: "HOSTNAME", value: stats?.hostname ?? profile.host)
                    statBlock(title: "PINNED ROOT", value: profile.pinnedRemoteRoot)
                }
            }

            HStack(spacing: 12) {
                statBlock(title: "CPU LOAD (1M)", value: stats.map { String(format: "%.2f", $0.load1m) } ?? "--")
                statBlock(title: "MEMORY", value: stats?.memorySummary ?? "--")
                statBlock(title: "ROOT DISK FREE", value: stats?.diskFreeSummary ?? "--")
                statBlock(title: "SSH RTT", value: stats?.rttMs.map { String(format: "%.1f ms", $0) } ?? "--")
            }

            if let progress = sshConnectionManager.activeTransfer {
                let fraction = Double(progress.bytesTransferred) / Double(max(1, progress.totalBytes))
                HStack(spacing: 8) {
                    Image(systemName: progress.direction == "push" ? "arrow.up.doc.fill" : "arrow.down.doc.fill")
                        .foregroundStyle(ObsidianPalette.cyan)
                    Text("\(progress.direction.uppercased()): \(progress.fileName) (\(Int(fraction * 100))%)")
                        .font(.system(size: 10.5, design: .monospaced))
                }
                .padding(8)
                .background(ObsidianPalette.cyan.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
            }

            Spacer()

            HStack(spacing: 8) {
                Button {
                    Task { await sshConnectionManager.refreshTelemetryNow() }
                } label: {
                    Label("Refresh Telemetry", systemImage: "arrow.clockwise")
                        .font(.caption2.weight(.semibold))
                }
                .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, compact: true))

                Button {
                    sshConnectionManager.openOnboarding(editing: profile)
                } label: {
                    Label("Target Onboarding…", systemImage: "slider.horizontal.3")
                        .font(.caption2.weight(.semibold))
                }
                .buttonStyle(.obsidian(compact: true))

                Spacer()

                Button {
                    Task { await sshConnectionManager.disconnect() }
                } label: {
                    Label("Disconnect", systemImage: "xmark.circle")
                        .font(.caption2.weight(.semibold))
                }
                .buttonStyle(.obsidian(tint: ObsidianPalette.crimson, compact: true))
            }
        }
        .padding(18)
    }

    private var desktopStreamSurface: some View {
        VStack(spacing: 0) {
            if let img = screenPreviewModel.latestImage {
                GeometryReader { proxy in
                    ZStack {
                        Image(nsImage: img)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(width: proxy.size.width, height: proxy.size.height)

                        if screenPreviewModel.showClickReticle,
                           let reticle = telemetryModel.activeReticle,
                           reticle.logicalSize.width > 1,
                           reticle.logicalSize.height > 1 {
                            let nx = min(max(0, reticle.point.x / reticle.logicalSize.width), 1)
                            let ny = min(max(0, reticle.point.y / reticle.logicalSize.height), 1)
                            Circle()
                                .stroke(ObsidianPalette.emerald, lineWidth: 2)
                                .frame(width: 24, height: 24)
                                .position(x: proxy.size.width * nx, y: proxy.size.height * ny)
                        }
                    }
                }
            } else {
                VStack(spacing: 10) {
                    TintedIconBadge(systemName: "display", color: ObsidianPalette.emerald, size: 42)
                    Text("Remote X11 Desktop Connected")
                        .font(.headline)
                    Text("Call `screen.capture` or use remote GUI tools; live frames & reticles render here.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            HStack(spacing: 10) {
                Circle().fill(ObsidianPalette.emerald).frame(width: 6, height: 6)
                Text(sshConnectionManager.selectedProfile?.alias ?? "Remote SSH")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                if let stats = sshConnectionManager.telemetry {
                    Text(String(format: "Load %.2f", stats.load1m))
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                    if let rtt = stats.rttMs {
                        Text(String(format: "%.0fms", rtt))
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(ObsidianPalette.emerald)
                    }
                }
                Spacer()
                Button("Manage Targets…") {
                    sshConnectionManager.openOnboarding(editing: sshConnectionManager.selectedProfile)
                }
                .buttonStyle(.obsidian(compact: true))
                Button("Disconnect") {
                    Task { await sshConnectionManager.disconnect() }
                }
                .buttonStyle(.obsidian(tint: ObsidianPalette.crimson, compact: true))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color.black.opacity(0.45))
        }
    }

    private func statBlock(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                .lineLimit(1)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.white.opacity(0.10), lineWidth: 1))
    }

    private var statusColor: Color {
        switch sshConnectionManager.connectionState {
        case .connected: return ObsidianPalette.emerald
        case .connecting, .bootstrapping: return ObsidianPalette.amber
        case .error: return ObsidianPalette.crimson
        case .disconnected: return .secondary
        }
    }
}

