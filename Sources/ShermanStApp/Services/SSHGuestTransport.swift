import CryptoKit
import Darwin
import Foundation
import ShermanStCore

/// Host-side hardened `/usr/bin/ssh` driver speaking `AgentVMVsockFrameCodec` v2
/// (`0x01`..`0x04`, `0x10`, `0x11`) over non-interactive SSH `stdio` pipes.
///
/// Enforces $I_8$ (never falls back to host shell), $I_9$ (`ControlMaster=no`,
/// `RemoteCommand=none`, `RequestTTY=no`, `ForwardAgent=no`, `ForwardX11=no`,
/// `ClearAllForwardings=yes`, `SendEnv=-*`), and $I_{10}$ (SHA-256 pinned bootstrap).
final class SSHGuestTransport: GuestTransport, @unchecked Sendable {
    struct TransportError: LocalizedError, Sendable {
        let code: RemoteTargetErrorCode
        let message: String

        var errorDescription: String? {
            if message.hasPrefix("\(code.rawValue):") || message == code.rawValue {
                return message
            }
            return "\(code.rawValue): \(message)"
        }
    }

    let targetID: String
    let transportKind: GuestTransportKind = .sshStdio
    let profile: SSHTargetProfile

    private let sshExecutablePath: String
    private let knownHostsPath: String
    private let privateKeyPath: String?
    private let lock = NSLock()
    private let writeLock = NSLock()

    private var _capabilities: GuestCapabilities = .none
    private var _helloMetadata: [String: AgentVMJSONValue] = [:]
    private var process: Process?
    private var stdinPipe: Pipe?
    private var stdinWriteFD: Int32 = -1
    private var stdoutReadFD: Int32 = -1
    private var stderrAccumulator = Data()
    private var disconnected = false

    private struct PendingRPC {
        let onEvent: (@Sendable (AgentVMVsockResponse) -> Void)?
        let continuation: CheckedContinuation<AgentVMVsockResponse, Error>
    }

    private final class DownloadBuffer {
        let transferID: String
        let streamID: UInt32
        var data = Data()
        var hasher = SHA256()
        let onProgress: (@Sendable (UInt64, UInt64?) -> Void)?
        let continuation: CheckedContinuation<(data: Data, sha256: String), Error>

        init(
            transferID: String,
            streamID: UInt32,
            onProgress: (@Sendable (UInt64, UInt64?) -> Void)?,
            continuation: CheckedContinuation<(data: Data, sha256: String), Error>
        ) {
            self.transferID = transferID
            self.streamID = streamID
            self.onProgress = onProgress
            self.continuation = continuation
        }
    }

    private struct PendingUploadAck {
        let onProgress: (@Sendable (UInt64) -> Void)?
        let continuation: CheckedContinuation<AgentVMFileAckPayload, Error>
    }

    private var pendingRPCs: [String: PendingRPC] = [:]
    private var pendingUploads: [UInt32: PendingUploadAck] = [:]
    private var activeDownloads: [UInt32: DownloadBuffer] = [:]
    private var frameContinuations: [UUID: AsyncThrowingStream<AgentVMFrame, Error>.Continuation] = [:]
    private var helloContinuation: CheckedContinuation<[String: AgentVMJSONValue], Error>?
    private var videoFrameHandler: (@Sendable (Int, Int, UInt32, Data) -> Void)?
    private var nextStreamCounter: UInt32 = 100

    init(
        profile: SSHTargetProfile,
        knownHostsPath: String,
        privateKeyPath: String?,
        sshExecutablePath: String = "/usr/bin/ssh"
    ) {
        self.targetID = profile.id
        self.profile = profile
        self.knownHostsPath = knownHostsPath
        self.privateKeyPath = privateKeyPath
        self.sshExecutablePath = sshExecutablePath
    }

    private func withStateLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    private func withWriteLock<T>(_ body: () -> T) -> T {
        writeLock.lock()
        defer { writeLock.unlock() }
        return body()
    }

    var capabilities: GuestCapabilities {
        get async {
            withStateLock { _capabilities }
        }
    }

    func helloMetadataSnapshot() -> [String: AgentVMJSONValue] {
        lock.lock(); defer { lock.unlock() }
        return _helloMetadata
    }

    func updateHelloMetadata(_ metadata: [String: AgentVMJSONValue]) {
        lock.lock()
        _helloMetadata = metadata
        if let capsObj = metadata["capabilities"],
           case let .object(capMap) = capsObj {
            _capabilities = GuestCapabilities(metadata: capMap)
        }
        lock.unlock()
    }

    func setVideoFrameHandler(_ handler: (@Sendable (Int, Int, UInt32, Data) -> Void)?) {
        lock.lock()
        videoFrameHandler = handler
        lock.unlock()
    }

    func nextStreamID() -> UInt32 {
        lock.lock(); defer { lock.unlock() }
        nextStreamCounter &+= 1
        if nextStreamCounter < 100 { nextStreamCounter = 100 }
        return nextStreamCounter
    }

    // MARK: - Hardened Argument & Bootstrap Builders ($I_9$, $I_{10}$)

