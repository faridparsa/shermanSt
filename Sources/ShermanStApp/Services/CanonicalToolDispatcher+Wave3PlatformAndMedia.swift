import AppKit
import CoreGraphics
import CryptoKit
import Foundation
import ShermanStCore

extension CanonicalToolDispatcher {

    // MARK: - Helpers

    func activeEffectiveExecutionMode() async -> ExecutionTargetMode {
        if let activeScope = ScopedDispatchContext.current {
            return activeScope.targetID.executionTargetMode
        }
        return await MainActor.run {
            guiPolicyStore.executionTargetMode
        }
    }

    static func sha256HexString(_ raw: String) -> String {
        let digest = SHA256.hash(data: Data(raw.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func anyToAgentVMJSON(_ value: Any) -> AgentVMJSONValue? {
        switch value {
        case is NSNull:
            return .null
        case let b as Bool:
            return .bool(b)
        case let n as NSNumber:
            if CFGetTypeID(n) == CFBooleanGetTypeID() {
                return .bool(n.boolValue)
            }
            let d = n.doubleValue
            if d.rounded() == d && d >= Double(Int.min) && d <= Double(Int.max) && !(value is Double) {
                return .int(n.intValue)
            }
            if d.rounded(.towardZero) == d && CFNumberIsFloatType(n) == false {
                return .int(n.intValue)
            }
            return .double(d)
        case let s as String:
            return .string(s)
        case let arr as [Any]:
            return .array(arr.compactMap { anyToAgentVMJSON($0) })
        case let dict as [String: Any]:
            var obj: [String: AgentVMJSONValue] = [:]
            for (k, v) in dict {
                if let converted = anyToAgentVMJSON(v) {
                    obj[k] = converted
                }
            }
            return .object(obj)
        default:
            return nil
        }
    }

    static func anyDictionaryToAgentVMJSON(_ dict: [String: Any]) -> [String: AgentVMJSONValue] {
        var out: [String: AgentVMJSONValue] = [:]
        for (k, v) in dict {
            if let converted = anyToAgentVMJSON(v) {
                out[k] = converted
            }
        }
        return out
    }

    static func agentVMJSONToAny(_ value: AgentVMJSONValue) -> Any {
        switch value {
        case .null:
            return NSNull()
        case let .bool(b):
            return b
        case let .int(i):
            return i
        case let .double(d):
            return d
        case let .string(s):
            return s
        case let .array(arr):
            return arr.map { agentVMJSONToAny($0) }
        case let .object(obj):
            var dict: [String: Any] = [:]
            for (k, v) in obj {
                dict[k] = agentVMJSONToAny(v)
            }
            return dict
        }
    }

    func dispatchForwardedGuestJSON(
        operation: String,
        operationID: String,
        arguments: [String: Any],
        isRemoteSSH: Bool,
        targetLabel: String,
        timeoutSeconds: Int = 20,
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        do {
            let rpcArgs = Self.anyDictionaryToAgentVMJSON(arguments)
            let response = try await dispatchTargetRPC(
                method: operation,
                arguments: rpcArgs,
                isRemoteSSH: isRemoteSSH,
                operationID: operationID,
                timeoutSeconds: timeoutSeconds
            )
            if !response.ok {
                let err = response.errorMessage ?? "\(operation) failed on \(isRemoteSSH ? "Remote SSH" : "Agent VM") target."
                await record(transport: transport, operation: operation, target: targetLabel, outcome: .failed, detail: err)
                return .error(err)
            }

            var payload: [String: Any] = [
                "status": "ok",
                "execution_target": isRemoteSSH ? "remote_ssh" : "agent_vm"
            ]
            if let text = response.text, !text.isEmpty {
                payload["message"] = text
            }
            if let metadata = response.metadata {
                for (k, v) in metadata {
                    payload[k] = Self.agentVMJSONToAny(v)
                }
            }
            let data = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .prettyPrinted])) ?? Data()
            await record(transport: transport, operation: operation, target: targetLabel, outcome: .succeeded, detail: response.text ?? "\(operation) completed on \(isRemoteSSH ? "Remote SSH" : "Agent VM").")
            return .ok(String(data: data, encoding: .utf8) ?? "{\"status\":\"ok\"}")
        } catch {
            let msg = error.localizedDescription
            await record(transport: transport, operation: operation, target: targetLabel, outcome: .failed, detail: msg)
            return .error(msg)
        }
    }

