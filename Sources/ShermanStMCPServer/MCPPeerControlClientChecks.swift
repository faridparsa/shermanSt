import Darwin
import Foundation
import ShermanStCore

func runMCPPeerControlClientRoundTrip(fileDescriptor: Int32) -> String? {
    let client = MCPPeerControlClient(fileDescriptor: fileDescriptor)
    let request = Data(#"{"jsonrpc":"2.0","id":"e2e-1","method":"tools/call","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}},"name":"file.list","arguments":{"root_id":"home-root","path":"Documents"}}}"#.utf8)
    guard case .success(1) = client.sendRequest(request),
          case let .success(frame) = client.receiveAdmission(),
          let response = try? JSONSerialization.jsonObject(with: frame.payload) as? [String: Any],
          response["status"] as? String == "reserved",
          let operationID = response["operation_id"] as? String,
          !operationID.isEmpty else {
        client.close()
        return nil
    }
    client.close()
    return "PASS: helper client completed one app-owned admission round trip"
}

func runMCPPeerControlClientChecks() -> String {
    var checks = 0
    func check(_ condition: @autoclosure () -> Bool, _ message: String) {
        precondition(condition(), message)
        checks += 1
    }

    func makePair() -> [Int32]? {
        var descriptors: [Int32] = [-1, -1]
        let result = descriptors.withUnsafeMutableBufferPointer {
            socketpair(AF_UNIX, SOCK_STREAM, 0, $0.baseAddress)
        }
        return result == 0 ? descriptors : nil
    }

    @Sendable func writeAll(_ data: Data, to descriptor: Int32) -> Bool {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return false }
            var offset = 0
            while offset < raw.count {
                let count = Darwin.write(descriptor, base.advanced(by: offset), raw.count - offset)
                if count < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                guard count > 0 else { return false }
                offset += count
            }
            return true
        }
    }

    func readExactly(_ count: Int, from descriptor: Int32) -> Data? {
        var data = Data(count: count)
        var offset = 0
        while offset < count {
            let received = data.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.read(descriptor, base.advanced(by: offset), raw.count - offset)
            }
            if received < 0 {
                if errno == EINTR { continue }
                return nil
            }
            guard received > 0 else { return nil }
            offset += received
        }
        return data
    }

    let requestPayload = Data(#"{"jsonrpc":"2.0","id":"client-1","method":"tools/call"}"#.utf8)

    if let pair = makePair() {
        defer { _ = Darwin.close(pair[0]); _ = Darwin.close(pair[1]) }
        let client = MCPPeerControlClient(fileDescriptor: pair[0])
        check(client.sendRequest(requestPayload) == .success(1), "child client sends request frame with sequence one")
        if let header = readExactly(TunnelPeerControlFrame.headerByteCount, from: pair[1]),
           case let .success(length) = TunnelPeerControlFrameCodec.payloadLength(fromHeader: header),
           let body = readExactly(length, from: pair[1]) {
            var complete = header
            complete.append(body)
            check(
                TunnelPeerControlFrameCodec.decode(complete) == .success(
                    TunnelPeerControlFrame(kind: .request, sequence: 1, payload: requestPayload)
                ),
                "child client writes the exact bounded request frame"
            )
        } else {
            check(false, "child client writes the exact bounded request frame")
        }

        let admission = TunnelPeerControlFrame(kind: .admission, sequence: 1, payload: Data(#"{"status":"reserved"}"#.utf8))
        guard case let .success(encodedAdmission) = TunnelPeerControlFrameCodec.encode(admission) else {
            preconditionFailure("admission frame fixture must encode")
        }
        check(writeAll(encodedAdmission, to: pair[1]), "synthetic app admission frame is written")
        if case let .success(received) = client.receiveAdmission() {
            check(received == admission, "child client receives exact app admission frame")
        } else {
            check(false, "child client receives exact app admission frame")
        }
        if case .failure(.invalidFrame(.emptyPayload)) = client.sendRequest(Data()) {
            check(true, "empty outbound request payload is rejected")
        } else {
            check(false, "empty outbound request payload is rejected")
        }
    } else {
        preconditionFailure("socketpair fixture creation failed")
    }

    if let pair = makePair() {
        defer { _ = Darwin.close(pair[0]); _ = Darwin.close(pair[1]) }
        let client = MCPPeerControlClient(fileDescriptor: pair[0])
        let wrongSequence = TunnelPeerControlFrame(kind: .admission, sequence: 2, payload: Data("reserved".utf8))
        guard case let .success(bytes) = TunnelPeerControlFrameCodec.encode(wrongSequence) else {
            preconditionFailure("sequence fixture must encode")
        }
        check(writeAll(bytes, to: pair[1]), "sequence-gap admission frame is written")
        if case .failure(.unexpectedSequence(expected: 1, received: 2)) = client.receiveAdmission() {
            check(true, "child client rejects response sequence gaps")
        } else {
            check(false, "child client rejects response sequence gaps")
        }
    } else {
        preconditionFailure("socketpair fixture creation failed")
    }

    if let pair = makePair() {
        defer { _ = Darwin.close(pair[0]); _ = Darwin.close(pair[1]) }
        let client = MCPPeerControlClient(fileDescriptor: pair[0])
        let wrongKind = TunnelPeerControlFrame(kind: .request, sequence: 1, payload: Data("request".utf8))
        guard case let .success(bytes) = TunnelPeerControlFrameCodec.encode(wrongKind) else {
            preconditionFailure("kind fixture must encode")
        }
        check(writeAll(bytes, to: pair[1]), "wrong-kind frame is written")
        if case .failure(.unexpectedKind(expected: .admission, received: .request)) = client.receiveAdmission() {
            check(true, "child client rejects request frames in the admission direction")
        } else {
            check(false, "child client rejects request frames in the admission direction")
        }
    } else {
        preconditionFailure("socketpair fixture creation failed")
    }

    if let pair = makePair() {
        defer { _ = Darwin.close(pair[0]); _ = Darwin.close(pair[1]) }
        let client = MCPPeerControlClient(fileDescriptor: pair[0])
        guard case let .success(valid) = TunnelPeerControlFrameCodec.encode(
            TunnelPeerControlFrame(kind: .admission, sequence: 1, payload: Data("ok".utf8))
        ) else { preconditionFailure("length fixture must encode") }
        var header = Data(valid.prefix(TunnelPeerControlFrame.headerByteCount))
        header[10] = 0
        header[11] = 0x10
        header[12] = 0
        header[13] = 1
        check(writeAll(header, to: pair[1]), "oversized response header is written")
        if case .failure(.invalidFrame(.invalidPayloadLength)) = client.receiveAdmission() {
            check(true, "child client rejects oversized response before body allocation")
        } else {
            check(false, "child client rejects oversized response before body allocation")
        }
    } else {
        preconditionFailure("socketpair fixture creation failed")
    }

    if let pair = makePair() {
        defer { _ = Darwin.close(pair[0]); _ = Darwin.close(pair[1]) }
        let client = MCPPeerControlClient(fileDescriptor: pair[0])
        _ = Darwin.shutdown(pair[1], SHUT_WR)
        if case .failure(.peerClosed) = client.receiveAdmission() {
            check(true, "child client distinguishes clean app EOF")
        } else {
            check(false, "child client distinguishes clean app EOF")
        }
    } else {
        preconditionFailure("socketpair fixture creation failed")
    }

    if let pair = makePair() {
        defer { _ = Darwin.close(pair[0]); _ = Darwin.close(pair[1]) }
        let client = MCPPeerControlClient(fileDescriptor: pair[0])
        guard case let .success(valid) = TunnelPeerControlFrameCodec.encode(
            TunnelPeerControlFrame(kind: .admission, sequence: 1, payload: Data("ok".utf8))
        ) else { preconditionFailure("truncation fixture must encode") }
        check(writeAll(Data(valid.prefix(TunnelPeerControlFrame.headerByteCount + 1)), to: pair[1]), "partial response frame is written")
        _ = Darwin.shutdown(pair[1], SHUT_WR)
        if case .failure(.truncatedFrame) = client.receiveAdmission() {
            check(true, "child client rejects partial app response EOF")
        } else {
            check(false, "child client rejects partial app response EOF")
        }
    } else {
        preconditionFailure("socketpair fixture creation failed")
    }

    if let pair = makePair() {
        defer { _ = Darwin.close(pair[0]); _ = Darwin.close(pair[1]) }
        let client = MCPPeerControlClient(fileDescriptor: pair[0])
        if case .failure(.timedOut) = client.receiveAdmission(timeoutMilliseconds: 1) {
            check(true, "child client fails closed when the app admission response times out")
        } else {
            check(false, "child client fails closed when the app admission response times out")
        }
    } else {
        preconditionFailure("socketpair fixture creation failed")
    }

    if let pair = makePair() {
        defer { _ = Darwin.close(pair[0]); _ = Darwin.close(pair[1]) }
        var noSignal: Int32 = 1
        _ = setsockopt(pair[1], SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
        guard case let .success(encoded) = TunnelPeerControlFrameCodec.encode(
            TunnelPeerControlFrame(kind: .admission, sequence: 1, payload: Data("slow".utf8))
        ) else { preconditionFailure("slow response fixture must encode") }
        let header = Data(encoded.prefix(TunnelPeerControlFrame.headerByteCount))
        let body = Data(encoded.dropFirst(TunnelPeerControlFrame.headerByteCount))
        let finished = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            usleep(50_000)
            _ = writeAll(header, to: pair[1])
            usleep(50_000)
            _ = writeAll(body, to: pair[1])
            finished.signal()
        }
        let client = MCPPeerControlClient(fileDescriptor: pair[0])
        if case .failure(.timedOut) = client.receiveAdmission(timeoutMilliseconds: 80) {
            check(true, "child client enforces one absolute deadline across header and payload")
        } else {
            check(false, "child client enforces one absolute deadline across header and payload")
        }
        _ = finished.wait(timeout: .now() + 1)
    } else {
        preconditionFailure("socketpair fixture creation failed")
    }

    if let pair = makePair() {
        defer { _ = Darwin.close(pair[0]); _ = Darwin.close(pair[1]) }
        var sendBuffer: Int32 = 4_096
        check(
            setsockopt(pair[0], SOL_SOCKET, SO_SNDBUF, &sendBuffer, socklen_t(MemoryLayout<Int32>.size)) == 0,
            "write-timeout fixture constrains the socket send buffer"
        )
        let client = MCPPeerControlClient(fileDescriptor: pair[0])
        if case .failure(.timedOut) = client.sendRequest(Data(repeating: 0x41, count: 512 * 1024), timeoutMilliseconds: 20) {
            check(true, "child client bounds a blocked outbound frame write")
        } else {
            check(false, "child client bounds a blocked outbound frame write")
        }
    } else {
        preconditionFailure("socketpair fixture creation failed")
    }

    return "PASS: \(checks) MCP child peer-control socketpair checks"
}
