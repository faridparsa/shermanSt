import Darwin
import Foundation
import ShermanStCore

enum DarwinTunnelPeerSocketListenerFailure: Error, Equatable, Sendable {
    case invalidSocketPath
    case privateDirectoryUnsafe
    case socketPathAlreadyExists
    case socketCreateFailed(Int32)
    case bindFailed(Int32)
    case listenFailed(Int32)
    case acceptFailed(Int32)
    case peerAttestation(DarwinTunnelPeerInspectionFailure)
    case invalidHandshake
    case handshakeIOFailed(Int32)
    case startupTimedOut
    case listenerStopped
}

/// One-connection AF_UNIX listener for one supervised tunnel-client generation.
/// Construct/start this before posix_spawn; acceptAndAttest uses one absolute
/// monotonic startup deadline and belongs on a dedicated worker, never under
/// an authority or registry lock.
final class DarwinTunnelPeerSocketListener {
    static let defaultStartupTimeoutNanoseconds: UInt64 = 15_000_000_000

    private let socketPath: String
    private let ownerUID: UInt32
    private let lock = NSLock()
    private var listenerFD: Int32 = -1
    private var socketDevice: dev_t = 0
    private var socketInode: ino_t = 0

    init(socketPath: String, ownerUID: UInt32 = UInt32(geteuid())) {
        self.socketPath = socketPath
        self.ownerUID = ownerUID
    }

