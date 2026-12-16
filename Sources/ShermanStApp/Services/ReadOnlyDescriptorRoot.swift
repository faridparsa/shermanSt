import Darwin
import Foundation
import ShermanStCore

extension ReadOnlyDescriptorRoot: CanonicalRootDescriptor {
    var identityFingerprint: String {
        let identity = metadata.identity
        return "\(identity.deviceNumber):\(identity.fileNumber):\(identity.creationTimeNanoseconds):\(metadata.filesystemDevice)"
    }
}

extension OpenedReadOnlyObject: CanonicalReadDescriptor {
    var fileDescriptor: Int32 { descriptor }

    var rootIdentityFingerprint: String { rootIdentity }

    var identityFingerprint: String {
        let identity = metadata.identity
        return "\(identity.deviceNumber):\(identity.fileNumber):\(identity.creationTimeNanoseconds):\(metadata.filesystemDevice)"
    }
}

enum ReadOnlyObjectKind: Equatable, Sendable {
    case regularFile
    case directory
}

struct ReadOnlyObjectMetadata: Equatable, Sendable {
    let identity: FileObjectIdentity
    let kind: ReadOnlyObjectKind
    let size: UInt64
    let modifiedTimeNanoseconds: Int64
    let changeTimeNanoseconds: Int64
    let linkCount: UInt64
    let filesystemDevice: UInt64
}

private struct ReadOnlyFilesystemIdentity: Equatable {
    let first: Int32
    let second: Int32

    init(_ value: fsid_t) {
        first = value.val.0
        second = value.val.1
    }
}

enum ReadOnlyDescriptorResolverError: Error, Equatable {
    case invalidRootPath
    case invalidPathComponents
    case openRootFailed(Int32)
    case openObjectFailed(Int32)
    case metadataFailed(Int32)
    case unsupportedObjectKind
    case expectedKindMismatch
    case filesystemChanged
    case invalidMetadata
}

/// Owns a read-only descriptor for one opened regular file or directory.
/// It deliberately exposes no mutation methods.
final class OpenedReadOnlyObject: @unchecked Sendable {
    let metadata: ReadOnlyObjectMetadata
    let descriptor: Int32
    fileprivate let rootIdentity: String
    private let rootDescriptor: ReadOnlyDescriptorRoot

    fileprivate init(
        descriptor: Int32,
        metadata: ReadOnlyObjectMetadata,
        rootDescriptor: ReadOnlyDescriptorRoot
    ) {
        self.descriptor = descriptor
        self.metadata = metadata
        self.rootDescriptor = rootDescriptor
        self.rootIdentity = rootDescriptor.identityFingerprint
    }

    func isOpenedUnder(_ root: ReadOnlyDescriptorRoot) -> Bool {
        rootDescriptor === root
    }

    func currentMetadata() throws -> ReadOnlyObjectMetadata {
        try ReadOnlyDescriptorRoot.readMetadata(from: descriptor)
    }

    deinit {
        Darwin.close(descriptor)
    }
}

/// A descriptor-anchored root. The caller must obtain the root path from a
/// separately validated local root registry; this type does not decide which
/// paths are allowed roots or whether a mounted volume is eligible.
final class ReadOnlyDescriptorRoot: @unchecked Sendable {
    private let descriptor: Int32
    private let filesystemIdentity: ReadOnlyFilesystemIdentity
    let metadata: ReadOnlyObjectMetadata

    private init(
        descriptor: Int32,
        filesystemIdentity: ReadOnlyFilesystemIdentity,
        metadata: ReadOnlyObjectMetadata
    ) {
        self.descriptor = descriptor
        self.filesystemIdentity = filesystemIdentity
        self.metadata = metadata
    }

    deinit {
        Darwin.close(descriptor)
    }

