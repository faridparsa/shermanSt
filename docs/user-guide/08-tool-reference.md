# Tool reference
<!-- category: Advanced Reference -->

Sherman St exposes 62 active tools through the Model Context Protocol (MCP). Every tool call passes through `CanonicalCommitAuthority` and the active `(Connection × Target)` profile before it runs.

## Files and binary I/O (11 tools)

All file tools resolve paths component by component from an open directory descriptor with `openat(..., O_NOFOLLOW)`. Symlinks and path traversal attempts are blocked. In Remote SSH or Agent VM mode, `root_id="target"` points to the remote pinned folder and `root_id="project"` points to your Mac's active Sherman St project.

| Tool | What it does | Policy and approval gate |
| :--- | :--- | :--- |
| `file.list` | Lists entry names, types, and sizes inside a directory without reading file contents. | Policy check against authorized roots. |
| `file.stat` | Reads metadata (`exists`, `kind`, `size_bytes`, `modified_at`, `permissions_octal`, optional `sha256` up to 64 MiB). | Policy check against authorized roots. |
| `file.read` | Reads UTF-8 or base64 content (up to 4 MiB per call, with offset and length). | Policy check. Classified secrets require a 30-day folder grant plus one-use local approval. |
| `file.write` | Writes UTF-8 or base64 content atomically (`overwrite`, `append`, or `create_exclusive`, up to 4 MiB). | Writable root check. Sensitive paths require local approval. |
| `file.edit` | Applies exact-match or 1-indexed line-range edits to a UTF-8 file with optional `expected_sha256` verification and unified diff preview. | Writable root check. Fails closed on hash mismatch. |
| `file.mkdir` | Creates a directory inside a writable authorized root via `mkdirat`. | Writable root check. |
| `file.copy` | Copies a regular file atomically between authorized roots. | Source passes `SensitiveDataClassifier`; destination must be writable. |
| `file.rename` | Renames or moves a file or directory within the same writable root. | Writable root check plus sensitive-file check on the source. |
| `file.search` | Finds files matching a glob pattern inside an authorized root. | Skips symlinks and denied paths. |
| `file.grep` | Searches UTF-8 text or regex lines inside an authorized root. | Skips binary files, symlinks, `.env` files, and classified secrets; reports skipped sensitive count. |
| `file.move_to_trash` | Moves a file or directory to macOS Trash (or `.shermanst-trash` on remote targets). | Writable root check; recoverable deletion only. |

## Apps and windows (8 tools)

| Tool | What it does | Policy and approval gate |
| :--- | :--- | :--- |
| `app.list` | Lists running regular apps with bundle ID, PID, allowlist status, frontmost flag, and display placement. | Read-only policy check. |
| `app.open` | Opens an allowlisted app by bundle ID (macOS) or executable name (Linux/Windows). | Requires the app to be on the active scope allowlist. |
| `app.quit` | Quits an allowlisted app by bundle ID. | Escalates for local approval if unbound or when `force=true`. Blocks Sherman St, Finder, Dock, and system daemons. |
| `window.list` | Lists on-screen (and optionally minimized) windows. | Excludes Sherman St and redacts titles of sensitive apps. |
| `window.focus` | Raises and focuses an allowlisted app window by `window_id` or bundle ID. | Requires an allowlisted target app. |
| `window.move` | Moves an allowlisted window to `{x, y}` or between `local` and `virtual_display`. | Requires an allowlisted target app. |
| `window.resize` | Resizes an allowlisted window clamped inside display bounds. | Requires an allowlisted target app. |
| `window.minimize` | Minimizes or restores an allowlisted window. | Requires an allowlisted target app. |

## Screen, Accessibility, and input (17 tools)

GUI capture and input tools require an active Supervised GUI Session. Before sending synthetic input, Sherman St checks window layers and targets via `CGWindowList` and Accessibility metadata to block clicks or keystrokes on Sherman St windows and known macOS security dialogs.

