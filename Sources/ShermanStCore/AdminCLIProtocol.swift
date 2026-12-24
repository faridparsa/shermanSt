import Foundation

// MARK: - Admin CLI Risk & Exit Codes

public enum AdminCommandRiskClass: String, Codable, CaseIterable, Equatable, Sendable {
    case readOnly
    case tighten
    case cosmeticWrite
    case privilegeWrite
}

public enum AdminCLIExitCode: Int32, Codable, CaseIterable, Equatable, Sendable {
    case ok = 0
    case error = 1
    case denied = 2
    case confirmationRequired = 3
}

public enum AdminCLICommand: String, Codable, CaseIterable, Equatable, Sendable {
    case status
    case pause
    case stop
    case configGet = "config.get"
    case configSet = "config.set"
    case configExport = "config.export"
    case configImport = "config.import"
    case profileList = "profile.list"
    case profileShow = "profile.show"
    case profileDiff = "profile.diff"
    case targetList = "target.list"
    case runList = "run.list"
    case runExportAudit = "run.export-audit"
}

public enum AdminCLIProtocolError: Error, Equatable, Sendable, CustomStringConvertible {
    case messageTooLarge(actualBytes: Int, maximumBytes: Int)
    case emptyMessage
    case invalidUTF8
    case unsupportedSchemaVersion(Int)
    case decodingFailed(String)
    case encodingFailed(String)
    case unknownCommand(String)
    case invalidArguments(String)
    case forbiddenKey(String)
    case unknownConfigKey(String)

    public var description: String {
        switch self {
        case let .messageTooLarge(actualBytes, maximumBytes):
            return "Admin CLI message exceeds maximum size (\(actualBytes) > \(maximumBytes) bytes)."
        case .emptyMessage:
            return "Admin CLI message must not be empty."
        case .invalidUTF8:
            return "Admin CLI message is not valid UTF-8."
        case let .unsupportedSchemaVersion(version):
            return "Unsupported Admin CLI schema version: \(version)."
        case let .decodingFailed(reason):
            return "Failed to decode Admin CLI message: \(reason)"
        case let .encodingFailed(reason):
            return "Failed to encode Admin CLI message: \(reason)"
        case let .unknownCommand(raw):
            return "Unknown Admin CLI command: \(raw)"
        case let .invalidArguments(reason):
            return "Invalid Admin CLI arguments: \(reason)"
        case let .forbiddenKey(key):
            return "Key '\(key)' cannot be read or modified via Admin CLI."
        case let .unknownConfigKey(key):
            return "Unknown or unsupported configuration key '\(key)'."
        }
    }
}

// MARK: - Protocol Envelopes

public struct AdminCLIRequest: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let requestID: String
    public let command: AdminCLICommand
    public let arguments: [String: String]
    public let callerPID: Int32
    public let jsonOutput: Bool

    public init(
        schemaVersion: Int = AdminCLIProtocol.currentSchemaVersion,
        requestID: String = UUID().uuidString.lowercased(),
        command: AdminCLICommand,
        arguments: [String: String] = [:],
        callerPID: Int32 = 0,
        jsonOutput: Bool = false
    ) {
        self.schemaVersion = schemaVersion
        self.requestID = requestID
        self.command = command
        self.arguments = arguments
        self.callerPID = callerPID
        self.jsonOutput = jsonOutput
    }
}

public struct AdminCLIResponse: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let requestID: String
    public let exitCode: AdminCLIExitCode
    public let riskClass: AdminCommandRiskClass
    public let message: String
    public let jsonPayload: String?

    public init(
        schemaVersion: Int = AdminCLIProtocol.currentSchemaVersion,
        requestID: String,
        exitCode: AdminCLIExitCode,
        riskClass: AdminCommandRiskClass,
        message: String,
        jsonPayload: String? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.requestID = requestID
        self.exitCode = exitCode
        self.riskClass = riskClass
        self.message = message
        self.jsonPayload = jsonPayload
    }
}

// MARK: - Constants & Bounded Newline Framing

public enum AdminCLIProtocol {
    public static let currentSchemaVersion = 1
    public static let maximumFrameBytes = 1_048_576
    public static let socketFileName = "admin-cli.sock"
    public static let adminSocketEnvironmentKey = "SHERMANST_ADMIN_SOCKET"
    public static let localMCPSocketEnvironmentKey = "SHERMANST_LOCAL_MCP_SOCKET"
}