    /// Opens a trusted, already-validated absolute root without following any
    /// symlink in the root path. The descriptor pins subsequent resolution to
    /// this directory object rather than re-resolving its pathname.
    static func openRoot(at absolutePath: String) throws -> ReadOnlyDescriptorRoot {
        guard absolutePath.hasPrefix("/"),
              !absolutePath.isEmpty,
              !absolutePath.unicodeScalars.contains(where: { $0.value == 0 }),
              !absolutePath.split(separator: "/", omittingEmptySubsequences: true).isEmpty,
              absolutePath.split(separator: "/", omittingEmptySubsequences: true)
                .allSatisfy({ $0 != "." && $0 != ".." }) else {
            throw ReadOnlyDescriptorResolverError.invalidRootPath
        }

        let flags = O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY
        let rootFD = absolutePath.withCString { Darwin.open($0, flags) }
        guard rootFD >= 0 else {
            throw ReadOnlyDescriptorResolverError.openRootFailed(errno)
        }

        do {
            let rootMetadata = try Self.readMetadata(from: rootFD)
            guard rootMetadata.kind == .directory else {
                throw ReadOnlyDescriptorResolverError.expectedKindMismatch
            }

            var filesystem = statfs()
            guard fstatfs(rootFD, &filesystem) == 0 else {
                throw ReadOnlyDescriptorResolverError.metadataFailed(errno)
            }

            return ReadOnlyDescriptorRoot(
                descriptor: rootFD,
                filesystemIdentity: ReadOnlyFilesystemIdentity(filesystem.f_fsid),
                metadata: rootMetadata
            )
        } catch {
            Darwin.close(rootFD)
            throw error
        }
    }

    /// Returns the canonical pathname for a still-pinned directory descriptor.
    /// The returned path is re-opened and identity-compared before it is exposed.
    func terminalCanonicalPath() throws -> String {
        try TerminalDescriptorPath.canonicalPath(
            descriptor: descriptor,
            expectedMetadata: metadata
        )
    }

    func isOwnedByCurrentUser() -> Bool {
        var information = stat()
        return fstat(descriptor, &information) == 0 && information.st_uid == getuid()
    }

    /// Re-checks mount metadata from the already-open root descriptor so a
    /// path replacement between getfsstat and open cannot pair a stale mount
    /// record with a different descriptor.
    func matchesMountedFilesystem(
        first: Int32,
        second: Int32,
        mountPath: String,
        source: String,
        filesystemType: String
    ) -> Bool {
        var value = statfs()
        guard fstatfs(descriptor, &value) == 0 else { return false }
        return Self.mountedFilesystemMetadataMatches(
            actualFilesystemID: MountedFilesystemID(value.f_fsid),
            actualMountPath: Self.stringFromFixedCString(value.f_mntonname),
            actualSource: Self.stringFromFixedCString(value.f_mntfromname),
            actualFilesystemType: Self.stringFromFixedCString(value.f_fstypename),
            expectedFilesystemID: MountedFilesystemID(first: first, second: second),
            expectedMountPath: mountPath,
            expectedSource: source,
            expectedFilesystemType: filesystemType
        )
    }

    static func mountedFilesystemMetadataMatches(
        actualFilesystemID: MountedFilesystemID,
        actualMountPath: String,
        actualSource: String,
        actualFilesystemType: String,
        expectedFilesystemID: MountedFilesystemID,
        expectedMountPath: String,
        expectedSource: String,
        expectedFilesystemType: String
    ) -> Bool {
        actualFilesystemID == expectedFilesystemID &&
            actualMountPath == expectedMountPath &&
            actualSource == expectedSource &&
            actualFilesystemType == expectedFilesystemType
    }

    /// Reads the mounted volume UUID from the root descriptor, not by resolving
    /// the mount path again. Some network filesystems may not expose this value.
    func volumeUUID() -> String? {
        var attributes = attrlist()
        attributes.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attributes.volattr = attrgroup_t(UInt32(truncatingIfNeeded: ATTR_VOL_INFO) | UInt32(truncatingIfNeeded: ATTR_VOL_UUID))
        var buffer = [UInt8](repeating: 0, count: 128)
        let result = buffer.withUnsafeMutableBytes { bytes in
            fgetattrlist(descriptor, &attributes, bytes.baseAddress, bytes.count, 0)
        }
        guard result == 0 else { return nil }
        let length = buffer.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        guard length >= 20 else { return nil }
        return buffer.withUnsafeBufferPointer { bytes in
            guard let base = bytes.baseAddress else { return nil }
            return NSUUID(uuidBytes: base.advanced(by: 4)).uuidString.lowercased()
        }
    }

    private static func stringFromFixedCString<T>(_ value: T) -> String {
        withUnsafeBytes(of: value) { bytes in
            let characters = bytes.bindMemory(to: CChar.self)
            let end = characters.firstIndex(of: 0) ?? characters.endIndex
            return String(decoding: characters[..<end].map { UInt8(bitPattern: $0) }, as: UTF8.self)
        }
    }

