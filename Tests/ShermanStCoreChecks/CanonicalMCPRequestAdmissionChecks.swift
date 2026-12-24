import Foundation
import ShermanStCore

func runCanonicalMCPRequestAdmissionChecks() -> Int {
    var checks = 0
    func check(_ condition: Bool, _ message: String) {
        require(condition, message)
        checks += 1
    }

    let tunnelID = "tunnel_0123456789abcdef0123456789abcdef"
    let clientHash = String(repeating: "a", count: 64)
    let childHash = String(repeating: "c", count: 64)
    let profileHash = String(repeating: "b", count: 64)

    func peer(childPID: Int32 = 411, childStart: UInt64 = 1_800_000_001, childVersion: UInt32 = 7) -> CanonicalTunnelPeerContext {
        let policy = CanonicalTunnelPeerPolicy(
            expectedUID: 501,
            expectedAppPID: 300,
            expectedClientPID: 410,
            expectedClientStartTime: 1_800_000_000,
            expectedClientExecutablePath: "/private/tmp/synthetic-tunnel-client",
            expectedClientExecutableSHA256: clientHash,
            expectedChildExecutablePath: "/private/tmp/synthetic-sherman-st-mcp-server",
            expectedChildExecutableSHA256: childHash,
            expectedProfilePath: "/private/tmp/synthetic-session-profile.yaml",
            expectedProfileSHA256: profileHash,
            expectedTunnelID: tunnelID,
            expectedCredentialReferenceID: "runtime-key-ref-v3"
        )
        let evidence = CanonicalTunnelPeerEvidence(
            localPeerPID: childPID,
            auditTokenPID: childPID,
            auditTokenEUID: 501,
            childPID: childPID,
            childUID: 501,
            childParentPID: 410,
            childStartTime: childStart,
            childExecutablePath: "/private/tmp/synthetic-sherman-st-mcp-server",
            childExecutableSHA256: childHash,
            childPIDVersion: childVersion,
            clientPID: 410,
            clientUID: 501,
            clientParentPID: 300,
            clientStartTime: 1_800_000_000,
            clientExecutablePath: "/private/tmp/synthetic-tunnel-client",
            clientExecutableSHA256: clientHash,
            clientProfilePath: "/private/tmp/synthetic-session-profile.yaml",
            clientProfilePathArgument: "/private/tmp/synthetic-session-profile.yaml",
            clientProfileSHA256: profileHash,
            tunnelID: tunnelID,
            credentialReferenceID: "runtime-key-ref-v3",
            credentialSource: .fileReference,
            inheritedCredentialEnvironmentKeys: []
        )
        guard case let .success(context) = CanonicalTunnelPeerAttestor.attest(evidence: evidence, policy: policy) else {
            preconditionFailure("synthetic attested peer must be valid")
        }
        return context
    }

    func toolCall(
        id: Any = "req-1",
        name: String = "file.list",
        arguments: [String: Any] = ["root_id": "home-root", "path": "Documents"],
        metadata: [String: Any] = [
            "io.modelcontextprotocol/protocolVersion": "2026-07-28",
            "io.modelcontextprotocol/clientCapabilities": [String: Any]()
        ],
        extraTopLevel: [String: Any] = [:],
        extraParams: [String: Any] = [:]
    ) -> Data {
        var object: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id,
            "method": "tools/call",
            "params": [
                "_meta": metadata,
                "name": name,
                "arguments": arguments
            ]
        ]
        for (key, value) in extraTopLevel { object[key] = value }
        if !extraParams.isEmpty, var params = object["params"] as? [String: Any] {
            for (key, value) in extraParams { params[key] = value }
            object["params"] = params
        }
        return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
    }

    let validData = toolCall()
    let validated: ValidatedMCPToolRequest
    switch CanonicalMCPRequestAdmission.validate(validData) {
    case let .success(value):
        validated = value
    case .failure:
        require(false, "valid file.list JSON-RPC request validates")
        return checks
    }
    check(validated.requestID == "s:req-1", "string JSON-RPC IDs receive a distinct stable namespace")
    check(validated.operation == .fileList, "closed operation name maps to the typed file.list operation")
    check(validated.payload == .fileList(rootID: "home-root", path: "Documents"), "file.list arguments decode to the typed payload")
    check(validated.requestDigest.count == 64, "canonical request digest is SHA-256")

    let reorderedData = Data(#"{"params":{"arguments":{"path":"Documents","root_id":"home-root"},"name":"file.list","_meta":{"io.modelcontextprotocol/clientCapabilities":{},"io.modelcontextprotocol/protocolVersion":"2026-07-28"}},"method":"tools/call","id":"req-1","jsonrpc":"2.0"}"#.utf8)
    if case let .success(reordered) = CanonicalMCPRequestAdmission.validate(reorderedData) {
        check(reordered.requestDigest == validated.requestDigest, "canonical digest is independent of JSON object key order and whitespace")
    } else {
        check(false, "reordered semantically identical request validates")
    }

    if case let .success(numericID) = CanonicalMCPRequestAdmission.validate(toolCall(id: 7)) {
        check(numericID.requestID == "n:7", "integer JSON-RPC IDs receive a separate stable namespace")
    } else {
        check(false, "integer JSON-RPC request ID validates")
    }
    if case let .success(stringID) = CanonicalMCPRequestAdmission.validate(toolCall(id: "7")) {
        check(stringID.requestID == "s:7", "string and integer IDs cannot collide")
    } else {
        check(false, "string JSON-RPC request ID validates")
    }

    check(CanonicalMCPRequestAdmission.validate(Data(repeating: 0x20, count: CanonicalMCPRequestAdmission.maximumEnvelopeBytes + 1)) == .failure(.envelopeTooLarge), "envelopes above one MiB are rejected")
    check(CanonicalMCPRequestAdmission.validate(Data("{".utf8)) == .failure(.malformedJSON), "malformed JSON is rejected")
    check(CanonicalMCPRequestAdmission.validate(toolCall(extraTopLevel: ["peer_id": "forged"])) == .failure(.invalidTopLevelShape), "unknown top-level identity fields are rejected")
    check(CanonicalMCPRequestAdmission.validate(toolCall(id: true)) == .failure(.invalidRequestID), "boolean JSON-RPC IDs are rejected")
    check(CanonicalMCPRequestAdmission.validate(toolCall(id: 1.5)) == .failure(.invalidRequestID), "fractional JSON-RPC IDs are rejected")
    check(CanonicalMCPRequestAdmission.validate(toolCall(id: String(repeating: "x", count: 127))) == .failure(.invalidRequestID), "string IDs are bounded so the normalized replay key fits the ledger limit")
    check(CanonicalMCPRequestAdmission.validate(toolCall(id: 9_007_199_254_740_992)) == .failure(.invalidRequestID), "unsafe large numeric IDs are rejected rather than ambiguously rounded")
    check(CanonicalMCPRequestAdmission.validate(toolCall(name: "unknown.operation")) == .failure(.unknownOperation), "unknown operation names are rejected")
    check(CanonicalMCPRequestAdmission.validate(toolCall(name: "file.move_to_trash", arguments: ["root_id": "home-root", "path": "Documents/old.txt"])) == .failure(.unknownOperation), "mutating trash operation is absent from admission until its identity/approval gate is implemented")
    check(CanonicalMCPRequestAdmission.validate(toolCall(name: "file.permanent_delete", arguments: ["root_id": "home-root", "path": "Documents/old.txt"])) == .failure(.unknownOperation), "permanent deletion is unavailable and rejected before replay reservation")
    check(CanonicalMCPRequestAdmission.validate(toolCall(extraParams: ["peer": "forged"])) == .failure(.invalidParamsShape), "unknown params and peer identity claims are rejected")
    check(CanonicalMCPRequestAdmission.validate(toolCall(metadata: ["io.modelcontextprotocol/protocolVersion": "old", "io.modelcontextprotocol/clientCapabilities": [String: Any]()])) == .failure(.unsupportedProtocolVersion), "unsupported MCP protocol versions are rejected")
    check(CanonicalMCPRequestAdmission.validate(toolCall(metadata: ["io.modelcontextprotocol/protocolVersion": "2026-07-28"])) == .failure(.invalidProtocolMetadata), "required client capabilities metadata is enforced")
    if case .success = CanonicalMCPRequestAdmission.validate(toolCall(metadata: [
        "io.modelcontextprotocol/protocolVersion": "2026-07-28",
        "io.modelcontextprotocol/clientCapabilities": [String: Any](),
        "openai/userAgent": "ChatGPT",
        "progressToken": "tok-1"
    ])) {
        check(true, "standard vendor _meta extension keys are accepted when required protocol metadata is valid")
    } else {
        check(false, "standard vendor _meta extension keys are accepted when required protocol metadata is valid")
    }
    check(CanonicalMCPRequestAdmission.validate(toolCall(arguments: ["root_id": "home-root", "path": "/etc/passwd"])) == .failure(.invalidArguments), "absolute local paths are rejected as tool arguments")
    check(CanonicalMCPRequestAdmission.validate(toolCall(arguments: ["root_id": "home-root", "path": "../secret"])) == .failure(.invalidArguments), "parent traversal components are rejected")
    check(CanonicalMCPRequestAdmission.validate(toolCall(arguments: ["root_id": "home-root", "path": ""])) == .failure(.invalidArguments), "empty relative paths are rejected")

    if case let .success(appOpen) = CanonicalMCPRequestAdmission.validate(toolCall(name: "app.open", arguments: ["bundle_identifier": "com.apple.finder"])) {
        check(appOpen.payload == .appOpen(bundleIdentifier: "com.apple.finder"), "app.open decodes a dotted bundle identifier")
    } else {
        check(false, "valid app.open request validates")
    }
    check(CanonicalMCPRequestAdmission.validate(toolCall(name: "app.open", arguments: ["bundle_identifier": "not a bundle"])) == .failure(.invalidArguments), "malformed app bundle identifiers are rejected")

    if case let .success(terminal) = CanonicalMCPRequestAdmission.validate(toolCall(name: "terminal.run", arguments: ["command": "pwd", "working_directory": "/Users/tester"])) {
        check(terminal.payload == .terminalRun(command: "pwd", workingDirectory: "/Users/tester", idempotencyKey: nil), "terminal.run decodes a bounded command and optional working directory")
    } else {
        check(false, "valid terminal.run request validates")
    }
    check(CanonicalMCPRequestAdmission.validate(toolCall(name: "terminal.run", arguments: ["command": "  "])) == .failure(.invalidArguments), "empty terminal commands are rejected")
    check(CanonicalMCPRequestAdmission.validate(toolCall(name: "terminal.run", arguments: ["command": "pwd", "unexpected": true])) == .failure(.invalidArguments), "unknown terminal arguments are rejected")

    // Supervised GUI & screen capture tools
    if case let .success(capture) = CanonicalMCPRequestAdmission.validate(toolCall(name: "screen.capture", arguments: [:])) {
        check(capture.payload == .screenCapture(displayID: nil, maxWidth: 1280, format: "jpeg", label: nil, savePath: nil), "screen.capture defaults to 1280px jpeg")
    } else {
        check(false, "default screen.capture validates")
    }
    if case let .success(labeledCapture) = CanonicalMCPRequestAdmission.validate(toolCall(name: "screen.capture", arguments: ["label": "zara-homepage", "save_path": "shared/home.png"])) {
        check(labeledCapture.payload == .screenCapture(displayID: nil, maxWidth: 1280, format: "jpeg", label: "zara-homepage", savePath: "shared/home.png"), "screen.capture decodes label and relative save_path")
    } else {
        check(false, "screen.capture with label and save_path validates")
    }
    check(CanonicalMCPRequestAdmission.validate(toolCall(name: "screen.capture", arguments: ["save_path": "/tmp/escape.png"])) == .failure(.invalidArguments), "screen.capture rejects absolute save_path")
    check(CanonicalMCPRequestAdmission.validate(toolCall(name: "screen.capture", arguments: ["save_path": "../escape.png"])) == .failure(.invalidArguments), "screen.capture rejects traversal save_path")
    check(CanonicalMCPRequestAdmission.validate(toolCall(name: "screen.capture", arguments: ["max_width": 4000])) == .failure(.invalidArguments), "screen.capture rejects max_width above 3840")
    check(CanonicalMCPRequestAdmission.validate(toolCall(name: "screen.capture", arguments: ["max_width": 319])) == .failure(.invalidArguments), "screen.capture rejects max_width below 320")
    check(CanonicalMCPRequestAdmission.validate(toolCall(name: "screen.capture", arguments: ["resolution": "ultra_8k"])) == .failure(.invalidArguments), "screen.capture rejects invalid resolution preset")
    if case let .success(lowCap) = CanonicalMCPRequestAdmission.validate(toolCall(name: "screen.capture", arguments: ["resolution": "low"])) {
        check(lowCap.payload == .screenCapture(displayID: nil, maxWidth: 640, format: "jpeg", label: nil, savePath: nil), "screen.capture resolution='low' resolves to 640px")
    } else {
        check(false, "screen.capture resolution='low' validates")
    }
    if case let .success(nativeCap) = CanonicalMCPRequestAdmission.validate(toolCall(name: "screen.capture", arguments: ["resolution": "native"])) {
        check(nativeCap.payload == .screenCapture(displayID: nil, maxWidth: 3840, format: "jpeg", label: nil, savePath: nil), "screen.capture resolution='native' resolves to 3840px")
    } else {
        check(false, "screen.capture resolution='native' validates")
    }
    if case let .success(overrideCap) = CanonicalMCPRequestAdmission.validate(toolCall(name: "screen.capture", arguments: ["resolution": "low", "max_width": 1600])) {
        check(overrideCap.payload == .screenCapture(displayID: nil, maxWidth: 1600, format: "jpeg", label: nil, savePath: nil), "explicit max_width overrides resolution preset")
    } else {
        check(false, "explicit max_width with resolution preset validates")
    }
    check(CanonicalMCPRequestAdmission.validate(toolCall(name: "screen.capture", arguments: ["format": "bmp"])) == .failure(.invalidArguments), "screen.capture rejects unsupported image format")

    // Run lifecycle tools
    if case let .success(runStart) = CanonicalMCPRequestAdmission.validate(toolCall(name: "run.start", arguments: ["title": "Audit Build", "prompt": "Run full suite", "goal": "Verify pass"])) {
        check(runStart.payload == .runStart(title: "Audit Build", prompt: "Run full suite", goal: "Verify pass"), "run.start validates title, prompt, and optional goal")
    } else {
        check(false, "valid run.start validates")
    }
    check(CanonicalMCPRequestAdmission.validate(toolCall(name: "run.start", arguments: ["title": "Only Title"])) == .failure(.invalidArguments), "run.start requires prompt")
    if case let .success(runComplete) = CanonicalMCPRequestAdmission.validate(toolCall(name: "run.complete", arguments: ["summary": "All green", "outcome": "succeeded", "highlights": ["2,279 checks"], "mark_completed": true])) {
        check(runComplete.payload == .runComplete(summary: "All green", outcome: "succeeded", highlights: ["2,279 checks"], markCompleted: true), "run.complete validates summary, outcome, highlights, and mark_completed")
    } else {
        check(false, "valid run.complete validates")
    }
    check(CanonicalMCPRequestAdmission.validate(toolCall(name: "run.complete", arguments: ["summary": "Done", "outcome": "unknown"])) == .failure(.invalidArguments), "run.complete rejects unsupported outcome enum")

    if case let .success(click) = CanonicalMCPRequestAdmission.validate(toolCall(name: "gui.click", arguments: ["x": 640, "y": 420, "button": "double", "modifiers": ["cmd", "shift"]])) {
        check(click.payload == .guiClick(x: 640, y: 420, button: "double", modifiers: ["cmd", "shift"], coordinateSpace: "logical", displayGeneration: nil, captureID: nil, autoClickThrough: false), "gui.click decodes coordinates, button, and modifiers")
    } else {
        check(false, "valid gui.click request validates")
    }
    check(CanonicalMCPRequestAdmission.validate(toolCall(name: "gui.click", arguments: ["x": true, "y": 100])) == .failure(.invalidArguments), "gui.click rejects boolean coordinate")
    check(CanonicalMCPRequestAdmission.validate(toolCall(name: "gui.click", arguments: ["x": 10, "y": 20, "modifiers": ["cmd", "cmd"]])) == .failure(.invalidArguments), "gui.click rejects duplicate modifiers")

    if case let .success(typed) = CanonicalMCPRequestAdmission.validate(toolCall(name: "gui.type", arguments: ["text": "hello", "press_enter": true])) {
        check(typed.payload == .guiType(text: "hello", pressEnter: true), "gui.type decodes bounded text and press_enter")
    } else {
        check(false, "valid gui.type request validates")
    }
    if case let .success(longTyped) = CanonicalMCPRequestAdmission.validate(toolCall(name: "gui.type", arguments: ["text": String(repeating: "a", count: 8_192)])) {
        check(longTyped.operation == .guiType, "gui.type accepts large text > 4,096 chars (up to 65,536 chars)")
    } else {
        check(false, "gui.type accepts > 4,096 chars")
    }
    check(CanonicalMCPRequestAdmission.validate(toolCall(name: "gui.type", arguments: ["text": String(repeating: "a", count: 65_537)])) == .failure(.invalidArguments), "gui.type rejects text exceeding 65,536 chars")

    if case let .success(hotkey) = CanonicalMCPRequestAdmission.validate(toolCall(name: "gui.hotkey", arguments: ["keys": ["cmd", "l"]])) {
        check(hotkey.payload == .guiHotkey(keys: ["cmd", "l"]), "gui.hotkey decodes key array")
    } else {
        check(false, "valid gui.hotkey request validates")
    }
    check(CanonicalMCPRequestAdmission.validate(toolCall(name: "gui.hotkey", arguments: ["keys": [String]()])) == .failure(.invalidArguments), "gui.hotkey rejects empty keys array")

    if case let .success(scroll) = CanonicalMCPRequestAdmission.validate(toolCall(name: "gui.scroll", arguments: ["x": 300, "y": 400, "delta_y": -120])) {
        check(scroll.payload == .guiScroll(x: 300, y: 400, deltaX: 0, deltaY: -120, coordinateSpace: "logical", displayGeneration: nil), "gui.scroll decodes coordinates and delta_y with delta_x=0 default")
    } else {
        check(false, "valid gui.scroll request validates")
    }
    check(CanonicalMCPRequestAdmission.validate(toolCall(name: "gui.scroll", arguments: ["x": 300, "y": 400, "delta_y": 2000])) == .failure(.invalidArguments), "gui.scroll rejects out-of-range delta_y")

    let authority = CanonicalCommitAuthority()
    let firstPeer = peer()
    let firstResult = CanonicalMCPRequestAdmission.reserve(
        validData,
        peer: firstPeer,
        authority: authority,
        locallyGeneratedOperationID: "local-operation-001",
        monotonicNow: 10
    )
    if case let .reserved(request, operationID) = firstResult {
        check(request == validated && operationID == "local-operation-001", "first validated request reserves with the app-generated operation ID")
    } else {
        check(false, "first validated request reserves with the app-generated operation ID")
    }
    check(authority.replayReservationCount == 1, "request reservation is stored by the shared canonical authority")

    let duplicateResult = CanonicalMCPRequestAdmission.reserve(
        validData,
        peer: firstPeer,
        authority: authority,
        locallyGeneratedOperationID: "local-operation-duplicate",
        monotonicNow: 11
    )
    if case let .duplicateInFlight(_, operationID) = duplicateResult {
        check(operationID == "local-operation-001", "same-generation duplicate reuses the original operation ID and cannot start again")
    } else {
        check(false, "same-generation duplicate is classified as in-flight")
    }

    let changedRequest = toolCall(arguments: ["root_id": "home-root", "path": "Desktop"])
    check(
        CanonicalMCPRequestAdmission.reserve(
            changedRequest,
            peer: firstPeer,
            authority: authority,
            locallyGeneratedOperationID: "local-operation-substitute",
            monotonicNow: 12
        ) == .requestIDConflict,
        "same request ID with a different canonical digest is rejected"
    )

    let restartedPeer = peer(childPID: 415, childStart: 1_800_000_005, childVersion: 8)
    let crossGeneration = CanonicalMCPRequestAdmission.reserve(
        validData,
        peer: restartedPeer,
        authority: authority,
        locallyGeneratedOperationID: "local-operation-after-restart",
        monotonicNow: 13
    )
    if case let .generationChangedInFlight(_, operationID) = crossGeneration {
        check(operationID == "local-operation-001", "cross-generation in-flight duplicate requires reconciliation and retains the original operation ID")
    } else {
        check(false, "cross-generation in-flight duplicate is not admitted as new work")
    }

    check(
        authority.completeRemoteRequest(
            peerID: firstPeer.peerID,
            requestID: validated.requestID,
            requestDigest: validated.requestDigest,
            operationID: "local-operation-001",
            now: 14
        ),
        "only the matching canonical operation ID and digest can complete the replay reservation"
    )
    let completedDuplicate = CanonicalMCPRequestAdmission.reserve(
        validData,
        peer: restartedPeer,
        authority: authority,
        locallyGeneratedOperationID: "local-operation-after-completion",
        monotonicNow: 15
    )
    if case let .duplicateCompleted(_, operationID) = completedDuplicate {
        check(operationID == "local-operation-001", "completed duplicate returns the original operation ID and never restarts work")
    } else {
        check(false, "completed duplicate is recognized across process generations")
    }

    let beforeInvalid = authority.replayReservationCount
    let invalidAdmission = CanonicalMCPRequestAdmission.reserve(
        toolCall(name: "not.allowed"),
        peer: firstPeer,
        authority: authority,
        locallyGeneratedOperationID: "local-operation-invalid",
        monotonicNow: 16
    )
    check(invalidAdmission == .invalid(.unknownOperation), "invalid request is rejected before replay reservation")
    check(authority.replayReservationCount == beforeInvalid, "invalid request does not consume replay capacity")

    // v1.1 closed schemas: bridge.push_to_target, bridge.pull_from_target, session.wait, file.write
    if case let .success(pushReq) = CanonicalMCPRequestAdmission.validate(
        toolCall(name: "bridge.push_to_target", arguments: [
            "source_root": "project",
            "relative_path": "shared/dataset.csv",
            "target_path": "inputs/dataset.csv",
            "purpose": "Upload training CSV to remote GPU host"
        ])
    ) {
        check(pushReq.operation == .bridgePushToTarget, "bridge.push_to_target validates cleanly")
    } else {
        check(false, "valid bridge.push_to_target must validate")
    }
    check(
        CanonicalMCPRequestAdmission.validate(
            toolCall(name: "bridge.push_to_target", arguments: [
                "source_root": "home",
                "relative_path": "../.ssh/id_ed25519",
                "target_path": "stolen",
                "purpose": "bad"
            ])
        ) == .failure(.invalidArguments),
        "bridge.push_to_target rejects parent traversal"
    )
    if case let .success(pullReq) = CanonicalMCPRequestAdmission.validate(
        toolCall(name: "bridge.pull_from_target", arguments: [
            "target_path": "outputs/model.bin",
            "destination_root": "project",
            "relative_path": "runs/run-1/artifacts/model.bin",
            "purpose": "Collect trained artifact"
        ])
    ) {
        check(pullReq.operation == .bridgePullFromTarget, "bridge.pull_from_target validates cleanly")
    } else {
        check(false, "valid bridge.pull_from_target must validate")
    }
    check(
        CanonicalMCPRequestAdmission.validate(
            toolCall(name: "session.wait", arguments: ["seconds": 31])
        ) == .failure(.invalidArguments),
        "session.wait rejects waits > 30 seconds"
    )
    if case let .success(waitReq) = CanonicalMCPRequestAdmission.validate(
        toolCall(name: "session.wait", arguments: ["seconds": 15])
    ) {
        check(waitReq.payload == .sessionWait(seconds: 15), "session.wait accepts 1...30 seconds")
    } else {
        check(false, "valid session.wait must validate")
    }

    // v1.1.1: gui.click & gui.scroll coordinate_space + display_generation, gui.drag, terminal.cancel, commandTooLong
    for space in ["logical", "image", "normalized_1000"] {
        if case let .success(clickSpace) = CanonicalMCPRequestAdmission.validate(
            toolCall(name: "gui.click", arguments: ["x": 100, "y": 200, "coordinate_space": space])
        ) {
            check(clickSpace.payload == .guiClick(x: 100, y: 200, button: "left", modifiers: [], coordinateSpace: space, displayGeneration: nil), "gui.click accepts coordinate_space=\(space)")
        } else {
            check(false, "gui.click must accept coordinate_space=\(space)")
        }
        if case let .success(scrollSpace) = CanonicalMCPRequestAdmission.validate(
            toolCall(name: "gui.scroll", arguments: ["x": 100, "y": 200, "delta_y": -50, "coordinate_space": space, "display_generation": 42])
        ) {
            check(scrollSpace.payload == .guiScroll(x: 100, y: 200, deltaX: 0, deltaY: -50, coordinateSpace: space, displayGeneration: 42, captureID: nil), "gui.scroll accepts coordinate_space=\(space) + display_generation")
        } else {
            check(false, "gui.scroll must accept coordinate_space=\(space) + display_generation")
        }
    }
    if case let .success(scrollDir) = CanonicalMCPRequestAdmission.validate(
        toolCall(name: "gui.scroll", arguments: ["x": 100, "y": 200, "direction": "down", "amount": 12])
    ) {
        check(scrollDir.payload == .guiScroll(x: 100, y: 200, deltaX: 0, deltaY: -12, coordinateSpace: "logical", displayGeneration: nil, captureID: nil), "gui.scroll direction='down' translates to negative deltaY")
    } else {
        check(false, "gui.scroll direction sugar must validate")
    }
    if case let .success(clickGenOnly) = CanonicalMCPRequestAdmission.validate(
        toolCall(name: "gui.click", arguments: ["x": 10, "y": 20, "display_generation": 7])
    ) {
        check(clickGenOnly.payload == .guiClick(x: 10, y: 20, button: "left", modifiers: [], coordinateSpace: "logical", displayGeneration: 7, captureID: nil, autoClickThrough: false), "gui.click accepts display_generation alone")
    } else {
        check(false, "gui.click must accept display_generation alone")
    }
    check(
        CanonicalMCPRequestAdmission.validate(
            toolCall(name: "gui.click", arguments: ["x": 10, "y": 20, "coordinate_space": "invalid_space"])
        ) == .failure(.invalidArguments),
        "gui.click rejects invalid coordinate_space"
    )
    check(
        CanonicalMCPRequestAdmission.validate(
            toolCall(name: "gui.scroll", arguments: ["x": 10, "y": 20, "delta_y": -10, "display_generation": -1])
        ) == .failure(.invalidArguments),
        "gui.scroll rejects negative display_generation"
    )
    if case let .success(dragReq) = CanonicalMCPRequestAdmission.validate(
        toolCall(name: "gui.drag", arguments: [
            "start_x": 100, "start_y": 150, "end_x": 400, "end_y": 350,
            "button": "left", "duration_ms": 300,
            "coordinate_space": "image", "display_generation": 5
        ])
    ) {
        check(dragReq.payload == .guiDrag(points: [GUIWaypoint(x: 100, y: 150), GUIWaypoint(x: 400, y: 350)], button: "left", durationMs: 300, interpolation: "linear", coordinateSpace: "image", displayGeneration: 5, captureID: nil), "gui.drag validates all fields cleanly")
    } else {
        check(false, "valid gui.drag must validate")
    }
    if case let .success(polyDragReq) = CanonicalMCPRequestAdmission.validate(
        toolCall(name: "gui.drag", arguments: [
            "points": [["x": 10, "y": 10], ["x": 50, "y": 80], ["x": 100, "y": 20]],
            "interpolation": "smooth",
            "capture_id": "cap-abc123"
        ])
    ) {
        check(polyDragReq.payload == .guiDrag(points: [GUIWaypoint(x: 10, y: 10), GUIWaypoint(x: 50, y: 80), GUIWaypoint(x: 100, y: 20)], button: "left", durationMs: 300, interpolation: "smooth", coordinateSpace: "logical", displayGeneration: nil, captureID: "cap-abc123"), "gui.drag accepts multi-waypoint points with smooth interpolation and capture_id")
    } else {
        check(false, "gui.drag points array must validate")
    }
    check(
        CanonicalMCPRequestAdmission.validate(
            toolCall(name: "gui.drag", arguments: ["start_x": 0, "start_y": 0, "end_x": 100, "end_y": 100, "duration_ms": 10_000])
        ) == .failure(.invalidArguments),
        "gui.drag rejects out-of-range duration_ms"
    )
    if case let .success(cancelReq) = CanonicalMCPRequestAdmission.validate(
        toolCall(name: "terminal.cancel", arguments: ["operation_id": "op-123"])
    ) {
        check(cancelReq.payload == .terminalCancel(operationID: "op-123"), "terminal.cancel validates operation_id")
    } else {
        check(false, "valid terminal.cancel must validate")
    }
    if case let .success(idemTerminal) = CanonicalMCPRequestAdmission.validate(
        toolCall(name: "terminal.run", arguments: ["command": "echo hi", "idempotency_key": "idem-term-1"])
    ) {
        check(idemTerminal.payload == .terminalRun(command: "echo hi", workingDirectory: nil, idempotencyKey: "idem-term-1"), "terminal.run preserves optional idempotency_key")
    } else {
        check(false, "terminal.run with idempotency_key must validate")
    }
    check(
        CanonicalMCPRequestAdmission.validate(
            toolCall(name: "terminal.run", arguments: ["command": String(repeating: "a", count: 16_385)])
        ) == .failure(.commandTooLong),
        "terminal.run > 16384 chars fails closed with .commandTooLong"
    )

    // v1.2: target.list and target.select
    if case let .success(listTargets) = CanonicalMCPRequestAdmission.validate(
        toolCall(name: "target.list", arguments: [:])
    ) {
        check(listTargets.payload == .targetList, "target.list validates with empty arguments")
    } else {
        check(false, "target.list must validate")
    }
    check(
        CanonicalMCPRequestAdmission.validate(
            toolCall(name: "target.list", arguments: ["extra": true])
        ) == .failure(.invalidArguments),
        "target.list rejects unknown arguments"
    )
    if case let .success(selectTarget) = CanonicalMCPRequestAdmission.validate(
        toolCall(name: "target.select", arguments: ["target_id": "remoteSSH:dev-ubuntu-box"])
    ) {
        check(selectTarget.payload == .targetSelect(targetID: "remoteSSH:dev-ubuntu-box"), "target.select validates valid target_id")
    } else {
        check(false, "valid target.select must validate")
    }
    check(
        CanonicalMCPRequestAdmission.validate(
            toolCall(name: "target.select", arguments: ["target_id": "not-a-valid-target"])
        ) == .failure(.invalidArguments),
        "target.select rejects malformed target_id"
    )

    // v1.3 Wave 1 closed schemas: screen.capture(region/zoom/grid), gui.inspect, gui.click_element, screen.ocr, window.*, gui.move/mouse_down/key_down/cursor, clipboard.*
    if case let .success(capRegion) = CanonicalMCPRequestAdmission.validate(
        toolCall(name: "screen.capture", arguments: ["region": ["x": 10, "y": 20, "width": 300, "height": 200], "zoom": 2.0, "grid_overlay": true])
    ) {
        check(capRegion.operation == .screenCapture, "screen.capture validates region, zoom, and grid_overlay")
    } else {
        check(false, "screen.capture with region/zoom/grid_overlay must validate")
    }
    if case let .success(inspectReq) = CanonicalMCPRequestAdmission.validate(
        toolCall(name: "gui.inspect", arguments: ["app_bundle_id": "com.apple.Safari", "max_depth": 6, "interactive_only": true])
    ) {
        check(inspectReq.operation == .guiInspect, "gui.inspect validates bounded parameters")
    } else {
        check(false, "gui.inspect must validate")
    }
    check(
        CanonicalMCPRequestAdmission.validate(
            toolCall(name: "gui.click_element", arguments: ["button": "left"])
        ) == .failure(.invalidArguments),
        "gui.click_element rejects missing element_id and selector"
    )
    if case let .success(waitReq) = CanonicalMCPRequestAdmission.validate(
        toolCall(name: "screen.wait_for", arguments: ["condition": "text", "query": "Ready", "timeout_seconds": 5.0])
    ) {
        check(waitReq.operation == .screenWaitFor, "screen.wait_for validates text condition")
    } else {
        check(false, "screen.wait_for must validate")
    }
    if case let .success(winMoveReq) = CanonicalMCPRequestAdmission.validate(
        toolCall(name: "window.move", arguments: ["app_bundle_id": "com.apple.TextEdit", "destination": "virtual_display"])
    ) {
        check(winMoveReq.operation == .windowMove, "window.move validates destination virtual_display")
    } else {
        check(false, "window.move must validate")
    }
    if case let .success(clipReq) = CanonicalMCPRequestAdmission.validate(
        toolCall(name: "clipboard.write", arguments: ["text": "notes", "scope": "agent"])
    ) {
        check(clipReq.operation == .clipboardWrite && clipReq.payload == .clipboardWrite(text: "notes", scope: "agent"), "clipboard.write validates agent scope")
    } else {
        check(false, "clipboard.write must validate")
    }
    check(
        CanonicalMCPRequestAdmission.validate(
            toolCall(name: "clipboard.read", arguments: ["scope": "invalid"])
        ) == .failure(.invalidArguments),
        "clipboard.read rejects unknown scope"
    )

    return checks
}
