import Darwin
import Foundation
import ShermanStCore

func runDarwinTunnelPeerControlChannelChecks() -> String {
    var checks = 0
    func check(_ condition: @autoclosure () -> Bool, _ message: String) {
        precondition(condition(), message)
        checks += 1
    }

    func makePair() -> [Int32]? {
        var descriptors: [Int32] = [ -1, -1 ]
        let result = descriptors.withUnsafeMutableBufferPointer {
            socketpair(AF_UNIX, SOCK_STREAM, 0, $0.baseAddress)
        }
        return result == 0 ? descriptors : nil
    }

    func writeAll(_ data: Data, to descriptor: Int32) -> Bool {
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

    let payload = Data(#"{"jsonrpc":"2.0","id":"req-1","method":"ping"}"#.utf8)

    // Both directions share the same stream but have independent sequence spaces.
    if let pair = makePair() {
        defer { _ = Darwin.close(pair[1]) }
        let channel = DarwinTunnelPeerControlChannel(fileDescriptor: pair[0])
        let incoming = TunnelPeerControlFrame(kind: .request, sequence: 1, payload: payload)
        let encoded: Data
        switch TunnelPeerControlFrameCodec.encode(incoming) {
        case let .success(value): encoded = value
        case .failure: preconditionFailure("synthetic request frame must encode")
        }
        check(writeAll(encoded, to: pair[1]), "socketpair writes a complete request frame")
        switch channel.receive(expectedKind: .request) {
        case let .success(frame):
            check(frame == incoming, "channel reads exact request frame and payload")
        case .failure:
            check(false, "channel reads exact request frame and payload")
        }

        switch channel.send(kind: .admission, payload: Data("reserved".utf8)) {
        case .success(let sequence):
            check(sequence == 1, "outbound direction starts at sequence one")
            if let header = readExactly(TunnelPeerControlFrame.headerByteCount, from: pair[1]),
               case let .success(length) = TunnelPeerControlFrameCodec.payloadLength(fromHeader: header),
               let body = readExactly(length, from: pair[1]) {
                var complete = header
                complete.append(body)
                check(
                    TunnelPeerControlFrameCodec.decode(complete) == .success(
                        TunnelPeerControlFrame(kind: .admission, sequence: 1, payload: Data("reserved".utf8))
                    ),
                    "channel writes a complete admission frame"
                )
            } else {
                check(false, "channel writes a complete admission frame")
            }
        case .failure:
            check(false, "outbound direction starts at sequence one")
            check(false, "channel writes a complete admission frame")
        }

        if case .failure(.invalidFrame(.emptyPayload)) = channel.send(kind: .admission, payload: Data()) {
            check(true, "empty outbound payload is rejected before writing")
        } else {
            check(false, "empty outbound payload is rejected before writing")
        }

        if case .success(2) = channel.send(kind: .admission, payload: payload),
           let header = readExactly(TunnelPeerControlFrame.headerByteCount, from: pair[1]),
           case let .success(length) = TunnelPeerControlFrameCodec.payloadLength(fromHeader: header),
           let body = readExactly(length, from: pair[1]) {
            var complete = header
            complete.append(body)
            check(
                TunnelPeerControlFrameCodec.decode(complete) == .success(
                    TunnelPeerControlFrame(kind: .admission, sequence: 2, payload: payload)
                ),
                "rejected outbound frame does not consume the next sequence number"
            )
        } else {
            check(false, "rejected outbound frame does not consume the next sequence number")
        }

        channel.close()
        check(!channel.isOpen, "explicit close retires the owned descriptor")
        check(channel.receive(expectedKind: .request) == .failure(.closed), "receive after close is rejected as closed")
        check(channel.send(kind: .admission, payload: payload) == .failure(.closed), "send after close is rejected as closed")
        channel.close()
        check(!channel.isOpen, "repeated close remains idempotently closed")
    } else {
        preconditionFailure("socketpair fixture creation failed")
    }

    // Sequence gaps are terminal; a peer cannot replay or reorder requests.
    if let pair = makePair() {
        defer { _ = Darwin.close(pair[0]); _ = Darwin.close(pair[1]) }
        let channel = DarwinTunnelPeerControlChannel(fileDescriptor: pair[0])
        let frame = TunnelPeerControlFrame(kind: .request, sequence: 2, payload: payload)
        guard case let .success(bytes) = TunnelPeerControlFrameCodec.encode(frame) else {
            preconditionFailure("sequence fixture must encode")
        }
        check(writeAll(bytes, to: pair[1]), "sequence-gap fixture is written")
        if case .failure(.unexpectedSequence(expected: 1, received: 2)) = channel.receive(expectedKind: .request) {
            check(true, "channel rejects sequence gaps")
        } else {
            check(false, "channel rejects sequence gaps")
        }
        if case .failure(.closed) = channel.receive(expectedKind: .request) {
            check(true, "sequence violation poisons the channel")
        } else {
            check(false, "sequence violation poisons the channel")
        }
    } else {
        preconditionFailure("socketpair fixture creation failed")
    }

    // Message kind is direction-specific.
    if let pair = makePair() {
        defer { _ = Darwin.close(pair[0]); _ = Darwin.close(pair[1]) }
        let channel = DarwinTunnelPeerControlChannel(fileDescriptor: pair[0])
        let frame = TunnelPeerControlFrame(kind: .admission, sequence: 1, payload: payload)
        guard case let .success(bytes) = TunnelPeerControlFrameCodec.encode(frame) else {
            preconditionFailure("kind fixture must encode")
        }
        check(writeAll(bytes, to: pair[1]), "wrong-kind fixture is written")
        if case .failure(.unexpectedKind(expected: .request, received: .admission)) = channel.receive(expectedKind: .request) {
            check(true, "channel rejects response frames in the request direction")
        } else {
            check(false, "channel rejects response frames in the request direction")
        }
    } else {
        preconditionFailure("socketpair fixture creation failed")
    }

    // Validate the header before allocating the declared body.
    if let pair = makePair() {
        defer { _ = Darwin.close(pair[0]); _ = Darwin.close(pair[1]) }
        let channel = DarwinTunnelPeerControlChannel(fileDescriptor: pair[0])
        guard case let .success(valid) = TunnelPeerControlFrameCodec.encode(
            TunnelPeerControlFrame(kind: .request, sequence: 1, payload: payload)
        ) else { preconditionFailure("length fixture must encode") }
        var header = Data(valid.prefix(TunnelPeerControlFrame.headerByteCount))
        var overMaxBE = UInt32(TunnelPeerControlFrame.maximumPayloadBytes + 1).bigEndian
        withUnsafeBytes(of: &overMaxBE) { raw in
            for i in 0..<4 { header[10 + i] = raw[i] }
        }
        check(writeAll(header, to: pair[1]), "oversized-header fixture is written")
        if case .failure(.invalidFrame(.invalidPayloadLength)) = channel.receive(expectedKind: .request) {
            check(true, "channel rejects oversized declared length before body allocation")
        } else {
            check(false, "channel rejects oversized declared length before body allocation")
        }
    } else {
        preconditionFailure("socketpair fixture creation failed")
    }

    // A clean EOF and a partial-frame EOF are distinct fail-closed outcomes.
    if let pair = makePair() {
        defer { _ = Darwin.close(pair[0]); _ = Darwin.close(pair[1]) }
        let channel = DarwinTunnelPeerControlChannel(fileDescriptor: pair[0])
        _ = Darwin.shutdown(pair[1], SHUT_WR)
        if case .failure(.peerClosed) = channel.receive(expectedKind: .request) {
            check(true, "empty peer EOF is distinguished from truncation")
        } else {
            check(false, "empty peer EOF is distinguished from truncation")
        }
    } else {
        preconditionFailure("socketpair fixture creation failed")
    }

    if let pair = makePair() {
        defer { _ = Darwin.close(pair[0]); _ = Darwin.close(pair[1]) }
        let channel = DarwinTunnelPeerControlChannel(fileDescriptor: pair[0])
        guard case let .success(valid) = TunnelPeerControlFrameCodec.encode(
            TunnelPeerControlFrame(kind: .request, sequence: 1, payload: payload)
        ) else { preconditionFailure("truncation fixture must encode") }
        let partial = Data(valid.prefix(TunnelPeerControlFrame.headerByteCount + 2))
        check(writeAll(partial, to: pair[1]), "partial frame fixture is written")
        _ = Darwin.shutdown(pair[1], SHUT_WR)
        if case .failure(.truncatedFrame) = channel.receive(expectedKind: .request) {
            check(true, "partial payload EOF is rejected as a truncated frame")
        } else {
            check(false, "partial payload EOF is rejected as a truncated frame")
        }
    } else {
        preconditionFailure("socketpair fixture creation failed")
    }

    // A peer that has closed its read side must produce a transport failure,
    // not SIGPIPE. Production accepted sockets are configured by the listener;
    // this direct channel fixture applies the same Darwin socket option.
    if let pair = makePair() {
        defer { _ = Darwin.close(pair[0]); _ = Darwin.close(pair[1]) }
        var noSignal: Int32 = 1
        let configured = withUnsafePointer(to: &noSignal) {
            setsockopt(pair[0], SOL_SOCKET, SO_NOSIGPIPE, $0, socklen_t(MemoryLayout<Int32>.size))
        } == 0
        check(configured, "closed-peer fixture disables process-wide SIGPIPE delivery for its socket")
        let channel = DarwinTunnelPeerControlChannel(fileDescriptor: pair[0])
        _ = Darwin.close(pair[1])
        if case .failure(.io(_)) = channel.send(kind: .admission, payload: payload) {
            check(true, "send to a closed peer returns a transport error without SIGPIPE")
        } else {
            check(false, "send to a closed peer returns a transport error without SIGPIPE")
        }
        check(!channel.isOpen, "failed closed-peer send poisons the control channel")
        channel.close()
    } else {
        preconditionFailure("closed-peer socketpair fixture creation failed")
    }

    return "PASS: \(checks) Darwin tunnel-peer control-channel socketpair checks"
}
