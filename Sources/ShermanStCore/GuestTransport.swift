import Foundation

/// Transport backend used by `GuestTransport`.
public enum GuestTransportKind: String, Codable, Equatable, Sendable {
    case vsock
    case sshStdio = "ssh_stdio"
}

/// Remote or VM guest capabilities announced in the `hello` handshake frame.
public struct GuestCapabilities: Codable, Equatable, Sendable {
    public var terminal: Bool
    public var files: Bool
    public var screen: Bool
    public var gui: Bool
    public var appOpen: Bool
    public var clipboard: Bool

    enum CodingKeys: String, CodingKey {
        case terminal
        case files
        case screen
        case gui
        case appOpen = "app_open"
        case clipboard
    }

    public init(
        terminal: Bool,
        files: Bool,
        screen: Bool,
        gui: Bool,
        appOpen: Bool,
        clipboard: Bool
    ) {
        self.terminal = terminal
        self.files = files
        self.screen = screen
        self.gui = gui
        self.appOpen = appOpen
        self.clipboard = clipboard
    }

    public init(metadata: [String: AgentVMJSONValue]) {
        self.terminal = metadata["terminal"]?.boolValue ?? true
        self.files = metadata["files"]?.boolValue ?? true
        self.screen = metadata["screen"]?.boolValue ?? false
        self.gui = metadata["gui"]?.boolValue ?? false
        self.appOpen = metadata["app_open"]?.boolValue ?? false
        self.clipboard = metadata["clipboard"]?.boolValue ?? false
    }

    public static let none = GuestCapabilities(
        terminal: false,
        files: false,
        screen: false,
        gui: false,
        appOpen: false,
        clipboard: false
    )

    public static let fullDesktop = GuestCapabilities(
        terminal: true,
        files: true,
        screen: true,
        gui: true,
        appOpen: true,
        clipboard: true
    )

    public func asVMJSONObject() -> [String: AgentVMJSONValue] {
        [
            "terminal": .bool(terminal),
            "files": .bool(files),
            "screen": .bool(screen),
            "gui": .bool(gui),
            "app_open": .bool(appOpen),
            "clipboard": .bool(clipboard)
        ]
    }

    public var summaryBadge: String {
        let parts = [
            terminal ? "TERMINAL" : nil,
            files ? "FILES" : nil,
            screen ? "SCREEN" : nil,
            gui ? "GUI" : nil
        ].compactMap { $0 }
        return parts.isEmpty ? "IDLE" : parts.joined(separator: " · ")
    }
}

/// Wire frame kinds for `AgentVMVsockFrameCodec` v2 (`AF_VSOCK` and SSH `stdio`).
public enum AgentVMFrameKind: UInt8, Codable, Equatable, Sendable {
    case rpcRequest = 0x01
    case rpcResponse = 0x02
    case rpcEvent = 0x03
    case rpcCancel = 0x04
    case fileChunk = 0x10
    case fileAck = 0x11
    case videoFrame = 0x20
}

/// Framed message exchanged across `GuestTransport`.
public struct AgentVMFrame: Equatable, Sendable {
    public let kind: AgentVMFrameKind
    public let streamID: UInt32
    public let payload: Data

    public init(kind: AgentVMFrameKind, streamID: UInt32 = 0, payload: Data) {
        self.kind = kind
        self.streamID = streamID
        self.payload = payload
    }
}

/// Cancellation payload carried by `0x04` (`rpcCancel`).
public struct AgentVMCancelPayload: Codable, Equatable, Sendable {
    public let operationID: String
    public let reason: String?

    enum CodingKeys: String, CodingKey {
        case operationID = "operation_id"
        case reason
    }

    public init(operationID: String, reason: String? = nil) {
        self.operationID = operationID
        self.reason = reason
    }
}

/// Flow-control and end-to-end SHA-256 commit confirmation carried by `0x11` (`fileAck`).
public struct AgentVMFileAckPayload: Codable, Equatable, Sendable {
    public let transferID: String
    public let streamID: UInt32
    public let ackedOffset: UInt64
    public let totalBytes: UInt64?
    public let sha256: String?
    public let committed: Bool
    public let errorMessage: String?

    enum CodingKeys: String, CodingKey {
        case transferID = "transfer_id"
        case streamID = "stream_id"
        case ackedOffset = "acked_offset"
        case totalBytes = "total_bytes"
        case sha256
        case committed
        case errorMessage = "error_message"
    }

    public init(
        transferID: String,
        streamID: UInt32,
        ackedOffset: UInt64,
        totalBytes: UInt64? = nil,
        sha256: String? = nil,
        committed: Bool = false,
        errorMessage: String? = nil
    ) {
        self.transferID = transferID
        self.streamID = streamID
        self.ackedOffset = ackedOffset
        self.totalBytes = totalBytes
        self.sha256 = sha256
        self.committed = committed
        self.errorMessage = errorMessage
    }
}

