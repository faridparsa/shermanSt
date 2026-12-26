import Darwin
import Foundation
import ShermanStCore

/// App-side private AF_UNIX listener for Direct Local MCP Stdio clients
/// (Claude Desktop, Cursor, or any MCP client invoking `ShermanStMCPServer --local-mode`).
///
/// Security boundary:
/// - Creates `~/Library/Application Support/ShermanSt` with `0700` permissions
///   and binds `local-mcp.sock` with `0600` permissions.
/// - Verifies `getpeereid` / `LOCAL_PEERPID` so only same-UID local processes
///   can complete the `TunnelPeerHandshake`.
/// - Dispatches every framed `tools/call` through the app's single
///   `CanonicalToolDispatcher` (and `CanonicalCommitAuthority`).
final class DarwinLocalMCPPeerListener: @unchecked Sendable {
    static var defaultSocketPath: String {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/ShermanSt", isDirectory: true)
        return dir.appendingPathComponent("local-mcp.sock", isDirectory: false).path
    }

    private let socketPath: String
    private let dispatcher: CanonicalToolDispatcher
    private let onClientCountChanged: @Sendable (Int) -> Void

    private let lock = NSLock()
    private var listenFD: Int32 = -1
    private var running = false
    private var activeClients = 0

    init(
        socketPath: String = DarwinLocalMCPPeerListener.defaultSocketPath,
        dispatcher: CanonicalToolDispatcher,
        onClientCountChanged: @escaping @Sendable (Int) -> Void = { _ in }
    ) {
        self.socketPath = socketPath
        self.dispatcher = dispatcher
        self.onClientCountChanged = onClientCountChanged
    }

