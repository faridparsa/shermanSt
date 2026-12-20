import Foundation

public enum AIClientConfigFormat: String, Equatable, Sendable {
    case json
    case toml
    case snippet
    case tunnel
}

public enum AIClientConfigState: String, Equatable, Sendable {
    case notConfigured
    case connected
    case staleBinaryPath

    public var badgeTitle: String {
        switch self {
        case .notConfigured: return "Detected"
        case .connected: return "Connected"
        case .staleBinaryPath: return "Update Path"
        }
    }
}

public enum AIClientConfigMergeError: Error, Equatable, Sendable {
    case unsupportedClientFormat
    case malformedJSON
    case invalidRootObject
    case invalidServerTable
}

/// Supported AI desktop apps, coding CLIs, IDEs, and local-model / web transports.
public enum SupportedAIClient: String, CaseIterable, Codable, Equatable, Identifiable, Sendable {
    case claudeDesktop
    case claudeCode
    case codex
    case geminiCLI
    case cursor
    case vsCode
    case windsurf
    case genericMCP
    case chatGPTWeb

    public var id: String { rawValue }

    public static var autoConfigurableClients: [SupportedAIClient] {
        allCases.filter(\.supportsAutoConfig)
    }

    public var supportsAutoConfig: Bool {
        configFormat == .json || configFormat == .toml
    }

    public var configFormat: AIClientConfigFormat {
        switch self {
        case .codex:
            return .toml
        case .claudeDesktop, .claudeCode, .geminiCLI, .cursor, .vsCode, .windsurf:
            return .json
        case .genericMCP:
            return .snippet
        case .chatGPTWeb:
            return .tunnel
        }
    }

    public var displayName: String {
        switch self {
        case .claudeDesktop: return "Claude Desktop"
        case .claudeCode: return "Claude Code CLI"
        case .codex: return "OpenAI Codex / ChatGPT Desktop"
        case .geminiCLI: return "Gemini CLI"
        case .cursor: return "Cursor"
        case .vsCode: return "VS Code / GitHub Copilot"
        case .windsurf: return "Windsurf"
        case .genericMCP: return "Generic MCP / Local SDKs"
        case .chatGPTWeb: return "ChatGPT Web (Secure Tunnel)"
        }
    }

    public var subtitle: String {
        switch self {
        case .claudeDesktop: return "JSON · ~/Library/Application Support/Claude/claude_desktop_config.json"
        case .claudeCode: return "JSON · ~/.claude.json · claude mcp add"
        case .codex: return "TOML · ~/.codex/config.toml · codex mcp add"
        case .geminiCLI: return "JSON · ~/.gemini/settings.json"
        case .cursor: return "JSON · ~/.cursor/mcp.json"
        case .vsCode: return "JSON · ~/Library/Application Support/Code/User/mcp.json"
        case .windsurf: return "JSON · ~/.codeium/windsurf/mcp_config.json"
        case .genericMCP: return "Ollama, LM Studio, OpenClaw, Cline, Python/TS Agents"
        case .chatGPTWeb: return "Remote ChatGPT via OpenAI Secure MCP Tunnel"
        }
    }

    public var sfSymbol: String {
        switch self {
        case .claudeDesktop: return "sparkles.rectangle.stack"
        case .claudeCode: return "terminal.fill"
        case .codex: return "chevron.left.forwardslash.chevron.right"
        case .geminiCLI: return "sparkle"
        case .cursor: return "cursorarrow.rays"
        case .vsCode: return "curlybraces"
        case .windsurf: return "wind"
        case .genericMCP: return "network"
        case .chatGPTWeb: return "point.3.connected.trianglepath.dotted"
        }
    }

    public var accentColorKey: String {
        switch self {
        case .claudeDesktop, .claudeCode: return "amber"
        case .codex, .chatGPTWeb: return "emerald"
        case .geminiCLI, .cursor, .vsCode: return "cyan"
        case .windsurf, .genericMCP: return "teal"
        }
    }

    public var configRelativePathFromHome: String? {
        switch self {
        case .claudeDesktop:
            return "Library/Application Support/Claude/claude_desktop_config.json"
        case .claudeCode:
            return ".claude.json"
        case .codex:
            return ".codex/config.toml"
        case .geminiCLI:
            return ".gemini/settings.json"
        case .cursor:
            return ".cursor/mcp.json"
        case .vsCode:
            return "Library/Application Support/Code/User/mcp.json"
        case .windsurf:
            return ".codeium/windsurf/mcp_config.json"
        case .genericMCP, .chatGPTWeb:
            return nil
        }
    }