    // MARK: - Phase 7: macos.applescript

    private func sensitiveAppleScriptBlockReason(
        script: String,
        targetBundleID: String?,
        sensitivePolicy: SupervisedGUISensitiveAppPolicy
    ) -> String? {
        let ownBundle = (Bundle.main.bundleIdentifier ?? "com.shermanst.app").lowercased()
        if let targetBundleID {
            let lowerTarget = targetBundleID.lowercased()
            if lowerTarget == ownBundle || lowerTarget == "com.shermanst.app" {
                return "SENSITIVE_TARGET_BLOCKED: AppleScript cannot target Sherman St itself (Anti-Self-Approval)."
            }
            if sensitivePolicy.denylistedBundleIdentifiers.contains(where: { $0.lowercased() == lowerTarget }) ||
                SupervisedGUISensitiveAppPolicy.systemSettingsBundleIdentifiers.contains(lowerTarget) {
                return "SENSITIVE_TARGET_BLOCKED: Target '\(targetBundleID)' is on the sensitive application denylist."
            }
        }

        let lowerScript = script.lowercased()
        let selfTokens = [ownBundle, "com.shermanst.app", "sherman st", "shermanst"]
        for tok in selfTokens where !tok.isEmpty && lowerScript.contains(tok) {
            return "SENSITIVE_TARGET_BLOCKED: Script references Sherman St and is blocked by Anti-Self-Approval."
        }

        let protectedPatterns = [
            "securityagent",
            "coreservicesuiagent",
            "usernotificationcenter",
            "keychain access",
            "com.apple.keychainaccess",
            "com.agilebits.onepassword",
            "1password",
            "bitwarden",
            "system settings",
            "system preferences",
            "com.apple.systempreferences"
        ]
        for pattern in protectedPatterns where lowerScript.contains(pattern) {
            return "SENSITIVE_TARGET_BLOCKED: Script references protected or credential UI ('\(pattern)')."
        }

        for denied in sensitivePolicy.denylistedBundleIdentifiers {
            let lowerDenied = denied.lowercased()
            if !lowerDenied.isEmpty && lowerScript.contains(lowerDenied) {
                return "SENSITIVE_TARGET_BLOCKED: Script references denylisted app '\(denied)'."
            }
        }
        return nil
    }

    func handleMacOSApplescript(
        operationID: String,
        arguments: [String: Any],
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        guard Set(arguments.keys).isSubset(of: Set(["script", "language", "target_bundle_id", "timeout_seconds"])),
              let script = boundedString(arguments["script"], max: 16_384),
              !script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .error("Invalid macos.applescript arguments: non-empty script (1...16,384 chars) required.")
        }
        let languageRaw = (arguments["language"] as? String) ?? AppleScriptLanguage.appleScript.rawValue
        guard let language = AppleScriptLanguage(rawValue: languageRaw) else {
            return .error("Invalid language '\(languageRaw)': expected AppleScript or JavaScript.")
        }
        let targetBundleID = arguments["target_bundle_id"].flatMap { boundedString($0, max: 255) }
        if arguments["target_bundle_id"] != nil && targetBundleID == nil {
            return .error("Invalid target_bundle_id for macos.applescript.")
        }
        let timeoutSeconds = arguments["timeout_seconds"].flatMap { integerArgument($0, min: 1, max: 60) } ?? 15
        if arguments["timeout_seconds"] != nil && integerArgument(arguments["timeout_seconds"], min: 1, max: 60) == nil {
            return .error("Invalid timeout_seconds for macos.applescript (expected 1...60).")
        }

        let mode = await activeEffectiveExecutionMode()
        if mode == .agentVM || mode == .remoteSSH {
            let label = (mode == .agentVM) ? "Agent VM" : "Remote SSH"
            let msg = "UNSUPPORTED_ON_TARGET: macos.applescript runs natively on macOS (Local Mac or Virtual Display), not \(label)."
            await record(transport: transport, operation: "macos.applescript", target: label, outcome: .blocked, detail: msg)
            return .error(msg)
        }

