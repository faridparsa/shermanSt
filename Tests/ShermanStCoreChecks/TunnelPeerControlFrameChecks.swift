import Foundation
import ShermanStCore

func runTunnelPeerControlFrameChecks() -> Int {
    var checks = 0
    func check(_ condition: Bool, _ message: String) {
        require(condition, message)
        checks += 1
    }

    let payload = Data(#"{"jsonrpc":"2.0","id":"request-1","method":"ping"}"#.utf8)
    let request = TunnelPeerControlFrame(kind: .request, sequence: 1, payload: payload)
    let encoded: Data
    switch TunnelPeerControlFrameCodec.encode(request) {
    case let .success(bytes):
        encoded = bytes
    case .failure:
        require(false, "valid request frame encodes")
        return checks
    }
    check(encoded.count == TunnelPeerControlFrame.headerByteCount + payload.count, "frame uses fixed 14-byte header plus exact payload")
    check(encoded[0] == TunnelPeerControlFrame.protocolVersion && encoded[1] == TunnelPeerControlFrameKind.request.rawValue, "frame carries protocol version and request kind")
    check(encoded[2] == 0 && encoded[9] == 1, "sequence is encoded as an eight-byte big-endian integer")
    check(encoded[10] == 0 && encoded[13] == UInt8(payload.count), "payload length is encoded as a four-byte big-endian integer")
    check(TunnelPeerControlFrameCodec.decode(encoded) == .success(request), "valid request frame round-trips exactly")
    check(TunnelPeerControlFrameCodec.payloadLength(fromHeader: Data(encoded.prefix(TunnelPeerControlFrame.headerByteCount))) == .success(payload.count), "stream header parser returns the bounded payload length")
    check(TunnelPeerControlFrameCodec.payloadLength(fromHeader: Data(encoded.prefix(5))) == .failure(.truncatedHeader), "stream header parser rejects incomplete headers")

    let admission = TunnelPeerControlFrame(kind: .admission, sequence: 2, payload: Data("reserved".utf8))
    check(TunnelPeerControlFrameCodec.decode(TunnelPeerControlFrameCodec.encode(admission).successValue ?? Data()) == .success(admission), "admission response kind round-trips")

    check(TunnelPeerControlFrameCodec.encode(TunnelPeerControlFrame(kind: .request, sequence: 0, payload: payload)) == .failure(.invalidSequence), "encoder rejects sequence zero")
    check(TunnelPeerControlFrameCodec.encode(TunnelPeerControlFrame(kind: .request, sequence: 1, payload: Data())) == .failure(.emptyPayload), "encoder rejects empty payload")
    let oversizedPayload = Data(repeating: 0x41, count: TunnelPeerControlFrame.maximumPayloadBytes + 1)
    check(TunnelPeerControlFrameCodec.encode(TunnelPeerControlFrame(kind: .request, sequence: 1, payload: oversizedPayload)) == .failure(.payloadTooLarge), "encoder rejects payloads above one MiB")

    check(TunnelPeerControlFrameCodec.decode(Data([1, 1, 0])) == .failure(.truncatedHeader), "decoder rejects truncated header")
    var wrongVersion = encoded
    wrongVersion[0] = 2
    check(TunnelPeerControlFrameCodec.decode(wrongVersion) == .failure(.unsupportedVersion), "decoder rejects unsupported protocol version")
    var unknownKind = encoded
    unknownKind[1] = 99
    check(TunnelPeerControlFrameCodec.decode(unknownKind) == .failure(.unknownKind), "decoder rejects unknown message kind")
    var zeroSequence = encoded
    for index in 2..<10 { zeroSequence[index] = 0 }
    check(TunnelPeerControlFrameCodec.decode(zeroSequence) == .failure(.invalidSequence), "decoder rejects sequence zero")
    var zeroLength = encoded
    for index in 10..<14 { zeroLength[index] = 0 }
    check(TunnelPeerControlFrameCodec.decode(zeroLength) == .failure(.invalidPayloadLength), "decoder rejects zero payload length")
    check(TunnelPeerControlFrameCodec.decode(encoded.dropLast()) == .failure(.truncatedPayload), "decoder rejects truncated payload")
    var trailing = encoded
    trailing.append(0)
    check(TunnelPeerControlFrameCodec.decode(trailing) == .failure(.trailingBytes), "decoder rejects trailing bytes")
    var excessiveLength = encoded
    var overMaxBE = UInt32(TunnelPeerControlFrame.maximumPayloadBytes + 1).bigEndian
    withUnsafeBytes(of: &overMaxBE) { raw in
        for i in 0..<4 { excessiveLength[10 + i] = raw[i] }
    }
    check(TunnelPeerControlFrameCodec.decode(excessiveLength) == .failure(.invalidPayloadLength), "decoder rejects declared payload length above max")

    let maximumFrame = TunnelPeerControlFrame(
        kind: .request,
        sequence: UInt64.max,
        payload: Data(repeating: 0x5A, count: TunnelPeerControlFrame.maximumPayloadBytes)
    )
    switch TunnelPeerControlFrameCodec.encode(maximumFrame) {
    case let .success(bytes):
        check(TunnelPeerControlFrameCodec.decode(bytes) == .success(maximumFrame), "maximum-sized payload and maximum sequence round-trip")
    case .failure:
        check(false, "maximum-sized payload encodes")
    }

    return checks
}

private extension Result where Success == Data, Failure == TunnelPeerControlFrameError {
    var successValue: Data? {
        if case let .success(value) = self { return value }
        return nil
    }
}
