import Darwin
import Foundation
import ShermanStCore

#if DEBUG
private final class PipeLineReader {
    private let fd: Int32
    private var buffer = Data()

    init(fileDescriptor: Int32) {
        self.fd = fileDescriptor
    }

    func readJSONLine(timeoutSeconds: Int32 = 10) -> [String: Any]? {
        let deadline = Date().addingTimeInterval(TimeInterval(timeoutSeconds))
        while true {
            if let newlineIndex = buffer.firstIndex(of: 0x0A) {
                var line = Data(buffer[..<newlineIndex])
                buffer.removeSubrange(...newlineIndex)
                if line.last == 0x0D { line.removeLast() }
                return try? JSONSerialization.jsonObject(with: line) as? [String: Any]
            }

            let remainingMs = Int32(max(1, Int(deadline.timeIntervalSinceNow * 1000)))
            if deadline.timeIntervalSinceNow <= 0 {
                return nil
            }
            var pfd = pollfd(fd: fd, events: Int16(POLLIN | POLLHUP | POLLERR), revents: 0)
            let pollStatus = Darwin.poll(&pfd, 1, remainingMs)
            if pollStatus < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if pollStatus == 0 {
                return nil
            }
            if pfd.revents & Int16(POLLERR | POLLNVAL) != 0 {
                return nil
            }

            var chunk = [UInt8](repeating: 0, count: 8_192)
            let count = Darwin.read(fd, &chunk, chunk.count)
            if count < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if count == 0 {
                return nil
            }
            buffer.append(contentsOf: chunk.prefix(count))
            if buffer.count > 2_097_152 {
                return nil
            }
        }
    }
}

private func resolveMCPServerBinaryURL() -> URL? {
    let candidates: [URL?] = [
        Bundle.main.executableURL?
            .deletingLastPathComponent()
            .appendingPathComponent("ShermanStMCPServer", isDirectory: false),
        URL(fileURLWithPath: CommandLine.arguments[0])
            .deletingLastPathComponent()
            .appendingPathComponent("ShermanStMCPServer", isDirectory: false),
        Bundle.main.bundleURL
            .appendingPathComponent("Contents/Helpers/ShermanStMCPServer", isDirectory: false)
    ]
    for candidate in candidates.compactMap({ $0 }) {
        if FileManager.default.isExecutableFile(atPath: candidate.path) {
            return candidate
        }
    }
    return nil
}