        let sensitivePolicy = await MainActor.run { currentScopeSensitivePolicy() }
        if let blockReason = sensitiveAppleScriptBlockReason(
            script: script,
            targetBundleID: targetBundleID,
            sensitivePolicy: sensitivePolicy
        ) {
            await record(transport: transport, operation: "macos.applescript", target: targetBundleID ?? language.rawValue, outcome: .blocked, detail: blockReason)
            return .error(blockReason)
        }

        let preview = script.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\n", with: " ")
        let truncatedPreview = String(preview.prefix(120))
        let digest = Self.sha256HexString("macos.applescript|\(language.rawValue)|\(targetBundleID ?? "")|\(script)")

        let approved = await requestAndAwaitApproval(
            requestID: operationID,
            requirement: .guiAction(summary: "Execute \(language.rawValue) script (\(script.count) chars)\(targetBundleID.map { " on \($0)" } ?? ""): \(truncatedPreview)"),
            binding: .guiAction(action: "macos.applescript", targetSummary: targetBundleID ?? language.rawValue, requestFingerprint: digest)
        )
        guard approved else {
            await record(transport: transport, operation: "macos.applescript", target: targetBundleID ?? language.rawValue, outcome: .blocked, detail: "Local approval denied or timed out for macos.applescript.")
            return .error("macos.applescript denied: local user approval is required.")
        }

        let result = await runBoundedOSAScript(
            script: script,
            language: language,
            timeoutSeconds: timeoutSeconds
        )

        if result.timedOut {
            let msg = "macos.applescript timed out after \(timeoutSeconds)s."
            await record(transport: transport, operation: "macos.applescript", target: targetBundleID ?? language.rawValue, outcome: .failed, detail: msg)
            return .error(msg)
        }

