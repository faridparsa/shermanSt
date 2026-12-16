# Linux & macOS Agent VMs

> **Category:** Virtual Machines

Run isolated **macOS (Apple Silicon)** or **ARM64 Linux** virtual machines natively using Apple's `Virtualization.framework` — stored on your internal SSD or any external `/Volumes/...` drive.

---

## macOS Agent VMs

1. Open **VM & Display Studio** from the Dock and click **`+ New VM`**.
2. Select **macOS (Apple Silicon)**, customize vCPU/RAM/disk (default 40 GB; floor 25 GB), and choose a storage location (internal or external `/Volumes/...` drive with >= 45 GB free recommended).
3. Sherman St downloads Apple's signed IPSW restore image directly to your VM folder with live percentage, speed, and ETA telemetry, installs macOS unattended, and boots into the live `VZVirtualMachineView`.
4. Double-click **`ShermanStGuestAgent.command`** from the mounted `shermanst-shared` share inside the guest VM to grant guest Accessibility/Screen Recording and register the `AF_VSOCK:5050` host bridge.

---

## ARM64 Linux VMs (Debian, Ubuntu, Fedora, Alpine & Custom ISO)

Sherman St supports zero-wizard `cloud-init` images (**Debian 12/13**, **Ubuntu 22.04/24.04 LTS**, **Fedora Cloud**, **Alpine ARM64**) as well as any **Custom ARM64 `.iso` / `.raw`** image (e.g., Kali, Arch ARM, NixOS).

### Recommended Workflow
1. **Install & configure your Linux distro first**: Create your user account, desktop environment (XFCE + LightDM recommended for GUI automation), and optional X11 tools (`python3`, `scrot`, `xdotool`, `xclip`, `imagemagick`).
2. **Install Sherman St Guest Agent** inside the VM by staging or mounting `shermanst-shared`:

```bash
sudo mkdir -p /mnt/shermanst-shared && sudo mount -t virtiofs shermanst-shared /mnt/shermanst-shared && sudo /mnt/shermanst-shared/install-guest-agent.sh
```

> See the companion **Linux Agent VM Setup Guide (`LINUX_VM_SETUP.md`)** in the sidebar for distro-specific `apt`/`dnf`/`apk` package commands and troubleshooting.

---

## APFS Snapshots & Per-Project VM Pinning

- **Clean State Snapshots**: Before risky experiments, take a copy-on-write APFS `clonefile` snapshot in **VM & Display Studio** and restore in seconds.
- **Per-Project VM Pinning**: Pin a specific VM to a **Sherman St Project** so switching projects automatically selects that project's sandbox.
