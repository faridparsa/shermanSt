import Darwin
import Foundation

enum DarwinTunnelRuntimeKeyFIFOFailure: Error, Equatable {
    case sessionNotReady
    case alreadyAttempted
    case invalidTimeout
    case invalidCredential
    case directoryUnavailable(Int32)
    case directoryIdentityChanged
    case fifoUnavailable(Int32)
    case fifoIdentityChanged
    case openDeadlineExceeded
    case cancelled
    case writeDeadlineExceeded
    case writeFailed(Int32)
    case signalMaskFailed(Int32)
    case sigpipeAlreadyPending
}

/// One-shot, bounded writer for the session's private FIFO. The caller supplies
/// credential bytes obtained locally; this type never retrieves or persists
/// them. The input Data is zeroed and emptied on every return path.
final class DarwinTunnelRuntimeKeyFIFOWriter {
    private let directoryPath: String
    private let fifoName: String
    private let ownerUID: UInt32
    private let directoryDevice: dev_t
    private let directoryInode: ino_t
    private let fifoDevice: dev_t
    private let fifoInode: ino_t
    private let lock = NSLock()
    private var attempted = false

    init(
        directoryPath: String,
        fifoName: String,
        ownerUID: UInt32,
        directoryDevice: dev_t,
        directoryInode: ino_t,
        fifoDevice: dev_t,
        fifoInode: ino_t
    ) {
        self.directoryPath = directoryPath
        self.fifoName = fifoName
        self.ownerUID = ownerUID
        self.directoryDevice = directoryDevice
        self.directoryInode = directoryInode
        self.fifoDevice = fifoDevice
        self.fifoInode = fifoInode
    }

    func writeOnce(
        credential: inout Data,
        timeoutNanoseconds: UInt64 = 5_000_000_000,
        isCancelled: () -> Bool = { false }
    ) -> Result<Void, DarwinTunnelRuntimeKeyFIFOFailure> {
        defer {
            if !credential.isEmpty {
                credential.resetBytes(in: 0..<credential.count)
                credential.removeAll(keepingCapacity: false)
            }
        }

        lock.lock()
        let mayAttempt = !attempted
        attempted = true
        lock.unlock()
        guard mayAttempt else { return .failure(.alreadyAttempted) }
        guard directoryPath.hasPrefix("/"),
              !fifoName.isEmpty,
              fifoName != ".",
              fifoName != "..",
              !fifoName.contains("/"),
              !fifoName.contains("\0") else {
            return .failure(.directoryIdentityChanged)
        }
        guard let resolvedDirectory = realpath(directoryPath, nil) else {
            return .failure(.directoryIdentityChanged)
        }
        let canonicalDirectory = String(cString: resolvedDirectory)
        free(resolvedDirectory)
        guard canonicalDirectory == directoryPath else {
            return .failure(.directoryIdentityChanged)
        }
        guard timeoutNanoseconds > 0,
              timeoutNanoseconds <= 30_000_000_000 else {
            return .failure(.invalidTimeout)
        }
        guard !credential.isEmpty, credential.count <= 8 * 1024 else {
            return .failure(.invalidCredential)
        }

        let start = DispatchTime.now().uptimeNanoseconds
        let (deadline, overflow) = start.addingReportingOverflow(timeoutNanoseconds)
        guard !overflow else { return .failure(.invalidTimeout) }

        let directoryFD = Darwin.open(
            directoryPath,
            O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
        )
        guard directoryFD >= 0 else { return .failure(.directoryUnavailable(errno)) }
        defer { _ = Darwin.close(directoryFD) }

        var directoryInfo = stat()
        guard fstat(directoryFD, &directoryInfo) == 0,
              (directoryInfo.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR),
              UInt32(directoryInfo.st_uid) == ownerUID,
              (directoryInfo.st_mode & mode_t(0o777)) == mode_t(0o700),
              directoryInfo.st_dev == directoryDevice,
              directoryInfo.st_ino == directoryInode else {
            return .failure(.directoryIdentityChanged)
        }

        let fifoFD: Int32
        while true {
            guard !isCancelled() else { return .failure(.cancelled) }
            let candidate = openat(
                directoryFD,
                fifoName,
                O_WRONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW
            )
            if candidate >= 0 {
                fifoFD = candidate
                break
            }
            let error = errno
            if error == EINTR { continue }
            guard error == ENXIO else { return .failure(.fifoUnavailable(error)) }
            guard DispatchTime.now().uptimeNanoseconds < deadline else {
                return .failure(.openDeadlineExceeded)
            }
            usleep(5_000)
        }
        defer { _ = Darwin.close(fifoFD) }

        var fifoInfo = stat()
        guard fstat(fifoFD, &fifoInfo) == 0,
              (fifoInfo.st_mode & mode_t(S_IFMT)) == mode_t(S_IFIFO),
              UInt32(fifoInfo.st_uid) == ownerUID,
              (fifoInfo.st_mode & mode_t(0o777)) == mode_t(0o600),
              fifoInfo.st_dev == fifoDevice,
              fifoInfo.st_ino == fifoInode else {
            return .failure(.fifoIdentityChanged)
        }

        var blockedSignals = sigset_t()
        sigemptyset(&blockedSignals)
        sigaddset(&blockedSignals, SIGPIPE)
        var previousSignals = sigset_t()
        let maskResult = pthread_sigmask(SIG_BLOCK, &blockedSignals, &previousSignals)
        guard maskResult == 0 else { return .failure(.signalMaskFailed(maskResult)) }
        defer { _ = pthread_sigmask(SIG_SETMASK, &previousSignals, nil) }

        var pendingBefore = sigset_t()
        let pendingResult = sigpending(&pendingBefore)
        guard pendingResult == 0 else { return .failure(.signalMaskFailed(errno)) }
        let pipeWasAlreadyPending = sigismember(&pendingBefore, SIGPIPE) == 1
        guard !pipeWasAlreadyPending else { return .failure(.sigpipeAlreadyPending) }

        var offset = 0
        while offset < credential.count {
            guard !isCancelled() else { return .failure(.cancelled) }
            let written = credential.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.write(
                    fifoFD,
                    base.advanced(by: offset),
                    raw.count - offset
                )
            }
            if written > 0 {
                offset += written
                continue
            }
            if written < 0 && errno == EINTR { continue }
            if written < 0 && errno == EAGAIN {
                let remaining = deadline > DispatchTime.now().uptimeNanoseconds
                    ? deadline - DispatchTime.now().uptimeNanoseconds
                    : 0
                guard remaining > 0 else { return .failure(.writeDeadlineExceeded) }
                var pollDescriptor = pollfd(fd: fifoFD, events: Int16(POLLOUT), revents: 0)
                let waitMilliseconds = Int32(min(50, max(1, remaining / 1_000_000)))
                let pollResult = Darwin.poll(&pollDescriptor, 1, waitMilliseconds)
                if pollResult < 0 && errno != EINTR {
                    return .failure(.writeFailed(errno))
                }
                continue
            }
            let error = written < 0 ? errno : EIO
            if error == EPIPE {
                var receivedSignal: Int32 = 0
                let waitResult = sigwait(&blockedSignals, &receivedSignal)
                guard waitResult == 0, receivedSignal == SIGPIPE else {
                    return .failure(.signalMaskFailed(waitResult == 0 ? EIO : waitResult))
                }
            }
            return .failure(.writeFailed(error))
        }

        return .success(())
    }
}
