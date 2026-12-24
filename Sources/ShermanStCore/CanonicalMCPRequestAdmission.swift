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
    public static let maximumEnvelopeBytes = 8 * 1_048_576
    public static let maximumIdentifierLength = 255
    public static let maximumPathLength = 4_096
    public static let maximumCommandLength = 16_384
    public static let maximumGUITypeLength = 65_536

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
        case .fileList:
            guard Set(arguments.keys) == Set(["root_id", "path"]),
                  let rootID = boundedString(arguments["root_id"], maximum: maximumIdentifierLength),
                  let path = boundedString(arguments["path"], maximum: maximumPathLength),
                  !path.hasPrefix("/"),
                  !path.split(separator: "/", omittingEmptySubsequences: false).contains("..") else {
                return .failure(.invalidArguments)
            }
            payload = .fileList(rootID: rootID, path: path)

        case .fileRead:
            guard Set(arguments.keys).isSubset(of: Set(["root_id", "path", "encoding", "offset", "length"])),
                  let rootID = boundedString(arguments["root_id"], maximum: maximumIdentifierLength),
                  let path = boundedString(arguments["path"], maximum: maximumPathLength),
                  !path.hasPrefix("/"),
                  !path.split(separator: "/", omittingEmptySubsequences: false).contains("..") else {
                return .failure(.invalidArguments)
            }
            let encoding: String
            if let rawEnc = arguments["encoding"] {
                guard let value = rawEnc as? String, value == "utf8" || value == "base64" else {
                    return .failure(.invalidArguments)
                }
                encoding = value
            } else {
                encoding = "utf8"
            }
            let offset: Int64
            if let rawOffset = arguments["offset"] {
                guard let parsed = integer64Value(rawOffset, min: 0, max: Int64(ProjectWorkspaceSecurity.maximumFileBytes)) else {
                    return .failure(.invalidArguments)
                }
                offset = parsed
            } else {
                offset = 0
            }
            let length: Int
            if let rawLen = arguments["length"] {
                guard let parsed = integerValue(rawLen, min: 1, max: Wave2FileConstants.maxChunkReadBytes) else {
                    return .failure(.invalidArguments)
                }
                length = parsed
            } else {
                length = Wave2FileConstants.defaultChunkReadBytes
            }
            payload = .fileRead(rootID: rootID, path: path, encoding: encoding, offset: offset, length: length)

        case .fileWrite:
            guard Set(arguments.keys).isSubset(of: Set(["root_id", "path", "content", "encoding", "mode"])),
                  let rootID = boundedString(arguments["root_id"], maximum: maximumIdentifierLength),
                  let path = boundedString(arguments["path"], maximum: maximumPathLength),
                  !path.hasPrefix("/"),
                  !path.split(separator: "/", omittingEmptySubsequences: false).contains(".."),
                  let content = arguments["content"] as? String else {
                return .failure(.invalidArguments)
            }
            let encoding: String
            if let rawEnc = arguments["encoding"] {
                guard let value = rawEnc as? String, value == "utf8" || value == "base64" else {
                    return .failure(.invalidArguments)
                }
                encoding = value
            } else {
                encoding = "utf8"
            }
            let mode: String
            if let rawMode = arguments["mode"] {
                guard let value = rawMode as? String, ["overwrite", "append", "create_exclusive"].contains(value) else {
                    return .failure(.invalidArguments)
                }
                mode = value
            } else {
                mode = "overwrite"
            }
            if encoding == "base64" {
                guard let decoded = Data(base64Encoded: content),
                      decoded.count <= Wave2FileConstants.maxSingleWriteBytes else {
                    return .failure(.invalidArguments)
                }
            } else {
                guard !content.contains("\0"),
                      content.utf8.count <= Wave2FileConstants.maxSingleWriteBytes else {
                    return .failure(.invalidArguments)
                }
            }
            payload = .fileWrite(rootID: rootID, path: path, content: content, encoding: encoding, mode: mode)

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
            guard Set(arguments.keys).isSubset(of: Set(["display_id", "max_width", "resolution", "format", "label", "save_path", "region", "zoom", "grid_overlay"])) else {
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
            let explicitMaxWidth: Int?
            if let rawWidth = arguments["max_width"] {
                guard let parsed = integerValue(
                    rawWidth,
                    min: ScreenCaptureResolutionPreset.minimumWidth,
                    max: ScreenCaptureResolutionPreset.maximumWidth
                ) else {
                    return .failure(.invalidArguments)
                }
                explicitMaxWidth = parsed
            } else {
                explicitMaxWidth = nil
            }
            let resolutionPresetRaw: String?
            if let rawPreset = arguments["resolution"] {
                guard let value = rawPreset as? String,
                      ScreenCaptureResolutionPreset(rawValue: value) != nil else {
                    return .failure(.invalidArguments)
                }
                resolutionPresetRaw = value
            } else {
                resolutionPresetRaw = nil
            }
            guard let maxWidth = ScreenCaptureResolutionPreset.resolveMaxWidth(
                explicitMaxWidth: explicitMaxWidth,
                resolutionPresetRaw: resolutionPresetRaw
            ) else {
                return .failure(.invalidArguments)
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
            let region: ScreenRegion?
            if let rawRegion = arguments["region"] {
                guard let parsed = parseRegion(rawRegion) else {
                    return .failure(.invalidArguments)
                }
                region = parsed
            } else {
                region = nil
            }
            let zoom: Double?
            if let rawZoom = arguments["zoom"] {
                guard let parsed = finiteDouble(rawZoom, min: 1.0, max: 4.0) else {
                    return .failure(.invalidArguments)
                }
                zoom = parsed
            } else {
                zoom = nil
            }
            let gridOverlay: Bool
            if let rawGrid = arguments["grid_overlay"] {
                guard let flag = booleanValue(rawGrid) else {
                    return .failure(.invalidArguments)
                }
                gridOverlay = flag
            } else {
                gridOverlay = false
            }
            payload = .screenCapture(
                displayID: displayID,
                maxWidth: maxWidth,
                format: format,
                label: label,
                savePath: savePath,
                region: region,
                zoom: zoom,
                gridOverlay: gridOverlay
            )

        case .guiClick:
            guard Set(arguments.keys).isSubset(of: Set(["x", "y", "button", "modifiers", "coordinate_space", "capture_id", "display_generation", "auto_click_through"])),
                  let x = finiteCoordinate(arguments["x"]),
                  let y = finiteCoordinate(arguments["y"]),
                  let coordinateSpace = parseCoordinateSpace(arguments["coordinate_space"]),
                  let displayGenerationResult = parseDisplayGeneration(arguments["display_generation"]),
                  let captureIDResult = parseOptionalToken(arguments["capture_id"], maxLength: 64) else {
                return .failure(.invalidArguments)
            }
            let button: String
            if let rawButton = arguments["button"] {
                guard let value = rawButton as? String,
                      ["left", "right", "middle", "double", "triple"].contains(value) else {
                    return .failure(.invalidArguments)
                }
                button = value
            } else {
                button = "left"
            }
            let autoClickThrough: Bool
            if let rawAuto = arguments["auto_click_through"] {
                guard let flag = booleanValue(rawAuto) else {
                    return .failure(.invalidArguments)
                }
                autoClickThrough = flag
            } else {
                autoClickThrough = false
            }
            guard let modifiers = parseModifiers(arguments["modifiers"]) else {
                return .failure(.invalidArguments)
            }
            payload = .guiClick(
                x: x,
                y: y,
                button: button,
                modifiers: modifiers,
                coordinateSpace: coordinateSpace,
                displayGeneration: displayGenerationResult,
                captureID: captureIDResult,
                autoClickThrough: autoClickThrough
            )

        case .guiDrag:
            guard Set(arguments.keys).isSubset(of: Set(["start_x", "start_y", "end_x", "end_y", "points", "interpolation", "button", "duration_ms", "coordinate_space", "capture_id", "display_generation"])),
                  let coordinateSpace = parseCoordinateSpace(arguments["coordinate_space"]),
                  let displayGenerationResult = parseDisplayGeneration(arguments["display_generation"]),
                  let captureIDResult = parseOptionalToken(arguments["capture_id"], maxLength: 64) else {
                return .failure(.invalidArguments)
            }
            let waypoints: [GUIWaypoint]
            if let rawPoints = arguments["points"] {
                guard let list = rawPoints as? [[String: Any]],
                      list.count >= 2,
                      list.count <= 64 else {
                    return .failure(.invalidArguments)
                }
                var parsedPoints: [GUIWaypoint] = []
                parsedPoints.reserveCapacity(list.count)
                for item in list {
                    guard Set(item.keys) == Set(["x", "y"]),
                          let px = finiteCoordinate(item["x"]),
                          let py = finiteCoordinate(item["y"]) else {
                        return .failure(.invalidArguments)
                    }
                    let wp = GUIWaypoint(x: px, y: py)
                    guard wp.isValid else { return .failure(.invalidArguments) }
                    parsedPoints.append(wp)
                }
                waypoints = parsedPoints
            } else {
                guard let startX = finiteCoordinate(arguments["start_x"]),
                      let startY = finiteCoordinate(arguments["start_y"]),
                      let endX = finiteCoordinate(arguments["end_x"]),
                      let endY = finiteCoordinate(arguments["end_y"]) else {
                    return .failure(.invalidArguments)
                }
                waypoints = [GUIWaypoint(x: startX, y: startY), GUIWaypoint(x: endX, y: endY)]
            }
            let interpolation: String
            if let rawInterp = arguments["interpolation"] {
                guard let value = rawInterp as? String, value == "linear" || value == "smooth" else {
                    return .failure(.invalidArguments)
                }
                interpolation = value
            } else {
                interpolation = "linear"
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
                points: waypoints,
                button: button,
                durationMs: durationMs,
                interpolation: interpolation,
                coordinateSpace: coordinateSpace,
                displayGeneration: displayGenerationResult,
                captureID: captureIDResult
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
            guard Set(arguments.keys).isSubset(of: Set(["x", "y", "delta_x", "delta_y", "direction", "amount", "coordinate_space", "capture_id", "display_generation"])),
                  let x = finiteCoordinate(arguments["x"]),
                  let y = finiteCoordinate(arguments["y"]),
                  let coordinateSpace = parseCoordinateSpace(arguments["coordinate_space"]),
                  let displayGenerationResult = parseDisplayGeneration(arguments["display_generation"]),
                  let captureIDResult = parseOptionalToken(arguments["capture_id"], maxLength: 64) else {
                return .failure(.invalidArguments)
            }
            let direction: String?
            if let rawDir = arguments["direction"] {
                guard let value = rawDir as? String,
                      ["up", "down", "left", "right"].contains(value) else {
                    return .failure(.invalidArguments)
                }
                direction = value
            } else {
                direction = nil
            }
            let amount: Int?
            if let rawAmount = arguments["amount"] {
                guard let parsed = integerValue(rawAmount, min: 1, max: 100) else {
                    return .failure(.invalidArguments)
                }
                amount = parsed
            } else {
                amount = nil
            }
            let rawDeltaX: Int?
            if let rawDX = arguments["delta_x"] {
                guard let parsed = integerValue(rawDX, min: -1_000, max: 1_000) else {
                    return .failure(.invalidArguments)
                }
                rawDeltaX = parsed
            } else {
                rawDeltaX = nil
            }
            let rawDeltaY: Int?
            if let rawDY = arguments["delta_y"] {
                guard let parsed = integerValue(rawDY, min: -1_000, max: 1_000) else {
                    return .failure(.invalidArguments)
                }
                rawDeltaY = parsed
            } else {
                rawDeltaY = nil
            }
            guard let resolved = GUIScrollTranslator.resolve(
                direction: direction,
                amount: amount,
                deltaX: rawDeltaX,
                deltaY: rawDeltaY
            ) else {
                return .failure(.invalidArguments)
            }
            payload = .guiScroll(
                x: x,
                y: y,
                deltaX: resolved.deltaX,
                deltaY: resolved.deltaY,
                coordinateSpace: coordinateSpace,
                displayGeneration: displayGenerationResult,
                captureID: captureIDResult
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
            guard Set(arguments.keys).isSubset(of: Set(["source_root", "relative_path", "target_path", "purpose", "idempotency_key", "recursive", "exclude_patterns", "max_total_bytes"])),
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
            let recursive: Bool
            if let rawRec = arguments["recursive"] {
                guard let flag = booleanValue(rawRec) else { return .failure(.invalidArguments) }
                recursive = flag
            } else {
                recursive = false
            }
            guard let excludePatterns = parseExcludePatterns(arguments["exclude_patterns"]),
                  let maxTotalBytes = parseBridgeMaxBytes(arguments["max_total_bytes"]) else {
                return .failure(.invalidArguments)
            }
            payload = .bridgePushToTarget(
                sourceRoot: sourceRoot,
                relativePath: relativePath,
                targetPath: targetPath,
                purpose: purpose.trimmingCharacters(in: .whitespacesAndNewlines),
                idempotencyKey: idempotencyKey,
                recursive: recursive,
                excludePatterns: excludePatterns,
                maxTotalBytes: maxTotalBytes
            )

        case .bridgePullFromTarget:
            guard Set(arguments.keys).isSubset(of: Set(["target_path", "destination_root", "relative_path", "purpose", "idempotency_key", "recursive", "exclude_patterns", "max_total_bytes"])),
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
            let recursive: Bool
            if let rawRec = arguments["recursive"] {
                guard let flag = booleanValue(rawRec) else { return .failure(.invalidArguments) }
                recursive = flag
            } else {
                recursive = false
            }
            guard let excludePatterns = parseExcludePatterns(arguments["exclude_patterns"]),
                  let maxTotalBytes = parseBridgeMaxBytes(arguments["max_total_bytes"]) else {
                return .failure(.invalidArguments)
            }
            payload = .bridgePullFromTarget(
                targetPath: targetPath,
                destinationRoot: destinationRoot,
                relativePath: relativePath,
                purpose: purpose.trimmingCharacters(in: .whitespacesAndNewlines),
                idempotencyKey: idempotencyKey,
                recursive: recursive,
                excludePatterns: excludePatterns,
                maxTotalBytes: maxTotalBytes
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

        case .guiInspect:
            guard Set(arguments.keys).isSubset(of: Set(["app_bundle_id", "window_title", "max_depth", "max_elements", "interactive_only", "region"])),
                  let appBundleResult = parseOptionalIdentifier(arguments["app_bundle_id"]),
                  let windowTitleResult = parseOptionalBoundedString(arguments["window_title"], maximum: 256) else {
                return .failure(.invalidArguments)
            }
            let maxDepth: Int
            if let rawDepth = arguments["max_depth"] {
                guard let parsed = integerValue(rawDepth, min: 1, max: 10) else {
                    return .failure(.invalidArguments)
                }
                maxDepth = parsed
            } else {
                maxDepth = 5
            }
            let maxElements: Int
            if let rawElements = arguments["max_elements"] {
                guard let parsed = integerValue(rawElements, min: 1, max: 300) else {
                    return .failure(.invalidArguments)
                }
                maxElements = parsed
            } else {
                maxElements = 120
            }
            let interactiveOnly: Bool
            if let rawInteractive = arguments["interactive_only"] {
                guard let flag = booleanValue(rawInteractive) else {
                    return .failure(.invalidArguments)
                }
                interactiveOnly = flag
            } else {
                interactiveOnly = true
            }
            let region: ScreenRegion?
            if let rawRegion = arguments["region"] {
                guard let parsed = parseRegion(rawRegion) else {
                    return .failure(.invalidArguments)
                }
                region = parsed
            } else {
                region = nil
            }
            payload = .guiInspect(
                appBundleID: appBundleResult,
                windowTitle: windowTitleResult,
                maxDepth: maxDepth,
                maxElements: maxElements,
                interactiveOnly: interactiveOnly,
                region: region
            )

        case .guiClickElement:
            guard Set(arguments.keys).isSubset(of: Set(["element_id", "snapshot_id", "selector", "button", "fallback_to_center_click"])),
                  let elementIDResult = parseOptionalToken(arguments["element_id"], maxLength: 64),
                  let snapshotIDResult = parseOptionalToken(arguments["snapshot_id"], maxLength: 64) else {
                return .failure(.invalidArguments)
            }
            let selector: GUIElementSelector?
            if let rawSel = arguments["selector"] {
                guard let parsed = parseSelector(rawSel) else {
                    return .failure(.invalidArguments)
                }
                selector = parsed
            } else {
                selector = nil
            }
            guard elementIDResult != nil || (selector?.hasCriteria == true) else {
                return .failure(.invalidArguments)
            }
            let button: String
            if let rawBtn = arguments["button"] {
                guard let value = rawBtn as? String, ["left", "right", "double"].contains(value) else {
                    return .failure(.invalidArguments)
                }
                button = value
            } else {
                button = "left"
            }
            let fallbackToCenterClick: Bool
            if let rawFallback = arguments["fallback_to_center_click"] {
                guard let flag = booleanValue(rawFallback) else {
                    return .failure(.invalidArguments)
                }
                fallbackToCenterClick = flag
            } else {
                fallbackToCenterClick = true
            }
            payload = .guiClickElement(
                elementID: elementIDResult,
                snapshotID: snapshotIDResult,
                selector: selector,
                button: button,
                fallbackToCenterClick: fallbackToCenterClick
            )

        case .guiTypeElement:
            guard Set(arguments.keys).isSubset(of: Set(["element_id", "snapshot_id", "selector", "text", "clear_first", "press_enter"])),
                  let elementIDResult = parseOptionalToken(arguments["element_id"], maxLength: 64),
                  let snapshotIDResult = parseOptionalToken(arguments["snapshot_id"], maxLength: 64),
                  let text = boundedString(arguments["text"], maximum: maximumGUITypeLength) else {
                return .failure(.invalidArguments)
            }
            let selector: GUIElementSelector?
            if let rawSel = arguments["selector"] {
                guard let parsed = parseSelector(rawSel) else {
                    return .failure(.invalidArguments)
                }
                selector = parsed
            } else {
                selector = nil
            }
            guard elementIDResult != nil || (selector?.hasCriteria == true) else {
                return .failure(.invalidArguments)
            }
            let clearFirst: Bool
            if let rawClear = arguments["clear_first"] {
                guard let flag = booleanValue(rawClear) else {
                    return .failure(.invalidArguments)
                }
                clearFirst = flag
            } else {
                clearFirst = false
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
            payload = .guiTypeElement(
                elementID: elementIDResult,
                snapshotID: snapshotIDResult,
                selector: selector,
                text: text,
                clearFirst: clearFirst,
                pressEnter: pressEnter
            )

        case .screenOCR:
            guard Set(arguments.keys).isSubset(of: Set(["display_id", "region", "recognition_level", "languages"])) else {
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
            let region: ScreenRegion?
            if let rawRegion = arguments["region"] {
                guard let parsed = parseRegion(rawRegion) else {
                    return .failure(.invalidArguments)
                }
                region = parsed
            } else {
                region = nil
            }
            let level: String
            if let rawLevel = arguments["recognition_level"] {
                guard let value = rawLevel as? String, value == "fast" || value == "accurate" else {
                    return .failure(.invalidArguments)
                }
                level = value
            } else {
                level = "accurate"
            }
            let languages: [String]?
            if let rawLangs = arguments["languages"] {
                guard let list = rawLangs as? [String],
                      !list.isEmpty,
                      list.count <= 8,
                      list.allSatisfy({
                          let t = $0.trimmingCharacters(in: .whitespacesAndNewlines)
                          return !t.isEmpty && t.count <= 32 && !$0.contains("\0")
                      }) else {
                    return .failure(.invalidArguments)
                }
                languages = list.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            } else {
                languages = nil
            }
            payload = .screenOCR(displayID: displayID, region: region, recognitionLevel: level, languages: languages)

        case .screenWaitFor:
            guard Set(arguments.keys).isSubset(of: Set(["condition", "query", "region", "timeout_seconds", "poll_interval_ms"])),
                  let condition = arguments["condition"] as? String,
                  ["text", "element", "pixel_change", "window_title"].contains(condition),
                  let queryResult = parseOptionalBoundedString(arguments["query"], maximum: 512) else {
                return .failure(.invalidArguments)
            }
            if condition != "pixel_change" && (queryResult?.isEmpty ?? true) {
                return .failure(.invalidArguments)
            }
            let region: ScreenRegion?
            if let rawRegion = arguments["region"] {
                guard let parsed = parseRegion(rawRegion) else {
                    return .failure(.invalidArguments)
                }
                region = parsed
            } else {
                region = nil
            }
            let timeoutSeconds: Double
            if let rawTimeout = arguments["timeout_seconds"] {
                guard let parsed = finiteDouble(rawTimeout, min: 0.5, max: 30.0) else {
                    return .failure(.invalidArguments)
                }
                timeoutSeconds = parsed
            } else {
                timeoutSeconds = 10.0
            }
            let pollIntervalMs: Int
            if let rawPoll = arguments["poll_interval_ms"] {
                guard let parsed = integerValue(rawPoll, min: 200, max: 5_000) else {
                    return .failure(.invalidArguments)
                }
                pollIntervalMs = parsed
            } else {
                pollIntervalMs = 400
            }
            payload = .screenWaitFor(
                condition: condition,
                query: queryResult,
                region: region,
                timeoutSeconds: timeoutSeconds,
                pollIntervalMs: pollIntervalMs
            )

        case .appList:
            guard arguments.isEmpty else {
                return .failure(.invalidArguments)
            }
            payload = .appList

        case .appQuit:
            guard Set(arguments.keys).isSubset(of: Set(["bundle_identifier", "force"])),
                  let bundleIdentifier = boundedString(arguments["bundle_identifier"], maximum: maximumIdentifierLength),
                  bundleIdentifier.range(
                    of: #"^[A-Za-z0-9][A-Za-z0-9._+-]*$"#,
                    options: .regularExpression
                  ) != nil else {
                return .failure(.invalidArguments)
            }
            let force: Bool
            if let rawForce = arguments["force"] {
                guard let flag = booleanValue(rawForce) else {
                    return .failure(.invalidArguments)
                }
                force = flag
            } else {
                force = false
            }
            payload = .appQuit(bundleIdentifier: bundleIdentifier, force: force)

        case .windowList:
            guard Set(arguments.keys).isSubset(of: Set(["app_bundle_id", "include_minimized"])),
                  let appBundleResult = parseOptionalIdentifier(arguments["app_bundle_id"]) else {
                return .failure(.invalidArguments)
            }
            let includeMinimized: Bool
            if let rawMin = arguments["include_minimized"] {
                guard let flag = booleanValue(rawMin) else {
                    return .failure(.invalidArguments)
                }
                includeMinimized = flag
            } else {
                includeMinimized = false
            }
            payload = .windowList(appBundleID: appBundleResult, includeMinimized: includeMinimized)

        case .windowFocus:
            guard Set(arguments.keys).isSubset(of: Set(["window_id", "app_bundle_id", "title_contains"])),
                  let target = parseWindowTarget(arguments),
                  target.windowID != nil || target.appBundleID != nil else {
                return .failure(.invalidArguments)
            }
            payload = .windowFocus(windowID: target.windowID, appBundleID: target.appBundleID, titleContains: target.titleContains)

        case .windowMove:
            guard Set(arguments.keys).isSubset(of: Set(["window_id", "app_bundle_id", "title_contains", "x", "y", "destination"])),
                  let target = parseWindowTarget(arguments),
                  target.windowID != nil || target.appBundleID != nil else {
                return .failure(.invalidArguments)
            }
            let destination: String?
            if let rawDest = arguments["destination"] {
                guard let value = rawDest as? String, value == "local" || value == "virtual_display" else {
                    return .failure(.invalidArguments)
                }
                destination = value
            } else {
                destination = nil
            }
            let targetX = arguments["x"].flatMap { finiteCoordinate($0) }
            let targetY = arguments["y"].flatMap { finiteCoordinate($0) }
            if destination == nil {
                guard targetX != nil, targetY != nil else {
                    return .failure(.invalidArguments)
                }
            }
            if (arguments["x"] != nil && targetX == nil) || (arguments["y"] != nil && targetY == nil) {
                return .failure(.invalidArguments)
            }
            payload = .windowMove(
                windowID: target.windowID,
                appBundleID: target.appBundleID,
                titleContains: target.titleContains,
                x: targetX,
                y: targetY,
                destination: destination
            )

        case .windowResize:
            guard Set(arguments.keys).isSubset(of: Set(["window_id", "app_bundle_id", "title_contains", "width", "height"])),
                  let target = parseWindowTarget(arguments),
                  target.windowID != nil || target.appBundleID != nil,
                  let width = finiteDouble(arguments["width"], min: 100, max: 7_680),
                  let height = finiteDouble(arguments["height"], min: 100, max: 4_320) else {
                return .failure(.invalidArguments)
            }
            payload = .windowResize(
                windowID: target.windowID,
                appBundleID: target.appBundleID,
                titleContains: target.titleContains,
                width: width,
                height: height
            )

        case .windowMinimize:
            guard Set(arguments.keys).isSubset(of: Set(["window_id", "app_bundle_id", "title_contains", "minimized"])),
                  let target = parseWindowTarget(arguments),
                  target.windowID != nil || target.appBundleID != nil else {
                return .failure(.invalidArguments)
            }
            let minimized: Bool
            if let rawMin = arguments["minimized"] {
                guard let flag = booleanValue(rawMin) else {
                    return .failure(.invalidArguments)
                }
                minimized = flag
            } else {
                minimized = true
            }
            payload = .windowMinimize(
                windowID: target.windowID,
                appBundleID: target.appBundleID,
                titleContains: target.titleContains,
                minimized: minimized
            )

        case .guiMove:
            guard Set(arguments.keys).isSubset(of: Set(["x", "y", "dwell_ms", "coordinate_space", "capture_id", "display_generation"])),
                  let x = finiteCoordinate(arguments["x"]),
                  let y = finiteCoordinate(arguments["y"]),
                  let coordinateSpace = parseCoordinateSpace(arguments["coordinate_space"]),
                  let displayGenerationResult = parseDisplayGeneration(arguments["display_generation"]),
                  let captureIDResult = parseOptionalToken(arguments["capture_id"], maxLength: 64) else {
                return .failure(.invalidArguments)
            }
            let dwellMs: Int
            if let rawDwell = arguments["dwell_ms"] {
                guard let parsed = integerValue(rawDwell, min: 0, max: 3_000) else {
                    return .failure(.invalidArguments)
                }
                dwellMs = parsed
            } else {
                dwellMs = 0
            }
            payload = .guiMove(
                x: x,
                y: y,
                dwellMs: dwellMs,
                coordinateSpace: coordinateSpace,
                displayGeneration: displayGenerationResult,
                captureID: captureIDResult
            )

        case .guiMouseDown:
            guard Set(arguments.keys).isSubset(of: Set(["x", "y", "button", "modifiers", "max_hold_seconds", "coordinate_space", "capture_id", "display_generation"])),
                  let x = finiteCoordinate(arguments["x"]),
                  let y = finiteCoordinate(arguments["y"]),
                  let coordinateSpace = parseCoordinateSpace(arguments["coordinate_space"]),
                  let displayGenerationResult = parseDisplayGeneration(arguments["display_generation"]),
                  let captureIDResult = parseOptionalToken(arguments["capture_id"], maxLength: 64),
                  let modifiers = parseModifiers(arguments["modifiers"]) else {
                return .failure(.invalidArguments)
            }
            let button: String
            if let rawBtn = arguments["button"] {
                guard let value = rawBtn as? String, ["left", "right", "middle"].contains(value) else {
                    return .failure(.invalidArguments)
                }
                button = value
            } else {
                button = "left"
            }
            let maxHoldSeconds: Double?
            if let rawHold = arguments["max_hold_seconds"] {
                guard let parsed = finiteDouble(rawHold, min: 0.1, max: 30.0) else {
                    return .failure(.invalidArguments)
                }
                maxHoldSeconds = parsed
            } else {
                maxHoldSeconds = nil
            }
            payload = .guiMouseDown(
                x: x,
                y: y,
                button: button,
                modifiers: modifiers,
                maxHoldSeconds: maxHoldSeconds,
                coordinateSpace: coordinateSpace,
                displayGeneration: displayGenerationResult,
                captureID: captureIDResult
            )

        case .guiMouseUp:
            guard Set(arguments.keys).isSubset(of: Set(["x", "y", "button", "modifiers", "coordinate_space", "capture_id", "display_generation"])),
                  let x = finiteCoordinate(arguments["x"]),
                  let y = finiteCoordinate(arguments["y"]),
                  let coordinateSpace = parseCoordinateSpace(arguments["coordinate_space"]),
                  let displayGenerationResult = parseDisplayGeneration(arguments["display_generation"]),
                  let captureIDResult = parseOptionalToken(arguments["capture_id"], maxLength: 64),
                  let modifiers = parseModifiers(arguments["modifiers"]) else {
                return .failure(.invalidArguments)
            }
            let button: String
            if let rawBtn = arguments["button"] {
                guard let value = rawBtn as? String, ["left", "right", "middle"].contains(value) else {
                    return .failure(.invalidArguments)
                }
                button = value
            } else {
                button = "left"
            }
            payload = .guiMouseUp(
                x: x,
                y: y,
                button: button,
                modifiers: modifiers,
                coordinateSpace: coordinateSpace,
                displayGeneration: displayGenerationResult,
                captureID: captureIDResult
            )

        case .guiKeyDown:
            guard Set(arguments.keys).isSubset(of: Set(["key", "max_hold_seconds"])),
                  let key = boundedString(arguments["key"], maximum: 32),
                  !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .failure(.invalidArguments)
            }
            let maxHoldSeconds: Double?
            if let rawHold = arguments["max_hold_seconds"] {
                guard let parsed = finiteDouble(rawHold, min: 0.1, max: 30.0) else {
                    return .failure(.invalidArguments)
                }
                maxHoldSeconds = parsed
            } else {
                maxHoldSeconds = nil
            }
            payload = .guiKeyDown(key: key.trimmingCharacters(in: .whitespacesAndNewlines), maxHoldSeconds: maxHoldSeconds)

        case .guiKeyUp:
            guard Set(arguments.keys) == Set(["key"]),
                  let key = boundedString(arguments["key"], maximum: 32),
                  !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .failure(.invalidArguments)
            }
            payload = .guiKeyUp(key: key.trimmingCharacters(in: .whitespacesAndNewlines))

        case .guiCursor:
            guard arguments.isEmpty else {
                return .failure(.invalidArguments)
            }
            payload = .guiCursor

        case .clipboardRead:
            guard Set(arguments.keys).isSubset(of: Set(["scope"])) else {
                return .failure(.invalidArguments)
            }
            let scope: String
            if let rawScope = arguments["scope"] {
                guard let value = rawScope as? String, value == "agent" || value == "host" else {
                    return .failure(.invalidArguments)
                }
                scope = value
            } else {
                scope = "agent"
            }
            payload = .clipboardRead(scope: scope)

        case .clipboardWrite:
            guard Set(arguments.keys).isSubset(of: Set(["text", "scope"])),
                  let text = boundedString(arguments["text"], maximum: maximumGUITypeLength) else {
                return .failure(.invalidArguments)
            }
            let scope: String
            if let rawScope = arguments["scope"] {
                guard let value = rawScope as? String, value == "agent" || value == "host" else {
                    return .failure(.invalidArguments)
                }
                scope = value
            } else {
                scope = "agent"
            }
            payload = .clipboardWrite(text: text, scope: scope)

        case .browserNavigate:
            guard Set(arguments.keys).isSubset(of: Set(["action", "url", "tab_id", "browser"])),
                  let browser = parseBrowserKind(arguments["browser"]) else {
                return .failure(.invalidArguments)
            }
            let action: String
            if let rawAction = arguments["action"] {
                guard let s = rawAction as? String,
                      BrowserNavigationAction(rawValue: s) != nil else {
                    return .failure(.invalidArguments)
                }
                action = s
            } else {
                action = "goto"
            }
            guard let urlRes = parseOptionalBoundedString(arguments["url"], maximum: 8_192),
                  let tabRes = parseOptionalToken(arguments["tab_id"], maxLength: 256) else {
                return .failure(.invalidArguments)
            }
            if action == "goto", (urlRes == nil || urlRes?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true) {
                return .failure(.invalidArguments)
            }
            if action == "switch_tab", tabRes == nil {
                return .failure(.invalidArguments)
            }
            payload = .browserNavigate(action: action, url: urlRes, tabID: tabRes, browser: browser)

        case .browserReadDOM:
            guard Set(arguments.keys).isSubset(of: Set(["mode", "selector", "max_elements", "max_chars", "browser"])),
                  let browser = parseBrowserKind(arguments["browser"]),
                  let selRes = parseOptionalBoundedString(arguments["selector"], maximum: 512) else {
                return .failure(.invalidArguments)
            }
            let mode: String
            if let rawMode = arguments["mode"] {
                guard let s = rawMode as? String, BrowserDOMReadMode(rawValue: s) != nil else {
                    return .failure(.invalidArguments)
                }
                mode = s
            } else {
                mode = "interactive"
            }
            let maxElements: Int
            if let rawME = arguments["max_elements"] {
                guard let parsed = integerValue(rawME, min: 1, max: 300) else { return .failure(.invalidArguments) }
                maxElements = parsed
            } else {
                maxElements = 150
            }
            let maxChars: Int
            if let rawMC = arguments["max_chars"] {
                guard let parsed = integerValue(rawMC, min: 256, max: 64_000) else { return .failure(.invalidArguments) }
                maxChars = parsed
            } else {
                maxChars = 16_000
            }
            payload = .browserReadDOM(mode: mode, selector: selRes, maxElements: maxElements, maxChars: maxChars, browser: browser)

        case .browserClick:
            guard Set(arguments.keys).isSubset(of: Set(["ref_id", "snapshot_id", "selector", "text_contains", "browser"])),
                  let browser = parseBrowserKind(arguments["browser"]),
                  let refRes = parseOptionalToken(arguments["ref_id"], maxLength: 64),
                  let snapRes = parseOptionalToken(arguments["snapshot_id"], maxLength: 64),
                  let selRes = parseOptionalBoundedString(arguments["selector"], maximum: 512),
                  let textRes = parseOptionalBoundedString(arguments["text_contains"], maximum: 256) else {
                return .failure(.invalidArguments)
            }
            guard refRes != nil || (selRes?.isEmpty == false) || (textRes?.isEmpty == false) else {
                return .failure(.invalidArguments)
            }
            payload = .browserClick(refID: refRes, snapshotID: snapRes, selector: selRes, textContains: textRes, browser: browser)

        case .browserFill:
            guard Set(arguments.keys).isSubset(of: Set(["ref_id", "snapshot_id", "selector", "value", "clear_first", "submit", "browser"])),
                  let browser = parseBrowserKind(arguments["browser"]),
                  let refRes = parseOptionalToken(arguments["ref_id"], maxLength: 64),
                  let snapRes = parseOptionalToken(arguments["snapshot_id"], maxLength: 64),
                  let selRes = parseOptionalBoundedString(arguments["selector"], maximum: 512),
                  let value = arguments["value"] as? String,
                  value.count <= maximumGUITypeLength,
                  !value.contains("\0") else {
                return .failure(.invalidArguments)
            }
            guard refRes != nil || (selRes?.isEmpty == false) else {
                return .failure(.invalidArguments)
            }
            let clearFirst: Bool
            if let rawCF = arguments["clear_first"] {
                guard let flag = booleanValue(rawCF) else { return .failure(.invalidArguments) }
                clearFirst = flag
            } else {
                clearFirst = true
            }
            let submit: Bool
            if let rawSub = arguments["submit"] {
                guard let flag = booleanValue(rawSub) else { return .failure(.invalidArguments) }
                submit = flag
            } else {
                submit = false
            }
            payload = .browserFill(refID: refRes, snapshotID: snapRes, selector: selRes, value: value, clearFirst: clearFirst, submit: submit, browser: browser)

        case .browserEvalJS:
            guard Set(arguments.keys).isSubset(of: Set(["expression", "timeout_ms", "browser"])),
                  let browser = parseBrowserKind(arguments["browser"]),
                  let expr = boundedString(arguments["expression"], maximum: 16_384),
                  !expr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .failure(.invalidArguments)
            }
            let timeoutMs: Int
            if let rawTO = arguments["timeout_ms"] {
                guard let parsed = integerValue(rawTO, min: 100, max: 15_000) else { return .failure(.invalidArguments) }
                timeoutMs = parsed
            } else {
                timeoutMs = 5_000
            }
            payload = .browserEvalJS(expression: expr, timeoutMs: timeoutMs, browser: browser)

        case .fileStat:
            guard Set(arguments.keys).isSubset(of: Set(["root_id", "path", "include_sha256"])),
                  let rootID = boundedString(arguments["root_id"], maximum: maximumIdentifierLength),
                  let path = boundedString(arguments["path"], maximum: maximumPathLength),
                  !path.hasPrefix("/"),
                  !path.split(separator: "/", omittingEmptySubsequences: false).contains("..") else {
                return .failure(.invalidArguments)
            }
            let includeSHA: Bool
            if let rawSHA = arguments["include_sha256"] {
                guard let flag = booleanValue(rawSHA) else { return .failure(.invalidArguments) }
                includeSHA = flag
            } else {
                includeSHA = false
            }
            payload = .fileStat(rootID: rootID, path: path, includeSHA256: includeSHA)

        case .fileMkdir:
            guard Set(arguments.keys).isSubset(of: Set(["root_id", "path", "recursive"])),
                  let rootID = boundedString(arguments["root_id"], maximum: maximumIdentifierLength),
                  let path = boundedString(arguments["path"], maximum: maximumPathLength),
                  ProjectWorkspaceSecurity.validatedRelativeComponents(path)?.isEmpty == false else {
                return .failure(.invalidArguments)
            }
            let recursive: Bool
            if let rawRec = arguments["recursive"] {
                guard let flag = booleanValue(rawRec) else { return .failure(.invalidArguments) }
                recursive = flag
            } else {
                recursive = true
            }
            payload = .fileMkdir(rootID: rootID, path: path, recursive: recursive)

        case .fileCopy:
            guard Set(arguments.keys).isSubset(of: Set(["source_root_id", "source_path", "destination_root_id", "destination_path", "overwrite"])),
                  let srcRoot = boundedString(arguments["source_root_id"], maximum: maximumIdentifierLength),
                  let srcPath = boundedString(arguments["source_path"], maximum: maximumPathLength),
                  ProjectWorkspaceSecurity.validatedRelativeComponents(srcPath)?.isEmpty == false,
                  let dstRoot = boundedString(arguments["destination_root_id"], maximum: maximumIdentifierLength),
                  let dstPath = boundedString(arguments["destination_path"], maximum: maximumPathLength),
                  ProjectWorkspaceSecurity.validatedRelativeComponents(dstPath)?.isEmpty == false else {
                return .failure(.invalidArguments)
            }
            let overwrite: Bool
            if let rawOW = arguments["overwrite"] {
                guard let flag = booleanValue(rawOW) else { return .failure(.invalidArguments) }
                overwrite = flag
            } else {
                overwrite = false
            }
            payload = .fileCopy(sourceRootID: srcRoot, sourcePath: srcPath, destinationRootID: dstRoot, destinationPath: dstPath, overwrite: overwrite)

        case .fileRename:
            guard Set(arguments.keys).isSubset(of: Set(["root_id", "source_path", "destination_path", "overwrite"])),
                  let rootID = boundedString(arguments["root_id"], maximum: maximumIdentifierLength),
                  let srcPath = boundedString(arguments["source_path"], maximum: maximumPathLength),
                  ProjectWorkspaceSecurity.validatedRelativeComponents(srcPath)?.isEmpty == false,
                  let dstPath = boundedString(arguments["destination_path"], maximum: maximumPathLength),
                  ProjectWorkspaceSecurity.validatedRelativeComponents(dstPath)?.isEmpty == false else {
                return .failure(.invalidArguments)
            }
            let overwrite: Bool
            if let rawOW = arguments["overwrite"] {
                guard let flag = booleanValue(rawOW) else { return .failure(.invalidArguments) }
                overwrite = flag
            } else {
                overwrite = false
            }
            payload = .fileRename(rootID: rootID, sourcePath: srcPath, destinationPath: dstPath, overwrite: overwrite)

        case .fileEdit:
            guard Set(arguments.keys).isSubset(of: Set(["root_id", "path", "old_text", "new_text", "replace_all", "start_line", "end_line", "replacement", "expected_sha256"])),
                  let rootID = boundedString(arguments["root_id"], maximum: maximumIdentifierLength),
                  let path = boundedString(arguments["path"], maximum: maximumPathLength),
                  ProjectWorkspaceSecurity.validatedRelativeComponents(path)?.isEmpty == false else {
                return .failure(.invalidArguments)
            }
            let expectedSHA: String?
            if let rawSHA = arguments["expected_sha256"] {
                guard let s = boundedString(rawSHA, maximum: 128),
                      s.count == 64,
                      s.lowercased().unicodeScalars.allSatisfy({ ("0"..."9").contains($0) || ("a"..."f").contains($0) }) else {
                    return .failure(.invalidArguments)
                }
                expectedSHA = s.lowercased()
            } else {
                expectedSHA = nil
            }
            let hasExact = arguments["old_text"] != nil || arguments["new_text"] != nil || arguments["replace_all"] != nil
            let hasLines = arguments["start_line"] != nil || arguments["end_line"] != nil || arguments["replacement"] != nil
            guard hasExact != hasLines else {
                return .failure(.invalidArguments)
            }
            if hasExact {
                guard let oldText = arguments["old_text"] as? String, !oldText.isEmpty, !oldText.contains("\0"),
                      oldText.utf8.count <= Wave2FileConstants.maxSingleWriteBytes,
                      let newText = arguments["new_text"] as? String, !newText.contains("\0"),
                      newText.utf8.count <= Wave2FileConstants.maxSingleWriteBytes else {
                    return .failure(.invalidArguments)
                }
                let replaceAll: Bool
                if let rawRA = arguments["replace_all"] {
                    guard let flag = booleanValue(rawRA) else { return .failure(.invalidArguments) }
                    replaceAll = flag
                } else {
                    replaceAll = false
                }
                payload = .fileEdit(rootID: rootID, path: path, oldText: oldText, newText: newText, replaceAll: replaceAll, startLine: nil, endLine: nil, replacement: nil, expectedSHA256: expectedSHA)
            } else {
                guard let startLine = integerValue(arguments["start_line"], min: 1, max: 1_000_000),
                      let endLine = integerValue(arguments["end_line"], min: startLine, max: 1_000_000),
                      let replacement = arguments["replacement"] as? String,
                      !replacement.contains("\0"),
                      replacement.utf8.count <= Wave2FileConstants.maxSingleWriteBytes else {
                    return .failure(.invalidArguments)
                }
                payload = .fileEdit(rootID: rootID, path: path, oldText: nil, newText: nil, replaceAll: false, startLine: startLine, endLine: endLine, replacement: replacement, expectedSHA256: expectedSHA)
            }

        case .fileSearch:
            guard Set(arguments.keys).isSubset(of: Set(["root_id", "path", "pattern", "max_results", "max_depth"])),
                  let rootID = boundedString(arguments["root_id"], maximum: maximumIdentifierLength),
                  let pattern = boundedString(arguments["pattern"], maximum: 256),
                  !pattern.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .failure(.invalidArguments)
            }
            let path: String
            if let rawPath = arguments["path"] {
                guard let p = boundedString(rawPath, maximum: maximumPathLength),
                      ProjectWorkspaceSecurity.validatedRelativeComponents(p) != nil else {
                    return .failure(.invalidArguments)
                }
                path = p
            } else {
                path = "."
            }
            let maxResults: Int
            if let rawMR = arguments["max_results"] {
                guard let parsed = integerValue(rawMR, min: 1, max: 500) else { return .failure(.invalidArguments) }
                maxResults = parsed
            } else {
                maxResults = 100
            }
            let maxDepth: Int
            if let rawMD = arguments["max_depth"] {
                guard let parsed = integerValue(rawMD, min: 1, max: 16) else { return .failure(.invalidArguments) }
                maxDepth = parsed
            } else {
                maxDepth = 8
            }
            payload = .fileSearch(rootID: rootID, path: path, pattern: pattern, maxResults: maxResults, maxDepth: maxDepth)

        case .fileGrep:
            guard Set(arguments.keys).isSubset(of: Set(["root_id", "path", "query", "is_regex", "case_insensitive", "file_pattern", "max_matches"])),
                  let rootID = boundedString(arguments["root_id"], maximum: maximumIdentifierLength),
                  let query = boundedString(arguments["query"], maximum: 512),
                  let filePatternRes = parseOptionalBoundedString(arguments["file_pattern"], maximum: 256) else {
                return .failure(.invalidArguments)
            }
            let path: String
            if let rawPath = arguments["path"] {
                guard let p = boundedString(rawPath, maximum: maximumPathLength),
                      ProjectWorkspaceSecurity.validatedRelativeComponents(p) != nil else {
                    return .failure(.invalidArguments)
                }
                path = p
            } else {
                path = "."
            }
            let isRegex: Bool
            if let rawR = arguments["is_regex"] {
                guard let flag = booleanValue(rawR) else { return .failure(.invalidArguments) }
                isRegex = flag
            } else {
                isRegex = false
            }
            let caseInsensitive: Bool
            if let rawCI = arguments["case_insensitive"] {
                guard let flag = booleanValue(rawCI) else { return .failure(.invalidArguments) }
                caseInsensitive = flag
            } else {
                caseInsensitive = true
            }
            let maxMatches: Int
            if let rawMM = arguments["max_matches"] {
                guard let parsed = integerValue(rawMM, min: 1, max: 500) else { return .failure(.invalidArguments) }
                maxMatches = parsed
            } else {
                maxMatches = 100
            }
            payload = .fileGrep(rootID: rootID, path: path, query: query, isRegex: isRegex, caseInsensitive: caseInsensitive, filePattern: filePatternRes, maxMatches: maxMatches)

        case .terminalSpawn:
            guard Set(arguments.keys).isSubset(of: Set(["command", "working_directory", "cols", "rows", "ttl_seconds", "initial_wait_ms"])),
                  let rawCommand = arguments["command"] as? String,
                  !rawCommand.contains("\0"),
                  !rawCommand.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .failure(.invalidArguments)
            }
            guard rawCommand.count <= maximumCommandLength else {
                return .failure(.commandTooLong)
            }
            guard let wdRes = parseOptionalBoundedString(arguments["working_directory"], maximum: maximumPathLength) else {
                return .failure(.invalidArguments)
            }
            let cols: Int
            if let rawCols = arguments["cols"] {
                guard let parsed = integerValue(rawCols, min: 40, max: 300) else { return .failure(.invalidArguments) }
                cols = parsed
            } else {
                cols = 120
            }
            let rows: Int
            if let rawRows = arguments["rows"] {
                guard let parsed = integerValue(rawRows, min: 10, max: 120) else { return .failure(.invalidArguments) }
                rows = parsed
            } else {
                rows = 40
            }
            let ttlSeconds: Int
            if let rawTTL = arguments["ttl_seconds"] {
                guard let parsed = integerValue(rawTTL, min: 30, max: 1_800) else { return .failure(.invalidArguments) }
                ttlSeconds = parsed
            } else {
                ttlSeconds = 300
            }
            let initialWaitMs: Int
            if let rawWait = arguments["initial_wait_ms"] {
                guard let parsed = integerValue(rawWait, min: 0, max: 3_000) else { return .failure(.invalidArguments) }
                initialWaitMs = parsed
            } else {
                initialWaitMs = 250
            }
            payload = .terminalSpawn(command: rawCommand, workingDirectory: wdRes, cols: cols, rows: rows, ttlSeconds: ttlSeconds, initialWaitMs: initialWaitMs)

        case .terminalStdin:
            guard Set(arguments.keys).isSubset(of: Set(["session_id", "data", "append_newline", "signal"])),
                  let sessionID = boundedString(arguments["session_id"], maximum: 128),
                  !sessionID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .failure(.invalidArguments)
            }
            let inputData: String?
            if let rawData = arguments["data"] {
                guard let str = rawData as? String, !str.contains("\0"), str.count <= maximumCommandLength else {
                    return .failure(.invalidArguments)
                }
                inputData = str
            } else {
                inputData = nil
            }
            let appendNewline: Bool
            if let rawAN = arguments["append_newline"] {
                guard let flag = booleanValue(rawAN) else { return .failure(.invalidArguments) }
                appendNewline = flag
            } else {
                appendNewline = false
            }
            let signal: String?
            if let rawSig = arguments["signal"] {
                guard let s = rawSig as? String, PTYSignalKind(rawValue: s) != nil else {
                    return .failure(.invalidArguments)
                }
                signal = s
            } else {
                signal = nil
            }
            guard inputData != nil || signal != nil else {
                return .failure(.invalidArguments)
            }
            payload = .terminalStdin(sessionID: sessionID, data: inputData, appendNewline: appendNewline, signal: signal)

        case .terminalPoll:
            guard Set(arguments.keys).isSubset(of: Set(["session_id", "cursor", "wait_ms", "max_bytes", "terminate_if_done"])),
                  let sessionID = boundedString(arguments["session_id"], maximum: 128),
                  !sessionID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .failure(.invalidArguments)
            }
            let cursor: Int?
            if let rawCursor = arguments["cursor"] {
                guard let parsed = integerValue(rawCursor, min: 0, max: Int.max) else { return .failure(.invalidArguments) }
                cursor = parsed
            } else {
                cursor = nil
            }
            let waitMs: Int
            if let rawWait = arguments["wait_ms"] {
                guard let parsed = integerValue(rawWait, min: 0, max: 5_000) else { return .failure(.invalidArguments) }
                waitMs = parsed
            } else {
                waitMs = 0
            }
            let maxBytes: Int
            if let rawMB = arguments["max_bytes"] {
                guard let parsed = integerValue(rawMB, min: 256, max: 131_072) else { return .failure(.invalidArguments) }
                maxBytes = parsed
            } else {
                maxBytes = 32_768
            }
            let terminateIfDone: Bool
            if let rawTID = arguments["terminate_if_done"] {
                guard let flag = booleanValue(rawTID) else { return .failure(.invalidArguments) }
                terminateIfDone = flag
            } else {
                terminateIfDone = false
            }
            payload = .terminalPoll(sessionID: sessionID, cursor: cursor, waitMs: waitMs, maxBytes: maxBytes, terminateIfDone: terminateIfDone)

        case .macosApplescript:
            guard Set(arguments.keys).isSubset(of: Set(["script", "language", "target_bundle_id", "timeout_seconds"])),
                  let script = boundedString(arguments["script"], maximum: 16_384),
                  !script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .failure(.invalidArguments)
            }
            let language: String
            if let rawLang = arguments["language"] {
                guard let lang = rawLang as? String, AppleScriptLanguage(rawValue: lang) != nil else {
                    return .failure(.invalidArguments)
                }
                language = lang
            } else {
                language = AppleScriptLanguage.appleScript.rawValue
            }
            let targetBundleID: String?
            if let rawTarget = arguments["target_bundle_id"] {
                guard let bid = boundedString(rawTarget, maximum: maximumIdentifierLength),
                      !bid.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    return .failure(.invalidArguments)
                }
                targetBundleID = bid
            } else {
                targetBundleID = nil
            }
            let timeoutSeconds: Int
            if let rawTimeout = arguments["timeout_seconds"] {
                guard let parsed = integerValue(rawTimeout, min: 1, max: 60) else { return .failure(.invalidArguments) }
                timeoutSeconds = parsed
            } else {
                timeoutSeconds = 15
            }
            payload = .macosApplescript(script: script, language: language, targetBundleID: targetBundleID, timeoutSeconds: timeoutSeconds)

        case .windowsRegistryRead:
            guard Set(arguments.keys).isSubset(of: Set(["hive", "subkey", "value_name"])),
                  let rawHive = arguments["hive"] as? String,
                  let hive = WindowsRegistryHive.parse(rawHive),
                  let rawSubkey = boundedString(arguments["subkey"], maximum: 512),
                  WindowsRegistryGuardrail.isValidSubkey(rawSubkey) else {
                return .failure(.invalidArguments)
            }
            let subkey = WindowsRegistryGuardrail.normalizedSubkey(rawSubkey)
            let valueName: String?
            if let rawVal = arguments["value_name"] {
                guard let val = boundedString(rawVal, maximum: 256),
                      !val.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    return .failure(.invalidArguments)
                }
                valueName = val
            } else {
                valueName = nil
            }
            payload = .windowsRegistryRead(hive: hive.rawValue, subkey: subkey, valueName: valueName)

        case .sessionRecordStart:
            guard Set(arguments.keys).isSubset(of: Set(["include_audio", "max_duration_seconds", "label"])) else {
                return .failure(.invalidArguments)
            }
            let includeAudio: Bool
            if let rawAudio = arguments["include_audio"] {
                guard let flag = booleanValue(rawAudio) else { return .failure(.invalidArguments) }
                includeAudio = flag
            } else {
                includeAudio = false
            }
            let maxDurationSeconds: Int
            if let rawDur = arguments["max_duration_seconds"] {
                guard let parsed = integerValue(rawDur, min: 10, max: 1_800) else { return .failure(.invalidArguments) }
                maxDurationSeconds = parsed
            } else {
                maxDurationSeconds = 300
            }
            guard let label = parseOptionalBoundedString(arguments["label"], maximum: 64) else {
                return .failure(.invalidArguments)
            }
            payload = .sessionRecordStart(includeAudio: includeAudio, maxDurationSeconds: maxDurationSeconds, label: label)

        case .sessionRecordStop:
            guard arguments.isEmpty else { return .failure(.invalidArguments) }
            payload = .sessionRecordStop

        case .targetForwardPort:
            guard Set(arguments.keys).isSubset(of: Set(["local_port", "remote_host", "remote_port", "ttl_seconds"])),
                  let remotePort = integerValue(arguments["remote_port"], min: 1, max: 65_535) else {
                return .failure(.invalidArguments)
            }
            let localPort: Int
            if let rawLP = arguments["local_port"] {
                guard let parsed = integerValue(rawLP, min: 0, max: 65_535),
                      ScopedPortForwardValidator.isValidLocalBindPort(parsed) else {
                    return .failure(.invalidArguments)
                }
                localPort = parsed
            } else {
                localPort = 0
            }
            let remoteHost: String
            if let rawHost = arguments["remote_host"] {
                guard let host = boundedString(rawHost, maximum: 253),
                      ScopedPortForwardValidator.isValidRemoteHost(host) else {
                    return .failure(.invalidArguments)
                }
                remoteHost = host
            } else {
                remoteHost = ScopedPortForwardValidator.strictLoopbackBindAddress
            }
            let ttlSeconds: Int
            if let rawTTL = arguments["ttl_seconds"] {
                guard let parsed = integerValue(rawTTL, min: ScopedPortForwardValidator.minimumTTLSeconds, max: ScopedPortForwardValidator.maximumTTLSeconds) else {
                    return .failure(.invalidArguments)
                }
                ttlSeconds = parsed
            } else {
                ttlSeconds = ScopedPortForwardValidator.defaultTTLSeconds
            }
            payload = .targetForwardPort(localPort: localPort, remoteHost: remoteHost, remotePort: remotePort, ttlSeconds: ttlSeconds)

        case .targetListForwards:
            guard arguments.isEmpty else { return .failure(.invalidArguments) }
            payload = .targetListForwards

        case .targetCloseForward:
            guard Set(arguments.keys).isSubset(of: Set(["forward_id", "local_port"])) else {
                return .failure(.invalidArguments)
            }
            guard let forwardID = parseOptionalToken(arguments["forward_id"], maxLength: 128) else {
                return .failure(.invalidArguments)
            }
            let localPort: Int?
            if let rawLP = arguments["local_port"] {
                guard let parsed = integerValue(rawLP, min: 1024, max: 65_535) else {
                    return .failure(.invalidArguments)
                }
                localPort = parsed
            } else {
                localPort = nil
            }
            guard forwardID != nil || localPort != nil else {
                return .failure(.invalidArguments)
            }
            payload = .targetCloseForward(forwardID: forwardID, localPort: localPort)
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

    private static func finiteDouble(_ value: Any?, min: Double, max: Double) -> Double? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite,
              number.doubleValue >= min,
              number.doubleValue <= max else { return nil }
        return number.doubleValue
    }

    private static func parseCoordinateSpace(_ value: Any?) -> String? {
        guard let value else { return "logical" }
        guard let s = value as? String, ["logical", "image", "normalized_1000"].contains(s) else {
            return nil
        }
        return s
    }

    private static func parseDisplayGeneration(_ value: Any?) -> UInt64?? {
        guard let value else { return .some(nil) }
        guard let parsed = integerValue(value, min: 0, max: Int.max) else {
            return nil
        }
        return .some(UInt64(parsed))
    }

    private static func parseOptionalToken(_ value: Any?, maxLength: Int) -> String?? {
        guard let value else { return .some(nil) }
        guard let s = boundedString(value, maximum: maxLength) else {
            return nil
        }
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return .some(trimmed)
    }

    private static func parseOptionalIdentifier(_ value: Any?) -> String?? {
        guard let value else { return .some(nil) }
        guard let s = boundedString(value, maximum: maximumIdentifierLength),
              s.range(of: #"^[A-Za-z0-9][A-Za-z0-9._+-]*$"#, options: .regularExpression) != nil else {
            return nil
        }
        return .some(s)
    }

    private static func parseOptionalBoundedString(_ value: Any?, maximum: Int) -> String?? {
        guard let value else { return .some(nil) }
        guard let s = boundedString(value, maximum: maximum) else {
            return nil
        }
        return .some(s)
    }

    private static func parseModifiers(_ value: Any?) -> [String]? {
        guard let value else { return [] }
        guard let list = value as? [String],
              list.count <= 4,
              Set(list).count == list.count,
              list.allSatisfy({ ["cmd", "shift", "alt", "ctrl"].contains($0) }) else {
            return nil
        }
        return list
    }

    private static func parseRegion(_ value: Any?) -> ScreenRegion? {
        guard let dict = value as? [String: Any],
              Set(dict.keys) == Set(["x", "y", "width", "height"]),
              let x = finiteCoordinate(dict["x"]),
              let y = finiteCoordinate(dict["y"]),
              let width = finiteDouble(dict["width"], min: 1, max: 16_384),
              let height = finiteDouble(dict["height"], min: 1, max: 16_384) else {
            return nil
        }
        let region = ScreenRegion(x: x, y: y, width: width, height: height)
        return region.isValid ? region : nil
    }

    private static func parseSelector(_ value: Any?) -> GUIElementSelector? {
        guard let dict = value as? [String: Any],
              Set(dict.keys).isSubset(of: Set(["role", "title_contains", "label_contains", "index"])),
              let roleRes = parseOptionalBoundedString(dict["role"], maximum: 64),
              let titleRes = parseOptionalBoundedString(dict["title_contains"], maximum: 256),
              let labelRes = parseOptionalBoundedString(dict["label_contains"], maximum: 256) else {
            return nil
        }
        let index: Int?
        if let rawIndex = dict["index"] {
            guard let parsed = integerValue(rawIndex, min: 0, max: 500) else {
                return nil
            }
            index = parsed
        } else {
            index = nil
        }
        let selector = GUIElementSelector(role: roleRes, titleContains: titleRes, labelContains: labelRes, index: index)
        return selector.hasCriteria ? selector : nil
    }

    private static func parseWindowTarget(_ arguments: [String: Any]) -> (windowID: Int?, appBundleID: String?, titleContains: String?)? {
        let windowID: Int?
        if let rawID = arguments["window_id"] {
            guard let parsed = integerValue(rawID, min: 1, max: Int(UInt32.max)) else {
                return nil
            }
            windowID = parsed
        } else {
            windowID = nil
        }
        guard let bundleRes = parseOptionalIdentifier(arguments["app_bundle_id"]),
              let titleRes = parseOptionalBoundedString(arguments["title_contains"], maximum: 256) else {
            return nil
        }
        return (windowID, bundleRes, titleRes)
    }

    private static func integer64Value(_ value: Any?, min: Int64, max: Int64) -> Int64? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let type = String(cString: number.objCType)
        guard type != "d", type != "f",
              number.doubleValue.isFinite,
              number.doubleValue.rounded() == number.doubleValue else { return nil }
        let parsed = number.int64Value
        guard parsed >= min, parsed <= max else { return nil }
        return parsed
    }

    private static func parseBrowserKind(_ value: Any?) -> String? {
        guard let value else { return "auto" }
        guard let s = value as? String, BrowserKind(rawValue: s) != nil else { return nil }
        return s
    }

    private static func parseExcludePatterns(_ value: Any?) -> [String]? {
        guard let value else { return [] }
        guard let list = value as? [String], list.count <= 32 else { return nil }
        var out: [String] = []
        for item in list {
            guard !item.contains("\0"), item.count <= 256 else { return nil }
            let trimmed = item.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { out.append(trimmed) }
        }
        return out
    }

    private static func parseBridgeMaxBytes(_ value: Any?) -> Int? {
        guard let value else { return Wave2FileConstants.defaultBridgeSyncMaxBytes }
        return integerValue(value, min: 1, max: Wave2FileConstants.maxBridgeSyncMaxBytes)
    }
}
