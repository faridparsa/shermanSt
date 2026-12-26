import CryptoKit
import Foundation

/// Cross-platform Python 3 Linux Guest Agent (`shermanst-guest-agent.py`)
/// and manual installer script for both local Virtio `AF_VSOCK` VMs and
/// remote SSH hosts (`--stdio --root <pinned-root>` + optional `--attach`).
///
/// Speaks `AgentVMVsockFrameCodec` v1 (`{...}`) and v2 (`frameKind + streamID + payload`)
/// using pure Python 3 stdlib with zero third-party packages.
enum LinuxGuestAgentScript {
    static let fileName = "shermanst-guest-agent.py"
    static let installerFileName = "install-guest-agent.sh"

    /// Exact lowercase hex SHA-256 digest of `scriptSource` UTF-8 bytes, used for
    /// integrity-pinned bootstrap verification (`I_10`).
    static let agentSHA256: String = {
        let digest = SHA256.hash(data: Data(scriptSource.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }()

    static func writeFiles(to sharedDirectoryURL: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(
            at: sharedDirectoryURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o755]
        )
        let scriptURL = sharedDirectoryURL.appendingPathComponent(fileName)
        try scriptSource.write(to: scriptURL, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

        let installerURL = sharedDirectoryURL.appendingPathComponent(installerFileName)
        try installerShellScript.write(to: installerURL, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: installerURL.path)
    }

    static let scriptSource: String = #"""
#!/usr/bin/env python3
"""
Sherman St Cross-Platform Guest Agent v2 (pure Python 3 stdlib).

Supports:
  - Hardened SSH stdio transport: --stdio --root <pinned-root> [--attach --session-id <id>]
  - Virtio AF_VSOCK VM transport: --cid 2 --port 5050 [--root <pinned-root>]
  - In-process self-test: --self-test
"""

import argparse
import base64
import ctypes
import errno
try:
    import fcntl
except ImportError:
    fcntl = None
import fnmatch
import glob
import hashlib
import json
import os
import platform
import re
import select
import shlex
import shutil
import signal
import socket
import stat
import struct
import subprocess
import sys
import tarfile
import tempfile
import threading
import time

DEFAULT_CID = 2
DEFAULT_PORT = 5050
HEADER_BYTES = 4
V2_SUBHEADER_BYTES = 5
MAX_PAYLOAD_BYTES = 8 * 1_048_576
MAX_FILE_CHUNK_BYTES = 262_144
MAX_V2_BODY_BYTES = V2_SUBHEADER_BYTES + MAX_PAYLOAD_BYTES
MAX_CAPTURE_BYTES = 128 * 1024
MAX_BRIDGE_BYTES = 64 * 1024 * 1024
MAX_IMAGE_RAW_BYTES = 700_000
MAX_CLIPBOARD_BYTES = 65_536
DEFAULT_PATH = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/snap/bin"

KIND_RPC_REQUEST = 0x01
KIND_RPC_RESPONSE = 0x02
KIND_RPC_EVENT = 0x03
KIND_RPC_CANCEL = 0x04
KIND_FILE_CHUNK = 0x10
KIND_FILE_ACK = 0x11
KIND_VIDEO_FRAME = 0x20

VALID_FRAME_KINDS = {
    KIND_RPC_REQUEST,
    KIND_RPC_RESPONSE,
    KIND_RPC_EVENT,
    KIND_RPC_CANCEL,
    KIND_FILE_CHUNK,
    KIND_FILE_ACK,
    KIND_VIDEO_FRAME,
}


def compute_self_sha256() -> str:
    env_override = os.environ.get("SHERMANST_AGENT_SHA256", "").strip().lower()
    if len(env_override) == 64:
        return env_override
    try:
        script_path = os.path.realpath(__file__)
        if os.path.isfile(script_path):
            h = hashlib.sha256()
            with open(script_path, "rb") as fh:
                while True:
                    chunk = fh.read(65536)
                    if not chunk:
                        break
                    h.update(chunk)
            return h.hexdigest()
    except OSError:
        pass
    return "ephemeral"


AGENT_SHA256 = compute_self_sha256()


def ensure_standard_path(env: dict) -> dict:
    existing = env.get("PATH") or ""
    parts = [p for p in existing.split(":") if p]
    for p in DEFAULT_PATH.split(":"):
        if p not in parts:
            parts.append(p)
    env["PATH"] = ":".join(parts)
    return env


def read_os_pretty_name() -> str:
    try:
        with open("/etc/os-release", "r", encoding="utf-8") as fh:
            for line in fh:
                if line.startswith("PRETTY_NAME="):
                    val = line.split("=", 1)[1].strip().strip('"').strip("'")
                    if val:
                        return val
    except OSError:
        pass
    return f"{platform.system()} {platform.machine()} ({platform.release()})"


def read_primary_mac_address() -> str:
    net_dir = "/sys/class/net"
    try:
        ifaces = sorted(os.listdir(net_dir))
    except OSError:
        return ""
    fallback = ""
    for name in ifaces:
        if name == "lo" or name.startswith(("docker", "br-", "veth", "virbr", "tailscale", "wg", "tun", "tap")):
            continue
        addr_path = os.path.join(net_dir, name, "address")
        state_path = os.path.join(net_dir, name, "operstate")
        try:
            with open(addr_path, "r", encoding="utf-8") as fh:
                mac = fh.read().strip().upper()
        except OSError:
            continue
        if not mac or mac == "00:00:00:00:00:00" or len(mac) != 17:
            continue
        state = ""
        try:
            with open(state_path, "r", encoding="utf-8") as fh:
                state = fh.read().strip().lower()
        except OSError:
            pass
        if state == "up":
            return mac
        if not fallback:
            fallback = mac
    return fallback


X11_AUTH_ERROR_MARKERS = (
    "authorization required",
    "no protocol specified",
    "invalid mit-magic-cookie",
    "can't open display",
    "unable to open display",
    "could not open display",
    "access denied",
)


def is_x11_auth_error(text: str) -> bool:
    low = (text or "").lower()
    return any(marker in low for marker in X11_AUTH_ERROR_MARKERS)


def probe_display_geometry_detailed(env: dict) -> tuple:
    search_path = env.get("PATH") or DEFAULT_PATH
    last_err = None
    xrandr = shutil.which("xrandr", path=search_path)
    if xrandr:
        try:
            proc = subprocess.run(
                [xrandr, "--current"],
                env=env,
                capture_output=True,
                text=True,
                timeout=1.5,
            )
            if proc.returncode == 0:
                for line in proc.stdout.splitlines():
                    if " connected" in line:
                        for token in line.split():
                            if "x" in token and "+" in token:
                                dims = token.split("+", 1)[0]
                                parts = dims.split("x")
                                if len(parts) == 2 and parts[0].isdigit() and parts[1].isdigit():
                                    return int(parts[0]), int(parts[1]), None
            else:
                err_line = (proc.stderr or proc.stdout or "").strip()
                if err_line:
                    last_err = err_line
                if is_x11_auth_error(err_line):
                    return None, None, err_line
        except Exception:
            pass
    xdpyinfo = shutil.which("xdpyinfo", path=search_path)
    if xdpyinfo:
        try:
            proc = subprocess.run(
                [xdpyinfo],
                env=env,
                capture_output=True,
                text=True,
                timeout=1.5,
            )
            if proc.returncode == 0:
                for line in proc.stdout.splitlines():
                    if "dimensions:" in line:
                        dims = line.split("dimensions:", 1)[1].strip().split()[0]
                        parts = dims.split("x")
                        if len(parts) == 2 and parts[0].isdigit() and parts[1].isdigit():
                            return int(parts[0]), int(parts[1]), None
            else:
                err_line = (proc.stderr or proc.stdout or "").strip()
                if err_line:
                    last_err = err_line
                if is_x11_auth_error(err_line):
                    return None, None, err_line
        except Exception:
            pass
    xdotool = shutil.which("xdotool", path=search_path)
    if xdotool:
        try:
            proc = subprocess.run(
                [xdotool, "getdisplaygeometry"],
                env=env,
                capture_output=True,
                text=True,
                timeout=1.5,
            )
            if proc.returncode == 0:
                parts = proc.stdout.strip().split()
                if len(parts) >= 2 and parts[0].isdigit() and parts[1].isdigit():
                    return int(parts[0]), int(parts[1]), None
            else:
                err_line = (proc.stderr or proc.stdout or "").strip()
                if err_line:
                    last_err = err_line
                if is_x11_auth_error(err_line):
                    return None, None, err_line
        except Exception:
            pass
    return None, None, last_err


def probe_display_geometry(env: dict):
    w, h, _ = probe_display_geometry_detailed(env)
    if w is not None and h is not None:
        return w, h
    return None


def discover_proc_gui_sessions() -> list:
    priority_sessions = []
    secondary_sessions = []
    if not os.path.isdir("/proc"):
        return priority_sessions
    my_uid = os.getuid() if hasattr(os, "getuid") else None
    gui_comms = {
        "xfce4-session", "xfwm4", "xfdesktop", "xfce4-panel",
        "xrdp-chansrv", "xorg", "xvnc", "xtigervnc", "xtightvnc",
        "gnome-session", "plasmashell", "mate-session", "lxsession",
        "openbox", "i3", "sway",
    }
    try:
        for entry in os.listdir("/proc"):
            if not entry.isdigit():
                continue
            proc_dir = f"/proc/{entry}"
            try:
                st = os.stat(proc_dir)
                if my_uid is not None and st.st_uid != my_uid:
                    continue
                with open(f"{proc_dir}/comm", "r", encoding="utf-8", errors="ignore") as fh:
                    comm = fh.read().strip().lower()
                is_gui_comm = comm in gui_comms
                with open(f"{proc_dir}/environ", "rb") as fh:
                    raw = fh.read()
            except OSError:
                continue
            disp = None
            xauth = None
            for item in raw.split(b"\x00"):
                if item.startswith(b"DISPLAY="):
                    disp = item[8:].decode("utf-8", errors="ignore").strip()
                elif item.startswith(b"XAUTHORITY="):
                    xauth = item[11:].decode("utf-8", errors="ignore").strip()
            if not disp:
                continue
            pair = (disp, xauth if xauth else None)
            if is_gui_comm:
                if pair not in priority_sessions:
                    priority_sessions.append(pair)
            elif xauth:
                if pair not in secondary_sessions:
                    secondary_sessions.append(pair)
    except OSError:
        pass
    out = list(priority_sessions)
    for pair in secondary_sessions:
        if pair not in out:
            out.append(pair)
    return out


def gui_environment_and_geometry_detailed() -> tuple:
    base_env = ensure_standard_path(os.environ.copy())
    proc_sessions = discover_proc_gui_sessions()
    last_auth_err = None
    tried_pairs = set()

    managed_virtual_disp = None
    managed_virtual_xauth = None
    try:
        vstate_path = os.path.join(os.path.expanduser("~"), ".cache", "shermanst", "virtual-display.json")
        if os.path.isfile(vstate_path):
            with open(vstate_path, "r", encoding="utf-8") as fh:
                vst = json.load(fh)
            if isinstance(vst, dict):
                if vst.get("display"):
                    managed_virtual_disp = str(vst["display"])
                if vst.get("xauthority"):
                    managed_virtual_xauth = str(vst["xauthority"])
    except Exception:
        managed_virtual_disp = None
        managed_virtual_xauth = None

    def _is_virtual_disp(d: str) -> bool:
        if not managed_virtual_disp or not d:
            return False
        return d.split(".", 1)[0] == managed_virtual_disp.split(".", 1)[0]

    def _is_virtual_xauth(p: str) -> bool:
        if not p:
            return False
        if managed_virtual_xauth and os.path.abspath(p) == os.path.abspath(managed_virtual_xauth):
            return True
        bname = os.path.basename(p)
        return bname in ("shermanst-virtual.Xauthority", "virtual.Xauthority") or bname.startswith("shermanst-virtual-")

    for disp, xauth in proc_sessions:
        if _is_virtual_disp(disp):
            continue
        usable_xauth = xauth if (xauth and not _is_virtual_xauth(xauth) and os.path.isfile(xauth) and os.access(xauth, os.R_OK)) else None
        key = (disp, usable_xauth)
        if key in tried_pairs:
            continue
        tried_pairs.add(key)
        trial_env = base_env.copy()
        trial_env["DISPLAY"] = disp
        if usable_xauth:
            trial_env["XAUTHORITY"] = usable_xauth
        else:
            trial_env.pop("XAUTHORITY", None)
        w, h, err = probe_display_geometry_detailed(trial_env)
        if w is not None and h is not None:
            return trial_env, w, h, True, True, None
        if err:
            last_auth_err = err

    displays = []
    if base_env.get("DISPLAY") and not _is_virtual_disp(base_env["DISPLAY"]):
        displays.append(base_env["DISPLAY"])
    for disp, _ in proc_sessions:
        if not _is_virtual_disp(disp) and disp not in displays:
            displays.append(disp)
    my_uid = os.getuid() if hasattr(os, "getuid") else None
    sock_candidates = []
    for sock_path in glob.glob("/tmp/.X11-unix/X*"):
        suffix = os.path.basename(sock_path)[1:]
        if not suffix.isdigit():
            continue
        candidate_display = f":{suffix}"
        if _is_virtual_disp(candidate_display):
            continue
        owner_rank = 1
        try:
            if my_uid is not None and os.stat(sock_path).st_uid == my_uid:
                owner_rank = 0
        except OSError:
            pass
        sock_candidates.append((owner_rank, int(suffix), candidate_display))
    sock_candidates.sort(key=lambda item: (item[0], item[1]))
    for _, _, candidate_display in sock_candidates:
        if candidate_display not in displays:
            displays.append(candidate_display)
    if ":0" not in displays and not _is_virtual_disp(":0"):
        displays.append(":0")

    raw_xauths = []
    if base_env.get("XAUTHORITY") and not _is_virtual_xauth(base_env["XAUTHORITY"]):
        raw_xauths.append(base_env["XAUTHORITY"])
    for disp, xauth in proc_sessions:
        if xauth and not _is_virtual_disp(disp) and not _is_virtual_xauth(xauth):
            raw_xauths.append(xauth)
    uid = os.getuid() if hasattr(os, "getuid") else 1000
    raw_xauths.extend([
        os.path.join(os.path.expanduser("~"), ".Xauthority"),
        f"/run/user/{uid}/.Xauthority",
        "/home/sherman/.Xauthority",
        "/run/lightdm/root/:0",
        "/var/run/lightdm/root/:0",
    ])
    raw_xauths.extend(sorted(glob.glob(f"/run/user/{uid}/*xauth*")))
    raw_xauths.extend(sorted(glob.glob(f"/run/user/{uid}/gdm/Xauthority")))
    raw_xauths.extend(sorted(glob.glob("/tmp/xauth*")))
    raw_xauths.extend(sorted(glob.glob("/tmp/.xauth*")))
    raw_xauths.extend(sorted(glob.glob(f"/run/user/{uid}/.*auth*")))
    raw_xauths.extend(sorted(glob.glob("/var/lib/lightdm/*/.Xauthority")))
    raw_xauths.extend(sorted(glob.glob("/tmp/.Xauth*")))
    raw_xauths.extend(sorted(glob.glob("/tmp/serverauth.*")))
    raw_xauths.extend(sorted(glob.glob("/home/*/.Xauthority")))
    raw_xauths.extend(sorted(glob.glob("/run/lightdm/*/*")))
    raw_xauths.extend(sorted(glob.glob("/var/run/lightdm/*/*")))
    raw_xauths.extend(sorted(glob.glob("/var/run/sddm/*")))
    raw_xauths.extend(sorted(glob.glob("/run/user/*/gdm/Xauthority")))

    xauths = []
    for candidate in raw_xauths:
        if candidate in xauths or _is_virtual_xauth(candidate):
            continue
        try:
            if os.path.isfile(candidate) and os.access(candidate, os.R_OK):
                xauths.append(candidate)
        except OSError:
            continue
    xauths.append(None)

    for disp in displays:
        display_num = disp.lstrip(":").split(".", 1)[0]
        if display_num.isdigit() and not os.path.exists(f"/tmp/.X11-unix/X{display_num}"):
            continue
        for xauth in xauths:
            key = (disp, xauth)
            if key in tried_pairs:
                continue
            tried_pairs.add(key)
            trial_env = base_env.copy()
            trial_env["DISPLAY"] = disp
            if xauth is not None:
                trial_env["XAUTHORITY"] = xauth
            else:
                trial_env.pop("XAUTHORITY", None)
            w, h, err = probe_display_geometry_detailed(trial_env)
            if w is not None and h is not None:
                return trial_env, w, h, True, True, None
            if err:
                last_auth_err = err

    fallback_env = base_env.copy()
    fallback_env["DISPLAY"] = displays[0] if displays else ":0"
    first_xauth = next((x for x in xauths if x is not None), None)
    if first_xauth is not None:
        fallback_env["XAUTHORITY"] = first_xauth
    for disp in displays:
        display_num = disp.lstrip(":").split(".", 1)[0]
        if display_num.isdigit() and os.path.exists(f"/tmp/.X11-unix/X{display_num}"):
            fallback_env["DISPLAY"] = disp
            return fallback_env, 1920, 1080, True, False, last_auth_err
    return fallback_env, 0, 0, False, False, None


def gui_environment_and_geometry() -> tuple:
    env, w, h, has_x11, _, _ = gui_environment_and_geometry_detailed()
    return env, w, h, has_x11


def gui_environment() -> dict:
    return gui_environment_and_geometry()[0]


def has_uinput_access() -> bool:
    return os.path.exists("/dev/uinput") and os.access("/dev/uinput", os.W_OK)


def has_kmsgrab_access(env=None) -> bool:
    search_path = (env or ensure_standard_path(os.environ.copy())).get("PATH") or DEFAULT_PATH
    ffmpeg_bin = shutil.which("ffmpeg", path=search_path)
    if ffmpeg_bin is None:
        return False
    cards = glob.glob("/dev/dri/card*")
    if not cards or not any(os.access(c, os.R_OK) for c in cards):
        return False
    if hasattr(os, "geteuid") and os.geteuid() == 0:
        return True
    getcap = shutil.which("getcap", path=search_path)
    if getcap:
        try:
            p = subprocess.run([getcap, os.path.realpath(ffmpeg_bin)], capture_output=True, text=True, timeout=2)
            if p.returncode == 0 and "cap_sys_admin" in (p.stdout or "").lower():
                return True
        except Exception:
            pass
    return False


def is_ydotoold_running(env=None) -> bool:
    search_env = env or ensure_standard_path(os.environ.copy())
    sock_candidates = [
        search_env.get("YDOTOOL_SOCKET") or "",
        "/tmp/.ydotool_socket",
        "/run/ydotoold/socket",
    ]
    uid = os.getuid() if hasattr(os, "getuid") else None
    if uid is not None:
        sock_candidates.append(f"/run/user/{uid}/.ydotool_socket")
    for candidate in sock_candidates:
        if candidate and os.path.exists(candidate):
            return True
    pgrep_bin = shutil.which("pgrep", path=search_env.get("PATH") or DEFAULT_PATH)
    if pgrep_bin:
        try:
            p = subprocess.run([pgrep_bin, "-x", "ydotoold"], env=search_env, capture_output=True, timeout=1.5)
            if p.returncode == 0:
                return True
        except Exception:
            pass
    return False


def has_gui_input_tools(env=None, backend: str = "x11") -> bool:
    search_path = (env or ensure_standard_path(os.environ.copy())).get("PATH") or DEFAULT_PATH
    if backend == "wayland_wlroots":
        ydotool_ready = (shutil.which("ydotool", path=search_path) is not None and is_ydotoold_running(env)) or has_uinput_access()
        return ydotool_ready or (shutil.which("wtype", path=search_path) is not None)
    if backend == "wayland_portal":
        if WAYLAND_PORTAL_SESSION.is_active:
            return True
        return has_uinput_access()
    if FAST_X11_INPUT.is_library_available():
        return True
    return shutil.which("xdotool", path=search_path) is not None


def has_screen_capture_tools(env=None, backend: str = "x11") -> bool:
    search_path = (env or ensure_standard_path(os.environ.copy())).get("PATH") or DEFAULT_PATH
    if backend == "wayland_wlroots":
        return shutil.which("grim", path=search_path) is not None
    if backend == "wayland_portal":
        if WAYLAND_PORTAL_SESSION.is_active and shutil.which("gst-launch-1.0", path=search_path) is not None:
            return True
        return has_kmsgrab_access(env)
    return any(shutil.which(cmd, path=search_path) is not None for cmd in ("ffmpeg", "scrot", "import", "xfce4-screenshooter"))


def has_clipboard_tools(env=None, backend: str = "x11") -> bool:
    search_path = (env or ensure_standard_path(os.environ.copy())).get("PATH") or DEFAULT_PATH
    if backend in ("wayland_wlroots", "wayland_portal"):
        return shutil.which("wl-paste", path=search_path) is not None and shutil.which("wl-copy", path=search_path) is not None
    return shutil.which("xclip", path=search_path) is not None or shutil.which("xsel", path=search_path) is not None


LOCK_SCREEN_MARKERS = (
    "light-locker",
    "xfce4-screensaver",
    "gnome-screensaver",
    "xscreensaver",
    "kscreenlocker",
    "i3lock",
    "swaylock",
    "mate-screensaver",
    "cinnamon-screensaver",
)


def parse_x11_health_outputs(xset_out: str, xwininfo_out: str, loginctl_session_props: str = "", auth_error: str = "") -> tuple:
    if auth_error and is_x11_auth_error(auth_error):
        return (
            "locked_or_blanked",
            f"X11 authentication rejected ({auth_error.strip()[:160]}). Switch to Virtual Desktop for an isolated session, or unlock/grant local X11 access.",
        )
    low_xset = (xset_out or "").lower()
    if "monitor is off" in low_xset or "monitor is suspended" in low_xset or "monitor is standby" in low_xset:
        return "locked_or_blanked", "X11 display is blanked (DPMS Monitor is Off/Standby)."
    props = {}
    for line in (loginctl_session_props or "").splitlines():
        if "=" in line:
            k, v = line.split("=", 1)
            props[k.strip()] = v.strip().lower()
    if props.get("LockedHint") == "yes":
        return "locked_or_blanked", "Systemd seat session is locked (LockedHint=yes)."
    if props.get("Active") == "no" and props.get("State") in ("online", "closing", ""):
        return "locked_or_blanked", "Systemd seat session is inactive (VT switched to greeter/lock screen)."
    session_confirmed_unlocked = (props.get("LockedHint") == "no" and props.get("Active") == "yes")
    for raw_line in (xwininfo_out or "").splitlines():
        low_line = raw_line.lower()
        for marker in LOCK_SCREEN_MARKERS:
            if marker not in low_line:
                continue
            if marker == "light-locker" and session_confirmed_unlocked:
                continue
            geom = re.search(r"(\d+)x(\d+)\+", low_line)
            if geom and (int(geom.group(1)) < 300 or int(geom.group(2)) < 200):
                continue
            return "locked_or_blanked", f"Screen locker ({marker}) is active on X11 display."
    return "active", None


def find_seat0_session_id(env: dict):
    search_path = env.get("PATH") or DEFAULT_PATH
    loginctl = shutil.which("loginctl", path=search_path)
    if not loginctl:
        return None
    my_user = env.get("USER") or ""
    if not my_user:
        try:
            import pwd
            my_user = pwd.getpwuid(os.getuid()).pw_name
        except Exception:
            my_user = ""
    try:
        proc = subprocess.run([loginctl, "list-sessions", "--no-legend"], env=env, capture_output=True, text=True, timeout=3)
        if proc.returncode != 0:
            return None
        for line in proc.stdout.splitlines():
            cols = line.split()
            if len(cols) >= 4 and cols[2] == my_user and cols[3] == "seat0":
                return cols[0]
    except Exception:
        pass
    return None


def inspect_x11_display_health(env: dict) -> tuple:
    search_path = env.get("PATH") or DEFAULT_PATH
    xset_out = ""
    xwininfo_out = ""
    loginctl_props = ""
    auth_err = ""
    xset = shutil.which("xset", path=search_path)
    if xset:
        try:
            p = subprocess.run([xset, "q"], env=env, capture_output=True, text=True, timeout=1.5)
            if p.returncode == 0:
                xset_out = p.stdout
            elif is_x11_auth_error(p.stderr or p.stdout):
                auth_err = (p.stderr or p.stdout).strip()
        except Exception:
            pass
    if auth_err:
        return parse_x11_health_outputs(xset_out, xwininfo_out, loginctl_props, auth_err)
    xwininfo = shutil.which("xwininfo", path=search_path)
    if xwininfo:
        try:
            p = subprocess.run([xwininfo, "-root", "-tree"], env=env, capture_output=True, text=True, timeout=1.5)
            if p.returncode == 0:
                xwininfo_out = p.stdout
            elif is_x11_auth_error(p.stderr or p.stdout):
                auth_err = (p.stderr or p.stdout).strip()
        except Exception:
            pass
    if auth_err:
        return parse_x11_health_outputs(xset_out, xwininfo_out, loginctl_props, auth_err)
    loginctl = shutil.which("loginctl", path=search_path)
    sid = find_seat0_session_id(env)
    if loginctl and sid:
        try:
            p = subprocess.run(
                [loginctl, "show-session", sid, "-p", "LockedHint", "-p", "Active", "-p", "State"],
                env=env,
                capture_output=True,
                text=True,
                timeout=1.5,
            )
            if p.returncode == 0:
                loginctl_props = p.stdout
        except Exception:
            pass
    return parse_x11_health_outputs(xset_out, xwininfo_out, loginctl_props, auth_err)


def classify_wayland_compositor(desktop_env: str, proc_comms: set) -> str:
    wlroots_names = {"sway", "hyprland", "river", "wayfire", "labwc", "cage", "niri", "weston"}
    portal_names = {"gnome-shell", "kwin_wayland", "cosmic-comp", "mutter", "cinnamon"}
    low_comms = {c.lower() for c in (proc_comms or set())}
    if low_comms & wlroots_names:
        return "wayland_wlroots"
    if low_comms & portal_names:
        return "wayland_portal"
    low_de = (desktop_env or "").lower()
    if any(k in low_de for k in ("sway", "hyprland", "wlroots", "river", "wayfire", "labwc")):
        return "wayland_wlroots"
    return "wayland_portal"


def parse_wayland_transform(raw_transform) -> tuple:
    """Normalizes Wayland compositor transform values into `(rotation_degrees, flipped)`."""
    if isinstance(raw_transform, (int, float)):
        deg = int(raw_transform) % 360
        if deg in (0, 90, 180, 270):
            return deg, False
        return 0, False
    s = str(raw_transform or "").strip().lower()
    if not s or s == "normal" or s == "0":
        return 0, False
    flipped = "flipped" in s
    for deg_str, deg_val in (("270", 270), ("180", 180), ("90", 90)):
        if deg_str in s:
            return deg_val, flipped
    return 0, flipped


def parse_image_dimensions(raw_bytes: bytes):
    """Pure-Python PNG/JPEG header dimension extractor without external dependencies."""
    if not raw_bytes or len(raw_bytes) < 24:
        return None
    if raw_bytes.startswith(b"\x89PNG\r\n\x1a\n") and raw_bytes[12:16] == b"IHDR":
        w, h = struct.unpack(">II", raw_bytes[16:24])
        return (w, h) if w > 0 and h > 0 else None
    if raw_bytes.startswith(b"\xff\xd8"):
        pos = 2
        n = len(raw_bytes)
        while pos + 4 <= n:
            if raw_bytes[pos] != 0xFF:
                pos += 1
                continue
            while pos < n and raw_bytes[pos] == 0xFF:
                pos += 1
            if pos >= n:
                break
            marker = raw_bytes[pos]
            pos += 1
            if marker in (0xD8, 0xD9, 0x00) or (0xD0 <= marker <= 0xD7):
                continue
            if pos + 2 > n:
                break
            seg_len = struct.unpack(">H", raw_bytes[pos:pos + 2])[0]
            if seg_len < 2 or pos + seg_len > n:
                break
            if marker in (0xC0, 0xC1, 0xC2, 0xC3, 0xC5, 0xC6, 0xC7, 0xC9, 0xCA, 0xCB, 0xCD, 0xCE, 0xCF):
                if pos + 7 <= n:
                    h, w = struct.unpack(">HH", raw_bytes[pos + 3:pos + 7])
                    return (w, h) if w > 0 and h > 0 else None
                break
            pos += seg_len
    return None


def remap_pointer_for_rotation(x: int, y: int, logical_w: int, logical_h: int, rotation_degrees: int, flipped: bool = False) -> tuple:
    """Maps coordinates from normalized upright screenshot logical space back to physical compositor output space."""
    rot = int(rotation_degrees or 0) % 360
    lw = max(1, int(logical_w or 1))
    lh = max(1, int(logical_h or 1))
    ix = max(0, min(lw - 1, int(x)))
    iy = max(0, min(lh - 1, int(y)))
    if flipped:
        ix = max(0, lw - 1 - ix)
    if rot == 90:
        return iy, max(0, lw - 1 - ix)
    if rot == 180:
        return max(0, lw - 1 - ix), max(0, lh - 1 - iy)
    if rot == 270:
        return max(0, lh - 1 - iy), ix
    return ix, iy


def normalize_wayland_image_if_needed(raw_path: str, out_path: str, env: dict, convert_bin, ctx: dict) -> tuple:
    """Normalizes captured raw Wayland output if compositor/tool omitted output rotation.
    Returns `(image_path, logical_w, logical_h)`."""
    logical_w = max(1, int(ctx.get("width") or 1920))
    logical_h = max(1, int(ctx.get("height") or 1080))
    rot = int(ctx.get("rotation_degrees") or 0) % 360
    if not os.path.exists(raw_path):
        return raw_path, logical_w, logical_h
    with open(raw_path, "rb") as fh:
        header = fh.read(65536)
    dims = parse_image_dimensions(header)
    if dims and rot in (90, 270):
        cap_w, cap_h = dims
        if (cap_w > cap_h) != (logical_w > logical_h):
            if convert_bin:
                deg = "90" if rot == 90 else "270"
                r = subprocess.run([convert_bin, raw_path, "-rotate", deg, out_path], env=env, capture_output=True, timeout=5)
                if r.returncode == 0 and os.path.exists(out_path):
                    return out_path, logical_w, logical_h
            # If convert is missing, keep accurate image aspect dimensions as logical dims
            return raw_path, cap_w, cap_h
    if dims:
        cap_w, cap_h = dims
        if rot == 0 and cap_w > 0 and cap_h > 0:
            logical_w, logical_h = cap_w, cap_h
    return raw_path, logical_w, logical_h


def probe_wlroots_output_geometry(env: dict) -> dict:
    """Probes wlroots output size, transform/rotation, and output selector via wlr-randr or swaymsg."""
    search_path = env.get("PATH") or DEFAULT_PATH
    wlr_randr = shutil.which("wlr-randr", path=search_path)
    if wlr_randr:
        try:
            p = subprocess.run([wlr_randr, "--json"], env=env, capture_output=True, text=True, timeout=2)
            if p.returncode == 0:
                outs = json.loads(p.stdout or "[]")
                for o in outs:
                    if not isinstance(o, dict) or not o.get("enabled", True):
                        continue
                    out_name = o.get("name")
                    rot, flipped = parse_wayland_transform(o.get("transform"))
                    pw, ph = 0, 0
                    for m in (o.get("modes") or []):
                        if isinstance(m, dict) and m.get("current"):
                            pw = int(m.get("width") or 0)
                            ph = int(m.get("height") or 0)
                            break
                    if pw > 0 and ph > 0:
                        lw, lh = (ph, pw) if rot in (90, 270) else (pw, ph)
                        return {
                            "width": lw,
                            "height": lh,
                            "physical_width": pw,
                            "physical_height": ph,
                            "rotation_degrees": rot,
                            "flipped": flipped,
                            "output_name": out_name,
                        }
        except Exception:
            pass
        try:
            p = subprocess.run([wlr_randr], env=env, capture_output=True, text=True, timeout=2)
            if p.returncode == 0 and p.stdout:
                cur_name = None
                cur_enabled = True
                cur_pw, cur_ph = 0, 0
                cur_rot, cur_flipped = 0, False
                for line in p.stdout.splitlines():
                    if line and not line[0].isspace():
                        if cur_name and cur_enabled and cur_pw > 0 and cur_ph > 0:
                            lw, lh = (cur_ph, cur_pw) if cur_rot in (90, 270) else (cur_pw, cur_ph)
                            return {
                                "width": lw,
                                "height": lh,
                                "physical_width": cur_pw,
                                "physical_height": cur_ph,
                                "rotation_degrees": cur_rot,
                                "flipped": cur_flipped,
                                "output_name": cur_name,
                            }
                        cur_name = line.split()[0]
                        cur_enabled = True
                        cur_pw, cur_ph = 0, 0
                        cur_rot, cur_flipped = 0, False
                    else:
                        stripped = line.strip()
                        if stripped.startswith("Enabled:"):
                            cur_enabled = "yes" in stripped.lower()
                        elif stripped.startswith("Transform:"):
                            cur_rot, cur_flipped = parse_wayland_transform(stripped.split(":", 1)[1])
                        elif "(current)" in stripped:
                            m = re.search(r"(\d+)x(\d+)\s+px", stripped)
                            if m:
                                cur_pw, cur_ph = int(m.group(1)), int(m.group(2))
                if cur_name and cur_enabled and cur_pw > 0 and cur_ph > 0:
                    lw, lh = (cur_ph, cur_pw) if cur_rot in (90, 270) else (cur_pw, cur_ph)
                    return {
                        "width": lw,
                        "height": lh,
                        "physical_width": cur_pw,
                        "physical_height": cur_ph,
                        "rotation_degrees": cur_rot,
                        "flipped": cur_flipped,
                        "output_name": cur_name,
                    }
        except Exception:
            pass

    swaymsg = shutil.which("swaymsg", path=search_path)
    if swaymsg:
        try:
            p = subprocess.run([swaymsg, "-t", "get_outputs"], env=env, capture_output=True, text=True, timeout=2)
            if p.returncode == 0:
                outs = json.loads(p.stdout)
                for o in outs:
                    if not isinstance(o, dict) or not o.get("active"):
                        continue
                    out_name = o.get("name")
                    rot, flipped = parse_wayland_transform(o.get("transform"))
                    mode = o.get("current_mode") if isinstance(o.get("current_mode"), dict) else {}
                    pw = int(mode.get("width") or 1920)
                    ph = int(mode.get("height") or 1080)
                    rect = o.get("rect") if isinstance(o.get("rect"), dict) else None
                    if rect and int(rect.get("width") or 0) > 0 and int(rect.get("height") or 0) > 0:
                        lw = int(rect["width"])
                        lh = int(rect["height"])
                    else:
                        lw, lh = (ph, pw) if rot in (90, 270) else (pw, ph)
                    return {
                        "width": lw,
                        "height": lh,
                        "physical_width": pw,
                        "physical_height": ph,
                        "rotation_degrees": rot,
                        "flipped": flipped,
                        "output_name": out_name,
                    }
        except Exception:
            pass

    return {"width": 1920, "height": 1080, "physical_width": 1920, "physical_height": 1080, "rotation_degrees": 0, "flipped": False, "output_name": None}


def probe_wayland_wlroots_readiness(env: dict, out_name=None) -> tuple:
    """Fast preflight check for Wayland socket and enabled wlroots output before invoking grim."""
    uid = os.getuid() if hasattr(os, "getuid") else 1000
    runtime_dir = env.get("XDG_RUNTIME_DIR") or f"/run/user/{uid}"
    wayland_disp = (env.get("WAYLAND_DISPLAY") or "").strip()
    if not wayland_disp:
        return False, "WAYLAND_SOCKET_UNAVAILABLE: WAYLAND_DISPLAY is not set."
    sock_path = os.path.join(runtime_dir, wayland_disp)
    if not os.path.exists(sock_path):
        return False, f"WAYLAND_SOCKET_UNAVAILABLE: Wayland compositor socket '{sock_path}' is not ready."

    search_path = env.get("PATH") or DEFAULT_PATH
    wlr_randr = shutil.which("wlr-randr", path=search_path)
    if wlr_randr:
        try:
            p = subprocess.run([wlr_randr, "--json"], env=env, capture_output=True, text=True, timeout=1.5)
            if p.returncode == 0:
                outs = json.loads(p.stdout or "[]")
                if isinstance(outs, list):
                    enabled = [o.get("name") for o in outs if isinstance(o, dict) and o.get("enabled", True)]
                    if not enabled:
                        return False, "WAYLAND_OUTPUT_UNAVAILABLE: No enabled Wayland display output is ready."
        except Exception:
            pass
    return True, None


def classify_wayland_grim_error(err_text: str) -> str:
    """Maps grim failure text into distinct error codes (output vs socket vs general capture error)."""
    detail = (err_text or "").strip()
    low = detail.lower()
    if any(k in low for k in ("unknown output", "invalid output", "no output", "failed to create output", "no enabled")):
        return f"WAYLAND_OUTPUT_UNAVAILABLE: {detail or 'Wayland output is unavailable.'}"
    if any(k in low for k in ("failed to connect", "wayland_display", "xdg_runtime_dir", "no wayland compositor")):
        return f"WAYLAND_SOCKET_UNAVAILABLE: {detail or 'Wayland compositor socket is unavailable.'}"
    return f"GRIM_CAPTURE_FAILED: {detail or 'grim screen capture failed.'}"


def discover_wayland_session(base_env: dict, include_wlroots_meta: bool = False):
    uid = os.getuid() if hasattr(os, "getuid") else 1000
    runtime_dir = base_env.get("XDG_RUNTIME_DIR") or f"/run/user/{uid}"
    wayland_disp = base_env.get("WAYLAND_DISPLAY") or ""
    desktop_env = base_env.get("XDG_CURRENT_DESKTOP") or ""
    proc_comms = set()
    if os.path.isdir("/proc"):
        for entry in os.listdir("/proc"):
            if not entry.isdigit():
                continue
            proc_dir = f"/proc/{entry}"
            try:
                st = os.stat(proc_dir)
                if st.st_uid != uid:
                    continue
                with open(f"{proc_dir}/comm", "r", encoding="utf-8", errors="ignore") as fh:
                    comm = fh.read().strip().lower()
                proc_comms.add(comm)
                if not wayland_disp and comm in ("sway", "hyprland", "gnome-shell", "kwin_wayland", "river", "wayfire", "labwc", "weston", "cosmic-comp"):
                    with open(f"{proc_dir}/environ", "rb") as fh:
                        raw = fh.read()
                    for item in raw.split(b"\x00"):
                        if item.startswith(b"WAYLAND_DISPLAY="):
                            wayland_disp = item[16:].decode("utf-8", errors="ignore").strip()
                        elif item.startswith(b"XDG_RUNTIME_DIR="):
                            runtime_dir = item[16:].decode("utf-8", errors="ignore").strip()
                        elif item.startswith(b"XDG_CURRENT_DESKTOP="):
                            desktop_env = item[20:].decode("utf-8", errors="ignore").strip()
            except OSError:
                continue
    if not wayland_disp and os.path.isdir(runtime_dir):
        socks = sorted(glob.glob(os.path.join(runtime_dir, "wayland-*")))
        socks = [s for s in socks if not s.endswith(".lock")]
        if socks:
            wayland_disp = os.path.basename(socks[0])
    if not wayland_disp:
        return None
    sock_full = os.path.join(runtime_dir, wayland_disp)
    if not os.path.exists(sock_full):
        return None
    env = base_env.copy()
    env["XDG_RUNTIME_DIR"] = runtime_dir
    env["WAYLAND_DISPLAY"] = wayland_disp
    backend = classify_wayland_compositor(desktop_env, proc_comms)
    wl_meta = {"width": 1920, "height": 1080, "physical_width": 1920, "physical_height": 1080, "rotation_degrees": 0, "flipped": False, "output_name": None}
    if backend == "wayland_wlroots":
        wl_meta = probe_wlroots_output_geometry(env)
    w = int(wl_meta["width"] or 1920)
    h = int(wl_meta["height"] or 1080)
    if include_wlroots_meta:
        return env, w, h, backend, wl_meta
    return env, w, h, backend


class VirtualDisplayManager:
    CURRENT_VERSION = 5

    def __init__(self):
        self.cache_dir = os.path.join(os.path.expanduser("~"), ".cache", "shermanst")
        self.state_path = os.path.join(self.cache_dir, "virtual-display.json")
        self.legacy_xauth_path = os.path.join(self.cache_dir, "virtual.Xauthority")
        uid = os.getuid() if hasattr(os, "getuid") else 1000
        runtime_dir = os.environ.get("XDG_RUNTIME_DIR") or f"/run/user/{uid}"
        if os.path.isdir(runtime_dir) and os.access(runtime_dir, os.W_OK):
            self.xauth_path = os.path.join(runtime_dir, "shermanst-virtual.Xauthority")
        else:
            self._ensure_cache_dir()
            self.xauth_path = os.path.join(self.cache_dir, f"virtual-{uid}.Xauthority")

    def _ensure_cache_dir(self):
        os.makedirs(self.cache_dir, mode=0o700, exist_ok=True)
        try:
            os.chmod(self.cache_dir, 0o700)
        except OSError:
            pass

    def is_available(self, env=None) -> bool:
        search_path = (env or ensure_standard_path(os.environ.copy())).get("PATH") or DEFAULT_PATH
        return shutil.which("Xvfb", path=search_path) is not None

    def _pid_alive(self, pid) -> bool:
        if not isinstance(pid, int) or pid <= 1:
            return False
        try:
            os.kill(pid, 0)
            return True
        except OSError:
            return False

    def load_live_state(self):
        try:
            with open(self.state_path, "r", encoding="utf-8") as fh:
                st = json.load(fh)
        except (OSError, ValueError):
            return None
        disp = st.get("display")
        x_pid = st.get("x_pid")
        if not disp or not self._pid_alive(x_pid):
            return None
        num = str(disp).lstrip(":").split(".", 1)[0]
        if not num.isdigit() or not os.path.exists(f"/tmp/.X11-unix/X{num}"):
            return None
        xauth = st.get("xauthority")
        dbus_addr = st.get("dbus_address")
        env = self._isolated_virtual_env(
            ensure_standard_path(os.environ.copy()),
            disp,
            xauth if (xauth and os.path.isfile(xauth)) else None,
            dbus_addr if isinstance(dbus_addr, str) and dbus_addr else None,
        )
        w = int(st.get("width") or 1440)
        h = int(st.get("height") or 900)
        dims = probe_display_geometry(env)
        if dims is not None:
            w, h = dims[0], dims[1]
        return {
            "env": env,
            "display": disp,
            "width": w,
            "height": h,
            "backend": st.get("backend") or "virtual_x11",
            "x_pid": x_pid,
            "wm_pid": st.get("wm_pid"),
            "version": int(st.get("version") or 1),
        }

    def _isolated_virtual_env(self, base_env: dict, disp: str, xauth, dbus_address=None) -> dict:
        v_env = ensure_standard_path(base_env.copy())
        for k in (
            "WAYLAND_DISPLAY",
            "WAYLAND_SOCKET",
            "DBUS_SESSION_BUS_ADDRESS",
            "XDG_SESSION_TYPE",
            "GNOME_DESKTOP_SESSION_ID",
        ):
            v_env.pop(k, None)
        uid = os.getuid() if hasattr(os, "getuid") else 1000
        runtime_dir = v_env.get("XDG_RUNTIME_DIR") or f"/run/user/{uid}"
        if os.path.isdir(runtime_dir):
            v_env["XDG_RUNTIME_DIR"] = runtime_dir
        v_env["DISPLAY"] = disp
        v_env["XDG_SESSION_TYPE"] = "x11"
        v_env["GDK_BACKEND"] = "x11"
        v_env["QT_QPA_PLATFORM"] = "xcb"
        v_env["MOZ_ENABLE_WAYLAND"] = "0"
        v_env["ELECTRON_OZONE_PLATFORM_HINT"] = "x11"
        v_env["OZONE_PLATFORM"] = "x11"
        v_env["CLUTTER_BACKEND"] = "x11"
        v_env["SDL_VIDEODRIVER"] = "x11"
        v_env["NO_AT_BRIDGE"] = "1"
        if dbus_address:
            v_env["DBUS_SESSION_BUS_ADDRESS"] = dbus_address
        if xauth:
            v_env["XAUTHORITY"] = xauth
        else:
            v_env.pop("XAUTHORITY", None)
        return v_env

    def _grant_local_xhost(self, v_env: dict, search_path: str):
        xhost_bin = shutil.which("xhost", path=search_path)
        if not xhost_bin:
            return
        user = v_env.get("USER") or ""
        if not user:
            try:
                import pwd
                user = pwd.getpwuid(os.getuid()).pw_name
            except Exception:
                user = ""
        granted = False
        if user:
            try:
                proc = subprocess.run(
                    [xhost_bin, f"+SI:localuser:{user}"],
                    env=v_env,
                    capture_output=True,
                    timeout=2,
                )
                granted = (proc.returncode == 0)
            except Exception:
                granted = False
        if not granted:
            try:
                subprocess.run([xhost_bin, "+local:"], env=v_env, capture_output=True, timeout=2)
            except Exception:
                pass

    def _write_openbox_config(self, search_path: str):
        self._ensure_cache_dir()
        menu_path = os.path.join(self.cache_dir, "openbox-menu.xml")
        rc_path = os.path.join(self.cache_dir, "openbox-rc.xml")

        def first_cmd(candidates):
            for parts in candidates:
                exe = shutil.which(parts[0], path=search_path)
                if exe:
                    return " ".join(shlex.quote(p) for p in ([exe] + parts[1:]))
            return None

        term_cmd = first_cmd([
            ["xfce4-terminal", "--disable-server"],
            ["xterm", "-fa", "Monospace", "-fs", "11", "-bg", "#0F172A", "-fg", "#E2E8F0"],
            ["lxterminal"],
            ["mate-terminal", "--disable-factory"],
            ["gnome-terminal"],
            ["kgx"],
            ["ptyxis", "--standalone"],
            ["x-terminal-emulator"],
        ])
        browser_cmd = first_cmd([
            ["firefox"],
            ["chromium"],
            ["chromium-browser"],
            ["google-chrome"],
            ["brave-browser"],
            ["epiphany"],
        ])
        files_cmd = first_cmd([
            ["nautilus"],
            ["thunar"],
            ["pcmanfm"],
            ["dolphin"],
            ["nemo"],
            ["caja"],
        ])
        editor_cmd = first_cmd([
            ["gnome-text-editor"],
            ["gedit"],
            ["mousepad"],
            ["kate"],
            ["code"],
            ["xed"],
        ])

        def xml_escape(s: str) -> str:
            return s.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;").replace('"', "&quot;")

        items_xml = []
        for label, cmd in (
            ("Terminal", term_cmd),
            ("Web Browser", browser_cmd),
            ("File Manager", files_cmd),
            ("Text Editor", editor_cmd),
        ):
            if cmd:
                items_xml.append(
                    f'    <item label="{xml_escape(label)}">'
                    f'<action name="Execute"><command>{xml_escape(cmd)}</command></action>'
                    f'</item>'
                )
        items_xml.append('    <separator />')
        items_xml.append('    <item label="Reconfigure Openbox"><action name="Reconfigure" /></item>')

        menu_xml = (
            '<?xml version="1.0" encoding="UTF-8"?>\n'
            '<openbox_menu xmlns="http://openbox.org/3.4/menu">\n'
            '  <menu id="root-menu" label="Sherman St Virtual Desktop">\n'
            + "\n".join(items_xml) + "\n"
            '  </menu>\n'
            '</openbox_menu>\n'
        )
        try:
            with open(menu_path, "w", encoding="utf-8") as fh:
                fh.write(menu_xml)
        except OSError:
            return None

        system_rc = "/etc/xdg/openbox/rc.xml"
        try:
            if os.path.isfile(system_rc):
                with open(system_rc, "r", encoding="utf-8", errors="replace") as fh:
                    rc_content = fh.read()
                file_tag = f"  <file>{xml_escape(menu_path)}</file>\n"
                if "<menu>" in rc_content:
                    rc_content = rc_content.replace("<menu>", f"<menu>\n{file_tag}", 1)
                with open(rc_path, "w", encoding="utf-8") as fh:
                    fh.write(rc_content)
                return rc_path
        except OSError:
            pass
        return None

    def _start_isolated_dbus(self, base_env: dict, search_path: str):
        dbus_bin = shutil.which("dbus-daemon", path=search_path)
        if not dbus_bin:
            return None, None
        try:
            r_addr, w_addr = os.pipe()
            r_pid, w_pid = os.pipe()
            try:
                proc = subprocess.Popen(
                    [dbus_bin, "--session", "--fork", f"--print-address={w_addr}", f"--print-pid={w_pid}"],
                    env=base_env,
                    stdin=subprocess.DEVNULL,
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                    pass_fds=(w_addr, w_pid),
                    start_new_session=True,
                )
                os.close(w_addr)
                os.close(w_pid)
                w_addr = w_pid = -1
                proc.wait(timeout=4)
                addr_text = os.read(r_addr, 4096).decode("utf-8", errors="replace").strip()
                pid_text = os.read(r_pid, 128).decode("utf-8", errors="replace").strip()
            finally:
                for fd in (r_addr, w_addr, r_pid, w_pid):
                    if fd >= 0:
                        try:
                            os.close(fd)
                        except OSError:
                            pass
            if addr_text and pid_text.isdigit():
                return addr_text, int(pid_text)
        except Exception:
            pass
        return None, None

    def _has_visible_x11_window(self, v_env: dict, search_path: str) -> bool:
        xdotool = shutil.which("xdotool", path=search_path)
        if xdotool:
            try:
                chk = subprocess.run([xdotool, "search", "--onlyvisible", "--name", "."], env=v_env, capture_output=True, text=True, timeout=2)
                if chk.returncode == 0 and chk.stdout.strip():
                    return True
            except Exception:
                pass
        return False

    def ensure_virtual(self, width: int = 1440, height: int = 900) -> tuple:
        width = max(800, min(3840, int(width or 1440)))
        height = max(600, min(2160, int(height or 900)))
        live = self.load_live_state()
        if live is not None:
            if int(live.get("version") or 1) >= self.CURRENT_VERSION:
                return live, None
            self.stop_virtual()
        base_env = ensure_standard_path(os.environ.copy())
        search_path = base_env.get("PATH") or DEFAULT_PATH
        xvfb_bin = shutil.which("Xvfb", path=search_path)
        if not xvfb_bin:
            return None, "VIRTUAL_DESKTOP_TOOLS_MISSING: Xvfb is not installed on the remote host."

        self._ensure_cache_dir()
        chosen_num = None
        for n in range(99, 79, -1):
            if not os.path.exists(f"/tmp/.X11-unix/X{n}") and not os.path.exists(f"/tmp/.X{n}-lock"):
                chosen_num = n
                break
        if chosen_num is None:
            return None, "VIRTUAL_DESKTOP_FAILED: No free X11 display number (:80-:99) available."

        disp = f":{chosen_num}"
        xauth_bin = shutil.which("xauth", path=search_path)
        xhost_bin = shutil.which("xhost", path=search_path)
        xvfb_cmd = [xvfb_bin, disp, "-screen", "0", f"{width}x{height}x24", "-nolisten", "tcp"]
        used_xauth = None
        if xauth_bin and xhost_bin:
            try:
                if os.path.exists(self.xauth_path):
                    os.unlink(self.xauth_path)
                fd = os.open(self.xauth_path, os.O_CREAT | os.O_WRONLY | os.O_TRUNC, 0o600)
                os.close(fd)
                cookie = os.urandom(16).hex()
                subprocess.run([xauth_bin, "-f", self.xauth_path, "add", disp, ".", cookie], env=base_env, capture_output=True, timeout=5)
                os.chmod(self.xauth_path, 0o600)
                xvfb_cmd.extend(["-auth", self.xauth_path])
                used_xauth = self.xauth_path
            except Exception:
                used_xauth = None

        try:
            x_proc = subprocess.Popen(
                xvfb_cmd,
                env=base_env,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                start_new_session=True,
            )
        except OSError as exc:
            return None, f"VIRTUAL_DESKTOP_FAILED: Could not start Xvfb: {exc}"

        sock_path = f"/tmp/.X11-unix/X{chosen_num}"
        ready = False
        for _ in range(30):
            if x_proc.poll() is not None:
                return None, f"VIRTUAL_DESKTOP_FAILED: Xvfb exited immediately (code {x_proc.returncode})."
            if os.path.exists(sock_path):
                ready = True
                break
            time.sleep(0.1)
        if not ready:
            try:
                x_proc.terminate()
            except Exception:
                pass
            return None, "VIRTUAL_DESKTOP_FAILED: Timed out waiting for Xvfb display socket."

        dbus_address, dbus_pid = self._start_isolated_dbus(base_env, search_path)
        v_env = self._isolated_virtual_env(base_env, disp, used_xauth, dbus_address)

        xdpyinfo = shutil.which("xdpyinfo", path=search_path)
        if xdpyinfo:
            for _ in range(15):
                try:
                    chk = subprocess.run([xdpyinfo], env=v_env, capture_output=True, timeout=1)
                    if chk.returncode == 0:
                        break
                except Exception:
                    pass
                time.sleep(0.1)
        else:
            time.sleep(0.25)

        self._grant_local_xhost(v_env, search_path)

        wm_pid = None
        for wm_name in ("openbox", "fluxbox", "xfwm4", "metacity", "icewm"):
            wm_bin = shutil.which(wm_name, path=search_path)
            if wm_bin:
                wm_cmd = [wm_bin]
                if wm_name == "openbox":
                    rc_path = self._write_openbox_config(search_path)
                    if rc_path:
                        wm_cmd = [wm_bin, "--config-file", rc_path]
                try:
                    wm_proc = subprocess.Popen(
                        wm_cmd,
                        env=v_env,
                        stdin=subprocess.DEVNULL,
                        stdout=subprocess.DEVNULL,
                        stderr=subprocess.DEVNULL,
                        start_new_session=True,
                    )
                    wm_pid = wm_proc.pid
                    break
                except OSError:
                    continue

        xsetroot = shutil.which("xsetroot", path=search_path)
        if xsetroot:
            try:
                subprocess.run([xsetroot, "-solid", "#1E293B"], env=v_env, capture_output=True, timeout=2)
            except Exception:
                pass
        else:
            hsetroot = shutil.which("hsetroot", path=search_path)
            if hsetroot:
                try:
                    subprocess.run([hsetroot, "-solid", "#1E293B"], env=v_env, capture_output=True, timeout=2)
                except Exception:
                    pass

        xset = shutil.which("xset", path=search_path)
        if xset:
            try:
                subprocess.run([xset, "s", "off", "-dpms", "s", "noblank"], env=v_env, capture_output=True, timeout=2)
            except Exception:
                pass

        extra_pids = []
        if dbus_pid:
            extra_pids.append(dbus_pid)

        for panel_name in ("tint2", "lxpanel", "fbpanel"):
            panel_bin = shutil.which(panel_name, path=search_path)
            if panel_bin:
                try:
                    p_proc = subprocess.Popen(
                        [panel_bin],
                        env=v_env,
                        stdin=subprocess.DEVNULL,
                        stdout=subprocess.DEVNULL,
                        stderr=subprocess.DEVNULL,
                        start_new_session=True,
                    )
                    extra_pids.append(p_proc.pid)
                    break
                except OSError:
                    continue

        term_candidates = [
            ("xfce4-terminal", ["--disable-server"]),
            ("xterm", ["-fa", "Monospace", "-fs", "11", "-bg", "#0F172A", "-fg", "#E2E8F0"]),
            ("lxterminal", []),
            ("konsole", []),
            ("kitty", []),
            ("alacritty", []),
            ("mate-terminal", ["--disable-factory"]),
            ("gnome-terminal", []),
            ("kgx", []),
            ("ptyxis", ["--standalone"]),
            ("x-terminal-emulator", []),
        ]
        launched_visible = False
        for term_name, term_args in term_candidates:
            term_bin = shutil.which(term_name, path=search_path)
            if term_bin:
                try:
                    t_proc = subprocess.Popen(
                        [term_bin] + term_args,
                        env=v_env,
                        stdin=subprocess.DEVNULL,
                        stdout=subprocess.DEVNULL,
                        stderr=subprocess.DEVNULL,
                        start_new_session=True,
                    )
                    time.sleep(0.35)
                    rc = t_proc.poll()
                    if rc is None:
                        extra_pids.append(t_proc.pid)
                        launched_visible = True
                        break
                    if rc == 0 and self._has_visible_x11_window(v_env, search_path):
                        launched_visible = True
                        break
                except OSError:
                    continue

        if not launched_visible:
            py_bin = sys.executable or shutil.which("python3", path=search_path)
            if py_bin:
                launcher_code = (
                    "import os, shutil, subprocess, tkinter as tk\n"
                    "root = tk.Tk()\n"
                    "root.title('Sherman St Virtual Desktop')\n"
                    "root.configure(bg='#0F172A')\n"
                    "root.geometry('520x210+60+60')\n"
                    "tk.Label(root, text='Sherman St · Isolated Virtual Linux Desktop', bg='#0F172A', fg='#38BDF8', font=('DejaVu Sans', 13, 'bold')).pack(pady=(18, 6))\n"
                    "tk.Label(root, text='Right-click anywhere on the desktop for the Openbox menu, or launch an app below.', bg='#0F172A', fg='#94A3B8', font=('DejaVu Sans', 10)).pack(pady=(0, 14))\n"
                    "bar = tk.Frame(root, bg='#0F172A'); bar.pack(pady=6)\n"
                    "def run_first(cmds):\n"
                    "    for c in cmds:\n"
                    "        b = shutil.which(c[0])\n"
                    "        if b:\n"
                    "            subprocess.Popen([b] + c[1:], start_new_session=True)\n"
                    "            return\n"
                    "for label, cmds in [('Terminal', [['xfce4-terminal','--disable-server'],['xterm'],['gnome-terminal'],['kgx'],['ptyxis','--standalone'],['x-terminal-emulator']]), ('Files', [['nautilus'],['thunar'],['pcmanfm'],['dolphin']]), ('Browser', [['firefox'],['chromium'],['google-chrome']])]:\n"
                    "    tk.Button(bar, text=label, bg='#1E293B', fg='#E2E8F0', activebackground='#334155', activeforeground='#FFFFFF', relief='flat', padx=14, pady=6, command=lambda c=cmds: run_first(c)).pack(side='left', padx=6)\n"
                    "root.mainloop()\n"
                )
                try:
                    tk_proc = subprocess.Popen(
                        [py_bin, "-c", launcher_code],
                        env=v_env,
                        stdin=subprocess.DEVNULL,
                        stdout=subprocess.DEVNULL,
                        stderr=subprocess.DEVNULL,
                        start_new_session=True,
                    )
                    time.sleep(0.3)
                    if tk_proc.poll() is None:
                        extra_pids.append(tk_proc.pid)
                except OSError:
                    pass

        state_obj = {
            "version": self.CURRENT_VERSION,
            "backend": "virtual_x11",
            "display": disp,
            "xauthority": used_xauth,
            "dbus_address": dbus_address,
            "width": width,
            "height": height,
            "x_pid": x_proc.pid,
            "wm_pid": wm_pid,
            "extra_pids": extra_pids,
        }
        try:
            fd = os.open(self.state_path, os.O_CREAT | os.O_WRONLY | os.O_TRUNC, 0o600)
            with os.fdopen(fd, "w", encoding="utf-8") as fh:
                json.dump(state_obj, fh)
        except OSError:
            pass

        return {
            "env": v_env,
            "display": disp,
            "width": width,
            "height": height,
            "backend": "virtual_x11",
            "x_pid": x_proc.pid,
            "wm_pid": wm_pid,
        }, None

    def stop_virtual(self) -> bool:
        try:
            with open(self.state_path, "r", encoding="utf-8") as fh:
                st = json.load(fh)
        except (OSError, ValueError):
            st = None
        stopped = False
        if isinstance(st, dict):
            pids = []
            for p in (st.get("extra_pids") or []):
                if isinstance(p, int):
                    pids.append(p)
            for key in ("wm_pid", "x_pid"):
                pid = st.get(key)
                if isinstance(pid, int):
                    pids.append(pid)
            for pid in pids:
                if self._pid_alive(pid):
                    try:
                        os.kill(pid, signal.SIGTERM)
                        stopped = True
                    except OSError:
                        pass
            if stopped:
                time.sleep(0.3)
                for pid in pids:
                    if self._pid_alive(pid):
                        try:
                            os.kill(pid, signal.SIGKILL)
                        except OSError:
                            pass
        for p in (self.state_path, self.xauth_path, self.legacy_xauth_path):
            try:
                if os.path.exists(p):
                    os.unlink(p)
            except OSError:
                pass
        return stopped


VIRTUAL_DISPLAY_MANAGER = VirtualDisplayManager()

_DISPLAY_CONTEXT_CACHE = {"ts": 0.0, "mode": None, "ctx": None}
_DISPLAY_CONTEXT_LOCK = threading.Lock()
_DISPLAY_CONTEXT_TTL_SEC = 3.0


def invalidate_display_context_cache():
    with _DISPLAY_CONTEXT_LOCK:
        _DISPLAY_CONTEXT_CACHE["ts"] = 0.0
        _DISPLAY_CONTEXT_CACHE["mode"] = None
        _DISPLAY_CONTEXT_CACHE["ctx"] = None


def _copy_display_context(ctx: dict) -> dict:
    out = dict(ctx)
    if isinstance(ctx.get("env"), dict):
        out["env"] = dict(ctx["env"])
    return out


def resolve_display_context(preferred_mode: str = "existing", force_refresh: bool = False) -> dict:
    now = time.monotonic()
    if not force_refresh:
        with _DISPLAY_CONTEXT_LOCK:
            cached = _DISPLAY_CONTEXT_CACHE["ctx"]
            if (
                cached is not None
                and _DISPLAY_CONTEXT_CACHE["mode"] == preferred_mode
                and (now - _DISPLAY_CONTEXT_CACHE["ts"]) < _DISPLAY_CONTEXT_TTL_SEC
            ):
                return _copy_display_context(cached)
    ctx = _resolve_display_context_uncached(preferred_mode)
    with _DISPLAY_CONTEXT_LOCK:
        _DISPLAY_CONTEXT_CACHE["ts"] = time.monotonic()
        _DISPLAY_CONTEXT_CACHE["mode"] = preferred_mode
        _DISPLAY_CONTEXT_CACHE["ctx"] = _copy_display_context(ctx)
    return ctx


def _resolve_display_context_uncached(preferred_mode: str = "existing") -> dict:
    base_env = ensure_standard_path(os.environ.copy())
    v_avail = VIRTUAL_DISPLAY_MANAGER.is_available(base_env)
    if preferred_mode == "virtual":
        live = VIRTUAL_DISPLAY_MANAGER.load_live_state()
        if live is not None:
            return {
                "env": live["env"],
                "width": live["width"],
                "height": live["height"],
                "has_display": True,
                "display_backend": live["backend"],
                "display_state": "active",
                "display_state_detail": None,
                "active_desktop_mode": "virtual",
                "virtual_desktop_available": True,
            }

    wl = discover_wayland_session(base_env, include_wlroots_meta=True)
    if wl is not None:
        w_env, ww, wh, w_backend, wl_meta = wl
        if w_backend == "wayland_portal":
            if WAYLAND_PORTAL_SESSION.is_active:
                pw, ph = WAYLAND_PORTAL_SESSION.logical_size
                return {
                    "env": w_env,
                    "width": pw or ww,
                    "height": ph or wh,
                    "has_display": True,
                    "display_backend": "wayland_portal",
                    "display_state": "active",
                    "display_state_detail": "Wayland RemoteDesktop + PipeWire portal session active.",
                    "active_desktop_mode": "existing",
                    "virtual_desktop_available": v_avail,
                }
            if has_uinput_access() and has_kmsgrab_access(w_env):
                return {
                    "env": w_env,
                    "width": ww,
                    "height": wh,
                    "has_display": True,
                    "display_backend": "wayland_portal",
                    "display_state": "active",
                    "display_state_detail": "Unattended Wayland active (DRM/KMS kmsgrab + /dev/uinput).",
                    "active_desktop_mode": "existing",
                    "virtual_desktop_available": v_avail,
                }
            has_saved_token = WAYLAND_PORTAL_SESSION.has_saved_restore_token()
            detail_msg = (
                "Saved Wayland portal restore token found. Click 'Connect Wayland Portal' to resume silently, or 'Setup Unattended Wayland' for login-screen access."
                if has_saved_token
                else "Wayland desktop detected. Click 'Connect Wayland Portal' for native GNOME/KDE ScreenCast + RemoteDesktop (one-time consent), 'Setup Unattended Wayland' for /dev/uinput + KMS, or switch to Virtual Desktop."
            )
            return {
                "env": w_env,
                "width": ww,
                "height": wh,
                "has_display": True,
                "display_backend": "wayland_portal",
                "display_state": "portal_consent_required",
                "display_state_detail": detail_msg,
                "active_desktop_mode": "existing",
                "virtual_desktop_available": v_avail,
            }
        return {
            "env": w_env,
            "width": ww,
            "height": wh,
            "physical_width": int(wl_meta.get("physical_width") or ww),
            "physical_height": int(wl_meta.get("physical_height") or wh),
            "rotation_degrees": int(wl_meta.get("rotation_degrees") or 0),
            "output_name": wl_meta.get("output_name"),
            "has_display": True,
            "display_backend": "wayland_wlroots",
            "display_state": "active",
            "display_state_detail": None,
            "active_desktop_mode": "existing",
            "virtual_desktop_available": v_avail,
        }

    env, w, h, has_x11, auth_ok, auth_err = gui_environment_and_geometry_detailed()
    if has_x11:
        if not auth_ok:
            disp_label = env.get("DISPLAY") or ":0"
            err_snip = (auth_err or "no readable Xauthority cookie").strip()[:160]
            state = "locked_or_blanked"
            is_greeter = False
            disp_num_str = disp_label.lstrip(":").split(".", 1)[0]
            if disp_num_str.isdigit():
                disp_num = int(disp_num_str)
                sock_p = f"/tmp/.X11-unix/X{disp_num}"
                try:
                    my_uid = os.getuid() if hasattr(os, "getuid") else None
                    sock_uid = os.stat(sock_p).st_uid if os.path.exists(sock_p) else None
                    if disp_num >= 1024 or (my_uid is not None and sock_uid is not None and sock_uid != my_uid):
                        is_greeter = True
                except OSError:
                    if disp_num >= 1024:
                        is_greeter = True
            if is_greeter:
                detail = (
                    f"Login screen (GDM greeter on DISPLAY={disp_label}) is active with no logged-in user desktop session yet. "
                    f"Log in on the host's local console (or enable AutomaticLogin in /etc/gdm3/custom.conf), or switch to Virtual Desktop."
                )
            else:
                detail = f"X11 authentication rejected for DISPLAY={disp_label} ({err_snip}). Switch to Virtual Desktop for an isolated session, or unlock/grant local X11 access."
        else:
            state, detail = inspect_x11_display_health(env)
        return {
            "env": env,
            "width": w,
            "height": h,
            "has_display": True,
            "display_backend": "x11",
            "display_state": state,
            "display_state_detail": detail,
            "active_desktop_mode": "existing",
            "virtual_desktop_available": v_avail,
        }

    return {
        "env": base_env,
        "width": 0,
        "height": 0,
        "has_display": False,
        "display_backend": "none",
        "display_state": "headless",
        "display_state_detail": "No graphical X11 or Wayland display detected. Start a Virtual Linux Desktop or use Terminal/Files mode.",
        "active_desktop_mode": "existing",
        "virtual_desktop_available": v_avail,
    }


def make_result(request_id: str, ok: bool = True, text=None, error=None, image_b64=None, image_mime=None, metadata=None) -> dict:
    payload = {
        "id": request_id,
        "kind": "result" if ok else "error",
        "ok": bool(ok),
    }
    if text is not None:
        payload["text"] = text
    if error is not None:
        payload["errorMessage"] = error
    if image_b64 is not None:
        payload["imageBase64"] = image_b64
    if image_mime is not None:
        payload["imageMimeType"] = image_mime
    if metadata is not None:
        payload["metadata"] = metadata
    return payload


class FrameTransport:
    def __init__(self, read_fn, write_fn, v2_default: bool = True):
        self._read_fn = read_fn
        self._write_fn = write_fn
        self._write_lock = threading.Lock()
        self.v2_negotiated = v2_default

    @classmethod
    def from_socket(cls, sock: socket.socket, v2_default: bool = True):
        return cls(sock.recv, sock.sendall, v2_default=v2_default)

    @classmethod
    def from_stdio(cls):
        in_fd = sys.stdin.buffer.fileno()
        out_fd = sys.stdout.buffer.fileno()

        def read_fd(count: int) -> bytes:
            while True:
                try:
                    return os.read(in_fd, count)
                except InterruptedError:
                    continue

        def write_fd(data: bytes):
            mv = memoryview(data)
            sent = 0
            while sent < len(data):
                try:
                    n = os.write(out_fd, mv[sent:])
                    if n <= 0:
                        raise OSError("short write to stdout")
                    sent += n
                except InterruptedError:
                    continue

        return cls(read_fd, write_fd, v2_default=True)

    def _recv_exact(self, count: int):
        chunks = bytearray()
        while len(chunks) < count:
            try:
                data = self._read_fn(count - len(chunks))
            except OSError:
                return None
            if not data:
                return None
            chunks.extend(data)
        return bytes(chunks)

    def recv_frame(self):
        header = self._recv_exact(HEADER_BYTES)
        if header is None:
            return None
        (length,) = struct.unpack(">I", header)
        if length <= 0 or length > MAX_V2_BODY_BYTES:
            return None
        body = self._recv_exact(length)
        if body is None:
            return None
        if body[0] == 0x7B:
            if len(body) > MAX_PAYLOAD_BYTES:
                return None
            return KIND_RPC_REQUEST, 0, body
        if len(body) < V2_SUBHEADER_BYTES:
            return None
        kind = body[0]
        if kind not in VALID_FRAME_KINDS:
            return None
        (stream_id,) = struct.unpack(">I", body[1:5])
        payload = body[5:]
        limit = MAX_FILE_CHUNK_BYTES if kind == KIND_FILE_CHUNK else MAX_PAYLOAD_BYTES
        if kind != KIND_FILE_CHUNK and not payload:
            return None
        if len(payload) > limit:
            return None
        self.v2_negotiated = True
        return kind, stream_id, payload

    def send_raw(self, kind: int, stream_id: int, payload: bytes) -> bool:
        limit = MAX_FILE_CHUNK_BYTES if kind == KIND_FILE_CHUNK else MAX_PAYLOAD_BYTES
        if kind != KIND_FILE_CHUNK and not payload:
            return False
        if len(payload) > limit:
            return False
        if self.v2_negotiated or kind != KIND_RPC_RESPONSE:
            body_len = V2_SUBHEADER_BYTES + len(payload)
            frame = struct.pack(">IBI", body_len, kind, stream_id) + payload
        else:
            frame = struct.pack(">I", len(payload)) + payload
        try:
            with self._write_lock:
                self._write_fn(frame)
            return True
        except OSError:
            return False

    def send_json(self, kind: int, obj: dict, stream_id: int = 0) -> bool:
        raw = json.dumps(obj, separators=(",", ":"), sort_keys=True).encode("utf-8")
        return self.send_raw(kind, stream_id, raw)


# MARK: - Descriptor-Pinned File Operations (O_NOFOLLOW)


class PinnedRootError(Exception):
    pass


def validate_relative_components(rel_path: str, allow_root_dot: bool = False) -> list:
    if not isinstance(rel_path, str) or "\x00" in rel_path:
        raise PinnedRootError("INVALID_ARGUMENT: Path contains null byte or non-string.")
    trimmed = rel_path
    if trimmed == "" or trimmed == ".":
        if allow_root_dot:
            return []
        raise PinnedRootError("INVALID_ARGUMENT: Relative path cannot be empty.")
    if trimmed.startswith("/"):
        raise PinnedRootError("PATH_TRAVERSAL_BLOCKED: Absolute paths are forbidden inside pinned root.")
    parts = trimmed.split("/")
    out = []
    for part in parts:
        if part in ("", ".", ".."):
            raise PinnedRootError(f"PATH_TRAVERSAL_BLOCKED: Invalid path traversal component '{part}'.")
        out.append(part)
    return out


def _fsync_dir_fd(fd: int):
    try:
        os.fsync(fd)
    except OSError:
        pass


class PinnedRootFS:
    def __init__(self, root_path: str):
        real_root = os.path.realpath(os.path.expanduser(root_path))
        os.makedirs(real_root, mode=0o700, exist_ok=True)
        flags = os.O_RDONLY | getattr(os, "O_DIRECTORY", 0) | os.O_CLOEXEC
        self.root_path = real_root
        self.root_fd = os.open(real_root, flags)
        self.root_dev = os.fstat(self.root_fd).st_dev
        self._cleanup_stale_tmp_files()

    def _cleanup_stale_tmp_files(self, max_age_seconds: int = 3600):
        cutoff = time.time() - max_age_seconds
        try:
            for dirpath, _, filenames in os.walk(self.root_path, followlinks=False):
                for fname in filenames:
                    if fname.startswith(".shermanst.tmp.") or fname.startswith(".shermanst.upload."):
                        fpath = os.path.join(dirpath, fname)
                        try:
                            st = os.lstat(fpath)
                            if stat.S_ISREG(st.st_mode) and st.st_mtime < cutoff:
                                os.unlink(fpath)
                        except OSError:
                            pass
        except OSError:
            pass

    def close(self):
        if self.root_fd >= 0:
            try:
                os.close(self.root_fd)
            except OSError:
                pass
            self.root_fd = -1

    def _open_dir_chain(self, components: list, create_missing: bool = False) -> int:
        dir_flags = os.O_RDONLY | getattr(os, "O_DIRECTORY", 0) | os.O_NOFOLLOW | os.O_CLOEXEC
        cur_fd = os.dup(self.root_fd)
        try:
            for comp in components:
                try:
                    next_fd = os.open(comp, dir_flags, dir_fd=cur_fd)
                except FileNotFoundError:
                    if not create_missing:
                        raise PinnedRootError(f"PATH_NOT_FOUND: Directory '{comp}' not found inside pinned root.")
                    try:
                        os.mkdir(comp, mode=0o755, dir_fd=cur_fd)
                    except FileExistsError:
                        pass
                    next_fd = os.open(comp, dir_flags, dir_fd=cur_fd)
                except OSError as exc:
                    if exc.errno in (errno.ELOOP, errno.EMLINK, errno.ENOTDIR):
                        raise PinnedRootError(f"SYMLINK_BLOCKED: Symlink or non-directory rejected at '{comp}'.")
                    if exc.errno in (errno.EACCES, errno.EPERM):
                        raise PinnedRootError(f"PERMISSION_DENIED: Access denied opening '{comp}': {exc}")
                    raise PinnedRootError(f"PATH_NOT_FOUND: Unable to open '{comp}': {exc}")
                st = os.fstat(next_fd)
                if not stat.S_ISDIR(st.st_mode) or st.st_dev != self.root_dev:
                    os.close(next_fd)
                    raise PinnedRootError(f"SYMLINK_BLOCKED: Cross-device or non-directory escape rejected at '{comp}'.")
                os.close(cur_fd)
                cur_fd = next_fd
            return cur_fd
        except Exception:
            os.close(cur_fd)
            raise

    def resolve_existing_directory(self, rel_path: str) -> str:
        comps = validate_relative_components(rel_path, allow_root_dot=True)
        fd = self._open_dir_chain(comps, create_missing=False)
        os.close(fd)
        return os.path.join(self.root_path, *comps) if comps else self.root_path

    def list_dir(self, rel_path: str) -> dict:
        comps = validate_relative_components(rel_path, allow_root_dot=True)
        dir_fd = self._open_dir_chain(comps, create_missing=False)
        try:
            entries = []
            for name in sorted(os.listdir(dir_fd)):
                if name in (".", ".."):
                    continue
                try:
                    st = os.stat(name, dir_fd=dir_fd, follow_symlinks=False)
                    if stat.S_ISLNK(st.st_mode):
                        kind = "symlink"
                    elif stat.S_ISDIR(st.st_mode):
                        kind = "directory"
                    elif stat.S_ISREG(st.st_mode):
                        kind = "file"
                    else:
                        kind = "other"
                    entries.append({
                        "name": name,
                        "kind": kind,
                        "size_bytes": int(st.st_size) if kind == "file" else 0,
                    })
                except OSError:
                    continue
                if len(entries) >= 500:
                    break
            return {"path": "/".join(comps) if comps else ".", "entries": entries, "count": len(entries)}
        finally:
            os.close(dir_fd)

    def read_file(self, rel_path: str, max_bytes: int = 512 * 1024) -> dict:
        comps = validate_relative_components(rel_path, allow_root_dot=False)
        parent_fd = self._open_dir_chain(comps[:-1], create_missing=False)
        leaf = comps[-1]
        file_fd = -1
        try:
            try:
                file_fd = os.open(leaf, os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC, dir_fd=parent_fd)
            except OSError as exc:
                if exc.errno in (errno.ELOOP, errno.EMLINK):
                    raise PinnedRootError("SYMLINK_BLOCKED: Symbolic links cannot be read inside pinned root.")
                if exc.errno == errno.ENOENT:
                    raise PinnedRootError(f"PATH_NOT_FOUND: File '{rel_path}' not found inside pinned root.")
                if exc.errno in (errno.EACCES, errno.EPERM):
                    raise PinnedRootError(f"PERMISSION_DENIED: Cannot read '{rel_path}': {exc}")
                raise PinnedRootError(f"PATH_NOT_FOUND: Unable to open '{rel_path}': {exc}")
            st = os.fstat(file_fd)
            if not stat.S_ISREG(st.st_mode):
                raise PinnedRootError("INVALID_ARGUMENT: Target is not a regular file.")
            if st.st_dev != self.root_dev:
                raise PinnedRootError("SYMLINK_BLOCKED: Cross-device file rejected.")
            if st.st_size > max_bytes:
                raise PinnedRootError(f"PAYLOAD_TOO_LARGE: File exceeds {max_bytes} byte limit.")
            raw = bytearray()
            while len(raw) <= max_bytes:
                chunk = os.read(file_fd, 65536)
                if not chunk:
                    break
                raw.extend(chunk)
            if len(raw) > max_bytes:
                raise PinnedRootError(f"PAYLOAD_TOO_LARGE: File exceeded {max_bytes} byte read bound.")
            data = bytes(raw)
            digest = hashlib.sha256(data).hexdigest()
            return {
                "path": "/".join(comps),
                "size_bytes": len(data),
                "sha256": digest,
                "content_base64": base64.b64encode(data).decode("ascii"),
            }
        finally:
            if file_fd >= 0:
                os.close(file_fd)
            os.close(parent_fd)

    def read_file_chunk(self, rel_path: str, offset: int = 0, length: int = 1_048_576) -> dict:
        if offset < 0 or length <= 0 or length > 4 * 1_048_576:
            raise PinnedRootError("INVALID_ARGUMENT: Invalid offset/length for chunked file.read.")
        comps = validate_relative_components(rel_path, allow_root_dot=False)
        parent_fd = self._open_dir_chain(comps[:-1], create_missing=False)
        leaf = comps[-1]
        file_fd = -1
        try:
            try:
                file_fd = os.open(leaf, os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC, dir_fd=parent_fd)
            except OSError as exc:
                if exc.errno in (errno.ELOOP, errno.EMLINK):
                    raise PinnedRootError("SYMLINK_BLOCKED: Symbolic links cannot be read inside pinned root.")
                if exc.errno == errno.ENOENT:
                    raise PinnedRootError(f"PATH_NOT_FOUND: File '{rel_path}' not found inside pinned root.")
                raise PinnedRootError(f"PATH_NOT_FOUND: Unable to open '{rel_path}': {exc}")
            st = os.fstat(file_fd)
            if not stat.S_ISREG(st.st_mode) or st.st_dev != self.root_dev:
                raise PinnedRootError("INVALID_ARGUMENT: Target is not a regular file.")
            total_size = int(st.st_size)
            if offset >= total_size:
                return {
                    "path": "/".join(comps),
                    "size_bytes": 0,
                    "total_size": total_size,
                    "offset": offset,
                    "eof": True,
                    "content_base64": "",
                }
            to_read = min(length, total_size - offset)
            os.lseek(file_fd, offset, os.SEEK_SET)
            raw = bytearray()
            while len(raw) < to_read:
                chunk = os.read(file_fd, min(65536, to_read - len(raw)))
                if not chunk:
                    break
                raw.extend(chunk)
            data = bytes(raw)
            return {
                "path": "/".join(comps),
                "size_bytes": len(data),
                "total_size": total_size,
                "offset": offset,
                "eof": (offset + len(data)) >= total_size,
                "content_base64": base64.b64encode(data).decode("ascii"),
            }
        finally:
            if file_fd >= 0:
                os.close(file_fd)
            os.close(parent_fd)

    def write_file_mode(self, rel_path: str, data: bytes, mode: str = "overwrite") -> dict:
        if len(data) > 4 * 1_048_576:
            raise PinnedRootError("PAYLOAD_TOO_LARGE: file.write exceeds 4 MiB limit.")
        if mode == "overwrite":
            res = self.write_file_atomic(rel_path, data)
            res["total_size"] = len(data)
            return res
        comps = validate_relative_components(rel_path, allow_root_dot=False)
        parent_fd = self._open_dir_chain(comps[:-1], create_missing=True)
        leaf = comps[-1]
        fd = -1
        try:
            try:
                existing_st = os.stat(leaf, dir_fd=parent_fd, follow_symlinks=False)
                if stat.S_ISLNK(existing_st.st_mode):
                    raise PinnedRootError("SYMLINK_BLOCKED: Refused to write through a symbolic link.")
                if mode == "create_exclusive":
                    raise PinnedRootError(f"TARGET_ALREADY_EXISTS: '{rel_path}' already exists.")
                if not stat.S_ISREG(existing_st.st_mode):
                    raise PinnedRootError("INVALID_ARGUMENT: Target is not a regular file.")
            except FileNotFoundError:
                pass
            if mode == "create_exclusive":
                flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC
            elif mode == "append":
                flags = os.O_RDWR | os.O_CREAT | os.O_APPEND | os.O_NOFOLLOW | os.O_CLOEXEC
            else:
                raise PinnedRootError(f"INVALID_ARGUMENT: Unknown write mode '{mode}'.")
            try:
                fd = os.open(leaf, flags, 0o600, dir_fd=parent_fd)
            except FileExistsError:
                raise PinnedRootError(f"TARGET_ALREADY_EXISTS: '{rel_path}' already exists.")
            mv = memoryview(data)
            written = 0
            while written < len(data):
                n = os.write(fd, mv[written:])
                if n <= 0:
                    raise PinnedRootError("Short write staging file.")
                written += n
            os.fsync(fd)
            st_after = os.fstat(fd)
            total = int(st_after.st_size)
            os.lseek(fd, 0, os.SEEK_SET)
            h = hashlib.sha256()
            while True:
                blk = os.read(fd, 65536)
                if not blk:
                    break
                h.update(blk)
            return {"path": "/".join(comps), "bytes_written": len(data), "total_size": total, "sha256": h.hexdigest()}
        finally:
            if fd >= 0:
                os.close(fd)
            os.close(parent_fd)

    def stat_entry(self, rel_path: str, include_sha256: bool = False) -> dict:
        comps = validate_relative_components(rel_path, allow_root_dot=True)
        if not comps:
            st = os.fstat(self.root_fd)
            return {
                "status": "ok", "path": ".", "exists": True, "kind": "directory",
                "size_bytes": 0, "permissions_octal": f"{stat.S_IMODE(st.st_mode):04o}", "is_read_only_root": False
            }
        parent_fd = self._open_dir_chain(comps[:-1], create_missing=False)
        leaf = comps[-1]
        try:
            try:
                st = os.stat(leaf, dir_fd=parent_fd, follow_symlinks=False)
            except FileNotFoundError:
                return {"status": "ok", "path": "/".join(comps), "exists": False, "kind": "missing", "size_bytes": 0, "is_read_only_root": False}
            if stat.S_ISLNK(st.st_mode):
                kind = "symlink"
            elif stat.S_ISDIR(st.st_mode):
                kind = "directory"
            elif stat.S_ISREG(st.st_mode):
                kind = "file"
            else:
                kind = "other"
            out = {
                "status": "ok",
                "path": "/".join(comps),
                "exists": True,
                "kind": kind,
                "size_bytes": int(st.st_size) if kind == "file" else 0,
                "permissions_octal": f"{stat.S_IMODE(st.st_mode):04o}",
                "is_read_only_root": False,
            }
            if include_sha256 and kind == "file" and st.st_size <= MAX_BRIDGE_BYTES:
                ffd = os.open(leaf, os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC, dir_fd=parent_fd)
                try:
                    h = hashlib.sha256()
                    while True:
                        blk = os.read(ffd, 65536)
                        if not blk:
                            break
                        h.update(blk)
                    out["sha256"] = h.hexdigest()
                finally:
                    os.close(ffd)
            return out
        finally:
            os.close(parent_fd)

    def make_dir(self, rel_path: str, recursive: bool = True) -> dict:
        comps = validate_relative_components(rel_path, allow_root_dot=False)
        if recursive:
            fd = self._open_dir_chain(comps, create_missing=True)
            os.close(fd)
            return {"status": "ok", "path": "/".join(comps), "recursive": True}
        parent_fd = self._open_dir_chain(comps[:-1], create_missing=False)
        leaf = comps[-1]
        try:
            try:
                existing = os.stat(leaf, dir_fd=parent_fd, follow_symlinks=False)
                if stat.S_ISLNK(existing.st_mode):
                    raise PinnedRootError("SYMLINK_BLOCKED: Refused symlink directory.")
                if not stat.S_ISDIR(existing.st_mode):
                    raise PinnedRootError("INVALID_ARGUMENT: Target exists and is not a directory.")
                return {"status": "ok", "path": "/".join(comps), "recursive": False}
            except FileNotFoundError:
                os.mkdir(leaf, mode=0o755, dir_fd=parent_fd)
                return {"status": "ok", "path": "/".join(comps), "recursive": False}
        finally:
            os.close(parent_fd)

    def rename_entry(self, src_path: str, dst_path: str, overwrite: bool = False) -> dict:
        src_comps = validate_relative_components(src_path, allow_root_dot=False)
        dst_comps = validate_relative_components(dst_path, allow_root_dot=False)
        src_parent = self._open_dir_chain(src_comps[:-1], create_missing=False)
        dst_parent = self._open_dir_chain(dst_comps[:-1], create_missing=True)
        try:
            try:
                src_st = os.stat(src_comps[-1], dir_fd=src_parent, follow_symlinks=False)
            except FileNotFoundError:
                raise PinnedRootError(f"PATH_NOT_FOUND: '{src_path}' not found.")
            if stat.S_ISLNK(src_st.st_mode):
                raise PinnedRootError("SYMLINK_BLOCKED: Cannot rename symlink.")
            try:
                dst_st = os.stat(dst_comps[-1], dir_fd=dst_parent, follow_symlinks=False)
                if stat.S_ISLNK(dst_st.st_mode):
                    raise PinnedRootError("SYMLINK_BLOCKED: Destination is a symlink.")
                if not overwrite or stat.S_ISDIR(dst_st.st_mode):
                    raise PinnedRootError(f"TARGET_ALREADY_EXISTS: '{dst_path}' already exists.")
            except FileNotFoundError:
                pass
            os.replace(src_comps[-1], dst_comps[-1], src_dir_fd=src_parent, dst_dir_fd=dst_parent)
            return {"status": "ok", "source_path": "/".join(src_comps), "destination_path": "/".join(dst_comps)}
        finally:
            os.close(src_parent)
            os.close(dst_parent)

    def copy_file(self, src_path: str, dst_path: str, overwrite: bool = False) -> dict:
        res = self.read_file_chunk(src_path, offset=0, length=4 * 1_048_576)
        if not res["eof"]:
            raise PinnedRootError("PAYLOAD_TOO_LARGE: file.copy supports files up to 4 MiB.")
        data = base64.b64decode(res["content_base64"])
        wr = self.write_file_mode(dst_path, data, mode="overwrite" if overwrite else "create_exclusive")
        return {
            "status": "ok",
            "source_path": src_path,
            "destination_path": dst_path,
            "bytes_copied": wr["bytes_written"],
            "sha256": wr["sha256"],
        }

    def edit_file(self, rel_path: str, args: dict) -> dict:
        res = self.read_file_chunk(rel_path, offset=0, length=4 * 1_048_576)
        if not res["eof"]:
            raise PinnedRootError("PAYLOAD_TOO_LARGE: Target file exceeds 4 MiB edit limit.")
        raw = base64.b64decode(res["content_base64"])
        sha_before = hashlib.sha256(raw).hexdigest()
        expected = args.get("expected_sha256")
        if expected and str(expected).strip().lower() != sha_before:
            raise PinnedRootError(f"CONFLICT_SHA256_MISMATCH: Expected '{expected}', found '{sha_before}'.")
        text = raw.decode("utf-8")
        lines_before = len(text.split("\n")) if text else 0
        if "old_text" in args and "new_text" in args:
            old_t = args["old_text"]
            new_t = args["new_text"]
            replace_all = bool(args.get("replace_all", False))
            cnt = text.count(old_t)
            if cnt == 0:
                raise PinnedRootError("MATCH_NOT_FOUND: old_text not found.")
            if cnt > 1 and not replace_all:
                raise PinnedRootError(f"AMBIGUOUS_MATCH: old_text matched {cnt} occurrences.")
            updated = text.replace(old_t, new_t) if replace_all else text.replace(old_t, new_t, 1)
            replacements = cnt if replace_all else 1
        elif "start_line" in args and "end_line" in args and "replacement" in args:
            lines = text.split("\n")
            s_line = int(args["start_line"])
            e_line = int(args["end_line"])
            if s_line < 1 or e_line < s_line or e_line > len(lines):
                raise PinnedRootError("INVALID_LINE_RANGE: Line range out of bounds.")
            rep_lines = str(args["replacement"]).split("\n")
            lines[s_line - 1:e_line] = rep_lines
            updated = "\n".join(lines)
            replacements = 1
        else:
            raise PinnedRootError("INVALID_ARGUMENT: Provide old_text/new_text or start_line/end_line/replacement.")
        up_bytes = updated.encode("utf-8")
        wr = self.write_file_atomic(rel_path, up_bytes)
        lines_after = len(updated.split("\n")) if updated else 0
        return {
            "status": "ok",
            "path": rel_path,
            "replacements": replacements,
            "lines_before": lines_before,
            "lines_after": lines_after,
            "sha256": wr["sha256"],
            "diff_preview": f"modified {replacements} region(s)",
        }

    def search_entries(self, rel_path: str, pattern: str, max_results: int = 100, max_depth: int = 8) -> dict:
        start_dir = self.resolve_existing_directory(rel_path)
        comps = validate_relative_components(rel_path, allow_root_dot=True)
        base_prefix = "/".join(comps)
        matches = []
        truncated = False
        pat_lower = pattern.lower()
        for dirpath, dirnames, filenames in os.walk(start_dir, followlinks=False):
            rel_dir = os.path.relpath(dirpath, start_dir)
            depth = 0 if rel_dir == "." else rel_dir.count(os.sep) + 1
            dirnames[:] = sorted([d for d in dirnames if not d.startswith(".shermanst") and not os.path.islink(os.path.join(dirpath, d))])
            if depth >= max_depth:
                dirnames[:] = []
            for name in sorted(dirnames) + sorted(filenames):
                if name.startswith(".shermanst.tmp.") or name == ".DS_Store":
                    continue
                full = os.path.join(dirpath, name)
                try:
                    st = os.lstat(full)
                except OSError:
                    continue
                if stat.S_ISLNK(st.st_mode):
                    continue
                kind = "directory" if stat.S_ISDIR(st.st_mode) else ("file" if stat.S_ISREG(st.st_mode) else "other")
                if kind not in ("file", "directory"):
                    continue
                sub_rel = name if rel_dir == "." else os.path.join(rel_dir, name).replace(os.sep, "/")
                full_rel = sub_rel if not base_prefix else f"{base_prefix}/{sub_rel}"
                target_match = full_rel if "/" in pat_lower else name
                if fnmatch.fnmatch(target_match.lower(), pat_lower) or fnmatch.fnmatch(full_rel.lower(), pat_lower):
                    if len(matches) >= max_results:
                        truncated = True
                        return {"status": "ok", "pattern": pattern, "match_count": len(matches), "matches": matches, "truncated": True}
                    matches.append({"path": full_rel, "kind": kind, "size_bytes": int(st.st_size) if kind == "file" else 0})
        return {"status": "ok", "pattern": pattern, "match_count": len(matches), "matches": matches, "truncated": truncated}

    def grep_entries(self, rel_path: str, query: str, is_regex: bool = False, case_insensitive: bool = True, file_pattern: str = None, max_matches: int = 100) -> dict:
        start_dir = self.resolve_existing_directory(rel_path)
        comps = validate_relative_components(rel_path, allow_root_dot=True)
        base_prefix = "/".join(comps)
        flags = re.IGNORECASE if case_insensitive else 0
        rx = re.compile(query, flags) if is_regex else None
        q_cmp = query.lower() if case_insensitive else query
        matches = []
        skipped_sensitive = 0
        truncated = False
        sensitive_tokens = (".env", ".pem", ".key", ".p12", ".pfx", "secret", "password", "credential", "id_rsa", "id_ed25519", "id_ecdsa", "id_dsa")
        pem_markers = (
            "-----BEGIN OPENSSH PRIVATE KEY-----",
            "-----BEGIN ENCRYPTED PRIVATE KEY-----",
            "-----BEGIN EC PRIVATE KEY-----",
            "-----BEGIN RSA PRIVATE KEY-----",
            "-----BEGIN PRIVATE KEY-----",
        )
        for dirpath, dirnames, filenames in os.walk(start_dir, followlinks=False):
            rel_dir = os.path.relpath(dirpath, start_dir)
            dirnames[:] = sorted([d for d in dirnames if not d.startswith(".shermanst") and d.lower() != ".ssh" and not os.path.islink(os.path.join(dirpath, d))])
            for name in sorted(filenames):
                if file_pattern and not fnmatch.fnmatch(name.lower(), file_pattern.lower()):
                    continue
                full = os.path.join(dirpath, name)
                try:
                    st = os.lstat(full)
                    if not stat.S_ISREG(st.st_mode) or stat.S_ISLNK(st.st_mode) or st.st_size > 2 * 1_048_576:
                        continue
                    with open(full, "rb") as fh:
                        raw = fh.read()
                except OSError:
                    continue
                if b"\x00" in raw[:8192]:
                    continue
                try:
                    text = raw.decode("utf-8")
                except UnicodeDecodeError:
                    continue
                low_name = name.lower()
                upper_text = text.upper()
                if any(tok in low_name for tok in sensitive_tokens) or any(m in upper_text for m in pem_markers):
                    skipped_sensitive += 1
                    continue
                sub_rel = name if rel_dir == "." else os.path.join(rel_dir, name).replace(os.sep, "/")
                full_rel = sub_rel if not base_prefix else f"{base_prefix}/{sub_rel}"
                for idx, line in enumerate(text.split("\n"), start=1):
                    if len(matches) >= max_matches:
                        return {"status": "ok", "match_count": len(matches), "matches": matches, "skipped_sensitive_files": skipped_sensitive, "truncated": True}
                    hit = bool(rx.search(line)) if rx else (q_cmp in (line.lower() if case_insensitive else line))
                    if hit:
                        preview = line[:400] + ("…" if len(line) > 400 else "")
                        matches.append({"path": full_rel, "line_number": idx, "line_preview": preview})
        return {"status": "ok", "match_count": len(matches), "matches": matches, "skipped_sensitive_files": skipped_sensitive, "truncated": truncated}

    def pack_archive(self, target_path: str, exclude_patterns: list, max_total_bytes: int) -> dict:
        src_dir = self.resolve_existing_directory(target_path)
        tmp_rel = f".shermanst.tmp.pack.{os.getpid()}.{int(time.time())}.tar.gz"
        tmp_abs = os.path.join(self.root_path, tmp_rel)
        total_bytes = 0
        file_count = 0
        with tarfile.open(tmp_abs, "w:gz") as tf:
            for dirpath, dirnames, filenames in os.walk(src_dir, followlinks=False):
                dirnames[:] = sorted([d for d in dirnames if not os.path.islink(os.path.join(dirpath, d)) and not any(fnmatch.fnmatch(d, pat) for pat in exclude_patterns)])
                for name in sorted(filenames):
                    if any(fnmatch.fnmatch(name, pat) for pat in exclude_patterns):
                        continue
                    full = os.path.join(dirpath, name)
                    st = os.lstat(full)
                    if not stat.S_ISREG(st.st_mode) or stat.S_ISLNK(st.st_mode):
                        continue
                    total_bytes += int(st.st_size)
                    if total_bytes > max_total_bytes:
                        try:
                            os.unlink(tmp_abs)
                        except OSError:
                            pass
                        raise PinnedRootError(f"PAYLOAD_TOO_LARGE: Directory exceeds max_total_bytes ({max_total_bytes}).")
                    arcname = os.path.relpath(full, src_dir).replace(os.sep, "/")
                    tf.add(full, arcname=arcname, recursive=False)
                    file_count += 1
        return {"archive_path": tmp_rel, "file_count": file_count, "total_bytes": total_bytes}

    def extract_archive(self, archive_path: str, target_path: str) -> dict:
        arch_comps = validate_relative_components(archive_path, allow_root_dot=False)
        dst_comps = validate_relative_components(target_path, allow_root_dot=True)
        arch_abs = os.path.join(self.root_path, *arch_comps)
        prefix = "/".join(dst_comps)
        count = 0
        with tarfile.open(arch_abs, "r:gz") as tf:
            for member in tf.getmembers():
                if not member.isfile() or member.issym() or member.islnk():
                    continue
                name = member.name.lstrip("./")
                if not name or name.startswith("/") or ".." in name.split("/"):
                    raise PinnedRootError(f"PATH_TRAVERSAL_BLOCKED: Unsafe archive member '{member.name}'.")
                fh = tf.extractfile(member)
                if fh is None:
                    continue
                data = fh.read()
                dest_rel = name if not prefix else f"{prefix}/{name}"
                self.write_file_atomic(dest_rel, data)
                count += 1
        try:
            self.move_to_trash(archive_path)
        except Exception:
            pass
        return {"status": "ok", "extracted_files": count}

    def write_file_atomic(self, rel_path: str, data: bytes) -> dict:
        if len(data) > MAX_PAYLOAD_BYTES:
            raise PinnedRootError("PAYLOAD_TOO_LARGE: file.write exceeds limit.")
        comps = validate_relative_components(rel_path, allow_root_dot=False)
        parent_fd = self._open_dir_chain(comps[:-1], create_missing=True)
        leaf = comps[-1]
        tmp_name = f".shermanst.tmp.{os.getpid()}.{threading.get_ident()}"
        tmp_fd = -1
        try:
            try:
                existing_st = os.stat(leaf, dir_fd=parent_fd, follow_symlinks=False)
                if stat.S_ISLNK(existing_st.st_mode):
                    raise PinnedRootError("SYMLINK_BLOCKED: Refused to overwrite a symbolic link.")
            except FileNotFoundError:
                pass
            try:
                tmp_fd = os.open(
                    tmp_name,
                    os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC,
                    0o600,
                    dir_fd=parent_fd,
                )
            except OSError as exc:
                if exc.errno in (errno.EACCES, errno.EPERM):
                    raise PinnedRootError(f"PERMISSION_DENIED: Cannot write '{rel_path}': {exc}")
                raise
            mv = memoryview(data)
            written = 0
            while written < len(data):
                n = os.write(tmp_fd, mv[written:])
                if n <= 0:
                    raise PinnedRootError("Short write staging file.")
                written += n
            os.fsync(tmp_fd)
            os.close(tmp_fd)
            tmp_fd = -1
            os.replace(tmp_name, leaf, src_dir_fd=parent_fd, dst_dir_fd=parent_fd)
            _fsync_dir_fd(parent_fd)
            return {
                "path": "/".join(comps),
                "bytes_written": len(data),
                "sha256": hashlib.sha256(data).hexdigest(),
            }
        except Exception:
            if tmp_fd >= 0:
                os.close(tmp_fd)
            try:
                os.unlink(tmp_name, dir_fd=parent_fd)
            except OSError:
                pass
            raise
        finally:
            os.close(parent_fd)

    def move_to_trash(self, rel_path: str) -> dict:
        comps = validate_relative_components(rel_path, allow_root_dot=False)
        if comps[0] == ".shermanst-trash":
            raise PinnedRootError("INVALID_ARGUMENT: Items already in .shermanst-trash cannot be trashed again.")
        parent_fd = self._open_dir_chain(comps[:-1], create_missing=False)
        leaf = comps[-1]
        trash_fd = -1
        try:
            st = os.stat(leaf, dir_fd=parent_fd, follow_symlinks=False)
            if st.st_dev != self.root_dev:
                raise PinnedRootError("SYMLINK_BLOCKED: Cross-device item rejected.")
            trash_fd = self._open_dir_chain([".shermanst-trash"], create_missing=True)
            stamp = f"{int(time.time())}-{os.getpid()}-{leaf}"
            os.replace(leaf, stamp, src_dir_fd=parent_fd, dst_dir_fd=trash_fd)
            _fsync_dir_fd(parent_fd)
            _fsync_dir_fd(trash_fd)
            return {"trashed_path": "/".join(comps), "trash_entry": f".shermanst-trash/{stamp}"}
        except FileNotFoundError:
            raise PinnedRootError(f"PATH_NOT_FOUND: Path '{rel_path}' not found inside pinned root.")
        except PermissionError as exc:
            raise PinnedRootError(f"PERMISSION_DENIED: Cannot move '{rel_path}' to trash: {exc}")
        finally:
            if trash_fd >= 0:
                os.close(trash_fd)
            os.close(parent_fd)

    def open_upload_staging(self, rel_path: str) -> tuple:
        comps = validate_relative_components(rel_path, allow_root_dot=False)
        parent_fd = self._open_dir_chain(comps[:-1], create_missing=True)
        leaf = comps[-1]
        try:
            existing_st = os.stat(leaf, dir_fd=parent_fd, follow_symlinks=False)
            if stat.S_ISLNK(existing_st.st_mode):
                os.close(parent_fd)
                raise PinnedRootError("SYMLINK_BLOCKED: Refused to overwrite a symbolic link.")
        except FileNotFoundError:
            pass
        tmp_name = f".shermanst.upload.{os.getpid()}.{time.monotonic_ns()}"
        try:
            tmp_fd = os.open(
                tmp_name,
                os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC,
                0o600,
                dir_fd=parent_fd,
            )
            return parent_fd, tmp_fd, tmp_name, leaf, "/".join(comps)
        except Exception:
            os.close(parent_fd)
            raise

    def open_download_fd(self, rel_path: str) -> tuple:
        comps = validate_relative_components(rel_path, allow_root_dot=False)
        parent_fd = self._open_dir_chain(comps[:-1], create_missing=False)
        leaf = comps[-1]
        file_fd = -1
        try:
            file_fd = os.open(leaf, os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC, dir_fd=parent_fd)
            st = os.fstat(file_fd)
            if not stat.S_ISREG(st.st_mode) or st.st_dev != self.root_dev:
                raise PinnedRootError("INVALID_ARGUMENT: Download target must be a regular file inside pinned root.")
            return file_fd, int(st.st_size), "/".join(comps)
        except OSError as exc:
            if file_fd >= 0:
                os.close(file_fd)
            if exc.errno in (errno.ELOOP, errno.EMLINK):
                raise PinnedRootError(f"SYMLINK_BLOCKED: Symbolic links cannot be pulled inside pinned root.")
            if exc.errno == errno.ENOENT:
                raise PinnedRootError(f"PATH_NOT_FOUND: File '{rel_path}' not found inside pinned root.")
            if exc.errno in (errno.EACCES, errno.EPERM):
                raise PinnedRootError(f"PERMISSION_DENIED: Cannot open '{rel_path}' for bridge pull: {exc}")
            raise PinnedRootError(f"PATH_NOT_FOUND: Unable to open '{rel_path}' for bridge pull: {exc}")
        finally:
            os.close(parent_fd)


class UploadTransfer:
    def __init__(self, transfer_id: str, stream_id: int, expected_size: int, expected_sha256: str,
                 parent_fd: int, tmp_fd: int, tmp_name: str, leaf: str, canonical_path: str):
        self.transfer_id = transfer_id
        self.stream_id = stream_id
        self.expected_size = expected_size
        self.expected_sha256 = expected_sha256.lower()
        self.parent_fd = parent_fd
        self.tmp_fd = tmp_fd
        self.tmp_name = tmp_name
        self.leaf = leaf
        self.canonical_path = canonical_path
        self.received_bytes = 0
        self.chunks_since_ack = 0
        self.hasher = hashlib.sha256()

    def abort(self):
        if self.tmp_fd >= 0:
            try:
                os.close(self.tmp_fd)
            except OSError:
                pass
            self.tmp_fd = -1
        if self.parent_fd >= 0:
            try:
                os.unlink(self.tmp_name, dir_fd=self.parent_fd)
            except OSError:
                pass
            try:
                os.close(self.parent_fd)
            except OSError:
                pass
            self.parent_fd = -1

    def commit(self) -> tuple:
        actual_sha = self.hasher.hexdigest()
        if self.received_bytes != self.expected_size:
            self.abort()
            return False, actual_sha, f"SIZE_MISMATCH: expected {self.expected_size}, received {self.received_bytes}"
        if actual_sha != self.expected_sha256:
            self.abort()
            return False, actual_sha, f"SHA256_MISMATCH: expected {self.expected_sha256}, got {actual_sha}"
        try:
            os.fsync(self.tmp_fd)
            os.close(self.tmp_fd)
            self.tmp_fd = -1
            os.replace(self.tmp_name, self.leaf, src_dir_fd=self.parent_fd, dst_dir_fd=self.parent_fd)
            _fsync_dir_fd(self.parent_fd)
            os.close(self.parent_fd)
            self.parent_fd = -1
            return True, actual_sha, None
        except OSError as exc:
            self.abort()
            return False, actual_sha, f"COMMIT_FAILED: {exc}"


# MARK: - Telemetry & Target App Inspection


def read_telemetry_snapshot(pinned_fs: PinnedRootFS, cwd: str, preferred_mode: str = "existing") -> dict:
    load_1m = 0.0
    try:
        load_1m = float(os.getloadavg()[0])
    except (OSError, AttributeError):
        pass

    mem_total = 0
    mem_used = 0
    try:
        if os.path.exists("/proc/meminfo"):
            info = {}
            with open("/proc/meminfo", "r", encoding="utf-8") as fh:
                for line in fh:
                    if ":" in line:
                        k, v = line.split(":", 1)
                        nums = [int(t) for t in v.split() if t.isdigit()]
                        if nums:
                            info[k] = nums[0] * 1024
            mem_total = info.get("MemTotal", 0)
            mem_avail = info.get("MemAvailable", info.get("MemFree", 0))
            mem_used = max(0, mem_total - mem_avail)
    except OSError:
        pass

    uptime_sec = 0.0
    try:
        if os.path.exists("/proc/uptime"):
            with open("/proc/uptime", "r", encoding="utf-8") as fh:
                uptime_sec = float(fh.read().split()[0])
    except Exception:
        pass

    disk_total = 0
    disk_free = 0
    try:
        sv = os.statvfs(pinned_fs.root_path)
        disk_total = sv.f_frsize * sv.f_blocks
        disk_free = sv.f_frsize * sv.f_bavail
    except OSError:
        pass

    ctx = resolve_display_context(preferred_mode)
    out = {
        "os": read_os_pretty_name(),
        "arch": platform.machine(),
        "hostname": socket.gethostname(),
        "cwd": cwd,
        "pinned_root_realpath": pinned_fs.root_path,
        "load_1m": round(load_1m, 2),
        "cpu_count": os.cpu_count() or 1,
        "mem_total_bytes": mem_total,
        "mem_used_bytes": mem_used,
        "disk_total_bytes": disk_total,
        "disk_free_bytes": disk_free,
        "uptime_seconds": round(uptime_sec, 1),
        "has_display": ctx["has_display"],
        "logical_width": ctx["width"],
        "logical_height": ctx["height"],
        "display_backend": ctx["display_backend"],
        "display_state": ctx["display_state"],
        "active_desktop_mode": ctx["active_desktop_mode"],
        "virtual_desktop_available": ctx["virtual_desktop_available"],
    }
    if ctx["display_state_detail"]:
        out["display_state_detail"] = ctx["display_state_detail"]
    return out


def inspect_x11_target(env: dict, x=None, y=None) -> dict:
    search_path = env.get("PATH") or DEFAULT_PATH
    xdotool = shutil.which("xdotool", path=search_path)
    xprop = shutil.which("xprop", path=search_path)
    win_id = None

    if xdotool:
        try:
            proc = subprocess.run([xdotool, "getactivewindow"], env=env, capture_output=True, text=True, timeout=2)
            if proc.returncode == 0 and proc.stdout.strip().isdigit():
                win_id = proc.stdout.strip()
        except Exception:
            pass

    target_app = ""
    target_class = ""
    window_title = ""
    pid = None

    if win_id and xprop:
        try:
            proc = subprocess.run(
                [xprop, "-id", win_id, "WM_CLASS", "_NET_WM_NAME", "WM_NAME", "_NET_WM_PID"],
                env=env,
                capture_output=True,
                text=True,
                timeout=2,
            )
            for line in proc.stdout.splitlines():
                if line.startswith("WM_CLASS") and "=" in line:
                    rhs = line.split("=", 1)[1].strip()
                    parts = [p.strip().strip('"') for p in rhs.split(",") if p.strip()]
                    if parts:
                        target_class = parts[-1]
                        target_app = parts[0]
                elif ("_NET_WM_NAME" in line or line.startswith("WM_NAME")) and "=" in line and not window_title:
                    window_title = line.split("=", 1)[1].strip().strip('"')
                elif "_NET_WM_PID" in line and "=" in line:
                    val = line.split("=", 1)[1].strip()
                    if val.isdigit():
                        pid = int(val)
        except Exception:
            pass

    if pid and not target_app:
        try:
            with open(f"/proc/{pid}/comm", "r", encoding="utf-8") as fh:
                target_app = fh.read().strip()
        except OSError:
            pass

    return {
        "target_app": target_class or target_app,
        "process_name": target_app,
        "wm_class": target_class,
        "window_title": window_title,
        "pid": pid or 0,
    }


def map_linux_key(key: str) -> str:
    lower = key.strip().lower()
    mapping = {
        "cmd": "Super_L",
        "command": "Super_L",
        "super": "Super_L",
        "meta": "Super_L",
        "ctrl": "ctrl",
        "control": "ctrl",
        "alt": "alt",
        "opt": "alt",
        "option": "alt",
        "shift": "shift",
        "return": "Return",
        "enter": "Return",
        "escape": "Escape",
        "esc": "Escape",
        "tab": "Tab",
        "space": "space",
        "backspace": "BackSpace",
        "delete": "Delete",
        "forwarddelete": "Delete",
        "up": "Up",
        "arrowup": "Up",
        "uparrow": "Up",
        "down": "Down",
        "arrowdown": "Down",
        "downarrow": "Down",
        "left": "Left",
        "arrowleft": "Left",
        "leftarrow": "Left",
        "right": "Right",
        "arrowright": "Right",
        "rightarrow": "Right",
        "home": "Home",
        "end": "End",
        "pageup": "Prior",
        "pagedown": "Next",
    }
    return mapping.get(lower, key.strip())


# MARK: - Phase 1 & 2 Engines (Fast XTest, /dev/uinput, Wayland Portal, Live Video Streamer)


class FastX11Input:
    """Persistent in-process X11 XTest input engine via ctypes (sub-5ms latency)."""

    SHIFT_CHARS = {
        "!": "exclam", "@": "at", "#": "numbersign", "$": "dollar", "%": "percent",
        "^": "asciicircum", "&": "ampersand", "*": "asterisk", "(": "parenleft",
        ")": "parenright", "_": "underscore", "+": "plus", "{": "braceleft",
        "}": "braceright", "|": "bar", ":": "colon", "\"": "quotedbl",
        "<": "less", ">": "greater", "?": "question", "~": "asciitilde",
    }
    UNSHIFT_CHARS = {
        " ": "space", "-": "minus", "=": "equal", "[": "bracketleft",
        "]": "bracketright", "\\": "backslash", ";": "semicolon", "'": "apostrophe",
        ",": "comma", ".": "period", "/": "slash", "`": "grave", "\t": "Tab",
        "\n": "Return",
    }

    def __init__(self):
        self._lock = threading.Lock()
        self._libs_loaded = False
        self._libs_ok = False
        self._x11 = None
        self._xtst = None
        self._dpy = None
        self._dpy_key = None

    def _ensure_libs(self) -> bool:
        if self._libs_loaded:
            return self._libs_ok
        self._libs_loaded = True
        try:
            x11 = ctypes.CDLL("libX11.so.6")
            xtst = ctypes.CDLL("libXtst.so.6")
            x11.XOpenDisplay.argtypes = [ctypes.c_char_p]
            x11.XOpenDisplay.restype = ctypes.c_void_p
            x11.XCloseDisplay.argtypes = [ctypes.c_void_p]
            x11.XCloseDisplay.restype = ctypes.c_int
            x11.XFlush.argtypes = [ctypes.c_void_p]
            x11.XFlush.restype = ctypes.c_int
            x11.XStringToKeysym.argtypes = [ctypes.c_char_p]
            x11.XStringToKeysym.restype = ctypes.c_ulong
            x11.XKeysymToKeycode.argtypes = [ctypes.c_void_p, ctypes.c_ulong]
            x11.XKeysymToKeycode.restype = ctypes.c_ubyte
            xtst.XTestFakeMotionEvent.argtypes = [ctypes.c_void_p, ctypes.c_int, ctypes.c_int, ctypes.c_int, ctypes.c_ulong]
            xtst.XTestFakeMotionEvent.restype = ctypes.c_int
            xtst.XTestFakeButtonEvent.argtypes = [ctypes.c_void_p, ctypes.c_uint, ctypes.c_int, ctypes.c_ulong]
            xtst.XTestFakeButtonEvent.restype = ctypes.c_int
            xtst.XTestFakeKeyEvent.argtypes = [ctypes.c_void_p, ctypes.c_uint, ctypes.c_int, ctypes.c_ulong]
            xtst.XTestFakeKeyEvent.restype = ctypes.c_int
            self._x11 = x11
            self._xtst = xtst
            self._libs_ok = True
        except Exception:
            self._libs_ok = False
        return self._libs_ok

    def is_library_available(self) -> bool:
        with self._lock:
            return self._ensure_libs()

    def _get_display(self, env: dict):
        if not self._ensure_libs():
            return None
        disp = (env.get("DISPLAY") or "").strip()
        xauth = (env.get("XAUTHORITY") or "").strip()
        if not disp:
            return None
        key = (disp, xauth)
        if self._dpy and self._dpy_key == key:
            return self._dpy
        if self._dpy:
            try:
                self._x11.XCloseDisplay(self._dpy)
            except Exception:
                pass
            self._dpy = None
            self._dpy_key = None
        prev_xauth = os.environ.get("XAUTHORITY")
        try:
            if xauth:
                os.environ["XAUTHORITY"] = xauth
            elif "XAUTHORITY" in os.environ:
                del os.environ["XAUTHORITY"]
            dpy = self._x11.XOpenDisplay(disp.encode("utf-8"))
        finally:
            if prev_xauth is not None:
                os.environ["XAUTHORITY"] = prev_xauth
            elif "XAUTHORITY" in os.environ:
                del os.environ["XAUTHORITY"]
        if not dpy:
            return None
        self._dpy = dpy
        self._dpy_key = key
        return dpy

    def close(self):
        with self._lock:
            if self._dpy and self._x11:
                try:
                    self._x11.XCloseDisplay(self._dpy)
                except Exception:
                    pass
            self._dpy = None
            self._dpy_key = None

    def click(self, env: dict, x: int, y: int, button: str) -> bool:
        with self._lock:
            dpy = self._get_display(env)
            if not dpy:
                return False
            btn = 3 if button == "right" else (2 if button == "middle" else 1)
            reps = 3 if button == "triple" else (2 if button == "double" else 1)
            self._xtst.XTestFakeMotionEvent(dpy, -1, int(x), int(y), 0)
            for idx in range(reps):
                self._xtst.XTestFakeButtonEvent(dpy, btn, 1, 0)
                self._xtst.XTestFakeButtonEvent(dpy, btn, 0, 0)
                self._x11.XFlush(dpy)
                if idx + 1 < reps:
                    time.sleep(0.045)
            return True

    def move(self, env: dict, x: int, y: int, dwell_ms: int = 0) -> bool:
        with self._lock:
            dpy = self._get_display(env)
            if not dpy:
                return False
            self._xtst.XTestFakeMotionEvent(dpy, -1, int(x), int(y), 0)
            self._x11.XFlush(dpy)
        if dwell_ms > 0:
            time.sleep(min(dwell_ms, 3000) / 1000.0)
        return True

    def mouse_transition(self, env: dict, x: int, y: int, button: str, is_down: bool) -> bool:
        with self._lock:
            dpy = self._get_display(env)
            if not dpy:
                return False
            btn = 3 if button == "right" else (2 if button == "middle" else 1)
            self._xtst.XTestFakeMotionEvent(dpy, -1, int(x), int(y), 0)
            self._xtst.XTestFakeButtonEvent(dpy, btn, 1 if is_down else 0, 0)
            self._x11.XFlush(dpy)
            return True

    def drag_points(self, env: dict, points: list, button: str) -> bool:
        if len(points) < 2:
            return False
        with self._lock:
            dpy = self._get_display(env)
            if not dpy:
                return False
            btn = 3 if button == "right" else (2 if button == "middle" else 1)
            sx, sy = int(round(float(points[0]["x"]))), int(round(float(points[0]["y"])))
            self._xtst.XTestFakeMotionEvent(dpy, -1, sx, sy, 0)
            self._x11.XFlush(dpy)
            time.sleep(0.015)
            self._xtst.XTestFakeButtonEvent(dpy, btn, 1, 0)
            self._x11.XFlush(dpy)
            time.sleep(0.025)
            for idx in range(len(points) - 1):
                p0 = points[idx]
                p1 = points[idx + 1]
                x0, y0 = float(p0["x"]), float(p0["y"])
                x1, y1 = float(p1["x"]), float(p1["y"])
                substeps = 6 if len(points) == 2 else 3
                for s in range(1, substeps + 1):
                    mx = int(round(x0 + (x1 - x0) * (s / substeps)))
                    my = int(round(y0 + (y1 - y0) * (s / substeps)))
                    self._xtst.XTestFakeMotionEvent(dpy, -1, mx, my, 0)
                    self._x11.XFlush(dpy)
                    time.sleep(0.010)
            time.sleep(0.02)
            self._xtst.XTestFakeButtonEvent(dpy, btn, 0, 0)
            self._x11.XFlush(dpy)
            return True

    def drag(self, env: dict, sx: int, sy: int, ex: int, ey: int, button: str) -> bool:
        return self.drag_points(env, [{"x": sx, "y": sy}, {"x": ex, "y": ey}], button)

    def scroll(self, env: dict, x: int, y: int, dx: int, dy: int) -> bool:
        with self._lock:
            dpy = self._get_display(env)
            if not dpy:
                return False
            self._xtst.XTestFakeMotionEvent(dpy, -1, int(x), int(y), 0)
            if dy != 0:
                btn = 4 if dy > 0 else 5
                for _ in range(max(1, min(20, abs(dy)))):
                    self._xtst.XTestFakeButtonEvent(dpy, btn, 1, 0)
                    self._xtst.XTestFakeButtonEvent(dpy, btn, 0, 0)
            if dx != 0:
                btn = 6 if dx < 0 else 7
                for _ in range(max(1, min(20, abs(dx)))):
                    self._xtst.XTestFakeButtonEvent(dpy, btn, 1, 0)
                    self._xtst.XTestFakeButtonEvent(dpy, btn, 0, 0)
            self._x11.XFlush(dpy)
            return True

    def hotkey(self, env: dict, keys: list) -> bool:
        with self._lock:
            dpy = self._get_display(env)
            if not dpy:
                return False
            keycodes = []
            for k in keys:
                mapped = map_linux_key(str(k))
                ks = self._x11.XStringToKeysym(mapped.encode("utf-8"))
                if not ks:
                    return False
                kc = self._x11.XKeysymToKeycode(dpy, ks)
                if not kc:
                    return False
                keycodes.append(kc)
            for kc in keycodes:
                self._xtst.XTestFakeKeyEvent(dpy, kc, 1, 0)
            for kc in reversed(keycodes):
                self._xtst.XTestFakeKeyEvent(dpy, kc, 0, 0)
            self._x11.XFlush(dpy)
            return True

    def type_text(self, env: dict, text: str, press_enter: bool) -> bool:
        if any(ord(ch) > 127 for ch in text):
            return False
        with self._lock:
            dpy = self._get_display(env)
            if not dpy:
                return False
            shift_ks = self._x11.XStringToKeysym(b"Shift_L")
            shift_kc = self._x11.XKeysymToKeycode(dpy, shift_ks) if shift_ks else 0
            seq = []
            for ch in text:
                needs_shift = False
                if ch in self.SHIFT_CHARS:
                    ks_name = self.SHIFT_CHARS[ch]
                    needs_shift = True
                elif ch in self.UNSHIFT_CHARS:
                    ks_name = self.UNSHIFT_CHARS[ch]
                elif "A" <= ch <= "Z":
                    ks_name = ch
                    needs_shift = True
                elif ("a" <= ch <= "z") or ("0" <= ch <= "9"):
                    ks_name = ch
                else:
                    return False
                ks = self._x11.XStringToKeysym(ks_name.encode("utf-8"))
                kc = self._x11.XKeysymToKeycode(dpy, ks) if ks else 0
                if not kc or (needs_shift and not shift_kc):
                    return False
                seq.append((kc, needs_shift))
            if press_enter:
                ret_ks = self._x11.XStringToKeysym(b"Return")
                ret_kc = self._x11.XKeysymToKeycode(dpy, ret_ks) if ret_ks else 0
                if ret_kc:
                    seq.append((ret_kc, False))
            for kc, needs_shift in seq:
                if needs_shift:
                    self._xtst.XTestFakeKeyEvent(dpy, shift_kc, 1, 0)
                self._xtst.XTestFakeKeyEvent(dpy, kc, 1, 0)
                self._xtst.XTestFakeKeyEvent(dpy, kc, 0, 0)
                if needs_shift:
                    self._xtst.XTestFakeKeyEvent(dpy, shift_kc, 0, 0)
            self._x11.XFlush(dpy)
            return True


FAST_X11_INPUT = FastX11Input()


class FastUInputDriver:
    """Pure Python Linux /dev/uinput virtual keyboard + absolute pointer driver for Wayland."""

    EV_SYN = 0x00
    EV_KEY = 0x01
    EV_REL = 0x02
    EV_ABS = 0x03
    SYN_REPORT = 0x00
    REL_WHEEL = 0x08
    REL_HWHEEL = 0x06
    ABS_X = 0x00
    ABS_Y = 0x01
    BTN_LEFT = 0x110
    BTN_RIGHT = 0x111
    BTN_MIDDLE = 0x112
    UI_SET_EVBIT = 0x40045564
    UI_SET_KEYBIT = 0x40045565
    UI_SET_RELBIT = 0x40045566
    UI_SET_ABSBIT = 0x40045567
    UI_DEV_CREATE = 0x5501
    UI_DEV_DESTROY = 0x5502

    KEYMAP = {
        "escape": 1, "esc": 1, "1": 2, "2": 3, "3": 4, "4": 5, "5": 6, "6": 7,
        "7": 8, "8": 9, "9": 10, "0": 11, "-": 12, "=": 13, "backspace": 14,
        "tab": 15, "q": 16, "w": 17, "e": 18, "r": 19, "t": 20, "y": 21, "u": 22,
        "i": 23, "o": 24, "p": 25, "[": 26, "]": 27, "return": 28, "enter": 28,
        "ctrl": 29, "control": 29, "control_l": 29, "a": 30, "s": 31, "d": 32,
        "f": 33, "g": 34, "h": 35, "j": 36, "k": 37, "l": 38, ";": 39, "'": 40,
        "`": 41, "shift": 42, "shift_l": 42, "\\": 43, "z": 44, "x": 45, "c": 46,
        "v": 47, "b": 48, "n": 49, "m": 50, ",": 51, ".": 52, "/": 53,
        "alt": 56, "option": 56, "alt_l": 56, "space": 57, " ": 57,
        "f1": 59, "f2": 60, "f3": 61, "f4": 62, "f5": 63, "f6": 64,
        "f7": 65, "f8": 66, "f9": 67, "f10": 68, "f11": 87, "f12": 88,
        "home": 102, "up": 103, "arrowup": 103, "pageup": 104, "prior": 104,
        "left": 105, "arrowleft": 105, "right": 106, "arrowright": 106,
        "end": 107, "down": 108, "arrowdown": 108, "pagedown": 109, "next": 109,
        "delete": 111, "super": 125, "super_l": 125, "cmd": 125, "command": 125, "meta": 125,
    }
    SHIFTED = {
        "!": "1", "@": "2", "#": "3", "$": "4", "%": "5", "^": "6", "&": "7",
        "*": "8", "(": "9", ")": "0", "_": "-", "+": "=", "{": "[", "}": "]",
        "|": "\\", ":": ";", "\"": "'", "<": ",", ">": ".", "?": "/", "~": "`",
    }

    def __init__(self):
        self._lock = threading.Lock()
        self._fd = None
        self._ev_fmt = "qqHHi" if struct.calcsize("l") == 8 else "iiHHi"

    def _ensure_open(self) -> bool:
        if self._fd is not None:
            return True
        if fcntl is None or not has_uinput_access():
            return False
        try:
            fd = os.open("/dev/uinput", os.O_WRONLY | os.O_NONBLOCK)
            fcntl.ioctl(fd, self.UI_SET_EVBIT, self.EV_SYN)
            fcntl.ioctl(fd, self.UI_SET_EVBIT, self.EV_KEY)
            fcntl.ioctl(fd, self.UI_SET_EVBIT, self.EV_ABS)
            fcntl.ioctl(fd, self.UI_SET_EVBIT, self.EV_REL)
            fcntl.ioctl(fd, self.UI_SET_RELBIT, self.REL_WHEEL)
            fcntl.ioctl(fd, self.UI_SET_RELBIT, self.REL_HWHEEL)
            fcntl.ioctl(fd, self.UI_SET_ABSBIT, self.ABS_X)
            fcntl.ioctl(fd, self.UI_SET_ABSBIT, self.ABS_Y)
            for code in range(1, 128):
                fcntl.ioctl(fd, self.UI_SET_KEYBIT, code)
            for btn in (self.BTN_LEFT, self.BTN_RIGHT, self.BTN_MIDDLE):
                fcntl.ioctl(fd, self.UI_SET_KEYBIT, btn)
            name = b"Sherman St Virtual Input".ljust(80, b"\x00")
            absmax = [0] * 64
            absmin = [0] * 64
            absfuzz = [0] * 64
            absflat = [0] * 64
            absmax[self.ABS_X] = 65535
            absmax[self.ABS_Y] = 65535
            udev = struct.pack(
                "80sHHHHI64i64i64i64i",
                name, 0x03, 0x1234, 0x5678, 1, 0,
                *absmax, *absmin, *absfuzz, *absflat,
            )
            os.write(fd, udev)
            fcntl.ioctl(fd, self.UI_DEV_CREATE)
            time.sleep(0.08)
            self._fd = fd
            return True
        except Exception:
            return False

    def _emit(self, ev_type: int, code: int, value: int):
        os.write(self._fd, struct.pack(self._ev_fmt, 0, 0, ev_type, code, int(value)))

    def _syn(self):
        self._emit(self.EV_SYN, self.SYN_REPORT, 0)

    def _move_abs(self, x: int, y: int, w: int, h: int):
        ax = max(0, min(65535, int(round((x / max(1, w)) * 65535))))
        ay = max(0, min(65535, int(round((y / max(1, h)) * 65535))))
        self._emit(self.EV_ABS, self.ABS_X, ax)
        self._emit(self.EV_ABS, self.ABS_Y, ay)
        self._syn()

    def click(self, x: int, y: int, button: str, w: int, h: int) -> bool:
        with self._lock:
            if not self._ensure_open():
                return False
            btn = self.BTN_RIGHT if button == "right" else (self.BTN_MIDDLE if button == "middle" else self.BTN_LEFT)
            reps = 2 if button == "double" else 1
            self._move_abs(x, y, w, h)
            for idx in range(reps):
                self._emit(self.EV_KEY, btn, 1)
                self._syn()
                self._emit(self.EV_KEY, btn, 0)
                self._syn()
                if idx + 1 < reps:
                    time.sleep(0.05)
            return True

    def drag(self, sx: int, sy: int, ex: int, ey: int, button: str, w: int, h: int) -> bool:
        with self._lock:
            if not self._ensure_open():
                return False
            btn = self.BTN_RIGHT if button == "right" else (self.BTN_MIDDLE if button == "middle" else self.BTN_LEFT)
            self._move_abs(sx, sy, w, h)
            time.sleep(0.02)
            self._emit(self.EV_KEY, btn, 1)
            self._syn()
            time.sleep(0.03)
            steps = 8
            for step in range(1, steps + 1):
                mx = int(round(sx + (ex - sx) * (step / steps)))
                my = int(round(sy + (ey - sy) * (step / steps)))
                self._move_abs(mx, my, w, h)
                time.sleep(0.012)
            self._emit(self.EV_KEY, btn, 0)
            self._syn()
            return True

    def scroll(self, x: int, y: int, dx: int, dy: int, w: int, h: int) -> bool:
        with self._lock:
            if not self._ensure_open():
                return False
            self._move_abs(x, y, w, h)
            if dy != 0:
                self._emit(self.EV_REL, self.REL_WHEEL, max(-20, min(20, dy)))
            if dx != 0:
                self._emit(self.EV_REL, self.REL_HWHEEL, max(-20, min(20, dx)))
            self._syn()
            return True

    def type_text(self, text: str, press_enter: bool) -> bool:
        with self._lock:
            if not self._ensure_open():
                return False
            for ch in text:
                shift = False
                if ch == "\n":
                    code = 28
                elif ch == "\t":
                    code = 15
                elif ch in self.SHIFTED:
                    shift = True
                    code = self.KEYMAP[self.SHIFTED[ch]]
                elif "A" <= ch <= "Z":
                    shift = True
                    code = self.KEYMAP[ch.lower()]
                elif ch.lower() in self.KEYMAP:
                    code = self.KEYMAP[ch.lower()]
                else:
                    continue
                if shift:
                    self._emit(self.EV_KEY, 42, 1)
                    self._syn()
                self._emit(self.EV_KEY, code, 1)
                self._syn()
                self._emit(self.EV_KEY, code, 0)
                self._syn()
                if shift:
                    self._emit(self.EV_KEY, 42, 0)
                    self._syn()
            if press_enter:
                self._emit(self.EV_KEY, 28, 1)
                self._syn()
                self._emit(self.EV_KEY, 28, 0)
                self._syn()
            return True

    def hotkey(self, keys: list) -> bool:
        with self._lock:
            if not self._ensure_open():
                return False
            codes = []
            for k in keys:
                c = self.KEYMAP.get(str(k).strip().lower())
                if c is None:
                    return False
                codes.append(c)
            for c in codes:
                self._emit(self.EV_KEY, c, 1)
                self._syn()
            for c in reversed(codes):
                self._emit(self.EV_KEY, c, 0)
                self._syn()
            return True


FAST_UINPUT = FastUInputDriver()


class WaylandPortalSession:
    """Native GNOME/KDE Wayland RemoteDesktop + ScreenCast D-Bus portal client with restore_token."""

    PORTAL_BUS = "org.freedesktop.portal.Desktop"
    PORTAL_PATH = "/org/freedesktop/portal/desktop"
    RD_IFACE = "org.freedesktop.portal.RemoteDesktop"
    SC_IFACE = "org.freedesktop.portal.ScreenCast"
    REQ_IFACE = "org.freedesktop.portal.Request"

    KEYSYM_MAP = {
        "return": 0xFF0D, "enter": 0xFF0D, "tab": 0xFF09, "escape": 0xFF1B, "esc": 0xFF1B,
        "backspace": 0xFF08, "delete": 0xFFFF, "space": 0x0020, "home": 0xFF50, "end": 0xFF57,
        "left": 0xFF51, "up": 0xFF52, "right": 0xFF53, "down": 0xFF54,
        "pageup": 0xFF55, "prior": 0xFF55, "pagedown": 0xFF56, "next": 0xFF56,
        "shift": 0xFFE1, "shift_l": 0xFFE1, "ctrl": 0xFFE3, "control": 0xFFE3, "control_l": 0xFFE3,
        "alt": 0xFFE9, "alt_l": 0xFFE9, "option": 0xFFE9, "super": 0xFFEB, "super_l": 0xFFEB,
        "cmd": 0xFFEB, "command": 0xFFEB, "meta": 0xFFEB,
    }

    def __init__(self):
        self._lock = threading.Lock()
        self.is_active = False
        self.session_handle = None
        self.node_id = None
        self.pw_fd = None
        self.logical_size = (0, 0)
        self._bus = None
        self._last_error = None

    @staticmethod
    def token_path() -> str:
        return os.path.join(os.path.expanduser("~"), ".cache", "shermanst", "portal-restore-token.json")

    def has_saved_restore_token(self) -> bool:
        try:
            with open(self.token_path(), "r", encoding="utf-8") as fh:
                data = json.load(fh)
            return bool(isinstance(data, dict) and data.get("restore_token"))
        except Exception:
            return False

    def _load_restore_token(self):
        try:
            with open(self.token_path(), "r", encoding="utf-8") as fh:
                data = json.load(fh)
            if isinstance(data, dict) and isinstance(data.get("restore_token"), str) and data["restore_token"]:
                return data["restore_token"]
        except Exception:
            pass
        return None

    def _save_restore_token(self, token: str):
        if not token:
            return
        try:
            p = self.token_path()
            os.makedirs(os.path.dirname(p), mode=0o700, exist_ok=True)
            tmp = p + ".tmp"
            fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
            try:
                os.write(fd, json.dumps({"restore_token": token, "updated_at": time.time()}).encode("utf-8"))
            finally:
                os.close(fd)
            os.replace(tmp, p)
        except Exception:
            pass

    def close(self):
        with self._lock:
            self.is_active = False
            if self.pw_fd is not None:
                try:
                    os.close(self.pw_fd)
                except OSError:
                    pass
                self.pw_fd = None
            if self._bus is not None and self.session_handle:
                try:
                    from gi.repository import Gio
                    self._bus.call_sync(
                        self.PORTAL_BUS, self.session_handle, "org.freedesktop.portal.Session",
                        "Close", None, None, Gio.DBusCallFlags.NONE, 2000, None
                    )
                except Exception:
                    pass
            self.session_handle = None
            self.node_id = None

    def start(self, env: dict, timeout_seconds: float = 75.0) -> tuple:
        """Start or restore a GNOME/KDE RemoteDesktop + ScreenCast portal session."""
        with self._lock:
            if self.is_active and self.pw_fd is not None and self.node_id is not None:
                return True, "Wayland portal session already active."
        try:
            import gi
            gi.require_version("Gio", "2.0")
            from gi.repository import Gio, GLib
        except Exception as exc:
            return False, f"PORTAL_DEPS_MISSING: python3-gi (PyGObject) is required for Wayland Portal ({exc}). Click 'Setup Unattended Wayland' to install dependencies."

        dbus_addr = (env.get("DBUS_SESSION_BUS_ADDRESS") or os.environ.get("DBUS_SESSION_BUS_ADDRESS") or "").strip()
        if not dbus_addr:
            uid = os.getuid() if hasattr(os, "getuid") else 1000
            cand = f"/run/user/{uid}/bus"
            if os.path.exists(cand):
                dbus_addr = f"unix:path={cand}"
        if not dbus_addr:
            return False, "No active DBUS_SESSION_BUS_ADDRESS found for Wayland desktop session."

        try:
            bus = Gio.DBusConnection.new_for_address_sync(
                dbus_addr,
                Gio.DBusConnectionFlags.AUTHENTICATION_CLIENT | Gio.DBusConnectionFlags.MESSAGE_BUS_CONNECTION,
                None, None,
            )
        except Exception as exc:
            return False, f"Failed to connect to desktop D-Bus session ({exc})."

        sender_name = bus.get_unique_name().lstrip(":").replace(".", "_")

        def call_portal_request(iface: str, method: str, params_variant, wait_sec: float):
            token = f"shermanst_{int(time.time() * 1000)}_{os.getpid()}"
            expected_path = f"/org/freedesktop/portal/desktop/request/{sender_name}/{token}"
            result_box = {"done": False, "code": -1, "results": {}}
            loop = GLib.MainLoop()

            def _on_response(conn, sender, obj_path, interface_name, signal_name, parameters, user_data):
                code, results = parameters.unpack()
                result_box["code"] = int(code)
                result_box["results"] = results if isinstance(results, dict) else {}
                result_box["done"] = True
                loop.quit()

            sub_id = bus.signal_subscribe(
                self.PORTAL_BUS, self.REQ_IFACE, "Response", expected_path,
                None, Gio.DBusSignalFlags.NO_MATCH_RULE, _on_response, None
            )
            timeout_id = GLib.timeout_add(int(wait_sec * 1000), lambda: (loop.quit(), False)[1])
            try:
                bus.call_sync(
                    self.PORTAL_BUS, self.PORTAL_PATH, iface, method,
                    params_variant(token), None, Gio.DBusCallFlags.NONE, 10000, None
                )
                if not result_box["done"]:
                    loop.run()
            finally:
                GLib.source_remove(timeout_id)
                bus.signal_unsubscribe(sub_id)
            if not result_box["done"]:
                return -2, {"error": "Timed out waiting for Wayland portal response."}
            return result_box["code"], result_box["results"]

        try:
            sess_token = f"shermanst_sess_{int(time.time())}"
            code, res = call_portal_request(
                self.RD_IFACE, "CreateSession",
                lambda tok: GLib.Variant("(a{sv})", ({
                    "handle_token": GLib.Variant("s", tok),
                    "session_handle_token": GLib.Variant("s", sess_token),
                },)),
                10.0,
            )
            if code != 0 or not res.get("session_handle"):
                return False, f"Wayland RemoteDesktop.CreateSession failed (code={code})."
            session_handle = str(res["session_handle"])

            saved_token = self._load_restore_token()
            dev_opts = {
                "types": GLib.Variant("u", 3),
                "persist_mode": GLib.Variant("u", 2),
            }
            if saved_token:
                dev_opts["restore_token"] = GLib.Variant("s", saved_token)
            try:
                code, _ = call_portal_request(
                    self.RD_IFACE, "SelectDevices",
                    lambda tok: GLib.Variant("(oa{sv})", (session_handle, {**dev_opts, "handle_token": GLib.Variant("s", tok)})),
                    10.0,
                )
            except Exception as sel_exc:
                if "InvalidArgument" in str(sel_exc) or "persist" in str(sel_exc).lower():
                    code, _ = call_portal_request(
                        self.RD_IFACE, "SelectDevices",
                        lambda tok: GLib.Variant("(oa{sv})", (session_handle, {"types": GLib.Variant("u", 3), "handle_token": GLib.Variant("s", tok)})),
                        10.0,
                    )
                else:
                    raise
            if code != 0:
                return False, f"Wayland RemoteDesktop.SelectDevices failed (code={code})."

            # xdg-desktop-portal forbids persist_mode/restore_token on ScreenCast.SelectSources
            # when attached to a RemoteDesktop session (persistence is owned by SelectDevices).
            sc_opts = {
                "types": GLib.Variant("u", 1),
                "multiple": GLib.Variant("b", False),
                "cursor_mode": GLib.Variant("u", 2),
            }
            code, _ = call_portal_request(
                self.SC_IFACE, "SelectSources",
                lambda tok: GLib.Variant("(oa{sv})", (session_handle, {**sc_opts, "handle_token": GLib.Variant("s", tok)})),
                10.0,
            )
            if code != 0:
                return False, f"Wayland ScreenCast.SelectSources failed (code={code})."

            code, start_res = call_portal_request(
                self.RD_IFACE, "Start",
                lambda tok: GLib.Variant("(osa{sv})", (session_handle, "", {"handle_token": GLib.Variant("s", tok)})),
                timeout_seconds,
            )
            if code != 0:
                if code == 1:
                    return False, "Wayland portal consent dialog was cancelled on the remote desktop."
                return False, f"Wayland RemoteDesktop.Start failed (code={code}). Approve the Share Screen dialog on the Linux desktop."

            new_token = start_res.get("restore_token")
            if isinstance(new_token, str) and new_token:
                self._save_restore_token(new_token)

            streams = start_res.get("streams") or []
            if not streams:
                return False, "Wayland portal did not return any PipeWire monitor streams."
            node_id, stream_props = streams[0]
            node_id = int(node_id)
            size = stream_props.get("size") if isinstance(stream_props, dict) else None
            w = int(size[0]) if isinstance(size, (list, tuple)) and len(size) >= 2 else 0
            h = int(size[1]) if isinstance(size, (list, tuple)) and len(size) >= 2 else 0

            ret_variant, fd_list = bus.call_with_unix_fd_list_sync(
                self.PORTAL_BUS, self.PORTAL_PATH, self.SC_IFACE, "OpenPipeWireRemote",
                GLib.Variant("(oa{sv})", (session_handle, {})),
                None, Gio.DBusCallFlags.NONE, 10000, None, None
            )
            fd_idx = int(ret_variant.unpack()[0])
            pw_fd = os.dup(fd_list.get(fd_idx))
            os.set_inheritable(pw_fd, True)

            with self._lock:
                self._bus = bus
                self.session_handle = session_handle
                self.node_id = node_id
                self.pw_fd = pw_fd
                self.logical_size = (w, h)
                self.is_active = True
            return True, f"Connected Wayland Portal (PipeWire node {node_id}, {w}x{h})."
        except Exception as exc:
            return False, f"Wayland portal error: {exc}"

    def _notify(self, method: str, variant, flush: bool = False):
        with self._lock:
            if not self.is_active or self._bus is None or not self.session_handle:
                return False
            bus = self._bus
        try:
            from gi.repository import Gio
            bus.call(
                self.PORTAL_BUS, self.PORTAL_PATH, self.RD_IFACE, method,
                variant, None, Gio.DBusCallFlags.NONE, -1, None, None, None
            )
            if flush:
                bus.flush_sync(None)
            return True
        except Exception:
            return False

    def _flush(self):
        with self._lock:
            bus = self._bus
        if bus is not None:
            try:
                bus.flush_sync(None)
            except Exception:
                pass

    def click(self, x: int, y: int, button: str) -> bool:
        try:
            from gi.repository import GLib
        except Exception:
            return False
        btn = 0x111 if button == "right" else (0x112 if button == "middle" else 0x110)
        reps = 2 if button == "double" else 1
        if not self._notify("NotifyPointerMotionAbsolute", GLib.Variant("(oa{sv}udd)", (self.session_handle, {}, int(self.node_id or 0), float(x), float(y)))):
            return False
        for idx in range(reps):
            self._notify("NotifyPointerButton", GLib.Variant("(oa{sv}iu)", (self.session_handle, {}, btn, 1)))
            self._notify("NotifyPointerButton", GLib.Variant("(oa{sv}iu)", (self.session_handle, {}, btn, 0)), flush=True)
            if idx + 1 < reps:
                time.sleep(0.04)
        return True

    def drag(self, sx: int, sy: int, ex: int, ey: int, button: str) -> bool:
        try:
            from gi.repository import GLib
        except Exception:
            return False
        btn = 0x111 if button == "right" else (0x112 if button == "middle" else 0x110)
        nid = int(self.node_id or 0)
        if not self._notify("NotifyPointerMotionAbsolute", GLib.Variant("(oa{sv}udd)", (self.session_handle, {}, nid, float(sx), float(sy)))):
            return False
        self._notify("NotifyPointerButton", GLib.Variant("(oa{sv}iu)", (self.session_handle, {}, btn, 1)), flush=True)
        time.sleep(0.02)
        steps = 8
        for step in range(1, steps + 1):
            mx = sx + (ex - sx) * (step / steps)
            my = sy + (ey - sy) * (step / steps)
            self._notify("NotifyPointerMotionAbsolute", GLib.Variant("(oa{sv}udd)", (self.session_handle, {}, nid, float(mx), float(my))), flush=True)
            time.sleep(0.008)
        self._notify("NotifyPointerButton", GLib.Variant("(oa{sv}iu)", (self.session_handle, {}, btn, 0)), flush=True)
        return True

    def scroll(self, x: int, y: int, dx: int, dy: int) -> bool:
        try:
            from gi.repository import GLib
        except Exception:
            return False
        nid = int(self.node_id or 0)
        self._notify("NotifyPointerMotionAbsolute", GLib.Variant("(oa{sv}udd)", (self.session_handle, {}, nid, float(x), float(y))))
        if dy != 0:
            self._notify("NotifyPointerAxisDiscrete", GLib.Variant("(oa{sv}ui)", (self.session_handle, {}, 0, int(-dy))))
        if dx != 0:
            self._notify("NotifyPointerAxisDiscrete", GLib.Variant("(oa{sv}ui)", (self.session_handle, {}, 1, int(dx))))
        self._flush()
        return True

    def type_text(self, text: str, press_enter: bool) -> bool:
        try:
            from gi.repository import GLib
        except Exception:
            return False
        for ch in text:
            ks = 0xFF0D if ch == "\n" else (0xFF09 if ch == "\t" else (ord(ch) if ord(ch) < 0x100 else (0x01000000 | ord(ch))))
            self._notify("NotifyKeyboardKeysym", GLib.Variant("(oa{sv}iu)", (self.session_handle, {}, ks, 1)))
            self._notify("NotifyKeyboardKeysym", GLib.Variant("(oa{sv}iu)", (self.session_handle, {}, ks, 0)))
        if press_enter:
            self._notify("NotifyKeyboardKeysym", GLib.Variant("(oa{sv}iu)", (self.session_handle, {}, 0xFF0D, 1)))
            self._notify("NotifyKeyboardKeysym", GLib.Variant("(oa{sv}iu)", (self.session_handle, {}, 0xFF0D, 0)))
        self._flush()
        return True

    def hotkey(self, keys: list) -> bool:
        try:
            from gi.repository import GLib
        except Exception:
            return False
        syms = []
        for k in keys:
            low = str(k).strip().lower()
            if low in self.KEYSYM_MAP:
                syms.append(self.KEYSYM_MAP[low])
            elif len(low) == 1:
                syms.append(ord(low))
            else:
                return False
        for ks in syms:
            self._notify("NotifyKeyboardKeysym", GLib.Variant("(oa{sv}iu)", (self.session_handle, {}, ks, 1)))
        for ks in reversed(syms):
            self._notify("NotifyKeyboardKeysym", GLib.Variant("(oa{sv}iu)", (self.session_handle, {}, ks, 0)))
        self._flush()
        return True


WAYLAND_PORTAL_SESSION = WaylandPortalSession()


class LiveVideoStreamer:
    """Pushes continuous binary KIND_VIDEO_FRAME (0x20) MJPEG frames over FrameTransport."""

    def __init__(self, session):
        self.session = session
        self._lock = threading.Lock()
        self._stop_event = threading.Event()
        self._thread = None
        self._proc = None
        self._seq = 0
        self.latest_frame = None  # (logical_w, logical_h, jpeg_bytes, monotonic_ts)

    def start(self, fps: int = 10, max_width: int = 1280, quality: int = 75) -> tuple:
        self.stop()
        ctx = self.session.current_display_context()
        gate_err = check_display_context_usable(ctx)
        if gate_err:
            return False, gate_err
        fps = max(1, min(30, int(fps or 10)))
        max_width = max(320, min(3840, int(max_width or 1280)))
        quality = max(30, min(95, int(quality or 75)))
        self._stop_event.clear()
        self._thread = threading.Thread(
            target=self._run_loop,
            args=(ctx, fps, max_width, quality),
            daemon=True,
        )
        self._thread.start()
        return True, f"Live video stream started ({ctx['display_backend']}, {fps} fps)."

    def stop(self):
        self._stop_event.set()
        with self._lock:
            proc = self._proc
            self._proc = None
        if proc is not None:
            try:
                proc.terminate()
                proc.wait(timeout=1.0)
            except Exception:
                try:
                    proc.kill()
                except Exception:
                    pass
        t = self._thread
        self._thread = None
        if t is not None and t.is_alive() and t is not threading.current_thread():
            t.join(timeout=1.5)

    def _emit_jpeg(self, logical_w: int, logical_h: int, jpeg_bytes: bytes, last_digest_box: list, min_interval: float = 0.04):
        if not jpeg_bytes or len(jpeg_bytes) > (MAX_PAYLOAD_BYTES - 8):
            return True
        now = time.monotonic()
        self.latest_frame = (logical_w, logical_h, jpeg_bytes, now)
        if (now - last_digest_box[2]) < min_interval:
            return True
        digest = hashlib.blake2b(jpeg_bytes, digest_size=8).digest()
        if digest == last_digest_box[0] and (now - last_digest_box[1]) < 3.0:
            return True
        last_digest_box[0] = digest
        last_digest_box[1] = now
        last_digest_box[2] = now
        self._seq = (self._seq + 1) & 0xFFFFFFFF
        header = struct.pack(">HHI", max(1, min(65535, int(logical_w))), max(1, min(65535, int(logical_h))), self._seq)
        return self.session.transport.send_raw(KIND_VIDEO_FRAME, 0, header + jpeg_bytes)

    def _stream_mjpeg_pipe(self, cmd: list, env: dict, logical_w: int, logical_h: int, pass_fds=(), fps: int = 20):
        proc = subprocess.Popen(
            cmd,
            env=env,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            pass_fds=pass_fds,
        )
        with self._lock:
            self._proc = proc
        buf = bytearray()
        last_digest = [None, 0.0, 0.0]
        min_interval = 1.0 / max(1, min(30, int(fps or 20)))
        try:
            out_fd = proc.stdout.fileno()
            while not self._stop_event.is_set():
                r, _, _ = select.select([out_fd], [], [], 0.25)
                if not r:
                    if proc.poll() is not None:
                        break
                    continue
                chunk = os.read(out_fd, 262144)
                if not chunk:
                    break
                buf.extend(chunk)
                latest_complete = None
                while True:
                    soi = buf.find(b"\xff\xd8")
                    if soi < 0:
                        if len(buf) > 4:
                            del buf[:-2]
                        break
                    if soi > 0:
                        del buf[:soi]
                    eoi = buf.find(b"\xff\xd9", 2)
                    if eoi < 0:
                        if len(buf) > 2_097_152:
                            buf.clear()
                        break
                    latest_complete = bytes(buf[: eoi + 2])
                    del buf[: eoi + 2]
                if latest_complete is not None:
                    if not self._emit_jpeg(logical_w, logical_h, latest_complete, last_digest, min_interval=min_interval):
                        self._stop_event.set()
                        return
        finally:
            try:
                proc.terminate()
                proc.wait(timeout=0.5)
            except Exception:
                try:
                    proc.kill()
                except Exception:
                    pass
            with self._lock:
                if self._proc is proc:
                    self._proc = None

    def _run_loop(self, ctx: dict, fps: int, max_width: int, quality: int):
        env = ctx["env"]
        logical_w = int(ctx["width"] or 1440)
        logical_h = int(ctx["height"] or 900)
        backend = ctx["display_backend"]
        search_path = env.get("PATH") or DEFAULT_PATH
        ffmpeg_bin = shutil.which("ffmpeg", path=search_path)
        gst_bin = shutil.which("gst-launch-1.0", path=search_path)
        q_ffmpeg = str(max(2, min(18, int(round((100 - quality) / 4.5)) + 2)))

        if backend == "wayland_portal" and WAYLAND_PORTAL_SESSION.is_active and gst_bin and WAYLAND_PORTAL_SESSION.pw_fd is not None:
            pw_fd = WAYLAND_PORTAL_SESSION.pw_fd
            node_id = WAYLAND_PORTAL_SESSION.node_id
            cmd = [
                gst_bin, "-q",
                "pipewiresrc", f"fd={pw_fd}", f"path={node_id}", "do-timestamp=true", "always-copy=true",
                "!", "queue", "max-size-buffers=1", "leaky=downstream",
                "!", "videoconvert", "n-threads=2",
            ]
            if logical_w > max_width and logical_h > 0:
                target_h = max(2, int(round(logical_h * (max_width / float(logical_w)))) & ~1)
                cmd.extend([
                    "!", "videoscale", "method=bilinear", "add-borders=false",
                    "!", f"video/x-raw,width={max_width},height={target_h}",
                ])
            cmd.extend([
                "!", "jpegenc", f"quality={quality}", "idct-method=fastest",
                "!", "fdsink", "fd=1", "sync=false",
            ])
            self._stream_mjpeg_pipe(cmd, env, logical_w, logical_h, pass_fds=(pw_fd,), fps=fps)
            return

        if backend == "wayland_portal" and ffmpeg_bin and has_kmsgrab_access(env):
            cmd = [
                ffmpeg_bin, "-hide_banner", "-loglevel", "error",
                "-fflags", "nobuffer", "-flags", "low_delay",
                "-f", "kmsgrab", "-framerate", str(fps), "-i", "-",
                "-vf", f"hwdownload,format=bgr0,scale=w='min(iw,{max_width})':h=-2:flags=fast_bilinear",
                "-f", "image2pipe", "-vcodec", "mjpeg", "-q:v", q_ffmpeg, "-",
            ]
            self._stream_mjpeg_pipe(cmd, env, logical_w, logical_h, fps=fps)
            return

        if backend in ("x11", "virtual_x11") and ffmpeg_bin:
            disp = env.get("DISPLAY") or ":0"
            cmd = [
                ffmpeg_bin, "-hide_banner", "-loglevel", "error",
                "-fflags", "nobuffer", "-flags", "low_delay",
                "-f", "x11grab", "-draw_mouse", "1",
                "-framerate", str(fps),
                "-video_size", f"{logical_w}x{logical_h}",
                "-i", f"{disp}+0,0",
                "-vf", f"scale=w='min(iw,{max_width})':h=-2:flags=fast_bilinear",
                "-f", "image2pipe", "-vcodec", "mjpeg", "-q:v", q_ffmpeg, "-",
            ]
            self._stream_mjpeg_pipe(cmd, env, logical_w, logical_h, fps=fps)
            return

        # Fast fallback loop using scrot/grim without JSON/base64 overhead
        scrot_bin = shutil.which("scrot", path=search_path)
        grim_bin = shutil.which("grim", path=search_path)
        convert_bin = shutil.which("convert", path=search_path)
        interval = max(0.25, 1.0 / min(fps, 4))
        last_digest = [None, 0.0, 0.0]
        with tempfile.TemporaryDirectory() as tmpdir:
            raw_path = os.path.join(tmpdir, "frame.jpg")
            rot_path = os.path.join(tmpdir, "frame_rot.jpg")
            scaled_path = os.path.join(tmpdir, "scaled.jpg")
            out_name = ctx.get("output_name")
            while not self._stop_event.is_set():
                t0 = time.monotonic()
                ok = False
                emit_lw, emit_lh = logical_w, logical_h
                try:
                    if backend == "wayland_wlroots" and grim_bin:
                        gcmd = [grim_bin, "-t", "jpeg", "-q", str(quality)]
                        if out_name:
                            gcmd.extend(["-o", str(out_name)])
                        gcmd.append(raw_path)
                        p = subprocess.run(gcmd, env=env, capture_output=True, timeout=4)
                        if p.returncode != 0 and out_name:
                            p = subprocess.run([grim_bin, "-t", "jpeg", "-q", str(quality), raw_path], env=env, capture_output=True, timeout=4)
                        ok = (p.returncode == 0 and os.path.exists(raw_path))
                    elif scrot_bin:
                        p = subprocess.run([scrot_bin, "-o", "-z", "-q", str(quality), raw_path], env=env, capture_output=True, timeout=4)
                        ok = (p.returncode == 0 and os.path.exists(raw_path))
                    if ok:
                        out_p = raw_path
                        if backend == "wayland_wlroots":
                            out_p, emit_lw, emit_lh = normalize_wayland_image_if_needed(raw_path, rot_path, env, convert_bin, ctx)
                        if convert_bin and emit_lw > max_width:
                            cp = subprocess.run([convert_bin, out_p, "-resize", f"{max_width}x>", "-quality", str(quality), scaled_path], env=env, capture_output=True, timeout=4)
                            if cp.returncode == 0 and os.path.exists(scaled_path):
                                out_p = scaled_path
                        with open(out_p, "rb") as fh:
                            data = fh.read()
                        if not self._emit_jpeg(emit_lw, emit_lh, data, last_digest):
                            break
                except Exception:
                    pass
                elapsed = time.monotonic() - t0
                if elapsed < interval:
                    self._stop_event.wait(interval - elapsed)


# MARK: - Agent Session & Handlers


class AgentSession:
    def __init__(self, pinned_fs: PinnedRootFS, transport: FrameTransport):
        self.pinned_fs = pinned_fs
        self.transport = transport
        self.cwd = pinned_fs.root_path
        self.lock = threading.Lock()
        self.active_procs = {}
        self.canceled_ops = set()
        self.uploads = {}
        self.streamer = LiveVideoStreamer(self)
        live_virtual = VIRTUAL_DISPLAY_MANAGER.load_live_state()
        if live_virtual is not None and int(live_virtual.get("version") or 1) < VIRTUAL_DISPLAY_MANAGER.CURRENT_VERSION:
            upgraded, _ = VIRTUAL_DISPLAY_MANAGER.ensure_virtual(
                width=int(live_virtual.get("width") or 1440),
                height=int(live_virtual.get("height") or 900),
            )
            live_virtual = upgraded
            invalidate_display_context_cache()
        self.active_mode = "virtual" if live_virtual is not None else "existing"

    def current_display_context(self) -> dict:
        return resolve_display_context(self.active_mode)

    def build_hello_metadata(self) -> dict:
        ctx = self.current_display_context()
        env = ctx["env"]
        has_display = ctx["has_display"]
        backend = ctx["display_backend"]
        gui_ready = has_display and has_gui_input_tools(env, backend)
        capture_ready = has_display and has_screen_capture_tools(env, backend)
        clip_ready = has_display and has_clipboard_tools(env, backend)
        search_path = env.get("PATH") or DEFAULT_PATH
        ydotool_bin = shutil.which("ydotool", path=search_path)
        wtype_bin = shutil.which("wtype", path=search_path)
        ydotoold_up = is_ydotoold_running(env)
        wayland_pointer_ready = (backend != "wayland_wlroots") or has_uinput_access() or (ydotool_bin is not None and ydotoold_up)
        meta = {
            "status": "ready",
            "protocol_version": 2,
            "agent_sha256": AGENT_SHA256,
            "platform": platform.system().lower(),
            "os": read_os_pretty_name(),
            "os_version": read_os_pretty_name(),
            "arch": platform.machine(),
            "hostname": socket.gethostname(),
            "mac_address": read_primary_mac_address(),
            "pinned_root_realpath": self.pinned_fs.root_path,
            "cwd": self.cwd,
            "has_display": has_display,
            "logical_width": ctx["width"],
            "logical_height": ctx["height"],
            "rotation_degrees": int(ctx.get("rotation_degrees") or 0),
            "display_backend": backend,
            "display_state": ctx["display_state"],
            "active_desktop_mode": ctx["active_desktop_mode"],
            "virtual_desktop_available": ctx["virtual_desktop_available"],
            "ydotoold_running": ydotoold_up,
            "wtype_available": wtype_bin is not None,
            "wayland_pointer_ready": wayland_pointer_ready,
            "accessibility_granted": gui_ready,
            "screen_recording_granted": capture_ready,
            "guest_pid": os.getpid(),
            "capabilities": {
                "terminal": True,
                "files": True,
                "screen": capture_ready,
                "gui": gui_ready,
                "app_open": has_display,
                "clipboard": clip_ready,
            },
        }
        if ctx["display_state_detail"]:
            meta["display_state_detail"] = ctx["display_state_detail"]
        return meta

    def handle_cancel(self, payload_bytes: bytes):
        try:
            obj = json.loads(payload_bytes.decode("utf-8"))
        except Exception:
            return
        op_id = str(obj.get("operation_id") or "")
        if not op_id:
            return
        with self.lock:
            self.canceled_ops.add(op_id)
            proc = self.active_procs.get(op_id)
        if proc is None:
            return
        try:
            pgid = os.getpgid(proc.pid)
        except OSError:
            pgid = None
        for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGKILL):
            if proc.poll() is not None:
                break
            try:
                if pgid is not None:
                    os.killpg(pgid, sig)
                else:
                    proc.send_signal(sig)
            except OSError:
                break
            time.sleep(0.15)

    def handle_file_chunk(self, stream_id: int, chunk: bytes):
        with self.lock:
            transfer = self.uploads.get(stream_id)
        if transfer is None:
            return
        if transfer.received_bytes + len(chunk) > transfer.expected_size:
            with self.lock:
                self.uploads.pop(stream_id, None)
            transfer.abort()
            self.transport.send_json(
                KIND_FILE_ACK,
                {
                    "transfer_id": transfer.transfer_id,
                    "stream_id": stream_id,
                    "acked_offset": transfer.received_bytes,
                    "committed": False,
                    "error_message": "UPLOAD_SIZE_OVERFLOW",
                },
                stream_id=stream_id,
            )
            return
        if chunk:
            mv = memoryview(chunk)
            written = 0
            while written < len(chunk):
                n = os.write(transfer.tmp_fd, mv[written:])
                if n <= 0:
                    raise OSError("short write during fileChunk")
                written += n
            transfer.hasher.update(chunk)
            transfer.received_bytes += len(chunk)
            transfer.chunks_since_ack += 1

        if transfer.received_bytes == transfer.expected_size:
            with self.lock:
                self.uploads.pop(stream_id, None)
            ok, actual_sha, err = transfer.commit()
            self.transport.send_json(
                KIND_FILE_ACK,
                {
                    "transfer_id": transfer.transfer_id,
                    "stream_id": stream_id,
                    "acked_offset": transfer.received_bytes,
                    "total_bytes": transfer.expected_size,
                    "sha256": actual_sha,
                    "committed": ok,
                    "error_message": err,
                },
                stream_id=stream_id,
            )
        elif transfer.chunks_since_ack >= 8:
            transfer.chunks_since_ack = 0
            self.transport.send_json(
                KIND_FILE_ACK,
                {
                    "transfer_id": transfer.transfer_id,
                    "stream_id": stream_id,
                    "acked_offset": transfer.received_bytes,
                    "committed": False,
                },
                stream_id=stream_id,
            )

    def handle_request(self, stream_id: int, req: dict):
        req_id = str(req.get("id") or "")
        method = str(req.get("method") or "")
        args = req.get("arguments") or {}
        if not isinstance(args, dict):
            args = {}

        if method in ("ping", "status", "hello"):
            resp = make_result(req_id, ok=True, text="ready", metadata=self.build_hello_metadata())
        elif method == "telemetry.snapshot":
            resp = make_result(
                req_id,
                ok=True,
                text="telemetry",
                metadata=read_telemetry_snapshot(self.pinned_fs, self.cwd, self.active_mode),
            )
        elif method == "display.ensure_virtual":
            resp = self._handle_display_ensure_virtual(req_id, args)
        elif method == "display.stop_virtual":
            resp = self._handle_display_stop_virtual(req_id)
        elif method == "display.set_mode":
            resp = self._handle_display_set_mode(req_id, args)
        elif method == "display.wake":
            resp = self._handle_display_wake(req_id, args)
        elif method == "terminal.run":
            resp = self._handle_terminal_run(req_id, stream_id, args)
        elif method == "file.list":
            try:
                rel = str(args.get("path") or ".")
                res = self.pinned_fs.list_dir(rel)
                resp = make_result(req_id, ok=True, text=json.dumps(res), metadata=res)
            except PinnedRootError as exc:
                resp = make_result(req_id, ok=False, error=str(exc))
        elif method == "file.read":
            try:
                rel = str(args.get("path") or "")
                if "offset" in args or "length" in args:
                    offset = int(args.get("offset") or 0)
                    length = int(args.get("length") or 1_048_576)
                    res = self.pinned_fs.read_file_chunk(rel, offset=offset, length=length)
                else:
                    res = self.pinned_fs.read_file(rel, max_bytes=4 * 1_048_576)
                resp = make_result(req_id, ok=True, text=res["content_base64"], metadata=res)
            except PinnedRootError as exc:
                resp = make_result(req_id, ok=False, error=str(exc))
        elif method == "file.write":
            try:
                rel = str(args.get("path") or "")
                mode = str(args.get("mode") or "overwrite")
                if "content_base64" in args:
                    raw = base64.b64decode(str(args.get("content_base64") or ""))
                else:
                    content = args.get("content")
                    if not isinstance(content, str):
                        raise PinnedRootError("file.write requires UTF-8 string content.")
                    raw = content.encode("utf-8")
                res = self.pinned_fs.write_file_mode(rel, raw, mode=mode)
                resp = make_result(req_id, ok=True, text=json.dumps(res), metadata=res)
            except PinnedRootError as exc:
                resp = make_result(req_id, ok=False, error=str(exc))
        elif method == "file.stat":
            try:
                rel = str(args.get("path") or ".")
                inc = bool(args.get("include_sha256", False))
                res = self.pinned_fs.stat_entry(rel, include_sha256=inc)
                resp = make_result(req_id, ok=True, text=json.dumps(res), metadata=res)
            except PinnedRootError as exc:
                resp = make_result(req_id, ok=False, error=str(exc))
        elif method == "file.mkdir":
            try:
                rel = str(args.get("path") or "")
                rec = bool(args.get("recursive", True))
                res = self.pinned_fs.make_dir(rel, recursive=rec)
                resp = make_result(req_id, ok=True, text=json.dumps(res), metadata=res)
            except PinnedRootError as exc:
                resp = make_result(req_id, ok=False, error=str(exc))
        elif method == "file.copy":
            try:
                res = self.pinned_fs.copy_file(str(args.get("source_path") or ""), str(args.get("destination_path") or ""), overwrite=bool(args.get("overwrite", False)))
                resp = make_result(req_id, ok=True, text=json.dumps(res), metadata=res)
            except PinnedRootError as exc:
                resp = make_result(req_id, ok=False, error=str(exc))
        elif method == "file.rename":
            try:
                res = self.pinned_fs.rename_entry(str(args.get("source_path") or ""), str(args.get("destination_path") or ""), overwrite=bool(args.get("overwrite", False)))
                resp = make_result(req_id, ok=True, text=json.dumps(res), metadata=res)
            except PinnedRootError as exc:
                resp = make_result(req_id, ok=False, error=str(exc))
        elif method == "file.edit":
            try:
                res = self.pinned_fs.edit_file(str(args.get("path") or ""), args)
                resp = make_result(req_id, ok=True, text=json.dumps(res), metadata=res)
            except PinnedRootError as exc:
                resp = make_result(req_id, ok=False, error=str(exc))
        elif method == "file.search":
            try:
                res = self.pinned_fs.search_entries(str(args.get("path") or "."), str(args.get("pattern") or "*"), max_results=int(args.get("max_results") or 100), max_depth=int(args.get("max_depth") or 8))
                resp = make_result(req_id, ok=True, text=json.dumps(res), metadata=res)
            except PinnedRootError as exc:
                resp = make_result(req_id, ok=False, error=str(exc))
        elif method == "file.grep":
            try:
                res = self.pinned_fs.grep_entries(
                    str(args.get("path") or "."),
                    str(args.get("query") or ""),
                    is_regex=bool(args.get("is_regex", False)),
                    case_insensitive=bool(args.get("case_insensitive", True)),
                    file_pattern=args.get("file_pattern"),
                    max_matches=int(args.get("max_matches") or 100),
                )
                resp = make_result(req_id, ok=True, text=json.dumps(res), metadata=res)
            except PinnedRootError as exc:
                resp = make_result(req_id, ok=False, error=str(exc))
        elif method == "bridge.pack_archive":
            try:
                res = self.pinned_fs.pack_archive(str(args.get("target_path") or "."), list(args.get("exclude_patterns") or []), int(args.get("max_total_bytes") or MAX_BRIDGE_BYTES))
                resp = make_result(req_id, ok=True, text=res["archive_path"], metadata=res)
            except PinnedRootError as exc:
                resp = make_result(req_id, ok=False, error=str(exc))
        elif method == "bridge.extract_archive":
            try:
                res = self.pinned_fs.extract_archive(str(args.get("archive_path") or ""), str(args.get("target_path") or "."))
                resp = make_result(req_id, ok=True, text=json.dumps(res), metadata=res)
            except PinnedRootError as exc:
                resp = make_result(req_id, ok=False, error=str(exc))
        elif method == "file.move_to_trash":
            try:
                rel = str(args.get("path") or "")
                res = self.pinned_fs.move_to_trash(rel)
                resp = make_result(req_id, ok=True, text=json.dumps(res), metadata=res)
            except PinnedRootError as exc:
                resp = make_result(req_id, ok=False, error=str(exc))
        elif method == "file.permanent_delete":
            resp = make_result(
                req_id,
                ok=False,
                error="file.permanent_delete is disabled in Sherman St. Use file.move_to_trash instead.",
            )
        elif method == "bridge.begin_upload":
            resp = self._handle_begin_upload(req_id, stream_id, args)
        elif method == "bridge.begin_download":
            resp = self._handle_begin_download(req_id, stream_id, args)
        elif method == "clipboard.get":
            resp = handle_clipboard_get(req_id, self.current_display_context())
        elif method == "clipboard.set":
            resp = handle_clipboard_set(req_id, args, self.current_display_context())
        elif method == "screen.capture":
            resp = handle_screen_capture(req_id, args, self.current_display_context(), streamer=self.streamer)
        elif method == "screen.stream_start":
            ok, msg = self.streamer.start(
                fps=int(args.get("fps") or 10),
                max_width=int(args.get("max_width") or 1280),
                quality=int(args.get("quality") or 75),
            )
            resp = make_result(req_id, ok=ok, text=msg if ok else "", error=None if ok else msg, metadata=self.build_hello_metadata())
        elif method == "screen.stream_stop":
            self.streamer.stop()
            resp = make_result(req_id, ok=True, text="Live video stream stopped.")
        elif method == "wayland.start_portal":
            resp = self._handle_wayland_start_portal(req_id, args)
        elif method == "wayland.setup_unattended":
            resp = self._handle_wayland_setup_unattended(req_id, args)
        elif method == "wayland.install_ydotool":
            resp = self._handle_wayland_install_ydotool(req_id, args)
        elif method == "wayland.install_wtype":
            resp = self._handle_wayland_install_wtype(req_id, args)
        elif method == "gui.inspect_target":
            ctx = self.current_display_context()
            gate_err = check_display_context_usable(ctx)
            if gate_err:
                resp = make_result(req_id, ok=False, error=gate_err)
            else:
                meta = inspect_x11_target(ctx["env"], args.get("x"), args.get("y"))
                resp = make_result(req_id, ok=True, text=meta.get("target_app") or "", metadata=meta)
        elif method in ("gui.click", "gui.drag", "gui.type", "gui.hotkey", "gui.scroll", "gui.move", "gui.mouse_down", "gui.mouse_up", "gui.key_down", "gui.key_up", "gui.cursor"):
            resp = handle_gui_action(req_id, method, args, self.current_display_context())
        elif method == "app.open":
            resp = handle_app_open(req_id, args, self.current_display_context())
        elif method == "app.list":
            resp = handle_app_list(req_id, args, self.current_display_context())
        elif method == "app.quit":
            resp = handle_app_quit(req_id, args, self.current_display_context())
        elif method in ("window.list", "window.focus", "window.move", "window.resize", "window.minimize"):
            resp = handle_window_method(req_id, method, args, self.current_display_context())
        elif method in ("gui.inspect", "gui.click_element", "gui.type_element"):
            resp = handle_atspi_method(req_id, method, args, self.current_display_context())
        elif method == "windows.registry_read":
            resp = make_result(req_id, ok=False, error="UNSUPPORTED_ON_TARGET: windows.registry_read is only supported on Windows targets.")
        elif method == "gui.install_tools":
            resp = self._handle_gui_install_tools(req_id, args)
        else:
            resp = make_result(req_id, ok=False, error=f"Unknown method: {method}")

        self.transport.send_json(KIND_RPC_RESPONSE, resp, stream_id=stream_id)

    def _handle_display_ensure_virtual(self, req_id: str, args: dict) -> dict:
        self.streamer.stop()
        width = int(args.get("width") or 1440)
        height = int(args.get("height") or 900)
        live, err = VIRTUAL_DISPLAY_MANAGER.ensure_virtual(width=width, height=height)
        invalidate_display_context_cache()
        if err:
            return make_result(req_id, ok=False, error=err, metadata=self.build_hello_metadata())
        self.active_mode = "virtual"
        return make_result(
            req_id,
            ok=True,
            text=f"Virtual Linux Desktop active on {live['display']} ({live['width']}x{live['height']}).",
            metadata=self.build_hello_metadata(),
        )

    def _handle_display_stop_virtual(self, req_id: str) -> dict:
        self.streamer.stop()
        stopped = VIRTUAL_DISPLAY_MANAGER.stop_virtual()
        self.active_mode = "existing"
        invalidate_display_context_cache()
        return make_result(
            req_id,
            ok=True,
            text="Stopped managed Virtual Linux Desktop." if stopped else "No managed Virtual Linux Desktop was running.",
            metadata=self.build_hello_metadata(),
        )

    def _handle_display_set_mode(self, req_id: str, args: dict) -> dict:
        self.streamer.stop()
        mode = str(args.get("mode") or "").strip().lower()
        if mode not in ("virtual", "existing"):
            return make_result(req_id, ok=False, error=f"Invalid display mode '{mode}'. Expected 'virtual' or 'existing'.", metadata=self.build_hello_metadata())
        if mode == "virtual":
            return self._handle_display_ensure_virtual(req_id, args)
        self.active_mode = "existing"
        invalidate_display_context_cache()
        return make_result(req_id, ok=True, text="Switched to Existing Desktop mode.", metadata=self.build_hello_metadata())

    def _handle_wayland_start_portal(self, req_id: str, args: dict) -> dict:
        self.streamer.stop()
        self.active_mode = "existing"
        invalidate_display_context_cache()
        ctx = self.current_display_context()
        timeout_sec = float(args.get("timeout_seconds") or 75.0)
        ok, msg = WAYLAND_PORTAL_SESSION.start(ctx["env"], timeout_seconds=timeout_sec)
        invalidate_display_context_cache()
        if ok:
            return make_result(req_id, ok=True, text=msg, metadata=self.build_hello_metadata())
        return make_result(req_id, ok=False, error=msg, metadata=self.build_hello_metadata())

    def _handle_wayland_setup_unattended(self, req_id: str, args: dict) -> dict:
        env = ensure_standard_path(os.environ.copy())
        search_path = env.get("PATH") or DEFAULT_PATH
        user_name = os.environ.get("USER") or ""
        if not user_name:
            try:
                import pwd
                user_name = pwd.getpwuid(os.getuid()).pw_name
            except Exception:
                user_name = ""
        if shutil.which("apt-get", path=search_path):
            pkg_cmd = "DEBIAN_FRONTEND=noninteractive apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq ffmpeg gstreamer1.0-tools gstreamer1.0-pipewire gstreamer1.0-plugins-good python3-gi python3-dbus"
        elif shutil.which("dnf", path=search_path):
            pkg_cmd = "dnf install -y ffmpeg gstreamer1 gstreamer1-plugins-good pipewire-gstreamer python3-gobject"
        elif shutil.which("yum", path=search_path):
            pkg_cmd = "yum install -y ffmpeg gstreamer1 gstreamer1-plugins-good pipewire-gstreamer python3-gobject"
        elif shutil.which("pacman", path=search_path):
            pkg_cmd = "pacman -Sy --noconfirm ffmpeg gstreamer gst-plugins-good gst-plugin-pipewire python-gobject"
        elif shutil.which("apk", path=search_path):
            pkg_cmd = "apk add --no-cache ffmpeg gstreamer gst-plugins-good pipewire-gst py3-gobject3"
        elif shutil.which("zypper", path=search_path):
            pkg_cmd = "zypper --non-interactive install ffmpeg gstreamer gstreamer-plugins-good pipewire-spa-plugins-0_2 python3-gobject"
        else:
            pkg_cmd = "true"
        udev_rule = 'KERNEL=="uinput", GROUP="input", MODE="0660", OPTIONS+="static_node=uinput"'
        user_clause = f" && usermod -aG input,video,render {shlex.quote(user_name)}" if user_name else ""
        setup_shell = (
            f"{pkg_cmd} && "
            f"printf '%s\\n' {shlex.quote(udev_rule)} > /etc/udev/rules.d/99-shermanst-uinput.rules && "
            f"(modprobe uinput || true) && "
            f"(udevadm control --reload-rules && udevadm trigger --name-match=uinput || true) && "
            f"(chgrp input /dev/uinput && chmod 0660 /dev/uinput || true)"
            f"{user_clause}"
        )
        is_root = hasattr(os, "geteuid") and os.geteuid() == 0
        sudo_bin = shutil.which("sudo", path=search_path)
        sudo_pw = args.get("sudo_password")
        stdin_bytes = None
        if is_root:
            cmd = ["/bin/sh", "-c", setup_shell]
        elif sudo_bin:
            can_nopass = False
            try:
                chk = subprocess.run([sudo_bin, "-n", "true"], env=env, capture_output=True, timeout=5)
                can_nopass = (chk.returncode == 0)
            except Exception:
                can_nopass = False
            if can_nopass:
                cmd = [sudo_bin, "-n", "/bin/sh", "-c", setup_shell]
            elif isinstance(sudo_pw, str) and sudo_pw:
                cmd = [sudo_bin, "-S", "-p", "", "/bin/sh", "-c", setup_shell]
                stdin_bytes = (sudo_pw + "\n").encode("utf-8")
            else:
                return make_result(req_id, ok=False, error="SUDO_PASSWORD_REQUIRED: One-time sudo password needed to configure /dev/uinput, PipeWire GStreamer, and ffmpeg.")
        else:
            return make_result(req_id, ok=False, error="SUDO_UNAVAILABLE: sudo is not installed on target host.")
        try:
            proc = subprocess.run(cmd, env=env, input=stdin_bytes, capture_output=True, timeout=240)
        except subprocess.TimeoutExpired:
            return make_result(req_id, ok=False, error="Timed out configuring Unattended Wayland.")
        if proc.returncode != 0:
            err = (proc.stderr or proc.stdout or b"").decode("utf-8", errors="replace").strip()[-300:]
            if "incorrect password" in err.lower() or "sorry, try again" in err.lower():
                return make_result(req_id, ok=False, error="SUDO_PASSWORD_INVALID: Incorrect sudo password.")
            return make_result(req_id, ok=False, error=f"Unattended Wayland setup failed: {err}")
        invalidate_display_context_cache()
        return make_result(
            req_id,
            ok=True,
            text="Configured Unattended Wayland (/dev/uinput udev rule, input/video/render groups, ffmpeg, PipeWire GStreamer, python3-gi). Reconnect or log out/in if group membership just changed.",
            metadata=self.build_hello_metadata(),
        )

    def _run_wayland_privileged_shell(self, req_id: str, args: dict, shell_script: str, sudo_prompt_msg: str, timeout_msg: str, fail_prefix: str, check_ok_fn=None):
        env = ensure_standard_path(os.environ.copy())
        search_path = env.get("PATH") or DEFAULT_PATH
        is_root = hasattr(os, "geteuid") and os.geteuid() == 0
        sudo_bin = shutil.which("sudo", path=search_path)
        sudo_pw = args.get("sudo_password")
        stdin_bytes = None
        if is_root:
            cmd = ["/bin/sh", "-c", shell_script]
        elif sudo_bin:
            can_nopass = False
            try:
                chk = subprocess.run([sudo_bin, "-n", "true"], env=env, capture_output=True, timeout=4)
                can_nopass = (chk.returncode == 0)
            except Exception:
                can_nopass = False
            if can_nopass:
                cmd = [sudo_bin, "-n", "/bin/sh", "-c", shell_script]
            elif isinstance(sudo_pw, str) and sudo_pw:
                cmd = [sudo_bin, "-S", "-p", "", "/bin/sh", "-c", shell_script]
                stdin_bytes = (sudo_pw + "\n").encode("utf-8")
            else:
                return make_result(req_id, ok=False, error=f"SUDO_PASSWORD_REQUIRED: {sudo_prompt_msg}", metadata=self.build_hello_metadata())
        else:
            return make_result(req_id, ok=False, error="SUDO_UNAVAILABLE: sudo is not installed on target host.", metadata=self.build_hello_metadata())

        try:
            proc = subprocess.run(cmd, env=env, input=stdin_bytes, capture_output=True, timeout=180)
        except subprocess.TimeoutExpired:
            return make_result(req_id, ok=False, error=timeout_msg, metadata=self.build_hello_metadata())
        extra_ok = bool(check_ok_fn(env)) if check_ok_fn is not None else False
        if proc.returncode != 0 and not extra_ok:
            err = (proc.stderr or proc.stdout or b"").decode("utf-8", errors="replace").strip()[-300:]
            if "incorrect password" in err.lower() or "sorry, try again" in err.lower():
                return make_result(req_id, ok=False, error="SUDO_PASSWORD_INVALID: Incorrect sudo password.", metadata=self.build_hello_metadata())
            return make_result(req_id, ok=False, error=f"{fail_prefix}: {err}", metadata=self.build_hello_metadata())
        return None

    def _pkg_install_command(self, search_path: str, packages: str, fallback_packages: str = "") -> str:
        if shutil.which("apt-get", path=search_path):
            primary = f"DEBIAN_FRONTEND=noninteractive apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq {packages}"
            if fallback_packages:
                return f"{primary} || DEBIAN_FRONTEND=noninteractive apt-get install -y -qq {fallback_packages}"
            return primary
        if shutil.which("dnf", path=search_path):
            return f"dnf install -y {packages}"
        if shutil.which("pacman", path=search_path):
            return f"pacman -Sy --noconfirm {packages}"
        if shutil.which("apk", path=search_path):
            return f"apk add --no-cache {packages}"
        if shutil.which("zypper", path=search_path):
            return f"zypper --non-interactive install {packages}"
        return ""

    def _handle_wayland_install_wtype(self, req_id: str, args: dict) -> dict:
        env = ensure_standard_path(os.environ.copy())
        search_path = env.get("PATH") or DEFAULT_PATH
        if shutil.which("wtype", path=search_path) is not None:
            invalidate_display_context_cache()
            return make_result(req_id, ok=True, text="wtype is already installed.", metadata=self.build_hello_metadata())

        install_cmd = self._pkg_install_command(search_path, "wtype")
        if not install_cmd:
            return make_result(req_id, ok=False, error="UNSUPPORTED_PKG_MANAGER: No supported package manager found to install wtype.")

        err_resp = self._run_wayland_privileged_shell(
            req_id=req_id,
            args=args,
            shell_script=install_cmd,
            sudo_prompt_msg="One-time sudo password needed to install wtype for Wayland keyboard input.",
            timeout_msg="Timed out installing wtype.",
            fail_prefix="Failed to install wtype",
            check_ok_fn=lambda e: shutil.which("wtype", path=e.get("PATH") or DEFAULT_PATH) is not None,
        )
        if err_resp is not None:
            return err_resp
        invalidate_display_context_cache()
        meta = self.build_hello_metadata()
        if not meta.get("wtype_available"):
            return make_result(req_id, ok=False, error="wtype package install finished, but wtype binary was not found in PATH.", metadata=meta)
        return make_result(req_id, ok=True, text="Installed wtype for Wayland keyboard control.", metadata=meta)

    def _handle_wayland_install_ydotool(self, req_id: str, args: dict) -> dict:
        env = ensure_standard_path(os.environ.copy())
        search_path = env.get("PATH") or DEFAULT_PATH
        has_ydotool = shutil.which("ydotool", path=search_path) is not None
        has_wtype = shutil.which("wtype", path=search_path) is not None
        if has_ydotool and has_wtype and is_ydotoold_running(env):
            invalidate_display_context_cache()
            return make_result(req_id, ok=True, text="ydotool, ydotoold, and wtype are already active.", metadata=self.build_hello_metadata())

        install_cmd = ""
        if not (has_ydotool and has_wtype):
            if shutil.which("apt-get", path=search_path):
                install_cmd = self._pkg_install_command(search_path, "ydotool ydotoold wtype", fallback_packages="ydotool wtype")
            else:
                install_cmd = self._pkg_install_command(search_path, "ydotool wtype")
            if not install_cmd:
                return make_result(req_id, ok=False, error="UNSUPPORTED_PKG_MANAGER: No supported package manager found to install ydotool/wtype.")

        start_daemon_cmd = (
            "if command -v systemctl >/dev/null 2>&1; then "
            "systemctl enable --now ydotool >/dev/null 2>&1 || systemctl enable --now ydotoold >/dev/null 2>&1 || true; "
            "fi; "
            "if ! pgrep -x ydotoold >/dev/null 2>&1 && command -v ydotoold >/dev/null 2>&1; then "
            "YD_DIR=\"${XDG_RUNTIME_DIR:-/tmp/shermanst-ydotool-$(id -u)}\"; "
            "mkdir -p \"$YD_DIR\" && chmod 0700 \"$YD_DIR\" && "
            "nohup ydotoold --socket-path=\"$YD_DIR/.ydotool_socket\" --socket-perm=0600 >/dev/null 2>&1 </dev/null & "
            "sleep 0.6; "
            "fi"
        )
        shell_script = f"{install_cmd}; {start_daemon_cmd}" if install_cmd else start_daemon_cmd
        err_resp = self._run_wayland_privileged_shell(
            req_id=req_id,
            args=args,
            shell_script=shell_script,
            sudo_prompt_msg="One-time sudo password needed to install/start ydotool and ydotoold.",
            timeout_msg="Timed out installing/starting ydotool.",
            fail_prefix="Failed to install/start ydotool",
            check_ok_fn=lambda e: is_ydotoold_running(e),
        )
        if err_resp is not None:
            return err_resp
        invalidate_display_context_cache()
        return make_result(req_id, ok=True, text="Installed and started ydotool/ydotoold for Wayland pointer control.", metadata=self.build_hello_metadata())

    def _handle_display_wake(self, req_id: str, args: dict) -> dict:
        invalidate_display_context_cache()
        env, _, _, has_x11, auth_ok, auth_err = gui_environment_and_geometry_detailed()
        if not has_x11:
            return make_result(req_id, ok=False, error="HEADLESS_NO_DISPLAY: No existing X11 display to wake.", metadata=self.build_hello_metadata())
        search_path = env.get("PATH") or DEFAULT_PATH
        xset = shutil.which("xset", path=search_path)
        if auth_ok and xset:
            try:
                subprocess.run([xset, "dpms", "force", "on"], env=env, capture_output=True, timeout=3)
                subprocess.run([xset, "s", "reset"], env=env, capture_output=True, timeout=3)
            except Exception:
                pass
        if auth_ok:
            state, detail = inspect_x11_display_health(env)
            if state == "active":
                invalidate_display_context_cache()
                return make_result(req_id, ok=True, text="Woke existing X11 display.", metadata=self.build_hello_metadata())
        else:
            state, detail = "locked_or_blanked", (auth_err or "X11 authentication rejected.")

        sid = find_seat0_session_id(env)
        loginctl = shutil.which("loginctl", path=search_path)
        unlock_sudo = bool(args.get("unlock_session_with_sudo", False))
        sudo_pw = args.get("sudo_password")
        if sid and loginctl:
            try:
                subprocess.run([loginctl, "unlock-session", sid], env=env, capture_output=True, timeout=3)
            except Exception:
                pass
            if unlock_sudo:
                sudo_bin = shutil.which("sudo", path=search_path)
                is_root = hasattr(os, "geteuid") and os.geteuid() == 0
                wake_shell = f"{shlex.quote(loginctl)} unlock-session {shlex.quote(sid)} && {shlex.quote(loginctl)} activate {shlex.quote(sid)}"
                cmd = None
                stdin_bytes = None
                if is_root:
                    cmd = ["/bin/sh", "-c", wake_shell]
                elif sudo_bin:
                    can_nopass = False
                    try:
                        chk = subprocess.run([sudo_bin, "-n", "true"], env=env, capture_output=True, timeout=4)
                        can_nopass = (chk.returncode == 0)
                    except Exception:
                        can_nopass = False
                    if can_nopass:
                        cmd = [sudo_bin, "-n", "/bin/sh", "-c", wake_shell]
                    elif isinstance(sudo_pw, str) and sudo_pw:
                        cmd = [sudo_bin, "-S", "-p", "", "/bin/sh", "-c", wake_shell]
                        stdin_bytes = (sudo_pw + "\n").encode("utf-8")
                    else:
                        return make_result(
                            req_id,
                            ok=False,
                            error="SUDO_PASSWORD_REQUIRED: Unlocking and activating the seat0 session requires a one-time sudo password.",
                            metadata=self.build_hello_metadata(),
                        )
                if cmd:
                    subprocess.run(cmd, input=stdin_bytes, env=env, capture_output=True, timeout=10)
                    time.sleep(0.5)

        invalidate_display_context_cache()
        env, _, _, has_x11, auth_ok, auth_err = gui_environment_and_geometry_detailed()
        if has_x11 and auth_ok:
            if xset:
                try:
                    subprocess.run([xset, "dpms", "force", "on"], env=env, capture_output=True, timeout=3)
                    subprocess.run([xset, "s", "reset"], env=env, capture_output=True, timeout=3)
                except Exception:
                    pass
            state, detail = inspect_x11_display_health(env)
            if state == "active":
                invalidate_display_context_cache()
                return make_result(req_id, ok=True, text="Unlocked and activated existing X11 display.", metadata=self.build_hello_metadata())
        else:
            detail = auth_err or detail or "X11 display could not be authenticated after wake."
        return make_result(
            req_id,
            ok=False,
            error=f"DISPLAY_LOCKED: {detail or 'Display is still locked or blanked.'}",
            metadata=self.build_hello_metadata(),
        )

    def _handle_gui_install_tools(self, req_id: str, args: dict) -> dict:
        env = ensure_standard_path(os.environ.copy())
        search_path = env.get("PATH") or DEFAULT_PATH
        include_virtual = bool(args.get("include_virtual_desktop", False))
        has_capture = has_screen_capture_tools(env, "x11")
        has_input = has_gui_input_tools(env, "x11")
        has_clip = has_clipboard_tools(env, "x11")
        has_convert = shutil.which("convert", path=search_path) is not None
        has_virtual = (
            VIRTUAL_DISPLAY_MANAGER.is_available(env)
            and shutil.which("xhost", path=search_path) is not None
            and any(shutil.which(wm, path=search_path) is not None for wm in ("openbox", "fluxbox", "xfwm4", "metacity", "icewm"))
        )
        if has_capture and has_input and has_clip and has_convert and (not include_virtual or has_virtual):
            return make_result(req_id, ok=True, text="GUI tools already installed.", metadata=self.build_hello_metadata())

        if shutil.which("apt-get", path=search_path):
            pkgs = "scrot xdotool xclip imagemagick ffmpeg" + (" xvfb openbox x11-xserver-utils xauth xterm" if include_virtual else "")
            install_shell = f"DEBIAN_FRONTEND=noninteractive apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq {pkgs}"
        elif shutil.which("dnf", path=search_path):
            pkgs = "scrot xdotool xclip ImageMagick ffmpeg" + (" xorg-x11-server-Xvfb openbox xorg-x11-xauth xterm xsetroot" if include_virtual else "")
            install_shell = f"dnf install -y {pkgs}"
        elif shutil.which("yum", path=search_path):
            pkgs = "scrot xdotool xclip ImageMagick ffmpeg" + (" xorg-x11-server-Xvfb openbox xorg-x11-xauth xterm xsetroot" if include_virtual else "")
            install_shell = f"yum install -y {pkgs}"
        elif shutil.which("pacman", path=search_path):
            pkgs = "scrot xdotool xclip imagemagick ffmpeg" + (" xorg-server-xvfb openbox xorg-xauth xterm xorg-xsetroot" if include_virtual else "")
            install_shell = f"pacman -Sy --noconfirm {pkgs}"
        elif shutil.which("apk", path=search_path):
            pkgs = "scrot xdotool xclip imagemagick ffmpeg" + (" xvfb openbox xauth xterm" if include_virtual else "")
            install_shell = f"apk add --no-cache {pkgs}"
        elif shutil.which("zypper", path=search_path):
            pkgs = "scrot xdotool xclip ImageMagick ffmpeg" + (" xorg-x11-server-Xvfb openbox xauth xterm" if include_virtual else "")
            install_shell = f"zypper --non-interactive install {pkgs}"
        else:
            return make_result(req_id, ok=False, error="UNSUPPORTED_PKG_MANAGER: No supported package manager (apt/dnf/yum/pacman/apk/zypper) found.")

        is_root = hasattr(os, "geteuid") and os.geteuid() == 0
        sudo_bin = shutil.which("sudo", path=search_path)
        sudo_pw = args.get("sudo_password")
        stdin_bytes = None

        if is_root:
            cmd = ["/bin/sh", "-c", install_shell]
        elif sudo_bin:
            can_nopass = False
            try:
                chk = subprocess.run([sudo_bin, "-n", "true"], env=env, capture_output=True, timeout=5)
                can_nopass = (chk.returncode == 0)
            except Exception:
                can_nopass = False

            if can_nopass:
                cmd = [sudo_bin, "-n", "/bin/sh", "-c", install_shell]
            elif isinstance(sudo_pw, str) and sudo_pw:
                cmd = [sudo_bin, "-S", "-p", "", "/bin/sh", "-c", install_shell]
                stdin_bytes = (sudo_pw + "\n").encode("utf-8")
            else:
                return make_result(
                    req_id,
                    ok=False,
                    error="SUDO_PASSWORD_REQUIRED: Remote host requires a sudo password to install GUI tools.",
                    metadata=self.build_hello_metadata(),
                )
        else:
            return make_result(req_id, ok=False, error="SUDO_UNAVAILABLE: Neither root nor sudo is available on remote host.")

        try:
            proc = subprocess.run(cmd, input=stdin_bytes, env=env, capture_output=True, timeout=180)
        except subprocess.TimeoutExpired:
            return make_result(req_id, ok=False, error="INSTALL_TIMEOUT: Timed out installing GUI tools.", metadata=self.build_hello_metadata())
        except OSError as exc:
            return make_result(req_id, ok=False, error=f"INSTALL_FAILED: {exc}", metadata=self.build_hello_metadata())

        if proc.returncode != 0:
            err_tail = proc.stderr.decode("utf-8", errors="replace").strip()[-300:]
            return make_result(
                req_id,
                ok=False,
                error=f"INSTALL_FAILED: {err_tail or 'Package install failed.'}",
                metadata=self.build_hello_metadata(),
            )
        label = "Virtual Desktop & GUI tools" if include_virtual else "GUI tools"
        return make_result(req_id, ok=True, text=f"Installed {label}.", metadata=self.build_hello_metadata())

    def _handle_terminal_run(self, req_id: str, stream_id: int, args: dict) -> dict:
        command = args.get("command")
        if not isinstance(command, str) or not command.strip():
            return make_result(req_id, ok=False, error="terminal.run requires non-empty command.")

        requested_cwd = args.get("working_directory")
        run_cwd = self.cwd
        if isinstance(requested_cwd, str) and requested_cwd.strip():
            raw_cwd = requested_cwd.strip()
            if raw_cwd.startswith("/") and os.path.isdir(raw_cwd):
                run_cwd = os.path.realpath(raw_cwd)
            elif not raw_cwd.startswith("/"):
                try:
                    run_cwd = self.pinned_fs.resolve_existing_directory(raw_cwd)
                except PinnedRootError:
                    return make_result(req_id, ok=False, error=f"Invalid working_directory '{raw_cwd}' inside pinned root.")
            elif not os.path.isdir(raw_cwd):
                return make_result(req_id, ok=False, error=f"working_directory does not exist: {raw_cwd}")

        if not os.path.isdir(run_cwd):
            run_cwd = self.pinned_fs.root_path

        timeout = args.get("timeout_seconds", 60)
        try:
            timeout = max(1, min(300, int(timeout)))
        except Exception:
            timeout = 60

        shell = "/bin/bash" if os.path.exists("/bin/bash") else "/bin/sh"
        cwd_fd, cwd_track_file = tempfile.mkstemp(prefix=".shermanst.cwd.")
        os.close(cwd_fd)
        wrapped_cmd = (
            f"__shermanst_save_cwd() {{ pwd > {shlex.quote(cwd_track_file)} 2>/dev/null || true; }}\n"
            f"trap __shermanst_save_cwd EXIT\n"
            f"{command}\n"
        )
        shell_args = [shell, "-lc", wrapped_cmd] if shell.endswith("bash") else [shell, "-c", wrapped_cmd]

        env = ensure_standard_path(os.environ.copy())
        env.setdefault("TERM", "xterm-256color")
        env.setdefault("LANG", "C.UTF-8")
        if self.active_mode == "virtual":
            v_ctx = self.current_display_context()
            v_env = v_ctx.get("env") if isinstance(v_ctx, dict) else None
            if isinstance(v_env, dict) and v_env.get("DISPLAY"):
                for k in ("WAYLAND_DISPLAY", "WAYLAND_SOCKET", "GNOME_DESKTOP_SESSION_ID"):
                    env.pop(k, None)
                for k in ("DISPLAY", "XAUTHORITY", "DBUS_SESSION_BUS_ADDRESS", "XDG_SESSION_TYPE", "GDK_BACKEND", "QT_QPA_PLATFORM", "MOZ_ENABLE_WAYLAND", "ELECTRON_OZONE_PLATFORM_HINT", "OZONE_PLATFORM", "CLUTTER_BACKEND", "SDL_VIDEODRIVER", "NO_AT_BRIDGE"):
                    if k in v_env:
                        env[k] = v_env[k]

        remote_started_at_ms = int(time.time() * 1000)
        try:
            proc = subprocess.Popen(
                shell_args,
                cwd=run_cwd,
                env=env,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                start_new_session=True,
            )
        except OSError as exc:
            try:
                os.unlink(cwd_track_file)
            except OSError:
                pass
            return make_result(req_id, ok=False, error=f"Failed to launch command: {exc}")

        with self.lock:
            self.active_procs[req_id] = proc

        stdout_buf = bytearray()
        stderr_buf = bytearray()
        output_meta = {
            "stdout_truncated": False,
            "stderr_truncated": False,
            "total_stdout_bytes": 0,
            "total_stderr_bytes": 0,
        }
        buf_lock = threading.Lock()

        def pump(stream, kind_name: str, target_buf: bytearray, total_key: str, trunc_key: str):
            if stream is None:
                return
            while True:
                chunk = stream.read(4096)
                if not chunk:
                    break
                with buf_lock:
                    output_meta[total_key] += len(chunk)
                    if len(target_buf) < MAX_CAPTURE_BYTES:
                        remaining = MAX_CAPTURE_BYTES - len(target_buf)
                        if len(chunk) > remaining:
                            output_meta[trunc_key] = True
                        target_buf.extend(chunk[:remaining])
                    else:
                        output_meta[trunc_key] = True
                text = chunk.decode("utf-8", errors="replace")
                if text:
                    self.transport.send_json(
                        KIND_RPC_EVENT if self.transport.v2_negotiated else KIND_RPC_RESPONSE,
                        {"id": req_id, "kind": kind_name, "ok": True, "text": text},
                        stream_id=stream_id,
                    )

        t_out = threading.Thread(
            target=pump,
            args=(proc.stdout, "stdout_chunk", stdout_buf, "total_stdout_bytes", "stdout_truncated"),
            daemon=True,
        )
        t_err = threading.Thread(
            target=pump,
            args=(proc.stderr, "stderr_chunk", stderr_buf, "total_stderr_bytes", "stderr_truncated"),
            daemon=True,
        )
        t_out.start()
        t_err.start()

        timed_out = False
        try:
            proc.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            timed_out = True
            try:
                os.killpg(os.getpgid(proc.pid), signal.SIGTERM)
                proc.wait(timeout=2)
            except Exception:
                try:
                    os.killpg(os.getpgid(proc.pid), signal.SIGKILL)
                except Exception:
                    pass
        finally:
            with self.lock:
                self.active_procs.pop(req_id, None)
                was_canceled = req_id in self.canceled_ops
                self.canceled_ops.discard(req_id)

        t_out.join(timeout=0.5)
        t_err.join(timeout=0.5)
        for pipe in (proc.stdout, proc.stderr):
            if pipe is not None:
                try:
                    pipe.close()
                except OSError:
                    pass
        t_out.join(timeout=0.2)
        t_err.join(timeout=0.2)

        final_cwd = run_cwd
        try:
            with open(cwd_track_file, "r", encoding="utf-8") as fh:
                recorded = fh.read().strip()
            if recorded and os.path.isdir(recorded):
                final_cwd = recorded
                self.cwd = final_cwd
        except OSError:
            pass
        finally:
            try:
                os.unlink(cwd_track_file)
            except OSError:
                pass

        def decode_clean_utf8(raw_bytes: bytearray, truncated: bool) -> str:
            if not raw_bytes:
                return ""
            end = len(raw_bytes)
            if truncated:
                # Trim incomplete trailing UTF-8 multibyte sequence at capture boundary.
                i = max(0, end - 3)
                while i < end:
                    b = raw_bytes[i]
                    if b < 0x80:
                        i += 1
                        continue
                    if (b & 0xE0) == 0xC0:
                        seq_len = 2
                    elif (b & 0xF0) == 0xE0:
                        seq_len = 3
                    elif (b & 0xF8) == 0xF0:
                        seq_len = 4
                    else:
                        i += 1
                        continue
                    if i + seq_len > end:
                        end = i
                        break
                    i += seq_len
            return bytes(raw_bytes[:end]).decode("utf-8", errors="replace")

        with buf_lock:
            stdout_truncated = bool(output_meta["stdout_truncated"])
            stderr_truncated = bool(output_meta["stderr_truncated"])
            total_stdout_bytes = int(output_meta["total_stdout_bytes"])
            total_stderr_bytes = int(output_meta["total_stderr_bytes"])

        stdout_text = decode_clean_utf8(stdout_buf, stdout_truncated)
        stderr_text = decode_clean_utf8(stderr_buf, stderr_truncated)
        exit_code = int(proc.returncode if proc.returncode is not None else -1)
        any_truncated = stdout_truncated or stderr_truncated

        return make_result(
            req_id,
            ok=(not was_canceled),
            text=stdout_text,
            error=("Command canceled by user." if was_canceled else None),
            metadata={
                "exit_code": exit_code,
                "stdout": stdout_text,
                "stderr": stderr_text,
                "truncated": any_truncated,
                "stdout_truncated": stdout_truncated,
                "stderr_truncated": stderr_truncated,
                "total_stdout_bytes": total_stdout_bytes,
                "total_stderr_bytes": total_stderr_bytes,
                "capture_limit_bytes": MAX_CAPTURE_BYTES,
                "timed_out": timed_out,
                "canceled": was_canceled,
                "working_directory": final_cwd,
                "remote_started_at_ms": remote_started_at_ms,
            },
        )

    def _handle_begin_upload(self, req_id: str, stream_id: int, args: dict) -> dict:
        transfer_id = str(args.get("transfer_id") or req_id)
        x_stream_id = int(args.get("stream_id") or stream_id or 1)
        target_path = str(args.get("target_path") or "")
        expected_size = int(args.get("expected_size") or 0)
        expected_sha256 = str(args.get("expected_sha256") or "").strip().lower()
        if expected_size < 0 or len(expected_sha256) != 64:
            return make_result(req_id, ok=False, error="INVALID_ARGUMENT: bridge.begin_upload requires valid expected_size and 64-char sha256.")
        if expected_size > MAX_BRIDGE_BYTES:
            return make_result(req_id, ok=False, error=f"PAYLOAD_TOO_LARGE: Transfer size ({expected_size} bytes) exceeds {MAX_BRIDGE_BYTES} byte limit.")
        try:
            parent_fd, tmp_fd, tmp_name, leaf, canonical = self.pinned_fs.open_upload_staging(target_path)
            transfer = UploadTransfer(
                transfer_id=transfer_id,
                stream_id=x_stream_id,
                expected_size=expected_size,
                expected_sha256=expected_sha256,
                parent_fd=parent_fd,
                tmp_fd=tmp_fd,
                tmp_name=tmp_name,
                leaf=leaf,
                canonical_path=canonical,
            )
            if expected_size == 0:
                ok, actual_sha, err = transfer.commit()
                self.transport.send_json(
                    KIND_FILE_ACK,
                    {
                        "transfer_id": transfer_id,
                        "stream_id": x_stream_id,
                        "acked_offset": 0,
                        "total_bytes": 0,
                        "sha256": actual_sha,
                        "committed": ok,
                        "error_message": err,
                    },
                    stream_id=x_stream_id,
                )
                return make_result(req_id, ok=ok, text=canonical if ok else None, error=err, metadata={"stream_id": x_stream_id, "sha256": actual_sha})

            with self.lock:
                self.uploads[x_stream_id] = transfer
            return make_result(
                req_id,
                ok=True,
                text="ready",
                metadata={"transfer_id": transfer_id, "stream_id": x_stream_id, "target_path": canonical},
            )
        except PinnedRootError as exc:
            return make_result(req_id, ok=False, error=str(exc))

    def _handle_begin_download(self, req_id: str, stream_id: int, args: dict) -> dict:
        transfer_id = str(args.get("transfer_id") or req_id)
        x_stream_id = int(args.get("stream_id") or stream_id or 1)
        target_path = str(args.get("target_path") or "")
        try:
            file_fd, total_size, canonical = self.pinned_fs.open_download_fd(target_path)
        except PinnedRootError as exc:
            return make_result(req_id, ok=False, error=str(exc))

        if total_size > MAX_BRIDGE_BYTES:
            os.close(file_fd)
            return make_result(
                req_id,
                ok=False,
                error=f"PAYLOAD_TOO_LARGE: Target file '{canonical}' ({total_size} bytes) exceeds {MAX_BRIDGE_BYTES} byte bridge limit.",
                metadata={"total_bytes": total_size, "target_path": canonical},
            )

        def stream_chunks():
            hasher = hashlib.sha256()
            sent = 0
            try:
                while True:
                    chunk = os.read(file_fd, MAX_FILE_CHUNK_BYTES)
                    if not chunk:
                        break
                    hasher.update(chunk)
                    sent += len(chunk)
                    if not self.transport.send_raw(KIND_FILE_CHUNK, x_stream_id, chunk):
                        return
                self.transport.send_json(
                    KIND_FILE_ACK,
                    {
                        "transfer_id": transfer_id,
                        "stream_id": x_stream_id,
                        "acked_offset": sent,
                        "total_bytes": total_size,
                        "sha256": hasher.hexdigest(),
                        "committed": True,
                    },
                    stream_id=x_stream_id,
                )
            finally:
                os.close(file_fd)

        threading.Thread(target=stream_chunks, daemon=True).start()
        return make_result(
            req_id,
            ok=True,
            text="streaming",
            metadata={"transfer_id": transfer_id, "stream_id": x_stream_id, "total_bytes": total_size, "target_path": canonical},
        )


def check_display_context_usable(ctx: dict):
    if not ctx["has_display"]:
        return "HEADLESS_NO_DISPLAY: Remote host is headless or has no active graphical display."
    state = ctx["display_state"]
    detail = ctx.get("display_state_detail") or ""
    if state == "locked_or_blanked":
        return f"DISPLAY_LOCKED: {detail or 'Existing desktop display is locked or blanked.'} Unlock the screen, run display.wake (with unlock_session_with_sudo if on greeter VT), or switch to Virtual Desktop mode."
    if state == "portal_consent_required":
        return f"PORTAL_CONSENT_REQUIRED: {detail or 'GNOME/KDE Wayland requires portal consent or Virtual Desktop mode.'}"
    return None


def attempt_dpms_wake_if_needed(ctx: dict) -> tuple:
    detail = ctx.get("display_state_detail") or ""
    if (
        ctx.get("has_display")
        and ctx.get("display_state") == "locked_or_blanked"
        and ctx.get("display_backend", "").startswith("x11")
        and "DPMS" in detail
    ):
        env = ctx.get("env") or ensure_standard_path(os.environ.copy())
        xset = shutil.which("xset", path=env.get("PATH") or DEFAULT_PATH)
        if xset:
            try:
                subprocess.run([xset, "dpms", "force", "on"], env=env, capture_output=True, timeout=3)
                subprocess.run([xset, "s", "reset"], env=env, capture_output=True, timeout=3)
            except Exception:
                pass
            invalidate_display_context_cache()
            ctx = resolve_display_context("existing")
    return ctx, check_display_context_usable(ctx)


def handle_clipboard_get(req_id: str, ctx=None) -> dict:
    ctx = ctx or resolve_display_context("existing")
    gate_err = check_display_context_usable(ctx)
    if gate_err:
        return make_result(req_id, ok=False, error=gate_err)
    env = ctx["env"]
    backend = ctx["display_backend"]
    search_path = env.get("PATH") or DEFAULT_PATH
    if backend in ("wayland_wlroots", "wayland_portal"):
        wl_paste = shutil.which("wl-paste", path=search_path)
        if not wl_paste:
            return make_result(req_id, ok=False, error="wl-clipboard (wl-paste) not installed.")
        proc = subprocess.run([wl_paste, "--no-newline"], env=env, capture_output=True, timeout=3)
        content = proc.stdout.decode("utf-8", errors="replace") if proc.returncode == 0 else ""
    else:
        xclip = shutil.which("xclip", path=search_path)
        xsel = shutil.which("xsel", path=search_path)
        if xclip:
            proc = subprocess.run([xclip, "-selection", "clipboard", "-o"], env=env, capture_output=True, timeout=3)
            content = proc.stdout.decode("utf-8", errors="replace") if proc.returncode == 0 else ""
        elif xsel:
            proc = subprocess.run([xsel, "--clipboard", "--output"], env=env, capture_output=True, timeout=3)
            content = proc.stdout.decode("utf-8", errors="replace") if proc.returncode == 0 else ""
        else:
            return make_result(req_id, ok=False, error="Clipboard tools (xclip/xsel) not installed.")

    bounded = content.encode("utf-8")[:MAX_CLIPBOARD_BYTES].decode("utf-8", errors="ignore")
    return make_result(req_id, ok=True, text=bounded, metadata={"byte_count": len(bounded.encode("utf-8"))})


def handle_clipboard_set(req_id: str, args: dict, ctx=None) -> dict:
    text = args.get("text")
    if not isinstance(text, str):
        return make_result(req_id, ok=False, error="clipboard.set requires string text.")
    bounded = text.encode("utf-8")[:MAX_CLIPBOARD_BYTES].decode("utf-8", errors="ignore")
    ctx = ctx or resolve_display_context("existing")
    gate_err = check_display_context_usable(ctx)
    if gate_err:
        return make_result(req_id, ok=False, error=gate_err)
    env = ctx["env"]
    backend = ctx["display_backend"]
    search_path = env.get("PATH") or DEFAULT_PATH
    if backend in ("wayland_wlroots", "wayland_portal"):
        wl_copy = shutil.which("wl-copy", path=search_path)
        if not wl_copy:
            return make_result(req_id, ok=False, error="wl-clipboard (wl-copy) not installed.")
        cmd = [wl_copy]
    else:
        xclip = shutil.which("xclip", path=search_path)
        xsel = shutil.which("xsel", path=search_path)
        if xclip:
            cmd = [xclip, "-selection", "clipboard", "-i"]
        elif xsel:
            cmd = [xsel, "--clipboard", "--input"]
        else:
            return make_result(req_id, ok=False, error="Clipboard tools (xclip/xsel) not installed.")
    proc = subprocess.run(cmd, input=bounded.encode("utf-8"), env=env, capture_output=True, timeout=3)
    if proc.returncode != 0:
        return make_result(req_id, ok=False, error="Failed to update remote clipboard.")
    nbytes = len(bounded.encode("utf-8"))
    return make_result(req_id, ok=True, text=f"Pushed {nbytes} byte(s) to target clipboard.", metadata={"byte_count": nbytes})


def handle_screen_capture(req_id: str, args: dict, ctx=None, streamer=None) -> dict:
    ctx = ctx or resolve_display_context("existing")
    ctx, gate_err = attempt_dpms_wake_if_needed(ctx)
    if gate_err:
        return make_result(req_id, ok=False, error=gate_err)
    env = ctx["env"]
    logical_w = ctx["width"]
    logical_h = ctx["height"]
    backend = ctx["display_backend"]
    search_path = env.get("PATH") or DEFAULT_PATH
    convert_bin = shutil.which("convert", path=search_path)
    max_width = max(320, min(3840, int(args.get("max_width") or 1280)))
    fmt = "png" if args.get("format") == "png" else "jpeg"
    ext = "png" if fmt == "png" else "jpg"
    mime = "image/png" if fmt == "png" else "image/jpeg"
    rot_deg = int(ctx.get("rotation_degrees") or 0)

    def _encode_cached_live_frame(lw, lh, jpeg_data, target_fmt="jpeg"):
        out_bytes = jpeg_data
        out_mime = "image/jpeg"
        dims = parse_image_dimensions(out_bytes) or (lw, lh)
        img_w, img_h = dims
        needs_convert = (target_fmt == "png") or (img_w > max_width)
        if convert_bin and needs_convert:
            out_ext = "png" if target_fmt == "png" else "jpg"
            with tempfile.TemporaryDirectory() as cache_tmp:
                in_p = os.path.join(cache_tmp, "in.jpg")
                out_p = os.path.join(cache_tmp, f"out.{out_ext}")
                with open(in_p, "wb") as fh:
                    fh.write(out_bytes)
                conv_cmd = [convert_bin, in_p]
                target_h = img_h
                if img_w > max_width:
                    target_h = max(1, round(lh * max_width / max(1, lw)))
                    conv_cmd.extend(["-resize", f"{max_width}x{target_h}!"])
                if out_ext == "jpg":
                    conv_cmd.extend(["-quality", "80"])
                conv_cmd.append(out_p)
                r = subprocess.run(conv_cmd, env=env, capture_output=True, timeout=4)
                if r.returncode == 0 and os.path.exists(out_p):
                    with open(out_p, "rb") as fh:
                        scaled_bytes = fh.read()
                    if len(scaled_bytes) <= MAX_IMAGE_RAW_BYTES:
                        out_bytes = scaled_bytes
                        out_mime = "image/png" if out_ext == "png" else "image/jpeg"
                        img_w, img_h = parse_image_dimensions(out_bytes) or (
                            min(img_w, max_width),
                            target_h,
                        )
        if len(out_bytes) > MAX_IMAGE_RAW_BYTES:
            return None
        return make_result(
            req_id,
            ok=True,
            image_b64=base64.b64encode(out_bytes).decode("ascii"),
            image_mime=out_mime,
            metadata={
                "display_id": 1,
                "logical_width": lw,
                "logical_height": lh,
                "scale_factor": round(img_w / max(1.0, float(lw)), 4),
                "image_width": img_w,
                "image_height": img_h,
                "rotation_degrees": rot_deg,
                "display_backend": backend,
                "redacted_window_count": 0,
            },
        )

    def _try_cached_live_fallback(max_age_sec: float):
        if streamer is not None and streamer.latest_frame is not None:
            lw, lh, jpeg_data, ts = streamer.latest_frame
            if (time.monotonic() - ts) < max_age_sec and len(jpeg_data) <= MAX_IMAGE_RAW_BYTES:
                return _encode_cached_live_frame(lw, lh, jpeg_data, target_fmt=fmt)
        return None

    fast_cached = _try_cached_live_fallback(2.0)
    if fast_cached is not None:
        return fast_cached

    with tempfile.TemporaryDirectory() as tmpdir:
        if backend == "wayland_portal":
            raw_path = os.path.join(tmpdir, f"capture.{ext}")
            scaled_path = os.path.join(tmpdir, f"scaled.{ext}")
            gst_bin = shutil.which("gst-launch-1.0", path=search_path)
            ffmpeg_bin = shutil.which("ffmpeg", path=search_path)
            if WAYLAND_PORTAL_SESSION.is_active and gst_bin and WAYLAND_PORTAL_SESSION.pw_fd is not None:
                pw_fd = WAYLAND_PORTAL_SESSION.pw_fd
                node_id = WAYLAND_PORTAL_SESSION.node_id
                enc = "pngenc" if fmt == "png" else "jpegenc quality=80"
                cmd = [
                    gst_bin, "-q",
                    "pipewiresrc", f"fd={pw_fd}", f"path={node_id}", "num-buffers=1",
                    "!", "videoconvert", "!", *enc.split(),
                    "!", "filesink", f"location={raw_path}",
                ]
                proc = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=8, pass_fds=(pw_fd,))
            elif ffmpeg_bin and has_kmsgrab_access(env):
                cmd = [
                    ffmpeg_bin, "-hide_banner", "-loglevel", "error", "-y",
                    "-f", "kmsgrab", "-i", "-", "-frames:v", "1",
                    "-vf", f"hwdownload,format=bgr0,scale=w='min(iw,{max_width})':h=-2",
                    raw_path,
                ]
                proc = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=8)
            else:
                return make_result(req_id, ok=False, error="PORTAL_CONSENT_REQUIRED: Connect Wayland Portal or configure Unattended Wayland (gstreamer1.0-pipewire / ffmpeg kmsgrab).")
        elif backend == "wayland_wlroots":
            grim_bin = shutil.which("grim", path=search_path)
            if not grim_bin:
                cached_res = _try_cached_live_fallback(4.0)
                if cached_res is not None:
                    return cached_res
                return make_result(req_id, ok=False, error="GRIM_BINARY_MISSING: grim is not installed for Wayland capture.")
            raw_path = os.path.join(tmpdir, "capture.png")
            rot_path = os.path.join(tmpdir, "capture_rot.png")
            scaled_path = os.path.join(tmpdir, f"scaled.{ext}")
            if not convert_bin:
                mime = "image/png"
            out_name = ctx.get("output_name")
            ready_ok, ready_err = probe_wayland_wlroots_readiness(env, out_name=out_name)
            if not ready_ok:
                cached_res = _try_cached_live_fallback(4.0)
                if cached_res is not None:
                    return cached_res
                return make_result(req_id, ok=False, error=ready_err)

            max_attempts = 2
            last_timed_out = False
            proc = None
            for attempt in range(max_attempts):
                last_timed_out = False
                gcmd = [grim_bin, "-o", str(out_name), raw_path] if (out_name and attempt == 0) else [grim_bin, raw_path]
                try:
                    proc = subprocess.run(gcmd, env=env, capture_output=True, text=True, timeout=5)
                    if proc.returncode != 0 and out_name and attempt == 0:
                        proc_unscoped = subprocess.run([grim_bin, raw_path], env=env, capture_output=True, text=True, timeout=5)
                        if proc_unscoped.returncode == 0 and os.path.exists(raw_path):
                            proc = proc_unscoped
                    if proc.returncode == 0 and os.path.exists(raw_path):
                        break
                except subprocess.TimeoutExpired:
                    last_timed_out = True
                    proc = None
                if attempt + 1 < max_attempts:
                    time.sleep(0.4)

            if last_timed_out and (proc is None or proc.returncode != 0 or not os.path.exists(raw_path)):
                cached_res = _try_cached_live_fallback(4.0)
                if cached_res is not None:
                    return cached_res
                return make_result(req_id, ok=False, error="GRIM_TIMEOUT: Timed out capturing Wayland wlroots screen after 2 attempts.")
            if proc is None or proc.returncode != 0 or not os.path.exists(raw_path):
                cached_res = _try_cached_live_fallback(4.0)
                if cached_res is not None:
                    return cached_res
                err_text = (proc.stderr or proc.stdout or "").strip() if proc is not None else ""
                return make_result(req_id, ok=False, error=classify_wayland_grim_error(err_text))
        else:
            scrot_bin = shutil.which("scrot", path=search_path)
            import_bin = shutil.which("import", path=search_path)
            xfce_shot_bin = shutil.which("xfce4-screenshooter", path=search_path)
            if not (scrot_bin or import_bin or xfce_shot_bin):
                return make_result(
                    req_id,
                    ok=False,
                    error="No capture binary (scrot/import/xfce4-screenshooter) installed on remote host.",
                )
            raw_ext = "png" if (not scrot_bin and not import_bin and xfce_shot_bin) else ext
            raw_path = os.path.join(tmpdir, f"capture.{raw_ext}")
            scaled_path = os.path.join(tmpdir, f"scaled.{ext}")
            if raw_ext == "png" and not convert_bin:
                mime = "image/png"
            if scrot_bin:
                proc = subprocess.run([scrot_bin, "-z", raw_path], env=env, capture_output=True, text=True, timeout=6)
            elif import_bin:
                proc = subprocess.run([import_bin, "-window", "root", raw_path], env=env, capture_output=True, text=True, timeout=6)
            else:
                proc = subprocess.run([xfce_shot_bin, "-f", "-s", raw_path], env=env, capture_output=True, text=True, timeout=6)

        if proc.returncode != 0 or not os.path.exists(raw_path):
            err_text = (proc.stderr or proc.stdout or "").strip()
            if is_x11_auth_error(err_text):
                return make_result(
                    req_id,
                    ok=False,
                    error=f"DISPLAY_LOCKED: X11 authentication rejected ({err_text[:160]}). Switch to Virtual Desktop for an isolated session, or grant local X11 access.",
                )
            return make_result(req_id, ok=False, error=f"DISPLAY_DISCONNECTED: Screen capture failed: {err_text}")

        if backend == "wayland_wlroots":
            raw_path, logical_w, logical_h = normalize_wayland_image_if_needed(raw_path, rot_path if 'rot_path' in locals() else raw_path, env, convert_bin, ctx)

        final_path = raw_path
        with open(final_path, "rb") as fh_hdr:
            cap_dims = parse_image_dimensions(fh_hdr.read(65536))
        img_w, img_h = cap_dims if cap_dims else (logical_w, logical_h)
        if convert_bin:
            target_w = min(max_width, logical_w)
            target_h = max(1, round(logical_h * target_w / max(1, logical_w)))
            cmd = [convert_bin, raw_path, "-resize", f"{target_w}x{target_h}!", "-quality", "80", scaled_path]
            r = subprocess.run(cmd, env=env, capture_output=True, timeout=5)
            if r.returncode == 0 and os.path.exists(scaled_path):
                final_path = scaled_path
                img_w, img_h = target_w, target_h

        with open(final_path, "rb") as fh:
            data = fh.read()

        if len(data) > MAX_IMAGE_RAW_BYTES and convert_bin:
            fallback_jpg = os.path.join(tmpdir, "compact.jpg")
            r = subprocess.run([convert_bin, final_path, "-resize", "960x", "-quality", "60", fallback_jpg], env=env, capture_output=True, timeout=5)
            if r.returncode == 0 and os.path.exists(fallback_jpg):
                with open(fallback_jpg, "rb") as fh:
                    data = fh.read()
                mime = "image/jpeg"
                img_w, img_h = parse_image_dimensions(data) or (img_w, img_h)

        if len(data) > MAX_IMAGE_RAW_BYTES:
            return make_result(req_id, ok=False, error="Screenshot exceeded 1 MiB transport frame budget.")

        return make_result(
            req_id,
            ok=True,
            image_b64=base64.b64encode(data).decode("ascii"),
            image_mime=mime,
            metadata={
                "display_id": 1,
                "logical_width": logical_w,
                "logical_height": logical_h,
                "scale_factor": round(img_w / max(1.0, float(logical_w)), 4),
                "image_width": img_w,
                "image_height": img_h,
                "rotation_degrees": rot_deg,
                "display_backend": backend,
                "redacted_window_count": 0,
            },
        )