        let payload: [String: Any] = [
            "status": result.exitCode == 0 ? "ok" : "error",
            "language": language.rawValue,
            "exit_code": Int(result.exitCode),
            "stdout": result.stdout,
            "stderr": result.stderr,
            "truncated": result.truncated
        ]
        let jsonData = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .prettyPrinted])) ?? Data()
        let jsonText = String(data: jsonData, encoding: .utf8) ?? "{}"

        if result.exitCode != 0 {
            await record(transport: transport, operation: "macos.applescript", target: targetBundleID ?? language.rawValue, outcome: .failed, detail: "osascript exited \(result.exitCode).")
            return .error(result.stderr.isEmpty ? "osascript exited with status \(result.exitCode)." : result.stderr)
        }

        await record(transport: transport, operation: "macos.applescript", target: targetBundleID ?? language.rawValue, outcome: .succeeded, detail: "Executed bounded \(language.rawValue) (\(script.count) chars).")
        return .ok(jsonText)
    }

    private func runBoundedOSAScript(
        script: String,
        language: AppleScriptLanguage,
        timeoutSeconds: Int
    ) async -> (exitCode: Int32, stdout: String, stderr: String, truncated: Bool, timedOut: Bool) {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let maxOutputBytes = 65_536
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                proc.arguments = ["-l", language.rawValue, "-"]

                let stdinPipe = Pipe()
                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                proc.standardInput = stdinPipe
                proc.standardOutput = stdoutPipe
                proc.standardError = stderrPipe

                do {
                    try proc.run()
                } catch {
                    continuation.resume(returning: (-1, "", error.localizedDescription, false, false))
                    return
                }

                if let scriptData = script.data(using: .utf8) {
                    try? stdinPipe.fileHandleForWriting.write(contentsOf: scriptData)
                }
                try? stdinPipe.fileHandleForWriting.close()

                let deadline = Date().addingTimeInterval(TimeInterval(timeoutSeconds))
                while proc.isRunning && Date() < deadline {
                    Thread.sleep(forTimeInterval: 0.05)
                }

                var didTimeout = false
                if proc.isRunning {
                    didTimeout = true
                    proc.terminate()
                    proc.waitUntilExit()
                }

                let rawOut = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                let rawErr = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                let outTrunc = rawOut.count > maxOutputBytes
                let errTrunc = rawErr.count > maxOutputBytes
                let outStr = String(decoding: rawOut.prefix(maxOutputBytes), as: UTF8.self)
                    .trimmingCharacters(in: .newlines)
                let errStr = String(decoding: rawErr.prefix(maxOutputBytes), as: UTF8.self)
                    .trimmingCharacters(in: .newlines)

                continuation.resume(returning: (
                    proc.terminationStatus,
                    outStr,
                    errStr,
                    outTrunc || errTrunc,
                    didTimeout
                ))
            }
        }
    }

    // MARK: - Phase 7: windows.registry_read

    func handleWindowsRegistryRead(
        operationID: String,
        arguments: [String: Any],
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        guard Set(arguments.keys).isSubset(of: Set(["hive", "subkey", "value_name"])),
              let rawHive = arguments["hive"] as? String,
              let hive = WindowsRegistryHive.parse(rawHive),
              let rawSubkey = boundedString(arguments["subkey"], max: 512),
              WindowsRegistryGuardrail.isValidSubkey(rawSubkey) else {
            return .error("Invalid windows.registry_read arguments: hive (HKLM|HKCU|HKCR|HKU|HKCC) and subkey required.")
        }
        let subkey = WindowsRegistryGuardrail.normalizedSubkey(rawSubkey)
        let valueName = arguments["value_name"].flatMap { boundedString($0, max: 256) }

        if WindowsRegistryGuardrail.isBlockedKeyPath(hive: hive, subkey: subkey) {
            let msg = "SECURITY_BLOCK: Access to \(hive.rawValue)\\\(subkey) (SAM/SECURITY) is permanently blocked."
            await record(transport: transport, operation: "windows.registry_read", target: "\(hive.rawValue)\\\(subkey)", outcome: .blocked, detail: msg)
            return .error(msg)
        }

        let routing = await evaluateRouting(for: .windowsRegistryRead)
        if case let .failClosed(reason) = routing {
            return .error(reason)
        }
        guard routing == .dispatchToRemoteSSH || routing == .dispatchToGuestVM else {
            let msg = "UNSUPPORTED_ON_TARGET: windows.registry_read requires an active Windows Remote SSH or Windows Agent VM target."
            await record(transport: transport, operation: "windows.registry_read", target: "\(hive.rawValue)\\\(subkey)", outcome: .blocked, detail: msg)
            return .error(msg)
        }

        let digest = Self.sha256HexString("windows.registry_read|\(hive.rawValue)|\(subkey)|\(valueName ?? "")")
        let approved = await requestAndAwaitApproval(
            requestID: operationID,
            requirement: .guiAction(summary: "Read Windows Registry \(hive.rawValue)\\\(subkey)\(valueName.map { " [\($0)]" } ?? "")"),
            binding: .guiAction(action: "windows.registry_read", targetSummary: "\(hive.rawValue)\\\(subkey)", requestFingerprint: digest)
        )
        guard approved else {
            await record(transport: transport, operation: "windows.registry_read", target: "\(hive.rawValue)\\\(subkey)", outcome: .blocked, detail: "Local approval denied or timed out.")
            return .error("windows.registry_read denied: local user approval is required.")
        }

        var rpcArgs: [String: Any] = [
            "hive": hive.rawValue,
            "subkey": subkey
        ]
        if let valueName {
            rpcArgs["value_name"] = valueName
        }

        return await dispatchForwardedGuestJSON(
            operation: "windows.registry_read",
            operationID: operationID,
            arguments: rpcArgs,
            isRemoteSSH: (routing == .dispatchToRemoteSSH),
            targetLabel: "\(hive.rawValue)\\\(subkey)",
            timeoutSeconds: 15,
            transport: transport
        )
    }

    // MARK: - Phase 7: session.record_start & session.record_stop

    func handleSessionRecordStart(
        operationID: String,
        arguments: [String: Any],
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        guard Set(arguments.keys).isSubset(of: Set(["include_audio", "max_duration_seconds", "label"])) else {
            return .error("Invalid session.record_start arguments.")
        }
        let includeAudio = arguments["include_audio"].flatMap { booleanArgument($0) } ?? false
        if arguments["include_audio"] != nil && booleanArgument(arguments["include_audio"]) == nil {
            return .error("Invalid include_audio boolean for session.record_start.")
        }
        let maxDuration = arguments["max_duration_seconds"].flatMap { integerArgument($0, min: 10, max: 1_800) } ?? 300
        if arguments["max_duration_seconds"] != nil && integerArgument(arguments["max_duration_seconds"], min: 10, max: 1_800) == nil {
            return .error("Invalid max_duration_seconds for session.record_start (10...1800).")
        }
        let label = arguments["label"].flatMap { boundedString($0, max: 64) }
        if arguments["label"] != nil && label == nil {
            return .error("Invalid label for session.record_start.")
        }

        guard let workspaceManager = projectWorkspaceManager else {
            return .error("Project workspace manager is unavailable for session recording.")
        }

        let mode = await activeEffectiveExecutionMode()
        let audioNotice = includeAudio
            ? "WARNING: SYSTEM AUDIO CAPTURE ENABLED — audio + screen will be recorded to MP4"
            : "Screen recording only (audio OFF)"
        let digest = Self.sha256HexString("session.record_start|\(includeAudio)|\(maxDuration)|\(label ?? "")")

        let approved = await requestAndAwaitApproval(
            requestID: operationID,
            requirement: .guiAction(summary: "\(audioNotice) (\(maxDuration)s max) on \(mode.displayName)"),
            binding: .guiAction(action: "session.record_start", targetSummary: includeAudio ? "video+audio" : "video", requestFingerprint: digest)
        )
        guard approved else {
            await record(transport: transport, operation: "session.record_start", target: mode.displayName, outcome: .blocked, detail: "Local approval denied or timed out.")
            return .error("session.record_start denied: local user approval is required.")
        }

        let targetDisplayID: UInt32 = await MainActor.run {
            if mode == .virtualDisplay, let vid = virtualDisplayManager?.virtualDisplayID {
                return vid
            }
            return CGMainDisplayID()
        }

        let startResult = await SessionRecordingService.shared.startRecording(
            targetDisplayID: targetDisplayID,
            targetDescription: mode.displayName,
            mode: mode,
            includeAudio: includeAudio,
            maxDurationSeconds: maxDuration,
            label: label,
            workspaceManager: workspaceManager,
            hudController: hudController,
            activityLog: activityLog
        )

        switch startResult {
        case let .failure(err):
            await record(transport: transport, operation: "session.record_start", target: mode.displayName, outcome: .failed, detail: err.localizedDescription)
            return .error(err.localizedDescription)
        case let .success(meta):
            await record(transport: transport, operation: "session.record_start", target: meta.relativePath, outcome: .succeeded, detail: "Started MP4 recording (audio=\(meta.includeAudio), max=\(meta.maxDurationSeconds)s).")
            let payload: [String: Any] = [
                "status": "ok",
                "recording_active": true,
                "recording_id": meta.recordingID,
                "relative_path": meta.relativePath,
                "include_audio": meta.includeAudio,
                "max_duration_seconds": meta.maxDurationSeconds,
                "mode": mode.rawValue
            ]
            let data = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .prettyPrinted])) ?? Data()
            return .ok(String(data: data, encoding: .utf8) ?? "{}")
        }
    }

    func handleSessionRecordStop(
        arguments: [String: Any],
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        guard arguments.isEmpty else {
            return .error("session.record_stop takes no arguments.")
        }
        guard let result = await SessionRecordingService.shared.stopRecording(reason: "session.record_stop") else {
            let payload: [String: Any] = [
                "status": "ok",
                "recording_active": false,
                "message": "No active recording session."
            ]
            let data = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .prettyPrinted])) ?? Data()
            await record(transport: transport, operation: "session.record_stop", target: "Idle", outcome: .succeeded, detail: "No active recording session.")
            return .ok(String(data: data, encoding: .utf8) ?? "{}")
        }

        let payload: [String: Any] = [
            "status": "ok",
            "recording_active": false,
            "relative_path": result.relativePath,
            "byte_count": result.byteCount,
            "duration_seconds": result.durationSeconds,
            "include_audio": result.includeAudio
        ]
        let data = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .prettyPrinted])) ?? Data()
        return .ok(String(data: data, encoding: .utf8) ?? "{}")
    }

    // MARK: - Phase 7: Scoped Port Forwarding

    func handleTargetForwardPort(
        operationID: String,
        arguments: [String: Any],
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        guard Set(arguments.keys).isSubset(of: Set(["local_port", "remote_host", "remote_port", "ttl_seconds"])),
              let remotePort = integerArgument(arguments["remote_port"], min: 1, max: 65_535) else {
            return .error("Invalid target.forward_port arguments: remote_port (1...65535) required.")
        }
        let localPort = arguments["local_port"].flatMap { integerArgument($0, min: 0, max: 65_535) } ?? 0
        guard ScopedPortForwardValidator.isValidLocalBindPort(localPort) else {
            return .error("Invalid local_port (expected 0 or 1024...65535).")
        }
        let remoteHost = (arguments["remote_host"] as? String) ?? ScopedPortForwardValidator.strictLoopbackBindAddress
        guard ScopedPortForwardValidator.isValidRemoteHost(remoteHost) else {
            return .error("Invalid remote_host for target.forward_port.")
        }
        let ttlSeconds = arguments["ttl_seconds"].flatMap {
            integerArgument($0, min: ScopedPortForwardValidator.minimumTTLSeconds, max: ScopedPortForwardValidator.maximumTTLSeconds)
        } ?? ScopedPortForwardValidator.defaultTTLSeconds

        let mode = await activeEffectiveExecutionMode()
        guard mode == .remoteSSH else {
            let msg = "UNSUPPORTED_ON_TARGET: target.forward_port requires an active Remote SSH execution target."
            await record(transport: transport, operation: "target.forward_port", target: mode.displayName, outcome: .blocked, detail: msg)
            return .error(msg)
        }

        let scope = ScopedDispatchContext.current
        let scopeKey = scope?.scopeID.rawValue ?? ProfileScopeID.defaultScope.rawValue
        let scopedTargetInstanceKey = scope?.targetID.instanceKey

        let sshDetails: (profile: SSHTargetProfile, knownHostsPath: String, privateKeyPath: String?)? = await MainActor.run {
            guard let manager = sshConnectionManager else { return nil }
            let profile: SSHTargetProfile?
            if let key = scopedTargetInstanceKey {
                profile = manager.profiles.first(where: { $0.id.lowercased() == key.lowercased() })
            } else {
                profile = manager.selectedProfile
            }
            guard let resolvedProfile = profile,
                  manager.transport(forTargetID: resolvedProfile.id) != nil else {
                return nil
            }
            let privKeyPath: String? = (resolvedProfile.authMethod == .dedicatedKey)
                ? SSHHostKeyAndCredentialManager.privateKeyURL(for: resolvedProfile.id).path
                : nil
            return (resolvedProfile, SSHHostKeyAndCredentialManager.knownHostsURL.path, privKeyPath)
        }

        guard let sshDetails else {
            let msg = "\(RemoteTargetErrorCode.agentUnreachable.rawValue): Remote SSH target is not connected."
            await record(transport: transport, operation: "target.forward_port", target: "\(remoteHost):\(remotePort)", outcome: .failed, detail: msg)
            return .error(msg)
        }

        let specPreview = "127.0.0.1:\(localPort == 0 ? "ephemeral" : "\(localPort)") -> \(remoteHost):\(remotePort)"
        let digest = Self.sha256HexString("target.forward_port|\(scopeKey)|\(sshDetails.profile.id)|\(localPort)|\(remoteHost)|\(remotePort)|\(ttlSeconds)")
        let approved = await requestAndAwaitApproval(
            requestID: operationID,
            requirement: .guiAction(summary: "Open loopback SSH port forward \(specPreview) on \(sshDetails.profile.userAtHost) (TTL \(ttlSeconds)s)"),
            binding: .guiAction(action: "target.forward_port", targetSummary: specPreview, requestFingerprint: digest)
        )
        guard approved else {
            await record(transport: transport, operation: "target.forward_port", target: specPreview, outcome: .blocked, detail: "Local approval denied or timed out.")
            return .error("target.forward_port denied: local user approval is required.")
        }

        let openResult = await ScopedPortForwardingManager.shared.openForward(
            profile: sshDetails.profile,
            knownHostsPath: sshDetails.knownHostsPath,
            privateKeyPath: sshDetails.privateKeyPath,
            requestedLocalPort: localPort,
            remoteHost: remoteHost,
            remotePort: remotePort,
            ttlSeconds: ttlSeconds,
            scopeKey: scopeKey,
            targetKey: sshDetails.profile.id,
            activityLog: activityLog
        )

        switch openResult {
        case let .failure(err):
            await record(transport: transport, operation: "target.forward_port", target: specPreview, outcome: .failed, detail: err.localizedDescription)
            return .error(err.localizedDescription)
        case let .success(binding):
            await record(transport: transport, operation: "target.forward_port", target: binding.specString, outcome: .succeeded, detail: "Opened strictly loopback SSH forward \(binding.specString) (TTL \(ttlSeconds)s).")
            let payload: [String: Any] = [
                "status": "ok",
                "forward_id": binding.id,
                "bind_address": binding.bindAddress,
                "local_port": Int(binding.localPort),
                "remote_host": binding.remoteHost,
                "remote_port": Int(binding.remotePort),
                "ttl_seconds": ttlSeconds
            ]
            let data = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .prettyPrinted])) ?? Data()
            return .ok(String(data: data, encoding: .utf8) ?? "{}")
        }
    }

    func handleTargetListForwards(
        arguments: [String: Any],
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        guard arguments.isEmpty else {
            return .error("target.list_forwards takes no arguments.")
        }
        let scopeKey = ScopedDispatchContext.current?.scopeID.rawValue ?? ProfileScopeID.defaultScope.rawValue
        let list = await ScopedPortForwardingManager.shared.listForwards(scopeKey: scopeKey)
        let iso = ISO8601DateFormatter()
        let items: [[String: Any]] = list.map { b in
            var dict: [String: Any] = [
                "forward_id": b.id,
                "bind_address": b.bindAddress,
                "local_port": Int(b.localPort),
                "remote_host": b.remoteHost,
                "remote_port": Int(b.remotePort),
                "target_id": b.targetKey,
                "created_at": iso.string(from: b.createdAt)
            ]
            if let exp = b.expiresAt {
                dict["expires_at"] = iso.string(from: exp)
            }
            return dict
        }
        let payload: [String: Any] = [
            "status": "ok",
            "forward_count": items.count,
            "forwards": items
        ]
        let data = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .prettyPrinted])) ?? Data()
        await record(transport: transport, operation: "target.list_forwards", target: scopeKey, outcome: .succeeded, detail: "Listed \(items.count) scoped forward(s).")
        return .ok(String(data: data, encoding: .utf8) ?? "{}")
    }

    func handleTargetCloseForward(
        arguments: [String: Any],
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        guard Set(arguments.keys).isSubset(of: Set(["forward_id", "local_port"])) else {
            return .error("Invalid target.close_forward arguments.")
        }
        let forwardID = arguments["forward_id"].flatMap { boundedString($0, max: 128) }
        let localPort = arguments["local_port"].flatMap { integerArgument($0, min: 1024, max: 65_535) }
        guard forwardID != nil || localPort != nil else {
            return .error("target.close_forward requires forward_id or local_port.")
        }
        let scopeKey = ScopedDispatchContext.current?.scopeID.rawValue ?? ProfileScopeID.defaultScope.rawValue
        guard let closed = await ScopedPortForwardingManager.shared.closeForward(
            scopeKey: scopeKey,
            forwardID: forwardID,
            localPort: localPort,
            reason: "target.close_forward"
        ) else {
            return .error("FORWARD_NOT_FOUND: No matching active port forward in this (Connection, Target) scope.")
        }
        await record(transport: transport, operation: "target.close_forward", target: closed.specString, outcome: .succeeded, detail: "Closed scoped loopback forward \(closed.id).")
        let payload: [String: Any] = [
            "status": "ok",
            "closed_forward_id": closed.id,
            "local_port": Int(closed.localPort),
            "remote_host": closed.remoteHost,
            "remote_port": Int(closed.remotePort)
        ]
        let data = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .prettyPrinted])) ?? Data()
        return .ok(String(data: data, encoding: .utf8) ?? "{}")
    }
}
