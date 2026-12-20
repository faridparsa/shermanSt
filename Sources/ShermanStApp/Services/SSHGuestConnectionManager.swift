import CryptoKit
import Darwin
import Foundation
import ShermanStCore

/// Manages Sherman St's app-private OpenSSH trust store (`known_hosts` + per-target ED25519 keys)
/// inside `<AppSupport>/ShermanSt/ssh/` (`0700` dir, `0600` keys). Never reads or modifies `~/.ssh`.
enum SSHHostKeyAndCredentialManager {
    static var sshSupportDirectoryURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport
            .appendingPathComponent("ShermanSt", isDirectory: true)
            .appendingPathComponent("ssh", isDirectory: true)
    }

    static var knownHostsURL: URL {
        sshSupportDirectoryURL.appendingPathComponent("known_hosts", isDirectory: false)
    }

    static var keysDirectoryURL: URL {
        sshSupportDirectoryURL.appendingPathComponent("keys", isDirectory: true)
    }

    static func privateKeyURL(for targetID: String) -> URL {
        keysDirectoryURL.appendingPathComponent("\(SSHTargetProfile.sanitizeTargetID(targetID))_ed25519", isDirectory: false)
    }

    static func publicKeyURL(for targetID: String) -> URL {
        privateKeyURL(for: targetID).appendingPathExtension("pub")
    }

    static func ensureSupportDirectories() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: sshSupportDirectoryURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.createDirectory(at: keysDirectoryURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        _ = Darwin.chmod(sshSupportDirectoryURL.path, 0o700)
        _ = Darwin.chmod(keysDirectoryURL.path, 0o700)
        if !fm.fileExists(atPath: knownHostsURL.path) {
            fm.createFile(atPath: knownHostsURL.path, contents: Data(), attributes: [.posixPermissions: 0o600])
        }
        _ = Darwin.chmod(knownHostsURL.path, 0o600)
    }

    struct ScannedHostKey: Equatable, Sendable {
        let hostEntryLine: String
        let keyType: String
        let sha256Fingerprint: String
    }

    /// Queries the server's SSH public key via `/usr/bin/ssh-keyscan` and computes
    /// the OpenSSH `SHA256:...` fingerprint for explicit operator TOFU confirmation.
    static func scanHostKey(host: String, port: Int) async throws -> ScannedHostKey {
        try await Task.detached(priority: .userInitiated) {
            let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanHost.isEmpty, !cleanHost.hasPrefix("-") else {
                throw SSHGuestTransport.TransportError(code: .hostKeyRejected, message: "Invalid hostname '\(host)'.")
            }
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keyscan")
            proc.arguments = ["-T", "5", "-p", "\(port)", "-t", "ed25519,ecdsa,rsa", cleanHost]
            let outPipe = Pipe()
            let errPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = errPipe
            proc.standardInput = FileHandle.nullDevice
            try proc.run()
            let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()

            let stdoutText = String(data: outData, encoding: .utf8) ?? ""
            let lines = stdoutText
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty && !$0.hasPrefix("#") }
            guard let chosenLine = lines.first(where: { $0.contains("ssh-ed25519") }) ?? lines.first else {
                let errMsg = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                throw SSHGuestTransport.TransportError(
                    code: .sshTimeout,
                    message: errMsg.isEmpty ? "Unable to fetch SSH host key from \(cleanHost):\(port)." : errMsg
                )
            }
            let tokens = chosenLine.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard tokens.count >= 3, let keyBlob = Data(base64Encoded: tokens[2]) else {
                throw SSHGuestTransport.TransportError(code: .hostKeyRejected, message: "Malformed ssh-keyscan response.")
            }
            let digest = SHA256.hash(data: keyBlob)
            let b64 = Data(digest).base64EncodedString().replacingOccurrences(of: "=", with: "")
            return ScannedHostKey(
                hostEntryLine: chosenLine,
                keyType: tokens[1],
                sha256Fingerprint: "SHA256:\(b64)"
            )
        }.value
    }

    static func pinKnownHost(entryLine: String, host: String, port: Int) throws {
        try ensureSupportDirectories()
        let hostPrefix = port == 22 ? host : "[\(host)]:\(port)"
        let existing = (try? String(contentsOf: knownHostsURL, encoding: .utf8)) ?? ""
        var filteredLines = existing
            .components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .filter { line in
                let firstCol = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).first.map(String.init) ?? ""
                return firstCol != host && firstCol != hostPrefix
            }
        filteredLines.append(entryLine.trimmingCharacters(in: .whitespacesAndNewlines))
        let content = filteredLines.joined(separator: "\n") + "\n"
        try Data(content.utf8).write(to: knownHostsURL, options: .atomic)
        _ = Darwin.chmod(knownHostsURL.path, 0o600)
    }

    /// Generates a dedicated `0600` ED25519 key pair inside `<AppSupport>/ShermanSt/ssh/keys/`.
    @discardableResult
    static func ensureDedicatedED25519Key(targetID: String) async throws -> (privateKeyURL: URL, publicKeyContent: String) {
        try ensureSupportDirectories()
        let privURL = privateKeyURL(for: targetID)
        let pubURL = publicKeyURL(for: targetID)
        let fm = FileManager.default
        if fm.fileExists(atPath: privURL.path), fm.fileExists(atPath: pubURL.path),
           let pub = try? String(contentsOf: pubURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
           !pub.isEmpty {
            _ = Darwin.chmod(privURL.path, 0o600)
            return (privURL, pub)
        }

        if fm.fileExists(atPath: privURL.path) { try? fm.removeItem(at: privURL) }
        if fm.fileExists(atPath: pubURL.path) { try? fm.removeItem(at: pubURL) }

        return try await Task.detached(priority: .userInitiated) {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
            proc.arguments = [
                "-t", "ed25519",
                "-N", "",
                "-C", "sherman-st-\(SSHTargetProfile.sanitizeTargetID(targetID))",
                "-f", privURL.path
            ]
            proc.standardInput = FileHandle.nullDevice
            proc.standardOutput = Pipe()
            let errPipe = Pipe()
            proc.standardError = errPipe
            try proc.run()
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            guard proc.terminationStatus == 0,
                  let pub = try? String(contentsOf: pubURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
                  !pub.isEmpty else {
                let errText = String(data: errData, encoding: .utf8) ?? "ssh-keygen failed"
                throw SSHGuestTransport.TransportError(code: .authFailed, message: errText)
            }
            _ = Darwin.chmod(privURL.path, 0o600)
            _ = Darwin.chmod(pubURL.path, 0o644)
            return (privURL, pub)
        }.value
    }

    /// One-time public-key installer using a transient `0700` `SSH_ASKPASS` script
    /// (password is never saved to disk or logged, and temp directory is removed in `defer`).
    static func installPublicKeyViaOneTimePassword(
        profile: SSHTargetProfile,
        publicKeyContent: String,
        oneTimePassword: String?
    ) async throws {
        try ensureSupportDirectories()
        let pubTrimmed = publicKeyContent.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pubTrimmed.isEmpty else {
            throw SSHGuestTransport.TransportError(code: .authFailed, message: "Missing public key.")
        }

        let installScript = """
        sh -c 'set -eu
        mkdir -p "$HOME/.ssh" && chmod 0700 "$HOME/.ssh"
        TOUCH_FILE="$HOME/.ssh/authorized_keys"
        touch "$TOUCH_FILE" && chmod 0600 "$TOUCH_FILE"
        KEY_LINE="$(cat)"
        grep -qxF "$KEY_LINE" "$TOUCH_FILE" || printf "%s\\n" "$KEY_LINE" >> "$TOUCH_FILE"'
        """

        var args: [String] = [
            "-T",
            "-o", "RequestTTY=no",
            "-o", "RemoteCommand=none",
            "-o", "ControlMaster=no",
            "-o", "ControlPath=none",
            "-o", "ForwardAgent=no",
            "-o", "ForwardX11=no",
            "-o", "ClearAllForwardings=yes",
            "-o", "StrictHostKeyChecking=yes",
            "-o", "UserKnownHostsFile=\(knownHostsURL.path)",
            "-o", "ConnectTimeout=10",
            "-p", "\(profile.port)"
        ]

        var tempDir: URL?
        var envOverrides: [String: String]?

        if let oneTimePassword, !oneTimePassword.isEmpty {
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("shermanst-askpass-\(UUID().uuidString.lowercased())", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            tempDir = dir

            let fifoURL = dir.appendingPathComponent("secret.fifo", isDirectory: false)
            _ = fifoURL.path.withCString { Darwin.mkfifo($0, 0o600) }
            let helperURL = dir.appendingPathComponent("askpass.sh", isDirectory: false)
            let helperSource = "#!/bin/sh\nexec cat \(SSHGuestTransport.shellSingleQuote(fifoURL.path))\n"
            try Data(helperSource.utf8).write(to: helperURL, options: .atomic)
            _ = Darwin.chmod(helperURL.path, 0o700)

            DispatchQueue.global(qos: .userInitiated).async {
                let fd = Darwin.open(fifoURL.path, O_WRONLY)
                if fd >= 0 {
                    let data = Data((oneTimePassword + "\n").utf8)
                    _ = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, data.count) }
                    _ = Darwin.close(fd)
                }
            }

            args.append(contentsOf: ["-o", "BatchMode=no", "-o", "PubkeyAuthentication=no", "-o", "PreferredAuthentications=password,keyboard-interactive"])
            envOverrides = [
                "SSH_ASKPASS": helperURL.path,
                "SSH_ASKPASS_REQUIRE": "force",
                "DISPLAY": "shermanst-askpass:0"
            ]
        } else {
            args.append(contentsOf: ["-o", "BatchMode=yes"])
        }

        defer {
            if let tempDir {
                try? FileManager.default.removeItem(at: tempDir)
            }
        }

        args.append(contentsOf: ["--", profile.userAtHost, installScript])
        let result = try await SSHGuestTransport.runOneShotSSH(
            arguments: args,
            stdinData: Data((pubTrimmed + "\n").utf8),
            environmentOverrides: envOverrides
        )
        guard result.exitCode == 0 else {
            let classified = SSHGuestTransport.classifySSHFailure(stderr: result.stderr, exitCode: result.exitCode)
            throw SSHGuestTransport.TransportError(code: classified.code, message: classified.message)
        }
    }
}