_ATSPI_SNAPSHOTS = {}
_ATSPI_SNAPSHOT_LOCK = threading.Lock()


def redact_atspi_value_if_sensitive(role_name: str, raw_value):
    lower_role = str(role_name or "").lower()
    if "password" in lower_role or "secret" in lower_role:
        return "<redacted>"
    return raw_value


def filter_atspi_element_record(elem_id: str, role_name: str, name: str, value, bounds: dict, actions: list, enabled: bool) -> dict:
    lower_role = str(role_name or "").lower()
    is_pwd = ("password" in lower_role)
    safe_name = "<redacted>" if is_pwd else (name or "")
    safe_val = redact_atspi_value_if_sensitive(role_name, value)
    rec = {
        "element_id": elem_id,
        "role": str(role_name or "unknown"),
        "title": safe_name,
        "label": safe_name,
        "enabled": bool(enabled),
        "actions": list(actions or []),
    }
    if safe_val is not None:
        rec["value"] = safe_val
    if bounds:
        rec["bounds"] = bounds
    return rec


def parse_wmctrl_line(line: str):
    # Format: <win_id> <desktop> <pid> <x> <y> <w> <h> <host> <title...>
    parts = line.strip().split(None, 8)
    if len(parts) < 9:
        return None
    try:
        win_hex, _desktop, pid_s, xs, ys, ws, hs, _host, title = parts
        wid = int(win_hex, 16) if win_hex.startswith("0x") else int(win_hex)
        return {
            "window_id": wid,
            "pid": int(pid_s),
            "bounds": {"x": int(xs), "y": int(ys), "width": int(ws), "height": int(hs)},
            "title": title,
        }
    except Exception:
        return None