public enum AdminCLIFrameCodec {
    public static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    public static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    public static func encodeRequestLine(_ request: AdminCLIRequest) throws -> Data {
        try encodeLine(request)
    }

    public static func encodeResponseLine(_ response: AdminCLIResponse) throws -> Data {
        try encodeLine(response)
    }

    public static func decodeRequestLine(_ data: Data) throws -> AdminCLIRequest {
        let trimmed = try validateAndStripLine(data)
        let request: AdminCLIRequest
        do {
            request = try makeDecoder().decode(AdminCLIRequest.self, from: trimmed)
        } catch {
            throw AdminCLIProtocolError.decodingFailed(error.localizedDescription)
        }
        guard request.schemaVersion == AdminCLIProtocol.currentSchemaVersion else {
            throw AdminCLIProtocolError.unsupportedSchemaVersion(request.schemaVersion)
        }
        guard !request.requestID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AdminCLIProtocolError.invalidArguments("requestID must not be empty.")
        }
        return request
    }

    public static func decodeResponseLine(_ data: Data) throws -> AdminCLIResponse {
        let trimmed = try validateAndStripLine(data)
        let response: AdminCLIResponse
        do {
            response = try makeDecoder().decode(AdminCLIResponse.self, from: trimmed)
        } catch {
            throw AdminCLIProtocolError.decodingFailed(error.localizedDescription)
        }
        guard response.schemaVersion == AdminCLIProtocol.currentSchemaVersion else {
            throw AdminCLIProtocolError.unsupportedSchemaVersion(response.schemaVersion)
        }
        return response
    }

    private static func encodeLine<T: Encodable>(_ value: T) throws -> Data {
        var encoded: Data
        do {
            encoded = try makeEncoder().encode(value)
        } catch {
            throw AdminCLIProtocolError.encodingFailed(error.localizedDescription)
        }
        encoded.append(0x0A)
        guard encoded.count <= AdminCLIProtocol.maximumFrameBytes else {
            throw AdminCLIProtocolError.messageTooLarge(
                actualBytes: encoded.count,
                maximumBytes: AdminCLIProtocol.maximumFrameBytes
            )
        }
        return encoded
    }

    private static func validateAndStripLine(_ data: Data) throws -> Data {
        guard data.count <= AdminCLIProtocol.maximumFrameBytes else {
            throw AdminCLIProtocolError.messageTooLarge(
                actualBytes: data.count,
                maximumBytes: AdminCLIProtocol.maximumFrameBytes
            )
        }
        var stripped = data
        while let last = stripped.last, last == 0x0A || last == 0x0D {
            stripped.removeLast()
        }
        guard !stripped.isEmpty else {
            throw AdminCLIProtocolError.emptyMessage
        }
        guard String(data: stripped, encoding: .utf8) != nil else {
            throw AdminCLIProtocolError.invalidUTF8
        }
        return stripped
    }
}

// MARK: - Pure Risk Classifier

public enum AdminCLIRiskClassifier {
    private static let forbiddenKeyFragments: [String] = [
        "token",
        "secret",
        "password",
        "passwd",
        "apikey",
        "api_key",
        "api-key",
        "privatekey",
        "private_key",
        "private-key",
        "bearer",
        "cookie",
        "credential",
        "biometric"
    ]

    public static let safeCosmeticConfigKeys: Set<String> = [
        "theme.appearanceMode",
        "theme.preset",
        "theme.accentPalette",
        "theme.surfaceStyle",
        "theme.cornerStyle",
        "atmosphere.glyphPreset",
        "atmosphere.customGlyphRamp",
        "atmosphere.colorPreset",
        "atmosphere.waveSpeed",
        "atmosphere.restingOpacity",
        "atmosphere.trailDecaySeconds",
        "atmosphere.brushRadius",
        "atmosphere.shockwaveIntensity",
        "atmosphere.shockwaveSpeed",
        "atmosphere.cellSpacing",
        "atmosphere.telemetryReactive",
        "atmosphere.isPaused",
        "workspace.canvasMode",
        "workspace.arrangement",
        "workspace.splitRatio",
        "workspace.isTerminalCollapsed",
        "workspace.activeProfileID",
        "desktop.activePresetID",
        "approvals.systemNotificationsEnabled",
        "approvals.autoShowMiniHUD",
        "miniHUD.autoHideWhenIdle",
        "miniHUD.autoShowOnActivity"
    ]

