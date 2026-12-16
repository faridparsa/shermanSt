import CryptoKit
import Darwin
import Foundation

func runDarwinTunnelClientSpawnPlanChecks() -> String {
    var checks = 0
    func check(_ condition: @autoclosure () -> Bool, _ message: String) {
        precondition(condition(), message)
        checks += 1
    }

    var template = Array("/tmp/shermanst-client-plan.XXXXXX".utf8CString)
    guard template.withUnsafeMutableBufferPointer({ mkdtemp($0.baseAddress) }) != nil else {
        return "FAIL: unable to create private spawn-plan fixture directory"
    }
    let bytes = template.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
    let createdDirectory = String(decoding: bytes, as: UTF8.self)
    guard let resolvedDirectory = realpath(createdDirectory, nil) else {
        _ = Darwin.rmdir(createdDirectory)
        return "FAIL: unable to canonicalize spawn-plan fixture directory"
    }
    let directory = String(cString: resolvedDirectory)
    free(resolvedDirectory)
    defer {
        _ = Darwin.unlink(directory + "/profile.yaml")
        _ = Darwin.unlink(directory + "/replacement.yaml")
        _ = Darwin.unlink(directory + "/profile-link.yaml")
        _ = Darwin.unlink(directory + "/directory-link")
        _ = Darwin.rmdir(directory)
    }

    let profilePath = directory + "/profile.yaml"
    let original = Data("synthetic profile; no credential value\n".utf8)
    func writeProfile(_ data: Data, to path: String, exclusive: Bool = true) -> Bool {
        let flags = O_WRONLY | O_CREAT | O_CLOEXEC | O_NOFOLLOW | (exclusive ? O_EXCL : O_TRUNC)
        let descriptor = Darwin.open(path, flags, mode_t(S_IRUSR | S_IWUSR))
        guard descriptor >= 0 else { return false }
        defer { _ = Darwin.close(descriptor) }
        return data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return false }
            var offset = 0
            while offset < raw.count {
                let count = Darwin.write(descriptor, base.advanced(by: offset), raw.count - offset)
                if count < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                guard count > 0 else { return false }
                offset += count
            }
            return fsync(descriptor) == 0
        }
    }

    check(writeProfile(original, to: profilePath), "private synthetic profile is created")
    let digest = SHA256.hash(data: original).map { String(format: "%02x", $0) }.joined()
    let plan: DarwinTunnelClientSpawnPlan
    switch DarwinTunnelClientSpawnPlan.build(
        executablePath: "/opt/homebrew/bin/tunnel-client",
        profilePath: profilePath,
        profileSHA256: digest
    ) {
    case let .success(value):
        plan = value
        check(true, "pinned tunnel-client and private profile produce a launch plan")
    case .failure:
        check(false, "pinned tunnel-client and private profile produce a launch plan")
        return "FAIL: valid launch plan rejected"
    }

    check(plan.arguments == [
        "/opt/homebrew/bin/tunnel-client", "run", "--profile-file", profilePath
    ], "CLI arguments use the verified run --profile-file form without shell parsing")
    let environmentKeys = Set(plan.environment.compactMap { $0.split(separator: "=", maxSplits: 1).first.map(String.init) })
    check(environmentKeys == ["HOME", "LANG", "PATH"], "environment is a closed explicit allowlist")
    check(environmentKeys.isDisjoint(with: DarwinTunnelClientSpawnPlan.credentialEnvironmentKeys),
          "credential environment variables are absent")
    if case .success = plan.revalidateBeforeSpawn() {
        check(true, "unchanged pinned executable and profile revalidate")
    } else {
        check(false, "unchanged pinned executable and profile revalidate")
    }

    check(chmod(directory, mode_t(S_IRWXU | S_IRGRP | S_IXGRP)) == 0,
          "profile directory permission mutation fixture is applied")
    if case .failure(.profileDirectoryUnsafe) = plan.revalidateBeforeSpawn() {
        check(true, "profile directory with group access is rejected before spawn")
    } else {
        check(false, "profile directory with group access is rejected before spawn")
    }
    check(chmod(directory, mode_t(S_IRWXU)) == 0,
          "profile directory permissions are restored")
    if case .success = plan.revalidateBeforeSpawn() {
        check(true, "restored private profile directory revalidates")
    } else {
        check(false, "restored private profile directory revalidates")
    }

    check(writeProfile(Data("changed profile\n".utf8), to: profilePath, exclusive: false),
          "in-place profile mutation fixture is written")
    if case .failure(.profileDigestMismatch) = plan.revalidateBeforeSpawn() {
        check(true, "in-place profile mutation is rejected before spawn")
    } else {
        check(false, "in-place profile mutation is rejected before spawn")
    }

    check(writeProfile(original, to: profilePath, exclusive: false),
          "original synthetic profile bytes are restored")
    if case .success = plan.revalidateBeforeSpawn() {
        check(true, "restored exact profile digest revalidates")
    } else {
        check(false, "restored exact profile digest revalidates")
    }

    let retainedFD = Darwin.open(profilePath, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
    check(retainedFD >= 0, "old profile inode can be retained across pathname replacement")
    check(Darwin.unlink(profilePath) == 0, "profile pathname is removed for replacement fixture")
    check(writeProfile(original, to: profilePath), "replacement profile is created at the same path")
    if case .failure(.profileIdentityChanged) = plan.revalidateBeforeSpawn() {
        check(true, "same-content replacement inode is rejected")
    } else {
        check(false, "same-content replacement inode is rejected")
    }
    if retainedFD >= 0 { _ = Darwin.close(retainedFD) }

    let linkPath = directory + "/profile-link.yaml"
    check(symlink(profilePath, linkPath) == 0, "profile symlink fixture is created")
    if case .failure = DarwinTunnelClientSpawnPlan.build(
        executablePath: "/opt/homebrew/bin/tunnel-client",
        profilePath: linkPath,
        profileSHA256: digest
    ) {
        check(true, "profile symlink is rejected")
    } else {
        check(false, "profile symlink is rejected")
    }

    let directoryLinkPath = directory + "/directory-link"
    check(symlink(directory, directoryLinkPath) == 0, "profile-directory symlink fixture is created")
    if case .failure = DarwinTunnelClientSpawnPlan.build(
        executablePath: "/opt/homebrew/bin/tunnel-client",
        profilePath: directoryLinkPath + "/profile.yaml",
        profileSHA256: digest
    ) {
        check(true, "profile directory symlink is rejected before spawn")
    } else {
        check(false, "profile directory symlink is rejected before spawn")
    }

    if case .failure(.unpinnedExecutable) = DarwinTunnelClientSpawnPlan.build(
        executablePath: "/bin/echo",
        profilePath: profilePath,
        profileSHA256: digest
    ) {
        check(true, "un-pinned executable is rejected")
    } else {
        check(false, "un-pinned executable is rejected")
    }

    return "PASS: \(checks) Darwin tunnel-client spawn-plan checks (no process launched)"
}