def _list_x11_windows(env: dict, app_bundle_id=None, include_minimized=False) -> list:
    search_path = env.get("PATH") or DEFAULT_PATH
    wmctrl = shutil.which("wmctrl", path=search_path)
    windows = []
    if wmctrl:
        proc = subprocess.run([wmctrl, "-l", "-G", "-p"], env=env, capture_output=True, text=True, timeout=4)
        if proc.returncode == 0:
            for line in proc.stdout.splitlines():
                parsed = parse_wmctrl_line(line)
                if not parsed:
                    continue
                pid = parsed["pid"]
                proc_name = ""
                try:
                    with open(f"/proc/{pid}/comm", "r", encoding="utf-8", errors="replace") as fh:
                        proc_name = fh.read().strip()
                except OSError:
                    pass
                if app_bundle_id and app_bundle_id.lower() not in (proc_name.lower(), parsed["title"].lower()):
                    continue
                parsed["app_name"] = proc_name or parsed["title"] or f"pid.{pid}"
                parsed["app_bundle_id"] = proc_name or (f"pid.{pid}" if pid > 0 else "")
                windows.append(parsed)
            return windows

    xdotool = shutil.which("xdotool", path=search_path)
    if xdotool:
        proc = subprocess.run([xdotool, "search", "--onlyvisible", "--name", ""], env=env, capture_output=True, text=True, timeout=4)
        if proc.returncode == 0:
            for raw_wid in proc.stdout.splitlines()[:80]:
                raw_wid = raw_wid.strip()
                if not raw_wid:
                    continue
                try:
                    wid = int(raw_wid)
                except ValueError:
                    continue
                name_p = subprocess.run([xdotool, "getwindowname", str(wid)], env=env, capture_output=True, text=True, timeout=2)
                pid_p = subprocess.run([xdotool, "getwindowpid", str(wid)], env=env, capture_output=True, text=True, timeout=2)
                geom_p = subprocess.run([xdotool, "getwindowgeometry", "--shell", str(wid)], env=env, capture_output=True, text=True, timeout=2)
                title = name_p.stdout.strip()
                pid = int(pid_p.stdout.strip()) if pid_p.stdout.strip().isdigit() else 0
                proc_name = ""
                if pid > 0:
                    try:
                        with open(f"/proc/{pid}/comm", "r", encoding="utf-8", errors="replace") as fh:
                            proc_name = fh.read().strip()
                    except OSError:
                        pass
                if app_bundle_id and app_bundle_id.lower() not in (proc_name.lower(), title.lower()):
                    continue
                gx = gy = gw = gh = 0
                for gline in geom_p.stdout.splitlines():
                    if gline.startswith("X="): gx = int(gline.split("=", 1)[1])
                    elif gline.startswith("Y="): gy = int(gline.split("=", 1)[1])
                    elif gline.startswith("WIDTH="): gw = int(gline.split("=", 1)[1])
                    elif gline.startswith("HEIGHT="): gh = int(gline.split("=", 1)[1])
                windows.append({
                    "window_id": wid,
                    "pid": pid,
                    "title": title,
                    "app_name": proc_name or title or f"pid.{pid}",
                    "app_bundle_id": proc_name or (f"pid.{pid}" if pid > 0 else ""),
                    "bounds": {"x": gx, "y": gy, "width": gw, "height": gh},
                })
    return windows