    public static let privilegedConfigKeys: Set<String> = [
        "execution.targetMode",
        "vm.defaultCPUCores",
        "vm.defaultMemoryGB",
        "vm.defaultDiskGB",
        "vm.defaultDisplayWidth",
        "vm.defaultDisplayHeight",
        "vm.storageDirectoryPath",
        "vm.targetScopedFilesInAgentVM",
        "gui.redactNonAllowlistedAppsInScreenshots",
        "gui.sessionDurationSeconds",
        "gui.actionBudgetLimit",
        "gui.killSwitchPreset",
        "gui.killSwitchCustom",
        "gui.sensitiveAppDenylist",
        "miniHUD.hotkeyPreset",
        "miniHUD.hotkeyCustom",
        "terminal.sessionDurationSeconds",
        "terminal.commandBudgetLimit",
        "apps.allowedBundleIdentifiers",
        "apps.allowedRemoteAppIdentifiers"
    ]

    public static func isForbiddenSecretKey(_ key: String) -> Bool {
        let lowered = key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lowered.isEmpty else { return true }
        return forbiddenKeyFragments.contains { lowered.contains($0) }
    }

    public static func classify(
        rawCommand: String,
        arguments: [String: String] = [:],
        importHasPrivilegeExpansions: Bool? = nil
    ) -> Result<AdminCommandRiskClass, AdminCLIProtocolError> {
        let trimmed = rawCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let command = AdminCLICommand(rawValue: trimmed) else {
            return .failure(.unknownCommand(rawCommand))
        }
        return classify(
            command: command,
            arguments: arguments,
            importHasPrivilegeExpansions: importHasPrivilegeExpansions
        )
    }

    public static func classify(
        command: AdminCLICommand,
        arguments: [String: String] = [:],
        importHasPrivilegeExpansions: Bool? = nil
    ) -> Result<AdminCommandRiskClass, AdminCLIProtocolError> {
        switch command {
        case .status, .profileList, .targetList, .runList:
            return .success(.readOnly)

        case .pause, .stop:
            return .success(.tighten)

        case .configGet:
            guard let key = nonEmptyArgument("key", in: arguments) else {
                return .failure(.invalidArguments("config.get requires a non-empty 'key'."))
            }
            if isForbiddenSecretKey(key) {
                return .failure(.forbiddenKey(key))
            }
            return .success(.readOnly)

        case .profileShow:
            guard nonEmptyArgument("scope", in: arguments) != nil else {
                return .failure(.invalidArguments("profile.show requires a non-empty 'scope'."))
            }
            return .success(.readOnly)

        case .profileDiff:
            guard nonEmptyArgument("a_scope", in: arguments) != nil,
                  nonEmptyArgument("b_scope", in: arguments) != nil else {
                return .failure(.invalidArguments("profile.diff requires non-empty 'a_scope' and 'b_scope'."))
            }
            return .success(.readOnly)

        case .runExportAudit:
            guard nonEmptyArgument("run_id", in: arguments) != nil else {
                return .failure(.invalidArguments("run.export-audit requires a non-empty 'run_id'."))
            }
            if let outPath = arguments["output_path"] {
                guard isSafeNonEscapingPath(outPath) else {
                    return .failure(.invalidArguments("run.export-audit output_path is invalid."))
                }
            }
            return .success(.readOnly)

        case .configExport:
            if let rawMode = arguments["mode"] {
                let normalized = rawMode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard SettingsBundleMode(rawValue: normalized) != nil else {
                    return .failure(.invalidArguments("config.export mode must be 'personal' or 'preset'."))
                }
            }
            if let outPath = arguments["output_path"] {
                guard isSafeNonEscapingPath(outPath) else {
                    return .failure(.invalidArguments("config.export output_path is invalid."))
                }
            }
            return .success(.cosmeticWrite)

        case .configSet:
            guard let key = nonEmptyArgument("key", in: arguments),
                  let value = arguments["value"],
                  !value.contains("\0") else {
                return .failure(.invalidArguments("config.set requires valid 'key' and 'value' arguments."))
            }
            if isForbiddenSecretKey(key) {
                return .failure(.forbiddenKey(key))
            }
            if safeCosmeticConfigKeys.contains(key) {
                return .success(.cosmeticWrite)
            }
            if privilegedConfigKeys.contains(key) {
                return .success(.privilegeWrite)
            }
            return .failure(.unknownConfigKey(key))

        case .configImport:
            if let rawStrategy = arguments["strategy"] {
                let normalized = rawStrategy.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard SettingsBundleImportStrategy(rawValue: normalized) != nil else {
                    return .failure(.invalidArguments("config.import strategy must be 'merge' or 'replace'."))
                }
            }
            let hasPath = nonEmptyArgument("path", in: arguments) != nil
            let hasBundle = nonEmptyArgument("bundle_json", in: arguments) != nil
            guard hasPath || hasBundle else {
                return .failure(.invalidArguments("config.import requires a bundle path or payload."))
            }
            if let path = arguments["path"] {
                guard isSafeNonEscapingPath(path) else {
                    return .failure(.invalidArguments("config.import path is invalid."))
                }
            }
            if importHasPrivilegeExpansions == false {
                return .success(.cosmeticWrite)
            }
            return .success(.privilegeWrite)
        }
    }

