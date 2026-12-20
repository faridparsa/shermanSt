import Darwin
import Foundation
import ShermanStCore

enum MCPPeerControlClientFailure: Error, Equatable {
    case closed
    case io(Int32)
    case peerClosed
    case timedOut
    case truncatedFrame
    case invalidFrame(TunnelPeerControlFrameError)
    case unexpectedKind(expected: TunnelPeerControlFrameKind, received: TunnelPeerControlFrameKind)
    case unexpectedSequence(expected: UInt64, received: UInt64)
}

/// Helper-side mirror of the app frame channel. This class only transports
/// opaque request/admission payloads; it does not authenticate the peer or
/// interpret admission as permission to execute a tool.
final class MCPPeerControlClient {
    private let descriptor: Int32
    private let originalFileStatusFlags: Int32?
    private let readLock = NSLock()
    private let writeLock = NSLock()
    private let stateLock = NSLock()
    private var failed = false
    private var nextReadSequence: UInt64 = 1
    private var nextWriteSequence: UInt64 = 1

    init(fileDescriptor: Int32) {
        descriptor = fileDescriptor
        let originalFlags = fcntl(fileDescriptor, F_GETFL)
        if originalFlags >= 0,
           fcntl(fileDescriptor, F_SETFL, originalFlags | O_NONBLOCK) == 0 {
            originalFileStatusFlags = originalFlags
        } else {
            originalFileStatusFlags = nil
            failed = true
        }
    }

    deinit {
        if let originalFileStatusFlags {
            _ = fcntl(descriptor, F_SETFL, originalFileStatusFlags)
        }
    }

    func sendClientIdentity(_ connectionID: String, timeoutMilliseconds: Int32 = 5_000) -> Result<Void, MCPPeerControlClientFailure> {
        writeLock.lock()
        defer { writeLock.unlock() }
        readLock.lock()
        defer { readLock.unlock() }
        guard !isFailed else { return .failure(.closed) }
        guard nextWriteSequence < UInt64.max, nextReadSequence < UInt64.max else {
            markFailed()
            return .failure(.closed)
        }
        let payload = Data(connectionID.utf8)
        let frame = TunnelPeerControlFrame(kind: .clientIdentity, sequence: nextWriteSequence, payload: payload)
        let encoded: Data
        switch TunnelPeerControlFrameCodec.encode(frame) {
        case let .success(value): encoded = value
        case let .failure(error): return .failure(.invalidFrame(error))
        }
        let deadline = Self.deadline(afterMilliseconds: timeoutMilliseconds)
        switch writeAll(encoded, deadline: deadline) {
        case .success:
            nextWriteSequence += 1
            nextReadSequence += 1
            return .success(())
        case let .failure(error):
            markFailed()
            return .failure(error)
        }
    }

    func sendRequest(_ payload: Data, timeoutMilliseconds: Int32 = 10_000) -> Result<UInt64, MCPPeerControlClientFailure> {
        writeLock.lock()
        defer { writeLock.unlock() }
        guard !isFailed else { return .failure(.closed) }
        guard nextWriteSequence < UInt64.max else {
            markFailed()
            return .failure(.closed)
        }
        let deadline = Self.deadline(afterMilliseconds: timeoutMilliseconds)
        let frame = TunnelPeerControlFrame(kind: .request, sequence: nextWriteSequence, payload: payload)
        let encoded: Data
        switch TunnelPeerControlFrameCodec.encode(frame) {
        case let .success(value): encoded = value
        case let .failure(error): return .failure(.invalidFrame(error))
        }
        switch writeAll(encoded, deadline: deadline) {
        case .success:
            break
        case let .failure(error):
            markFailed()
            return .failure(error)
        }
        let sequence = nextWriteSequence
        nextWriteSequence += 1
        return .success(sequence)
    }