def filter_clean_app_entries(raw_apps: list) -> list:
    cleaned = []
    seen = set()
    for item in raw_apps:
        pid = int(item.get("pid") or 0)
        name = str(item.get("name") or "").strip()
        bid = str(item.get("bundle_identifier") or name).strip()
        if pid <= 0:
            continue
        if not name or name.lower() == "unknown":
            continue
        if not bid or bid.lower() == "unknown":
            bid = name
        key = (name.lower(), pid)
        if key in seen:
            continue
        seen.add(key)
        cleaned.append({
            "bundle_identifier": bid,
            "name": name,
            "pid": pid,
            "is_active": bool(item.get("is_active", False)),
        })
    return cleaned


def handle_app_list(req_id: str, args: dict, ctx: dict) -> dict:
    env = ctx.get("env") or os.environ
    windows = _list_x11_windows(env, app_bundle_id=None, include_minimized=True)
    raw_apps = []
    for w in windows:
        raw_apps.append({
            "bundle_identifier": w.get("app_bundle_id") or "",
            "name": w.get("app_name") or "",
            "pid": w.get("pid") or 0,
            "is_active": False,
        })
    apps = filter_clean_app_entries(raw_apps)
    if not apps:
        ps_apps = []
        proc = subprocess.run(["ps", "-eo", "pid=,comm="], capture_output=True, text=True, timeout=3)
        if proc.returncode == 0:
            for line in proc.stdout.splitlines():
                parts = line.strip().split(None, 1)
                if len(parts) == 2 and parts[0].isdigit():
                    pid = int(parts[0])
                    name = parts[1].strip()
                    if pid <= 2 or name in ("systemd", "kthreadd", "sshd", "python3"):
                        continue
                    ps_apps.append({"bundle_identifier": name, "name": name, "pid": pid, "is_active": False})
                if len(ps_apps) >= 60:
                    break
        apps = filter_clean_app_entries(ps_apps)
    return make_result(req_id, ok=True, text=f"Listed {len(apps)} app(s).", metadata={"app_count": len(apps), "applications": apps})


