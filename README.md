# Sherman St

Sherman St is a native macOS authorization control plane and MCP host for supervising AI agents. It lets models inspect files, edit documents, run terminal commands, and operate apps or isolated virtual machines without holding ambient system privileges. Built in Swift 6 for macOS 14.0+ on Apple Silicon with zero third-party runtime dependencies, it routes every local and remote tool call through one synchronized authorization authority.

## Security model

- Single authorization authority: approvals, 30-day in-memory folder grants, pinned root generations, replay checks, and action execution commit inside one lockstep decision point to prevent check-then-act races.
- Descriptor-pinned file access: every path resolves component-by-component from an open directory descriptor (`openat` with `O_NOFOLLOW`). This stops symlinks, `..` traversal, and cross-mount escapes. Writes use atomic temporary files with `renameat`.
- Two-stage secret protection: reading classified files such as PEM private keys or credentials requires a locally created folder grant plus a one-use approval bound to that exact file revision and purpose.
- Safe deletion and terminal isolation: permanent deletion (`file.permanent_delete`) is disabled in v1.0 because macOS APFS has no atomic expected-identity unlink primitive; `file.move_to_trash` provides recoverable removal. Terminal commands run with scrubbed environments, capped output, command classification, and isolated temporary directories.
- Supervised GUI input and anti-self-approval: screen capture and mouse or keyboard input require an approved time-boxed session. Destructive shortcuts and sensitive apps (Keychain Access, password managers, System Settings privacy panes) escalate on every action. Synthetic input cannot reach Sherman St itself or macOS security dialogs.
- Verified MCP transports: local stdio connects over a `0600` Unix domain socket checked by kernel UID. Local HTTP binds strictly to `127.0.0.1` with DNS-rebinding checks and constant-time 256-bit Bearer tokens. Remote tunnels verify the pinned tunnel binary by executable hash and pass credentials from the macOS Data Protection Keychain over a one-shot FIFO. Secrets never appear in arguments or environment variables.

## Features

- Four execution targets: run tasks on your **Local Mac** (with zero-interruption background app control and optional **Hide Completely**), on an off-screen **Virtual Display** that leaves your main monitor free, inside isolated macOS and ARM64 Linux **Agent VMs** over zero-network `AF_VSOCK`, or on **Remote SSH** hosts (macOS, Linux, and Windows) with Bonjour discovery, Wake-on-LAN, and live screen streaming.
- Per-`(Connection × Target)` permission firewall: each AI client and target pair gets its own isolated posture (folders, projects, mounted volumes, app allowlist, terminal & GUI budgets, and sensitive-data grants), with optional **Pinned** or **Agent-Switchable** target routing.
- Broad AI client support: one-click setup for Claude Desktop, Claude Code, OpenAI Codex / ChatGPT Desktop, Gemini CLI, Cursor, VS Code, and Windsurf. Local Streamable HTTP MCP connects Ollama, LM Studio, Cline, and custom SDKs, and OpenAI Secure MCP Tunnel connects ChatGPT Web.
- Projects and runs: each workspace organizes project folders and timestamped runs with saved screenshots, terminal logs, redacted traces, and run summaries.
- Live supervision controls: monitor activity and live screen output, take over manually (`⌘⇧H`), set optional action budgets, or stop automation immediately with a configurable global kill-switch (default `⌃⌥K`).

## Governed tools

| Tool | Gate | Behavior |
| :--- | :--- | :--- |
| `file.list` | Routine | Descriptor-pinned directory listing; never reads file contents. |
| `file.read` | Routine or two-stage | Reads up to 1 MiB. Classified secrets require a folder grant and one-use approval. |
| `file.write` | Routine (pinned) | Atomic write inside a pinned directory (1 MiB cap). |
| `file.move_to_trash` | Approval-free | Recoverable move to macOS Trash after parent validation. |
| `app.open` | Allowlist | Opens allowlisted apps on the host, Virtual Display, Agent VM, or Remote SSH target. |
| `terminal.run`, `terminal.cancel` | Classified and approved | Read-only commands run directly; mutating commands prompt; destructive deletes block; supports cancellation. |
| `screen.capture` | Supervised session | Captures a bounded screenshot excluding Sherman St and sensitive apps, with optional project saving. |
| `gui.click`, `gui.drag`, `gui.type`, `gui.hotkey`, `gui.scroll` | Supervised and guarded | Display-bounded background/virtual input with per-action escalation on destructive shortcuts and sensitive apps. |
| `target.list`, `target.select` | Routing-scoped | Lists authorized targets for the active connection and switches targets when Agent-Switchable routing is enabled. |
| `bridge.push_to_target`, `bridge.pull_from_target` | Workspace-scoped | Transfers files between the host project workspace and an Agent VM or Remote SSH target. |
| `run.start`, `run.complete`, `session.wait` | Project-scoped | Starts and summarizes structured runs in the active project and waits cleanly for async UI/process state. |
| `file.permanent_delete` | Disabled | Disabled in v1.x; use `file.move_to_trash`. |

## Screenshots

- [Live screen feed, terminal, and governance telemetry](screenshots/gui%20%231.png)
- [Live screen feed, terminal, and projects workspace](screenshots/gui%20%232.png)
- [Projects, runs, and structured terminal](screenshots/gui%20%233.png)
- [Security monitor, approvals, activity log, and access control](screenshots/gui%20%234.png)
- [VM & Display Studio and AI connections settings](screenshots/gui%20%235.png)

## Quick start

Sherman St requires an Apple Silicon Mac on macOS 14.0+ and Xcode or the Swift 6 toolchain when building from source.

Build the binaries:

```bash
swift build -Xswiftc -warnings-as-errors
```

Package the macOS app bundle or release DMG:

```bash
bash scripts/build-app.sh
bash scripts/package-release.sh
```

To connect an AI client, open Sherman St, go to Connections (or Settings → Connection), and click Connect next to any detected local client, or start Local Streamable HTTP MCP for local models and custom agents. Restart your client to load the configuration.

## Documentation

- [User Guide](docs/user-guide/README.md)—quick start, permissions, AI client setup, execution modes, VMs, security, and troubleshooting.
- [Linux Agent VM Setup](docs/LINUX_VM_SETUP.md)—configuring ARM64 Linux VMs and the guest agent.

## License

Apache License 2.0. See [LICENSE](LICENSE).
