import Foundation
import ShermanStCore

func runAgentVMProtocolChecks() -> Int {
    var count = 0

    // 1. Hardware profile clamping & byte conversions
    let lowClamped = AgentVMHardwareProfile(
        cpuCount: 1,
        memorySizeGB: 1,
        diskSizeGB: 5,
        displayWidth: 320,
        displayHeight: 200
    ).clamped(hostMaxCPU: 8, hostMaxMemoryGB: 16)
    require(lowClamped.cpuCount == AgentVMHardwareProfile.minimumCPUCores, "cpuCount clamps to minimum")
    require(lowClamped.memorySizeGB == AgentVMHardwareProfile.minimumMemoryGB, "memorySizeGB clamps to minimum")
    require(lowClamped.diskSizeGB == AgentVMHardwareProfile.minimumDiskGB, "diskSizeGB clamps to minimum")
    require(lowClamped.displayWidth >= 1024 && lowClamped.displayHeight >= 768, "display clamps to minimum resolution")
    count += 4

    let highClamped = AgentVMHardwareProfile(
        cpuCount: 64,
        memorySizeGB: 256,
        diskSizeGB: 999,
        displayWidth: 8000,
        displayHeight: 5000
    ).clamped(hostMaxCPU: 10, hostMaxMemoryGB: 24)
    require(highClamped.cpuCount == 10, "cpuCount clamps to host CPU max")
    require(highClamped.memorySizeGB == 24, "memorySizeGB clamps to host RAM max")
    require(highClamped.diskSizeGB == AgentVMHardwareProfile.maximumDiskGB, "diskSizeGB clamps to maximum")
    require(highClamped.memoryBytes == UInt64(24) * 1024 * 1024 * 1024, "memoryBytes matches GiB")
    require(highClamped.diskBytes == UInt64(AgentVMHardwareProfile.maximumDiskGB) * 1024 * 1024 * 1024, "diskBytes matches GiB")
    count += 5

    // 2. Vsock request & response frame codec round trips
    let req = AgentVMVsockRequest(
        id: "req-gui-001",
        method: "gui.click",
        arguments: [
            "x": .double(640.5),
            "y": .double(360.25),
            "clicks": .int(2),
            "button": .string("left"),
            "modifiers": .array([.string("cmd"), .string("shift")]),
            "nested": .object(["flag": .bool(true), "empty": .null])
        ]
    )
    switch AgentVMVsockFrameCodec.encodeFrame(req) {
    case .failure:
        require(false, "encodeFrame should succeed for AgentVMVsockRequest")
    case .success(let frame):
        let header = frame.prefix(AgentVMVsockFrameCodec.headerByteCount)
        let body = frame.dropFirst(AgentVMVsockFrameCodec.headerByteCount)
        switch AgentVMVsockFrameCodec.payloadLength(fromHeader: Data(header)) {
        case .failure:
            require(false, "payloadLength should decode encoded header")
        case .success(let len):
            require(len == body.count, "encoded header length must match payload byte count")
        }
        switch AgentVMVsockFrameCodec.decodePayload(AgentVMVsockRequest.self, from: Data(body)) {
        case .failure:
            require(false, "decodePayload should round-trip AgentVMVsockRequest")
        case .success(let decoded):
            require(decoded == req, "decoded request matches original")
        }
    }
    count += 3

    let resp = AgentVMVsockResponse(
        id: "req-screen-001",
        kind: .result,
        ok: true,
        text: "captured",
        imageBase64: "AAAA",
        imageMimeType: "image/jpeg",
        metadata: ["logical_width": .int(1920), "logical_height": .int(1080)]
    )
    if case .success(let frame) = AgentVMVsockFrameCodec.encodeFrame(resp) {
        let payload = Data(frame.dropFirst(AgentVMVsockFrameCodec.headerByteCount))
        if case .success(let decodedResp) = AgentVMVsockFrameCodec.decodePayload(AgentVMVsockResponse.self, from: payload) {
            require(decodedResp == resp, "decoded response preserves image & metadata")
        } else {
            require(false, "decodePayload failed for AgentVMVsockResponse")
        }
    } else {
        require(false, "encodeFrame failed for AgentVMVsockResponse")
    }
    count += 1

    // 3. Codec boundary error rejections
    require(
        AgentVMVsockFrameCodec.payloadLength(fromHeader: Data([0x00, 0x01])) == .failure(.truncatedHeader),
        "short header must fail with truncatedHeader"
    )
    require(
        AgentVMVsockFrameCodec.payloadLength(fromHeader: Data([0x00, 0x00, 0x00, 0x00])) == .failure(.invalidPayloadLength),
        "zero length header must fail"
    )
    var hugeLength = UInt32(AgentVMVsockFrameCodec.maximumPayloadBytes + 1).bigEndian
    let hugeHeader = withUnsafeBytes(of: &hugeLength) { Data($0) }
    require(
        AgentVMVsockFrameCodec.payloadLength(fromHeader: hugeHeader) == .failure(.invalidPayloadLength),
        "oversized length header (> 1 MiB) must fail"
    )
    require(
        AgentVMVsockFrameCodec.decodePayload(AgentVMVsockRequest.self, from: Data("not-json".utf8)) == .failure(.invalidJSON),
        "malformed JSON payload must fail"
    )
    count += 4

    // 4. Fail-closed VM routing policy invariants
    let vmOps: [RemoteOperation] = [.screenCapture, .guiClick, .guiType, .guiHotkey, .guiScroll, .appOpen, .terminalRun]
    for op in vmOps {
        require(
            AgentVMRoutingPolicy.evaluate(operation: op, mode: .hostMac, isVMRunning: false, isGuestAgentConnected: false) == .executeOnHost,
            "hostMac mode executes \(op.rawValue) on host even if VM stopped"
        )
        require(
            AgentVMRoutingPolicy.evaluate(operation: op, mode: .agentVM, isVMRunning: true, isGuestAgentConnected: true) == .dispatchToGuestVM,
            "agentVM mode dispatches \(op.rawValue) when VM running and guest connected"
        )
        if case .failClosed = AgentVMRoutingPolicy.evaluate(operation: op, mode: .agentVM, isVMRunning: false, isGuestAgentConnected: true) {
            // fail-closed verified
        } else {
            require(false, "agentVM mode must fail closed when VM is stopped for \(op.rawValue)")
        }
        if case .failClosed = AgentVMRoutingPolicy.evaluate(operation: op, mode: .agentVM, isVMRunning: true, isGuestAgentConnected: false) {
            // fail-closed verified
        } else {
            require(false, "agentVM mode must fail closed when Guest Agent is disconnected for \(op.rawValue)")
        }
    }
    count += vmOps.count * 4

    // Host filesystem operations remain on host Mac even in agentVM mode
    for fsOp in [RemoteOperation.fileList, .fileRead, .fileMoveToTrash, .filePermanentDelete] {
        require(
            AgentVMRoutingPolicy.evaluate(operation: fsOp, mode: .agentVM, isVMRunning: false, isGuestAgentConnected: false) == .executeOnHost,
            "filesystem op \(fsOp.rawValue) stays descriptor-pinned on host Mac"
        )
    }
    count += 4

    // 5. Four-tier ExecutionTargetMode: Virtual Extended Display & Remote SSH routing
    require(
        ExecutionTargetMode.allCases == [.hostMac, .virtualDisplay, .agentVM, .remoteSSH],
        "ExecutionTargetMode exposes hostMac, virtualDisplay, agentVM, and remoteSSH in 4-tier order"
    )
    let vdisplayOps: [RemoteOperation] = [.screenCapture, .guiClick, .guiType, .guiHotkey, .guiScroll, .appOpen]
    for op in vdisplayOps {
        require(
            AgentVMRoutingPolicy.evaluate(
                operation: op,
                mode: .virtualDisplay,
                isVMRunning: false,
                isGuestAgentConnected: false,
                isVirtualDisplayReady: true
            ) == .dispatchToVirtualDisplay,
            "virtualDisplay mode dispatches \(op.rawValue) when virtual display is active"
        )
        if case .failClosed = AgentVMRoutingPolicy.evaluate(
            operation: op,
            mode: .virtualDisplay,
            isVMRunning: true,
            isGuestAgentConnected: true,
            isVirtualDisplayReady: false
        ) {
            // fail-closed verified
        } else {
            require(false, "virtualDisplay mode must fail closed when virtual display is inactive for \(op.rawValue)")
        }
    }
    require(
        AgentVMRoutingPolicy.evaluate(
            operation: .terminalRun,
            mode: .virtualDisplay,
            isVMRunning: false,
            isGuestAgentConnected: false,
            isVirtualDisplayReady: false
        ) == .executeOnHost,
        "terminal.run remains local on host in virtualDisplay mode"
    )
    require(
        AgentVMRoutingPolicy.evaluate(
            operation: .fileRead,
            mode: .virtualDisplay,
            isVMRunning: false,
            isGuestAgentConnected: false,
            isVirtualDisplayReady: false
        ) == .executeOnHost,
        "file.read remains local descriptor-pinned on host in virtualDisplay mode"
    )
    count += 1 + (vdisplayOps.count * 2) + 2

    // 6. Explicit Host <-> VM Clipboard Policy bounds
    require(AgentVMClipboardPolicy.boundedPlainText("") == "", "empty clipboard text stays empty")
    require(AgentVMClipboardPolicy.boundedPlainText("hello VM") == "hello VM", "plain clipboard text passes unchanged")
    let oversizedClipboard = String(repeating: "A", count: AgentVMClipboardPolicy.maximumClipboardBytes + 1024)
    let boundedClipboard = AgentVMClipboardPolicy.boundedPlainText(oversizedClipboard)
    require(
        boundedClipboard.utf8.count == AgentVMClipboardPolicy.maximumClipboardBytes,
        "oversized clipboard text clamps cleanly at 256 KB UTF-8 limit"
    )
    let clipReq = AgentVMVsockRequest(
        id: "clip-1",
        method: "clipboard.set",
        arguments: ["text": .string("ssh-ed25519-test-token")]
    )
    if case let .success(clipFrame) = AgentVMVsockFrameCodec.encodeFrame(clipReq) {
        require(!clipFrame.isEmpty, "clipboard.set vsock frame encodes cleanly")
    } else {
        require(false, "clipboard.set vsock frame encodes cleanly")
    }
    count += 4

    // 7. Protocol v2 framing (rpcCancel 0x04, fileChunk 0x10 <= 256 KiB, fileAck 0x11, v1 backward compat)
    let cancelPayload = AgentVMCancelPayload(operationID: "op-cancel-99", reason: "kill-switch")
    if case let .success(cancelWire) = AgentVMVsockFrameCodec.encodeV2JSON(cancelPayload, kind: .rpcCancel, streamID: 7) {
        let header = Data(cancelWire.prefix(AgentVMVsockFrameCodec.headerByteCount))
        let body = Data(cancelWire.dropFirst(AgentVMVsockFrameCodec.headerByteCount))
        require(
            AgentVMVsockFrameCodec.v2BodyLength(fromHeader: header) == .success(body.count),
            "v2BodyLength decodes rpcCancel frame length"
        )
        if case let .success(decodedFrame) = AgentVMVsockFrameCodec.decodeV2Frame(fromBody: body),
           case let .success(decodedCancel) = AgentVMVsockFrameCodec.decodePayload(AgentVMCancelPayload.self, from: decodedFrame.payload) {
            require(decodedFrame.kind == .rpcCancel && decodedFrame.streamID == 7 && decodedCancel == cancelPayload, "rpcCancel v2 frame round-trips cleanly")
        } else {
            require(false, "rpcCancel v2 frame should decode")
        }
    } else {
        require(false, "rpcCancel v2 frame should encode")
    }
    count += 2

    let rawBinary = Data((0..<4096).map { UInt8($0 % 251) })
    let chunkFrame = AgentVMFrame(kind: .fileChunk, streamID: 42, payload: rawBinary)
    if case let .success(chunkWire) = AgentVMVsockFrameCodec.encodeV2Frame(chunkFrame) {
        let body = Data(chunkWire.dropFirst(AgentVMVsockFrameCodec.headerByteCount))
        if case let .success(decodedChunk) = AgentVMVsockFrameCodec.decodeV2Frame(fromBody: body) {
            require(decodedChunk.kind == .fileChunk && decodedChunk.streamID == 42 && decodedChunk.payload == rawBinary, "fileChunk 0x10 preserves raw binary bytes with zero base64")
        } else {
            require(false, "fileChunk 0x10 should decode cleanly")
        }
    } else {
        require(false, "fileChunk 0x10 should encode cleanly")
    }
    let oversizedChunk = AgentVMFrame(
        kind: .fileChunk,
        streamID: 42,
        payload: Data(repeating: 0xAA, count: AgentVMVsockFrameCodec.maximumFileChunkBytes + 1)
    )
    require(
        AgentVMVsockFrameCodec.encodeV2Frame(oversizedChunk) == .failure(.payloadTooLarge),
        "fileChunk 0x10 enforces 256 KiB bound"
    )
    let ackPayload = AgentVMFileAckPayload(
        transferID: "xfer-1",
        streamID: 42,
        ackedOffset: 4096,
        totalBytes: 4096,
        sha256: String(repeating: "a", count: 64),
        committed: true
    )
    if case let .success(ackWire) = AgentVMVsockFrameCodec.encodeV2JSON(ackPayload, kind: .fileAck, streamID: 42),
       case let .success(decodedAckFrame) = AgentVMVsockFrameCodec.decodeV2Frame(fromBody: Data(ackWire.dropFirst(4))),
       case let .success(decodedAck) = AgentVMVsockFrameCodec.decodePayload(AgentVMFileAckPayload.self, from: decodedAckFrame.payload) {
        require(decodedAck == ackPayload && decodedAckFrame.kind == .fileAck, "fileAck 0x11 round-trips commit SHA-256 and offset")
    } else {
        require(false, "fileAck 0x11 should round-trip cleanly")
    }
    if case let .success(v1Wire) = AgentVMVsockFrameCodec.encodeFrame(req),
       case let .success(v1Wrapped) = AgentVMVsockFrameCodec.decodeV2Frame(fromBody: Data(v1Wire.dropFirst(4)), legacyDefaultKind: .rpcRequest) {
        require(v1Wrapped.kind == .rpcRequest && v1Wrapped.streamID == 0, "v2 decoder accepts v1.0 legacy JSON frames seamlessly")
    } else {
        require(false, "v2 decoder must retain v1.0 compatibility")
    }
    let unknownKindBody = Data([0x7F, 0x00, 0x00, 0x00, 0x01, 0x01])
    require(
        AgentVMVsockFrameCodec.decodeV2Frame(fromBody: unknownKindBody) == .failure(.unknownFrameKind),
        "unknown v2 frame kind fails closed"
    )
    count += 5

    // 8. Remote SSH & target-scoped file routing (zero local fallback invariant I_8)
    for remoteOp in [RemoteOperation.fileList, .fileRead, .fileWrite, .fileMoveToTrash, .terminalRun, .terminalCancel, .screenCapture, .guiClick, .guiDrag, .appOpen] {
        require(
            AgentVMRoutingPolicy.evaluate(
                operation: remoteOp,
                mode: .remoteSSH,
                isVMRunning: false,
                isGuestAgentConnected: false,
                isRemoteSSHConnected: true
            ) == .dispatchToRemoteSSH,
            "remoteSSH routes \(remoteOp.rawValue) exclusively to SSH transport when connected"
        )
        if case let .failClosed(reason) = AgentVMRoutingPolicy.evaluate(
            operation: remoteOp,
            mode: .remoteSSH,
            isVMRunning: true,
            isGuestAgentConnected: true,
            isRemoteSSHConnected: false
        ) {
            require(reason.contains(RemoteTargetErrorCode.agentUnreachable.rawValue), "disconnected remoteSSH reports AGENT_UNREACHABLE without host fallback for \(remoteOp.rawValue)")
        } else {
            require(false, "disconnected remoteSSH must never fall back to executeOnHost for \(remoteOp.rawValue)")
        }
    }
    require(
        AgentVMRoutingPolicy.evaluate(
            operation: .fileRead,
            mode: .agentVM,
            isVMRunning: true,
            isGuestAgentConnected: true,
            targetScopedFilesInAgentVM: true
        ) == .dispatchToGuestVM,
        "target-scoped Agent VM routes file.read inside VM when enabled"
    )
    require(
        AgentVMRoutingPolicy.evaluate(
            operation: .bridgePushToTarget,
            mode: .remoteSSH,
            isVMRunning: false,
            isGuestAgentConnected: false,
            isRemoteSSHConnected: true
        ) == .dispatchToRemoteSSH,
        "bridge.push_to_target routes via SSH when Remote SSH is active"
    )
    if case .failClosed = AgentVMRoutingPolicy.evaluate(
        operation: .bridgePullFromTarget,
        mode: .hostMac,
        isVMRunning: false,
        isGuestAgentConnected: false,
        isRemoteSSHConnected: false
    ) {
        // fail-closed verified
    } else {
        require(false, "bridge tools must fail closed in hostMac mode")
    }
    require(
        AgentVMRoutingPolicy.evaluate(
            operation: .sessionWait,
            mode: .remoteSSH,
            isVMRunning: false,
            isGuestAgentConnected: false,
            isRemoteSSHConnected: false
        ) == .executeOnHost,
        "session.wait stays local orchestrator wait regardless of target mode"
    )
    count += (10 * 2) + 4

    // 9. A5 Structured RemoteTargetErrorCode classification (must not misclassify FS/security errors as AGENT_UNREACHABLE)
    require(
        RemoteTargetErrorCode.classify(errorMessage: "SYMLINK_BLOCKED: symlink path not permitted") == .symlinkBlocked,
        "classify detects SYMLINK_BLOCKED"
    )
    require(
        RemoteTargetErrorCode.classify(errorMessage: "PATH_TRAVERSAL_BLOCKED: '..' forbidden") == .pathTraversalBlocked,
        "classify detects PATH_TRAVERSAL_BLOCKED"
    )
    require(
        RemoteTargetErrorCode.classify(errorMessage: "PATH_NOT_FOUND: no such file or directory") == .pathNotFound,
        "classify detects PATH_NOT_FOUND"
    )
    require(
        RemoteTargetErrorCode.classify(errorMessage: "PERMISSION_DENIED: access denied") == .permissionDenied,
        "classify detects PERMISSION_DENIED"
    )
    require(
        RemoteTargetErrorCode.classify(errorMessage: "PAYLOAD_TOO_LARGE: exceeds 64 MiB") == .payloadTooLarge,
        "classify detects PAYLOAD_TOO_LARGE"
    )
    require(
        RemoteTargetErrorCode.classify(errorMessage: "unknown argument") == .invalidArgument,
        "classify falls back to INVALID_ARGUMENT rather than AGENT_UNREACHABLE"
    )
    count += 6

    return count
}