    public var jsonContainerKey: String {
        switch self {
        case .vsCode: return "servers"
        default: return "mcpServers"
        }
    }

    public var postConnectHint: String {
        switch self {
        case .claudeDesktop:
            return "Restart Claude Desktop to load Sherman St."
        case .claudeCode:
            return "Run /mcp in Claude Code to verify Sherman St tools."
        case .codex:
            return "Run /mcp in Codex (or restart ChatGPT Desktop) to verify."
        case .geminiCLI:
            return "Restart Gemini CLI (or run /mcp) to load Sherman St."
        case .cursor:
            return "Enable sherman-st in Cursor Settings → MCP Tools."
        case .vsCode:
            return "Open VS Code Copilot Chat → MCP Servers to start sherman-st."
        case .windsurf:
            return "Refresh MCP Servers in Windsurf Cascade to load Sherman St."
        case .genericMCP:
            return "Paste Stdio JSON or Streamable HTTP URL + Bearer token into your SDK."
        case .chatGPTWeb:
            return "Configure Tunnel ID and Runtime Key below."
        }
    }

    public var defaultConnectionIDRawValue: String {
        "\(ConnectionSourceKind(aiClient: self).rawValue):default"
    }

    public func cliCommand(serverBinaryPath: String) -> String? {
        let escaped = AIClientConfigMerger.shellDoubleQuoted(serverBinaryPath)
        let connID = defaultConnectionIDRawValue
        switch self {
        case .claudeCode:
            return "claude mcp add --scope user sherman-st -- \"\(escaped)\" --local-mode --connection-id \(connID)"
        case .codex:
            return "codex mcp add sherman-st -- \"\(escaped)\" --local-mode --connection-id \(connID)"
        default:
            return nil
        }
    }
}

/// Deterministic, non-destructive JSON and TOML merge/remove helpers for AI client configs.
public enum AIClientConfigMerger {
    public static let serverEntryName = "sherman-st"
    public static func localModeArgs(for client: SupportedAIClient) -> [String] {
        ["--local-mode", "--connection-id", client.defaultConnectionIDRawValue]
    }