    /// Creates a fresh read-only directory description for the pinned root.
    /// `openat(rootFD, ".")` stays anchored to the already-validated object.
    func openRootDirectory() throws -> OpenedReadOnlyObject {
        let directoryFD = Darwin.openat(descriptor, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard directoryFD >= 0 else {
            throw ReadOnlyDescriptorResolverError.openObjectFailed(errno)
        }
        do {
            let value = try Self.readMetadata(from: directoryFD)
            guard value.identity == metadata.identity,
                  value.kind == .directory,
                  value.filesystemDevice == metadata.filesystemDevice else {
                throw ReadOnlyDescriptorResolverError.filesystemChanged
            }
            return OpenedReadOnlyObject(descriptor: directoryFD, metadata: value, rootDescriptor: self)
        } catch {
            Darwin.close(directoryFD)
            throw error
        }
    }

    /// Opens a descendant directory for getattrlistbulk. O_RDONLY is required
    /// for directory enumeration; no file-content reads are performed.
    func openDirectory(pathComponents: [String]) throws -> OpenedReadOnlyObject {
        guard !pathComponents.isEmpty,
              pathComponents.allSatisfy(Self.isCanonicalComponent) else {
            throw ReadOnlyDescriptorResolverError.invalidPathComponents
        }
        let relativePath = pathComponents.joined(separator: "/")
        let flags = O_RDONLY | O_DIRECTORY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH
        let directoryFD = relativePath.withCString { openat(descriptor, $0, flags) }
        guard directoryFD >= 0 else {
            throw ReadOnlyDescriptorResolverError.openObjectFailed(errno)
        }
        do {
            let value = try Self.readMetadata(from: directoryFD)
            guard value.kind == .directory,
                  value.filesystemDevice == metadata.filesystemDevice else {
                throw ReadOnlyDescriptorResolverError.filesystemChanged
            }
            var filesystem = statfs()
            guard fstatfs(directoryFD, &filesystem) == 0 else {
                throw ReadOnlyDescriptorResolverError.metadataFailed(errno)
            }
            guard ReadOnlyFilesystemIdentity(filesystem.f_fsid) == filesystemIdentity else {
                throw ReadOnlyDescriptorResolverError.filesystemChanged
            }
            return OpenedReadOnlyObject(descriptor: directoryFD, metadata: value, rootDescriptor: self)
        } catch {
            Darwin.close(directoryFD)
            throw error
        }
    }

    /// Opens a regular file for a future authority-gated protected read.
    /// This method only creates a pinned O_RDONLY descriptor and returns
    /// metadata; it does not call pread or disclose file contents. O_NONBLOCK
    /// prevents a path replaced by a FIFO from stalling the resolver.
    func openRegularFileForProtectedRead(
        pathComponents: [String]
    ) throws -> OpenedReadOnlyObject {
        guard !pathComponents.isEmpty,
              pathComponents.allSatisfy(Self.isCanonicalComponent) else {
            throw ReadOnlyDescriptorResolverError.invalidPathComponents
        }

        let relativePath = pathComponents.joined(separator: "/")
        let probeFlags = O_EVTONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH
        let probeFD = relativePath.withCString { openat(descriptor, $0, probeFlags) }
        guard probeFD >= 0 else {
            throw ReadOnlyDescriptorResolverError.openObjectFailed(errno)
        }
        defer { Darwin.close(probeFD) }

        let probeMetadata = try Self.readMetadata(from: probeFD)
        guard probeMetadata.kind == .regularFile,
              probeMetadata.filesystemDevice == metadata.filesystemDevice,
              probeMetadata.linkCount > 0 else {
            throw ReadOnlyDescriptorResolverError.expectedKindMismatch
        }

        let readFlags = O_RDONLY | O_NONBLOCK | O_NOCTTY | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH
        let fileFD = relativePath.withCString { openat(descriptor, $0, readFlags) }
        guard fileFD >= 0 else {
            throw ReadOnlyDescriptorResolverError.openObjectFailed(errno)
        }

        do {
            let fileMetadata = try Self.readMetadata(from: fileFD)
            guard fileMetadata == probeMetadata,
                  fileMetadata.kind == .regularFile,
                  fileMetadata.filesystemDevice == metadata.filesystemDevice,
                  fileMetadata.linkCount > 0 else {
                throw ReadOnlyDescriptorResolverError.expectedKindMismatch
            }

            var filesystem = statfs()
            guard fstatfs(fileFD, &filesystem) == 0 else {
                throw ReadOnlyDescriptorResolverError.metadataFailed(errno)
            }
            guard ReadOnlyFilesystemIdentity(filesystem.f_fsid) == filesystemIdentity else {
                throw ReadOnlyDescriptorResolverError.filesystemChanged
            }

            return OpenedReadOnlyObject(
                descriptor: fileFD,
                metadata: fileMetadata,
                rootDescriptor: self
            )
        } catch {
            Darwin.close(fileFD)
            throw error
        }
    }

    /// Opens a regular file or directory relative to the root descriptor.
    /// Every component is resolved with whole-path no-follow and beneath-root
    /// flags; metadata is then taken from the opened descriptor, not the path.
    func openObject(
        pathComponents: [String],
        expectedKind: ReadOnlyObjectKind? = nil
    ) throws -> OpenedReadOnlyObject {
        guard !pathComponents.isEmpty,
              pathComponents.allSatisfy(Self.isCanonicalComponent) else {
            throw ReadOnlyDescriptorResolverError.invalidPathComponents
        }

        let relativePath = pathComponents.joined(separator: "/")
        // Event-only avoids reading file contents; nonblocking prevents a FIFO
        // replacement from stalling the caller before its type can be rejected.
        var flags = O_EVTONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH
        if expectedKind == .directory {
            flags |= O_DIRECTORY
        }

        let objectFD = relativePath.withCString {
            openat(descriptor, $0, flags)
        }
        guard objectFD >= 0 else {
            throw ReadOnlyDescriptorResolverError.openObjectFailed(errno)
        }

        do {
            let objectMetadata = try Self.readMetadata(from: objectFD)
            guard objectMetadata.filesystemDevice == metadata.filesystemDevice else {
                throw ReadOnlyDescriptorResolverError.filesystemChanged
            }

            var filesystem = statfs()
            guard fstatfs(objectFD, &filesystem) == 0 else {
                throw ReadOnlyDescriptorResolverError.metadataFailed(errno)
            }
            guard ReadOnlyFilesystemIdentity(filesystem.f_fsid) == filesystemIdentity else {
                throw ReadOnlyDescriptorResolverError.filesystemChanged
            }

            if let expectedKind, objectMetadata.kind != expectedKind {
                throw ReadOnlyDescriptorResolverError.expectedKindMismatch
            }

            return OpenedReadOnlyObject(descriptor: objectFD, metadata: objectMetadata, rootDescriptor: self)
        } catch {
            Darwin.close(objectFD)
            throw error
        }
    }

    private static func isCanonicalComponent(_ component: String) -> Bool {
        !component.isEmpty &&
        component != "." &&
        component != ".." &&
        !component.contains("/") &&
        !component.unicodeScalars.contains(where: { $0.value == 0 })
    }

    static func readMetadata(from descriptor: Int32) throws -> ReadOnlyObjectMetadata {
        var value = stat()
        guard fstat(descriptor, &value) == 0 else {
            throw ReadOnlyDescriptorResolverError.metadataFailed(errno)
        }

        let kind: ReadOnlyObjectKind
        switch value.st_mode & S_IFMT {
        case S_IFREG:
            kind = .regularFile
        case S_IFDIR:
            kind = .directory
        default:
            throw ReadOnlyDescriptorResolverError.unsupportedObjectKind
        }

        guard value.st_size >= 0, value.st_nlink > 0 else {
            throw ReadOnlyDescriptorResolverError.invalidMetadata
        }

        let identity = FileObjectIdentity(
            deviceNumber: UInt64(truncatingIfNeeded: value.st_dev),
            fileNumber: UInt64(truncatingIfNeeded: value.st_ino),
            creationTimeNanoseconds: try nanoseconds(value.st_birthtimespec)
        )
        guard identity.isValid else {
            throw ReadOnlyDescriptorResolverError.invalidMetadata
        }

        return ReadOnlyObjectMetadata(
            identity: identity,
            kind: kind,
            size: UInt64(value.st_size),
            modifiedTimeNanoseconds: try nanoseconds(value.st_mtimespec),
            changeTimeNanoseconds: try nanoseconds(value.st_ctimespec),
            linkCount: UInt64(value.st_nlink),
            filesystemDevice: UInt64(truncatingIfNeeded: value.st_dev)
        )
    }

    private static func nanoseconds(_ value: timespec) throws -> Int64 {
        let seconds = Int64(value.tv_sec)
        let nanos = Int64(value.tv_nsec)
        guard (0..<1_000_000_000).contains(nanos) else {
            throw ReadOnlyDescriptorResolverError.invalidMetadata
        }
        let (base, overflow) = seconds.multipliedReportingOverflow(by: 1_000_000_000)
        let (result, additionOverflow) = base.addingReportingOverflow(nanos)
        guard !overflow, !additionOverflow else {
            throw ReadOnlyDescriptorResolverError.invalidMetadata
        }
        return result
    }
}
