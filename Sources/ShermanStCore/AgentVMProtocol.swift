import Foundation

/// Execution target selected by the user in Sherman St's Workspace top bar.
public enum ExecutionTargetMode: String, CaseIterable, Codable, Equatable, Sendable, Identifiable {
    case hostMac = "host_mac"
    case virtualDisplay = "virtual_display"
    case agentVM = "agent_vm"
    case remoteSSH = "remote_ssh"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .hostMac: return "LOCAL MAC"
        case .virtualDisplay: return "VIRTUAL DISPLAY"
        case .agentVM: return "AGENT VM"
        case .remoteSSH: return "REMOTE SSH"
        }
    }

    public var shortLabel: String {
        switch self {
        case .hostMac: return "Local Mac"
        case .virtualDisplay: return "Virtual Display"
        case .agentVM: return "Agent VM"
        case .remoteSSH: return "Remote SSH"
        }
    }

    public var subtitle: String {
        switch self {
        case .hostMac: return "Shared Host Desktop"
        case .virtualDisplay: return "Extended Host Virtual Monitor"
        case .agentVM: return "Isolated Multi-OS VM"
        case .remoteSSH: return "Hardened SSH Target"
        }
    }

    public var sfSymbol: String {
        switch self {
        case .hostMac: return "macwindow"
        case .virtualDisplay: return "rectangle.dashed.badge.record"
        case .agentVM: return "desktopcomputer"
        case .remoteSSH: return "network"
        }
    }
}

/// Bounded limits for explicit user-triggered host <-> VM clipboard synchronization.
public enum AgentVMClipboardPolicy {
    public static let maximumClipboardBytes = 262_144 // 256 KiB

    public static func boundedPlainText(_ text: String) -> String {
        let data = Data(text.utf8)
        if data.count <= maximumClipboardBytes {
            return text
        }
        let prefixData = data.prefix(maximumClipboardBytes)
        return String(decoding: prefixData, as: UTF8.self)
    }
}

/// Hardware resource configuration for the isolated macOS Agent VM.
public struct AgentVMHardwareProfile: Codable, Equatable, Sendable {
    public static let minimumCPUCores = 2
    public static let maximumCPUCores = 16
    public static let defaultCPUCores = 4

    public static let minimumMemoryGB = 2
    public static let maximumMemoryGB = 64
    public static let defaultMemoryGB = 4

    public static let minimumDiskGB = 8
    public static let macOSMinimumDiskGB = 25
    public static let maximumDiskGB = 256
    public static let defaultDiskGB = 40

    public static let defaultDisplayWidth = 1920
    public static let defaultDisplayHeight = 1080
    public static let defaultPixelsPerInch = 144

    public var cpuCount: Int
    public var memorySizeGB: Int
    public var diskSizeGB: Int
    public var displayWidth: Int
    public var displayHeight: Int

    public init(
        cpuCount: Int = AgentVMHardwareProfile.defaultCPUCores,
        memorySizeGB: Int = AgentVMHardwareProfile.defaultMemoryGB,
        diskSizeGB: Int = AgentVMHardwareProfile.defaultDiskGB,
        displayWidth: Int = AgentVMHardwareProfile.defaultDisplayWidth,
        displayHeight: Int = AgentVMHardwareProfile.defaultDisplayHeight
    ) {
        self.cpuCount = cpuCount
        self.memorySizeGB = memorySizeGB
        self.diskSizeGB = diskSizeGB
        self.displayWidth = displayWidth
        self.displayHeight = displayHeight
    }

    /// Clamps requested CPU, RAM, and disk sizes to safe host bounds.
    public func clamped(hostMaxCPU: Int, hostMaxMemoryGB: Int) -> AgentVMHardwareProfile {
        clamped(minimumDiskGB: Self.minimumDiskGB, hostMaxCPU: hostMaxCPU, hostMaxMemoryGB: hostMaxMemoryGB)
    }