/// Observable host manager owning saved Remote SSH targets, active `SSHGuestTransport`,
/// live `/proc` telemetry, and `CanonicalCommitAuthority` `TargetRootToken` lifecycle.
@MainActor
final class SSHGuestConnectionManager: ObservableObject {
    static let profilesDefaultsKey = "sshTargets.profiles.v1"
    static let selectedTargetDefaultsKey = "sshTargets.selectedTargetID.v1"

    @Published private(set) var profiles: [SSHTargetProfile] = []
    @Published var selectedTargetID: String? {
        didSet {
            if let selectedTargetID {
                defaults.set(selectedTargetID, forKey: Self.selectedTargetDefaultsKey)
            } else {
                defaults.removeObject(forKey: Self.selectedTargetDefaultsKey)
            }
        }
    }
    @Published private(set) var connectionState: SSHGuestConnectionState = .disconnected
    @Published private(set) var capabilities: GuestCapabilities = .none
    @Published private(set) var telemetry: SSHTargetTelemetrySnapshot?
    @Published private(set) var lastHelloMetadata: [String: AgentVMJSONValue] = [:]
    @Published private(set) var activeTransfer: BridgeTransferProgress?
    @Published private(set) var activeTargetRootToken: TargetRootToken?
    @Published var isOnboardingSheetPresented: Bool = false
    @Published var editingProfileForOnboarding: SSHTargetProfile? = nil

