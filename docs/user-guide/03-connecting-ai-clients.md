# Connecting AI Clients & Allowed Destinations

> **Category:** Connections

Connect local desktop AI apps, terminal coding agents, custom Python/TypeScript SDKs, or ChatGPT Web in one place via **Settings (`⌘,`) → Connections & Tunnel**, and control exactly which target machines each connection can reach.

---

## 1-Click Stdio Clients (`--local-mode`)

All local stdio clients launch the real signed helper inside the app bundle (`Contents/Helpers/ShermanStMCPServer --local-mode`) and talk over a `0700` local socket with identical `CanonicalCommitAuthority` security checks and per-connection identity (`--client-id`).

Click **Connect** next to any client in **Connections & Tunnel → 1-Click Local AI Apps & Coding Agents** (Sherman St saves a `.shermanst.bak` backup automatically before editing):

| Client | Config File Modified | JSON / TOML Key |
|---|---|---|
| **Claude Desktop** | `~/Library/Application Support/Claude/claude_desktop_config.json` | `mcpServers["sherman-st"]` |
| **Claude Code CLI** | `~/.claude.json` | `mcpServers["sherman-st"]` |
| **OpenAI Codex / ChatGPT Desktop** | `~/.codex/config.toml` | `[mcp_servers.sherman-st]` |
| **Gemini CLI** | `~/.gemini/settings.json` | `mcpServers["sherman-st"]` |
| **Cursor** | `~/.cursor/mcp.json` | `mcpServers["sherman-st"]` |
| **VS Code / GitHub Copilot** | `~/Library/Application Support/Code/User/mcp.json` | `servers["sherman-st"]` |
| **Windsurf** | `~/.codeium/windsurf/mcp_config.json` | `mcpServers["sherman-st"]` |

### CLI Quick Commands
If you prefer adding Sherman St via a CLI tool:

```bash
# Claude Code CLI
claude mcp add --scope user sherman-st -- "/Applications/Sherman St.app/Contents/Helpers/ShermanStMCPServer" --local-mode

# OpenAI Codex CLI
codex mcp add sherman-st -- "/Applications/Sherman St.app/Contents/Helpers/ShermanStMCPServer" --local-mode
```

> After connecting a desktop client like Claude Desktop or Cursor for the first time, **restart that client** so it reloads its MCP server list.

---

## Per-Connection Allowed Destinations (Pinned vs Multi-Target)

Every connected AI client has its own **Allowed Destinations** policy inside **Settings → Connections & Tunnel**:
- **Pinned to 1 Target**: The client is locked to a single destination (This Mac, Virtual Display, a specific Agent VM, or a specific Remote SSH target). Calls to `target.select` are rejected (`TARGET_SWITCH_FORBIDDEN`).
- **Multi-Target**: Select multiple checkboxes (e.g., *This Mac*, *Virtual Display*, *Agent VM*, *Remote SSH*). The AI can inspect allowed machines and their `authorized_roots` via `target.list` and switch its active destination via `target.select` without affecting any other AI client.
- **Per-Pair Permissions**: Switching targets immediately switches to that `(Connection × Target)` pair's isolated permission profile (folders, projects, apps, terminal leases, and GUI leases).

---

## Local Streamable HTTP MCP (Ollama, LM Studio, Python/TS SDKs)

Sherman St includes a native loopback HTTP/1.1 MCP server bound strictly to `127.0.0.1` (default port `48765`, configurable `48000–59999`) with:
- Mandatory constant-time **256-bit Bearer Token** (`Authorization: Bearer <token>`) and named HTTP client tokens so each SDK/agent gets its own `ConnectionID`
- **DNS-rebinding protection** rejecting non-loopback `Host` or `Origin` headers (`403 Forbidden`)
- Optional macOS Keychain persistence across restarts

Test the health endpoint or inspect the copyable JSON config right inside **Connections & Tunnel**:

```bash
curl -sS -H "Authorization: Bearer <YOUR_BEARER_TOKEN>" http://127.0.0.1:48765/health
```

```json
{
  "mcpServers": {
    "sherman-st": {
      "url": "http://127.0.0.1:48765/mcp",
      "headers": {
        "Authorization": "Bearer <YOUR_BEARER_TOKEN>"
      }
    }
  }
}
```

---

## ChatGPT Web (OpenAI Secure MCP Tunnel)

To connect **ChatGPT on the Web** over an outbound encrypted tunnel:
1. Obtain a `tunnel_...` ID and runtime API key from your OpenAI Secure MCP Tunnel setup.
2. Open **Settings (`⌘,`) → Connections & Tunnel → ChatGPT Web (OpenAI Secure MCP Tunnel)**.
3. Save the **Tunnel ID** and paste your **Runtime API key** (stored in macOS Data Protection Keychain; ad-hoc unsigned local builds can opt into the *Local-dev login Keychain fallback* toggle).
4. Click **Connect Tunnel**. All approvals still remain **strictly local** on your Mac.
