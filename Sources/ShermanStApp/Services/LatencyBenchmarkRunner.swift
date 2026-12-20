import Darwin
import Foundation
import ShermanStCore

#if DEBUG
private struct BenchmarkStats {
    let id: String
    let label: String
    let iterations: Int
    let p50Ms: Double
    let p95Ms: Double
    let p99Ms: Double
    let meanMs: Double

    func toDictionary() -> [String: Any] {
        [
            "id": id,
            "label": label,
            "iterations": iterations,
            "p50_ms": p50Ms,
            "p95_ms": p95Ms,
            "p99_ms": p99Ms,
            "mean_ms": meanMs
        ]
    }
}

private final class BenchExecutionHandle: CanonicalEffectExecutionHandle, @unchecked Sendable {
    func requestCancellation() {}
    func result() async -> CanonicalEffectResult {
        CanonicalEffectResult(outcome: .succeeded, sanitizedSummary: "benchmark")
    }
}

private final class BenchCommitStarter: CanonicalEffectStarter, @unchecked Sendable {
    private let handle = BenchExecutionHandle()
    func start(_ effect: CanonicalCommitEffect) -> CanonicalEffectStartResult {
        .started(handle)
    }
}

private final class BenchRootDescriptor: CanonicalRootDescriptor, @unchecked Sendable {
    let identityFingerprint: String
    init(_ identity: String) { self.identityFingerprint = identity }
}

private struct BenchEffectPlan: CanonicalEffectPlan, Sendable {
    let operationID: String
    let intentFingerprint: String
    let root: CommitRootToken
    let kind: CanonicalEffectKind
    let requiredApprovalBinding: ApprovalBinding? = nil
    let requiredApprovalRequirement: ApprovalRequirement? = nil
    let requiredGrant: CanonicalGrantBinding? = nil
    let planFingerprint: String
}

private func summarizeSamples(_ samplesNs: [UInt64], id: String, label: String) -> BenchmarkStats {
    precondition(!samplesNs.isEmpty)
    let sortedMs = samplesNs.map { Double($0) / 1_000_000.0 }.sorted()
    let count = sortedMs.count

    func percentile(_ p: Double) -> Double {
        if count == 1 { return sortedMs[0] }
        let rank = p * Double(count - 1)
        let lo = Int(floor(rank))
        let hi = Int(ceil(rank))
        let frac = rank - Double(lo)
        return sortedMs[lo] * (1.0 - frac) + sortedMs[hi] * frac
    }

    func round4(_ value: Double) -> Double {
        (value * 10_000.0).rounded() / 10_000.0
    }

    let mean = sortedMs.reduce(0.0, +) / Double(count)
    return BenchmarkStats(
        id: id,
        label: label,
        iterations: count,
        p50Ms: round4(percentile(0.50)),
        p95Ms: round4(percentile(0.95)),
        p99Ms: round4(percentile(0.99)),
        meanMs: round4(mean)
    )
}

private func writeAllSocket(_ data: Data, to fd: Int32) -> Bool {
    data.withUnsafeBytes { raw in
        guard let base = raw.baseAddress else { return data.isEmpty }
        var offset = 0
        while offset < raw.count {
            let n = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
            if n < 0 {
                if errno == EINTR { continue }
                return false
            }
            guard n > 0 else { return false }
            offset += n
        }
        return true
    }
}

private func readExactSocket(_ count: Int, from fd: Int32) -> Data? {
    if count == 0 { return Data() }
    var buffer = [UInt8](repeating: 0, count: count)
    var offset = 0
    while offset < count {
        let n = Darwin.read(fd, &buffer[offset], count - offset)
        if n < 0 {
            if errno == EINTR { continue }
            return nil
        }
        guard n > 0 else { return nil }
        offset += n
    }
    return Data(buffer)
}

private func readLineSocket(from fd: Int32, maximumBytes: Int) -> Data? {
    var line = Data()
    var byte: UInt8 = 0
    while line.count <= maximumBytes {
        let n = Darwin.read(fd, &byte, 1)
        if n < 0 {
            if errno == EINTR { continue }
            return nil
        }
        guard n == 1 else { return nil }
        if byte == 0x0A {
            if line.last == 0x0D { line.removeLast() }
            return line
        }
        line.append(byte)
    }
    return nil
}

