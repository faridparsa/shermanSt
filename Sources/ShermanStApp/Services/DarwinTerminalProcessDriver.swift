import Darwin
import Dispatch
import Foundation

/// Disconnected macOS adapter for the supervision contract. It is deliberately
/// not installed in app composition or LocalOperationService.
final class DarwinTerminalProcessDriver: TerminalProcessDriver, @unchecked Sendable {
    private let lock = NSLock()
    private let wake = DispatchSemaphore(value: 0)
    private let queueLimit: Int
    private let readChunkSize: Int
    private var events: [TerminalProcessDriverEvent] = []
    private var discardingOutput = false
    private var spawnedPID: Int32?
    private var childReaped = false
    private var waitFailed = false
    private var groupObservedAbsent = false
    private var spawnResolved = false
    private var cancellationQueued = false
    #if DEBUG
    private var outputQueueSaturatedForTesting = false
    private var stdoutReaderBlockedForTesting = false
    private var stderrReaderBlockedForTesting = false
    private var bothReadersBlockedForTesting = false
    #endif

    init(queueLimit: Int = 128, readChunkSize: Int = 16 * 1024) {
        self.queueLimit = min(max(8, queueLimit), 128)
        self.readChunkSize = min(max(1024, readChunkSize), 64 * 1024)
    }

    func spawn(_ plan: TerminalSpawnPlan) -> TerminalProcessDriverSpawnResult {
        lock.lock()
        defer { lock.unlock() }
        guard !spawnResolved else { return .failed(errno: EALREADY) }
        spawnResolved = true

        do {
            try plan.revalidateBeforeSpawn()
        } catch {
            return .failed(errno: ESTALE)
        }

        var stdoutPipe: [Int32] = [ -1, -1 ]
        var stderrPipe: [Int32] = [ -1, -1 ]
        guard Self.createCloseOnExecPipe(&stdoutPipe) else { return .failed(errno: errno) }
        guard Self.createCloseOnExecPipe(&stderrPipe) else {
            let code = errno
            closePair(stdoutPipe)
            return .failed(errno: code)
        }

        // File actions below assume every temporary descriptor is distinct
        // from stdin/stdout/stderr. A GUI process is usually launched with all
        // three open, but callers and test harnesses can close one or more;
        // pipe2()/open() may then reuse 0, 1, or 2 and addclose could close a
        // newly duplicated child standard stream. Normalize before building
        // the spawn actions.
        for index in stdoutPipe.indices {
            guard Self.moveAboveStandardStreams(&stdoutPipe[index]) else {
                let code = errno
                closePair(stdoutPipe)
                closePair(stderrPipe)
                return .failed(errno: code)
            }
        }
        for index in stderrPipe.indices {
            guard Self.moveAboveStandardStreams(&stderrPipe[index]) else {
                let code = errno
                closePair(stdoutPipe)
                closePair(stderrPipe)
                return .failed(errno: code)
            }
        }

        var nullInput = open("/dev/null", O_RDONLY | O_CLOEXEC)
        guard nullInput >= 0 else {
            let code = errno
            closePair(stdoutPipe)
            closePair(stderrPipe)
            return .failed(errno: code)
        }
        guard Self.moveAboveStandardStreams(&nullInput) else {
            let code = errno
            close(nullInput)
            closePair(stdoutPipe)
            closePair(stderrPipe)
            return .failed(errno: code)
        }
        defer { close(nullInput) }

        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        var actionsReady = false
        var attributesReady = false
        func fail(_ code: Int32) -> TerminalProcessDriverSpawnResult {
            if actionsReady { posix_spawn_file_actions_destroy(&actions) }
            if attributesReady { posix_spawnattr_destroy(&attributes) }
            closePair(stdoutPipe)
            closePair(stderrPipe)
            return .failed(errno: code)
        }

        var code = posix_spawn_file_actions_init(&actions)
        guard code == 0 else { return fail(code) }
        actionsReady = true
        code = posix_spawnattr_init(&attributes)
        guard code == 0 else { return fail(code) }
        attributesReady = true

        if #available(macOS 26.0, *) {
            code = posix_spawn_file_actions_addfchdir(
                &actions, plan.workingDirectoryDescriptor
            )
        } else {
            code = posix_spawn_file_actions_addfchdir_np(
                &actions, plan.workingDirectoryDescriptor
            )
        }
        guard code == 0 else { return fail(code) }
        code = posix_spawn_file_actions_adddup2(&actions, nullInput, STDIN_FILENO)
        guard code == 0 else { return fail(code) }
        code = posix_spawn_file_actions_adddup2(&actions, stdoutPipe[1], STDOUT_FILENO)
        guard code == 0 else { return fail(code) }
        code = posix_spawn_file_actions_adddup2(&actions, stderrPipe[1], STDERR_FILENO)
        guard code == 0 else { return fail(code) }

