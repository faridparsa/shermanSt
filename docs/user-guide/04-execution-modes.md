# Execution Modes & Supervision Controls

> **Category:** Supervision

Sherman St offers three isolated execution tiers governed by the same single host `CanonicalCommitAuthority`. Switch modes anytime from the **Menu Bar** or **VM & Display Studio**.

---

## Execution Mode Comparison

| Mode | Isolation | Screen & Input Path | Best For |
|---|---|---|---|
| **Local Mac** | Shared host desktop | `ScreenCaptureKit` + `CGEvent` on main desktop | Assisting directly in apps already open on your Mac |
| **Virtual Display** | Separate `1920x1080` host monitor | `CGVirtualDisplay` + live `SCStream` + sub-6 ms cursor snap-back | Keeping your physical mouse free while the AI browses or tests apps |
| **Agent VM** | Separate OS kernel & filesystem | `Virtualization.framework` + `AF_VSOCK` guest agent (`scrot`/`xdotool` on Linux or native macOS Guest Agent) | Untrusted repos, sandboxed coding, or clean browser/OS testing |

---

## Essential Keyboard Shortcuts & HUD

- **Take Over / Hand Back to AI (`⌘⇧H`)**: Immediately pauses the active supervised GUI session so you can log in, solve a CAPTCHA, or click a dialog yourself, then hands control back to the AI with one click.
- **Emergency Kill Switch (`⌃⌥K` or `⌥Space`, configurable in Settings)**: Immediately halts all active supervised GUI and terminal sessions everywhere on macOS.
- **Adaptive Mini HUD (`⌃⌥M`)**: Context-aware floating island (approvals, security alerts, live screen preview, live terminal tail, completion pulse) that auto-hides cleanly when idle.
- **Spotlight Command Search (`⌘K`)**: Jump to any Sherman App, Run Replay/Inspector, Artifact, Execution Mode, Layout Preset, or Documentation topic.
- **Documentation Hub (`⌘?`)**: Opens this searchable user guide directly inside Sherman OS.

---

## Virtual Display Dock Alignment Note

Sherman St automatically detects your macOS Dock edge (`left`, `right`, or `bottom`) and places the `1920x1080` Virtual Display on the **opposite edge** of your primary display (`mainBounds`). This keeps macOS WindowServer from pulling your physical Dock onto the virtual screen and clamps synthetic clicks away from the 2 px Dock trigger edge unless explicitly targeted.
