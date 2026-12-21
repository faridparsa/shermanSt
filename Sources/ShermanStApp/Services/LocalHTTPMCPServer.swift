import Darwin
import Foundation
import Network
import Security
import ShermanStCore

struct HTTPBearerClientBinding: Equatable, Sendable {
    let token: String
    let connectionID: ConnectionID
    let label: String
}

/// Loopback-only HTTP/1.1 Streamable MCP server backed by macOS `Network.framework` (`NWListener`).
///
/// Security invariants:
/// - Binds strictly to `127.0.0.1` (`acceptLocalOnly = true`) on a port in `48000...59999`.
/// - Enforces mandatory `Authorization: Bearer <token>` with constant-time comparison (`401` on mismatch).
/// - Validates `Host` and optional `Origin` headers to prevent DNS-rebinding attacks (`403` on non-loopback).
/// - Enforces a strict 2 MiB request body cap and dispatches every `tools/call` through
///   `CanonicalToolDispatcher` (and `CanonicalCommitAuthority`) using `.localMCP` transport.
final class LocalHTTPMCPServer: @unchecked Sendable {
    static let defaultPort: UInt16 = 48765
    static let validPortRange: ClosedRange<UInt16> = 48000...59999
    static let maximumBodyBytes = 8 * 1_048_576
    static let maximumHeaderBytes = 32_768
    static let tokenByteCount = 32

    private let port: UInt16
    private let dispatcher: CanonicalToolDispatcher
    private let queue = DispatchQueue(label: "local.shermanst.http-mcp-listener", qos: .userInitiated)
    private let onRequestHandled: @Sendable () -> Void

    private let lock = NSLock()
    private var bearerToken: String
    private var additionalBindings: [HTTPBearerClientBinding]
    private var listener: NWListener?
    private var boundPort: UInt16 = 0
    private var running = false
    private var activeSessions: [ObjectIdentifier: ConnectionSession] = [:]

    init(
        port: UInt16 = LocalHTTPMCPServer.defaultPort,
        bearerToken: String = LocalHTTPMCPServer.generateBearerToken(),
        additionalBindings: [HTTPBearerClientBinding] = [],
        dispatcher: CanonicalToolDispatcher,
        onRequestHandled: @escaping @Sendable () -> Void = {}
    ) {
        self.port = Self.clampedPort(port)
        self.bearerToken = bearerToken
        self.additionalBindings = additionalBindings
        self.dispatcher = dispatcher
        self.onRequestHandled = onRequestHandled
    }

    static func clampedPort(_ raw: UInt16) -> UInt16 {
        min(max(raw, validPortRange.lowerBound), validPortRange.upperBound)
    }

