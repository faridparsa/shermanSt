import Foundation
import ShermanStCore

func runAdminCLIProtocolChecks() -> Int {
    var passed = 0
    func check(_ condition: Bool, _ message: String) {
        require(condition, message)
        passed += 1
    }

    // 1. Exit code constants and risk class enum coverage.
    check(AdminCLIExitCode.ok.rawValue == 0, "ok exit code is 0")
    check(AdminCLIExitCode.error.rawValue == 1, "error exit code is 1")
    check(AdminCLIExitCode.denied.rawValue == 2, "denied exit code is 2")
    check(AdminCLIExitCode.confirmationRequired.rawValue == 3, "confirmationRequired exit code is 3")
    check(AdminCommandRiskClass.allCases.count == 4, "4 admin command risk classes defined")

    // 2. Round-trip request/response encode & decode with bounded newline framing.
    let request = AdminCLIRequest(
        requestID: "req-admin-001",
        command: .configSet,
        arguments: ["key": "theme.preset", "value": "obsidian_spatial"],
        callerPID: 4242,
        jsonOutput: true
    )
    let encodedReq = try! AdminCLIFrameCodec.encodeRequestLine(request)
    check(encodedReq.last == 0x0A, "request frame is newline-delimited")
    let decodedReq = try! AdminCLIFrameCodec.decodeRequestLine(encodedReq)
    check(decodedReq == request, "AdminCLIRequest round-trips cleanly")

    let response = AdminCLIResponse(
        requestID: request.requestID,
        exitCode: .ok,
        riskClass: .cosmeticWrite,
        message: "Updated theme.preset",
        jsonPayload: "{\"updated\":true}"
    )
    let encodedResp = try! AdminCLIFrameCodec.encodeResponseLine(response)
    check(encodedResp.last == 0x0A, "response frame is newline-delimited")
    let decodedResp = try! AdminCLIFrameCodec.decodeResponseLine(encodedResp)
    check(decodedResp == response, "AdminCLIResponse round-trips cleanly")

    // 3. Bounded frame rejection & validation.
    let oversized = Data(repeating: 0x41, count: AdminCLIProtocol.maximumFrameBytes + 1)
    do {
        _ = try AdminCLIFrameCodec.decodeRequestLine(oversized)
        check(false, "oversized request must be rejected")
    } catch let error as AdminCLIProtocolError {
        if case .messageTooLarge = error {
            passed += 1
        } else {
            check(false, "expected messageTooLarge, got \(error)")
        }
    } catch {
        check(false, "unexpected error: \(error)")
    }

    do {
        _ = try AdminCLIFrameCodec.decodeRequestLine(Data("\n".utf8))
        check(false, "empty line must fail closed")
    } catch let error as AdminCLIProtocolError {
        check(error == .emptyMessage, "empty frame fails closed with emptyMessage")
    } catch {
        check(false, "unexpected error: \(error)")
    }

    let badSchema = Data("{\"schemaVersion\":99,\"requestID\":\"r1\",\"command\":\"status\",\"arguments\":{},\"callerPID\":1,\"jsonOutput\":false}\n".utf8)
    do {
        _ = try AdminCLIFrameCodec.decodeRequestLine(badSchema)
        check(false, "unsupported schemaVersion must fail closed")
    } catch let error as AdminCLIProtocolError {
        check(error == .unsupportedSchemaVersion(99), "unsupported schemaVersion rejected")
    } catch {
        check(false, "unexpected error: \(error)")
    }

    let unknownCommandFrame = Data("{\"schemaVersion\":1,\"requestID\":\"r2\",\"command\":\"grant.everything\",\"arguments\":{},\"callerPID\":1,\"jsonOutput\":false}\n".utf8)
    do {
        _ = try AdminCLIFrameCodec.decodeRequestLine(unknownCommandFrame)
        check(false, "unknown command in frame must fail decoding")
    } catch {
        passed += 1
    }

    // 4. Risk classification across all 13 commands.
    check(AdminCLIRiskClassifier.classify(command: .status) == .success(.readOnly), "status -> readOnly")
    check(AdminCLIRiskClassifier.classify(command: .pause) == .success(.tighten), "pause -> tighten")
    check(AdminCLIRiskClassifier.classify(command: .stop) == .success(.tighten), "stop -> tighten")
    check(AdminCLIRiskClassifier.classify(command: .configGet, arguments: ["key": "theme.preset"]) == .success(.readOnly), "config.get -> readOnly")
    check(AdminCLIRiskClassifier.classify(command: .configSet, arguments: ["key": "theme.preset", "value": "emerald_ops"]) == .success(.cosmeticWrite), "safe config.set -> cosmeticWrite")
    check(AdminCLIRiskClassifier.classify(command: .configSet, arguments: ["key": "atmosphere.waveSpeed", "value": "1.2"]) == .success(.cosmeticWrite), "atmosphere config.set -> cosmeticWrite")
    check(AdminCLIRiskClassifier.classify(command: .configSet, arguments: ["key": "gui.sessionDurationSeconds", "value": "600"]) == .success(.privilegeWrite), "privileged config.set -> privilegeWrite")
    check(AdminCLIRiskClassifier.classify(command: .configSet, arguments: ["key": "apps.allowedBundleIdentifiers", "value": "[]"]) == .success(.privilegeWrite), "app allowlist config.set -> privilegeWrite")
    check(AdminCLIRiskClassifier.classify(command: .configExport, arguments: ["mode": "preset"]) == .success(.cosmeticWrite), "config.export -> cosmeticWrite")
    check(AdminCLIRiskClassifier.classify(command: .configImport, arguments: ["path": "/tmp/a.ssconfig", "strategy": "merge"], importHasPrivilegeExpansions: nil) == .success(.privilegeWrite), "config.import defaults conservatively to privilegeWrite")
    check(AdminCLIRiskClassifier.classify(command: .configImport, arguments: ["path": "/tmp/a.ssconfig", "strategy": "merge"], importHasPrivilegeExpansions: false) == .success(.cosmeticWrite), "cosmetic-only config.import -> cosmeticWrite")
    check(AdminCLIRiskClassifier.classify(command: .configImport, arguments: ["path": "/tmp/a.ssconfig", "strategy": "replace"], importHasPrivilegeExpansions: true) == .success(.privilegeWrite), "privilege-expanding config.import -> privilegeWrite")
    check(AdminCLIRiskClassifier.classify(command: .profileList) == .success(.readOnly), "profile.list -> readOnly")
    check(AdminCLIRiskClassifier.classify(command: .profileShow, arguments: ["scope": "generic:default::local-mac"]) == .success(.readOnly), "profile.show -> readOnly")
    check(AdminCLIRiskClassifier.classify(command: .profileDiff, arguments: ["a_scope": "s1", "b_scope": "s2"]) == .success(.readOnly), "profile.diff -> readOnly")
    check(AdminCLIRiskClassifier.classify(command: .targetList) == .success(.readOnly), "target.list -> readOnly")
    check(AdminCLIRiskClassifier.classify(command: .runList) == .success(.readOnly), "run.list -> readOnly")
    check(AdminCLIRiskClassifier.classify(command: .runExportAudit, arguments: ["run_id": "run-123"]) == .success(.readOnly), "run.export-audit -> readOnly")

    // 5. Fail-closed checks on malformed args, secret keys, unknown commands, and path traversal.
    check(AdminCLIRiskClassifier.classify(rawCommand: "shell.exec") == .failure(.unknownCommand("shell.exec")), "unknown raw command rejected")
    check(AdminCLIRiskClassifier.classify(command: .configGet, arguments: [:]) == .failure(.invalidArguments("config.get requires a non-empty 'key'.")), "config.get requires key")
    check(AdminCLIRiskClassifier.classify(command: .configGet, arguments: ["key": "tunnel.secret"]) == .failure(.forbiddenKey("tunnel.secret")), "config.get rejects secret key")
    check(AdminCLIRiskClassifier.classify(command: .configSet, arguments: ["key": "requireBiometricApproval", "value": "false"]) == .failure(.forbiddenKey("requireBiometricApproval")), "config.set rejects biometric toggle")
    check(AdminCLIRiskClassifier.classify(command: .configSet, arguments: ["key": "unknown.customKey", "value": "1"]) == .failure(.unknownConfigKey("unknown.customKey")), "config.set fails closed on unknown key")
    check(AdminCLIRiskClassifier.classify(command: .configExport, arguments: ["mode": "unsafe"]) == .failure(.invalidArguments("config.export mode must be 'personal' or 'preset'.")), "config.export validates mode")
    check(AdminCLIRiskClassifier.classify(command: .configImport, arguments: ["path": "/tmp/../etc/passwd"]) == .failure(.invalidArguments("config.import path is invalid.")), "config.import rejects '..' path components")
    check(AdminCLIRiskClassifier.classify(command: .runExportAudit, arguments: [:]) == .failure(.invalidArguments("run.export-audit requires a non-empty 'run_id'.")), "run.export-audit requires run_id")

    // 6. CLI argument parser checks across all subcommands and flags.
    if case .success(let helpInv) = AdminCLIArgumentParser.parse(["--help"]) {
        check(helpInv.showHelp, "--help returns showHelp")
    } else {
        check(false, "--help should parse")
    }
    if case .success(let statusInv) = AdminCLIArgumentParser.parse(["--json", "--socket", "/tmp/dev.sock", "status"]) {
        check(statusInv.jsonOutput && statusInv.socketPathOverride == "/tmp/dev.sock" && statusInv.command == .status, "status + global flags parse cleanly")
    } else {
        check(false, "status should parse")
    }
    if case .success(let exportInv) = AdminCLIArgumentParser.parse(["config", "export", "--mode", "preset", "--encrypt", "--passphrase-stdin", "/tmp/out.ssconfig.enc"]) {
        check(
            exportInv.command == .configExport &&
            exportInv.encryptExport &&
            exportInv.passphraseFromStdin &&
            exportInv.arguments["mode"] == "preset" &&
            exportInv.arguments["output_path"] == "/tmp/out.ssconfig.enc",
            "config export flags parse cleanly"
        )
    } else {
        check(false, "config export should parse")
    }
    if case .success(let importInv) = AdminCLIArgumentParser.parse(["config", "import", "--replace", "/tmp/in.ssconfig"]) {
        check(importInv.command == .configImport && importInv.arguments["strategy"] == "replace" && importInv.arguments["path"] == "/tmp/in.ssconfig", "config import --replace parses cleanly")
    } else {
        check(false, "config import should parse")
    }
    if case .success(let diffInv) = AdminCLIArgumentParser.parse(["profile", "diff", "a|b", "c|d"]) {
        check(diffInv.command == .profileDiff && diffInv.arguments["a_scope"] == "a|b" && diffInv.arguments["b_scope"] == "c|d", "profile diff parses cleanly")
    } else {
        check(false, "profile diff should parse")
    }
    if case .success(let auditInv) = AdminCLIArgumentParser.parse(["run", "export-audit", "run-001", "--output", "/tmp/audit.zip"]) {
        check(auditInv.command == .runExportAudit && auditInv.arguments["run_id"] == "run-001" && auditInv.arguments["output_path"] == "/tmp/audit.zip", "run export-audit parses cleanly")
    } else {
        check(false, "run export-audit should parse")
    }
    if case .failure = AdminCLIArgumentParser.parse(["config", "import", "--merge", "--replace", "/tmp/a.ssconfig"]) {
        passed += 1
    } else {
        check(false, "conflicting --merge --replace must fail")
    }
    if case .failure = AdminCLIArgumentParser.parse(["config", "export", "--mode", "bad", "/tmp/a.ssconfig"]) {
        passed += 1
    } else {
        check(false, "invalid export mode must fail")
    }

    return passed
}
