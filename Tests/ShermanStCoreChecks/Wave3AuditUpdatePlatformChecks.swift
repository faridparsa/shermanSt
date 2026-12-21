import Foundation
import ShermanStCore

func runWave3AuditUpdatePlatformChecks() -> Int {
    var checks = 0
    func check(_ condition: Bool, _ label: String) {
        if condition {
            checks += 1
        } else {
            fputs("FAIL (Wave3Checks): \(label)\n", stderr)
            exit(1)
        }
    }

    // 1. ShermanStMCPCatalog completeness: 62 active governed tools, file.permanent_delete excluded
    let toolNames = ShermanStMCPCatalog.v1ToolDefinitions.compactMap { $0["name"] as? String }
    let expectedWave3 = [
        "macos.applescript",
        "windows.registry_read",
        "session.record_start",
        "session.record_stop",
        "target.forward_port",
        "target.list_forwards",
        "target.close_forward"
    ]
    check(toolNames.count == 62 && Set(toolNames).count == 62, "ShermanStMCPCatalog exposes 62 unique governed tools")
    check(expectedWave3.allSatisfy { toolNames.contains($0) }, "All 7 Wave 3 tools registered in catalog")
    check(!toolNames.contains("file.permanent_delete"), "file.permanent_delete remains permanently excluded")

    // 2. SemanticVersion ordering & GitHub Releases parser
    let v121 = SemanticVersion(parsing: "v1.2.1")
    let v130Beta = SemanticVersion(parsing: "1.3.0-beta1")
    let v130 = SemanticVersion(parsing: "1.3.0")
    check(v121 != nil && v130Beta != nil && v130 != nil, "SemanticVersion parses standard and prerelease versions")
    if let v121, let v130Beta, let v130 {
        check(v130 > v130Beta && v130Beta > v121, "SemanticVersion orders 1.3.0 > 1.3.0-beta1 > 1.2.1")
    }
    check(SemanticVersion(parsing: "invalid") == nil, "SemanticVersion rejects malformed version strings")

    let sampleSHA = String(repeating: "a", count: 64)
    let releaseJSON: [String: Any] = [
        "tag_name": "v1.4.0",
        "name": "Sherman St 1.4.0",
        "body": "## Highlights\nSHA256: \(sampleSHA)",
        "html_url": "https://example.invalid/releases/v1.4.0",
        "published_at": "2026-12-20T12:00:00Z",
        "prerelease": false,
        "assets": [
            [
                "name": "ShermanSt-1.4.0.dmg",
                "browser_download_url": "https://example.invalid/ShermanSt-1.4.0.dmg",
                "size": 12_345_678,
                "digest": "sha256:\(sampleSHA)"
            ]
        ]
    ]
    let releaseData = try! JSONSerialization.data(withJSONObject: releaseJSON)
    let parsedRelease = try? ReleaseUpdateEvaluator.parseReleaseJSON(releaseData)
    check(parsedRelease?.expectedSHA256 == sampleSHA && parsedRelease?.assets.count == 1, "ReleaseUpdateEvaluator extracts DMG asset and SHA-256 digest")
    if let parsedRelease {
        let evalUpgrade = ReleaseUpdateEvaluator.evaluateUpdate(currentVersionString: "1.3.0", latestRelease: parsedRelease)
        let evalCurrent = ReleaseUpdateEvaluator.evaluateUpdate(currentVersionString: "1.4.0", latestRelease: parsedRelease)
        check(evalUpgrade.status == .updateAvailable, "Detects available update when latest > current")
        check(evalCurrent.status == .upToDate, "Reports upToDate when current == latest")
    }

    // 3. WindowsRegistryGuardrail
    check(WindowsRegistryGuardrail.isBlockedKeyPath(hive: .hklm, subkey: "SAM"), "Blocks HKLM\\SAM")
    check(WindowsRegistryGuardrail.isBlockedKeyPath(hive: .hklm, subkey: "sam\\Domains\\Account"), "Blocks HKLM\\SAM subtree case-insensitively")
    check(WindowsRegistryGuardrail.isBlockedKeyPath(hive: .hklm, subkey: "SECURITY/Policy"), "Blocks HKLM\\SECURITY subtree with forward slash")
    check(!WindowsRegistryGuardrail.isBlockedKeyPath(hive: .hklm, subkey: "SOFTWARE\\Microsoft\\Windows\\CurrentVersion"), "Allows routine HKLM\\SOFTWARE path")
    check(!WindowsRegistryGuardrail.isValidSubkey("SOFTWARE;whoami"), "Rejects shell metacharacters in registry subkey")

    // 4. ScopedPortForwardValidator & AgentVMRoutingPolicy
    check(ScopedPortForwardValidator.isStrictlyLoopbackBindSpec("127.0.0.1:8080:localhost:80"), "Accepts strict loopback bind spec")
    check(!ScopedPortForwardValidator.isStrictlyLoopbackBindSpec("0.0.0.0:8080:localhost:80"), "Rejects wildcard 0.0.0.0 bind spec")
    check(ScopedPortForwardValidator.isValidLocalBindPort(0) && ScopedPortForwardValidator.isValidLocalBindPort(8080) && !ScopedPortForwardValidator.isValidLocalBindPort(80), "Validates ephemeral or unprivileged >=1024 local port")
    check(ScopedPortForwardValidator.isValidRemoteHost("127.0.0.1") && !ScopedPortForwardValidator.isValidRemoteHost("bad host;rm"), "Validates remote host safely")
    check(AgentVMRoutingPolicy.vmForwardedOperations.contains(.windowsRegistryRead) && AgentVMRoutingPolicy.remoteSSHForwardedOperations.contains(.windowsRegistryRead), "windows.registry_read routes to VM/SSH targets")
    check(!AgentVMRoutingPolicy.remoteSSHForwardedOperations.contains(.macosApplescript) && !AgentVMRoutingPolicy.vmForwardedOperations.contains(.macosApplescript), "macos.applescript stays host-scoped")
    check(!AgentVMRoutingPolicy.remoteSSHForwardedOperations.contains(.targetForwardPort), "target.forward_port runs on host SSH driver")

    // 5. CanonicalMCPRequestAdmission validation for all 7 Wave 3 tools
    func mcpCall(_ id: Int, _ tool: String, _ args: [String: Any]) -> Data {
        try! JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0",
            "id": id,
            "method": "tools/call",
            "params": [
                "_meta": [
                    "io.modelcontextprotocol/protocolVersion": "2026-07-28",
                    "io.modelcontextprotocol/clientCapabilities": [String: Any]()
                ],
                "name": tool,
                "arguments": args
            ]
        ])
    }
    check((try? CanonicalMCPRequestAdmission.validate(mcpCall(1, "macos.applescript", ["script": "return 1", "language": "AppleScript"])).get()) != nil, "Admits valid macos.applescript request")
    check((try? CanonicalMCPRequestAdmission.validate(mcpCall(2, "macos.applescript", ["script": "return 1", "language": "Python"])).get()) == nil, "Rejects unsupported osascript language")
    check((try? CanonicalMCPRequestAdmission.validate(mcpCall(3, "windows.registry_read", ["hive": "HKLM", "subkey": "SOFTWARE\\Test"])).get()) != nil, "Admits valid windows.registry_read")
    check((try? CanonicalMCPRequestAdmission.validate(mcpCall(4, "windows.registry_read", ["hive": "BADHIVE", "subkey": "SOFTWARE"])).get()) == nil, "Rejects invalid registry hive")
    check((try? CanonicalMCPRequestAdmission.validate(mcpCall(5, "session.record_start", ["include_audio": false, "max_duration_seconds": 120])).get()) != nil, "Admits valid session.record_start")
    check((try? CanonicalMCPRequestAdmission.validate(mcpCall(6, "session.record_stop", [:])).get()) != nil, "Admits valid session.record_stop")
    check((try? CanonicalMCPRequestAdmission.validate(mcpCall(7, "target.forward_port", ["local_port": 0, "remote_port": 5432])).get()) != nil, "Admits valid target.forward_port")
    check((try? CanonicalMCPRequestAdmission.validate(mcpCall(8, "target.forward_port", ["local_port": 80, "remote_port": 5432])).get()) == nil, "Rejects privileged local_port < 1024 on target.forward_port")
    check((try? CanonicalMCPRequestAdmission.validate(mcpCall(9, "target.list_forwards", [:])).get()) != nil, "Admits valid target.list_forwards")
    check((try? CanonicalMCPRequestAdmission.validate(mcpCall(10, "target.close_forward", ["forward_id": "fwd-abc"])).get()) != nil, "Admits valid target.close_forward")
    check((try? CanonicalMCPRequestAdmission.validate(mcpCall(11, "target.close_forward", [:])).get()) == nil, "Rejects empty target.close_forward")

    // 6. RunAuditHTMLRenderer XSS-safe escaping, offline self-containment & sanitized script redaction
    let project = ShermanProject(slug: "demo-proj", name: "Demo <Project>")
    let run = ShermanRun(
        folderName: "2026-12-20_demo",
        projectID: project.id,
        title: "Audit <script>alert(1)</script>",
        mode: .hostMac,
        prompt: "Inspect safely",
        resultSummary: "All checks green"
    )
    let traceStep = SanitizedTraceStep(
        id: "step-1",
        timestamp: Date(),
        operation: "macos.applescript",
        targetSummary: "Finder",
        transport: "Local MCP",
        mode: .hostMac,
        status: "succeeded",
        durationMs: 42.0,
        sanitizedArguments: "{\"script\": \"secret password text\"}",
        clickPointX: 320,
        clickPointY: 240
    )
    check(traceStep.sanitizedArguments?.contains("<redacted ") == true && traceStep.sanitizedArguments?.contains("secret password") == false, "ProjectWorkspaceSecurity redacts macos.applescript script body")

    let html = RunAuditHTMLRenderer.render(
        project: project,
        run: run,
        steps: [traceStep],
        screenshots: [AuditBundleMediaItem(relativePath: "screenshots/001.png", displayName: "001.png", category: "screenshot", byteSize: 512, sha256: sampleSHA)],
        artifacts: [],
        terminalLogs: [],
        recordings: [],
        approvals: [AuditBundleApprovalSummary(timestamp: Date(), summary: "Approved step", outcome: "succeeded", scopeLabel: "Claude -> This Mac")],
        terminalPreviewText: "$ echo ok"
    )
    check(html.contains("&lt;script&gt;alert(1)&lt;/script&gt;") && !html.contains("<script>alert(1)"), "RunAuditHTMLRenderer escapes HTML/script injections")
    check(html.contains("<!DOCTYPE html>") && html.contains("<circle cx=\"320\" cy=\"240\"") && !html.contains("https://") && !html.contains("http://"), "RunAuditHTMLRenderer produces self-contained offline HTML + SVG reticles")

    return checks
}
