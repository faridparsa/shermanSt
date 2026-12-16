# Linux Agent VM Setup Guide

Sherman St supports native Apple Silicon ARM64 Linux sandboxes (`Virtualization.framework` + `VZEFIBootLoader`) alongside macOS VMs, governed by the same host `CanonicalCommitAuthority`.

> [!TIP]
> **Recommended Best Practice:** Install and finish configuring your preferred Linux distribution first (user account, networking, desktop environment, and optional X11 GUI packages), then install the Sherman St Linux Guest Agent (`shermanst-guest-agent.py` + `install-guest-agent.sh`).

---

## Step 1: Create Your Linux VM

In **VM & Display Studio** → **`+ New VM`**, choose either:
- **Official Catalog Image (Zero-Wizard `cloud-init`)**:
  - **Debian ARM64** (`12 Bookworm` or `13 Trixie`)
  - **Ubuntu ARM64** (`24.04 LTS Noble` or `22.04 LTS Jammy`)
  - **Fedora Cloud ARM64** (`45` or `44`)
  - **Alpine Linux ARM64** (`3.21.10 UEFI Cloud-Init` or `Tiny`)
- **Custom Linux ISO / Raw Disk**:
  - Select any local ARM64 `.iso` installer (e.g., Kali, Arch ARM, NixOS, Debian Live, Ubuntu Server/Desktop) or a prebuilt `.raw` / `.img` disk image.

Choose **Minimal CLI** (lightweight terminal-first sandbox) or **Desktop GUI** (graphical desktop + browser + GUI tools), review vCPU/RAM/disk allocation, and create the VM.

---

## Step 2: Finish Distro Setup & Optional X11 GUI Tools

1. Start the VM and complete the OS installer or first-boot setup (create your Linux user account and `sudo` access).
2. *(Optional — only needed for `screen.capture` and `gui.*` click/type/hotkey automation)*:
   Ensure you run an X11 desktop session (e.g., XFCE + LightDM) with `python3`, `scrot`, `xdotool`, `xclip`, and `imagemagick`:
   - **Debian / Ubuntu**:
     ```bash
     sudo apt-get update && sudo apt-get install -y python3 xfce4 lightdm scrot xdotool xclip imagemagick
     ```
   - **Fedora**:
     ```bash
     sudo dnf install -y python3 @xfce-desktop-environment lightdm scrot xdotool xclip ImageMagick
     ```
   - **Alpine Linux**:
     ```bash
     sudo apk add --no-cache python3 xfce4 lightdm-gtk-greeter xorg-server scrot xdotool xclip imagemagick
     ```

---

## Step 3: Stage, Mount, and Install the Sherman St Linux Guest Agent

Sherman St provides three quick actions directly on the **Linux Guest Agent Setup** card (in the **Create VM** sheet, **VM & Display Studio**, and **Workspace**):

- **Open Agent Files** — stages `shermanst-guest-agent.py` and `install-guest-agent.sh` into the VM's VirtioFS `Shared/` folder and opens it in macOS Finder.
- **Save Agent Files…** — saves both files to a folder on your Mac (e.g., `~/Downloads`) if you prefer transferring them manually (`scp`, HTTP, or shared folder).
- **Copy Install Command** — copies the one-line VirtioFS mount + installer command to your macOS clipboard.

### Option A: Mount `shermanst-shared` via VirtioFS (Recommended)

Inside your running Linux VM terminal, run:

```bash
sudo mkdir -p /mnt/shermanst-shared && sudo mount -t virtiofs shermanst-shared /mnt/shermanst-shared && sudo /mnt/shermanst-shared/install-guest-agent.sh
```

What `install-guest-agent.sh` does:
1. Copies `shermanst-guest-agent.py` to `/usr/local/bin/shermanst-guest-agent.py` (`0755`).
2. Installs and enables the background service (`systemd` on Debian/Ubuntu/Fedora or `OpenRC` on Alpine).
3. Connects outbound over Virtio `AF_VSOCK` (`CID 2`, port `5050`) directly to Sherman St on the host Mac (zero exposed host TCP ports).

### Option B: Manual Transfer from Saved Agent Files

If your Linux kernel does not yet have `virtiofs` loaded or you saved the files via **Save Agent Files…**:
1. Copy `shermanst-guest-agent.py` and `install-guest-agent.sh` into a directory inside your Linux VM.
2. Run:
   ```bash
   chmod +x install-guest-agent.sh && sudo ./install-guest-agent.sh
   ```

---

## Step 4: Verify Connection in Sherman St

Once installed, the **Active VM** pill in the Sherman St Menu Bar and **VM & Display Studio** inspector will show:
- **VSOCK AGENT**: `CONNECTED` (`AF_VSOCK :5050`)
- **GUI INPUT**: `READY` (on Desktop GUI X11 sessions with `xdotool`) or `CLI ONLY` (on Minimal CLI VMs, where `terminal.run` and project file tools operate immediately)

For Custom `.iso` installs, stop the VM after OS installation completes and click **Eject ISO** in **VM & Display Studio** before normal restarts.