    private let defaults: UserDefaults
    private let authority: CanonicalCommitAuthority
    private let policyStore: SupervisedGUIPolicyStore
    private let activityLog: LocalActivityLog
    private var activeTransport: SSHGuestTransport?
    private var telemetryLoopTask: Task<Void, Never>?

    init(
        defaults: UserDefaults = .standard,
        authority: CanonicalCommitAuthority = CanonicalCommitAuthority(),
        policyStore: SupervisedGUIPolicyStore = .shared,
        activityLog: LocalActivityLog = LocalActivityLog()
    ) {
        self.defaults = defaults
        self.authority = authority
        self.policyStore = policyStore
        self.activityLog = activityLog
        loadProfiles()
    }

    var selectedProfile: SSHTargetProfile? {
        if let selectedTargetID, let match = profiles.first(where: { $0.id == selectedTargetID }) {
            return match
        }
        return profiles.first
    }

    var isConnected: Bool {
        connectionState.isConnected && activeTransport != nil
    }

    var currentTransport: SSHGuestTransport? {
        activeTransport
    }

    var displayPillLabel: String {
        if let target = selectedProfile {
            return "REMOTE SSH · \(target.alias)"
        }
        return "REMOTE SSH"
    }

    func saveProfile(_ profile: SSHTargetProfile, select: Bool = true) {
        if let idx = profiles.firstIndex(where: { $0.id == profile.id }) {
            profiles[idx] = profile
        } else {
            profiles.append(profile)
        }
        persistProfiles()
        if select || selectedTargetID == nil {
            selectedTargetID = profile.id
        }
    }