    func receiveAdmission(timeoutMilliseconds: Int32 = 10_000) -> Result<TunnelPeerControlFrame, MCPPeerControlClientFailure> {
        readLock.lock()
        defer { readLock.unlock() }
        guard !isFailed else { return .failure(.closed) }

        let deadline = Self.deadline(afterMilliseconds: timeoutMilliseconds)
        var header = Data(count: TunnelPeerControlFrame.headerByteCount)
        switch readExactly(into: &header, deadline: deadline) {
        case .success: break
        case let .failure(error):
            markFailed()
            return .failure(error)
        }

        let length: Int
        switch TunnelPeerControlFrameCodec.payloadLength(fromHeader: header) {
        case let .success(value): length = value
        case let .failure(error):
            markFailed()
            return .failure(.invalidFrame(error))
        }
        var complete = header
        var payload = Data(count: length)
        switch readExactly(into: &payload, deadline: deadline) {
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
        guard frame.kind == .admission else {
            markFailed()
            return .failure(.unexpectedKind(expected: .admission, received: frame.kind))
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

    func close() {
        markFailed()
    }

    private var isFailed: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return failed
    }

    private func markFailed() {
        stateLock.lock()
        let shouldShutdown = !failed
        failed = true
        stateLock.unlock()
        if shouldShutdown { _ = Darwin.shutdown(descriptor, SHUT_RDWR) }
    }

    private func readExactly(
        into data: inout Data,
        deadline: UInt64
    ) -> Result<Void, MCPPeerControlClientFailure> {
        var offset = 0
        while offset < data.count {
            guard let timeout = Self.remainingMilliseconds(until: deadline) else {
                return .failure(.timedOut)
            }
            var descriptorEvents = pollfd(fd: descriptor, events: Int16(POLLIN | POLLHUP | POLLERR), revents: 0)
            let pollResult = Darwin.poll(&descriptorEvents, 1, timeout)
            if pollResult < 0 {
                if errno == EINTR { continue }
                return .failure(.io(errno))
            }
            if pollResult == 0 || Self.remainingMilliseconds(until: deadline) == nil {
                return .failure(.timedOut)
            }
            if descriptorEvents.revents & Int16(POLLNVAL | POLLERR) != 0 { return .failure(.io(EIO)) }
            let count = data.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.read(descriptor, base.advanced(by: offset), raw.count - offset)
            }
            if count < 0 {
                if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK { continue }
                return .failure(.io(errno))
            }
            if count == 0 {
                return .failure(offset == 0 ? .peerClosed : .truncatedFrame)
            }
            offset += count
        }
        return .success(())
    }

    private func writeAll(
        _ data: Data,
        deadline: UInt64
    ) -> Result<Void, MCPPeerControlClientFailure> {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return .failure(.closed) }
            var offset = 0
            while offset < raw.count {
                guard let timeout = Self.remainingMilliseconds(until: deadline) else {
                    return .failure(.timedOut)
                }
                var descriptorEvents = pollfd(fd: descriptor, events: Int16(POLLOUT | POLLHUP | POLLERR), revents: 0)
                let pollResult = Darwin.poll(&descriptorEvents, 1, timeout)
                if pollResult < 0 {
                    if errno == EINTR { continue }
                    return .failure(.io(errno))
                }
                if pollResult == 0 || Self.remainingMilliseconds(until: deadline) == nil {
                    return .failure(.timedOut)
                }
                if descriptorEvents.revents & Int16(POLLNVAL | POLLERR | POLLHUP) != 0 {
                    return .failure(.peerClosed)
                }
                let count = Darwin.send(descriptor, base.advanced(by: offset), raw.count - offset, Int32(MSG_DONTWAIT))
                if count < 0 {
                    if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK { continue }
                    return .failure(errno == EPIPE ? .peerClosed : .io(errno))
                }
                guard count > 0 else { return .failure(.peerClosed) }
                offset += count
            }
            return .success(())
        }
    }

    private static func deadline(afterMilliseconds milliseconds: Int32) -> UInt64 {
        let now = DispatchTime.now().uptimeNanoseconds
        let duration = UInt64(max(milliseconds, 0)) * 1_000_000
        let (deadline, overflow) = now.addingReportingOverflow(duration)
        return overflow ? UInt64.max : deadline
    }

    private static func remainingMilliseconds(until deadline: UInt64) -> Int32? {
        let now = DispatchTime.now().uptimeNanoseconds
        guard now < deadline else { return nil }
        let remaining = deadline - now
        let milliseconds = remaining / 1_000_000 + (remaining % 1_000_000 == 0 ? 0 : 1)
        return Int32(min(milliseconds, UInt64(Int32.max)))
    }
}
