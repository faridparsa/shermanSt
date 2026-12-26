import CryptoKit
import Darwin
import Foundation

public struct DescriptorFileStat: Equatable, Sendable {
    public let exists: Bool
    public let kind: String
    public let sizeBytes: UInt64
    public let modifiedAt: Date?
    public let permissionsOctal: String?
    public let sha256: String?
}

public struct DescriptorFileChunk: Equatable, Sendable {
    public let data: Data
    public let totalSize: UInt64
    public let offset: UInt64
    public let eof: Bool
}

public struct DescriptorWriteResult: Equatable, Sendable {
    public let bytesWritten: Int
    public let totalSize: UInt64
    public let sha256: String
}

public struct FileSearchMatch: Equatable, Sendable {
    public let path: String
    public let kind: String
    public let sizeBytes: UInt64
}

public struct FileSearchOutcome: Equatable, Sendable {
    public let matches: [FileSearchMatch]
    public let truncated: Bool
    public let nextCursor: String?

    public init(matches: [FileSearchMatch], truncated: Bool, nextCursor: String? = nil) {
        self.matches = matches
        self.truncated = truncated
        self.nextCursor = nextCursor
    }
}

public struct FileGrepMatch: Equatable, Sendable {
    public let path: String
    public let lineNumber: Int
    public let linePreview: String
}

public struct FileGrepOutcome: Equatable, Sendable {
    public let matches: [FileGrepMatch]
    public let skippedSensitiveFiles: Int
    public let skippedSensitivePaths: [String]
    public let truncated: Bool
    public let nextCursor: String?

    public init(
        matches: [FileGrepMatch],
        skippedSensitiveFiles: Int,
        skippedSensitivePaths: [String] = [],
        truncated: Bool,
        nextCursor: String? = nil
    ) {
        self.matches = matches
        self.skippedSensitiveFiles = skippedSensitiveFiles
        self.skippedSensitivePaths = skippedSensitivePaths
        self.truncated = truncated
        self.nextCursor = nextCursor
    }
}

extension ProjectWorkspaceStore {
    public func statEntry(
        rootURL: URL,
        relativePath: String,
        includeSHA256: Bool = false
    ) throws -> DescriptorFileStat {
        lock.lock(); defer { lock.unlock() }
        guard let components = ProjectWorkspaceSecurity.validatedRelativeComponents(relativePath) else {
            throw ProjectWorkspaceFSError.invalidRelativePath
        }
        let rootFD = try openPinnedRootDirectory(at: rootURL)
        defer { _ = Darwin.close(rootFD) }

        if components.isEmpty {
            var st = stat()
            guard fstat(rootFD, &st) == 0 else {
                throw ProjectWorkspaceFSError.openObjectFailed(errno)
            }
            return Self.makeStat(from: st, sha256: nil)
        }

        guard let targetName = components.last else {
            throw ProjectWorkspaceFSError.invalidRelativePath
        }
        let parentComponents = Array(components.dropLast())
        let parentFD: Int32
        do {
            parentFD = parentComponents.isEmpty
                ? dup(rootFD)
                : try openExistingDirectoryTreeLocked(rootFD: rootFD, components: parentComponents)
        } catch ProjectWorkspaceFSError.openObjectFailed(let code) where code == ENOENT || code == ENOTDIR {
            return DescriptorFileStat(exists: false, kind: "missing", sizeBytes: 0, modifiedAt: nil, permissionsOctal: nil, sha256: nil)
        }
        guard parentFD >= 0 else {
            throw ProjectWorkspaceFSError.openObjectFailed(errno)
        }
        defer { _ = Darwin.close(parentFD) }

        var st = stat()
        let rc = targetName.withCString { fstatat(parentFD, $0, &st, AT_SYMLINK_NOFOLLOW) }
        guard rc == 0 else {
            if errno == ENOENT || errno == ENOTDIR {
                return DescriptorFileStat(exists: false, kind: "missing", sizeBytes: 0, modifiedAt: nil, permissionsOctal: nil, sha256: nil)
            }
            throw ProjectWorkspaceFSError.openObjectFailed(errno)
        }

        var digestHex: String?
        if includeSHA256 && (st.st_mode & S_IFMT) == S_IFREG && st.st_size <= Int64(ProjectWorkspaceSecurity.maximumFileBytes) {
            let fileFD = targetName.withCString { openat(parentFD, $0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC) }
            if fileFD >= 0 {
                defer { _ = Darwin.close(fileFD) }
                digestHex = Self.streamSHA256Hex(from: fileFD)
            }
        }
        return Self.makeStat(from: st, sha256: digestHex)
    }

