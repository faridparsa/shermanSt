import CryptoKit
import Darwin
import Foundation
import ShermanStCore

enum GuestPinnedFSError: Error, LocalizedError {
    case invalidPath(String)
    case symlinkOrEscape(String)
    case ioFailure(String)
    case sizeExceeded(String)

    var errorDescription: String? {
        switch self {
        case let .invalidPath(msg), let .symlinkOrEscape(msg), let .ioFailure(msg), let .sizeExceeded(msg):
            return msg
        }
    }
}

/// Descriptor-pinned `O_NOFOLLOW` filesystem root inside `ShermanStGuestAgent`.
final class GuestPinnedRootFS: @unchecked Sendable {
    let rootURL: URL
    let rootPath: String
    private let rootFD: Int32
    private let rootDev: dev_t
    private let lock = NSLock()
    private var uploads: [UInt32: ActiveUpload] = [:]

    struct ActiveUpload {
        let transferID: String
        let streamID: UInt32
        let expectedSize: UInt64
        let expectedSHA256: String
        let parentFD: Int32
        let tmpFD: Int32
        let tmpName: String
        let leafName: String
        let canonicalPath: String
        var receivedBytes: UInt64 = 0
        var chunksSinceAck: Int = 0
        var hasher = SHA256()

        mutating func abort() {
            if tmpFD >= 0 { _ = Darwin.close(tmpFD) }
            if parentFD >= 0 {
                _ = tmpName.withCString { Darwin.unlinkat(parentFD, $0, 0) }
                _ = Darwin.close(parentFD)
            }
        }
    }

