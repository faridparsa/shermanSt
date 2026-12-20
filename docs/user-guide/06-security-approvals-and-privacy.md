# Security, Approvals & Privacy Model

> **Category:** Security

Sherman St is built so that **every MCP transport** (Local Stdio, Local Streamable HTTP, and OpenAI Secure MCP Tunnel) passes through the exact same local host security boundary and per-`(Connection × Target)` isolation model.

---

## Per-`(Connection × Target)` Isolated Profiles (`// PROFILE SCOPE`)

- **Strict Default-Deny**: Every new `(AI Connection × Target Machine)` pair starts completely locked (no folders, no projects, no apps, no terminal, no screen capture, no GUI input) until you explicitly grant access or apply a starter **Preset** (or **Clone…** an existing pair).
- **Zero Cross-Contamination**: Granting Claude Code access to a project on your Mac does **not** grant Cursor, ChatGPT Web, or a Remote SSH target that same access.
- **Authorized Roots Discovery (`target.list`)**: AI clients inspect `target.list` to see their allowed destinations and `authorized_roots` (`project`, `workspace`, `target`, `home`, `folder:<id>`, `mounted-volume:<uuid>`) rather than guessing host paths.

---

## Core Security Guarantees

- **Single Linearizable Authority (`CanonicalCommitAuthority`)**: No tool executes directly from an AI client. Every call passes deterministic admission (`CanonicalMCPRequestAdmission`), scoped profile evaluation, lease/budget validation, and local approval rules before dispatching.
- **Strict Local-Only Approvals**: Approval prompts render exclusively inside Sherman St on your Mac (root `.sheet(item:)` + Mini HUD approval drawer) and **never** inside remote AI chat UIs. Optional **Touch ID (`LocalAuthentication`)** gating can be enabled in Settings.
- **Anti-Self-Approval Hard-Block**: Before dispatching `gui.click`, `gui.drag`, `gui.type`, `gui.hotkey`, or `gui.scroll`, Sherman St hit-tests the target coordinates and frontmost window (`CGWindowListCopyWindowInfo`). Any interaction targeting **Sherman St itself**, **`SecurityAgent`**, **`CoreServicesUIAgent`**, **`UserNotificationCenter`**, or TCC permission prompts is **hard-blocked** (never even prompts).
- **Descriptor-Pinned File Containment (`O_NOFOLLOW`)**: Path components containing `..`, symlinks pointing outside allowed folders, null bytes, or escapes outside granted `folder:<id>` roots, mounted volumes, or `WorkspaceRoot` are rejected at open time using file-descriptor pinning.
- **No Permanent Deletion (APFS Safety Boundary)**: `file.permanent_delete` is permanently disabled (`-32601` error). Deletions use macOS recoverable **Trash** (`file.move_to_trash`), and destructive terminal flags like `rm -rf` are blocked by policy.
- **Two-Stage Sensitive Grants & Denylist**: Credential/config locations (e.g., `.ssh`, `.aws`, `.gnupg`, Keychains) and password-manager apps (1Password, Bitwarden, Keychain Access, System Settings Privacy) require explicit time-bounded **Sensitive Grants** or per-action escalation.
- **Action & Command Budget Guardrails**: Supervised GUI & Terminal sessions support configurable finite action/command caps (e.g., `15` actions, `25` commands) per pair that auto-pause atomically when exhausted.
- **Zero-Secret Trace Logs**: `trace.json` records redacted parameters (for example `<redacted N chars>` for `gui.type`) — never passwords, API keys, command stdout secrets, or raw keystrokes.
