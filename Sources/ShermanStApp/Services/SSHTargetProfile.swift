import CryptoKit
import Foundation
import ShermanStCore

enum SSHAuthMethod: String, CaseIterable, Codable, Equatable, Sendable, Identifiable {
    case dedicatedKey = "dedicated_key"
    case tailscaleSSH = "tailscale_ssh"
    case systemSSHConfig = "system_ssh_config"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .dedicatedKey: return "Dedicated ED25519 Key"
        case .tailscaleSSH: return "Tailscale SSH"
        case .systemSSHConfig: return "Existing SSH Config"
        }
    }
}

enum SSHDiscoverySource: String, Codable, Equatable, Sendable {
    case manual
    case bonjour
    case tailscale
    case sshConfig = "ssh_config"

    var badgeLabel: String {
        switch self {
        case .manual: return "Manual"
        case .bonjour: return "LAN · Bonjour"
        case .tailscale: return "Tailnet"
        case .sshConfig: return "~/.ssh/config"
        }
    }
}

struct SSHTargetProfile: Codable, Equatable, Identifiable, Sendable {
    let id: String
    var alias: String
    var user: String
    var host: String
    var port: Int
    var authMethod: SSHAuthMethod
    var pinnedRemoteRoot: String
    var reattachEnabled: Bool
    var ephemeralBootstrap: Bool
    var hostKeySHA256: String?
    var discoverySource: SSHDiscoverySource
    var createdAt: Date
    var lastConnectedAt: Date?

    init(
        id: String = UUID().uuidString.lowercased(),
        alias: String,
        user: String,
        host: String,
        port: Int = 22,
        authMethod: SSHAuthMethod = .dedicatedKey,
        pinnedRemoteRoot: String = "~/shermanst-workspace",
        reattachEnabled: Bool = true,
        ephemeralBootstrap: Bool = false,
        hostKeySHA256: String? = nil,
        discoverySource: SSHDiscoverySource = .manual,
        createdAt: Date = Date(),
        lastConnectedAt: Date? = nil
    ) {
        self.id = Self.sanitizeTargetID(id)
        let trimmedAlias = alias.trimmingCharacters(in: .whitespacesAndNewlines)
        self.alias = trimmedAlias.isEmpty ? host.trimmingCharacters(in: .whitespacesAndNewlines) : trimmedAlias
        self.user = user.trimmingCharacters(in: .whitespacesAndNewlines)
        self.host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        self.port = min(max(1, port), 65535)
        self.authMethod = authMethod
        let trimmedRoot = pinnedRemoteRoot.trimmingCharacters(in: .whitespacesAndNewlines)
        self.pinnedRemoteRoot = trimmedRoot.isEmpty ? "~/shermanst-workspace" : trimmedRoot
        self.reattachEnabled = reattachEnabled
        self.ephemeralBootstrap = ephemeralBootstrap
        self.hostKeySHA256 = hostKeySHA256
        self.discoverySource = discoverySource
        self.createdAt = createdAt
        self.lastConnectedAt = lastConnectedAt
    }

    var userAtHost: String {
        user.isEmpty ? host : "\(user)@\(host)"
    }

    static func sanitizeTargetID(_ raw: String) -> String {
        let filtered = raw.lowercased().unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_"
        }
        let s = String(String.UnicodeScalarView(filtered))
        return s.isEmpty ? UUID().uuidString.lowercased() : String(s.prefix(64))
    }

    /// Parses `"user@host[:port]"` or `"host[:port]"` input cleanly.
    static func parseEndpoint(_ raw: String, fallbackUser: String = "ubuntu") -> (user: String, host: String, port: Int)? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains(" "),
              !trimmed.contains("\0"),
              !trimmed.hasPrefix("-") else {
            return nil
        }

        let userPart: String
        let hostAndPort: String
        if let atIdx = trimmed.firstIndex(of: "@") {
            let u = String(trimmed[..<atIdx])
            let hp = String(trimmed[trimmed.index(after: atIdx)...])
            guard !u.isEmpty, !u.hasPrefix("-") else { return nil }
            userPart = u
            hostAndPort = hp
        } else {
            userPart = fallbackUser
            hostAndPort = trimmed
        }

        guard !hostAndPort.isEmpty else { return nil }
        if let colonIdx = hostAndPort.lastIndex(of: ":"),
           !hostAndPort[..<colonIdx].contains(":"),
           let portNum = Int(hostAndPort[hostAndPort.index(after: colonIdx)...]),
           (1...65535).contains(portNum) {
            let h = String(hostAndPort[..<colonIdx])
            guard !h.isEmpty, !h.hasPrefix("-") else { return nil }
            return (userPart, h, portNum)
        }
        guard !hostAndPort.hasPrefix("-") else { return nil }
        return (userPart, hostAndPort, 22)
    }
}

