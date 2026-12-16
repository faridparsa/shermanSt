import Foundation

public enum TerminalStartupMode: Equatable, Sendable {
    /// Skip the user's .zshenv and retain the constructed command environment.
    case clean
    /// Run the user's .zshenv before the requested command.
    case userZshEnvironment
}

public enum TerminalChildEnvironmentError: Error, Equatable, Sendable {
    case invalidHomeDirectory
    case invalidTemporaryDirectory
    case invalidWorkingDirectory
    case invalidCommand
}

/// A deterministic environment description for the future supervised Zsh adapter.
///
/// This is a pure policy value. It does not create or validate directories, inspect
/// permissions, resolve symlinks, spawn a process, or authorize command execution.
/// Callers must supply paths already validated by the app's filesystem boundary.
public struct TerminalChildEnvironment: Equatable, Sendable {
    public static let shellExecutable = "/bin/zsh"
    public static let cleanPath = "/usr/bin:/bin:/usr/sbin:/sbin"

    public let entries: [String]
    public let startupMode: TerminalStartupMode

    public init(
        homeDirectory: String,
        temporaryDirectory: String,
        workingDirectory: String,
        startupMode: TerminalStartupMode
    ) throws {
        guard Self.isCanonicalAbsoluteDirectoryPath(homeDirectory) else {
            throw TerminalChildEnvironmentError.invalidHomeDirectory
        }
        guard Self.isCanonicalAbsoluteDirectoryPath(temporaryDirectory) else {
            throw TerminalChildEnvironmentError.invalidTemporaryDirectory
        }
        guard Self.isCanonicalAbsoluteDirectoryPath(workingDirectory) else {
            throw TerminalChildEnvironmentError.invalidWorkingDirectory
        }

        let values = [
            "HOME": homeDirectory,
            "LANG": "C",
            "PATH": Self.cleanPath,
            "PWD": workingDirectory,
            "TMPDIR": temporaryDirectory
        ]
        self.entries = values.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
        self.startupMode = startupMode
    }

    /// Arguments for a non-interactive command. In user-startup mode the explicit
    /// opt-in intentionally omits -f so Zsh reads HOME/.zshenv.
    public func arguments(for command: String) throws -> [String] {
        guard !command.isEmpty,
              command.count <= 16_384,
              !command.contains("\0") else {
            throw TerminalChildEnvironmentError.invalidCommand
        }
        switch startupMode {
        case .clean:
            return ["-f", "-c", command]
        case .userZshEnvironment:
            return ["-c", command]
        }
    }

    private static func isCanonicalAbsoluteDirectoryPath(_ path: String) -> Bool {
        guard path.hasPrefix("/"),
              !path.isEmpty,
              !path.contains("\0"),
              !path.contains("\n"),
              !path.contains("\r") else {
            return false
        }
        guard path == "/" || !path.hasSuffix("/") else { return false }
        let components = path.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
        return components.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }
}