| Tool | What it does | Policy and approval gate |
| :--- | :--- | :--- |
| `screen.capture` | Captures the active display or a cropped region with optional grid overlay. Returns `capture_id` and logical/image dimensions. | Redacts Sherman St and sensitive-app windows. |
| `screen.ocr` | Runs on-device Apple Vision OCR on the active display or region and returns text blocks with logical bounds. | Runs after sensitive-window redaction. |
| `screen.wait_for` | Waits for `text`, `element`, `pixel_change`, or `window_title` up to 30 seconds. | Respects pause and the emergency kill-switch. |
| `gui.inspect` | Reads the macOS Accessibility tree of an allowlisted app and returns a short-lived `snapshot_id` and element bounds. | Excludes Sherman St and sensitive apps; redacts `AXSecureTextField` values. |
| `gui.click_element` | Triggers a UI element by `{snapshot_id, element_id}` or selector via native `AXPress` (with optional click fallback). | Enforces allowlist and anti-self-approval checks. |
| `gui.type_element` | Focuses a semantic UI element, optionally clears it, and types up to 65,536 characters. | Enforces allowlist, anti-self-approval, and sensitive-app escalation. |
| `gui.click` | Clicks at `(x, y)` with `logical`, `image` (pinned to `capture_id`), or `normalized_1000` coordinates. | Enforces anti-self-approval and returns focus and pixel feedback. |
| `gui.drag` | Drags across start/end points or 2–64 waypoints with linear or Catmull-Rom interpolation. | Enforces anti-self-approval and session budgets. |
| `gui.type` | Types Unicode text (up to 65,536 characters via isolated pasteboard chunking for large text). | Enforces anti-self-approval and sensitive-app escalation. |
| `gui.hotkey` | Sends a keyboard shortcut such as `["cmd", "l"]` or `["return"]`. | Destructive shortcuts escalate for per-action approval. |
| `gui.scroll` | Scrolls at `(x, y)` via `delta_x`/`delta_y` or `direction` and `amount` (1–100). | Enforces anti-self-approval checks. |
| `gui.move` | Moves the isolated pointer to `(x, y)` with optional `dwell_ms` (0–3000) for hover menus. | Enforces anti-self-approval checks. |
| `gui.mouse_down` | Presses and holds a mouse button tracked by `IsolatedInputHoldTracker`. | Auto-releases on timeout (max 30s), pause, stop, or kill-switch. |
| `gui.mouse_up` | Releases a held mouse button at `(x, y)`. | Supervised GUI session check. |
| `gui.key_down` | Presses and holds a key or modifier tracked by `IsolatedInputHoldTracker`. | Auto-releases on timeout (max 30s), pause, stop, or kill-switch. |
| `gui.key_up` | Releases a held key or modifier. | Supervised GUI session check. |
| `gui.cursor` | Reports pointer location, active display, Virtual Display flag, and sanitized window under the cursor. | Read-only; redacts Sherman St and sensitive titles. |

## Clipboard (2 tools)

| Tool | What it does | Policy and approval gate |
| :--- | :--- | :--- |
| `clipboard.read` | Reads UTF-8 text from the isolated per-`(Connection × Target)` agent clipboard (`scope="agent"`, default) or the host clipboard (`scope="host"`). | `scope="agent"` runs directly. `scope="host"` requires explicit local approval. |
| `clipboard.write` | Writes UTF-8 text (up to 65,536 characters) to the agent clipboard or the host clipboard. | `scope="agent"` runs directly. `scope="host"` requires explicit local approval. |

## Browser automation (5 tools)

Browser tools automatically launch an isolated Sherman St browser profile (Safari Apple Events or Chromium loopback CDP) on the Virtual Display or fall back to native Accessibility. Non-HTTP(S) schemes and denied authentication, password-manager, and banking domains are blocked by default.

| Tool | What it does | Policy and approval gate |
| :--- | :--- | :--- |
| `browser.navigate` | Navigates to a URL or manages tabs in an allowlisted browser. | Blocks non-web schemes and denied domains. |
| `browser.read_dom` | Reads interactive elements (`ref_id` values `e1..eN` and bounds), visible text, or an HTML excerpt. | Blocks denied domains and redacts password and credit-card values. |
| `browser.click` | Clicks a DOM element by `ref_id`, CSS selector, or visible text. | Fails closed on denied domains. |
| `browser.fill` | Focuses and fills an input, textarea, or `contenteditable` field and optionally submits. | Redacts secret values in trace logs. |
| `browser.eval_js` | Evaluates a bounded JavaScript expression in the active non-denied tab. | Always requires explicit per-action local approval. |

