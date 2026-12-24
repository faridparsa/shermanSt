# Execution modes, appearance, and supervision controls

Sherman St has four execution tiers governed by one local `CanonicalCommitAuthority`. Switch targets from the menu bar, VM, SSH & Display Studio, the on-device Assistant (`/target`), or `target.select`.

## Execution mode comparison

| Mode | Isolation | Screen and input path | Best for |
| :--- | :--- | :--- | :--- |
| Local Mac | Shared host desktop or bound background app | `ScreenCaptureKit` and per-PID background mouse, keyboard, and clipboard | Assisting directly in apps open on your Mac without moving your cursor |
| Virtual Display | Separate `1920x1080` host monitor | `CGVirtualDisplay`, live `SCStream`, and per-PID background input | Keeping your main screen, mouse, and keyboard free while AI works |
| Agent VM | Separate OS kernel and filesystem | `Virtualization.framework` and `AF_VSOCK` guest agent | Untrusted repositories, sandboxed coding, and clean OS testing |
| Remote SSH | Remote Linux, macOS, or Windows host | Hardened OpenSSH mux, pinned remote root, and guest agent | Managing dev servers, Raspberry Pi hosts, or Windows machines |

## Workspace modes, appearance, and layouts

- Appearance modes: Choose System, Dark, or Light in Settings → Desktop & Appearance, the menu bar, or via `/appearance system|dark|light`. All desktop windows, Settings tabs, Classic Split, and menu bar panels follow the selected appearance.
- Obsidian Desktop: Multi-window desktop shell with dock-aware tiling, per-window opacity (`35%`–`100%`) that stays clickable at every level, and a quick Reset Window Opacity action.
- Classic Split: Single-focus 3-zone layout with a compact target strip, a draggable 2-column split (Live Screen Feed on the left, Terminal / Files / Runs & Approvals on the right), and a collapsed bottom telemetry drawer.
- Eight preset layouts: Open any preset from the top Layouts menu or `/layout <preset-key>`. Presets cover `assistant-focus`, `remote-ops`, `all-in-one`, `gui-supervision`, `coding`, `security-audit`, `run-review`, and `sherman-default`. Window heights stop above the bottom dock with a small gap.
- Floating windows: Settings and utility windows float above Sherman St only instead of covering other macOS apps.

## Zero-interruption background input and capture resolution

In Local Mac (when an app is bound in Live Screen Feed or launched with `app.open`) and Virtual Display modes, Sherman St sends mouse clicks, drags, scrolls, typing, and shortcuts directly to the target app process without warping your pointer or stealing focus:

- Virtual mouse: Synthetic key-window events stamp the target `CGWindowID` and post to the app PID.
- Virtual keyboard and menu shortcuts: Typed text uses an isolated `CGEventSource`. Standard shortcuts such as `Cmd+A`, `Cmd+C`, `Cmd+V`, `Cmd+X`, `Cmd+Z`, `Cmd+S`, `Cmd+W`, `Cmd+T`, `Cmd+N`, and `Cmd+R` invoke `AXPress` on the app menu bar.
- Isolated agent clipboard: Long or multiline `gui.type` payloads tag the pasteboard with transient and concealed types, paste in the background, and restore your clipboard immediately.
- Fail-closed incompatible apps: 3D apps and games that ignore per-PID background events pause and ask before switching to Shared Foreground mode.
- Configurable capture resolution: AI clients can adjust `screen.capture` output scaling per call using bounded width limits or presets (`low`, `medium`, `high`, `native`) while keeping display settings unchanged and returning logical screen coordinates for `gui.click`.

## Remote SSH updates (Windows and Wayland)

- Windows lock screen helper: When a remote Windows session displays the lock screen curtain, Sherman St offers a Dismiss Lock Screen Curtain action to reveal the sign-in box. Entering a password still requires local unlock or RDP because Windows UIPI blocks unelevated `SendInput` on the secure desktop.
- Raspberry Pi and Linux Wayland: Sherman St detects output rotation (`0°`, `90°`, `180°`, `270°`), normalizes screenshots, remaps pointer coordinates, serves fresh Live Screen Feed frames to `screen.capture` with bounded `grim` timeouts, and falls back to `wtype` for keyboard input when `ydotoold` is inactive.

## Terminal and GUI supervision parity

Settings → Terminal Supervision and Settings → GUI Supervision share the same `PROFILE SCOPE` bar so every `(Connection × Target)` pair has independent toggles, session leases, action or command budgets, denied command patterns, shell startup mode (`.zshenv`), SSH agent forwarding, screenshot redaction, and target-scoped VM file routing.

## Essential controls

- Take Over / Hand Back to AI: Pauses the active supervised GUI session so you can log in or handle a prompt yourself, then hands control back in one click.
- Emergency Kill Switch: Available in the top bar, via your configured shortcut, or through `/stop` in the Assistant to halt all active GUI and terminal sessions immediately.
- Adaptive Mini HUD: Floating island for approvals, security alerts, screen previews, terminal tails, and completion pulses.
- Spotlight Command Search: Jumps to any Sherman App, Run Replay/Inspector, artifact, execution mode, layout preset, or documentation page.
- Virtual Display dock alignment: Places the `1920x1080` virtual monitor on the opposite edge from your macOS Dock so WindowServer keeps the Dock on your primary screen.