def handle_app_quit(req_id: str, args: dict, ctx: dict) -> dict:
    target = str(args.get("bundle_identifier") or "").strip()
    force = bool(args.get("force", False))
    if not target:
        return make_result(req_id, ok=False, error="app.quit requires bundle_identifier.")
    if target.lower() in ("sshd", "systemd", "init", "python3", "shermanst-guest-agent"):
        return make_result(req_id, ok=False, error=f"SECURITY_BLOCK: Refusing to terminate critical process '{target}'.")
    env = ctx.get("env") or os.environ
    windows = _list_x11_windows(env, app_bundle_id=target, include_minimized=True)
    pids = sorted({w["pid"] for w in windows if (w.get("pid") or 0) > 1 and w["pid"] != os.getpid()})
    if not pids:
        proc = subprocess.run(["pgrep", "-f", target], capture_output=True, text=True, timeout=3)
        for line in proc.stdout.splitlines():
            if line.strip().isdigit():
                p = int(line.strip())
                if p > 1 and p != os.getpid():
                    pids.append(p)
    if not pids:
        return make_result(req_id, ok=False, error=f"No running process matched '{target}'.")
    sig = signal.SIGKILL if force else signal.SIGTERM
    killed = 0
    for pid in pids:
        try:
            os.kill(pid, sig)
            killed += 1
        except OSError:
            pass
    return make_result(req_id, ok=(killed > 0), text=f"Sent {'SIGKILL' if force else 'SIGTERM'} to {killed} process(es) matching '{target}'.", metadata={"action": "app.quit", "bundle_identifier": target, "force": force, "terminated_pids": killed})


