import Darwin
import Foundation
import ShermanStCore

@_silgen_name("fcntl")
private func terminalFcntlGetPath(
    _ descriptor: Int32,
    _ command: Int32,
    _ pathBuffer: UnsafeMutablePointer<CChar>
) -> Int32

enum TerminalDirectoryContextError: Error, Equatable {
    case homeRootRequired
    case homeRootNotOwned
    case workingDirectoryOutsideHome
    case invalidDescriptorPath
}

/// Retains descriptor-backed HOME and working-directory objects while exposing
/// the verified canonical paths required by the child environment contract.
/// The working directory is resolved only beneath the validated home root.
struct TerminalDirectoryContext: Sendable {
    let homeRoot: ValidatedOperationRoot
    let workingDirectory: OpenedReadOnlyObject
    let homeDirectoryPath: String
    let workingDirectoryPath: String

    init(
        homeRoot: ValidatedOperationRoot,
        workingDirectoryComponents: [String] = []
    ) throws {
        guard case let .home(identity) = homeRoot.key,
              identity == homeRoot.identity else {
            throw TerminalDirectoryContextError.homeRootRequired
        }
        guard homeRoot.descriptorRoot.isOwnedByCurrentUser() else {
            throw TerminalDirectoryContextError.homeRootNotOwned
        }

        let homePath = try homeRoot.descriptorRoot.terminalCanonicalPath()
        let workingObject: OpenedReadOnlyObject
        if workingDirectoryComponents.isEmpty {
            workingObject = try homeRoot.descriptorRoot.openRootDirectory()
        } else {
            workingObject = try homeRoot.descriptorRoot.openDirectory(
                pathComponents: workingDirectoryComponents
            )
        }
        let workingPath = try workingObject.terminalCanonicalPath()
        let isHome = workingPath == homePath
        let isDescendant = workingPath.hasPrefix(homePath.hasSuffix("/") ? homePath : homePath + "/")
        guard isHome || isDescendant else {
            throw TerminalDirectoryContextError.workingDirectoryOutsideHome
        }

        self.homeRoot = homeRoot
        self.workingDirectory = workingObject
        self.homeDirectoryPath = homePath
        self.workingDirectoryPath = workingPath
    }

    /// Re-resolves both pinned descriptors immediately before environment
    /// assembly. A rename or replacement since context creation fails closed.
    func revalidate() throws {
        guard homeRoot.descriptorRoot.isOwnedByCurrentUser() else {
            throw TerminalDirectoryContextError.homeRootNotOwned
        }
        let currentHomePath = try homeRoot.descriptorRoot.terminalCanonicalPath()
        let currentWorkingPath = try workingDirectory.terminalCanonicalPath()
        let isHome = currentWorkingPath == currentHomePath
        let isDescendant = currentWorkingPath.hasPrefix(
            currentHomePath.hasSuffix("/") ? currentHomePath : currentHomePath + "/"
        )
        guard currentHomePath == homeDirectoryPath,
              currentWorkingPath == workingDirectoryPath,
              isHome || isDescendant else {
            throw TerminalDirectoryContextError.invalidDescriptorPath
        }
    }

    func childEnvironment(
        temporaryDirectory: TerminalTemporaryDirectory,
        startupMode: TerminalStartupMode
    ) throws -> TerminalChildEnvironment {
        try revalidate()
        let temporaryDirectoryPath = try temporaryDirectory.validatedPath()
        return try TerminalChildEnvironment(
            homeDirectory: homeDirectoryPath,
            temporaryDirectory: temporaryDirectoryPath,
            workingDirectory: workingDirectoryPath,
            startupMode: startupMode
        )
    }
}

extension OpenedReadOnlyObject {
    func terminalCanonicalPath() throws -> String {
        try TerminalDescriptorPath.canonicalPath(
            descriptor: descriptor,
            expectedMetadata: metadata
        )
    }
}

enum TerminalDescriptorPath {
    static func canonicalPath(
        descriptor: Int32,
        expectedMetadata: ReadOnlyObjectMetadata
    ) throws -> String {
        guard expectedMetadata.kind == .directory else {
            throw ReadOnlyDescriptorResolverError.expectedKindMismatch
        }

        let descriptorMetadata = try ReadOnlyDescriptorRoot.readMetadata(from: descriptor)
        guard descriptorMetadata.identity == expectedMetadata.identity,
              descriptorMetadata.kind == .directory else {
            throw ReadOnlyDescriptorResolverError.filesystemChanged
        }

        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let pathResult = buffer.withUnsafeMutableBufferPointer { bytes in
            guard let baseAddress = bytes.baseAddress else { return Int32(-1) }
            return terminalFcntlGetPath(descriptor, F_GETPATH, baseAddress)
        }
        guard pathResult == 0 else {
            throw ReadOnlyDescriptorResolverError.metadataFailed(errno)
        }

        let descriptorPathBytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        let descriptorPath = String(decoding: descriptorPathBytes, as: UTF8.self)
        guard descriptorPath.hasPrefix("/"),
              !descriptorPath.contains("\0"),
              !descriptorPath.contains("\n"),
              !descriptorPath.contains("\r") else {
            throw ReadOnlyDescriptorResolverError.invalidRootPath
        }
        var resolvedBuffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard descriptorPath.withCString({ realpath($0, &resolvedBuffer) }) != nil else {
            throw ReadOnlyDescriptorResolverError.openRootFailed(errno)
        }
        let resolvedBytes = resolvedBuffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        let path = String(decoding: resolvedBytes, as: UTF8.self)
        guard path.hasPrefix("/"),
              !path.contains("\0"),
              !path.contains("\n"),
              !path.contains("\r") else {
            throw TerminalDirectoryContextError.invalidDescriptorPath
        }

        let namedDescriptor = path.withCString {
            open($0, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        }
        guard namedDescriptor >= 0 else {
            throw ReadOnlyDescriptorResolverError.openRootFailed(errno)
        }
        defer { close(namedDescriptor) }

        let namedMetadata = try ReadOnlyDescriptorRoot.readMetadata(from: namedDescriptor)
        guard namedMetadata.identity == expectedMetadata.identity,
              namedMetadata.kind == .directory else {
            throw ReadOnlyDescriptorResolverError.filesystemChanged
        }
        return path
    }
}
