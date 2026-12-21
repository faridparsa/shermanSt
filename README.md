# Sherman St

Let AI use your Mac without touching your screen.

Sherman St connects Claude, ChatGPT, Codex, Gemini, Cursor, VS Code, Windsurf, and local models to your Mac, an off-screen Virtual Display, isolated virtual machines, and remote SSH hosts. One native Swift 6 app runs the shared AI connector—the Model Context Protocol (MCP), which lets AI apps use local tools without custom plugins—evaluates every action against local policy before it runs, and prompts for your approval on sensitive operations.

## Why use Sherman St

- **Keep your mouse and keyboard free.** Run AI tasks in the background on your Mac or on an off-screen Virtual Display. Your cursor, active windows, and personal clipboard stay untouched while the model works.
- **One bridge for every AI and machine.** Connect desktop clients, CLI agents, ChatGPT Web, and local HTTP models from one setup screen. Route each assistant to your Mac, an isolated macOS or ARM64 Linux VM, or a remote SSH server (macOS, Linux, or Windows).
- **Per-client and per-machine rules.** Every `(AI client × target machine)` pair gets its own folder grants, app allowlist, browser rules, and approval limits.
- **Built-in safety and audit trails.** Every file read, command, browser action, and click passes through one synchronized local authority. You can pause automation, trigger the emergency kill-switch from the toolbar or your configured shortcut, or export a standalone SHA-256 audit bundle for any run.

## What AI can do

Sherman St governs 62 active tools across five areas. Permanent deletion (`file.permanent_delete`) stays disabled in v1.x.

| Area | Capabilities | Local guardrails |
| :--- | :--- | :--- |
| **Files and binary I/O** | List, inspect, search, grep, copy, rename, edit, and read or write text and binary files. | Path traversal and symlink escapes are blocked (`openat` with `O_NOFOLLOW`). Edits check SHA-256 hashes, grep skips `.env` files, and secrets require explicit approval. |
| **Apps, screen, and input** | Open or quit apps, manage windows, capture screenshots, run Vision OCR, inspect Accessibility trees, and send clicks, drags, or keystrokes. | Runs inside a time-boxed session. Window hit-testing and target checks block synthetic input on Sherman St windows and known macOS security dialogs. Agent clipboard stays separate from your host clipboard. |
| **Browser automation** | Navigate pages, read interactive elements, fill forms, click buttons, and run approved JavaScript. | Launches an isolated browser profile automatically or falls back to native Accessibility. Blocks non-web schemes and sensitive domains and redacts password fields. |
| **Terminal and scripts** | Run shell commands, manage interactive PTY sessions, and execute bounded AppleScript or read-only Windows Registry checks. | Scrubs environments, caps output, blocks destructive deletes, and prompts on mutating commands or scripts. |
| **Remote targets and audits** | Switch targets, sync files between Mac and VMs or SSH hosts, open loopback SSH port forwards, and record MP4 sessions. | Port forwards bind strictly to `127.0.0.1` with local approval and TTL expiration. Any run exports as an offline HTML and SHA-256 audit bundle. |

See the [User Guide](docs/user-guide/README.md) for the full tool reference and setup details.

## Screenshots

- [Live screen feed, terminal, and telemetry](screenshots/gui%20%231.png)
- [Live screen feed, terminal, and projects workspace](screenshots/gui%20%232.png)
- [Projects, runs, and structured terminal](screenshots/gui%20%233.png)
- [Security monitor, approvals, activity log, and access control](screenshots/gui%20%234.png)
- [VM and Display Studio and AI connections](screenshots/gui%20%235.png)

## Quick start

Sherman St runs on Apple Silicon Macs with macOS 14.0 or later. Download `ShermanSt-v1.3.0-arm64.dmg` from [Releases](https://github.com/faridparsa/shermanSt/releases), or build from source with Swift 6:

```bash
swift build -Xswiftc -warnings-as-errors
bash scripts/build-app.sh
bash scripts/package-release.sh
```

Open Sherman St, go to Connections, and click Connect next to any detected AI client. Restart the client to load the connection.

## Documentation

- [User Guide](docs/user-guide/README.md)—setup, permissions, AI clients, execution targets, and troubleshooting.
- [Linux Agent VM Setup](docs/LINUX_VM_SETUP.md)—configuring ARM64 Linux VMs and the guest agent.

## License

Apache License 2.0. See [LICENSE](LICENSE).