        for descriptor in [stdoutPipe[0], stdoutPipe[1], stderrPipe[0], stderrPipe[1], nullInput] {
            code = posix_spawn_file_actions_addclose(&actions, descriptor)
            guard code == 0 else { return fail(code) }
        }

        code = posix_spawnattr_setpgroup(&attributes, 0)
        guard code == 0 else { return fail(code) }
        code = posix_spawnattr_setflags(
            &attributes,
            Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)
        )
        guard code == 0 else { return fail(code) }

        guard let argv = Self.makeCStringVector(plan.arguments) else {
            return fail(ENOMEM)
        }
        guard let envp = Self.makeCStringVector(plan.environment) else {
            Self.freeCStringVector(argv)
            return fail(ENOMEM)
        }
        defer {
            Self.freeCStringVector(argv)
            Self.freeCStringVector(envp)
        }

        // Revalidate after all file-action/argv/envp setup, immediately before
        // the kernel spawn call, so the retained directory/TMPDIR bindings
        // cannot silently drift during preparation.
        do {
            try plan.revalidateBeforeSpawn()
        } catch {
            return fail(ESTALE)
        }

        var pid: pid_t = 0
        let spawnCode = argv.withUnsafeBufferPointer { argvBuffer in
            envp.withUnsafeBufferPointer { envBuffer in
                plan.executable.withCString { executable in
                    posix_spawn(&pid, executable, &actions, &attributes,
                                argvBuffer.baseAddress!, envBuffer.baseAddress!)
                }
            }
        }
        if spawnCode == 0 {
            // Close the success/cleanup race at the kernel boundary: once
            // posix_spawn returns a PID, no later failure path may reclaim TMPDIR.
            plan.markChildCreated()
        }
        posix_spawn_file_actions_destroy(&actions)
        actionsReady = false
        posix_spawnattr_destroy(&attributes)
        attributesReady = false
        guard spawnCode == 0 else {
            closePair(stdoutPipe)
            closePair(stderrPipe)
            return .failed(errno: spawnCode)
        }

        // Parent retains only the read ends. The child has its own process group.
        close(stdoutPipe[1])
        close(stderrPipe[1])
        let parentStdout = stdoutPipe[0]
        let parentStderr = stderrPipe[0]
        let childPID = pid
        spawnedPID = childPID

        // Reader/wait tasks retain the driver until their descriptors and
        // child observation are terminal. This keeps uncertain-result drain
        // alive even after the coordinator's stack frame returns.
        DispatchQueue.global(qos: .utility).async { [self] in
            drain(descriptor: parentStdout, stdout: true)
        }
        DispatchQueue.global(qos: .utility).async { [self] in
            drain(descriptor: parentStderr, stdout: false)
        }
        DispatchQueue.global(qos: .utility).async { [self] in
            observeChild(pid: childPID)
        }
        return .spawned(pid: pid)
    }

    func nextEvent(untilMonotonicNanoseconds deadline: UInt64) -> TerminalProcessDriverEvent? {
        while true {
            lock.lock()
            if !events.isEmpty {
                let event = events.removeFirst()
                lock.unlock()
                wake.signal()
                return event
            }
            lock.unlock()

            let now = Self.continuousNanoseconds()
            guard now < deadline else { return nil }
            let remaining = deadline - now
            let bounded = min(remaining, UInt64(Int.max))
            _ = wake.wait(timeout: .now() + .nanoseconds(Int(bounded)))
        }
    }

    func requestCancellation() {
        lock.lock()
        guard !cancellationQueued else {
            lock.unlock()
            return
        }
        cancellationQueued = true
        events.append(.cancellationRequested)
        lock.unlock()
        wake.signal()
    }

