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
import errno
import glob
import hashlib
import json
import os
import platform
import select
import shlex
import shutil
import signal
import socket
import stat
import struct
import subprocess
import sys
import tempfile
import threading
import time

DEFAULT_CID = 2
DEFAULT_PORT = 5050
HEADER_BYTES = 4
V2_SUBHEADER_BYTES = 5
MAX_PAYLOAD_BYTES = 1_048_576
MAX_FILE_CHUNK_BYTES = 262_144
MAX_V2_BODY_BYTES = V2_SUBHEADER_BYTES + MAX_PAYLOAD_BYTES
MAX_CAPTURE_BYTES = 128 * 1024
MAX_IMAGE_RAW_BYTES = 700_000
MAX_CLIPBOARD_BYTES = 65_536
DEFAULT_PATH = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

KIND_RPC_REQUEST = 0x01
KIND_RPC_RESPONSE = 0x02
KIND_RPC_EVENT = 0x03
KIND_RPC_CANCEL = 0x04
KIND_FILE_CHUNK = 0x10
KIND_FILE_ACK = 0x11

VALID_FRAME_KINDS = {
    KIND_RPC_REQUEST,
    KIND_RPC_RESPONSE,
    KIND_RPC_EVENT,
    KIND_RPC_CANCEL,
    KIND_FILE_CHUNK,
    KIND_FILE_ACK,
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


def gui_environment_and_geometry() -> tuple:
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
    return fallback_env, 0, 0, False


def gui_environment() -> dict:
    return gui_environment_and_geometry()[0]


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
        raise PinnedRootError("Path contains null byte or non-string.")
    trimmed = rel_path
    if trimmed == "" or trimmed == ".":
        if allow_root_dot:
            return []
        raise PinnedRootError("Relative path cannot be empty.")
    if trimmed.startswith("/"):
        raise PinnedRootError("Absolute paths are forbidden inside pinned root.")
    parts = trimmed.split("/")
    out = []
    for part in parts:
        if part in ("", ".", ".."):
            raise PinnedRootError(f"Invalid path traversal component '{part}'.")
        out.append(part)
    return out


class PinnedRootFS:
    def __init__(self, root_path: str):
        real_root = os.path.realpath(os.path.expanduser(root_path))
        os.makedirs(real_root, mode=0o700, exist_ok=True)
        flags = os.O_RDONLY | getattr(os, "O_DIRECTORY", 0) | os.O_CLOEXEC
        self.root_path = real_root
        self.root_fd = os.open(real_root, flags)
        self.root_dev = os.fstat(self.root_fd).st_dev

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
                        raise PinnedRootError(f"Directory '{comp}' not found inside pinned root.")
                    try:
                        os.mkdir(comp, mode=0o755, dir_fd=cur_fd)
                    except FileExistsError:
                        pass
                    next_fd = os.open(comp, dir_flags, dir_fd=cur_fd)
                except OSError as exc:
                    if exc.errno in (errno.ELOOP, errno.EMLINK, errno.ENOTDIR):
                        raise PinnedRootError(f"Symlink or non-directory rejected at '{comp}'.")
                    raise PinnedRootError(f"Unable to open '{comp}': {exc}")
                st = os.fstat(next_fd)
                if not stat.S_ISDIR(st.st_mode) or st.st_dev != self.root_dev:
                    os.close(next_fd)
                    raise PinnedRootError(f"Cross-device or non-directory escape rejected at '{comp}'.")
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
                if exc.errno == errno.ELOOP:
                    raise PinnedRootError("Symbolic links cannot be read inside pinned root.")
                raise PinnedRootError(f"Unable to open '{rel_path}': {exc}")
            st = os.fstat(file_fd)
            if not stat.S_ISREG(st.st_mode):
                raise PinnedRootError("Target is not a regular file.")
            if st.st_dev != self.root_dev:
                raise PinnedRootError("Cross-device file rejected.")
            if st.st_size > max_bytes:
                raise PinnedRootError(f"File exceeds {max_bytes} byte limit.")
            raw = bytearray()
            while len(raw) <= max_bytes:
                chunk = os.read(file_fd, 65536)
                if not chunk:
                    break
                raw.extend(chunk)
            if len(raw) > max_bytes:
                raise PinnedRootError(f"File exceeded {max_bytes} byte read bound.")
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

    def write_file_atomic(self, rel_path: str, data: bytes) -> dict:
        if len(data) > MAX_PAYLOAD_BYTES:
            raise PinnedRootError("file.write exceeds 1 MiB limit.")
        comps = validate_relative_components(rel_path, allow_root_dot=False)
        parent_fd = self._open_dir_chain(comps[:-1], create_missing=True)
        leaf = comps[-1]
        tmp_name = f".shermanst.tmp.{os.getpid()}.{threading.get_ident()}"
        tmp_fd = -1
        try:
            try:
                existing_st = os.stat(leaf, dir_fd=parent_fd, follow_symlinks=False)
                if stat.S_ISLNK(existing_st.st_mode):
                    raise PinnedRootError("Refused to overwrite a symbolic link.")
            except FileNotFoundError:
                pass
            tmp_fd = os.open(
                tmp_name,
                os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC,
                0o600,
                dir_fd=parent_fd,
            )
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
            raise PinnedRootError("Items already in .shermanst-trash cannot be trashed again.")
        parent_fd = self._open_dir_chain(comps[:-1], create_missing=False)
        leaf = comps[-1]
        trash_fd = -1
        try:
            st = os.stat(leaf, dir_fd=parent_fd, follow_symlinks=False)
            if st.st_dev != self.root_dev:
                raise PinnedRootError("Cross-device item rejected.")
            trash_fd = self._open_dir_chain([".shermanst-trash"], create_missing=True)
            stamp = f"{int(time.time())}-{os.getpid()}-{leaf}"
            os.replace(leaf, stamp, src_dir_fd=parent_fd, dst_dir_fd=trash_fd)
            return {"trashed_path": "/".join(comps), "trash_entry": f".shermanst-trash/{stamp}"}
        except FileNotFoundError:
            raise PinnedRootError(f"Path '{rel_path}' not found inside pinned root.")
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
                raise PinnedRootError("Refused to overwrite a symbolic link.")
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
                raise PinnedRootError("Download target must be a regular file inside pinned root.")
            return file_fd, int(st.st_size), "/".join(comps)
        except OSError as exc:
            if file_fd >= 0:
                os.close(file_fd)
            raise PinnedRootError(f"Unable to open '{rel_path}' for bridge pull: {exc}")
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
            os.close(self.parent_fd)
            self.parent_fd = -1
            return True, actual_sha, None
        except OSError as exc:
            self.abort()
            return False, actual_sha, f"COMMIT_FAILED: {exc}"


# MARK: - Telemetry & Target App Inspection


def read_telemetry_snapshot(pinned_fs: PinnedRootFS, cwd: str) -> dict:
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

    _, width, height, has_display = gui_environment_and_geometry()
    return {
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
        "has_display": has_display,
        "logical_width": width,
        "logical_height": height,
    }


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


# MARK: - Agent Session & Handlers


class AgentSession:
    def __init__(self, pinned_fs: PinnedRootFS, transport: FrameTransport):
        self.pinned_fs = pinned_fs
        self.transport = transport
        self.cwd = pinned_fs.root_path
        self.lock = threading.Lock()
        self.active_procs = {}
        self.uploads = {}

    def build_hello_metadata(self) -> dict:
        env, width, height, has_display = gui_environment_and_geometry()
        gui_ready = has_display and has_gui_input_tools(env)
        capture_ready = has_display and has_screen_capture_tools(env)
        search_path = env.get("PATH") or DEFAULT_PATH
        clip_ready = has_display and (shutil.which("xclip", path=search_path) is not None or shutil.which("xsel", path=search_path) is not None)
        return {
            "status": "ready",
            "protocol_version": 2,
            "agent_sha256": AGENT_SHA256,
            "platform": platform.system().lower(),
            "os": read_os_pretty_name(),
            "os_version": read_os_pretty_name(),
            "arch": platform.machine(),
            "hostname": socket.gethostname(),
            "pinned_root_realpath": self.pinned_fs.root_path,
            "cwd": self.cwd,
            "has_display": has_display,
            "logical_width": width,
            "logical_height": height,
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

    def handle_cancel(self, payload_bytes: bytes):
        try:
            obj = json.loads(payload_bytes.decode("utf-8"))
        except Exception:
            return
        op_id = str(obj.get("operation_id") or "")
        if not op_id:
            return
        with self.lock:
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
                metadata=read_telemetry_snapshot(self.pinned_fs, self.cwd),
            )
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
                res = self.pinned_fs.read_file(rel)
                resp = make_result(req_id, ok=True, text=res["content_base64"], metadata=res)
            except PinnedRootError as exc:
                resp = make_result(req_id, ok=False, error=str(exc))
        elif method == "file.write":
            try:
                rel = str(args.get("path") or "")
                content = args.get("content")
                if not isinstance(content, str):
                    raise PinnedRootError("file.write requires UTF-8 string content.")
                res = self.pinned_fs.write_file_atomic(rel, content.encode("utf-8"))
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
            resp = handle_clipboard_get(req_id)
        elif method == "clipboard.set":
            resp = handle_clipboard_set(req_id, args)
        elif method == "screen.capture":
            resp = handle_screen_capture(req_id, args)
        elif method == "gui.inspect_target":
            env, _, _, has_display = gui_environment_and_geometry()
            if not has_display:
                resp = make_result(req_id, ok=False, error="HEADLESS_NO_DISPLAY: No active display detected.")
            else:
                meta = inspect_x11_target(env, args.get("x"), args.get("y"))
                resp = make_result(req_id, ok=True, text=meta.get("target_app") or "", metadata=meta)
        elif method in ("gui.click", "gui.type", "gui.hotkey", "gui.scroll"):
            resp = handle_gui_action(req_id, method, args)
        elif method == "app.open":
            resp = handle_app_open(req_id, args)
        else:
            resp = make_result(req_id, ok=False, error=f"Unknown method: {method}")

        self.transport.send_json(KIND_RPC_RESPONSE, resp, stream_id=stream_id)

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
        wrapped_cmd = f"{command}\n__sherman_ec=$?\npwd > {shlex.quote(cwd_track_file)}\nexit $__sherman_ec"
        shell_args = [shell, "-lc", wrapped_cmd] if shell.endswith("bash") else [shell, "-c", wrapped_cmd]

        env = os.environ.copy()
        env.setdefault("PATH", DEFAULT_PATH)
        env.setdefault("TERM", "xterm-256color")
        env.setdefault("LANG", "C.UTF-8")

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
                    self.transport.send_json(
                        KIND_RPC_EVENT if self.transport.v2_negotiated else KIND_RPC_RESPONSE,
                        {"id": req_id, "kind": kind_name, "ok": True, "text": text},
                        stream_id=stream_id,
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

        t_out.join(timeout=2)
        t_err.join(timeout=2)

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
                "working_directory": final_cwd,
            },
        )

    def _handle_begin_upload(self, req_id: str, stream_id: int, args: dict) -> dict:
        transfer_id = str(args.get("transfer_id") or req_id)
        x_stream_id = int(args.get("stream_id") or stream_id or 1)
        target_path = str(args.get("target_path") or "")
        expected_size = int(args.get("expected_size") or 0)
        expected_sha256 = str(args.get("expected_sha256") or "").strip().lower()
        if expected_size < 0 or len(expected_sha256) != 64:
            return make_result(req_id, ok=False, error="bridge.begin_upload requires valid expected_size and 64-char sha256.")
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