/// Unified host -> guest transport protocol implemented by both Virtio `AF_VSOCK`
/// (Agent VM) and hardened `/usr/bin/ssh` stdio pipes (Remote SSH).
public protocol GuestTransport: Sendable {
    var targetID: String { get }
    var transportKind: GuestTransportKind { get }
    var capabilities: GuestCapabilities { get async }
    func send(_ frame: AgentVMFrame) async throws
    func incomingFrames() -> AsyncThrowingStream<AgentVMFrame, Error>
    func disconnect() async
}

/// Structured fail-closed error codes for remote targets and display lifecycle checks.
public enum RemoteTargetErrorCode: String, Codable, Equatable, Sendable, Error {
    case authFailed = "AUTH_FAILED"
    case hostKeyRejected = "HOSTKEY_REJECTED"
    case sshTimeout = "SSH_TIMEOUT"
    case agentUnreachable = "AGENT_UNREACHABLE"
    case headlessNoDisplay = "HEADLESS_NO_DISPLAY"
    case displayDisconnected = "DISPLAY_DISCONNECTED"
    case displayLocked = "DISPLAY_LOCKED"
    case displayChangedRecaptureRequired = "DISPLAY_CHANGED_RECAPTURE_REQUIRED"
    case coordinatesOutOfBounds = "COORDINATES_OUT_OF_BOUNDS"
    case symlinkBlocked = "SYMLINK_BLOCKED"
    case pathTraversalBlocked = "PATH_TRAVERSAL_BLOCKED"
    case pathNotFound = "PATH_NOT_FOUND"
    case permissionDenied = "PERMISSION_DENIED"
    case invalidArgument = "INVALID_ARGUMENT"
    case payloadTooLarge = "PAYLOAD_TOO_LARGE"
    case targetNotAllowed = "TARGET_NOT_ALLOWED"
    case targetSwitchForbidden = "TARGET_SWITCH_FORBIDDEN"

    /// Maps structured error prefixes or OS filesystem/runtime failure messages to an accurate code,
    /// reserving `.agentUnreachable` strictly for actual transport/disconnect failures.
    public static func classify(errorMessage: String, fallback: RemoteTargetErrorCode = .invalidArgument) -> RemoteTargetErrorCode {
        let trimmed = errorMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        for candidate in [
            RemoteTargetErrorCode.targetSwitchForbidden,
            .targetNotAllowed,
            .symlinkBlocked,
            .pathTraversalBlocked,
            .pathNotFound,
            .permissionDenied,
            .invalidArgument,
            .payloadTooLarge,
            .displayLocked,
            .headlessNoDisplay,
            .displayDisconnected,
            .displayChangedRecaptureRequired,
            .coordinatesOutOfBounds,
            .authFailed,
            .hostKeyRejected,
            .sshTimeout,
            .agentUnreachable
        ] {
            if trimmed.hasPrefix(candidate.rawValue) || trimmed.contains(candidate.rawValue + ":") {
                return candidate
            }
        }
        let lower = trimmed.lowercased()
        if lower.contains("symlink") || lower.contains("symbolic link") || lower.contains("too many levels of symbolic links") || lower.contains("eloop") {
            return .symlinkBlocked
        }
        if lower.contains("traversal") || lower.contains("outside pinned root") || lower.contains("escape") {
            return .pathTraversalBlocked
        }
        if lower.contains("not found") || lower.contains("no such file") || lower.contains("enoent") || lower.contains("does not exist") {
            return .pathNotFound
        }
        if lower.contains("permission denied") || lower.contains("eacces") || lower.contains("eperm") || lower.contains("not permitted") {
            return .permissionDenied
        }
        if lower.contains("too large") || lower.contains("exceeds") || lower.contains("payloadtoolarge") {
            return .payloadTooLarge
        }
        if lower.contains("timed out") || lower.contains("timeout") {
            return .sshTimeout
        }
        if lower.contains("disconnected") || lower.contains("broken pipe") || lower.contains("connection reset") || lower.contains("unreachable") {
            return .agentUnreachable
        }
        return fallback
    }
}

public struct ExecutionDisplaySize: Codable, Equatable, Sendable {
    public let width: Int
    public let height: Int

    public init(width: Int, height: Int) {
        self.width = max(0, width)
        self.height = max(0, height)
    }

    public func asJSONDictionary() -> [String: Any] {
        [
            "width": width,
            "height": height
        ]
    }
}

/// Shared execution context metadata stamped onto every MCP tool response and `trace.json` step.
public struct ExecutionContextMetadata: Codable, Equatable, Sendable {
    public let executionContextID: String
    public let targetMode: ExecutionTargetMode
    public let userAtHost: String?
    public let hostname: String?
    public let displayID: Int?
    public let displayGeneration: UInt64
    public let displaySize: ExecutionDisplaySize?
    public let cwd: String?
    public let connectionID: String?
    public let targetID: String?
    public let profileScopeID: String?
    public let routingMode: String?

