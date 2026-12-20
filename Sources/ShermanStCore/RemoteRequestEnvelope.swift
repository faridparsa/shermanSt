import Foundation

/// Closed protocol vocabulary. Adding an operation requires an explicit local implementation.
public enum RemoteOperation: String, Equatable, Sendable {
    case fileList = "file.list"
    case fileRead = "file.read"
    case fileWrite = "file.write"
    case fileMoveToTrash = "file.move_to_trash"
    case filePermanentDelete = "file.permanent_delete"
    case terminalRun = "terminal.run"
    case appOpen = "app.open"
    case screenCapture = "screen.capture"
    case guiClick = "gui.click"
    case guiDrag = "gui.drag"
    case guiType = "gui.type"
    case guiHotkey = "gui.hotkey"
    case guiScroll = "gui.scroll"
    case terminalCancel = "terminal.cancel"
    case runStart = "run.start"
    case runComplete = "run.complete"
    case bridgePushToTarget = "bridge.push_to_target"
    case bridgePullFromTarget = "bridge.pull_from_target"
    case sessionWait = "session.wait"
    case targetList = "target.list"
    case targetSelect = "target.select"
}

/// A post-parse admission class. Classification-required values are deliberately not
/// converted into an allow decision by the request decoder.
public enum RemoteAdmissionClass: Equatable, Sendable {
    case routine
    case moveToTrash
    case permanentDeletion
    case sensitiveDataClassificationRequired
    case commandEffectClassificationRequired
    case supervisedGUIControl
    case supervisedBridgeTransfer
}

/// Typed, bounded payloads. Remote data never supplies an OperationIntent.
public enum RemoteOperationPayload: Equatable, Sendable {
    case fileList(rootID: String, path: String)
    case fileRead(rootID: String, path: String)
    case fileWrite(rootID: String, path: String, content: String)
    case fileMoveToTrash(rootID: String, path: String)
    case filePermanentDelete(rootID: String, path: String)
    case terminalRun(command: String, workingDirectory: String?, idempotencyKey: String? = nil)
    case appOpen(bundleIdentifier: String)
    case screenCapture(displayID: Int?, maxWidth: Int, format: String, label: String?, savePath: String?)
    case guiClick(x: Double, y: Double, button: String, modifiers: [String], coordinateSpace: String = "logical", displayGeneration: UInt64? = nil)
    case guiDrag(startX: Double, startY: Double, endX: Double, endY: Double, button: String, durationMs: Int, coordinateSpace: String = "logical", displayGeneration: UInt64? = nil)
    case guiType(text: String, pressEnter: Bool)
    case guiHotkey(keys: [String])
    case guiScroll(x: Double, y: Double, deltaX: Int, deltaY: Int, coordinateSpace: String = "logical", displayGeneration: UInt64? = nil)
    case terminalCancel(operationID: String)
    case runStart(title: String, prompt: String, goal: String?)
    case runComplete(summary: String, outcome: String, highlights: [String], markCompleted: Bool)
    case bridgePushToTarget(sourceRoot: String, relativePath: String, targetPath: String, purpose: String, idempotencyKey: String? = nil)
    case bridgePullFromTarget(targetPath: String, destinationRoot: String, relativePath: String, purpose: String, idempotencyKey: String? = nil)
    case sessionWait(seconds: Int)
    case targetList
    case targetSelect(targetID: String)

    public var admissionClass: RemoteAdmissionClass {
        switch self {
        case .fileList, .fileWrite, .appOpen, .runStart, .runComplete, .sessionWait, .terminalCancel, .targetList, .targetSelect:
            return .routine
        case .fileRead:
            return .sensitiveDataClassificationRequired
        case .fileMoveToTrash:
            return .moveToTrash
        case .filePermanentDelete:
            return .permanentDeletion
        case .terminalRun:
            return .commandEffectClassificationRequired
        case .screenCapture, .guiClick, .guiDrag, .guiType, .guiHotkey, .guiScroll:
            return .supervisedGUIControl
        case .bridgePushToTarget, .bridgePullFromTarget:
            return .supervisedBridgeTransfer
        }
    }
}

