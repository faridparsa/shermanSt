import Foundation
import ShermanStCore

func runTerminalClassifierChecks() -> Int {
    var checks = 0
    func check(_ condition: Bool, _ message: String) {
        require(condition, message)
        checks += 1
    }

    let requestData = Data(#"{"version":1,"request_id":"123e4567-e89b-12d3-a456-426614174000","connection_generation":7,"issued_at":1799999990,"expires_at":1800000100,"operation":"terminal.run","payload":{"command":"rm -rf Documents/archive"}}"#.utf8)
    if case let .success(request) = RemoteRequestDecoder.decode(requestData, expectedConnectionGeneration: 7, now: Date(timeIntervalSince1970: 1_800_000_000)) {
        check(request.terminalEffectClass == .permanentDeletion(summary: "Potential permanent deletion via rm; exact targets must be resolved and previewed"),
              "validated terminal request receives locally derived command classification")
    } else { check(false, "typed terminal request is accepted for local effect classification") }
    check(TerminalCommandEffectClassifier.classify("pwd") == .routine,
          "DEL-007: allowlisted informational command is routine")
    check(TerminalCommandEffectClassifier.classify("pwd").operationIntent == .routine,
          "routine terminal class maps to shared policy intent")
    check(TerminalCommandEffectClassifier.classify("cat file.txt").operationIntent == nil,
          "content read cannot enter policy before sensitive-data classification")
    check(TerminalCommandEffectClassifier.classify("rm file.txt").operationIntent == .permanentDelete,
          "known deletion maps to shared permanent-delete gate")
    check(TerminalCommandEffectClassifier.classify("chmod 600 file.txt").operationIntent == .criticalSecuritySettingChange(setting: "File access controls"),
          "critical terminal setting maps to shared security gate")
    check(TerminalCommandEffectClassifier.classify("mystery-command arg").operationIntent == .uncertainDestructiveEffect(summary: "Unrecognized command effect: mystery-command"),
          "unknown command maps to shared uncertain-effect gate")
    check(TerminalCommandEffectClassifier.classify("echo \"hello world\"") == .routine,
          "quoted literal arguments are supported for informational commands")
    check(TerminalCommandEffectClassifier.classify("printf ok") == .routine,
          "printf is a routine informational command")
    check(TerminalCommandEffectClassifier.classify("./pwd") ==
          .uncertainDestructiveEffect(summary: "Path-qualified executable requires local review"),
          "relative path to a routine command cannot bypass executable provenance review")
    check(TerminalCommandEffectClassifier.classify("/tmp/echo hello") ==
          .uncertainDestructiveEffect(summary: "Path-qualified executable requires local review"),
          "absolute path to an untrusted routine-name executable cannot be presumed harmless")
    check(TerminalCommandEffectClassifier.classify("cat Documents/notes.txt") == .contentReadRequiresClassification,
          "content-reading commands require sensitive-data classification")
    check(TerminalCommandEffectClassifier.classify("rm -rf Documents/archive") ==
          .permanentDeletion(summary: "Potential permanent deletion via rm; exact targets must be resolved and previewed"),
          "known rm command is routed to permanent-deletion approval")
    check(TerminalCommandEffectClassifier.classify("rm") ==
          .uncertainDestructiveEffect(summary: "Deletion command has no exact target"),
          "deletion command without target fails closed")
    check(TerminalCommandEffectClassifier.classify("rm -rf") ==
          .uncertainDestructiveEffect(summary: "Deletion command has no exact target"),
          "deletion command with options but no operand fails closed")
    check(TerminalCommandEffectClassifier.classify("rm \"\"") ==
          .uncertainDestructiveEffect(summary: "Deletion command has no exact target"),
          "empty quoted deletion operand is not treated as a target")
    check(TerminalCommandEffectClassifier.classify("rm -- -f") ==
          .permanentDeletion(summary: "Potential permanent deletion via rm; exact targets must be resolved and previewed"),
          "option terminator allows a dash-prefixed deletion operand")
    check(TerminalCommandEffectClassifier.classify("unlink Documents/item") ==
          .permanentDeletion(summary: "Potential permanent deletion via unlink; exact targets must be resolved and previewed"),
          "unlink is treated as permanent deletion")
    check(TerminalCommandEffectClassifier.classify("chmod 600 file") ==
          .criticalSecurityChange(setting: "File access controls"),
          "file permission changes are critical access-control changes")
    check(TerminalCommandEffectClassifier.classify("systemsetup -setremotelogin on") ==
          .criticalSecurityChange(setting: "Remote Login security"),
          "remote-login security change is identified")
    check(TerminalCommandEffectClassifier.classify("fdesetup disable") ==
          .criticalSecurityChange(setting: "Disk encryption"),
          "encryption change is identified")
    check(TerminalCommandEffectClassifier.classify("socketfilterfw --setglobalstate off") ==
          .criticalSecurityChange(setting: "Firewall"),
          "firewall change is identified")
    check(TerminalCommandEffectClassifier.classify("defaults write com.apple.alf globalstate -int 0") ==
          .criticalSecurityChange(setting: "Firewall"),
          "known firewall preference change is identified")
    check(TerminalCommandEffectClassifier.classify("sudo rm file") ==
          .uncertainDestructiveEffect(summary: "Privilege elevation or command wrapper requires local review"),
          "elevation is never treated as routine")
    check(TerminalCommandEffectClassifier.classify("git status") ==
          .uncertainDestructiveEffect(summary: "Unrecognized command effect: git"),
          "unrecognized command is not presumed harmless")
    check(TerminalCommandEffectClassifier.classify("pwd && rm file") ==
          .uncertainDestructiveEffect(summary: "Command uses unsupported shell composition or expansion"),
          "compound shell command is not parsed as routine")
    check(TerminalCommandEffectClassifier.classify("echo $(rm file)") ==
          .uncertainDestructiveEffect(summary: "Command uses unsupported shell composition or expansion"),
          "command substitution is rejected")
    check(TerminalCommandEffectClassifier.classify("echo \"$(rm file)\"") ==
          .uncertainDestructiveEffect(summary: "Command uses unsupported shell composition or expansion"),
          "double-quoted command substitution is rejected")
    check(TerminalCommandEffectClassifier.classify("echo 'literal; text'") == .routine,
          "single-quoted shell metacharacters remain literal")
    check(TerminalCommandEffectClassifier.classify("echo \"unterminated") ==
          .uncertainDestructiveEffect(summary: "Command uses unsupported shell composition or expansion"),
          "unterminated quote fails closed")
    check(TerminalCommandEffectClassifier.classify("x" + String(repeating: "a", count: 16_384)) ==
          .uncertainDestructiveEffect(summary: "Command is empty or outside the supported size bound"),
          "oversized command fails closed")
    check(TerminalCommandEffectClassifier.classify("awk '{print $1}' secrets.txt") != .contentReadRequiresClassification,
          "awk is not treated as a safe content-read command")
    check(TerminalCommandEffectClassifier.classify("sed -n '1p' secrets.txt") != .contentReadRequiresClassification,
          "sed is not treated as a safe content-read command")

    return checks
}
