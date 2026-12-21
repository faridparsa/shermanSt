#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
SWIFT_FLAGS=()
if [[ -n "${SHERMANST_SWIFTPM_CACHE_DIR:-}" ]]; then
  SWIFT_FLAGS=(
    --disable-sandbox
    --cache-path "$SHERMANST_SWIFTPM_CACHE_DIR/swiftpm-cache"
    --config-path "$SHERMANST_SWIFTPM_CACHE_DIR/swiftpm-config"
    --security-path "$SHERMANST_SWIFTPM_CACHE_DIR/swiftpm-security"
  )
fi
if [[ -n "${SHERMANST_SCRATCH_PATH:-}" ]]; then
  SWIFT_FLAGS+=(--scratch-path "$SHERMANST_SCRATCH_PATH")
fi
swift build ${SWIFT_FLAGS[@]+"${SWIFT_FLAGS[@]}"} --product ShermanStMCPServer
BIN_DIR="$(swift build ${SWIFT_FLAGS[@]+"${SWIFT_FLAGS[@]}"} --show-bin-path)"
SHERMANST_MCP_BIN="$BIN_DIR/ShermanStMCPServer" python3 - <<'PYTEST'
import json
import os
import socket
import subprocess
import tempfile
import threading

binary = os.path.abspath(os.environ["SHERMANST_MCP_BIN"])
version = "2026-07-28"
clean_env = {key: os.environ[key] for key in ("PATH", "HOME", "TMPDIR", "LANG", "LC_ALL", "LC_CTYPE", "TERM") if key in os.environ}

def request(identifier, method, protocol_version=version, capabilities=None, extra=None):
    params = {"_meta": {
        "io.modelcontextprotocol/protocolVersion": protocol_version,
        "io.modelcontextprotocol/clientCapabilities": {} if capabilities is None else capabilities,
        "io.modelcontextprotocol/clientInfo": {"name": "ShermanStProtocolCheck", "version": "1"}
    }}
    if extra:
        params.update(extra)
    return {"jsonrpc": "2.0", "id": identifier, "method": method, "params": params}

def read_line(connection, maximum=4096):
    data = bytearray()
    while len(data) <= maximum:
        byte = connection.recv(1)
        if not byte:
            raise AssertionError("peer closed before completing handshake")
        if byte == b"\n":
            return bytes(data).rstrip(b"\r")
        data.extend(byte)
    raise AssertionError("peer hello exceeded bound")

def run_with_peer(wire, env=None, peer_mode="ready"):
    env = clean_env if env is None else env
    with tempfile.TemporaryDirectory(prefix="sp-") as created_directory:
        directory = os.path.realpath(created_directory)
        path = os.path.join(directory, "peer.sock")
        listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        listener.bind(path)
        os.chmod(path, 0o600)
        listener.listen(1)
        errors = []

        def serve():
            try:
                listener.settimeout(5)
                connection, _ = listener.accept()
                with connection:
                    connection.settimeout(5)
                    hello = json.loads(read_line(connection))
                    assert hello == {"type": "hello", "version": 1}, hello
                    if peer_mode == "reject":
                        connection.sendall(b'{"type":"denied","version":1}\n')
                        return
                    if peer_mode == "wrong-version":
                        connection.sendall(b'{"type":"ready","version":2}\n')
                        return
                    if peer_mode == "extra-field":
                        connection.sendall(b'{"type":"ready","version":1,"peer":"untrusted"}\n')
                        return
                    connection.sendall(b'{"type":"ready","version":1}\n')
                    if peer_mode == "unexpected-data":
                        connection.sendall(b'{"type":"request","method":"tools/call"}\n')
                        return
                    if peer_mode == "close":
                        return
                    if peer_mode in ("dispatch-disabled", "reserved-without-dispatch", "duplicate-in-flight", "completed-duplicate", "reconciliation-required"):
                        header = connection.recv(14)
                        assert len(header) == 14 and header[0] == 1 and header[1] == 1, header
                        sequence = int.from_bytes(header[2:10], "big")
                        payload_length = int.from_bytes(header[10:14], "big")
                        payload = bytearray()
                        while len(payload) < payload_length:
                            chunk = connection.recv(payload_length - len(payload))
                            assert chunk, "helper closed before forwarding complete tools/call"
                            payload.extend(chunk)
                        forwarded = json.loads(payload)
                        assert forwarded["method"] == "tools/call", forwarded
                        assert forwarded["params"]["name"] == "file.list", forwarded
                        response_status = {
                            "dispatch-disabled": "dispatch_unavailable",
                            "reserved-without-dispatch": "reserved",
                            "duplicate-in-flight": "duplicate_in_flight",
                            "completed-duplicate": "completed_duplicate",
                            "reconciliation-required": "reconciliation_required"
                        }[peer_mode]
                        response = {"status": response_status, "operation_id": "synthetic-reservation-only"}
                        response_payload = json.dumps(response, separators=(",", ":")).encode()
                        frame = (bytes((1, 2)) + sequence.to_bytes(8, "big")
                                 + len(response_payload).to_bytes(4, "big") + response_payload)
                        connection.sendall(frame)
                    while connection.recv(4096):
                        pass
            except Exception as error:
                errors.append(str(error))
            finally:
                listener.close()

        thread = threading.Thread(target=serve, daemon=True)
        thread.start()
        completed = subprocess.run(
            [binary, "--peer-socket", path],
            input=wire,
            text=True,
            capture_output=True,
            timeout=8,
            check=False,
            env=env
        )
        thread.join(timeout=8)
        assert not thread.is_alive(), "fake peer did not terminate"
        assert not errors, errors
        return completed

