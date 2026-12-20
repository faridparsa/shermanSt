import CryptoKit
import Darwin
import Foundation
import ShermanStCore

struct DarwinTunnelPeerSessionPaths: Sendable {
    let directory: String
    let runtimeKeyFIFO: String
    let mcpServerExecutable: String
    let peerSocket: String
    let healthSocket: String
    let profile: String
}

enum DarwinTunnelPeerSessionFailure: Error, Equatable, Sendable {
    case invalidSourceExecutable
    case directoryCreateFailed(Int32)
    case directoryUnsafe
    case fifoCreateFailed(Int32)
    case fifoUnsafe
    case helperCopyFailed(Int32)
    case helperUnsafe
    case profileBuild(TunnelClientProfileBuildFailure)
    case profileAlreadyExists
    case profileWriteFailed(Int32)
    case cleanupRefused
    case cleanupFailed(Int32)
}

/// Owns one private, disposable tunnel-client session directory. It stages only
/// the app-bundled MCP helper and a one-shot FIFO path; it never reads or stores
/// the runtime API key. Cleanup is explicit and permitted only after the
/// supervisor has confirmed both processes exited and the peer connection closed.
final class DarwinTunnelPeerSessionDirectory {
    private struct FileIdentity: Equatable {
        let device: dev_t
        let inode: ino_t
    }

    let paths: DarwinTunnelPeerSessionPaths
    let ownerUID: UInt32
    let mcpServerExecutableSHA256: String

    private let directoryIdentity: FileIdentity
    private let fifoIdentity: FileIdentity
    private let helperIdentity: FileIdentity
    private let runtimeKeyWriter: DarwinTunnelRuntimeKeyFIFOWriter
    private let lock = NSLock()
    private var profileIdentity: FileIdentity?
    private var preservedAfterUncertainTermination = false
    private var cleaned = false

    private init(
        paths: DarwinTunnelPeerSessionPaths,
        ownerUID: UInt32,
        mcpServerExecutableSHA256: String,
        directoryIdentity: FileIdentity,
        fifoIdentity: FileIdentity,
        helperIdentity: FileIdentity
    ) {
        self.paths = paths
        self.ownerUID = ownerUID
        self.mcpServerExecutableSHA256 = mcpServerExecutableSHA256
        self.directoryIdentity = directoryIdentity
        self.fifoIdentity = fifoIdentity
        self.helperIdentity = helperIdentity
        runtimeKeyWriter = DarwinTunnelRuntimeKeyFIFOWriter(
            directoryPath: paths.directory,
            fifoName: URL(fileURLWithPath: paths.runtimeKeyFIFO).lastPathComponent,
            ownerUID: ownerUID,
            directoryDevice: directoryIdentity.device,
            directoryInode: directoryIdentity.inode,
            fifoDevice: fifoIdentity.device,
            fifoInode: fifoIdentity.inode
        )
    }

    static func createFromMainBundle(
        ownerUID: UInt32 = UInt32(geteuid())
    ) -> Result<DarwinTunnelPeerSessionDirectory, DarwinTunnelPeerSessionFailure> {
        let helperURL = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Helpers/ShermanStMCPServer", isDirectory: false)
        return create(sourceMCPExecutablePath: helperURL.path, ownerUID: ownerUID)
    }

