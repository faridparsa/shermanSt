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

    // 5. Three-tier ExecutionTargetMode: Virtual Extended Display routing
    require(
        ExecutionTargetMode.allCases == [.hostMac, .virtualDisplay, .agentVM],
        "ExecutionTargetMode exposes hostMac, virtualDisplay, and agentVM in 3-tier order"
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

    return count
}
