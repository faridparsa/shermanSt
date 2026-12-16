import Darwin
import Foundation

/// Inputs for the one-operator stdio tunnel profile. The API key is represented
/// only by an absolute file reference (normally a one-shot FIFO); no key value
/// can be passed to this builder.
public struct TunnelClientProfileSpec: Equatable, Sendable {
    public let tunnelID: String
    public let runtimeKeyFilePath: String
    public let mcpServerExecutablePath: String
    public let peerSocketPath: String
    public let healthSocketPath: String

    public init(
        tunnelID: String,
        runtimeKeyFilePath: String,
        mcpServerExecutablePath: String,
        peerSocketPath: String,
        healthSocketPath: String
    ) {
        self.tunnelID = tunnelID
        self.runtimeKeyFilePath = runtimeKeyFilePath
        self.mcpServerExecutablePath = mcpServerExecutablePath
        self.peerSocketPath = peerSocketPath
        self.healthSocketPath = healthSocketPath
    }
}

public enum TunnelClientProfileBuildFailure: String, Error, Equatable, Sendable {
    case invalidTunnelID
    case invalidRuntimeKeyFilePath
    case invalidMCPExecutablePath
    case invalidPeerSocketPath
    case invalidHealthSocketPath
    case pathsMustBeDistinct
    case pathsNotInSamePrivateDirectory
}

/// Produces the deliberately narrow tunnel-client v0.0.21 profile:
/// one main stdio command, file-backed control-plane key, serialized request
/// dispatch, exit-on-child-failure, and loopback/private-socket health only.
public enum TunnelClientProfileBuilder {
    public static func build(
        _ spec: TunnelClientProfileSpec
    ) -> Result<String, TunnelClientProfileBuildFailure> {
        guard isTunnelID(spec.tunnelID) else { return .failure(.invalidTunnelID) }
        guard isPrivatePath(spec.runtimeKeyFilePath) else { return .failure(.invalidRuntimeKeyFilePath) }
        guard isPrivatePath(spec.mcpServerExecutablePath) else { return .failure(.invalidMCPExecutablePath) }
        guard isPrivatePath(spec.peerSocketPath) else { return .failure(.invalidPeerSocketPath) }
        guard isPrivatePath(spec.healthSocketPath) else { return .failure(.invalidHealthSocketPath) }

        let paths = [
            spec.runtimeKeyFilePath,
            spec.mcpServerExecutablePath,
            spec.peerSocketPath,
            spec.healthSocketPath
        ]
        guard Set(paths).count == paths.count else {
            return .failure(.pathsMustBeDistinct)
        }
        let parentDirectories = Set(paths.map { URL(fileURLWithPath: $0).deletingLastPathComponent().path })
        guard parentDirectories.count == 1 else {
            return .failure(.pathsNotInSamePrivateDirectory)
        }

        let command = "\(spec.mcpServerExecutablePath) --peer-socket \(spec.peerSocketPath)"
        let yaml = [
            "control_plane:",
            "  tunnel_id: \(yamlScalar(spec.tunnelID))",
            "  api_key: \(yamlScalar("file:\(spec.runtimeKeyFilePath)"))",
            "  poll_channels:",
            "    - main",
            "  max_inflight_requests: 1",
            "mcp:",
            "  commands:",
            "    - channel: main",
            "      command: \(yamlScalar(command))",
            "  max_concurrent_requests: 1",
            "  stdio_failure_policy: exit",
            "  oauth_discovery: disabled",
            "health:",
            "  listen_addr: \"127.0.0.1:0\"",
            "  unix_socket: \(yamlScalar(spec.healthSocketPath))",
            "admin_ui:",
            "  open_browser: false"
        ].joined(separator: "\n") + "\n"
        return .success(yaml)
    }

    private static func isTunnelID(_ value: String) -> Bool {
        value.range(
            of: #"^tunnel_(?:[a-z0-9]{32}|[a-z0-9]{4}_[a-z0-9]{32})$"#,
            options: .regularExpression
        ) != nil
    }

    /// The stdio command parser consumes a command string. Requiring paths
    /// without whitespace or shell metacharacters keeps argv unambiguous.
    private static func isPrivatePath(_ value: String) -> Bool {
        guard value.hasPrefix("/"),
              value != "/",
              !value.contains("//"),
              let separator = value.lastIndex(of: "/"),
              separator != value.startIndex else {
            return false
        }
        let components = value.split(separator: "/", omittingEmptySubsequences: false)
        guard !components.contains("."),
              !components.contains(".."),
              components.last?.isEmpty == false else {
            return false
        }
        let parent = String(value[..<separator])
        guard let resolvedParent = realpath(parent, nil) else { return false }
        let canonicalParent = String(cString: resolvedParent)
        free(resolvedParent)
        // Foundation's standardizedFileURL resolves /private/tmp back to
        // /tmp on macOS even when the former is the canonical proc_pidpath
        // spelling. Require a canonical existing parent directory instead.
        guard canonicalParent == parent else { return false }
        return value.unicodeScalars.allSatisfy {
            (48...57).contains($0.value) ||
            (65...90).contains($0.value) ||
            (97...122).contains($0.value) ||
            [45, 46, 47, 95].contains($0.value)
        }
    }

    private static func yamlScalar(_ value: String) -> String {
        "\"\(value)\""
    }
}