    private static func nonEmptyArgument(_ name: String, in arguments: [String: String]) -> String? {
        guard let raw = arguments[name]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              !raw.contains("\0") else {
            return nil
        }
        return raw
    }

    private static func isSafeNonEscapingPath(_ rawPath: String) -> Bool {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains("\0"),
              !trimmed.contains("\n"),
              !trimmed.contains("\r") else {
            return false
        }
        let components = trimmed.split(separator: "/", omittingEmptySubsequences: false)
        return !components.contains("..")
    }
}

// MARK: - CLI Argument Parser (Shared by shermanst & CoreChecks)

public struct ParsedAdminCLIInvocation: Equatable, Sendable {
    public let showHelp: Bool
    public let jsonOutput: Bool
    public let socketPathOverride: String?
    public let passphraseFromStdin: Bool
    public let encryptExport: Bool
    public let command: AdminCLICommand?
    public let arguments: [String: String]

    public init(
        showHelp: Bool = false,
        jsonOutput: Bool = false,
        socketPathOverride: String? = nil,
        passphraseFromStdin: Bool = false,
        encryptExport: Bool = false,
        command: AdminCLICommand? = nil,
        arguments: [String: String] = [:]
    ) {
        self.showHelp = showHelp
        self.jsonOutput = jsonOutput
        self.socketPathOverride = socketPathOverride
        self.passphraseFromStdin = passphraseFromStdin
        self.encryptExport = encryptExport
        self.command = command
        self.arguments = arguments
    }
}

public enum AdminCLIArgumentParser {
    public static let usageText = """
    Usage: shermanst [--json] [--socket <path>] <command> [options]

    Commands:
      status
      pause
      stop
      config get <key>
      config set <key> <value>
      config export [--mode personal|preset] [--encrypt] [--passphrase-stdin] <path>
      config import [--merge|--replace] [--passphrase-stdin] <path>
      profile list
      profile show <scope>
      profile diff <a_scope> <b_scope>
      target list
      run list
      run export-audit <run_id> [--output <path>]

    Exit codes:
      0  Success
      1  Error or invalid arguments / Sherman St unavailable
      2  Denied by policy or anti-self-escalation
      3  Local confirmation required or declined in Sherman St
    """

