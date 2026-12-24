import Foundation
import ShermanStCore

/// Resolves terminal execution settings (`terminal.loadUserZshStartupFiles` and
/// off-by-default `terminal.forwardSSHAgentSocket`) and constructs the scrubbed
/// subprocess environment without ever forwarding API keys or control-plane secrets.
enum TerminalExecutionPolicy {
    static let loadUserZshStartupFilesKey = "terminal.loadUserZshStartupFiles"
    static let forwardSSHAgentSocketKey = "terminal.forwardSSHAgentSocket"

    static func startupMode(defaults: UserDefaults = .standard) -> TerminalStartupMode {
        defaults.bool(forKey: loadUserZshStartupFilesKey) ? .userZshEnvironment : .clean
    }

    static func zshArguments(for command: String, defaults: UserDefaults = .standard) -> [String] {
        zshArguments(
            for: command,
            loadUserZshStartupFiles: defaults.bool(forKey: loadUserZshStartupFilesKey),
            forwardSSHAgentSocket: defaults.bool(forKey: forwardSSHAgentSocketKey)
        )
    }

    static func zshArguments(
        for command: String,
        loadUserZshStartupFiles: Bool,
        forwardSSHAgentSocket: Bool
    ) -> [String] {
        if !loadUserZshStartupFiles {
            return ["-f", "-c", command]
        }
        let script = forwardSSHAgentSocket ? command : "unset SSH_AUTH_SOCK\n\(command)"
        return ["-c", script]
    }

    static func buildSubprocessEnvironment(
        homeDirectory: String,
        isolatedTempDirectory: String,
        defaults: UserDefaults = .standard,
        hostEnvironment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: String] {
        buildSubprocessEnvironment(
            homeDirectory: homeDirectory,
            isolatedTempDirectory: isolatedTempDirectory,
            forwardSSHAgentSocket: defaults.bool(forKey: forwardSSHAgentSocketKey),
            hostEnvironment: hostEnvironment
        )
    }

    static func buildSubprocessEnvironment(
        homeDirectory: String,
        isolatedTempDirectory: String,
        forwardSSHAgentSocket: Bool,
        hostEnvironment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: String] {
        var env: [String: String] = [
            "HOME": homeDirectory,
            "PATH": "/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/local/sbin:/usr/bin:/bin:/usr/sbin:/sbin",
            "LANG": "en_US.UTF-8",
            "TERM": "dumb",
            "TMPDIR": isolatedTempDirOrFallback(isolatedTempDirectory)
        ]

        if forwardSSHAgentSocket,
           let sock = hostEnvironment["SSH_AUTH_SOCK"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !sock.isEmpty,
           !sock.contains("\0"),
           sock.hasPrefix("/") {
            env["SSH_AUTH_SOCK"] = sock
        } else {
            env.removeValue(forKey: "SSH_AUTH_SOCK")
        }

        // Explicitly guarantee control-plane credentials and admin/MCP sockets are never present.
        env.removeValue(forKey: "OPENAI_API_KEY")
        env.removeValue(forKey: "CONTROL_PLANE_API_KEY")
        env.removeValue(forKey: AdminCLIProtocol.adminSocketEnvironmentKey)
        env.removeValue(forKey: AdminCLIProtocol.localMCPSocketEnvironmentKey)
        return env
    }

    private static func isolatedTempDirOrFallback(_ path: String) -> String {
        path
    }

    /// Normalizes a `terminal.run` `working_directory` argument so `~`, `~/...`, and
    /// relative paths (such as `"Desktop/sherman-test"`) resolve consistently against
    /// `homeDirectory` while validating existence and failing closed on path escapes.
    static func resolveWorkingDirectory(
        _ raw: String?,
        homeDirectory: String = NSHomeDirectory(),
        fileManager: FileManager = .default
    ) -> (path: String, error: String?) {
        let canonicalHome = URL(fileURLWithPath: homeDirectory, isDirectory: true)
            .resolvingSymlinksInPath()
            .standardizedFileURL
            .path

        guard let raw else {
            return (homeDirectory, nil)
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return (homeDirectory, nil)
        }
        guard !trimmed.contains("\0") else {
            return (homeDirectory, "Invalid working_directory: NUL byte is not allowed.")
        }

        let expanded: String
        if trimmed == "~" {
            expanded = homeDirectory
        } else if trimmed.hasPrefix("~/") {
            let suffix = String(trimmed.dropFirst(2))
            expanded = URL(fileURLWithPath: homeDirectory, isDirectory: true)
                .appendingPathComponent(suffix, isDirectory: true)
                .path
        } else if trimmed.hasPrefix("/") {
            expanded = trimmed
        } else {
            expanded = URL(fileURLWithPath: homeDirectory, isDirectory: true)
                .appendingPathComponent(trimmed, isDirectory: true)
                .path
        }

        let standardized = URL(fileURLWithPath: expanded, isDirectory: true)
            .standardizedFileURL
            .path

        var isDir: ObjCBool = false
        guard fileManager.fileExists(atPath: standardized, isDirectory: &isDir), isDir.boolValue else {
            return (homeDirectory, "Working directory '\(trimmed)' (resolved to '\(standardized)') does not exist or is not a directory.")
        }

        let resolvedReal = URL(fileURLWithPath: standardized, isDirectory: true)
            .resolvingSymlinksInPath()
            .standardizedFileURL
            .path

        let allowedPrefixes = [
            canonicalHome,
            "/Volumes",
            "/private/tmp",
            "/tmp",
            "/private/var/folders",
            "/var/folders"
        ]
        let isContained = allowedPrefixes.contains { prefix in
            resolvedReal == prefix || resolvedReal.hasPrefix(prefix + "/")
        }
        guard isContained else {
            return (homeDirectory, "Blocked working_directory '\(trimmed)': path resolves outside allowed home, mounted volume, or temporary directories.")
        }

        return (resolvedReal, nil)
    }
}