    static func shellSingleQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Deterministic hardened OpenSSH flags (`I_9`): zero shell evaluation,
    /// zero PTY, zero ControlMaster mux socket, zero forwarding back-channels.
    static func hardenedSSHArguments(
        profile: SSHTargetProfile,
        knownHostsPath: String,
        privateKeyPath: String?,
        remoteCommand: String
    ) -> [String] {
        var args: [String] = [
            "-T",
            "-o", "RequestTTY=no",
            "-o", "RemoteCommand=none",
            "-o", "BatchMode=yes",
            "-o", "ControlMaster=no",
            "-o", "ControlPath=none",
            "-o", "ForwardAgent=no",
            "-o", "ForwardX11=no",
            "-o", "ClearAllForwardings=yes",
            "-o", "StrictHostKeyChecking=yes",
            "-o", "UserKnownHostsFile=\"\(knownHostsPath)\"",
            "-o", "ServerAliveInterval=15",
            "-o", "ServerAliveCountMax=3",
            "-o", "ConnectTimeout=10",
            "-o", "SendEnv=-*",
            "-p", "\(profile.port)"
        ]
        if profile.authMethod == .dedicatedKey,
           let privateKeyPath,
           !privateKeyPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            args.append(contentsOf: ["-o", "IdentitiesOnly=yes", "-i", privateKeyPath])
        }
        args.append(contentsOf: ["--", profile.userAtHost, remoteCommand])
        return args
    }

    struct HelloEventPayload: Decodable, Sendable {
        let kind: String
        let ok: Bool?
        let metadata: [String: AgentVMJSONValue]?
    }

    /// Decodes unsolicited guest-agent `hello` event frames (`{"kind":"hello","ok":true,"metadata":{...}}`),
    /// which intentionally omit an RPC `id`.
    static func decodeHelloEventPayload(from data: Data) -> [String: AgentVMJSONValue]? {
        guard case let .success(hello) = AgentVMVsockFrameCodec.decodePayload(HelloEventPayload.self, from: data),
              hello.kind == "hello" else {
            return nil
        }
        return hello.metadata ?? [:]
    }

    /// Builds the remote probe-and-upload shell command staging into `~/.cache/shermanst/agent-<sha>.py`
    /// (`0700` dir, `0600` regular file, never `/tmp`, SHA-256 verified before rename).
    static func bootstrapProbeCommand(expectedSHA256: String, pinnedRoot: String) -> String {
        let shaQ = shellSingleQuote(expectedSHA256)
        let rootExpr: String
        if pinnedRoot == "~" {
            rootExpr = "\"$HOME\""
        } else if pinnedRoot.hasPrefix("~/") {
            rootExpr = "\"$HOME/\"\(shellSingleQuote(String(pinnedRoot.dropFirst(2))))"
        } else {
            rootExpr = shellSingleQuote(pinnedRoot)
        }
        return """
        sh -c 'set -eu
        CACHE_DIR="$HOME/.cache/shermanst"
        mkdir -p "$CACHE_DIR" && chmod 0700 "$CACHE_DIR"
        mkdir -p \(rootExpr)
        TARGET="$CACHE_DIR/agent-"\(shaQ)".py"
        if [ -f "$TARGET" ] && [ ! -L "$TARGET" ]; then
          GOT="$(python3 -c "import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],\\"rb\\").read()).hexdigest())" "$TARGET" 2>/dev/null || true)"
          if [ "$GOT" = \(shaQ) ]; then
            echo "__SHERMANST_AGENT_OK__"
            exit 0
          fi
        fi
        exit 42'
        """
    }

    static func bootstrapAtomicUploadCommand(expectedSHA256: String) -> String {
        let shaQ = shellSingleQuote(expectedSHA256)
        return """
        sh -c 'set -eu
        CACHE_DIR="$HOME/.cache/shermanst"
        mkdir -p "$CACHE_DIR" && chmod 0700 "$CACHE_DIR"
        TARGET="$CACHE_DIR/agent-"\(shaQ)".py"
        TMP="$(mktemp "$CACHE_DIR/.agent.XXXXXX")"
        trap "rm -f \\"$TMP\\"" EXIT INT TERM
        cat > "$TMP"
        chmod 0600 "$TMP"
        GOT="$(python3 -c "import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],\\"rb\\").read()).hexdigest())" "$TMP")"
        if [ "$GOT" != \(shaQ) ]; then
          echo "SHA256_MISMATCH:$GOT" >&2
          exit 43
        fi
        mv -f "$TMP" "$TARGET"
        trap - EXIT INT TERM
        echo "__SHERMANST_AGENT_UPLOADED__"'
        """
    }

    static func remoteAgentLaunchCommand(
        expectedSHA256: String,
        pinnedRoot: String,
        reattach: Bool,
        sessionID: String,
        ephemeralByteCount: Int? = nil
    ) -> String {
        let shaQ = shellSingleQuote(expectedSHA256)
        let rootQ = shellSingleQuote(pinnedRoot)
        let attachFlags = reattach ? " --attach --session-id \(shellSingleQuote(sessionID))" : ""

        if let byteCount = ephemeralByteCount {
            return "python3 -u -c 'import sys,os; n=int(sys.argv[1]); code=sys.stdin.buffer.read(n).decode(\"utf-8\"); os.environ[\"SHERMANST_AGENT_SHA256\"]=sys.argv[2]; sys.argv=[\"shermanst-guest-agent.py\",\"--stdio\",\"--root\",sys.argv[3]]+(sys.argv[4:] if len(sys.argv)>4 else []); exec(compile(code,\"shermanst-guest-agent.py\",\"exec\"),{\"__name__\":\"__main__\",\"__file__\":\"<ephemeral>\"})' \(byteCount) \(shaQ) \(rootQ)"
        }

        return """
        sh -c 'set -eu
        TARGET="$HOME/.cache/shermanst/agent-"\(shaQ)".py"
        [ -f "$TARGET" ] && [ ! -L "$TARGET" ] || { echo "AGENT_MISSING" >&2; exit 44; }
        GOT="$(python3 -c "import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],\\"rb\\").read()).hexdigest())" "$TARGET")"
        [ "$GOT" = \(shaQ) ] || { echo "AGENT_SHA256_MISMATCH" >&2; exit 45; }
        exec python3 -u "$TARGET" --stdio --root \(rootQ)\(attachFlags)'
        """
    }

    /// Strips/decodes PowerShell `#< CLIXML` `<Objs>` error serialization into readable plain-text lines.
    static func sanitizePowerShellCLIXML(_ raw: String) -> String {
        let trimmedRaw = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedRaw.contains("<Objs") || trimmedRaw.contains("#< CLIXML") else {
            return trimmedRaw
        }

        // Remove the PowerShell CLIXML header marker.
        var working = trimmedRaw
            .replacingOccurrences(of: "#< CLIXML", with: "\n")

        var plainPrefix = ""
        if let objsRange = working.range(of: "<Objs") {
            let before = working[..<objsRange.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
            if !before.isEmpty {
                plainPrefix = before
            }
            working = String(working[objsRange.lowerBound...])
        }

        func decodeCLIXMLEscapings(_ value: String) -> String {
            var s = value
                .replacingOccurrences(of: "&lt;", with: "<")
                .replacingOccurrences(of: "&gt;", with: ">")
                .replacingOccurrences(of: "&amp;", with: "&")
                .replacingOccurrences(of: "&quot;", with: "\"")
                .replacingOccurrences(of: "&apos;", with: "'")
            if let hexRegex = try? NSRegularExpression(pattern: "_x([0-9A-Fa-f]{4})_") {
                let ns = s as NSString
                let matches = hexRegex.matches(in: s, range: NSRange(location: 0, length: ns.length))
                if !matches.isEmpty {
                    var out = ""
                    var cursor = 0
                    for match in matches {
                        if match.range.location > cursor {
                            out += ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
                        }
                        let hexStr = ns.substring(with: match.range(at: 1))
                        if let codeUnit = UInt32(hexStr, radix: 16),
                           let scalar = UnicodeScalar(codeUnit) {
                            if codeUnit != 0x000D {
                                out.unicodeScalars.append(scalar)
                            }
                        }
                        cursor = match.range.location + match.range.length
                    }
                    if cursor < ns.length {
                        out += ns.substring(from: cursor)
                    }
                    s = out
                }
            }
            return s
        }

        func extractTagBodies(pattern: String, in text: String) -> [String] {
            guard let regex = try? NSRegularExpression(
                pattern: pattern,
                options: [.dotMatchesLineSeparators]
            ) else { return [] }
            let ns = text as NSString
            let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
            var lines: [String] = []
            for m in matches where m.numberOfRanges > 1 {
                let rawBody = ns.substring(with: m.range(at: 1))
                let decoded = decodeCLIXMLEscapings(rawBody)
                for part in decoded.components(separatedBy: .newlines) {
                    let line = part.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !line.isEmpty {
                        lines.append(line)
                    }
                }
            }
            return lines
        }

        var extracted = extractTagBodies(pattern: "<S(?:\\s+[^>]*)?>(.*?)</S>", in: working)
        if extracted.isEmpty {
            extracted = extractTagBodies(pattern: "<ToString>(.*?)</ToString>", in: working)
        }
        if extracted.isEmpty {
            let stripped = working.replacingOccurrences(
                of: "<[^>]+>",
                with: " ",
                options: .regularExpression
            )
            let fallback = decodeCLIXMLEscapings(stripped)
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            extracted = fallback
        }

        var combined: [String] = []
        if !plainPrefix.isEmpty {
            combined.append(plainPrefix)
        }
        for line in extracted {
            if combined.last != line {
                combined.append(line)
            }
        }
        return combined.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func classifySSHFailure(stderr: String, exitCode: Int32) -> (code: RemoteTargetErrorCode, message: String) {
        let trimmed = sanitizePowerShellCLIXML(stderr)
        let lower = trimmed.lowercased()
        if lower.contains("host key verification failed") ||
            lower.contains("remote host identification has changed") ||
            lower.contains("no matching host key") ||
            lower.contains("known_hosts") {
            return (.hostKeyRejected, trimmed.isEmpty ? "Host key verification failed." : trimmed)
        }
        if lower.contains("permission denied") ||
            lower.contains("authentication failed") ||
            lower.contains("publickey") ||
            lower.contains("too many authentication failures") {
            return (.authFailed, trimmed.isEmpty ? "SSH authentication failed." : trimmed)
        }
        if lower.contains("timed out") ||
            lower.contains("could not resolve hostname") ||
            lower.contains("no route to host") ||
            lower.contains("connection refused") ||
            lower.contains("network is unreachable") {
            return (.sshTimeout, trimmed.isEmpty ? "SSH connection timed out or host unreachable." : trimmed)
        }
        if exitCode == 255 && trimmed.isEmpty {
            return (.sshTimeout, "SSH transport closed unexpectedly (exit 255).")
        }
        return (.agentUnreachable, trimmed.isEmpty ? "Remote guest agent unavailable (exit \(exitCode))." : trimmed)
    }

    enum RemoteHostOS: Equatable, Sendable {
        case linux
        case macos(arch: String)
        case windows

        var isWindows: Bool {
            if case .windows = self { return true }
            return false
        }

        var isMacOS: Bool {
            if case .macos = self { return true }
            return false
        }
    }

    static func locateBundledMacOSGuestAgentURL() -> URL? {
        let fm = FileManager.default
        let candidates: [URL] = [
            Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/ShermanStGuestAgent"),
            Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("ShermanStGuestAgent")
        ].compactMap { $0 }
        return candidates.first { fm.isExecutableFile(atPath: $0.path) }
    }

    static func macOSBootstrapProbeCommand(expectedSHA256: String, pinnedRoot: String) -> String {
        let shaQ = shellSingleQuote(expectedSHA256)
        let rootExpr: String
        if pinnedRoot == "~" {
            rootExpr = "\"$HOME\""
        } else if pinnedRoot.hasPrefix("~/") {
            rootExpr = "\"$HOME/\"\(shellSingleQuote(String(pinnedRoot.dropFirst(2))))"
        } else {
            rootExpr = shellSingleQuote(pinnedRoot)
        }
        return """
        sh -c 'set -eu
        CACHE_DIR="$HOME/.cache/shermanst"
        mkdir -p "$CACHE_DIR" && chmod 0700 "$CACHE_DIR"
        mkdir -p \(rootExpr)
        TARGET="$CACHE_DIR/agent-macos-"\(shaQ)
        if [ -f "$TARGET" ] && [ ! -L "$TARGET" ] && [ -x "$TARGET" ]; then
          GOT="$(/usr/bin/shasum -a 256 "$TARGET" | awk "{print \\$1}")"
          if [ "$GOT" = \(shaQ) ]; then
            echo "__SHERMANST_AGENT_OK__"
            exit 0
          fi
        fi
        exit 42'
        """
    }

    static func macOSBootstrapUploadCommand(expectedSHA256: String) -> String {
        let shaQ = shellSingleQuote(expectedSHA256)
        return """
        sh -c 'set -eu
        CACHE_DIR="$HOME/.cache/shermanst"
        mkdir -p "$CACHE_DIR" && chmod 0700 "$CACHE_DIR"
        TARGET="$CACHE_DIR/agent-macos-"\(shaQ)
        TMP="$(mktemp "$CACHE_DIR/.agent-macos.XXXXXX")"
        trap "rm -f \\"$TMP\\"" EXIT INT TERM
        cat > "$TMP"
        chmod 0700 "$TMP"
        GOT="$(/usr/bin/shasum -a 256 "$TMP" | awk "{print \\$1}")"
        if [ "$GOT" != \(shaQ) ]; then
          echo "SHA256_MISMATCH:$GOT" >&2
          exit 43
        fi
        mv -f "$TMP" "$TARGET"
        trap - EXIT INT TERM
        if [ -x /usr/bin/codesign ]; then
          /usr/bin/codesign --force --sign - "$TARGET" >/dev/null 2>&1 || true
        fi
        echo "__SHERMANST_AGENT_UPLOADED__"'
        """
    }

    static func macOSAgentLaunchCommand(expectedSHA256: String, pinnedRoot: String) -> String {
        let shaQ = shellSingleQuote(expectedSHA256)
        let rootQ = shellSingleQuote(pinnedRoot)
        return """
        sh -c 'set -eu
        TARGET="$HOME/.cache/shermanst/agent-macos-"\(shaQ)
        [ -f "$TARGET" ] && [ ! -L "$TARGET" ] && [ -x "$TARGET" ] || { echo "AGENT_MISSING" >&2; exit 44; }
        exec "$TARGET" --stdio --root \(rootQ)'
        """
    }

    /// Encodes a PowerShell script as UTF-16LE Base64 for `-EncodedCommand`, which executes
    /// identically under Windows OpenSSH regardless of whether `DefaultShell` is `cmd.exe`
    /// or `powershell.exe` / `pwsh.exe`.
    static func powershellEncodedCommand(_ script: String) -> String {
        let utf16 = script.data(using: .utf16LittleEndian) ?? Data()
        let b64 = utf16.base64EncodedString()
        return "powershell.exe -NoLogo -NoProfile -NonInteractive -InputFormat None -ExecutionPolicy Bypass -EncodedCommand \(b64)"
    }

    static func powershellSingleQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "''") + "'"
    }

    static func windowsBootstrapProbeCommand(expectedSHA256: String, pinnedRoot: String) -> String {
        let sha = expectedSHA256.lowercased()
        let rootLiteral = powershellSingleQuote(pinnedRoot)
        let ps = """
        $ErrorActionPreference = 'Stop'
        $cacheDir = Join-Path $env:LOCALAPPDATA 'ShermanSt'
        New-Item -ItemType Directory -Force -Path $cacheDir | Out-Null
        $rawRoot = \(rootLiteral)
        if ($rawRoot -eq '~') { $resolvedRoot = $env:USERPROFILE }
        elseif ($rawRoot.StartsWith('~/') -or $rawRoot.StartsWith('~\\')) { $resolvedRoot = Join-Path $env:USERPROFILE $rawRoot.Substring(2) }
        else { $resolvedRoot = $rawRoot }
        New-Item -ItemType Directory -Force -Path $resolvedRoot | Out-Null
        $target = Join-Path $cacheDir ('agent-' + '\(sha)' + '.ps1')
        if (Test-Path -LiteralPath $target -PathType Leaf) {
            $got = (Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash.ToLowerInvariant()
            if ($got -eq '\(sha)') {
                Write-Output '__SHERMANST_AGENT_OK__'
                exit 0
            }
        }
        exit 42
        """
        return powershellEncodedCommand(ps)
    }

    static func windowsBootstrapUploadCommand(expectedSHA256: String) -> String {
        let sha = expectedSHA256.lowercased()
        let ps = """
        $ErrorActionPreference = 'Stop'
        $cacheDir = Join-Path $env:LOCALAPPDATA 'ShermanSt'
        New-Item -ItemType Directory -Force -Path $cacheDir | Out-Null
        $target = Join-Path $cacheDir ('agent-' + '\(sha)' + '.ps1')
        $tmp = Join-Path $cacheDir ('.agent-' + [Guid]::NewGuid().ToString('N') + '.tmp')
        try {
            $stdin = [Console]::OpenStandardInput()
            $fs = [IO.File]::Create($tmp)
            try {
                $buf = New-Object byte[] 65536
                while (($n = $stdin.Read($buf, 0, $buf.Length)) -gt 0) {
                    $fs.Write($buf, 0, $n)
                }
            } finally {
                $fs.Dispose()
            }
            $got = (Get-FileHash -LiteralPath $tmp -Algorithm SHA256).Hash.ToLowerInvariant()
            if ($got -ne '\(sha)') {
                [Console]::Error.WriteLine('SHA256_MISMATCH:' + $got)
                exit 43
            }
            Move-Item -LiteralPath $tmp -Destination $target -Force
            Write-Output '__SHERMANST_AGENT_UPLOADED__'
            exit 0
        } finally {
            if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
        }
        """
        return powershellEncodedCommand(ps)
    }

    static func windowsAgentLaunchCommand(expectedSHA256: String, pinnedRoot: String) -> String {
        let sha = expectedSHA256.lowercased()
        let rootLiteral = powershellSingleQuote(pinnedRoot)
        let ps = """
        $ErrorActionPreference = 'Stop'
        $target = Join-Path (Join-Path $env:LOCALAPPDATA 'ShermanSt') ('agent-' + '\(sha)' + '.ps1')
        if (-not (Test-Path -LiteralPath $target -PathType Leaf)) {
            [Console]::Error.WriteLine('AGENT_MISSING')
            exit 44
        }
        $got = (Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($got -ne '\(sha)') {
            [Console]::Error.WriteLine('AGENT_SHA256_MISMATCH')
            exit 45
        }
        & $target -Stdio -Root \(rootLiteral)
        """
        return powershellEncodedCommand(ps)
    }

    // MARK: - Connect & Bootstrap Lifecycle

    private func detectRemoteOS() async throws -> RemoteHostOS {
        let unameArgs = Self.hardenedSSHArguments(
            profile: profile,
            knownHostsPath: knownHostsPath,
            privateKeyPath: privateKeyPath,
            remoteCommand: "uname -sm"
        )
        let unameRes = try await Self.runOneShotSSH(
            executablePath: sshExecutablePath,
            arguments: unameArgs,
            stdinData: nil
        )
        let trimmed = unameRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let outUpper = trimmed.uppercased()
        if unameRes.exitCode == 0 {
            if outUpper.contains("MINGW") || outUpper.contains("MSYS") || outUpper.contains("CYGWIN") {
                return .windows
            }
            if outUpper.hasPrefix("DARWIN") {
                let parts = trimmed.split(whereSeparator: { $0 == " " || $0 == "\t" })
                let arch = parts.count >= 2 ? String(parts[1]) : "arm64"
                return .macos(arch: arch)
            }
            if !outUpper.isEmpty {
                return .linux
            }
        }

        let classified = Self.classifySSHFailure(stderr: unameRes.stderr, exitCode: unameRes.exitCode)
        if classified.code == .authFailed || classified.code == .hostKeyRejected || classified.code == .sshTimeout {
            throw TransportError(code: classified.code, message: classified.message)
        }

        let winProbeCmd = Self.powershellEncodedCommand("Write-Output '__SHERMANST_WIN__'")
        let winArgs = Self.hardenedSSHArguments(
            profile: profile,
            knownHostsPath: knownHostsPath,
            privateKeyPath: privateKeyPath,
            remoteCommand: winProbeCmd
        )
        let winRes = try await Self.runOneShotSSH(
            executablePath: sshExecutablePath,
            arguments: winArgs,
            stdinData: nil
        )
        if winRes.stdout.contains("__SHERMANST_WIN__") {
            return .windows
        }
        return .linux
    }

    func connectAndHandshake(
        skipBootstrap: Bool = false,
        customLaunchArguments: [String]? = nil
    ) async throws -> [String: AgentVMJSONValue] {
        var remoteOS: RemoteHostOS = .linux
        var macOSAgentSHA: String? = nil
        if !skipBootstrap && customLaunchArguments == nil {
            remoteOS = try await detectRemoteOS()
            switch remoteOS {
            case .windows:
                try await ensureWindowsBootstrappedAgent()
            case let .macos(arch):
                macOSAgentSHA = try await ensureMacOSBootstrappedAgent(remoteArch: arch)
            case .linux:
                if !profile.ephemeralBootstrap {
                    try await ensureBootstrappedAgent()
                }
            }
        }

        let agentBytes = Data(LinuxGuestAgentScript.scriptSource.utf8)
        let launchArgs: [String]
        if let customLaunchArguments {
            launchArgs = customLaunchArguments
        } else if remoteOS.isWindows {
            let cmd = Self.windowsAgentLaunchCommand(
                expectedSHA256: WindowsGuestAgentScript.agentSHA256,
                pinnedRoot: profile.pinnedRemoteRoot
            )
            launchArgs = Self.hardenedSSHArguments(
                profile: profile,
                knownHostsPath: knownHostsPath,
                privateKeyPath: privateKeyPath,
                remoteCommand: cmd
            )
        } else if let macSHA = macOSAgentSHA {
            let cmd = Self.macOSAgentLaunchCommand(
                expectedSHA256: macSHA,
                pinnedRoot: profile.pinnedRemoteRoot
            )
            launchArgs = Self.hardenedSSHArguments(
                profile: profile,
                knownHostsPath: knownHostsPath,
                privateKeyPath: privateKeyPath,
                remoteCommand: cmd
            )
        } else {
            let cmd = Self.remoteAgentLaunchCommand(
                expectedSHA256: LinuxGuestAgentScript.agentSHA256,
                pinnedRoot: profile.pinnedRemoteRoot,
                reattach: profile.reattachEnabled && !profile.ephemeralBootstrap,
                sessionID: profile.id,
                ephemeralByteCount: profile.ephemeralBootstrap ? agentBytes.count : nil
            )
            launchArgs = Self.hardenedSSHArguments(
                profile: profile,
                knownHostsPath: knownHostsPath,
                privateKeyPath: privateKeyPath,
                remoteCommand: cmd
            )
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: sshExecutablePath)
        proc.arguments = launchArgs

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        proc.standardInput = stdinPipe
        proc.standardOutput = stdoutPipe
        proc.standardError = stderrPipe

        stderrPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let self else { return }
            self.lock.lock()
            if self.stderrAccumulator.count < 16_384 {
                self.stderrAccumulator.append(data.prefix(16_384 - self.stderrAccumulator.count))
            }
            self.lock.unlock()
        }

        do {
            try proc.run()
        } catch {
            throw TransportError(code: .agentUnreachable, message: "Failed spawning \(sshExecutablePath): \(error.localizedDescription)")
        }

        let inFD = stdinPipe.fileHandleForWriting.fileDescriptor
        let outFD = stdoutPipe.fileHandleForReading.fileDescriptor

        withStateLock {
            self.process = proc
            self.stdinPipe = stdinPipe
            self.stdinWriteFD = inFD
            self.stdoutReadFD = outFD
            self.disconnected = false
            self.stderrAccumulator = Data()
        }

        if !skipBootstrap && remoteOS == .linux && profile.ephemeralBootstrap {
            let wrote = withWriteLock { Self.writeAll(agentBytes, to: inFD) }
            if !wrote {
                await disconnect()
                throw TransportError(code: .agentUnreachable, message: "Failed streaming ephemeral agent payload.")
            }
        }

        proc.terminationHandler = { [weak self] terminated in
            guard let self else { return }
            self.handleProcessExited(exitCode: terminated.terminationStatus)
        }

        // Wait for initial unsolicited `hello` frame (25s on Windows for first-run C# Add-Type + Session 1 bridge, 15s on POSIX)
        let helloTimeoutSeconds: Double = remoteOS.isWindows ? 25.0 : 15.0
        let helloMeta: [String: AgentVMJSONValue] = try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if !self._helloMetadata.isEmpty {
                let cached = self._helloMetadata
                lock.unlock()
                continuation.resume(returning: cached)
                return
            }
            self.helloContinuation = continuation
            lock.unlock()

            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.readLoop(stdoutFD: outFD, stdinHandle: stdinPipe, stdoutHandle: stdoutPipe, stderrHandle: stderrPipe)
            }

            DispatchQueue.global().asyncAfter(deadline: .now() + helloTimeoutSeconds) { [weak self] in
                guard let self else { return }
                self.lock.lock()
                let pending = self.helloContinuation
                self.helloContinuation = nil
                let errText = String(data: self.stderrAccumulator, encoding: .utf8) ?? ""
                self.lock.unlock()
                if let pending {
                    let classified = Self.classifySSHFailure(stderr: errText, exitCode: 255)
                    pending.resume(throwing: TransportError(code: classified.code, message: classified.message))
                }
            }
        }
        return helloMeta
    }

    private func ensureMacOSBootstrappedAgent(remoteArch: String) async throws -> String {
        guard let binaryURL = Self.locateBundledMacOSGuestAgentURL(),
              let binaryData = try? Data(contentsOf: binaryURL),
              !binaryData.isEmpty else {
            throw TransportError(
                code: .agentUnreachable,
                message: "Bundled ShermanStGuestAgent helper is missing from Sherman St.app. Rebuild with scripts/build-app.sh."
            )
        }
        #if arch(arm64)
        let localArch = "arm64"
        #else
        let localArch = "x86_64"
        #endif
        if !remoteArch.isEmpty && remoteArch != localArch {
            throw TransportError(
                code: .agentUnreachable,
                message: "Remote Mac architecture (\(remoteArch)) does not match bundled ShermanStGuestAgent (\(localArch))."
            )
        }

        let sha = SHA256.hash(data: binaryData).map { String(format: "%02x", $0) }.joined()
        let probeCmd = Self.macOSBootstrapProbeCommand(expectedSHA256: sha, pinnedRoot: profile.pinnedRemoteRoot)
        let probeArgs = Self.hardenedSSHArguments(
            profile: profile,
            knownHostsPath: knownHostsPath,
            privateKeyPath: privateKeyPath,
            remoteCommand: probeCmd
        )
        let probeResult = try await Self.runOneShotSSH(executablePath: sshExecutablePath, arguments: probeArgs, stdinData: nil)
        if probeResult.exitCode == 0 && probeResult.stdout.contains("__SHERMANST_AGENT_OK__") {
            return sha
        }
        guard probeResult.exitCode == 42 else {
            let classified = Self.classifySSHFailure(stderr: probeResult.stderr, exitCode: probeResult.exitCode)
            throw TransportError(code: classified.code, message: classified.message)
        }

        let uploadCmd = Self.macOSBootstrapUploadCommand(expectedSHA256: sha)
        let uploadArgs = Self.hardenedSSHArguments(
            profile: profile,
            knownHostsPath: knownHostsPath,
            privateKeyPath: privateKeyPath,
            remoteCommand: uploadCmd
        )
        let uploadResult = try await Self.runOneShotSSH(executablePath: sshExecutablePath, arguments: uploadArgs, stdinData: binaryData)
        guard uploadResult.exitCode == 0, uploadResult.stdout.contains("__SHERMANST_AGENT_UPLOADED__") else {
            let classified = Self.classifySSHFailure(stderr: uploadResult.stderr, exitCode: uploadResult.exitCode)
            throw TransportError(code: classified.code, message: classified.message)
        }
        return sha
    }

    private func ensureWindowsBootstrappedAgent() async throws {
        let sha = WindowsGuestAgentScript.agentSHA256
        let probeCmd = Self.windowsBootstrapProbeCommand(expectedSHA256: sha, pinnedRoot: profile.pinnedRemoteRoot)
        let probeArgs = Self.hardenedSSHArguments(
            profile: profile,
            knownHostsPath: knownHostsPath,
            privateKeyPath: privateKeyPath,
            remoteCommand: probeCmd
        )
        let probeResult = try await Self.runOneShotSSH(executablePath: sshExecutablePath, arguments: probeArgs, stdinData: nil)
        if probeResult.exitCode == 0 && probeResult.stdout.contains("__SHERMANST_AGENT_OK__") {
            return
        }
        guard probeResult.exitCode == 42 else {
            let classified = Self.classifySSHFailure(stderr: probeResult.stderr, exitCode: probeResult.exitCode)
            throw TransportError(code: classified.code, message: classified.message)
        }

        let uploadCmd = Self.windowsBootstrapUploadCommand(expectedSHA256: sha)
        let uploadArgs = Self.hardenedSSHArguments(
            profile: profile,
            knownHostsPath: knownHostsPath,
            privateKeyPath: privateKeyPath,
            remoteCommand: uploadCmd
        )
        let uploadData = Data(WindowsGuestAgentScript.scriptSource.utf8)
        let uploadResult = try await Self.runOneShotSSH(executablePath: sshExecutablePath, arguments: uploadArgs, stdinData: uploadData)
        guard uploadResult.exitCode == 0, uploadResult.stdout.contains("__SHERMANST_AGENT_UPLOADED__") else {
            let classified = Self.classifySSHFailure(stderr: uploadResult.stderr, exitCode: uploadResult.exitCode)
            throw TransportError(code: classified.code, message: classified.message)
        }
    }

    private func ensureBootstrappedAgent() async throws {
        let sha = LinuxGuestAgentScript.agentSHA256
        let probeCmd = Self.bootstrapProbeCommand(expectedSHA256: sha, pinnedRoot: profile.pinnedRemoteRoot)
        let probeArgs = Self.hardenedSSHArguments(
            profile: profile,
            knownHostsPath: knownHostsPath,
            privateKeyPath: privateKeyPath,
            remoteCommand: probeCmd
        )
        let probeResult = try await Self.runOneShotSSH(executablePath: sshExecutablePath, arguments: probeArgs, stdinData: nil)
        if probeResult.exitCode == 0 && probeResult.stdout.contains("__SHERMANST_AGENT_OK__") {
            return
        }
        guard probeResult.exitCode == 42 else {
            let classified = Self.classifySSHFailure(stderr: probeResult.stderr, exitCode: probeResult.exitCode)
            throw TransportError(code: classified.code, message: classified.message)
        }

        let uploadCmd = Self.bootstrapAtomicUploadCommand(expectedSHA256: sha)
        let uploadArgs = Self.hardenedSSHArguments(
            profile: profile,
            knownHostsPath: knownHostsPath,
            privateKeyPath: privateKeyPath,
            remoteCommand: uploadCmd
        )
        let uploadData = Data(LinuxGuestAgentScript.scriptSource.utf8)
        let uploadResult = try await Self.runOneShotSSH(executablePath: sshExecutablePath, arguments: uploadArgs, stdinData: uploadData)
        guard uploadResult.exitCode == 0, uploadResult.stdout.contains("__SHERMANST_AGENT_UPLOADED__") else {
            let classified = Self.classifySSHFailure(stderr: uploadResult.stderr, exitCode: uploadResult.exitCode)
            throw TransportError(code: classified.code, message: classified.message)
        }
    }

    // MARK: - GuestTransport Conformance

    func send(_ frame: AgentVMFrame) async throws {
        guard case let .success(wire) = AgentVMVsockFrameCodec.encodeV2Frame(frame) else {
            throw TransportError(code: .agentUnreachable, message: "Failed encoding v2 frame.")
        }
        let (fd, isClosed) = withStateLock { (stdinWriteFD, disconnected) }
        guard !isClosed, fd >= 0 else {
            throw TransportError(code: .agentUnreachable, message: "Remote SSH transport is disconnected.")
        }
        let ok = withWriteLock { Self.writeAll(wire, to: fd) }
        if !ok {
            throw TransportError(code: .agentUnreachable, message: "Failed writing frame to SSH pipe.")
        }
    }

    func incomingFrames() -> AsyncThrowingStream<AgentVMFrame, Error> {
        let token = UUID()
        return AsyncThrowingStream { continuation in
            lock.lock()
            if disconnected {
                lock.unlock()
                continuation.finish()
                return
            }
            frameContinuations[token] = continuation
            lock.unlock()

            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                self.lock.lock()
                self.frameContinuations.removeValue(forKey: token)
                self.lock.unlock()
            }
        }
    }

    func disconnect() async {
        let snapshot = withStateLock { () -> (Bool, Process?, Pipe?, [String: PendingRPC], [UInt32: PendingUploadAck], [UInt32: DownloadBuffer], [UUID: AsyncThrowingStream<AgentVMFrame, Error>.Continuation], CheckedContinuation<[String: AgentVMJSONValue], Error>?) in
            let wasDisconnected = disconnected
            disconnected = true
            let proc = process
            process = nil
            let inPipe = stdinPipe
            stdinPipe = nil
            stdinWriteFD = -1
            stdoutReadFD = -1
            let rpcs = pendingRPCs
            pendingRPCs.removeAll()
            let uploads = pendingUploads
            pendingUploads.removeAll()
            let downloads = activeDownloads
            activeDownloads.removeAll()
            let streams = frameContinuations
            frameContinuations.removeAll()
            let pendingHello = helloContinuation
            helloContinuation = nil
            videoFrameHandler = nil
            return (wasDisconnected, proc, inPipe, rpcs, uploads, downloads, streams, pendingHello)
        }
        let (wasDisconnected, proc, inPipe, rpcs, uploads, downloads, streams, pendingHello) = snapshot

        try? inPipe?.fileHandleForWriting.close()
        if !wasDisconnected, let proc, proc.isRunning {
            proc.terminate()
        }
        let err = TransportError(code: .agentUnreachable, message: "Remote SSH session closed.")
        pendingHello?.resume(throwing: err)
        for (_, call) in rpcs { call.continuation.resume(throwing: err) }
        for (_, up) in uploads { up.continuation.resume(throwing: err) }
        for (_, dl) in downloads { dl.continuation.resume(throwing: err) }
        for (_, stream) in streams { stream.finish() }
    }

    // MARK: - High-Level RPC, Cancel, & Pipelined Binary File Streams

    func dispatchRPC(
        id: String = UUID().uuidString.lowercased(),
        method: String,
        arguments: [String: AgentVMJSONValue] = [:],
        streamID: UInt32? = nil,
        timeoutSeconds: Int = 60,
        onChunk: (@Sendable (AgentVMVsockResponse) -> Void)? = nil
    ) async throws -> AgentVMVsockResponse {
        let sid = streamID ?? nextStreamID()
        let req = AgentVMVsockRequest(id: id, method: method, arguments: arguments)
        guard case let .success(payloadData) = encodeJSONObject(req) else {
            throw TransportError(code: .agentUnreachable, message: "Failed encoding RPC request.")
        }
        let frame = AgentVMFrame(kind: .rpcRequest, streamID: sid, payload: payloadData)

        return try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            guard !disconnected, stdinWriteFD >= 0 else {
                lock.unlock()
                continuation.resume(throwing: TransportError(code: .agentUnreachable, message: "Remote SSH session is disconnected."))
                return
            }
            pendingRPCs[req.id] = PendingRPC(onEvent: onChunk, continuation: continuation)
            let fd = stdinWriteFD
            lock.unlock()

            guard case let .success(wire) = AgentVMVsockFrameCodec.encodeV2Frame(frame) else {
                lock.lock()
                let removed = pendingRPCs.removeValue(forKey: req.id)
                lock.unlock()
                removed?.continuation.resume(throwing: TransportError(code: .agentUnreachable, message: "Failed encoding v2 RPC frame."))
                return
            }

            writeLock.lock()
            let ok = Self.writeAll(wire, to: fd)
            writeLock.unlock()
            if !ok {
                lock.lock()
                let removed = pendingRPCs.removeValue(forKey: req.id)
                lock.unlock()
                removed?.continuation.resume(throwing: TransportError(code: .agentUnreachable, message: "Failed writing RPC frame to SSH pipe."))
                return
            }

            let timeoutNS = UInt64(max(5, timeoutSeconds)) * 1_000_000_000
            Task.detached { [weak self] in
                try? await Task.sleep(nanoseconds: timeoutNS)
                guard let self else { return }
                let timedOut = self.withStateLock { self.pendingRPCs.removeValue(forKey: req.id) }
                timedOut?.continuation.resume(throwing: TransportError(code: .sshTimeout, message: "Timed out after \(timeoutSeconds)s waiting for remote '\(method)'."))
            }
        }
    }

    func sendCancel(operationID: String, reason: String = "kill-switch") async {
        let cancelPayload = AgentVMCancelPayload(operationID: operationID, reason: reason)
        if case let .success(wire) = AgentVMVsockFrameCodec.encodeV2JSON(cancelPayload, kind: .rpcCancel, streamID: 0) {
            let (fd, isClosed) = withStateLock { (stdinWriteFD, disconnected) }
            if !isClosed, fd >= 0 {
                _ = withWriteLock { Self.writeAll(wire, to: fd) }
            }
        }
    }

    func pushBinaryData(
        _ data: Data,
        transferID: String,
        targetPath: String,
        expectedSHA256: String,
        onProgress: (@Sendable (UInt64) -> Void)? = nil
    ) async throws -> AgentVMFileAckPayload {
        guard data.count <= ProjectWorkspaceSecurity.maximumBridgeTransferBytes else {
            throw TransportError(
                code: .payloadTooLarge,
                message: "Transfer size (\(data.count) bytes) exceeds \(ProjectWorkspaceSecurity.maximumBridgeTransferBytes) byte bridge limit."
            )
        }
        let streamID = nextStreamID()
        let beginResp = try await dispatchRPC(
            method: "bridge.begin_upload",
            arguments: [
                "transfer_id": .string(transferID),
                "stream_id": .int(Int(streamID)),
                "target_path": .string(targetPath),
                "expected_size": .int(data.count),
                "expected_sha256": .string(expectedSHA256)
            ],
            streamID: streamID,
            timeoutSeconds: 30
        )
        guard beginResp.ok else {
            let msg = beginResp.errorMessage ?? "Remote host rejected bridge.begin_upload."
            throw TransportError(code: RemoteTargetErrorCode.classify(errorMessage: msg), message: msg)
        }

        let ackFuture: AgentVMFileAckPayload = try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            pendingUploads[streamID] = PendingUploadAck(onProgress: onProgress, continuation: continuation)
            lock.unlock()

            Task.detached { [weak self] in
                guard let self else { return }
                do {
                    var offset = 0
                    let chunkLimit = AgentVMVsockFrameCodec.maximumFileChunkBytes
                    while offset < data.count {
                        let end = min(offset + chunkLimit, data.count)
                        let slice = Data(data[offset..<end])
                        try await self.send(AgentVMFrame(kind: .fileChunk, streamID: streamID, payload: slice))
                        offset = end
                        onProgress?(UInt64(offset))
                    }
                } catch {
                    let failed = self.withStateLock { self.pendingUploads.removeValue(forKey: streamID) }
                    failed?.continuation.resume(throwing: error)
                }
            }
        }
        guard ackFuture.committed else {
            let msg = ackFuture.errorMessage ?? "Remote upload SHA-256 commit verification failed."
            throw TransportError(code: RemoteTargetErrorCode.classify(errorMessage: msg), message: msg)
        }
        return ackFuture
    }

    func pullBinaryData(
        transferID: String,
        targetPath: String,
        onProgress: (@Sendable (UInt64, UInt64?) -> Void)? = nil
    ) async throws -> (data: Data, sha256: String) {
        let streamID = nextStreamID()
        return try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            activeDownloads[streamID] = DownloadBuffer(
                transferID: transferID,
                streamID: streamID,
                onProgress: onProgress,
                continuation: continuation
            )
            lock.unlock()

            Task.detached { [weak self] in
                guard let self else { return }
                do {
                    let resp = try await self.dispatchRPC(
                        method: "bridge.begin_download",
                        arguments: [
                            "transfer_id": .string(transferID),
                            "stream_id": .int(Int(streamID)),
                            "target_path": .string(targetPath)
                        ],
                        streamID: streamID,
                        timeoutSeconds: 60
                    )
                    if !resp.ok {
                        let dl = self.withStateLock { self.activeDownloads.removeValue(forKey: streamID) }
                        let msg = resp.errorMessage ?? "bridge.begin_download failed."
                        dl?.continuation.resume(throwing: TransportError(code: RemoteTargetErrorCode.classify(errorMessage: msg), message: msg))
                    } else if let reportedSize = resp.metadata?["total_bytes"]?.intValue ?? resp.metadata?["size"]?.intValue,
                              reportedSize > ProjectWorkspaceSecurity.maximumBridgeTransferBytes {
                        let dl = self.withStateLock { self.activeDownloads.removeValue(forKey: streamID) }
                        dl?.continuation.resume(throwing: TransportError(
                            code: .payloadTooLarge,
                            message: "Remote file size (\(reportedSize) bytes) exceeds \(ProjectWorkspaceSecurity.maximumBridgeTransferBytes) byte bridge limit."
                        ))
                    }
                } catch {
                    let dl = self.withStateLock { self.activeDownloads.removeValue(forKey: streamID) }
                    dl?.continuation.resume(throwing: error)
                }
            }
        }
    }

    // MARK: - Frame Reader & Dispatch Loop

    private func readLoop(stdoutFD: Int32, stdinHandle: Pipe, stdoutHandle: Pipe, stderrHandle: Pipe) {
        _ = (stdinHandle, stdoutHandle, stderrHandle) // Retain pipes for read lifetime
        while true {
            guard case let .success(header) = Self.readExact(count: AgentVMVsockFrameCodec.headerByteCount, from: stdoutFD),
                  case let .success(length) = AgentVMVsockFrameCodec.v2BodyLength(fromHeader: header),
                  case let .success(body) = Self.readExact(count: length, from: stdoutFD),
                  case let .success(frame) = AgentVMVsockFrameCodec.decodeV2Frame(fromBody: body, legacyDefaultKind: .rpcResponse) else {
                break
            }

            lock.lock()
            let listeners = Array(frameContinuations.values)
            lock.unlock()
            for stream in listeners {
                stream.yield(frame)
            }

            switch frame.kind {
            case .rpcEvent:
                if let meta = Self.decodeHelloEventPayload(from: frame.payload) {
                    lock.lock()
                    self._helloMetadata = meta
                    if let capsObj = meta["capabilities"],
                       case let .object(capMap) = capsObj {
                        self._capabilities = GuestCapabilities(metadata: capMap)
                    }
                    let waitingHello = self.helloContinuation
                    self.helloContinuation = nil
                    lock.unlock()
                    waitingHello?.resume(returning: meta)
                    continue
                }
                if case let .success(chunkResp) = AgentVMVsockFrameCodec.decodePayload(AgentVMVsockResponse.self, from: frame.payload) {
                    lock.lock()
                    let rpc = pendingRPCs[chunkResp.id]
                    lock.unlock()
                    rpc?.onEvent?(chunkResp)
                }

            case .rpcResponse:
                guard case let .success(resp) = AgentVMVsockFrameCodec.decodePayload(AgentVMVsockResponse.self, from: frame.payload) else {
                    continue
                }
                if resp.kind == .stdoutChunk || resp.kind == .stderrChunk {
                    lock.lock()
                    let rpc = pendingRPCs[resp.id]
                    lock.unlock()
                    rpc?.onEvent?(resp)
                } else {
                    lock.lock()
                    let rpc = pendingRPCs.removeValue(forKey: resp.id)
                    lock.unlock()
                    rpc?.continuation.resume(returning: resp)
                }

            case .fileChunk:
                lock.lock()
                let dl = activeDownloads[frame.streamID]
                let exceededLimit: Bool
                if let dl {
                    if dl.data.count + frame.payload.count > ProjectWorkspaceSecurity.maximumBridgeTransferBytes {
                        activeDownloads.removeValue(forKey: frame.streamID)
                        exceededLimit = true
                    } else {
                        dl.data.append(frame.payload)
                        dl.hasher.update(data: frame.payload)
                        exceededLimit = false
                    }
                } else {
                    exceededLimit = false
                }
                lock.unlock()
                if let dl {
                    if exceededLimit {
                        dl.continuation.resume(throwing: TransportError(
                            code: .payloadTooLarge,
                            message: "Remote download stream exceeded \(ProjectWorkspaceSecurity.maximumBridgeTransferBytes) byte bridge limit."
                        ))
                    } else {
                        dl.onProgress?(UInt64(dl.data.count), nil)
                    }
                }

            case .fileAck:
                guard case let .success(ack) = AgentVMVsockFrameCodec.decodePayload(AgentVMFileAckPayload.self, from: frame.payload) else {
                    continue
                }
                lock.lock()
                let uploadPending = ack.committed || ack.errorMessage != nil
                    ? pendingUploads.removeValue(forKey: frame.streamID)
                    : pendingUploads[frame.streamID]
                let downloadBuffer = ack.committed || ack.errorMessage != nil
                    ? activeDownloads.removeValue(forKey: frame.streamID)
                    : nil
                lock.unlock()

                if let uploadPending {
                    if ack.committed || ack.errorMessage != nil {
                        uploadPending.continuation.resume(returning: ack)
                    } else {
                        uploadPending.onProgress?(ack.ackedOffset)
                    }
                }
                if let downloadBuffer {
                    let computedSHA = Data(downloadBuffer.hasher.finalize()).map { String(format: "%02x", $0) }.joined()
                    if !ack.committed {
                        let msg = ack.errorMessage ?? "Remote bridge pull aborted."
                        downloadBuffer.continuation.resume(throwing: TransportError(code: RemoteTargetErrorCode.classify(errorMessage: msg), message: msg))
                    } else if let expected = ack.sha256?.lowercased(), expected != computedSHA {
                        downloadBuffer.continuation.resume(throwing: TransportError(code: .invalidArgument, message: "SHA256_MISMATCH on pulled file."))
                    } else {
                        downloadBuffer.continuation.resume(returning: (downloadBuffer.data, computedSHA))
                    }
                }

            case .videoFrame:
                guard frame.payload.count > 8 else { continue }
                let p = frame.payload
                let s = p.startIndex
                let logicalWidth = (Int(p[s]) << 8) | Int(p[p.index(s, offsetBy: 1)])
                let logicalHeight = (Int(p[p.index(s, offsetBy: 2)]) << 8) | Int(p[p.index(s, offsetBy: 3)])
                let seq: UInt32 =
                    (UInt32(p[p.index(s, offsetBy: 4)]) << 24) |
                    (UInt32(p[p.index(s, offsetBy: 5)]) << 16) |
                    (UInt32(p[p.index(s, offsetBy: 6)]) << 8) |
                    UInt32(p[p.index(s, offsetBy: 7)])
                let jpegData = Data(p.dropFirst(8))
                lock.lock()
                let handler = videoFrameHandler
                lock.unlock()
                handler?(logicalWidth, logicalHeight, seq, jpegData)

            case .rpcRequest, .rpcCancel:
                continue
            }
        }
        handleProcessExited(exitCode: process?.isRunning == false ? process!.terminationStatus : 255)
    }

    private func handleProcessExited(exitCode: Int32) {
        lock.lock()
        guard !disconnected else {
            lock.unlock()
            return
        }
        disconnected = true
        let errText = String(data: stderrAccumulator, encoding: .utf8) ?? ""
        let classified = Self.classifySSHFailure(stderr: errText, exitCode: exitCode)
        let err = TransportError(code: classified.code, message: classified.message)
        let waitingHello = helloContinuation
        helloContinuation = nil
        let rpcs = pendingRPCs
        pendingRPCs.removeAll()
        let uploads = pendingUploads
        pendingUploads.removeAll()
        let downloads = activeDownloads
        activeDownloads.removeAll()
        let streams = frameContinuations
        frameContinuations.removeAll()
        lock.unlock()

        waitingHello?.resume(throwing: err)
        for (_, call) in rpcs { call.continuation.resume(throwing: err) }
        for (_, up) in uploads { up.continuation.resume(throwing: err) }
        for (_, dl) in downloads { dl.continuation.resume(throwing: err) }
        for (_, stream) in streams { stream.finish(throwing: err) }
    }

    // MARK: - Low-Level Pipe & Subprocess Helpers

    private func encodeJSONObject<T: Encodable>(_ value: T) -> Result<Data, AgentVMVsockFrameError> {
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            return .success(try encoder.encode(value))
        } catch {
            return .failure(.invalidJSON)
        }
    }

    private static func readExact(count: Int, from fd: Int32) -> Result<Data, AgentVMVsockFrameError> {
        var buffer = Data(count: count)
        var offset = 0
        while offset < count {
            let n = buffer.withUnsafeMutableBytes { raw in
                guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return -1 }
                return Darwin.read(fd, base.advanced(by: offset), count - offset)
            }
            if n == 0 { return .failure(.truncatedHeader) }
            if n < 0 {
                if errno == EINTR { continue }
                return .failure(.truncatedPayload)
            }
            offset += n
        }
        return .success(buffer)
    }

    private static func writeAll(_ data: Data, to fd: Int32) -> Bool {
        var offset = 0
        while offset < data.count {
            let n = data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return -1 }
                return Darwin.write(fd, base.advanced(by: offset), data.count - offset)
            }
            if n < 0 {
                if errno == EINTR { continue }
                return false
            }
            if n == 0 { return false }
            offset += n
        }
        return true
    }

    static func runOneShotSSH(
        executablePath: String = "/usr/bin/ssh",
        arguments: [String],
        stdinData: Data?,
        environmentOverrides: [String: String]? = nil
    ) async throws -> (exitCode: Int32, stdout: String, stderr: String) {
        try await Task.detached(priority: .userInitiated) {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: executablePath)
            proc.arguments = arguments
            if let environmentOverrides {
                var env = ProcessInfo.processInfo.environment
                for (k, v) in environmentOverrides { env[k] = v }
                proc.environment = env
            }
            let outPipe = Pipe()
            let errPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = errPipe

            if let stdinData {
                let inPipe = Pipe()
                proc.standardInput = inPipe
                try proc.run()
                let fd = inPipe.fileHandleForWriting.fileDescriptor
                _ = Self.writeAll(stdinData, to: fd)
                try? inPipe.fileHandleForWriting.close()
            } else {
                proc.standardInput = FileHandle.nullDevice
                try proc.run()
            }

            let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            return (
                proc.terminationStatus,
                String(data: outData, encoding: .utf8) ?? "",
                String(data: errData, encoding: .utf8) ?? ""
            )
        }.value
    }
}