    static func create(
        sourceMCPExecutablePath: String,
        ownerUID: UInt32 = UInt32(geteuid())
    ) -> Result<DarwinTunnelPeerSessionDirectory, DarwinTunnelPeerSessionFailure> {
        guard sourceMCPExecutablePath.hasPrefix("/"),
              !sourceMCPExecutablePath.contains("\0"),
              URL(fileURLWithPath: sourceMCPExecutablePath).standardizedFileURL.path == sourceMCPExecutablePath else {
            return .failure(.invalidSourceExecutable)
        }

        let rawTempDir = FileManager.default.temporaryDirectory
            .resolvingSymlinksInPath()
            .standardizedFileURL
            .path
            .replacingOccurrences(of: "/+$", with: "", options: .regularExpression)
        let baseTempPath = rawTempDir.isEmpty ? "/private/tmp" : rawTempDir
        try? FileManager.default.createDirectory(
            atPath: baseTempPath,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        var template = Array("\(baseTempPath)/shermanst-peer.XXXXXX".utf8CString)
        let created = template.withUnsafeMutableBufferPointer { buffer in
            mkdtemp(buffer.baseAddress)
        }
        guard created != nil else { return .failure(.directoryCreateFailed(errno)) }
        let directoryBytes = template.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }
        let createdDirectory = String(decoding: directoryBytes, as: UTF8.self)
        // macOS exposes /tmp as a symlink to /private/tmp. Use the canonical
        // real path in the profile so proc_pidpath peer attestation compares
        // the exact executable path rather than two aliases of the same file.
        guard let resolvedDirectory = realpath(createdDirectory, nil) else {
            _ = Darwin.rmdir(createdDirectory)
            return .failure(.directoryCreateFailed(errno))
        }
        let directory = String(cString: resolvedDirectory)
        free(resolvedDirectory)

        var directoryInfo = stat()
        guard Darwin.lstat(directory, &directoryInfo) == 0,
              (directoryInfo.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR),
              UInt32(directoryInfo.st_uid) == ownerUID,
              (directoryInfo.st_mode & mode_t(0o777)) == mode_t(0o700) else {
            _ = Darwin.rmdir(directory)
            return .failure(.directoryUnsafe)
        }
        let directoryIdentity = FileIdentity(device: directoryInfo.st_dev, inode: directoryInfo.st_ino)

        let paths = DarwinTunnelPeerSessionPaths(
            directory: directory,
            runtimeKeyFIFO: directory + "/runtime-key.fifo",
            mcpServerExecutable: directory + "/mcp-server",
            peerSocket: directory + "/peer.sock",
            healthSocket: directory + "/health.sock",
            profile: directory + "/profile.yaml"
        )

        guard mkfifo(paths.runtimeKeyFIFO, mode_t(S_IRUSR | S_IWUSR)) == 0 else {
            _ = Darwin.rmdir(directory)
            return .failure(.fifoCreateFailed(errno))
        }
        var fifoInfo = stat()
        guard Darwin.lstat(paths.runtimeKeyFIFO, &fifoInfo) == 0,
              (fifoInfo.st_mode & mode_t(S_IFMT)) == mode_t(S_IFIFO),
              UInt32(fifoInfo.st_uid) == ownerUID,
              (fifoInfo.st_mode & mode_t(0o777)) == mode_t(0o600) else {
            _ = Darwin.unlink(paths.runtimeKeyFIFO)
            _ = Darwin.rmdir(directory)
            return .failure(.fifoUnsafe)
        }
        let fifoIdentity = FileIdentity(device: fifoInfo.st_dev, inode: fifoInfo.st_ino)

        switch copyExecutable(
            sourcePath: sourceMCPExecutablePath,
            destinationPath: paths.mcpServerExecutable,
            ownerUID: ownerUID
        ) {
        case let .failure(error):
            _ = Darwin.unlink(paths.runtimeKeyFIFO)
            _ = Darwin.rmdir(directory)
            return .failure(error)
        case let .success((digest, helperIdentity)):
            return .success(DarwinTunnelPeerSessionDirectory(
                paths: paths,
                ownerUID: ownerUID,
                mcpServerExecutableSHA256: digest,
                directoryIdentity: directoryIdentity,
                fifoIdentity: fifoIdentity,
                helperIdentity: helperIdentity
            ))
        }
    }

    func profileSpec(tunnelID: String) -> TunnelClientProfileSpec {
        TunnelClientProfileSpec(
            tunnelID: tunnelID,
            runtimeKeyFilePath: paths.runtimeKeyFIFO,
            mcpServerExecutablePath: paths.mcpServerExecutable,
            peerSocketPath: paths.peerSocket,
            healthSocketPath: paths.healthSocket
        )
    }

