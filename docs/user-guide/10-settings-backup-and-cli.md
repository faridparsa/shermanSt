# Settings backup, transfer, and the CLI

Export, inspect, import, and roll back Sherman St settings using `.ssconfig` bundles, or manage active sessions and configuration from the bundled `shermanst` command-line tool.

## Export modes and exclusions

Open **Settings → Backup & Transfer** to save a `.ssconfig` (plain JSON with SHA-256 verification) or `.ssconfig.enc` (PBKDF2-HMAC-SHA256 + AES-GCM passphrase-encrypted) bundle.

- **Personal Backup (`personal`)**: Keeps desktop themes, Atmosphere settings, configurable shortcut bindings, display and VM preset defaults, connection routing, and per-`(Connection × Target)` folder rules.
- **Shareable Preset (`preset`)**: Keeps themes, non-secret preferences, and policy presets while stripping local folder paths, mounted volume UUIDs, project slugs, tunnel IDs, SSH hostnames, VM identifiers, and SSH agent forwarding.

To protect your Mac and accounts, exports **never** include:

- HTTP bearer tokens, OpenAI tunnel secrets, SSH private keys, or passwords
- Device-local biometric approval settings or active one-use approval tokens
- Per-pair sensitive-data grants or VM disk images
- macOS Transparency, Consent, and Control (TCC) grants (Accessibility and Screen Recording)

## Importing and rolling back

Before applying changes from any `.ssconfig` or `.ssconfig.enc` file:

1. Select the sections to apply (`Appearance & Atmosphere`, `Shortcuts`, `Display & VM presets`, `Connections & target routing`, `Per-(Connection × Target) profiles`) and choose **Merge** or **Replace**.
2. Review the grouped diff preview (`Privilege Expansions`, `Missing Local Paths`, `Preferences & Cosmetic Changes`). Bundles that widen permissions require explicit confirmation before **Apply Selected** unlocks.
3. Each import writes a `0600` pre-import rollback snapshot to `~/Library/Application Support/ShermanSt/settings-rollback-latest.ssconfig`. Click **Restore Previous Settings** in **Backup & Transfer** to revert cleanly.
4. If Accessibility or Screen Recording permissions are missing on a new Mac after import, use **Open Readiness…** to review the System Readiness checklist.

## Installing the CLI

Sherman St embeds the native `shermanst` binary inside `Sherman St.app/Contents/Helpers/shermanst`. It communicates only with the running Sherman St app over a `0600` user-owned Unix domain socket (`~/Library/Application Support/ShermanSt/admin-cli.sock`).

To link `shermanst` onto your shell `PATH`:

- Open **Settings → Backup & Transfer → Install shermanst CLI Link…** and choose `~/.local/bin/shermanst`, `/usr/local/bin/shermanst`, or a custom directory.
- Or run the helper directly using its full path inside `Sherman St.app/Contents/Helpers/shermanst`.

## CLI commands

Pass `--json` for machine-readable output or `--socket <path>` to target a custom socket path.

| Command | Purpose | Approval gate |
| :--- | :--- | :--- |
| `shermanst status` | Show active mode, scope, sessions, listeners, and workspace status. | Direct |
| `shermanst pause` | Pause active supervised GUI and terminal sessions. | Direct |
| `shermanst stop` | Stop active supervised GUI and terminal sessions and terminate PTYs. | Direct |
| `shermanst config get <key>` | Read a non-secret configuration value. | Direct |
| `shermanst config set <key> <value>` | Update a setting (safe theme/UX keys apply directly; security keys prompt in UI). | Conditional |
| `shermanst config export [--mode personal\|preset] [--encrypt] [--passphrase-stdin] <path>` | Export a verified `.ssconfig` or passphrase-encrypted `.ssconfig.enc` bundle. | Direct |
| `shermanst config import [--merge\|--replace] [--passphrase-stdin] <path>` | Preview and import a `.ssconfig` or `.ssconfig.enc` bundle. | Conditional |
| `shermanst profile list` | List configured per-`(Connection × Target)` scopes and posture summaries. | Direct |
| `shermanst profile show <scope>` | Inspect full policy rules for `<connection>\|<target>`. | Direct |
| `shermanst profile diff <a_scope> <b_scope>` | Compare two per-pair profiles. | Direct |
| `shermanst target list` | List Local Mac, Virtual Display, Agent VMs, and SSH targets. | Direct |
| `shermanst run list` | List runs in the active project. | Direct |
| `shermanst run export-audit <run_id> [--output <path>]` | Export an offline SHA-256 Run Audit Bundle zip. | Direct |

When using `--encrypt` or importing `.ssconfig.enc`, enter passphrases via the hidden interactive terminal prompt or `--passphrase-stdin` (never pass passphrases on the command line).

## Exit codes

| Code | Meaning |
| :--- | :--- |
| `0` | Command succeeded. |
| `1` | Invalid arguments, file error, tampered checksum/wrong passphrase, or Sherman St is not running. |
| `2` | Denied by policy or blocked by anti-self-escalation. |
| `3` | Local confirmation in the Sherman St app window is required or was declined. |

## Anti-self-escalation rules

To prevent an AI assistant from modifying its own guardrails via a supervised shell:

- Terminal child environments launched by `terminal.run` and `terminal.spawn` omit `SHERMANST_ADMIN_SOCKET` and control-plane credentials.
- On every socket connection, Sherman St verifies same-UID peer ownership (`getpeereid` and `LOCAL_PEERCRED`) and inspects kernel `LOCAL_PEERPID` ancestry (`proc_pidinfo`).
- Any process descending from an active `terminal.run` or `terminal.spawn` child (or whose ancestry cannot be verified) is denied (`exit code 2`) for all state-changing CLI commands (`pause`, `stop`, `config set`, `config export`, `config import`).
- Privilege-expanding `config set` and `config import` commands always display a confirmation sheet inside Sherman St's own UI, which synthetic GUI input cannot click.
