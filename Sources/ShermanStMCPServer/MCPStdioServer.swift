import CoreFoundation
import Darwin
import Foundation
import ShermanStCore

/// Dual-transport MCP stdio server supporting both OpenAI Secure MCP Tunnel
/// (--peer-socket) and direct local MCP stdio clients (--local-mode, e.g.,
/// Claude Desktop, Cursor). Every tool call is forwarded over an attested
/// local Unix socket to the Sherman St app's CanonicalCommitAuthority.
struct MCPStdioServer {
    enum Mode {
        case tunnelPeer
        case localStdio
    }

    static let protocolVersion = ShermanStMCPCatalog.protocolVersion
    static let supportedLocalProtocolVersions = ShermanStMCPCatalog.supportedLocalProtocolVersions
    static let maximumMessageBytes = 8 * 1_048_576

    private let output = FileHandle.standardOutput
    private let diagnostics = FileHandle.standardError
    private let peerSocketPath: String
    private let mode: Mode
    private let connectionID: String?

    init(peerSocketPath: String, mode: Mode = .tunnelPeer, connectionID: String? = nil) {
        self.peerSocketPath = peerSocketPath
        self.mode = mode
        let trimmed = connectionID?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.connectionID = (trimmed?.isEmpty == false) ? trimmed : nil
    }

    #if DEBUG
    func runStdioForTesting(peerFD: Int32) -> Int32 {
        let controlClient = MCPPeerControlClient(fileDescriptor: peerFD)
        if mode == .localStdio, let connectionID {
            if case .failure = controlClient.sendClientIdentity(connectionID) {
                log("Failed to transmit client identity over local peer control channel")
                return 78
            }
        }
        return runStdio(peerFD: peerFD, controlClient: controlClient)
    }
    #endif

    func run() -> Int32 {
        if mode == .tunnelPeer {
            guard getenv("CONTROL_PLANE_API_KEY") == nil,
                  getenv("OPENAI_API_KEY") == nil else {
                log("Refusing stdio startup because a control-plane credential was inherited in the environment")
                return 78
            }
        }
        guard let peerFD = establishAttestedPeerConnection() else {
            log("Refusing stdio startup because the Sherman St app peer handshake failed (is Sherman St running with the listener active?)")
            return 78
        }
        defer { _ = Darwin.close(peerFD) }
        let controlClient = MCPPeerControlClient(fileDescriptor: peerFD)
        if mode == .localStdio, let connectionID {
            if case .failure = controlClient.sendClientIdentity(connectionID) {
                log("Failed to transmit client identity over local peer control channel")
                return 78
            }
        }
        return runStdio(peerFD: peerFD, controlClient: controlClient)
    }

    private func hasCanonicalParentPath(_ path: String) -> Bool {
        guard path.hasPrefix("/"), !path.contains("\0"), !path.contains("//"),
              let separator = path.lastIndex(of: "/"), separator != path.startIndex else {
            return false
        }
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !components.contains("."),
              !components.contains(".."),
              components.last?.isEmpty == false else { return false }
        let parent = String(path[..<separator])
        guard let resolved = realpath(parent, nil) else { return false }
        let canonicalParent = String(cString: resolved)
        free(resolved)
        return canonicalParent == parent
    }

