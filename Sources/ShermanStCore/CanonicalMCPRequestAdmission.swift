import CoreFoundation
import CryptoKit
import Foundation

/// Strict MCP JSON-RPC tools/call envelope after transport peer attestation.
/// The caller supplies peer context only from DarwinTunnelPeerConnection.
public struct ValidatedMCPToolRequest: Equatable, Sendable {
    public let requestID: String
    public let operation: RemoteOperation
    public let payload: RemoteOperationPayload
    public let requestDigest: String

    package init(requestID: String, operation: RemoteOperation, payload: RemoteOperationPayload, requestDigest: String) {
        self.requestID = requestID
        self.operation = operation
        self.payload = payload
        self.requestDigest = requestDigest
    }
}

public enum MCPRequestValidationError: String, Error, Equatable, Sendable {
    case envelopeTooLarge
    case malformedJSON
    case invalidTopLevelShape
    case unsupportedJSONRPCVersion
    case invalidRequestID
    case invalidMethod
    case invalidParamsShape
    case invalidProtocolMetadata
    case unsupportedProtocolVersion
    case unknownOperation
    case invalidArgumentsShape
    case invalidArguments
    case commandTooLong
    case canonicalizationFailed
}

public enum CanonicalMCPRequestAdmissionResult: Equatable, Sendable {
    case dispatchUnavailable
    case invalid(MCPRequestValidationError)
    case reserved(request: ValidatedMCPToolRequest, operationID: String)
    case duplicateInFlight(request: ValidatedMCPToolRequest, operationID: String)
    case generationChangedInFlight(request: ValidatedMCPToolRequest, operationID: String)
    case duplicateCompleted(request: ValidatedMCPToolRequest, operationID: String)
    case requestIDConflict
    case capacityExceeded
    case authorityRejected
}

/// Decodes a closed JSON-RPC tools/call envelope, validates the operation's
/// argument shape, hashes the sorted canonical representation, and reserves
/// replay state through the single app-owned CanonicalCommitAuthority.
public enum CanonicalMCPRequestAdmission {
    public static let protocolVersion = "2026-07-28"
    public static let maximumEnvelopeBytes = 1_048_576
    public static let maximumIdentifierLength = 255
    public static let maximumPathLength = 4_096
    public static let maximumCommandLength = 16_384
    public static let maximumGUITypeLength = 4_096

