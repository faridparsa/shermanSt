import CryptoKit
import Foundation
import ShermanStCore

enum TerminalSpawnPlanError: Error, Equatable {
    case temporaryDirectoryChanged
}

/// Immutable, descriptor-backed spawn inputs for a future local supervisor.
/// This value is not an authorization decision and never creates a process.
struct TerminalSpawnPlan: Sendable {
    let executable: String
    let arguments: [String]
    let environment: [String]
    let startupMode: TerminalStartupMode
    let workingDirectoryDescriptor: Int32

    private let directoryContext: TerminalDirectoryContext
    private let temporaryDirectory: TerminalTemporaryDirectory
    private let expectedTemporaryDirectoryPath: String

    var canonicalRootDescriptor: any CanonicalRootDescriptor { directoryContext.homeRoot.descriptorRoot }

    var canonicalFingerprint: String {
        let startup: String
        switch startupMode {
        case .clean: startup = "clean"
        case .userZshEnvironment: startup = "user-zsh-environment"
        }
        var values = [
            "executable", executable,
            "startup-mode", startup,
            "working-directory-fd", String(workingDirectoryDescriptor),
            "home-path", directoryContext.homeDirectoryPath,
            "working-directory-path", directoryContext.workingDirectoryPath,
            "home-root-descriptor", directoryContext.homeRoot.descriptorRoot.identityFingerprint,
            "working-directory-descriptor", directoryContext.workingDirectory.identityFingerprint,
            "temporary-directory-identity", temporaryDirectory.identityFingerprint,
            "temporary-directory-path", expectedTemporaryDirectoryPath,
            "argument-count", String(arguments.count)
        ]
        for (index, argument) in arguments.enumerated() {
            values.append("argument-\(index)")
            values.append(argument)
        }
        values.append("environment-count")
        values.append(String(environment.count))
        for (index, entry) in environment.enumerated() {
            values.append("environment-\(index)")
            values.append(entry)
        }
        var encoded = Data()
        for value in values {
            let bytes = Array(value.utf8)
            var length = UInt64(bytes.count).bigEndian
            withUnsafeBytes(of: &length) { encoded.append(contentsOf: $0) }
            encoded.append(contentsOf: bytes)
        }
        return SHA256.hash(data: encoded).map { String(format: "%02x", $0) }.joined()
    }

    init(
        command: String,
        directoryContext: TerminalDirectoryContext,
        temporaryDirectory: TerminalTemporaryDirectory,
        startupMode: TerminalStartupMode
    ) throws {
        let childEnvironment = try directoryContext.childEnvironment(
            temporaryDirectory: temporaryDirectory,
            startupMode: startupMode
        )
        let arguments = try childEnvironment.arguments(for: command)
        let temporaryPath = try temporaryDirectory.validatedPath()

        self.executable = TerminalChildEnvironment.shellExecutable
        self.arguments = arguments
        self.environment = childEnvironment.entries
        self.startupMode = startupMode
        self.workingDirectoryDescriptor = directoryContext.workingDirectory.descriptor
        self.directoryContext = directoryContext
        self.temporaryDirectory = temporaryDirectory
        self.expectedTemporaryDirectoryPath = temporaryPath
    }

    /// Must be called immediately before spawn. The supervisor must pass
    /// workingDirectoryDescriptor to posix_spawn_file_actions_addfchdir and
    /// retain this plan until the child has exited and cleanup is handled.
    func revalidateBeforeSpawn() throws {
        try directoryContext.revalidate()
        let currentTemporaryPath = try temporaryDirectory.validatedPath()
        guard currentTemporaryPath == expectedTemporaryDirectoryPath else {
            throw TerminalSpawnPlanError.temporaryDirectoryChanged
        }
    }

    func markSpawnAttempted() {
        temporaryDirectory.markSpawnAttempted()
    }

    func markChildCreated() {
        temporaryDirectory.markChildCreated()
    }

    /// Called only when the driver explicitly reports that no child was created.
    func cleanupUnusedTemporaryDirectoryAfterSpawnFailure()
        -> TerminalTemporaryDirectory.CleanupResult {
        temporaryDirectory.cleanupAfterConfirmedSpawnFailure()
    }

    /// A normal direct-child/process-group/pipe completion is not proof that
    /// arbitrary shell descendants have stopped using TMPDIR.
    func deferTemporaryDirectoryForUnknownDescendantLifetime()
        -> TerminalTemporaryDirectory.CleanupResult {
        temporaryDirectory.preserveAfterUnknownDescendantLifetime()
    }

    /// Called whenever child, stream, or process-group termination cannot be
    /// established. Even an empty TMPDIR is deliberately left on disk.
    func preserveTemporaryDirectoryAfterUncertainTermination()
        -> TerminalTemporaryDirectory.CleanupResult {
        temporaryDirectory.preserveAfterUncertainTermination()
    }
}