def handle_window_method(req_id: str, method: str, args: dict, ctx: dict) -> dict:
    ctx, gate_err = attempt_dpms_wake_if_needed(ctx)
    if gate_err:
        return make_result(req_id, ok=False, error=gate_err)
    env = ctx["env"]
    search_path = env.get("PATH") or DEFAULT_PATH

    if method == "window.list":
        wins = _list_x11_windows(env, app_bundle_id=args.get("app_bundle_id"), include_minimized=bool(args.get("include_minimized", False)))
        return make_result(req_id, ok=True, text=f"Listed {len(wins)} window(s).", metadata={"window_count": len(wins), "windows": wins})

    win_id = args.get("window_id")
    app_filter = args.get("app_bundle_id")
    title_filter = args.get("title_contains")
    wins = _list_x11_windows(env, app_bundle_id=app_filter, include_minimized=True)
    target_win = None
    for w in wins:
        if win_id is not None and w["window_id"] == int(win_id):
            target_win = w
            break
        if title_filter and title_filter.lower() in (w.get("title") or "").lower():
            target_win = w
            break
        if app_filter and target_win is None:
            target_win = w
    if target_win is None:
        return make_result(req_id, ok=False, error="WINDOW_NOT_FOUND: No matching window found.")

    wid_str = str(target_win["window_id"])
    xdotool = shutil.which("xdotool", path=search_path)
    wmctrl = shutil.which("wmctrl", path=search_path)

    if method == "window.focus":
        if wmctrl:
            r = subprocess.run([wmctrl, "-i", "-a", hex(target_win["window_id"])], env=env, capture_output=True, text=True, timeout=4)
            if r.returncode == 0:
                return make_result(req_id, ok=True, text=f"Focused window {wid_str}.", metadata={"window": target_win})
        if xdotool:
            r = subprocess.run([xdotool, "windowactivate", "--sync", wid_str], env=env, capture_output=True, text=True, timeout=4)
            if r.returncode == 0:
                return make_result(req_id, ok=True, text=f"Focused window {wid_str}.", metadata={"window": target_win})
        return make_result(req_id, ok=False, error="Neither wmctrl nor xdotool succeeded for window.focus.")

    if method == "window.move":
        x = int(round(float(args.get("x") or 0)))
        y = int(round(float(args.get("y") or 0)))
        if wmctrl:
            r = subprocess.run([wmctrl, "-i", "-r", hex(target_win["window_id"]), "-e", f"0,{x},{y},-1,-1"], env=env, capture_output=True, text=True, timeout=4)
            if r.returncode == 0:
                return make_result(req_id, ok=True, text=f"Moved window {wid_str} to ({x}, {y}).", metadata={"window_id": target_win["window_id"], "x": x, "y": y})
        if xdotool:
            r = subprocess.run([xdotool, "windowmove", wid_str, str(x), str(y)], env=env, capture_output=True, text=True, timeout=4)
            if r.returncode == 0:
                return make_result(req_id, ok=True, text=f"Moved window {wid_str} to ({x}, {y}).", metadata={"window_id": target_win["window_id"], "x": x, "y": y})
        return make_result(req_id, ok=False, error="Unable to move window (wmctrl/xdotool unavailable).")

    if method == "window.resize":
        w_val = int(round(float(args.get("width") or 800)))
        h_val = int(round(float(args.get("height") or 600)))
        if xdotool:
            r = subprocess.run([xdotool, "windowsize", wid_str, str(w_val), str(h_val)], env=env, capture_output=True, text=True, timeout=4)
            if r.returncode == 0:
                return make_result(req_id, ok=True, text=f"Resized window {wid_str} to {w_val}x{h_val}.", metadata={"window_id": target_win["window_id"], "width": w_val, "height": h_val})
        if wmctrl:
            r = subprocess.run([wmctrl, "-i", "-r", hex(target_win["window_id"]), "-e", f"0,-1,-1,{w_val},{h_val}"], env=env, capture_output=True, text=True, timeout=4)
            if r.returncode == 0:
                return make_result(req_id, ok=True, text=f"Resized window {wid_str} to {w_val}x{h_val}.", metadata={"window_id": target_win["window_id"], "width": w_val, "height": h_val})
        return make_result(req_id, ok=False, error="Unable to resize window (xdotool/wmctrl unavailable).")

    if method == "window.minimize":
        if xdotool:
            r = subprocess.run([xdotool, "windowminimize", wid_str], env=env, capture_output=True, text=True, timeout=4)
            if r.returncode == 0:
                return make_result(req_id, ok=True, text=f"Minimized window {wid_str}.", metadata={"window_id": target_win["window_id"]})
        if wmctrl:
            r = subprocess.run([wmctrl, "-i", "-r", hex(target_win["window_id"]), "-b", "add,hidden"], env=env, capture_output=True, text=True, timeout=4)
            if r.returncode == 0:
                return make_result(req_id, ok=True, text=f"Minimized window {wid_str}.", metadata={"window_id": target_win["window_id"]})
        return make_result(req_id, ok=False, error="Unable to minimize window.")

    return make_result(req_id, ok=False, error=f"Unsupported window method: {method}")