    public static func validate(_ data: Data) -> Result<ValidatedMCPToolRequest, MCPRequestValidationError> {
        guard data.count <= maximumEnvelopeBytes else { return .failure(.envelopeTooLarge) }
        guard let decoded = try? JSONSerialization.jsonObject(with: data),
              let root = decoded as? [String: Any] else {
            return .failure(.malformedJSON)
        }
        guard Set(root.keys) == Set(["jsonrpc", "id", "method", "params"]) else {
            return .failure(.invalidTopLevelShape)
        }
        guard root["jsonrpc"] as? String == "2.0" else {
            return .failure(.unsupportedJSONRPCVersion)
        }
        guard let requestID = normalizedRequestID(root["id"]) else {
            return .failure(.invalidRequestID)
        }
        guard root["method"] as? String == "tools/call" else {
            return .failure(.invalidMethod)
        }
        guard let params = root["params"] as? [String: Any],
              Set(params.keys) == Set(["_meta", "name", "arguments"]) else {
            return .failure(.invalidParamsShape)
        }
        guard let metadata = params["_meta"] as? [String: Any],
              metadata["io.modelcontextprotocol/protocolVersion"] as? String != nil,
              metadata["io.modelcontextprotocol/clientCapabilities"] is [String: Any],
              metadata["io.modelcontextprotocol/clientInfo"].map({ $0 is [String: Any] }) ?? true else {
            return .failure(.invalidProtocolMetadata)
        }
        guard metadata["io.modelcontextprotocol/protocolVersion"] as? String == protocolVersion else {
            return .failure(.unsupportedProtocolVersion)
        }
        guard let operationName = params["name"] as? String,
              let operation = RemoteOperation(rawValue: operationName) else {
            return .failure(.unknownOperation)
        }
        guard let arguments = params["arguments"] as? [String: Any] else {
            return .failure(.invalidArgumentsShape)
        }

        let payload: RemoteOperationPayload
        switch operation {
        case .fileList, .fileRead:
            guard Set(arguments.keys) == Set(["root_id", "path"]),
                  let rootID = boundedString(arguments["root_id"], maximum: maximumIdentifierLength),
                  let path = boundedString(arguments["path"], maximum: maximumPathLength),
                  !path.hasPrefix("/"),
                  !path.split(separator: "/", omittingEmptySubsequences: false).contains("..") else {
                return .failure(.invalidArguments)
            }
            switch operation {
            case .fileList: payload = .fileList(rootID: rootID, path: path)
            case .fileRead: payload = .fileRead(rootID: rootID, path: path)
            default: return .failure(.unknownOperation)
            }

        case .fileWrite:
            guard Set(arguments.keys) == Set(["root_id", "path", "content"]),
                  let rootID = boundedString(arguments["root_id"], maximum: maximumIdentifierLength),
                  let path = boundedString(arguments["path"], maximum: maximumPathLength),
                  !path.hasPrefix("/"),
                  !path.split(separator: "/", omittingEmptySubsequences: false).contains(".."),
                  let content = arguments["content"] as? String,
                  !content.contains("\0"),
                  content.utf8.count <= maximumEnvelopeBytes else {
                return .failure(.invalidArguments)
            }
            payload = .fileWrite(rootID: rootID, path: path, content: content)

        case .terminalRun:
            guard Set(arguments.keys).isSubset(of: Set(["command", "working_directory", "idempotency_key"])),
                  Set(arguments.keys).contains("command"),
                  let rawCommand = arguments["command"] as? String,
                  !rawCommand.contains("\0"),
                  !rawCommand.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .failure(.invalidArguments)
            }
            guard rawCommand.count <= maximumCommandLength else {
                return .failure(.commandTooLong)
            }
            let workingDirectory: String?
            if let rawDirectory = arguments["working_directory"] {
                guard let value = boundedString(rawDirectory, maximum: maximumPathLength) else {
                    return .failure(.invalidArguments)
                }
                workingDirectory = value
            } else {
                workingDirectory = nil
            }
            let idempotencyKey: String?
            if let rawKey = arguments["idempotency_key"] {
                guard let key = boundedString(rawKey, maximum: 128),
                      !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    return .failure(.invalidArguments)
                }
                idempotencyKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                idempotencyKey = nil
            }
            payload = .terminalRun(command: rawCommand, workingDirectory: workingDirectory, idempotencyKey: idempotencyKey)

        case .fileMoveToTrash, .filePermanentDelete:
            return .failure(.unknownOperation)

        case .appOpen:
            guard Set(arguments.keys) == Set(["bundle_identifier"]),
                  let bundleIdentifier = boundedString(arguments["bundle_identifier"], maximum: maximumIdentifierLength),
                  bundleIdentifier.range(
                    of: #"^[A-Za-z0-9][A-Za-z0-9._+-]*$"#,
                    options: .regularExpression
                  ) != nil else {
                return .failure(.invalidArguments)
            }
            payload = .appOpen(bundleIdentifier: bundleIdentifier)

        case .screenCapture:
            guard Set(arguments.keys).isSubset(of: Set(["display_id", "max_width", "format", "label", "save_path"])) else {
                return .failure(.invalidArguments)
            }
            let displayID: Int?
            if let rawDisplay = arguments["display_id"] {
                guard let parsed = integerValue(rawDisplay, min: 0, max: Int(UInt32.max)) else {
                    return .failure(.invalidArguments)
                }
                displayID = parsed
            } else {
                displayID = nil
            }
            let maxWidth: Int
            if let rawWidth = arguments["max_width"] {
                guard let parsed = integerValue(rawWidth, min: 320, max: 1920) else {
                    return .failure(.invalidArguments)
                }
                maxWidth = parsed
            } else {
                maxWidth = 1280
            }
            let format: String
            if let rawFormat = arguments["format"] {
                guard let value = rawFormat as? String, value == "jpeg" || value == "png" else {
                    return .failure(.invalidArguments)
                }
                format = value
            } else {
                format = "jpeg"
            }
            let label: String?
            if let rawLabel = arguments["label"] {
                guard let value = boundedString(rawLabel, maximum: 64) else {
                    return .failure(.invalidArguments)
                }
                label = value
            } else {
                label = nil
            }
            let savePath: String?
            if let rawSavePath = arguments["save_path"] {
                guard let value = boundedString(rawSavePath, maximum: maximumPathLength),
                      !value.hasPrefix("/"),
                      ProjectWorkspaceSecurity.validatedRelativeComponents(value) != nil else {
                    return .failure(.invalidArguments)
                }
                savePath = value
            } else {
                savePath = nil
            }
            payload = .screenCapture(
                displayID: displayID,
                maxWidth: maxWidth,
                format: format,
                label: label,
                savePath: savePath
            )