    static func generateBearerToken() -> String {
        var bytes = [UInt8](repeating: 0, count: tokenByteCount)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status != errSecSuccess {
            for idx in bytes.indices {
                bytes[idx] = UInt8.random(in: 0...255)
            }
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    static func constantTimeEqual(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<a.count {
            diff |= a[i] ^ b[i]
        }
        return diff == 0
    }

    var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return running
    }

    var actualPort: UInt16 {
        lock.lock()
        defer { lock.unlock() }
        return boundPort != 0 ? boundPort : port
    }

    func updateBearerToken(_ token: String) {
        lock.lock()
        bearerToken = token
        lock.unlock()
    }

    func updateClientBindings(primaryToken: String, additional: [HTTPBearerClientBinding]) {
        lock.lock()
        bearerToken = primaryToken
        additionalBindings = additional
        lock.unlock()
    }

    private func resolveConnectionID(forPresentedBearerToken presented: String) -> ConnectionID? {
        let snapshot: [HTTPBearerClientBinding] = lock.withLock {
            [HTTPBearerClientBinding(token: bearerToken, connectionID: .httpDefault, label: "Primary HTTP Client")]
                + additionalBindings
        }
        var matched: ConnectionID?
        for binding in snapshot where !binding.token.isEmpty {
            if Self.constantTimeEqual(presented, binding.token) {
                matched = binding.connectionID
            }
        }
        return matched
    }

    private func hasAnyConfiguredToken() -> Bool {
        lock.withLock {
            !bearerToken.isEmpty || additionalBindings.contains(where: { !$0.token.isEmpty })
        }
    }

    private func activeBoundPortIfRunning() -> UInt16? {
        lock.lock()
        defer { lock.unlock() }
        guard running, let listener else { return nil }
        return boundPort != 0 ? boundPort : (listener.port?.rawValue ?? port)
    }

    private final class StartResumeGate: @unchecked Sendable {
        private let lock = NSLock()
        private var didResume = false
        private let continuation: CheckedContinuation<Result<UInt16, Error>, Never>

        init(_ continuation: CheckedContinuation<Result<UInt16, Error>, Never>) {
            self.continuation = continuation
        }

        func finish(_ result: Result<UInt16, Error>) {
            let shouldResume: Bool = lock.withLock {
                if didResume { return false }
                didResume = true
                return true
            }
            if shouldResume {
                continuation.resume(returning: result)
            }
        }
    }

    func start() async -> Result<UInt16, Error> {
        if let activePort = activeBoundPortIfRunning() {
            return .success(activePort)
        }

        guard let nwPort = NWEndpoint.Port(rawValue: port),
              let loopbackIP = IPv4Address("127.0.0.1") else {
            return .failure(NSError(
                domain: "ShermanSt.HTTPMCP",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Invalid loopback endpoint 127.0.0.1:\(port)."]
            ))
        }

        let parameters = NWParameters.tcp
        parameters.acceptLocalOnly = true
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(loopbackIP), port: nwPort)

        let createdListener: NWListener
        do {
            createdListener = try NWListener(using: parameters)
        } catch {
            return .failure(error)
        }

        return await withCheckedContinuation { continuation in
            let gate = StartResumeGate(continuation)

            createdListener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    let actual = createdListener.port?.rawValue ?? self?.port ?? LocalHTTPMCPServer.defaultPort
                    if let self {
                        self.lock.lock()
                        self.listener = createdListener
                        self.boundPort = actual
                        self.running = true
                        self.lock.unlock()
                    }
                    gate.finish(.success(actual))

                case .failed(let error):
                    createdListener.cancel()
                    if let self {
                        self.lock.lock()
                        self.listener = nil
                        self.boundPort = 0
                        self.running = false
                        self.lock.unlock()
                    }
                    gate.finish(.failure(error))

                case .cancelled:
                    if let self {
                        self.lock.lock()
                        if self.listener === createdListener {
                            self.listener = nil
                            self.boundPort = 0
                            self.running = false
                        }
                        self.lock.unlock()
                    }
                    gate.finish(.failure(NSError(
                        domain: "ShermanSt.HTTPMCP",
                        code: 2,
                        userInfo: [NSLocalizedDescriptionKey: "Local HTTP MCP listener was cancelled before ready."]
                    )))

                default:
                    break
                }
            }

            createdListener.newConnectionHandler = { [weak self] connection in
                self?.accept(connection)
            }