def handle_atspi_method(req_id: str, method: str, args: dict, ctx: dict) -> dict:
    try:
        import pyatspi  # type: ignore
    except Exception:
        return make_result(
            req_id,
            ok=False,
            error="ATSPI_UNAVAILABLE: AT-SPI2 Python bindings (python3-pyatspi) are not installed on this Linux target. Use screen.capture + gui.click/gui.type or install python3-pyatspi."
        )

    env = ctx.get("env") or os.environ
    for k, v in env.items():
        if k in ("DISPLAY", "DBUS_SESSION_BUS_ADDRESS", "XAUTHORITY", "WAYLAND_DISPLAY") and v:
            os.environ[k] = v

    if method == "gui.inspect":
        max_depth = int(args.get("max_depth") or 5)
        max_elements = int(args.get("max_elements") or 120)
        interactive_only = bool(args.get("interactive_only", True))
        app_filter = (args.get("app_bundle_id") or "").lower().strip()
        snap_id = f"atspi-{uuid.uuid4().hex[:10]}"
        elements = []
        cached_nodes = {}
        try:
            desktop = pyatspi.Registry.getDesktop(0)
            def walk(node, depth):
                if len(elements) >= max_elements or depth > max_depth or node is None:
                    return
                try:
                    role_name = node.getRoleName() or "unknown"
                    name = node.name or ""
                    state = node.getState()
                    enabled = state.contains(pyatspi.STATE_ENABLED)
                    val = None
                    if role_name.lower() in ("text", "entry", "password text"):
                        try:
                            ti = node.queryText()
                            val = ti.getText(0, min(ti.characterCount, 256))
                        except Exception:
                            pass
                    actions = []
                    try:
                        ai = node.queryAction()
                        actions = [ai.getName(i) for i in range(ai.nActions)]
                    except Exception:
                        pass
                    bounds = {}
                    try:
                        comp = node.queryComponent()
                        ext = comp.getExtents(pyatspi.DESKTOP_COORDS)
                        bounds = {"x": ext.x, "y": ext.y, "width": ext.width, "height": ext.height}
                    except Exception:
                        pass
                    is_interactive = bool(actions) or role_name.lower() in ("push button", "text", "entry", "password text", "check box", "radio button", "combo box", "menu item", "link")
                    if not interactive_only or is_interactive:
                        eid = f"el-{len(elements) + 1}"
                        rec = filter_atspi_element_record(eid, role_name, name, val, bounds, actions, enabled)
                        elements.append(rec)
                        cached_nodes[eid] = (node, rec)
                except Exception:
                    pass
                try:
                    for i in range(node.childCount):
                        walk(node.getChildAtIndex(i), depth + 1)
                except Exception:
                    pass

            for app in desktop:
                if app_filter and app_filter not in (app.name or "").lower():
                    continue
                walk(app, 0)
                if len(elements) >= max_elements:
                    break
        except Exception as exc:
            return make_result(req_id, ok=False, error=f"AT-SPI inspection failed: {exc}")

        with _ATSPI_SNAPSHOT_LOCK:
            _ATSPI_SNAPSHOTS.clear()
            _ATSPI_SNAPSHOTS[snap_id] = cached_nodes

        return make_result(req_id, ok=True, text=f"Inspected {len(elements)} AT-SPI element(s) ({snap_id}).", metadata={"snapshot_id": snap_id, "element_count": len(elements), "elements": elements})

    # gui.click_element / gui.type_element
    snap_id = args.get("snapshot_id")
    elem_id = args.get("element_id")
    selector = args.get("selector") or {}
    target_tuple = None
    with _ATSPI_SNAPSHOT_LOCK:
        snap_map = _ATSPI_SNAPSHOTS.get(snap_id) if snap_id else (next(iter(_ATSPI_SNAPSHOTS.values()), None))
        if snap_map:
            if elem_id and elem_id in snap_map:
                target_tuple = snap_map[elem_id]
            elif selector:
                idx_wanted = int(selector.get("index") or 0)
                matches = []
                for tup in snap_map.values():
                    rec = tup[1]
                    if selector.get("role") and selector["role"].lower() not in rec["role"].lower():
                        continue
                    if selector.get("title_contains") and selector["title_contains"].lower() not in rec["title"].lower():
                        continue
                    if selector.get("label_contains") and selector["label_contains"].lower() not in rec["label"].lower():
                        continue
                    matches.append(tup)
                if 0 <= idx_wanted < len(matches):
                    target_tuple = matches[idx_wanted]

    if target_tuple is None:
        return make_result(req_id, ok=False, error="ELEMENT_NOT_FOUND: Run gui.inspect first or provide a matching selector.")

    node, rec = target_tuple
    if method == "gui.click_element":
        did = False
        try:
            ai = node.queryAction()
            if ai.nActions > 0:
                did = bool(ai.doAction(0))
        except Exception:
            pass
        if not did and rec.get("bounds"):
            b = rec["bounds"]
            cx = b["x"] + b["width"] / 2.0
            cy = b["y"] + b["height"] / 2.0
            return handle_gui_action(req_id, "gui.click", {"x": cx, "y": cy, "button": args.get("button") or "left"}, ctx)
        return make_result(req_id, ok=did, text=f"Activated element {rec['element_id']}." if did else None, error=None if did else "AT-SPI doAction failed.")

    if method == "gui.type_element":
        text = args.get("text") or ""
        try:
            node.queryComponent().grabFocus()
        except Exception:
            pass
        if rec.get("bounds"):
            b = rec["bounds"]
            handle_gui_action(req_id, "gui.click", {"x": b["x"] + b["width"] / 2.0, "y": b["y"] + b["height"] / 2.0, "button": "left"}, ctx)
        return handle_gui_action(req_id, "gui.type", {"text": text, "press_enter": bool(args.get("press_enter", False))}, ctx)

    return make_result(req_id, ok=False, error=f"Unsupported AT-SPI method: {method}")


def handle_gui_action(req_id: str, method: str, args: dict, ctx=None) -> dict:
    ctx = ctx or resolve_display_context("existing")
    ctx, gate_err = attempt_dpms_wake_if_needed(ctx)
    if gate_err:
        return make_result(req_id, ok=False, error=gate_err)
    env = ctx["env"]
    logical_w = ctx["width"]
    logical_h = ctx["height"]
    backend = ctx["display_backend"]
    search_path = env.get("PATH") or DEFAULT_PATH

    if backend == "wayland_portal":
        use_portal = WAYLAND_PORTAL_SESSION.is_active
        use_uinput = (not use_portal) and has_uinput_access()
        if not use_portal and not use_uinput:
            return make_result(req_id, ok=False, error="PORTAL_CONSENT_REQUIRED: Connect Wayland Portal or configure /dev/uinput for Wayland input.")
        if method == "gui.click":
            x, y = args.get("x"), args.get("y")
            if x is None or y is None:
                return make_result(req_id, ok=False, error="gui.click requires numeric x and y.")
            button = str(args.get("button") or "left").lower()
            ix, iy = int(round(float(x))), int(round(float(y)))
            ok = WAYLAND_PORTAL_SESSION.click(ix, iy, button) if use_portal else FAST_UINPUT.click(ix, iy, button, logical_w, logical_h)
            if ok:
                return make_result(req_id, ok=True, text=f"Clicked ({ix}, {iy}) [{button}] via {'portal' if use_portal else 'uinput'}.", metadata={"logical_width": logical_w, "logical_height": logical_h})
            return make_result(req_id, ok=False, error="Wayland click injection failed.")
        if method == "gui.drag":
            sx, sy, ex, ey = args.get("start_x"), args.get("start_y"), args.get("end_x"), args.get("end_y")
            if None in (sx, sy, ex, ey):
                return make_result(req_id, ok=False, error="gui.drag requires numeric start_x, start_y, end_x, and end_y.")
            button = str(args.get("button") or "left").lower()
            isx, isy, iex, iey = int(round(float(sx))), int(round(float(sy))), int(round(float(ex))), int(round(float(ey)))
            ok = WAYLAND_PORTAL_SESSION.drag(isx, isy, iex, iey, button) if use_portal else FAST_UINPUT.drag(isx, isy, iex, iey, button, logical_w, logical_h)
            if ok:
                return make_result(req_id, ok=True, text=f"Dragged ({isx}, {isy}) -> ({iex}, {iey}) [{button}].", metadata={"logical_width": logical_w, "logical_height": logical_h})
            return make_result(req_id, ok=False, error="Wayland drag injection failed.")
        if method == "gui.scroll":
            x, y = args.get("x"), args.get("y")
            if x is None or y is None:
                return make_result(req_id, ok=False, error="gui.scroll requires numeric x and y.")
            dx, dy = int(args.get("delta_x") or 0), int(args.get("delta_y") or 0)
            ix, iy = int(round(float(x))), int(round(float(y)))
            ok = WAYLAND_PORTAL_SESSION.scroll(ix, iy, dx, dy) if use_portal else FAST_UINPUT.scroll(ix, iy, dx, dy, logical_w, logical_h)
            if ok:
                return make_result(req_id, ok=True, text=f"Scrolled at ({ix}, {iy}) delta=({dx}, {dy}).", metadata={"logical_width": logical_w, "logical_height": logical_h})
            return make_result(req_id, ok=False, error="Wayland scroll injection failed.")
        if method == "gui.type":
            text = args.get("text")
            if not isinstance(text, str):
                return make_result(req_id, ok=False, error="gui.type requires string text.")
            press_enter = bool(args.get("press_enter", False))
            ok = WAYLAND_PORTAL_SESSION.type_text(text, press_enter) if use_portal else FAST_UINPUT.type_text(text, press_enter)
            if ok:
                return make_result(req_id, ok=True, text=f"Typed {len(text)} char(s).")
            return make_result(req_id, ok=False, error="Wayland type injection failed.")
        if method == "gui.hotkey":
            keys = args.get("keys") or []
            if not isinstance(keys, list) or not keys:
                return make_result(req_id, ok=False, error="gui.hotkey requires non-empty keys array.")
            ok = WAYLAND_PORTAL_SESSION.hotkey(keys) if use_portal else FAST_UINPUT.hotkey(keys)
            if ok:
                return make_result(req_id, ok=True, text=f"Sent hotkey {'+'.join(str(k) for k in keys)}.")
            return make_result(req_id, ok=False, error="Wayland hotkey injection failed.")
        return make_result(req_id, ok=False, error=f"Unsupported GUI method: {method}")

    if backend == "wayland_wlroots":
        wtype = shutil.which("wtype", path=search_path)
        ydotool = shutil.which("ydotool", path=search_path)
        rot_deg = int(ctx.get("rotation_degrees") or 0)
        phys_w = int(ctx.get("physical_width") or logical_w or 1920)
        phys_h = int(ctx.get("physical_height") or logical_h or 1080)

        def _wtype_key_token(raw_key: str) -> str:
            low = str(raw_key or "").strip().lower()
            mapping = {
                "esc": "Escape", "escape": "Escape",
                "return": "Return", "enter": "Return",
                "tab": "Tab", "space": "space",
                "backspace": "BackSpace", "delete": "Delete",
                "up": "Up", "down": "Down", "left": "Left", "right": "Right",
                "home": "Home", "end": "End", "pageup": "Prior", "pagedown": "Next",
            }
            if low in mapping:
                return mapping[low]
            return str(raw_key or "").strip()

        def _build_wtype_hotkey_cmd(wtype_path: str, keys: list) -> list:
            mods = []
            normal_keys = []
            mod_map = {"ctrl": "ctrl", "control": "ctrl", "alt": "alt", "option": "alt", "shift": "shift", "cmd": "logo", "super": "logo", "win": "logo", "meta": "logo"}
            for k in (keys or []):
                low = str(k or "").strip().lower()
                if low in mod_map:
                    mods.append(mod_map[low])
                elif low:
                    normal_keys.append(_wtype_key_token(str(k)))
            cmd = [wtype_path]
            for m in mods:
                cmd.extend(["-M", m])
            if normal_keys:
                for nk in normal_keys:
                    cmd.extend(["-k", nk])
            elif mods:
                cmd.extend(["-k", mods[-1]])
            for m in reversed(mods):
                cmd.extend(["-m", m])
            return cmd

        if method == "gui.type" and wtype:
            text = args.get("text")
            if not isinstance(text, str):
                return make_result(req_id, ok=False, error="gui.type requires string text.")
            proc = subprocess.run([wtype, "--", text], env=env, capture_output=True, text=True, timeout=15)
            if proc.returncode != 0:
                return make_result(req_id, ok=False, error=proc.stderr.strip() or "wtype failed.")
            if bool(args.get("press_enter", False)):
                subprocess.run([wtype, "-k", "Return"], env=env, capture_output=True, timeout=3)
            return make_result(req_id, ok=True, text=f"Typed {len(text)} char(s) via wtype.")

        if method == "gui.hotkey" and wtype:
            keys = args.get("keys") or []
            if not isinstance(keys, list) or not keys:
                return make_result(req_id, ok=False, error="gui.hotkey requires non-empty keys array.")
            cmd = _build_wtype_hotkey_cmd(wtype, keys)
            proc = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=6)
            if proc.returncode != 0:
                return make_result(req_id, ok=False, error=proc.stderr.strip() or "wtype hotkey failed.")
            return make_result(req_id, ok=True, text=f"Sent hotkey {'+'.join(str(k) for k in keys)} via wtype.")

        if method in ("gui.key_down", "gui.key_up") and wtype:
            raw_key = str(args.get("key") or "")
            if not raw_key:
                return make_result(req_id, ok=False, error=f"{method} requires key.")
            tok = _wtype_key_token(raw_key)
            flag = "-P" if method == "gui.key_down" else "-p"
            proc = subprocess.run([wtype, flag, tok], env=env, capture_output=True, text=True, timeout=4)
            if proc.returncode != 0:
                return make_result(req_id, ok=False, error=proc.stderr.strip() or f"wtype {method} failed.")
            return make_result(req_id, ok=True, text=f"{method} {tok} via wtype.")

        # Pointer injection on wlroots: prefer /dev/uinput, then ydotoold daemon
        use_uinput = has_uinput_access()
        ydotoold_up = (ydotool is not None and is_ydotoold_running(env))
        if use_uinput or ydotoold_up:
            if method == "gui.click":
                x, y = args.get("x"), args.get("y")
                if x is None or y is None:
                    return make_result(req_id, ok=False, error="gui.click requires numeric x and y.")
                button = str(args.get("button") or "left").lower()
                ix, iy = int(round(float(x))), int(round(float(y)))
                px, py = remap_pointer_for_rotation(ix, iy, logical_w, logical_h, rot_deg)
                ok = FAST_UINPUT.click(px, py, button, phys_w, phys_h) if use_uinput else False
                if not ok and ydotoold_up:
                    btn_code = "0xC1" if button == "right" else ("0xC2" if button == "middle" else "0xC0")
                    subprocess.run([ydotool, "mousemove", "--absolute", "-x", str(px), "-y", str(py)], env=env, capture_output=True, timeout=3)
                    r = subprocess.run([ydotool, "click", btn_code], env=env, capture_output=True, timeout=3)
                    ok = (r.returncode == 0)
                if ok:
                    return make_result(req_id, ok=True, text=f"Clicked ({ix}, {iy}) [{button}] via Wayland {'uinput' if use_uinput else 'ydotool'}.", metadata={"logical_width": logical_w, "logical_height": logical_h})
            elif method == "gui.move":
                x, y = args.get("x"), args.get("y")
                if x is None or y is None:
                    return make_result(req_id, ok=False, error="gui.move requires numeric x and y.")
                ix, iy = int(round(float(x))), int(round(float(y)))
                px, py = remap_pointer_for_rotation(ix, iy, logical_w, logical_h, rot_deg)
                if use_uinput and FAST_UINPUT.move(px, py, phys_w, phys_h):
                    return make_result(req_id, ok=True, text=f"Moved pointer to ({ix}, {iy}).", metadata={"logical_width": logical_w, "logical_height": logical_h})
                if ydotoold_up:
                    r = subprocess.run([ydotool, "mousemove", "--absolute", "-x", str(px), "-y", str(py)], env=env, capture_output=True, timeout=3)
                    if r.returncode == 0:
                        return make_result(req_id, ok=True, text=f"Moved pointer to ({ix}, {iy}) via ydotool.", metadata={"logical_width": logical_w, "logical_height": logical_h})
            elif method == "gui.drag" and use_uinput:
                sx, sy, ex, ey = args.get("start_x"), args.get("start_y"), args.get("end_x"), args.get("end_y")
                if None not in (sx, sy, ex, ey):
                    button = str(args.get("button") or "left").lower()
                    px1, py1 = remap_pointer_for_rotation(int(round(float(sx))), int(round(float(sy))), logical_w, logical_h, rot_deg)
                    px2, py2 = remap_pointer_for_rotation(int(round(float(ex))), int(round(float(ey))), logical_w, logical_h, rot_deg)
                    if FAST_UINPUT.drag(px1, py1, px2, py2, button, phys_w, phys_h):
                        return make_result(req_id, ok=True, text=f"Dragged ({int(sx)}, {int(sy)}) -> ({int(ex)}, {int(ey)}).", metadata={"logical_width": logical_w, "logical_height": logical_h})
            elif method == "gui.scroll" and use_uinput:
                x, y = args.get("x"), args.get("y")
                if x is not None and y is not None:
                    dx, dy = int(args.get("delta_x") or 0), int(args.get("delta_y") or 0)
                    px, py = remap_pointer_for_rotation(int(round(float(x))), int(round(float(y))), logical_w, logical_h, rot_deg)
                    if FAST_UINPUT.scroll(px, py, dx, dy, phys_w, phys_h):
                        return make_result(req_id, ok=True, text=f"Scrolled at ({int(x)}, {int(y)}).", metadata={"logical_width": logical_w, "logical_height": logical_h})

        if method in ("gui.hotkey", "gui.type", "gui.key_down", "gui.key_up") and not wtype:
            return make_result(req_id, ok=False, error="Wayland wlroots keyboard injection requires wtype (or switch to Virtual Desktop mode).")
        return make_result(req_id, ok=False, error="Wayland wlroots pointer injection requires ydotoold daemon (click 'Install & Start ydotool') or Virtual Desktop mode.")

    # Fast in-process X11 XTest path (<5ms) before falling back to xdotool subprocess
    if method == "gui.click":
        x, y = args.get("x"), args.get("y")
        if x is not None and y is not None:
            button = str(args.get("button") or "left").lower()
            ix, iy = int(round(float(x))), int(round(float(y)))
            if FAST_X11_INPUT.click(env, ix, iy, button):
                return make_result(req_id, ok=True, text=f"Clicked ({ix}, {iy}) [{button}] via XTest.", metadata={"logical_width": logical_w, "logical_height": logical_h})
    elif method == "gui.drag":
        button = str(args.get("button") or "left").lower()
        pts = args.get("points")
        if isinstance(pts, list) and len(pts) >= 2:
            if FAST_X11_INPUT.drag_points(env, pts, button):
                return make_result(req_id, ok=True, text=f"Dragged across {len(pts)} points [{button}] via XTest.", metadata={"logical_width": logical_w, "logical_height": logical_h})
        else:
            sx, sy, ex, ey = args.get("start_x"), args.get("start_y"), args.get("end_x"), args.get("end_y")
            if None not in (sx, sy, ex, ey):
                isx, isy, iex, iey = int(round(float(sx))), int(round(float(sy))), int(round(float(ex))), int(round(float(ey)))
                if FAST_X11_INPUT.drag(env, isx, isy, iex, iey, button):
                    return make_result(req_id, ok=True, text=f"Dragged ({isx}, {isy}) -> ({iex}, {iey}) [{button}] via XTest.", metadata={"logical_width": logical_w, "logical_height": logical_h})
    elif method == "gui.move":
        x, y = args.get("x"), args.get("y")
        if x is not None and y is not None:
            ix, iy = int(round(float(x))), int(round(float(y)))
            dwell = int(args.get("dwell_ms") or 0)
            if FAST_X11_INPUT.move(env, ix, iy, dwell):
                return make_result(req_id, ok=True, text=f"Moved cursor to ({ix}, {iy}) via XTest.", metadata={"logical_width": logical_w, "logical_height": logical_h})
    elif method in ("gui.mouse_down", "gui.mouse_up"):
        x, y = args.get("x"), args.get("y")
        if x is not None and y is not None:
            button = str(args.get("button") or "left").lower()
            ix, iy = int(round(float(x))), int(round(float(y)))
            if FAST_X11_INPUT.mouse_transition(env, ix, iy, button, method == "gui.mouse_down"):
                return make_result(req_id, ok=True, text=f"{method} at ({ix}, {iy}) [{button}] via XTest.", metadata={"logical_width": logical_w, "logical_height": logical_h})
    elif method == "gui.scroll":
        x, y = args.get("x"), args.get("y")
        if x is not None and y is not None:
            dx, dy = int(args.get("delta_x") or 0), int(args.get("delta_y") or 0)
            ix, iy = int(round(float(x))), int(round(float(y)))
            if FAST_X11_INPUT.scroll(env, ix, iy, dx, dy):
                return make_result(req_id, ok=True, text=f"Scrolled at ({ix}, {iy}) delta=({dx}, {dy}) via XTest.", metadata={"logical_width": logical_w, "logical_height": logical_h})
    elif method == "gui.hotkey":
        keys = args.get("keys") or []
        if isinstance(keys, list) and keys and FAST_X11_INPUT.hotkey(env, keys):
            return make_result(req_id, ok=True, text=f"Sent hotkey {'+'.join(str(k) for k in keys)} via XTest.")
    elif method == "gui.type":
        text = args.get("text")
        press_enter = bool(args.get("press_enter", False))
        if isinstance(text, str):
            # Fast multiline / long-payload path (>200 chars or multiline): use clipboard paste
            # via xclip/xsel + Ctrl+V so 1,000+ character inputs finish in milliseconds.
            if len(text) > 200 or "\n" in text:
                clip_bin = shutil.which("xclip", path=search_path) or shutil.which("xsel", path=search_path)
                if clip_bin:
                    try:
                        clip_cmd = [clip_bin, "-selection", "clipboard"] if clip_bin.endswith("xclip") else [clip_bin, "-b", "-i"]
                        proc = subprocess.run(clip_cmd, input=text.encode("utf-8"), env=env, timeout=3, check=False)
                        if proc.returncode == 0 and FAST_X11_INPUT.hotkey(env, ["ctrl", "v"]):
                            if press_enter:
                                FAST_X11_INPUT.hotkey(env, ["return"])
                            return make_result(req_id, ok=True, text=f"Pasted {len(text)} char(s) via clipboard + XTest Ctrl+V.")
                    except Exception:
                        pass
            if FAST_X11_INPUT.type_text(env, text, press_enter):
                return make_result(req_id, ok=True, text=f"Typed {len(text)} char(s) via XTest.")

    xdotool = shutil.which("xdotool", path=search_path)
    if not xdotool:
        return make_result(req_id, ok=False, error="xdotool is not installed on target host.")

    if method == "gui.click":
        x, y = args.get("x"), args.get("y")
        if x is None or y is None:
            return make_result(req_id, ok=False, error="gui.click requires numeric x and y.")
        button = str(args.get("button") or "left").lower()
        ix, iy = int(round(float(x))), int(round(float(y)))
        if button == "right":
            cmd = [xdotool, "mousemove", "--sync", str(ix), str(iy), "click", "3"]
        elif button == "middle":
            cmd = [xdotool, "mousemove", "--sync", str(ix), str(iy), "click", "2"]
        elif button == "double":
            cmd = [xdotool, "mousemove", "--sync", str(ix), str(iy), "click", "--repeat", "2", "--delay", "60", "1"]
        elif button == "triple":
            cmd = [xdotool, "mousemove", "--sync", str(ix), str(iy), "click", "--repeat", "3", "--delay", "55", "1"]
        else:
            cmd = [xdotool, "mousemove", "--sync", str(ix), str(iy), "click", "1"]
        proc = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=5)
        if proc.returncode != 0:
            return make_result(req_id, ok=False, error=proc.stderr.strip() or "xdotool click failed.")
        return make_result(req_id, ok=True, text=f"Clicked ({ix}, {iy}) [{button}].", metadata={"logical_width": logical_w, "logical_height": logical_h})

    if method == "gui.move":
        x, y = args.get("x"), args.get("y")
        if x is None or y is None:
            return make_result(req_id, ok=False, error="gui.move requires numeric x and y.")
        ix, iy = int(round(float(x))), int(round(float(y)))
        proc = subprocess.run([xdotool, "mousemove", "--sync", str(ix), str(iy)], env=env, capture_output=True, text=True, timeout=5)
        if proc.returncode != 0:
            return make_result(req_id, ok=False, error=proc.stderr.strip() or "xdotool move failed.")
        dwell = int(args.get("dwell_ms") or 0)
        if dwell > 0:
            time.sleep(min(dwell, 3000) / 1000.0)
        return make_result(req_id, ok=True, text=f"Moved pointer to ({ix}, {iy}).", metadata={"logical_width": logical_w, "logical_height": logical_h})

    if method == "gui.cursor":
        proc = subprocess.run([xdotool, "getmouselocation", "--shell"], env=env, capture_output=True, text=True, timeout=4)
        if proc.returncode != 0:
            return make_result(req_id, ok=False, error=proc.stderr.strip() or "xdotool getmouselocation failed.")
        cx, cy = 0, 0
        for line in proc.stdout.splitlines():
            if line.startswith("X="):
                cx = int(line.split("=", 1)[1])
            elif line.startswith("Y="):
                cy = int(line.split("=", 1)[1])
        return make_result(req_id, ok=True, text=f"Cursor at ({cx}, {cy})", metadata={"x": cx, "y": cy})

    if method == "gui.drag":
        sx, sy = args.get("start_x"), args.get("start_y")
        ex, ey = args.get("end_x"), args.get("end_y")
        if sx is None or sy is None or ex is None or ey is None:
            return make_result(req_id, ok=False, error="gui.drag requires numeric start_x, start_y, end_x, and end_y.")
        button = str(args.get("button") or "left").lower()
        btn_num = "3" if button == "right" else ("2" if button == "middle" else "1")
        isx, isy = int(round(float(sx))), int(round(float(sy)))
        iex, iey = int(round(float(ex))), int(round(float(ey)))
        cmd = [xdotool, "mousemove", "--sync", str(isx), str(isy), "mousedown", btn_num, "sleep", "0.05"]
        steps = 5
        for step in range(1, steps + 1):
            mx = int(round(isx + (iex - isx) * (step / steps)))
            my = int(round(isy + (iey - isy) * (step / steps)))
            cmd.extend(["mousemove", "--sync", str(mx), str(my), "sleep", "0.02"])
        cmd.extend(["sleep", "0.03", "mouseup", btn_num])
        proc = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=8)
        if proc.returncode != 0:
            return make_result(req_id, ok=False, error=proc.stderr.strip() or "xdotool drag failed.")
        return make_result(req_id, ok=True, text=f"Dragged ({isx}, {isy}) -> ({iex}, {iey}) [{button}].", metadata={"logical_width": logical_w, "logical_height": logical_h})

    if method == "gui.type":
        text = args.get("text")
        if not isinstance(text, str):
            return make_result(req_id, ok=False, error="gui.type requires string text.")
        press_enter = bool(args.get("press_enter", False))
        delay = "1" if len(text) > 200 else "8"
        lines = text.split("\n")
        for idx, line in enumerate(lines):
            if line:
                for start in range(0, len(line), 250):
                    segment = line[start : start + 250]
                    proc = subprocess.run(
                        [xdotool, "type", "--clearmodifiers", "--delay", delay, "--", segment],
                        env=env,
                        capture_output=True,
                        text=True,
                        timeout=15,
                    )
                    if proc.returncode != 0:
                        return make_result(req_id, ok=False, error=proc.stderr.strip() or "xdotool type failed.")
            if idx < len(lines) - 1:
                subprocess.run([xdotool, "key", "Return"], env=env, capture_output=True, timeout=3)
        if press_enter:
            subprocess.run([xdotool, "key", "Return"], env=env, capture_output=True, timeout=3)
        return make_result(req_id, ok=True, text=f"Typed {len(text)} char(s).")

    if method == "gui.hotkey":
        keys = args.get("keys") or []
        if not isinstance(keys, list) or not keys:
            return make_result(req_id, ok=False, error="gui.hotkey requires non-empty keys array.")
        combo = "+".join(map_linux_key(str(k)) for k in keys)
        proc = subprocess.run([xdotool, "key", "--clearmodifiers", combo], env=env, capture_output=True, text=True, timeout=5)
        if proc.returncode != 0:
            return make_result(req_id, ok=False, error=proc.stderr.strip() or "xdotool key failed.")
        return make_result(req_id, ok=True, text=f"Sent hotkey {combo}.")

    if method == "gui.scroll":
        x, y = args.get("x"), args.get("y")
        if x is None or y is None:
            return make_result(req_id, ok=False, error="gui.scroll requires numeric x and y.")
        dx = int(args.get("delta_x") or 0)
        dy = int(args.get("delta_y") or 0)
        ix, iy = int(round(float(x))), int(round(float(y)))
        subprocess.run([xdotool, "mousemove", "--sync", str(ix), str(iy)], env=env, capture_output=True, timeout=5)
        if dy != 0:
            btn = "4" if dy > 0 else "5"
            reps = max(1, min(20, abs(dy)))
            subprocess.run([xdotool, "click", "--repeat", str(reps), btn], env=env, capture_output=True, timeout=5)
        if dx != 0:
            btn = "6" if dx < 0 else "7"
            reps = max(1, min(20, abs(dx)))
            subprocess.run([xdotool, "click", "--repeat", str(reps), btn], env=env, capture_output=True, timeout=5)
        return make_result(req_id, ok=True, text=f"Scrolled at ({ix}, {iy}) delta=({dx}, {dy}).", metadata={"logical_width": logical_w, "logical_height": logical_h})

    return make_result(req_id, ok=False, error=f"Unsupported GUI method: {method}")