    public static func parse(_ args: [String]) -> Result<ParsedAdminCLIInvocation, AdminCLIProtocolError> {
        var jsonOutput = false
        var socketOverride: String?
        var passphraseFromStdin = false
        var positionals: [String] = []

        var i = 0
        while i < args.count {
            let arg = args[i]
            switch arg {
            case "--help", "-h", "help":
                return .success(ParsedAdminCLIInvocation(showHelp: true, jsonOutput: jsonOutput, socketPathOverride: socketOverride))
            case "--json":
                jsonOutput = true
            case "--passphrase-stdin":
                passphraseFromStdin = true
            case "--socket":
                guard i + 1 < args.count else {
                    return .failure(.invalidArguments("--socket requires a path argument."))
                }
                i += 1
                let val = args[i].trimmingCharacters(in: .whitespacesAndNewlines)
                guard !val.isEmpty else {
                    return .failure(.invalidArguments("--socket path must not be empty."))
                }
                socketOverride = val
            default:
                positionals.append(arg)
            }
            i += 1
        }

        guard !positionals.isEmpty else {
            return .success(ParsedAdminCLIInvocation(showHelp: true, jsonOutput: jsonOutput, socketPathOverride: socketOverride))
        }

        let verb = positionals[0]
        let rest = Array(positionals.dropFirst())

        switch verb {
        case "status":
            guard rest.isEmpty else { return .failure(.invalidArguments("status takes no arguments.")) }
            return .success(ParsedAdminCLIInvocation(jsonOutput: jsonOutput, socketPathOverride: socketOverride, command: .status))

        case "pause":
            guard rest.isEmpty else { return .failure(.invalidArguments("pause takes no arguments.")) }
            return .success(ParsedAdminCLIInvocation(jsonOutput: jsonOutput, socketPathOverride: socketOverride, command: .pause))

        case "stop":
            guard rest.isEmpty else { return .failure(.invalidArguments("stop takes no arguments.")) }
            return .success(ParsedAdminCLIInvocation(jsonOutput: jsonOutput, socketPathOverride: socketOverride, command: .stop))

        case "config":
            guard let sub = rest.first else {
                return .failure(.invalidArguments("config requires a subcommand (get, set, export, import)."))
            }
            let subArgs = Array(rest.dropFirst())
            switch sub {
            case "get":
                guard subArgs.count == 1, !subArgs[0].hasPrefix("-") else {
                    return .failure(.invalidArguments("Usage: shermanst config get <key>"))
                }
                return .success(ParsedAdminCLIInvocation(
                    jsonOutput: jsonOutput,
                    socketPathOverride: socketOverride,
                    command: .configGet,
                    arguments: ["key": subArgs[0]]
                ))

            case "set":
                guard subArgs.count == 2, !subArgs[0].hasPrefix("-") else {
                    return .failure(.invalidArguments("Usage: shermanst config set <key> <value>"))
                }
                return .success(ParsedAdminCLIInvocation(
                    jsonOutput: jsonOutput,
                    socketPathOverride: socketOverride,
                    command: .configSet,
                    arguments: ["key": subArgs[0], "value": subArgs[1]]
                ))

            case "export":
                var mode = "personal"
                var encrypt = false
                var outputPath: String?
                var j = 0
                while j < subArgs.count {
                    let token = subArgs[j]
                    if token == "--mode" {
                        guard j + 1 < subArgs.count else {
                            return .failure(.invalidArguments("--mode requires 'personal' or 'preset'."))
                        }
                        j += 1
                        mode = subArgs[j].lowercased()
                        guard SettingsBundleMode(rawValue: mode) != nil else {
                            return .failure(.invalidArguments("--mode must be 'personal' or 'preset'."))
                        }
                    } else if token == "--encrypt" {
                        encrypt = true
                    } else if token.hasPrefix("-") {
                        return .failure(.invalidArguments("Unknown option '\(token)' for config export."))
                    } else if outputPath == nil {
                        outputPath = token
                    } else {
                        return .failure(.invalidArguments("Unexpected extra argument '\(token)' for config export."))
                    }
                    j += 1
                }
                guard let outputPath, !outputPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    return .failure(.invalidArguments("Usage: shermanst config export [--mode personal|preset] [--encrypt] <path>"))
                }
                return .success(ParsedAdminCLIInvocation(
                    jsonOutput: jsonOutput,
                    socketPathOverride: socketOverride,
                    passphraseFromStdin: passphraseFromStdin,
                    encryptExport: encrypt,
                    command: .configExport,
                    arguments: ["mode": mode, "output_path": outputPath]
                ))

            case "import":
                var strategy = "merge"
                var sawStrategyFlag = false
                var inputPath: String?
                for token in subArgs {
                    if token == "--merge" {
                        guard !sawStrategyFlag else {
                            return .failure(.invalidArguments("Specify only one of --merge or --replace."))
                        }
                        sawStrategyFlag = true
                        strategy = "merge"
                    } else if token == "--replace" {
                        guard !sawStrategyFlag else {
                            return .failure(.invalidArguments("Specify only one of --merge or --replace."))
                        }
                        sawStrategyFlag = true
                        strategy = "replace"
                    } else if token.hasPrefix("-") {
                        return .failure(.invalidArguments("Unknown option '\(token)' for config import."))
                    } else if inputPath == nil {
                        inputPath = token
                    } else {
                        return .failure(.invalidArguments("Unexpected extra argument '\(token)' for config import."))
                    }
                }
                guard let inputPath, !inputPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    return .failure(.invalidArguments("Usage: shermanst config import [--merge|--replace] <path>"))
                }
                return .success(ParsedAdminCLIInvocation(
                    jsonOutput: jsonOutput,
                    socketPathOverride: socketOverride,
                    passphraseFromStdin: passphraseFromStdin,
                    command: .configImport,
                    arguments: ["strategy": strategy, "path": inputPath]
                ))

            default:
                return .failure(.unknownCommand("config \(sub)"))
            }

