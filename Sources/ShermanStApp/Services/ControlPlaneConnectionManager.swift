import AppKit
import Foundation
import ShermanStCore

enum LiveTunnelState: Equatable {
    case disconnected
    case connecting
    case connected(tunnelID: String)
    case paused
    case error(String)

    var title: String {
        switch self {
        case .disconnected: "Disconnected"
        case .connecting: "Connecting…"
        case .connected: "Connected"
        case .paused: "Paused"
        case .error: "Connection Error"
        }
    }

    var detail: String {
        switch self {
        case .disconnected:
            "OpenAI Secure MCP Tunnel is stopped. Configure your Tunnel ID and Runtime Key in Connection Settings to connect."
        case .connecting:
            "Starting supervised tunnel-client and attesting the local peer handshake…"
        case let .connected(tunnelID):
            "Supervised tunnel-client is active for \(tunnelID) with attested peer dispatch."
        case .paused:
            "Tunnel connection is paused locally. No remote tool calls are accepted."
        case let .error(message):
            message
        }
    }

    var badgeTitle: String {
        switch self {
        case .disconnected: "Offline"
        case .connecting: "Starting"
        case .connected: "Live"
        case .paused: "Paused"
        case .error: "Error"
        }
    }
}

struct NamedHTTPMCPClient: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    var label: String
    var connectionIDRaw: String
    var createdAt: Date

    var connectionID: ConnectionID {
        ConnectionID.parse(connectionIDRaw) ?? ConnectionID(kind: .httpMCP, instanceKey: id.uuidString.lowercased())
    }
}

/// Live dual-transport controller for Sherman St v1.0.
/// Manages both:
/// 1. Direct Local MCP Stdio listener (for Claude Desktop, Cursor, or any MCP client)
/// 2. OpenAI Secure MCP Tunnel supervisor (via TunnelClientSupervisorCoordinator)
@MainActor
final class ControlPlaneConnectionManager: ObservableObject {
    nonisolated static let savedTunnelIDKey = "connection.tunnelID"
    private static let legacyTunnelIDKey = "local.shermanst.savedTunnelID"
    nonisolated static let tunnelIDDidChangeNotification = Notification.Name("ShermanStTunnelIDDidChange")
    nonisolated static let autoStartLocalMCPDefaultsKey = "connection.autoStartLocalMCPOnLaunch"
    nonisolated static let httpMCPPortDefaultsKey = "connection.httpMCPPort"
    nonisolated static let httpMCPPersistTokenDefaultsKey = "connection.httpMCPPersistToken"
    nonisolated static let httpMCPNamedClientsDefaultsKey = "connection.httpMCPNamedClients.v1"
    private nonisolated static let httpMCPKeychainService = "local.shermanst.app.http-mcp-bearer"
    private nonisolated static let httpMCPKeychainAccount = "local-streamable-http.bearer-token"

    @Published var tunnelID: String {
        didSet {
            UserDefaults.standard.set(tunnelID, forKey: Self.savedTunnelIDKey)
        }
    }
    @Published private(set) var tunnelState: LiveTunnelState = .disconnected
    @Published var autoStartLocalMCPOnLaunch: Bool {
        didSet {
            UserDefaults.standard.set(autoStartLocalMCPOnLaunch, forKey: Self.autoStartLocalMCPDefaultsKey)
        }
    }
    @Published private(set) var isLocalMCPListening = false
    @Published private(set) var localMCPClientCount = 0
    @Published private(set) var localMCPSocketPath: String = DarwinLocalMCPPeerListener.defaultSocketPath
    @Published private(set) var localMCPStatusMessage: String?

