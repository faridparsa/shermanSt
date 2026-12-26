# Sherman St

[Project Website](https://faridparsa.github.io/shermanSt/) · [Research Paper (Zenodo DOI: 10.5281/zenodo.25657473)](https://doi.org/10.5281/zenodo.25657473) · [Releases](https://github.com/faridparsa/shermanSt/releases) · [User Guide](docs/user-guide/README.md)

Let AI use your Mac without touching your screen.

Sherman St connects Claude, ChatGPT, Codex, Gemini, Cursor, VS Code, Windsurf, and local models to your Mac, an off-screen Virtual Display, isolated virtual machines, and remote SSH hosts. One native Swift 6 app runs the shared AI connector—the Model Context Protocol (MCP)—checks every action against local policy before it runs, and asks for your approval on sensitive operations.

## Why use Sherman St

- Keep your mouse and keyboard free. Run AI tasks in the background on your Mac or on an off-screen Virtual Display. Your cursor, active windows, and personal clipboard stay untouched while the model works.
- One bridge for every AI and machine. Connect desktop clients, CLI agents, ChatGPT Web, and local HTTP models from one setup screen. Route each assistant to your Mac, an isolated macOS or ARM64 Linux VM, or a remote SSH server (macOS, Linux, or Windows).
- Per-client and per-machine rules. Every `(AI client × target machine)` pair has its own folder grants, app allowlist, browser rules, and approval limits.
- Dark, Light, and System appearance. Switch the full app—Obsidian Desktop, Classic Split, Settings, and menu bar panels—between Dark, Light, and System appearance from Settings, the menu bar, or the Assistant.
- On-device Assistant and CLI. Switch views, arrange windows, apply any of 8 dock-aware layouts, inspect permissions, back up `.ssconfig` bundles, and run `/shell`, `/gui`, `/target`, `/layout`, `/opacity`, `/appearance`, `/reconnect`, `/status`, or `/stop` locally with zero cloud calls.

## What is new in v1.4.1

- Appearance modes (Dark, Light, System) synced across Settings, Obsidian Desktop, Classic Split, and `.ssconfig` backups.
- On-device Assistant app with separate `.` navigation commands, `/` action commands, command chaining, live autocomplete, and expanded natural-language parsing.
- Redesigned Classic Split mode with a compact target strip, draggable screen and terminal/files/approvals split, and collapsed bottom telemetry drawer.
- Eight dock-aware layout presets (`assistant-focus`, `remote-ops`, `all-in-one`, `gui-supervision`, `coding`, `security-audit`, `run-review`, `sherman-default`) aligned above the bottom dock.
- Settings backups (`.ssconfig` and encrypted `.ssconfig.enc`) with diff previews, pre-import rollback snapshots, and the bundled `shermanst` CLI.
- Remote SSH and capture updates: Windows lock screen curtain dismiss helper, Raspberry Pi Wayland rotation detection with `wtype` keyboard fallback, and bounded per-call `screen.capture` resolution scaling.
- Hit-testable Obsidian Desktop windows at every opacity level (`35%`–`100%`), a quick Reset Window Opacity control, and an inline app picker in Live Screen Feed.

## What AI can do

Sherman St governs 62 active tools across five areas. Permanent deletion (`file.permanent_delete`) stays disabled in v1.x.

| Area | Capabilities | Local guardrails |
| :--- | :--- | :--- |
| Files and binary I/O | List, inspect, search, grep, copy, rename, edit, and read or write text and binary files. | Blocks path traversal and symlink escapes (`openat` with `O_NOFOLLOW`). Edits check SHA-256 hashes, grep skips `.env` files, and secrets require explicit approval. |
| Apps, screen, and input | Open or quit apps, manage windows, capture screenshots with configurable resolution, run Vision OCR, inspect Accessibility trees, and send clicks, drags, or keystrokes. | Runs inside a time-boxed session. Window hit-testing blocks synthetic input on Sherman St windows and known macOS security dialogs. Agent clipboard stays separate from your host clipboard. |
| Browser automation | Navigate pages, read interactive elements, fill forms, click buttons, and run approved JavaScript. | Launches an isolated browser profile automatically or falls back to native Accessibility. Blocks non-web schemes and sensitive domains and redacts password fields. |
| Terminal and scripts | Run shell commands, manage interactive PTY sessions, and execute bounded AppleScript or read-only Windows Registry checks. | Scrubs environments, caps output, blocks destructive deletes, and prompts on mutating commands or scripts. |
| Remote targets and audits | Switch targets, sync files between Mac and VMs or SSH hosts, open loopback SSH port forwards, and record MP4 sessions. | Port forwards bind strictly to `127.0.0.1` with local approval and TTL expiration. Any run exports as an offline HTML and SHA-256 audit bundle. |

See the [User guide](docs/user-guide/README.md) for the full tool reference and setup details.

## System walkthrough

Sherman St connects AI clients—Claude, ChatGPT, Codex, Gemini, Cursor, VS Code, Windsurf, CLI agents, and local HTTP models—to your Mac, an off-screen Virtual Display, isolated macOS or ARM64 Linux Agent VMs, and remote SSH hosts. The ten screenshot pairs below walk through the full system from remote execution to governance, settings, and recovery.

### 1. Remote SSH (Windows)

[Dark](screenshots/remote-ssh-windows-dark.png) · [Light](screenshots/remote-ssh-windows-light.png)

Sherman St routes the same 62 governed MCP tools across your local Mac, an off-screen Virtual Display, isolated VMs over `AF_VSOCK`, and remote SSH servers running macOS, Linux, or Windows. On Windows targets, a lock screen curtain dismiss helper keeps headless sessions usable, and read-only Registry checks sit alongside file, terminal, and GUI control. Loopback SSH port forwards bind strictly to `127.0.0.1` with local approval and automatic expiration.

### 2. Remote SSH (Linux Wayland)

[Dark](screenshots/remote-ssh-linux-dark.png) · [Light](screenshots/remote-ssh-linux-light.png)

For Linux hosts and ARM64 Agent VMs, the guest agent supports Wayland rotation detection and falls back to `wtype` for keyboard input when needed. Background automation stays separate from your own cursor, active windows, and host clipboard. When a model needs visual context, `screen.capture` applies bounded per-call resolution scaling, Vision OCR, and Accessibility tree inspection.

### 3. Assistant workspace

[Dark](screenshots/assistant-workspace-dark.png) · [Light](screenshots/assistant-workspace-light.png)

The on-device Assistant runs locally with zero cloud calls. Use `.` commands to navigate views, `/` commands to run actions like `/shell`, `/gui`, `/target`, `/layout`, `/opacity`, `/appearance`, `/reconnect`, `/status`, or `/stop`, or type plain language to chain actions with live autocomplete. The bundled `shermanst` CLI exposes those same local controls from Terminal.

### 4. Governance and telemetry

[Dark](screenshots/telemetry-workspace-dark.png) · [Light](screenshots/telemetry-workspace-light.png)

Every incoming request passes through one local authority regardless of client. Stdio sockets enforce `0600` permissions and kernel UID checks, loopback HTTP requires a 256-bit token, and the ChatGPT Web tunnel uses a pinned binary verified by SHA-256 with a one-shot FIFO. Telemetry tracks active connections, target state, tool counts, and execution status in real time.

### 5. Classic Split

[Dark](screenshots/classic-split-dark.png) · [Light](screenshots/classic-split-light.png)

Classic Split puts a compact target strip above draggable screen, terminal, files, and approvals panes, with a collapsible telemetry drawer at the bottom. You can switch between Classic Split and Obsidian Desktop at any time; Obsidian windows stay hit-testable across `35%` to `100%` opacity and include a quick Reset Window Opacity control. Live Screen Feed adds an inline app picker for focused background supervision.

### 6. Projects and files

[Dark](screenshots/projects-workspace-dark.png) · [Light](screenshots/projects-workspace-light.png)

File access stays scoped per `(AI client × target machine)` pair. Path traversal and symlink escapes are blocked via `openat` with `O_NOFOLLOW`, edits verify SHA-256 hashes before writing, grep skips `.env` files, and secret paths require explicit approval. Permanent deletion (`file.permanent_delete`) remains disabled in v1.x. You can also sync files directly between your Mac, VMs, and SSH hosts.

### 7. Coding layout

[Dark](screenshots/coding-layout-dark.png) · [Light](screenshots/coding-layout-light.png)

Eight dock-aware layout presets (`assistant-focus`, `remote-ops`, `all-in-one`, `gui-supervision`, `coding`, `security-audit`, `run-review`, `sherman-default`) arrange panes cleanly above the bottom dock. During coding runs, terminal commands execute in scrubbed environments with capped output, destructive delete blocking, and interactive PTY management. Browser automation runs in an isolated profile or falls back to native Accessibility, blocks non-web schemes and sensitive domains, and redacts password fields.

### 8. Run review and replay

[Dark](screenshots/run-review-dark.png) · [Light](screenshots/run-review-light.png)

Sherman St records every tool call, approval decision, and redacted output so you can inspect past runs after the fact. GUI supervision sessions support time-boxed MP4 recording, and any run exports as an offline HTML timeline paired with a SHA-256 manifest. Window hit-testing prevents synthetic input from touching Sherman St itself or known macOS security dialogs.

### 9. Security, approvals, and access control

[Dark](screenshots/security-audit-dark.png) · [Light](screenshots/security-audit-light.png)

Every `(AI client × target machine)` pair maintains independent folder grants, app allowlists, browser rules, and approval limits. Mutating commands, AppleScript calls, and sensitive file actions pause on a one-use approval ledger until you approve or deny them. Optional on-device Apple Foundation Models help translate plain-language requests into structured policy proposals for review before anything changes.

### 10. Settings and appearance

[Dark](screenshots/settings-appearance-dark.png) · [Light](screenshots/settings-appearance-light.png)

Appearance switches between Dark, Light, and System across Settings, Obsidian Desktop, Classic Split, and menu bar panels. Settings bundles export as `.ssconfig` or encrypted `.ssconfig.enc` files with diff previews and automatic pre-import rollback snapshots. You can trigger backups, inspect configuration state, and restore snapshots from Settings or the `shermanst` CLI.

## Research paper, benchmarks, and citation

Sherman St is documented in an open-access preprint archived on Zenodo:

- **Paper:** *Sherman St: A linearizable, descriptor-pinned local authorization control plane for desktop AI agents* (Farid Parsa, Independent Systems Research, December 2026)
- **Zenodo DOI:** [https://doi.org/10.5281/zenodo.25657473](https://doi.org/10.5281/zenodo.25657473)

Key architecture, empirical findings, and evaluation results in the paper:

- **Single linearizable authority:** All three MCP transports converge on `CanonicalCommitAuthority` and a per-`(Connection × Target)` firewall (`ScopedProfileStore`) with zero third-party runtime dependencies (262 Swift files, 159,758 LOC).
- **Empirical macOS findings:** Public APFS APIs lack an atomic expected-identity unlink primitive (`st_gen == 0`), so `file.permanent_delete` stays disabled in v1.x. In shell supervision, a `setsid()` closed-pipe descendant escape breaks automatic `TMPDIR` cleanup, so Sherman St preserves isolated temp directories after spawn.
- **Measured Apple Silicon latency (v1.0 reproducible harness):** `CanonicalCommitAuthority` cycle runs in `0.0593 ms` (p50), local MCP `file.read` in `0.2197 ms` (p50), and `CGWindowList` anti-self-approval hit-testing in `16.4823 ms` (p50).
- **Verification coverage:** 2,464 automated invariants in the v1.0 baseline (57 suites) plus 34 core invariant suites, 180 Agent VM/PiP invariants, 108 local MCP end-to-end checks, 31 GUI policy checks, and 21 Linux guest agent self-tests in v1.4.1.

```bibtex
@misc{parsa2026shermanst,
  author       = {Parsa, Farid},
  title        = {{Sherman St: A linearizable, descriptor-pinned local authorization control plane for desktop AI agents}},
  year         = {2026},
  month        = dec,
  publisher    = {Zenodo},
  version      = {1.4.1},
  doi          = {10.5281/zenodo.25657473},
  url          = {https://doi.org/10.5281/zenodo.25657473}
}
```

## Quick start

Sherman St runs on Apple Silicon Macs with macOS 14.0 or later. Download `ShermanSt-v1.4.1-arm64.dmg` from [Releases](https://github.com/faridparsa/shermanSt/releases), or build from source with Swift 6:

```bash
bash scripts/verify-core.sh
zsh scripts/build-app.sh debug
zsh scripts/package-release.sh
```

Open Sherman St, go to Connections, and click Connect next to any detected AI client. Restart the client to load the connection.

## Documentation

- [User guide](docs/user-guide/README.md)—setup, permissions, AI clients, execution targets, and troubleshooting.
- [Settings backup and the CLI](docs/user-guide/10-settings-backup-and-cli.md)—`.ssconfig` backups, diff previews, rollback, and the `shermanst` CLI.
- [Assistant and command reference](docs/user-guide/11-assistant-and-commands.md)—on-device Assistant layers, `.` navigation commands, `/` action commands, and plain-language equivalents.
- [Linux Agent VM setup](docs/LINUX_VM_SETUP.md)—configuring ARM64 Linux VMs and the guest agent.

## License

Apache License 2.0. See [LICENSE](LICENSE).