public struct ValidatedRemoteRequest: Equatable, Sendable {
    public let requestID: String
    public let connectionGeneration: UInt64
    public let issuedAt: Date
    public let expiresAt: Date
    public let operation: RemoteOperation
    public let payload: RemoteOperationPayload

    /// Intentionally no remote-supplied intent, risk, grant, or approval fields.
    fileprivate init(requestID: String, connectionGeneration: UInt64, issuedAt: Date,
                     expiresAt: Date, operation: RemoteOperation, payload: RemoteOperationPayload) {
        self.requestID = requestID
        self.connectionGeneration = connectionGeneration
        self.issuedAt = issuedAt
        self.expiresAt = expiresAt
        self.operation = operation
        self.payload = payload
    }

    public var admissionClass: RemoteAdmissionClass { payload.admissionClass }
}

public enum RemoteRequestValidationError: String, Error, Equatable, Sendable {
    case envelopeTooLarge
    case malformedJSON
    case invalidTopLevelShape
    case unsupportedVersion
    case unknownOrInvalidField
    case invalidRequestID
    case invalidConnectionGeneration
    case connectionGenerationMismatch
    case invalidTimestamp
    case requestNotYetValid
    case requestExpired
    case lifetimeTooLong
    case unknownOperation
    case invalidPayloadShape
    case missingOrInvalidPayloadValue
}

/// Strict JSON ingress validation. Unknown keys are rejected at both envelope and payload
/// levels. Remote input cannot construct OperationContext or assert a local approval.
public enum RemoteRequestDecoder {
    public static let currentVersion = 1
    public static let maximumEnvelopeBytes = 64 * 1024
    public static let maximumLifetime: TimeInterval = 5 * 60
    public static let allowedFutureClockSkew: TimeInterval = 30
    public static let maximumPathLength = 4_096
    public static let maximumCommandLength = 16_384
    public static let maximumIdentifierLength = 255