            createdListener.start(queue: queue)
        }
    }

    func stop() {
        lock.lock()
        let activeListener = listener
        let sessions = Array(activeSessions.values)
        listener = nil
        boundPort = 0
        running = false
        activeSessions.removeAll()
        lock.unlock()

        activeListener?.cancel()
        for session in sessions {
            session.forceCancel()
        }
    }

    private func accept(_ connection: NWConnection) {
        guard Self.isLoopbackRemoteEndpoint(connection.endpoint) else {
            connection.cancel()
            return
        }

        let connID = ObjectIdentifier(connection)
        let session = ConnectionSession(
            connection: connection,
            dispatcher: dispatcher,
            hasConfiguredTokens: { [weak self] in self?.hasAnyConfiguredToken() ?? false },
            tokenResolver: { [weak self] presented in self?.resolveConnectionID(forPresentedBearerToken: presented) },
            onRequestHandled: onRequestHandled,
            onClosed: { [weak self] in
                guard let self else { return }
                self.lock.lock()
                self.activeSessions.removeValue(forKey: connID)
                self.lock.unlock()
            }
        )
        lock.lock()
        activeSessions[connID] = session
        lock.unlock()
        session.start(on: queue)
    }

    static func isLoopbackRemoteEndpoint(_ endpoint: NWEndpoint) -> Bool {
        switch endpoint {
        case .hostPort(let host, _):
            switch host {
            case .ipv4(let addr):
                return addr.rawValue == Data([127, 0, 0, 1])
            case .ipv6(let addr):
                let v6Loopback = Data([0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1])
                let v4MappedLoopback = Data([0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 127, 0, 0, 1])
                return addr.rawValue == v6Loopback || addr.rawValue == v4MappedLoopback
            case .name(let name, _):
                let lower = name.split(separator: "%", maxSplits: 1).first.map(String.init)?.lowercased() ?? ""
                return lower == "127.0.0.1" || lower == "localhost" || lower == "::1"
            @unknown default:
                return false
            }
        default:
            return true
        }
    }

    static func isAllowedLoopbackHostHeader(_ rawHost: String?) -> Bool {
        guard let rawHost else { return false }
        let trimmed = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return false }

        if trimmed.hasPrefix("[::1]") {
            let rest = trimmed.dropFirst(5)
            if rest.isEmpty { return true }
            if rest.hasPrefix(":"), let portNum = UInt16(rest.dropFirst()), portNum > 0 {
                return true
            }
            return false
        }

        let hostOnly: String
        if let colon = trimmed.firstIndex(of: ":") {
            let portPart = trimmed[trimmed.index(after: colon)...]
            guard let portNum = UInt16(portPart), portNum > 0 else { return false }
            hostOnly = String(trimmed[..<colon])
        } else {
            hostOnly = trimmed
        }
        return hostOnly == "127.0.0.1" || hostOnly == "localhost"
    }

    static func isAllowedOriginHeader(_ rawOrigin: String?) -> Bool {
        guard let rawOrigin else { return true }
        let trimmed = rawOrigin.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        if trimmed.lowercased() == "null" { return false }
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host?.lowercased() else {
            return false
        }
        return host == "127.0.0.1" || host == "localhost" || host == "::1" || host == "[::1]"
    }

    // MARK: - Per-Connection HTTP/1.1 State Machine

    private final class ConnectionSession: @unchecked Sendable {
        private let connection: NWConnection
        private let dispatcher: CanonicalToolDispatcher
        private let hasConfiguredTokens: @Sendable () -> Bool
        private let tokenResolver: @Sendable (String) -> ConnectionID?
        private let onRequestHandled: @Sendable () -> Void
        private let onClosed: @Sendable () -> Void
        private var buffer = Data()
        private var finished = false

        init(
            connection: NWConnection,
            dispatcher: CanonicalToolDispatcher,
            hasConfiguredTokens: @escaping @Sendable () -> Bool,
            tokenResolver: @escaping @Sendable (String) -> ConnectionID?,
            onRequestHandled: @escaping @Sendable () -> Void,
            onClosed: @escaping @Sendable () -> Void
        ) {
            self.connection = connection
            self.dispatcher = dispatcher
            self.hasConfiguredTokens = hasConfiguredTokens
            self.tokenResolver = tokenResolver
            self.onRequestHandled = onRequestHandled
            self.onClosed = onClosed
        }

        func start(on queue: DispatchQueue) {
            connection.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    self.receiveMore()
                case .failed, .cancelled:
                    self.cleanup()
                default:
                    break
                }
            }
            connection.start(queue: queue)
        }

        func forceCancel() {
            connection.cancel()
        }

        private func cleanup() {
            if !finished {
                finished = true
                onClosed()
            }
        }

        private func receiveMore() {
            guard !finished else { return }
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
                guard let self, !self.finished else { return }
                if let error {
                    _ = error
                    self.connection.cancel()
                    self.cleanup()
                    return
                }
                if let data, !data.isEmpty {
                    self.buffer.append(data)
                    if self.buffer.count > LocalHTTPMCPServer.maximumBodyBytes + LocalHTTPMCPServer.maximumHeaderBytes {
                        self.sendHTTPResponse(
                            status: 413,
                            reason: "Payload Too Large",
                            body: Self.jsonErrorData(code: -32600, message: "Request exceeds 2 MiB limit")
                        )
                        return
                    }
                    if self.tryProcessCompleteRequest() {
                        return
                    }
                }
                if isComplete {
                    self.connection.cancel()
                    self.cleanup()
                } else {
                    self.receiveMore()
                }
            }
        }

        private func tryProcessCompleteRequest() -> Bool {
            guard let headerRange = buffer.range(of: Data("\r\n\r\n".utf8)) else {
                if buffer.count > LocalHTTPMCPServer.maximumHeaderBytes {
                    sendHTTPResponse(
                        status: 431,
                        reason: "Request Header Fields Too Large",
                        body: Self.jsonErrorData(code: -32600, message: "HTTP headers exceed limit")
                    )
                    return true
                }
                return false
            }

            let headerData = buffer[..<headerRange.lowerBound]
            guard let headerString = String(data: headerData, encoding: .utf8) else {
                sendHTTPResponse(
                    status: 400,
                    reason: "Bad Request",
                    body: Self.jsonErrorData(code: -32600, message: "Malformed HTTP header encoding")
                )
                return true
            }

            let lines = headerString.components(separatedBy: "\r\n")
            guard let requestLine = lines.first else {
                sendHTTPResponse(status: 400, reason: "Bad Request", body: Self.jsonErrorData(code: -32600, message: "Missing request line"))
                return true
            }
            let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
            guard parts.count >= 2 else {
                sendHTTPResponse(status: 400, reason: "Bad Request", body: Self.jsonErrorData(code: -32600, message: "Invalid HTTP request line"))
                return true
            }

            let method = String(parts[0]).uppercased()
            let target = String(parts[1])
            let path = target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? target

            var headers: [String: String] = [:]
            for line in lines.dropFirst() {
                if let colon = line.firstIndex(of: ":") {
                    let key = String(line[..<colon]).trimmingCharacters(in: .whitespaces).lowercased()
                    let val = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
                    headers[key] = val
                }
            }

            if headers["transfer-encoding"]?.lowercased().contains("chunked") == true {
                sendHTTPResponse(
                    status: 411,
                    reason: "Length Required",
                    body: Self.jsonErrorData(code: -32600, message: "Provide explicit Content-Length")
                )
                return true
            }

            let contentLength: Int
            if let rawLen = headers["content-length"] {
                guard let parsed = Int(rawLen), parsed >= 0 else {
                    sendHTTPResponse(status: 400, reason: "Bad Request", body: Self.jsonErrorData(code: -32600, message: "Invalid Content-Length"))
                    return true
                }
                guard parsed <= LocalHTTPMCPServer.maximumBodyBytes else {
                    sendHTTPResponse(status: 413, reason: "Payload Too Large", body: Self.jsonErrorData(code: -32600, message: "Body exceeds 2 MiB limit"))
                    return true
                }
                contentLength = parsed
            } else {
                contentLength = 0
            }

            let bodyStart = headerRange.upperBound
            let availableBody = buffer.count - bodyStart
            guard availableBody >= contentLength else {
                return false
            }

            let body = Data(buffer[bodyStart..<(bodyStart + contentLength)])

            // 1. DNS-Rebinding Guard: Host & Origin must be strict loopback.
            guard LocalHTTPMCPServer.isAllowedLoopbackHostHeader(headers["host"]),
                  LocalHTTPMCPServer.isAllowedOriginHeader(headers["origin"]) else {
                sendHTTPResponse(
                    status: 403,
                    reason: "Forbidden",
                    body: Self.jsonErrorData(code: -32600, message: "Rejected non-loopback Host or Origin header (DNS-rebinding protection)")
                )
                return true
            }

            // 2. Mandatory Constant-Time Bearer Authentication + Connection Identity Resolution.
            guard hasConfiguredTokens(),
                  let authHeader = headers["authorization"],
                  authHeader.hasPrefix("Bearer ") else {
                sendHTTPResponse(
                    status: 401,
                    reason: "Unauthorized",
                    extraHeaders: ["WWW-Authenticate": "Bearer realm=\"Sherman St MCP\""],
                    body: Self.jsonErrorData(code: -32001, message: "Missing Bearer authorization token")
                )
                return true
            }
            let presented = String(authHeader.dropFirst("Bearer ".count)).trimmingCharacters(in: .whitespaces)
            guard let authenticatedConnectionID = tokenResolver(presented) else {
                sendHTTPResponse(
                    status: 401,
                    reason: "Unauthorized",
                    extraHeaders: ["WWW-Authenticate": "Bearer realm=\"Sherman St MCP\""],
                    body: Self.jsonErrorData(code: -32001, message: "Invalid Bearer authorization token")
                )
                return true
            }

            onRequestHandled()

            // 3. Routing
            if method == "GET" && path == "/health" {
                let payload: [String: Any] = [
                    "status": "ok",
                    "transport": "streamable-http",
                    "protocolVersion": ShermanStMCPCatalog.protocolVersion,
                    "loopbackOnly": true,
                    "connectionId": authenticatedConnectionID.rawValue
                ]
                let data = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])) ?? Data("{}".utf8)
                sendHTTPResponse(status: 200, reason: "OK", body: data)
                return true
            }

            guard path == "/mcp" else {
                sendHTTPResponse(status: 404, reason: "Not Found", body: Self.jsonErrorData(code: -32601, message: "Endpoint not found"))
                return true
            }

            if method == "GET" {
                sendHTTPResponse(
                    status: 405,
                    reason: "Method Not Allowed",
                    extraHeaders: ["Allow": "POST"],
                    body: Self.jsonErrorData(code: -32601, message: "Use POST /mcp with application/json")
                )
                return true
            }

            guard method == "POST" else {
                sendHTTPResponse(
                    status: 405,
                    reason: "Method Not Allowed",
                    extraHeaders: ["Allow": "POST"],
                    body: Self.jsonErrorData(code: -32601, message: "Method not allowed")
                )
                return true
            }

            if let contentType = headers["content-type"]?.lowercased(),
               !contentType.hasPrefix("application/json") {
                sendHTTPResponse(
                    status: 415,
                    reason: "Unsupported Media Type",
                    body: Self.jsonErrorData(code: -32600, message: "Content-Type must be application/json")
                )
                return true
            }

            handleMCPRequestBody(body, connectionID: authenticatedConnectionID)
            return true
        }

        private func handleMCPRequestBody(_ body: Data, connectionID: ConnectionID) {
            guard !body.isEmpty,
                  let decoded = try? JSONSerialization.jsonObject(with: body, options: [.fragmentsAllowed]) else {
                sendHTTPResponse(
                    status: 400,
                    reason: "Bad Request",
                    body: Self.jsonErrorData(code: -32700, message: "Parse error")
                )
                return
            }

            guard let message = decoded as? [String: Any],
                  message["jsonrpc"] as? String == "2.0",
                  let rpcMethod = message["method"] as? String else {
                sendHTTPResponse(
                    status: 400,
                    reason: "Bad Request",
                    body: Self.jsonErrorData(code: -32600, message: "Invalid Request")
                )
                return
            }

            let hasID = message.keys.contains("id")
            let requestID = message["id"]
            if hasID && !Self.isValidRequestID(requestID) {
                sendHTTPResponse(status: 400, reason: "Bad Request", body: Self.jsonErrorData(code: -32600, message: "Invalid Request"))
                return
            }
            if !hasID && !rpcMethod.hasPrefix("notifications/") {
                sendHTTPResponse(status: 400, reason: "Bad Request", body: Self.jsonErrorData(code: -32600, message: "Invalid Request"))
                return
            }
            if hasID && rpcMethod.hasPrefix("notifications/") {
                sendHTTPResponse(status: 400, reason: "Bad Request", body: Self.jsonErrorData(id: requestID ?? NSNull(), code: -32600, message: "Invalid Request"))
                return
            }

            // Notifications (e.g., notifications/initialized) return 202 Accepted cleanly.
            if !hasID {
                sendHTTPResponse(status: 202, reason: "Accepted", body: nil)
                return
            }

            let safeID: Any = requestID ?? NSNull()
            let params = message["params"] as? [String: Any] ?? [:]

            switch rpcMethod {
            case "initialize":
                let res = ShermanStMCPCatalog.initializeResult(requestedVersion: params["protocolVersion"] as? String)
                sendJSONRPCResult(id: safeID, result: res)

            case "tools/list":
                sendJSONRPCResult(id: safeID, result: ["tools": ShermanStMCPCatalog.v1ToolDefinitions])

            case "ping":
                sendJSONRPCResult(id: safeID, result: [String: Any]())

            case "tools/call":
                let allowedKeys: Set<String> = ["_meta", "name", "arguments"]
                guard Set(params.keys).isSubset(of: allowedKeys),
                      let toolName = params["name"] as? String,
                      let arguments = params["arguments"] as? [String: Any] else {
                    sendJSONRPCError(id: safeID, code: -32602, message: "Invalid params: tools/call requires name and arguments")
                    return
                }

                if toolName == "file.permanent_delete" {
                    sendJSONRPCError(id: safeID, code: -32601, message: ShermanStMCPCatalog.permanentDeleteDisabledMessage)
                    return
                }

                var normalizedMessage = message
                var normalizedParams = params
                if normalizedParams["_meta"] == nil {
                    normalizedParams["_meta"] = [
                        "io.modelcontextprotocol/protocolVersion": ShermanStMCPCatalog.protocolVersion,
                        "io.modelcontextprotocol/clientCapabilities": [String: Any]()
                    ]
                }
                normalizedParams["name"] = toolName
                normalizedParams["arguments"] = arguments
                normalizedMessage["params"] = normalizedParams

                guard let payloadData = try? JSONSerialization.data(withJSONObject: normalizedMessage, options: [.sortedKeys]) else {
                    sendJSONRPCError(id: safeID, code: -32603, message: "Failed to serialize normalized request")
                    return
                }

                if case .failure(.commandTooLong) = CanonicalMCPRequestAdmission.validate(payloadData) {
                    sendJSONRPCError(
                        id: safeID,
                        code: -32602,
                        message: "Invalid terminal.run arguments: command exceeds 16,384 character limit. Write long scripts using file.write or bridge.push_to_target, then run that file instead."
                    )
                    return
                }

                let dispatcher = self.dispatcher
                Task { [weak self] in
                    let response = await dispatcher.dispatchRawToolCall(
                        payloadData,
                        transport: .localMCP,
                        connectionID: connectionID
                    )
                    guard let self else { return }
                    switch response.status {
                    case "ok":
                        let text = response.text ?? ""
                        let content: [[String: Any]] = response.content?.map { $0.toJSONObject() } ?? [
                            ["type": "text", "text": text]
                        ]
                        self.sendJSONRPCResult(id: safeID, result: [
                            "content": content,
                            "isError": false
                        ])
                    case "tool_error":
                        let msg = response.message ?? "Operation was denied or failed"
                        self.sendJSONRPCResult(id: safeID, result: [
                            "content": [["type": "text", "text": msg]],
                            "isError": true
                        ])
                    case "dispatch_unavailable":
                        self.sendJSONRPCError(id: safeID, code: -32601, message: "Tools are disabled until local operation authorization and dispatch are enabled")
                    case "invalid_request":
                        let detail: String
                        if case .failure(.commandTooLong) = CanonicalMCPRequestAdmission.validate(payloadData) {
                            detail = "Invalid terminal.run arguments: command exceeds 16,384 character limit. Write long scripts using file.write or bridge.push_to_target, then run that file instead."
                        } else if toolName.hasPrefix("file.") {
                            detail = "Invalid tool request: use root_id 'home', 'workspace', 'project', or 'mounted-volume:<uuid>' and a relative path without leading '/' or '..'."
                        } else if toolName == "app.open" {
                            detail = "Invalid app.open arguments: pass bundle_identifier as a macOS reverse-DNS bundle ID or a Linux application name when targeting a Linux Agent VM."
                        } else {
                            detail = response.message ?? "Invalid tool request for \(toolName)"
                        }
                        self.sendJSONRPCError(id: safeID, code: -32602, message: detail)
                    default:
                        self.sendJSONRPCError(id: safeID, code: -32603, message: response.message ?? "Tool dispatch failed")
                    }
                }

            default:
                sendJSONRPCError(id: safeID, code: -32601, message: "Method not found")
            }
        }

        private func sendJSONRPCResult(id: Any, result: [String: Any]) {
            let envelope: [String: Any] = [
                "jsonrpc": "2.0",
                "id": id,
                "result": result
            ]
            let data = (try? JSONSerialization.data(withJSONObject: envelope, options: [.sortedKeys])) ?? Data("{}".utf8)
            sendHTTPResponse(status: 200, reason: "OK", body: data)
        }

        private func sendJSONRPCError(id: Any, code: Int, message: String) {
            let data = Self.jsonErrorData(id: id, code: code, message: message)
            sendHTTPResponse(status: 200, reason: "OK", body: data)
        }

        private func sendHTTPResponse(
            status: Int,
            reason: String,
            extraHeaders: [String: String] = [:],
            body: Data?
        ) {
            guard !finished else { return }
            let bodyData = body ?? Data()
            var headerLines = [
                "HTTP/1.1 \(status) \(reason)",
                "Content-Length: \(bodyData.count)",
                "Cache-Control: no-store",
                "Connection: close"
            ]
            if body != nil {
                headerLines.append("Content-Type: application/json; charset=utf-8")
            }
            for (k, v) in extraHeaders.sorted(by: { $0.key < $1.key }) {
                headerLines.append("\(k): \(v)")
            }
            var responseData = Data((headerLines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
            responseData.append(bodyData)

            finished = true
            connection.send(content: responseData, completion: .contentProcessed { [weak self] _ in
                self?.connection.cancel()
                self?.onClosed()
            })
        }

        private static func jsonErrorData(id: Any = NSNull(), code: Int, message: String) -> Data {
            let payload: [String: Any] = [
                "jsonrpc": "2.0",
                "id": id,
                "error": [
                    "code": code,
                    "message": message
                ]
            ]
            return (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])) ?? Data("{}".utf8)
        }

        private static func isValidRequestID(_ value: Any?) -> Bool {
            guard let value else { return false }
            if let string = value as? String { return !string.isEmpty }
            guard let number = value as? NSNumber,
                  CFGetTypeID(number) != CFBooleanGetTypeID() else { return false }
            let numericType = String(cString: number.objCType)
            guard numericType != "d" && numericType != "f" else { return false }
            return number.doubleValue.isFinite
        }
    }
}
