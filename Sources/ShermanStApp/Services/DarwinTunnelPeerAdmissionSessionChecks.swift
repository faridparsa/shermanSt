import Darwin
import Foundation
import ShermanStCore

func runDarwinTunnelPeerAdmissionSessionChecks() -> String {
    var checks = 0
    func check(_ condition: @autoclosure () -> Bool, _ message: String) {
        precondition(condition(), message)
        checks += 1
    }

    func makePair() -> [Int32]? {
        var descriptors: [Int32] = [-1, -1]
        let result = descriptors.withUnsafeMutableBufferPointer {
            socketpair(AF_UNIX, SOCK_STREAM, 0, $0.baseAddress)
        }
        return result == 0 ? descriptors : nil
    }

    func makePeerContext() -> CanonicalTunnelPeerContext {
        let clientHash = String(repeating: "a", count: 64)
        let childHash = String(repeating: "c", count: 64)
        let profileHash = String(repeating: "b", count: 64)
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
            expectedTunnelID: "tunnel_0123456789abcdef0123456789abcdef",
            expectedCredentialReferenceID: "runtime-key-ref-v3"
        )
        let evidence = CanonicalTunnelPeerEvidence(
            localPeerPID: 411,
            auditTokenPID: 411,
            auditTokenEUID: 501,
            childPID: 411,
            childUID: 501,
            childParentPID: 410,
            childStartTime: 1_800_000_001,
            childExecutablePath: "/private/tmp/synthetic-sherman-st-mcp-server",
            childExecutableSHA256: childHash,
            childPIDVersion: 7,
            clientPID: 410,
            clientUID: 501,
            clientParentPID: 300,
            clientStartTime: 1_800_000_000,
            clientExecutablePath: "/private/tmp/synthetic-tunnel-client",
            clientExecutableSHA256: clientHash,
            clientProfilePath: "/private/tmp/synthetic-session-profile.yaml",
            clientProfilePathArgument: "/private/tmp/synthetic-session-profile.yaml",
            clientProfileSHA256: profileHash,
            tunnelID: "tunnel_0123456789abcdef0123456789abcdef",
            credentialReferenceID: "runtime-key-ref-v3",
            credentialSource: .fileReference,
            inheritedCredentialEnvironmentKeys: []
        )
        guard case let .success(context) = CanonicalTunnelPeerAttestor.attest(evidence: evidence, policy: policy) else {
            preconditionFailure("synthetic tunnel peer context must attest")
        }
        return context
    }

    func request(path: String = "Documents") -> Data {
        let object: [String: Any] = [
            "jsonrpc": "2.0",
            "id": "session-request-1",
            "method": "tools/call",
            "params": [
                "_meta": [
                    "io.modelcontextprotocol/protocolVersion": CanonicalMCPRequestAdmission.protocolVersion,
                    "io.modelcontextprotocol/clientCapabilities": [String: Any]()
                ],
                "name": "file.list",
                "arguments": ["root_id": "home-root", "path": path]
            ]
        ]
        return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
    }

    func response(_ frame: TunnelPeerControlFrame) -> [String: Any]? {
        try? JSONSerialization.jsonObject(with: frame.payload) as? [String: Any]
    }

    guard let pair = makePair() else { preconditionFailure("socketpair fixture creation failed") }
    defer { _ = Darwin.close(pair[1]) }
    let context = makePeerContext()
    let connection = DarwinTunnelPeerConnection(fileDescriptor: pair[0], context: context)
    let peerChannel = DarwinTunnelPeerControlChannel(fileDescriptor: pair[1])
    let authority = CanonicalCommitAuthority()
    let session = DarwinTunnelPeerAdmissionSession(connection: connection, authority: authority, admissionEnabled: true)

    let valid = request()
    switch peerChannel.send(kind: .request, payload: valid) {
    case .success(let sequence): check(sequence == 1, "child-to-app request sequence begins at one")
    case .failure: check(false, "child-to-app request sequence begins at one")
    }
    switch session.handleNextRequest(monotonicNow: 10, locallyGeneratedOperationID: "app-operation-001") {
    case let .success(.reserved(_, operationID)):
        check(operationID == "app-operation-001", "app session reserves the first request with its locally generated operation ID")
    case .success:
        check(false, "first request is reserved")
    case .failure:
        check(false, "first request is reserved")
    }
    if case let .success(frame) = peerChannel.receive(expectedKind: .admission),
       let body = response(frame) {
        check(body["status"] as? String == "reserved", "app returns a typed reserved admission status")
        check(body["operation_id"] as? String == "app-operation-001", "app returns its operation ID, not a remote-supplied value")
    } else {
        check(false, "app returns a typed reserved admission response")
        check(false, "app returns a typed reserved admission response")
    }

    _ = peerChannel.send(kind: .request, payload: valid)
    if case let .success(.duplicateInFlight(_, operationID)) = session.handleNextRequest(
        monotonicNow: 11,
        locallyGeneratedOperationID: "app-operation-duplicate"
    ) {
        check(operationID == "app-operation-001", "duplicate request reuses the first operation ID")
    } else {
        check(false, "duplicate request is not admitted as new work")
    }
    if case let .success(frame) = peerChannel.receive(expectedKind: .admission),
       let body = response(frame) {
        check(body["status"] as? String == "duplicate_in_flight", "duplicate response is typed as in-flight")
        check(body["operation_id"] as? String == "app-operation-001", "duplicate response preserves original operation ID")
    } else {
        check(false, "duplicate admission response is delivered")
        check(false, "duplicate admission response is delivered")
    }

    _ = peerChannel.send(kind: .request, payload: request(path: "Desktop"))
    if case .success(.requestIDConflict) = session.handleNextRequest(
        monotonicNow: 12,
        locallyGeneratedOperationID: "app-operation-conflict"
    ) {
        check(true, "same JSON-RPC ID with a different digest is rejected")
    } else {
        check(false, "same JSON-RPC ID with a different digest is rejected")
    }
    if case let .success(frame) = peerChannel.receive(expectedKind: .admission),
       let body = response(frame) {
        check(body["status"] as? String == "request_id_conflict", "digest conflict is returned as a typed admission status")
    } else {
        check(false, "digest conflict response is delivered")
    }

    _ = peerChannel.send(kind: .request, payload: Data("{".utf8))
    if case .success(.invalid(.malformedJSON)) = session.handleNextRequest(
        monotonicNow: 13,
        locallyGeneratedOperationID: "app-operation-invalid"
    ) {
        check(true, "malformed request is rejected before replay admission")
    } else {
        check(false, "malformed request is rejected before replay admission")
    }
    if case let .success(frame) = peerChannel.receive(expectedKind: .admission),
       let body = response(frame) {
        check(body["status"] as? String == "invalid_request", "malformed request receives a typed invalid response")
    } else {
        check(false, "invalid request response is delivered")
    }

    check(authority.replayReservationCount == 1, "session leaves only the original valid request reserved")
    connection.close()
    check(!connection.isOpen, "closing the app connection closes the owned control channel")

    // If the peer closes its read side after sending a complete request, the
    // app must report a response-transport failure and retire its connection.
    guard let responseFailurePair = makePair() else {
        preconditionFailure("response-failure socketpair fixture creation failed")
    }
    var responseNoSignal: Int32 = 1
    let responseSocketConfigured = withUnsafePointer(to: &responseNoSignal) {
        setsockopt(
            responseFailurePair[0], SOL_SOCKET, SO_NOSIGPIPE, $0,
            socklen_t(MemoryLayout<Int32>.size)
        )
    } == 0
    check(responseSocketConfigured, "response-failure fixture configures SO_NOSIGPIPE on the app socket")
    let responseFailureConnection = DarwinTunnelPeerConnection(
        fileDescriptor: responseFailurePair[0], context: context
    )
    let responseFailurePeer = DarwinTunnelPeerControlChannel(
        fileDescriptor: responseFailurePair[1]
    )
    let responseFailureSession = DarwinTunnelPeerAdmissionSession(
        connection: responseFailureConnection, authority: CanonicalCommitAuthority()
    )
    check(
        responseFailurePeer.send(kind: .request, payload: valid) == .success(1),
        "response-failure fixture queues a complete request before peer read shutdown"
    )
    _ = Darwin.close(responseFailurePair[1])
    if case .failure(.responseTransport(.io(_))) = responseFailureSession.handleNextRequest(
        monotonicNow: 19, locallyGeneratedOperationID: "response-write-failure"
    ) {
        check(true, "failed admission response is surfaced as a typed transport failure")
    } else {
        check(false, "failed admission response is surfaced as a typed transport failure")
    }
    check(
        !responseFailureConnection.isOpen,
        "failed admission response closes the app-owned attested connection"
    )
    responseFailureConnection.close()

    // The receive loop must translate the same failed response write into a
    // terminal failed exit rather than spinning or reporting peer EOF.
    guard let loopFailurePair = makePair() else {
        preconditionFailure("loop response-failure socketpair fixture creation failed")
    }
    var loopNoSignal: Int32 = 1
    let loopSocketConfigured = withUnsafePointer(to: &loopNoSignal) {
        setsockopt(
            loopFailurePair[0], SOL_SOCKET, SO_NOSIGPIPE, $0,
            socklen_t(MemoryLayout<Int32>.size)
        )
    } == 0
    check(loopSocketConfigured, "loop response-failure fixture configures SO_NOSIGPIPE")
    let loopFailureConnection = DarwinTunnelPeerConnection(
        fileDescriptor: loopFailurePair[0], context: context
    )
    let loopFailurePeer = DarwinTunnelPeerControlChannel(
        fileDescriptor: loopFailurePair[1]
    )
    let loopFailureSession = DarwinTunnelPeerAdmissionSession(
        connection: loopFailureConnection, authority: CanonicalCommitAuthority()
    )
    check(
        loopFailurePeer.send(kind: .request, payload: valid) == .success(1),
        "loop response-failure fixture queues a complete request"
    )
    _ = Darwin.close(loopFailurePair[1])
    check(
        loopFailureSession.runUntilClosed() == .failed,
        "admission loop exits failed when its response transport fails"
    )
    check(
        !loopFailureConnection.isOpen,
        "admission loop leaves the connection closed after response failure"
    )
    loopFailureConnection.close()

    guard let eofPair = makePair() else { preconditionFailure("EOF socketpair fixture creation failed") }
    let eofConnection = DarwinTunnelPeerConnection(fileDescriptor: eofPair[0], context: context)
    let eofSession = DarwinTunnelPeerAdmissionSession(connection: eofConnection, authority: CanonicalCommitAuthority())
    _ = Darwin.shutdown(eofPair[1], SHUT_WR)
    if case .failure(.peerClosed) = eofSession.handleNextRequest(monotonicNow: 20, locallyGeneratedOperationID: "app-operation-eof") {
        check(true, "peer EOF stops admission without reserving work")
    } else {
        check(false, "peer EOF stops admission without reserving work")
    }
    eofConnection.close()
    _ = Darwin.close(eofPair[1])

    guard let disabledPair = makePair() else { preconditionFailure("disabled-admission socketpair fixture creation failed") }
    let disabledConnection = DarwinTunnelPeerConnection(fileDescriptor: disabledPair[0], context: context)
    let disabledPeer = DarwinTunnelPeerControlChannel(fileDescriptor: disabledPair[1])
    let disabledAuthority = CanonicalCommitAuthority()
    let disabledSession = DarwinTunnelPeerAdmissionSession(connection: disabledConnection, authority: disabledAuthority)
    _ = disabledPeer.send(kind: .request, payload: valid)
    if case .success(.dispatchUnavailable) = disabledSession.handleNextRequest(monotonicNow: 30, locallyGeneratedOperationID: "must-not-reserve") {
        check(true, "default app admission mode fails closed while dispatch is disabled")
    } else {
        check(false, "default app admission mode fails closed while dispatch is disabled")
    }
    if case let .success(frame) = disabledPeer.receive(expectedKind: .admission),
       let body = response(frame) {
        check(body["status"] as? String == "dispatch_unavailable", "disabled mode returns an explicit no-dispatch status")
    } else {
        check(false, "disabled mode returns an explicit no-dispatch status")
    }
    check(disabledAuthority.replayReservationCount == 0, "disabled mode never reserves replay capacity")
    disabledConnection.close()
    _ = Darwin.close(disabledPair[1])

    guard let loopPair = makePair() else { preconditionFailure("loop socketpair fixture creation failed") }
    let loopConnection = DarwinTunnelPeerConnection(fileDescriptor: loopPair[0], context: context)
    let loopPeer = DarwinTunnelPeerControlChannel(fileDescriptor: loopPair[1])
    let loopAuthority = CanonicalCommitAuthority()
    let loopSession = DarwinTunnelPeerAdmissionSession(connection: loopConnection, authority: loopAuthority, admissionEnabled: true)
    check(loopPeer.send(kind: .request, payload: valid) == .success(1), "loop fixture queues its first request")
    check(loopPeer.send(kind: .request, payload: valid) == .success(2), "loop fixture queues its duplicate request")
    _ = Darwin.shutdown(loopPair[1], SHUT_WR)
    check(loopSession.runUntilClosed() == .peerClosed, "app admission loop processes queued requests and exits on peer EOF")
    check(!loopConnection.isOpen && loopAuthority.replayReservationCount == 1, "loop closes the attested connection and retains one replay reservation")
    if case let .success(firstFrame) = loopPeer.receive(expectedKind: .admission),
       case let .success(secondFrame) = loopPeer.receive(expectedKind: .admission),
       let firstBody = response(firstFrame),
       let secondBody = response(secondFrame) {
        check(firstBody["status"] as? String == "reserved", "loop sends the initial reservation result")
        check(secondBody["status"] as? String == "duplicate_in_flight" &&
              secondBody["operation_id"] as? String == firstBody["operation_id"] as? String,
              "loop preserves one operation ID across duplicate requests")
    } else {
        check(false, "loop sends both ordered admission responses")
        check(false, "loop sends both ordered admission responses")
    }
    _ = Darwin.close(loopPair[1])

    // Spawn the real helper frame client with only one inherited socket FD and
    // a sanitized environment; the app side runs the actual admission loop.
    guard let e2ePair = makePair() else { preconditionFailure("end-to-end socketpair fixture creation failed") }
    var noSignal: Int32 = 1
    _ = setsockopt(e2ePair[0], SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
    _ = setsockopt(e2ePair[1], SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))

    var actions: posix_spawn_file_actions_t? = nil
    let actionsInitialized = posix_spawn_file_actions_init(&actions) == 0
    check(actionsInitialized, "end-to-end fixture initializes sanitized spawn actions")
    guard actionsInitialized else {
        _ = Darwin.close(e2ePair[0])
        _ = Darwin.close(e2ePair[1])
        preconditionFailure("posix_spawn file actions unavailable")
    }
    defer { posix_spawn_file_actions_destroy(&actions) }
    let closeParentEndpoint = posix_spawn_file_actions_addclose(&actions, e2ePair[0])
    let duplicatePeerEndpoint = posix_spawn_file_actions_adddup2(&actions, e2ePair[1], 3)
    let closeOriginalPeerEndpoint = e2ePair[1] == 3 ? 0 : posix_spawn_file_actions_addclose(&actions, e2ePair[1])
    check(closeParentEndpoint == 0 && duplicatePeerEndpoint == 0 && closeOriginalPeerEndpoint == 0,
          "helper inherits only the duplicated peer socket descriptor")

    let executableURL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
    let executableDirectory = executableURL.deletingLastPathComponent()
    let bundledHelperURL = Bundle.main.bundleURL
        .appendingPathComponent("Contents/Helpers/ShermanStMCPServer", isDirectory: false)
    let adjacentHelperURL = executableDirectory.appendingPathComponent("ShermanStMCPServer", isDirectory: false)
    let helperCandidates = [bundledHelperURL, adjacentHelperURL]
    guard let helperURL = helperCandidates.first(where: {
        FileManager.default.isExecutableFile(atPath: $0.path)
    }) else {
        _ = Darwin.close(e2ePair[0])
        _ = Darwin.close(e2ePair[1])
        preconditionFailure("synthetic helper spawn prerequisites failed: no bundled or adjacent helper executable")
    }
    let helperPath = helperURL.path
    check(FileManager.default.isExecutableFile(atPath: helperPath), "MCP helper resolves from either the app bundle or Swift build directory")
    guard closeParentEndpoint == 0,
          duplicatePeerEndpoint == 0,
          closeOriginalPeerEndpoint == 0,
          FileManager.default.isExecutableFile(atPath: helperPath) else {
        _ = Darwin.close(e2ePair[0])
        _ = Darwin.close(e2ePair[1])
        preconditionFailure("synthetic helper spawn prerequisites failed")
    }

    var argv: [UnsafeMutablePointer<CChar>?] = [
        strdup(helperPath),
        strdup("--self-test-control-client-fd"),
        strdup("3"),
        nil
    ]
    var envp: [UnsafeMutablePointer<CChar>?] = [strdup("LANG=C"), nil]
    defer {
        for value in argv where value != nil { free(value) }
        for value in envp where value != nil { free(value) }
    }
    var helperPID: pid_t = 0
    let spawnResult = helperPath.withCString { executable in
        argv.withUnsafeMutableBufferPointer { argvBuffer in
            envp.withUnsafeMutableBufferPointer { envBuffer in
                posix_spawn(&helperPID, executable, &actions, nil, argvBuffer.baseAddress, envBuffer.baseAddress)
            }
        }
    }
    check(spawnResult == 0, "helper starts with a minimal environment and one passed socket")
    guard spawnResult == 0 else {
        _ = Darwin.close(e2ePair[0])
        _ = Darwin.close(e2ePair[1])
        preconditionFailure("synthetic helper spawn failed")
    }
    _ = Darwin.close(e2ePair[1])

    let e2eAuthority = CanonicalCommitAuthority()
    let e2eConnection = DarwinTunnelPeerConnection(fileDescriptor: e2ePair[0], context: context)
    let e2eSession = DarwinTunnelPeerAdmissionSession(connection: e2eConnection, authority: e2eAuthority, admissionEnabled: true)
    check(e2eSession.runUntilClosed() == .peerClosed, "app admission loop completes a real helper-client exchange and observes child EOF")
    var childStatus: Int32 = 0
    var waitedPID: pid_t = -1
    repeat {
        waitedPID = waitpid(helperPID, &childStatus, 0)
    } while waitedPID < 0 && errno == EINTR
    check(waitedPID == helperPID && (childStatus & 0x7f) == 0 && ((childStatus >> 8) & 0xff) == 0,
          "helper exits successfully after receiving the app admission response")
    check(e2eAuthority.replayReservationCount == 1 && !e2eConnection.isOpen,
          "end-to-end request is reserved once and the app-owned socket is closed")

    // Exercise the real MCPStdioServer request path. The app's default
    // admission mode is disabled, so tools/call must return an error without
    // consuming replay capacity or claiming execution.
    guard let stdioPair = makePair() else { preconditionFailure("stdio socketpair fixture creation failed") }
    var stdinPipe: [Int32] = [-1, -1]
    var stdoutPipe: [Int32] = [-1, -1]
    let stdinPipeResult = stdinPipe.withUnsafeMutableBufferPointer { pipe($0.baseAddress) }
    let stdoutPipeResult = stdoutPipe.withUnsafeMutableBufferPointer { pipe($0.baseAddress) }
    check(stdinPipeResult == 0 && stdoutPipeResult == 0, "stdio fixture creates isolated child input/output pipes")
    guard stdinPipeResult == 0 && stdoutPipeResult == 0 else {
        _ = Darwin.close(stdioPair[0])
        _ = Darwin.close(stdioPair[1])
        preconditionFailure("stdio fixture pipe creation failed")
    }
    _ = setsockopt(stdioPair[0], SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
    _ = setsockopt(stdioPair[1], SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))

    var stdioActions: posix_spawn_file_actions_t? = nil
    let stdioActionsInitialized = posix_spawn_file_actions_init(&stdioActions) == 0
    check(stdioActionsInitialized, "stdio fixture initializes spawn actions")
    guard stdioActionsInitialized else {
        for fd in stdioPair + stdinPipe + stdoutPipe where fd >= 0 { _ = Darwin.close(fd) }
        preconditionFailure("stdio posix_spawn actions unavailable")
    }
    defer { posix_spawn_file_actions_destroy(&stdioActions) }
    let parentDescriptors = [stdioPair[0], stdinPipe[1], stdoutPipe[0]]
    let childDescriptors = [stdioPair[1], stdinPipe[0], stdoutPipe[1]]
    var actionsOK = true
    for fd in parentDescriptors {
        if posix_spawn_file_actions_addclose(&stdioActions, fd) != 0 { actionsOK = false }
    }
    if posix_spawn_file_actions_adddup2(&stdioActions, stdioPair[1], 3) != 0 { actionsOK = false }
    if posix_spawn_file_actions_adddup2(&stdioActions, stdinPipe[0], STDIN_FILENO) != 0 { actionsOK = false }
    if posix_spawn_file_actions_adddup2(&stdioActions, stdoutPipe[1], STDOUT_FILENO) != 0 { actionsOK = false }
    for fd in childDescriptors where fd != 3 && fd != STDIN_FILENO && fd != STDOUT_FILENO {
        if posix_spawn_file_actions_addclose(&stdioActions, fd) != 0 { actionsOK = false }
    }
    check(actionsOK, "stdio helper receives only the peer socket and standard input/output pipes")
    guard actionsOK else {
        for fd in stdioPair + stdinPipe + stdoutPipe where fd >= 0 { _ = Darwin.close(fd) }
        preconditionFailure("stdio spawn actions could not be configured")
    }

    var stdioArgv: [UnsafeMutablePointer<CChar>?] = [
        strdup(helperPath),
        strdup("--self-test-stdio-forwarding-fd"),
        strdup("3"),
        nil
    ]
    var stdioEnvp: [UnsafeMutablePointer<CChar>?] = [strdup("LANG=C"), nil]
    defer {
        for value in stdioArgv where value != nil { free(value) }
        for value in stdioEnvp where value != nil { free(value) }
    }
    var stdioPID: pid_t = 0
    let stdioSpawnResult = helperPath.withCString { executable in
        stdioArgv.withUnsafeMutableBufferPointer { argvBuffer in
            stdioEnvp.withUnsafeMutableBufferPointer { envBuffer in
                posix_spawn(&stdioPID, executable, &stdioActions, nil, argvBuffer.baseAddress, envBuffer.baseAddress)
            }
        }
    }
    check(stdioSpawnResult == 0, "real MCP stdio helper starts with a sanitized environment")
    guard stdioSpawnResult == 0 else {
        for fd in stdioPair + stdinPipe + stdoutPipe where fd >= 0 { _ = Darwin.close(fd) }
        preconditionFailure("stdio helper spawn failed")
    }
    _ = Darwin.close(stdioPair[1])
    _ = Darwin.close(stdinPipe[0])
    _ = Darwin.close(stdoutPipe[1])

    var stdioRequest = request()
    stdioRequest.append(0x0A)
    var stdioWriteOffset = 0
    let stdioWriteOK = stdioRequest.withUnsafeBytes { raw -> Bool in
        guard let base = raw.baseAddress else { return false }
        while stdioWriteOffset < raw.count {
            let count = Darwin.write(stdinPipe[1], base.advanced(by: stdioWriteOffset), raw.count - stdioWriteOffset)
            if count < 0 {
                if errno == EINTR { continue }
                return false
            }
            guard count > 0 else { return false }
            stdioWriteOffset += count
        }
        return true
    }
    check(stdioWriteOK, "stdio fixture writes one MCP tools/call line")
    _ = Darwin.close(stdinPipe[1])

    let stdioAuthority = CanonicalCommitAuthority()
    let stdioConnection = DarwinTunnelPeerConnection(fileDescriptor: stdioPair[0], context: context)
    let stdioSession = DarwinTunnelPeerAdmissionSession(connection: stdioConnection, authority: stdioAuthority)
    check(stdioSession.runUntilClosed() == .peerClosed, "app session handles the stdio-forwarded call and observes helper EOF")

    var stdioOutput = Data()
    var outputBuffer = [UInt8](repeating: 0, count: 4_096)
    while true {
        let count = Darwin.read(stdoutPipe[0], &outputBuffer, outputBuffer.count)
        if count < 0 {
            if errno == EINTR { continue }
            break
        }
        if count == 0 { break }
        stdioOutput.append(contentsOf: outputBuffer.prefix(count))
    }
    _ = Darwin.close(stdoutPipe[0])
    var stdioChildStatus: Int32 = 0
    var stdioWaitedPID: pid_t = -1
    repeat {
        stdioWaitedPID = waitpid(stdioPID, &stdioChildStatus, 0)
    } while stdioWaitedPID < 0 && errno == EINTR
    check(stdioWaitedPID == stdioPID && (stdioChildStatus & 0x7f) == 0 && ((stdioChildStatus >> 8) & 0xff) == 0,
          "MCP stdio helper exits cleanly after the forwarded request")
    if let responseObject = try? JSONSerialization.jsonObject(with: stdioOutput) as? [String: Any],
       let errorObject = responseObject["error"] as? [String: Any] {
        check(errorObject["code"] as? Int == -32601, "tools/call is reported unavailable while dispatch remains disabled")
    } else {
        check(false, "stdio helper emits one JSON-RPC error response")
    }
    check(stdioAuthority.replayReservationCount == 0, "disabled stdio forwarding does not reserve or execute a tool")

    return "PASS: \(checks) Darwin tunnel-peer admission-session socketpair checks"
}
