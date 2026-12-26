import Foundation
import ShermanStCore

func runWave2BrowserFilesTerminalChecks() -> Int {
    var checks = 0
    func check(_ condition: Bool, _ label: String) {
        if condition {
            checks += 1
        } else {
            fputs("FAIL (Wave2Checks): \(label)\n", stderr)
            exit(1)
        }
    }

    // 1. ShermanStMCPCatalog completeness: 62 active tools, file.permanent_delete excluded
    let toolNames = ShermanStMCPCatalog.v1ToolDefinitions.compactMap { $0["name"] as? String }
    let expectedWave2 = [
        "browser.navigate", "browser.read_dom", "browser.click", "browser.fill", "browser.eval_js",
        "file.stat", "file.mkdir", "file.copy", "file.rename", "file.edit", "file.search", "file.grep",
        "terminal.spawn", "terminal.stdin", "terminal.poll"
    ]
    check(toolNames.count == 62 && Set(toolNames).count == 62, "ShermanStMCPCatalog exposes 62 unique governed tools")
    check(expectedWave2.allSatisfy { toolNames.contains($0) }, "All 15 Wave 2 tools registered in catalog")
    check(!toolNames.contains("file.permanent_delete"), "file.permanent_delete remains excluded from catalog")

    // 2. BrowserGovernancePolicy: schemes, default denied domains, allowlist, subdomains & sensitive fields
    check(!BrowserGovernancePolicy.evaluateURL("file:///etc/passwd", profile: nil).isAllowed, "blocks file:// scheme")
    check(!BrowserGovernancePolicy.evaluateURL("javascript:alert(1)", profile: nil).isAllowed, "blocks javascript: scheme")
    check(!BrowserGovernancePolicy.evaluateURL("data:text/html,hi", profile: nil).isAllowed, "blocks data: scheme")
    check(!BrowserGovernancePolicy.evaluateURL("chrome://settings", profile: nil).isAllowed, "blocks chrome:// scheme")
    check(!BrowserGovernancePolicy.evaluateURL("about:config", profile: nil).isAllowed, "blocks non-blank about:config scheme")
    check(!BrowserGovernancePolicy.evaluateURL("about:blank", profile: nil, allowAboutBlank: false).isAllowed, "blocks about:blank when allowAboutBlank is false")
    check(BrowserGovernancePolicy.evaluateURL("about:blank", profile: nil, allowAboutBlank: true).isAllowed, "permits about:blank when explicitly allowed")
    check(!BrowserGovernancePolicy.evaluateURL("https://accounts.google.com/signin", profile: nil).isAllowed, "blocks default SSO portal accounts.google.com")
    check(!BrowserGovernancePolicy.evaluateURL("https://sub.chase.com/login", profile: nil).isAllowed, "blocks default banking subdomain sub.chase.com")
    check(!BrowserGovernancePolicy.evaluateURL("https://my.1password.com/vault", profile: nil).isAllowed, "blocks default password manager 1password.com")
    check(BrowserGovernancePolicy.evaluateURL("https://docs.swift.org/swift-book/", profile: nil).isAllowed, "allows public https docs URL by default")

    var scopedProfile = ScopedConnectionTargetProfile.strictDefault(
        for: ProfileScopeID(connectionID: .claudeCodeDefault, targetID: .localMac)
    )
    scopedProfile.allowedBrowserDomains = ["example.org", "*.developer.apple.com"]
    check(BrowserGovernancePolicy.evaluateURL("https://example.org/home", profile: scopedProfile).isAllowed, "allowlist permits exact domain")
    check(BrowserGovernancePolicy.evaluateURL("https://api.example.org/v1", profile: scopedProfile).isAllowed, "allowlist permits subdomain")
    check(BrowserGovernancePolicy.evaluateURL("https://forums.developer.apple.com/", profile: scopedProfile).isAllowed, "allowlist strips wildcard prefix cleanly")
    check(!BrowserGovernancePolicy.evaluateURL("https://unlisted.net/", profile: scopedProfile).isAllowed, "allowlist fails closed on unlisted domains")

    check(BrowserGovernancePolicy.isSensitiveInputField(type: "password", name: "x", autocomplete: nil), "detects input type=password")
    check(BrowserGovernancePolicy.isSensitiveInputField(type: "text", name: "cc_cvv", autocomplete: "cc-csc"), "detects credit card security code field")
    check(!BrowserGovernancePolicy.isSensitiveInputField(type: "search", name: "q", autocomplete: "off"), "routine search input is not flagged sensitive")

    // Backward-compatible profile decode without Wave 2 browser fields
    var legacyJSONObj = try! JSONSerialization.jsonObject(with: try! JSONEncoder().encode(scopedProfile)) as! [String: Any]
    legacyJSONObj.removeValue(forKey: "allowedBrowserDomains")
    legacyJSONObj.removeValue(forKey: "deniedBrowserDomains")
    let legacyData = try! JSONSerialization.data(withJSONObject: legacyJSONObj)
    let decodedLegacy = try? JSONDecoder().decode(ScopedConnectionTargetProfile.self, from: legacyData)
    check(decodedLegacy?.allowedBrowserDomains == [] && decodedLegacy?.deniedBrowserDomains == [], "ScopedConnectionTargetProfile decodes pre-Wave-2 JSON without browser domain keys")

    // 3. FileEditEngine: exact-match, AMBIGUOUS_MATCH, MATCH_NOT_FOUND, line-range, expected_sha256
    let sample = "alpha\nbeta\ngamma\nbeta\nomega\n"
    let sampleSHA = FileEditEngine.sha256Hex(Data(sample.utf8))
    if case .failure(.ambiguousMatch(count: 2)) = FileEditEngine.applyEdit(to: sample, mode: .exactMatch(oldText: "beta", newText: "BETA", replaceAll: false)) {
        check(true, "file.edit fails with AMBIGUOUS_MATCH when replace_all=false and >1 matches")
    } else {
        check(false, "file.edit expected AMBIGUOUS_MATCH")
    }
    if case .failure(.matchNotFound) = FileEditEngine.applyEdit(to: sample, mode: .exactMatch(oldText: "missing", newText: "x", replaceAll: false)) {
        check(true, "file.edit fails with MATCH_NOT_FOUND")
    } else {
        check(false, "file.edit expected MATCH_NOT_FOUND")
    }
    if case .failure(.conflictSHA256Mismatch) = FileEditEngine.applyEdit(to: sample, expectedSHA256: String(repeating: "0", count: 64), mode: .exactMatch(oldText: "gamma", newText: "GAMMA", replaceAll: false)) {
        check(true, "file.edit fails with CONFLICT_SHA256_MISMATCH on stale hash")
    } else {
        check(false, "file.edit expected CONFLICT_SHA256_MISMATCH")
    }
    if case let .success(edited) = FileEditEngine.applyEdit(to: sample, expectedSHA256: sampleSHA, mode: .exactMatch(oldText: "gamma", newText: "GAMMA", replaceAll: false)) {
        check(edited.replacements == 1 && edited.updatedText == "alpha\nbeta\nGAMMA\nbeta\nomega\n" && edited.diffPreview.contains("-gamma") && edited.diffPreview.contains("+GAMMA"), "file.edit applies exact replacement with diff preview")
    } else {
        check(false, "file.edit exact replacement failed")
    }
    if case let .success(lineEdited) = FileEditEngine.applyEdit(to: "line1\nline2\nline3", mode: .lineRange(startLine: 2, endLine: 2, replacement: "TWO\nEXTRA")) {
        check(lineEdited.updatedText == "line1\nTWO\nEXTRA\nline3" && lineEdited.linesBefore == 3 && lineEdited.linesAfter == 4, "file.edit line-range replaces inclusive range cleanly")
    } else {
        check(false, "file.edit line-range failed")
    }

    // 4. ProjectWorkspaceStore O_NOFOLLOW Wave 2 FS: chunked base64, stat, mkdir, rename, search, grep
    let tempRoot = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        .appendingPathComponent("shermanst-wave2-core-\(UUID().uuidString.lowercased())", isDirectory: true)
    try! FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: tempRoot) }

    let store = ProjectWorkspaceStore()
    try! store.makeDirectory(rootURL: tempRoot, relativePath: "sub/nested", recursive: true)
    let stDir = try! store.statEntry(rootURL: tempRoot, relativePath: "sub/nested", includeSHA256: false)
    check(stDir.exists && stDir.kind == "directory", "file.mkdir + file.stat confirms directory exists")

    let binaryBytes = Data([0x00, 0x01, 0xFE, 0xFF, 0x41, 0x42, 0x43, 0x44])
    let wrExcl = try! store.writeFileWithMode(rootURL: tempRoot, relativePath: "sub/bin.dat", data: binaryBytes, mode: .createExclusive)
    check(wrExcl.bytesWritten == 8 && wrExcl.totalSize == 8, "writeFileWithMode(.createExclusive) writes binary file")
    do {
        _ = try store.writeFileWithMode(rootURL: tempRoot, relativePath: "sub/bin.dat", data: binaryBytes, mode: .createExclusive)
        check(false, "createExclusive must reject overwriting existing file")
    } catch ProjectWorkspaceFSError.targetAlreadyExists {
        check(true, "createExclusive rejects overwriting existing file")
    } catch {
        check(false, "createExclusive unexpected error: \(error)")
    }
    let ch1 = try! store.readFileChunk(rootURL: tempRoot, relativePath: "sub/bin.dat", offset: 0, length: 4)
    let ch2 = try! store.readFileChunk(rootURL: tempRoot, relativePath: "sub/bin.dat", offset: 4, length: 10)
    check(ch1.data == Data([0x00, 0x01, 0xFE, 0xFF]) && !ch1.eof && ch2.data == Data([0x41, 0x42, 0x43, 0x44]) && ch2.eof, "chunked file.read supports offset/length and accurate eof")

    try! store.writeFileAtomic(rootURL: tempRoot, relativePath: "sub/notes.txt", data: Data("hello wave2\nfind_me_here\n".utf8))
    try! store.writeFileAtomic(rootURL: tempRoot, relativePath: "sub/.env", data: Data("SECRET_KEY=find_me_here\n".utf8))
    try! FileManager.default.createSymbolicLink(atPath: tempRoot.appendingPathComponent("sub/escape-link.txt").path, withDestinationPath: "/etc/hosts")

    let searchRes = try! store.searchEntries(rootURL: tempRoot, relativePath: ".", pattern: "*.txt", maxResults: 50, maxDepth: 6)
    check(searchRes.matches.map(\.path) == ["sub/notes.txt"], "file.search matches glob and ignores symlinks")

    let grepRes = try! store.grepEntries(rootURL: tempRoot, relativePath: ".", query: "find_me_here", isRegex: false, caseInsensitive: true)
    check(grepRes.matches.count == 1 && grepRes.matches[0].path == "sub/notes.txt" && grepRes.skippedSensitiveFiles == 1, "file.grep skips binary & sensitive .env files and reports skippedSensitiveFiles")

    // 5. Trace redaction + MCP Request Admission for Wave 2 tools
    let redactedFill = ProjectWorkspaceSecurity.sanitizeTraceArguments(
        operation: "browser.fill",
        rawArgumentsJSON: "{\"ref_id\":\"e1\",\"value\":\"top-secret-form-value\"}"
    ) ?? ""
    check(!redactedFill.contains("top-secret-form-value") && redactedFill.contains("<redacted "), "sanitizeTraceArguments redacts browser.fill value")

    func toolCall(_ name: String, _ args: [String: Any]) -> Data {
        let obj: [String: Any] = [
            "jsonrpc": "2.0", "id": "w2-1", "method": "tools/call",
            "params": ["name": name, "arguments": args, "_meta": ["io.modelcontextprotocol/protocolVersion": "2026-07-28", "io.modelcontextprotocol/clientCapabilities": [String: Any]()]]
        ]
        return try! JSONSerialization.data(withJSONObject: obj)
    }

    check((try? CanonicalMCPRequestAdmission.validate(toolCall("browser.navigate", ["action": "goto", "url": "https://example.org"])).get())?.operation == .browserNavigate, "browser.navigate validates cleanly")
    check(CanonicalMCPRequestAdmission.validate(toolCall("browser.navigate", ["action": "goto"])) == .failure(.invalidArguments), "browser.navigate rejects goto missing url")
    check((try? CanonicalMCPRequestAdmission.validate(toolCall("browser.eval_js", ["expression": "1+1", "timeout_ms": 1000])).get())?.operation == .browserEvalJS, "browser.eval_js validates cleanly")
    check((try? CanonicalMCPRequestAdmission.validate(toolCall("file.edit", ["root_id": "project", "path": "a.txt", "start_line": 1, "end_line": 2, "replacement": "x"])).get())?.operation == .fileEdit, "file.edit line-range validates")
    check(CanonicalMCPRequestAdmission.validate(toolCall("file.edit", ["root_id": "project", "path": "a.txt", "old_text": "a", "new_text": "b", "start_line": 1, "end_line": 1, "replacement": "c"])) == .failure(.invalidArguments), "file.edit rejects ambiguous mixed exact + line_range")
    check((try? CanonicalMCPRequestAdmission.validate(toolCall("terminal.spawn", ["command": "echo hi", "cols": 100, "rows": 30])).get())?.operation == .terminalSpawn, "terminal.spawn validates cleanly")
    check(CanonicalMCPRequestAdmission.validate(toolCall("terminal.stdin", ["session_id": "pty-1"])) == .failure(.invalidArguments), "terminal.stdin requires data or signal")
    check((try? CanonicalMCPRequestAdmission.validate(toolCall("terminal.poll", ["session_id": "pty-1", "cursor": 0, "wait_ms": 500])).get())?.operation == .terminalPoll, "terminal.poll validates cleanly")

    // 6. Phase 3: Loopback/private/link-local browser URLs blocked by default (opt-in only) & hidden inputs flagged
    for blockedURL in [
        "http://127.0.0.1:8080/admin",
        "http://localhost:3000",
        "http://192.168.1.10/status",
        "http://169.254.169.254/latest/meta-data/",
        "http://[::1]:8000/"
    ] {
        if case .denied(let code, _) = BrowserGovernancePolicy.evaluateURL(blockedURL, allowedDomains: [], deniedDomains: []) {
            check(code == "BROWSER_PRIVATE_HOST_BLOCKED", "expected BROWSER_PRIVATE_HOST_BLOCKED for \(blockedURL)")
        } else {
            check(false, "private/loopback URL must be denied by default: \(blockedURL)")
        }
    }
    check(BrowserGovernancePolicy.evaluateURL("http://127.0.0.1:8080/app", allowedDomains: ["127.0.0.1"], deniedDomains: []).isAllowed, "explicit opt-in allows loopback host")
    check(BrowserGovernancePolicy.isSensitiveInputField(type: "hidden", name: "csrf", autocomplete: nil), "hidden input type is flagged sensitive")

    // 7. Pass 4: Deterministic search/grep sorting, continuation cursors, and skippedSensitivePaths
    do {
        let tmpRoot = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("shermanst-pass4-ux-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }

        try "alpha needle\n".write(to: tmpRoot.appendingPathComponent("c.txt"), atomically: true, encoding: .utf8)
        try "beta needle\n".write(to: tmpRoot.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try "gamma needle\n".write(to: tmpRoot.appendingPathComponent("b.txt"), atomically: true, encoding: .utf8)
        try "API_KEY=needle_secret_value\n".write(to: tmpRoot.appendingPathComponent(".env"), atomically: true, encoding: .utf8)

        let store = ProjectWorkspaceStore()
        let page1 = try store.searchEntries(rootURL: tmpRoot, relativePath: ".", pattern: "*.txt", maxResults: 2, cursor: nil)
        check(page1.matches.map(\.path) == ["a.txt", "b.txt"], "file.search page 1 is deterministically sorted")
        check(page1.nextCursor == "2" && page1.truncated, "file.search page 1 returns continuation cursor")

        let page2 = try store.searchEntries(rootURL: tmpRoot, relativePath: ".", pattern: "*.txt", maxResults: 2, cursor: page1.nextCursor)
        check(page2.matches.map(\.path) == ["c.txt"], "file.search page 2 returns remaining sorted entry")
        check(page2.nextCursor == nil && !page2.truncated, "file.search final page clears nextCursor")

        let pastEnd = try store.searchEntries(rootURL: tmpRoot, relativePath: ".", pattern: "*.txt", maxResults: 2, cursor: "99")
        check(pastEnd.matches.isEmpty && pastEnd.nextCursor == nil, "file.search past-end cursor returns empty matches")

        let grep1 = try store.grepEntries(rootURL: tmpRoot, relativePath: ".", query: "needle", maxMatches: 2, cursor: nil)
        check(grep1.matches.map(\.path) == ["a.txt", "b.txt"], "file.grep page 1 is deterministically sorted")
        check(grep1.nextCursor == "2", "file.grep page 1 returns continuation cursor")

        let grepAll = try store.grepEntries(rootURL: tmpRoot, relativePath: ".", query: "needle", maxMatches: 10, cursor: nil)
        check(grepAll.skippedSensitiveFiles == 1 && grepAll.skippedSensitivePaths == [".env"], "file.grep reports skipped sensitive filenames only")
        check(!grepAll.matches.contains { $0.linePreview.contains("needle_secret_value") }, "file.grep never leaks sensitive file contents")

        var rejectedBadCursor = false
        do {
            _ = try store.searchEntries(rootURL: tmpRoot, relativePath: ".", pattern: "*.txt", maxResults: 2, cursor: "-1")
        } catch {
            rejectedBadCursor = true
        }
        check(rejectedBadCursor, "file.search rejects negative cursor")
    } catch {
        check(false, "Pass 4 file UX checks threw unexpectedly: \(error)")
    }

    return checks
}