    /// Clamps requested CPU, RAM, and disk sizes for a specific guest OS family.
    public func clamped(
        for osFamily: AgentVMOSFamily,
        hostMaxCPU: Int,
        hostMaxMemoryGB: Int
    ) -> AgentVMHardwareProfile {
        let minDisk = osFamily == .macOS ? Self.macOSMinimumDiskGB : Self.minimumDiskGB
        return clamped(minimumDiskGB: minDisk, hostMaxCPU: hostMaxCPU, hostMaxMemoryGB: hostMaxMemoryGB)
    }

    private func clamped(
        minimumDiskGB: Int,
        hostMaxCPU: Int,
        hostMaxMemoryGB: Int
    ) -> AgentVMHardwareProfile {
        let safeMaxCPU = max(Self.minimumCPUCores, min(Self.maximumCPUCores, hostMaxCPU))
        let safeMaxRAM = max(Self.minimumMemoryGB, min(Self.maximumMemoryGB, hostMaxMemoryGB))
        let clampedDiskFloor = max(Self.minimumDiskGB, minimumDiskGB)
        return AgentVMHardwareProfile(
            cpuCount: min(max(cpuCount, Self.minimumCPUCores), safeMaxCPU),
            memorySizeGB: min(max(memorySizeGB, Self.minimumMemoryGB), safeMaxRAM),
            diskSizeGB: min(max(diskSizeGB, clampedDiskFloor), Self.maximumDiskGB),
            displayWidth: min(max(displayWidth, 1024), 3840),
            displayHeight: min(max(displayHeight, 768), 2160)
        )
    }

    public var memoryBytes: UInt64 {
        UInt64(max(Self.minimumMemoryGB, memorySizeGB)) * 1024 * 1024 * 1024
    }

    public var diskBytes: UInt64 {
        UInt64(max(Self.minimumDiskGB, diskSizeGB)) * 1024 * 1024 * 1024
    }
}

/// Strictly Sendable JSON value representation for host<->guest `vsock` frames.
public enum AgentVMJSONValue: Codable, Equatable, Sendable {
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)
    case array([AgentVMJSONValue])
    case object([String: AgentVMJSONValue])
    case null

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int.self) {
            self = .int(value)
        } else if let value = try? container.decode(Double.self) {
            self = .double(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([AgentVMJSONValue].self) {
            self = .array(value)
        } else if let value = try? container.decode([String: AgentVMJSONValue].self) {
            self = .object(value)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSON value")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case let .bool(v): try container.encode(v)
        case let .int(v): try container.encode(v)
        case let .double(v): try container.encode(v)
        case let .string(v): try container.encode(v)
        case let .array(v): try container.encode(v)
        case let .object(v): try container.encode(v)
        }
    }

    public var stringValue: String? {
        if case let .string(v) = self { return v }
        return nil
    }

    public var intValue: Int? {
        if case let .int(v) = self { return v }
        if case let .double(v) = self, v.isFinite, v.rounded() == v { return Int(v) }
        return nil
    }

    public var doubleValue: Double? {
        if case let .double(v) = self { return v }
        if case let .int(v) = self { return Double(v) }
        return nil
    }

    public var boolValue: Bool? {
        if case let .bool(v) = self { return v }
        return nil
    }

    public var arrayValue: [AgentVMJSONValue]? {
        if case let .array(v) = self { return v }
        return nil
    }
}

public struct AgentVMVsockRequest: Codable, Equatable, Sendable {
    public let id: String
    public let method: String
    public let arguments: [String: AgentVMJSONValue]

    public init(id: String, method: String, arguments: [String: AgentVMJSONValue] = [:]) {
        self.id = id
        self.method = method
        self.arguments = arguments
    }
}

public struct AgentVMVsockResponse: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Equatable, Sendable {
        case stdoutChunk = "stdout_chunk"
        case stderrChunk = "stderr_chunk"
        case result = "result"
        case error = "error"
    }

    public let id: String
    public let kind: Kind
    public let ok: Bool
    public let text: String?
    public let errorMessage: String?
    public let imageBase64: String?
    public let imageMimeType: String?
    public let metadata: [String: AgentVMJSONValue]?

    public init(
        id: String,
        kind: Kind,
        ok: Bool,
        text: String? = nil,
        errorMessage: String? = nil,
        imageBase64: String? = nil,
        imageMimeType: String? = nil,
        metadata: [String: AgentVMJSONValue]? = nil
    ) {
        self.id = id
        self.kind = kind
        self.ok = ok
        self.text = text
        self.errorMessage = errorMessage
        self.imageBase64 = imageBase64
        self.imageMimeType = imageMimeType
        self.metadata = metadata
    }
}

