import Darwin
import Foundation

private final class DarwinTunnelFIFOReceivedBytes: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = Data()

    func append(_ bytes: Data) {
        lock.lock()
        storage.append(bytes)
        lock.unlock()
    }

    func snapshot() -> Data {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

func runDarwinTunnelRuntimeKeyFIFOWriterChecks() -> String {
    var checks = 0
    func check(_ condition: @autoclosure () -> Bool, _ message: String) {
        precondition(condition(), message)
        checks += 1
    }

    var template = Array("/tmp/shermanst-key-fifo.XXXXXX".utf8CString)
    guard template.withUnsafeMutableBufferPointer({ mkdtemp($0.baseAddress) }) != nil else {
        return "FAIL: unable to create private FIFO fixture directory"
    }
    let directoryBytes = template.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
    let createdDirectory = String(decoding: directoryBytes, as: UTF8.self)
    guard let resolvedDirectory = realpath(createdDirectory, nil) else {
        _ = Darwin.rmdir(createdDirectory)
        return "FAIL: unable to canonicalize FIFO fixture directory"
    }
    let directory = String(cString: resolvedDirectory)
    free(resolvedDirectory)
    let fifoPath = directory + "/runtime-key.fifo"
    let replacedPath = directory + "/replaced.fifo"
    defer {
        _ = Darwin.unlink(fifoPath)
        _ = Darwin.unlink(replacedPath)
        _ = Darwin.unlink(directory + "/target")
        _ = Darwin.rmdir(directory)
    }

    var directoryInfo = stat()
    check(Darwin.lstat(directory, &directoryInfo) == 0, "private fixture directory exists")
    check((directoryInfo.st_mode & mode_t(0o777)) == mode_t(0o700), "fixture directory is owner-only")
    check(mkfifo(fifoPath, mode_t(S_IRUSR | S_IWUSR)) == 0, "private one-shot FIFO is created")

    var fifoInfo = stat()
    check(Darwin.lstat(fifoPath, &fifoInfo) == 0, "FIFO identity is captured")
    let writer = DarwinTunnelRuntimeKeyFIFOWriter(
        directoryPath: directory,
        fifoName: "runtime-key.fifo",
        ownerUID: UInt32(geteuid()),
        directoryDevice: directoryInfo.st_dev,
        directoryInode: directoryInfo.st_ino,
        fifoDevice: fifoInfo.st_dev,
        fifoInode: fifoInfo.st_ino
    )

    let readerFinished = DispatchSemaphore(value: 0)
    let readerQueue = DispatchQueue(label: "shermanst.synthetic-key-fifo-reader")
    let received = DarwinTunnelFIFOReceivedBytes()
    readerQueue.async {
        let descriptor = Darwin.open(fifoPath, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        if descriptor >= 0 {
            var buffer = [UInt8](repeating: 0, count: 128)
            while true {
                let count = Darwin.read(descriptor, &buffer, buffer.count)
                if count == 0 { break }
                if count < 0 {
                    if errno == EINTR { continue }
                    break
                }
                received.append(Data(buffer.prefix(count)))
            }
            _ = Darwin.close(descriptor)
        }
        readerFinished.signal()
    }

    let syntheticSecret = Data("synthetic-only-runtime-key".utf8)
    var credential = syntheticSecret
    switch writer.writeOnce(credential: &credential, timeoutNanoseconds: 2_000_000_000) {
    case .success:
        check(true, "writer transfers bytes to the waiting FIFO reader")
    case .failure:
        check(false, "writer transfers bytes to the waiting FIFO reader")
    }
    check(credential.isEmpty, "credential input is cleared after successful write")
    check(readerFinished.wait(timeout: .now() + 2) == .success, "FIFO reader observes writer close and EOF")
    check(received.snapshot() == syntheticSecret, "reader receives the exact synthetic credential bytes")

    var replayCredential = Data("must-not-be-written".utf8)
    if case .failure(.alreadyAttempted) = writer.writeOnce(credential: &replayCredential) {
        check(true, "writer refuses a second transfer attempt")
    } else {
        check(false, "writer refuses a second transfer attempt")
    }
    check(replayCredential.isEmpty, "replay input is cleared even when the attempt is rejected")

    let deadlineFIFO = directory + "/deadline.fifo"
    check(mkfifo(deadlineFIFO, mode_t(S_IRUSR | S_IWUSR)) == 0, "no-reader deadline FIFO is created")
    var deadlineInfo = stat()
    check(Darwin.lstat(deadlineFIFO, &deadlineInfo) == 0, "deadline FIFO identity is captured")
    let deadlineWriter = DarwinTunnelRuntimeKeyFIFOWriter(
        directoryPath: directory,
        fifoName: "deadline.fifo",
        ownerUID: UInt32(geteuid()),
        directoryDevice: directoryInfo.st_dev,
        directoryInode: directoryInfo.st_ino,
        fifoDevice: deadlineInfo.st_dev,
        fifoInode: deadlineInfo.st_ino
    )
    var deadlineCredential = Data("synthetic-timeout".utf8)
    if case .failure(.openDeadlineExceeded) = deadlineWriter.writeOnce(
        credential: &deadlineCredential,
        timeoutNanoseconds: 30_000_000
    ) {
        check(true, "missing FIFO reader is bounded by the absolute open deadline")
    } else {
        check(false, "missing FIFO reader is bounded by the absolute open deadline")
    }
    check(deadlineCredential.isEmpty, "credential input is cleared after open timeout")
    _ = Darwin.unlink(deadlineFIFO)

    let replacedFIFO = directory + "/replaced.fifo"
    check(mkfifo(replacedFIFO, mode_t(S_IRUSR | S_IWUSR)) == 0, "replacement fixture FIFO is created")
    var replacedInfo = stat()
    check(Darwin.lstat(replacedFIFO, &replacedInfo) == 0, "original FIFO identity is captured")
    let replacedWriter = DarwinTunnelRuntimeKeyFIFOWriter(
        directoryPath: directory,
        fifoName: "replaced.fifo",
        ownerUID: UInt32(geteuid()),
        directoryDevice: directoryInfo.st_dev,
        directoryInode: directoryInfo.st_ino,
        fifoDevice: replacedInfo.st_dev,
        fifoInode: replacedInfo.st_ino
    )
    check(Darwin.unlink(replacedFIFO) == 0, "original FIFO is removed before attempted transfer")
    let targetFD = Darwin.open(directory + "/target", O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, mode_t(S_IRUSR | S_IWUSR))
    check(targetFD >= 0, "replacement target file is created")
    if targetFD >= 0 { _ = Darwin.close(targetFD) }
    check(symlink(directory + "/target", replacedFIFO) == 0, "FIFO path is replaced by a symlink")
    var replacedCredential = Data("synthetic-replacement".utf8)
    if case .failure = replacedWriter.writeOnce(credential: &replacedCredential) {
        check(true, "replaced FIFO path is rejected without following symlink")
    } else {
        check(false, "replaced FIFO path is rejected without following symlink")
    }
    check(replacedCredential.isEmpty, "credential input is cleared after identity rejection")

    return "PASS: \(checks) Darwin runtime-key FIFO writer checks (synthetic bytes only)"
}
