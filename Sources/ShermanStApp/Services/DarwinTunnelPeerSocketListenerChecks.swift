import Darwin
import Foundation

/// DEBUG-only filesystem/lifecycle checks. These do not start tunnel-client,
/// accept a connection, invoke the peer inspector, or touch TCC.
func runDarwinTunnelPeerSocketListenerChecks() -> String {
    var checks = 0
    func check(_ condition: @autoclosure () -> Bool, _ message: String) {
        precondition(condition(), message)
        checks += 1
    }

    var template = Array("/tmp/shermanst-listener-check.XXXXXX".utf8CString)
    let created = template.withUnsafeMutableBufferPointer { mkdtemp($0.baseAddress) }
    guard created != nil else { return "FAIL: unable to create private listener fixture directory" }
    let bytes = template.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
    let createdDirectory = String(decoding: bytes, as: UTF8.self)
    guard let resolvedDirectory = realpath(createdDirectory, nil) else {
        _ = Darwin.rmdir(createdDirectory)
        return "FAIL: unable to canonicalize listener fixture directory"
    }
    let directory = String(cString: resolvedDirectory)
    free(resolvedDirectory)
    defer { _ = Darwin.rmdir(directory) }

    var directoryInfo = stat()
    guard Darwin.lstat(directory, &directoryInfo) == 0 else {
        return "FAIL: unable to inspect listener fixture directory"
    }
    check((directoryInfo.st_mode & mode_t(0o777)) == mode_t(0o700), "mkdtemp fixture directory is owner-only")

    let socketPath = directory + "/peer.sock"
    let listener = DarwinTunnelPeerSocketListener(socketPath: socketPath)
    if case .success = listener.start() {
        check(true, "listener binds inside a private owner-only directory")
    } else {
        check(false, "listener binds inside a private owner-only directory")
    }

    var socketInfo = stat()
    check(Darwin.lstat(socketPath, &socketInfo) == 0, "listener creates its socket path")
    check((socketInfo.st_mode & mode_t(S_IFMT)) == mode_t(S_IFSOCK), "listener path is a Unix-domain socket")
    check((socketInfo.st_mode & mode_t(0o777)) == mode_t(0o600), "listener socket is owner-only")

    if case .failure(.socketPathAlreadyExists) = listener.start() {
        check(true, "second start is rejected without replacing the active listener")
    } else {
        check(false, "second start is rejected without replacing the active listener")
    }

    // Replace the pathname while the original bound socket remains open.
    // stop() must compare device/inode and must not unlink the replacement.
    check(Darwin.unlink(socketPath) == 0, "fixture can replace the socket directory entry")
    let replacementFD = Darwin.open(
        socketPath,
        O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC,
        mode_t(S_IRUSR | S_IWUSR)
    )
    check(replacementFD >= 0, "replacement fixture file is created")
    if replacementFD >= 0 { _ = Darwin.close(replacementFD) }
    listener.stop()

    var replacementInfo = stat()
    check(Darwin.lstat(socketPath, &replacementInfo) == 0, "stop preserves a replacement path")
    check((replacementInfo.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG), "stop never unlinks a replacement regular file")
    _ = Darwin.unlink(socketPath)

    let unsafeDirectory = directory + "/unsafe"
    check(Darwin.mkdir(unsafeDirectory, mode_t(S_IRWXU)) == 0, "unsafe directory fixture is created")
    check(Darwin.chmod(unsafeDirectory, mode_t(S_IRWXU | S_IRGRP | S_IXGRP)) == 0, "unsafe directory fixture receives group access")
    let unsafeListener = DarwinTunnelPeerSocketListener(socketPath: unsafeDirectory + "/peer.sock")
    if case .failure(.privateDirectoryUnsafe) = unsafeListener.start() {
        check(true, "group-accessible directory is rejected")
    } else {
        check(false, "group-accessible directory is rejected")
    }
    _ = Darwin.chmod(unsafeDirectory, mode_t(S_IRWXU))
    _ = Darwin.rmdir(unsafeDirectory)

    let preexistingPath = directory + "/existing.sock"
    let preexistingFD = Darwin.open(
        preexistingPath,
        O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC,
        mode_t(S_IRUSR | S_IWUSR)
    )
    check(preexistingFD >= 0, "preexisting path fixture is created")
    if preexistingFD >= 0 { _ = Darwin.close(preexistingFD) }
    let preexistingListener = DarwinTunnelPeerSocketListener(socketPath: preexistingPath)
    if case .failure(.socketPathAlreadyExists) = preexistingListener.start() {
        check(true, "preexisting non-socket path is not replaced")
    } else {
        check(false, "preexisting non-socket path is not replaced")
    }
    _ = Darwin.unlink(preexistingPath)

    let timeoutPath = directory + "/timeout.sock"
    let timeoutListener = DarwinTunnelPeerSocketListener(socketPath: timeoutPath)
    if case .success = timeoutListener.start() {
        check(true, "timeout listener starts in the private fixture directory")
    } else {
        check(false, "timeout listener starts in the private fixture directory")
    }
    let timeoutLaunch = TunnelClientLaunchRecord(
        appPID: getpid(),
        clientPID: getpid() + 1,
        clientStartTime: 1,
        uid: UInt32(geteuid()),
        executablePath: "/private/tmp/synthetic-tunnel-client",
        executableSHA256: TunnelClientReleasePin.executableSHA256,
        mcpServerExecutablePath: "/private/tmp/synthetic-mcp-helper",
        mcpServerExecutableSHA256: String(repeating: "0", count: 64),
        profilePath: directory + "/profile",
        profilePathArgument: directory + "/profile",
        profileSHA256: String(repeating: "1", count: 64),
        tunnelID: "synthetic-timeout",
        credentialReferenceID: "synthetic-reference",
        credentialSource: .fileReference,
        inheritedCredentialEnvironmentKeys: []
    )
    let timeoutStarted = DispatchTime.now().uptimeNanoseconds
    let timeoutResult = timeoutListener.acceptAndAttest(
        launch: timeoutLaunch,
        timeoutNanoseconds: 25_000_000
    )
    let timeoutElapsed = DispatchTime.now().uptimeNanoseconds - timeoutStarted
    if case .failure(.startupTimedOut) = timeoutResult {
        check(timeoutElapsed < 2_000_000_000, "peer accept is bounded by one absolute startup deadline")
    } else {
        check(false, "peer accept is bounded by one absolute startup deadline")
    }
    if case .failure(.listenerStopped) = timeoutListener.acceptAndAttest(
        launch: timeoutLaunch,
        timeoutNanoseconds: 25_000_000
    ) {
        check(true, "startup timeout closes the listener")
    } else {
        check(false, "startup timeout closes the listener")
    }

    return "PASS: \(checks) Darwin tunnel-peer socket listener filesystem/lifecycle checks"
}