    enum CodingKeys: String, CodingKey {
        case executionContextID = "execution_context_id"
        case targetMode = "target_mode"
        case userAtHost = "user_at_host"
        case hostname
        case displayID = "display_id"
        case displayGeneration = "display_generation"
        case displaySize = "display_size"
        case cwd
        case connectionID = "connection_id"
        case targetID = "target_id"
        case profileScopeID = "profile_scope_id"
        case routingMode = "routing_mode"
    }

    public init(
        executionContextID: String,
        targetMode: ExecutionTargetMode,
        userAtHost: String? = nil,
        hostname: String? = nil,
        displayID: Int? = nil,
        displayGeneration: UInt64 = 1,
        displaySize: ExecutionDisplaySize? = nil,
        cwd: String? = nil,
        connectionID: String? = nil,
        targetID: String? = nil,
        profileScopeID: String? = nil,
        routingMode: String? = nil
    ) {
        self.executionContextID = executionContextID
        self.targetMode = targetMode
        self.userAtHost = userAtHost
        self.hostname = hostname
        self.displayID = displayID
        self.displayGeneration = displayGeneration
        self.displaySize = displaySize
        self.cwd = cwd
        self.connectionID = connectionID
        self.targetID = targetID
        self.profileScopeID = profileScopeID
        self.routingMode = routingMode
    }

    public func asJSONDictionary() -> [String: Any] {
        var dict: [String: Any] = [
            "execution_context_id": executionContextID,
            "target_mode": targetMode.rawValue,
            "display_generation": displayGeneration
        ]
        if let connectionID, !connectionID.isEmpty {
            dict["connection_id"] = connectionID
        }
        if let targetID, !targetID.isEmpty {
            dict["target_id"] = targetID
        }
        if let profileScopeID, !profileScopeID.isEmpty {
            dict["profile_scope_id"] = profileScopeID
        }
        if let routingMode, !routingMode.isEmpty {
            dict["routing_mode"] = routingMode
        }
        if let userAtHost, !userAtHost.isEmpty {
            dict["user_at_host"] = userAtHost
        }
        if let hostname, !hostname.isEmpty {
            dict["hostname"] = hostname
        }
        if let displayID {
            dict["display_id"] = displayID
        }
        if let displaySize {
            dict["display_size"] = displaySize.asJSONDictionary()
        }
        if let cwd, !cwd.isEmpty {
            dict["cwd"] = cwd
        }
        if targetMode == .remoteSSH {
            dict["command_tool"] = "terminal.run"
            dict["routing_note"] = "terminal.run, screen.capture, gui.*, and file.* (root_id: 'target') execute on this connected remote_ssh host; use file.* with root_id: 'project' to read or save run reports and deliverables in the Mac's active Sherman St project (shared/ or runs/<run>/artifacts/)."
        } else if targetMode == .agentVM {
            dict["command_tool"] = "terminal.run"
            dict["routing_note"] = "terminal.run, screen.capture, gui.*, and file.* (root_id: 'target') execute inside this connected agent_vm; use file.* with root_id: 'project' to read or save run reports and deliverables in the Mac's active Sherman St project (shared/ or runs/<run>/artifacts/)."
        }
        return dict
    }
}

/// Session-scoped remote/VM target root generation token owned by `CanonicalCommitAuthority`.
public struct TargetRootToken: Codable, Equatable, Hashable, Sendable {
    public let mode: ExecutionTargetMode
    public let targetID: String
    public let sessionGeneration: UInt64
    public let rawToken: String

    public init(mode: ExecutionTargetMode, targetID: String, sessionGeneration: UInt64) {
        self.mode = mode
        self.targetID = targetID
        self.sessionGeneration = sessionGeneration
        let prefix: String
        switch mode {
        case .remoteSSH:
            prefix = "remote-ssh"
        case .agentVM:
            prefix = "agent-vm"
        case .virtualDisplay:
            prefix = "virtual-display"
        case .hostMac:
            prefix = "host-mac"
        }
        self.rawToken = "\(prefix):\(targetID):\(sessionGeneration)"
    }

    public static func remoteSSH(targetID: String, sessionGeneration: UInt64) -> TargetRootToken {
        TargetRootToken(mode: .remoteSSH, targetID: targetID, sessionGeneration: sessionGeneration)
    }

    public static func agentVM(vmID: String, sessionGeneration: UInt64) -> TargetRootToken {
        TargetRootToken(mode: .agentVM, targetID: vmID, sessionGeneration: sessionGeneration)
    }
}

/// Result of display generation and coordinate bounds validation (`I_12`).
public enum DisplayCoordinateValidationResult: Equatable, Sendable {
    case valid(generation: UInt64, dimensions: ExecutionDisplaySize?)
    case failClosed(
        code: RemoteTargetErrorCode,
        currentGeneration: UInt64,
        currentDimensions: ExecutionDisplaySize?,
        reason: String
    )
}