struct SSHTargetTelemetrySnapshot: Equatable, Sendable {
    let os: String
    let arch: String
    let hostname: String
    let cwd: String
    let pinnedRootRealpath: String
    let load1m: Double
    let cpuCount: Int
    let memTotalBytes: Int64
    let memUsedBytes: Int64
    let diskTotalBytes: Int64
    let diskFreeBytes: Int64
    let uptimeSeconds: Double
    let rttMs: Double?
    let hasDisplay: Bool
    let logicalWidth: Int
    let logicalHeight: Int
    let sampledAt: Date

    init(metadata: [String: AgentVMJSONValue], rttMs: Double? = nil, sampledAt: Date = Date()) {
        self.os = metadata["os"]?.stringValue ?? metadata["os_version"]?.stringValue ?? "Linux/Unix"
        self.arch = metadata["arch"]?.stringValue ?? "arm64"
        self.hostname = metadata["hostname"]?.stringValue ?? ""
        self.cwd = metadata["cwd"]?.stringValue ?? "~"
        self.pinnedRootRealpath = metadata["pinned_root_realpath"]?.stringValue ?? "~"
        self.load1m = metadata["load_1m"]?.doubleValue ?? 0
        self.cpuCount = max(1, metadata["cpu_count"]?.intValue ?? 1)
        self.memTotalBytes = Int64(max(0, metadata["mem_total_bytes"]?.intValue ?? 0))
        self.memUsedBytes = Int64(max(0, metadata["mem_used_bytes"]?.intValue ?? 0))
        self.diskTotalBytes = Int64(max(0, metadata["disk_total_bytes"]?.intValue ?? 0))
        self.diskFreeBytes = Int64(max(0, metadata["disk_free_bytes"]?.intValue ?? 0))
        self.uptimeSeconds = metadata["uptime_seconds"]?.doubleValue ?? 0
        self.rttMs = rttMs
        self.hasDisplay = metadata["has_display"]?.boolValue ?? false
        self.logicalWidth = metadata["logical_width"]?.intValue ?? 0
        self.logicalHeight = metadata["logical_height"]?.intValue ?? 0
        self.sampledAt = sampledAt
    }

    var memorySummary: String {
        guard memTotalBytes > 0 else { return "Unavailable" }
        let usedStr = ByteCountFormatter.string(fromByteCount: memUsedBytes, countStyle: .memory)
        let totalStr = ByteCountFormatter.string(fromByteCount: memTotalBytes, countStyle: .memory)
        return "\(usedStr) / \(totalStr)"
    }

    var diskFreeSummary: String {
        guard diskFreeBytes > 0 else { return "Unavailable" }
        return ByteCountFormatter.string(fromByteCount: diskFreeBytes, countStyle: .file) + " free"
    }

    var displaySize: ExecutionDisplaySize? {
        guard logicalWidth > 0 && logicalHeight > 0 else { return nil }
        return ExecutionDisplaySize(width: logicalWidth, height: logicalHeight)
    }
}

enum SSHGuestConnectionState: Equatable, Sendable {
    case disconnected
    case connecting
    case bootstrapping
    case connected
    case error(code: RemoteTargetErrorCode, message: String)

    var statusLabel: String {
        switch self {
        case .disconnected: return "Disconnected"
        case .connecting: return "Connecting SSH…"
        case .bootstrapping: return "Verifying Agent…"
        case .connected: return "Connected"
        case let .error(code, _): return code.rawValue
        }
    }

    var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }
}

struct BridgeTransferProgress: Equatable, Sendable {
    let transferID: String
    let direction: String
    let fileName: String
    let bytesTransferred: UInt64
    let totalBytes: UInt64
}
