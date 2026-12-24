import Darwin
import Foundation
import ShermanStCore

struct PTYPollResult: Sendable {
    let sessionID: String
    let state: PTYSessionState
    let exitCode: Int32?
    let output: String
    let nextCursor: Int
    let droppedBytes: Int
    let elapsedMs: Int
}

struct PTYStdinResult: Sendable {
    let sessionID: String
    let bytesSent: Int
    let signalSent: String?
    let state: PTYSessionState
}

struct PTYSpawnResult: Sendable {
    let sessionID: String
    let pid: Int32
    let state: PTYSessionState
    let initialOutput: String
    let nextCursor: Int
    let ttlSeconds: Int
}

/// Manages supervised POSIX PTY terminal sessions scoped strictly to `ProfileScopeID`.
/// Enforces per-scope/global capacity limits, 1 MiB output ring buffer, TTL expiry, and
/// immediate teardown on kill-switch, pause, or stop.
final class InteractivePTYSessionManager: @unchecked Sendable {
    static let shared = InteractivePTYSessionManager()
    static let maxSessionsPerScope = 4
    static let maxGlobalSessions = 8
    static let ringBufferCapacity = 1_048_576
    static let defaultTTLSeconds = 300
    static let maxTTLSeconds = 1_800

    private final class SessionEntry {
        let sessionID: String
        let scopeID: ProfileScopeID
        let command: String
        let createdAt: Date
        var expiresAt: Date
        var masterFD: Int32
        var process: Process
        var pid: Int32
        var readSource: DispatchSourceRead?
        var ringData = Data()
        var totalBytesWritten: Int = 0
        var baseOffset: Int = 0
        var droppedBytes: Int = 0
        var lastReadCursor: Int = 0
        var state: PTYSessionState = .running
        var exitCode: Int32?

        init(
            sessionID: String,
            scopeID: ProfileScopeID,
            command: String,
            createdAt: Date,
            expiresAt: Date,
            masterFD: Int32,
            process: Process,
            pid: Int32
        ) {
            self.sessionID = sessionID
            self.scopeID = scopeID
            self.command = command
            self.createdAt = createdAt
            self.expiresAt = expiresAt
            self.masterFD = masterFD
            self.process = process
            self.pid = pid
        }
    }

    private let lock = NSLock()
    private let ioQueue = DispatchQueue(label: "local.shermanst.pty-io", qos: .userInitiated, attributes: .concurrent)
    private var sessions: [String: SessionEntry] = [:]

    private init() {}

