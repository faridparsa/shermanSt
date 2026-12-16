import Darwin
import Foundation

/// Owns one private per-operation temporary directory. Cleanup is deliberately
/// non-recursive: a command-created nonempty directory is left in place and
/// reported as deferred rather than traversed or deleted.
final class TerminalTemporaryDirectory: @unchecked Sendable {
    enum CleanupResult: Equatable {
        case removed
        case alreadyAbsent
        case deferredNonEmpty
        case deferredDescendantLifetimeUnknown
        case deferredTerminationUnknown
        case failed(Int32)
    }

    enum CreationError: Error {
        case invalidTemporaryRoot
        case createFailed(Int32)
        case openFailed(Int32)
        case verificationFailed
    }

    let path: String
    var identityFingerprint: String { "\(device):\(inode):\(path)" }
    private var parentDescriptor: Int32
    private var directoryDescriptor: Int32
    private let leafName: String
    private let device: dev_t
    private let inode: ino_t
    private let lock = NSLock()
    private enum SpawnDisposition {
        case notAttempted
        case attempted
        case failedWithoutChild
        case childCreated
    }
    private var spawnDisposition = SpawnDisposition.notAttempted
    private var didCleanup = false
    private var wasPreservedForUncertainTermination = false
    private var wasPreservedForUnknownDescendantLifetime = false

