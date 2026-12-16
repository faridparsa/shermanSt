import Darwin
import Foundation
import ShermanStCore

enum DarwinTunnelPeerControlChannelFailure: Error, Equatable {
    case closed
    case io(Int32)
    case peerClosed
    case truncatedFrame
    case invalidFrame(TunnelPeerControlFrameError)
    case unexpectedKind(expected: TunnelPeerControlFrameKind, received: TunnelPeerControlFrameKind)
    case unexpectedSequence(expected: UInt64, received: UInt64)
}

/// Full-duplex framing over the already-attested AF_UNIX stream. The accepted
/// connection remains the identity boundary; this class adds only bounded
/// transport and per-direction sequence enforcement. It never parses requests
/// or authorizes operations.
final class DarwinTunnelPeerControlChannel {
    private let condition = NSCondition()
    private let readLock = NSLock()
    private let writeLock = NSLock()
    private var descriptor: Int32
    private var inFlightIO = 0
    private var failed = false
    private var nextReadSequence: UInt64 = 1
    private var nextWriteSequence: UInt64 = 1

    init(fileDescriptor: Int32) {
        descriptor = fileDescriptor
    }

    var isOpen: Bool {
        condition.lock()
        defer { condition.unlock() }
        return descriptor >= 0 && !failed
    }

    func send(kind: TunnelPeerControlFrameKind, payload: Data) -> Result<UInt64, DarwinTunnelPeerControlChannelFailure> {
        writeLock.lock()
        defer { writeLock.unlock() }
        guard let fd = acquireDescriptor() else { return .failure(.closed) }
        defer { releaseDescriptor() }

        let sequence = nextWriteSequence
        guard sequence < UInt64.max else {
            markFailed()
            return .failure(.closed)
        }
        let bytes: Data
        switch TunnelPeerControlFrameCodec.encode(
            TunnelPeerControlFrame(kind: kind, sequence: sequence, payload: payload)
        ) {
        case let .success(encoded): bytes = encoded
        case let .failure(error): return .failure(.invalidFrame(error))
        }
        guard writeAll(bytes, to: fd) else {
            let error = errno
            markFailed()
            return .failure(error == 0 ? .peerClosed : .io(error))
        }
        nextWriteSequence = sequence + 1
        return .success(sequence)
    }

    func receive(expectedKind: TunnelPeerControlFrameKind) -> Result<TunnelPeerControlFrame, DarwinTunnelPeerControlChannelFailure> {
        readLock.lock()
        defer { readLock.unlock() }
        guard let fd = acquireDescriptor() else { return .failure(.closed) }
        defer { releaseDescriptor() }

        var header = Data(count: TunnelPeerControlFrame.headerByteCount)
        switch readExactly(into: &header, from: fd) {
        case .success: break
        case let .failure(error):
            markFailed()
            return .failure(error)
        }

        let payloadLength: Int
        switch TunnelPeerControlFrameCodec.payloadLength(fromHeader: header) {
        case let .success(length): payloadLength = length
        case let .failure(error):
            markFailed()
            return .failure(.invalidFrame(error))
        }

        var complete = header
        var payload = Data(count: payloadLength)
        switch readExactly(into: &payload, from: fd) {
        case .success: break
        case let .failure(error):
            markFailed()
            return .failure(error)
        }
        complete.append(payload)

        let frame: TunnelPeerControlFrame
        switch TunnelPeerControlFrameCodec.decode(complete) {
        case let .success(value): frame = value
        case let .failure(error):
            markFailed()
            return .failure(.invalidFrame(error))
        }
        guard frame.kind == expectedKind else {
            markFailed()
            return .failure(.unexpectedKind(expected: expectedKind, received: frame.kind))
        }
        guard frame.sequence == nextReadSequence else {
            markFailed()
            return .failure(.unexpectedSequence(expected: nextReadSequence, received: frame.sequence))
        }
        guard nextReadSequence < UInt64.max else {
            markFailed()
            return .failure(.closed)
        }
        nextReadSequence += 1
        return .success(frame)
    }

    /// Shutdown interrupts blocking I/O, then waits until all descriptor users
    /// have left their syscalls before closing the FD (preventing FD-reuse races).
    func close() {
        condition.lock()
        let current = descriptor
        guard current >= 0 else {
            condition.unlock()
            return
        }
        failed = true
        _ = Darwin.shutdown(current, SHUT_RDWR)
        while inFlightIO > 0 {
            condition.wait()
        }
        descriptor = -1
        condition.unlock()
        _ = Darwin.close(current)
    }

    private func acquireDescriptor() -> Int32? {
        condition.lock()
        defer { condition.unlock() }
        guard descriptor >= 0, !failed else { return nil }
        inFlightIO += 1
        return descriptor
    }

    private func releaseDescriptor() {
        condition.lock()
        inFlightIO -= 1
        if inFlightIO == 0 { condition.broadcast() }
        condition.unlock()
    }

    private func markFailed() {
        condition.lock()
        failed = true
        if descriptor >= 0 { _ = Darwin.shutdown(descriptor, SHUT_RDWR) }
        condition.unlock()
    }

    private func readExactly(
        into data: inout Data,
        from fd: Int32
    ) -> Result<Void, DarwinTunnelPeerControlChannelFailure> {
        var offset = 0
        while offset < data.count {
            let count = data.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.read(fd, base.advanced(by: offset), raw.count - offset)
            }
            if count < 0 {
                if errno == EINTR { continue }
                return .failure(.io(errno))
            }
            if count == 0 {
                return .failure(offset == 0 ? .peerClosed : .truncatedFrame)
            }
            offset += count
        }
        return .success(())
    }

    private func writeAll(_ data: Data, to fd: Int32) -> Bool {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return false }
            var offset = 0
            while offset < raw.count {
                let count = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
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
}