messages = [
    request("discover-1", "server/discover"),
    request(2, "ping"),
    request(3, "tools/list"),
    request(4, "ping", protocol_version="1900-01-01"),
    request(5, "ping", capabilities=None, extra={"_meta": {
        "io.modelcontextprotocol/protocolVersion": version
    }}),
    {"jsonrpc": "2.0", "method": "notifications/cancelled", "params": {"requestId": "unused"}},
    {"jsonrpc": "2.0", "id": 6, "method": "ping", "params": {"_meta": {
        "io.modelcontextprotocol/protocolVersion": version,
        "io.modelcontextprotocol/clientCapabilities": {}
    }}},
]
wire = "".join(json.dumps(message, separators=(",", ":")) + chr(10) for message in messages)
completed = run_with_peer(wire)
assert completed.returncode == 0, completed.stderr
responses = [json.loads(line) for line in completed.stdout.splitlines()]
assert len(responses) == 6, (len(responses), completed.stdout, completed.stderr)

by_id = {response.get("id"): response for response in responses}
discovery = by_id["discover-1"]["result"]
assert discovery["resultType"] == "complete"
assert discovery["supportedVersions"] == [version]
assert discovery["capabilities"] == {"tools": {"listChanged": False}}, discovery["capabilities"]
assert discovery["cacheScope"] == "private" and discovery["ttlMs"] == 0
assert discovery["_meta"]["io.modelcontextprotocol/serverInfo"]["name"] == "Sherman St"
assert by_id[2]["result"]["resultType"] == "complete"
tool_names = [tool["name"] for tool in by_id[3]["result"]["tools"]]
assert tool_names == [
    "file.list",
    "file.read",
    "file.write",
    "file.move_to_trash",
    "app.open",
    "terminal.run",
    "terminal.cancel",
    "screen.capture",
    "gui.click",
    "gui.drag",
    "gui.type",
    "gui.hotkey",
    "gui.scroll",
    "run.start",
    "run.complete",
    "bridge.push_to_target",
    "bridge.pull_from_target",
    "session.wait",
    "target.list",
    "target.select",
    "gui.inspect",
    "gui.click_element",
    "gui.type_element",
    "screen.ocr",
    "screen.wait_for",
    "app.list",
    "app.quit",
    "window.list",
    "window.focus",
    "window.move",
    "window.resize",
    "window.minimize",
    "gui.move",
    "gui.mouse_down",
    "gui.mouse_up",
    "gui.key_down",
    "gui.key_up",
    "gui.cursor",
    "clipboard.read",
    "clipboard.write",
    "browser.navigate",
    "browser.read_dom",
    "browser.click",
    "browser.fill",
    "browser.eval_js",
    "file.stat",
    "file.mkdir",
    "file.copy",
    "file.rename",
    "file.edit",
    "file.search",
    "file.grep",
    "terminal.spawn",
    "terminal.stdin",
    "terminal.poll",
    "macos.applescript",
    "windows.registry_read",
    "session.record_start",
    "session.record_stop",
    "target.forward_port",
    "target.list_forwards",
    "target.close_forward",
], tool_names
assert "file.permanent_delete" not in tool_names
assert by_id[4]["error"]["code"] == -32022
assert by_id[4]["error"]["data"]["supported"] == [version]
assert by_id[5]["error"]["code"] == -32602
assert by_id[6]["result"]["resultType"] == "complete"

