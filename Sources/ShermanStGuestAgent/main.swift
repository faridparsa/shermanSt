import CryptoKit
import Darwin
import Foundation
import ShermanStCore

@main
struct ShermanStGuestAgentMain {
    static func main() async {
        let arguments = CommandLine.arguments
        if arguments.contains("--self-test") {
            let exitCode = await runSelfTest()
            Darwin.exit(exitCode)
        }

        let pinnedRootURL: URL = {
            if let idx = arguments.firstIndex(of: "--root"), idx + 1 < arguments.count {
                return URL(fileURLWithPath: (arguments[idx + 1] as NSString).expandingTildeInPath, isDirectory: true)
            }
            return FileManager.default.homeDirectoryForCurrentUser
        }()

        signal(SIGPIPE, SIG_IGN)
        if arguments.contains("--stdio") {
            await GuestAgentRuntime.serveStdio(pinnedRootURL: pinnedRootURL)
            Darwin.exit(0)
        }

        let port = parsedUInt32(flag: "--port", in: arguments) ?? AgentVMVsockFrameCodec.defaultPort
        let hostCID = parsedUInt32(flag: "--cid", in: arguments) ?? UInt32(VMADDR_CID_HOST)

        fputs("ShermanStGuestAgent starting (connecting to vsock CID \(hostCID) port \(port))...\n", stderr)

        while true {
            if let fd = connectVsock(cid: hostCID, port: port) {
                fputs("ShermanStGuestAgent connected to host vsock port \(port).\n", stderr)
                await GuestAgentRuntime.serve(fd: fd, pinnedRootURL: pinnedRootURL, emitHelloOnConnect: false)
                Darwin.close(fd)
                fputs("ShermanStGuestAgent disconnected; retrying...\n", stderr)
            }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
    }

    private static func parsedUInt32(flag: String, in arguments: [String]) -> UInt32? {
        guard let idx = arguments.firstIndex(of: flag), idx + 1 < arguments.count else {
            return nil
        }
        return UInt32(arguments[idx + 1])
    }

    private static func connectVsock(cid: UInt32, port: UInt32) -> Int32? {
        let fd = Darwin.socket(AF_VSOCK, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }

        var address = sockaddr_vm()
        address.svm_len = UInt8(MemoryLayout<sockaddr_vm>.size)
        address.svm_family = sa_family_t(AF_VSOCK)
        address.svm_port = port
        address.svm_cid = cid

        let connectResult = withUnsafePointer(to: &address) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_vm>.size))
            }
        }
        if connectResult != 0 {
            Darwin.close(fd)
            return nil
        }
        return fd
    }

    private static func runSelfTest() async -> Int32 {
        let tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("shermanst-swift-agent-selftest-\(UUID().uuidString.lowercased())", isDirectory: true)
        let pinnedURL = tmpRoot.appendingPathComponent("pinned", isDirectory: true)
        let outsideURL = tmpRoot.appendingPathComponent("outside", isDirectory: true)
        try? FileManager.default.createDirectory(at: pinnedURL, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: outsideURL, withIntermediateDirectories: true)
        let secretOutside = outsideURL.appendingPathComponent("secret.txt")
        try? Data("TOP-SECRET-OUTSIDE".utf8).write(to: secretOutside)
        try? FileManager.default.createSymbolicLink(at: pinnedURL.appendingPathComponent("escape-link.txt"), withDestinationURL: secretOutside)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }

        var fds: [Int32] = [0, 0]
        guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else {
            fputs("FAIL: unable to create socketpair\n", stderr)
            return 1
        }
        let hostFD = fds[0]
        let guestFD = fds[1]

        let serverTask = Task {
            await GuestAgentRuntime.serve(fd: guestFD, pinnedRootURL: pinnedURL, emitHelloOnConnect: true)
            Darwin.close(guestFD)
        }

        let hostChannel = GuestVsockChannel(fd: hostFD, defaultV2: true)
        var checks = 0

        func writeFrame(_ data: Data) -> Bool {
            var offset = 0
            while offset < data.count {
                let n = data.withUnsafeBytes { raw in
                    Darwin.write(hostFD, raw.baseAddress!.advanced(by: offset), data.count - offset)
                }
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if n == 0 { return false }
                offset += n
            }
            return true
        }

        func readNextFrame() -> AgentVMFrame? {
            guard case .success(let frame) = hostChannel.readFrame() else { return nil }
            return frame
        }

        func sendRPC(_ req: AgentVMVsockRequest, streamID: UInt32 = 1) -> AgentVMVsockResponse? {
            guard case .success(let wire) = AgentVMVsockFrameCodec.encodeV2JSON(req, kind: .rpcRequest, streamID: streamID),
                  writeFrame(wire) else {
                return nil
            }
            while let frame = readNextFrame() {
                guard frame.kind == .rpcResponse,
                      case .success(let resp) = AgentVMVsockFrameCodec.decodePayload(AgentVMVsockResponse.self, from: frame.payload),
                      resp.id == req.id,
                      resp.kind == .result || resp.kind == .error else {
                    continue
                }
                return resp
            }
            return nil
        }

        // 1. Verify unsolicited hello frame (protocol v2)
        guard let helloFrame = readNextFrame(),
              helloFrame.kind == .rpcEvent,
              let helloJSON = try? JSONSerialization.jsonObject(with: helloFrame.payload) as? [String: Any],
              (helloJSON["kind"] as? String) == "hello",
              let helloMeta = helloJSON["metadata"] as? [String: Any],
              (helloMeta["protocol_version"] as? Int) == 2 else {
            fputs("FAIL: hello v2 frame check failed\n", stderr)
            Darwin.close(hostFD)
            await serverTask.value
            return 1
        }
        checks += 1

        // 2. ping + telemetry.snapshot
        guard let pingResp = sendRPC(AgentVMVsockRequest(id: "t-ping", method: "ping")),
              pingResp.ok,
              pingResp.metadata?["status"] == .string("ready") else {
            fputs("FAIL: ping round-trip failed\n", stderr)
            Darwin.close(hostFD)
            await serverTask.value
            return 1
        }
        checks += 1

        guard let telResp = sendRPC(AgentVMVsockRequest(id: "t-tel", method: "telemetry.snapshot")),
              telResp.ok,
              telResp.metadata?["pinned_root_realpath"] != nil else {
            fputs("FAIL: telemetry.snapshot failed\n", stderr)
            Darwin.close(hostFD)
            await serverTask.value
            return 1
        }
        checks += 1

        // 3. terminal.run
        guard let termResp = sendRPC(AgentVMVsockRequest(
            id: "t-term",
            method: "terminal.run",
            arguments: ["command": .string("printf 'guest-agent-ok\\n'")]
        )),
        termResp.ok,
        termResp.metadata?["exit_code"] == .int(0),
        case .string(let out) = termResp.metadata?["stdout"],
        out.contains("guest-agent-ok") else {
            fputs("FAIL: terminal.run round-trip failed\n", stderr)
            Darwin.close(hostFD)
            await serverTask.value
            return 1
        }
        checks += 1

        // 4. O_NOFOLLOW file.* + symlink/traversal rejection + file.permanent_delete disabled
        guard let wr = sendRPC(AgentVMVsockRequest(id: "t-fw", method: "file.write", arguments: ["path": .string("sub/doc.txt"), "content": .string("hello-v1.1")])),
              wr.ok,
              let rd = sendRPC(AgentVMVsockRequest(id: "t-fr", method: "file.read", arguments: ["path": .string("sub/doc.txt")])),
              rd.ok,
              let sym = sendRPC(AgentVMVsockRequest(id: "t-fsym", method: "file.read", arguments: ["path": .string("escape-link.txt")])),
              !sym.ok,
              let trav = sendRPC(AgentVMVsockRequest(id: "t-ftrav", method: "file.read", arguments: ["path": .string("../outside/secret.txt")])),
              !trav.ok,
              let del = sendRPC(AgentVMVsockRequest(id: "t-fdel", method: "file.permanent_delete", arguments: ["path": .string("sub/doc.txt")])),
              !del.ok,
              let tr = sendRPC(AgentVMVsockRequest(id: "t-ftr", method: "file.move_to_trash", arguments: ["path": .string("sub/doc.txt")])),
              tr.ok else {
            fputs("FAIL: descriptor-pinned file.* checks failed\n", stderr)
            Darwin.close(hostFD)
            await serverTask.value
            return 1
        }
        checks += 1

        // 5. Binary 0x10 fileChunk upload + SHA-256 mismatch rejection
        let blob = Data((0..<300_000).map { UInt8($0 % 251) })
        let blobSHA = SHA256.hash(data: blob).map { String(format: "%02x", $0) }.joined()
        guard let upBeg = sendRPC(AgentVMVsockRequest(
            id: "t-up1",
            method: "bridge.begin_upload",
            arguments: [
                "transfer_id": .string("xf-1"),
                "stream_id": .int(9),
                "target_path": .string("bins/model.bin"),
                "expected_size": .int(blob.count),
                "expected_sha256": .string(blobSHA)
            ]
        ), streamID: 9),
        upBeg.ok else {
            fputs("FAIL: bridge.begin_upload failed\n", stderr)
            Darwin.close(hostFD)
            await serverTask.value
            return 1
        }
        let c1 = Data(blob.prefix(AgentVMVsockFrameCodec.maximumFileChunkBytes))
        let c2 = Data(blob.dropFirst(AgentVMVsockFrameCodec.maximumFileChunkBytes))
        guard case .success(let w1) = AgentVMVsockFrameCodec.encodeV2Frame(AgentVMFrame(kind: .fileChunk, streamID: 9, payload: c1)),
              case .success(let w2) = AgentVMVsockFrameCodec.encodeV2Frame(AgentVMFrame(kind: .fileChunk, streamID: 9, payload: c2)),
              writeFrame(w1), writeFrame(w2),
              let ackFrame = readNextFrame(),
              ackFrame.kind == .fileAck,
              case .success(let ack) = AgentVMVsockFrameCodec.decodePayload(AgentVMFileAckPayload.self, from: ackFrame.payload),
              ack.committed,
              ack.sha256 == blobSHA else {
            fputs("FAIL: fileChunk upload commit check failed\n", stderr)
            Darwin.close(hostFD)
            await serverTask.value
            return 1
        }
        checks += 1

        guard let badBeg = sendRPC(AgentVMVsockRequest(
            id: "t-upbad",
            method: "bridge.begin_upload",
            arguments: [
                "transfer_id": .string("xf-bad"),
                "stream_id": .int(10),
                "target_path": .string("bins/bad.bin"),
                "expected_size": .int(5),
                "expected_sha256": .string(String(repeating: "0", count: 64))
            ]
        ), streamID: 10),
        badBeg.ok,
        case .success(let wBad) = AgentVMVsockFrameCodec.encodeV2Frame(AgentVMFrame(kind: .fileChunk, streamID: 10, payload: Data("hello".utf8))),
        writeFrame(wBad),
        let badAckFrame = readNextFrame(),
        badAckFrame.kind == .fileAck,
        case .success(let badAck) = AgentVMVsockFrameCodec.decodePayload(AgentVMFileAckPayload.self, from: badAckFrame.payload),
        !badAck.committed,
        !FileManager.default.fileExists(atPath: pinnedURL.appendingPathComponent("bins/bad.bin").path) else {
            fputs("FAIL: SHA-256 mismatch fail-closed check failed\n", stderr)
            Darwin.close(hostFD)
            await serverTask.value
            return 1
        }
        checks += 1

        // 6. rpcCancel cancels active terminal process
        let sleepReq = AgentVMVsockRequest(id: "t-sleep", method: "terminal.run", arguments: ["command": .string("sleep 10"), "timeout_seconds": .int(30)])
        guard case .success(let sleepWire) = AgentVMVsockFrameCodec.encodeV2JSON(sleepReq, kind: .rpcRequest, streamID: 12),
              writeFrame(sleepWire) else {
            fputs("FAIL: unable to send sleep request\n", stderr)
            Darwin.close(hostFD)
            await serverTask.value
            return 1
        }
        try? await Task.sleep(nanoseconds: 150_000_000)
        guard case .success(let cancelWire) = AgentVMVsockFrameCodec.encodeV2JSON(AgentVMCancelPayload(operationID: "t-sleep", reason: "kill-switch"), kind: .rpcCancel, streamID: 12),
              writeFrame(cancelWire) else {
            fputs("FAIL: unable to send rpcCancel\n", stderr)
            Darwin.close(hostFD)
            await serverTask.value
            return 1
        }
        var cancelledOK = false
        while let fr = readNextFrame() {
            if fr.kind == .rpcResponse,
               case .success(let r) = AgentVMVsockFrameCodec.decodePayload(AgentVMVsockResponse.self, from: fr.payload),
               r.id == "t-sleep",
               r.kind == .result || r.kind == .error {
                cancelledOK = !r.ok
                break
            }
        }
        guard cancelledOK else {
            fputs("FAIL: rpcCancel did not terminate active terminal process\n", stderr)
            Darwin.close(hostFD)
            await serverTask.value
            return 1
        }
        checks += 1

        Darwin.close(hostFD)
        await serverTask.value
        print("PASS: \(checks) ShermanStGuestAgent socketpair round-trip checks")
        return 0
    }
}