    private func establishAttestedPeerConnection() -> Int32? {
        guard hasCanonicalParentPath(peerSocketPath) else { return nil }
        let pathBytes = Array(peerSocketPath.utf8CString)
        var address = sockaddr_un()
        let pathCapacity = MemoryLayout.size(ofValue: address.sun_path)
        let addressLength = MemoryLayout<UInt8>.size + MemoryLayout<sa_family_t>.size + pathBytes.count
        guard pathBytes.count <= pathCapacity, addressLength <= Int(UInt8.max) else {
            return nil
        }
        address.sun_len = UInt8(addressLength)
        address.sun_family = sa_family_t(AF_UNIX)
        let copied = withUnsafeMutableBytes(of: &address.sun_path) { raw in
            guard pathBytes.count <= raw.count else { return false }
            for (index, byte) in pathBytes.enumerated() {
                raw[index] = UInt8(bitPattern: byte)
            }
            return true
        }
        guard copied else { return nil }

        let descriptor = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return nil }
        guard fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0 else {
            _ = Darwin.close(descriptor)
            return nil
        }
        var noSignal: Int32 = 1
        let noSignalSet = withUnsafePointer(to: &noSignal) {
            setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, $0, socklen_t(MemoryLayout<Int32>.size))
        } == 0
        guard noSignalSet else {
            _ = Darwin.close(descriptor)
            return nil
        }

        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(addressLength))
            }
        }
        guard connected == 0 else {
            _ = Darwin.close(descriptor)
            return nil
        }

        guard writeAll(TunnelPeerHandshake.helloLine, to: descriptor),
              let response = readLine(from: descriptor, maximumBytes: TunnelPeerHandshake.maximumLineBytes),
              TunnelPeerHandshake.isReady(response) else {
            _ = Darwin.close(descriptor)
            return nil
        }
        return descriptor
    }

    private func writeAll(_ data: Data, to descriptor: Int32) -> Bool {
        data.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return false }
            var offset = 0
            while offset < rawBuffer.count {
                let written = Darwin.write(
                    descriptor,
                    baseAddress.advanced(by: offset),
                    rawBuffer.count - offset
                )
                if written < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                guard written > 0 else { return false }
                offset += written
            }
            return true
        }
    }

    private func readLine(from descriptor: Int32, maximumBytes: Int) -> Data? {
        var line = Data()
        var byte: UInt8 = 0
        while line.count <= maximumBytes {
            let count = Darwin.read(descriptor, &byte, 1)
            if count < 0 {
                if errno == EINTR { continue }
                return nil
            }
            guard count == 1 else { return nil }
            if byte == 0x0A {
                if line.last == 0x0D { line.removeLast() }
                return line
            }
            line.append(byte)
        }
        return nil
    }

    private func runStdio(peerFD: Int32, controlClient: MCPPeerControlClient) -> Int32 {
        var pending = Data()
        while true {
            var descriptors = [
                pollfd(fd: STDIN_FILENO, events: Int16(POLLIN | POLLHUP | POLLERR), revents: 0),
                pollfd(fd: peerFD, events: Int16(POLLIN | POLLHUP | POLLERR), revents: 0)
            ]
            let pollResult = Darwin.poll(&descriptors, nfds_t(descriptors.count), -1)
            if pollResult < 0 {
                if errno == EINTR { continue }
                log("Stdio poll failed")
                return 1
            }

            let peerEvents = descriptors[1].revents
            if peerEvents & Int16(POLLHUP | POLLERR | POLLNVAL) != 0 {
                log("App-side peer connection closed")
                return 78
            }
            if peerEvents & Int16(POLLIN) != 0 {
                var unexpectedByte: UInt8 = 0
                let count = Darwin.read(peerFD, &unexpectedByte, 1)
                if count <= 0 {
                    log("App-side peer connection closed")
                } else {
                    log("Unexpected app-side peer data outside request/response cycle")
                }
                return 78
            }

            let inputEvents = descriptors[0].revents
            if inputEvents & Int16(POLLERR | POLLNVAL) != 0 {
                log("Stdio input descriptor failed")
                return 1
            }
            guard inputEvents & Int16(POLLIN | POLLHUP) != 0 else { continue }

            var buffer = [UInt8](repeating: 0, count: 8_192)
            let count = Darwin.read(STDIN_FILENO, &buffer, buffer.count)
            if count < 0 {
                if errno == EINTR { continue }
                log("Stdio read failed")
                return 1
            }
            if count == 0 {
                if !pending.isEmpty {
                    log("Rejected unterminated stdio message at EOF")
                    return 1
                }
                return 0
            }

            for byte in buffer.prefix(count) {
                if byte == 0x0A {
                    var line = pending
                    pending.removeAll(keepingCapacity: true)
                    if line.last == 0x0D { line.removeLast() }
                    process(line, controlClient: controlClient)
                } else {
                    pending.append(byte)
                    if pending.count > Self.maximumMessageBytes {
                        log("Rejected stdio message exceeding the 1 MiB limit")
                        return 1
                    }
                }
            }
        }
    }

    private func process(_ line: Data, controlClient: MCPPeerControlClient) {
        guard !line.isEmpty else {
            sendError(id: NSNull(), code: -32700, message: "Parse error")
            return
        }

        let decoded: Any
        do {
            decoded = try JSONSerialization.jsonObject(with: line, options: [.fragmentsAllowed])
        } catch {
            sendError(id: NSNull(), code: -32700, message: "Parse error")
            return
        }

        guard let message = decoded as? [String: Any],
              message["jsonrpc"] as? String == "2.0",
              let method = message["method"] as? String else {
            sendError(id: NSNull(), code: -32600, message: "Invalid Request")
            return
        }

        let hasID = message.keys.contains("id")
        let requestID = message["id"]
        if hasID && !isValidRequestID(requestID) {
            sendError(id: NSNull(), code: -32600, message: "Invalid Request")
            return
        }
        if !hasID && !method.hasPrefix("notifications/") {
            sendError(id: NSNull(), code: -32600, message: "Invalid Request")
            return
        }
        if hasID && method.hasPrefix("notifications/") {
            sendError(id: requestID ?? NSNull(), code: -32600, message: "Invalid Request")
            return
        }

        if !hasID {
            return
        }

        let params = message["params"] as? [String: Any] ?? [:]

        // Standard MCP initialize handshake (supported in local stdio mode and standard clients).
        if mode == .localStdio && method == "initialize" {
            sendResult(
                id: requestID ?? NSNull(),
                result: ShermanStMCPCatalog.initializeResult(requestedVersion: params["protocolVersion"] as? String)
            )
            return
        }

        // In tunnelPeer mode, enforce strict 2026-07-28 params._meta contract.
        if mode == .tunnelPeer {
            guard let metadata = params["_meta"] as? [String: Any],
                  let requestedVersion = metadata["io.modelcontextprotocol/protocolVersion"] as? String,
                  metadata["io.modelcontextprotocol/clientCapabilities"] is [String: Any] else {
                sendError(id: requestID ?? NSNull(), code: -32602, message: "Invalid params: protocolVersion and clientCapabilities are required in params._meta")
                return
            }

            if let clientInfo = metadata["io.modelcontextprotocol/clientInfo"], !(clientInfo is [String: Any]) {
                sendError(id: requestID ?? NSNull(), code: -32602, message: "Invalid params: clientInfo must be an object")
                return
            }

            guard requestedVersion == Self.protocolVersion else {
                sendError(
                    id: requestID ?? NSNull(),
                    code: -32022,
                    message: "Unsupported protocol version",
                    data: [
                        "supported": [Self.protocolVersion],
                        "requested": requestedVersion
                    ]
                )
                return
            }
        }

        switch method {
        case "server/discover":
            if mode == .tunnelPeer {
                guard params.keys.allSatisfy({ $0 == "_meta" }) else {
                    sendError(id: requestID ?? NSNull(), code: -32602, message: "server/discover accepts only params._meta")
                    return
                }
            }
            sendResult(id: requestID ?? NSNull(), result: [
                "resultType": "complete",
                "supportedVersions": [Self.protocolVersion],
                "capabilities": [
                    "tools": ["listChanged": false]
                ],
                "_meta": serverMetadata,
                "instructions": "Sherman St enforces local Mac authorization via CanonicalCommitAuthority. Call run.start at the beginning of a user task with a clear title and the user's prompt/goal, and call run.complete when finished with a concise result summary and outcome so the user can review it directly in Sherman St.",
                "ttlMs": 0,
                "cacheScope": "private"
            ])

        case "tools/list":
            sendResult(id: requestID ?? NSNull(), result: [
                "tools": Self.v1ToolDefinitions
            ])

        case "ping":
            if mode == .tunnelPeer {
                sendResult(id: requestID ?? NSNull(), result: [
                    "resultType": "complete",
                    "_meta": serverMetadata
                ])
            } else {
                sendResult(id: requestID ?? NSNull(), result: [String: Any]())
            }

        case "tools/call":
            let allowedKeys: Set<String> = mode == .tunnelPeer
                ? Set(["_meta", "name", "arguments"])
                : Set(["_meta", "name", "arguments"])
            guard Set(params.keys).isSubset(of: allowedKeys),
                  let toolName = params["name"] as? String,
                  let arguments = params["arguments"] as? [String: Any] else {
                sendError(id: requestID ?? NSNull(), code: -32602, message: "Invalid params: tools/call requires name and arguments")
                return
            }
            if mode == .tunnelPeer && params["_meta"] == nil {
                sendError(id: requestID ?? NSNull(), code: -32602, message: "Invalid params: tools/call requires _meta, name, and arguments")
                return
            }

            if toolName == "file.permanent_delete" {
                sendError(
                    id: requestID ?? NSNull(),
                    code: -32601,
                    message: ShermanStMCPCatalog.permanentDeleteDisabledMessage
                )
                return
            }

            // Normalize local-mode tools/call payloads so the app-side frame
            // always carries canonical JSON-RPC with _meta when absent.
            let forwardPayload: Data
            if mode == .localStdio && params["_meta"] == nil {
                var normalizedMessage = message
                var normalizedParams = params
                normalizedParams["_meta"] = [
                    "io.modelcontextprotocol/protocolVersion": Self.protocolVersion,
                    "io.modelcontextprotocol/clientCapabilities": [String: Any]()
                ]
                normalizedParams["name"] = toolName
                normalizedParams["arguments"] = arguments
                normalizedMessage["params"] = normalizedParams
                guard let encoded = try? JSONSerialization.data(withJSONObject: normalizedMessage, options: [.sortedKeys]) else {
                    sendError(id: requestID ?? NSNull(), code: -32603, message: "Failed to serialize normalized request")
                    return
                }
                forwardPayload = encoded
            } else {
                forwardPayload = line
            }

            switch controlClient.sendRequest(forwardPayload) {
            case .failure:
                log("Unable to forward tools/call to the app admission channel")
                controlClient.close()
                sendError(id: requestID ?? NSNull(), code: -32001, message: "Local app admission channel is unavailable")
                return
            case .success:
                break
            }
            switch controlClient.receiveAdmission(timeoutMilliseconds: 130_000) {
            case let .success(frame):
                guard let admission = try? JSONSerialization.jsonObject(with: frame.payload) as? [String: Any],
                      let status = admission["status"] as? String else {
                    log("App returned a malformed admission response")
                    controlClient.close()
                    sendError(id: requestID ?? NSNull(), code: -32603, message: "Invalid app admission response")
                    return
                }
                switch status {
                case "ok":
                    let text = (admission["text"] as? String) ?? ""
                    let content: [[String: Any]] = (admission["content"] as? [[String: Any]]) ?? [
                        ["type": "text", "text": text]
                    ]
                    sendResult(id: requestID ?? NSNull(), result: [
                        "content": content,
                        "isError": false
                    ])
                case "tool_error":
                    let message = (admission["message"] as? String) ?? "Operation was denied or failed"
                    sendResult(id: requestID ?? NSNull(), result: [
                        "content": [["type": "text", "text": message]],
                        "isError": true
                    ])
                case "dispatch_unavailable":
                    sendError(id: requestID ?? NSNull(), code: -32601, message: "Tools are disabled until local operation authorization and dispatch are enabled")
                case "invalid_request":
                    let code = (admission["code"] as? String) ?? "invalid_request"
                    let detail: String
                    if code == "commandTooLong" {
                        detail = "INVALID_ARGUMENT: terminal.run command exceeds the maximum 16,384-character limit. Write or push larger scripts using file.write(root_id: \"target\", ...) or bridge.push_to_target and execute the script file instead."
                    } else if code == "invalidArguments" && toolName.hasPrefix("file.") {
                        detail = "Invalid tool request (invalidArguments): use root_id 'home', 'workspace', 'project', or 'mounted-volume:<uuid>' and a relative path without leading '/' or '..' (e.g., 'Downloads' instead of '/Users/.../Downloads')."
                    } else if code == "invalidArguments" && toolName == "app.open" {
                        detail = "Invalid app.open arguments (invalidArguments): pass bundle_identifier as a macOS reverse-DNS bundle ID (e.g., 'com.apple.finder') or a Linux application executable name (e.g., 'xfce4-terminal') when targeting a Linux Agent VM."
                    } else {
                        detail = "Invalid tool request (\(code)) for \(toolName)"
                    }
                    sendError(id: requestID ?? NSNull(), code: -32602, message: detail)
                case "request_id_conflict":
                    sendError(id: requestID ?? NSNull(), code: -32002, message: "Request ID conflicts with an existing request")
                case "capacity_exceeded":
                    sendError(id: requestID ?? NSNull(), code: -32003, message: "Local admission capacity is exhausted")
                case "authority_unavailable":
                    sendError(id: requestID ?? NSNull(), code: -32004, message: "Local operation authority is unavailable")
                case "duplicate_in_flight":
                    sendError(id: requestID ?? NSNull(), code: -32005, message: "A matching tool request is already in flight")
                case "completed_duplicate":
                    sendError(id: requestID ?? NSNull(), code: -32006, message: "This tool request has already completed")
                case "reconciliation_required":
                    sendError(id: requestID ?? NSNull(), code: -32007, message: "The previous tool request requires local reconciliation")
                case "reserved", "duplicate":
                    sendError(id: requestID ?? NSNull(), code: -32603, message: "Tool dispatcher is unavailable")
                default:
                    log("App returned an unknown admission status")
                    controlClient.close()
                    sendError(id: requestID ?? NSNull(), code: -32603, message: "Invalid app admission status")
                }
            case .failure(.timedOut):
                log("Timed out waiting for app admission response")
                controlClient.close()
                sendError(id: requestID ?? NSNull(), code: -32001, message: "Timed out waiting for local app admission")
            case .failure:
                log("App admission response framing failed")
                controlClient.close()
                sendError(id: requestID ?? NSNull(), code: -32001, message: "Local app admission channel failed")
            }

        default:
            sendError(id: requestID ?? NSNull(), code: -32601, message: "Method not found")
        }
    }

    private var serverMetadata: [String: Any] {
        [
            "io.modelcontextprotocol/serverInfo": [
                "name": "Sherman St",
                "version": "1.1.0"
            ]
        ]
    }

    private static var v1ToolDefinitions: [[String: Any]] {
        ShermanStMCPCatalog.v1ToolDefinitions
    }

    private func isValidRequestID(_ value: Any?) -> Bool {
        guard let value else { return false }
        if let string = value as? String { return !string.isEmpty }
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else { return false }
        let numericType = String(cString: number.objCType)
        guard numericType != "d" && numericType != "f" else { return false }
        return number.doubleValue.isFinite
    }

    private func sendResult(id: Any, result: [String: Any]) {
        send([
            "jsonrpc": "2.0",
            "id": id,
            "result": result
        ])
    }

    private func sendError(id: Any, code: Int, message: String, data: Any? = nil) {
        var error: [String: Any] = [
            "code": code,
            "message": message
        ]
        if let data { error["data"] = data }
        send([
            "jsonrpc": "2.0",
            "id": id,
            "error": error
        ])
    }

    private func send(_ message: [String: Any]) {
        do {
            var bytes = try JSONSerialization.data(withJSONObject: message, options: [.sortedKeys])
            bytes.append(0x0A)
            output.write(bytes)
        } catch {
            log("Unable to serialize MCP response")
        }
    }

    private func log(_ message: String) {
        diagnostics.write(Data((message + "\n").utf8))
    }
}