    func spawn(
        scopeID: ProfileScopeID,
        command: String,
        workingDirectory: String,
        environment: [String: String],
        cols: Int,
        rows: Int,
        ttlSeconds: Int,
        initialWaitMs: Int,
        userZshStartup: Bool,
        forwardSSHAgentSocket: Bool = false
    ) async -> Result<PTYSpawnResult, NSError> {
        let now = Date()
        pruneExpiredLocked(now: now)

        let (activeGlobal, activeScope): (Int, Int) = lock.withLock {
            (
                sessions.values.filter { $0.state == .running }.count,
                sessions.values.filter { $0.scopeID == scopeID && $0.state == .running }.count
            )
        }

        if activeScope >= Self.maxSessionsPerScope {
            return .failure(NSError(
                domain: "ShermanSt.PTY",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "PTY_LIMIT_REACHED: Maximum concurrent PTY sessions per connection/target (\(Self.maxSessionsPerScope)) reached. Terminate or poll completed sessions first."]
            ))
        }
        if activeGlobal >= Self.maxGlobalSessions {
            return .failure(NSError(
                domain: "ShermanSt.PTY",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "PTY_GLOBAL_LIMIT_REACHED: Maximum global PTY sessions (\(Self.maxGlobalSessions)) reached."]
            ))
        }

        var masterFD: Int32 = -1
        var slaveFD: Int32 = -1
        var win = winsize(
            ws_row: UInt16(clamping: rows),
            ws_col: UInt16(clamping: cols),
            ws_xpixel: 0,
            ws_ypixel: 0
        )
        guard Darwin.openpty(&masterFD, &slaveFD, nil, nil, &win) == 0, masterFD >= 0, slaveFD >= 0 else {
            return .failure(NSError(
                domain: "ShermanSt.PTY",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "Failed to allocate POSIX PTY (errno=\(errno))."]
            ))
        }
        _ = fcntl(masterFD, F_SETFD, FD_CLOEXEC)
        let currentFlags = fcntl(masterFD, F_GETFL, 0)
        if currentFlags >= 0 {
            _ = fcntl(masterFD, F_SETFL, currentFlags | O_NONBLOCK)
        }

        let slaveHandle = FileHandle(fileDescriptor: slaveFD, closeOnDealloc: false)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = TerminalExecutionPolicy.zshArguments(
            for: command,
            loadUserZshStartupFiles: userZshStartup,
            forwardSSHAgentSocket: forwardSSHAgentSocket
        )
        process.currentDirectoryURL = URL(fileURLWithPath: workingDirectory, isDirectory: true)
        var env = environment
        env["TERM"] = "xterm-256color"
        env["COLUMNS"] = "\(cols)"
        env["LINES"] = "\(rows)"
        process.environment = env
        process.standardInput = slaveHandle
        process.standardOutput = slaveHandle
        process.standardError = slaveHandle

        let sessionID = "pty-\(UUID().uuidString.lowercased().prefix(12))"
        let boundedTTL = min(max(30, ttlSeconds), Self.maxTTLSeconds)
        let expiresAt = now.addingTimeInterval(TimeInterval(boundedTTL))

        do {
            try process.run()
            _ = Darwin.close(slaveFD)
        } catch {
            _ = Darwin.close(slaveFD)
            _ = Darwin.close(masterFD)
            return .failure(NSError(
                domain: "ShermanSt.PTY",
                code: 4,
                userInfo: [NSLocalizedDescriptionKey: "Failed to launch PTY command: \(error.localizedDescription)"]
            ))
        }

        let entry = SessionEntry(
            sessionID: sessionID,
            scopeID: scopeID,
            command: command,
            createdAt: now,
            expiresAt: expiresAt,
            masterFD: masterFD,
            process: process,
            pid: process.processIdentifier
        )

        let source = DispatchSource.makeReadSource(fileDescriptor: masterFD, queue: ioQueue)
        source.setEventHandler { [weak self] in
            self?.drainAvailableBytes(for: sessionID)
        }
        source.setCancelHandler { [weak entry] in
            guard let entry else { return }
            if entry.masterFD >= 0 {
                _ = Darwin.close(entry.masterFD)
                entry.masterFD = -1
            }
        }
        entry.readSource = source

        process.terminationHandler = { [weak self] proc in
            self?.handleTermination(sessionID: sessionID, status: proc.terminationStatus)
        }

        lock.withLock {
            sessions[sessionID] = entry
        }
        SupervisedTerminalProcessRegistry.shared.register(pid: entry.pid)

        source.resume()
        scheduleExpiryTimer(sessionID: sessionID, afterSeconds: boundedTTL)

        if initialWaitMs > 0 {
            let pollRes = await poll(
                scopeID: scopeID,
                sessionID: sessionID,
                cursor: 0,
                waitMs: initialWaitMs,
                maxBytes: 32_768,
                terminateIfDone: false
            )
            if case let .success(polled) = pollRes {
                return .success(PTYSpawnResult(
                    sessionID: sessionID,
                    pid: entry.pid,
                    state: polled.state,
                    initialOutput: polled.output,
                    nextCursor: polled.nextCursor,
                    ttlSeconds: boundedTTL
                ))
            }
        }

        return .success(PTYSpawnResult(
            sessionID: sessionID,
            pid: entry.pid,
            state: entry.state,
            initialOutput: "",
            nextCursor: 0,
            ttlSeconds: boundedTTL
        ))
    }

    func sendInput(
        scopeID: ProfileScopeID,
        sessionID: String,
        data: String?,
        appendNewline: Bool,
        signal: PTYSignalKind?
    ) -> Result<PTYStdinResult, NSError> {
        pruneExpiredLocked(now: Date())
        lock.lock()
        guard let entry = sessions[sessionID] else {
            lock.unlock()
            return .failure(NSError(domain: "ShermanSt.PTY", code: 10, userInfo: [NSLocalizedDescriptionKey: "PTY_SESSION_NOT_FOUND: Session '\(sessionID)' does not exist or has expired."]))
        }
        guard entry.scopeID == scopeID else {
            lock.unlock()
            return .failure(NSError(domain: "ShermanSt.PTY", code: 11, userInfo: [NSLocalizedDescriptionKey: "PTY_SCOPE_MISMATCH: Session '\(sessionID)' belongs to another connection/target scope."]))
        }
        guard entry.state == .running, entry.masterFD >= 0 else {
            let st = entry.state
            lock.unlock()
            return .failure(NSError(domain: "ShermanSt.PTY", code: 12, userInfo: [NSLocalizedDescriptionKey: "PTY_SESSION_EXITED: Session '\(sessionID)' is in state '\(st.rawValue)'."]))
        }
        let fd = entry.masterFD
        let pid = entry.pid
        lock.unlock()

        var bytesSent = 0
        if let data {
            let payload = appendNewline ? (data + "\n") : data
            let rawBytes = Array(payload.utf8)
            var offset = 0
            while offset < rawBytes.count {
                let n = rawBytes.withUnsafeBytes { ptr -> Int in
                    guard let base = ptr.baseAddress else { return -1 }
                    return Darwin.write(fd, base.advanced(by: offset), rawBytes.count - offset)
                }
                if n > 0 {
                    offset += n
                } else if n < 0 && (errno == EINTR || errno == EAGAIN) {
                    usleep(5_000)
                } else {
                    break
                }
            }
            bytesSent = offset
        }

        if let signal {
            switch signal {
            case .sigint:
                var ctrlC: UInt8 = 0x03
                _ = Darwin.write(fd, &ctrlC, 1)
                if pid > 0 { _ = Darwin.kill(-pid, SIGINT) }
            case .sigterm:
                if pid > 0 { _ = Darwin.kill(-pid, SIGTERM) }
                entry.process.terminate()
            case .eof:
                var eofByte: UInt8 = 0x04
                _ = Darwin.write(fd, &eofByte, 1)
            }
        }

        lock.lock()
        let currentState = sessions[sessionID]?.state ?? .exited
        lock.unlock()
        return .success(PTYStdinResult(
            sessionID: sessionID,
            bytesSent: bytesSent,
            signalSent: signal?.rawValue,
            state: currentState
        ))
    }

    func poll(
        scopeID: ProfileScopeID,
        sessionID: String,
        cursor: Int?,
        waitMs: Int,
        maxBytes: Int,
        terminateIfDone: Bool
    ) async -> Result<PTYPollResult, NSError> {
        let startTime = Date()
        let deadline = startTime.addingTimeInterval(Double(max(0, waitMs)) / 1000.0)

        while true {
            pruneExpiredLocked(now: Date())
            enum PollProbe {
                case missing
                case scopeMismatch
                case wait
                case ready
            }
            let probe: PollProbe = lock.withLock {
                guard let entry = sessions[sessionID] else { return .missing }
                guard entry.scopeID == scopeID else { return .scopeMismatch }
                let effectiveCursor = max(entry.baseOffset, cursor ?? entry.lastReadCursor)
                let hasNewData = entry.totalBytesWritten > effectiveCursor
                let isDone = entry.state != .running
                return (hasNewData || isDone) ? .ready : .wait
            }
            switch probe {
            case .missing:
                return .failure(NSError(domain: "ShermanSt.PTY", code: 10, userInfo: [NSLocalizedDescriptionKey: "PTY_SESSION_NOT_FOUND: Session '\(sessionID)' does not exist or has expired."]))
            case .scopeMismatch:
                return .failure(NSError(domain: "ShermanSt.PTY", code: 11, userInfo: [NSLocalizedDescriptionKey: "PTY_SCOPE_MISMATCH: Session '\(sessionID)' belongs to another connection/target scope."]))
            case .ready:
                break
            case .wait:
                if Date() >= deadline { break }
                try? await Task.sleep(nanoseconds: 25_000_000)
                continue
            }
            break
        }

        drainAvailableBytes(for: sessionID)

        let outcome: Result<PTYPollResult, NSError> = lock.withLock {
            guard let entry = sessions[sessionID] else {
                return .failure(NSError(domain: "ShermanSt.PTY", code: 10, userInfo: [NSLocalizedDescriptionKey: "PTY_SESSION_NOT_FOUND: Session '\(sessionID)' disappeared."]))
            }
            let requestedCursor = max(entry.baseOffset, cursor ?? entry.lastReadCursor)
            let startIndex = max(0, min(entry.ringData.count, requestedCursor - entry.baseOffset))
            let available = entry.ringData.count - startIndex
            let take = min(available, max(256, maxBytes))
            let rawSlice = entry.ringData.subdata(in: startIndex..<(startIndex + take))
            let decoded = Self.decodeValidUTF8Prefix(rawSlice)
            let actualAdvance = decoded.consumedBytes > 0 ? decoded.consumedBytes : rawSlice.count
            let nextCursor = requestedCursor + actualAdvance
            entry.lastReadCursor = max(entry.lastReadCursor, nextCursor)

            let result = PTYPollResult(
                sessionID: sessionID,
                state: entry.state,
                exitCode: entry.exitCode,
                output: decoded.text,
                nextCursor: nextCursor,
                droppedBytes: entry.droppedBytes,
                elapsedMs: max(0, Int((Date().timeIntervalSince(entry.createdAt) * 1000.0).rounded()))
            )

            if terminateIfDone && entry.state != .running {
                entry.readSource?.cancel()
                sessions.removeValue(forKey: sessionID)
            }
            return .success(result)
        }
        return outcome
    }

    func terminateAll(for scopeID: ProfileScopeID) {
        lock.lock()
        let ids = sessions.values.filter { $0.scopeID == scopeID }.map(\.sessionID)
        lock.unlock()
        for id in ids {
            terminateSession(id)
        }
    }

    func terminateAll() {
        lock.lock()
        let ids = Array(sessions.keys)
        lock.unlock()
        for id in ids {
            terminateSession(id)
        }
    }

    func activeSessionCount(for scopeID: ProfileScopeID? = nil) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return sessions.values.filter {
            $0.state == .running && (scopeID == nil || $0.scopeID == scopeID)
        }.count
    }

    // MARK: - Internal Helpers

    private func terminateSession(_ sessionID: String) {
        lock.lock()
        guard let entry = sessions[sessionID] else {
            lock.unlock()
            return
        }
        let pid = entry.pid
        let wasRunning = (entry.state == .running)
        if wasRunning {
            entry.state = .terminated
        }
        let proc = entry.process
        let source = entry.readSource
        lock.unlock()

        if wasRunning {
            if pid > 0 {
                _ = Darwin.kill(-pid, SIGTERM)
                _ = Darwin.kill(pid, SIGTERM)
            }
            if proc.isRunning {
                proc.terminate()
            }
        }
        source?.cancel()
        if pid > 0 {
            SupervisedTerminalProcessRegistry.shared.unregister(pid: pid)
        }
    }

    private func drainAvailableBytes(for sessionID: String) {
        lock.lock()
        guard let entry = sessions[sessionID], entry.masterFD >= 0 else {
            lock.unlock()
            return
        }
        let fd = entry.masterFD
        lock.unlock()

        var collected = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        var reachedEOF = false

        while true {
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n > 0 {
                collected.append(contentsOf: buffer.prefix(n))
                if collected.count >= 262_144 { break }
            } else if n == 0 {
                reachedEOF = true
                break
            } else {
                if errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR {
                    break
                }
                reachedEOF = true
                break
            }
        }

        lock.lock()
        if let entry = sessions[sessionID] {
            if !collected.isEmpty {
                entry.ringData.append(collected)
                entry.totalBytesWritten += collected.count
                if entry.ringData.count > Self.ringBufferCapacity {
                    let overflow = entry.ringData.count - Self.ringBufferCapacity
                    entry.ringData.removeFirst(overflow)
                    entry.baseOffset += overflow
                    entry.droppedBytes += overflow
                }
            }
            if reachedEOF {
                entry.readSource?.cancel()
                entry.readSource = nil
            }
        }
        lock.unlock()
    }

    private func handleTermination(sessionID: String, status: Int32) {
        drainAvailableBytes(for: sessionID)
        var terminatedPID: Int32 = 0
        lock.lock()
        if let entry = sessions[sessionID] {
            if entry.state == .running {
                entry.state = .exited
            }
            entry.exitCode = status
            terminatedPID = entry.pid
        }
        lock.unlock()
        if terminatedPID > 0 {
            SupervisedTerminalProcessRegistry.shared.unregister(pid: terminatedPID)
        }
    }

    private func scheduleExpiryTimer(sessionID: String, afterSeconds: Int) {
        ioQueue.asyncAfter(deadline: .now() + .seconds(afterSeconds)) { [weak self] in
            self?.pruneExpiredLocked(now: Date())
        }
    }

    private func pruneExpiredLocked(now: Date) {
        lock.lock()
        let expired = sessions.values.filter { $0.expiresAt <= now }.map(\.sessionID)
        lock.unlock()
        for id in expired {
            terminateSession(id)
            lock.lock()
            sessions.removeValue(forKey: id)
            lock.unlock()
        }
    }

    private static func decodeValidUTF8Prefix(_ data: Data) -> (text: String, consumedBytes: Int) {
        if data.isEmpty { return ("", 0) }
        if let full = String(data: data, encoding: .utf8) {
            return (full, data.count)
        }
        for trim in 1...min(3, data.count) {
            let sub = data.prefix(data.count - trim)
            if let valid = String(data: sub, encoding: .utf8) {
                return (valid, sub.count)
            }
        }
        let lossy = String(decoding: data, as: UTF8.self)
        return (lossy, data.count)
    }
}
