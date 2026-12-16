# First Launch, Gatekeeper & Permissions

> **Category:** Getting Started

How to open Sherman St cleanly on macOS on your very first run and grant the system permissions Sherman St needs to supervise AI actions safely.

---

## Bypassing macOS Gatekeeper (Unsigned / Local Builds)

If you downloaded a locally signed or ad-hoc build, macOS Gatekeeper may show *"Sherman St cannot be opened because Apple cannot check it for malicious software"* (or *"Not Opened"*).

### Option A: System Settings ("Open Anyway")
1. When the Gatekeeper dialog appears, click **Done** (or **Cancel**) — do **not** click Move to Trash.
2. Open **System Settings → Privacy & Security**.
3. Scroll down to the **Security** section where you see `"Sherman St.app" was blocked from use`.
4. Click **Open Anyway**, authenticate with Touch ID or your Mac password, and click **Open**.

### Option B: One-Line Terminal Quarantine Removal
If you prefer clearing the macOS download quarantine attribute directly in Terminal:

```bash
xattr -dr com.apple.quarantine "/Applications/Sherman St.app"
```

---

## Accessibility Permission (`AXIsProcessTrusted`)

Accessibility lets Sherman St perform window hit-testing (`CGWindowList` Anti-Self-Approval checks so an AI can never click Sherman St's own **Approve** button or macOS security prompts) and dispatch `gui.click` / `gui.type` / `gui.hotkey` / `gui.scroll`.

1. Open **System Settings → Privacy & Security → Accessibility**.
2. Toggle **Sherman St** **ON** (click `+` and select `/Applications/Sherman St.app` if it is not listed yet).

---

## Screen Recording Permission (`SCStream` / `screen.capture`)

Screen Recording lets Sherman St capture screenshots (`screen.capture`) and render the live **Virtual Display** video feed.

1. Open **System Settings → Privacy & Security → Screen Recording**.
2. Toggle **Sherman St** **ON**.
3. Click **Quit & Reopen** when macOS prompts — macOS only activates Screen Recording after an app relaunch.

---

## Folders, Drives & Mounted Volumes

By default, every AI file operation (`file.list`, `file.read`, `file.write`, `file.move_to_trash`) is contained inside descriptor-pinned (`O_NOFOLLOW`) paths and your configured **Workspace Root** (`~/ShermanStWorkspace` by default).

- Open **Access Control** from the Dock to mount or inspect **Folders & Drives** (external `/Volumes/...` drives must stay mounted while in use).
- Sensitive locations (such as SSH keys or credential files) stay protected by two-stage local approval grants (`Sensitive Grants`).