    public func makeDirectory(
        rootURL: URL,
        relativePath: String,
        recursive: Bool = true
    ) throws {
        lock.lock(); defer { lock.unlock() }
        guard let components = ProjectWorkspaceSecurity.validatedRelativeComponents(relativePath),
              !components.isEmpty else {
            throw ProjectWorkspaceFSError.invalidRelativePath
        }
        let rootFD = try openPinnedRootDirectory(at: rootURL)
        defer { _ = Darwin.close(rootFD) }

        if recursive {
            let dirFD = try openOrCreateDirectoryTree(parentFD: rootFD, components: components)
            _ = Darwin.close(dirFD)
            return
        }

        guard let leaf = components.last else { throw ProjectWorkspaceFSError.invalidRelativePath }
        let parentComponents = Array(components.dropLast())
        let parentFD = parentComponents.isEmpty
            ? dup(rootFD)
            : try openExistingDirectoryTreeLocked(rootFD: rootFD, components: parentComponents)
        guard parentFD >= 0 else { throw ProjectWorkspaceFSError.openObjectFailed(errno) }
        defer { _ = Darwin.close(parentFD) }

        var existingStat = stat()
        if leaf.withCString({ fstatat(parentFD, $0, &existingStat, AT_SYMLINK_NOFOLLOW) }) == 0 {
            if (existingStat.st_mode & S_IFMT) == S_IFLNK {
                throw ProjectWorkspaceFSError.symlinkBlocked(leaf)
            }
            if (existingStat.st_mode & S_IFMT) != S_IFDIR {
                throw ProjectWorkspaceFSError.notDirectory(relativePath)
            }
            return
        }

        let mkResult = leaf.withCString { mkdirat(parentFD, $0, 0o700) }
        guard mkResult == 0 else {
            if errno == EEXIST {
                throw ProjectWorkspaceFSError.targetAlreadyExists(relativePath)
            }
            throw ProjectWorkspaceFSError.writeFailed(errno)
        }
    }