    func writeProfile(tunnelID: String) -> Result<String, DarwinTunnelPeerSessionFailure> {
        lock.lock()
        defer { lock.unlock() }
        guard !cleaned, profileIdentity == nil else {
            return .failure(.profileAlreadyExists)
        }
        let yaml: String
        switch TunnelClientProfileBuilder.build(profileSpec(tunnelID: tunnelID)) {
        case let .failure(error):
            return .failure(.profileBuild(error))
        case let .success(value):
            yaml = value
        }

        let descriptor = Darwin.open(
            paths.profile,
            O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW,
            mode_t(S_IRUSR | S_IWUSR)
        )
        guard descriptor >= 0 else { return .failure(.profileWriteFailed(errno)) }
        let data = Data(yaml.utf8)
        let wrote = Self.writeAll(data, to: descriptor)
        let synced = fsync(descriptor) == 0
        var info = stat()
        let statResult = fstat(descriptor, &info)
        let closeResult = Darwin.close(descriptor)
        guard wrote, synced, statResult == 0, closeResult == 0,
              (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
              UInt32(info.st_uid) == ownerUID,
              (info.st_mode & mode_t(0o777)) == mode_t(0o600),
              info.st_size == off_t(data.count) else {
            _ = Darwin.unlink(paths.profile)
            return .failure(.profileWriteFailed(errno))
        }
        profileIdentity = FileIdentity(device: info.st_dev, inode: info.st_ino)
        return .success(SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
    }

    /// Transfers locally obtained credential bytes once, after tunnel-client
    /// has opened the FIFO. The session lock prevents cleanup/preservation from
    /// racing the bounded handoff. This method never retrieves a Keychain item.
    func writeRuntimeKeyOnce(
        credential: inout Data,
        timeoutNanoseconds: UInt64 = 5_000_000_000,
        isCancelled: () -> Bool = { false }
    ) -> Result<Void, DarwinTunnelRuntimeKeyFIFOFailure> {
        lock.lock()
        defer { lock.unlock() }
        guard !cleaned, !preservedAfterUncertainTermination else {
            if !credential.isEmpty {
                credential.resetBytes(in: 0..<credential.count)
                credential.removeAll(keepingCapacity: false)
            }
            return .failure(.alreadyAttempted)
        }
        guard profileIdentity != nil else {
            if !credential.isEmpty {
                credential.resetBytes(in: 0..<credential.count)
                credential.removeAll(keepingCapacity: false)
            }
            return .failure(.sessionNotReady)
        }
        return runtimeKeyWriter.writeOnce(
            credential: &credential,
            timeoutNanoseconds: timeoutNanoseconds,
            isCancelled: isCancelled
        )
    }

    func preserveAfterUncertainTermination() {
        lock.lock()
        preservedAfterUncertainTermination = true
        lock.unlock()
    }

    /// Call only after tunnel-client and MCP child are reaped and the accepted
    /// peer connection/listener are closed. Unknown files or identities are
    /// preserved; no recursive deletion is used.
    func cleanupAfterVerifiedExit() -> Result<Void, DarwinTunnelPeerSessionFailure> {
        lock.lock()
        defer { lock.unlock() }
        guard !cleaned, !preservedAfterUncertainTermination else {
            return .failure(.cleanupRefused)
        }

        if let profileIdentity,
           !removeFileIfOwned(paths.profile, identity: profileIdentity, type: mode_t(S_IFREG), mode: mode_t(0o600)) {
            return .failure(.cleanupFailed(errno))
        }
        guard removeFileIfOwned(paths.runtimeKeyFIFO, identity: fifoIdentity, type: mode_t(S_IFIFO), mode: mode_t(0o600)),
              removeFileIfOwned(paths.mcpServerExecutable, identity: helperIdentity, type: mode_t(S_IFREG), mode: mode_t(0o700)),
              removeOwnedSocketIfPresent(paths.peerSocket),
              removeOwnedSocketIfPresent(paths.healthSocket) else {
            return .failure(.cleanupFailed(errno))
        }

        var directoryInfo = stat()
        guard Darwin.lstat(paths.directory, &directoryInfo) == 0,
              FileIdentity(device: directoryInfo.st_dev, inode: directoryInfo.st_ino) == directoryIdentity,
              UInt32(directoryInfo.st_uid) == ownerUID,
              (directoryInfo.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR),
              Darwin.rmdir(paths.directory) == 0 else {
            return .failure(.cleanupFailed(errno))
        }
        cleaned = true
        return .success(())
    }

    private static func copyExecutable(
        sourcePath: String,
        destinationPath: String,
        ownerUID: UInt32
    ) -> Result<(String, FileIdentity), DarwinTunnelPeerSessionFailure> {
        let sourceFD = Darwin.open(sourcePath, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard sourceFD >= 0 else { return .failure(.invalidSourceExecutable) }
        defer { _ = Darwin.close(sourceFD) }

        var sourceInfo = stat()
        guard fstat(sourceFD, &sourceInfo) == 0,
              (sourceInfo.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
              sourceInfo.st_size > 0,
              sourceInfo.st_size <= 128 * 1024 * 1024,
              UInt32(sourceInfo.st_uid) == ownerUID || sourceInfo.st_uid == 0,
              (sourceInfo.st_mode & mode_t(S_IWGRP | S_IWOTH)) == 0 else {
            return .failure(.invalidSourceExecutable)
        }

        let destinationFD = Darwin.open(
            destinationPath,
            O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW,
            mode_t(S_IRUSR | S_IWUSR | S_IXUSR)
        )
        guard destinationFD >= 0 else { return .failure(.helperCopyFailed(errno)) }
        var hasher = SHA256()
        var copiedBytes: off_t = 0
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        var copySucceeded = true

        while true {
            let count = Darwin.read(sourceFD, &buffer, buffer.count)
            if count == 0 { break }
            if count < 0 {
                if errno == EINTR { continue }
                copySucceeded = false
                break
            }
            let chunk = Data(buffer.prefix(count))
            hasher.update(data: chunk)
            if !writeAll(chunk, to: destinationFD) {
                copySucceeded = false
                break
            }
            copiedBytes += off_t(count)
            if copiedBytes > sourceInfo.st_size {
                copySucceeded = false
                break
            }
        }

        let chmodResult = fchmod(destinationFD, mode_t(S_IRUSR | S_IWUSR | S_IXUSR))
        let syncResult = fsync(destinationFD)
        var destinationInfo = stat()
        let statResult = fstat(destinationFD, &destinationInfo)
        let closeResult = Darwin.close(destinationFD)
        guard copySucceeded, chmodResult == 0, syncResult == 0, statResult == 0, closeResult == 0,
              copiedBytes == sourceInfo.st_size,
              (destinationInfo.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
              UInt32(destinationInfo.st_uid) == ownerUID,
              (destinationInfo.st_mode & mode_t(0o777)) == mode_t(0o700),
              destinationInfo.st_size == sourceInfo.st_size else {
            _ = Darwin.unlink(destinationPath)
            return .failure(.helperCopyFailed(errno))
        }

        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return .success((digest, FileIdentity(device: destinationInfo.st_dev, inode: destinationInfo.st_ino)))
    }

    private static func writeAll(_ data: Data, to descriptor: Int32) -> Bool {
        data.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return false }
            var offset = 0
            while offset < rawBuffer.count {
                let written = Darwin.write(descriptor, baseAddress.advanced(by: offset), rawBuffer.count - offset)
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

    private func removeFileIfOwned(
        _ path: String,
        identity: FileIdentity,
        type: mode_t,
        mode: mode_t
    ) -> Bool {
        var info = stat()
        guard Darwin.lstat(path, &info) == 0,
              FileIdentity(device: info.st_dev, inode: info.st_ino) == identity,
              UInt32(info.st_uid) == ownerUID,
              (info.st_mode & mode_t(S_IFMT)) == type,
              (info.st_mode & mode_t(0o777)) == mode else {
            return false
        }
        return Darwin.unlink(path) == 0
    }

    private func removeOwnedSocketIfPresent(_ path: String) -> Bool {
        // The listener owns and inode-checks its own socket unlink. The
        // session-directory cleanup has no captured identity for a health
        // socket created by tunnel-client, so any remaining path is unknown
        // and must prevent directory removal rather than be unlinked by type.
        var info = stat()
        if Darwin.lstat(path, &info) != 0 {
            return errno == ENOENT
        }
        errno = EBUSY
        return false
    }
}