        case "profile":
            guard let sub = rest.first else {
                return .failure(.invalidArguments("profile requires a subcommand (list, show, diff)."))
            }
            let subArgs = Array(rest.dropFirst())
            switch sub {
            case "list":
                guard subArgs.isEmpty else { return .failure(.invalidArguments("profile list takes no arguments.")) }
                return .success(ParsedAdminCLIInvocation(jsonOutput: jsonOutput, socketPathOverride: socketOverride, command: .profileList))
            case "show":
                guard subArgs.count == 1 else {
                    return .failure(.invalidArguments("Usage: shermanst profile show <scope>"))
                }
                return .success(ParsedAdminCLIInvocation(jsonOutput: jsonOutput, socketPathOverride: socketOverride, command: .profileShow, arguments: ["scope": subArgs[0]]))
            case "diff":
                guard subArgs.count == 2 else {
                    return .failure(.invalidArguments("Usage: shermanst profile diff <a_scope> <b_scope>"))
                }
                return .success(ParsedAdminCLIInvocation(jsonOutput: jsonOutput, socketPathOverride: socketOverride, command: .profileDiff, arguments: ["a_scope": subArgs[0], "b_scope": subArgs[1]]))
            default:
                return .failure(.unknownCommand("profile \(sub)"))
            }

        case "target":
            guard rest == ["list"] else {
                return .failure(.invalidArguments("Usage: shermanst target list"))
            }
            return .success(ParsedAdminCLIInvocation(jsonOutput: jsonOutput, socketPathOverride: socketOverride, command: .targetList))

        case "run":
            guard let sub = rest.first else {
                return .failure(.invalidArguments("run requires a subcommand (list, export-audit)."))
            }
            let subArgs = Array(rest.dropFirst())
            switch sub {
            case "list":
                guard subArgs.isEmpty else { return .failure(.invalidArguments("run list takes no arguments.")) }
                return .success(ParsedAdminCLIInvocation(jsonOutput: jsonOutput, socketPathOverride: socketOverride, command: .runList))
            case "export-audit":
                var runID: String?
                var outputPath: String?
                var j = 0
                while j < subArgs.count {
                    let token = subArgs[j]
                    if token == "--output" || token == "-o" {
                        guard j + 1 < subArgs.count else {
                            return .failure(.invalidArguments("--output requires a path."))
                        }
                        j += 1
                        outputPath = subArgs[j]
                    } else if token.hasPrefix("-") {
                        return .failure(.invalidArguments("Unknown option '\(token)' for run export-audit."))
                    } else if runID == nil {
                        runID = token
                    } else {
                        return .failure(.invalidArguments("Unexpected argument '\(token)' for run export-audit."))
                    }
                    j += 1
                }
                guard let runID, !runID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    return .failure(.invalidArguments("Usage: shermanst run export-audit <run_id> [--output <path>]"))
                }
                var outArgs: [String: String] = ["run_id": runID]
                if let outputPath { outArgs["output_path"] = outputPath }
                return .success(ParsedAdminCLIInvocation(jsonOutput: jsonOutput, socketPathOverride: socketOverride, command: .runExportAudit, arguments: outArgs))
            default:
                return .failure(.unknownCommand("run \(sub)"))
            }

        default:
            return .failure(.unknownCommand(verb))
        }
    }
}

