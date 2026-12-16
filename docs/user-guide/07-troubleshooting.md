# Troubleshooting

> **Category:** Troubleshooting

Quick answers for common setup, permission, connectivity, Virtual Display, and Agent VM issues.

---

## macOS Gatekeeper Blocks App Launch
- Click **Done** (not Trash), go to **System Settings → Privacy & Security → Security**, and click **Open Anyway**.
- Or clear quarantine in Terminal:

```bash
xattr -dr com.apple.quarantine "/Applications/Sherman St.app"
```

---

## Screen Recording Shows Active Capture Missing
- macOS requires a full **Quit (`⌘Q`) & Reopen** after you toggle **Screen Recording** ON for Sherman St in System Settings.
- Use **Help → Quick Setup Guide** (or **System Readiness Checklist**) to verify live `GRANTED` status.

---

## AI Client Does Not See Sherman St Tools
- **Claude Desktop / Cursor / Windsurf / VS Code**: Desktop apps cache MCP server configurations on launch. After clicking **Connect** in **Connection**, fully **quit and reopen** the AI client.
- **Stale Binary Path**: If you moved `Sherman St.app` (for example from Downloads to `/Applications`), open **Connection** and click **Connect** again to update the stored helper path automatically (look for the amber `Update Path` badge).
- **Inspect or Restore Backup**: Every auto-connect saves a `.shermanst.bak` sibling file before writing.

---

## Local Streamable HTTP MCP Returns `401` or `403`
- **`401 Unauthorized`**: Verify you copied the latest `Authorization: Bearer <token>` header from **Settings → Connection → Local Streamable HTTP MCP**. Tokens rotate on every restart unless **Persist Bearer token in macOS Keychain** is enabled.
- **`403 Forbidden`**: Sherman St blocks non-loopback `Host` or `Origin` headers to prevent DNS-rebinding attacks. Always connect via `http://127.0.0.1:<port>/mcp`.

---

## Linux VM Guest Agent GUI Actions Fail (`scrot` / `xdotool`)
- Ensure your Linux VM is booted into an **X11** desktop session (XFCE + LightDM recommended; Wayland blocks `xdotool` and `scrot`) and install the dependencies:

```bash
sudo apt-get update && sudo apt-get install -y python3 xfce4 lightdm scrot xdotool xclip imagemagick
```

- Make sure `shermanst-guest-agent.py` is running via systemd (`systemctl status shermanst-guest-agent`) after running `/mnt/shermanst-shared/install-guest-agent.sh`.

---

## External Hard Drive VM Storage Shows "Unmounted"
- Plug in your external `/Volumes/...` drive and wait for Finder to mount it, or open **Settings → GUI & Agent VM** to select a new VM storage location.
- When **Start VM** fails due to a missing drive, Sherman St safely aborts startup rather than recreating an empty disk on the wrong volume.