    /// Reads an entire pinned regular file strictly via `O_NOFOLLOW` + `pread` for full secret classification.
    /// Fails closed if the file exceeds `maxBytes`.
    public func readAllBytesForClassification(
        rootURL: URL,
        relativePath: String,
        maxBytes: Int = ProjectWorkspaceSecurity.maximumFileBytes
    ) throws -> Data {
        lock.lock(); defer { lock.unlock() }
        guard maxBytes > 0,
              let components = ProjectWorkspaceSecurity.validatedRelativeComponents(relativePath),
              let filename = components.last, !components.isEmpty else {
            throw ProjectWorkspaceFSError.invalidRelativePath
        }
        let rootFD = try openPinnedRootDirectory(at: rootURL)
        defer { _ = Darwin.close(rootFD) }

        let parentComponents = Array(components.dropLast())
        let parentFD = parentComponents.isEmpty
            ? dup(rootFD)
            : try openExistingDirectoryTreeLocked(rootFD: rootFD, components: parentComponents)
        guard parentFD >= 0 else { throw ProjectWorkspaceFSError.openObjectFailed(errno) }
        defer { _ = Darwin.close(parentFD) }

        let fileFD = filename.withCString { openat(parentFD, $0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC) }
        guard fileFD >= 0 else {
            if errno == ELOOP { throw ProjectWorkspaceFSError.symlinkBlocked(filename) }
            throw ProjectWorkspaceFSError.openObjectFailed(errno)
        }
        defer { _ = Darwin.close(fileFD) }

        var st = stat()
        guard fstat(fileFD, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            throw ProjectWorkspaceFSError.notRegularFile(relativePath)
        }
        guard st.st_size >= 0, st.st_size <= Int64(maxBytes) else {
            throw ProjectWorkspaceFSError.payloadTooLarge
        }
        let total = Int(st.st_size)
        guard total > 0 else { return Data() }
        var buffer = [UInt8](repeating: 0, count: total)
        var bytesRead = 0
        while bytesRead < total {
            let n = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.pread(fileFD, base.advanced(by: bytesRead), total - bytesRead, off_t(bytesRead))
            }
            if n < 0 {
                if errno == EINTR { continue }
                throw ProjectWorkspaceFSError.readFailed
            }
            if n == 0 { break }
            bytesRead += n
        }
        return Data(buffer.prefix(bytesRead))
    }

    public func readFileChunk(
        rootURL: URL,
        relativePath: String,
        offset: Int64 = 0,
        length: Int = Wave2FileConstants.defaultChunkReadBytes
    ) throws -> DescriptorFileChunk {
        lock.lock(); defer { lock.unlock() }
        guard offset >= 0, length > 0, length <= Wave2FileConstants.maxChunkReadBytes,
              let components = ProjectWorkspaceSecurity.validatedRelativeComponents(relativePath),
              let filename = components.last, !components.isEmpty else {
            throw ProjectWorkspaceFSError.invalidRelativePath
        }
        let rootFD = try openPinnedRootDirectory(at: rootURL)
        defer { _ = Darwin.close(rootFD) }

        let parentComponents = Array(components.dropLast())
        let parentFD = parentComponents.isEmpty
            ? dup(rootFD)
            : try openExistingDirectoryTreeLocked(rootFD: rootFD, components: parentComponents)
        guard parentFD >= 0 else { throw ProjectWorkspaceFSError.openObjectFailed(errno) }
        defer { _ = Darwin.close(parentFD) }

        let fileFD = filename.withCString { openat(parentFD, $0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC) }
        guard fileFD >= 0 else {
            if errno == ELOOP { throw ProjectWorkspaceFSError.symlinkBlocked(filename) }
            throw ProjectWorkspaceFSError.openObjectFailed(errno)
        }
        defer { _ = Darwin.close(fileFD) }

        var st = stat()
        guard fstat(fileFD, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            throw ProjectWorkspaceFSError.notRegularFile(relativePath)
        }
        let totalSize = UInt64(max(0, st.st_size))
        let safeOffset = UInt64(offset)
        if safeOffset >= totalSize {
            return DescriptorFileChunk(data: Data(), totalSize: totalSize, offset: safeOffset, eof: true)
        }

        let toRead = min(length, Int(min(UInt64(Int.max), totalSize - safeOffset)))
        var buffer = [UInt8](repeating: 0, count: toRead)
        var bytesRead = 0
        while bytesRead < toRead {
            let n = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.pread(fileFD, base.advanced(by: bytesRead), toRead - bytesRead, off_t(safeOffset) + off_t(bytesRead))
            }
            if n < 0 {
                if errno == EINTR { continue }
                throw ProjectWorkspaceFSError.readFailed
            }
            if n == 0 { break }
            bytesRead += n
        }
        let chunk = Data(buffer.prefix(bytesRead))
        let eof = (safeOffset + UInt64(bytesRead)) >= totalSize
        return DescriptorFileChunk(data: chunk, totalSize: totalSize, offset: safeOffset, eof: eof)
    }

    public func writeFileWithMode(
        rootURL: URL,
        relativePath: String,
        data: Data,
        mode: FileWriteMode,
        ensureDirectories: Bool = true
    ) throws -> DescriptorWriteResult {
        lock.lock(); defer { lock.unlock() }
        guard data.count <= Wave2FileConstants.maxSingleWriteBytes else {
            throw ProjectWorkspaceFSError.payloadTooLarge
        }
        guard let components = ProjectWorkspaceSecurity.validatedRelativeComponents(relativePath),
              let filename = components.last, !components.isEmpty else {
            throw ProjectWorkspaceFSError.invalidRelativePath
        }
        let rootFD = try openPinnedRootDirectory(at: rootURL)
        defer { _ = Darwin.close(rootFD) }

        switch mode {
        case .overwrite:
            try writeFileAtomicLocked(rootFD: rootFD, components: components, data: data, ensureDirectories: ensureDirectories)
            return DescriptorWriteResult(bytesWritten: data.count, totalSize: UInt64(data.count), sha256: FileEditEngine.sha256Hex(data))

        case .createExclusive:
            let parentComponents = Array(components.dropLast())
            let parentFD = parentComponents.isEmpty
                ? dup(rootFD)
                : (ensureDirectories
                    ? try openOrCreateDirectoryTree(parentFD: rootFD, components: parentComponents)
                    : try openExistingDirectoryTreeLocked(rootFD: rootFD, components: parentComponents))
            guard parentFD >= 0 else { throw ProjectWorkspaceFSError.openObjectFailed(errno) }
            defer { _ = Darwin.close(parentFD) }

            var existingStat = stat()
            if filename.withCString({ fstatat(parentFD, $0, &existingStat, AT_SYMLINK_NOFOLLOW) }) == 0 {
                if (existingStat.st_mode & S_IFMT) == S_IFLNK {
                    throw ProjectWorkspaceFSError.symlinkBlocked(filename)
                }
                throw ProjectWorkspaceFSError.targetAlreadyExists(relativePath)
            }
            let fd = filename.withCString {
                openat(parentFD, $0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            }
            guard fd >= 0 else {
                if errno == EEXIST { throw ProjectWorkspaceFSError.targetAlreadyExists(relativePath) }
                throw ProjectWorkspaceFSError.writeFailed(errno)
            }
            let ok = Self.writeData(data, to: fd)
            if ok { _ = Darwin.fsync(fd) }
            _ = Darwin.close(fd)
            guard ok else {
                _ = filename.withCString { unlinkat(parentFD, $0, 0) }
                throw ProjectWorkspaceFSError.writeFailed(EIO)
            }
            return DescriptorWriteResult(bytesWritten: data.count, totalSize: UInt64(data.count), sha256: FileEditEngine.sha256Hex(data))

        case .append:
            let parentComponents = Array(components.dropLast())
            let parentFD = parentComponents.isEmpty
                ? dup(rootFD)
                : (ensureDirectories
                    ? try openOrCreateDirectoryTree(parentFD: rootFD, components: parentComponents)
                    : try openExistingDirectoryTreeLocked(rootFD: rootFD, components: parentComponents))
            guard parentFD >= 0 else { throw ProjectWorkspaceFSError.openObjectFailed(errno) }
            defer { _ = Darwin.close(parentFD) }

            var existingStat = stat()
            if filename.withCString({ fstatat(parentFD, $0, &existingStat, AT_SYMLINK_NOFOLLOW) }) == 0 {
                let kind = existingStat.st_mode & S_IFMT
                if kind == S_IFLNK { throw ProjectWorkspaceFSError.symlinkBlocked(filename) }
                if kind != S_IFREG { throw ProjectWorkspaceFSError.notRegularFile(relativePath) }
            }
            let fd = filename.withCString {
                openat(parentFD, $0, O_RDWR | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0o600)
            }
            guard fd >= 0 else {
                if errno == ELOOP { throw ProjectWorkspaceFSError.symlinkBlocked(filename) }
                throw ProjectWorkspaceFSError.writeFailed(errno)
            }
            defer { _ = Darwin.close(fd) }

            var stBefore = stat()
            if fstat(fd, &stBefore) == 0 && (stBefore.st_size + Int64(data.count) > Int64(ProjectWorkspaceSecurity.maximumFileBytes)) {
                throw ProjectWorkspaceFSError.payloadTooLarge
            }
            guard Self.writeData(data, to: fd) else {
                throw ProjectWorkspaceFSError.writeFailed(EIO)
            }
            _ = Darwin.fsync(fd)
            var stAfter = stat()
            let total = (fstat(fd, &stAfter) == 0) ? UInt64(max(0, stAfter.st_size)) : UInt64(data.count)
            _ = Darwin.lseek(fd, 0, SEEK_SET)
            let finalDigest = Self.streamSHA256Hex(from: fd) ?? FileEditEngine.sha256Hex(data)
            return DescriptorWriteResult(bytesWritten: data.count, totalSize: total, sha256: finalDigest)
        }
    }

    public func renameOrMoveEntry(
        rootURL: URL,
        sourceRelativePath: String,
        destinationRelativePath: String,
        overwrite: Bool = false
    ) throws {
        lock.lock(); defer { lock.unlock() }
        guard let srcComps = ProjectWorkspaceSecurity.validatedRelativeComponents(sourceRelativePath),
              let srcName = srcComps.last, !srcComps.isEmpty,
              let dstComps = ProjectWorkspaceSecurity.validatedRelativeComponents(destinationRelativePath),
              let dstName = dstComps.last, !dstComps.isEmpty else {
            throw ProjectWorkspaceFSError.invalidRelativePath
        }
        let rootFD = try openPinnedRootDirectory(at: rootURL)
        defer { _ = Darwin.close(rootFD) }

        let srcParentComps = Array(srcComps.dropLast())
        let srcParentFD = srcParentComps.isEmpty
            ? dup(rootFD)
            : try openExistingDirectoryTreeLocked(rootFD: rootFD, components: srcParentComps)
        guard srcParentFD >= 0 else { throw ProjectWorkspaceFSError.openObjectFailed(errno) }
        defer { _ = Darwin.close(srcParentFD) }

        var srcStat = stat()
        guard srcName.withCString({ fstatat(srcParentFD, $0, &srcStat, AT_SYMLINK_NOFOLLOW) }) == 0 else {
            throw ProjectWorkspaceFSError.openObjectFailed(errno)
        }
        if (srcStat.st_mode & S_IFMT) == S_IFLNK {
            throw ProjectWorkspaceFSError.symlinkBlocked(srcName)
        }

        let dstParentComps = Array(dstComps.dropLast())
        let dstParentFD = dstParentComps.isEmpty
            ? dup(rootFD)
            : try openOrCreateDirectoryTree(parentFD: rootFD, components: dstParentComps)
        guard dstParentFD >= 0 else { throw ProjectWorkspaceFSError.openObjectFailed(errno) }
        defer { _ = Darwin.close(dstParentFD) }

        var dstStat = stat()
        if dstName.withCString({ fstatat(dstParentFD, $0, &dstStat, AT_SYMLINK_NOFOLLOW) }) == 0 {
            if (dstStat.st_mode & S_IFMT) == S_IFLNK {
                throw ProjectWorkspaceFSError.symlinkBlocked(dstName)
            }
            if !overwrite {
                throw ProjectWorkspaceFSError.targetAlreadyExists(destinationRelativePath)
            }
            if (dstStat.st_mode & S_IFMT) == S_IFDIR {
                throw ProjectWorkspaceFSError.targetAlreadyExists(destinationRelativePath)
            }
        }

        let renamed = srcName.withCString { srcPtr in
            dstName.withCString { dstPtr in
                renameat(srcParentFD, srcPtr, dstParentFD, dstPtr)
            }
        }
        guard renamed == 0 else {
            throw ProjectWorkspaceFSError.writeFailed(errno)
        }
    }

    public func editFileAtomic(
        rootURL: URL,
        relativePath: String,
        expectedSHA256: String?,
        mode: FileEditMode
    ) throws -> FileEditOutcome {
        lock.lock(); defer { lock.unlock() }
        guard let components = ProjectWorkspaceSecurity.validatedRelativeComponents(relativePath),
              !components.isEmpty else {
            throw ProjectWorkspaceFSError.invalidRelativePath
        }
        let rootFD = try openPinnedRootDirectory(at: rootURL)
        defer { _ = Darwin.close(rootFD) }

        let currentData = try readFileLocked(rootFD: rootFD, components: components, maxBytes: Wave2FileConstants.maxSingleWriteBytes)
        guard !currentData.prefix(8_192).contains(0),
              let originalText = String(data: currentData, encoding: .utf8) else {
            throw ProjectWorkspaceFSError.encodingFailed
        }

        let outcome: FileEditOutcome
        switch FileEditEngine.applyEdit(to: originalText, expectedSHA256: expectedSHA256, mode: mode) {
        case let .success(ok):
            outcome = ok
        case let .failure(err):
            throw ProjectWorkspaceFSError.editFailed(err)
        }

        let updatedData = Data(outcome.updatedText.utf8)
        guard updatedData.count <= Wave2FileConstants.maxSingleWriteBytes else {
            throw ProjectWorkspaceFSError.payloadTooLarge
        }
        try writeFileAtomicLocked(rootFD: rootFD, components: components, data: updatedData, ensureDirectories: false)
        return outcome
    }

    public func searchEntries(
        rootURL: URL,
        relativePath: String = ".",
        pattern: String,
        maxResults: Int = 100,
        maxDepth: Int = 8,
        cursor: String? = nil,
        isDeniedRelativePath: (String) -> Bool = { _ in false }
    ) throws -> FileSearchOutcome {
        lock.lock(); defer { lock.unlock() }
        guard let startComps = ProjectWorkspaceSecurity.validatedRelativeComponents(relativePath) else {
            throw ProjectWorkspaceFSError.invalidRelativePath
        }
        let startIndex: Int
        if let cursor, !cursor.isEmpty {
            guard let parsed = Int(cursor), parsed >= 0 else {
                throw ProjectWorkspaceFSError.invalidRelativePath
            }
            startIndex = parsed
        } else {
            startIndex = 0
        }
        let rootFD = try openPinnedRootDirectory(at: rootURL)
        defer { _ = Darwin.close(rootFD) }

        let startFD = startComps.isEmpty
            ? dup(rootFD)
            : try openExistingDirectoryTreeLocked(rootFD: rootFD, components: startComps)
        guard startFD >= 0 else { throw ProjectWorkspaceFSError.openObjectFailed(errno) }

        var allMatches: [FileSearchMatch] = []
        var walkTruncated = false
        let collectCap = min(2_000, max(maxResults, startIndex + maxResults + 1))
        let startPrefix = startComps.isEmpty ? "" : startComps.joined(separator: "/")

        walkDirectoryLocked(
            dirFD: startFD,
            prefix: startPrefix,
            depth: 0,
            maxDepth: maxDepth,
            shouldStop: { allMatches.count >= collectCap },
            isDeniedRelativePath: isDeniedRelativePath,
            onEntry: { relPath, name, kind, sizeBytes, _ in
                if FileGlobMatcher.matches(relativePath: relPath, filename: name, pattern: pattern) {
                    if allMatches.count < collectCap {
                        allMatches.append(FileSearchMatch(path: relPath, kind: kind, sizeBytes: sizeBytes))
                    } else {
                        walkTruncated = true
                    }
                }
            },
            onTruncated: { walkTruncated = true }
        )
        allMatches.sort { $0.path < $1.path }
        guard startIndex < allMatches.count else {
            return FileSearchOutcome(matches: [], truncated: walkTruncated, nextCursor: nil)
        }
        let endIndex = min(allMatches.count, startIndex + maxResults)
        let page = Array(allMatches[startIndex..<endIndex])
        let hasMore = endIndex < allMatches.count
        let nextCursor = hasMore ? String(endIndex) : nil
        return FileSearchOutcome(matches: page, truncated: walkTruncated || hasMore, nextCursor: nextCursor)
    }

    public func grepEntries(
        rootURL: URL,
        relativePath: String = ".",
        query: String,
        isRegex: Bool = false,
        caseInsensitive: Bool = true,
        filePattern: String? = nil,
        maxMatches: Int = 100,
        maxDepth: Int = 10,
        cursor: String? = nil,
        isDeniedRelativePath: (String) -> Bool = { _ in false },
        isSensitiveData: ([String], Data) -> Bool = { components, data in
            ProjectWorkspaceSecurity.isSensitiveCandidate(components: components, data: data)
        }
    ) throws -> FileGrepOutcome {
        lock.lock(); defer { lock.unlock() }
        guard !query.isEmpty,
              let startComps = ProjectWorkspaceSecurity.validatedRelativeComponents(relativePath) else {
            throw ProjectWorkspaceFSError.invalidRelativePath
        }
        let startIndex: Int
        if let cursor, !cursor.isEmpty {
            guard let parsed = Int(cursor), parsed >= 0 else {
                throw ProjectWorkspaceFSError.invalidRelativePath
            }
            startIndex = parsed
        } else {
            startIndex = 0
        }
        let regex: NSRegularExpression?
        if isRegex {
            let opts: NSRegularExpression.Options = caseInsensitive ? [.caseInsensitive] : []
            guard let compiled = try? NSRegularExpression(pattern: query, options: opts) else {
                throw ProjectWorkspaceFSError.invalidRelativePath
            }
            regex = compiled
        } else {
            regex = nil
        }

        let rootFD = try openPinnedRootDirectory(at: rootURL)
        defer { _ = Darwin.close(rootFD) }

        var allMatches: [FileGrepMatch] = []
        var skippedSensitiveFiles = 0
        var skippedSensitivePaths: [String] = []
        var walkTruncated = false
        let collectCap = min(2_000, max(maxMatches, startIndex + maxMatches + 1))
        let maxInspectFileBytes = 2 * 1_048_576

        func processRegularFile(parentFD: Int32, name: String, relPath: String, sizeBytes: UInt64) {
            guard sizeBytes <= UInt64(maxInspectFileBytes) else { return }
            if let filePattern, !FileGlobMatcher.matches(relativePath: relPath, filename: name, pattern: filePattern) {
                return
            }
            let fd = name.withCString { openat(parentFD, $0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC) }
            guard fd >= 0 else { return }
            defer { _ = Darwin.close(fd) }
            guard let data = Self.readBoundedData(from: fd, maxBytes: maxInspectFileBytes) else { return }
            guard !BinaryContentProbe.looksBinary(data),
                  let text = String(data: data, encoding: .utf8) else {
                return
            }
            let comps = relPath.split(separator: "/").map(String.init)
            if isSensitiveData(comps, data) {
                skippedSensitiveFiles += 1
                if skippedSensitivePaths.count < 200 {
                    skippedSensitivePaths.append(relPath)
                }
                return
            }
            let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
            for (idx, lineSub) in lines.enumerated() {
                if allMatches.count >= collectCap {
                    walkTruncated = true
                    return
                }
                let line = String(lineSub)
                let matched: Bool
                if let regex {
                    let nsRange = NSRange(line.startIndex..<line.endIndex, in: line)
                    matched = regex.firstMatch(in: line, options: [], range: nsRange) != nil
                } else if caseInsensitive {
                    matched = line.range(of: query, options: .caseInsensitive) != nil
                } else {
                    matched = line.contains(query)
                }
                if matched {
                    let preview = line.count > 400 ? String(line.prefix(400)) + "…" : line
                    allMatches.append(FileGrepMatch(path: relPath, lineNumber: idx + 1, linePreview: preview))
                }
            }
        }

        func finalizeOutcome() -> FileGrepOutcome {
            allMatches.sort {
                if $0.path != $1.path { return $0.path < $1.path }
                return $0.lineNumber < $1.lineNumber
            }
            skippedSensitivePaths.sort()
            guard startIndex < allMatches.count else {
                return FileGrepOutcome(
                    matches: [],
                    skippedSensitiveFiles: skippedSensitiveFiles,
                    skippedSensitivePaths: skippedSensitivePaths,
                    truncated: walkTruncated,
                    nextCursor: nil
                )
            }
            let endIndex = min(allMatches.count, startIndex + maxMatches)
            let page = Array(allMatches[startIndex..<endIndex])
            let hasMore = endIndex < allMatches.count
            return FileGrepOutcome(
                matches: page,
                skippedSensitiveFiles: skippedSensitiveFiles,
                skippedSensitivePaths: skippedSensitivePaths,
                truncated: walkTruncated || hasMore,
                nextCursor: hasMore ? String(endIndex) : nil
            )
        }

        // Handle case where relativePath points directly to a single regular file.
        if !startComps.isEmpty, let leaf = startComps.last {
            let parentComps = Array(startComps.dropLast())
            let parentFD = parentComps.isEmpty
                ? dup(rootFD)
                : try openExistingDirectoryTreeLocked(rootFD: rootFD, components: parentComps)
            guard parentFD >= 0 else { throw ProjectWorkspaceFSError.openObjectFailed(errno) }
            var st = stat()
            if leaf.withCString({ fstatat(parentFD, $0, &st, AT_SYMLINK_NOFOLLOW) }) == 0,
               (st.st_mode & S_IFMT) == S_IFREG {
                defer { _ = Darwin.close(parentFD) }
                let relPath = startComps.joined(separator: "/")
                if !isDeniedRelativePath(relPath) {
                    processRegularFile(parentFD: parentFD, name: leaf, relPath: relPath, sizeBytes: UInt64(max(0, st.st_size)))
                }
                return finalizeOutcome()
            }
            _ = Darwin.close(parentFD)
        }

        let startFD = startComps.isEmpty
            ? dup(rootFD)
            : try openExistingDirectoryTreeLocked(rootFD: rootFD, components: startComps)
        guard startFD >= 0 else { throw ProjectWorkspaceFSError.openObjectFailed(errno) }
        let startPrefix = startComps.isEmpty ? "" : startComps.joined(separator: "/")

        walkDirectoryLocked(
            dirFD: startFD,
            prefix: startPrefix,
            depth: 0,
            maxDepth: maxDepth,
            shouldStop: { allMatches.count >= collectCap },
            isDeniedRelativePath: isDeniedRelativePath,
            onEntry: { relPath, name, kind, sizeBytes, parentFD in
                guard kind == "file" else { return }
                processRegularFile(parentFD: parentFD, name: name, relPath: relPath, sizeBytes: sizeBytes)
            },
            onTruncated: { walkTruncated = true }
        )
        return finalizeOutcome()
    }

    // MARK: - Recursive Walk & Low-Level Helpers

    private func walkDirectoryLocked(
        dirFD: Int32,
        prefix: String,
        depth: Int,
        maxDepth: Int,
        shouldStop: () -> Bool,
        isDeniedRelativePath: (String) -> Bool,
        onEntry: (String, String, String, UInt64, Int32) -> Void,
        onTruncated: () -> Void
    ) {
        guard let dirStream = fdopendir(dirFD) else {
            _ = Darwin.close(dirFD)
            return
        }
        defer { closedir(dirStream) }
        let streamFD = dirfd(dirStream)

        while let rawEntry = readdir(dirStream) {
            if shouldStop() {
                onTruncated()
                return
            }
            var entry = rawEntry.pointee
            let nameLen = Int(entry.d_namlen)
            let name = withUnsafePointer(to: &entry.d_name) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: nameLen + 1) { String(cString: $0) }
            }
            if name == "." || name == ".." || name == ".DS_Store" || name.hasPrefix(".shermanst-tmp-") {
                continue
            }
            let relPath = prefix.isEmpty ? name : "\(prefix)/\(name)"
            if isDeniedRelativePath(relPath) {
                continue
            }

            var st = stat()
            guard name.withCString({ fstatat(streamFD, $0, &st, AT_SYMLINK_NOFOLLOW) }) == 0 else {
                continue
            }
            let ftype = st.st_mode & S_IFMT
            // Strict O_NOFOLLOW posture: never traverse or report symlinks.
            guard ftype == S_IFREG || ftype == S_IFDIR else {
                continue
            }
            let kind = (ftype == S_IFDIR) ? "directory" : "file"
            let size = (ftype == S_IFREG) ? UInt64(max(0, st.st_size)) : 0
            onEntry(relPath, name, kind, size, streamFD)

            if ftype == S_IFDIR && depth < maxDepth && !shouldStop() {
                let subFD = name.withCString { openat(streamFD, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
                if subFD >= 0 {
                    walkDirectoryLocked(
                        dirFD: subFD,
                        prefix: relPath,
                        depth: depth + 1,
                        maxDepth: maxDepth,
                        shouldStop: shouldStop,
                        isDeniedRelativePath: isDeniedRelativePath,
                        onEntry: onEntry,
                        onTruncated: onTruncated
                    )
                }
            }
        }
    }

    private static func makeStat(from st: stat, sha256: String?) -> DescriptorFileStat {
        let ftype = st.st_mode & S_IFMT
        let kind: String
        switch ftype {
        case S_IFREG: kind = "file"
        case S_IFDIR: kind = "directory"
        case S_IFLNK: kind = "symlink"
        default: kind = "other"
        }
        let modDate = Date(
            timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec) + (TimeInterval(st.st_mtimespec.tv_nsec) / 1_000_000_000.0)
        )
        let octal = String(format: "%04o", st.st_mode & 0o7777)
        let size = (ftype == S_IFREG) ? UInt64(max(0, st.st_size)) : 0
        return DescriptorFileStat(
            exists: true,
            kind: kind,
            sizeBytes: size,
            modifiedAt: modDate,
            permissionsOctal: octal,
            sha256: sha256
        )
    }

    private static func readBoundedData(from fd: Int32, maxBytes: Int) -> Data? {
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if n == 0 { break }
            if result.count + n > maxBytes { return nil }
            result.append(contentsOf: buffer.prefix(n))
        }
        return result
    }

    private static func streamSHA256Hex(from fd: Int32) -> String? {
        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if n == 0 { break }
            hasher.update(data: buffer.prefix(n))
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func writeData(_ data: Data, to fd: Int32) -> Bool {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return data.isEmpty }
            var offset = 0
            while offset < raw.count {
                let n = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                guard n > 0 else { return false }
                offset += n
            }
            return true
        }
    }
}
