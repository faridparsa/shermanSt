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

enum RemoteDesktopSessionMode: String, CaseIterable, Codable, Equatable, Sendable, Identifiable {
    case virtualDesktop = "virtual"
    case existingDesktop = "existing"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .virtualDesktop: return "Virtual Desktop (Isolated)"
        case .existingDesktop: return "Existing Desktop (Live Session)"
        }
    }

    var shortLabel: String {
        switch self {
        case .virtualDesktop: return "Virtual Desktop"
        case .existingDesktop: return "Existing Desktop"
        }
    }
}

enum RemoteDesktopResolutionPreset: String, CaseIterable, Codable, Equatable, Sendable, Identifiable {
    case hd720 = "1280x720"
    case wxga900 = "1440x900"
    case fhd1080 = "1920x1080"

    var id: String { rawValue }

    var width: Int {
        switch self {
        case .hd720: return 1280
        case .wxga900: return 1440
        case .fhd1080: return 1920
        }
    }

    var height: Int {
        switch self {
        case .hd720: return 720
        case .wxga900: return 900
        case .fhd1080: return 1080
        }
    }
}

enum RemoteDisplayBackend: String, Codable, Equatable, Sendable {
    case virtualX11 = "virtual_x11"
    case virtualWayland = "virtual_wayland"
    case x11 = "x11"
    case waylandWlroots = "wayland_wlroots"
    case waylandPortal = "wayland_portal"
    case windowsDXGI = "windows_dxgi"
    case windowsGDI = "windows_gdi"
    case macOSSCK = "macos_sck"
    case none = "none"

    var badgeLabel: String {
        switch self {
        case .virtualX11: return "VIRTUAL X11"
        case .virtualWayland: return "VIRTUAL WAYLAND"
        case .x11: return "X11"
        case .waylandWlroots: return "WAYLAND"
        case .waylandPortal: return "WAYLAND PORTAL"
        case .windowsDXGI: return "WIN DXGI"
        case .windowsGDI: return "WIN GDI"
        case .macOSSCK: return "MACOS SCK"
        case .none: return "HEADLESS"
        }
    }

    var isVirtual: Bool {
        self == .virtualX11 || self == .virtualWayland
    }

    var isWindows: Bool {
        self == .windowsDXGI || self == .windowsGDI
    }

    var isMacOS: Bool {
        self == .macOSSCK
    }
}

enum RemoteDisplayState: String, Codable, Equatable, Sendable {
    case active = "active"
    case lockedOrBlanked = "locked_or_blanked"
    case portalConsentRequired = "portal_consent_required"
    case headless = "headless"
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
    var preferredDesktopMode: RemoteDesktopSessionMode
    var virtualDesktopResolution: RemoteDesktopResolutionPreset
    var createdAt: Date
    var lastConnectedAt: Date?
    var macAddress: String?

    enum CodingKeys: String, CodingKey {
        case id, alias, user, host, port, authMethod, pinnedRemoteRoot
        case reattachEnabled, ephemeralBootstrap, hostKeySHA256, discoverySource
        case preferredDesktopMode, virtualDesktopResolution, createdAt, lastConnectedAt
        case macAddress
    }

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
        preferredDesktopMode: RemoteDesktopSessionMode = .virtualDesktop,
        virtualDesktopResolution: RemoteDesktopResolutionPreset = .wxga900,
        createdAt: Date = Date(),
        lastConnectedAt: Date? = nil,
        macAddress: String? = nil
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
        self.preferredDesktopMode = preferredDesktopMode
        self.virtualDesktopResolution = virtualDesktopResolution
        self.createdAt = createdAt
        self.lastConnectedAt = lastConnectedAt
        self.macAddress = macAddress
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.alias = try c.decode(String.self, forKey: .alias)
        self.user = try c.decode(String.self, forKey: .user)
        self.host = try c.decode(String.self, forKey: .host)
        self.port = try c.decode(Int.self, forKey: .port)
        self.authMethod = try c.decode(SSHAuthMethod.self, forKey: .authMethod)
        self.pinnedRemoteRoot = try c.decode(String.self, forKey: .pinnedRemoteRoot)
        self.reattachEnabled = try c.decodeIfPresent(Bool.self, forKey: .reattachEnabled) ?? true
        self.ephemeralBootstrap = try c.decodeIfPresent(Bool.self, forKey: .ephemeralBootstrap) ?? false
        self.hostKeySHA256 = try c.decodeIfPresent(String.self, forKey: .hostKeySHA256)
        self.discoverySource = try c.decodeIfPresent(SSHDiscoverySource.self, forKey: .discoverySource) ?? .manual
        self.preferredDesktopMode = try c.decodeIfPresent(RemoteDesktopSessionMode.self, forKey: .preferredDesktopMode) ?? .existingDesktop
        self.virtualDesktopResolution = try c.decodeIfPresent(RemoteDesktopResolutionPreset.self, forKey: .virtualDesktopResolution) ?? .wxga900
        self.createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        self.lastConnectedAt = try c.decodeIfPresent(Date.self, forKey: .lastConnectedAt)
        self.macAddress = try c.decodeIfPresent(String.self, forKey: .macAddress)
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
    static func parseEndpoint(_ raw: String, fallbackUser: String = NSUserName()) -> (user: String, host: String, port: Int)? {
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
    let displayBackend: RemoteDisplayBackend
    let displayState: RemoteDisplayState
    let displayStateDetail: String?
    let activeDesktopMode: RemoteDesktopSessionMode
    let virtualDesktopAvailable: Bool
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
        self.displayBackend = metadata["display_backend"]?.stringValue.flatMap(RemoteDisplayBackend.init(rawValue:)) ?? (self.hasDisplay ? .x11 : .none)
        self.displayState = metadata["display_state"]?.stringValue.flatMap(RemoteDisplayState.init(rawValue:)) ?? (self.hasDisplay ? .active : .headless)
        self.displayStateDetail = metadata["display_state_detail"]?.stringValue
        self.activeDesktopMode = metadata["active_desktop_mode"]?.stringValue.flatMap(RemoteDesktopSessionMode.init(rawValue:)) ?? (self.displayBackend.isVirtual ? .virtualDesktop : .existingDesktop)
        self.virtualDesktopAvailable = metadata["virtual_desktop_available"]?.boolValue ?? false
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