public enum AgentVMVsockFrameError: Error, Equatable, Sendable {
    case emptyPayload
    case payloadTooLarge
    case truncatedHeader
    case invalidPayloadLength
    case truncatedPayload
    case invalidJSON
    case unknownFrameKind
}

/// 4-byte big-endian length-prefixed framing over Virtio `AF_VSOCK` and SSH `stdio`.
/// Supports v1.0 raw JSON frames (`{...}` <= 1 MiB) and v2 typed frames
/// (`frameKind: 1B + streamID: 4B + payload`) for RPC, cancellation (`0x04`),
/// and zero-base64 binary chunk transfers (`0x10` <= 256 KiB / `0x11` ack).
public enum AgentVMVsockFrameCodec {
    public static let defaultPort: UInt32 = 5050
    public static let headerByteCount = 4
    public static let v2SubheaderByteCount = 5
    public static let maximumPayloadBytes = 8 * 1_048_576
    public static let maximumFileChunkBytes = 262_144
    public static let maximumV2BodyBytes = v2SubheaderByteCount + maximumPayloadBytes

    public static func encodeFrame<T: Encodable>(_ value: T) -> Result<Data, AgentVMVsockFrameError> {
        let jsonData: Data
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            jsonData = try encoder.encode(value)
        } catch {
            return .failure(.invalidJSON)
        }
        guard !jsonData.isEmpty else { return .failure(.emptyPayload) }
        guard jsonData.count <= maximumPayloadBytes else { return .failure(.payloadTooLarge) }