    @Published private(set) var isHTTPMCPListening = false
    @Published var httpMCPPort: UInt16 {
        didSet {
            let clamped = LocalHTTPMCPServer.clampedPort(httpMCPPort)
            if httpMCPPort != clamped {
                httpMCPPort = clamped
                return
            }
            UserDefaults.standard.set(Int(clamped), forKey: Self.httpMCPPortDefaultsKey)
        }
    }
    @Published var persistHTTPBearerToken: Bool {
        didSet {
            UserDefaults.standard.set(persistHTTPBearerToken, forKey: Self.httpMCPPersistTokenDefaultsKey)
            syncPersistedHTTPBearerToken()
        }
    }
    @Published private(set) var httpBearerToken: String
    @Published private(set) var namedHTTPClients: [NamedHTTPMCPClient] = []
    @Published private(set) var namedHTTPTokens: [UUID: String] = [:]
    @Published private(set) var httpMCPRequestCount = 0
    @Published private(set) var httpMCPStatusMessage: String?

    private let authority: CanonicalCommitAuthority
    private let dispatcher: CanonicalToolDispatcher
    private let activityLog: LocalActivityLog
    private let leases = TunnelClientSupervisorLeaseRegistry()

    private var localListener: DarwinLocalMCPPeerListener?
    private var httpServer: LocalHTTPMCPServer?
    private var activeTunnelDriver: DarwinTunnelClientSupervisorDriver?
    private var tunnelIDObserver: NSObjectProtocol?
    lazy var aiConnector: AIClientAutoConnectorService = AIClientAutoConnectorService(
        connectionManager: self,
        activityLog: activityLog
    )