    init(rootURL: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: rootURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let resolved = rootURL.resolvingSymlinksInPath().standardizedFileURL
        let fd = Darwin.open(resolved.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else {
            throw GuestPinnedFSError.ioFailure("Unable to open pinned root '\(resolved.path)' (errno=\(errno)).")
        }
        var st = stat()
        guard Darwin.fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else {
            _ = Darwin.close(fd)
            throw GuestPinnedFSError.ioFailure("Pinned root is not a directory.")
        }
        self.rootURL = resolved
        self.rootPath = resolved.path
        self.rootFD = fd
        self.rootDev = st.st_dev
    }

    deinit {
        lock.lock()
        for (_, var upload) in uploads {
            upload.abort()
        }
        uploads.removeAll()
        lock.unlock()
        if rootFD >= 0 {
            _ = Darwin.close(rootFD)
        }
    }

    static func validateRelativeComponents(_ rawPath: String, allowRootDot: Bool) throws -> [String] {
        guard !rawPath.contains("\0") else {
            throw GuestPinnedFSError.invalidPath("INVALID_ARGUMENT: Path contains null byte.")
        }
        if rawPath == "." || rawPath.isEmpty {
            if allowRootDot { return [] }
            throw GuestPinnedFSError.invalidPath("INVALID_ARGUMENT: Relative path cannot be empty.")
        }
        guard !rawPath.hasPrefix("/") else {
            throw GuestPinnedFSError.invalidPath("PATH_TRAVERSAL_BLOCKED: Absolute paths are forbidden inside pinned root.")
        }
        let parts = rawPath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        for part in parts where part.isEmpty || part == "." || part == ".." {
            throw GuestPinnedFSError.invalidPath("PATH_TRAVERSAL_BLOCKED: Invalid path component '\(part)'.")
        }
        return parts
    }

    private func openDirectoryChain(_ components: [String], createMissing: Bool) throws -> Int32 {
        var currentFD = Darwin.dup(rootFD)
        guard currentFD >= 0 else {
            throw GuestPinnedFSError.ioFailure("Failed duplicating root descriptor.")
        }
        do {
            for component in components {
                var nextFD = component.withCString { cName in
                    Darwin.openat(currentFD, cName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                }
                if nextFD < 0 && errno == ENOENT && createMissing {
                    _ = component.withCString { cName in
                        Darwin.mkdirat(currentFD, cName, 0o755)
                    }
                    nextFD = component.withCString { cName in
                        Darwin.openat(currentFD, cName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                    }
                }
                if nextFD < 0 {
                    if errno == ELOOP || errno == EMLINK || errno == ENOTDIR {
                        throw GuestPinnedFSError.symlinkOrEscape("SYMLINK_BLOCKED: Symlink or non-directory rejected at '\(component)'.")
                    }
                    if errno == ENOENT {
                        throw GuestPinnedFSError.ioFailure("PATH_NOT_FOUND: Directory '\(component)' not found inside pinned root.")
                    }
                    if errno == EACCES || errno == EPERM {
                        throw GuestPinnedFSError.ioFailure("PERMISSION_DENIED: Access denied opening '\(component)' (errno=\(errno)).")
                    }
                    throw GuestPinnedFSError.ioFailure("PATH_NOT_FOUND: Directory '\(component)' unavailable (errno=\(errno)).")
                }
                var st = stat()
                guard Darwin.fstat(nextFD, &st) == 0,
                      (st.st_mode & S_IFMT) == S_IFDIR,
                      st.st_dev == rootDev else {
                    _ = Darwin.close(nextFD)
                    throw GuestPinnedFSError.symlinkOrEscape("SYMLINK_BLOCKED: Cross-device or symlink directory escape rejected at '\(component)'.")
                }
                _ = Darwin.close(currentFD)
                currentFD = nextFD
            }
            return currentFD
        } catch {
            _ = Darwin.close(currentFD)
            throw error
        }
    }

    func resolveExistingDirectory(_ rawPath: String) throws -> String {
        let comps = try Self.validateRelativeComponents(rawPath, allowRootDot: true)
        let fd = try openDirectoryChain(comps, createMissing: false)
        _ = Darwin.close(fd)
        return comps.isEmpty ? rootPath : comps.reduce(rootURL) { $0.appendingPathComponent($1, isDirectory: true) }.path
    }

    func listDirectory(_ rawPath: String) throws -> [String: AgentVMJSONValue] {
        let comps = try Self.validateRelativeComponents(rawPath, allowRootDot: true)
        let dirFD = try openDirectoryChain(comps, createMissing: false)
        defer { _ = Darwin.close(dirFD) }

        let dupFD = Darwin.dup(dirFD)
        guard dupFD >= 0, let dir = fdopendir(dupFD) else {
            if dupFD >= 0 { _ = Darwin.close(dupFD) }
            throw GuestPinnedFSError.ioFailure("Unable to enumerate pinned directory.")
        }
        defer { closedir(dir) }

        var entries: [AgentVMJSONValue] = []
        while let ent = readdir(dir) {
            var nameBuf = ent.pointee.d_name
            let name = withUnsafePointer(to: &nameBuf) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(NAME_MAX) + 1) {
                    String(cString: $0)
                }
            }
            if name == "." || name == ".." { continue }
            var st = stat()
            let statRC = name.withCString { Darwin.fstatat(dirFD, $0, &st, AT_SYMLINK_NOFOLLOW) }
            guard statRC == 0 else { continue }
            let kind: String
            switch st.st_mode & S_IFMT {
            case S_IFLNK: kind = "symlink"
            case S_IFDIR: kind = "directory"
            case S_IFREG: kind = "file"
            default: kind = "other"
            }
            entries.append(.object([
                "name": .string(name),
                "kind": .string(kind),
                "size_bytes": .int(kind == "file" ? Int(st.st_size) : 0)
            ]))
            if entries.count >= 500 { break }
        }
        return [
            "path": .string(comps.isEmpty ? "." : comps.joined(separator: "/")),
            "entries": .array(entries),
            "count": .int(entries.count)
        ]
    }

    func readFile(_ rawPath: String, maxBytes: Int = 512 * 1024) throws -> (base64: String, metadata: [String: AgentVMJSONValue]) {
        let comps = try Self.validateRelativeComponents(rawPath, allowRootDot: false)
        let parentFD = try openDirectoryChain(Array(comps.dropLast()), createMissing: false)
        defer { _ = Darwin.close(parentFD) }

        let leaf = comps.last!
        let fileFD = leaf.withCString { Darwin.openat(parentFD, $0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC) }
        guard fileFD >= 0 else {
            if errno == ELOOP || errno == EMLINK {
                throw GuestPinnedFSError.symlinkOrEscape("SYMLINK_BLOCKED: Symbolic links cannot be read inside pinned root.")
            }
            if errno == ENOENT {
                throw GuestPinnedFSError.ioFailure("PATH_NOT_FOUND: File '\(rawPath)' not found inside pinned root.")
            }
            if errno == EACCES || errno == EPERM {
                throw GuestPinnedFSError.ioFailure("PERMISSION_DENIED: Cannot read '\(rawPath)' (errno=\(errno)).")
            }
            throw GuestPinnedFSError.ioFailure("PATH_NOT_FOUND: Unable to open '\(rawPath)' (errno=\(errno)).")
        }
        defer { _ = Darwin.close(fileFD) }

        var st = stat()
        guard Darwin.fstat(fileFD, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_dev == rootDev else {
            throw GuestPinnedFSError.symlinkOrEscape("SYMLINK_BLOCKED: Target must be a regular file inside pinned root.")
        }
        guard st.st_size <= maxBytes else {
            throw GuestPinnedFSError.sizeExceeded("PAYLOAD_TOO_LARGE: File exceeds \(maxBytes) byte limit.")
        }

        var raw = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while raw.count <= maxBytes {
            let n = buffer.withUnsafeMutableBytes { Darwin.read(fileFD, $0.baseAddress, 65_536) }
            if n == 0 { break }
            if n < 0 {
                if errno == EINTR { continue }
                throw GuestPinnedFSError.ioFailure("Failed reading file (errno=\(errno)).")
            }
            raw.append(contentsOf: buffer.prefix(n))
        }
        guard raw.count <= maxBytes else {
            throw GuestPinnedFSError.sizeExceeded("PAYLOAD_TOO_LARGE: File exceeded \(maxBytes) byte read bound.")
        }
        let b64 = raw.base64EncodedString()
        let digest = SHA256.hash(data: raw).map { String(format: "%02x", $0) }.joined()
        return (
            b64,
            [
                "path": .string(comps.joined(separator: "/")),
                "size_bytes": .int(raw.count),
                "sha256": .string(digest),
                "content_base64": .string(b64)
            ]
        )
    }

    func writeFileAtomic(_ rawPath: String, data: Data) throws -> [String: AgentVMJSONValue] {
        guard data.count <= AgentVMVsockFrameCodec.maximumPayloadBytes else {
            throw GuestPinnedFSError.sizeExceeded("PAYLOAD_TOO_LARGE: file.write exceeds 1 MiB limit.")
        }
        let comps = try Self.validateRelativeComponents(rawPath, allowRootDot: false)
        let parentFD = try openDirectoryChain(Array(comps.dropLast()), createMissing: true)
        defer { _ = Darwin.close(parentFD) }

        let leaf = comps.last!
        var st = stat()
        if leaf.withCString({ Darwin.fstatat(parentFD, $0, &st, AT_SYMLINK_NOFOLLOW) }) == 0,
           (st.st_mode & S_IFMT) == S_IFLNK {
            throw GuestPinnedFSError.symlinkOrEscape("SYMLINK_BLOCKED: Refused to overwrite a symbolic link.")
        }

        let tmpName = ".shermanst.tmp.\(ProcessInfo.processInfo.processIdentifier).\(UUID().uuidString.prefix(8))"
        let tmpFD = tmpName.withCString {
            Darwin.openat(parentFD, $0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        }
        guard tmpFD >= 0 else {
            throw GuestPinnedFSError.ioFailure("Failed creating atomic staging file (errno=\(errno)).")
        }

        var closed = false
        do {
            var written = 0
            while written < data.count {
                let n = data.withUnsafeBytes { rawBuf in
                    Darwin.write(tmpFD, rawBuf.baseAddress!.advanced(by: written), data.count - written)
                }
                if n < 0 {
                    if errno == EINTR { continue }
                    throw GuestPinnedFSError.ioFailure("Write failed (errno=\(errno)).")
                }
                written += n
            }
            _ = Darwin.fsync(tmpFD)
            _ = Darwin.close(tmpFD)
            closed = true

            let renameRC = tmpName.withCString { srcPtr in
                leaf.withCString { dstPtr in
                    Darwin.renameat(parentFD, srcPtr, parentFD, dstPtr)
                }
            }
            guard renameRC == 0 else {
                throw GuestPinnedFSError.ioFailure("Atomic renameat failed (errno=\(errno)).")
            }
            _ = Darwin.fsync(parentFD)
        } catch {
            if !closed { _ = Darwin.close(tmpFD) }
            _ = tmpName.withCString { Darwin.unlinkat(parentFD, $0, 0) }
            throw error
        }

        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return [
            "path": .string(comps.joined(separator: "/")),
            "bytes_written": .int(data.count),
            "sha256": .string(digest)
        ]
    }

    func moveToTrash(_ rawPath: String) throws -> [String: AgentVMJSONValue] {
        let comps = try Self.validateRelativeComponents(rawPath, allowRootDot: false)
        guard comps.first != ".shermanst-trash" else {
            throw GuestPinnedFSError.invalidPath("INVALID_ARGUMENT: Items already inside .shermanst-trash cannot be trashed again.")
        }
        let parentFD = try openDirectoryChain(Array(comps.dropLast()), createMissing: false)
        defer { _ = Darwin.close(parentFD) }

        let leaf = comps.last!
        var st = stat()
        guard leaf.withCString({ Darwin.fstatat(parentFD, $0, &st, AT_SYMLINK_NOFOLLOW) }) == 0 else {
            throw GuestPinnedFSError.ioFailure("PATH_NOT_FOUND: Target '\(rawPath)' not found.")
        }
        guard st.st_dev == rootDev else {
            throw GuestPinnedFSError.symlinkOrEscape("SYMLINK_BLOCKED: Cross-device item rejected.")
        }

        let trashFD = try openDirectoryChain([".shermanst-trash"], createMissing: true)
        defer { _ = Darwin.close(trashFD) }

        let stamp = "\(Int(Date().timeIntervalSince1970))-\(ProcessInfo.processInfo.processIdentifier)-\(leaf)"
        let rc = leaf.withCString { srcPtr in
            stamp.withCString { dstPtr in
                Darwin.renameat(parentFD, srcPtr, trashFD, dstPtr)
            }
        }
        guard rc == 0 else {
            throw GuestPinnedFSError.ioFailure("PERMISSION_DENIED: Failed moving item to .shermanst-trash (errno=\(errno)).")
        }
        _ = Darwin.fsync(parentFD)
        _ = Darwin.fsync(trashFD)
        return [
            "trashed_path": .string(comps.joined(separator: "/")),
            "trash_entry": .string(".shermanst-trash/\(stamp)")
        ]
    }

    func beginUpload(
        transferID: String,
        streamID: UInt32,
        targetPath: String,
        expectedSize: UInt64,
        expectedSHA256: String
    ) throws -> AgentVMFileAckPayload? {
        guard expectedSize <= UInt64(ProjectWorkspaceSecurity.maximumBridgeTransferBytes) else {
            throw GuestPinnedFSError.sizeExceeded("PAYLOAD_TOO_LARGE: Transfer size (\(expectedSize) bytes) exceeds \(ProjectWorkspaceSecurity.maximumBridgeTransferBytes) byte bridge limit.")
        }
        let comps = try Self.validateRelativeComponents(targetPath, allowRootDot: false)
        let parentFD = try openDirectoryChain(Array(comps.dropLast()), createMissing: true)
        let leaf = comps.last!
        var st = stat()
        if leaf.withCString({ Darwin.fstatat(parentFD, $0, &st, AT_SYMLINK_NOFOLLOW) }) == 0,
           (st.st_mode & S_IFMT) == S_IFLNK {
            _ = Darwin.close(parentFD)
            throw GuestPinnedFSError.symlinkOrEscape("SYMLINK_BLOCKED: Refused to overwrite a symbolic link.")
        }
        let tmpName = ".shermanst.upload.\(ProcessInfo.processInfo.processIdentifier).\(UUID().uuidString.prefix(8))"
        let tmpFD = tmpName.withCString {
            Darwin.openat(parentFD, $0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        }
        guard tmpFD >= 0 else {
            _ = Darwin.close(parentFD)
            throw GuestPinnedFSError.ioFailure("Unable to create upload staging file (errno=\(errno)).")
        }

        var upload = ActiveUpload(
            transferID: transferID,
            streamID: streamID,
            expectedSize: expectedSize,
            expectedSHA256: expectedSHA256.lowercased(),
            parentFD: parentFD,
            tmpFD: tmpFD,
            tmpName: tmpName,
            leafName: leaf,
            canonicalPath: comps.joined(separator: "/")
        )

        if expectedSize == 0 {
            let actualSHA = Data(upload.hasher.finalize()).map { String(format: "%02x", $0) }.joined()
            if actualSHA == upload.expectedSHA256 {
                _ = Darwin.fsync(tmpFD)
                _ = Darwin.close(tmpFD)
                let rc = tmpName.withCString { srcPtr in leaf.withCString { dstPtr in Darwin.renameat(parentFD, srcPtr, parentFD, dstPtr) } }
                _ = Darwin.close(parentFD)
                return AgentVMFileAckPayload(
                    transferID: transferID,
                    streamID: streamID,
                    ackedOffset: 0,
                    totalBytes: 0,
                    sha256: actualSHA,
                    committed: rc == 0,
                    errorMessage: rc == 0 ? nil : "COMMIT_FAILED"
                )
            } else {
                upload.abort()
                return AgentVMFileAckPayload(
                    transferID: transferID,
                    streamID: streamID,
                    ackedOffset: 0,
                    totalBytes: 0,
                    sha256: actualSHA,
                    committed: false,
                    errorMessage: "SHA256_MISMATCH"
                )
            }
        }

        lock.lock()
        uploads[streamID] = upload
        lock.unlock()
        return nil
    }

    func receiveUploadChunk(streamID: UInt32, chunk: Data) -> AgentVMFileAckPayload? {
        lock.lock()
        guard var upload = uploads.removeValue(forKey: streamID) else {
            lock.unlock()
            return nil
        }
        lock.unlock()

        if upload.receivedBytes + UInt64(chunk.count) > upload.expectedSize {
            let tid = upload.transferID
            let off = upload.receivedBytes
            upload.abort()
            return AgentVMFileAckPayload(
                transferID: tid,
                streamID: streamID,
                ackedOffset: off,
                committed: false,
                errorMessage: "UPLOAD_SIZE_OVERFLOW"
            )
        }

        if !chunk.isEmpty {
            var written = 0
            while written < chunk.count {
                let n = chunk.withUnsafeBytes { rawBuf in
                    Darwin.write(upload.tmpFD, rawBuf.baseAddress!.advanced(by: written), chunk.count - written)
                }
                if n < 0 {
                    if errno == EINTR { continue }
                    let tid = upload.transferID
                    let off = upload.receivedBytes
                    upload.abort()
                    return AgentVMFileAckPayload(transferID: tid, streamID: streamID, ackedOffset: off, committed: false, errorMessage: "WRITE_FAILED")
                }
                written += n
            }
            upload.hasher.update(data: chunk)
            upload.receivedBytes += UInt64(chunk.count)
            upload.chunksSinceAck += 1
        }

        if upload.receivedBytes == upload.expectedSize {
            let actualSHA = Data(upload.hasher.finalize()).map { String(format: "%02x", $0) }.joined()
            guard actualSHA == upload.expectedSHA256 else {
                let tid = upload.transferID
                let off = upload.receivedBytes
                upload.abort()
                return AgentVMFileAckPayload(
                    transferID: tid,
                    streamID: streamID,
                    ackedOffset: off,
                    totalBytes: upload.expectedSize,
                    sha256: actualSHA,
                    committed: false,
                    errorMessage: "SHA256_MISMATCH"
                )
            }
            _ = Darwin.fsync(upload.tmpFD)
            _ = Darwin.close(upload.tmpFD)
            let rc = upload.tmpName.withCString { srcPtr in
                upload.leafName.withCString { dstPtr in
                    Darwin.renameat(upload.parentFD, srcPtr, upload.parentFD, dstPtr)
                }
            }
            if rc == 0 {
                _ = Darwin.fsync(upload.parentFD)
            }
            _ = Darwin.close(upload.parentFD)
            return AgentVMFileAckPayload(
                transferID: upload.transferID,
                streamID: streamID,
                ackedOffset: upload.receivedBytes,
                totalBytes: upload.expectedSize,
                sha256: actualSHA,
                committed: rc == 0,
                errorMessage: rc == 0 ? nil : "COMMIT_FAILED"
            )
        }

        var ack: AgentVMFileAckPayload?
        if upload.chunksSinceAck >= 8 {
            upload.chunksSinceAck = 0
            ack = AgentVMFileAckPayload(
                transferID: upload.transferID,
                streamID: streamID,
                ackedOffset: upload.receivedBytes,
                committed: false
            )
        }
        lock.lock()
        uploads[streamID] = upload
        lock.unlock()
        return ack
    }

    func openDownloadDescriptor(_ rawPath: String) throws -> (fd: Int32, totalBytes: UInt64, canonicalPath: String) {
        let comps = try Self.validateRelativeComponents(rawPath, allowRootDot: false)
        let parentFD = try openDirectoryChain(Array(comps.dropLast()), createMissing: false)
        defer { _ = Darwin.close(parentFD) }

        let leaf = comps.last!
        let fileFD = leaf.withCString { Darwin.openat(parentFD, $0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC) }
        guard fileFD >= 0 else {
            if errno == ELOOP || errno == EMLINK {
                throw GuestPinnedFSError.symlinkOrEscape("SYMLINK_BLOCKED: Symbolic links cannot be pulled inside pinned root.")
            }
            if errno == ENOENT {
                throw GuestPinnedFSError.ioFailure("PATH_NOT_FOUND: File '\(rawPath)' not found inside pinned root.")
            }
            if errno == EACCES || errno == EPERM {
                throw GuestPinnedFSError.ioFailure("PERMISSION_DENIED: Cannot open '\(rawPath)' for bridge pull (errno=\(errno)).")
            }
            throw GuestPinnedFSError.ioFailure("PATH_NOT_FOUND: Unable to open '\(rawPath)' for bridge pull (errno=\(errno)).")
        }
        var st = stat()
        guard Darwin.fstat(fileFD, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_dev == rootDev else {
            _ = Darwin.close(fileFD)
            throw GuestPinnedFSError.symlinkOrEscape("SYMLINK_BLOCKED: Download target must be a regular file inside pinned root.")
        }
        return (fileFD, UInt64(max(0, st.st_size)), comps.joined(separator: "/"))
    }
}