    func removeProfile(id: String) async {
        if selectedTargetID == id && isConnected {
            await disconnect()
        }
        profiles.removeAll { $0.id == id }
        persistProfiles()
        if selectedTargetID == id {
            selectedTargetID = profiles.first?.id
        }
    }

    func selectProfile(id: String) async {
        let changed = (selectedTargetID != id)
        if changed && isConnected {
            await disconnect()
        }
        selectedTargetID = id
    }

    func connectSelectedTarget() async {
        guard let target = selectedProfile else {
            connectionState = .error(code: .agentUnreachable, message: "No Remote SSH target selected. Add one first.")
            return
        }
        await connect(profile: target)
    }

    func connect(profile: SSHTargetProfile) async {
        if activeTransport != nil {
            await disconnect()
        }
        try? SSHHostKeyAndCredentialManager.ensureSupportDirectories()

        selectedTargetID = profile.id
        connectionState = .bootstrapping
        capabilities = .none
        telemetry = nil

        let knownHostsPath = SSHHostKeyAndCredentialManager.knownHostsURL.path
        let privKeyPath: String? = (profile.authMethod == .dedicatedKey)
            ? SSHHostKeyAndCredentialManager.privateKeyURL(for: profile.id).path
            : nil

        let transport = SSHGuestTransport(
            profile: profile,
            knownHostsPath: knownHostsPath,
            privateKeyPath: privKeyPath
        )

        do {
            let connectStart = CFAbsoluteTimeGetCurrent()
            let hello = try await transport.connectAndHandshake()
            let rttMs = max(0.1, (CFAbsoluteTimeGetCurrent() - connectStart) * 1000.0)
            let caps = await transport.capabilities

            let displayDims: ExecutionDisplaySize? = {
                if caps.screen,
                   let w = hello["logical_width"]?.intValue,
                   let h = hello["logical_height"]?.intValue,
                   w > 0, h > 0 {
                    return ExecutionDisplaySize(width: w, height: h)
                }
                return nil
            }()

            let token = authority.activateTargetRoot(
                mode: .remoteSSH,
                targetID: profile.id,
                displayDimensions: displayDims
            )
            self.activeTargetRootToken = token
            self.activeTransport = transport
            self.capabilities = caps
            self.lastHelloMetadata = hello
            self.connectionState = .connected

            var updated = profile
            updated.lastConnectedAt = Date()
            saveProfile(updated, select: false)

            if let telResp = try? await transport.dispatchRPC(method: "telemetry.snapshot", timeoutSeconds: 8),
               telResp.ok,
               let meta = telResp.metadata {
                self.telemetry = SSHTargetTelemetrySnapshot(metadata: meta, rttMs: rttMs)
            } else {
                self.telemetry = SSHTargetTelemetrySnapshot(metadata: hello, rttMs: rttMs)
            }

            activityLog.record(
                transport: .localUI,
                operation: "remote_ssh.connect",
                targetSummary: profile.userAtHost,
                outcome: .succeeded,
                detail: "Connected via hardened SSH stdio (screen=\(caps.screen), gui=\(caps.gui), cwd=\(hello["cwd"]?.stringValue ?? "~"))."
            )
            startTelemetryLoop()
        } catch let transportError as SSHGuestTransport.TransportError {
            await transport.disconnect()
            authority.retireCurrentTargetRoot(invalidatePendingApprovals: true)
            activeTargetRootToken = nil
            connectionState = .error(code: transportError.code, message: transportError.message)
            activityLog.record(
                transport: .localUI,
                operation: "remote_ssh.connect",
                targetSummary: profile.userAtHost,
                outcome: .failed,
                detail: transportError.localizedDescription
            )
        } catch {
            await transport.disconnect()
            authority.retireCurrentTargetRoot(invalidatePendingApprovals: true)
            activeTargetRootToken = nil
            connectionState = .error(code: .agentUnreachable, message: error.localizedDescription)
        }
    }