#if DEBUG
    func didSaturateOutputQueueForTesting() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return outputQueueSaturatedForTesting
    }

    func didReapChildForTesting() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return childReaped
    }

    func didBothReadersBlockForTesting() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return bothReadersBlockedForTesting
    }

    func queuedOutputByteCountForTesting() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return events.reduce(into: 0) { total, event in
            switch event {
            case let .stdoutBytes(data), let .stderrBytes(data): total += data.count
            default: break
            }
        }
    }
#endif

    func discardOutputAndContinueDraining() {
        lock.lock()
        discardingOutput = true
        events.removeAll {
            switch $0 {
            case .stdoutBytes, .stderrBytes: true
            default: false
            }
        }
        lock.unlock()
        // Wake blocked readers so they switch to discard-and-drain mode.
        for _ in 0..<4 { wake.signal() }
    }

    func probeProcessGroup(pid: Int32) -> TerminalProcessGroupProbe {
        guard pid > 0 else { return .failed(errno: EINVAL) }
        lock.lock()
        defer { lock.unlock() }
        guard spawnedPID == pid else { return .failed(errno: EINVAL) }
        guard !groupObservedAbsent else { return .absent }
        if kill(-pid, 0) == 0 { return .present }
        let code = errno
        if code == ESRCH {
            groupObservedAbsent = true
            return .absent
        }
        if code == EPERM { return .present }
        return .failed(errno: code)
    }

    func signalProcessGroup(pid: Int32, signal: Int32) -> TerminalProcessSignalResult {
        lock.lock()
        defer { lock.unlock() }
        guard spawnedPID == pid, !childReaped, !waitFailed, !groupObservedAbsent else {
            return .noSuchProcess
        }
        if kill(-pid, signal) == 0 { return .sent }
        let code = errno
        if code == ESRCH { return .noSuchProcess }
        return .failed(errno: code)
    }

    private func drain(descriptor: Int32, stdout: Bool) {
        var buffer = [UInt8](repeating: 0, count: readChunkSize)
        while true {
            let count = read(descriptor, &buffer, buffer.count)
            if count > 0 {
                let data = Data(buffer.prefix(count))
                enqueue(stdout ? .stdoutBytes(data) : .stderrBytes(data), isOutput: true)
                continue
            }
            if count == 0 {
                close(descriptor)
                enqueue(.observation(stdout ? .stdoutEOF : .stderrEOF), isOutput: false)
                return
            }
            let code = errno
            if code == EINTR { continue }
            close(descriptor)
            enqueue(.observation(
                stdout ? .stdoutReadFailed(errno: code) : .stderrReadFailed(errno: code)
            ), isOutput: false)
            return
        }
    }

    private func observeChild(pid: Int32) {
        while true {
            lock.lock()
            var status: Int32 = 0
            let result = waitpid(pid, &status, WNOHANG)
            if result == pid {
                childReaped = true
                let event: TerminalProcessDriverEvent
                let terminationBits = status & 0x7f
                if terminationBits == 0 {
                    event = .observation(.childExited(code: (status >> 8) & 0xff))
                } else if terminationBits != 0x7f {
                    event = .observation(.childSignaled(signal: terminationBits))
                } else {
                    waitFailed = true
                    event = .observation(.childWaitFailed(errno: ECHILD))
                }
                // Publish the reaping observation in the same critical
                // section as childReaped. Otherwise a concurrent cancellation
                // can enqueue ahead of this event after the child is already
                // reaped, making the coordinator act on stale running state.
                events.append(event)
                lock.unlock()
                wake.signal()
                return
            }
            if result < 0 {
                let code = errno
                if code == EINTR {
                    lock.unlock()
                    continue
                }
                waitFailed = true
                // Keep wait-failure publication ordered with the state that
                // makes signalProcessGroup reject further signals.
                events.append(.observation(.childWaitFailed(errno: code)))
                lock.unlock()
                wake.signal()
                return
            }
            lock.unlock()
            usleep(2_000)
        }
    }

    private func enqueue(_ event: TerminalProcessDriverEvent, isOutput: Bool) {
        lock.lock()
        #if DEBUG
        let isStdoutOutput: Bool
        if case .stdoutBytes = event { isStdoutOutput = true } else { isStdoutOutput = false }
        #endif
        while isOutput && !discardingOutput && events.count >= queueLimit {
            #if DEBUG
            outputQueueSaturatedForTesting = true
            if isStdoutOutput {
                stdoutReaderBlockedForTesting = true
            } else {
                stderrReaderBlockedForTesting = true
            }
            if stdoutReaderBlockedForTesting && stderrReaderBlockedForTesting {
                bothReadersBlockedForTesting = true
            }
            #endif
            lock.unlock()
            _ = wake.wait(timeout: .now() + .milliseconds(10))
            lock.lock()
            #if DEBUG
            if isStdoutOutput {
                stdoutReaderBlockedForTesting = false
            } else {
                stderrReaderBlockedForTesting = false
            }
            #endif
        }
        if !isOutput || !discardingOutput {
            events.append(event)
        }
        lock.unlock()
        wake.signal()
    }

    private func closePair(_ descriptors: [Int32]) {
        for descriptor in descriptors where descriptor >= 0 { close(descriptor) }
    }

    /// Creates both pipe endpoints with close-on-exec set atomically on macOS 27+,
    /// falling back to pipe() + FD_CLOEXEC on macOS 14–26.
    static func createCloseOnExecPipe(_ descriptors: inout [Int32]) -> Bool {
        if #available(macOS 27.0, *) {
            return pipe2(&descriptors, O_CLOEXEC) == 0
        }
        guard pipe(&descriptors) == 0 else { return false }
        for fd in descriptors {
            if fcntl(fd, F_SETFD, FD_CLOEXEC) != 0 {
                let saved = errno
                for descriptor in descriptors where descriptor >= 0 { close(descriptor) }
                descriptors = [-1, -1]
                errno = saved
                return false
            }
        }
        return true
    }

    private static func moveAboveStandardStreams(_ descriptor: inout Int32) -> Bool {
        guard descriptor >= 0 else { return false }
        guard descriptor <= STDERR_FILENO else { return true }
        let duplicate = fcntl(descriptor, F_DUPFD_CLOEXEC, STDERR_FILENO + 1)
        guard duplicate >= 0 else { return false }
        _ = close(descriptor)
        descriptor = duplicate
        return true
    }

    private static func makeCStringVector(_ values: [String]) -> [UnsafeMutablePointer<CChar>?]? {
        var result = [UnsafeMutablePointer<CChar>?]()
        result.reserveCapacity(values.count + 1)
        for value in values {
            guard let pointer = strdup(value) else {
                freeCStringVector(result)
                return nil
            }
            result.append(pointer)
        }
        result.append(nil)
        return result
    }

    private static func freeCStringVector(_ values: [UnsafeMutablePointer<CChar>?]) {
        for pointer in values {
            if let pointer { free(pointer) }
        }
    }

    private static func continuousNanoseconds() -> UInt64 {
        var timebase = mach_timebase_info_data_t()
        guard mach_timebase_info(&timebase) == KERN_SUCCESS,
              timebase.numer > 0, timebase.denom > 0 else { return UInt64.max }
        return TerminalMonotonicTime.nanoseconds(
            ticks: mach_continuous_time(),
            numerator: UInt64(timebase.numer),
            denominator: UInt64(timebase.denom)
        )
    }
}