        var framed = Data(capacity: headerByteCount + jsonData.count)
        var length = UInt32(jsonData.count).bigEndian
        withUnsafeBytes(of: &length) { framed.append(contentsOf: $0) }
        framed.append(jsonData)
        return .success(framed)
    }

    public static func payloadLength(fromHeader header: Data) -> Result<Int, AgentVMVsockFrameError> {
        guard header.count == headerByteCount else { return .failure(.truncatedHeader) }
        var bigEndianLength: UInt32 = 0
        _ = withUnsafeMutableBytes(of: &bigEndianLength) { raw in
            header.copyBytes(to: raw, count: headerByteCount)
        }
        let length = Int(UInt32(bigEndian: bigEndianLength))
        guard length > 0, length <= maximumPayloadBytes else {
            return .failure(.invalidPayloadLength)
        }
        return .success(length)
    }

    public static func decodePayload<T: Decodable>(_ type: T.Type, from payload: Data) -> Result<T, AgentVMVsockFrameError> {
        guard !payload.isEmpty, payload.count <= maximumPayloadBytes else {
            return .failure(.invalidPayloadLength)
        }
        do {
            let decoded = try JSONDecoder().decode(T.self, from: payload)
            return .success(decoded)
        } catch {
            return .failure(.invalidJSON)
        }
    }

    // MARK: - Protocol v2 Framing

    public static func encodeV2Frame(_ frame: AgentVMFrame) -> Result<Data, AgentVMVsockFrameError> {
        let limit = frame.kind == .fileChunk ? maximumFileChunkBytes : maximumPayloadBytes
        if frame.kind != .fileChunk && frame.payload.isEmpty {
            return .failure(.emptyPayload)
        }
        guard frame.payload.count <= limit else {
            return .failure(.payloadTooLarge)
        }
        let bodyCount = v2SubheaderByteCount + frame.payload.count
        var out = Data(capacity: headerByteCount + bodyCount)
        var bigLen = UInt32(bodyCount).bigEndian
        withUnsafeBytes(of: &bigLen) { out.append(contentsOf: $0) }
        out.append(frame.kind.rawValue)
        var bigStreamID = frame.streamID.bigEndian
        withUnsafeBytes(of: &bigStreamID) { out.append(contentsOf: $0) }
        out.append(frame.payload)
        return .success(out)
    }

    public static func encodeV2JSON<T: Encodable>(
        _ value: T,
        kind: AgentVMFrameKind,
        streamID: UInt32 = 0
    ) -> Result<Data, AgentVMVsockFrameError> {
        guard kind != .fileChunk && kind != .videoFrame else { return .failure(.unknownFrameKind) }
        let jsonData: Data
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            jsonData = try encoder.encode(value)
        } catch {
            return .failure(.invalidJSON)
        }
        return encodeV2Frame(AgentVMFrame(kind: kind, streamID: streamID, payload: jsonData))
    }

    public static func v2BodyLength(fromHeader header: Data) -> Result<Int, AgentVMVsockFrameError> {
        guard header.count == headerByteCount else { return .failure(.truncatedHeader) }
        var bigEndianLength: UInt32 = 0
        _ = withUnsafeMutableBytes(of: &bigEndianLength) { raw in
            header.copyBytes(to: raw, count: headerByteCount)
        }
        let length = Int(UInt32(bigEndian: bigEndianLength))
        guard length > 0, length <= maximumV2BodyBytes else {
            return .failure(.invalidPayloadLength)
        }
        return .success(length)
    }

    public static func decodeV2Frame(
        fromBody body: Data,
        legacyDefaultKind: AgentVMFrameKind = .rpcRequest
    ) -> Result<AgentVMFrame, AgentVMVsockFrameError> {
        guard !body.isEmpty, body.count <= maximumV2BodyBytes else {
            return .failure(.invalidPayloadLength)
        }
        if let firstByte = body.first, firstByte == 0x7B {
            guard body.count <= maximumPayloadBytes else {
                return .failure(.payloadTooLarge)
            }
            return .success(AgentVMFrame(kind: legacyDefaultKind, streamID: 0, payload: body))
        }
        guard body.count >= v2SubheaderByteCount else {
            return .failure(.truncatedPayload)
        }
        guard let kind = AgentVMFrameKind(rawValue: body[body.startIndex]) else {
            return .failure(.unknownFrameKind)
        }
        var bigStreamID: UInt32 = 0
        _ = withUnsafeMutableBytes(of: &bigStreamID) { raw in
            body[body.index(body.startIndex, offsetBy: 1)..<body.index(body.startIndex, offsetBy: v2SubheaderByteCount)]
                .copyBytes(to: raw, count: 4)
        }
        let streamID = UInt32(bigEndian: bigStreamID)
        let payload = Data(body.dropFirst(v2SubheaderByteCount))
        let limit = kind == .fileChunk ? maximumFileChunkBytes : maximumPayloadBytes
        if kind != .fileChunk && payload.isEmpty {
            return .failure(.emptyPayload)
        }
        guard payload.count <= limit else {
            return .failure(.payloadTooLarge)
        }
        return .success(AgentVMFrame(kind: kind, streamID: streamID, payload: payload))
    }
}

/// Fail-closed routing decision evaluated after `CanonicalCommitAuthority`
/// approves a request.
public enum AgentVMRoutingDecision: Equatable, Sendable {
    case executeOnHost
    case dispatchToVirtualDisplay
    case dispatchToGuestVM
    case dispatchToRemoteSSH
    case failClosed(reason: String)
}

public enum AgentVMRoutingPolicy {
    public static let vmForwardedOperations: Set<RemoteOperation> = [
        .screenCapture,
        .guiClick,
        .guiDrag,
        .guiType,
        .guiHotkey,
        .guiScroll,
        .guiMove,
        .guiMouseDown,
        .guiMouseUp,
        .guiKeyDown,
        .guiKeyUp,
        .guiCursor,
        .guiInspect,
        .guiClickElement,
        .guiTypeElement,
        .screenOCR,
        .screenWaitFor,
        .appOpen,
        .appList,
        .appQuit,
        .windowList,
        .windowFocus,
        .windowMove,
        .windowResize,
        .windowMinimize,
        .clipboardRead,
        .clipboardWrite,
        .terminalRun,
        .terminalCancel,
        .windowsRegistryRead
    ]

