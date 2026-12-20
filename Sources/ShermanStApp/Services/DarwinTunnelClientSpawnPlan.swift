import CryptoKit
import Darwin
import Foundation

enum DarwinTunnelClientSpawnPlanFailure: Error, Equatable {
    case invalidExecutablePath
    case unpinnedExecutable
    case invalidProfilePath
    case profileUnavailable(Int32)
    case profileDirectoryUnsafe
    case profileUnsafe
    case profileDigestMismatch
    case profileIdentityChanged
}

/// Immutable, non-executing argv/envp plan for the pinned tunnel-client CLI.
/// It intentionally contains no credential value or credential environment
/// entry. A future driver must still obtain the signed-app/Platform gates and
/// a one-shot credential handoff before it may call posix_spawn.
struct DarwinTunnelClientSpawnPlan {
    let executablePath: String
    let profilePath: String
    let profileDirectoryPath: String
    let profileFileName: String
    let profileSHA256: String
    let ownerUID: UInt32
    let arguments: [String]
    let environment: [String]

    private let profileDirectoryDevice: dev_t
    private let profileDirectoryInode: ino_t
    private let profileDevice: dev_t
    private let profileInode: ino_t
    private let profileSize: off_t

    static let credentialEnvironmentKeys: Set<String> = [
        "CONTROL_PLANE_API_KEY",
        "OPENAI_API_KEY"
    ]

