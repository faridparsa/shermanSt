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
    @Published var reattachEnabled: Bool = true
    @Published var ephemeralBootstrap: Bool = false

    @Published var scannedHostKey: SSHHostKeyAndCredentialManager.ScannedHostKey?
    @Published var hostKeyPinned: Bool = false
    @Published var dedicatedPublicKey: String = ""
    @Published var authVerified: Bool = false
    @Published var bootstrapLog: [String] = []
    @Published var isBusy: Bool = false
    @Published var errorMessage: String?
    @Published var copiedKeyPulse: Bool = false
    @Published var copiedCommandPulse: Bool = false
    @Published var copiedWindowsCommandPulse: Bool = false

    private var formattedTargetSpec: String {
        if let parsed = currentEndpoint() {
            let portFlag = parsed.port == 22 ? "" : "-p \(parsed.port) "
            return "\(portFlag)\(parsed.user)@\(parsed.host)"
        }
        let fallback = endpointInput.trimmingCharacters(in: .whitespacesAndNewlines)
        return fallback.isEmpty ? "user@host" : fallback
    }

    var suggestedKeyInstallCommand: String {
        let trimmedKey = dedicatedPublicKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else { return "" }
        return "echo '\(trimmedKey)' | ssh \(formattedTargetSpec) 'mkdir -p ~/.ssh && chmod 700 ~/.ssh && cat >> ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys'"
    }

    var suggestedWindowsKeyInstallCommand: String {
        let trimmedKey = dedicatedPublicKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else { return "" }
        let keyLiteral = SSHGuestTransport.powershellSingleQuote(trimmedKey)
        let ps = """
        $k = \(keyLiteral); $u = New-Object Text.UTF8Encoding($false); function A($p){ $d = Split-Path -Parent $p; if(!(Test-Path $d)){ New-Item -ItemType Directory -Force $d | Out-Null }; $e = if(Test-Path $p){ [IO.File]::ReadAllLines($p) } else { @() }; if($e -notcontains $k){ [IO.File]::WriteAllText($p, ((@($e | ?{$_}) + @($k)) -join "`n") + "`n", $u) } }; A "$env:USERPROFILE\\.ssh\\authorized_keys"; if(([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)){ $a = 'C:\\ProgramData\\ssh\\administrators_authorized_keys'; A $a; icacls.exe $a /inheritance:r /grant 'Administrators:F' /grant 'SYSTEM:F' | Out-Null }; Write-Output 'SHERMANST_WIN_KEY_OK'
        """
        let encoded = SSHGuestTransport.powershellEncodedCommand(ps)
        return "ssh \(formattedTargetSpec) \"\(encoded)\""
    }

    func reset(from existingProfile: SSHTargetProfile? = nil) {
        step = .targetAndHostKey
        targetID = existingProfile?.id ?? UUID().uuidString.lowercased()
        alias = existingProfile?.alias ?? ""
        endpointInput = existingProfile.map { $0.port == 22 ? $0.userAtHost : "\($0.userAtHost):\($0.port)" } ?? ""
        authMethod = existingProfile?.authMethod ?? .dedicatedKey
        passwordInput = ""
        pinnedRemoteRoot = existingProfile?.pinnedRemoteRoot ?? "~/shermanst-workspace"
        reattachEnabled = existingProfile?.reattachEnabled ?? true
        ephemeralBootstrap = existingProfile?.ephemeralBootstrap ?? false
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
            if probe.exitCode == 0 && probe.stdout.contains("SHERMANST_SSH_OK") {
                authVerified = true
                step = .pinnedRootAndBootstrap
                return
            }
            let classified = SSHGuestTransport.classifySSHFailure(stderr: probe.stderr, exitCode: probe.exitCode)
            if classified.code == .authFailed || classified.code == .hostKeyRejected || classified.code == .sshTimeout {
                errorMessage = "\(classified.code.rawValue): \(classified.message)"
                return
            }
            let winArgs = SSHGuestTransport.hardenedSSHArguments(
                profile: tempProfile,
                knownHostsPath: SSHHostKeyAndCredentialManager.knownHostsURL.path,
                privateKeyPath: useIdentity,
                remoteCommand: SSHGuestTransport.powershellEncodedCommand("Write-Output 'SHERMANST_SSH_OK'")
            )
            let winProbe = try await SSHGuestTransport.runOneShotSSH(
                arguments: winArgs,
                stdinData: nil
            )
            guard winProbe.exitCode == 0, winProbe.stdout.contains("SHERMANST_SSH_OK") else {
                let winClassified = SSHGuestTransport.classifySSHFailure(stderr: winProbe.stderr, exitCode: winProbe.exitCode)
                errorMessage = "\(winClassified.code.rawValue): \(winClassified.message)"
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
        let existingProfile = connectionManager.profiles.first(where: { $0.id == targetID })
        let profile = SSHTargetProfile(
            id: targetID,
            alias: alias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? parsed.host : alias.trimmingCharacters(in: .whitespacesAndNewlines),
            user: parsed.user,
            host: parsed.host,
            port: parsed.port,
            authMethod: authMethod,
            pinnedRemoteRoot: cleanedRoot,
            reattachEnabled: reattachEnabled,
            ephemeralBootstrap: ephemeralBootstrap,
            hostKeySHA256: scannedHostKey?.sha256Fingerprint ?? existingProfile?.hostKeySHA256,
            preferredDesktopMode: existingProfile?.preferredDesktopMode ?? .virtualDesktop,
            virtualDesktopResolution: existingProfile?.virtualDesktopResolution ?? .wxga900,
            macAddress: existingProfile?.macAddress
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
        .preferredColorScheme(ShermanStThemeStore.shared.preferredColorScheme)
        .onAppear {
            model.reset(from: editingProfile)
            Task {
                if model.authMethod == .dedicatedKey {
                    await model.prepareDedicatedKey()
                }
                await discoveryService.refreshAllSources()
            }
        }
        .onChange(of: model.step) { _, newStep in
            if newStep == .authentication && model.authMethod == .dedicatedKey && model.dedicatedPublicKey.isEmpty {
                Task { await model.prepareDedicatedKey() }
            }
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
                            .fill(isCurrent ? ObsidianPalette.cyan.opacity(0.14) : ObsidianPalette.subtleFill)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(isCurrent ? ObsidianPalette.cyan.opacity(0.65) : ObsidianPalette.hairlineStrong, lineWidth: 1)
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
                                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(ObsidianPalette.hairlineStrong, lineWidth: 1))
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
                                .overlay(RoundedRectangle(cornerRadius: 7).stroke(ObsidianPalette.hairlineStrong, lineWidth: 1))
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
                                .overlay(RoundedRectangle(cornerRadius: 7).stroke(ObsidianPalette.hairlineStrong, lineWidth: 1))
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
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Sherman St generated an isolated ED25519 key stored inside App Support (`0600`) so the AI never touches your personal `~/.ssh` keys. Install its public key on the remote host once using either option below:")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)

                        VStack(alignment: .leading, spacing: 6) {
                            Text("Option A — One-Time Password Setup (macOS, Linux, Windows)")
                                .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                                .foregroundStyle(ObsidianPalette.emerald)
                            Text("Enter the remote user's login password once below. Sherman St passes it through a one-time `SSH_ASKPASS` helper to install its dedicated key into `~/.ssh/authorized_keys`, then immediately wipes the password from memory (never saved).")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)

                            HStack(spacing: 8) {
                                SecureField("Enter remote login password once", text: $model.passwordInput)
                                    .textFieldStyle(.plain)
                                    .font(.system(size: 12, design: .monospaced))
                                    .padding(8)
                                    .background(ObsidianPalette.terminalBg, in: RoundedRectangle(cornerRadius: 7))
                                    .overlay(RoundedRectangle(cornerRadius: 7).stroke(ObsidianPalette.hairlineStrong, lineWidth: 1))
                                    .onSubmit {
                                        if !model.isBusy && !model.passwordInput.isEmpty {
                                            Task { await model.installDedicatedKeyWithPassword() }
                                        }
                                    }

                                Button {
                                    Task { await model.installDedicatedKeyWithPassword() }
                                } label: {
                                    Label(model.isBusy ? "Installing…" : "Install Key & Continue", systemImage: "key.fill")
                                        .font(.caption.weight(.semibold))
                                }
                                .buttonStyle(.obsidian(tint: ObsidianPalette.emerald, prominent: true, compact: true))
                                .disabled(model.isBusy || model.passwordInput.isEmpty)
                            }
                        }
                        .padding(9)
                        .background(Color.black.opacity(0.26), in: RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(ObsidianPalette.hairline, lineWidth: 1))

                        if !model.dedicatedPublicKey.isEmpty {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("Option B — Manual Key Install (Key-Only Cloud VPS or Terminal)")
                                    .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                                    .foregroundStyle(ObsidianPalette.cyan)
                                Text("If password SSH is disabled, copy and run this single command in your Mac Terminal once, then click Test Non-Interactive SSH below:")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)

                                HStack {
                                    Text("One-Line Install Command")
                                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    Button {
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString(model.suggestedKeyInstallCommand, forType: .string)
                                        model.copiedCommandPulse = true
                                    } label: {
                                        Label(model.copiedCommandPulse ? "Copied macOS/Linux Cmd" : "Copy macOS/Linux Cmd", systemImage: "terminal")
                                            .font(.caption2.weight(.semibold))
                                    }
                                    .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, compact: true))
                                    Button {
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString(model.suggestedWindowsKeyInstallCommand, forType: .string)
                                        model.copiedWindowsCommandPulse = true
                                    } label: {
                                        Label(model.copiedWindowsCommandPulse ? "Copied Windows Cmd" : "Copy Windows Cmd", systemImage: "pc")
                                            .font(.caption2.weight(.semibold))
                                    }
                                    .buttonStyle(.obsidian(tint: ObsidianPalette.emerald, compact: true))
                                }
                                Text(model.suggestedKeyInstallCommand)
                                    .font(.system(size: 10, design: .monospaced))
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .padding(6)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(ObsidianPalette.terminalBg, in: RoundedRectangle(cornerRadius: 6))

                                HStack {
                                    Text("Or Copy Raw Public Key (`~/.ssh/authorized_keys`)")
                                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    Button {
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString(model.dedicatedPublicKey, forType: .string)
                                        model.copiedKeyPulse = true
                                    } label: {
                                        Label(model.copiedKeyPulse ? "Copied Key" : "Copy Public Key", systemImage: "doc.on.doc")
                                            .font(.caption2.weight(.semibold))
                                    }
                                    .buttonStyle(.obsidian(compact: true))
                                }
                                Text(model.dedicatedPublicKey)
                                    .font(.system(size: 10, design: .monospaced))
                                    .textSelection(.enabled)
                                    .lineLimit(2)
                            }
                            .padding(9)
                            .background(Color.black.opacity(0.32), in: RoundedRectangle(cornerRadius: 8))
                            .overlay(RoundedRectangle(cornerRadius: 8).stroke(ObsidianPalette.hairline, lineWidth: 1))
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
                        .overlay(RoundedRectangle(cornerRadius: 7).stroke(ObsidianPalette.hairlineStrong, lineWidth: 1))
                }

                VStack(alignment: .leading, spacing: 6) {
                    Toggle(isOn: $model.reattachEnabled) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text("Sleep-Proof Session Reattach (`--attach`)")
                                .font(.caption.weight(.semibold))
                            Text("Keep the remote working directory and background jobs alive across Mac sleep or Wi-Fi drops via a `0600` private Unix socket.")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .toggleStyle(.checkbox)

                    Toggle(isOn: $model.ephemeralBootstrap) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text("Ephemeral Zero-Footprint Agent")
                                .font(.caption.weight(.semibold))
                            Text("Stream the guest agent directly into `python3 -u - --stdio` without writing a cached file under `~/.cache/shermanst`.")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .toggleStyle(.checkbox)
                }
                .padding(.top, 2)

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
    var onManageTargets: (() -> Void)? = nil

    var body: some View {
        ZStack {
            ObsidianPalette.terminalBg

            if !sshConnectionManager.isConnected {
                disconnectedOrConnectingCard
            } else if sshConnectionManager.displayState == .lockedOrBlanked {
                lockedOrBlankedSurface
            } else if sshConnectionManager.displayState == .portalConsentRequired {
                portalConsentRequiredSurface
            } else if !sshConnectionManager.capabilities.screen {
                headlessTelemetryDashboard
            } else {
                desktopStreamSurface
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var disconnectedOrConnectingCard: some View {
        let isBusy = sshConnectionManager.connectionState == .connecting || sshConnectionManager.connectionState == .bootstrapping || sshConnectionManager.isInstallingAuthKey || sshConnectionManager.isWakingOnLAN
        let isAuthFailed: Bool = {
            if case let .error(code, _) = sshConnectionManager.connectionState {
                return code == .authFailed
            }
            return false
        }()
        let isPossiblyAsleep: Bool = {
            if case let .error(code, _) = sshConnectionManager.connectionState {
                return code == .sshTimeout || code == .agentUnreachable
            }
            return false
        }()
        return VStack(spacing: 14) {
            TintedIconBadge(systemName: "network.badge.shield.half.filled", color: ObsidianPalette.emerald, size: 46)

            Text(sshConnectionManager.selectedProfile.map { "Remote SSH · \($0.alias)" } ?? "Remote SSH Execution")
                .font(.headline)

            Text(sshConnectionManager.connectionState.statusLabel)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(statusColor)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 460)

            if let wolStatus = sshConnectionManager.wakeOnLANStatus {
                Text(wolStatus)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(ObsidianPalette.amber)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 480)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if isAuthFailed, let selected = sshConnectionManager.selectedProfile, selected.authMethod == .dedicatedKey {
                VStack(spacing: 8) {
                    Text("Enter \(selected.user)'s remote login password once to install Sherman St's dedicated SSH key (never saved):")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    HStack(spacing: 8) {
                        SecureField("Remote login password (one-time)", text: $sshConnectionManager.oneTimeAuthPasswordInput)
                            .textFieldStyle(.plain)
                            .font(.system(size: 12, design: .monospaced))
                            .padding(8)
                            .background(Color.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 7))
                            .overlay(RoundedRectangle(cornerRadius: 7).stroke(ObsidianPalette.emerald.opacity(0.45), lineWidth: 1))
                            .onSubmit {
                                let pw = sshConnectionManager.oneTimeAuthPasswordInput
                                if !isBusy && !pw.isEmpty {
                                    Task { await sshConnectionManager.installDedicatedKeyAndConnect(profile: selected, oneTimePassword: pw) }
                                }
                            }
                        Button {
                            let pw = sshConnectionManager.oneTimeAuthPasswordInput
                            Task { await sshConnectionManager.installDedicatedKeyAndConnect(profile: selected, oneTimePassword: pw) }
                        } label: {
                            Label(sshConnectionManager.isInstallingAuthKey ? "Installing Key…" : "Install Key & Connect", systemImage: "key.fill")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.obsidian(tint: ObsidianPalette.emerald, prominent: true, compact: true))
                        .disabled(isBusy || sshConnectionManager.oneTimeAuthPasswordInput.isEmpty)
                    }
                }
                .frame(maxWidth: 460)
                .padding(10)
                .background(Color.black.opacity(0.28), in: RoundedRectangle(cornerRadius: 9))
                .overlay(RoundedRectangle(cornerRadius: 9).stroke(ObsidianPalette.hairlineStrong, lineWidth: 1))
            }

            HStack(spacing: 10) {
                if let selected = sshConnectionManager.selectedProfile {
                    Button {
                        Task { await sshConnectionManager.connect(profile: selected) }
                    } label: {
                        Label(isBusy ? "Connecting…" : "Connect \(selected.alias)", systemImage: "bolt.fill")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.obsidian(tint: ObsidianPalette.emerald, prominent: true, compact: true))
                    .disabled(isBusy)

                    if selected.macAddress != nil {
                        Button {
                            Task { await sshConnectionManager.wakeOnLANAndConnect(profile: selected) }
                        } label: {
                            Label(
                                sshConnectionManager.isWakingOnLAN ? "Waking…" : "Wake on LAN",
                                systemImage: "bolt.horizontal.circle.fill"
                            )
                            .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.obsidian(tint: ObsidianPalette.amber, prominent: isPossiblyAsleep, compact: true))
                        .disabled(isBusy)
                        .help("Send Wake-on-LAN magic packet to \(selected.macAddress ?? "") and reconnect")
                    }
                }

                Button {
                    if let onManageTargets {
                        onManageTargets()
                    } else {
                        sshConnectionManager.openOnboarding(editing: nil)
                    }
                } label: {
                    Label(sshConnectionManager.profiles.isEmpty ? "Setup Remote SSH Target…" : "Manage Targets…", systemImage: "slider.horizontal.3")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, compact: true))
            }

            if sshConnectionManager.profiles.count > 1 {
                Text("\(sshConnectionManager.profiles.count) saved SSH targets — switch or manage in the top SSH menu or VM, SSH & Display Studio.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
        .padding(24)
    }

    private var lockedOrBlankedSurface: some View {
        let isMacOS = sshConnectionManager.displayBackend.isMacOS || sshConnectionManager.lastHelloMetadata["platform"]?.stringValue == "macos"
        let macScreenMissing = isMacOS && (sshConnectionManager.lastHelloMetadata["screen_recording_granted"]?.boolValue == false)
        return VStack(spacing: 0) {
            VStack(spacing: 14) {
                TintedIconBadge(systemName: macScreenMissing ? "lock.shield.fill" : "lock.display", color: ObsidianPalette.amber, size: 46)

                Text(macScreenMissing ? "macOS Screen Recording Permission Required" : "Remote Desktop Locked or Blanked")
                    .font(.headline)

                Text(sshConnectionManager.displayStateDetail
                     ?? "The existing remote desktop is currently locked, screen-blanked, or awaiting permission.")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(ObsidianPalette.amber)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 500)
                    .fixedSize(horizontal: false, vertical: true)

                if let err = sshConnectionManager.livePreviewError,
                   err != sshConnectionManager.displayStateDetail {
                    Text(err)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(ObsidianPalette.crimson)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 480)
                }

                HStack(spacing: 10) {
                    if sshConnectionManager.isWindowsTarget {
                        ObsidianActionButton(
                            title: sshConnectionManager.isDismissingWindowsCurtain ? "Sending Dismiss…" : "Dismiss Lock Screen Curtain",
                            symbol: "rectangle.portrait.and.arrow.right",
                            tint: ObsidianPalette.cyan,
                            filled: true,
                            compact: true
                        ) {
                            Task { await sshConnectionManager.dismissWindowsLockCurtain() }
                        }
                        .disabled(sshConnectionManager.isDismissingWindowsCurtain || sshConnectionManager.isWakingDisplay)
                    }

                    if sshConnectionManager.virtualDesktopAvailable {
                        Button {
                            Task { await sshConnectionManager.switchDesktopMode(to: .virtualDesktop) }
                        } label: {
                            Label(
                                sshConnectionManager.isSwitchingDisplayMode ? "Starting Virtual Desktop…" : "Switch to Virtual Desktop",
                                systemImage: "rectangle.stack.badge.play"
                            )
                            .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.obsidian(tint: ObsidianPalette.emerald, prominent: true, compact: true))
                        .disabled(sshConnectionManager.isSwitchingDisplayMode || sshConnectionManager.isWakingDisplay)
                    }

                    Button {
                        Task { await sshConnectionManager.wakeExistingDisplay(unlockSessionWithSudo: !isMacOS) }
                    } label: {
                        Label(
                            sshConnectionManager.isWakingDisplay
                                ? (macScreenMissing ? "Opening Privacy Settings…" : "Waking Display…")
                                : (macScreenMissing ? "Open Privacy Settings on Remote Mac" : "Wake & Activate Display"),
                            systemImage: macScreenMissing ? "gearshape.fill" : "sun.max.fill"
                        )
                        .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.obsidian(tint: ObsidianPalette.amber, compact: true))
                    .disabled(sshConnectionManager.isWakingDisplay || sshConnectionManager.isSwitchingDisplayMode)

                    if isMacOS, let selected = sshConnectionManager.selectedProfile {
                        Button {
                            Task { await sshConnectionManager.connect(profile: selected) }
                        } label: {
                            Label("Reconnect", systemImage: "arrow.clockwise")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.obsidian(tint: ObsidianPalette.emerald, prominent: true, compact: true))
                        .disabled(sshConnectionManager.isWakingDisplay)
                    }
                }

                if sshConnectionManager.needsSudoPasswordForDisplayWake {
                    HStack(spacing: 8) {
                        SecureField("One-time sudo password to unlock session (never saved)", text: $sshConnectionManager.oneTimeSudoPasswordInput)
                            .textFieldStyle(.plain)
                            .font(.system(size: 11, design: .monospaced))
                            .padding(7)
                            .background(Color.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 6))
                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(ObsidianPalette.hairlineStrong, lineWidth: 1))

                        Button {
                            let pw = sshConnectionManager.oneTimeSudoPasswordInput
                            Task { await sshConnectionManager.wakeExistingDisplay(unlockSessionWithSudo: true, sudoPassword: pw) }
                        } label: {
                            Label(sshConnectionManager.isWakingDisplay ? "Unlocking…" : "Unlock & Wake", systemImage: "lock.open.fill")
                                .font(.caption2.weight(.semibold))
                        }
                        .buttonStyle(.obsidian(tint: ObsidianPalette.amber, prominent: true, compact: true))
                        .disabled(sshConnectionManager.isWakingDisplay || sshConnectionManager.oneTimeSudoPasswordInput.isEmpty)
                    }
                    .frame(maxWidth: 460)
                }

                if sshConnectionManager.isWindowsTarget {
                    VStack(spacing: 6) {
                        if let curtainStatus = sshConnectionManager.windowsCurtainStatusMessage {
                            Text(curtainStatus)
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(ObsidianPalette.cyan)
                                .multilineTextAlignment(.center)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Text("Note: Typing your Windows password into the Winlogon secure desktop requires local unlock or Microsoft RDP (Windows UIPI blocks unelevated SendInput bypasses).")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: 500)
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            waylandWlrootsInputBanner

            desktopBottomStatusBar
        }
    }

    private var portalConsentRequiredSurface: some View {
        VStack(spacing: 0) {
            VStack(spacing: 14) {
                TintedIconBadge(systemName: "hand.raised.square.on.square.fill", color: ObsidianPalette.cyan, size: 46)

                Text("Wayland Portal Consent Required")
                    .font(.headline)

                Text(sshConnectionManager.displayStateDetail
                     ?? "This GNOME/KDE Wayland desktop requires interactive ScreenCast portal consent. Switch to Sherman St's isolated Virtual Desktop below, or switch the Linux host to an Xorg session (`WaylandEnable=false` in `/etc/gdm3/custom.conf`) for native Existing Desktop capture.")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(ObsidianPalette.cyan)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 520)
                    .fixedSize(horizontal: false, vertical: true)

                if let status = sshConnectionManager.guiToolsProvisionStatus {
                    Text(status)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(ObsidianPalette.amber)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 500)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let err = sshConnectionManager.livePreviewError,
                   err != sshConnectionManager.displayStateDetail {
                    Text(err)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(ObsidianPalette.crimson)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 500)
                        .fixedSize(horizontal: false, vertical: true)
                }

                VStack(spacing: 10) {
                    HStack(spacing: 10) {
                        Button {
                            Task { await sshConnectionManager.startWaylandPortalSession() }
                        } label: {
                            Label(
                                sshConnectionManager.isConnectingWaylandPortal ? "Connecting Wayland Portal…" : "Connect Wayland Portal",
                                systemImage: "display.and.arrow.down"
                            )
                            .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, prominent: true, compact: true))
                        .disabled(sshConnectionManager.isConnectingWaylandPortal || sshConnectionManager.isSettingUpUnattendedWayland || sshConnectionManager.isSwitchingDisplayMode)

                        Button {
                            Task { await sshConnectionManager.setupUnattendedWayland(sudoPassword: nil) }
                        } label: {
                            Label(
                                sshConnectionManager.isSettingUpUnattendedWayland ? "Configuring Wayland…" : "Setup Unattended Wayland",
                                systemImage: "wrench.and.screwdriver.fill"
                            )
                            .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.obsidian(tint: ObsidianPalette.amber, compact: true))
                        .disabled(sshConnectionManager.isConnectingWaylandPortal || sshConnectionManager.isSettingUpUnattendedWayland || sshConnectionManager.isSwitchingDisplayMode)
                    }

                    HStack(spacing: 10) {
                        Button {
                            Task { await sshConnectionManager.switchDesktopMode(to: .virtualDesktop) }
                        } label: {
                            Label(
                                sshConnectionManager.isSwitchingDisplayMode ? "Starting Virtual Desktop…" : "Switch to Virtual Desktop",
                                systemImage: "rectangle.stack.badge.play"
                            )
                            .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.obsidian(tint: ObsidianPalette.emerald, compact: true))
                        .disabled(sshConnectionManager.isSwitchingDisplayMode || sshConnectionManager.isProvisioningGUITools)

                        Button {
                            Task { await sshConnectionManager.refreshCapabilitiesNow(autoProvisionIfNeeded: false) }
                        } label: {
                            Label("Refresh Display", systemImage: "arrow.clockwise")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, compact: true))
                        .disabled(sshConnectionManager.isSwitchingDisplayMode || sshConnectionManager.isProvisioningGUITools)
                    }
                }

                if sshConnectionManager.needsSudoPasswordForWaylandSetup {
                    HStack(spacing: 8) {
                        SecureField("One-time sudo password for Unattended Wayland setup (never saved)", text: $sshConnectionManager.oneTimeSudoPasswordInput)
                            .textFieldStyle(.plain)
                            .font(.system(size: 11, design: .monospaced))
                            .padding(7)
                            .background(Color.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 6))
                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(ObsidianPalette.hairlineStrong, lineWidth: 1))

                        Button {
                            let pw = sshConnectionManager.oneTimeSudoPasswordInput
                            Task { await sshConnectionManager.setupUnattendedWayland(sudoPassword: pw) }
                        } label: {
                            Label(sshConnectionManager.isSettingUpUnattendedWayland ? "Configuring…" : "Configure Wayland", systemImage: "checkmark.shield.fill")
                                .font(.caption2.weight(.semibold))
                        }
                        .buttonStyle(.obsidian(tint: ObsidianPalette.amber, prominent: true, compact: true))
                        .disabled(sshConnectionManager.isSettingUpUnattendedWayland || sshConnectionManager.oneTimeSudoPasswordInput.isEmpty)
                    }
                    .frame(maxWidth: 500)
                } else if sshConnectionManager.needsSudoPasswordForGUITools {
                    HStack(spacing: 8) {
                        SecureField("One-time sudo password to install Virtual Desktop tools (never saved)", text: $sshConnectionManager.oneTimeSudoPasswordInput)
                            .textFieldStyle(.plain)
                            .font(.system(size: 11, design: .monospaced))
                            .padding(7)
                            .background(Color.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 6))
                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(ObsidianPalette.hairlineStrong, lineWidth: 1))

                        Button {
                            let pw = sshConnectionManager.oneTimeSudoPasswordInput
                            Task {
                                await sshConnectionManager.installMissingGUITools(sudoPassword: pw, includeVirtualDesktop: true)
                                if !sshConnectionManager.needsSudoPasswordForGUITools && sshConnectionManager.guiToolsProvisionStatus == nil {
                                    await sshConnectionManager.switchDesktopMode(to: .virtualDesktop)
                                }
                            }
                        } label: {
                            Label(sshConnectionManager.isProvisioningGUITools ? "Installing…" : "Install & Start", systemImage: "wrench.and.screwdriver.fill")
                                .font(.caption2.weight(.semibold))
                        }
                        .buttonStyle(.obsidian(tint: ObsidianPalette.emerald, prominent: true, compact: true))
                        .disabled(sshConnectionManager.isProvisioningGUITools || sshConnectionManager.oneTimeSudoPasswordInput.isEmpty)
                    }
                    .frame(maxWidth: 480)
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            waylandWlrootsInputBanner

            desktopBottomStatusBar
        }
    }

    private var headlessTelemetryDashboard: some View {
        let profile = sshConnectionManager.selectedProfile
        let stats = sshConnectionManager.telemetry
        let hasDisplay = sshConnectionManager.capabilities.appOpen || (stats?.hasDisplay ?? false)
        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Circle()
                    .fill(hasDisplay ? ObsidianPalette.amber : ObsidianPalette.emerald)
                    .frame(width: 8, height: 8)
                Text(hasDisplay
                     ? "// DISPLAY DETECTED · INSTALL CAPTURE TOOLS"
                     : "// HEADLESS REMOTE SSH TARGET · NO ACTIVE DISPLAY")
                    .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(hasDisplay ? ObsidianPalette.amber : ObsidianPalette.emerald)
                Spacer()
                Text(sshConnectionManager.displayBackend.badgeLabel)
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(ObsidianPalette.cyan.opacity(0.16), in: Capsule())
                Text(sshConnectionManager.capabilities.summaryBadge)
                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(ObsidianPalette.emerald.opacity(0.16), in: Capsule())
            }

            if hasDisplay || sshConnectionManager.needsSudoPasswordForGUITools || sshConnectionManager.guiToolsProvisionStatus != nil {
                VStack(alignment: .leading, spacing: 8) {
                    Text(sshConnectionManager.guiToolsProvisionStatus
                         ?? "A remote display is active. Sherman St can install the missing capture & input tools (`scrot`, `xdotool`, `xclip`, `imagemagick`) automatically.")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(ObsidianPalette.amber)
                        .fixedSize(horizontal: false, vertical: true)

                    if sshConnectionManager.needsSudoPasswordForGUITools {
                        HStack(spacing: 8) {
                            SecureField("One-time sudo password (never saved)", text: $sshConnectionManager.oneTimeSudoPasswordInput)
                                .textFieldStyle(.plain)
                                .font(.system(size: 11, design: .monospaced))
                                .padding(7)
                                .background(Color.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 6))
                                .overlay(RoundedRectangle(cornerRadius: 6).stroke(ObsidianPalette.hairlineStrong, lineWidth: 1))

                            Button {
                                let pw = sshConnectionManager.oneTimeSudoPasswordInput
                                Task { await sshConnectionManager.installMissingGUITools(sudoPassword: pw, includeVirtualDesktop: true) }
                            } label: {
                                Label(sshConnectionManager.isProvisioningGUITools ? "Installing…" : "Install GUI Tools", systemImage: "wrench.and.screwdriver.fill")
                                    .font(.caption2.weight(.semibold))
                            }
                            .buttonStyle(.obsidian(tint: ObsidianPalette.emerald, prominent: true, compact: true))
                            .disabled(sshConnectionManager.isProvisioningGUITools || sshConnectionManager.oneTimeSudoPasswordInput.isEmpty)
                        }
                    } else if hasDisplay {
                        Button {
                            Task { await sshConnectionManager.installMissingGUITools(sudoPassword: nil, includeVirtualDesktop: false) }
                        } label: {
                            Label(sshConnectionManager.isProvisioningGUITools ? "Installing GUI Tools…" : "Install GUI Tools Automatically", systemImage: "wand.and.stars")
                                .font(.caption2.weight(.semibold))
                        }
                        .buttonStyle(.obsidian(tint: ObsidianPalette.emerald, prominent: true, compact: true))
                        .disabled(sshConnectionManager.isProvisioningGUITools)
                    }
                }
            }

            if let err = sshConnectionManager.livePreviewError {
                Text(err)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(ObsidianPalette.amber)
                    .fixedSize(horizontal: false, vertical: true)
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
                    Task { await sshConnectionManager.switchDesktopMode(to: .virtualDesktop) }
                } label: {
                    Label(
                        sshConnectionManager.isSwitchingDisplayMode ? "Starting Virtual Desktop…" : "Start Virtual Linux Desktop",
                        systemImage: "rectangle.stack.badge.play"
                    )
                    .font(.caption2.weight(.semibold))
                }
                .buttonStyle(.obsidian(tint: ObsidianPalette.emerald, prominent: true, compact: true))
                .disabled(sshConnectionManager.isSwitchingDisplayMode || sshConnectionManager.isProvisioningGUITools)

                Button {
                    Task { await sshConnectionManager.refreshCapabilitiesNow(autoProvisionIfNeeded: true) }
                } label: {
                    Label("Refresh Display", systemImage: "arrow.clockwise")
                        .font(.caption2.weight(.semibold))
                }
                .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, compact: true))
                .disabled(sshConnectionManager.isProvisioningGUITools || sshConnectionManager.isSwitchingDisplayMode)

                Button {
                    if let onManageTargets {
                        onManageTargets()
                    } else {
                        sshConnectionManager.openOnboarding(editing: profile)
                    }
                } label: {
                    Label("Manage Targets…", systemImage: "slider.horizontal.3")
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

    private func fittedImageRect(imageSize: CGSize, in containerSize: CGSize) -> CGRect {
        guard containerSize.width > 1, containerSize.height > 1,
              imageSize.width > 1, imageSize.height > 1 else {
            return CGRect(origin: .zero, size: containerSize)
        }
        let imgAspect = imageSize.width / imageSize.height
        let viewAspect = containerSize.width / containerSize.height
        if imgAspect > viewAspect {
            let h = containerSize.width / imgAspect
            return CGRect(x: 0, y: (containerSize.height - h) / 2.0, width: containerSize.width, height: h)
        } else {
            let w = containerSize.height * imgAspect
            return CGRect(x: (containerSize.width - w) / 2.0, y: 0, width: w, height: containerSize.height)
        }
    }

    private var desktopStreamSurface: some View {
        let previewImage = sshConnectionManager.livePreviewImage ?? screenPreviewModel.latestImage
        let canInteract = sshConnectionManager.isConnected
            && sshConnectionManager.capabilities.gui
            && sshConnectionManager.displayState == .active
        let logicalSize = sshConnectionManager.livePreviewLogicalSize
        return VStack(spacing: 0) {
            if let img = previewImage {
                GeometryReader { proxy in
                    let contentRect = fittedImageRect(imageSize: img.size, in: proxy.size)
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
                                .position(
                                    x: contentRect.minX + contentRect.width * nx,
                                    y: contentRect.minY + contentRect.height * ny
                                )
                                .allowsHitTesting(false)
                        }

                        if canInteract {
                            RemoteSSHInteractiveOverlayView(
                                imageSize: img.size,
                                logicalSize: logicalSize,
                                isEnabled: canInteract,
                                onFocusChanged: { focused in
                                    sshConnectionManager.isDirectControlKeyboardFocused = focused
                                },
                                onClick: { point, button in
                                    Task {
                                        await sshConnectionManager.sendDirectClick(logicalPoint: point, button: button)
                                    }
                                },
                                onDrag: { startPoint, endPoint, button in
                                    Task {
                                        await sshConnectionManager.sendDirectDrag(from: startPoint, to: endPoint, button: button)
                                    }
                                },
                                onScroll: { point, dx, dy in
                                    Task {
                                        await sshConnectionManager.sendDirectScroll(logicalPoint: point, deltaX: dx, deltaY: dy)
                                    }
                                },
                                onType: { text, pressEnter in
                                    Task {
                                        await sshConnectionManager.sendDirectType(text: text, pressEnter: pressEnter)
                                    }
                                },
                                onHotkey: { keys in
                                    Task {
                                        await sshConnectionManager.sendDirectHotkey(keys: keys)
                                    }
                                }
                            )
                            .frame(width: proxy.size.width, height: proxy.size.height)
                        }

                        if sshConnectionManager.isDirectControlKeyboardFocused && canInteract {
                            Rectangle()
                                .stroke(ObsidianPalette.emerald.opacity(0.65), lineWidth: 1.5)
                                .frame(width: contentRect.width, height: contentRect.height)
                                .position(x: contentRect.midX, y: contentRect.midY)
                                .allowsHitTesting(false)
                        }
                    }
                }
            } else {
                VStack(spacing: 10) {
                    TintedIconBadge(systemName: "display", color: ObsidianPalette.emerald, size: 42)
                    Text("Remote \(sshConnectionManager.displayBackend.badgeLabel) Desktop Connected")
                        .font(.headline)
                    if let err = sshConnectionManager.livePreviewError {
                        Text(err)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(ObsidianPalette.amber)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 460)
                        Button {
                            Task { await sshConnectionManager.capturePreviewFrameOnce() }
                        } label: {
                            Label("Retry Frame Capture", systemImage: "arrow.clockwise")
                                .font(.caption2.weight(.semibold))
                        }
                        .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, compact: true))
                    } else {
                        Text(sshConnectionManager.isLivePreviewActive
                             ? "Capturing live remote desktop frame…"
                             : "Live preview paused. Click Live or Refresh Frame below.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            waylandWlrootsInputBanner

            desktopBottomStatusBar
        }
    }

    private var desktopBottomStatusBar: some View {
        let isVirtual = sshConnectionManager.activeDesktopMode == .virtualDesktop
        let showModeSwitch = sshConnectionManager.virtualDesktopAvailable || isVirtual
        let targetSwitchMode: RemoteDesktopSessionMode = isVirtual ? .existingDesktop : .virtualDesktop
        let backendTint: Color = {
            if sshConnectionManager.displayState == .lockedOrBlanked { return ObsidianPalette.amber }
            if sshConnectionManager.displayState == .portalConsentRequired { return ObsidianPalette.cyan }
            return sshConnectionManager.displayBackend.isVirtual ? ObsidianPalette.emerald : ObsidianPalette.teal
        }()
        return HStack(spacing: 8) {
            HStack(spacing: 6) {
                Circle()
                    .fill(sshConnectionManager.displayState == .active
                          ? (sshConnectionManager.isLivePreviewActive ? ObsidianPalette.emerald : ObsidianPalette.amber)
                          : ObsidianPalette.amber)
                    .frame(width: 6, height: 6)
                    .fixedSize()
                Text(sshConnectionManager.selectedProfile?.alias ?? "Remote SSH")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(sshConnectionManager.selectedProfile?.alias ?? "Remote SSH")
                Text(sshConnectionManager.displayBackend.badgeLabel)
                    .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .foregroundStyle(backendTint)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(backendTint.opacity(0.16), in: Capsule())
                if sshConnectionManager.rotationDegrees != 0 {
                    Text("\(sshConnectionManager.rotationDegrees)°")
                        .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundStyle(ObsidianPalette.cyan)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(ObsidianPalette.cyan.opacity(0.14), in: Capsule())
                }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) {
                        if sshConnectionManager.capabilities.gui && sshConnectionManager.displayState == .active {
                            let focused = sshConnectionManager.isDirectControlKeyboardFocused
                            Text(focused ? "KEYS" : "CONTROL")
                                .font(.system(size: 8, weight: .bold, design: .monospaced))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .foregroundStyle(focused ? ObsidianPalette.emerald : ObsidianPalette.cyan)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2)
                                .background((focused ? ObsidianPalette.emerald : ObsidianPalette.cyan).opacity(0.14), in: Capsule())
                        }
                        if let stats = sshConnectionManager.telemetry {
                            Text(String(format: "Load %.2f", stats.load1m))
                                .font(.system(size: 9.5, design: .monospaced))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .foregroundStyle(.secondary)
                            if let rtt = stats.rttMs {
                                Text(String(format: "%.0fms", rtt))
                                    .font(.system(size: 9.5, design: .monospaced))
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .foregroundStyle(ObsidianPalette.emerald)
                            }
                        }
                    }
                    if let rtt = sshConnectionManager.telemetry?.rttMs {
                        Text(String(format: "%.0fms", rtt))
                            .font(.system(size: 9.5, design: .monospaced))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .foregroundStyle(ObsidianPalette.emerald)
                    }
                    EmptyView()
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 6) {
                if showModeSwitch {
                    Button {
                        Task { await sshConnectionManager.switchDesktopMode(to: targetSwitchMode) }
                    } label: {
                        Label(
                            sshConnectionManager.isSwitchingDisplayMode
                                ? "Switching…"
                                : (isVirtual ? "Existing" : "Virtual"),
                            systemImage: isVirtual ? "display" : "rectangle.stack.badge.play"
                        )
                        .font(.caption2.weight(.semibold))
                    }
                    .buttonStyle(.obsidian(tint: isVirtual ? ObsidianPalette.teal : ObsidianPalette.emerald, compact: true))
                    .disabled(sshConnectionManager.isSwitchingDisplayMode || sshConnectionManager.isWakingDisplay)
                    .help(isVirtual ? "Switch to the remote host's existing desktop session" : "Switch to Sherman St's isolated Virtual Desktop")
                }

                if sshConnectionManager.capabilities.screen && sshConnectionManager.displayState == .active {
                    Button {
                        sshConnectionManager.toggleLivePreview()
                    } label: {
                        Label(
                            sshConnectionManager.isLivePreviewActive ? "Live" : "Paused",
                            systemImage: sshConnectionManager.isLivePreviewActive ? "pause.fill" : "play.fill"
                        )
                        .font(.caption2.weight(.semibold))
                    }
                    .buttonStyle(.obsidian(tint: sshConnectionManager.isLivePreviewActive ? ObsidianPalette.emerald : ObsidianPalette.amber, compact: true))

                    Button {
                        Task { await sshConnectionManager.capturePreviewFrameOnce() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.caption2.weight(.semibold))
                    }
                    .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, compact: true))
                    .help("Capture fresh remote desktop frame")
                }

                Button("Targets…") {
                    if let onManageTargets {
                        onManageTargets()
                    } else {
                        sshConnectionManager.openOnboarding(editing: sshConnectionManager.selectedProfile)
                    }
                }
                .buttonStyle(.obsidian(compact: true))
                Button("Disconnect") {
                    Task { await sshConnectionManager.disconnect() }
                }
                .buttonStyle(.obsidian(tint: ObsidianPalette.crimson, compact: true))
            }
            .fixedSize(horizontal: true, vertical: false)
            .layoutPriority(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity)
        .background(Color.black.opacity(0.45))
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
        .background(ObsidianPalette.subtleFill, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(ObsidianPalette.hairline, lineWidth: 1))
    }

    @ViewBuilder
    private var waylandWlrootsInputBanner: some View {
        if sshConnectionManager.displayBackend == .waylandWlroots
            && (!sshConnectionManager.waylandPointerReady || !sshConnectionManager.wtypeAvailable) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(ObsidianPalette.amber)

                    HStack(spacing: 6) {
                        waylandStatusPill(
                            title: sshConnectionManager.wtypeAvailable ? "Keyboard (wtype): Ready" : "Keyboard (wtype): Missing",
                            ready: sshConnectionManager.wtypeAvailable
                        )
                        waylandStatusPill(
                            title: sshConnectionManager.waylandPointerReady ? "Pointer (ydotoold): Ready" : "Pointer (ydotoold): Needed",
                            ready: sshConnectionManager.waylandPointerReady
                        )
                    }

                    Spacer(minLength: 4)

                    if !sshConnectionManager.wtypeAvailable {
                        ObsidianActionButton(
                            title: sshConnectionManager.isInstallingWtype ? "Installing wtype…" : "Install wtype",
                            symbol: "keyboard.badge.ellipsis",
                            tint: ObsidianPalette.cyan,
                            filled: true,
                            compact: true
                        ) {
                            Task { await sshConnectionManager.installWtype(sudoPassword: nil) }
                        }
                        .disabled(sshConnectionManager.isInstallingWtype || sshConnectionManager.isInstallingYdotool)
                    }

                    if !sshConnectionManager.waylandPointerReady {
                        ObsidianActionButton(
                            title: sshConnectionManager.isInstallingYdotool ? "Starting ydotool…" : "Install & Start ydotool",
                            symbol: "wrench.and.screwdriver.fill",
                            tint: ObsidianPalette.amber,
                            filled: true,
                            compact: true
                        ) {
                            Task { await sshConnectionManager.installAndStartYdotool(sudoPassword: nil) }
                        }
                        .disabled(sshConnectionManager.isInstallingYdotool || sshConnectionManager.isInstallingWtype)
                    }

                    if sshConnectionManager.virtualDesktopAvailable {
                        ObsidianActionButton(
                            title: "Virtual Desktop",
                            symbol: "rectangle.stack.badge.play",
                            tint: ObsidianPalette.emerald,
                            compact: true
                        ) {
                            Task { await sshConnectionManager.switchDesktopMode(to: .virtualDesktop) }
                        }
                        .disabled(sshConnectionManager.isSwitchingDisplayMode)
                    }
                }

                if let status = sshConnectionManager.guiToolsProvisionStatus {
                    Text(status)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(ObsidianPalette.cyan)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if sshConnectionManager.needsSudoPasswordForWtype || sshConnectionManager.needsSudoPasswordForYdotool {
                    let isForWtype = sshConnectionManager.needsSudoPasswordForWtype
                    HStack(spacing: 8) {
                        SecureField(
                            isForWtype
                                ? "One-time sudo password to install wtype (never saved)"
                                : "One-time sudo password to install/start ydotoold (never saved)",
                            text: $sshConnectionManager.oneTimeSudoPasswordInput
                        )
                        .textFieldStyle(.plain)
                        .font(.system(size: 10.5, design: .monospaced))
                        .padding(6)
                        .background(Color.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(ObsidianPalette.hairlineStrong, lineWidth: 1))
                        ObsidianActionButton(
                            title: isForWtype ? "Install wtype" : "Install & Start",
                            tint: isForWtype ? ObsidianPalette.cyan : ObsidianPalette.amber,
                            filled: true,
                            compact: true
                        ) {
                            let pw = sshConnectionManager.oneTimeSudoPasswordInput
                            Task {
                                if isForWtype {
                                    await sshConnectionManager.installWtype(sudoPassword: pw)
                                } else {
                                    await sshConnectionManager.installAndStartYdotool(sudoPassword: pw)
                                }
                            }
                        }
                        .disabled(
                            sshConnectionManager.isInstallingWtype
                            || sshConnectionManager.isInstallingYdotool
                            || sshConnectionManager.oneTimeSudoPasswordInput.isEmpty
                        )
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(ObsidianPalette.amber.opacity(0.10))
            .overlay(alignment: .top) { Divider().overlay(ObsidianPalette.amber.opacity(0.25)) }
        }
    }

    private func waylandStatusPill(title: String, ready: Bool) -> some View {
        let pillColor = ready ? ObsidianPalette.emerald : ObsidianPalette.amber
        return HStack(spacing: 4) {
            Circle()
                .fill(pillColor)
                .frame(width: 5, height: 5)
            Text(title)
                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(pillColor)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(pillColor.opacity(0.14), in: Capsule())
        .overlay(Capsule().stroke(pillColor.opacity(0.35), lineWidth: 1))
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

/// AppKit transparent input surface overlaid on `RemoteSSHLiveViewportCard` so the user
/// can directly click, right-click, double-click, scroll, and type into the remote Linux desktop.
private struct RemoteSSHInteractiveOverlayView: NSViewRepresentable {
    let imageSize: CGSize
    let logicalSize: CGSize
    let isEnabled: Bool
    let onFocusChanged: (Bool) -> Void
    let onClick: (CGPoint, String) -> Void
    let onDrag: (CGPoint, CGPoint, String) -> Void
    let onScroll: (CGPoint, Int, Int) -> Void
    let onType: (String, Bool) -> Void
    let onHotkey: ([String]) -> Void

    func makeNSView(context: Context) -> RemoteSSHInteractiveNSView {
        let view = RemoteSSHInteractiveNSView()
        applyProperties(to: view)
        return view
    }

    func updateNSView(_ nsView: RemoteSSHInteractiveNSView, context: Context) {
        applyProperties(to: nsView)
    }

    private func applyProperties(to view: RemoteSSHInteractiveNSView) {
        view.imageSize = imageSize
        view.logicalSize = logicalSize
        view.isInputEnabled = isEnabled
        view.onFocusChanged = onFocusChanged
        view.onClick = onClick
        view.onDrag = onDrag
        view.onScroll = onScroll
        view.onType = onType
        view.onHotkey = onHotkey
    }
}

private final class RemoteSSHInteractiveNSView: NSView {
    var imageSize: CGSize = .zero
    var logicalSize: CGSize = .zero
    var isInputEnabled: Bool = false
    var onFocusChanged: ((Bool) -> Void)?
    var onClick: ((CGPoint, String) -> Void)?
    var onDrag: ((CGPoint, CGPoint, String) -> Void)?
    var onScroll: ((CGPoint, Int, Int) -> Void)?
    var onType: ((String, Bool) -> Void)?
    var onHotkey: (([String]) -> Void)?

    private var dragStartViewPoint: NSPoint? = nil
    private var dragStartRemotePoint: CGPoint? = nil
    private var didExceedDragThreshold: Bool = false
    private var pendingSingleClickWorkItem: DispatchWorkItem? = nil

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { isInputEnabled }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard isInputEnabled, bounds.contains(convert(point, from: superview)) else {
            return nil
        }
        return self
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        isInputEnabled
    }

    override func becomeFirstResponder() -> Bool {
        guard isInputEnabled else { return false }
        let ok = super.becomeFirstResponder()
        if ok {
            let cb = onFocusChanged
            DispatchQueue.main.async { cb?(true) }
        }
        return ok
    }

    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok {
            let cb = onFocusChanged
            DispatchQueue.main.async { cb?(false) }
        }
        return ok
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if isInputEnabled {
            addCursorRect(bounds, cursor: .pointingHand)
        }
    }

    private func mapViewPointToRemoteLogical(_ viewPoint: NSPoint, clampToRect: Bool = false) -> CGPoint? {
        let vw = bounds.width
        let vh = bounds.height
        guard vw > 1, vh > 1,
              imageSize.width > 1, imageSize.height > 1,
              logicalSize.width > 1, logicalSize.height > 1 else {
            return nil
        }
        let imgAspect = imageSize.width / imageSize.height
        let viewAspect = vw / vh
        let contentRect: CGRect
        if imgAspect > viewAspect {
            let h = vw / imgAspect
            contentRect = CGRect(x: 0, y: (vh - h) / 2.0, width: vw, height: h)
        } else {
            let w = vh * imgAspect
            contentRect = CGRect(x: (vw - w) / 2.0, y: 0, width: w, height: vh)
        }
        if !clampToRect && !contentRect.contains(viewPoint) {
            return nil
        }
        let clampedX = min(max(viewPoint.x, contentRect.minX), contentRect.maxX)
        let clampedY = min(max(viewPoint.y, contentRect.minY), contentRect.maxY)
        let nx = (clampedX - contentRect.minX) / contentRect.width
        let ny = (clampedY - contentRect.minY) / contentRect.height
        let rx = min(max(0, nx * logicalSize.width), logicalSize.width - 1)
        let ry = min(max(0, ny * logicalSize.height), logicalSize.height - 1)
        return CGPoint(x: rx.rounded(), y: ry.rounded())
    }

    override func mouseDown(with event: NSEvent) {
        guard isInputEnabled else {
            super.mouseDown(with: event)
            return
        }
        window?.makeFirstResponder(self)
        let pt = convert(event.locationInWindow, from: nil)
        guard let remotePt = mapViewPointToRemoteLogical(pt) else { return }
        if event.modifierFlags.contains(.control) {
            pendingSingleClickWorkItem?.cancel()
            pendingSingleClickWorkItem = nil
            dragStartViewPoint = nil
            dragStartRemotePoint = nil
            didExceedDragThreshold = false
            onClick?(remotePt, "right")
            return
        }
        pendingSingleClickWorkItem?.cancel()
        pendingSingleClickWorkItem = nil
        if event.clickCount >= 2 {
            // First click already fired instantaneously on mouseUp; send the second click
            // immediately on mouseDown so X11/Wayland recognizes a crisp native double-click.
            dragStartViewPoint = nil
            dragStartRemotePoint = nil
            didExceedDragThreshold = false
            onClick?(remotePt, "left")
            return
        }
        dragStartViewPoint = pt
        dragStartRemotePoint = remotePt
        didExceedDragThreshold = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard isInputEnabled, let startPt = dragStartViewPoint else {
            super.mouseDragged(with: event)
            return
        }
        let pt = convert(event.locationInWindow, from: nil)
        if hypot(pt.x - startPt.x, pt.y - startPt.y) >= 6.0 {
            didExceedDragThreshold = true
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard isInputEnabled else {
            super.mouseUp(with: event)
            return
        }
        defer {
            dragStartViewPoint = nil
            dragStartRemotePoint = nil
            didExceedDragThreshold = false
        }
        guard let startRemote = dragStartRemotePoint else { return }
        let pt = convert(event.locationInWindow, from: nil)
        if didExceedDragThreshold {
            if let endRemote = mapViewPointToRemoteLogical(pt, clampToRect: true) {
                onDrag?(startRemote, endRemote, "left")
            }
            return
        }
        onClick?(startRemote, "left")
    }

    override func rightMouseDown(with event: NSEvent) {
        guard isInputEnabled else {
            super.rightMouseDown(with: event)
            return
        }
        window?.makeFirstResponder(self)
        let pt = convert(event.locationInWindow, from: nil)
        guard let remotePt = mapViewPointToRemoteLogical(pt) else { return }
        onClick?(remotePt, "right")
    }

    override func scrollWheel(with event: NSEvent) {
        guard isInputEnabled else {
            super.scrollWheel(with: event)
            return
        }
        let pt = convert(event.locationInWindow, from: nil)
        guard let remotePt = mapViewPointToRemoteLogical(pt) else { return }
        let rawY = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY / 12.0 : event.scrollingDeltaY
        let rawX = event.hasPreciseScrollingDeltas ? event.scrollingDeltaX / 12.0 : event.scrollingDeltaX
        var dy = Int(rawY.rounded())
        var dx = Int(rawX.rounded())
        if dy == 0 && abs(event.scrollingDeltaY) > 0.1 {
            dy = event.scrollingDeltaY > 0 ? 1 : -1
        }
        if dx == 0 && abs(event.scrollingDeltaX) > 0.1 {
            dx = event.scrollingDeltaX > 0 ? 1 : -1
        }
        dy = max(-6, min(6, dy))
        dx = max(-6, min(6, dx))
        if dx != 0 || dy != 0 {
            onScroll?(remotePt, dx, dy)
        }
    }

    override func keyDown(with event: NSEvent) {
        guard isInputEnabled else {
            super.keyDown(with: event)
            return
        }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        var modifiers: [String] = []
        if flags.contains(.control) { modifiers.append("ctrl") }
        if flags.contains(.option) { modifiers.append("alt") }
        if flags.contains(.command) { modifiers.append("super") }

        let specialKey: String? = {
            switch event.keyCode {
            case 36, 76: return "Return"
            case 48: return "Tab"
            case 51: return "BackSpace"
            case 53: return "Escape"
            case 115: return "Home"
            case 116: return "PageUp"
            case 117: return "Delete"
            case 119: return "End"
            case 121: return "PageDown"
            case 123: return "Left"
            case 124: return "Right"
            case 125: return "Down"
            case 126: return "Up"
            default: return nil
            }
        }()

        if let specialKey {
            if flags.contains(.shift) { modifiers.append("shift") }
            onHotkey?(modifiers + [specialKey])
            return
        }

        if !modifiers.isEmpty {
            if flags.contains(.shift) { modifiers.append("shift") }
            if let keyChar = event.charactersIgnoringModifiers?.trimmingCharacters(in: .controlCharacters),
               !keyChar.isEmpty {
                let normalized = keyChar == " " ? "space" : keyChar.lowercased()
                onHotkey?(modifiers + [normalized])
            }
            return
        }

        if let chars = event.characters, !chars.isEmpty {
            onType?(chars, false)
        }
    }
}

#if arch(arm64)
import Virtualization
#endif

/// Shared responder/hit-test guard preventing desktop focus cleanup and shortcut monitors
/// from stealing mouse or keyboard input out of live SSH or Agent VM display views.
@MainActor
enum DirectControlFocusHelper {
    static func isDirectControlView(_ view: NSView?) -> Bool {
        var cursor = view
        while let current = cursor {
            if current is RemoteSSHInteractiveNSView {
                return true
            }
            #if arch(arm64)
            if current is VZVirtualMachineView || current is AgentVMDisplayContainerNSView {
                return true
            }
            #endif
            cursor = current.superview
        }
        return false
    }

    static func isDirectControlResponder(_ responder: NSResponder?) -> Bool {
        guard let view = responder as? NSView else { return false }
        return isDirectControlView(view)
    }
}