## Terminal and platform scripts (7 tools)

| Tool | What it does | Policy and approval gate |
| :--- | :--- | :--- |
| `terminal.run` | Runs a classified shell command on the active target (local macOS, Agent VM, or Remote SSH) with a scrubbed environment and 1 MiB output cap. | Routine read-only commands pass policy; mutating commands require one-use local approval. Destructive deletes are blocked. |
| `terminal.cancel` | Cancels a running `terminal.run` command by `operation_id` via `SIGTERM`/`SIGKILL`. | Scoped to active operations. |
| `terminal.spawn` | Starts an interactive POSIX PTY session scoped to the active `(Connection × Target)` profile. | Enforces `TerminalCommandClassifier`, scrubbed environment, and kill-switch teardown. |
| `terminal.stdin` | Sends text or control signals (`SIGINT`, `SIGTERM`, `EOF`) to a live PTY session. | Re-checks denied command patterns on submitted text. |
| `terminal.poll` | Reads incremental output and process status from a live PTY session. | Scoped to the owning `(Connection × Target)` session. |
| `macos.applescript` | Runs a bounded AppleScript or JXA script on Local Mac or Virtual Display. | Always requires local approval; blocked against Sherman St and sensitive apps. |
| `windows.registry_read` | Reads a Windows Registry key or value on a Windows Remote SSH or VM target. | Always requires local approval; `HKLM\SAM` and `HKLM\SECURITY` are blocked. |

## Runs, sessions, and recording (5 tools)

| Tool | What it does | Policy and approval gate |
| :--- | :--- | :--- |
| `run.start` | Labels the active run inside the current Sherman St project with a title, prompt, and goal summary. | Approval-free. |
| `run.complete` | Records the final result summary and outcome status onto the active run for review and export. | Approval-free. |
| `session.wait` | Performs a bounded wait (1–30 seconds) for builds, installs, or downloads. | Read-only, approval-free. |
| `session.record_start` | Starts an MP4 screen recording saved to `recordings/rec_<ts>.mp4` inside the active run. | Shows a persistent `REC` banner in the HUD. Audio is off by default. |
| `session.record_stop` | Stops the active screen recording and finalizes the MP4 file. | Scoped to the active recording. |

## Targets, file bridge, and port forwarding (7 tools)

| Tool | What it does | Policy and approval gate |
| :--- | :--- | :--- |
| `target.list` | Lists destinations allowed for this AI connection, the active `target_id`, routing mode (`pinned` or `multi_target`), and authorized roots. | Read-only policy check. |
| `target.select` | Switches the active target destination when `multi_target` mode is enabled and `target_id` is allowlisted. | Immediately swaps permissions, projects, and active approvals to the new `(Connection × Target)` profile. |
| `bridge.push_to_target` | Transfers a file or directory from the host Mac to the active Remote SSH or Agent VM pinned root. | Mandatory one-use local approval bound to exact SHA-256 and target path. |
| `bridge.pull_from_target` | Pulls a file or directory from the active Remote SSH or Agent VM pinned root to the host Mac. | Mandatory one-use local approval and SHA-256 verification. |
| `target.forward_port` | Opens a loopback-only (`127.0.0.1`) SSH port forward to the active Remote SSH target. | Always requires local approval; auto-closes on disconnect, mode switch, kill-switch, or TTL expiry. |
| `target.list_forwards` | Lists active `127.0.0.1` port forwards for the current `(Connection × Target)` session. | Read-only policy check. |
| `target.close_forward` | Closes an active loopback port forward by `forward_id` or `local_port`. | Scoped to the active session. |

## Permanently disabled tool

`file.permanent_delete` is intentionally omitted from `tools/list` and returns JSON-RPC `-32601` if called directly. Public macOS APFS APIs do not provide an atomic expected-identity unlink primitive and report `st_gen == 0`, so Sherman St restricts deletion to recoverable `file.move_to_trash`.