malformed = run_with_peer("{bad}" + chr(10))
assert malformed.returncode == 0
malformed_response = json.loads(malformed.stdout)
assert malformed_response["error"]["code"] == -32700

unterminated = run_with_peer('{"jsonrpc":"2.0"}')
assert unterminated.returncode == 1
assert unterminated.stdout == ""

oversized = run_with_peer("x" * (8 * 1_048_576 + 1))
assert oversized.returncode == 1
assert oversized.stdout == ""

for mode in ("reject", "wrong-version", "extra-field", "close", "unexpected-data"):
    rejected = run_with_peer("", peer_mode=mode)
    assert rejected.returncode == 78, (mode, rejected.returncode, rejected.stderr)
    assert rejected.stdout == ""

missing_peer = subprocess.run(
    [binary, "--peer-socket", "/private/tmp/shermanst-no-such-peer.sock"],
    input="",
    text=True,
    capture_output=True,
    timeout=5,
    check=False,
    env=clean_env
)
assert missing_peer.returncode == 78
assert missing_peer.stdout == ""

for key in ("CONTROL_PLANE_API_KEY", "OPENAI_API_KEY"):
    inherited = dict(clean_env)
    inherited[key] = "synthetic-test-only-not-a-real-key"
    rejected = subprocess.run(
        [binary, "--peer-socket", "/private/tmp/shermanst-no-such-peer.sock"],
        input="",
        text=True,
        capture_output=True,
        timeout=5,
        check=False,
        env=inherited
    )
    assert rejected.returncode == 78, (key, rejected.returncode, rejected.stderr)
    assert rejected.stdout == ""

tool_call = request("call-disabled", "tools/call", extra={
    "name": "file.list",
    "arguments": {"root_id": "home-root", "path": "Documents"}
})
forwarded = run_with_peer(json.dumps(tool_call, separators=(",", ":")) + chr(10), peer_mode="dispatch-disabled")
assert forwarded.returncode == 0, (forwarded.returncode, forwarded.stderr)
forwarded_response = json.loads(forwarded.stdout)
assert forwarded_response["id"] == "call-disabled"
assert forwarded_response["error"]["code"] == -32601
assert "disabled" in forwarded_response["error"]["message"].lower()

reserved = run_with_peer(json.dumps(tool_call, separators=(",", ":")) + chr(10), peer_mode="reserved-without-dispatch")
assert reserved.returncode == 0, (reserved.returncode, reserved.stderr)
reserved_response = json.loads(reserved.stdout)
assert reserved_response["id"] == "call-disabled"
assert reserved_response["error"]["code"] == -32603
assert "dispatcher is unavailable" in reserved_response["error"]["message"].lower()
assert "result" not in reserved_response, reserved_response

for peer_mode, expected_code in (
    ("duplicate-in-flight", -32005),
    ("completed-duplicate", -32006),
    ("reconciliation-required", -32007),
):
    replay = run_with_peer(json.dumps(tool_call, separators=(",", ":")) + chr(10), peer_mode=peer_mode)
    assert replay.returncode == 0, (peer_mode, replay.returncode, replay.stderr)
    replay_response = json.loads(replay.stdout)
    assert replay_response["id"] == "call-disabled"
    assert replay_response["error"]["code"] == expected_code, (peer_mode, replay_response)
    assert "result" not in replay_response, (peer_mode, replay_response)

print("PASS: MCP stdio framing/discovery, 62-tool vocabulary (permanent_delete omitted), app peer handshake, framed tools/call forwarding, disabled/reserved/duplicate/reconciliation rejection, fail-closed peer loss/rejection, and inherited-key rejection")
PYTEST