    init(fileManager: FileManager = .default) throws {
        let suppliedRoot = fileManager.temporaryDirectory.path
        var resolved = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard suppliedRoot.withCString({ realpath($0, &resolved) }) != nil else {
            throw CreationError.invalidTemporaryRoot
        }
        let terminator = resolved.firstIndex(of: 0) ?? resolved.endIndex
        let rootBytes = resolved[..<terminator].map { UInt8(bitPattern: $0) }
        let rootPath = String(decoding: rootBytes, as: UTF8.self)
        let parent = rootPath.withCString {
            open($0, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        }
        guard parent >= 0 else { throw CreationError.openFailed(errno) }

        var parentInfo = stat()
        guard fstat(parent, &parentInfo) == 0,
              (parentInfo.st_mode & S_IFMT) == S_IFDIR,
              parentInfo.st_uid == geteuid(),
              (parentInfo.st_mode & 0o077) == 0 else {
            close(parent)
            throw CreationError.invalidTemporaryRoot
        }

        let parentPathMatches: Bool
        do {
            let parentMetadata = try ReadOnlyDescriptorRoot.readMetadata(from: parent)
            let descriptorPath = try TerminalDescriptorPath.canonicalPath(
                descriptor: parent,
                expectedMetadata: parentMetadata
            )
            parentPathMatches = descriptorPath == rootPath
        } catch {
            parentPathMatches = false
        }
        guard parentPathMatches else {
            close(parent)
            throw CreationError.invalidTemporaryRoot
        }

        let leaf = "shermanst-terminal-" + UUID().uuidString.lowercased()
        let made = leaf.withCString { mkdirat(parent, $0, mode_t(0o700)) }
        guard made == 0 else {
            let code = errno
            close(parent)
            throw CreationError.createFailed(code)
        }

        let child = leaf.withCString {
            openat(parent, $0, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        }
        guard child >= 0 else {
            let code = errno
            // Leave the newly created empty directory in place rather than
            // unlinking a pathname that could have been replaced after mkdirat.
            close(parent)
            throw CreationError.openFailed(code)
        }

        var childInfo = stat()
        var namedInfo = stat()
        let descriptorValid = fstat(child, &childInfo) == 0 &&
            (childInfo.st_mode & S_IFMT) == S_IFDIR &&
            childInfo.st_uid == geteuid() &&
            (childInfo.st_mode & 0o777) == 0o700
        let nameValid = descriptorValid && leaf.withCString {
            fstatat(parent, $0, &namedInfo, AT_SYMLINK_NOFOLLOW) == 0
        } && namedInfo.st_dev == childInfo.st_dev && namedInfo.st_ino == childInfo.st_ino

        guard descriptorValid, nameValid else {
            // Verification failure is fail-closed; do not unlink by name because
            // the directory entry may no longer refer to the object just opened.
            close(child)
            close(parent)
            throw CreationError.verificationFailed
        }

        self.path = rootPath + "/" + leaf
        self.parentDescriptor = parent
        self.directoryDescriptor = child
        self.leafName = leaf
        self.device = childInfo.st_dev
        self.inode = childInfo.st_ino
    }

    enum ValidationError: Error {
        case alreadyCleaned
        case descriptorMismatch
        case invalidPermissions
        case parentPathChanged
        case nameMissing(Int32)
        case nameReplaced
    }

    /// Revalidates the exact TMPDIR pathname against its retained parent and
    /// child descriptors immediately before it is placed in child envp.
    func validatedPath() throws -> String {
        lock.lock()
        defer { lock.unlock() }
        guard !didCleanup else { throw ValidationError.alreadyCleaned }

        var descriptorInfo = stat()
        guard fstat(directoryDescriptor, &descriptorInfo) == 0,
              descriptorInfo.st_dev == device,
              descriptorInfo.st_ino == inode,
              (descriptorInfo.st_mode & S_IFMT) == S_IFDIR else {
            throw ValidationError.descriptorMismatch
        }
        guard descriptorInfo.st_uid == geteuid(),
              (descriptorInfo.st_mode & 0o777) == 0o700 else {
            throw ValidationError.invalidPermissions
        }

        let parentMetadata = try ReadOnlyDescriptorRoot.readMetadata(from: parentDescriptor)
        let currentParentPath = try TerminalDescriptorPath.canonicalPath(
            descriptor: parentDescriptor,
            expectedMetadata: parentMetadata
        )
        guard currentParentPath + "/" + leafName == path else {
            throw ValidationError.parentPathChanged
        }

        var namedInfo = stat()
        let nameStatus = leafName.withCString {
            fstatat(parentDescriptor, $0, &namedInfo, AT_SYMLINK_NOFOLLOW)
        }
        guard nameStatus == 0 else { throw ValidationError.nameMissing(errno) }
        guard namedInfo.st_dev == device,
              namedInfo.st_ino == inode,
              (namedInfo.st_mode & S_IFMT) == S_IFDIR else {
            throw ValidationError.nameReplaced
        }
        return path
    }

    /// Records that the coordinator is about to invoke a process driver.
    /// From this point, ordinary pre-spawn cleanup is no longer permitted.
    func markSpawnAttempted() {
        lock.lock()
        defer { lock.unlock() }
        guard case .notAttempted = spawnDisposition else { return }
        spawnDisposition = .attempted
    }

    /// Records a successfully created direct child. Cleanup is permanently
    /// prohibited for this directory, regardless of later process observations.
    func markChildCreated() {
        lock.lock()
        defer { lock.unlock() }
        guard case .attempted = spawnDisposition else { return }
        spawnDisposition = .childCreated
    }

    /// Removes only the original, still-empty directory before any spawn
    /// attempt. Never recursively deletes command output or follows a replacement.
    func cleanupBeforeSpawn() -> CleanupResult {
        lock.lock()
        defer { lock.unlock() }
        guard case .notAttempted = spawnDisposition else { return .failed(EBUSY) }
        return cleanupLocked()
    }

    /// Removes the original, still-empty directory only after the driver has
    /// returned an explicit spawn failure, which guarantees no child was created.
    func cleanupAfterConfirmedSpawnFailure() -> CleanupResult {
        lock.lock()
        defer { lock.unlock() }
        guard case .attempted = spawnDisposition else { return .failed(EBUSY) }
        spawnDisposition = .failedWithoutChild
        return cleanupLocked()
    }

    private func cleanupLocked() -> CleanupResult {
        guard !didCleanup else {
            if wasPreservedForUnknownDescendantLifetime { return .deferredDescendantLifetimeUnknown }
            return wasPreservedForUncertainTermination ? .deferredTerminationUnknown : .alreadyAbsent
        }

        var descriptorInfo = stat()
        let descriptorStatus = fstat(directoryDescriptor, &descriptorInfo)
        guard descriptorStatus == 0,
              descriptorInfo.st_dev == device,
              descriptorInfo.st_ino == inode else {
            let code = descriptorStatus == 0 ? ESTALE : errno
            didCleanup = true
            closeDescriptors()
            return .failed(code)
        }

        var namedInfo = stat()
        let nameExists = leafName.withCString {
            fstatat(parentDescriptor, $0, &namedInfo, AT_SYMLINK_NOFOLLOW)
        }
        if nameExists != 0 {
            let code = errno
            didCleanup = true
            closeDescriptors()
            return code == ENOENT ? .alreadyAbsent : .failed(code)
        }
        guard namedInfo.st_dev == device, namedInfo.st_ino == inode,
              (namedInfo.st_mode & S_IFMT) == S_IFDIR else {
            didCleanup = true
            closeDescriptors()
            return .failed(ESTALE)
        }

        let removed = leafName.withCString {
            unlinkat(parentDescriptor, $0, AT_REMOVEDIR)
        }
        if removed == 0 {
            didCleanup = true
            closeDescriptors()
            return .removed
        }
        let code = errno
        if code == ENOTEMPTY || code == EEXIST {
            return .deferredNonEmpty
        }
        didCleanup = true
        closeDescriptors()
        return code == ENOENT ? .alreadyAbsent : .failed(code)
    }

    /// Preserves TMPDIR after a direct command completes when arbitrary
    /// descendants may have escaped the tracked process group and closed pipes.
    /// There is no supported proof here that all descendants have stopped.
    func preserveAfterUnknownDescendantLifetime() -> CleanupResult {
        lock.lock()
        defer { lock.unlock() }
        guard !didCleanup else {
            return wasPreservedForUnknownDescendantLifetime ? .deferredDescendantLifetimeUnknown : .alreadyAbsent
        }
        didCleanup = true
        wasPreservedForUnknownDescendantLifetime = true
        closeDescriptors()
        return .deferredDescendantLifetimeUnknown
    }

    /// Explicitly preserves the directory when a future supervisor cannot
    /// establish that the operation's process tree is no longer using it.
    /// This is intentionally distinct from nonempty cleanup deferral: even an
    /// empty directory remains on disk when termination is uncertain.
    func preserveAfterUncertainTermination() -> CleanupResult {
        lock.lock()
        defer { lock.unlock() }
        guard !didCleanup else { return .alreadyAbsent }
        didCleanup = true
        wasPreservedForUncertainTermination = true
        closeDescriptors()
        return .deferredTerminationUnknown
    }

    deinit {
        // Dropping the owner is never evidence that a spawned command or an
        // escaped descendant has stopped using TMPDIR. Release descriptors,
        // but leave the directory in place unless an explicit, proven-safe
        // lifecycle path already removed it.
        closeDescriptors()
    }

    private func closeDescriptors() {
        if directoryDescriptor >= 0 {
            close(directoryDescriptor)
            directoryDescriptor = -1
        }
        if parentDescriptor >= 0 {
            close(parentDescriptor)
            parentDescriptor = -1
        }
    }
}

#if DEBUG
func runTerminalTemporaryDirectoryChecks() -> String {
    var passed = 0
    var failures: [String] = []
    func check(_ condition: Bool, _ name: String) {
        if condition { passed += 1 } else { failures.append(name) }
    }

    do {
        let empty = try TerminalTemporaryDirectory()
        var info = stat()
        let status = empty.path.withCString { lstat($0, &info) }
        check(status == 0 && (info.st_mode & S_IFMT) == S_IFDIR, "created path is a directory")
        check(info.st_uid == geteuid() && (info.st_mode & 0o077) == 0, "directory is owned by current user and mode 0700")
        check(empty.cleanupBeforeSpawn() == .removed, "empty directory is removed")
        check(empty.cleanupBeforeSpawn() == .alreadyAbsent, "cleanup is idempotent")
        check(lstat(empty.path, &info) != 0 && errno == ENOENT, "removed directory is absent")

        let occupied = try TerminalTemporaryDirectory()
        let childPath = occupied.path + "/command-output"
        check(FileManager.default.createFile(atPath: childPath, contents: Data("fixture".utf8)),
              "synthetic command output is created")
        check(occupied.cleanupBeforeSpawn() == .deferredNonEmpty, "nonempty directory cleanup is deferred")
        check(FileManager.default.fileExists(atPath: childPath), "deferred cleanup preserves command-created content")
        try FileManager.default.removeItem(atPath: childPath)
        check(occupied.cleanupBeforeSpawn() == .removed, "empty directory can be cleaned after content is removed")

        let attempted = try TerminalTemporaryDirectory()
        attempted.markSpawnAttempted()
        check(attempted.cleanupBeforeSpawn() == .failed(EBUSY),
              "ordinary cleanup is rejected after a spawn attempt")
        check(attempted.cleanupAfterConfirmedSpawnFailure() == .removed,
              "only an explicit no-child spawn failure permits cleanup")

        let childCreated = try TerminalTemporaryDirectory()
        childCreated.markSpawnAttempted()
        childCreated.markChildCreated()
        check(childCreated.cleanupAfterConfirmedSpawnFailure() == .failed(EBUSY),
              "spawn-failure cleanup is rejected after a child was created")
        check(childCreated.cleanupBeforeSpawn() == .failed(EBUSY),
              "pre-spawn cleanup is also rejected after a child was created")
        check(FileManager.default.fileExists(atPath: childCreated.path),
              "TMPDIR remains present after a child was created")
        _ = childCreated.preserveAfterUnknownDescendantLifetime()
        try FileManager.default.removeItem(atPath: childCreated.path)

        let uncertain = try TerminalTemporaryDirectory()
        check(uncertain.preserveAfterUncertainTermination() == .deferredTerminationUnknown,
              "uncertain termination explicitly defers cleanup")
        check(FileManager.default.fileExists(atPath: uncertain.path),
              "empty TMPDIR is preserved when termination is uncertain")
        check(uncertain.cleanupBeforeSpawn() == .deferredTerminationUnknown,
              "preserved TMPDIR remains deferred on later cleanup attempts")
        try FileManager.default.removeItem(atPath: uncertain.path)

        var abandonedPath: String?
        do {
            let abandoned = try TerminalTemporaryDirectory()
            abandonedPath = abandoned.path
        }
        if let abandonedPath {
            var abandonedInfo = stat()
            let abandonedStatus = abandonedPath.withCString { lstat($0, &abandonedInfo) }
            check(abandonedStatus == 0 &&
                  (abandonedInfo.st_mode & S_IFMT) == S_IFDIR &&
                  (abandonedInfo.st_mode & 0o777) == 0o700,
                  "deinitialization preserves an unclassified TMPDIR")
            try FileManager.default.removeItem(atPath: abandonedPath)
            check(lstat(abandonedPath, &abandonedInfo) != 0 && errno == ENOENT,
                  "unclassified TMPDIR can be explicitly removed by its fixture owner")
        } else {
            check(false, "deinitialization fixture directory was created")
            check(false, "unclassified TMPDIR can be explicitly removed by its fixture owner")
        }

        let replaced = try TerminalTemporaryDirectory()
        let displacedPath = replaced.path + ".displaced"
        let renameStatus = replaced.path.withCString { source in
            displacedPath.withCString { destination in rename(source, destination) }
        }
        check(renameStatus == 0, "pinned directory can be displaced in the replacement fixture")
        try FileManager.default.createDirectory(atPath: replaced.path, withIntermediateDirectories: false)
        do {
            _ = try replaced.validatedPath()
            check(false, "TMPDIR validation rejects a path replaced with a different directory identity")
        } catch {
            check(true, "TMPDIR validation rejects a path replaced with a different directory identity")
        }
        check(replaced.cleanupBeforeSpawn() == .failed(ESTALE), "cleanup rejects a path replaced with a different directory identity")
        check(FileManager.default.fileExists(atPath: replaced.path), "replacement directory is not removed")
        try FileManager.default.removeItem(atPath: replaced.path)
        try FileManager.default.removeItem(atPath: displacedPath)
    } catch {
        failures.append("temporary directory fixture creation failed: \(error)")
    }

    return failures.isEmpty
        ? "PASS: \(passed) Terminal temporary-directory checks"
        : "FAIL: \(passed) passed; " + failures.joined(separator: "; ")
}
#endif