def handle_clipboard_get(req_id: str) -> dict:
    env, _, _, has_display = gui_environment_and_geometry()
    if not has_display:
        return make_result(req_id, ok=False, error="HEADLESS_NO_DISPLAY: No active display for clipboard access.")
    search_path = env.get("PATH") or DEFAULT_PATH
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


def handle_clipboard_set(req_id: str, args: dict) -> dict:
    text = args.get("text")
    if not isinstance(text, str):
        return make_result(req_id, ok=False, error="clipboard.set requires string text.")
    bounded = text.encode("utf-8")[:MAX_CLIPBOARD_BYTES].decode("utf-8", errors="ignore")
    env, _, _, has_display = gui_environment_and_geometry()
    if not has_display:
        return make_result(req_id, ok=False, error="HEADLESS_NO_DISPLAY: No active display for clipboard access.")
    search_path = env.get("PATH") or DEFAULT_PATH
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
        return make_result(req_id, ok=False, error="Failed to update X11 clipboard.")
    nbytes = len(bounded.encode("utf-8"))
    return make_result(req_id, ok=True, text=f"Pushed {nbytes} byte(s) to target clipboard.", metadata={"byte_count": nbytes})


def handle_screen_capture(req_id: str, args: dict) -> dict:
    env, logical_w, logical_h, has_display = gui_environment_and_geometry()
    if not has_display:
        return make_result(
            req_id,
            ok=False,
            error="HEADLESS_NO_DISPLAY: Remote host is headless or has no active graphical X11/Wayland display.",
        )
    search_path = env.get("PATH") or DEFAULT_PATH
    scrot_bin = shutil.which("scrot", path=search_path)
    import_bin = shutil.which("import", path=search_path)
    grim_bin = shutil.which("grim", path=search_path)
    convert_bin = shutil.which("convert", path=search_path)
    if not (scrot_bin or import_bin or grim_bin):
        return make_result(
            req_id,
            ok=False,
            error="No capture binary (scrot/import/grim) installed on remote host.",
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
            return make_result(req_id, ok=False, error=f"DISPLAY_DISCONNECTED: Screen capture failed: {proc.stderr.strip()}")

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
            r = subprocess.run([convert_bin, final_path, "-resize", "960x", "-quality", "60", fallback_jpg], env=env, capture_output=True, timeout=5)
            if r.returncode == 0 and os.path.exists(fallback_jpg):
                with open(fallback_jpg, "rb") as fh:
                    data = fh.read()
                mime = "image/jpeg"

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
                "scale_factor": 1.0,
                "image_width": img_w,
                "image_height": img_h,
                "redacted_window_count": 0,
            },
        )