    func disconnect() async {
        telemetryLoopTask?.cancel()
        telemetryLoopTask = nil
        let targetDesc = selectedProfile?.userAtHost ?? "Remote SSH"
        if let transport = activeTransport {
            activeTransport = nil
            await transport.disconnect()
        }
        authority.retireCurrentTargetRoot(invalidatePendingApprovals: true)
        activeTargetRootToken = nil
        capabilities = .none
        telemetry = nil
        lastHelloMetadata = [:]
        activeTransfer = nil
        connectionState = .disconnected
        activityLog.record(
            transport: .localUI,
            operation: "remote_ssh.disconnect",
            targetSummary: targetDesc,
            outcome: .succeeded,
            detail: "Disconnected Remote SSH target and retired target root generation."
        )
    }

    func refreshTelemetryNow() async {
        guard let transport = activeTransport, isConnected else { return }
        let start = CFAbsoluteTimeGetCurrent()
        if let resp = try? await transport.dispatchRPC(method: "telemetry.snapshot", timeoutSeconds: 6),
           resp.ok,
           let meta = resp.metadata {
            let rtt = max(0.1, (CFAbsoluteTimeGetCurrent() - start) * 1000.0)
            telemetry = SSHTargetTelemetrySnapshot(metadata: meta, rttMs: rtt)
        }
    }

    func cancelRemoteOperation(operationID: String) async {
        await activeTransport?.sendCancel(operationID: operationID, reason: "kill-switch")
    }

    func openOnboarding(editing profile: SSHTargetProfile? = nil) {
        editingProfileForOnboarding = profile
        isOnboardingSheetPresented = true
    }

