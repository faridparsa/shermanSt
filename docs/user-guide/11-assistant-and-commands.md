# Assistant and command reference

Sherman St includes an on-device Assistant app for switching views, running local actions, inspecting permissions, and staging `.ssconfig` settings changes. It works offline with zero cloud API calls.

## Two processing layers

- Layer 1 runs deterministic Swift parsing on every Mac (macOS 14.0 or later). It handles `.` navigation commands, `/` action commands, read-only access lookups, and common everyday phrases immediately.
- Layer 2 runs on-device Apple Foundation Models on supported Apple Intelligence Macs when a prompt falls outside Layer 1.

## Prefix rules and chaining

Commands use two separate prefixes so navigation never alters state:

- `.` opens a view, switches a settings tab, or arranges windows. These commands never mutate policy or permissions.
- `/` runs an action, changes global appearance or layout, switches execution targets, or stages a permission change for review.

You can chain multiple `/` commands in one prompt from left to right. Scope and project context carry forward to later steps:

```text
/scope ChatGPT -> Local Mac /shell on for 60m limit 10 /project use demo /run start
```

Do not mix `.` and `/` in the same prompt. Type `.` or `/` in the input box to open live autocomplete with guided slot hints.

## Navigation and window commands (`.`)

| Command | Action |
| :--- | :--- |
| `.feed`, `.terminal`, `.matrix`, `.telemetry` | Open Live Screen Feed, Structured Terminal, Execution Matrix, or Governance & Telemetry. |
| `.projects`, `.files`, `.approvals`, `.connections`, `.assistant` | Open Projects & Files, Artifacts, Approvals, AI Connections, or Assistant. |
| `.activity`, `.security`, `.docs`, `.readiness` | Open Activity Log, Security Monitor, Documentation Hub, or System Readiness. |
| `.mission`, `.spotlight`, `.mini`, `.hud` | Toggle Mission Control, Spotlight Search, Mini Assistant, or Mini HUD. |
| `.settings` | Open Settings. |
| `.settings.appearance`, `.settings.atmosphere`, `.settings.layouts` | Open Appearance, Atmosphere, or Layouts settings. |
| `.settings.connections`, `.settings.profiles`, `.settings.access` | Open Connections, Profiles, or Access Control settings. |
| `.settings.allowed-apps`, `.settings.shell`, `.settings.gui`, `.settings.screen` | Open Allowed Apps, Terminal, GUI, or Screen settings. |
| `.settings.assistant`, `.settings.shortcuts`, `.settings.backups`, `.settings.updates` | Open Assistant, Shortcuts & Mini HUD, Backup & Transfer, or Updates settings. |
| `.close`, `.close-all`, `.minimize` | Close the focused window, close all desktop windows, or minimize the focused window. |
| `.tile-left`, `.tile-right`, `.center`, `.zoom` | Tile left, tile right, center, or maximize the focused window above the dock. |

## Action commands (`/`)

| Command | Action |
| :--- | :--- |
| `/scope <connection> -> <target>` | Set the active `(AI client × target machine)` pair for subsequent commands. |
| `/shell on [for <duration>] [limit <count>]` | Stage a terminal enable change with optional session lease and command budget. |
| `/shell off` | Stage disabling terminal access (no duration or limit required). |
| `/gui on [for <duration>] [limit <count>]` | Stage a GUI control enable change with optional session lease and action budget. |
| `/gui off` | Stage disabling GUI control (no duration or limit required). |
| `/target <local\|virtual\|vm\|ssh\|windows>` | Switch the active execution target mode. |
| `/project create <name>` / `/project use <name>` | Create or switch the active project. |
| `/run start [name]` / `/run export [format]` | Start a run or export the latest run (`pdf`, `json`, `html`, or `zip`). |
| `/appearance <system\|dark\|light>` | Switch appearance mode across Obsidian Desktop, Classic Split, Settings, and menu bar panels. |
| `/atmosphere <on\|off>` | Resume or pause the background canvas animation. |
| `/layout <preset-key>` | Apply one of the 8 preset layouts (`assistant-focus`, `remote-ops`, `all-in-one`, `gui-supervision`, `coding`, `security-audit`, `run-review`, `sherman-default`). |
| `/mode <obsidian\|split>` | Switch between Obsidian Desktop and Classic Split. |
| `/opacity <35-100\|reset>` | Set focused window opacity or reset window opacities. |
| `/reset <opacity\|layout>` | Reset window opacities or restore the default desktop layout. |
| `/clear` / `/clear chat` | Clear active scope, project, and run context, or clear the conversation too. |
| `/reconnect` / `/disconnect` | Reconnect or disconnect the active Remote SSH target. |
| `/stop` | Trigger the emergency stop and pause supervised execution. |
| `/status` / `/help` | Show current Sherman St status or the inline command cheat sheet. |

Commands that widen permissions always stage a confirmation card before applying changes. Read-only commands such as `/help`, `/status`, and `/clear` run directly in the chat stream.

## Everyday language equivalents

Layer 1 also accepts plain phrases that map to the same commands:

- Navigation: `open telemetry`, `show live event log`, `open allowed apps`, `open backup settings`, `open layouts`, `check for updates`, `open docs`, `mission control`, `mini hud`, `tile left`, `center window`, `close all windows`.
- Appearance and layout: `light mode`, `dark mode`, `system appearance`, `assistant focus`, `classic split`, `obsidian desktop`, `set opacity to 80%`, `reset opacity`.
- Targets and sessions: `change mode to virtual screen`, `use local mac`, `switch to agent vm`, `reconnect ssh`, `disconnect remote`, `emergency stop`, `show status`, `clear context`.
- Projects and runs: `create a new project called demo`, `start a new run named baseline`, `export the latest run`.
- Policy checks and setup: `show ChatGPT's access on This Mac`, `allow ChatGPT terminal for 2 hours with 20 commands on Local Mac`, `set ChatGPT gui budget to 15 actions on Local Mac`.