    var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return running
    }

    func start() -> Bool {
        lock.lock()
        if running {
            lock.unlock()
            return true
        }
        lock.unlock()

        let parentURL = URL(fileURLWithPath: socketPath).deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(
                at: parentURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parentURL.path)
        } catch {
            return false
        }

        _ = Darwin.unlink(socketPath)

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)

        var address = sockaddr_un()
        let pathBytes = Array(socketPath.utf8CString)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        let length = MemoryLayout<UInt8>.size + MemoryLayout<sa_family_t>.size + pathBytes.count
        guard pathBytes.count <= capacity, length <= Int(UInt8.max) else {
            _ = Darwin.close(fd)
            return false
        }
        address.sun_len = UInt8(length)
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            for (index, byte) in pathBytes.enumerated() {
                raw[index] = UInt8(bitPattern: byte)
            }
        }

        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(length))
            }
        }
        guard bound == 0 else {
            _ = Darwin.close(fd)
            return false
        }
        _ = chmod(socketPath, 0o600)
        guard Darwin.listen(fd, 8) == 0 else {
            _ = Darwin.close(fd)
            _ = Darwin.unlink(socketPath)
            return false
        }

        lock.lock()
        listenFD = fd
        running = true
        lock.unlock()

        Thread.detachNewThread { [weak self] in
            self?.acceptLoop(listenFD: fd)
        }
        return true
    }

    func stop() {
        lock.lock()
        let fd = listenFD
        listenFD = -1
        running = false
        lock.unlock()

        if fd >= 0 {
            _ = Darwin.shutdown(fd, SHUT_RDWR)
            _ = Darwin.close(fd)
        }
        _ = Darwin.unlink(socketPath)
    }

    private func acceptLoop(listenFD: Int32) {
        while isRunning {
            let clientFD = Darwin.accept(listenFD, nil, nil)
            if clientFD < 0 {
                if errno == EINTR { continue }
                break
            }
            _ = fcntl(clientFD, F_SETFD, FD_CLOEXEC)
            var noSigPipe: Int32 = 1
            _ = withUnsafePointer(to: &noSigPipe) {
                setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, $0, socklen_t(MemoryLayout<Int32>.size))
            }
            Thread.detachNewThread { [weak self] in
                self?.handleClient(fd: clientFD)
            }
        }
    }

    private func handleClient(fd: Int32) {
        defer { _ = Darwin.close(fd) }

        // Verify same-UID peer via kernel getpeereid.
        var peerUID: uid_t = 0
        var peerGID: gid_t = 0
        guard getpeereid(fd, &peerUID, &peerGID) == 0,
              peerUID == geteuid() else {
            return
        }

        // Verify peer process identity via kernel LOCAL_PEERPID + proc_pidpath.
        var peerPID: pid_t = 0
        var pidLen = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &peerPID, &pidLen) == 0,
              peerPID > 0 else {
            return
        }
        let peerPath = Self.executablePath(for: peerPID)
        let isVerifiedMCPHelper = peerPath.map { Self.isTrustedMCPHelperPath($0) } ?? false

        // Complete TunnelPeerHandshake.
        guard let hello = readLine(from: fd, maximumBytes: TunnelPeerHandshake.maximumLineBytes),
              TunnelPeerHandshake.isHello(hello),
              writeAll(TunnelPeerHandshake.readyLine, to: fd) else {
            return
        }

        adjustClientCount(+1)
        defer { adjustClientCount(-1) }

        var clientConnectionID: ConnectionID = .genericDefault
        var receivedRequest = false

        while isRunning {
            guard let requestFrame = readControlFrame(from: fd) else { break }
            if requestFrame.kind == .clientIdentity {
                // Only honor a clientIdentity claim from a verified ShermanStMCPServer helper process;
                // never trust arbitrary same-UID processes asserting a connection identity.
                guard isVerifiedMCPHelper,
                      !receivedRequest,
                      requestFrame.payload.count <= 256,
                      let rawIdentity = String(data: requestFrame.payload, encoding: .utf8)?
                        .trimmingCharacters(in: .whitespacesAndNewlines),
                      let parsed = ConnectionID.parse(rawIdentity),
                      parsed.kind != .chatGPTTunnel else {
                    break
                }
                clientConnectionID = parsed
                continue
            }
            guard requestFrame.kind == .request else { break }
            receivedRequest = true

            let semaphore = DispatchSemaphore(value: 0)
            let responseBox = ResponseBox()
            let payload = requestFrame.payload
            let dispatcher = self.dispatcher
            let resolvedConnectionID = clientConnectionID
            Task {
                let result = await dispatcher.dispatchRawToolCall(
                    payload,
                    transport: .localStdio,
                    connectionID: resolvedConnectionID
                )
                responseBox.set(result.encodeJSON())
                semaphore.signal()
            }
            semaphore.wait()

            guard let responsePayload = responseBox.get(),
                  case let .success(encodedFrame) = TunnelPeerControlFrameCodec.encode(
                      TunnelPeerControlFrame(kind: .admission, sequence: requestFrame.sequence, payload: responsePayload)
                  ),
                  writeAll(encodedFrame, to: fd) else {
                break
            }
        }
    }

    private func adjustClientCount(_ delta: Int) {
        lock.lock()
        activeClients = max(0, activeClients + delta)
        let current = activeClients
        lock.unlock()
        onClientCountChanged(current)
    }

    private func readControlFrame(from fd: Int32) -> TunnelPeerControlFrame? {
        guard let header = readExact(TunnelPeerControlFrame.headerByteCount, from: fd),
              case let .success(payloadLength) = TunnelPeerControlFrameCodec.payloadLength(fromHeader: header) else {
            return nil
        }
        guard let payload = readExact(payloadLength, from: fd) else { return nil }
        var full = Data(capacity: header.count + payload.count)
        full.append(header)
        full.append(payload)
        guard case let .success(frame) = TunnelPeerControlFrameCodec.decode(full) else {
            return nil
        }
        return frame
    }

    private func readExact(_ count: Int, from fd: Int32) -> Data? {
        guard count >= 0 else { return nil }
        if count == 0 { return Data() }
        var buffer = [UInt8](repeating: 0, count: count)
        var offset = 0
        while offset < count {
            let n = Darwin.read(fd, &buffer[offset], count - offset)
            if n < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if n == 0 { return nil }
            offset += n
        }
        return Data(buffer)
    }

    private func readLine(from fd: Int32, maximumBytes: Int) -> Data? {
        var line = Data()
        var byte: UInt8 = 0
        while line.count <= maximumBytes {
            let n = Darwin.read(fd, &byte, 1)
            if n < 0 {
                if errno == EINTR { continue }
                return nil
            }
            guard n == 1 else { return nil }
            if byte == 0x0A {
                if line.last == 0x0D { line.removeLast() }
                return line
            }
            line.append(byte)
        }
        return nil
    }

    private func writeAll(_ data: Data, to fd: Int32) -> Bool {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return false }
            var offset = 0
            while offset < raw.count {
                let n = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                guard n > 0 else { return false }
                offset += n
            }
            return true
        }
    }

    static func executablePath(for pid: pid_t) -> String? {
        guard pid > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        let bytes = buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }

    static func isTrustedMCPHelperPath(
        _ peerPath: String,
        expectedAppBundleURL: URL? = Bundle.main.bundleURL
    ) -> Bool {
        let resolvedPeer = URL(fileURLWithPath: peerPath).resolvingSymlinksInPath().standardizedFileURL
        guard resolvedPeer.lastPathComponent == "ShermanStMCPServer" else {
            return false
        }
        if let appURL = expectedAppBundleURL {
            let bundledHelper = appURL
                .appendingPathComponent("Contents/Helpers/ShermanStMCPServer", isDirectory: false)
                .resolvingSymlinksInPath().standardizedFileURL
            if FileManager.default.isExecutableFile(atPath: bundledHelper.path) {
                return resolvedPeer.path == bundledHelper.path
            }
        }
        if let execDir = Bundle.main.executableURL?.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL {
            return resolvedPeer.deletingLastPathComponent().path == execDir.path
        }
        return false
    }

    private final class ResponseBox: @unchecked Sendable {
        private let lock = NSLock()
        private var data: Data?
        func set(_ value: Data?) { lock.lock(); data = value; lock.unlock() }
        func get() -> Data? { lock.lock(); defer { lock.unlock() }; return data }
    }
}
