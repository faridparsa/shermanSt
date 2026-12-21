import Foundation

/// Bounded binary framing for the app-owned tunnel-peer control channel.
/// The payload is an opaque JSON-RPC/control document; only the app validates
/// its contents and consults CanonicalCommitAuthority.
public enum TunnelPeerControlFrameKind: UInt8, Equatable, Sendable {
    case request = 1
    case admission = 2
    case clientIdentity = 3
}

public struct TunnelPeerControlFrame: Equatable, Sendable {
    public static let protocolVersion: UInt8 = 1
    public static let headerByteCount = 14
    public static let maximumPayloadBytes = 8 * 1_048_576

    public let kind: TunnelPeerControlFrameKind
    public let sequence: UInt64
    public let payload: Data

    public init(kind: TunnelPeerControlFrameKind, sequence: UInt64, payload: Data) {
        self.kind = kind
        self.sequence = sequence
        self.payload = payload
    }
}

public enum TunnelPeerControlFrameError: Error, Equatable, Sendable {
    case invalidSequence
    case emptyPayload
    case payloadTooLarge
    case truncatedHeader
    case unsupportedVersion
    case unknownKind
    case invalidPayloadLength
    case truncatedPayload
    case trailingBytes
}

/// Stateless codec. The 14-byte header is version(1), kind(1), sequence(8,
/// big-endian), payload length(4, big-endian), followed by the exact payload.
public enum TunnelPeerControlFrameCodec {
    /// Validates the fixed header before a stream reader allocates/reads its payload.
    public static func payloadLength(fromHeader header: Data) -> Result<Int, TunnelPeerControlFrameError> {
        guard header.count == TunnelPeerControlFrame.headerByteCount else {
            return .failure(.truncatedHeader)
        }
        guard header[header.startIndex] == TunnelPeerControlFrame.protocolVersion else {
            return .failure(.unsupportedVersion)
        }
        guard TunnelPeerControlFrameKind(rawValue: header[header.startIndex + 1]) != nil else {
            return .failure(.unknownKind)
        }
        guard readUInt64(header, offset: 2) > 0 else { return .failure(.invalidSequence) }
        let length = readUInt32(header, offset: 10)
        guard length > 0, length <= UInt32(TunnelPeerControlFrame.maximumPayloadBytes) else {
            return .failure(.invalidPayloadLength)
        }
        return .success(Int(length))
    }

    public static func encode(_ frame: TunnelPeerControlFrame) -> Result<Data, TunnelPeerControlFrameError> {
        guard frame.sequence > 0 else { return .failure(.invalidSequence) }
        guard !frame.payload.isEmpty else { return .failure(.emptyPayload) }
        guard frame.payload.count <= TunnelPeerControlFrame.maximumPayloadBytes else {
            return .failure(.payloadTooLarge)
        }

        var bytes = Data()
        bytes.reserveCapacity(TunnelPeerControlFrame.headerByteCount + frame.payload.count)
        bytes.append(TunnelPeerControlFrame.protocolVersion)
        bytes.append(frame.kind.rawValue)
        appendBigEndian(frame.sequence, to: &bytes)
        appendBigEndian(UInt32(frame.payload.count), to: &bytes)
        bytes.append(frame.payload)
        return .success(bytes)
    }

    public static func decode(_ bytes: Data) -> Result<TunnelPeerControlFrame, TunnelPeerControlFrameError> {
        guard bytes.count >= TunnelPeerControlFrame.headerByteCount else {
            return .failure(.truncatedHeader)
        }
        guard bytes[bytes.startIndex] == TunnelPeerControlFrame.protocolVersion else {
            return .failure(.unsupportedVersion)
        }
        guard let kind = TunnelPeerControlFrameKind(rawValue: bytes[bytes.startIndex + 1]) else {
            return .failure(.unknownKind)
        }

        let sequence = readUInt64(bytes, offset: 2)
        guard sequence > 0 else { return .failure(.invalidSequence) }
        let payloadLength = readUInt32(bytes, offset: 10)
        guard payloadLength > 0,
              payloadLength <= UInt32(TunnelPeerControlFrame.maximumPayloadBytes) else {
            return .failure(.invalidPayloadLength)
        }

        let expectedCount = TunnelPeerControlFrame.headerByteCount + Int(payloadLength)
        guard bytes.count >= expectedCount else { return .failure(.truncatedPayload) }
        guard bytes.count == expectedCount else { return .failure(.trailingBytes) }

        let payloadStart = bytes.startIndex + TunnelPeerControlFrame.headerByteCount
        let payload = bytes.subdata(in: payloadStart..<bytes.endIndex)
        return .success(TunnelPeerControlFrame(kind: kind, sequence: sequence, payload: payload))
    }

    private static func appendBigEndian(_ value: UInt64, to data: inout Data) {
        for shift in stride(from: 56, through: 0, by: -8) {
            data.append(UInt8(truncatingIfNeeded: value >> UInt64(shift)))
        }
    }

    private static func appendBigEndian(_ value: UInt32, to data: inout Data) {
        for shift in stride(from: 24, through: 0, by: -8) {
            data.append(UInt8(truncatingIfNeeded: value >> UInt32(shift)))
        }
    }

    private static func readUInt64(_ data: Data, offset: Int) -> UInt64 {
        var value: UInt64 = 0
        for index in 0..<8 {
            value = (value << 8) | UInt64(data[data.startIndex + offset + index])
        }
        return value
    }

    private static func readUInt32(_ data: Data, offset: Int) -> UInt32 {
        var value: UInt32 = 0
        for index in 0..<4 {
            value = (value << 8) | UInt32(data[data.startIndex + offset + index])
        }
        return value
    }
}