    func handleExecutionModeChanged(to mode: ExecutionTargetMode) async {
        if mode == .remoteSSH {
            if isConnected, let profile = selectedProfile {
                if activeTargetRootToken == nil || !(activeTargetRootToken.map { authority.isTargetRootActive($0) } ?? false) {
                    activeTargetRootToken = authority.activateTargetRoot(
                        mode: .remoteSSH,
                        targetID: profile.id,
                        displayDimensions: telemetry?.displaySize
                    )
                }
            } else if selectedProfile == nil {
                openOnboarding(editing: nil)
            } else if case .disconnected = connectionState {
                await connectSelectedTarget()
            }
        } else {
            authority.retireCurrentTargetRoot(invalidatePendingApprovals: true)
            activeTargetRootToken = nil
        }
    }

    func pushFileFromUI(localURL: URL, targetRelativePath: String) async throws -> AgentVMFileAckPayload {
        guard let transport = activeTransport, isConnected else {
            throw SSHGuestTransport.TransportError(
                code: .agentUnreachable,
                message: "Connect a Remote SSH target first before sending files."
            )
        }
        let data = try Data(contentsOf: localURL)
        let sha = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let transferID = UUID().uuidString.lowercased()
        let total = UInt64(data.count)
        defer { activeTransfer = nil }
        let ack = try await transport.pushBinaryData(
            data,
            transferID: transferID,
            targetPath: targetRelativePath,
            expectedSHA256: sha,
            onProgress: { [weak self] sent in
                Task { @MainActor [weak self] in
                    self?.activeTransfer = BridgeTransferProgress(
                        transferID: transferID,
                        direction: "push",
                        fileName: targetRelativePath,
                        bytesTransferred: sent,
                        totalBytes: total
                    )
                }
            }
        )
        activityLog.record(
            transport: .localUI,
            operation: "bridge.push_to_target",
            targetSummary: targetRelativePath,
            outcome: .succeeded,
            detail: "User sent \(data.count) bytes directly from Projects & Files (SHA-256 verified)."
        )
        return ack
    }

    func pullFileFromUI(targetRelativePath: String, destinationURL: URL) async throws -> Int {
        guard let transport = activeTransport, isConnected else {
            throw SSHGuestTransport.TransportError(
                code: .agentUnreachable,
                message: "Connect a Remote SSH target first before pulling files."
            )
        }
        let transferID = UUID().uuidString.lowercased()
        defer { activeTransfer = nil }
        let downloaded = try await transport.pullBinaryData(
            transferID: transferID,
            targetPath: targetRelativePath,
            onProgress: { [weak self] received, total in
                Task { @MainActor [weak self] in
                    self?.activeTransfer = BridgeTransferProgress(
                        transferID: transferID,
                        direction: "pull",
                        fileName: targetRelativePath,
                        bytesTransferred: received,
                        totalBytes: total ?? received
                    )
                }
            }
        )
        try downloaded.data.write(to: destinationURL, options: .atomic)
        activityLog.record(
            transport: .localUI,
            operation: "bridge.pull_from_target",
            targetSummary: targetRelativePath,
            outcome: .succeeded,
            detail: "User pulled \(downloaded.data.count) bytes directly to \(destinationURL.lastPathComponent) (SHA-256 verified)."
        )
        return downloaded.data.count
    }

    func updateTransferProgress(_ progress: BridgeTransferProgress?) {
        activeTransfer = progress
    }

    private func startTelemetryLoop() {
        telemetryLoopTask?.cancel()
        telemetryLoopTask = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled, self.isConnected {
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                if Task.isCancelled || !self.isConnected { break }
                await self.refreshTelemetryNow()
            }
        }
    }

    private func loadProfiles() {
        if let data = defaults.data(forKey: Self.profilesDefaultsKey),
           let decoded = try? JSONDecoder().decode([SSHTargetProfile].self, from: data) {
            profiles = decoded
        }
        selectedTargetID = defaults.string(forKey: Self.selectedTargetDefaultsKey) ?? profiles.first?.id
    }

    private func persistProfiles() {
        if let data = try? JSONEncoder().encode(profiles) {
            defaults.set(data, forKey: Self.profilesDefaultsKey)
        }
    }
}
