# Quick Start (2 Minutes)

> **Category:** Getting Started

Get **Sherman St** running, complete the first-launch System Readiness checklist, connect an AI client, configure its `(Connection × Target)` scope, and verify your first tool call in under two minutes.

---

## 1. Launch & Complete System Readiness

1. Open **Sherman St.app** (if macOS blocks the first launch because it is a local/unsigned build, follow the 30-second steps in **02 · First Launch, Gatekeeper & Permissions**).
2. On your first launch, Sherman St automatically opens the **System Readiness & Quick Setup** sheet (also accessible anytime via **Help → Quick Setup Guide** or **Settings → System Readiness…**). Grant:
   - **Accessibility** (`System Settings → Privacy & Security → Accessibility`) — needed for window hit-testing, Anti-Self-Approval protection, and zero-interruption background GUI actions.
   - **Screen Recording** (`System Settings → Privacy & Security → Screen Recording`) — needed for `screen.capture`, background app preview, and live Virtual Display streaming. (macOS requires **Quit & Reopen** after toggling this on.)

---

## 2. Connect Your AI Client (1 Click)

1. Open **Settings (`⌘,`) → Connections & Tunnel** (or click the **Connection** pill in the top bar).
2. Under **1-Click Local AI Apps & Coding Agents**, find your installed client (**Claude Desktop**, **Claude Code**, **OpenAI Codex**, **Gemini CLI**, **Cursor**, **VS Code**, or **Windsurf**) and click **Connect**.
   - Sherman St automatically creates a `.shermanst.bak` backup of your existing config and merges `sherman-st` cleanly without overwriting your other MCP servers.
3. Alternatively, enable **Local Streamable HTTP MCP** (`http://127.0.0.1:48765/mcp`) with Bearer token auth for local SDKs, Ollama, LM Studio, or Python/TypeScript agents.

---

## 3. Configure Allowed Destinations & Profile Scope

Every `(AI Connection × Target Machine)` pair starts in **Strict Default-Deny** until you grant access:

1. In **Settings → Connections & Tunnel**, pick a connection and configure **Allowed Destinations**:
   - **Pinned to 1 Target** *(default)*: Locks that AI client to one machine (e.g., This Mac, Virtual Display, an Agent VM, or a Remote SSH host).
   - **Multi-Target**: Lets the AI call `target.list` and `target.select` to switch strictly among the checkboxes you enable.
2. In **Access Control**, **Settings → Terminal Supervision**, or **Settings → GUI Supervision**, use the **`// PROFILE SCOPE`** bar (`[ Connection ▾ ] → [ Target ▾ ]`) to apply a starter **Preset**, **Clone…** an existing pair, or customize folders, projects, apps, terminal leases, and GUI leases.

---

## 4. Pick an Execution Mode

Switch targets anytime from the top **Menu Bar**, **VM, SSH & Display Studio**, or per-connection routing:
- **Local Mac**: Direct or zero-interruption background control of a bound app on your Mac.
- **Virtual Display** *(Recommended for GUI web/app tasks)*: Runs automation on a private `1920x1080` extended virtual monitor with background mouse/keyboard/clipboard so your physical cursor stays free.
- **Agent VM**: Full OS isolation in a native Apple Silicon macOS or ARM64 Linux sandbox.
- **Remote SSH**: Control remote Linux, macOS, or Windows machines over SSH with a pinned remote root and optional X11 screen/GUI support.

---

## 5. Run Your First Verification Prompt

Paste a harmless test prompt into your connected AI client:

```text
Using the sherman-st MCP tools, call target.list to inspect my authorized destinations and roots, list the files in my active workspace project with file.list, write a short note to shared/hello.md with file.write, and confirm the result.
```

You should see the live call appear inside **Execution Matrix**, any required permission prompt appear in **Approvals**, and the created file inside **Projects & Files**.
