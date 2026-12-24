# Sherman St user guide

Documentation for Sherman St is split into two parts: task-focused help for everyday use and an advanced reference for technical users and reviewers.

> All guides in this folder are bundled inside **Sherman St.app** (`Contents/Resources/Docs/`) so you can search and read them offline inside **Help → Documentation Hub** or via Spotlight Command Search.

## Everyday help

Start here if you want to install Sherman St, connect an AI app, and run tasks safely.

| Order | Guide | Covers |
| :--- | :--- | :--- |
| 01 | [Quick start](./01-quick-start.md) | 2-minute launch, System Readiness pop-up, connecting your first AI client, setting Allowed Destinations, and running your first task. |
| 02 | [First launch, Gatekeeper, and permissions](./02-first-launch-gatekeeper-and-permissions.md) | Opening unsigned open-source builds on macOS and granting Accessibility, Screen Recording, and folder access. |
| 03 | [Connecting AI clients](./03-connecting-ai-clients.md) | One-click setup for Claude Desktop, Claude Code, Codex, Gemini CLI, Cursor, VS Code, Windsurf, local HTTP models, and ChatGPT Web. |
| 04 | [Execution modes](./04-execution-modes.md) | Local Mac, Virtual Display, Agent VM, and Remote SSH modes, Dark/Light/System appearance, Obsidian Desktop and Classic Split, preset layouts, and supervision controls. |
| 05 | [Linux and macOS Agent VMs](./05-linux-and-macos-vms.md) | Setting up Apple Silicon macOS VMs and ARM64 Linux sandboxes. |
| 06 | [Security, approvals, and privacy](./06-security-approvals-and-privacy.md) | Per-client and per-machine rules, local approvals, sensitive file protection, recoverable Trash, and redacted traces. |
| 07 | [Troubleshooting](./07-troubleshooting.md) | Fixes for Gatekeeper prompts, Screen Recording relaunches, MCP connection errors, HTTP `401`/`403`, Linux X11/Wayland tools, Remote SSH, and external drives. |

## Advanced reference

Use these guides for exact MCP tool definitions, security boundaries, CLI commands, and technical terminology.

| Order | Guide | Covers |
| :--- | :--- | :--- |
| 08 | [Tool reference](./08-tool-reference.md) | All 62 active MCP tools, their policy and approval gates, and why `file.permanent_delete` stays disabled. |
| 09 | [Architecture and technical glossary](./09-architecture-and-glossary.md) | Request lifecycle, `CanonicalCommitAuthority`, verified MCP transports, `O_NOFOLLOW` containment, anti-self-approval limits, verification suites, and an A–Z glossary. |
| 10 | [Settings backup and the CLI](./10-settings-backup-and-cli.md) | Exporting and importing `.ssconfig` and `.ssconfig.enc` bundles, rollback snapshots, `shermanst` CLI commands, exit codes, and anti-self-escalation rules. |
| 11 | [Assistant and command reference](./11-assistant-and-commands.md) | On-device Assistant layers, `.` navigation and window commands, `/` action commands, command chaining, autocomplete, and plain-language equivalents. |
| Appendix | [Linux Agent VM setup](../LINUX_VM_SETUP.md) | Full ARM64 Linux VM provisioning and guest agent setup instructions. |