    public static let vmTargetScopedFileOperations: Set<RemoteOperation> = [
        .fileList,
        .fileRead,
        .fileWrite,
        .fileMoveToTrash,
        .fileStat,
        .fileMkdir,
        .fileCopy,
        .fileRename,
        .fileEdit,
        .fileSearch,
        .fileGrep
    ]

    public static let virtualDisplayForwardedOperations: Set<RemoteOperation> = [
        .screenCapture,
        .guiClick,
        .guiDrag,
        .guiType,
        .guiHotkey,
        .guiScroll,
        .guiMove,
        .guiMouseDown,
        .guiMouseUp,
        .guiKeyDown,
        .guiKeyUp,
        .guiCursor,
        .guiInspect,
        .guiClickElement,
        .guiTypeElement,
        .screenOCR,
        .screenWaitFor,
        .appOpen,
        .appQuit,
        .windowList,
        .windowFocus,
        .windowMove,
        .windowResize,
        .windowMinimize,
        .browserNavigate,
        .browserReadDOM,
        .browserClick,
        .browserFill,
        .browserEvalJS
    ]

    public static let remoteSSHForwardedOperations: Set<RemoteOperation> = [
        .fileList,
        .fileRead,
        .fileWrite,
        .fileMoveToTrash,
        .fileStat,
        .fileMkdir,
        .fileCopy,
        .fileRename,
        .fileEdit,
        .fileSearch,
        .fileGrep,
        .screenCapture,
        .guiClick,
        .guiDrag,
        .guiType,
        .guiHotkey,
        .guiScroll,
        .guiMove,
        .guiMouseDown,
        .guiMouseUp,
        .guiKeyDown,
        .guiKeyUp,
        .guiCursor,
        .guiInspect,
        .guiClickElement,
        .guiTypeElement,
        .screenOCR,
        .screenWaitFor,
        .appOpen,
        .appList,
        .appQuit,
        .windowList,
        .windowFocus,
        .windowMove,
        .windowResize,
        .windowMinimize,
        .clipboardRead,
        .clipboardWrite,
        .terminalRun,
        .terminalCancel,
        .windowsRegistryRead
    ]

    public static func evaluate(
        operation: RemoteOperation,
        mode: ExecutionTargetMode,
        isVMRunning: Bool,
        isGuestAgentConnected: Bool,
        isVirtualDisplayReady: Bool = false,
        targetScopedFilesInAgentVM: Bool = false,
        isRemoteSSHConnected: Bool = false
    ) -> AgentVMRoutingDecision {
        if operation == .filePermanentDelete && mode == .remoteSSH {
            return .failClosed(reason: ShermanStMCPCatalog.permanentDeleteDisabledMessage)
        }

        if operation == .sessionWait || operation == .targetList || operation == .targetSelect {
            return .executeOnHost
        }

        if operation == .bridgePushToTarget || operation == .bridgePullFromTarget {
            switch mode {
            case .agentVM:
                guard isVMRunning else {
                    return .failClosed(
                        reason: "Agent VM mode is active, but the selected isolated Agent VM is not running."
                    )
                }
                guard isGuestAgentConnected else {
                    return .failClosed(
                        reason: "Agent VM guest transport is disconnected; bridge transfer aborted."
                    )
                }
                return .dispatchToGuestVM
            case .remoteSSH:
                guard isRemoteSSHConnected else {
                    return .failClosed(
                        reason: "\(RemoteTargetErrorCode.agentUnreachable.rawValue): Remote SSH target is not connected; bridge transfer cannot fall back to host Mac."
                    )
                }
                return .dispatchToRemoteSSH
            case .hostMac, .virtualDisplay:
                return .failClosed(
                    reason: "\(operation.rawValue) requires Agent VM or Remote SSH execution mode."
                )
            }
        }

        switch mode {
        case .hostMac:
            return .executeOnHost

        case .virtualDisplay:
            guard virtualDisplayForwardedOperations.contains(operation) else {
                // terminal.run & host filesystem remain local on host.
                return .executeOnHost
            }
            guard isVirtualDisplayReady else {
                return .failClosed(
                    reason: "Virtual Display mode is active, but the host virtual extended display is not active. Enable Virtual Display in Sherman St Workspace or switch modes."
                )
            }
            return .dispatchToVirtualDisplay

        case .agentVM:
            let shouldForwardToVM = vmForwardedOperations.contains(operation) ||
                (targetScopedFilesInAgentVM && vmTargetScopedFileOperations.contains(operation))
            guard shouldForwardToVM else {
                // Legacy host-file toggle or disabled file.permanent_delete remains on host.
                return .executeOnHost
            }
            guard isVMRunning else {
                return .failClosed(
                    reason: "Agent VM mode is active, but the selected isolated Agent VM is not running. Start the Agent VM in Sherman St Workspace or switch to Local Mac mode."
                )
            }
            guard isGuestAgentConnected else {
                return .failClosed(
                    reason: "Agent VM is running, but the Sherman St guest agent is not yet connected over vsock (port \(AgentVMVsockFrameCodec.defaultPort)). Wait for guest boot or launch the guest agent inside the VM."
                )
            }
            return .dispatchToGuestVM

        case .remoteSSH:
            guard operation == .runStart || operation == .runComplete else {
                guard remoteSSHForwardedOperations.contains(operation) else {
                    return .failClosed(
                        reason: "\(operation.rawValue) is disabled in Remote SSH mode and cannot fall back to Local Mac."
                    )
                }
                guard isRemoteSSHConnected else {
                    return .failClosed(
                        reason: "\(RemoteTargetErrorCode.agentUnreachable.rawValue): Remote SSH target is not connected. Never falling back to Local Mac execution."
                    )
                }
                return .dispatchToRemoteSSH
            }
            return .executeOnHost
        }
    }
}