    public static func shellDoubleQuoted(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "$", with: "\\$")
            .replacingOccurrences(of: "`", with: "\\`")
    }

    public static func tomlDoubleQuoted(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    public static func mergeJSONConfig(
        existingData: Data?,
        client: SupportedAIClient,
        serverBinaryPath: String
    ) throws -> Data {
        guard client.configFormat == .json else {
            throw AIClientConfigMergeError.unsupportedClientFormat
        }

        var root = try parseJSONObject(from: existingData)
        let containerKey = client.jsonContainerKey

        var servers: [String: Any]
        if let existingContainer = root[containerKey] {
            guard let dict = existingContainer as? [String: Any] else {
                throw AIClientConfigMergeError.invalidServerTable
            }
            servers = dict
        } else {
            servers = [:]
        }

        var entry: [String: Any] = [
            "command": serverBinaryPath,
            "args": localModeArgs(for: client)
        ]
        if client == .vsCode {
            entry["type"] = "stdio"
        }
        servers[serverEntryName] = entry
        root[containerKey] = servers

        return try serializeJSON(root)
    }

    public static func removeFromJSONConfig(
        existingData: Data?,
        client: SupportedAIClient
    ) throws -> Data {
        guard client.configFormat == .json else {
            throw AIClientConfigMergeError.unsupportedClientFormat
        }

        var root = try parseJSONObject(from: existingData)
        let containerKey = client.jsonContainerKey

        if let existingContainer = root[containerKey] {
            guard var servers = existingContainer as? [String: Any] else {
                throw AIClientConfigMergeError.invalidServerTable
            }
            servers.removeValue(forKey: serverEntryName)
            root[containerKey] = servers
        }

        return try serializeJSON(root)
    }

    public static func mergeCodexTOML(
        existingText: String,
        serverBinaryPath: String
    ) -> String {
        let cleaned = removeFromCodexTOML(existingText: existingText)
        let escapedBinary = tomlDoubleQuoted(serverBinaryPath)
        let args = localModeArgs(for: .codex).map { "\"\(tomlDoubleQuoted($0))\"" }.joined(separator: ", ")
        let block = """
        [mcp_servers.\(serverEntryName)]
        command = "\(escapedBinary)"
        args = [\(args)]
        """

        let trimmedTail = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedTail.isEmpty {
            return block + "\n"
        }
        let normalizedPrefix = trimTrailingNewlines(cleaned)
        return normalizedPrefix + "\n\n" + block + "\n"
    }

    public static func removeFromCodexTOML(existingText: String) -> String {
        let normalized = existingText.replacingOccurrences(of: "\r\n", with: "\n")
        let lines = normalized.components(separatedBy: "\n")
        var kept: [String] = []
        var skippingSection = false

        for line in lines {
            if let header = parsedTOMLTableHeader(line) {
                if isShermanStCodexTable(header) {
                    skippingSection = true
                    continue
                } else {
                    skippingSection = false
                }
            }
            if skippingSection {
                continue
            }
            kept.append(line)
        }

        // Collapse runs of more than 2 consecutive blank lines created by removal.
        var compacted: [String] = []
        var consecutiveEmpty = 0
        for line in kept {
            if line.trimmingCharacters(in: .whitespaces).isEmpty {
                consecutiveEmpty += 1
                if consecutiveEmpty <= 1 {
                    compacted.append("")
                }
            } else {
                consecutiveEmpty = 0
                compacted.append(line)
            }
        }

        let joined = compacted.joined(separator: "\n")
        let trimmed = trimTrailingNewlines(joined).trimmingCharacters(in: .newlines)
        return trimmed.isEmpty ? "" : trimmed + "\n"
    }

    public static func isConfigured(
        existingData: Data?,
        client: SupportedAIClient,
        expectedBinaryPath: String
    ) -> AIClientConfigState {
        guard let existingData, !existingData.isEmpty else {
            return .notConfigured
        }
        let expectedStd = URL(fileURLWithPath: expectedBinaryPath).standardizedFileURL.path

        switch client.configFormat {
        case .json:
            guard let text = String(data: existingData, encoding: .utf8),
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let root = try? JSONSerialization.jsonObject(with: existingData) as? [String: Any],
                  let servers = root[client.jsonContainerKey] as? [String: Any],
                  let entry = servers[serverEntryName] as? [String: Any] else {
                return .notConfigured
            }
            guard let command = entry["command"] as? String else {
                return .staleBinaryPath
            }
            let args = entry["args"] as? [String] ?? []
            let commandStd = URL(fileURLWithPath: command).standardizedFileURL.path
            if commandStd == expectedStd && args.contains("--local-mode") {
                if client == .vsCode {
                    let entryType = entry["type"] as? String
                    return (entryType == nil || entryType == "stdio") ? .connected : .staleBinaryPath
                }
                return .connected
            }
            return .staleBinaryPath

        case .toml:
            guard let text = String(data: existingData, encoding: .utf8) else {
                return .notConfigured
            }
            let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
            var inTargetSection = false
            var foundSection = false
            var commandValue: String?
            var argsRawValue: String?

            for line in normalized.components(separatedBy: "\n") {
                if let header = parsedTOMLTableHeader(line) {
                    if isExactlyShermanStCodexTable(header) {
                        inTargetSection = true
                        foundSection = true
                    } else {
                        inTargetSection = false
                    }
                    continue
                }
                guard inTargetSection else { continue }
                let stripped = stripTOMLComment(line).trimmingCharacters(in: .whitespaces)
                guard !stripped.isEmpty, let eqIdx = stripped.firstIndex(of: "=") else { continue }
                let key = stripped[..<eqIdx].trimmingCharacters(in: .whitespaces)
                let rawVal = stripped[stripped.index(after: eqIdx)...].trimmingCharacters(in: .whitespaces)
                if key == "command" {
                    commandValue = unquoteTOMLString(rawVal)
                } else if key == "args" {
                    argsRawValue = rawVal
                }
            }

            guard foundSection else { return .notConfigured }
            guard let commandValue else { return .staleBinaryPath }
            let cmdStd = URL(fileURLWithPath: commandValue).standardizedFileURL.path
            let hasLocalModeArg = argsRawValue?.contains("\"--local-mode\"") == true
                || argsRawValue?.contains("'--local-mode'") == true
            return (cmdStd == expectedStd && hasLocalModeArg) ? .connected : .staleBinaryPath

        case .snippet, .tunnel:
            return .notConfigured
        }
    }

    public static func stdioConfigSnippet(
        for client: SupportedAIClient,
        serverBinaryPath: String
    ) -> String {
        switch client.configFormat {
        case .toml:
            return mergeCodexTOML(existingText: "", serverBinaryPath: serverBinaryPath)
        case .json:
            if let data = try? mergeJSONConfig(existingData: nil, client: client, serverBinaryPath: serverBinaryPath),
               let text = String(data: data, encoding: .utf8) {
                return text
            }
            return ""
        case .snippet, .tunnel:
            if let data = try? mergeJSONConfig(existingData: nil, client: .claudeDesktop, serverBinaryPath: serverBinaryPath),
               let text = String(data: data, encoding: .utf8) {
                return text
            }
            return ""
        }
    }

    public static func streamableHTTPSnippet(port: UInt16, bearerToken: String) -> String {
        """
        {
          "mcpServers": {
            "sherman-st": {
              "url": "http://127.0.0.1:\(port)/mcp",
              "transport": "streamable-http",
              "headers": {
                "Authorization": "Bearer \(bearerToken)"
              }
            }
          }
        }
        """
    }

    // MARK: - Helpers

    private static func parseJSONObject(from data: Data?) throws -> [String: Any] {
        guard let data else { return [:] }
        guard let text = String(data: data, encoding: .utf8) else {
            throw AIClientConfigMergeError.malformedJSON
        }
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return [:]
        }
        let decoded: Any
        do {
            decoded = try JSONSerialization.jsonObject(with: data, options: [])
        } catch {
            throw AIClientConfigMergeError.malformedJSON
        }
        guard let dict = decoded as? [String: Any] else {
            throw AIClientConfigMergeError.invalidRootObject
        }
        return dict
    }

    private static func serializeJSON(_ root: [String: Any]) throws -> Data {
        var data = try JSONSerialization.data(
            withJSONObject: root,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        )
        data.append(0x0A)
        return data
    }

    private static func parsedTOMLTableHeader(_ line: String) -> String? {
        let stripped = stripTOMLComment(line).trimmingCharacters(in: .whitespaces)
        guard stripped.hasPrefix("[") && !stripped.hasPrefix("[["),
              stripped.hasSuffix("]") else {
            return nil
        }
        return String(stripped.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
    }

    private static func normalizedTOMLHeader(_ rawHeader: String) -> String {
        rawHeader
            .replacingOccurrences(of: "\"", with: "")
            .replacingOccurrences(of: "'", with: "")
            .replacingOccurrences(of: " ", with: "")
            .lowercased()
    }

    private static func isShermanStCodexTable(_ header: String) -> Bool {
        let norm = normalizedTOMLHeader(header)
        let prefix = "mcp_servers.\(serverEntryName)"
        return norm == prefix || norm.hasPrefix(prefix + ".")
    }

    private static func isExactlyShermanStCodexTable(_ header: String) -> Bool {
        normalizedTOMLHeader(header) == "mcp_servers.\(serverEntryName)"
    }

    private static func stripTOMLComment(_ line: String) -> String {
        var inDoubleQuotes = false
        var inSingleQuotes = false
        var escaped = false
        var result = ""
        for ch in line {
            if escaped {
                result.append(ch)
                escaped = false
                continue
            }
            if ch == "\\" && inDoubleQuotes {
                result.append(ch)
                escaped = true
                continue
            }
            if ch == "\"" && !inSingleQuotes {
                inDoubleQuotes.toggle()
                result.append(ch)
                continue
            }
            if ch == "'" && !inDoubleQuotes {
                inSingleQuotes.toggle()
                result.append(ch)
                continue
            }
            if ch == "#" && !inDoubleQuotes && !inSingleQuotes {
                break
            }
            result.append(ch)
        }
        return result
    }

    private static func unquoteTOMLString(_ raw: String) -> String? {
        if raw.hasPrefix("\"") && raw.hasSuffix("\"") && raw.count >= 2 {
            let inner = String(raw.dropFirst().dropLast())
            return inner
                .replacingOccurrences(of: "\\\"", with: "\"")
                .replacingOccurrences(of: "\\\\", with: "\\")
        }
        if raw.hasPrefix("'") && raw.hasSuffix("'") && raw.count >= 2 {
            return String(raw.dropFirst().dropLast())
        }
        return nil
    }

    private static func trimTrailingNewlines(_ s: String) -> String {
        var out = s
        while out.hasSuffix("\n") {
            out.removeLast()
        }
        return out
    }
}
