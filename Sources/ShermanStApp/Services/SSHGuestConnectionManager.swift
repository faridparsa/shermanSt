import AppKit
import CryptoKit
import Darwin
import Foundation
import ImageIO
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

    private static func runOneShotSSHWithOptionalPassword(
        profile: SSHTargetProfile,
        remoteCommand: String,
        stdinData: Data?,
        oneTimePassword: String?
    ) async throws -> (exitCode: Int32, stdout: String, stderr: String) {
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
            "-o", "UserKnownHostsFile=\"\(knownHostsURL.path)\"",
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

            let secretURL = dir.appendingPathComponent("secret.txt", isDirectory: false)
            let secretData = Data((oneTimePassword + "\n").utf8)
            try secretData.write(to: secretURL, options: .atomic)
            _ = Darwin.chmod(secretURL.path, 0o600)

            let helperURL = dir.appendingPathComponent("askpass.sh", isDirectory: false)
            let helperSource = "#!/bin/sh\nexec cat \(SSHGuestTransport.shellSingleQuote(secretURL.path))\n"
            try Data(helperSource.utf8).write(to: helperURL, options: .atomic)
            _ = Darwin.chmod(helperURL.path, 0o700)

            args.append(contentsOf: [
                "-o", "BatchMode=no",
                "-o", "PubkeyAuthentication=no",
                "-o", "NumberOfPasswordPrompts=1",
                "-o", "PreferredAuthentications=keyboard-interactive,password"
            ])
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
                let secretURL = tempDir.appendingPathComponent("secret.txt", isDirectory: false)
                if let attrs = try? FileManager.default.attributesOfItem(atPath: secretURL.path),
                   let size = attrs[.size] as? Int, size > 0 {
                    try? Data(repeating: 0, count: size).write(to: secretURL, options: .atomic)
                }
                try? FileManager.default.removeItem(at: tempDir)
            }
        }

        args.append(contentsOf: ["--", profile.userAtHost, remoteCommand])
        return try await SSHGuestTransport.runOneShotSSH(
            arguments: args,
            stdinData: stdinData,
            environmentOverrides: envOverrides
        )
    }

    /// One-time public-key installer using a transient `0700` `SSH_ASKPASS` script
    /// (password is never saved to disk or logged, and temp directory is removed in `defer`).
    /// Automatically supports both POSIX (Linux/macOS) and Windows 10/11 OpenSSH targets
    /// (writing both `%USERPROFILE%\.ssh\authorized_keys` and, for Administrator accounts,
    /// `C:\ProgramData\ssh\administrators_authorized_keys` with required `icacls` ACLs).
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

        let posixInstallScript = """
        sh -c 'set -eu
        mkdir -p "$HOME/.ssh" && chmod 0700 "$HOME/.ssh"
        TOUCH_FILE="$HOME/.ssh/authorized_keys"
        touch "$TOUCH_FILE" && chmod 0600 "$TOUCH_FILE"
        KEY_LINE="$(cat)"
        grep -qxF "$KEY_LINE" "$TOUCH_FILE" || printf "%s\\n" "$KEY_LINE" >> "$TOUCH_FILE"'
        """

        let posixResult = try await runOneShotSSHWithOptionalPassword(
            profile: profile,
            remoteCommand: posixInstallScript,
            stdinData: Data((pubTrimmed + "\n").utf8),
            oneTimePassword: oneTimePassword
        )
        if posixResult.exitCode == 0 {
            return
        }

        let posixClassified = SSHGuestTransport.classifySSHFailure(stderr: posixResult.stderr, exitCode: posixResult.exitCode)
        if posixClassified.code == .authFailed || posixClassified.code == .hostKeyRejected || posixClassified.code == .sshTimeout {
            throw SSHGuestTransport.TransportError(code: posixClassified.code, message: posixClassified.message)
        }

        // Fallback for Windows 10/11 OpenSSH targets where `sh` is unavailable.
        let keyLiteral = SSHGuestTransport.powershellSingleQuote(pubTrimmed)
        let winPs = """
        $ErrorActionPreference = 'Stop'
        $keyLine = \(keyLiteral)
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        function Add-KeyLine([string]$path) {
            $dir = Split-Path -Parent $path
            if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
            $existing = @()
            if (Test-Path -LiteralPath $path) { $existing = [IO.File]::ReadAllLines($path) }
            if ($existing -notcontains $keyLine) {
                $all = @($existing | Where-Object { $_ -ne '' }) + @($keyLine)
                [IO.File]::WriteAllText($path, ($all -join "`n") + "`n", $utf8NoBom)
            }
        }
        Add-KeyLine (Join-Path (Join-Path $env:USERPROFILE '.ssh') 'authorized_keys')
        $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
        if ($isAdmin) {
            $adminKeys = 'C:\\ProgramData\\ssh\\administrators_authorized_keys'
            try {
                Add-KeyLine $adminKeys
                & icacls.exe $adminKeys /inheritance:r /grant 'Administrators:F' /grant 'SYSTEM:F' | Out-Null
            } catch { }
        }
        Write-Output '__SHERMANST_KEY_INSTALLED__'
        """
        let winCmd = SSHGuestTransport.powershellEncodedCommand(winPs)
        let winResult = try await runOneShotSSHWithOptionalPassword(
            profile: profile,
            remoteCommand: winCmd,
            stdinData: nil,
            oneTimePassword: oneTimePassword
        )
        guard winResult.exitCode == 0 && winResult.stdout.contains("__SHERMANST_KEY_INSTALLED__") else {
            let classified = SSHGuestTransport.classifySSHFailure(stderr: winResult.stderr, exitCode: winResult.exitCode)
            throw SSHGuestTransport.TransportError(code: classified.code, message: classified.message)
        }
    }
}

private struct SSHManagedSession {
    let targetID: String
    var transport: SSHGuestTransport
    var connectionState: SSHGuestConnectionState = .bootstrapping
    var capabilities: GuestCapabilities = .none
    var telemetry: SSHTargetTelemetrySnapshot? = nil
    var lastHelloMetadata: [String: AgentVMJSONValue] = [:]
    var activeTargetRootToken: TargetRootToken? = nil
    var activeDesktopMode: RemoteDesktopSessionMode = .existingDesktop
    var displayBackend: RemoteDisplayBackend = .none
    var displayState: RemoteDisplayState = .headless
    var displayStateDetail: String? = nil
    var virtualDesktopAvailable: Bool = false
    var livePreviewImage: NSImage? = nil
    var livePreviewLogicalSize: CGSize = CGSize(width: 1440, height: 900)
    var livePreviewError: String? = nil
    var isBinaryVideoStreamActive: Bool = false
    var lastPushedVideoFrameAt: Date? = nil
    var telemetryLoopTask: Task<Void, Never>? = nil
    let h264Decoder = RemoteH264VideoDecoder()
}