def handle_gui_action(req_id: str, method: str, args: dict) -> dict:
    env, logical_w, logical_h, has_display = gui_environment_and_geometry()
    if not has_display:
        return make_result(req_id, ok=False, error="HEADLESS_NO_DISPLAY: No active graphical display on target.")
    search_path = env.get("PATH") or DEFAULT_PATH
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
        elif button == "double":
            cmd = [xdotool, "mousemove", "--sync", str(ix), str(iy), "click", "--repeat", "2", "1"]
        else:
            cmd = [xdotool, "mousemove", "--sync", str(ix), str(iy), "click", "1"]
        proc = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=5)
        if proc.returncode != 0:
            return make_result(req_id, ok=False, error=proc.stderr.strip() or "xdotool click failed.")
        return make_result(req_id, ok=True, text=f"Clicked ({ix}, {iy}) [{button}].", metadata={"logical_width": logical_w, "logical_height": logical_h})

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


def handle_app_open(req_id: str, args: dict) -> dict:
    app_id = args.get("bundle_identifier")
    if not isinstance(app_id, str) or not app_id.strip():
        return make_result(req_id, ok=False, error="app.open requires bundle_identifier / application name.")
    target = app_id.strip()
    env, _, _, has_display = gui_environment_and_geometry()
    if not has_display:
        return make_result(req_id, ok=False, error="HEADLESS_NO_DISPLAY: Cannot open GUI application on a headless host.")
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
        with session.lock:
            for transfer in list(session.uploads.values()):
                transfer.abort()
            session.uploads.clear()
        pinned_fs.close()