    static func build(
        executablePath: String,
        profilePath: String,
        profileSHA256: String,
        ownerUID: UInt32 = UInt32(geteuid())
    ) -> Result<DarwinTunnelClientSpawnPlan, DarwinTunnelClientSpawnPlanFailure> {
        guard isCanonicalExistingPath(executablePath) else {
            return .failure(.invalidExecutablePath)
        }
        guard TunnelClientReleasePin.verifyExecutable(at: executablePath, ownerUID: ownerUID) else {
            return .failure(.unpinnedExecutable)
        }
        guard isCanonicalExistingPath(profilePath),
              profileSHA256.count == 64,
              profileSHA256.allSatisfy({ $0.isHexDigit }) else {
            return .failure(.invalidProfilePath)
        }

        let profileURL = URL(fileURLWithPath: profilePath)
        let directoryPath = profileURL.deletingLastPathComponent().path
        let fileName = profileURL.lastPathComponent
        guard !fileName.isEmpty, fileName != ".", fileName != "..", !fileName.contains("/") else {
            return .failure(.invalidProfilePath)
        }
        let directoryFD = Darwin.open(directoryPath, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard directoryFD >= 0 else { return .failure(.profileDirectoryUnsafe) }
        defer { _ = Darwin.close(directoryFD) }
        var directoryInfo = stat()
        guard fstat(directoryFD, &directoryInfo) == 0,
              (directoryInfo.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR),
              UInt32(directoryInfo.st_uid) == ownerUID,
              (directoryInfo.st_mode & mode_t(0o777)) == mode_t(0o700) else {
            return .failure(.profileDirectoryUnsafe)
        }
        let descriptor = openat(directoryFD, fileName, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else { return .failure(.profileUnavailable(errno)) }
        defer { _ = Darwin.close(descriptor) }

        var info = stat()
        guard fstat(descriptor, &info) == 0 else {
            return .failure(.profileUnavailable(errno))
        }
        guard (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
              UInt32(info.st_uid) == ownerUID,
              (info.st_mode & mode_t(0o777)) == mode_t(0o600),
              info.st_size > 0,
              info.st_size <= 64 * 1024 else {
            return .failure(.profileUnsafe)
        }
        guard digest(descriptor: descriptor) == profileSHA256 else {
            return .failure(.profileDigestMismatch)
        }

        let home = NSHomeDirectory()
        guard isCanonicalExistingPath(home) else {
            return .failure(.invalidExecutablePath)
        }
        let arguments = [executablePath, "run", "--profile-file", profilePath]
        let environment = [
            "HOME=\(home)",
            "LANG=C",
            "PATH=/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/local/sbin:/usr/bin:/bin:/usr/sbin:/sbin"
        ].sorted()

        return .success(DarwinTunnelClientSpawnPlan(
            executablePath: executablePath,
            profilePath: profilePath,
            profileDirectoryPath: directoryPath,
            profileFileName: fileName,
            profileSHA256: profileSHA256,
            ownerUID: ownerUID,
            arguments: arguments,
            environment: environment,
            profileDirectoryDevice: directoryInfo.st_dev,
            profileDirectoryInode: directoryInfo.st_ino,
            profileDevice: info.st_dev,
            profileInode: info.st_ino,
            profileSize: info.st_size
        ))
    }

    /// Revalidates the pinned executable and exact private profile immediately
    /// before a future spawn. This method never starts a process.
    func revalidateBeforeSpawn() -> Result<Void, DarwinTunnelClientSpawnPlanFailure> {
        guard TunnelClientReleasePin.verifyExecutable(at: executablePath, ownerUID: ownerUID) else {
            return .failure(.unpinnedExecutable)
        }
        let directoryFD = Darwin.open(
            profileDirectoryPath,
            O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
        )
        guard directoryFD >= 0 else { return .failure(.profileDirectoryUnsafe) }
        defer { _ = Darwin.close(directoryFD) }
        var directoryInfo = stat()
        guard fstat(directoryFD, &directoryInfo) == 0,
              (directoryInfo.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR),
              UInt32(directoryInfo.st_uid) == ownerUID,
              (directoryInfo.st_mode & mode_t(0o777)) == mode_t(0o700),
              directoryInfo.st_dev == profileDirectoryDevice,
              directoryInfo.st_ino == profileDirectoryInode else {
            return .failure(.profileDirectoryUnsafe)
        }
        let descriptor = openat(
            directoryFD,
            profileFileName,
            O_RDONLY | O_CLOEXEC | O_NOFOLLOW
        )
        guard descriptor >= 0 else { return .failure(.profileUnavailable(errno)) }
        defer { _ = Darwin.close(descriptor) }

        var info = stat()
        guard fstat(descriptor, &info) == 0 else {
            return .failure(.profileUnavailable(errno))
        }
        guard (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
              UInt32(info.st_uid) == ownerUID,
              (info.st_mode & mode_t(0o777)) == mode_t(0o600),
              info.st_size > 0,
              info.st_size <= 64 * 1024 else {
            return .failure(.profileUnsafe)
        }
        guard info.st_dev == profileDevice, info.st_ino == profileInode else {
            return .failure(.profileIdentityChanged)
        }
        guard Self.digest(descriptor: descriptor) == profileSHA256,
              info.st_size == profileSize else {
            return .failure(.profileDigestMismatch)
        }
        guard arguments == [executablePath, "run", "--profile-file", profilePath],
              environment.allSatisfy({ entry in
                  guard let key = entry.split(separator: "=", maxSplits: 1).first else { return false }
                  return !Self.credentialEnvironmentKeys.contains(String(key))
              }) else {
            return .failure(.profileUnsafe)
        }
        return .success(())
    }

    private static func isCanonicalExistingPath(_ path: String) -> Bool {
        guard path.hasPrefix("/"), !path.contains("\0"),
              let resolved = realpath(path, nil) else { return false }
        let canonical = String(cString: resolved)
        free(resolved)
        return canonical == path
    }

    private static func digest(descriptor: Int32) -> String? {
        guard lseek(descriptor, 0, SEEK_SET) >= 0 else { return nil }
        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: 8 * 1024)
        while true {
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            if count == 0 { break }
            if count < 0 {
                if errno == EINTR { continue }
                return nil
            }
            hasher.update(data: Data(buffer.prefix(count)))
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