private func connectLocalPeerSocket(at path: String) -> Int32? {
    let pathBytes = Array(path.utf8CString)
    var address = sockaddr_un()
    let capacity = MemoryLayout.size(ofValue: address.sun_path)
    let length = MemoryLayout<UInt8>.size + MemoryLayout<sa_family_t>.size + pathBytes.count
    guard pathBytes.count <= capacity, length <= Int(UInt8.max) else { return nil }
    address.sun_len = UInt8(length)
    address.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &address.sun_path) { raw in
        for (idx, b) in pathBytes.enumerated() {
            raw[idx] = UInt8(bitPattern: b)
        }
    }

    let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    var noSigPipe: Int32 = 1
    _ = withUnsafePointer(to: &noSigPipe) {
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, $0, socklen_t(MemoryLayout<Int32>.size))
    }
    let connected = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.connect(fd, $0, socklen_t(length))
        }
    }
    guard connected == 0 else {
        _ = Darwin.close(fd)
        return nil
    }
    guard writeAllSocket(TunnelPeerHandshake.helloLine, to: fd),
          let ready = readLineSocket(from: fd, maximumBytes: TunnelPeerHandshake.maximumLineBytes),
          TunnelPeerHandshake.isReady(ready) else {
        _ = Darwin.close(fd)
        return nil
    }
    return fd
}

private func makeBenchPeerContext() -> CanonicalTunnelPeerContext {
    let clientHash = String(repeating: "a", count: 64)
    let childHash = String(repeating: "c", count: 64)
    let profileHash = String(repeating: "b", count: 64)
    let policy = CanonicalTunnelPeerPolicy(
        expectedUID: 501,
        expectedAppPID: 300,
        expectedClientPID: 410,
        expectedClientStartTime: 1_800_000_000,
        expectedClientExecutablePath: "/private/tmp/bench-tunnel-client",
        expectedClientExecutableSHA256: clientHash,
        expectedChildExecutablePath: "/private/tmp/bench-sherman-st-mcp-server",
        expectedChildExecutableSHA256: childHash,
        expectedProfilePath: "/private/tmp/bench-session-profile.yaml",
        expectedProfileSHA256: profileHash,
        expectedTunnelID: "tunnel_0123456789abcdef0123456789abcdef",
        expectedCredentialReferenceID: "bench-cred-ref"
    )
    let evidence = CanonicalTunnelPeerEvidence(
        localPeerPID: 411,
        auditTokenPID: 411,
        auditTokenEUID: 501,
        childPID: 411,
        childUID: 501,
        childParentPID: 410,
        childStartTime: 1_800_000_001,
        childExecutablePath: "/private/tmp/bench-sherman-st-mcp-server",
        childExecutableSHA256: childHash,
        childPIDVersion: 7,
        clientPID: 410,
        clientUID: 501,
        clientParentPID: 300,
        clientStartTime: 1_800_000_000,
        clientExecutablePath: "/private/tmp/bench-tunnel-client",
        clientExecutableSHA256: clientHash,
        clientProfilePath: "/private/tmp/bench-session-profile.yaml",
        clientProfilePathArgument: "/private/tmp/bench-session-profile.yaml",
        clientProfileSHA256: profileHash,
        tunnelID: "tunnel_0123456789abcdef0123456789abcdef",
        credentialReferenceID: "bench-cred-ref",
        credentialSource: .fileReference,
        inheritedCredentialEnvironmentKeys: []
    )
    guard case let .success(context) = CanonicalTunnelPeerAttestor.attest(evidence: evidence, policy: policy) else {
        preconditionFailure("benchmark tunnel peer context must attest")
    }
    return context
}