// MARK: - Multi-VM & Multi-OS Sandbox Models

public enum AgentVMOSFamily: String, CaseIterable, Codable, Equatable, Identifiable, Sendable {
    case macOS
    case debian
    case ubuntu
    case alpine
    case fedora
    case customLinux

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .macOS: return "macOS (Apple Silicon)"
        case .debian: return "Debian ARM64"
        case .ubuntu: return "Ubuntu ARM64"
        case .alpine: return "Alpine Linux ARM64"
        case .fedora: return "Fedora ARM64"
        case .customLinux: return "Custom Linux ISO / Image"
        }
    }

    public var shortName: String {
        switch self {
        case .macOS: return "macOS"
        case .debian: return "Debian"
        case .ubuntu: return "Ubuntu"
        case .alpine: return "Alpine"
        case .fedora: return "Fedora"
        case .customLinux: return "Custom"
        }
    }

    public var sfSymbol: String {
        switch self {
        case .macOS: return "apple.logo"
        case .debian: return "terminal.fill"
        case .ubuntu: return "circle.hexagongrid.fill"
        case .alpine: return "mountain.2.fill"
        case .fedora: return "cpu.fill"
        case .customLinux: return "opticaldisc.fill"
        }
    }

    public var accentColorKey: String {
        switch self {
        case .macOS: return "cyan"
        case .debian: return "crimson"
        case .ubuntu: return "amber"
        case .alpine: return "teal"
        case .fedora: return "indigo"
        case .customLinux: return "emerald"
        }
    }

    public var shortDescription: String {
        switch self {
        case .macOS:
            return "Full isolated macOS desktop with native Xcode/AppKit/Safari support via Apple IPSW."
        case .debian:
            return "Raspberry Pi OS ARM64 base — stable, native-speed Apt ecosystem with one-click cloud-init."
        case .ubuntu:
            return "Official Ubuntu Server/Desktop ARM64 LTS with broad Python, Node, and browser support."
        case .alpine:
            return "Ultra-lightweight (~90 MB download) ARM64 Linux sandbox with rapid boot."
        case .fedora:
            return "Modern Fedora Cloud ARM64 environment with up-to-date toolchains."
        case .customLinux:
            return "Boot any local ARM64 Linux .iso installer or prebuilt .img/.raw disk image."
        }
    }

    public var isLinux: Bool {
        self != .macOS
    }

    public var defaultBootMode: AgentVMBootMode {
        self == .macOS ? .macOS : .linuxEFI
    }
}