/// End-to-end local MCP stdio integration suite:
/// Starts a real `DarwinLocalMCPPeerListener` on a private 0700 socket,
/// spawns the built `ShermanStMCPServer --local-mode --socket <path>` binary
/// over stdin/stdout pipes, and exercises full JSON-RPC round trips through
/// `CanonicalToolDispatcher`, `CanonicalCommitAuthority`, and `LocalActivityLog`.
func runLocalMCPEndToEndChecks() async -> String {
    var passed = 0
    var failures: [String] = []

    func check(_ condition: Bool, _ name: String) {
        if condition {
            passed += 1
        } else {
            failures.append(name)
        }
    }

    let shortID = String(UUID().uuidString.lowercased().prefix(12))
    let tempDir = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
        .appendingPathComponent("shermanst-e2e-\(shortID)", isDirectory: true)
    let socketPath = tempDir.appendingPathComponent("local-mcp.sock", isDirectory: false).path

    do {
        try FileManager.default.createDirectory(
            at: tempDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
    } catch {
        return "FAIL: unable to create E2E socket directory at \(tempDir.path)"
    }

    let authority = CanonicalCommitAuthority()
    let mountedVolumeService = MountedVolumeService(authority: authority)
    var homeRootRegistered = false
    if let mountedVolumeService, let homeRoot = try? HomeRootResolver().resolve() {
        homeRootRegistered = await mountedVolumeService.registerHomeRoot(homeRoot)
    }

    let approvalCenterModel = await MainActor.run {
        LocalApprovalCenterModel(
            coordinator: LocalApprovalCoordinator(ledger: OneUseApprovalLedger(authority: authority))
        )
    }
    let activityLog = await MainActor.run { LocalActivityLog() }
    let e2eDefaultsSuite = "shermanst.e2e.workspace.\(shortID)"
    let e2eWorkspaceRoot = tempDir.appendingPathComponent("ManagedWorkspace", isDirectory: true)
    let projectWorkspaceManager = await MainActor.run {
        let defaults = UserDefaults(suiteName: e2eDefaultsSuite) ?? .standard
        return ProjectWorkspaceManager(rootURL: e2eWorkspaceRoot, defaults: defaults, activityLog: activityLog)
    }
    let e2eProfilesDir = tempDir.appendingPathComponent("profiles", isDirectory: true)
    let scopedProfileStore = await MainActor.run {
        let store = ScopedProfileStore(baseDirectoryURL: e2eProfilesDir, migrateLegacyDefaults: false)
        for connID in [ConnectionID.genericDefault, ConnectionID.httpDefault] {
            let scope = ProfileScopeID(connectionID: connID, targetID: .localMac)
            store.applyPreset(.fullSupervisedDesktop, to: scope, defaultProjectSlug: "inbox")
            store.mutateProfile(for: scope) { profile in
                profile.readWriteFolders = [NSHomeDirectory()]
            }
        }
        return store
    }
    let dispatcher = CanonicalToolDispatcher(
        authority: authority,
        mountedVolumeService: mountedVolumeService,
        approvalCenterModel: approvalCenterModel,
        activityLog: activityLog,
        projectWorkspaceManager: projectWorkspaceManager,
        scopedProfileStore: scopedProfileStore
    )

    let listener = DarwinLocalMCPPeerListener(socketPath: socketPath, dispatcher: dispatcher)
    var listenerStopped = false
    func cleanupSocketAndDir() {
        if !listenerStopped {
            listener.stop()
            listenerStopped = true
        }
        _ = Darwin.unlink(socketPath)
        try? FileManager.default.removeItem(at: tempDir)
    }

    let homeDir = FileManager.default.homeDirectoryForCurrentUser
    let homeTempName = ".shermanst-e2e-\(shortID)"
    let homeTempURL = homeDir.appendingPathComponent(homeTempName, isDirectory: true)
    var createdHomeTempDir = false
    let trashedProbeName = "probe-\(shortID).txt"
    defer {
        cleanupSocketAndDir()
        UserDefaults.standard.removePersistentDomain(forName: e2eDefaultsSuite)
        if createdHomeTempDir {
            try? FileManager.default.removeItem(at: homeTempURL)
        }
        let trashCandidate = homeDir.appendingPathComponent(".Trash/\(trashedProbeName)", isDirectory: false)
        if FileManager.default.fileExists(atPath: trashCandidate.path) {
            try? FileManager.default.removeItem(at: trashCandidate)
        }
        let wsTrashCandidate = homeDir.appendingPathComponent(".Trash/e2e-project-\(shortID).txt", isDirectory: false)
        if FileManager.default.fileExists(atPath: wsTrashCandidate.path) {
            try? FileManager.default.removeItem(at: wsTrashCandidate)
        }
    }

    let started = listener.start()
    check(started, "DarwinLocalMCPPeerListener starts on private socket")
    guard started else {
        return "FAIL: DarwinLocalMCPPeerListener failed to start at \(socketPath)"
    }

    var dirStat = stat()
    let dirStatOK = tempDir.path.withCString { stat($0, &dirStat) == 0 }
    check(dirStatOK && (dirStat.st_mode & 0o777) == 0o700, "socket parent directory has 0700 permissions")

    var sockStat = stat()
    let sockStatOK = socketPath.withCString { stat($0, &sockStat) == 0 }
    check(sockStatOK && (sockStat.st_mode & 0o777) == 0o600, "local-mcp.sock has 0600 permissions")

    guard let mcpBinaryURL = resolveMCPServerBinaryURL() else {
        return "FAIL: could not locate built ShermanStMCPServer binary"
    }
    check(true, "located built ShermanStMCPServer binary")

    let stdinPipe = Pipe()
    let stdoutPipe = Pipe()
    let stderrPipe = Pipe()
    let process = Process()
    process.executableURL = mcpBinaryURL
    process.arguments = ["--local-mode", "--socket", socketPath]
    process.environment = [
        "HOME": NSHomeDirectory(),
        "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
        "LANG": "en_US.UTF-8",
        "TMPDIR": tempDir.path
    ]
    process.standardInput = stdinPipe
    process.standardOutput = stdoutPipe
    process.standardError = stderrPipe

    do {
        try process.run()
    } catch {
        return "FAIL: failed to spawn ShermanStMCPServer: \(error.localizedDescription)"
    }

    let reader = PipeLineReader(fileDescriptor: stdoutPipe.fileHandleForReading.fileDescriptor)
    let writer = stdinPipe.fileHandleForWriting

    func sendJSON(_ object: [String: Any]) -> Bool {
        guard var data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
            return false
        }
        data.append(0x0A)
        do {
            try writer.write(contentsOf: data)
            return true
        } catch {
            return false
        }
    }

    func rpc(_ object: [String: Any]) -> [String: Any]? {
        guard sendJSON(object) else { return nil }
        return reader.readJSONLine()
    }

    // 1. initialize
    let initResp = rpc([
        "jsonrpc": "2.0",
        "id": 1,
        "method": "initialize",
        "params": [
            "protocolVersion": "2025-03-26",
            "capabilities": [String: Any](),
            "clientInfo": ["name": "ShermanStE2E", "version": "1.0"]
        ]
    ])
    let initResult = initResp?["result"] as? [String: Any]
    let negotiatedVersion = initResult?["protocolVersion"] as? String
    let initCapabilities = initResult?["capabilities"] as? [String: Any]
    let serverInfo = initResult?["serverInfo"] as? [String: Any]
    check((initResp?["id"] as? Int) == 1, "initialize response matches request id")
    check(negotiatedVersion == "2025-03-26", "initialize negotiates protocolVersion")
    check(initCapabilities?["tools"] != nil, "initialize returns capabilities.tools")
    check((serverInfo?["name"] as? String) == "Sherman St", "initialize identifies Sherman St serverInfo")

    // Send notifications/initialized (must produce no response)
    check(sendJSON(["jsonrpc": "2.0", "method": "notifications/initialized"]), "notifications/initialized sent")

    // 2. tools/list
    let listResp = rpc([
        "jsonrpc": "2.0",
        "id": 2,
        "method": "tools/list",
        "params": [String: Any]()
    ])
    let listResult = listResp?["result"] as? [String: Any]
    let tools = (listResult?["tools"] as? [[String: Any]]) ?? []
    let toolNames = tools.compactMap { $0["name"] as? String }
    let expectedTools: Set<String> = [
        "file.list", "file.read", "file.write", "file.move_to_trash", "app.open", "terminal.run", "terminal.cancel",
        "screen.capture", "gui.click", "gui.drag", "gui.type", "gui.hotkey", "gui.scroll",
        "run.start", "run.complete",
        "bridge.push_to_target", "bridge.pull_from_target", "session.wait",
        "target.list", "target.select"
    ]
    check(tools.count == 20, "tools/list exposes exactly 20 governed tools")
    check(Set(toolNames) == expectedTools, "tools/list matches exact governed tool vocabulary")
    check(!toolNames.contains("file.permanent_delete"), "file.permanent_delete is not listed in tools/list")

    // 3. tools/call file.permanent_delete -> -32601 citing APFS unlink limitation
    let deleteResp = rpc([
        "jsonrpc": "2.0",
        "id": 3,
        "method": "tools/call",
        "params": [
            "name": "file.permanent_delete",
            "arguments": ["root_id": "home", "path": "nonexistent.txt"]
        ]
    ])
    let deleteError = deleteResp?["error"] as? [String: Any]
    check((deleteError?["code"] as? Int) == -32601, "file.permanent_delete returns JSON-RPC -32601")
    check((deleteError?["message"] as? String)?.contains("APFS") == true, "file.permanent_delete error cites APFS atomic-unlink limitation")

    // 4. tools/call terminal.run with routine command (pwd)
    let pwdResp = rpc([
        "jsonrpc": "2.0",
        "id": 4,
        "method": "tools/call",
        "params": [
            "name": "terminal.run",
            "arguments": ["command": "pwd"]
        ]
    ])
    let pwdResult = pwdResp?["result"] as? [String: Any]
    check((pwdResult?["isError"] as? Bool) == false, "routine terminal.run pwd succeeds with isError == false")
    let pwdContent = (pwdResult?["content"] as? [[String: Any]])?.first
    let pwdText = pwdContent?["text"] as? String ?? ""
    let pwdJSON = (try? JSONSerialization.jsonObject(with: Data(pwdText.utf8)) as? [String: Any])
    let pwdExitCode = pwdJSON?["exit_code"] as? Int
    let pwdStdout = (pwdJSON?["stdout"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    let pwdReportedCwd = (pwdJSON?["working_directory"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    check(pwdExitCode == 0, "routine terminal.run pwd exits with code 0")
    check(!pwdStdout.isEmpty, "routine terminal.run pwd produces non-empty stdout")
    check(!pwdReportedCwd.isEmpty, "terminal.run returns effective working_directory metadata")
    check((pwdJSON?["request_id"] as? String)?.isEmpty == false &&
          (pwdJSON?["accepted_at_ms"] as? NSNumber) != nil &&
          (pwdJSON?["dispatched_at_ms"] as? NSNumber) != nil &&
          (pwdJSON?["completed_at_ms"] as? NSNumber) != nil &&
          (pwdJSON?["capture_limit_bytes"] as? Int) == CanonicalToolDispatcher.maximumTerminalOutputBytes &&
          (pwdJSON?["total_stdout_bytes"] as? Int) ?? 0 > 0 &&
          (pwdJSON?["output_truncated"] as? Bool) == false,
          "terminal.run includes request_id, stage timestamps, capture_limit_bytes, and byte counts (A2/A9)")

    // 5. tools/call terminal.run with blocked deletion command (rm -rf /tmp/nonexistent)
    let blockedCmd = "rm -rf /tmp/nonexistent"
    let blockedResp = rpc([
        "jsonrpc": "2.0",
        "id": 5,
        "method": "tools/call",
        "params": [
            "name": "terminal.run",
            "arguments": ["command": blockedCmd]
        ]
    ])
    let blockedResult = blockedResp?["result"] as? [String: Any]
    check((blockedResult?["isError"] as? Bool) == true, "blocked deletion terminal.run returns isError == true")
    let entriesAfterBlocked = await MainActor.run { activityLog.entries }
    let hasBlockedAuditEntry = entriesAfterBlocked.contains { entry in
        entry.operation == "terminal.run" &&
            entry.outcome == .blocked &&
            entry.transport == .localStdio &&
            entry.targetSummary.contains(blockedCmd)
    }
    check(hasBlockedAuditEntry, "LocalActivityLog records blocked status for rm -rf terminal command")

    // 6a. Path traversal rejection on file.read and file.list
    let traversalReadResp = rpc([
        "jsonrpc": "2.0",
        "id": 6,
        "method": "tools/call",
        "params": [
            "name": "file.read",
            "arguments": ["root_id": "home", "path": "../etc/passwd"]
        ]
    ])
    let traversalReadResult = traversalReadResp?["result"] as? [String: Any]
    check((traversalReadResult?["isError"] as? Bool) == true, "file.read rejects ../etc/passwd traversal with isError == true")

    let traversalListResp = rpc([
        "jsonrpc": "2.0",
        "id": 7,
        "method": "tools/call",
        "params": [
            "name": "file.list",
            "arguments": ["root_id": "home", "path": "../etc"]
        ]
    ])
    let traversalListResult = traversalListResp?["result"] as? [String: Any]
    check((traversalListResult?["isError"] as? Bool) == true, "file.list rejects ../etc traversal with isError == true")

    // 6a-bis. Out-of-bounds gui.click rejected cleanly over stdio
    let oobClickResp = rpc([
        "jsonrpc": "2.0",
        "id": 70,
        "method": "tools/call",
        "params": [
            "name": "gui.click",
            "arguments": ["x": -99_999, "y": -99_999]
        ]
    ])
    let oobClickResult = oobClickResp?["result"] as? [String: Any]
    check((oobClickResult?["isError"] as? Bool) == true, "gui.click rejects out-of-bounds coordinates with isError == true")

    // 6a-ter. session.wait (1s approval-free + 99s out-of-range rejected) & bridge.push_to_target fail-closed on Host Mac
    let waitOKResp = rpc([
        "jsonrpc": "2.0",
        "id": 71,
        "method": "tools/call",
        "params": [
            "name": "session.wait",
            "arguments": ["seconds": 1]
        ]
    ])
    let waitOKResult = waitOKResp?["result"] as? [String: Any]
    let waitOKText = ((waitOKResult?["content"] as? [[String: Any]])?.first)?["text"] as? String ?? ""
    let waitOKJSON = try? JSONSerialization.jsonObject(with: Data(waitOKText.utf8)) as? [String: Any]
    check(
        (waitOKResult?["isError"] as? Bool) == false &&
        (waitOKJSON?["waited_seconds"] as? Int) == 1 &&
        (waitOKJSON?["execution_context"] as? [String: Any])?["target_mode"] as? String == "host_mac",
        "session.wait executes cleanly over stdio and includes execution_context metadata"
    )

    let waitBadResp = rpc([
        "jsonrpc": "2.0",
        "id": 72,
        "method": "tools/call",
        "params": [
            "name": "session.wait",
            "arguments": ["seconds": 99]
        ]
    ])
    let waitBadResult = waitBadResp?["result"] as? [String: Any]
    check((waitBadResult?["isError"] as? Bool) == true, "session.wait rejects seconds > 30 with isError == true")

    // 6b. Full file.write -> file.list -> file.read -> file.move_to_trash if $HOME is accessible
    let syntheticPayload = "sherman-st-e2e-payload-\(shortID)"
    if homeRootRegistered {
        do {
            try FileManager.default.createDirectory(
                at: homeTempURL,
                withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700]
            )
            createdHomeTempDir = true
        } catch {
            createdHomeTempDir = false
        }
    }

    if createdHomeTempDir {
        let relFilePath = "\(homeTempName)/\(trashedProbeName)"

        let writeResp = rpc([
            "jsonrpc": "2.0",
            "id": 8,
            "method": "tools/call",
            "params": [
                "name": "file.write",
                "arguments": [
                    "root_id": "home",
                    "path": relFilePath,
                    "content": syntheticPayload
                ]
            ]
        ])
        let writeResult = writeResp?["result"] as? [String: Any]
        check((writeResult?["isError"] as? Bool) == false, "file.write succeeds inside pinned $HOME temp directory")

        let listTempResp = rpc([
            "jsonrpc": "2.0",
            "id": 9,
            "method": "tools/call",
            "params": [
                "name": "file.list",
                "arguments": [
                    "root_id": "home",
                    "path": homeTempName
                ]
            ]
        ])
        let listTempResult = listTempResp?["result"] as? [String: Any]
        check((listTempResult?["isError"] as? Bool) == false, "file.list succeeds on pinned $HOME temp directory")
        let listTempText = ((listTempResult?["content"] as? [[String: Any]])?.first)?["text"] as? String ?? ""
        let listTempJSON = try? JSONSerialization.jsonObject(with: Data(listTempText.utf8)) as? [String: Any]
        let listedNames = ((listTempJSON?["entries"] as? [[String: Any]]) ?? []).compactMap { $0["name"] as? String }
        check(listedNames.contains(trashedProbeName), "file.list output includes newly written probe file")

        let readResp = rpc([
            "jsonrpc": "2.0",
            "id": 10,
            "method": "tools/call",
            "params": [
                "name": "file.read",
                "arguments": [
                    "root_id": "home",
                    "path": relFilePath
                ]
            ]
        ])
        let readResult = readResp?["result"] as? [String: Any]
        check((readResult?["isError"] as? Bool) == false, "file.read succeeds on routine probe file")
        let readText = ((readResult?["content"] as? [[String: Any]])?.first)?["text"] as? String
        check(readText == syntheticPayload, "file.read returns exact written payload")

        let trashResp = rpc([
            "jsonrpc": "2.0",
            "id": 11,
            "method": "tools/call",
            "params": [
                "name": "file.move_to_trash",
                "arguments": [
                    "root_id": "home",
                    "path": relFilePath
                ]
            ]
        ])
        let trashResult = trashResp?["result"] as? [String: Any]
        check((trashResult?["isError"] as? Bool) == false, "file.move_to_trash moves probe file to Trash")
        let originalFileURL = homeTempURL.appendingPathComponent(trashedProbeName, isDirectory: false)
        check(!FileManager.default.fileExists(atPath: originalFileURL.path), "trashed probe file no longer exists at original path")
    }

    // Verify non-secret audit invariant: LocalActivityLog never stores file contents or command stdout.
    let projectArtifactName = "e2e-project-\(shortID).txt"
    let projectSharedRel = "shared/\(projectArtifactName)"
    let projectPayload = "sherman-st-project-e2e-\(shortID)"

    let projWriteResp = rpc([
        "jsonrpc": "2.0",
        "id": 12,
        "method": "tools/call",
        "params": [
            "name": "file.write",
            "arguments": [
                "root_id": "project",
                "path": projectSharedRel,
                "content": projectPayload
            ]
        ]
    ])
    let projWriteResult = projWriteResp?["result"] as? [String: Any]
    check((projWriteResult?["isError"] as? Bool) == false, "file.write succeeds inside root_id 'project' shared/ folder")

    let projListResp = rpc([
        "jsonrpc": "2.0",
        "id": 13,
        "method": "tools/call",
        "params": [
            "name": "file.list",
            "arguments": [
                "root_id": "project",
                "path": "shared"
            ]
        ]
    ])
    let projListResult = projListResp?["result"] as? [String: Any]
    check((projListResult?["isError"] as? Bool) == false, "file.list succeeds on root_id 'project' shared/ folder")
    let projListText = ((projListResult?["content"] as? [[String: Any]])?.first)?["text"] as? String ?? ""
    let projListJSON = try? JSONSerialization.jsonObject(with: Data(projListText.utf8)) as? [String: Any]
    let projListedNames = ((projListJSON?["entries"] as? [[String: Any]]) ?? []).compactMap { $0["name"] as? String }
    check(projListedNames.contains(projectArtifactName), "root_id 'project' file.list includes newly written shared file")

    let projReadResp = rpc([
        "jsonrpc": "2.0",
        "id": 14,
        "method": "tools/call",
        "params": [
            "name": "file.read",
            "arguments": [
                "root_id": "project",
                "path": projectSharedRel
            ]
        ]
    ])
    let projReadResult = projReadResp?["result"] as? [String: Any]
    let projReadText = ((projReadResult?["content"] as? [[String: Any]])?.first)?["text"] as? String
    check((projReadResult?["isError"] as? Bool) == false && projReadText == projectPayload, "root_id 'project' file.read returns exact payload")

    let wsEscapeResp = rpc([
        "jsonrpc": "2.0",
        "id": 15,
        "method": "tools/call",
        "params": [
            "name": "file.read",
            "arguments": [
                "root_id": "workspace",
                "path": "../local-mcp.sock"
            ]
        ]
    ])
    let wsEscapeResult = wsEscapeResp?["result"] as? [String: Any]
    check((wsEscapeResult?["isError"] as? Bool) == true, "root_id 'workspace' rejects '..' escape with isError == true")

    let outsideSecretURL = tempDir.appendingPathComponent("outside-e2e-secret.txt")
    try? Data("OUTSIDE-E2E-SECRET".utf8).write(to: outsideSecretURL)
    let projSymlinkURL = e2eWorkspaceRoot.appendingPathComponent("projects/inbox/shared/escape-e2e-link.txt")
    try? FileManager.default.createSymbolicLink(atPath: projSymlinkURL.path, withDestinationPath: outsideSecretURL.path)
    let wsSymlinkResp = rpc([
        "jsonrpc": "2.0",
        "id": 16,
        "method": "tools/call",
        "params": [
            "name": "file.read",
            "arguments": [
                "root_id": "project",
                "path": "shared/escape-e2e-link.txt"
            ]
        ]
    ])
    let wsSymlinkResult = wsSymlinkResp?["result"] as? [String: Any]
    check((wsSymlinkResult?["isError"] as? Bool) == true, "root_id 'project' rejects symlink escape via O_NOFOLLOW")

    let projTrashResp = rpc([
        "jsonrpc": "2.0",
        "id": 17,
        "method": "tools/call",
        "params": [
            "name": "file.move_to_trash",
            "arguments": [
                "root_id": "project",
                "path": projectSharedRel
            ]
        ]
    ])
    let projTrashResult = projTrashResp?["result"] as? [String: Any]
    check((projTrashResult?["isError"] as? Bool) == false, "root_id 'project' file.move_to_trash succeeds cleanly")

    let savedTerminalLogsCount = await MainActor.run { projectWorkspaceManager.terminalEntries.count }
    check(savedTerminalLogsCount >= 1, "routine terminal.run automatically archived log under active run terminal/")

    // 7. E2E checks: screen.capture invalid save_path rejection + approval-free run.start / run.complete
    let badCapTraversal = rpc([
        "jsonrpc": "2.0",
        "id": 18,
        "method": "tools/call",
        "params": [
            "name": "screen.capture",
            "arguments": ["save_path": "../escape.png"]
        ]
    ])
    check(((badCapTraversal?["result"] as? [String: Any])?["isError"] as? Bool) == true, "screen.capture rejects '..' save_path cleanly")

    let badCapAbs = rpc([
        "jsonrpc": "2.0",
        "id": 19,
        "method": "tools/call",
        "params": [
            "name": "screen.capture",
            "arguments": ["save_path": "/tmp/escape.png"]
        ]
    ])
    check(((badCapAbs?["result"] as? [String: Any])?["isError"] as? Bool) == true, "screen.capture rejects leading '/' save_path cleanly")

    let runStartResp = rpc([
        "jsonrpc": "2.0",
        "id": 20,
        "method": "tools/call",
        "params": [
            "name": "run.start",
            "arguments": [
                "title": "E2E Verification Run",
                "prompt": "Verify Sherman St run lifecycle over MCP stdio",
                "goal": "Confirm prompt and result persistence"
            ]
        ]
    ])
    let runStartRes = runStartResp?["result"] as? [String: Any]
    let runStartText = ((runStartRes?["content"] as? [[String: Any]])?.first)?["text"] as? String ?? ""
    let runStartJSON = try? JSONSerialization.jsonObject(with: Data(runStartText.utf8)) as? [String: Any]
    check((runStartRes?["isError"] as? Bool) == false && runStartJSON?["project_slug"] as? String == "inbox", "run.start succeeds approval-free in active project")

    let runCompleteResp = rpc([
        "jsonrpc": "2.0",
        "id": 21,
        "method": "tools/call",
        "params": [
            "name": "run.complete",
            "arguments": [
                "summary": "Verified E2E tools and artifacts cleanly.",
                "outcome": "succeeded",
                "highlights": ["13 tools verified", "trace & artifacts saved"],
                "mark_completed": true
            ]
        ]
    ])
    let runCompleteRes = runCompleteResp?["result"] as? [String: Any]
    let runCompleteText = ((runCompleteRes?["content"] as? [[String: Any]])?.first)?["text"] as? String ?? ""
    let runCompleteJSON = try? JSONSerialization.jsonObject(with: Data(runCompleteText.utf8)) as? [String: Any]
    check(
        (runCompleteRes?["isError"] as? Bool) == false &&
        runCompleteJSON?["outcome"] as? String == "succeeded" &&
        runCompleteJSON?["run_status"] as? String == "completed",
        "run.complete records outcome, summary, highlights, and marks run completed"
    )
    let savedPromptMatches = await MainActor.run {
        let runID = runCompleteJSON?["run_id"] as? String ?? ""
        let saved = projectWorkspaceManager.run(withID: runID, projectSlug: "inbox")
        return saved?.prompt == "Verify Sherman St run lifecycle over MCP stdio" &&
            saved?.resultSummary == "Verified E2E tools and artifacts cleanly." &&
            saved?.outcome == .succeeded &&
            saved?.resultHighlights == ["13 tools verified", "trace & artifacts saved"]
    }
    check(savedPromptMatches, "run.start and run.complete persisted fields directly in run.json")

    let allEntries = await MainActor.run { activityLog.entries }
    let leakedContent = allEntries.contains { entry in
        entry.detail.contains(syntheticPayload) ||
            entry.targetSummary.contains(syntheticPayload) ||
            entry.detail.contains(projectPayload) ||
            entry.targetSummary.contains(projectPayload) ||
            (!pwdStdout.isEmpty && (entry.detail.contains(pwdStdout) || entry.targetSummary.contains(pwdStdout)))
    }
    check(!leakedContent, "LocalActivityLog never persists file contents or command stdout")

    // Close stdin cleanly and verify ShermanStMCPServer exits 0.
    try? writer.close()
    let exitDeadline = Date().addingTimeInterval(5)
    while process.isRunning && Date() < exitDeadline {
        usleep(20_000)
    }
    if process.isRunning {
        process.terminate()
    }
    process.waitUntilExit()
    check(process.terminationStatus == 0, "ShermanStMCPServer exits cleanly with code 0 on stdio EOF")

    // Clean up socket and temp directory and verify removal.
    cleanupSocketAndDir()
    if createdHomeTempDir {
        try? FileManager.default.removeItem(at: homeTempURL)
        createdHomeTempDir = false
    }
    check(!FileManager.default.fileExists(atPath: socketPath), "E2E socket cleaned up")
    check(!FileManager.default.fileExists(atPath: tempDir.path), "E2E temp directory cleaned up")

    // Exercise Local Streamable HTTP MCP (127.0.0.1 NWListener) & AI Client Auto-Connector.
    await runLoopbackHTTPMCPEndToEndChecks(
        dispatcher: dispatcher,
        authority: authority,
        activityLog: activityLog,
        check: check
    )

    // Exercise v1.2 per-(ConnectionID, TargetID) isolation & routing across concurrent stdio/HTTP transports.
    await runScopedProfileEndToEndChecks(mcpBinaryURL: mcpBinaryURL, check: check)

    if !failures.isEmpty {
        return "FAIL: \(failures.count) local MCP end-to-end checks failed: \(failures.joined(separator: "; "))"
    }
    return "PASS: \(passed) local MCP end-to-end checks"
}

private func sendRawLoopbackHTTPRequest(
    port: UInt16,
    method: String,
    path: String,
    headers: [(String, String)],
    body: Data = Data()
) -> (status: Int, rawHeaders: String, body: Data)? {
    let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    defer { _ = Darwin.close(fd) }

    var timeout = timeval(tv_sec: 5, tv_usec: 0)
    _ = withUnsafePointer(to: &timeout) {
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, $0, socklen_t(MemoryLayout<timeval>.size))
    }

    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = port.bigEndian
    addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

    let connected = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard connected == 0 else { return nil }

    var requestLines = ["\(method) \(path) HTTP/1.1"]
    for (k, v) in headers {
        requestLines.append("\(k): \(v)")
    }
    if !body.isEmpty {
        requestLines.append("Content-Length: \(body.count)")
    }
    requestLines.append("Connection: close")
    var wireData = Data((requestLines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
    wireData.append(body)

    var sent = 0
    let sendOK = wireData.withUnsafeBytes { raw -> Bool in
        guard let base = raw.baseAddress else { return false }
        while sent < raw.count {
            let n = Darwin.write(fd, base.advanced(by: sent), raw.count - sent)
            if n <= 0 {
                if errno == EINTR { continue }
                return false
            }
            sent += n
        }
        return true
    }
    guard sendOK else { return nil }

    var received = Data()
    var chunk = [UInt8](repeating: 0, count: 8_192)
    while true {
        let n = Darwin.read(fd, &chunk, chunk.count)
        if n < 0 {
            if errno == EINTR { continue }
            break
        }
        if n == 0 { break }
        received.append(contentsOf: chunk.prefix(n))
    }

    guard let sep = received.range(of: Data("\r\n\r\n".utf8)),
          let headerText = String(data: received[..<sep.lowerBound], encoding: .utf8),
          let statusLine = headerText.components(separatedBy: "\r\n").first else {
        return nil
    }
    let parts = statusLine.split(separator: " ")
    guard parts.count >= 2, let code = Int(parts[1]) else { return nil }
    let bodyData = Data(received[sep.upperBound...])
    return (code, headerText, bodyData)
}

private func runLoopbackHTTPMCPEndToEndChecks(
    dispatcher: CanonicalToolDispatcher,
    authority: CanonicalCommitAuthority,
    activityLog: LocalActivityLog,
    check: (Bool, String) -> Void
) async {
    let token = LocalHTTPMCPServer.generateBearerToken()
    check(token.count == 64 && LocalHTTPMCPServer.constantTimeEqual(token, token) && !LocalHTTPMCPServer.constantTimeEqual(token, String(repeating: "0", count: 64)),
          "LocalHTTPMCPServer generates 256-bit hex Bearer token and validates in constant time")

    var startedServer: LocalHTTPMCPServer?
    var boundPort: UInt16 = 0
    for offset in 0..<8 {
        let candidatePort = UInt16(49200 + Int.random(in: 0..<4000) + offset)
        let candidate = LocalHTTPMCPServer(port: candidatePort, bearerToken: token, dispatcher: dispatcher)
        if case .success(let actual) = await candidate.start() {
            startedServer = candidate
            boundPort = actual
            break
        }
    }
    guard let httpServer = startedServer, boundPort >= 48000 else {
        check(false, "LocalHTTPMCPServer binds 127.0.0.1 loopback port")
        return
    }
    defer { httpServer.stop() }
    check(httpServer.isRunning, "LocalHTTPMCPServer reports running after NWListener .ready")

    func httpPostMCP(
        headers: [(String, String)],
        jsonBody: [String: Any]
    ) -> (status: Int, rawHeaders: String, json: [String: Any]?) {
        let bodyData = (try? JSONSerialization.data(withJSONObject: jsonBody, options: [])) ?? Data()
        guard let resp = sendRawLoopbackHTTPRequest(
            port: boundPort,
            method: "POST",
            path: "/mcp",
            headers: headers,
            body: bodyData
        ) else {
            return (0, "", nil)
        }
        let decoded = try? JSONSerialization.jsonObject(with: resp.body) as? [String: Any]
        return (resp.status, resp.rawHeaders, decoded)
    }

    let validLoopbackHost = "127.0.0.1:\(boundPort)"
    let initBody: [String: Any] = [
        "jsonrpc": "2.0",
        "id": 100,
        "method": "initialize",
        "params": ["protocolVersion": "2025-03-26"]
    ]

    // 1. Missing / wrong Bearer token -> 401
    let noAuthResp = httpPostMCP(
        headers: [("Host", validLoopbackHost), ("Content-Type", "application/json")],
        jsonBody: initBody
    )
    check(noAuthResp.status == 401 && noAuthResp.rawHeaders.contains("WWW-Authenticate: Bearer"), "HTTP MCP returns 401 on missing Bearer token")

    let badAuthResp = httpPostMCP(
        headers: [
            ("Host", validLoopbackHost),
            ("Content-Type", "application/json"),
            ("Authorization", "Bearer wrong-token")
        ],
        jsonBody: initBody
    )
    check(badAuthResp.status == 401, "HTTP MCP returns 401 on invalid Bearer token")

    // 2. DNS-rebinding Host / Origin headers -> 403
    let badHostResp = httpPostMCP(
        headers: [
            ("Host", "evil.example.com:\(boundPort)"),
            ("Content-Type", "application/json"),
            ("Authorization", "Bearer \(token)")
        ],
        jsonBody: initBody
    )
    check(badHostResp.status == 403, "HTTP MCP returns 403 on non-loopback Host header")

    let badOriginResp = httpPostMCP(
        headers: [
            ("Host", validLoopbackHost),
            ("Origin", "https://evil.example.com"),
            ("Content-Type", "application/json"),
            ("Authorization", "Bearer \(token)")
        ],
        jsonBody: initBody
    )
    check(badOriginResp.status == 403, "HTTP MCP returns 403 on non-loopback Origin header")

    // 3. Health check, initialize, notification 202, and tools/list -> 200
    let health = sendRawLoopbackHTTPRequest(
        port: boundPort,
        method: "GET",
        path: "/health",
        headers: [("Host", validLoopbackHost), ("Authorization", "Bearer \(token)")]
    )
    let healthJSON = health.flatMap { try? JSONSerialization.jsonObject(with: $0.body) as? [String: Any] }
    check(health?.status == 200 && (healthJSON?["loopbackOnly"] as? Bool) == true, "GET /health returns 200 loopback status")

    let authHeaders: [(String, String)] = [
        ("Host", validLoopbackHost),
        ("Content-Type", "application/json"),
        ("Authorization", "Bearer \(token)")
    ]
    let initOK = httpPostMCP(headers: authHeaders, jsonBody: initBody)
    let initRes = initOK.json?["result"] as? [String: Any]
    check(initOK.status == 200 && initRes?["protocolVersion"] as? String == "2025-03-26", "HTTP POST /mcp initialize returns 200 + protocolVersion")

    let notifBody: [String: Any] = ["jsonrpc": "2.0", "method": "notifications/initialized"]
    let notifResp = httpPostMCP(headers: authHeaders, jsonBody: notifBody)
    check(notifResp.status == 202, "HTTP POST /mcp notifications/initialized returns 202 Accepted")

    let toolsResp = httpPostMCP(headers: authHeaders, jsonBody: ["jsonrpc": "2.0", "id": 101, "method": "tools/list"])
    let toolsList = (toolsResp.json?["result"] as? [String: Any])?["tools"] as? [[String: Any]] ?? []
    let toolNames = Set(toolsList.compactMap { $0["name"] as? String })
    check(toolsResp.status == 200 && toolNames.count == 20 && !toolNames.contains("file.permanent_delete"),
          "HTTP POST /mcp tools/list returns 20 tools and excludes file.permanent_delete")

    // 4. Disabled permanent_delete & governed terminal.run via CanonicalToolDispatcher (.localMCP)
    let delResp = httpPostMCP(headers: authHeaders, jsonBody: [
        "jsonrpc": "2.0",
        "id": 102,
        "method": "tools/call",
        "params": ["name": "file.permanent_delete", "arguments": ["root_id": "home", "path": "foo"]]
    ])
    check((delResp.json?["error"] as? [String: Any])?["code"] as? Int == -32601, "HTTP tools/call file.permanent_delete returns -32601 ")

    let pwdResp = httpPostMCP(headers: authHeaders, jsonBody: [
        "jsonrpc": "2.0",
        "id": 103,
        "method": "tools/call",
        "params": ["name": "terminal.run", "arguments": ["command": "pwd"]]
    ])
    let pwdResult = pwdResp.json?["result"] as? [String: Any]
    let pwdText = ((pwdResult?["content"] as? [[String: Any]])?.first)?["text"] as? String ?? ""
    let pwdPayload = try? JSONSerialization.jsonObject(with: Data(pwdText.utf8)) as? [String: Any]
    check(pwdResp.status == 200 && (pwdResult?["isError"] as? Bool) == false && (pwdPayload?["exit_code"] as? Int) == 0,
          "HTTP tools/call terminal.run pwd dispatches through CanonicalToolDispatcher")

    let hasHTTPTransportLog = await MainActor.run {
        activityLog.entries.contains { entry in
            entry.transport == .localMCP && entry.operation == "terminal.run" && entry.outcome == .succeeded
        }
    }
    check(hasHTTPTransportLog, "HTTP MCP tools/call logs .localMCP transport in LocalActivityLog")

    // 4b. A7 & A9 HTTP MCP checks: >16,384 char command guidance, idempotency_key echo, terminal.cancel
    let hugeCmdResp = httpPostMCP(headers: authHeaders, jsonBody: [
        "jsonrpc": "2.0",
        "id": 104,
        "method": "tools/call",
        "params": ["name": "terminal.run", "arguments": ["command": String(repeating: "x", count: 16_385)]]
    ])
    let hugeErrMsg = ((hugeCmdResp.json?["error"] as? [String: Any])?["message"] as? String) ?? ""
    check((hugeCmdResp.json?["error"] as? [String: Any])?["code"] as? Int == -32602 &&
          hugeErrMsg.contains("16,384") &&
          hugeErrMsg.contains("file.write"),
          "HTTP terminal.run > 16,384 chars returns actionable -32602 guidance referencing file.write (A7)")

    let idemResp = httpPostMCP(headers: authHeaders, jsonBody: [
        "jsonrpc": "2.0",
        "id": 105,
        "method": "tools/call",
        "params": ["name": "terminal.run", "arguments": ["command": "echo idem", "idempotency_key": "e2e-idem-1"]]
    ])
    let idemText = (((idemResp.json?["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first)?["text"] as? String ?? ""
    let idemJSON = try? JSONSerialization.jsonObject(with: Data(idemText.utf8)) as? [String: Any]
    check((idemJSON?["idempotency_key"] as? String) == "e2e-idem-1", "terminal.run echoes idempotency_key cleanly (A9)")

    let cancelResp = httpPostMCP(headers: authHeaders, jsonBody: [
        "jsonrpc": "2.0",
        "id": 106,
        "method": "tools/call",
        "params": ["name": "terminal.cancel", "arguments": ["operation_id": "nonexistent-op-1"]]
    ])
    check(cancelResp.status == 200 && ((cancelResp.json?["result"] as? [String: Any])?["isError"] as? Bool) == false,
          "terminal.cancel completes cleanly even for idle/unknown operation_id (A9)")

    // 5. AIClientAutoConnectorService backup, merge, disconnect & malformed-JSON fail-closed + MenuBar pill states
    let mockHome = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
        .appendingPathComponent("shermanst-home-e2e-\(UUID().uuidString.lowercased().prefix(10))", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: mockHome) }

    let connectorResults: [(Bool, String)] = await MainActor.run {
        let isolatedSocketPath = mockHome.appendingPathComponent("test-local-mcp.sock").path
        let connMgr = ControlPlaneConnectionManager(
            authority: authority,
            dispatcher: dispatcher,
            activityLog: activityLog,
            localMCPSocketPath: isolatedSocketPath
        )
        let testBinary = "/Applications/Sherman St.app/Contents/Helpers/ShermanStMCPServer"
        let connector = AIClientAutoConnectorService(
            connectionManager: connMgr,
            activityLog: activityLog,
            homeDirectoryOverride: mockHome,
            binaryPathOverride: testBinary
        )

        let claudeURL = mockHome.appendingPathComponent("Library/Application Support/Claude/claude_desktop_config.json")
        try? FileManager.default.createDirectory(at: claudeURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let priorClaude = "{\"mcpServers\":{\"other\":{\"command\":\"npx\",\"args\":[\"-y\",\"foo\"]}}}\n"
        try? priorClaude.write(to: claudeURL, atomically: true, encoding: .utf8)

        let okClaude = connector.connect(client: .claudeDesktop)
        let bakExists = FileManager.default.fileExists(atPath: claudeURL.path + ".shermanst.bak")
        let claudeStateAfterConnect = connector.record(for: .claudeDesktop)?.configState
        let mergedRaw = (try? String(contentsOf: claudeURL, encoding: .utf8)) ?? ""

        let okDisconnect = connector.disconnect(client: .claudeDesktop)
        let afterDisconnectRaw = (try? String(contentsOf: claudeURL, encoding: .utf8)) ?? ""
        let claudeStateAfterDisconnect = connector.record(for: .claudeDesktop)?.configState

        let brokenCursorURL = mockHome.appendingPathComponent(".cursor/mcp.json")
        try? FileManager.default.createDirectory(at: brokenCursorURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let brokenText = "{ invalid json !!"
        try? brokenText.write(to: brokenCursorURL, atomically: true, encoding: .utf8)
        let brokenConnectOK = connector.connect(client: .cursor)
        let untouchedBroken = (try? String(contentsOf: brokenCursorURL, encoding: .utf8)) ?? ""

        let codexOK = connector.connect(client: .codex)
        let codexState = connector.record(for: .codex)?.configState

        connMgr.stopLocalMCP()

        let httpOnlyPill = MenuBarConnectionDisplayState.resolve(isLocalMCPListening: false, isHTTPMCPListening: true, tunnelState: .disconnected)
        let multiPill = MenuBarConnectionDisplayState.resolve(isLocalMCPListening: true, isHTTPMCPListening: true, tunnelState: .connected(tunnelID: "tunnel_123456789012"))

        return [
            (okClaude && bakExists && claudeStateAfterConnect == .connected && mergedRaw.contains("\"other\"") && mergedRaw.contains("sherman-st"),
             "AIClientAutoConnectorService connects Claude Desktop, writes .shermanst.bak backup, and preserves sibling servers"),
            (okDisconnect && claudeStateAfterDisconnect == .notConfigured && afterDisconnectRaw.contains("\"other\"") && !afterDisconnectRaw.contains("sherman-st"),
             "AIClientAutoConnectorService disconnects cleanly without removing sibling servers"),
            (!brokenConnectOK && untouchedBroken == brokenText,
             "AIClientAutoConnectorService refuses malformed JSON and leaves file untouched"),
            (codexOK && codexState == .connected,
             "AIClientAutoConnectorService writes Codex TOML cleanly"),
            (httpOnlyPill.label == "HTTP" && multiPill.label == "MCP · HTTP · Tunnel",
             "MenuBarConnectionDisplayState includes HTTP MCP status")
        ]
    }
    for (passedCond, message) in connectorResults {
        check(passedCond, message)
    }

    // 6. Disconnected Remote SSH zero-fallback (I_8) & display generation protection (I_12) through CanonicalToolDispatcher
    let v11Suite = "shermanst.e2e.v11.\(UUID().uuidString)"
    let v11Defaults = UserDefaults(suiteName: v11Suite)!
    let v11Policy = SupervisedGUIPolicyStore(defaults: v11Defaults)
    v11Policy.executionTargetMode = .remoteSSH
    let v11Authority = CanonicalCommitAuthority()
    let v11ProfilesDir = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
        .appendingPathComponent("shermanst-v11-profiles-\(UUID().uuidString.lowercased().prefix(10))", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: v11ProfilesDir) }
    let offlineSSHTarget = TargetID.remoteSSH(id: "offline-e2e")
    let (v11Log, v11Approvals, v11SSH, v11ScopedStore) = await MainActor.run {
        let log = LocalActivityLog()
        let approvals = LocalApprovalCenterModel(coordinator: LocalApprovalCoordinator())
        let mainDefaults = UserDefaults(suiteName: v11Suite)!
        let mainPolicy = SupervisedGUIPolicyStore(defaults: mainDefaults)
        let ssh = SSHGuestConnectionManager(defaults: mainDefaults, authority: v11Authority, policyStore: mainPolicy, activityLog: log)
        let store = ScopedProfileStore(baseDirectoryURL: v11ProfilesDir, migrateLegacyDefaults: false)
        let sshScope = ProfileScopeID(connectionID: .httpDefault, targetID: offlineSSHTarget)
        store.setPinnedTarget(offlineSSHTarget, for: .httpDefault)
        store.applyPreset(.fullSupervisedDesktop, to: sshScope, defaultProjectSlug: "inbox")
        let macScope = ProfileScopeID(connectionID: .httpDefault, targetID: .localMac)
        store.applyPreset(.fullSupervisedDesktop, to: macScope, defaultProjectSlug: "inbox")
        return (log, approvals, ssh, store)
    }
    let v11Dispatcher = CanonicalToolDispatcher(
        authority: v11Authority,
        mountedVolumeService: nil,
        approvalCenterModel: v11Approvals,
        activityLog: v11Log,
        sshConnectionManager: v11SSH,
        appAllowlistStore: AppAllowlistStore(defaults: v11Defaults),
        guiPolicyStore: v11Policy,
        scopedProfileStore: v11ScopedStore
    )
    func rawCall(_ name: String, args: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0",
            "method": "tools/call",
            "params": ["name": name, "arguments": args]
        ])) ?? Data()
    }
    let sshTermFail = await v11Dispatcher.dispatchRawToolCall(rawCall("terminal.run", args: ["command": "pwd"]), transport: .localMCP)
    let sshFileFail = await v11Dispatcher.dispatchRawToolCall(rawCall("file.list", args: ["root_id": "home", "path": "."]), transport: .localMCP)
    let sshScreenFail = await v11Dispatcher.dispatchRawToolCall(rawCall("screen.capture", args: [:]), transport: .localMCP)
    let sshClickFail = await v11Dispatcher.dispatchRawToolCall(rawCall("gui.click", args: ["x": 10, "y": 10]), transport: .localMCP)
    let sshWaitOK = await v11Dispatcher.dispatchRawToolCall(rawCall("session.wait", args: ["seconds": 1]), transport: .localMCP)
    check(
        sshTermFail.status == "tool_error" && (sshTermFail.message?.contains(RemoteTargetErrorCode.agentUnreachable.rawValue) == true) &&
        sshFileFail.status == "tool_error" && (sshFileFail.message?.contains(RemoteTargetErrorCode.agentUnreachable.rawValue) == true) &&
        sshScreenFail.status == "tool_error" && (sshScreenFail.message?.contains(RemoteTargetErrorCode.agentUnreachable.rawValue) == true) &&
        sshClickFail.status == "tool_error" && (sshClickFail.message?.contains(RemoteTargetErrorCode.agentUnreachable.rawValue) == true) &&
        sshWaitOK.status == "ok",
        "Disconnected Remote SSH fails closed across terminal/file/screen/gui with zero host fallback (I_8)"
    )

    await MainActor.run {
        v11Policy.executionTargetMode = .hostMac
        v11ScopedStore.setPinnedTarget(.localMac, for: .httpDefault)
    }
    let gen1 = v11Authority.bumpDisplayGeneration(dimensions: ExecutionDisplaySize(width: 1920, height: 1080))
    v11Authority.recordScreenCaptureCompleted(displayGeneration: gen1, dimensions: ExecutionDisplaySize(width: 1920, height: 1080))
    _ = v11Authority.bumpDisplayGeneration(dimensions: ExecutionDisplaySize(width: 1440, height: 900))
    let staleClick = await v11Dispatcher.dispatchRawToolCall(
        rawCall("gui.click", args: ["x": 100, "y": 100, "display_generation": Int(gen1)]),
        transport: .localMCP
    )
    check(
        staleClick.status == "tool_error" &&
        (staleClick.message?.contains(RemoteTargetErrorCode.displayChangedRecaptureRequired.rawValue) == true),
        "CanonicalToolDispatcher enforces monotonic displayGeneration and fails closed with DISPLAY_CHANGED_RECAPTURE_REQUIRED (I_12)"
    )

    let staleDrag = await v11Dispatcher.dispatchRawToolCall(
        rawCall("gui.drag", args: ["start_x": 10, "start_y": 20, "end_x": 100, "end_y": 120, "display_generation": Int(gen1)]),
        transport: .localMCP
    )
    check(
        staleDrag.status == "tool_error" &&
        (staleDrag.message?.contains(RemoteTargetErrorCode.displayChangedRecaptureRequired.rawValue) == true),
        "gui.drag enforces monotonic displayGeneration and fails closed with DISPLAY_CHANGED_RECAPTURE_REQUIRED (A1/A6)"
    )
}

/// Verifies v1.2 per-(ConnectionID, TargetID) profile isolation, multi-target routing,
/// pinned target enforcement, and named HTTP Bearer token client binding end-to-end.
private func runScopedProfileEndToEndChecks(
    mcpBinaryURL: URL,
    check: (Bool, String) -> Void
) async {
    let shortID = String(UUID().uuidString.lowercased().prefix(10))
    let rootDir = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
        .appendingPathComponent("shermanst-v12-e2e-\(shortID)", isDirectory: true)
    let socketPath = rootDir.appendingPathComponent("local-mcp.sock", isDirectory: false).path
    let profilesDir = rootDir.appendingPathComponent("profiles", isDirectory: true)

    do {
        try FileManager.default.createDirectory(
            at: rootDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
    } catch {
        check(false, "v1.2 E2E creates temporary root directory")
        return
    }
    defer {
        _ = Darwin.unlink(socketPath)
        try? FileManager.default.removeItem(at: rootDir)
    }

    let claudeConn = ConnectionID.claudeCodeDefault
    let cursorConn = ConnectionID.cursorDefault
    let httpAlphaConn = ConnectionID(kind: .httpMCP, instanceKey: "alpha-\(shortID)")
    let httpBetaConn = ConnectionID(kind: .httpMCP, instanceKey: "beta-\(shortID)")

    let roFolderURL = rootDir.appendingPathComponent("ro-folder", isDirectory: true)
    let rwFolderURL = rootDir.appendingPathComponent("rw-folder", isDirectory: true)
    let e2eWsRoot = rootDir.appendingPathComponent("ws-root", isDirectory: true)
    let e2eWsSuite = "shermanst.v121.ws.\(shortID)"
    try? FileManager.default.createDirectory(at: roFolderURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try? FileManager.default.createDirectory(at: rwFolderURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try? "ro-secret-free-note".write(to: roFolderURL.appendingPathComponent("ro-note.txt"), atomically: true, encoding: .utf8)
    let roFolderPath = roFolderURL.standardizedFileURL.path
    let rwFolderPath = rwFolderURL.standardizedFileURL.path
    let roRootID = ScopedConnectionTargetProfile.folderRootID(for: roFolderPath)
    let rwRootID = ScopedConnectionTargetProfile.folderRootID(for: rwFolderPath)
    defer { UserDefaults.standard.removePersistentDomain(forName: e2eWsSuite) }

    let authority = CanonicalCommitAuthority()
    let (approvalModel, activityLog, scopedStore, e2eProjectMgr) = await MainActor.run {
        let approvals = LocalApprovalCenterModel(
            coordinator: LocalApprovalCoordinator(ledger: OneUseApprovalLedger(authority: authority))
        )
        let log = LocalActivityLog()
        let wsDefaults = UserDefaults(suiteName: e2eWsSuite) ?? .standard
        let projMgr = ProjectWorkspaceManager(rootURL: e2eWsRoot, defaults: wsDefaults, activityLog: log)
        _ = projMgr.createProject(name: "S3 Active")
        if let s3Proj = projMgr.projects.first(where: { $0.slug == "s3-active" }) {
            projMgr.selectProject(id: s3Proj.id)
        }

        let store = ScopedProfileStore(baseDirectoryURL: profilesDir, migrateLegacyDefaults: false)

        // claude-code: multi-target [localMac, virtualDisplay]; localMac has terminalEnabled, ro/rw folders, and two allowed projects.
        store.setRoutingMode(.multiTarget, for: claudeConn)
        store.setTargetAllowed(.localMac, allowed: true, for: claudeConn, defaultProjectSlug: "inbox")
        store.setTargetAllowed(.virtualDisplay, allowed: true, for: claudeConn, defaultProjectSlug: "inbox")
        let claudeMacScope = ProfileScopeID(connectionID: claudeConn, targetID: .localMac)
        store.applyPreset(.fullSupervisedDesktop, to: claudeMacScope, defaultProjectSlug: "inbox")
        store.mutateProfile(for: claudeMacScope) { profile in
            profile.readOnlyFolders = [roFolderPath]
            profile.readWriteFolders = [rwFolderPath]
            profile.allowedProjectSlugs = ["inbox", "s3-active"]
            profile.activeProjectSlug = "inbox"
        }
        store.resetToStrict(scopeID: ProfileScopeID(connectionID: claudeConn, targetID: .virtualDisplay))

        // cursor: pinned to localMac with strictDefault (terminalEnabled == false).
        store.setPinnedTarget(.localMac, for: cursorConn)
        store.resetToStrict(scopeID: ProfileScopeID(connectionID: cursorConn, targetID: .localMac))

        // HTTP named clients: alpha allowed terminal on localMac, beta strictDefault on localMac.
        store.setPinnedTarget(.localMac, for: httpAlphaConn)
        store.applyPreset(.fullSupervisedDesktop, to: ProfileScopeID(connectionID: httpAlphaConn, targetID: .localMac), defaultProjectSlug: "inbox")
        store.setPinnedTarget(.localMac, for: httpBetaConn)
        store.resetToStrict(scopeID: ProfileScopeID(connectionID: httpBetaConn, targetID: .localMac))

        return (approvals, log, store, projMgr)
    }

    let dispatcher = CanonicalToolDispatcher(
        authority: authority,
        mountedVolumeService: nil,
        approvalCenterModel: approvalModel,
        activityLog: activityLog,
        projectWorkspaceManager: e2eProjectMgr,
        scopedProfileStore: scopedStore
    )

    let listener = DarwinLocalMCPPeerListener(socketPath: socketPath, dispatcher: dispatcher)
    let started = listener.start()
    check(started, "v1.2 E2E starts DarwinLocalMCPPeerListener")
    guard started else { return }
    defer { listener.stop() }

    func launchMCPClient(connectionID: ConnectionID) -> (Process, FileHandle, PipeLineReader)? {
        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        let proc = Process()
        proc.executableURL = mcpBinaryURL
        proc.arguments = ["--local-mode", "--socket", socketPath, "--connection-id", connectionID.rawValue]
        proc.environment = [
            "HOME": NSHomeDirectory(),
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "LANG": "en_US.UTF-8",
            "TMPDIR": rootDir.path
        ]
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        do {
            try proc.run()
            return (proc, inPipe.fileHandleForWriting, PipeLineReader(fileDescriptor: outPipe.fileHandleForReading.fileDescriptor))
        } catch {
            return nil
        }
    }

    guard let (claudeProc, claudeWriter, claudeReader) = launchMCPClient(connectionID: claudeConn),
          let (cursorProc, cursorWriter, cursorReader) = launchMCPClient(connectionID: cursorConn) else {
        check(false, "v1.2 E2E spawns concurrent dual ShermanStMCPServer processes")
        return
    }
    defer {
        for (proc, writer) in [(claudeProc, claudeWriter), (cursorProc, cursorWriter)] {
            try? writer.close()
            let deadline = Date().addingTimeInterval(3)
            while proc.isRunning && Date() < deadline { usleep(20_000) }
            if proc.isRunning { proc.terminate() }
            proc.waitUntilExit()
        }
    }

    func rpc(_ writer: FileHandle, _ reader: PipeLineReader, _ obj: [String: Any]) -> [String: Any]? {
        guard var data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) else {
            return nil
        }
        data.append(0x0A)
        do {
            try writer.write(contentsOf: data)
        } catch {
            return nil
        }
        return reader.readJSONLine()
    }

    func decodeToolPayloadJSON(_ response: [String: Any]?) -> [String: Any]? {
        let text = ((response?["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first?["text"] as? String ?? ""
        return try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
    }

    // 1. Initialize both concurrent clients
    let initA = rpc(claudeWriter, claudeReader, [
        "jsonrpc": "2.0", "id": 1, "method": "initialize",
        "params": ["protocolVersion": "2025-03-26", "capabilities": [String: Any](), "clientInfo": ["name": "ClaudeCode", "version": "1.0"]]
    ])
    let initB = rpc(cursorWriter, cursorReader, [
        "jsonrpc": "2.0", "id": 1, "method": "initialize",
        "params": ["protocolVersion": "2025-03-26", "capabilities": [String: Any](), "clientInfo": ["name": "Cursor", "version": "1.0"]]
    ])
    check((initA?["result"] as? [String: Any]) != nil && (initB?["result"] as? [String: Any]) != nil,
          "v1.2 E2E concurrent clients both initialize cleanly")

    // 2. target.list reflects per-connection routing
    let listA = rpc(claudeWriter, claudeReader, [
        "jsonrpc": "2.0", "id": 2, "method": "tools/call",
        "params": ["name": "target.list", "arguments": [String: Any]()]
    ])
    let listB = rpc(cursorWriter, cursorReader, [
        "jsonrpc": "2.0", "id": 2, "method": "tools/call",
        "params": ["name": "target.list", "arguments": [String: Any]()]
    ])
    let listAJSON = decodeToolPayloadJSON(listA)
    let listBJSON = decodeToolPayloadJSON(listB)
    let aTargetEntries = (listAJSON?["targets"] as? [[String: Any]]) ?? []
    let aTargets = aTargetEntries.compactMap { $0["target_id"] as? String }
    let bTargets = ((listBJSON?["targets"] as? [[String: Any]]) ?? []).compactMap { $0["target_id"] as? String }
    let localMacRoots = (aTargetEntries.first { ($0["target_id"] as? String) == TargetID.localMac.rawValue }?["authorized_roots"] as? [[String: Any]]) ?? []
    let hasROFolderRoot = localMacRoots.contains { ($0["root_id"] as? String) == roRootID && ($0["access"] as? String) == "read_only" }
    let hasRWFolderRoot = localMacRoots.contains { ($0["root_id"] as? String) == rwRootID && ($0["access"] as? String) == "read_write" }
    let hasActiveProjectRoot = localMacRoots.contains { ($0["root_id"] as? String) == "project" && ($0["active_project_slug"] as? String) == "s3-active" }
    check(
        listAJSON?["routing_mode"] as? String == "multi_target" &&
        aTargets.contains(TargetID.localMac.rawValue) &&
        aTargets.contains(TargetID.virtualDisplay.rawValue) &&
        listBJSON?["routing_mode"] as? String == "pinned" &&
        bTargets == [TargetID.localMac.rawValue] &&
        hasROFolderRoot && hasRWFolderRoot && hasActiveProjectRoot,
        "v1.2 E2E target.list returns distinct routing modes AND authorized_roots (folder:<id> RO/RW + active project)"
    )

    // 2b. Bug #4 folder:<id> discovery + read-only fail-closed + read-write atomic write + Bug #7 project_slug precedence
    let roList = rpc(claudeWriter, claudeReader, [
        "jsonrpc": "2.0", "id": 21, "method": "tools/call",
        "params": ["name": "file.list", "arguments": ["root_id": roRootID, "path": "."]]
    ])
    let roRead = rpc(claudeWriter, claudeReader, [
        "jsonrpc": "2.0", "id": 22, "method": "tools/call",
        "params": ["name": "file.read", "arguments": ["root_id": roRootID, "path": "ro-note.txt"]]
    ])
    let roWriteDeny = rpc(claudeWriter, claudeReader, [
        "jsonrpc": "2.0", "id": 23, "method": "tools/call",
        "params": ["name": "file.write", "arguments": ["root_id": roRootID, "path": "deny.txt", "content": "nope"]]
    ])
    let rwWriteOK = rpc(claudeWriter, claudeReader, [
        "jsonrpc": "2.0", "id": 24, "method": "tools/call",
        "params": ["name": "file.write", "arguments": ["root_id": rwRootID, "path": "ok.txt", "content": "rw-payload"]]
    ])
    let roReadText = ((roRead?["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first?["text"] as? String
    let roWriteErrText = ((roWriteDeny?["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first?["text"] as? String ?? ""
    check(
        ((roList?["result"] as? [String: Any])?["isError"] as? Bool) == false &&
        ((roRead?["result"] as? [String: Any])?["isError"] as? Bool) == false &&
        roReadText == "ro-secret-free-note" &&
        ((roWriteDeny?["result"] as? [String: Any])?["isError"] as? Bool) == true &&
        roWriteErrText.contains("READ_ONLY_FOLDER") &&
        ((rwWriteOK?["result"] as? [String: Any])?["isError"] as? Bool) == false,
        "v1.2 E2E enforces folder:<id> read-only vs read-write with descriptor-pinned O_NOFOLLOW (Bug #4)"
    )

    let projWrite = rpc(claudeWriter, claudeReader, [
        "jsonrpc": "2.0", "id": 25, "method": "tools/call",
        "params": ["name": "file.write", "arguments": ["root_id": "project", "path": "shared/s3-check.txt", "content": "proj-v121"]]
    ])
    let projWriteJSON = decodeToolPayloadJSON(projWrite)
    check(
        ((projWrite?["result"] as? [String: Any])?["isError"] as? Bool) == false &&
        projWriteJSON?["project_slug"] as? String == "s3-active",
        "v1.2 E2E file.write(root_id:'project') prefers allowed top-bar active project and returns project_slug (Bug #7)"
    )

    // 3. Cross-connection grant non-bleed on Local Mac: claude-code allowed, cursor denied
    let termA = rpc(claudeWriter, claudeReader, [
        "jsonrpc": "2.0", "id": 3, "method": "tools/call",
        "params": ["name": "terminal.run", "arguments": ["command": "pwd"]]
    ])
    let termB = rpc(cursorWriter, cursorReader, [
        "jsonrpc": "2.0", "id": 3, "method": "tools/call",
        "params": ["name": "terminal.run", "arguments": ["command": "pwd"]]
    ])
    check(
        ((termA?["result"] as? [String: Any])?["isError"] as? Bool) == false &&
        ((termB?["result"] as? [String: Any])?["isError"] as? Bool) == true,
        "v1.2 E2E enforces per-connection isolation on Local Mac (claude-code allowed, cursor strictDefault denied)"
    )

    // 4. Pinned connection rejects target.select with TARGET_SWITCH_FORBIDDEN
    let pinnedSwitch = rpc(cursorWriter, cursorReader, [
        "jsonrpc": "2.0", "id": 4, "method": "tools/call",
        "params": ["name": "target.select", "arguments": ["target_id": TargetID.virtualDisplay.rawValue]]
    ])
    let pinnedSwitchText = ((pinnedSwitch?["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first?["text"] as? String ?? ""
    check(
        ((pinnedSwitch?["result"] as? [String: Any])?["isError"] as? Bool) == true &&
        pinnedSwitchText.contains(RemoteTargetErrorCode.targetSwitchForbidden.rawValue),
        "v1.2 E2E rejects target.select on pinned connection with TARGET_SWITCH_FORBIDDEN"
    )

    // 5. Multi-target connection rejects unlisted target with TARGET_NOT_ALLOWED
    let unlistedSwitch = rpc(claudeWriter, claudeReader, [
        "jsonrpc": "2.0", "id": 4, "method": "tools/call",
        "params": ["name": "target.select", "arguments": ["target_id": TargetID.remoteSSH(id: "unlisted").rawValue]]
    ])
    let unlistedSwitchText = ((unlistedSwitch?["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first?["text"] as? String ?? ""
    check(
        ((unlistedSwitch?["result"] as? [String: Any])?["isError"] as? Bool) == true &&
        unlistedSwitchText.contains(RemoteTargetErrorCode.targetNotAllowed.rawValue),
        "v1.2 E2E rejects target.select for unlisted target with TARGET_NOT_ALLOWED"
    )

    // 6. Multi-target switch swaps active target and permissions to strictDefault (no cross-target bleed)
    let switchVD = rpc(claudeWriter, claudeReader, [
        "jsonrpc": "2.0", "id": 5, "method": "tools/call",
        "params": ["name": "target.select", "arguments": ["target_id": TargetID.virtualDisplay.rawValue]]
    ])
    let switchVDJSON = decodeToolPayloadJSON(switchVD)
    let termAOnVD = rpc(claudeWriter, claudeReader, [
        "jsonrpc": "2.0", "id": 6, "method": "tools/call",
        "params": ["name": "terminal.run", "arguments": ["command": "pwd"]]
    ])
    check(
        ((switchVD?["result"] as? [String: Any])?["isError"] as? Bool) == false &&
        switchVDJSON?["active_target_id"] as? String == TargetID.virtualDisplay.rawValue &&
        ((termAOnVD?["result"] as? [String: Any])?["isError"] as? Bool) == true,
        "v1.2 E2E target.select swaps active profile to strictDefault on Virtual Display with zero grant bleed"
    )

    // 7. Named Streamable HTTP client token isolation (2 Bearer tokens -> 2 ConnectionIDs)
    let alphaToken = LocalHTTPMCPServer.generateBearerToken()
    let betaToken = LocalHTTPMCPServer.generateBearerToken()
    var httpServer: LocalHTTPMCPServer?
    var httpPort: UInt16 = 0
    for offset in 0..<8 {
        let candidatePort = UInt16(54000 + Int.random(in: 0..<3000) + offset)
        let candidate = LocalHTTPMCPServer(
            port: candidatePort,
            bearerToken: LocalHTTPMCPServer.generateBearerToken(),
            additionalBindings: [
                HTTPBearerClientBinding(token: alphaToken, connectionID: httpAlphaConn, label: "Alpha Client"),
                HTTPBearerClientBinding(token: betaToken, connectionID: httpBetaConn, label: "Beta Client")
            ],
            dispatcher: dispatcher
        )
        if case .success(let actualPort) = await candidate.start() {
            httpServer = candidate
            httpPort = actualPort
            break
        }
    }
    guard let server = httpServer, httpPort >= 48000 else {
        check(false, "v1.2 E2E starts LocalHTTPMCPServer for multi-token check")
        return
    }
    defer { server.stop() }

    func httpCallTerm(_ token: String, id: Int) -> [String: Any]? {
        let payload: [String: Any] = [
            "jsonrpc": "2.0", "id": id, "method": "tools/call",
            "params": ["name": "terminal.run", "arguments": ["command": "pwd"]]
        ]
        let bodyData = (try? JSONSerialization.data(withJSONObject: payload, options: [])) ?? Data()
        guard let resp = sendRawLoopbackHTTPRequest(
            port: httpPort,
            method: "POST",
            path: "/mcp",
            headers: [
                ("Host", "127.0.0.1:\(httpPort)"),
                ("Content-Type", "application/json"),
                ("Authorization", "Bearer \(token)")
            ],
            body: bodyData
        ), resp.status == 200 else {
            return nil
        }
        return try? JSONSerialization.jsonObject(with: resp.body) as? [String: Any]
    }

    let alphaResp = httpCallTerm(alphaToken, id: 201)
    let betaResp = httpCallTerm(betaToken, id: 202)
    check(
        ((alphaResp?["result"] as? [String: Any])?["isError"] as? Bool) == false &&
        ((betaResp?["result"] as? [String: Any])?["isError"] as? Bool) == true,
        "v1.2 E2E resolves distinct named HTTP Bearer tokens to isolated ConnectionIDs"
    )
}
#endif