func runLatencyBenchmarks() async -> (exitCode: Int32, jsonOutput: String) {
    let shortID = String(UUID().uuidString.lowercased().prefix(12))
    let sockTempDir = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
        .appendingPathComponent("shermanst-bench-\(shortID)", isDirectory: true)
    let socketPath = sockTempDir.appendingPathComponent("local-mcp.sock", isDirectory: false).path

    let homeDir = FileManager.default.homeDirectoryForCurrentUser
    let homeBenchRel = ".shermanst-bench-\(shortID)"
    let homeBenchURL = homeDir.appendingPathComponent(homeBenchRel, isDirectory: true)
    let sampleFileName = "sample-0.txt"
    let sampleFileURL = homeBenchURL.appendingPathComponent(sampleFileName, isDirectory: false)

    do {
        try FileManager.default.createDirectory(
            at: sockTempDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try FileManager.default.createDirectory(
            at: homeBenchURL,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        let samplePayload = Data(repeating: 0x41, count: 1024)
        for index in 0..<10 {
            let fileURL = homeBenchURL.appendingPathComponent("sample-\(index).txt", isDirectory: false)
            try samplePayload.write(to: fileURL)
        }
    } catch {
        try? FileManager.default.removeItem(at: sockTempDir)
        try? FileManager.default.removeItem(at: homeBenchURL)
        return (1, "{\"error\":\"Failed to create benchmark fixture directories\"}")
    }

    let authority = CanonicalCommitAuthority()
    guard let mountedVolumeService = MountedVolumeService(authority: authority),
          let homeRoot = try? HomeRootResolver().resolve(),
          await mountedVolumeService.registerHomeRoot(homeRoot) else {
        try? FileManager.default.removeItem(at: sockTempDir)
        try? FileManager.default.removeItem(at: homeBenchURL)
        return (1, "{\"error\":\"Failed to register home root for benchmark\"}")
    }

    let approvalModel = await MainActor.run {
        LocalApprovalCenterModel(
            coordinator: LocalApprovalCoordinator(ledger: OneUseApprovalLedger(authority: authority))
        )
    }
    let activityLog = await MainActor.run { LocalActivityLog() }
    let benchProfilesDir = sockTempDir.appendingPathComponent("profiles", isDirectory: true)
    let scopedStore = await MainActor.run {
        let store = ScopedProfileStore(baseDirectoryURL: benchProfilesDir, migrateLegacyDefaults: false)
        for connID in [ConnectionID.genericDefault, ConnectionID.httpDefault] {
            let scope = ProfileScopeID(connectionID: connID, targetID: .localMac)
            store.applyPreset(.fullSupervisedDesktop, to: scope, defaultProjectSlug: "inbox")
            store.mutateProfile(for: scope) { p in
                p.readWriteFolders = [NSHomeDirectory()]
            }
        }
        return store
    }
    let dispatcher = CanonicalToolDispatcher(
        authority: authority,
        mountedVolumeService: mountedVolumeService,
        approvalCenterModel: approvalModel,
        activityLog: activityLog,
        scopedProfileStore: scopedStore
    )

    let listener = DarwinLocalMCPPeerListener(socketPath: socketPath, dispatcher: dispatcher)
    var listenerStopped = false
    defer {
        if !listenerStopped {
            listener.stop()
            listenerStopped = true
        }
        _ = Darwin.unlink(socketPath)
        try? FileManager.default.removeItem(at: sockTempDir)
        try? FileManager.default.removeItem(at: homeBenchURL)
    }

    guard listener.start(), let clientFD = connectLocalPeerSocket(at: socketPath) else {
        return (1, "{\"error\":\"Failed to start or connect to DarwinLocalMCPPeerListener\"}")
    }
    defer { _ = Darwin.close(clientFD) }

    // Helper for ShermanSt tool RPC over the attested socket.
    var sequence: UInt64 = 1
    func callToolOverListener(name: String, arguments: [String: Any]) -> Bool {
        let reqObj: [String: Any] = [
            "jsonrpc": "2.0",
            "id": "bench-\(sequence)",
            "method": "tools/call",
            "params": [
                "_meta": [
                    "io.modelcontextprotocol/protocolVersion": CanonicalMCPRequestAdmission.protocolVersion,
                    "io.modelcontextprotocol/clientCapabilities": [String: Any]()
                ],
                "name": name,
                "arguments": arguments
            ]
        ]
        guard let reqData = try? JSONSerialization.data(withJSONObject: reqObj, options: [.sortedKeys]),
              case let .success(frameData) = TunnelPeerControlFrameCodec.encode(
                  TunnelPeerControlFrame(kind: .request, sequence: sequence, payload: reqData)
              ),
              writeAllSocket(frameData, to: clientFD),
              let header = readExactSocket(TunnelPeerControlFrame.headerByteCount, from: clientFD),
              case let .success(payloadLength) = TunnelPeerControlFrameCodec.payloadLength(fromHeader: header),
              let payload = readExactSocket(payloadLength, from: clientFD) else {
            return false
        }
        sequence += 1
        var full = Data(capacity: header.count + payload.count)
        full.append(header)
        full.append(payload)
        guard case let .success(responseFrame) = TunnelPeerControlFrameCodec.decode(full),
              responseFrame.kind == .admission,
              let json = try? JSONSerialization.jsonObject(with: responseFrame.payload) as? [String: Any],
              json["status"] as? String == "ok" else {
            return false
        }
        return true
    }

    // 1a. Direct POSIX readdir + fstatat (50 iterations)
    let dirCPath = homeBenchURL.path
    func runPosixReaddirStatOnce() -> Int {
        guard let dir = opendir(dirCPath) else { return -1 }
        defer { closedir(dir) }
        let dfd = dirfd(dir)
        var count = 0
        var st = stat()
        while let entry = readdir(dir) {
            let namePtr = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { $0 }
            }
            if strcmp(namePtr, ".") == 0 || strcmp(namePtr, "..") == 0 { continue }
            if fstatat(dfd, namePtr, &st, AT_SYMLINK_NOFOLLOW) == 0 {
                count += 1
            }
        }
        return count
    }

    for _ in 0..<5 { _ = runPosixReaddirStatOnce() }
    var posixListSamples: [UInt64] = []
    posixListSamples.reserveCapacity(50)
    for _ in 0..<50 {
        let t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        let cnt = runPosixReaddirStatOnce()
        let t1 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        precondition(cnt == 10, "POSIX readdir/fstatat expected 10 entries")
        posixListSamples.append(t1 &- t0)
    }

    // 1b. ShermanSt descriptor-pinned file.list over DarwinLocalMCPPeerListener (50 iterations)
    for _ in 0..<5 {
        _ = callToolOverListener(name: "file.list", arguments: ["root_id": "home", "path": homeBenchRel])
    }
    var shermanListSamples: [UInt64] = []
    shermanListSamples.reserveCapacity(50)
    for _ in 0..<50 {
        let t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        let ok = callToolOverListener(name: "file.list", arguments: ["root_id": "home", "path": homeBenchRel])
        let t1 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        precondition(ok, "ShermanSt file.list benchmark call failed")
        shermanListSamples.append(t1 &- t0)
    }

    // 2a. Direct POSIX open + read (50 iterations)
    let fileCPath = sampleFileURL.path
    var readBuf = [UInt8](repeating: 0, count: 16_384)
    func runPosixOpenReadOnce() -> Int {
        let fd = Darwin.open(fileCPath, O_RDONLY)
        guard fd >= 0 else { return -1 }
        defer { _ = Darwin.close(fd) }
        var total = 0
        while true {
            let n = Darwin.read(fd, &readBuf, readBuf.count)
            if n < 0 {
                if errno == EINTR { continue }
                return -1
            }
            if n == 0 { break }
            total += n
        }
        return total
    }

    for _ in 0..<5 { _ = runPosixOpenReadOnce() }
    var posixReadSamples: [UInt64] = []
    posixReadSamples.reserveCapacity(50)
    for _ in 0..<50 {
        let t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        let bytesRead = runPosixOpenReadOnce()
        let t1 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        precondition(bytesRead == 1024, "POSIX open/read expected 1024 bytes")
        posixReadSamples.append(t1 &- t0)
    }

    // 2b. ShermanSt file.read (routine) over DarwinLocalMCPPeerListener (50 iterations)
    let relSamplePath = "\(homeBenchRel)/\(sampleFileName)"
    for _ in 0..<5 {
        _ = callToolOverListener(name: "file.read", arguments: ["root_id": "home", "path": relSamplePath])
    }
    var shermanReadSamples: [UInt64] = []
    shermanReadSamples.reserveCapacity(50)
    for _ in 0..<50 {
        let t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        let ok = callToolOverListener(name: "file.read", arguments: ["root_id": "home", "path": relSamplePath])
        let t1 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        precondition(ok, "ShermanSt file.read benchmark call failed")
        shermanReadSamples.append(t1 &- t0)
    }

    listener.stop()
    listenerStopped = true

    // 3. CanonicalCommitAuthority reserve + commit + complete cycle (1,000 iterations)
    let benchAuthority = CanonicalCommitAuthority(
        effectStarter: BenchCommitStarter(),
        protectedReadAdapter: DarwinProtectedReadSyscallAdapter()
    )
    let benchRoot = CommitRootToken(id: "bench-root-1", descriptor: BenchRootDescriptor("bench-desc-1"))
    precondition(benchAuthority.applyRootTransition(retiring: [], admitting: [benchRoot]), "bench root admission")
    let peerContext = makeBenchPeerContext()
    let benchDigest = String(repeating: "d", count: 64)
    let fixedDate = Date()

    func runAuthorityCycle(index: Int) {
        let reqID = "bench-req-\(index)"
        let opID = "bench-op-\(index)"
        let nowNs = UInt64(index + 1) * 1_000_000
        let res = benchAuthority.reserveRemoteRequest(
            peer: peerContext,
            requestID: reqID,
            requestDigest: benchDigest,
            operationID: opID,
            now: nowNs
        )
        guard case .reserved = res else { preconditionFailure("reserveRemoteRequest failed") }
        let plan = BenchEffectPlan(
            operationID: opID,
            intentFingerprint: benchDigest,
            root: benchRoot,
            kind: .metadataOperation,
            planFingerprint: "bench-plan-\(index)"
        )
        let effect = CanonicalCommitEffect(plan: plan)
        precondition(benchAuthority.prepare(effect, authorization: CanonicalOperationAuthorization()), "prepare failed")
        precondition(benchAuthority.commit(operationID: opID, now: fixedDate) == .started, "commit failed")
        precondition(benchAuthority.completeOperation(operationID: opID), "completeOperation failed")
        precondition(benchAuthority.completeRemoteRequest(
            peerID: peerContext.peerID,
            requestID: reqID,
            requestDigest: benchDigest,
            operationID: opID,
            now: nowNs
        ), "completeRemoteRequest failed")
    }

    for i in 0..<20 { runAuthorityCycle(index: i) }
    var authoritySamples: [UInt64] = []
    authoritySamples.reserveCapacity(1_000)
    for i in 20..<1_020 {
        let t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        runAuthorityCycle(index: i)
        let t1 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        authoritySamples.append(t1 &- t0)
    }

    // 4. PrivateKeyFormatProbe.inspect on a synthetic PEM key (500 iterations)
    let pkcs8DER = Data([0x30, 0x0B, 0x02, 0x01, 0x00, 0x30, 0x03, 0x06, 0x01, 0x2A, 0x04, 0x01, 0xFF])
    let syntheticPEM = Data("-----BEGIN PRIVATE KEY-----\n\(pkcs8DER.base64EncodedString())\n-----END PRIVATE KEY-----".utf8)
    for _ in 0..<20 {
        _ = PrivateKeyFormatProbe.inspect(syntheticPEM, inspectionAuthorized: true)
    }
    var probeSamples: [UInt64] = []
    probeSamples.reserveCapacity(500)
    for _ in 0..<500 {
        let t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        let result = PrivateKeyFormatProbe.inspect(syntheticPEM, inspectionAuthorized: true)
        let t1 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        precondition(result == .privateKey(reason: .validatedPrivateKeyFormat), "synthetic PEM probe failed")
        probeSamples.append(t1 &- t0)
    }

    // 5. screen.capture authorization overhead inside CanonicalCommitAuthority (1,000 iterations)
    _ = benchAuthority.startLocalGUISession(duration: .tenMinutes, now: fixedDate)
    for _ in 0..<20 {
        _ = benchAuthority.evaluateGUIOperation(
            antiSelfApprovalHit: nil,
            destructiveReason: nil,
            sensitiveAppReason: nil,
            now: fixedDate
        )
    }
    var screenCaptureAuthSamples: [UInt64] = []
    screenCaptureAuthSamples.reserveCapacity(1_000)
    for _ in 0..<1_000 {
        let t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        let dec = benchAuthority.evaluateGUIOperation(
            antiSelfApprovalHit: nil,
            destructiveReason: nil,
            sensitiveAppReason: nil,
            now: fixedDate
        )
        let t1 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        guard case .allow = dec else { preconditionFailure("screen.capture session auth failed") }
        screenCaptureAuthSamples.append(t1 &- t0)
    }

    // 6. gui.* Anti-Self-Approval hit-test + CanonicalCommitAuthority check (50 iterations)
    let sensitivePolicy = SupervisedGUISensitiveAppPolicy()
    let primaryCenter: CGPoint = {
        if let first = DarwinScreenAndGUIDriver.activeDisplayBounds().first {
            return CGPoint(x: first.bounds.midX, y: first.bounds.midY)
        }
        return CGPoint(x: 400, y: 300)
    }()
    for _ in 0..<5 {
        _ = await MainActor.run {
            DarwinScreenAndGUIDriver.inspectTarget(at: primaryCenter, sensitivePolicy: sensitivePolicy)
        }
    }
    var guiAuthHitTestSamples: [UInt64] = []
    guiAuthHitTestSamples.reserveCapacity(50)
    for _ in 0..<50 {
        let t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        let inspection = await MainActor.run {
            DarwinScreenAndGUIDriver.inspectTarget(at: primaryCenter, sensitivePolicy: sensitivePolicy)
        }
        _ = benchAuthority.evaluateGUIOperation(
            antiSelfApprovalHit: inspection.antiSelfApprovalBlockReason,
            destructiveReason: nil,
            sensitiveAppReason: inspection.sensitiveAppReason,
            now: fixedDate
        )
        let t1 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        guiAuthHitTestSamples.append(t1 &- t0)
    }

    let benchmarks: [BenchmarkStats] = [
        summarizeSamples(posixListSamples, id: "posix_readdir_stat", label: "Direct POSIX readdir + fstatat (10 entries)"),
        summarizeSamples(shermanListSamples, id: "shermanst_file_list", label: "Sherman St file.list (Unix socket + O_NOFOLLOW + getattrlistbulk)"),
        summarizeSamples(posixReadSamples, id: "posix_open_read", label: "Direct POSIX open + read (1 KiB)"),
        summarizeSamples(shermanReadSamples, id: "shermanst_file_read", label: "Sherman St file.read (Unix socket + O_NOFOLLOW + PEM probe)"),
        summarizeSamples(authoritySamples, id: "canonical_commit_authority_cycle", label: "CanonicalCommitAuthority reserve + prepare + commit + complete"),
        summarizeSamples(probeSamples, id: "private_key_format_probe", label: "PrivateKeyFormatProbe.inspect (synthetic PKCS8 PEM)"),
        summarizeSamples(screenCaptureAuthSamples, id: "screen_capture_session_auth", label: "screen.capture session authorization gate"),
        summarizeSamples(guiAuthHitTestSamples, id: "gui_actuation_hittest_auth", label: "gui.* CGWindowList Anti-Self-Approval hit-test + authority gate")
    ]

    let payload: [String: Any] = [
        "benchmarks": benchmarks.map { $0.toDictionary() }
    ]
    guard let jsonData = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]),
          let jsonText = String(data: jsonData, encoding: .utf8) else {
        return (1, "{\"error\":\"Failed to serialize benchmark JSON\"}")
    }
    return (0, jsonText)
}
#endif
