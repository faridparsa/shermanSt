import Foundation

public enum TerminalEffectClass: Equatable, Sendable {
    case routine
    case contentReadRequiresClassification
    case permanentDeletion(summary: String)
    case criticalSecurityChange(setting: String)
    case uncertainDestructiveEffect(summary: String)
}

/// Conservative classifier for a deliberately small simple-command grammar.
/// It does not execute, expand, or interpret shell syntax. Any composition,
/// substitution, redirection, wrapper, or unknown command is classified as uncertain.
/// This is a policy hint only; path scope and exact deletion targets require separate
/// resolution and enforcement before an executor may act.
public enum TerminalCommandEffectClassifier {
    private static let informationalCommands: Set<String> = [
        "pwd", "whoami", "date", "uname", "id", "uptime", "true", "false", "echo", "printf"
    ]
    private static let contentReadCommands: Set<String> = [
        "cat", "head", "tail", "less", "more", "grep", "rg", "sed", "awk"
    ]
    private static let deletionCommands: Set<String> = [
        "rm", "rmdir", "unlink", "srm", "shred"
    ]

    public static func classify(_ command: String) -> TerminalEffectClass {
        guard !command.isEmpty,
              command.count <= 16_384,
              !command.contains("\0") else {
            return .uncertainDestructiveEffect(summary: "Command is empty or outside the supported size bound")
        }
        guard let tokens = tokenizeSimpleCommand(command), let executable = tokens.first else {
            return .uncertainDestructiveEffect(summary: "Command uses unsupported shell composition or expansion")
        }
        let name = URL(fileURLWithPath: executable).lastPathComponent.lowercased()
        let args = Array(tokens.dropFirst())
        if name == "sudo" || name == "doas" || name == "env" || name == "command" ||
            name == "sh" || name == "bash" || name == "zsh" {
            return .uncertainDestructiveEffect(summary: "Privilege elevation or command wrapper requires local review")
        }
        if deletionCommands.contains(name) {
            guard hasDeletionTarget(args) else {
                return .uncertainDestructiveEffect(summary: "Deletion command has no exact target")
            }
            return .permanentDeletion(summary: "Potential permanent deletion via \(name); exact targets must be resolved and previewed")
        }
        if name == "chmod" || name == "chown" {
            return .criticalSecurityChange(setting: "File access controls")
        }
        if name == "systemsetup" && args.contains("-setremotelogin") {
            return .criticalSecurityChange(setting: "Remote Login security")
        }
        if name == "fdesetup" && (args.contains("enable") || args.contains("disable")) {
            return .criticalSecurityChange(setting: "Disk encryption")
        }
        if name == "socketfilterfw" && args.contains("--setglobalstate") {
            return .criticalSecurityChange(setting: "Firewall")
        }
        if name == "defaults" && args.count >= 3 && args[0] == "write" &&
            (args[1].contains("com.apple.alf") || args[1].contains("Firewall")) {
            return .criticalSecurityChange(setting: "Firewall")
        }
        if contentReadCommands.contains(name) {
            return .contentReadRequiresClassification
        }
        if informationalCommands.contains(name) {
            guard !executable.contains("/") else {
                return .uncertainDestructiveEffect(summary: "Path-qualified executable requires local review")
            }
            return .routine
        }
        if args.isEmpty {
            return .uncertainDestructiveEffect(summary: "Command requires local effect review")
        }
        return .uncertainDestructiveEffect(summary: "Unrecognized command effect: \(name)")
    }

    /// Require at least one non-option operand before treating a deletion command
    /// as a known deletion. Respect "--" so a dash-prefixed filename can be an operand.
    private static func hasDeletionTarget(_ arguments: [String]) -> Bool {
        var optionsEnded = false
        for argument in arguments where !argument.isEmpty {
            if optionsEnded { return true }
            if argument == "--" {
                optionsEnded = true
            } else if !argument.hasPrefix("-") {
                return true
            }
        }
        return false
    }

    /// Minimal lexer for plain commands and quoted arguments. It rejects all shell
    /// operators and expansion characters instead of trying to emulate zsh semantics.
    private static func tokenizeSimpleCommand(_ input: String) -> [String]? {
        var tokens: [String] = []
        var current = ""
        var quote: Character?
        var tokenStarted = false
        let forbiddenScalars: Set<UInt32> = [10, 13, 33, 36, 38, 40, 41, 42, 59, 60, 62, 63, 91, 93, 92, 96, 123, 124, 125]
        for character in input {
            if let activeQuote = quote {
                if character == activeQuote {
                    quote = nil
                } else {
                    if activeQuote == "\"",
                       let scalar = character.unicodeScalars.first?.value,
                       [36, 92, 96].contains(scalar) {
                        return nil
                    }
                    current.append(character)
                }
                continue
            }
            if character == "'" || character == "\"" {
                quote = character
                tokenStarted = true
                continue
            }
            if let scalar = character.unicodeScalars.first?.value, forbiddenScalars.contains(scalar) {
                return nil
            }
            if character.isWhitespace {
                if tokenStarted {
                    tokens.append(current)
                    current = ""
                    tokenStarted = false
                }
            } else {
                current.append(character)
                tokenStarted = true
            }
        }
        guard quote == nil else { return nil }
        if tokenStarted { tokens.append(current) }
        return tokens.isEmpty ? nil : tokens
    }
}

public extension ValidatedRemoteRequest {
    /// Locally derived command effect for terminal requests; nil for every other operation.
    /// Remote envelope fields cannot override this classification.
    var terminalEffectClass: TerminalEffectClass? {
        guard case let .terminalRun(command, _, _) = payload else { return nil }
        return TerminalCommandEffectClassifier.classify(command)
    }
}

public extension TerminalEffectClass {
    /// Maps a completed command-effect classification to the shared policy vocabulary.
    /// Content reads intentionally return nil until sensitive-data classification resolves them.
    var operationIntent: OperationIntent? {
        switch self {
        case .routine:
            return .routine
        case .contentReadRequiresClassification:
            return nil
        case .permanentDeletion:
            return .permanentDelete
        case let .criticalSecurityChange(setting):
            return .criticalSecuritySettingChange(setting: setting)
        case let .uncertainDestructiveEffect(summary):
            return .uncertainDestructiveEffect(summary: summary)
        }
    }
}
