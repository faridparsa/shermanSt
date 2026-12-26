# Architecture and technical glossary
<!-- category: Advanced Reference -->

This guide explains the security boundaries, system components, and technical terms inside Sherman St for engineers, administrators, and reviewers.

## Request lifecycle and single local authority

Every tool call from every AI client passes through one synchronized local decision point named `CanonicalCommitAuthority`. Transport ingress, policy evaluation, one-use approval consumption, and action staging happen in lockstep so asynchronous UI actors cannot race past security checks.

1. **Verified ingress**: A client sends a JSON-RPC request over Stdio, Loopback HTTP, or a pinned tunnel binary.
2. **Scope resolution**: Sherman St maps the request to its `(Connection × Target)` profile (`ScopedConnectionTargetProfile`).
3. **Replay and policy evaluation**: `CanonicalCommitAuthority` rejects replayed nonces and evaluates the action against folder grants, app allowlists, browser rules, and command classification.
4. **Approval binding (when required)**: Routine reads inside granted folders run directly. Sensitive actions—such as classified secret reads, mutating shell commands, `browser.eval_js`, host clipboard access, bridge transfers, and port forwards—pause until you approve a one-use commitment bound to the exact parameters or SHA-256 hash.
5. **Execution and audit recording**: The target adapter executes the action and writes a redacted entry to the run trace.

## Verified MCP transports

Sherman St runs three local MCP transports with distinct authentication boundaries:

- **Stdio (`ShermanStMCPServer`)**: Connects local desktop and CLI clients over a `0600` Unix domain socket with kernel peer-UID verification (`LOCAL_PEERCRED`).
- **Loopback HTTP (`LocalHTTPMCPServer`)**: Binds strictly to `127.0.0.1` and requires a per-connection 256-bit bearer token.
- **Pinned tunnel binary**: Connects web clients such as ChatGPT Web through a SHA-256-verified tunnel binary with a one-shot FIFO handshake.

## Per-(Connection × Target) firewall

Permissions in Sherman St are never global. Each pair of an AI client connection and an execution target receives an isolated `ScopedConnectionTargetProfile`.

- Folder grants (`folder:<id>`, `mounted-volume:<uuid>`, `project`, `target`) apply only to that pair.
- App allowlists, browser domain rules, and terminal permissions stay independent across targets.
- Switching targets via `target.select` immediately swaps the active profile and clears prior target approvals.

## Filesystem containment and APFS limits

Sherman St resolves every path component by component from an open directory file descriptor with `openat(..., O_NOFOLLOW)`. Any symlink escape or `..` traversal fails closed at the kernel boundary. File writes stage content into an atomic temporary file and commit with `renameat`.

Classified secrets (such as SSH private keys or credential files detected by `SensitiveDataClassifier`) require two stages: an active 30-day folder grant plus a one-use local approval tied to that exact file revision.

`file.permanent_delete` stays disabled in v1.x because public macOS APFS APIs lack an atomic expected-identity unlink primitive and report `st_gen == 0`. All removals go through recoverable `file.move_to_trash`.

## Anti-self-approval mechanism and limits

Before sending synthetic mouse or keyboard events, Sherman St inspects window layers and targets through `CGWindowList` and macOS Accessibility metadata. It blocks clicks, drags, and keystrokes aimed at Sherman St windows, Finder, Dock, and known macOS security or TCC prompts.

This defense works within macOS Window Server and Accessibility boundaries. For full operating-system isolation—such as running untrusted build scripts or browsing unknown sites—run tasks inside a macOS or ARM64 Linux Agent VM.

## Agent VMs, Remote SSH, and audit bundles

- **Agent VMs**: Apple Virtualization Framework guests communicate with the host over `AF_VSOCK` without exposing host network shares.
- **Remote SSH**: Commands run over SSH on macOS, Linux, or Windows hosts. Loopback port forwards (`target.forward_port`) bind strictly to `127.0.0.1`, require local approval, and expire automatically on TTL, disconnect, mode switch, or kill-switch.
- **Offline audit bundles**: Any completed run exports as a standalone folder containing an HTML timeline, redacted JSON trace, screenshots, and a SHA-256 manifest covering every exported file.

## Automated verification and scope of evidence

Sherman St compiles under Swift 6 strict concurrency with `-warnings-as-errors` and zero third-party runtime dependencies. The repository includes executable test suites:

- **34 core invariant suites** (`Tests/ShermanStCoreChecks`, `scripts/verify-core.sh`): commit-authority linearizability, replay protection, `O_NOFOLLOW` containment, profile isolation, browser domain rules, `.ssconfig` bundles, admin CLI protocol, policy proposals, deterministic translation, and Assistant command schemas.
- **180 Agent VM and PiP invariants**: target routing, fail-closed VM/SSH isolation, SSH endpoint parsing, appearance settings, and strict-default posture resets.
- **108 local MCP E2E checks and 62-tool stdio check** (`scripts/verify-mcp-stdio.sh`): JSON-RPC admission, 62-tool catalog verification, window filtering, Virtual Display coordinate normalization, and approval bindings.
- **31 GUI checks and 21 Linux guest agent checks**: anti-self-approval rules, app allowlists, terminal command classification, and the Python Linux guest agent self-test suite.

These suites verify implementation invariants and catch regressions across releases. They are not a formal mathematical proof or an independent third-party security audit.

### Implementation boundaries and lifecycle notes

- **Run lifecycle (`run.start`)**: Calling `run.start` is optional for read-only inspection work; write/execution tasks benefit from explicit `run.start` / `run.complete` briefs scoped strictly to the calling `(Connection × Target)` profile.
- **Authority & dormant helpers**: `CanonicalCommitAuthority` owns linearizable replay, approval consumption, and supervised GUI/terminal session ledgers. Direct Wave 2 descriptor-pinned file operations (`file.*`), PTY helpers (`terminal.spawn`/`stdin`/`poll`), and browser bridges enforce per-scope policy, `O_NOFOLLOW` containment, and secret classification inside `CanonicalToolDispatcher` alongside `CanonicalCommitAuthority` approval challenges. `CanonicalTerminalEffectStarter` is currently retained as a standalone reference adapter and is not invoked by production dispatch paths.

## Technical glossary

- **AF_VSOCK**: A virtual socket address family for host-to-VM communication without routing traffic over TCP/IP.
- **AXPress**: The native macOS Accessibility action that triggers a button or control directly without moving the mouse cursor.
- **CanonicalCommitAuthority**: Sherman St's single synchronized local actor that checks replays, evaluates policy, consumes one-use approvals, and commits actions.
- **CDP (Chrome DevTools Protocol)**: A local debugging protocol bound to `127.0.0.1` that Sherman St uses to drive an isolated Chromium browser profile.
- **MCP (Model Context Protocol)**: An open JSON-RPC standard that lets AI clients discover and call local tools through a shared interface.
- **O_NOFOLLOW**: A POSIX `openat` flag that causes the kernel to reject symbolic links during path traversal.
- **PTY (Pseudo-Terminal)**: An interactive terminal device used by `terminal.spawn`, `terminal.stdin`, and `terminal.poll` for stateful shell sessions.
- **ScopedConnectionTargetProfile**: The isolated permission set bound to one specific `(Connection × Target)` pair.
- **TCC (Transparency, Consent, and Control)**: macOS's system privacy framework that manages Accessibility, Screen Recording, and folder permissions.
- **Virtual Display**: A software-created off-screen macOS display where AI apps click, type, and browse without touching your main monitor or cursor.
