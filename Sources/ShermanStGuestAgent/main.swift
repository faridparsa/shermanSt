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

        let port = parsedUInt32(flag: "--port", in: arguments) ?? AgentVMVsockFrameCodec.defaultPort
        let hostCID = parsedUInt32(flag: "--cid", in: arguments) ?? UInt32(VMADDR_CID_HOST)

        signal(SIGPIPE, SIG_IGN)
        fputs("ShermanStGuestAgent starting (connecting to vsock CID \(hostCID) port \(port))...\n", stderr)

        while true {
            if let fd = connectVsock(cid: hostCID, port: port) {
                fputs("ShermanStGuestAgent connected to host vsock port \(port).\n", stderr)
                await GuestAgentRuntime.serve(fd: fd)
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
        var fds: [Int32] = [0, 0]
        guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else {
            fputs("FAIL: unable to create socketpair\n", stderr)
            return 1
        }
        let hostFD = fds[0]
        let guestFD = fds[1]

        let serverTask = Task {
            await GuestAgentRuntime.serve(fd: guestFD)
            Darwin.close(guestFD)
        }

        let hostChannel = GuestVsockChannel(fd: hostFD)

        func sendAndExpect(_ req: AgentVMVsockRequest) -> [AgentVMVsockResponse]? {
            guard case .success(let frame) = AgentVMVsockFrameCodec.encodeFrame(req) else {
                return nil
            }
            var offset = 0
            while offset < frame.count {
                let n = frame.withUnsafeBytes { raw in
                    Darwin.write(hostFD, raw.baseAddress!.advanced(by: offset), frame.count - offset)
                }
                if n <= 0 { return nil }
                offset += n
            }
            var responses: [AgentVMVsockResponse] = []
            while true {
                guard let header = readHeaderAndDecode(hostChannel) else { return nil }
                responses.append(header)
                if header.kind == .result || header.kind == .error {
                    break
                }
            }
            return responses
        }

        func readHeaderAndDecode(_ channel: GuestVsockChannel) -> AgentVMVsockResponse? {
            let headerLength = AgentVMVsockFrameCodec.headerByteCount
            var header = Data(count: headerLength)
            var hOffset = 0
            while hOffset < headerLength {
                let remaining = headerLength - hOffset
                let n = header.withUnsafeMutableBytes { raw in
                    Darwin.read(hostFD, raw.baseAddress!.advanced(by: hOffset), remaining)
                }
                if n <= 0 { return nil }
                hOffset += n
            }
            guard case .success(let length) = AgentVMVsockFrameCodec.payloadLength(fromHeader: header) else {
                return nil
            }
            var payload = Data(count: length)
            var pOffset = 0
            while pOffset < length {
                let n = payload.withUnsafeMutableBytes { raw in
                    Darwin.read(hostFD, raw.baseAddress!.advanced(by: pOffset), length - pOffset)
                }
                if n <= 0 { return nil }
                pOffset += n
            }
            guard case .success(let resp) = AgentVMVsockFrameCodec.decodePayload(AgentVMVsockResponse.self, from: payload) else {
                return nil
            }
            return resp
        }

        guard let pingResps = sendAndExpect(AgentVMVsockRequest(id: "t-ping", method: "ping")),
              let pingLast = pingResps.last,
              pingLast.kind == .result,
              pingLast.ok,
              pingLast.metadata?["status"] == .string("ready") else {
            fputs("FAIL: ping round-trip failed\n", stderr)
            Darwin.close(hostFD)
            await serverTask.value
            return 1
        }

        guard let termResps = sendAndExpect(AgentVMVsockRequest(
            id: "t-term",
            method: "terminal.run",
            arguments: ["command": .string("printf 'guest-agent-ok\\n'")]
        )),
        let termLast = termResps.last,
        termLast.kind == .result,
        termLast.ok,
        termLast.metadata?["exit_code"] == .int(0),
        case .string(let out) = termLast.metadata?["stdout"],
        out.contains("guest-agent-ok") else {
            fputs("FAIL: terminal.run round-trip failed\n", stderr)
            Darwin.close(hostFD)
            await serverTask.value
            return 1
        }

        Darwin.close(hostFD)
        await serverTask.value
        print("PASS: 2 ShermanStGuestAgent socketpair round-trip checks")
        return 0
    }
}