        case .guiClick:
            guard Set(arguments.keys).isSubset(of: Set(["x", "y", "button", "modifiers", "coordinate_space", "display_generation"])),
                  let x = finiteCoordinate(arguments["x"]),
                  let y = finiteCoordinate(arguments["y"]) else {
                return .failure(.invalidArguments)
            }
            let coordinateSpace: String
            if let rawSpace = arguments["coordinate_space"] {
                guard let value = rawSpace as? String,
                      ["logical", "image", "normalized_1000"].contains(value) else {
                    return .failure(.invalidArguments)
                }
                coordinateSpace = value
            } else {
                coordinateSpace = "logical"
            }
            let displayGeneration: UInt64?
            if let rawGen = arguments["display_generation"] {
                guard let parsed = integerValue(rawGen, min: 0, max: Int.max) else {
                    return .failure(.invalidArguments)
                }
                displayGeneration = UInt64(parsed)
            } else {
                displayGeneration = nil
            }
            let button: String
            if let rawButton = arguments["button"] {
                guard let value = rawButton as? String,
                      value == "left" || value == "right" || value == "double" else {
                    return .failure(.invalidArguments)
                }
                button = value
            } else {
                button = "left"
            }
            let modifiers: [String]
            if let rawModifiers = arguments["modifiers"] {
                guard let list = rawModifiers as? [String],
                      list.count <= 4,
                      Set(list).count == list.count,
                      list.allSatisfy({ ["cmd", "shift", "alt", "ctrl"].contains($0) }) else {
                    return .failure(.invalidArguments)
                }
                modifiers = list
            } else {
                modifiers = []
            }
            payload = .guiClick(
                x: x,
                y: y,
                button: button,
                modifiers: modifiers,
                coordinateSpace: coordinateSpace,
                displayGeneration: displayGeneration
            )

        case .guiDrag:
            guard Set(arguments.keys).isSubset(of: Set(["start_x", "start_y", "end_x", "end_y", "button", "duration_ms", "coordinate_space", "display_generation"])),
                  let startX = finiteCoordinate(arguments["start_x"]),
                  let startY = finiteCoordinate(arguments["start_y"]),
                  let endX = finiteCoordinate(arguments["end_x"]),
                  let endY = finiteCoordinate(arguments["end_y"]) else {
                return .failure(.invalidArguments)
            }
            let coordinateSpace: String
            if let rawSpace = arguments["coordinate_space"] {
                guard let value = rawSpace as? String,
                      ["logical", "image", "normalized_1000"].contains(value) else {
                    return .failure(.invalidArguments)
                }
                coordinateSpace = value
            } else {
                coordinateSpace = "logical"
            }
            let displayGeneration: UInt64?
            if let rawGen = arguments["display_generation"] {
                guard let parsed = integerValue(rawGen, min: 0, max: Int.max) else {
                    return .failure(.invalidArguments)
                }
                displayGeneration = UInt64(parsed)
            } else {
                displayGeneration = nil
            }
            let button: String
            if let rawButton = arguments["button"] {
                guard let value = rawButton as? String,
                      value == "left" || value == "right" else {
                    return .failure(.invalidArguments)
                }
                button = value
            } else {
                button = "left"
            }
            let durationMs: Int
            if let rawDuration = arguments["duration_ms"] {
                guard let parsed = integerValue(rawDuration, min: 50, max: 3_000) else {
                    return .failure(.invalidArguments)
                }
                durationMs = parsed
            } else {
                durationMs = 300
            }
            payload = .guiDrag(
                startX: startX,
                startY: startY,
                endX: endX,
                endY: endY,
                button: button,
                durationMs: durationMs,
                coordinateSpace: coordinateSpace,
                displayGeneration: displayGeneration
            )