    init(
        authority: CanonicalCommitAuthority,
        dispatcher: CanonicalToolDispatcher,
        activityLog: LocalActivityLog,
        localMCPSocketPath: String = DarwinLocalMCPPeerListener.defaultSocketPath
    ) {
        self.authority = authority
        self.dispatcher = dispatcher
        self.activityLog = activityLog
        self.localMCPSocketPath = localMCPSocketPath
        self.autoStartLocalMCPOnLaunch = UserDefaults.standard.bool(forKey: Self.autoStartLocalMCPDefaultsKey)

        let storedPort = UserDefaults.standard.integer(forKey: Self.httpMCPPortDefaultsKey)
        let resolvedPort = (storedPort >= Int(LocalHTTPMCPServer.validPortRange.lowerBound) && storedPort <= Int(LocalHTTPMCPServer.validPortRange.upperBound))
            ? UInt16(storedPort)
            : LocalHTTPMCPServer.defaultPort
        self.httpMCPPort = resolvedPort

        let persistToken = UserDefaults.standard.bool(forKey: Self.httpMCPPersistTokenDefaultsKey)
        self.persistHTTPBearerToken = persistToken
        if persistToken, let existingToken = Self.loadPersistedHTTPBearerTokenFromKeychain(), !existingToken.isEmpty {
            self.httpBearerToken = existingToken
        } else {
            let freshToken = LocalHTTPMCPServer.generateBearerToken()
            self.httpBearerToken = freshToken
            if persistToken {
                Self.saveHTTPBearerTokenToKeychain(freshToken)
            }
        }
        let savedClients = Self.loadNamedHTTPClients()
        self.namedHTTPClients = savedClients
        var loadedTokens: [UUID: String] = [:]
        for client in savedClients {
            if persistToken, let existing = Self.loadPersistedHTTPBearerTokenFromKeychain(account: Self.keychainAccount(for: client.id)), !existing.isEmpty {
                loadedTokens[client.id] = existing
            } else {
                let fresh = LocalHTTPMCPServer.generateBearerToken()
                loadedTokens[client.id] = fresh
                if persistToken {
                    Self.saveHTTPBearerTokenToKeychain(fresh, account: Self.keychainAccount(for: client.id))
                }
            }
        }
        self.namedHTTPTokens = loadedTokens

        let existing = UserDefaults.standard.string(forKey: Self.savedTunnelIDKey) ?? ""
        if existing.isEmpty,
           let legacy = UserDefaults.standard.string(forKey: Self.legacyTunnelIDKey),
           !legacy.isEmpty {
            UserDefaults.standard.set(legacy, forKey: Self.savedTunnelIDKey)
            self.tunnelID = legacy
        } else {
            self.tunnelID = existing
        }
        self.tunnelIDObserver = NotificationCenter.default.addObserver(
            forName: Self.tunnelIDDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let updated = UserDefaults.standard.string(forKey: Self.savedTunnelIDKey) ?? ""
                if self.tunnelID != updated {
                    self.tunnelID = updated
                }
            }
        }
    }

    // MARK: - Direct Local MCP Stdio

    func startLocalMCPIfAutoStartEnabled() {
        guard autoStartLocalMCPOnLaunch, !isLocalMCPListening else { return }
        startLocalMCP()
    }

    func startLocalMCP() {
        guard !isLocalMCPListening else { return }
        let listener = DarwinLocalMCPPeerListener(
            socketPath: localMCPSocketPath,
            dispatcher: dispatcher,
            onClientCountChanged: { [weak self] count in
                Task { @MainActor [weak self] in
                    self?.localMCPClientCount = count
                }
            }
        )
        if listener.start() {
            localListener = listener
            isLocalMCPListening = true
            localMCPStatusMessage = "Listening on \(localMCPSocketPath) (0600, same-UID attested)."
            activityLog.record(
                transport: .localUI,
                operation: "local_mcp.start",
                targetSummary: localMCPSocketPath,
                outcome: .succeeded,
                detail: "Started Direct Local MCP Stdio listener."
            )
        } else {
            localMCPStatusMessage = "Could not bind private local MCP socket at \(localMCPSocketPath)."
            activityLog.record(
                transport: .localUI,
                operation: "local_mcp.start",
                targetSummary: localMCPSocketPath,
                outcome: .failed,
                detail: "Failed to bind private local MCP socket."
            )
        }
    }

    func stopLocalMCP() {
        localListener?.stop()
        localListener = nil
        isLocalMCPListening = false
        localMCPClientCount = 0
        localMCPStatusMessage = "Direct Local MCP Stdio listener stopped."
        activityLog.record(
            transport: .localUI,
            operation: "local_mcp.stop",
            targetSummary: localMCPSocketPath,
            outcome: .succeeded,
            detail: "Stopped Direct Local MCP Stdio listener."
        )
    }

    static var resolvedMCPServerBinaryPath: String {
        let bundledHelper = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Helpers/ShermanStMCPServer", isDirectory: false)
        let siblingHelper = Bundle.main.executableURL?
            .deletingLastPathComponent()
            .appendingPathComponent("ShermanStMCPServer", isDirectory: false)
        if FileManager.default.isExecutableFile(atPath: bundledHelper.path) {
            return bundledHelper.path
        }
        if let siblingHelper, FileManager.default.isExecutableFile(atPath: siblingHelper.path) {
            return siblingHelper.path
        }
        return "/Applications/Sherman St.app/Contents/Helpers/ShermanStMCPServer"
    }

    var localMCPClientConfigJSON: String {
        AIClientConfigMerger.stdioConfigSnippet(
            for: .claudeDesktop,
            serverBinaryPath: Self.resolvedMCPServerBinaryPath
        )
    }

    func copyLocalMCPConfigToClipboard() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(localMCPClientConfigJSON, forType: .string)
        localMCPStatusMessage = "Copied Claude Desktop / Cursor MCP configuration snippet to clipboard."
    }

    // MARK: - Local Streamable HTTP MCP

    var httpMCPEndpointURLString: String {
        "http://127.0.0.1:\(httpMCPPort)/mcp"
    }

    var httpMCPClientConfigJSON: String {
        AIClientConfigMerger.streamableHTTPSnippet(port: httpMCPPort, bearerToken: httpBearerToken)
    }

    func startHTTPMCP() async {
        guard !isHTTPMCPListening else { return }
        let requestedPort = LocalHTTPMCPServer.clampedPort(httpMCPPort)
        let server = LocalHTTPMCPServer(
            port: requestedPort,
            bearerToken: httpBearerToken,
            additionalBindings: currentAdditionalHTTPBindings(),
            dispatcher: dispatcher,
            onRequestHandled: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.httpMCPRequestCount += 1
                }
            }
        )
        switch await server.start() {
        case .success(let actualPort):
            httpServer = server
            httpMCPPort = actualPort
            isHTTPMCPListening = true
            httpMCPStatusMessage = "Listening on http://127.0.0.1:\(actualPort)/mcp (Bearer auth + loopback only)."
            activityLog.record(
                transport: .localUI,
                operation: "http_mcp.start",
                targetSummary: "127.0.0.1:\(actualPort)",
                outcome: .succeeded,
                detail: "Started Local Streamable HTTP MCP server."
            )
        case .failure(let error):
            httpServer = nil
            isHTTPMCPListening = false
            httpMCPStatusMessage = "Could not bind HTTP MCP on 127.0.0.1:\(requestedPort): \(error.localizedDescription)"
            activityLog.record(
                transport: .localUI,
                operation: "http_mcp.start",
                targetSummary: "127.0.0.1:\(requestedPort)",
                outcome: .failed,
                detail: error.localizedDescription
            )
        }
    }

    func stopHTTPMCP() {
        httpServer?.stop()
        httpServer = nil
        isHTTPMCPListening = false
        httpMCPStatusMessage = "Local Streamable HTTP MCP server stopped."
        activityLog.record(
            transport: .localUI,
            operation: "http_mcp.stop",
            targetSummary: "127.0.0.1:\(httpMCPPort)",
            outcome: .succeeded,
            detail: "Stopped Local Streamable HTTP MCP server."
        )
    }

    func rotateHTTPBearerToken() {
        let fresh = LocalHTTPMCPServer.generateBearerToken()
        httpBearerToken = fresh
        syncHTTPServerBindings()
        syncPersistedHTTPBearerToken()
        httpMCPStatusMessage = "Rotated Local HTTP MCP Bearer token."
        activityLog.record(
            transport: .localUI,
            operation: "http_mcp.rotate_token",
            targetSummary: "127.0.0.1:\(httpMCPPort)",
            outcome: .succeeded,
            detail: "Rotated 256-bit Bearer authentication token."
        )
    }

    @discardableResult
    func addNamedHTTPClient(label: String) -> NamedHTTPMCPClient {
        let cleanLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let id = UUID()
        let slugBase = cleanLabel.lowercased().map { ch -> Character in
            ch.isLetter || ch.isNumber ? ch : "-"
        }
        let slugRaw = String(slugBase).split(separator: "-", omittingEmptySubsequences: true).joined(separator: "-")
        let instanceKey = slugRaw.isEmpty ? id.uuidString.lowercased().prefix(8).description : "\(slugRaw)-\(id.uuidString.lowercased().prefix(4))"
        let connID = ConnectionID(kind: .httpMCP, instanceKey: instanceKey)
        let entry = NamedHTTPMCPClient(id: id, label: cleanLabel.isEmpty ? "HTTP Client" : cleanLabel, connectionIDRaw: connID.rawValue, createdAt: Date())
        let token = LocalHTTPMCPServer.generateBearerToken()
        namedHTTPClients.append(entry)
        namedHTTPTokens[id] = token
        saveNamedHTTPClients()
        syncHTTPServerBindings()
        syncPersistedHTTPBearerToken()
        httpMCPStatusMessage = "Added HTTP client '\(entry.label)'."
        return entry
    }

    func rotateNamedHTTPClientToken(id: UUID) {
        guard namedHTTPClients.contains(where: { $0.id == id }) else { return }
        namedHTTPTokens[id] = LocalHTTPMCPServer.generateBearerToken()
        syncHTTPServerBindings()
        syncPersistedHTTPBearerToken()
        httpMCPStatusMessage = "Rotated Bearer token for named HTTP client."
    }

    func removeNamedHTTPClient(id: UUID) {
        namedHTTPClients.removeAll { $0.id == id }
        namedHTTPTokens.removeValue(forKey: id)
        saveNamedHTTPClients()
        syncHTTPServerBindings()
        let account = Self.keychainAccount(for: id)
        DispatchQueue.global(qos: .userInitiated).async {
            Self.deleteHTTPBearerTokenFromKeychain(account: account)
        }
        httpMCPStatusMessage = "Removed named HTTP client."
    }

    func bearerToken(forNamedClient id: UUID) -> String? {
        namedHTTPTokens[id]
    }

    private func currentAdditionalHTTPBindings() -> [HTTPBearerClientBinding] {
        namedHTTPClients.compactMap { client in
            guard let token = namedHTTPTokens[client.id], !token.isEmpty else { return nil }
            return HTTPBearerClientBinding(token: token, connectionID: client.connectionID, label: client.label)
        }
    }

    private func syncHTTPServerBindings() {
        httpServer?.updateClientBindings(primaryToken: httpBearerToken, additional: currentAdditionalHTTPBindings())
    }

    private func saveNamedHTTPClients() {
        if let data = try? JSONEncoder().encode(namedHTTPClients) {
            UserDefaults.standard.set(data, forKey: Self.httpMCPNamedClientsDefaultsKey)
        }
    }

    private nonisolated static func loadNamedHTTPClients() -> [NamedHTTPMCPClient] {
        guard let data = UserDefaults.standard.data(forKey: httpMCPNamedClientsDefaultsKey),
              let decoded = try? JSONDecoder().decode([NamedHTTPMCPClient].self, from: data) else {
            return []
        }
        return decoded
    }

    private nonisolated static func keychainAccount(for clientID: UUID) -> String {
        "http-mcp-client.\(clientID.uuidString.lowercased())"
    }

    func copyHTTPMCPConfigToClipboard() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(httpMCPClientConfigJSON, forType: .string)
        httpMCPStatusMessage = "Copied Streamable HTTP MCP config + Bearer header to clipboard."
    }

    func copyHTTPBearerTokenToClipboard() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(httpBearerToken, forType: .string)
        httpMCPStatusMessage = "Copied Bearer token to clipboard."
    }

    func copyHTTPMCPURLToClipboard() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(httpMCPEndpointURLString, forType: .string)
        httpMCPStatusMessage = "Copied Streamable HTTP endpoint URL to clipboard."
    }

    private func syncPersistedHTTPBearerToken() {
        let token = httpBearerToken
        let namedPairs: [(String, String)] = namedHTTPClients.compactMap { client in
            guard let t = namedHTTPTokens[client.id] else { return nil }
            return (Self.keychainAccount(for: client.id), t)
        }
        let shouldPersist = persistHTTPBearerToken
        DispatchQueue.global(qos: .userInitiated).async {
            if shouldPersist {
                Self.saveHTTPBearerTokenToKeychain(token)
                for (account, namedToken) in namedPairs {
                    Self.saveHTTPBearerTokenToKeychain(namedToken, account: account)
                }
            } else {
                Self.deleteHTTPBearerTokenFromKeychain()
                for (account, _) in namedPairs {
                    Self.deleteHTTPBearerTokenFromKeychain(account: account)
                }
            }
        }
    }

    private nonisolated static func baseHTTPTokenKeychainQuery(account: String = httpMCPKeychainAccount) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: httpMCPKeychainService,
            kSecAttrAccount as String: account
        ]
    }

    private nonisolated static func loadPersistedHTTPBearerTokenFromKeychain(account: String = httpMCPKeychainAccount) -> String? {
        var query = baseHTTPTokenKeychainQuery(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private nonisolated static func saveHTTPBearerTokenToKeychain(_ token: String, account: String = httpMCPKeychainAccount) {
        let data = Data(token.utf8)
        let query = baseHTTPTokenKeychainQuery(account: account)
        let update = [kSecValueData as String: data]
        let updateStatus = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if updateStatus == errSecItemNotFound {
            var attrs = query
            attrs[kSecValueData as String] = data
            attrs[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            _ = SecItemAdd(attrs as CFDictionary, nil)
        }
    }

    private nonisolated static func deleteHTTPBearerTokenFromKeychain(account: String = httpMCPKeychainAccount) {
        _ = SecItemDelete(baseHTTPTokenKeychainQuery(account: account) as CFDictionary)
    }

    // MARK: - OpenAI Secure MCP Tunnel

    func connectTunnel() {
        let trimmed = tunnelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("tunnel_"), trimmed.count >= 16 else {
            tunnelState = .error("Enter a valid OpenAI Secure MCP Tunnel ID (starting with 'tunnel_') first.")
            return
        }
        switch tunnelState {
        case .disconnected, .paused, .error:
            break
        case .connecting, .connected:
            return
        }

        tunnelState = .connecting
        let generationID = UUID().uuidString.lowercased()
        let store = DataProtectionKeychainCredentialStore.activeRuntimeStore()
        let authority = self.authority
        let dispatcher = self.dispatcher
        let leases = self.leases

        activityLog.record(
            transport: .localUI,
            operation: "tunnel.connect",
            targetSummary: trimmed,
            outcome: .succeeded,
            detail: "Initiated supervised OpenAI Secure MCP Tunnel session."
        )

        Thread.detachNewThread { [weak self] in
            // Verify runtime key presence off the main thread.
            guard case .success(true) = store.hasRuntimeKey() else {
                Task { @MainActor [weak self] in
                    self?.tunnelState = .error("No runtime key found in Keychain. Save one in Connection Settings first.")
                    self?.activeTunnelDriver = nil
                }
                return
            }
            let driver = DarwinTunnelClientSupervisorDriver(
                authority: authority,
                credentialStore: store,
                toolDispatcher: dispatcher
            )
            let coordinator = TunnelClientSupervisorCoordinator(
                tunnelID: trimmed,
                generationID: generationID,
                leases: leases,
                driver: driver
            )
            Task { @MainActor [weak self] in
                self?.activeTunnelDriver = driver
                self?.tunnelState = .connected(tunnelID: trimmed)
            }
            let result = coordinator.run()
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.activeTunnelDriver = nil
                if case .paused = self.tunnelState { return }
                switch result {
                case .cleaned:
                    self.tunnelState = .disconnected
                case .preserved:
                    self.tunnelState = .error("Tunnel exited with uncertain child state; session directory preserved for safety.")
                case .leaseAlreadyHeld:
                    self.tunnelState = .error("A prior tunnel generation still holds the lease for this Tunnel ID.")
                case .preparationFailed:
                    self.tunnelState = .error("Tunnel session preparation failed (check tunnel-client binary and Keychain).")
                }
            }
        }
    }

    func pauseTunnel() {
        activeTunnelDriver?.closePeer()
        activeTunnelDriver?.closeListener()
        tunnelState = .paused
        activityLog.record(
            transport: .localUI,
            operation: "tunnel.pause",
            targetSummary: tunnelID.isEmpty ? "-" : tunnelID,
            outcome: .succeeded,
            detail: "Paused Secure MCP Tunnel locally."
        )
    }

    func disconnectTunnel() {
        activeTunnelDriver?.closePeer()
        activeTunnelDriver?.closeListener()
        activeTunnelDriver = nil
        tunnelState = .disconnected
        activityLog.record(
            transport: .localUI,
            operation: "tunnel.disconnect",
            targetSummary: tunnelID.isEmpty ? "-" : tunnelID,
            outcome: .succeeded,
            detail: "Disconnected Secure MCP Tunnel."
        )
    }
}
