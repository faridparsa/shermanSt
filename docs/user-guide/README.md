# Sherman St User Guide

Beginner-friendly, task-focused documentation for **Sherman St** — your local, security-first macOS authorization control plane, per-`(Connection × Target)` permission firewall, and multi-transport MCP server.

> All files in this folder are also bundled inside **Sherman St.app** (`Contents/Resources/Docs/`) so you can search and read the exact same guide directly inside **Help → Documentation Hub (`⌘?`)** or via Spotlight (`⌘K`).

---

## Guides

| Order | Guide | Covers |
|---|---|---|
| 01 | [Quick Start](./01-quick-start.md) | 2-minute launch, System Readiness pop-up, connecting your first AI client, setting Allowed Destinations & Profile Scope, and running your first task. |
| 02 | [First Launch, Gatekeeper & Permissions](./02-first-launch-gatekeeper-and-permissions.md) | Bypassing macOS Gatekeeper cleanly on unsigned/local builds, Accessibility, Screen Recording, and Folders & Drives. |
| 03 | [Connecting AI Clients](./03-connecting-ai-clients.md) | 1-click setup for Claude Desktop, Claude Code, Codex, Gemini CLI, Cursor, VS Code, Windsurf, Local HTTP MCP, ChatGPT Web, and per-connection **Allowed Destinations** (Pinned vs Multi-Target). |
| 04 | [Execution Modes (Local Mac, Virtual Display, Agent VM & Remote SSH)](./04-execution-modes.md) | All 4 execution tiers, zero-interruption background mouse/keyboard/clipboard, Remote SSH targets, Take Over (`⌘⇧H`), Emergency Kill Switch (`⌃⌥K` / `⌥Space`), and Mini HUD (`⌃⌥M`). |
| 05 | [Linux & macOS Agent VMs](./05-linux-and-macos-vms.md) | Provisioning Apple Silicon macOS VMs and ARM64 Linux sandboxes (with link to the full [Linux Setup Guide](../LINUX_VM_SETUP.md)). |
| 06 | [Security, Approvals & Privacy](./06-security-approvals-and-privacy.md) | Per-`(Connection × Target)` isolated profiles (`// PROFILE SCOPE`), `CanonicalCommitAuthority`, descriptor-pinned `folder:<id>` roots, two-stage sensitive grants, Anti-Self-Approval, recoverable Trash, and redacted traces. |
| 07 | [Troubleshooting](./07-troubleshooting.md) | Fast fixes for Gatekeeper blocks, Screen Recording relaunches, MCP connection errors, HTTP `401`/`403`, Linux X11 tools, Remote SSH, and external drives. |
