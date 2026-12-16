public enum ConnectionState: String, Equatable, Sendable {
    case notConfigured
    case disconnected
    case connecting
    case connected
    case failed

    public var title: String {
        switch self {
        case .notConfigured: "Connection not configured"
        case .disconnected: "Disconnected"
        case .connecting: "Connecting"
        case .connected: "Connected"
        case .failed: "Connection failed"
        }
    }

    public var detail: String {
        switch self {
        case .notConfigured: "No tunnel profile or credential is configured. No connection has been attempted."
        case .disconnected: "The local connection is stopped."
        case .connecting: "A connection attempt is in progress."
        case .connected: "The local connection reports ready."
        case .failed: "The last connection attempt did not complete successfully."
        }
    }

    public var badgeTitle: String {
        switch self {
        case .notConfigured: "Not configured"
        case .disconnected: "Offline"
        case .connecting: "Connecting"
        case .connected: "Online"
        case .failed: "Needs attention"
        }
    }
}

public enum CapabilityState: String, Equatable, Sendable {
    case notImplemented
    case unavailable
    case available

    public var title: String {
        switch self {
        case .notImplemented: "Not implemented"
        case .unavailable: "Unavailable"
        case .available: "Available"
        }
    }
}

public struct CapabilitySummary: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let detail: String
    public let symbol: String
    public let state: CapabilityState

    public init(id: String, title: String, detail: String, symbol: String, state: CapabilityState) {
        self.id = id
        self.title = title
        self.detail = detail
        self.symbol = symbol
        self.state = state
    }
}

public struct AppSnapshot: Equatable, Sendable {
    public let connectionState: ConnectionState
    public let capabilities: [CapabilitySummary]
    public let activityCount: Int

    public init(connectionState: ConnectionState, capabilities: [CapabilitySummary], activityCount: Int) {
        self.connectionState = connectionState
        self.capabilities = capabilities
        self.activityCount = activityCount
    }

    public static let initial = AppSnapshot(
        connectionState: .notConfigured,
        capabilities: [
            CapabilitySummary(
                id: "file-management",
                title: "File management",
                detail: "Home directory and validated mounted volumes",
                symbol: "folder",
                state: .notImplemented
            ),
            CapabilitySummary(
                id: "app-control",
                title: "Mac app control",
                detail: "Finder, TextEdit, Preview, and Terminal",
                symbol: "macwindow",
                state: .notImplemented
            ),
            CapabilitySummary(
                id: "terminal-execution",
                title: "Terminal execution",
                detail: "Bounded commands as the logged-in user",
                symbol: "terminal",
                state: .notImplemented
            )
        ],
        activityCount: 0
    )
}