        case .guiType:
            guard Set(arguments.keys).isSubset(of: Set(["text", "press_enter"])),
                  let text = boundedString(arguments["text"], maximum: maximumGUITypeLength) else {
                return .failure(.invalidArguments)
            }
            let pressEnter: Bool
            if let rawEnter = arguments["press_enter"] {
                guard let flag = booleanValue(rawEnter) else {
                    return .failure(.invalidArguments)
                }
                pressEnter = flag
            } else {
                pressEnter = false
            }
            payload = .guiType(text: text, pressEnter: pressEnter)

        case .guiHotkey:
            guard Set(arguments.keys) == Set(["keys"]),
                  let keys = arguments["keys"] as? [String],
                  !keys.isEmpty,
                  keys.count <= 6,
                  keys.allSatisfy({
                      let trimmed = $0.trimmingCharacters(in: .whitespacesAndNewlines)
                      return !trimmed.isEmpty && trimmed.count <= 32 && !$0.contains("\0")
                  }) else {
                return .failure(.invalidArguments)
            }
            payload = .guiHotkey(keys: keys)

        case .guiScroll:
            guard Set(arguments.keys).isSubset(of: Set(["x", "y", "delta_x", "delta_y", "coordinate_space", "display_generation"])),
                  let x = finiteCoordinate(arguments["x"]),
                  let y = finiteCoordinate(arguments["y"]),
                  let deltaY = integerValue(arguments["delta_y"], min: -1_000, max: 1_000) else {
                return .failure(.invalidArguments)
            }
            let coordinateSpace: String
            if let rawSpace = arguments["coordinate_space"] {
                guard let value = rawSpace as? String,
                      ["logical", "image", "normalized_1000"].contains(value) else {
                    return .failure(.invalidArguments)
                }
                coordinateSpace = value
            } else {
                coordinateSpace = "logical"
            }
            let displayGeneration: UInt64?
            if let rawGen = arguments["display_generation"] {
                guard let parsed = integerValue(rawGen, min: 0, max: Int.max) else {
                    return .failure(.invalidArguments)
                }
                displayGeneration = UInt64(parsed)
            } else {
                displayGeneration = nil
            }
            let deltaX: Int
            if let rawDeltaX = arguments["delta_x"] {
                guard let parsed = integerValue(rawDeltaX, min: -1_000, max: 1_000) else {
                    return .failure(.invalidArguments)
                }
                deltaX = parsed
            } else {
                deltaX = 0
            }
            payload = .guiScroll(
                x: x,
                y: y,
                deltaX: deltaX,
                deltaY: deltaY,
                coordinateSpace: coordinateSpace,
                displayGeneration: displayGeneration
            )

