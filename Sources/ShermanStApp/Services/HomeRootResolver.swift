import Darwin
import Foundation
import ShermanStCore

enum HomeRootResolverError: Error, Equatable {
    case invalidHomeURL
    case notOwnedByCurrentUser
    case invalidIdentity
}

/// A root context created only after a descriptor-backed validation pass.
/// It carries no pathname; callers must still revalidate before protected I/O.
struct ValidatedOperationRoot: Sendable {
    let key: OperationRootKey
    let descriptorRoot: ReadOnlyDescriptorRoot

    var identity: FileObjectIdentity { descriptorRoot.metadata.identity }
}

/// Resolves the process user's home directory from the OS-provided home URL,
/// canonicalizes symlink components, opens the final directory without
/// following any remaining symlink, and derives identity from the descriptor.
struct HomeRootResolver {
    private let homeDirectoryURL: URL

    init(homeDirectoryURL: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.homeDirectoryURL = homeDirectoryURL
    }

    func resolve() throws -> ValidatedOperationRoot {
        guard homeDirectoryURL.isFileURL else {
            throw HomeRootResolverError.invalidHomeURL
        }
        let standardizedPath = homeDirectoryURL.standardizedFileURL.path
        var resolvedPath = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard standardizedPath.withCString({ realpath($0, &resolvedPath) }) != nil else {
            throw HomeRootResolverError.invalidHomeURL
        }
        let canonicalPathBytes = resolvedPath.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        let canonicalPath = String(decoding: canonicalPathBytes, as: UTF8.self)
        let root = try ReadOnlyDescriptorRoot.openRoot(at: canonicalPath)
        guard root.isOwnedByCurrentUser() else {
            throw HomeRootResolverError.notOwnedByCurrentUser
        }
        let identity = root.metadata.identity
        guard identity.isValid else {
            throw HomeRootResolverError.invalidIdentity
        }
        return ValidatedOperationRoot(
            key: .home(identity: identity),
            descriptorRoot: root
        )
    }
}
