import Foundation
import ShermanStCore

extension CanonicalToolDispatcher {

    func handleTerminalSpawn(
        operationID: String,
        arguments: [String: Any],
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        guard let rawCommand = arguments["command"] as? String,
              !rawCommand.contains("\0") else {
            return .error("Invalid terminal.spawn arguments: command is required.")
        }
        let trimmed = rawCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, rawCommand.count <= 16_384 else {
            return .error("Invalid terminal.spawn arguments: command must be 1-16,384 chars.")
        }
        let workingDirectory = (arguments["working_directory"] as? String)
        let cols = integerArgument(arguments["cols"], min: 40, max: 300) ?? 120
        let rows = integerArgument(arguments["rows"], min: 10, max: 120) ?? 40
        let ttlSeconds = integerArgument(arguments["ttl_seconds"], min: 30, max: 1_800) ?? 300
        let initialWaitMs = integerArgument(arguments["initial_wait_ms"], min: 0, max: 3_000) ?? 250

        let targetSummary = String(rawCommand.prefix(120))
        let scope = ScopedDispatchContext.current
        let scopeID = scope?.scopeID ?? .defaultScope

        if let profile = scope?.profile {
            guard profile.terminalEnabled else {
                let msg = "Terminal execution is disabled for \(scope?.connectionID.displayName ?? "connection") → \(scope?.targetDisplayName ?? "target")."
                await record(transport: transport, operation: "terminal.spawn", target: targetSummary, outcome: .denied, detail: msg)
                return .error(msg)
            }
            if let deniedPattern = profile.isCommandDenied(rawCommand) {
                let msg = "Blocked: command matches denied pattern '\(deniedPattern)' in \(scope?.connectionID.displayName ?? "connection") → \(scope?.targetDisplayName ?? "target")."
                await record(transport: transport, operation: "terminal.spawn", target: targetSummary, outcome: .blocked, detail: msg)
                return .error(msg)
            }
        }

        let routingMode = await evaluateRouting(for: .terminalSpawn)
        switch routingMode {
        case let .failClosed(reason):
            await record(transport: transport, operation: "terminal.spawn", target: targetSummary, outcome: .blocked, detail: reason)
            return .error(reason)
        case .dispatchToRemoteSSH, .dispatchToGuestVM:
            let label = (routingMode == .dispatchToRemoteSSH) ? "Remote SSH" : "Agent VM"
            return .error("UNSUPPORTED_ON_TARGET: Interactive PTY sessions (terminal.spawn/stdin/poll) currently run on Local Mac / Virtual Display; use terminal.run on \(label) instead.")
        case .executeOnHost, .dispatchToVirtualDisplay:
            break
        }

        let classification = TerminalCommandEffectClassifier.classify(rawCommand)
        switch classification {
        case .permanentDeletion(let summary):
            await record(transport: transport, operation: "terminal.spawn", target: targetSummary, outcome: .blocked, detail: "Blocked permanent deletion command: \(summary)")
            return .error("Blocked: \(summary). Permanent deletion is disabled; use file.move_to_trash instead.")

        case .criticalSecurityChange(let setting):
            let binding = ApprovalBinding.criticalSetting(name: setting, requestedValueSummary: targetSummary, requestedValueFingerprint: sha256Hex(rawCommand))
            let requirement = ApprovalRequirement.criticalSecuritySetting(setting: setting)
            let approved = await requestAndAwaitApproval(requestID: operationID, requirement: requirement, binding: binding)
            guard approved else {
                await record(transport: transport, operation: "terminal.spawn", target: targetSummary, outcome: .denied, detail: "Critical security change approval declined or expired (\(setting)).")
                return .error("Command denied: local approval for critical security setting change (\(setting)) was declined or expired.")
            }

        case .contentReadRequiresClassification:
            if let denial = await authorizeSupervisedTerminalCommand(
                operationID: operationID,
                command: rawCommand,
                targetSummary: targetSummary,
                effectSummary: "PTY content-read command requires local review: \(targetSummary)",
                transport: transport
            ) {
                return .error(denial)
            }

        case .uncertainDestructiveEffect(let summary):
            if let denial = await authorizeSupervisedTerminalCommand(
                operationID: operationID,
                command: rawCommand,
                targetSummary: targetSummary,
                effectSummary: "\(summary) — PTY command: \(targetSummary)",
                transport: transport
            ) {
                return .error(denial)
            }

        case .routine:
            break
        }

        let resolvedDir = TerminalExecutionPolicy.resolveWorkingDirectory(
            workingDirectory,
            homeDirectory: NSHomeDirectory()
        )
        if let err = resolvedDir.error {
            await record(transport: transport, operation: "terminal.spawn", target: targetSummary, outcome: .blocked, detail: err)
            return .error(err)
        }

        let sshSettings = await MainActor.run { currentScopeTerminalEnvironmentSettings() }
        let isolatedTempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("shermanst-pty-tmp-\(UUID().uuidString.lowercased().prefix(12))", isDirectory: true)
        try? FileManager.default.createDirectory(at: isolatedTempDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let childEnv = TerminalExecutionPolicy.buildSubprocessEnvironment(
            homeDirectory: NSHomeDirectory(),
            isolatedTempDirectory: isolatedTempDir.path,
            forwardSSHAgentSocket: sshSettings.forwardSSHAgentSocket
        )

        let spawnRes = await InteractivePTYSessionManager.shared.spawn(
            scopeID: scopeID,
            command: rawCommand,
            workingDirectory: resolvedDir.path,
            environment: childEnv,
            cols: cols,
            rows: rows,
            ttlSeconds: ttlSeconds,
            initialWaitMs: initialWaitMs,
            userZshStartup: sshSettings.loadUserZshStartupFiles,
            forwardSSHAgentSocket: sshSettings.forwardSSHAgentSocket
        )

        switch spawnRes {
        case let .failure(err):
            // Clean up isolated temp directory immediately on failed spawn.
            try? FileManager.default.removeItem(at: isolatedTempDir)
            await record(transport: transport, operation: "terminal.spawn", target: targetSummary, outcome: .failed, detail: err.localizedDescription)
            return .error(err.localizedDescription)
        case let .success(ok):
            let payload: [String: Any] = [
                "status": "ok",
                "session_id": ok.sessionID,
                "pid": ok.pid,
                "state": ok.state.rawValue,
                "initial_output": ok.initialOutput,
                "next_cursor": ok.nextCursor,
                "ttl_seconds": ok.ttlSeconds,
                "working_directory": resolvedDir.path
            ]
            let data = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .prettyPrinted])) ?? Data()
            await record(transport: transport, operation: "terminal.spawn", target: ok.sessionID, outcome: .succeeded, detail: "Spawned supervised PTY session (pid=\(ok.pid), ttl=\(ok.ttlSeconds)s).")
            return .ok(String(data: data, encoding: .utf8) ?? "{}")
        }
    }

    func handleTerminalStdin(
        operationID: String,
        arguments: [String: Any],
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        guard let sessionID = boundedString(arguments["session_id"], max: 128) else {
            return .error("Invalid terminal.stdin arguments: session_id is required.")
        }
        let rawData = arguments["data"] as? String
        let appendNewline = arguments["append_newline"].flatMap { booleanArgument($0) } ?? false
        let signal: PTYSignalKind?
        if let rawSig = arguments["signal"] as? String {
            guard let parsed = PTYSignalKind(rawValue: rawSig) else {
                return .error("Invalid PTY signal '\(rawSig)'.")
            }
            signal = parsed
        } else {
            signal = nil
        }

        let scope = ScopedDispatchContext.current
        let scopeID = scope?.scopeID ?? .defaultScope

        if let rawData, !rawData.isEmpty {
            if let profile = scope?.profile {
                guard profile.terminalEnabled else {
                    let msg = "Terminal execution is disabled for \(scope?.connectionID.displayName ?? "connection") → \(scope?.targetDisplayName ?? "target")."
                    await record(transport: transport, operation: "terminal.stdin", target: sessionID, outcome: .denied, detail: msg)
                    return .error(msg)
                }
            }
            // Buffer partial chunks and classify complete submitted lines.
            let linesToClassify = PTYStdinLineBuffer.shared.push(
                sessionKey: "\(scopeID.rawValue)|\(sessionID)",
                chunk: rawData,
                appendNewline: appendNewline
            )
            for line in linesToClassify {
                let trimmedLine = line.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmedLine.isEmpty else { continue }
                if let profile = scope?.profile, let deniedPattern = profile.isCommandDenied(trimmedLine) {
                    let msg = "Blocked: input matches denied pattern '\(deniedPattern)'."
                    await record(transport: transport, operation: "terminal.stdin", target: sessionID, outcome: .blocked, detail: msg)
                    return .error(msg)
                }
                switch TerminalCommandEffectClassifier.classify(trimmedLine) {
                case .permanentDeletion(let summary):
                    await record(transport: transport, operation: "terminal.stdin", target: sessionID, outcome: .blocked, detail: "Blocked permanent deletion input: \(summary)")
                    return .error("Blocked: \(summary). Permanent deletion is disabled.")
                case .criticalSecurityChange(let setting):
                    let binding = ApprovalBinding.criticalSetting(name: setting, requestedValueSummary: String(trimmedLine.prefix(80)), requestedValueFingerprint: sha256Hex(trimmedLine))
                    let approved = await requestAndAwaitApproval(requestID: operationID, requirement: .criticalSecuritySetting(setting: setting), binding: binding)
                    guard approved else {
                        await record(transport: transport, operation: "terminal.stdin", target: sessionID, outcome: .denied, detail: "Critical security change input declined.")
                        return .error("PTY input denied: approval declined or expired.")
                    }
                case .contentReadRequiresClassification:
                    if let denial = await authorizeSupervisedTerminalCommand(
                        operationID: operationID,
                        command: trimmedLine,
                        targetSummary: sessionID,
                        effectSummary: "Content-read command requires classification — PTY stdin on \(sessionID)",
                        transport: transport
                    ) {
                        return .error(denial)
                    }
                case .uncertainDestructiveEffect(let summary):
                    if let denial = await authorizeSupervisedTerminalCommand(
                        operationID: operationID,
                        command: trimmedLine,
                        targetSummary: sessionID,
                        effectSummary: "\(summary) — PTY stdin on \(sessionID)",
                        transport: transport
                    ) {
                        return .error(denial)
                    }
                case .routine:
                    break
                }
            }
        }

        let res = InteractivePTYSessionManager.shared.sendInput(
            scopeID: scopeID,
            sessionID: sessionID,
            data: rawData,
            appendNewline: appendNewline,
            signal: signal
        )
        switch res {
        case let .failure(err):
            await record(transport: transport, operation: "terminal.stdin", target: sessionID, outcome: .blocked, detail: err.localizedDescription)
            return .error(err.localizedDescription)
        case let .success(ok):
            var payload: [String: Any] = [
                "status": "ok",
                "session_id": ok.sessionID,
                "bytes_sent": ok.bytesSent,
                "state": ok.state.rawValue
            ]
            if let sig = ok.signalSent { payload["signal_sent"] = sig }
            let encoded = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .prettyPrinted])) ?? Data()
            await record(transport: transport, operation: "terminal.stdin", target: ok.sessionID, outcome: .succeeded, detail: "Sent \(ok.bytesSent) byte(s)\(ok.signalSent.map { " + \($0)" } ?? "") to PTY.")
            return .ok(String(data: encoded, encoding: .utf8) ?? "{}")
        }
    }

    func handleTerminalPoll(
        arguments: [String: Any],
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        guard let sessionID = boundedString(arguments["session_id"], max: 128) else {
            return .error("Invalid terminal.poll arguments: session_id is required.")
        }
        let cursor = integerArgument(arguments["cursor"], min: 0, max: Int.max)
        let waitMs = integerArgument(arguments["wait_ms"], min: 0, max: 5_000) ?? 0
        let maxBytes = integerArgument(arguments["max_bytes"], min: 256, max: 131_072) ?? 32_768
        let terminateIfDone = arguments["terminate_if_done"].flatMap { booleanArgument($0) } ?? false

        let scopeID = ScopedDispatchContext.current?.scopeID ?? .defaultScope
        switch await InteractivePTYSessionManager.shared.poll(
            scopeID: scopeID,
            sessionID: sessionID,
            cursor: cursor,
            waitMs: waitMs,
            maxBytes: maxBytes,
            terminateIfDone: terminateIfDone
        ) {
        case let .failure(err):
            await record(transport: transport, operation: "terminal.poll", target: sessionID, outcome: .blocked, detail: err.localizedDescription)
            return .error(err.localizedDescription)
        case let .success(polled):
            var payload: [String: Any] = [
                "status": "ok",
                "session_id": polled.sessionID,
                "state": polled.state.rawValue,
                "output": polled.output,
                "next_cursor": polled.nextCursor,
                "dropped_bytes": polled.droppedBytes,
                "elapsed_ms": polled.elapsedMs
            ]
            if let ec = polled.exitCode { payload["exit_code"] = ec }
            let encoded = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .prettyPrinted])) ?? Data()
            return .ok(String(data: encoded, encoding: .utf8) ?? "{}")
        }
    }

    @MainActor
    private func currentScopeTerminalEnvironmentSettings() -> (forwardSSHAgentSocket: Bool, loadUserZshStartupFiles: Bool) {
        if let profile = ScopedDispatchContext.current?.profile {
            return (profile.forwardSSHAgentSocket, profile.loadUserZshStartupFiles)
        }
        let defaults = UserDefaults.standard
        return (
            defaults.bool(forKey: "ShermanSt.TerminalForwardSSHAgentSocket"),
            defaults.bool(forKey: "ShermanSt.TerminalLoadUserZshStartup")
        )
    }
}

/// Thread-safe per-session line buffer so `terminal.stdin` classifies complete submitted lines
/// rather than letting fragmented chunks split a dangerous command or secret read across calls.
final class PTYStdinLineBuffer: @unchecked Sendable {
    static let shared = PTYStdinLineBuffer()

    private let lock = NSLock()
    private var buffers: [String: String] = [:]
    private let maxBufferedChars = 16_384

    private init() {}

    func push(sessionKey: String, chunk: String, appendNewline: Bool) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        var current = (buffers[sessionKey] ?? "") + chunk
        if appendNewline {
            current.append("\n")
        }
        var completeLines: [String] = []
        while let nlIdx = current.firstIndex(where: { $0 == "\n" || $0 == "\r" }) {
            let line = String(current[..<nlIdx])
            completeLines.append(line)
            current = String(current[current.index(after: nlIdx)...])
        }
        if current.count > maxBufferedChars {
            completeLines.append(current)
            current = ""
        }
        if current.isEmpty {
            buffers.removeValue(forKey: sessionKey)
        } else {
            buffers[sessionKey] = current
        }
        return completeLines
    }
}