        case .terminalCancel:
            guard Set(arguments.keys) == Set(["operation_id"]),
                  let opID = boundedString(arguments["operation_id"], maximum: 128),
                  !opID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .failure(.invalidArguments)
            }
            payload = .terminalCancel(operationID: opID.trimmingCharacters(in: .whitespacesAndNewlines))

        case .runStart:
            guard Set(arguments.keys).isSubset(of: Set(["title", "prompt", "goal"])),
                  let title = boundedString(arguments["title"], maximum: 120),
                  !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let prompt = boundedString(arguments["prompt"], maximum: 8_192),
                  !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .failure(.invalidArguments)
            }
            let goal: String?
            if let rawGoal = arguments["goal"] {
                guard let value = rawGoal as? String,
                      value.count <= 400,
                      !value.contains("\0") else {
                    return .failure(.invalidArguments)
                }
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                goal = trimmed.isEmpty ? nil : trimmed
            } else {
                goal = nil
            }
            payload = .runStart(
                title: title.trimmingCharacters(in: .whitespacesAndNewlines),
                prompt: prompt,
                goal: goal
            )

        case .runComplete:
            guard Set(arguments.keys).isSubset(of: Set(["summary", "outcome", "highlights", "mark_completed"])),
                  let summary = boundedString(arguments["summary"], maximum: 8_192),
                  !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let outcome = arguments["outcome"] as? String,
                  ShermanRunOutcome(rawValue: outcome) != nil else {
                return .failure(.invalidArguments)
            }
            let highlights: [String]
            if let rawHighlights = arguments["highlights"] {
                guard let list = rawHighlights as? [String],
                      list.count <= 12,
                      list.allSatisfy({ item in
                          let t = item.trimmingCharacters(in: .whitespacesAndNewlines)
                          return !t.isEmpty && t.count <= 400 && !item.contains("\0")
                      }) else {
                    return .failure(.invalidArguments)
                }
                highlights = list.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            } else {
                highlights = []
            }
            let markCompleted: Bool
            if let rawMark = arguments["mark_completed"] {
                guard let flag = booleanValue(rawMark) else {
                    return .failure(.invalidArguments)
                }
                markCompleted = flag
            } else {
                markCompleted = true
            }
            payload = .runComplete(
                summary: summary,
                outcome: outcome,
                highlights: highlights,
                markCompleted: markCompleted
            )

        case .bridgePushToTarget:
            guard Set(arguments.keys).isSubset(of: Set(["source_root", "relative_path", "target_path", "purpose", "idempotency_key"])),
                  let sourceRoot = boundedString(arguments["source_root"], maximum: 64),
                  ["workspace", "project", "home"].contains(sourceRoot),
                  let relativePath = boundedString(arguments["relative_path"], maximum: maximumPathLength),
                  !relativePath.hasPrefix("/"),
                  ProjectWorkspaceSecurity.validatedRelativeComponents(relativePath) != nil,
                  let targetPath = boundedString(arguments["target_path"], maximum: maximumPathLength),
                  !targetPath.hasPrefix("/"),
                  ProjectWorkspaceSecurity.validatedRelativeComponents(targetPath) != nil,
                  let purpose = boundedString(arguments["purpose"], maximum: 512),
                  !purpose.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .failure(.invalidArguments)
            }
            let idempotencyKey: String?
            if let rawKey = arguments["idempotency_key"] {
                guard let key = boundedString(rawKey, maximum: 128),
                      !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    return .failure(.invalidArguments)
                }
                idempotencyKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                idempotencyKey = nil
            }
            payload = .bridgePushToTarget(
                sourceRoot: sourceRoot,
                relativePath: relativePath,
                targetPath: targetPath,
                purpose: purpose.trimmingCharacters(in: .whitespacesAndNewlines),
                idempotencyKey: idempotencyKey
            )

        case .bridgePullFromTarget:
            guard Set(arguments.keys).isSubset(of: Set(["target_path", "destination_root", "relative_path", "purpose", "idempotency_key"])),
                  let targetPath = boundedString(arguments["target_path"], maximum: maximumPathLength),
                  !targetPath.hasPrefix("/"),
                  ProjectWorkspaceSecurity.validatedRelativeComponents(targetPath) != nil,
                  let destinationRoot = boundedString(arguments["destination_root"], maximum: 64),
                  ["workspace", "project"].contains(destinationRoot),
                  let relativePath = boundedString(arguments["relative_path"], maximum: maximumPathLength),
                  !relativePath.hasPrefix("/"),
                  ProjectWorkspaceSecurity.validatedRelativeComponents(relativePath) != nil,
                  let purpose = boundedString(arguments["purpose"], maximum: 512),
                  !purpose.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .failure(.invalidArguments)
            }
            let idempotencyKey: String?
            if let rawKey = arguments["idempotency_key"] {
                guard let key = boundedString(rawKey, maximum: 128),
                      !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    return .failure(.invalidArguments)
                }
                idempotencyKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                idempotencyKey = nil
            }
            payload = .bridgePullFromTarget(
                targetPath: targetPath,
                destinationRoot: destinationRoot,
                relativePath: relativePath,
                purpose: purpose.trimmingCharacters(in: .whitespacesAndNewlines),
                idempotencyKey: idempotencyKey
            )

        case .sessionWait:
            guard Set(arguments.keys) == Set(["seconds"]),
                  let seconds = integerValue(arguments["seconds"], min: 1, max: 30) else {
                return .failure(.invalidArguments)
            }
            payload = .sessionWait(seconds: seconds)

        case .targetList:
            guard arguments.isEmpty else {
                return .failure(.invalidArguments)
            }
            payload = .targetList

        case .targetSelect:
            guard Set(arguments.keys) == Set(["target_id"]),
                  let rawTargetID = boundedString(arguments["target_id"], maximum: maximumIdentifierLength),
                  TargetID.parse(rawTargetID) != nil else {
                return .failure(.invalidArguments)
            }
            payload = .targetSelect(targetID: rawTargetID.trimmingCharacters(in: .whitespacesAndNewlines))
        }

        let canonical: Data
        do {
            canonical = try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
        } catch {
            return .failure(.canonicalizationFailed)
        }
        let digest = SHA256.hash(data: canonical).map { String(format: "%02x", $0) }.joined()
        return .success(ValidatedMCPToolRequest(
            requestID: requestID,
            operation: operation,
            payload: payload,
            requestDigest: digest
        ))
    }

    /// locallyGeneratedOperationID must be created by the app, never copied
    /// from the remote JSON-RPC request. No dispatch happens in this method.
    package static func reserve(
        _ data: Data,
        peer: CanonicalTunnelPeerContext,
        authority: CanonicalCommitAuthority,
        locallyGeneratedOperationID: String,
        monotonicNow: UInt64
    ) -> CanonicalMCPRequestAdmissionResult {
        let request: ValidatedMCPToolRequest
        switch validate(data) {
        case let .success(value): request = value
        case let .failure(error): return .invalid(error)
        }

        switch authority.reserveRemoteRequest(
            peer: peer,
            requestID: request.requestID,
            requestDigest: request.requestDigest,
            operationID: locallyGeneratedOperationID,
            now: monotonicNow
        ) {
        case let .reserved(operationID):
            return .reserved(request: request, operationID: operationID)
        case let .duplicateInFlight(operationID):
            return .duplicateInFlight(request: request, operationID: operationID)
        case let .generationChangedInFlight(operationID):
            return .generationChangedInFlight(request: request, operationID: operationID)
        case let .duplicateCompleted(operationID):
            return .duplicateCompleted(request: request, operationID: operationID)
        case .requestIDConflict:
            return .requestIDConflict
        case .capacityExceeded:
            return .capacityExceeded
        case .invalid:
            return .authorityRejected
        }
    }

    private static func normalizedRequestID(_ value: Any?) -> String? {
        guard let value else { return nil }
        if let string = value as? String,
           !string.isEmpty,
           string.utf8.count <= 126,
           string.unicodeScalars.allSatisfy({
               !CharacterSet.controlCharacters.contains($0) &&
               !CharacterSet.whitespacesAndNewlines.contains($0)
           }) {
            return "s:" + string
        }
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let type = String(cString: number.objCType)
        guard type != "d", type != "f", number.doubleValue.isFinite,
              number.doubleValue.rounded() == number.doubleValue,
              abs(number.doubleValue) <= 9_007_199_254_740_991 else { return nil }
        let identifier = "n:" + number.stringValue
        guard identifier.utf8.count <= 128 else { return nil }
        return identifier
    }

    private static func boundedString(_ value: Any?, maximum: Int) -> String? {
        guard let string = value as? String,
              !string.isEmpty,
              string.count <= maximum,
              !string.contains("\0") else { return nil }
        return string
    }

    private static func integerValue(_ value: Any?, min: Int, max: Int) -> Int? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let type = String(cString: number.objCType)
        guard type != "d", type != "f",
              number.doubleValue.isFinite,
              number.doubleValue.rounded() == number.doubleValue,
              number.doubleValue >= Double(min),
              number.doubleValue <= Double(max) else { return nil }
        return number.intValue
    }

    private static func finiteCoordinate(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite,
              abs(number.doubleValue) <= 16_384 else { return nil }
        return number.doubleValue
    }

    private static func booleanValue(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }
}