def serve_attach_relay(sock_path: str, pinned_root: str, session_id: str):
    cache_dir = os.path.join(os.path.expanduser("~"), ".cache", "shermanst")
    os.makedirs(cache_dir, mode=0o700, exist_ok=True)
    os.chmod(cache_dir, 0o700)
    resolved_sock = os.path.abspath(os.path.expanduser(sock_path or os.path.join(cache_dir, f"session-{session_id}.sock")))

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
        try:
            if os.path.exists(resolved_sock):
                os.unlink(resolved_sock)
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
    finally:
        client.close()


def run_daemon_socket(sock_path: str, pinned_root: str):
    parent = os.path.dirname(sock_path)
    os.makedirs(parent, mode=0o700, exist_ok=True)
    os.chmod(parent, 0o700)
    if os.path.exists(sock_path):
        os.unlink(sock_path)
    srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    srv.bind(sock_path)
    os.chmod(sock_path, 0o600)
    srv.listen(4)
    pinned_fs = PinnedRootFS(pinned_root)
    shared_cwd = {"cwd": pinned_fs.root_path}
    try:
        while True:
            conn, _ = srv.accept()
            t = FrameTransport.from_socket(conn, v2_default=True)
            session = AgentSession(pinned_fs, t)
            session.cwd = shared_cwd["cwd"]
            t.send_json(KIND_RPC_EVENT, {"kind": "hello", "ok": True, "metadata": session.build_hello_metadata()}, stream_id=0)
            while True:
                frame = t.recv_frame()
                if frame is None:
                    break
                kind, stream_id, payload = frame
                if kind == KIND_RPC_CANCEL:
                    session.handle_cancel(payload)
                elif kind == KIND_FILE_CHUNK:
                    session.handle_file_chunk(stream_id, payload)
                elif kind == KIND_RPC_REQUEST:
                    req = json.loads(payload.decode("utf-8"))
                    session.handle_request(stream_id, req)
                    shared_cwd["cwd"] = session.cwd
            conn.close()
    finally:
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
            assert sym["ok"] is False
            trav = rpc_roundtrip("t-trav", "file.read", {"path": "../outside/secret.txt"})
            assert trav["ok"] is False
            abs_esc = rpc_roundtrip("t-abs", "file.read", {"path": secret_outside})
            assert abs_esc["ok"] is False
            perm = rpc_roundtrip("t-del", "file.permanent_delete", {"path": "sub/hello.txt"})
            assert perm["ok"] is False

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

            print("PASS: shermanst-guest-agent.py self-test succeeded (11 checks).")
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
