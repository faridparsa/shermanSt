import Darwin
import Foundation

/// DEBUG-only local staging checks. They use a synthetic tunnel ID and never
/// read a Keychain item, write credential bytes, launch tunnel-client, or open
/// the FIFO for credential transfer.
func runDarwinTunnelPeerSessionDirectoryChecks() -> String {
    var checks = 0
    func check(_ condition: @autoclosure () -> Bool, _ message: String) {
        precondition(condition(), message)
        checks += 1
    }

    let staged: DarwinTunnelPeerSessionDirectory
    switch DarwinTunnelPeerSessionDirectory.createFromMainBundle() {
    case let .failure(error):
        return "FAIL: unable to stage app-bundled MCP helper: \(error)"
    case let .success(value):
        staged = value
    }

    var directoryInfo = stat()
    check(Darwin.lstat(staged.paths.directory, &directoryInfo) == 0, "session directory exists")
    if let canonicalPointer = realpath(staged.paths.directory, nil) {
        let canonicalPath = String(cString: canonicalPointer)
        free(canonicalPointer)
        check(canonicalPath == staged.paths.directory, "session directory uses its canonical real path for peer executable attestation")
    } else {
        check(false, "session directory uses its canonical real path for peer executable attestation")
    }
    check((directoryInfo.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR), "session path is a directory")
    check((directoryInfo.st_mode & mode_t(0o777)) == mode_t(0o700), "session directory is owner-only")

    var fifoInfo = stat()
    check(Darwin.lstat(staged.paths.runtimeKeyFIFO, &fifoInfo) == 0, "one-shot runtime-key FIFO exists")
    check((fifoInfo.st_mode & mode_t(S_IFMT)) == mode_t(S_IFIFO), "runtime-key handoff is a FIFO, not a regular file")
    check((fifoInfo.st_mode & mode_t(0o777)) == mode_t(0o600), "runtime-key FIFO is owner-only")

    var helperInfo = stat()
    check(Darwin.lstat(staged.paths.mcpServerExecutable, &helperInfo) == 0, "private MCP helper copy exists")
    check((helperInfo.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG), "MCP helper is a regular file")
    check((helperInfo.st_mode & mode_t(0o777)) == mode_t(0o700), "MCP helper copy is owner-only executable")
    check(staged.mcpServerExecutableSHA256.count == 64, "MCP helper copy has a SHA-256 digest")

    var prematureCredential = Data("synthetic-before-profile".utf8)
    if case .failure(.sessionNotReady) = staged.writeRuntimeKeyOnce(credential: &prematureCredential) {
        check(true, "session-bound writer refuses credential handoff before profile staging")
    } else {
        check(false, "session-bound writer refuses credential handoff before profile staging")
    }
    check(prematureCredential.isEmpty, "premature credential buffer is cleared")

    let tunnelID = "tunnel_0123456789abcdef0123456789abcdef"
    let profileDigest: String
    switch staged.writeProfile(tunnelID: tunnelID) {
    case let .failure(error):
        _ = staged.cleanupAfterVerifiedExit()
        return "FAIL: unable to write synthetic tunnel profile: \(error); fifo=\(staged.paths.runtimeKeyFIFO); helper=\(staged.paths.mcpServerExecutable)"
    case let .success(value):
        profileDigest = value
    }
    check(profileDigest.count == 64, "private profile has a SHA-256 digest")

    var profileInfo = stat()
    check(Darwin.lstat(staged.paths.profile, &profileInfo) == 0, "profile file exists")
    check((profileInfo.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG), "profile is a regular file")
    check((profileInfo.st_mode & mode_t(0o777)) == mode_t(0o600), "profile is owner-only")

    let profileFD = Darwin.open(staged.paths.profile, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
    guard profileFD >= 0 else {
        _ = staged.cleanupAfterVerifiedExit()
        return "FAIL: unable to inspect synthetic profile"
    }
    var profileData = Data()
    var buffer = [UInt8](repeating: 0, count: 4_096)
    while true {
        let count = Darwin.read(profileFD, &buffer, buffer.count)
        if count == 0 { break }
        if count < 0 {
            if errno == EINTR { continue }
            _ = Darwin.close(profileFD)
            _ = staged.cleanupAfterVerifiedExit()
            return "FAIL: unable to read synthetic profile"
        }
        profileData.append(contentsOf: buffer.prefix(count))
        if profileData.count > 64 * 1024 {
            _ = Darwin.close(profileFD)
            _ = staged.cleanupAfterVerifiedExit()
            return "FAIL: synthetic profile exceeded its bound"
        }
    }
    _ = Darwin.close(profileFD)
    let profile = String(decoding: profileData, as: UTF8.self)
    check(profile.contains(tunnelID), "profile contains only the supplied synthetic tunnel ID")
    check(profile.contains("file:\(staged.paths.runtimeKeyFIFO)"), "profile references the FIFO without reading it")
    check(profile.contains(staged.paths.peerSocket), "profile binds the private peer socket")
    check(!profile.contains("synthetic-test-key") && !profile.contains("OPENAI_API_KEY"), "profile contains no credential value or credential environment key")

    var noReaderCredential = Data("synthetic-only-no-reader".utf8)
    if case .failure(.openDeadlineExceeded) = staged.writeRuntimeKeyOnce(
        credential: &noReaderCredential,
        timeoutNanoseconds: 20_000_000
    ) {
        check(true, "session-bound writer times out when tunnel-client has not opened the FIFO")
    } else {
        check(false, "session-bound writer times out when tunnel-client has not opened the FIFO")
    }
    check(noReaderCredential.isEmpty, "session-bound writer clears credential bytes after timeout")
    var replayCredential = Data("synthetic-replay-must-not-transfer".utf8)
    if case .failure(.alreadyAttempted) = staged.writeRuntimeKeyOnce(credential: &replayCredential) {
        check(true, "session-bound writer rejects a second transfer attempt")
    } else {
        check(false, "session-bound writer rejects a second transfer attempt")
    }
    check(replayCredential.isEmpty, "session-bound writer clears replay bytes")

    switch staged.cleanupAfterVerifiedExit() {
    case .failure:
        check(false, "verified-exit cleanup removes only owned session entries")
    case .success:
        check(true, "verified-exit cleanup removes only owned session entries")
    }
    var removedInfo = stat()
    check(Darwin.lstat(staged.paths.directory, &removedInfo) != 0 && errno == ENOENT, "verified-exit cleanup removes the empty session directory")

    return "PASS: \(checks) Darwin tunnel-peer session-directory staging checks"
}
