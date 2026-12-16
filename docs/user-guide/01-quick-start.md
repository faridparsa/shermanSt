# Quick Start (2 Minutes)

> **Category:** Getting Started

Get **Sherman St** running, grant macOS permissions, connect an AI client, and verify your first tool call in under two minutes.

---

## 1. Launch & Complete Permissions

1. Open **Sherman St.app** (if macOS blocks the first launch because it is a local/unsigned build, follow the 30-second steps in **02 · First Launch, Gatekeeper & Permissions**).
2. In the **Setup Guide** (or **Help → Quick Setup Guide**), grant:
   - **Accessibility** (`System Settings → Privacy & Security → Accessibility`) — needed for window hit-testing, Anti-Self-Approval protection, and GUI actions.
   - **Screen Recording** (`System Settings → Privacy & Security → Screen Recording`) — needed for `screen.capture` and live Virtual Display streaming. (macOS requires **Quit & Reopen** after toggling this on.)

---

## 2. Connect Your AI Client (1 Click)

1. Open **Settings (`⌘,`) → Connection** (or click the **Connection** pill in the top bar).
2. Under **1-Click Local AI Apps & Coding Agents**, find your installed client (**Claude Desktop**, **Claude Code**, **OpenAI Codex**, **Gemini CLI**, **Cursor**, **VS Code**, or **Windsurf**) and click **Connect**.
   - Sherman St automatically creates a `.shermanst.bak` backup of your existing config and merges `sherman-st` cleanly without overwriting your other MCP servers.
3. Alternatively, enable **Local Streamable HTTP MCP** (`http://127.0.0.1:48765/mcp`) with Bearer token auth for local SDKs, Ollama, LM Studio, or Python/TypeScript agents.

---

## 3. Pick an Execution Mode

Switch modes anytime from the top **Menu Bar** or **VM & Display Studio**:
- **Local Mac**: Fastest direct assistance on your desktop (every sensitive action still prompts locally).
- **Virtual Display** *(Recommended for GUI web/app tasks)*: Runs automation on a private `1920x1080` extended virtual monitor with sub-6 ms cursor snap-back so your physical mouse stays free.
- **Agent VM**: Full OS isolation in a native Apple Silicon macOS or ARM64 Linux sandbox.

---

## 4. Run Your First Verification Prompt

Paste a harmless test prompt into your connected AI client:

```text
Using the sherman-st MCP tools, list the files in my current workspace project with file.list, write a short note to shared/hello.md with file.write, and confirm the result.
```

You should see the live call appear inside **Execution Matrix**, any required permission prompt appear in **Approvals**, and the created file inside **Projects & Files**.