    func start() -> Result<Void, DarwinTunnelPeerSocketListenerFailure> {
        lock.lock()
        defer { lock.unlock() }
        guard listenerFD < 0 else { return .failure(.socketPathAlreadyExists) }
        guard Self.hasCanonicalParentPath(socketPath) else {
            return .failure(.invalidSocketPath)
        }

        let pathBytes = Array(socketPath.utf8CString)
        var address = sockaddr_un()
        let pathCapacity = MemoryLayout.size(ofValue: address.sun_path)
        let addressLength = MemoryLayout<UInt8>.size + MemoryLayout<sa_family_t>.size + pathBytes.count
        guard pathBytes.count <= pathCapacity, addressLength <= Int(UInt8.max) else {
            return .failure(.invalidSocketPath)
        }

        let directoryPath = URL(fileURLWithPath: socketPath).deletingLastPathComponent().path
        var directoryInfo = stat()
        guard Darwin.lstat(directoryPath, &directoryInfo) == 0,
              (directoryInfo.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR),
              UInt32(directoryInfo.st_uid) == ownerUID,
              (directoryInfo.st_mode & mode_t(0o777)) == mode_t(0o700) else {
            return .failure(.privateDirectoryUnsafe)
        }

        var existingInfo = stat()
        if Darwin.lstat(socketPath, &existingInfo) == 0 {
            return .failure(.socketPathAlreadyExists)
        }
        guard errno == ENOENT else {
            return .failure(.invalidSocketPath)
        }

        let descriptor = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return .failure(.socketCreateFailed(errno)) }
        guard fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0 else {
            let error = errno
            _ = Darwin.close(descriptor)
            return .failure(.socketCreateFailed(error))
        }
        var noSignal: Int32 = 1
        let noSignalSet = withUnsafePointer(to: &noSignal) {
            setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, $0, socklen_t(MemoryLayout<Int32>.size))
        } == 0
        guard noSignalSet else {
            let error = errno
            _ = Darwin.close(descriptor)
            return .failure(.socketCreateFailed(error))
        }

        address.sun_len = UInt8(addressLength)
        address.sun_family = sa_family_t(AF_UNIX)
        let copied = withUnsafeMutableBytes(of: &address.sun_path) { raw in
            guard pathBytes.count <= raw.count else { return false }
            for (index, byte) in pathBytes.enumerated() {
                raw[index] = UInt8(bitPattern: byte)
            }
            return true
        }
        guard copied else {
            _ = Darwin.close(descriptor)
            return .failure(.invalidSocketPath)
        }

        let bindResult = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(descriptor, $0, socklen_t(addressLength))
            }
        }
        guard bindResult == 0 else {
            let error = errno
            _ = Darwin.close(descriptor)
            return .failure(.bindFailed(error))
        }

        var socketInfo = stat()
        let chmodResult = chmod(socketPath, mode_t(S_IRUSR | S_IWUSR))
        let socketStatResult = Darwin.lstat(socketPath, &socketInfo)
        guard chmodResult == 0,
              socketStatResult == 0,
              (socketInfo.st_mode & mode_t(S_IFMT)) == mode_t(S_IFSOCK),
              UInt32(socketInfo.st_uid) == ownerUID,
              (socketInfo.st_mode & mode_t(0o777)) == mode_t(0o600) else {
            _ = Darwin.close(descriptor)
            if socketStatResult == 0 {
                removeSocketIfOwned(device: socketInfo.st_dev, inode: socketInfo.st_ino)
            }
            return .failure(.privateDirectoryUnsafe)
        }

        guard Darwin.listen(descriptor, 1) == 0 else {
            let error = errno
            _ = Darwin.close(descriptor)
            removeSocketIfOwned(device: socketInfo.st_dev, inode: socketInfo.st_ino)
            return .failure(.listenFailed(error))
        }

        socketDevice = socketInfo.st_dev
        socketInode = socketInfo.st_ino
        listenerFD = descriptor
        return .success(())
    }

    func acceptAndAttest(
        launch: TunnelClientLaunchRecord,
        timeoutNanoseconds: UInt64 = DarwinTunnelPeerSocketListener.defaultStartupTimeoutNanoseconds
    ) -> Result<DarwinTunnelPeerConnection, DarwinTunnelPeerSocketListenerFailure> {
        lock.lock()
        let descriptor = listenerFD
        lock.unlock()
        guard descriptor >= 0 else { return .failure(.listenerStopped) }
        let (deadline, overflow) = DispatchTime.now().uptimeNanoseconds
            .addingReportingOverflow(timeoutNanoseconds)
        guard timeoutNanoseconds > 0, !overflow else {
            stop()
            return .failure(.startupTimedOut)
        }

        var acceptedFD: Int32 = -1
        while acceptedFD < 0 {
            guard waitForSocket(descriptor, events: Int16(POLLIN), deadline: deadline) else {
                let error = errno
                stop()
                return .failure(error == ETIMEDOUT ? .startupTimedOut : .acceptFailed(error))
            }
            acceptedFD = Darwin.accept(descriptor, nil, nil)
            if acceptedFD < 0 && errno != EINTR {
                let error = errno
                stop()
                return .failure(.acceptFailed(error))
            }
        }

        guard fcntl(acceptedFD, F_SETFD, FD_CLOEXEC) == 0 else {
            let error = errno
            _ = Darwin.close(acceptedFD)
            stop()
            return .failure(.handshakeIOFailed(error))
        }
        var noSignal: Int32 = 1
        let noSignalSet = withUnsafePointer(to: &noSignal) {
            setsockopt(acceptedFD, SOL_SOCKET, SO_NOSIGPIPE, $0, socklen_t(MemoryLayout<Int32>.size))
        } == 0
        guard noSignalSet else {
            let error = errno
            _ = Darwin.close(acceptedFD)
            stop()
            return .failure(.handshakeIOFailed(error))
        }

        switch DarwinTunnelPeerInspector.attest(acceptedSocketFD: acceptedFD, launch: launch) {
        case let .failure(reason):
            _ = Darwin.close(acceptedFD)
            stop()
            return .failure(.peerAttestation(reason))
        case let .success(context):
            guard let hello = readLine(
                from: acceptedFD,
                maximumBytes: TunnelPeerHandshake.maximumLineBytes,
                deadline: deadline
            ) else {
                let error = errno
                _ = Darwin.close(acceptedFD)
                stop()
                return .failure(error == ETIMEDOUT ? .startupTimedOut : .handshakeIOFailed(error))
            }
            guard TunnelPeerHandshake.isHello(hello) else {
                _ = Darwin.close(acceptedFD)
                stop()
                return .failure(.invalidHandshake)
            }
            guard writeAll(TunnelPeerHandshake.readyLine, to: acceptedFD, deadline: deadline) else {
                let error = errno
                _ = Darwin.close(acceptedFD)
                stop()
                return .failure(error == ETIMEDOUT ? .startupTimedOut : .handshakeIOFailed(error))
            }
            stop()
            return .success(DarwinTunnelPeerConnection(fileDescriptor: acceptedFD, context: context))
        }
    }

    func stop() {
        lock.lock()
        let descriptor = listenerFD
        listenerFD = -1
        let device = socketDevice
        let inode = socketInode
        socketDevice = 0
        socketInode = 0
        lock.unlock()

        if descriptor >= 0 {
            _ = Darwin.shutdown(descriptor, SHUT_RDWR)
            _ = Darwin.close(descriptor)
        }
        if inode != 0 { removeSocketIfOwned(device: device, inode: inode) }
    }

    deinit {
        stop()
    }

    private static func hasCanonicalParentPath(_ path: String) -> Bool {
        guard path.hasPrefix("/"), !path.contains("\0"), !path.contains("//"),
              let separator = path.lastIndex(of: "/"), separator != path.startIndex else {
            return false
        }
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !components.contains("."),
              !components.contains(".."),
              components.last?.isEmpty == false else { return false }
        let parent = String(path[..<separator])
        guard let resolved = realpath(parent, nil) else { return false }
        let canonicalParent = String(cString: resolved)
        free(resolved)
        return canonicalParent == parent
    }

    private func removeSocketIfOwned(device: dev_t, inode: ino_t) {
        var info = stat()
        guard Darwin.lstat(socketPath, &info) == 0,
              info.st_dev == device,
              info.st_ino == inode,
              UInt32(info.st_uid) == ownerUID,
              (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFSOCK) else {
            return
        }
        _ = Darwin.unlink(socketPath)
    }

    private func readLine(
        from descriptor: Int32,
        maximumBytes: Int,
        deadline: UInt64
    ) -> Data? {
        var line = Data()
        var byte: UInt8 = 0
        while line.count <= maximumBytes {
            guard waitForSocket(descriptor, events: Int16(POLLIN), deadline: deadline) else {
                return nil
            }
            let count = Darwin.read(descriptor, &byte, 1)
            if count < 0 {
                if errno == EINTR { continue }
                return nil
            }
            guard count == 1 else { return nil }
            if byte == 0x0A {
                if line.last == 0x0D { line.removeLast() }
                return line
            }
            line.append(byte)
        }
        return nil
    }

    private func writeAll(_ data: Data, to descriptor: Int32, deadline: UInt64) -> Bool {
        data.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return false }
            var offset = 0
            while offset < rawBuffer.count {
                guard waitForSocket(descriptor, events: Int16(POLLOUT), deadline: deadline) else {
                    return false
                }
                let written = Darwin.write(
                    descriptor,
                    baseAddress.advanced(by: offset),
                    rawBuffer.count - offset
                )
                if written < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                guard written > 0 else { return false }
                offset += written
            }
            return true
        }
    }

    /// Readiness waits use one absolute monotonic deadline across accept and
    /// both handshake directions, so a peer cannot hold startup indefinitely
    /// by connecting or sending one byte at a time.
    private func waitForSocket(_ descriptor: Int32, events: Int16, deadline: UInt64) -> Bool {
        while true {
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < deadline else {
                errno = ETIMEDOUT
                return false
            }
            let remaining = deadline - now
            let roundedMilliseconds = remaining / 1_000_000 + (remaining % 1_000_000 == 0 ? 0 : 1)
            let timeoutMilliseconds = Int32(min(roundedMilliseconds, UInt64(Int32.max)))
            var state = pollfd()
            state.fd = descriptor
            state.events = events
            let result = Darwin.poll(&state, 1, timeoutMilliseconds)
            if result > 0 {
                if state.revents & Int16(POLLNVAL) != 0 {
                    errno = EBADF
                    return false
                }
                if state.revents & (Int16(POLLERR) | Int16(POLLHUP)) != 0,
                   state.revents & events == 0 {
                    errno = ECONNRESET
                    return false
                }
                if state.revents & events != 0 {
                    guard DispatchTime.now().uptimeNanoseconds < deadline else {
                        errno = ETIMEDOUT
                        return false
                    }
                    return true
                }
                continue
            }
            if result == 0 {
                errno = ETIMEDOUT
                return false
            }
            if errno == EINTR { continue }
            return false
        }
    }
}

final class DarwinTunnelPeerConnection {
    let context: CanonicalTunnelPeerContext
    private let controlChannel: DarwinTunnelPeerControlChannel

    init(fileDescriptor: Int32, context: CanonicalTunnelPeerContext) {
        self.context = context
        controlChannel = DarwinTunnelPeerControlChannel(fileDescriptor: fileDescriptor)
    }

    /// Receives a bounded request frame from the attested MCP child. The caller
    /// must validate the JSON-RPC envelope and bind all identity to `context`.
    func receiveRequestFrame() -> Result<TunnelPeerControlFrame, DarwinTunnelPeerControlChannelFailure> {
        guard isOpen else { return .failure(.closed) }
        return controlChannel.receive(expectedKind: .request)
    }

    /// Sends the app's admission decision; this is not a dispatch authorization
    /// by itself. Only the app-owned dispatcher may interpret the payload.
    func sendAdmissionFrame(payload: Data) -> Result<UInt64, DarwinTunnelPeerControlChannelFailure> {
        guard isOpen else { return .failure(.closed) }
        return controlChannel.send(kind: .admission, payload: payload)
    }

    var isOpen: Bool { controlChannel.isOpen }

    func close() {
        controlChannel.close()
    }

    deinit {
        close()
    }
}