/// Observable host manager owning saved Remote SSH targets, a concurrent pool
/// of active `SSHGuestTransport` sessions keyed by target ID, live telemetry,
/// and `CanonicalCommitAuthority` `TargetRootToken` lifecycle.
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
    @Published private(set) var isProvisioningGUITools: Bool = false
    @Published private(set) var guiToolsProvisionStatus: String? = nil
    @Published private(set) var needsSudoPasswordForGUITools: Bool = false
    @Published private(set) var needsSudoPasswordForDisplayWake: Bool = false
    @Published var oneTimeSudoPasswordInput: String = ""
    @Published var oneTimeAuthPasswordInput: String = ""
    @Published private(set) var isInstallingAuthKey: Bool = false
    @Published private(set) var activeDesktopMode: RemoteDesktopSessionMode = .existingDesktop
    @Published private(set) var displayBackend: RemoteDisplayBackend = .none
    @Published private(set) var displayState: RemoteDisplayState = .headless
    @Published private(set) var displayStateDetail: String? = nil
    @Published private(set) var virtualDesktopAvailable: Bool = false
    @Published private(set) var isSwitchingDisplayMode: Bool = false
    @Published private(set) var isWakingDisplay: Bool = false
    @Published private(set) var isWakingOnLAN: Bool = false
    @Published private(set) var wakeOnLANStatus: String? = nil
    @Published private(set) var isConnectingWaylandPortal: Bool = false
    @Published private(set) var isSettingUpUnattendedWayland: Bool = false
    @Published private(set) var needsSudoPasswordForWaylandSetup: Bool = false
    @Published private(set) var isInstallingYdotool: Bool = false
    @Published private(set) var needsSudoPasswordForYdotool: Bool = false
    @Published private(set) var isInstallingWtype: Bool = false
    @Published private(set) var needsSudoPasswordForWtype: Bool = false
    @Published private(set) var ydotooldRunning: Bool = false
    @Published private(set) var wtypeAvailable: Bool = false
    @Published private(set) var waylandPointerReady: Bool = false
    @Published private(set) var rotationDegrees: Int = 0
    @Published private(set) var isDismissingWindowsCurtain: Bool = false
    @Published private(set) var windowsCurtainStatusMessage: String? = nil
    @Published private(set) var isBinaryVideoStreamActive: Bool = false
    @Published private(set) var livePreviewImage: NSImage? = nil
    @Published private(set) var livePreviewLogicalSize: CGSize = CGSize(width: 1440, height: 900)
    @Published private(set) var livePreviewError: String? = nil
    @Published var isLivePreviewActive: Bool = true
    @Published var isDirectControlKeyboardFocused: Bool = false
    @Published private(set) var lastDirectInputSummary: String? = nil
    @Published var isOnboardingSheetPresented: Bool = false
    @Published var editingProfileForOnboarding: SSHTargetProfile? = nil
    @Published private(set) var connectedTargetIDs: Set<String> = []

    private let defaults: UserDefaults
    private let authority: CanonicalCommitAuthority
    private let policyStore: SupervisedGUIPolicyStore
    private let activityLog: LocalActivityLog
    private var sessionsByTargetID: [String: SSHManagedSession] = [:]
    private let transportPoolLock = NSLock()
    private nonisolated(unsafe) var pooledTransports: [String: SSHGuestTransport] = [:]
    private var activeTransport: SSHGuestTransport? {
        guard let id = resolvedSelectedProfileID() else { return nil }
        return sessionsByTargetID[id]?.transport
    }
    private var previewLoopTask: Task<Void, Never>?
    private var pendingPostInputRefreshTask: Task<Void, Never>?
    private var directInputQueueTask: Task<Void, Never>?
    private var isCapturingPreviewFrame: Bool = false
    private var lastPushedVideoFrameAt: Date? = nil
    private let h264Decoder = RemoteH264VideoDecoder()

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

    var isWindowsTarget: Bool {
        if displayBackend.isWindows { return true }
        if lastHelloMetadata["platform"]?.stringValue?.lowercased() == "windows" { return true }
        if lastHelloMetadata["os"]?.stringValue?.lowercased().contains("windows") == true { return true }
        return false
    }

    func isProfileWindows(_ profile: SSHTargetProfile) -> Bool {
        if let session = sessionsByTargetID[profile.id] {
            if session.displayBackend.isWindows { return true }
            if session.lastHelloMetadata["platform"]?.stringValue?.lowercased() == "windows" { return true }
            if session.lastHelloMetadata["os"]?.stringValue?.lowercased().contains("windows") == true { return true }
        }
        return profile.alias.lowercased().contains("windows")
    }

    var isConnected: Bool {
        guard let id = resolvedSelectedProfileID(),
              let session = sessionsByTargetID[id] else {
            return false
        }
        return session.connectionState.isConnected
    }

    var currentTransport: SSHGuestTransport? {
        activeTransport
    }

    func profile(forTargetID rawID: String) -> SSHTargetProfile? {
        let lower = rawID.lowercased()
        return profiles.first {
            $0.id.lowercased() == lower ||
            SSHTargetProfile.sanitizeTargetID($0.id).lowercased() == lower ||
            ConnectionID.sanitizeInstanceKey($0.id).lowercased() == lower
        }
    }

    func resolvedSelectedProfileID() -> String? {
        selectedTargetID ?? profiles.first?.id
    }

    func transport(forTargetID rawID: String) -> SSHGuestTransport? {
        if let profile = profile(forTargetID: rawID),
           let session = sessionsByTargetID[profile.id],
           session.connectionState.isConnected {
            return session.transport
        }
        let lower = rawID.lowercased()
        if let direct = sessionsByTargetID.first(where: {
            $0.key.lowercased() == lower && $0.value.connectionState.isConnected
        }) {
            return direct.value.transport
        }
        return transportPoolLock.withLock { pooledTransports[lower] }
    }

    func isTargetConnected(_ rawID: String) -> Bool {
        transport(forTargetID: rawID) != nil
    }

    func sessionMetadata(forTargetID rawID: String) -> [String: AgentVMJSONValue]? {
        if let profile = profile(forTargetID: rawID),
           let session = sessionsByTargetID[profile.id],
           session.connectionState.isConnected {
            return session.lastHelloMetadata
        }
        return nil
    }

    func sessionCapabilities(forTargetID rawID: String) -> GuestCapabilities? {
        if let profile = profile(forTargetID: rawID),
           let session = sessionsByTargetID[profile.id],
           session.connectionState.isConnected {
            return session.capabilities
        }
        return nil
    }

    func ensureConnected(targetID rawID: String) async throws -> SSHGuestTransport {
        if let existing = transport(forTargetID: rawID) {
            return existing
        }
        guard let profile = profile(forTargetID: rawID) else {
            throw SSHGuestTransport.TransportError(
                code: .agentUnreachable,
                message: "No saved SSH target profile matches '\(rawID)'."
            )
        }
        await connect(profile: profile, focusInUI: false)
        if let connected = transport(forTargetID: profile.id) {
            return connected
        }
        throw SSHGuestTransport.TransportError(
            code: .agentUnreachable,
            message: "Unable to connect SSH target '\(profile.alias)' (\(profile.userAtHost))."
        )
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
        if isTargetConnected(id) {
            await disconnect(targetID: id)
        }
        profiles.removeAll { $0.id == id }
        persistProfiles()
        if selectedTargetID == id {
            selectedTargetID = profiles.first?.id
            syncUIStateFromSelectedSession()
        }
    }

    func selectProfile(id: String) async {
        guard selectedTargetID != id else { return }
        stopLivePreviewLoop()
        selectedTargetID = id
        syncUIStateFromSelectedSession()
        if isConnected && capabilities.screen && displayState == .active && isLivePreviewActive {
            startLivePreviewLoop()
        }
    }

    func updateProfileDesktopSettings(
        id: String,
        preferredMode: RemoteDesktopSessionMode? = nil,
        virtualResolution: RemoteDesktopResolutionPreset? = nil
    ) {
        guard let idx = profiles.firstIndex(where: { $0.id == id }) else { return }
        var updated = profiles[idx]
        if let preferredMode {
            updated.preferredDesktopMode = preferredMode
        }
        if let virtualResolution {
            updated.virtualDesktopResolution = virtualResolution
        }
        profiles[idx] = updated
        persistProfiles()
    }

    func connectSelectedTarget() async {
        guard let target = selectedProfile else {
            connectionState = .error(code: .agentUnreachable, message: "No Remote SSH target selected. Add one first.")
            return
        }
        await connect(profile: target)
    }

    func installDedicatedKeyAndConnect(profile: SSHTargetProfile, oneTimePassword: String) async {
        let secret = oneTimePassword
        oneTimeAuthPasswordInput = ""
        guard !secret.isEmpty else {
            connectionState = .error(code: .authFailed, message: "Enter the remote login password once to install Sherman St's SSH key.")
            return
        }
        isInstallingAuthKey = true
        connectionState = .connecting
        defer { isInstallingAuthKey = false }
        do {
            let keyPair = try await SSHHostKeyAndCredentialManager.ensureDedicatedED25519Key(targetID: profile.id)
            try await SSHHostKeyAndCredentialManager.installPublicKeyViaOneTimePassword(
                profile: profile,
                publicKeyContent: keyPair.publicKeyContent,
                oneTimePassword: secret
            )
            await connect(profile: profile)
        } catch let transportError as SSHGuestTransport.TransportError {
            connectionState = .error(code: transportError.code, message: transportError.message)
        } catch {
            connectionState = .error(code: .authFailed, message: error.localizedDescription)
        }
    }

    func wakeOnLANAndConnect(profile: SSHTargetProfile) async {
        guard !isWakingOnLAN else { return }
        let effectiveProfile = profiles.first(where: { $0.id == profile.id }) ?? profile
        guard let mac = effectiveProfile.macAddress.flatMap({ WakeOnLANService.normalizeMACAddress($0) }) else {
            wakeOnLANStatus = "No saved MAC address yet. Connect once while awake so Sherman St can learn it automatically."
            return
        }

        isWakingOnLAN = true
        wakeOnLANStatus = "Sending Wake-on-LAN magic packet to \(mac)..."
        defer { isWakingOnLAN = false }

        do {
            try await WakeOnLANService.sendMagicPacket(macAddress: mac)
            activityLog.record(
                transport: .localUI,
                operation: "remote_ssh.wake_on_lan",
                targetSummary: effectiveProfile.userAtHost,
                outcome: .succeeded,
                detail: "Broadcast Wake-on-LAN magic packet for \(mac) across local subnet broadcast targets."
            )
        } catch {
            wakeOnLANStatus = "Wake-on-LAN failed: \(error.localizedDescription)"
            return
        }

        let targetName = effectiveProfile.alias.isEmpty ? effectiveProfile.userAtHost : effectiveProfile.alias
        let retryDelaysSeconds: [UInt64] = [4, 5, 6]
        for (idx, delay) in retryDelaysSeconds.enumerated() {
            wakeOnLANStatus = "Magic packet sent (\(mac)). Waiting \(delay)s for \(targetName) to wake (attempt \(idx + 1)/\(retryDelaysSeconds.count))..."
            try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
            await connect(profile: effectiveProfile)
            if isConnected {
                wakeOnLANStatus = nil
                if displayState != .active {
                    await wakeExistingDisplay(unlockSessionWithSudo: false)
                }
                return
            }
            // Send one more magic packet before retrying in case the NIC missed the first UDP broadcast.
            try? await WakeOnLANService.sendMagicPacket(macAddress: mac)
        }

        wakeOnLANStatus = "Sent Wake-on-LAN to \(mac), but \(targetName) did not respond on SSH yet. Ensure \"Wake for network access\" is enabled and the Mac is on AC power (or lid open)."
    }

    func connect(profile: SSHTargetProfile, focusInUI: Bool = true) async {
        let effectiveProfile = profiles.first(where: { $0.id == profile.id }) ?? profile
        if sessionsByTargetID[effectiveProfile.id] != nil {
            await disconnect(targetID: effectiveProfile.id)
        }
        try? SSHHostKeyAndCredentialManager.ensureSupportDirectories()

        if focusInUI || selectedTargetID == nil {
            selectedTargetID = effectiveProfile.id
        }
        let isFocused = (resolvedSelectedProfileID() == effectiveProfile.id)
        if isFocused {
            connectionState = .bootstrapping
            capabilities = .none
            telemetry = nil
            livePreviewImage = nil
            livePreviewError = nil
            h264Decoder.reset()
        }

        let knownHostsPath = SSHHostKeyAndCredentialManager.knownHostsURL.path
        let privKeyPath: String? = (effectiveProfile.authMethod == .dedicatedKey)
            ? SSHHostKeyAndCredentialManager.privateKeyURL(for: effectiveProfile.id).path
            : nil

        let transport = SSHGuestTransport(
            profile: effectiveProfile,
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
                targetID: effectiveProfile.id,
                displayDimensions: displayDims
            )
            let targetID = effectiveProfile.id
            var session = SSHManagedSession(targetID: targetID, transport: transport)
            session.connectionState = .connected
            session.capabilities = caps
            session.lastHelloMetadata = hello
            session.activeTargetRootToken = token
            sessionsByTargetID[targetID] = session
            syncConnectedPoolSnapshot()

            let sessionDecoder = session.h264Decoder
            transport.setVideoFrameHandler { [weak self] logicalW, logicalH, _, frameData in
                let decodedImage: CGImage?
                if RemoteH264VideoDecoder.isH264Packet(frameData) {
                    decodedImage = sessionDecoder.decodeFrame(packet: frameData)
                } else if let src = CGImageSourceCreateWithData(frameData as CFData, nil) {
                    decodedImage = CGImageSourceCreateImageAtIndex(src, 0, nil)
                } else {
                    decodedImage = nil
                }
                guard let cgImage = decodedImage else { return }
                Task { @MainActor [weak self] in
                    guard let self,
                          var pooled = self.sessionsByTargetID[targetID],
                          pooled.connectionState.isConnected else { return }
                    let img = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
                    if logicalW > 0, logicalH > 0 {
                        pooled.livePreviewLogicalSize = CGSize(width: logicalW, height: logicalH)
                    }
                    pooled.livePreviewImage = img
                    pooled.livePreviewError = nil
                    pooled.isBinaryVideoStreamActive = true
                    pooled.lastPushedVideoFrameAt = Date()
                    self.sessionsByTargetID[targetID] = pooled

                    if self.resolvedSelectedProfileID() == targetID, self.isLivePreviewActive {
                        if logicalW > 0, logicalH > 0 {
                            self.livePreviewLogicalSize = CGSize(width: logicalW, height: logicalH)
                        }
                        self.livePreviewImage = img
                        self.livePreviewError = nil
                        self.isBinaryVideoStreamActive = true
                        self.lastPushedVideoFrameAt = pooled.lastPushedVideoFrameAt
                    }
                }
            }

            syncSessionDisplayMetadata(targetID: targetID, from: hello)
            if resolvedSelectedProfileID() == targetID {
                syncUIStateFromSelectedSession()
                self.wakeOnLANStatus = nil
            }

            var updated = profiles.first(where: { $0.id == effectiveProfile.id }) ?? effectiveProfile
            updated.lastConnectedAt = Date()
            if let rawMAC = hello["mac_address"]?.stringValue,
               let normalizedMAC = WakeOnLANService.normalizeMACAddress(rawMAC) {
                updated.macAddress = normalizedMAC
            } else if let arpMAC = await WakeOnLANService.lookupMACAddressInARP(host: effectiveProfile.host) {
                updated.macAddress = arpMAC
            } else if let existingMAC = updated.macAddress,
                      WakeOnLANService.normalizeMACAddress(existingMAC) == nil {
                updated.macAddress = nil
            }
            saveProfile(updated, select: false)

            if let telResp = try? await transport.dispatchRPC(method: "telemetry.snapshot", timeoutSeconds: 8),
               telResp.ok,
               let meta = telResp.metadata {
                let snap = SSHTargetTelemetrySnapshot(metadata: meta, rttMs: rttMs)
                sessionsByTargetID[targetID]?.telemetry = snap
                syncSessionDisplayMetadata(targetID: targetID, from: meta)
            } else {
                sessionsByTargetID[targetID]?.telemetry = SSHTargetTelemetrySnapshot(metadata: hello, rttMs: rttMs)
            }
            if resolvedSelectedProfileID() == targetID {
                syncUIStateFromSelectedSession()
            }

            activityLog.record(
                transport: .localUI,
                operation: "remote_ssh.connect",
                targetSummary: effectiveProfile.userAtHost,
                outcome: .succeeded,
                detail: "Connected via hardened SSH stdio (backend=\(displayBackend.rawValue), state=\(displayState.rawValue), screen=\(caps.screen), gui=\(caps.gui), cwd=\(hello["cwd"]?.stringValue ?? "~"))."
            )
            startTelemetryLoop(for: targetID)

            if resolvedSelectedProfileID() == targetID {
                let desiredMode = (profiles.first(where: { $0.id == effectiveProfile.id }) ?? effectiveProfile).preferredDesktopMode
                if desiredMode != activeDesktopMode && (desiredMode != .virtualDesktop || virtualDesktopAvailable) {
                    Task { @MainActor [weak self] in
                        await self?.switchDesktopMode(to: desiredMode, persistAsDefault: false)
                    }
                } else {
                    if caps.screen && displayState == .active && isLivePreviewActive {
                        startLivePreviewLoop()
                    }
                    let hasActiveDisplay = (hello["has_display"]?.boolValue ?? false) || (self.telemetry?.hasDisplay ?? false)
                    let isMacOSTarget = displayBackend.isMacOS || (hello["platform"]?.stringValue == "macos")
                    if isMacOSTarget && displayState == .lockedOrBlanked && (hello["screen_recording_granted"]?.boolValue == true) {
                        Task { @MainActor [weak self] in
                            await self?.wakeExistingDisplay(unlockSessionWithSudo: false)
                        }
                    } else if hasActiveDisplay && displayBackend != .waylandPortal && !displayBackend.isWindows && !isMacOSTarget && displayState == .active && (!caps.screen || !caps.gui) {
                        Task { @MainActor [weak self] in
                            await self?.installMissingGUITools(sudoPassword: nil, includeVirtualDesktop: false)
                        }
                    }
                }
            }
        } catch let transportError as SSHGuestTransport.TransportError {
            await transport.disconnect()
            sessionsByTargetID.removeValue(forKey: effectiveProfile.id)
            syncConnectedPoolSnapshot()
            if resolvedSelectedProfileID() == effectiveProfile.id {
                authority.retireCurrentTargetRoot(invalidatePendingApprovals: true)
                activeTargetRootToken = nil
                connectionState = .error(code: transportError.code, message: transportError.message)
            }
            activityLog.record(
                transport: .localUI,
                operation: "remote_ssh.connect",
                targetSummary: profile.userAtHost,
                outcome: .failed,
                detail: transportError.localizedDescription
            )
        } catch {
            await transport.disconnect()
            sessionsByTargetID.removeValue(forKey: effectiveProfile.id)
            syncConnectedPoolSnapshot()
            if resolvedSelectedProfileID() == effectiveProfile.id {
                authority.retireCurrentTargetRoot(invalidatePendingApprovals: true)
                activeTargetRootToken = nil
                connectionState = .error(code: .agentUnreachable, message: error.localizedDescription)
            }
        }
    }

    func disconnect(targetID: String? = nil) async {
        guard let resolvedID = targetID ?? resolvedSelectedProfileID() else {
            return
        }
        ScopedPortForwardingManager.shared.closeAll(forTargetKey: resolvedID)
        let isFocused = (resolvedSelectedProfileID() == resolvedID)
        if isFocused {
            stopLivePreviewLoop()
            pendingPostInputRefreshTask?.cancel()
            pendingPostInputRefreshTask = nil
            directInputQueueTask?.cancel()
            directInputQueueTask = nil
        }

        let targetDesc = profiles.first(where: { $0.id == resolvedID })?.userAtHost ?? resolvedID
        if var removed = sessionsByTargetID.removeValue(forKey: resolvedID) {
            removed.telemetryLoopTask?.cancel()
            removed.telemetryLoopTask = nil
            removed.h264Decoder.reset()
            syncConnectedPoolSnapshot()
            await removed.transport.disconnect()
        } else {
            syncConnectedPoolSnapshot()
        }

        if isFocused {
            authority.retireCurrentTargetRoot(invalidatePendingApprovals: true)
            activeTargetRootToken = nil
            capabilities = .none
            telemetry = nil
            lastHelloMetadata = [:]
            activeTransfer = nil
            isProvisioningGUITools = false
            guiToolsProvisionStatus = nil
            needsSudoPasswordForGUITools = false
            needsSudoPasswordForDisplayWake = false
            oneTimeSudoPasswordInput = ""
            activeDesktopMode = .existingDesktop
            displayBackend = .none
            displayState = .headless
            displayStateDetail = nil
            virtualDesktopAvailable = false
            isSwitchingDisplayMode = false
            isWakingDisplay = false
            isConnectingWaylandPortal = false
            isSettingUpUnattendedWayland = false
            needsSudoPasswordForWaylandSetup = false
            isBinaryVideoStreamActive = false
            lastPushedVideoFrameAt = nil
            h264Decoder.reset()
            livePreviewImage = nil
            livePreviewLogicalSize = CGSize(width: 1440, height: 900)
            livePreviewError = nil
            isDirectControlKeyboardFocused = false
            lastDirectInputSummary = nil
            connectionState = .disconnected
        }

        activityLog.record(
            transport: .localUI,
            operation: "remote_ssh.disconnect",
            targetSummary: targetDesc,
            outcome: .succeeded,
            detail: "Disconnected Remote SSH target and retired target root generation."
        )
    }

    func disconnectAll() async {
        for id in Array(sessionsByTargetID.keys) {
            await disconnect(targetID: id)
        }
    }

    private func syncConnectedPoolSnapshot() {
        var ids = Set<String>()
        var pool: [String: SSHGuestTransport] = [:]
        for (id, entry) in sessionsByTargetID where entry.connectionState.isConnected {
            ids.insert(id)
            pool[id] = entry.transport
            pool[id.lowercased()] = entry.transport
            pool[SSHTargetProfile.sanitizeTargetID(id).lowercased()] = entry.transport
            pool[ConnectionID.sanitizeInstanceKey(id).lowercased()] = entry.transport
        }
        connectedTargetIDs = ids
        transportPoolLock.withLock {
            pooledTransports = pool
        }
    }

    private func syncUIStateFromSelectedSession() {
        guard let id = resolvedSelectedProfileID(), let s = sessionsByTargetID[id] else {
            connectionState = .disconnected
            capabilities = .none
            telemetry = nil
            lastHelloMetadata = [:]
            activeTargetRootToken = nil
            activeDesktopMode = .existingDesktop
            displayBackend = .none
            displayState = .headless
            displayStateDetail = nil
            virtualDesktopAvailable = false
            isBinaryVideoStreamActive = false
            lastPushedVideoFrameAt = nil
            livePreviewImage = nil
            livePreviewLogicalSize = CGSize(width: 1440, height: 900)
            livePreviewError = nil
            return
        }
        connectionState = s.connectionState
        capabilities = s.capabilities
        telemetry = s.telemetry
        lastHelloMetadata = s.lastHelloMetadata
        activeTargetRootToken = s.activeTargetRootToken
        activeDesktopMode = s.activeDesktopMode
        displayBackend = s.displayBackend
        displayState = s.displayState
        displayStateDetail = s.displayStateDetail
        virtualDesktopAvailable = s.virtualDesktopAvailable
        isBinaryVideoStreamActive = s.isBinaryVideoStreamActive
        lastPushedVideoFrameAt = s.lastPushedVideoFrameAt
        livePreviewImage = s.livePreviewImage
        livePreviewLogicalSize = s.livePreviewLogicalSize
        livePreviewError = s.livePreviewError
    }

    func refreshTelemetryNow(targetID: String? = nil) async {
        guard let id = targetID ?? resolvedSelectedProfileID(),
              let session = sessionsByTargetID[id],
              session.connectionState.isConnected else { return }
        let transport = session.transport
        let start = CFAbsoluteTimeGetCurrent()
        if let resp = try? await transport.dispatchRPC(method: "telemetry.snapshot", timeoutSeconds: 6),
           resp.ok,
           let meta = resp.metadata {
            let rtt = max(0.1, (CFAbsoluteTimeGetCurrent() - start) * 1000.0)
            let snap = SSHTargetTelemetrySnapshot(metadata: meta, rttMs: rtt)
            sessionsByTargetID[id]?.telemetry = snap
            syncSessionDisplayMetadata(targetID: id, from: meta)
            if resolvedSelectedProfileID() == id {
                telemetry = snap
                syncDisplayMetadata(from: meta)
                if capabilities.screen && displayState == .active && isLivePreviewActive && previewLoopTask == nil {
                    startLivePreviewLoop()
                } else if displayState != .active {
                    stopLivePreviewLoop()
                }
            }
        }
    }

    func refreshCapabilitiesNow(autoProvisionIfNeeded: Bool = true) async {
        guard let transport = activeTransport, isConnected else { return }
        if let resp = try? await transport.dispatchRPC(method: "status", timeoutSeconds: 8),
           resp.ok,
           let meta = resp.metadata {
            applyUpdatedHelloMetadata(meta, on: transport)
            await refreshTelemetryNow()
            let hasActiveDisplay = (meta["has_display"]?.boolValue ?? false) || (telemetry?.hasDisplay ?? false)
            let isMacOSTarget = displayBackend.isMacOS || (meta["platform"]?.stringValue == "macos")
            if autoProvisionIfNeeded && hasActiveDisplay && displayBackend != .waylandPortal && !displayBackend.isWindows && !isMacOSTarget && displayState == .active && (!capabilities.screen || !capabilities.gui) && !isProvisioningGUITools {
                await installMissingGUITools(sudoPassword: nil, includeVirtualDesktop: activeDesktopMode == .virtualDesktop)
            }
        }
    }

    func switchDesktopMode(to mode: RemoteDesktopSessionMode, persistAsDefault: Bool = false) async {
        guard let transport = activeTransport, isConnected, !isSwitchingDisplayMode else { return }
        isSwitchingDisplayMode = true
        livePreviewError = nil
        needsSudoPasswordForDisplayWake = false
        defer { isSwitchingDisplayMode = false }

        let preset = selectedProfile?.virtualDesktopResolution ?? .wxga900
        let args: [String: AgentVMJSONValue] = [
            "mode": .string(mode.rawValue),
            "width": .int(preset.width),
            "height": .int(preset.height)
        ]
        do {
            var resp = try await transport.dispatchRPC(
                method: "display.set_mode",
                arguments: args,
                timeoutSeconds: 25
            )
            if !resp.ok,
               mode == .virtualDesktop,
               (resp.errorMessage ?? "").contains("VIRTUAL_DESKTOP_TOOLS_MISSING") {
                isSwitchingDisplayMode = false
                await installMissingGUITools(sudoPassword: nil, includeVirtualDesktop: true)
                if !needsSudoPasswordForGUITools && guiToolsProvisionStatus == nil {
                    isSwitchingDisplayMode = true
                    resp = try await transport.dispatchRPC(
                        method: "display.set_mode",
                        arguments: args,
                        timeoutSeconds: 25
                    )
                } else {
                    return
                }
            }
            if let meta = resp.metadata {
                applyUpdatedHelloMetadata(meta, on: transport)
                let dims: ExecutionDisplaySize? = {
                    if let w = meta["logical_width"]?.intValue, let h = meta["logical_height"]?.intValue, w > 0, h > 0 {
                        return ExecutionDisplaySize(width: w, height: h)
                    }
                    return nil
                }()
                _ = authority.bumpDisplayGeneration(dimensions: dims)
            }
            if resp.ok {
                if persistAsDefault, let id = selectedProfile?.id {
                    updateProfileDesktopSettings(id: id, preferredMode: mode)
                }
                await refreshTelemetryNow()
                livePreviewImage = nil
                if capabilities.screen && displayState == .active && isLivePreviewActive {
                    startLivePreviewLoop()
                } else {
                    stopLivePreviewLoop()
                }
                activityLog.record(
                    transport: .localUI,
                    operation: "remote_ssh.switch_desktop_mode",
                    targetSummary: selectedProfile?.userAtHost ?? "Remote SSH",
                    outcome: .succeeded,
                    detail: "Switched desktop mode to \(mode.rawValue) (backend=\(displayBackend.rawValue), state=\(displayState.rawValue))."
                )
            } else {
                livePreviewError = resp.errorMessage ?? "Unable to switch desktop mode to \(mode.shortLabel)."
                activityLog.record(
                    transport: .localUI,
                    operation: "remote_ssh.switch_desktop_mode",
                    targetSummary: selectedProfile?.userAtHost ?? "Remote SSH",
                    outcome: .failed,
                    detail: livePreviewError ?? "Failed to switch desktop mode."
                )
            }
        } catch {
            livePreviewError = error.localizedDescription
        }
    }

    func stopVirtualDesktop() async {
        guard let transport = activeTransport, isConnected, !isSwitchingDisplayMode else { return }
        isSwitchingDisplayMode = true
        defer { isSwitchingDisplayMode = false }
        do {
            let resp = try await transport.dispatchRPC(method: "display.stop_virtual", timeoutSeconds: 15)
            if let meta = resp.metadata {
                applyUpdatedHelloMetadata(meta, on: transport)
                _ = authority.bumpDisplayGeneration(dimensions: telemetry?.displaySize)
            }
            await refreshTelemetryNow()
            livePreviewImage = nil
            activityLog.record(
                transport: .localUI,
                operation: "remote_ssh.stop_virtual_desktop",
                targetSummary: selectedProfile?.userAtHost ?? "Remote SSH",
                outcome: resp.ok ? .succeeded : .failed,
                detail: resp.text ?? resp.errorMessage ?? "Stopped managed virtual desktop."
            )
        } catch {
            livePreviewError = error.localizedDescription
        }
    }

    func wakeExistingDisplay(unlockSessionWithSudo: Bool = false, sudoPassword: String? = nil) async {
        guard let transport = activeTransport, isConnected, !isWakingDisplay else { return }
        let secret = sudoPassword?.isEmpty == false ? sudoPassword : nil
        oneTimeSudoPasswordInput = ""
        isWakingDisplay = true
        needsSudoPasswordForDisplayWake = false
        livePreviewError = nil
        defer { isWakingDisplay = false }

        var args: [String: AgentVMJSONValue] = [
            "unlock_session_with_sudo": .bool(unlockSessionWithSudo)
        ]
        if let secret {
            args["sudo_password"] = .string(secret)
        }
        do {
            let resp = try await transport.dispatchRPC(
                method: "display.wake",
                arguments: args,
                timeoutSeconds: 20
            )
            if let meta = resp.metadata {
                applyUpdatedHelloMetadata(meta, on: transport)
            }
            await refreshTelemetryNow()
            if resp.ok {
                needsSudoPasswordForDisplayWake = false
                if capabilities.screen && displayState == .active && isLivePreviewActive {
                    startLivePreviewLoop()
                }
                activityLog.record(
                    transport: .localUI,
                    operation: "remote_ssh.wake_display",
                    targetSummary: selectedProfile?.userAtHost ?? "Remote SSH",
                    outcome: .succeeded,
                    detail: resp.text ?? "Woke remote display."
                )
            } else {
                let err = resp.errorMessage ?? "Unable to wake remote display."
                if err.contains("SUDO_PASSWORD_REQUIRED") {
                    needsSudoPasswordForDisplayWake = true
                }
                livePreviewError = err
                activityLog.record(
                    transport: .localUI,
                    operation: "remote_ssh.wake_display",
                    targetSummary: selectedProfile?.userAtHost ?? "Remote SSH",
                    outcome: .failed,
                    detail: err
                )
            }
        } catch {
            livePreviewError = error.localizedDescription
        }
    }

    func installMissingGUITools(sudoPassword: String? = nil, includeVirtualDesktop: Bool = false) async {
        guard let transport = activeTransport, isConnected, !isProvisioningGUITools else { return }
        let secret = sudoPassword?.isEmpty == false ? sudoPassword : nil
        oneTimeSudoPasswordInput = ""
        isProvisioningGUITools = true
        needsSudoPasswordForGUITools = false
        guiToolsProvisionStatus = includeVirtualDesktop
            ? "Installing Virtual Desktop & GUI tools (Xvfb, openbox, scrot, xdotool, xclip)…"
            : "Installing GUI tools (scrot, xdotool, xclip, imagemagick)…"
        defer { isProvisioningGUITools = false }

        var args: [String: AgentVMJSONValue] = [
            "include_virtual_desktop": .bool(includeVirtualDesktop)
        ]
        if let secret {
            args["sudo_password"] = .string(secret)
        }
        do {
            let resp = try await transport.dispatchRPC(
                method: "gui.install_tools",
                arguments: args,
                timeoutSeconds: 180
            )
            if let meta = resp.metadata {
                applyUpdatedHelloMetadata(meta, on: transport)
            }
            if resp.ok {
                guiToolsProvisionStatus = nil
                needsSudoPasswordForGUITools = false
                await refreshTelemetryNow()
                activityLog.record(
                    transport: .localUI,
                    operation: "remote_ssh.install_gui_tools",
                    targetSummary: selectedProfile?.userAtHost ?? "Remote SSH",
                    outcome: .succeeded,
                    detail: resp.text ?? "Installed GUI tools."
                )
            } else {
                let err = resp.errorMessage ?? "Failed to install GUI tools."
                if err.contains("SUDO_PASSWORD_REQUIRED") {
                    needsSudoPasswordForGUITools = true
                    guiToolsProvisionStatus = "Remote host requires a one-time sudo password to install GUI tools."
                } else {
                    guiToolsProvisionStatus = err
                }
                activityLog.record(
                    transport: .localUI,
                    operation: "remote_ssh.install_gui_tools",
                    targetSummary: selectedProfile?.userAtHost ?? "Remote SSH",
                    outcome: .failed,
                    detail: err
                )
            }
        } catch {
            guiToolsProvisionStatus = error.localizedDescription
        }
    }

    private func syncSessionDisplayMetadata(targetID: String, from meta: [String: AgentVMJSONValue]) {
        guard var session = sessionsByTargetID[targetID] else { return }
        let hasDisplay = meta["has_display"]?.boolValue ?? false
        if let backendStr = meta["display_backend"]?.stringValue,
           let parsed = RemoteDisplayBackend(rawValue: backendStr) {
            session.displayBackend = parsed
        } else {
            session.displayBackend = hasDisplay ? .x11 : .none
        }
        if let stateStr = meta["display_state"]?.stringValue,
           let parsed = RemoteDisplayState(rawValue: stateStr) {
            session.displayState = parsed
        } else {
            session.displayState = hasDisplay ? .active : .headless
        }
        session.displayStateDetail = meta["display_state_detail"]?.stringValue
        if let modeStr = meta["active_desktop_mode"]?.stringValue,
           let parsed = RemoteDesktopSessionMode(rawValue: modeStr) {
            session.activeDesktopMode = parsed
        } else {
            session.activeDesktopMode = session.displayBackend.isVirtual ? .virtualDesktop : .existingDesktop
        }
        session.virtualDesktopAvailable = meta["virtual_desktop_available"]?.boolValue ?? false
        if let w = meta["logical_width"]?.intValue,
           let h = meta["logical_height"]?.intValue,
           w > 0, h > 0 {
            session.livePreviewLogicalSize = CGSize(width: w, height: h)
        }
        sessionsByTargetID[targetID] = session
    }

    private func syncDisplayMetadata(from meta: [String: AgentVMJSONValue]) {
        if let id = resolvedSelectedProfileID(), sessionsByTargetID[id] != nil {
            syncSessionDisplayMetadata(targetID: id, from: meta)
        }
        let hasDisplay = meta["has_display"]?.boolValue ?? false
        if let backendStr = meta["display_backend"]?.stringValue,
           let parsed = RemoteDisplayBackend(rawValue: backendStr) {
            displayBackend = parsed
        } else {
            displayBackend = hasDisplay ? .x11 : .none
        }
        if let stateStr = meta["display_state"]?.stringValue,
           let parsed = RemoteDisplayState(rawValue: stateStr) {
            displayState = parsed
        } else {
            displayState = hasDisplay ? .active : .headless
        }
        displayStateDetail = meta["display_state_detail"]?.stringValue
        if let modeStr = meta["active_desktop_mode"]?.stringValue,
           let parsed = RemoteDesktopSessionMode(rawValue: modeStr) {
            activeDesktopMode = parsed
        } else {
            activeDesktopMode = displayBackend.isVirtual ? .virtualDesktop : .existingDesktop
        }
        virtualDesktopAvailable = meta["virtual_desktop_available"]?.boolValue ?? false
        if let w = meta["logical_width"]?.intValue,
           let h = meta["logical_height"]?.intValue,
           w > 0, h > 0 {
            livePreviewLogicalSize = CGSize(width: w, height: h)
        }
        rotationDegrees = meta["rotation_degrees"]?.intValue ?? 0
        ydotooldRunning = meta["ydotoold_running"]?.boolValue ?? false
        wtypeAvailable = meta["wtype_available"]?.boolValue ?? false
        waylandPointerReady = meta["wayland_pointer_ready"]?.boolValue ?? (ydotooldRunning || (displayBackend != .waylandWlroots))
    }

    private func applyUpdatedHelloMetadata(_ meta: [String: AgentVMJSONValue], on transport: SSHGuestTransport) {
        transport.updateHelloMetadata(meta)
        let matchingID = sessionsByTargetID.first(where: { $0.value.transport === transport })?.key ?? resolvedSelectedProfileID()
        if let matchingID, var session = sessionsByTargetID[matchingID] {
            session.lastHelloMetadata = meta
            if let capsObj = meta["capabilities"], case let .object(capMap) = capsObj {
                session.capabilities = GuestCapabilities(metadata: capMap)
            }
            if session.capabilities.screen,
               let w = meta["logical_width"]?.intValue,
               let h = meta["logical_height"]?.intValue,
               w > 0, h > 0 {
                session.activeTargetRootToken = authority.activateTargetRoot(
                    mode: .remoteSSH,
                    targetID: matchingID,
                    displayDimensions: ExecutionDisplaySize(width: w, height: h)
                )
            }
            sessionsByTargetID[matchingID] = session
            syncSessionDisplayMetadata(targetID: matchingID, from: meta)
            if resolvedSelectedProfileID() == matchingID {
                syncUIStateFromSelectedSession()
            }
        } else {
            lastHelloMetadata = meta
            syncDisplayMetadata(from: meta)
        }
        if capabilities.screen && displayState == .active {
            if isLivePreviewActive && previewLoopTask == nil {
                startLivePreviewLoop()
            }
        } else {
            stopLivePreviewLoop()
        }
    }

    func toggleLivePreview() {
        isLivePreviewActive.toggle()
        if isLivePreviewActive && displayState == .active {
            startLivePreviewLoop()
        } else {
            stopLivePreviewLoop()
        }
    }

    func startLivePreviewLoop() {
        previewLoopTask?.cancel()
        previewLoopTask = nil
        guard isConnected, capabilities.screen, displayState == .active, isLivePreviewActive else { return }
        isBinaryVideoStreamActive = false
        lastPushedVideoFrameAt = nil
        previewLoopTask = Task { @MainActor [weak self] in
            guard let self, let transport = self.activeTransport else { return }
            let isMacOS = self.displayBackend.isMacOS || (self.lastHelloMetadata["platform"]?.stringValue == "macos")
            let streamResp = try? await transport.dispatchRPC(
                method: "screen.stream_start",
                arguments: [
                    "fps": .int(isMacOS ? 30 : 20),
                    "max_width": .int(isMacOS ? 1440 : 1280),
                    "quality": .int(isMacOS ? 75 : 65)
                ],
                timeoutSeconds: 8
            )
            if streamResp?.ok == true {
                // Give pushed binary stream 2.5s to deliver first frame; fall back to polling only if stream stalls.
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                while !Task.isCancelled, self.isConnected, self.capabilities.screen, self.displayState == .active, self.isLivePreviewActive {
                    if let lastAt = self.lastPushedVideoFrameAt, Date().timeIntervalSince(lastAt) < 4.0 {
                        try? await Task.sleep(nanoseconds: 1_500_000_000)
                        continue
                    }
                    await self.capturePreviewFrameOnce()
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                }
            } else {
                while !Task.isCancelled, self.isConnected, self.capabilities.screen, self.displayState == .active, self.isLivePreviewActive {
                    await self.capturePreviewFrameOnce()
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                }
            }
        }
    }

    func stopLivePreviewLoop() {
        previewLoopTask?.cancel()
        previewLoopTask = nil
        isBinaryVideoStreamActive = false
        lastPushedVideoFrameAt = nil
        if let transport = activeTransport, isConnected {
            Task { @MainActor in
                _ = try? await transport.dispatchRPC(method: "screen.stream_stop", timeoutSeconds: 4)
            }
        }
    }

    func startWaylandPortalSession() async {
        guard let transport = activeTransport, isConnected, !isConnectingWaylandPortal else { return }
        isConnectingWaylandPortal = true
        livePreviewError = nil
        guiToolsProvisionStatus = "Requesting GNOME/KDE Wayland RemoteDesktop + ScreenCast portal (approve dialog on Linux screen if prompted)…"
        defer { isConnectingWaylandPortal = false }
        do {
            let resp = try await transport.dispatchRPC(
                method: "wayland.start_portal",
                arguments: ["timeout_seconds": .double(75.0)],
                timeoutSeconds: 82
            )
            if let meta = resp.metadata {
                applyUpdatedHelloMetadata(meta, on: transport)
                _ = authority.bumpDisplayGeneration(dimensions: telemetry?.displaySize)
            }
            if resp.ok {
                guiToolsProvisionStatus = nil
                await refreshTelemetryNow()
                if capabilities.screen && displayState == .active && isLivePreviewActive {
                    startLivePreviewLoop()
                }
            } else {
                guiToolsProvisionStatus = nil
                livePreviewError = resp.errorMessage ?? "Unable to start Wayland Portal session."
            }
        } catch {
            guiToolsProvisionStatus = nil
            livePreviewError = error.localizedDescription
        }
    }

    func setupUnattendedWayland(sudoPassword: String?) async {
        guard let transport = activeTransport, isConnected, !isSettingUpUnattendedWayland else { return }
        isSettingUpUnattendedWayland = true
        livePreviewError = nil
        guiToolsProvisionStatus = "Configuring Unattended Wayland (/dev/uinput, PipeWire GStreamer, ffmpeg)…"
        defer { isSettingUpUnattendedWayland = false }
        var args: [String: AgentVMJSONValue] = [:]
        if let pw = sudoPassword, !pw.isEmpty {
            args["sudo_password"] = .string(pw)
        }
        do {
            let resp = try await transport.dispatchRPC(
                method: "wayland.setup_unattended",
                arguments: args,
                timeoutSeconds: 245
            )
            if let meta = resp.metadata {
                applyUpdatedHelloMetadata(meta, on: transport)
            }
            if resp.ok {
                needsSudoPasswordForWaylandSetup = false
                oneTimeSudoPasswordInput = ""
                guiToolsProvisionStatus = resp.text ?? "Unattended Wayland configured."
                await refreshTelemetryNow()
                if capabilities.screen && displayState == .active && isLivePreviewActive {
                    startLivePreviewLoop()
                }
            } else {
                let err = resp.errorMessage ?? "Unattended Wayland setup failed."
                if err.contains("SUDO_PASSWORD_REQUIRED") || err.contains("SUDO_PASSWORD_INVALID") {
                    needsSudoPasswordForWaylandSetup = true
                    guiToolsProvisionStatus = err.contains("INVALID") ? "Incorrect sudo password. Please try again." : "Enter your one-time sudo password to configure Unattended Wayland."
                } else {
                    guiToolsProvisionStatus = nil
                    livePreviewError = err
                }
            }
        } catch {
            guiToolsProvisionStatus = nil
            livePreviewError = error.localizedDescription
        }
    }

    func dismissWindowsLockCurtain() async {
        guard let transport = activeTransport, isConnected, !isDismissingWindowsCurtain else { return }
        isDismissingWindowsCurtain = true
        windowsCurtainStatusMessage = nil
        livePreviewError = nil
        defer { isDismissingWindowsCurtain = false }
        do {
            let resp = try await transport.dispatchRPC(
                method: "display.dismiss_curtain",
                timeoutSeconds: 10
            )
            if let meta = resp.metadata {
                applyUpdatedHelloMetadata(meta, on: transport)
            }
            if resp.ok {
                windowsCurtainStatusMessage = resp.text ?? "Dismissed lock screen curtain."
                await refreshTelemetryNow()
                if capabilities.screen && displayState == .active && isLivePreviewActive {
                    startLivePreviewLoop()
                }
            } else {
                windowsCurtainStatusMessage = resp.errorMessage
                    ?? "Windows is on the Winlogon secure desktop. Unlock locally on the PC or via RDP (Windows UIPI blocks unelevated SSH input from typing passwords)."
            }
        } catch {
            windowsCurtainStatusMessage = error.localizedDescription
        }
    }

    func installAndStartYdotool(sudoPassword: String?) async {
        guard let transport = activeTransport, isConnected, !isInstallingYdotool else { return }
        isInstallingYdotool = true
        needsSudoPasswordForYdotool = false
        needsSudoPasswordForWtype = false
        livePreviewError = nil
        guiToolsProvisionStatus = "Installing ydotool + wtype and starting ydotoold daemon…"
        defer { isInstallingYdotool = false }
        var args: [String: AgentVMJSONValue] = [:]
        if let pw = sudoPassword, !pw.isEmpty {
            args["sudo_password"] = .string(pw)
        }
        do {
            let resp = try await transport.dispatchRPC(
                method: "wayland.install_ydotool",
                arguments: args,
                timeoutSeconds: 180
            )
            if let meta = resp.metadata {
                applyUpdatedHelloMetadata(meta, on: transport)
            }
            if resp.ok {
                oneTimeSudoPasswordInput = ""
                needsSudoPasswordForYdotool = false
                guiToolsProvisionStatus = resp.text ?? "ydotool daemon active."
                await refreshTelemetryNow()
            } else {
                let err = resp.errorMessage ?? "Failed to install/start ydotool."
                if err.contains("SUDO_PASSWORD_REQUIRED") || err.contains("SUDO_PASSWORD_INVALID") {
                    needsSudoPasswordForYdotool = true
                    guiToolsProvisionStatus = err.contains("INVALID")
                        ? "Incorrect sudo password. Please try again."
                        : "Enter one-time sudo password to install and start ydotoold."
                } else {
                    guiToolsProvisionStatus = nil
                    livePreviewError = err
                }
            }
        } catch {
            guiToolsProvisionStatus = nil
            livePreviewError = error.localizedDescription
        }
    }

    func installWtype(sudoPassword: String?) async {
        guard let transport = activeTransport, isConnected, !isInstallingWtype else { return }
        isInstallingWtype = true
        needsSudoPasswordForWtype = false
        needsSudoPasswordForYdotool = false
        livePreviewError = nil
        guiToolsProvisionStatus = "Installing wtype for Wayland keyboard input…"
        defer { isInstallingWtype = false }
        var args: [String: AgentVMJSONValue] = [:]
        if let pw = sudoPassword, !pw.isEmpty {
            args["sudo_password"] = .string(pw)
        }
        do {
            let resp = try await transport.dispatchRPC(
                method: "wayland.install_wtype",
                arguments: args,
                timeoutSeconds: 180
            )
            if let meta = resp.metadata {
                applyUpdatedHelloMetadata(meta, on: transport)
            }
            if resp.ok {
                oneTimeSudoPasswordInput = ""
                needsSudoPasswordForWtype = false
                guiToolsProvisionStatus = resp.text ?? "wtype installed for Wayland keyboard control."
                await refreshTelemetryNow()
            } else {
                let err = resp.errorMessage ?? "Failed to install wtype."
                if err.contains("SUDO_PASSWORD_REQUIRED") || err.contains("SUDO_PASSWORD_INVALID") {
                    needsSudoPasswordForWtype = true
                    guiToolsProvisionStatus = err.contains("INVALID")
                        ? "Incorrect sudo password. Please try again."
                        : "Enter one-time sudo password to install wtype."
                } else {
                    guiToolsProvisionStatus = nil
                    livePreviewError = err
                }
            }
        } catch {
            guiToolsProvisionStatus = nil
            livePreviewError = error.localizedDescription
        }
    }

    func capturePreviewFrameOnce() async {
        guard let transport = activeTransport, isConnected, capabilities.screen, displayState == .active, !isCapturingPreviewFrame else { return }
        isCapturingPreviewFrame = true
        defer { isCapturingPreviewFrame = false }
        do {
            let resp = try await transport.dispatchRPC(
                method: "screen.capture",
                arguments: [
                    "max_width": .int(1280),
                    "format": .string("jpeg")
                ],
                timeoutSeconds: 12
            )
            if resp.ok,
               let b64 = resp.imageBase64,
               let data = Data(base64Encoded: b64),
               let img = NSImage(data: data) {
                if let w = resp.metadata?["logical_width"]?.intValue,
                   let h = resp.metadata?["logical_height"]?.intValue,
                   w > 0, h > 0 {
                    livePreviewLogicalSize = CGSize(width: w, height: h)
                } else if let displaySize = telemetry?.displaySize, displaySize.width > 0, displaySize.height > 0 {
                    livePreviewLogicalSize = CGSize(width: displaySize.width, height: displaySize.height)
                } else if img.size.width > 1, img.size.height > 1 {
                    livePreviewLogicalSize = img.size
                }
                livePreviewImage = img
                livePreviewError = nil
            } else if !resp.ok {
                let err = resp.errorMessage ?? "Unable to capture remote desktop frame."
                let lowerErr = err.lowercased()
                if err.contains("DISPLAY_LOCKED")
                    || lowerErr.contains("authorization required")
                    || lowerErr.contains("no protocol specified")
                    || lowerErr.contains("mit-magic-cookie")
                    || lowerErr.contains("can't open display") {
                    displayState = .lockedOrBlanked
                    displayStateDetail = err
                    stopLivePreviewLoop()
                } else if err.contains("PORTAL_CONSENT_REQUIRED") {
                    displayState = .portalConsentRequired
                    displayStateDetail = err
                    stopLivePreviewLoop()
                }
                livePreviewError = err
            }
        } catch {
            if !Task.isCancelled {
                livePreviewError = error.localizedDescription
            }
        }
    }

    private func schedulePostInputFrameRefresh() {
        if isBinaryVideoStreamActive, let lastAt = lastPushedVideoFrameAt, Date().timeIntervalSince(lastAt) < 3.5 {
            return
        }
        pendingPostInputRefreshTask?.cancel()
        pendingPostInputRefreshTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 180_000_000)
            guard let self, !Task.isCancelled else { return }
            await self.capturePreviewFrameOnce()
        }
    }

    private func enqueueDirectInput(_ work: @escaping @MainActor @Sendable () async -> Void) async {
        let previous = directInputQueueTask
        let task = Task { @MainActor in
            await previous?.value
            guard !Task.isCancelled else { return }
            await work()
        }
        directInputQueueTask = task
        await task.value
    }

    func sendDirectClick(logicalPoint: CGPoint, button: String = "left") async {
        await enqueueDirectInput { [weak self] in
            guard let self, let transport = self.activeTransport, self.isConnected, self.capabilities.gui, self.displayState == .active else { return }
            let ix = Int(logicalPoint.x.rounded())
            let iy = Int(logicalPoint.y.rounded())
            self.lastDirectInputSummary = "\(button.capitalized) click (\(ix), \(iy))"
            do {
                let resp = try await transport.dispatchRPC(
                    method: "gui.click",
                    arguments: [
                        "x": .double(Double(ix)),
                        "y": .double(Double(iy)),
                        "button": .string(button)
                    ],
                    timeoutSeconds: 8
                )
                if !resp.ok {
                    self.livePreviewError = resp.errorMessage
                } else {
                    self.schedulePostInputFrameRefresh()
                }
            } catch {
                if !Task.isCancelled {
                    self.livePreviewError = error.localizedDescription
                }
            }
        }
    }

    func sendDirectDrag(from startLogicalPoint: CGPoint, to endLogicalPoint: CGPoint, button: String = "left") async {
        await enqueueDirectInput { [weak self] in
            guard let self, let transport = self.activeTransport, self.isConnected, self.capabilities.gui, self.displayState == .active else { return }
            let sx = Int(startLogicalPoint.x.rounded())
            let sy = Int(startLogicalPoint.y.rounded())
            let ex = Int(endLogicalPoint.x.rounded())
            let ey = Int(endLogicalPoint.y.rounded())
            self.lastDirectInputSummary = "Drag (\(sx), \(sy)) → (\(ex), \(ey))"
            do {
                let resp = try await transport.dispatchRPC(
                    method: "gui.drag",
                    arguments: [
                        "start_x": .double(Double(sx)),
                        "start_y": .double(Double(sy)),
                        "end_x": .double(Double(ex)),
                        "end_y": .double(Double(ey)),
                        "button": .string(button)
                    ],
                    timeoutSeconds: 10
                )
                if !resp.ok {
                    self.livePreviewError = resp.errorMessage
                } else {
                    self.schedulePostInputFrameRefresh()
                }
            } catch {
                if !Task.isCancelled {
                    self.livePreviewError = error.localizedDescription
                }
            }
        }
    }

    func sendDirectScroll(logicalPoint: CGPoint, deltaX: Int, deltaY: Int) async {
        guard deltaX != 0 || deltaY != 0 else { return }
        await enqueueDirectInput { [weak self] in
            guard let self, let transport = self.activeTransport, self.isConnected, self.capabilities.gui, self.displayState == .active else { return }
            let ix = Int(logicalPoint.x.rounded())
            let iy = Int(logicalPoint.y.rounded())
            self.lastDirectInputSummary = "Scroll (\(deltaX), \(deltaY))"
            do {
                let resp = try await transport.dispatchRPC(
                    method: "gui.scroll",
                    arguments: [
                        "x": .double(Double(ix)),
                        "y": .double(Double(iy)),
                        "delta_x": .int(deltaX),
                        "delta_y": .int(deltaY)
                    ],
                    timeoutSeconds: 8
                )
                if resp.ok {
                    self.schedulePostInputFrameRefresh()
                }
            } catch {
                if !Task.isCancelled {
                    self.livePreviewError = error.localizedDescription
                }
            }
        }
    }

    func sendDirectType(text: String, pressEnter: Bool = false) async {
        guard !text.isEmpty || pressEnter else { return }
        await enqueueDirectInput { [weak self] in
            guard let self, let transport = self.activeTransport, self.isConnected, self.capabilities.gui, self.displayState == .active else { return }
            self.lastDirectInputSummary = text.count == 1 ? "Key '\(text)'" : "Typed \(text.count) chars"
            do {
                let resp = try await transport.dispatchRPC(
                    method: "gui.type",
                    arguments: [
                        "text": .string(text),
                        "press_enter": .bool(pressEnter)
                    ],
                    timeoutSeconds: 10
                )
                if !resp.ok {
                    self.livePreviewError = resp.errorMessage
                } else {
                    self.schedulePostInputFrameRefresh()
                }
            } catch {
                if !Task.isCancelled {
                    self.livePreviewError = error.localizedDescription
                }
            }
        }
    }

    func sendDirectHotkey(keys: [String]) async {
        guard !keys.isEmpty else { return }
        await enqueueDirectInput { [weak self] in
            guard let self, let transport = self.activeTransport, self.isConnected, self.capabilities.gui, self.displayState == .active else { return }
            self.lastDirectInputSummary = keys.joined(separator: "+")
            do {
                let resp = try await transport.dispatchRPC(
                    method: "gui.hotkey",
                    arguments: [
                        "keys": .array(keys.map { .string($0) })
                    ],
                    timeoutSeconds: 8
                )
                if !resp.ok {
                    self.livePreviewError = resp.errorMessage
                } else {
                    self.schedulePostInputFrameRefresh()
                }
            } catch {
                if !Task.isCancelled {
                    self.livePreviewError = error.localizedDescription
                }
            }
        }
    }

    func cancelRemoteOperation(operationID: String) async {
        for session in sessionsByTargetID.values where session.connectionState.isConnected {
            await session.transport.sendCancel(operationID: operationID, reason: "kill-switch")
        }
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
                if capabilities.screen && isLivePreviewActive && previewLoopTask == nil {
                    startLivePreviewLoop()
                }
            } else if selectedProfile == nil {
                openOnboarding(editing: nil)
            } else if case .disconnected = connectionState {
                await connectSelectedTarget()
            }
        } else {
            stopLivePreviewLoop()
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

    private func startTelemetryLoop(for targetID: String) {
        sessionsByTargetID[targetID]?.telemetryLoopTask?.cancel()
        let task = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled, self.isTargetConnected(targetID) {
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                if Task.isCancelled || !self.isTargetConnected(targetID) { break }
                await self.refreshTelemetryNow(targetID: targetID)
            }
        }
        sessionsByTargetID[targetID]?.telemetryLoopTask = task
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