    public static func decode(
        _ data: Data,
        expectedConnectionGeneration: UInt64,
        now: Date
    ) -> Result<ValidatedRemoteRequest, RemoteRequestValidationError> {
        guard data.count <= maximumEnvelopeBytes else { return .failure(.envelopeTooLarge) }
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let root = object as? [String: Any] else { return .failure(.malformedJSON) }
        guard Set(root.keys) == Set(["version", "request_id", "connection_generation", "issued_at", "expires_at", "operation", "payload"]) else {
            return .failure(.invalidTopLevelShape)
        }
        guard let versionNumber = root["version"] as? NSNumber,
              CFGetTypeID(versionNumber) != CFBooleanGetTypeID(),
              versionNumber.doubleValue.rounded() == versionNumber.doubleValue,
              versionNumber.intValue == currentVersion else {
            return .failure(.unsupportedVersion)
        }
        guard let requestID = root["request_id"] as? String,
              requestID.count == 36,
              UUID(uuidString: requestID) != nil else { return .failure(.invalidRequestID) }
        guard let generationNumber = root["connection_generation"] as? NSNumber,
              CFGetTypeID(generationNumber) != CFBooleanGetTypeID(),
              generationNumber.doubleValue > 0,
              generationNumber.doubleValue.rounded() == generationNumber.doubleValue,
              generationNumber.doubleValue <= Double(UInt64.max) else {
            return .failure(.invalidConnectionGeneration)
        }
        let generation = generationNumber.uint64Value
        guard generation == expectedConnectionGeneration else { return .failure(.connectionGenerationMismatch) }
        guard let issuedNumber = root["issued_at"] as? NSNumber,
              let expiresNumber = root["expires_at"] as? NSNumber,
              CFGetTypeID(issuedNumber) != CFBooleanGetTypeID(),
              CFGetTypeID(expiresNumber) != CFBooleanGetTypeID(),
              issuedNumber.doubleValue.isFinite, expiresNumber.doubleValue.isFinite else {
            return .failure(.invalidTimestamp)
        }
        let issuedAt = Date(timeIntervalSince1970: issuedNumber.doubleValue)
        let expiresAt = Date(timeIntervalSince1970: expiresNumber.doubleValue)
        guard issuedAt <= now.addingTimeInterval(allowedFutureClockSkew) else { return .failure(.requestNotYetValid) }
        guard expiresAt > now else { return .failure(.requestExpired) }
        guard expiresAt > issuedAt,
              expiresAt.timeIntervalSince(issuedAt) <= maximumLifetime else { return .failure(.lifetimeTooLong) }
        guard let operationName = root["operation"] as? String,
              let operation = RemoteOperation(rawValue: operationName) else { return .failure(.unknownOperation) }
        guard let payload = root["payload"] as? [String: Any] else { return .failure(.invalidPayloadShape) }
        let decodedPayload: RemoteOperationPayload
        switch operation {
        case .fileList, .fileRead, .fileMoveToTrash, .filePermanentDelete:
            guard Set(payload.keys) == Set(["root_id", "path"]),
                  let rootID = boundedString(payload["root_id"], max: maximumIdentifierLength),
                  let path = boundedString(payload["path"], max: maximumPathLength),
                  !path.isEmpty, !path.hasPrefix("/"),
                  !path.split(separator: "/", omittingEmptySubsequences: false).contains("..") else {
                return .failure(.missingOrInvalidPayloadValue)
            }
            switch operation {
            case .fileList: decodedPayload = .fileList(rootID: rootID, path: path)
            case .fileRead: decodedPayload = .fileRead(rootID: rootID, path: path)
            case .fileMoveToTrash: decodedPayload = .fileMoveToTrash(rootID: rootID, path: path)
            case .filePermanentDelete: decodedPayload = .filePermanentDelete(rootID: rootID, path: path)
            default: return .failure(.unknownOperation)
            }
        case .terminalRun:
            guard Set(payload.keys).isSubset(of: Set(["command", "working_directory"])),
                  Set(payload.keys).contains("command"),
                  let command = boundedString(payload["command"], max: maximumCommandLength),
                  !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !command.contains("\0") else { return .failure(.missingOrInvalidPayloadValue) }
            let cwd: String?
            if let raw = payload["working_directory"] {
                guard let value = boundedString(raw, max: maximumPathLength),
                      !value.isEmpty, !value.contains("\0") else { return .failure(.missingOrInvalidPayloadValue) }
                cwd = value
            } else { cwd = nil }
            decodedPayload = .terminalRun(command: command, workingDirectory: cwd)
        case .appOpen:
            guard Set(payload.keys) == Set(["bundle_identifier"]),
                  let bundleID = boundedString(payload["bundle_identifier"], max: maximumIdentifierLength),
                  bundleID.range(of: #"^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$"#, options: .regularExpression) != nil else {
                return .failure(.missingOrInvalidPayloadValue)
            }
            decodedPayload = .appOpen(bundleIdentifier: bundleID)
        case .fileWrite, .screenCapture, .guiClick, .guiDrag, .guiType, .guiHotkey, .guiScroll, .terminalCancel, .runStart, .runComplete, .bridgePushToTarget, .bridgePullFromTarget, .sessionWait, .targetList, .targetSelect:
            return .failure(.unknownOperation)
        }
        return .success(ValidatedRemoteRequest(
            requestID: requestID.lowercased(), connectionGeneration: generation,
            issuedAt: issuedAt, expiresAt: expiresAt, operation: operation, payload: decodedPayload
        ))
    }

    private static func boundedString(_ value: Any?, max: Int) -> String? {
        guard let string = value as? String,
              string.count <= max,
              !string.contains("\0") else { return nil }
        return string
    }
}

import CoreFoundation