def handle_app_open(req_id: str, args: dict, ctx=None) -> dict:
    app_id = args.get("bundle_identifier")
    if not isinstance(app_id, str) or not app_id.strip():
        return make_result(req_id, ok=False, error="app.open requires bundle_identifier / application name.")
    target = app_id.strip()
    ctx = ctx or resolve_display_context("existing")
    gate_err = check_display_context_usable(ctx)
    if gate_err:
        return make_result(req_id, ok=False, error=gate_err)
    env = ctx["env"]
    search_path = env.get("PATH") or DEFAULT_PATH
    candidate = target.split(".")[-1] if "." in target else target
    exe = (
        shutil.which(target, path=search_path)
        or shutil.which(candidate.lower(), path=search_path)
        or shutil.which("xdg-open", path=search_path)
    )
    if not exe:
        return make_result(req_id, ok=False, error=f"Application '{target}' not found on target host.")
    cmd = [exe, target] if exe.endswith("xdg-open") else [exe]
    try:
        subprocess.Popen(cmd, env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
        return make_result(req_id, ok=True, text=f"Launched {target}.")
    except OSError as exc:
        return make_result(req_id, ok=False, error=f"Failed launching '{target}': {exc}")


def serve_transport(transport: FrameTransport, pinned_root: str, emit_hello: bool = False):
    pinned_fs = PinnedRootFS(pinned_root)
    session = AgentSession(pinned_fs, transport)
    try:
        if emit_hello:
            transport.send_json(
                KIND_RPC_EVENT,
                {"kind": "hello", "ok": True, "metadata": session.build_hello_metadata()},
                stream_id=0,
            )
        while True:
            frame = transport.recv_frame()
            if frame is None:
                break
            kind, stream_id, payload = frame
            if kind == KIND_RPC_CANCEL:
                threading.Thread(target=session.handle_cancel, args=(payload,), daemon=True).start()
            elif kind == KIND_FILE_CHUNK:
                session.handle_file_chunk(stream_id, payload)
            elif kind == KIND_RPC_REQUEST:
                try:
                    req = json.loads(payload.decode("utf-8"))
                except Exception:
                    continue
                if isinstance(req, dict):
                    threading.Thread(target=session.handle_request, args=(stream_id, req), daemon=True).start()
    finally:
        session.streamer.stop()
        with session.lock:
            for transfer in list(session.uploads.values()):
                transfer.abort()
            session.uploads.clear()
        pinned_fs.close()


def _current_agent_sha256() -> str:
    try:
        if os.path.isfile(__file__):
            with open(__file__, "rb") as fh:
                return hashlib.sha256(fh.read()).hexdigest()
    except OSError:
        pass
    return AGENT_SHA256


def _terminate_pid_safely(pid: int):
    if not isinstance(pid, int) or pid <= 1 or pid == os.getpid():
        return
    try:
        os.kill(pid, signal.SIGTERM)
    except OSError:
        return
    deadline = time.monotonic() + 0.5
    while time.monotonic() < deadline:
        try:
            os.kill(pid, 0)
        except OSError:
            return
        time.sleep(0.05)
    try:
        os.kill(pid, signal.SIGKILL)
    except OSError:
        pass


def serve_attach_relay(sock_path: str, pinned_root: str, session_id: str):
    cache_dir = os.path.join(os.path.expanduser("~"), ".cache", "shermanst")
    os.makedirs(cache_dir, mode=0o700, exist_ok=True)
    os.chmod(cache_dir, 0o700)
    resolved_sock = os.path.abspath(os.path.expanduser(sock_path or os.path.join(cache_dir, f"session-{session_id}.sock")))
    meta_path = resolved_sock + ".meta.json"
    expected_sha = _current_agent_sha256()
    expected_root = os.path.realpath(os.path.expanduser(pinned_root))

    def _handle_exit_signal(signum, frame):
        raise SystemExit(0)

    for sig_name in ("SIGTERM", "SIGHUP", "SIGINT"):
        sig_val = getattr(signal, sig_name, None)
        if sig_val is not None:
            try:
                signal.signal(sig_val, _handle_exit_signal)
            except Exception:
                pass

    if os.path.exists(resolved_sock):
        stale = False
        stale_pid = None
        try:
            with open(meta_path, "r", encoding="utf-8") as fh:
                meta = json.load(fh)
            if not isinstance(meta, dict):
                stale = True
            else:
                stale_pid = meta.get("pid")
                if meta.get("agent_sha256") != expected_sha or meta.get("pinned_root") != expected_root:
                    stale = True
        except Exception:
            stale = True
        if stale:
            if isinstance(stale_pid, int):
                _terminate_pid_safely(stale_pid)
            for p in (resolved_sock, meta_path):
                try:
                    if os.path.exists(p):
                        os.unlink(p)
                except OSError:
                    pass

    def try_connect():
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        try:
            s.connect(resolved_sock)
            return s
        except OSError:
            s.close()
            return None

    client = try_connect()
    if client is None and os.path.exists(__file__):
        for p in (resolved_sock, meta_path):
            try:
                if os.path.exists(p):
                    os.unlink(p)
            except OSError:
                pass
        subprocess.Popen(
            [sys.executable, "-u", os.path.abspath(__file__), "--daemon-socket", resolved_sock, "--root", pinned_root],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            start_new_session=True,
        )
        for _ in range(40):
            client = try_connect()
            if client is not None:
                break
            time.sleep(0.05)

    if client is None:
        # Fallback cleanly to direct stdio if detached socket daemon cannot bind
        serve_transport(FrameTransport.from_stdio(), pinned_root, emit_hello=True)
        return

    in_fd = sys.stdin.buffer.fileno()
    out_fd = sys.stdout.buffer.fileno()
    try:
        while True:
            rlist, _, _ = select.select([in_fd, client], [], [], 15.0)
            if in_fd in rlist:
                chunk = os.read(in_fd, 65536)
                if not chunk:
                    break
                client.sendall(chunk)
            if client in rlist:
                chunk = client.recv(65536)
                if not chunk:
                    break
                mv = memoryview(chunk)
                sent = 0
                while sent < len(chunk):
                    sent += os.write(out_fd, mv[sent:])
    except (SystemExit, BrokenPipeError, ConnectionResetError, OSError):
        pass
    finally:
        try:
            client.close()
        except OSError:
            pass


def run_daemon_socket(sock_path: str, pinned_root: str):
    parent = os.path.dirname(sock_path)
    os.makedirs(parent, mode=0o700, exist_ok=True)
    os.chmod(parent, 0o700)
    meta_path = sock_path + ".meta.json"
    if os.path.exists(sock_path):
        os.unlink(sock_path)
    srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    srv.bind(sock_path)
    os.chmod(sock_path, 0o600)
    srv.listen(8)
    pinned_fs = PinnedRootFS(pinned_root)
    shared_cwd = {"cwd": pinned_fs.root_path}
    cwd_lock = threading.Lock()
    active_conn_lock = threading.Lock()
    active_conn = {"sock": None}

    try:
        meta_tmp = f"{meta_path}.{os.getpid()}.tmp"
        meta_payload = json.dumps({
            "pid": os.getpid(),
            "agent_sha256": _current_agent_sha256(),
            "pinned_root": pinned_fs.root_path,
        }).encode("utf-8")
        fd = os.open(meta_tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        try:
            os.write(fd, meta_payload)
        finally:
            os.close(fd)
        os.replace(meta_tmp, meta_path)
    except OSError:
        pass

    def _serve_client(conn):
        t = FrameTransport.from_socket(conn, v2_default=True)
        session = AgentSession(pinned_fs, t)
        with cwd_lock:
            session.cwd = shared_cwd["cwd"]
        try:
            t.send_json(KIND_RPC_EVENT, {"kind": "hello", "ok": True, "metadata": session.build_hello_metadata()}, stream_id=0)
            while True:
                frame = t.recv_frame()
                if frame is None:
                    break
                kind, stream_id, payload = frame
                if kind == KIND_RPC_CANCEL:
                    threading.Thread(target=session.handle_cancel, args=(payload,), daemon=True).start()
                elif kind == KIND_FILE_CHUNK:
                    session.handle_file_chunk(stream_id, payload)
                elif kind == KIND_RPC_REQUEST:
                    try:
                        req = json.loads(payload.decode("utf-8"))
                    except Exception:
                        continue
                    if isinstance(req, dict):
                        def _run_req(sid=stream_id, r=req):
                            session.handle_request(sid, r)
                            with cwd_lock:
                                shared_cwd["cwd"] = session.cwd
                        threading.Thread(target=_run_req, daemon=True).start()
        except OSError:
            pass
        finally:
            session.streamer.stop()
            with session.lock:
                for transfer in list(session.uploads.values()):
                    transfer.abort()
                session.uploads.clear()
            with active_conn_lock:
                if active_conn["sock"] is conn:
                    active_conn["sock"] = None
            try:
                conn.close()
            except OSError:
                pass

    try:
        while True:
            conn, _ = srv.accept()
            with active_conn_lock:
                prev = active_conn["sock"]
                active_conn["sock"] = conn
            if prev is not None:
                try:
                    prev.shutdown(socket.SHUT_RDWR)
                except OSError:
                    pass
                try:
                    prev.close()
                except OSError:
                    pass
            threading.Thread(target=_serve_client, args=(conn,), daemon=True).start()
    finally:
        with active_conn_lock:
            prev = active_conn["sock"]
            active_conn["sock"] = None
        if prev is not None:
            try:
                prev.close()
            except OSError:
                pass
        for p in (meta_path, sock_path):
            try:
                if os.path.exists(p):
                    os.unlink(p)
            except OSError:
                pass
        pinned_fs.close()
        srv.close()


def run_self_test() -> int:
    with tempfile.TemporaryDirectory(prefix="shermanst-py-selftest-") as tmp:
        pinned_dir = os.path.join(tmp, "pinned")
        outside_dir = os.path.join(tmp, "outside")
        os.makedirs(pinned_dir, exist_ok=True)
        os.makedirs(outside_dir, exist_ok=True)
        secret_outside = os.path.join(outside_dir, "secret.txt")
        with open(secret_outside, "w", encoding="utf-8") as fh:
            fh.write("TOP-SECRET-OUTSIDE")
        os.symlink(secret_outside, os.path.join(pinned_dir, "escape-link.txt"))

        s_host, s_guest = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
        guest_transport = FrameTransport.from_socket(s_guest, v2_default=True)
        host_transport = FrameTransport.from_socket(s_host, v2_default=True)

        srv_thread = threading.Thread(
            target=serve_transport,
            args=(guest_transport, pinned_dir, True),
            daemon=True,
        )
        srv_thread.start()

        try:
            # 1. Verify unsolicited hello frame (protocol v2)
            hello_frame = host_transport.recv_frame()
            assert hello_frame is not None and hello_frame[0] == KIND_RPC_EVENT
            hello_obj = json.loads(hello_frame[2].decode("utf-8"))
            assert hello_obj["kind"] == "hello"
            assert hello_obj["metadata"]["protocol_version"] == 2
            assert hello_obj["metadata"]["capabilities"]["files"] is True

            def rpc_roundtrip(req_id, method, arguments=None, stream_id=1):
                assert host_transport.send_json(
                    KIND_RPC_REQUEST,
                    {"id": req_id, "method": method, "arguments": arguments or {}},
                    stream_id=stream_id,
                )
                while True:
                    frame = host_transport.recv_frame()
                    assert frame is not None
                    k, sid, p = frame
                    if k == KIND_RPC_EVENT:
                        continue
                    if k == KIND_RPC_RESPONSE:
                        obj = json.loads(p.decode("utf-8"))
                        if obj.get("id") == req_id and obj.get("kind") in ("result", "error"):
                            return obj

            # 2. Telemetry snapshot
            tel = rpc_roundtrip("t-tel", "telemetry.snapshot")
            assert tel["ok"] is True and tel["metadata"]["pinned_root_realpath"] == os.path.realpath(pinned_dir)

            # 3. Descriptor-pinned file.write, file.list, file.read, file.move_to_trash + escape rejection
            wr = rpc_roundtrip("t-write", "file.write", {"path": "sub/hello.txt", "content": "v1.1-remote"})
            assert wr["ok"] is True
            ls = rpc_roundtrip("t-list", "file.list", {"path": "sub"})
            assert ls["ok"] is True and any(e["name"] == "hello.txt" for e in ls["metadata"]["entries"])
            rd = rpc_roundtrip("t-read", "file.read", {"path": "sub/hello.txt"})
            assert rd["ok"] is True and base64.b64decode(rd["metadata"]["content_base64"]) == b"v1.1-remote"

            sym = rpc_roundtrip("t-sym", "file.read", {"path": "escape-link.txt"})
            assert sym["ok"] is False and "SYMLINK_BLOCKED:" in (sym.get("errorMessage") or "")
            trav = rpc_roundtrip("t-trav", "file.read", {"path": "../outside/secret.txt"})
            assert trav["ok"] is False and "PATH_TRAVERSAL_BLOCKED:" in (trav.get("errorMessage") or "")
            abs_esc = rpc_roundtrip("t-abs", "file.read", {"path": secret_outside})
            assert abs_esc["ok"] is False and "PATH_TRAVERSAL_BLOCKED:" in (abs_esc.get("errorMessage") or "")
            miss = rpc_roundtrip("t-miss", "file.read", {"path": "missing-file.txt"})
            assert miss["ok"] is False and "PATH_NOT_FOUND:" in (miss.get("errorMessage") or "")
            perm = rpc_roundtrip("t-del", "file.permanent_delete", {"path": "sub/hello.txt"})
            assert perm["ok"] is False

            # 3b. terminal.run non-zero exit preservation, cwd tracking trap, and truncation metadata (A2/A3/A9)
            nz = rpc_roundtrip("t-nz", "terminal.run", {"command": "cd sub && echo out_ok && echo err_ok >&2 && exit 3"})
            assert nz["ok"] is True
            assert nz["metadata"]["exit_code"] == 3
            assert "out_ok" in nz["metadata"]["stdout"] and "err_ok" in nz["metadata"]["stderr"]
            assert nz["metadata"]["working_directory"] == os.path.realpath(os.path.join(pinned_dir, "sub"))
            assert nz["metadata"]["truncated"] is False
            assert nz["metadata"]["capture_limit_bytes"] == MAX_CAPTURE_BYTES
            assert isinstance(nz["metadata"]["remote_started_at_ms"], int)

            trunc_res = rpc_roundtrip(
                "t-trunc",
                "terminal.run",
                {"command": "python3 -c 'import sys; sys.stdout.buffer.write((\"A\" * 140000 + \"\\n\").encode())'"},
            )
            assert trunc_res["ok"] is True
            assert trunc_res["metadata"]["exit_code"] == 0
            assert trunc_res["metadata"]["truncated"] is True
            assert trunc_res["metadata"]["stdout_truncated"] is True
            assert trunc_res["metadata"]["stderr_truncated"] is False
            assert trunc_res["metadata"]["total_stdout_bytes"] > MAX_CAPTURE_BYTES

            vdm = VirtualDisplayManager()
            assert not vdm.xauth_path.startswith("/tmp/"), f"xauth_path should not be in world-writable /tmp: {vdm.xauth_path}"

            tr = rpc_roundtrip("t-trash", "file.move_to_trash", {"path": "sub/hello.txt"})
            assert tr["ok"] is True and tr["metadata"]["trash_entry"].startswith(".shermanst-trash/")

            # 4. Binary 0x10 chunked bridge upload (valid + SHA-256 mismatch fail-closed)
            raw_blob = os.urandom(300_000)
            blob_sha = hashlib.sha256(raw_blob).hexdigest()
            beg = rpc_roundtrip(
                "t-up-1",
                "bridge.begin_upload",
                {"transfer_id": "xf-1", "stream_id": 9, "target_path": "bins/model.bin", "expected_size": len(raw_blob), "expected_sha256": blob_sha},
                stream_id=9,
            )
            assert beg["ok"] is True
            assert host_transport.send_raw(KIND_FILE_CHUNK, 9, raw_blob[:MAX_FILE_CHUNK_BYTES])
            assert host_transport.send_raw(KIND_FILE_CHUNK, 9, raw_blob[MAX_FILE_CHUNK_BYTES:])
            ack_frame = host_transport.recv_frame()
            assert ack_frame is not None and ack_frame[0] == KIND_FILE_ACK
            ack_obj = json.loads(ack_frame[2].decode("utf-8"))
            assert ack_obj["committed"] is True and ack_obj["sha256"] == blob_sha

            bad_beg = rpc_roundtrip(
                "t-up-bad",
                "bridge.begin_upload",
                {"transfer_id": "xf-bad", "stream_id": 10, "target_path": "bins/bad.bin", "expected_size": 10, "expected_sha256": "0" * 64},
                stream_id=10,
            )
            assert bad_beg["ok"] is True
            assert host_transport.send_raw(KIND_FILE_CHUNK, 10, b"1234567890")
            bad_ack_frame = host_transport.recv_frame()
            assert bad_ack_frame is not None and bad_ack_frame[0] == KIND_FILE_ACK
            bad_ack = json.loads(bad_ack_frame[2].decode("utf-8"))
            assert bad_ack["committed"] is False and "SHA256_MISMATCH" in (bad_ack.get("error_message") or "")
            assert not os.path.exists(os.path.join(pinned_dir, "bins/bad.bin"))

            # 5. Download stream
            dl = rpc_roundtrip("t-dl-1", "bridge.begin_download", {"transfer_id": "xd-1", "stream_id": 11, "target_path": "bins/model.bin"}, stream_id=11)
            assert dl["ok"] is True
            downloaded = bytearray()
            while True:
                fr = host_transport.recv_frame()
                assert fr is not None
                fk, _, fp = fr
                if fk == KIND_FILE_CHUNK:
                    downloaded.extend(fp)
                elif fk == KIND_FILE_ACK:
                    d_ack = json.loads(fp.decode("utf-8"))
                    assert d_ack["committed"] is True and d_ack["sha256"] == blob_sha
                    break
            assert bytes(downloaded) == raw_blob

            # 6. rpcCancel cancels active terminal process
            assert host_transport.send_json(
                KIND_RPC_REQUEST,
                {"id": "t-sleep", "method": "terminal.run", "arguments": {"command": "sleep 10", "timeout_seconds": 30}},
                stream_id=12,
            )
            time.sleep(0.2)
            assert host_transport.send_json(KIND_RPC_CANCEL, {"operation_id": "t-sleep", "reason": "kill-switch"}, stream_id=12)
            cancel_resp = None
            while True:
                fr = host_transport.recv_frame()
                assert fr is not None
                if fr[0] == KIND_RPC_RESPONSE:
                    obj = json.loads(fr[2].decode("utf-8"))
                    if obj.get("id") == "t-sleep" and obj.get("kind") in ("result", "error"):
                        cancel_resp = obj
                        break
            assert cancel_resp is not None and cancel_resp["ok"] is False

            # 7. --stdio round-trip via real subprocess
            if os.path.isfile(__file__):
                proc = subprocess.Popen(
                    [sys.executable, "-u", os.path.abspath(__file__), "--stdio", "--root", pinned_dir],
                    stdin=subprocess.PIPE,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                )
                try:
                    stdio_host = FrameTransport(proc.stdout.read, lambda d: (proc.stdin.write(d), proc.stdin.flush()), v2_default=True)
                    h_fr = stdio_host.recv_frame()
                    assert h_fr is not None and h_fr[0] == KIND_RPC_EVENT
                    assert stdio_host.send_json(KIND_RPC_REQUEST, {"id": "stdio-ping", "method": "ping", "arguments": {}}, stream_id=1)
                    p_fr = stdio_host.recv_frame()
                    assert p_fr is not None and p_fr[0] == KIND_RPC_RESPONSE
                    proc.stdin.close()
                    assert proc.wait(timeout=5) == 0
                finally:
                    if proc.poll() is None:
                        proc.kill()

            # 8. Phase 5 Universal Linux Desktop checks (X11 health, Wayland classification, display RPCs)
            assert "display_backend" in hello_obj["metadata"]
            assert "display_state" in hello_obj["metadata"]
            assert "active_desktop_mode" in hello_obj["metadata"]
            assert "virtual_desktop_available" in hello_obj["metadata"]
            assert "display_backend" in tel["metadata"]

            st_dpms, _ = parse_x11_health_outputs("DPMS is Enabled\n  Monitor is Off", "")
            assert st_dpms == "locked_or_blanked"
            st_lock, _ = parse_x11_health_outputs("Monitor is On", "0x123 \"light-locker\": (\"light-locker\" \"Light-locker\")")
            assert st_lock == "locked_or_blanked"
            st_seat, _ = parse_x11_health_outputs("Monitor is On", "", "LockedHint=no\nActive=no\nState=online")
            assert st_seat == "locked_or_blanked"
            st_auth, st_auth_detail = parse_x11_health_outputs("", "", "", "Authorization required, but no authorization protocol specified")
            assert st_auth == "locked_or_blanked" and "X11 authentication rejected" in (st_auth_detail or "")
            st_ok, _ = parse_x11_health_outputs("Monitor is On", "0x123 \"xfce4-panel\"", "LockedHint=no\nActive=yes\nState=active")
            assert st_ok == "active"

            assert classify_wayland_compositor("", {"sway"}) == "wayland_wlroots"
            assert classify_wayland_compositor("Hyprland", set()) == "wayland_wlroots"
            assert classify_wayland_compositor("ubuntu:GNOME", {"gnome-shell"}) == "wayland_portal"
            assert classify_wayland_compositor("KDE", {"kwin_wayland"}) == "wayland_portal"

            bad_mode = rpc_roundtrip("t-mode-bad", "display.set_mode", {"mode": "invalid"})
            assert bad_mode["ok"] is False
            stop_v = rpc_roundtrip("t-stop-v", "display.stop_virtual")
            assert stop_v["ok"] is True

            # 17. Daemon socket reconnect preemption + meta.json verification
            daemon_sock = os.path.join(tmp, "daemon-preempt.sock")
            daemon_thread = threading.Thread(
                target=run_daemon_socket,
                args=(daemon_sock, pinned_dir),
                daemon=True,
            )
            daemon_thread.start()
            for _ in range(40):
                if os.path.exists(daemon_sock) and os.path.exists(daemon_sock + ".meta.json"):
                    break
                time.sleep(0.05)
            assert os.path.exists(daemon_sock), "daemon socket did not bind"
            with open(daemon_sock + ".meta.json", "r", encoding="utf-8") as fh:
                dmeta = json.load(fh)
            assert dmeta.get("agent_sha256") == _current_agent_sha256()
            assert dmeta.get("pinned_root") == os.path.realpath(pinned_dir)

            c1 = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            c1.settimeout(3.0)
            c1.connect(daemon_sock)
            t1 = FrameTransport.from_socket(c1, v2_default=True)
            hello1 = t1.recv_frame()
            assert hello1 is not None and json.loads(hello1[2].decode("utf-8")).get("kind") == "hello"

            # Connect client 2 while client 1 is still open; client 2 must preempt immediately
            c2 = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            c2.settimeout(3.0)
            c2.connect(daemon_sock)
            t2 = FrameTransport.from_socket(c2, v2_default=True)
            hello2 = t2.recv_frame()
            assert hello2 is not None and json.loads(hello2[2].decode("utf-8")).get("kind") == "hello"
            t2.send_json(KIND_RPC_REQUEST, {"id": "reconn-ping", "method": "ping", "args": {}}, stream_id=1)
            pong2 = t2.recv_frame()
            assert pong2 is not None and json.loads(pong2[2].decode("utf-8")).get("ok") is True
            c2.close()
            c1.close()

            # 18. Phase 7 Linux AT-SPI redaction, wmctrl parsing & Windows registry guardrail
            red = filter_atspi_element_record(
                "el-1",
                "password text",
                "super-secret",
                "my-password",
                {"x": 10, "y": 20, "width": 100, "height": 24},
                ["activate"],
                True,
            )
            assert red["title"] == "<redacted>" and red["value"] == "<redacted>", "AT-SPI password fields must be redacted"
            w_parsed = parse_wmctrl_line("0x02a00003  0 4242   100  200  800  600  linuxhost Mozilla Firefox")
            assert w_parsed is not None and w_parsed["window_id"] == 0x02a00003 and w_parsed["pid"] == 4242 and w_parsed["title"] == "Mozilla Firefox"
            reg_res = rpc_roundtrip("t-reg-linux", "windows.registry_read", {"hive": "HKLM", "subkey": "SOFTWARE"})
            assert reg_res["ok"] is False and "UNSUPPORTED_ON_TARGET" in (reg_res.get("errorMessage") or "")

            # 19. Post-live-test polish: clean app.list filtering (exclude pid<=0 & 'unknown', deduplicate)
            cleaned_apps = filter_clean_app_entries([
                {"pid": 0, "name": "unknown", "bundle_identifier": "unknown"},
                {"pid": -1, "name": "phantom", "bundle_identifier": "phantom"},
                {"pid": 100, "name": "", "bundle_identifier": "empty"},
                {"pid": 200, "name": "firefox", "bundle_identifier": "firefox"},
                {"pid": 200, "name": "firefox", "bundle_identifier": "firefox"},
            ])
            assert len(cleaned_apps) == 1 and cleaned_apps[0]["pid"] == 200 and cleaned_apps[0]["name"] == "firefox"

            # 20. LIN-01 Wayland transform parsing, pointer rotation remap & PNG header parser
            assert parse_wayland_transform("90") == (90, False)
            assert parse_wayland_transform("flipped-270") == (270, True)
            assert remap_pointer_for_rotation(100, 200, 1080, 1920, 90) == (200, 979)
            assert remap_pointer_for_rotation(100, 200, 1080, 1920, 270) == (1719, 100)
            png_header = b"\x89PNG\r\n\x1a\n" + struct.pack(">I", 13) + b"IHDR" + struct.pack(">II", 1080, 1920) + b"\x08\x02\x00\x00\x00"
            assert parse_image_dimensions(png_header) == (1080, 1920)

            # 21. Wayland wlroots readiness precheck, flipped transform remap & grim error classification
            assert remap_pointer_for_rotation(100, 200, 1080, 1920, 0, flipped=True) == (979, 200)
            ok_miss, err_miss = probe_wayland_wlroots_readiness({"XDG_RUNTIME_DIR": tmp, "WAYLAND_DISPLAY": "wayland-missing-99"})
            assert not ok_miss and "WAYLAND_SOCKET_UNAVAILABLE" in (err_miss or "")
            assert classify_wayland_grim_error("unknown output DSI-1").startswith("WAYLAND_OUTPUT_UNAVAILABLE:")
            assert classify_wayland_grim_error("failed to connect to compositor").startswith("WAYLAND_SOCKET_UNAVAILABLE:")
            assert classify_wayland_grim_error("unexpected exit 1").startswith("GRIM_CAPTURE_FAILED:")

            print("PASS: shermanst-guest-agent.py self-test succeeded (21 checks).")
            return 0
        finally:
            try:
                s_host.close()
            except Exception:
                pass
            try:
                s_guest.close()
            except Exception:
                pass


def main():
    parser = argparse.ArgumentParser(description="Sherman St Guest Agent v2 (AF_VSOCK / SSH stdio)")
    parser.add_argument("--cid", type=int, default=DEFAULT_CID)
    parser.add_argument("--port", type=int, default=DEFAULT_PORT)
    parser.add_argument("--stdio", action="store_true")
    parser.add_argument("--root", type=str, default=os.path.expanduser("~"))
    parser.add_argument("--attach", action="store_true")
    parser.add_argument("--session-id", type=str, default="default")
    parser.add_argument("--daemon-socket", type=str, default="")
    parser.add_argument("--self-test", action="store_true")
    args = parser.parse_args()

    if args.self_test:
        sys.exit(run_self_test())

    if args.daemon_socket:
        run_daemon_socket(args.daemon_socket, args.root)
        return

    if args.stdio:
        if args.attach:
            serve_attach_relay("", args.root, args.session_id)
        else:
            serve_transport(FrameTransport.from_stdio(), args.root, emit_hello=True)
        return

    af_vsock = getattr(socket, "AF_VSOCK", 40)
    while True:
        sock = None
        try:
            sock = socket.socket(af_vsock, socket.SOCK_STREAM)
            sock.connect((args.cid, args.port))
            sys.stderr.write(f"shermanst-guest-agent connected to host vsock ({args.cid}:{args.port})\n")
            sys.stderr.flush()
            serve_transport(FrameTransport.from_socket(sock, v2_default=False), args.root, emit_hello=False)
        except OSError:
            pass
        finally:
            if sock is not None:
                try:
                    sock.close()
                except Exception:
                    pass
        time.sleep(2.0)


if __name__ == "__main__":
    main()
"""#

    static let installerShellScript: String = #"""
#!/bin/sh
set -eu
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
sudo mkdir -p /usr/local/bin
sudo cp "$SCRIPT_DIR/shermanst-guest-agent.py" /usr/local/bin/shermanst-guest-agent.py
sudo chmod 0755 /usr/local/bin/shermanst-guest-agent.py

if command -v systemctl >/dev/null 2>&1; then
  sudo tee /etc/systemd/system/shermanst-guest-agent.service >/dev/null <<'EOF'
[Unit]
Description=Sherman St Linux Guest Agent (AF_VSOCK)
After=network.target

[Service]
Type=simple
ExecStartPre=-/bin/sh -c 'if [ -f /mnt/shermanst-shared/shermanst-guest-agent.py ] && ! cmp -s /mnt/shermanst-shared/shermanst-guest-agent.py /usr/local/bin/shermanst-guest-agent.py; then cp /mnt/shermanst-shared/shermanst-guest-agent.py /usr/local/bin/shermanst-guest-agent.py && chmod 0755 /usr/local/bin/shermanst-guest-agent.py; fi'
ExecStart=/usr/bin/env python3 /usr/local/bin/shermanst-guest-agent.py --cid 2 --port 5050
Restart=always
RestartSec=2

[Install]
WantedBy=multi-user.target
EOF
  sudo systemctl daemon-reload
  sudo systemctl enable --now shermanst-guest-agent.service
  echo "Installed and started shermanst-guest-agent systemd service."
elif command -v rc-service >/dev/null 2>&1; then
  sudo tee /etc/init.d/shermanst-guest-agent >/dev/null <<'EOF'
#!/sbin/openrc-run
command="/usr/bin/env"
command_args="python3 /usr/local/bin/shermanst-guest-agent.py --cid 2 --port 5050"
command_background="yes"
pidfile="/run/shermanst-guest-agent.pid"
depend() {
    need localmount
}
EOF
  sudo chmod 0755 /etc/init.d/shermanst-guest-agent
  sudo rc-update add shermanst-guest-agent default
  sudo rc-service shermanst-guest-agent restart
  echo "Installed and started shermanst-guest-agent OpenRC service."
else
  nohup python3 /usr/local/bin/shermanst-guest-agent.py --cid 2 --port 5050 >/var/log/shermanst-guest-agent.log 2>&1 &
  echo "Started shermanst-guest-agent in background."
fi
"""#
}
