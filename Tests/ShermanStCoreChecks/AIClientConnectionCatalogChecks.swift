import Foundation
import ShermanStCore

func runAIClientConnectionCatalogChecks() -> Int {
    var count = 0

    // 1. Catalog completeness and auto-configurable client definitions
    require(SupportedAIClient.allCases.count == 9, "SupportedAIClient covers all 9 AI clients/transports")
    require(SupportedAIClient.autoConfigurableClients.count == 7, "7 AI clients support 1-click file auto-configuration")
    require(SupportedAIClient.vsCode.jsonContainerKey == "servers", "VS Code uses 'servers' JSON key")
    require(SupportedAIClient.claudeDesktop.jsonContainerKey == "mcpServers", "Claude Desktop uses 'mcpServers' JSON key")
    require(SupportedAIClient.codex.configFormat == .toml, "OpenAI Codex uses TOML config format")
    count += 5

    let binPath = "/Applications/Sherman St.app/Contents/Helpers/ShermanStMCPServer"
    let stalePath = "/Volumes/OldDisk/Sherman St.app/Contents/Helpers/ShermanStMCPServer"

    let claudeCLI = SupportedAIClient.claudeCode.cliCommand(serverBinaryPath: binPath) ?? ""
    let codexCLI = SupportedAIClient.codex.cliCommand(serverBinaryPath: binPath) ?? ""
    require(claudeCLI.contains("claude mcp add --scope user sherman-st -- ") && claudeCLI.contains("--local-mode"), "Claude Code CLI command matches standard syntax")
    require(codexCLI.contains("codex mcp add sherman-st -- ") && codexCLI.contains("--local-mode"), "Codex CLI command matches standard syntax")
    count += 2

    // 2. JSON merge preserves unrelated top-level keys and sibling MCP servers cleanly
    let existingClaudeJSON = """
    {
      "globalShortcut": "CommandOrControl+Space",
      "mcpServers": {
        "context7": {
          "command": "npx",
          "args": ["-y", "@upstash/context7-mcp"]
        }
      }
    }
    """.data(using: .utf8)!

    do {
        let merged = try AIClientConfigMerger.mergeJSONConfig(
            existingData: existingClaudeJSON,
            client: .claudeDesktop,
            serverBinaryPath: binPath
        )
        let obj = try JSONSerialization.jsonObject(with: merged) as? [String: Any]
        let servers = obj?["mcpServers"] as? [String: Any]
        let ctx7 = servers?["context7"] as? [String: Any]
        let sherman = servers?["sherman-st"] as? [String: Any]
        require(obj?["globalShortcut"] as? String == "CommandOrControl+Space", "mergeJSONConfig preserves unrelated root keys")
        require(ctx7?["command"] as? String == "npx", "mergeJSONConfig preserves sibling MCP servers")
        require(sherman?["command"] as? String == binPath && (sherman?["args"] as? [String]) == AIClientConfigMerger.localModeArgs(for: .claudeDesktop), "mergeJSONConfig sets sherman-st stdio entry")
        require(AIClientConfigMerger.isConfigured(existingData: merged, client: .claudeDesktop, expectedBinaryPath: binPath) == .connected, "isConfigured detects .connected state")
        require(AIClientConfigMerger.isConfigured(existingData: merged, client: .claudeDesktop, expectedBinaryPath: "/opt/Other/ShermanStMCPServer") == .staleBinaryPath, "isConfigured detects .staleBinaryPath on mismatched helper")

        let removed = try AIClientConfigMerger.removeFromJSONConfig(existingData: merged, client: .claudeDesktop)
        let removedObj = try JSONSerialization.jsonObject(with: removed) as? [String: Any]
        let removedServers = removedObj?["mcpServers"] as? [String: Any]
        require(removedServers?["sherman-st"] == nil && removedServers?["context7"] != nil, "removeFromJSONConfig removes only sherman-st")
        require(AIClientConfigMerger.isConfigured(existingData: removed, client: .claudeDesktop, expectedBinaryPath: binPath) == .notConfigured, "isConfigured returns .notConfigured after removal")
        count += 7
    } catch {
        require(false, "JSON merge/remove checks threw unexpectedly: \(error)")
    }

    // 3. VS Code servers + type=stdio and empty-file merge
    do {
        let vsMerged = try AIClientConfigMerger.mergeJSONConfig(
            existingData: nil,
            client: .vsCode,
            serverBinaryPath: binPath
        )
        let vsObj = try JSONSerialization.jsonObject(with: vsMerged) as? [String: Any]
        let vsServers = vsObj?["servers"] as? [String: Any]
        let vsEntry = vsServers?["sherman-st"] as? [String: Any]
        require(vsEntry?["type"] as? String == "stdio" && vsEntry?["command"] as? String == binPath, "VS Code merge writes servers.sherman-st with type=stdio")
        require(AIClientConfigMerger.isConfigured(existingData: vsMerged, client: .vsCode, expectedBinaryPath: binPath) == .connected, "VS Code isConfigured returns .connected")
        count += 2
    } catch {
        require(false, "VS Code merge failed unexpectedly: \(error)")
    }

    // 4. Malformed JSON fails closed without corrupting data
    var malformedFailed = false
    do {
        _ = try AIClientConfigMerger.mergeJSONConfig(
            existingData: Data("{ broken json !!!".utf8),
            client: .cursor,
            serverBinaryPath: binPath
        )
    } catch let err as AIClientConfigMergeError {
        malformedFailed = (err == .malformedJSON)
    } catch {
        malformedFailed = false
    }
    require(malformedFailed, "Malformed JSON fails cleanly with .malformedJSON error")

    var badTableFailed = false
    do {
        _ = try AIClientConfigMerger.mergeJSONConfig(
            existingData: Data("{\"mcpServers\": [1, 2, 3]}".utf8),
            client: .geminiCLI,
            serverBinaryPath: binPath
        )
    } catch let err as AIClientConfigMergeError {
        badTableFailed = (err == .invalidServerTable)
    } catch {
        badTableFailed = false
    }
    require(badTableFailed, "Non-object mcpServers container fails cleanly with .invalidServerTable")
    count += 2

    // 5. Codex TOML merge/remove preserves comments, unrelated tables, and strips stale subtables
    let existingCodexTOML = """
    # Global Codex settings
    model = "gpt-5"

    [mcp_servers.playwright]
    command = "npx"
    args = ["@playwright/mcp"]

    [mcp_servers.sherman-st]
    command = "\(stalePath)"
    args = ["--local-mode"]

    [mcp_servers.sherman-st.env]
    EXTRA = "1"

    [projects."/Volumes/work"]
    trust_level = "trusted"
    """

    require(
        AIClientConfigMerger.isConfigured(
            existingData: Data(existingCodexTOML.utf8),
            client: .codex,
            expectedBinaryPath: binPath
        ) == .staleBinaryPath,
        "Codex TOML detects stale binary path cleanly"
    )

    let mergedTOML = AIClientConfigMerger.mergeCodexTOML(existingText: existingCodexTOML, serverBinaryPath: binPath)
    require(mergedTOML.contains("# Global Codex settings") && mergedTOML.contains("model = \"gpt-5\""), "mergeCodexTOML preserves comments and top-level keys")
    require(mergedTOML.contains("[mcp_servers.playwright]") && mergedTOML.contains("[projects.\"/Volumes/work\"]"), "mergeCodexTOML preserves unrelated TOML tables")
    require(!mergedTOML.contains(stalePath) && !mergedTOML.contains("[mcp_servers.sherman-st.env]"), "mergeCodexTOML strips prior sherman-st section and subtables cleanly")
    require(
        AIClientConfigMerger.isConfigured(
            existingData: Data(mergedTOML.utf8),
            client: .codex,
            expectedBinaryPath: binPath
        ) == .connected,
        "Merged Codex TOML reports .connected"
    )

    let removedTOML = AIClientConfigMerger.removeFromCodexTOML(existingText: mergedTOML)
    require(!removedTOML.contains("[mcp_servers.sherman-st]") && removedTOML.contains("[mcp_servers.playwright]") && removedTOML.contains("[projects.\"/Volumes/work\"]"), "removeFromCodexTOML removes only sherman-st while keeping sibling tables")
    require(
        AIClientConfigMerger.isConfigured(
            existingData: Data(removedTOML.utf8),
            client: .codex,
            expectedBinaryPath: binPath
        ) == .notConfigured,
        "Removed Codex TOML reports .notConfigured"
    )
    count += 7

    // 6. Shared MCP catalog integrity & HTTP snippet
    let toolNames = ShermanStMCPCatalog.v1ToolDefinitions.compactMap { $0["name"] as? String }
    require(
        toolNames.count == 62 &&
            toolNames.contains("target.list") &&
            toolNames.contains("target.select") &&
            toolNames.contains("gui.drag") &&
            toolNames.contains("gui.inspect") &&
            toolNames.contains("screen.ocr") &&
            toolNames.contains("window.list") &&
            toolNames.contains("clipboard.read") &&
            toolNames.contains("terminal.cancel") &&
            toolNames.contains("bridge.push_to_target") &&
            toolNames.contains("bridge.pull_from_target") &&
            toolNames.contains("session.wait") &&
            toolNames.contains("browser.navigate") &&
            toolNames.contains("file.edit") &&
            toolNames.contains("terminal.spawn") &&
            !toolNames.contains("file.permanent_delete"),
        "ShermanStMCPCatalog exposes 62 active tools (including Wave 3 audit, update, recording, port-forward & platform tools) and excludes file.permanent_delete"
    )
    let httpSnippet = AIClientConfigMerger.streamableHTTPSnippet(port: 48765, bearerToken: "abc123")
    require(httpSnippet.contains("http://127.0.0.1:48765/mcp") && httpSnippet.contains("Bearer abc123"), "streamableHTTPSnippet emits loopback URL and Bearer header")
    count += 2

    return count
}
