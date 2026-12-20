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
    case displayChangedRecaptureRequired = "DISPLAY_CHANGED_RECAPTURE_REQUIRED"
    case coordinatesOutOfBounds = "COORDINATES_OUT_OF_BOUNDS"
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

    enum CodingKeys: String, CodingKey {
        case executionContextID = "execution_context_id"
        case targetMode = "target_mode"
        case userAtHost = "user_at_host"
        case hostname
        case displayID = "display_id"
        case displayGeneration = "display_generation"
        case displaySize = "display_size"
        case cwd
    }

    public init(
        executionContextID: String,
        targetMode: ExecutionTargetMode,
        userAtHost: String? = nil,
        hostname: String? = nil,
        displayID: Int? = nil,
        displayGeneration: UInt64 = 1,
        displaySize: ExecutionDisplaySize? = nil,
        cwd: String? = nil
    ) {
        self.executionContextID = executionContextID
        self.targetMode = targetMode
        self.userAtHost = userAtHost
        self.hostname = hostname
        self.displayID = displayID
        self.displayGeneration = displayGeneration
        self.displaySize = displaySize
        self.cwd = cwd
    }

    public func asJSONDictionary() -> [String: Any] {
        var dict: [String: Any] = [
            "execution_context_id": executionContextID,
            "target_mode": targetMode.rawValue,
            "display_generation": displayGeneration
        ]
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
