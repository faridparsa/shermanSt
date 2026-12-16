import Foundation

/// Cross-platform Python 3 Linux Guest Agent (`shermanst-guest-agent.py`)
/// and manual installer script staged inside each VM's shared VirtioFS directory.
///
/// Speaks the exact 4-byte big-endian length-prefixed JSON protocol defined by
/// `AgentVMVsockFrameCodec` over `AF_VSOCK` (host CID 2, port 5050).
enum LinuxGuestAgentScript {
    static let fileName = "shermanst-guest-agent.py"
    static let installerFileName = "install-guest-agent.sh"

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
Sherman St Cross-Platform Linux Guest Agent (pure Python 3 stdlib).

Connects outbound to host Virtio AF_VSOCK (CID 2, port 5050) and handles
4-byte big-endian length-prefixed JSON frames matching AgentVMVsockFrameCodec.
"""

import argparse
import base64
import glob
import json
import os
import platform
import shlex
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time

DEFAULT_CID = 2
DEFAULT_PORT = 5050
HEADER_BYTES = 4
MAX_PAYLOAD_BYTES = 1_048_576
MAX_CAPTURE_BYTES = 128 * 1024
MAX_IMAGE_RAW_BYTES = 700_000
MAX_CLIPBOARD_BYTES = 65_536
DEFAULT_PATH = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"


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
    return f"Linux {platform.machine()} ({platform.release()})"


def probe_display_geometry(env: dict):
    search_path = env.get("PATH") or DEFAULT_PATH
    xrandr = shutil.which("xrandr", path=search_path)
    if xrandr:
        try:
            proc = subprocess.run(
                [xrandr, "--current"],
                env=env,
                capture_output=True,
                text=True,
                timeout=3,
            )
            if proc.returncode == 0:
                for line in proc.stdout.splitlines():
                    if " connected" in line:
                        for token in line.split():
                            if "x" in token and "+" in token:
                                dims = token.split("+", 1)[0]
                                parts = dims.split("x")
                                if len(parts) == 2 and parts[0].isdigit() and parts[1].isdigit():
                                    return int(parts[0]), int(parts[1])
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
                timeout=3,
            )
            if proc.returncode == 0:
                for line in proc.stdout.splitlines():
                    if "dimensions:" in line:
                        dims = line.split("dimensions:", 1)[1].strip().split()[0]
                        parts = dims.split("x")
                        if len(parts) == 2 and parts[0].isdigit() and parts[1].isdigit():
                            return int(parts[0]), int(parts[1])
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
                timeout=3,
            )
            if proc.returncode == 0:
                parts = proc.stdout.strip().split()
                if len(parts) >= 2 and parts[0].isdigit() and parts[1].isdigit():
                    return int(parts[0]), int(parts[1])
        except Exception:
            pass
    return None


def gui_environment_and_geometry() -> tuple[dict, int, int, bool]:
    base_env = ensure_standard_path(os.environ.copy())

    displays = []
    if base_env.get("DISPLAY"):
        displays.append(base_env["DISPLAY"])
    if ":0" not in displays:
        displays.append(":0")
    for sock_path in sorted(glob.glob("/tmp/.X11-unix/X*")):
        suffix = os.path.basename(sock_path)[1:]
        if suffix.isdigit():
            candidate_display = f":{suffix}"
            if candidate_display not in displays:
                displays.append(candidate_display)

    raw_xauths = []
    if base_env.get("XAUTHORITY"):
        raw_xauths.append(base_env["XAUTHORITY"])
    raw_xauths.extend([
        os.path.join(os.path.expanduser("~"), ".Xauthority"),
        "/home/sherman/.Xauthority",
        "/run/lightdm/root/:0",
        "/var/run/lightdm/root/:0",
    ])
    raw_xauths.extend(sorted(glob.glob("/home/*/.Xauthority")))
    raw_xauths.extend(sorted(glob.glob("/run/lightdm/*/:0")))
    raw_xauths.extend(sorted(glob.glob("/run/user/*/gdm/Xauthority")))

    xauths = []
    for candidate in raw_xauths:
        if candidate in xauths:
            continue
        try:
            if os.path.isfile(candidate) and os.access(candidate, os.R_OK):
                xauths.append(candidate)
        except OSError:
            continue
    xauths.append(None)

    for disp in displays:
        for xauth in xauths:
            trial_env = base_env.copy()
            trial_env["DISPLAY"] = disp
            if xauth is not None:
                trial_env["XAUTHORITY"] = xauth
            else:
                trial_env.pop("XAUTHORITY", None)
            dims = probe_display_geometry(trial_env)
            if dims is not None:
                return trial_env, dims[0], dims[1], True

    fallback_env = base_env.copy()
    fallback_env["DISPLAY"] = displays[0] if displays else ":0"
    first_xauth = next((x for x in xauths if x is not None), None)
    if first_xauth is not None:
        fallback_env["XAUTHORITY"] = first_xauth
    for disp in displays:
        display_num = disp.lstrip(":").split(".", 1)[0]
        if display_num.isdigit() and os.path.exists(f"/tmp/.X11-unix/X{display_num}"):
            fallback_env["DISPLAY"] = disp
            return fallback_env, 1920, 1080, True
    return fallback_env, 1920, 1080, False


def gui_environment() -> dict:
    return gui_environment_and_geometry()[0]


def detect_display_geometry(env: dict) -> tuple[int, int, bool]:
    dims = probe_display_geometry(ensure_standard_path(env.copy()))
    if dims is not None:
        return dims[0], dims[1], True
    display_val = env.get("DISPLAY", ":0").lstrip(":").split(".", 1)[0]
    if display_val.isdigit() and os.path.exists(f"/tmp/.X11-unix/X{display_val}"):
        return 1920, 1080, True
    return 1920, 1080, False


def has_gui_input_tools(env=None) -> bool:
    search_path = (env or ensure_standard_path(os.environ.copy())).get("PATH") or DEFAULT_PATH
    return shutil.which("xdotool", path=search_path) is not None


def has_screen_capture_tools(env=None) -> bool:
    search_path = (env or ensure_standard_path(os.environ.copy())).get("PATH") or DEFAULT_PATH
    return any(shutil.which(cmd, path=search_path) is not None for cmd in ("scrot", "import", "grim"))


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


def send_frame(sock: socket.socket, write_lock: threading.Lock, obj: dict) -> bool:
    raw = json.dumps(obj, separators=(",", ":"), sort_keys=True).encode("utf-8")
    if not raw or len(raw) > MAX_PAYLOAD_BYTES:
        return False
    frame = struct.pack(">I", len(raw)) + raw
    try:
        with write_lock:
            sock.sendall(frame)
        return True
    except OSError:
        return False


def recv_exact(sock: socket.socket, count: int):
    chunks = bytearray()
    while len(chunks) < count:
        try:
            data = sock.recv(count - len(chunks))
        except OSError:
            return None
        if not data:
            return None
        chunks.extend(data)
    return bytes(chunks)


def recv_frame(sock: socket.socket):
    header = recv_exact(sock, HEADER_BYTES)
    if header is None:
        return None
    (length,) = struct.unpack(">I", header)
    if length <= 0 or length > MAX_PAYLOAD_BYTES:
        return None
    payload = recv_exact(sock, length)
    if payload is None:
        return None
    try:
        return json.loads(payload.decode("utf-8"))
    except Exception:
        return None


def map_linux_key(key: str) -> str:
    lower = key.strip().lower()
    mapping = {
        "cmd": "Super_L",
        "command": "Super_L",
        "super": "Super_L",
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
        "up": "Up",
        "down": "Down",
        "left": "Left",
        "right": "Right",
        "home": "Home",
        "end": "End",
        "pageup": "Prior",
        "pagedown": "Next",
    }
    return mapping.get(lower, key.strip())


def handle_ping(req_id: str) -> dict:
    env, width, height, has_display = gui_environment_and_geometry()
    gui_ready = has_display and has_gui_input_tools(env)
    capture_ready = has_display and has_screen_capture_tools(env)
    meta = {
        "status": "ready",
        "platform": "linux",
        "accessibility_granted": gui_ready,
        "screen_recording_granted": capture_ready,
        "has_display": has_display,
        "logical_width": width,
        "logical_height": height,
        "guest_pid": os.getpid(),
        "os_version": read_os_pretty_name(),
    }
    return make_result(req_id, ok=True, text="ready", metadata=meta)


def handle_terminal_run(req_id: str, args: dict, sock: socket.socket, write_lock: threading.Lock) -> dict:
    command = args.get("command")
    if not isinstance(command, str) or not command.strip():
        return make_result(req_id, ok=False, error="terminal.run requires non-empty command.")

    cwd = args.get("working_directory")
    if not isinstance(cwd, str) or not cwd.strip() or not os.path.isdir(cwd):
        cwd = os.path.expanduser("~")
        if not os.path.isdir(cwd):
            cwd = "/"

    timeout = args.get("timeout_seconds", 60)
    try:
        timeout = max(1, min(300, int(timeout)))
    except Exception:
        timeout = 60

    shell = "/bin/bash" if os.path.exists("/bin/bash") else "/bin/sh"
    shell_args = [shell, "-lc", command] if shell.endswith("bash") else [shell, "-c", command]

    env = os.environ.copy()
    env.setdefault("PATH", "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin")
    env.setdefault("TERM", "xterm-256color")
    env.setdefault("LANG", "C.UTF-8")

    try:
        proc = subprocess.Popen(
            shell_args,
            cwd=cwd,
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            start_new_session=True,
        )
    except OSError as exc:
        return make_result(req_id, ok=False, error=f"Failed to launch command: {exc}")

    stdout_buf = bytearray()
    stderr_buf = bytearray()
    buf_lock = threading.Lock()

    def pump(stream, kind_name: str, target_buf: bytearray):
        if stream is None:
            return
        while True:
            chunk = stream.read(4096)
            if not chunk:
                break
            with buf_lock:
                if len(target_buf) < MAX_CAPTURE_BYTES:
                    remaining = MAX_CAPTURE_BYTES - len(target_buf)
                    target_buf.extend(chunk[:remaining])
            text = chunk.decode("utf-8", errors="replace")
            if text:
                send_frame(
                    sock,
                    write_lock,
                    {
                        "id": req_id,
                        "kind": kind_name,
                        "ok": True,
                        "text": text,
                    },
                )

    t_out = threading.Thread(target=pump, args=(proc.stdout, "stdout_chunk", stdout_buf), daemon=True)
    t_err = threading.Thread(target=pump, args=(proc.stderr, "stderr_chunk", stderr_buf), daemon=True)
    t_out.start()
    t_err.start()

    timed_out = False
    try:
        proc.wait(timeout=timeout)
    except subprocess.TimeoutExpired:
        timed_out = True
        try:
            proc.terminate()
            proc.wait(timeout=2)
        except Exception:
            try:
                proc.kill()
            except Exception:
                pass

    t_out.join(timeout=2)
    t_err.join(timeout=2)

    stdout_text = stdout_buf.decode("utf-8", errors="replace")
    stderr_text = stderr_buf.decode("utf-8", errors="replace")
    exit_code = int(proc.returncode if proc.returncode is not None else -1)

    return make_result(
        req_id,
        ok=(not timed_out and exit_code == 0),
        text=stdout_text,
        metadata={
            "exit_code": exit_code,
            "stdout": stdout_text,
            "stderr": stderr_text,
            "timed_out": timed_out,
            "working_directory": cwd,
        },
    )


def handle_clipboard_get(req_id: str) -> dict:
    env = gui_environment()
    search_path = env.get("PATH") or DEFAULT_PATH
    xclip = shutil.which("xclip", path=search_path)
    xsel = shutil.which("xsel", path=search_path)
    if xclip:
        proc = subprocess.run(
            [xclip, "-selection", "clipboard", "-o"],
            env=env,
            capture_output=True,
            timeout=3,
        )
        content = proc.stdout.decode("utf-8", errors="replace") if proc.returncode == 0 else ""
    elif xsel:
        proc = subprocess.run(
            [xsel, "--clipboard", "--output"],
            env=env,
            capture_output=True,
            timeout=3,
        )
        content = proc.stdout.decode("utf-8", errors="replace") if proc.returncode == 0 else ""
    else:
        return make_result(req_id, ok=False, error="Clipboard tools (xclip/xsel) not installed in Linux VM.")

    bounded = content.encode("utf-8")[:MAX_CLIPBOARD_BYTES].decode("utf-8", errors="ignore")
    return make_result(
        req_id,
        ok=True,
        text=bounded,
        metadata={"byte_count": len(bounded.encode("utf-8"))},
    )


def handle_clipboard_set(req_id: str, args: dict) -> dict:
    text = args.get("text")
    if not isinstance(text, str):
        return make_result(req_id, ok=False, error="clipboard.set requires string text.")
    bounded = text.encode("utf-8")[:MAX_CLIPBOARD_BYTES].decode("utf-8", errors="ignore")
    env = gui_environment()
    search_path = env.get("PATH") or DEFAULT_PATH
    xclip = shutil.which("xclip", path=search_path)
    xsel = shutil.which("xsel", path=search_path)
    if xclip:
        cmd = [xclip, "-selection", "clipboard", "-i"]
    elif xsel:
        cmd = [xsel, "--clipboard", "--input"]
    else:
        return make_result(req_id, ok=False, error="Clipboard tools (xclip/xsel) not installed in Linux VM.")
    proc = subprocess.run(cmd, input=bounded.encode("utf-8"), env=env, capture_output=True, timeout=3)
    if proc.returncode != 0:
        return make_result(req_id, ok=False, error="Failed to update X11 clipboard.")
    nbytes = len(bounded.encode("utf-8"))
    return make_result(
        req_id,
        ok=True,
        text=f"Pushed {nbytes} byte(s) to VM clipboard.",
        metadata={"byte_count": nbytes},
    )


def handle_screen_capture(req_id: str, args: dict) -> dict:
    env, logical_w, logical_h, has_display = gui_environment_and_geometry()
    search_path = env.get("PATH") or DEFAULT_PATH
    scrot_bin = shutil.which("scrot", path=search_path)
    import_bin = shutil.which("import", path=search_path)
    grim_bin = shutil.which("grim", path=search_path)
    convert_bin = shutil.which("convert", path=search_path)
    if not has_display or not (scrot_bin or import_bin or grim_bin):
        tools_found = [name for name, path in (("scrot", scrot_bin), ("import", import_bin), ("grim", grim_bin)) if path]
        return make_result(
            req_id,
            ok=False,
            error=(
                f"No graphical display/scrot detected in this Linux VM "
                f"(has_display={has_display}, DISPLAY={env.get('DISPLAY')!r}, "
                f"XAUTHORITY={env.get('XAUTHORITY')!r}, tools={tools_found})."
            ),
        )
    max_width = max(320, min(1920, int(args.get("max_width") or 1280)))
    fmt = "png" if args.get("format") == "png" else "jpeg"
    ext = "png" if fmt == "png" else "jpg"
    mime = "image/png" if fmt == "png" else "image/jpeg"

    with tempfile.TemporaryDirectory() as tmpdir:
        raw_path = os.path.join(tmpdir, f"capture.{ext}")
        scaled_path = os.path.join(tmpdir, f"scaled.{ext}")

        if scrot_bin:
            proc = subprocess.run([scrot_bin, "-z", raw_path], env=env, capture_output=True, text=True, timeout=6)
        elif import_bin:
            proc = subprocess.run([import_bin, "-window", "root", raw_path], env=env, capture_output=True, text=True, timeout=6)
        else:
            proc = subprocess.run([grim_bin, raw_path], env=env, capture_output=True, text=True, timeout=6)

        if proc.returncode != 0 or not os.path.exists(raw_path):
            return make_result(
                req_id,
                ok=False,
                error=f"Linux screen capture failed (DISPLAY={env.get('DISPLAY')!r}, XAUTHORITY={env.get('XAUTHORITY')!r}): {proc.stderr.strip()}",
            )

        final_path = raw_path
        img_w, img_h = logical_w, logical_h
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
            r = subprocess.run(
                [convert_bin, final_path, "-resize", "960x", "-quality", "60", fallback_jpg],
                env=env,
                capture_output=True,
                timeout=5,
            )
            if r.returncode == 0 and os.path.exists(fallback_jpg):
                with open(fallback_jpg, "rb") as fh:
                    data = fh.read()
                mime = "image/jpeg"

        if len(data) > MAX_IMAGE_RAW_BYTES:
            return make_result(req_id, ok=False, error="Linux screenshot exceeded 1 MiB vsock frame budget.")

        return make_result(
            req_id,
            ok=True,
            image_b64=base64.b64encode(data).decode("ascii"),
            image_mime=mime,
            metadata={
                "display_id": 1,
                "logical_width": logical_w,
                "logical_height": logical_h,
                "scale_factor": 1.0,
                "image_width": img_w,
                "image_height": img_h,
                "redacted_window_count": 0,
            },
        )


def handle_gui_action(req_id: str, method: str, args: dict) -> dict:
    env, logical_w, logical_h, _ = gui_environment_and_geometry()
    search_path = env.get("PATH") or DEFAULT_PATH
    xdotool = shutil.which("xdotool", path=search_path)
    if not xdotool:
        return make_result(req_id, ok=False, error="xdotool is not installed in this Linux VM (use Desktop GUI variant or install xdotool).")

    if method == "gui.click":
        x, y = args.get("x"), args.get("y")
        if x is None or y is None:
            return make_result(req_id, ok=False, error="gui.click requires numeric x and y.")
        button = str(args.get("button") or "left").lower()
        ix, iy = int(round(float(x))), int(round(float(y)))
        if button == "right":
            cmd = [xdotool, "mousemove", "--sync", str(ix), str(iy), "click", "3"]
        elif button == "double":
            cmd = [xdotool, "mousemove", "--sync", str(ix), str(iy), "click", "--repeat", "2", "1"]
        else:
            cmd = [xdotool, "mousemove", "--sync", str(ix), str(iy), "click", "1"]
        proc = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=5)
        if proc.returncode != 0:
            return make_result(req_id, ok=False, error=proc.stderr.strip() or "xdotool click failed.")
        return make_result(
            req_id,
            ok=True,
            text=f"Clicked ({ix}, {iy}) [{button}].",
            metadata={"logical_width": logical_w, "logical_height": logical_h},
        )

    if method == "gui.type":
        text = args.get("text")
        if not isinstance(text, str):
            return make_result(req_id, ok=False, error="gui.type requires string text.")
        press_enter = bool(args.get("press_enter", False))
        proc = subprocess.run(
            [xdotool, "type", "--clearmodifiers", "--delay", "8", "--", text],
            env=env,
            capture_output=True,
            text=True,
            timeout=10,
        )
        if proc.returncode != 0:
            return make_result(req_id, ok=False, error=proc.stderr.strip() or "xdotool type failed.")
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
        return make_result(
            req_id,
            ok=True,
            text=f"Scrolled at ({ix}, {iy}) delta=({dx}, {dy}).",
            metadata={"logical_width": logical_w, "logical_height": logical_h},
        )

    return make_result(req_id, ok=False, error=f"Unsupported GUI method: {method}")


def handle_app_open(req_id: str, args: dict) -> dict:
    app_id = args.get("bundle_identifier")
    if not isinstance(app_id, str) or not app_id.strip():
        return make_result(req_id, ok=False, error="app.open requires bundle_identifier / application name.")
    target = app_id.strip()
    env = gui_environment()
    search_path = env.get("PATH") or DEFAULT_PATH
    candidate = target.split(".")[-1] if "." in target else target
    exe = (
        shutil.which(target, path=search_path)
        or shutil.which(candidate.lower(), path=search_path)
        or shutil.which("xdg-open", path=search_path)
    )
    if not exe:
        return make_result(req_id, ok=False, error=f"Application '{target}' not found in Linux VM.")
    cmd = [exe, target] if exe.endswith("xdg-open") else [exe]
    try:
        subprocess.Popen(cmd, env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
        return make_result(req_id, ok=True, text=f"Launched {target} in Linux VM.")
    except OSError as exc:
        return make_result(req_id, ok=False, error=f"Failed launching '{target}': {exc}")


def serve_connection(sock: socket.socket):
    write_lock = threading.Lock()
    while True:
        req = recv_frame(sock)
        if req is None:
            break
        req_id = str(req.get("id") or "")
        method = str(req.get("method") or "")
        args = req.get("arguments") or {}
        if not isinstance(args, dict):
            args = {}

        if method in ("ping", "status"):
            resp = handle_ping(req_id)
        elif method == "terminal.run":
            resp = handle_terminal_run(req_id, args, sock, write_lock)
        elif method == "clipboard.get":
            resp = handle_clipboard_get(req_id)
        elif method == "clipboard.set":
            resp = handle_clipboard_set(req_id, args)
        elif method == "screen.capture":
            resp = handle_screen_capture(req_id, args)
        elif method in ("gui.click", "gui.type", "gui.hotkey", "gui.scroll"):
            resp = handle_gui_action(req_id, method, args)
        elif method == "app.open":
            resp = handle_app_open(req_id, args)
        else:
            resp = make_result(req_id, ok=False, error=f"Unknown method: {method}")

        send_frame(sock, write_lock, resp)


def run_self_test() -> int:
    s_host, s_guest = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
    server_thread = threading.Thread(target=serve_connection, args=(s_guest,), daemon=True)
    server_thread.start()
    lock = threading.Lock()

    try:
        assert send_frame(s_host, lock, {"id": "1", "method": "ping", "arguments": {}})
        ping_resp = recv_frame(s_host)
        assert ping_resp and ping_resp.get("ok") is True
        assert ping_resp.get("metadata", {}).get("platform") == "linux"

        assert send_frame(
            s_host,
            lock,
            {"id": "2", "method": "terminal.run", "arguments": {"command": "echo hello-shermanst"}},
        )
        chunks = []
        final_resp = None
        while True:
            msg = recv_frame(s_host)
            assert msg is not None
            if msg.get("kind") in ("stdout_chunk", "stderr_chunk"):
                chunks.append(msg.get("text", ""))
            else:
                final_resp = msg
                break
        assert final_resp and final_resp.get("ok") is True
        assert "hello-shermanst" in (final_resp.get("text") or "")
        print("PASS: shermanst-guest-agent.py self-test succeeded.")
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
    parser = argparse.ArgumentParser(description="Sherman St Linux Guest Agent (AF_VSOCK)")
    parser.add_argument("--cid", type=int, default=DEFAULT_CID)
    parser.add_argument("--port", type=int, default=DEFAULT_PORT)
    parser.add_argument("--self-test", action="store_true")
    args = parser.parse_args()

    if args.self_test:
        sys.exit(run_self_test())

    af_vsock = getattr(socket, "AF_VSOCK", 40)
    while True:
        sock = None
        try:
            sock = socket.socket(af_vsock, socket.SOCK_STREAM)
            sock.connect((args.cid, args.port))
            sys.stderr.write(f"shermanst-guest-agent connected to host vsock ({args.cid}:{args.port})\n")
            sys.stderr.flush()
            serve_connection(sock)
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
ExecStart=/usr/bin/python3 /usr/local/bin/shermanst-guest-agent.py --cid 2 --port 5050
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
command="/usr/bin/python3"
command_args="/usr/local/bin/shermanst-guest-agent.py --cid 2 --port 5050"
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
