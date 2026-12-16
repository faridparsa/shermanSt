import Foundation
import ShermanStCore

func runTunnelClientProfileChecks() -> Int {
    var passed = 0
    func check(_ condition: Bool, _ message: String) {
        precondition(condition, message)
        passed += 1
    }

    let tunnelID = "tunnel_0123456789abcdef0123456789abcdef"
    let spec = TunnelClientProfileSpec(
        tunnelID: tunnelID,
        runtimeKeyFilePath: "/private/tmp/runtime-key.fifo",
        mcpServerExecutablePath: "/private/tmp/mcp-server",
        peerSocketPath: "/private/tmp/peer.sock",
        healthSocketPath: "/private/tmp/health.sock"
    )
    guard case let .success(profile) = TunnelClientProfileBuilder.build(spec) else {
        preconditionFailure("valid one-operator stdio profile must build")
    }

    check(profile.contains("tunnel_id: \"\(tunnelID)\""), "profile binds the exact tunnel ID")
    check(profile.contains("api_key: \"file:/private/tmp/runtime-key.fifo\""), "control-plane key is file-backed and contains no key material")
    check(profile.contains("poll_channels:\n    - main"), "profile scopes polling to the single main channel")
    check(profile.contains("commands:\n    - channel: main"), "profile configures exactly one main stdio command")
    check(profile.contains("command: \"/private/tmp/mcp-server --peer-socket /private/tmp/peer.sock\""), "profile binds the private peer socket to the staged MCP executable")
    check(profile.contains("max_inflight_requests: 1"), "control-plane in-flight requests are serialized")
    check(profile.contains("max_concurrent_requests: 1"), "MCP command execution is serialized")
    check(profile.contains("stdio_failure_policy: exit"), "stdio child failure exits tunnel-client for app-owned restart")
    check(profile.contains("oauth_discovery: disabled"), "stdio profile disables HTTP OAuth discovery")
    check(profile.contains("listen_addr: \"127.0.0.1:0\""), "health TCP listener is loopback-only and ephemeral")
    check(profile.contains("unix_socket: \"/private/tmp/health.sock\""), "health/admin endpoint is also available on the private Unix socket")
    check(profile.contains("open_browser: false"), "profile never opens an admin browser")
    check(!profile.contains("OPENAI_API_KEY") && !profile.contains("CONTROL_PLANE_API_KEY"), "profile contains no credential environment variable")

    check(TunnelClientProfileBuilder.build(TunnelClientProfileSpec(
        tunnelID: "invalid",
        runtimeKeyFilePath: spec.runtimeKeyFilePath,
        mcpServerExecutablePath: spec.mcpServerExecutablePath,
        peerSocketPath: spec.peerSocketPath,
        healthSocketPath: spec.healthSocketPath
    )) == .failure(.invalidTunnelID), "invalid tunnel ID is rejected")
    check(TunnelClientProfileBuilder.build(TunnelClientProfileSpec(
        tunnelID: tunnelID,
        runtimeKeyFilePath: "relative/key.fifo",
        mcpServerExecutablePath: spec.mcpServerExecutablePath,
        peerSocketPath: spec.peerSocketPath,
        healthSocketPath: spec.healthSocketPath
    )) == .failure(.invalidRuntimeKeyFilePath), "relative runtime-key reference is rejected")
    check(TunnelClientProfileBuilder.build(TunnelClientProfileSpec(
        tunnelID: tunnelID,
        runtimeKeyFilePath: spec.runtimeKeyFilePath,
        mcpServerExecutablePath: "/tmp/space path/mcp",
        peerSocketPath: spec.peerSocketPath,
        healthSocketPath: spec.healthSocketPath
    )) == .failure(.invalidMCPExecutablePath), "MCP executable path with shell whitespace is rejected")
    check(TunnelClientProfileBuilder.build(TunnelClientProfileSpec(
        tunnelID: tunnelID,
        runtimeKeyFilePath: spec.runtimeKeyFilePath,
        mcpServerExecutablePath: spec.mcpServerExecutablePath,
        peerSocketPath: "/tmp/peer;touch-owned-file",
        healthSocketPath: spec.healthSocketPath
    )) == .failure(.invalidPeerSocketPath), "shell metacharacters in peer socket path are rejected")
    check(TunnelClientProfileBuilder.build(TunnelClientProfileSpec(
        tunnelID: tunnelID,
        runtimeKeyFilePath: spec.runtimeKeyFilePath,
        mcpServerExecutablePath: spec.mcpServerExecutablePath,
        peerSocketPath: spec.peerSocketPath,
        healthSocketPath: spec.peerSocketPath
    )) == .failure(.pathsMustBeDistinct), "runtime resources cannot alias the same path")
    check(TunnelClientProfileBuilder.build(TunnelClientProfileSpec(
        tunnelID: tunnelID,
        runtimeKeyFilePath: spec.runtimeKeyFilePath,
        mcpServerExecutablePath: "/private/var/tmp/other-session-mcp-server",
        peerSocketPath: spec.peerSocketPath,
        healthSocketPath: spec.healthSocketPath
    )) == .failure(.pathsNotInSamePrivateDirectory), "runtime key, child, peer socket, and health socket must share one private session directory")
    return passed
}