public enum AgentVMInstallVariant: String, CaseIterable, Codable, Equatable, Identifiable, Sendable {
    case minimalCLI
    case desktopGUI
    case macOSStandard
    case customISO

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .minimalCLI: return "Minimal CLI"
        case .desktopGUI: return "Desktop GUI"
        case .macOSStandard: return "macOS Desktop"
        case .customISO: return "Custom ISO / Image"
        }
    }

    public var subtitle: String {
        switch self {
        case .minimalCLI: return "Headless terminal & Python guest agent, lowest RAM/disk"
        case .desktopGUI: return "XFCE desktop, Chromium/Firefox, and full GUI automation"
        case .macOSStandard: return "Native macOS GUI environment with ShermanStGuestAgent"
        case .customISO: return "Boot custom ARM64 ISO or raw disk image under EFI"
        }
    }
}

public enum AgentVMBootMode: String, Codable, Equatable, Sendable {
    case macOS
    case linuxEFI

    public var displayName: String {
        switch self {
        case .macOS: return "macOS Virtualization"
        case .linuxEFI: return "Linux ARM64 EFI"
        }
    }
}

public struct AgentVMSnapshotMetadata: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public var name: String
    public let createdAt: Date
    public var sizeBytes: Int64

    public init(
        id: String = UUID().uuidString.lowercased(),
        name: String,
        createdAt: Date = Date(),
        sizeBytes: Int64
    ) {
        self.id = id
        self.name = name
        self.createdAt = createdAt
        self.sizeBytes = sizeBytes
    }
}

public struct AgentVMManifest: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public var slug: String
    public var name: String
    public let osFamily: AgentVMOSFamily
    public let osVersionID: String
    public var osVersionLabel: String
    public let variant: AgentVMInstallVariant
    public let bootMode: AgentVMBootMode
    public var hardware: AgentVMHardwareProfile
    public var rosettaEnabled: Bool
    public var attachedISOPath: String?
    public let createdAt: Date
    public var lastStartedAt: Date?
    public var snapshots: [AgentVMSnapshotMetadata]

    public init(
        id: String = UUID().uuidString.lowercased(),
        slug: String,
        name: String,
        osFamily: AgentVMOSFamily,
        osVersionID: String,
        osVersionLabel: String,
        variant: AgentVMInstallVariant,
        bootMode: AgentVMBootMode,
        hardware: AgentVMHardwareProfile,
        rosettaEnabled: Bool = false,
        attachedISOPath: String? = nil,
        createdAt: Date = Date(),
        lastStartedAt: Date? = nil,
        snapshots: [AgentVMSnapshotMetadata] = []
    ) {
        self.id = id
        self.slug = Self.sanitizeSlug(from: slug)
        self.name = name
        self.osFamily = osFamily
        self.osVersionID = osVersionID
        self.osVersionLabel = osVersionLabel
        self.variant = variant
        self.bootMode = bootMode
        self.hardware = hardware
        self.rosettaEnabled = rosettaEnabled
        self.attachedISOPath = attachedISOPath
        self.createdAt = createdAt
        self.lastStartedAt = lastStartedAt
        self.snapshots = snapshots
    }

    public static func sanitizeSlug(from raw: String, fallback: String = "agent-vm") -> String {
        let lowercased = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var result = ""
        var previousWasDash = false
        for scalar in lowercased.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                result.unicodeScalars.append(scalar)
                previousWasDash = false
            } else if !previousWasDash && !result.isEmpty {
                result.append("-")
                previousWasDash = true
            }
        }
        while result.hasSuffix("-") {
            result.removeLast()
        }
        let clipped = String(result.prefix(48))
        return clipped.isEmpty ? fallback : clipped
    }
}

public struct AgentVMIndex: Codable, Equatable, Sendable {
    public var selectedVMID: String?
    public var vms: [AgentVMManifest]
    public var updatedAt: Date

    public init(
        selectedVMID: String? = nil,
        vms: [AgentVMManifest] = [],
        updatedAt: Date = Date()
    ) {
        self.selectedVMID = selectedVMID
        self.vms = vms
        self.updatedAt = updatedAt
    }
}
