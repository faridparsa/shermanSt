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
    case guiInspect = "gui.inspect"
    case guiClickElement = "gui.click_element"
    case guiTypeElement = "gui.type_element"
    case screenOCR = "screen.ocr"
    case screenWaitFor = "screen.wait_for"
    case appList = "app.list"
    case appQuit = "app.quit"
    case windowList = "window.list"
    case windowFocus = "window.focus"
    case windowMove = "window.move"
    case windowResize = "window.resize"
    case windowMinimize = "window.minimize"
    case guiMove = "gui.move"
    case guiMouseDown = "gui.mouse_down"
    case guiMouseUp = "gui.mouse_up"
    case guiKeyDown = "gui.key_down"
    case guiKeyUp = "gui.key_up"
    case guiCursor = "gui.cursor"
    case clipboardRead = "clipboard.read"
    case clipboardWrite = "clipboard.write"
    case browserNavigate = "browser.navigate"
    case browserReadDOM = "browser.read_dom"
    case browserClick = "browser.click"
    case browserFill = "browser.fill"
    case browserEvalJS = "browser.eval_js"
    case fileStat = "file.stat"
    case fileMkdir = "file.mkdir"
    case fileCopy = "file.copy"
    case fileRename = "file.rename"
    case fileEdit = "file.edit"
    case fileSearch = "file.search"
    case fileGrep = "file.grep"
    case terminalSpawn = "terminal.spawn"
    case terminalStdin = "terminal.stdin"
    case terminalPoll = "terminal.poll"
    case macosApplescript = "macos.applescript"
    case windowsRegistryRead = "windows.registry_read"
    case sessionRecordStart = "session.record_start"
    case sessionRecordStop = "session.record_stop"
    case targetForwardPort = "target.forward_port"
    case targetListForwards = "target.list_forwards"
    case targetCloseForward = "target.close_forward"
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
    case fileRead(rootID: String, path: String, encoding: String = "utf8", offset: Int64 = 0, length: Int = Wave2FileConstants.defaultChunkReadBytes)
    case fileWrite(rootID: String, path: String, content: String, encoding: String = "utf8", mode: String = "overwrite")
    case fileMoveToTrash(rootID: String, path: String)
    case filePermanentDelete(rootID: String, path: String)
    case terminalRun(command: String, workingDirectory: String?, idempotencyKey: String? = nil)
    case appOpen(bundleIdentifier: String)
    case screenCapture(displayID: Int?, maxWidth: Int, format: String, label: String?, savePath: String?, region: ScreenRegion? = nil, zoom: Double? = nil, gridOverlay: Bool = false)
    case guiClick(x: Double, y: Double, button: String, modifiers: [String], coordinateSpace: String = "logical", displayGeneration: UInt64? = nil, captureID: String? = nil, autoClickThrough: Bool = false)
    case guiDrag(points: [GUIWaypoint], button: String, durationMs: Int, interpolation: String = "linear", coordinateSpace: String = "logical", displayGeneration: UInt64? = nil, captureID: String? = nil)
    case guiType(text: String, pressEnter: Bool)
    case guiHotkey(keys: [String])
    case guiScroll(x: Double, y: Double, deltaX: Int, deltaY: Int, coordinateSpace: String = "logical", displayGeneration: UInt64? = nil, captureID: String? = nil)
    case terminalCancel(operationID: String)
    case runStart(title: String, prompt: String, goal: String?)
    case runComplete(summary: String, outcome: String, highlights: [String], markCompleted: Bool)
    case bridgePushToTarget(sourceRoot: String, relativePath: String, targetPath: String, purpose: String, idempotencyKey: String? = nil, recursive: Bool = false, excludePatterns: [String] = [], maxTotalBytes: Int = Wave2FileConstants.defaultBridgeSyncMaxBytes)
    case bridgePullFromTarget(targetPath: String, destinationRoot: String, relativePath: String, purpose: String, idempotencyKey: String? = nil, recursive: Bool = false, excludePatterns: [String] = [], maxTotalBytes: Int = Wave2FileConstants.defaultBridgeSyncMaxBytes)
    case sessionWait(seconds: Int)
    case targetList
    case targetSelect(targetID: String)
    case guiInspect(appBundleID: String?, windowTitle: String?, maxDepth: Int, maxElements: Int, interactiveOnly: Bool, region: ScreenRegion?)
    case guiClickElement(elementID: String?, snapshotID: String?, selector: GUIElementSelector?, button: String, fallbackToCenterClick: Bool)
    case guiTypeElement(elementID: String?, snapshotID: String?, selector: GUIElementSelector?, text: String, clearFirst: Bool, pressEnter: Bool)
    case screenOCR(displayID: Int?, region: ScreenRegion?, recognitionLevel: String, languages: [String]?)
    case screenWaitFor(condition: String, query: String?, region: ScreenRegion?, timeoutSeconds: Double, pollIntervalMs: Int)
    case appList
    case appQuit(bundleIdentifier: String, force: Bool)
    case windowList(appBundleID: String?, includeMinimized: Bool)
    case windowFocus(windowID: Int?, appBundleID: String?, titleContains: String?)
    case windowMove(windowID: Int?, appBundleID: String?, titleContains: String?, x: Double?, y: Double?, destination: String?)
    case windowResize(windowID: Int?, appBundleID: String?, titleContains: String?, width: Double, height: Double)
    case windowMinimize(windowID: Int?, appBundleID: String?, titleContains: String?, minimized: Bool)
    case guiMove(x: Double, y: Double, dwellMs: Int, coordinateSpace: String = "logical", displayGeneration: UInt64? = nil, captureID: String? = nil)
    case guiMouseDown(x: Double, y: Double, button: String, modifiers: [String], maxHoldSeconds: Double?, coordinateSpace: String = "logical", displayGeneration: UInt64? = nil, captureID: String? = nil)
    case guiMouseUp(x: Double, y: Double, button: String, modifiers: [String], coordinateSpace: String = "logical", displayGeneration: UInt64? = nil, captureID: String? = nil)
    case guiKeyDown(key: String, maxHoldSeconds: Double?)
    case guiKeyUp(key: String)
    case guiCursor
    case clipboardRead(scope: String)
    case clipboardWrite(text: String, scope: String)
    case browserNavigate(action: String, url: String?, tabID: String?, browser: String)
    case browserReadDOM(mode: String, selector: String?, maxElements: Int, maxChars: Int, browser: String)
    case browserClick(refID: String?, snapshotID: String?, selector: String?, textContains: String?, browser: String)
    case browserFill(refID: String?, snapshotID: String?, selector: String?, value: String, clearFirst: Bool, submit: Bool, browser: String)
    case browserEvalJS(expression: String, timeoutMs: Int, browser: String)
    case fileStat(rootID: String, path: String, includeSHA256: Bool)
    case fileMkdir(rootID: String, path: String, recursive: Bool)
    case fileCopy(sourceRootID: String, sourcePath: String, destinationRootID: String, destinationPath: String, overwrite: Bool)
    case fileRename(rootID: String, sourcePath: String, destinationPath: String, overwrite: Bool)
    case fileEdit(rootID: String, path: String, oldText: String?, newText: String?, replaceAll: Bool, startLine: Int?, endLine: Int?, replacement: String?, expectedSHA256: String?)
    case fileSearch(rootID: String, path: String, pattern: String, maxResults: Int, maxDepth: Int)
    case fileGrep(rootID: String, path: String, query: String, isRegex: Bool, caseInsensitive: Bool, filePattern: String?, maxMatches: Int)
    case terminalSpawn(command: String, workingDirectory: String?, cols: Int, rows: Int, ttlSeconds: Int, initialWaitMs: Int)
    case terminalStdin(sessionID: String, data: String?, appendNewline: Bool, signal: String?)
    case terminalPoll(sessionID: String, cursor: Int?, waitMs: Int, maxBytes: Int, terminateIfDone: Bool)
    case macosApplescript(script: String, language: String, targetBundleID: String?, timeoutSeconds: Int)
    case windowsRegistryRead(hive: String, subkey: String, valueName: String?)
    case sessionRecordStart(includeAudio: Bool, maxDurationSeconds: Int, label: String?)
    case sessionRecordStop
    case targetForwardPort(localPort: Int, remoteHost: String, remotePort: Int, ttlSeconds: Int)
    case targetListForwards
    case targetCloseForward(forwardID: String?, localPort: Int?)

    public var admissionClass: RemoteAdmissionClass {
        switch self {
        case .fileList, .fileWrite, .fileStat, .fileMkdir, .fileRename, .fileEdit, .fileSearch, .fileGrep,
             .appOpen, .appList, .runStart, .runComplete, .sessionWait, .terminalCancel, .terminalPoll,
             .targetList, .targetSelect, .targetListForwards, .targetCloseForward, .sessionRecordStop:
            return .routine
        case .fileRead, .fileCopy, .windowsRegistryRead:
            return .sensitiveDataClassificationRequired
        case .fileMoveToTrash:
            return .moveToTrash
        case .filePermanentDelete:
            return .permanentDeletion
        case .terminalRun, .terminalSpawn, .terminalStdin:
            return .commandEffectClassificationRequired
        case .screenCapture, .guiClick, .guiDrag, .guiType, .guiHotkey, .guiScroll,
             .guiInspect, .guiClickElement, .guiTypeElement, .screenOCR, .screenWaitFor,
             .appQuit, .windowList, .windowFocus, .windowMove, .windowResize, .windowMinimize,
             .guiMove, .guiMouseDown, .guiMouseUp, .guiKeyDown, .guiKeyUp, .guiCursor,
             .clipboardRead, .clipboardWrite,
             .browserNavigate, .browserReadDOM, .browserClick, .browserFill, .browserEvalJS,
             .macosApplescript, .sessionRecordStart:
            return .supervisedGUIControl
        case .bridgePushToTarget, .bridgePullFromTarget, .targetForwardPort:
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
    public static let maximumEnvelopeBytes = 8 * 1_048_576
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
        case .fileWrite, .screenCapture, .guiClick, .guiDrag, .guiType, .guiHotkey, .guiScroll,
             .terminalCancel, .runStart, .runComplete, .bridgePushToTarget, .bridgePullFromTarget,
             .sessionWait, .targetList, .targetSelect,
             .guiInspect, .guiClickElement, .guiTypeElement, .screenOCR, .screenWaitFor,
             .appList, .appQuit, .windowList, .windowFocus, .windowMove, .windowResize, .windowMinimize,
             .guiMove, .guiMouseDown, .guiMouseUp, .guiKeyDown, .guiKeyUp, .guiCursor,
             .clipboardRead, .clipboardWrite,
             .browserNavigate, .browserReadDOM, .browserClick, .browserFill, .browserEvalJS,
             .fileStat, .fileMkdir, .fileCopy, .fileRename, .fileEdit, .fileSearch, .fileGrep,
             .terminalSpawn, .terminalStdin, .terminalPoll,
             .macosApplescript, .windowsRegistryRead, .sessionRecordStart, .sessionRecordStop,
             .targetForwardPort, .targetListForwards, .targetCloseForward:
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

/// Safe AI-selectable capture resolution presets (`CAP-01`).
/// Controls output image scaling width only; never modifies OS display resolution or coordinates.
public enum ScreenCaptureResolutionPreset: String, CaseIterable, Equatable, Sendable {
    case low
    case medium
    case high
    case native

    public static let minimumWidth: Int = 320
    public static let defaultWidth: Int = 1280
    public static let maximumWidth: Int = 3840

    public var maxWidth: Int {
        switch self {
        case .low: return 640
        case .medium: return 1280
        case .high: return 1920
        case .native: return 3840
        }
    }

    /// Resolves effective maxWidth from optional `max_width` (`320...3840`) and/or `resolution` preset.
    /// Explicit `max_width` takes precedence; returns `nil` if an invalid preset name or out-of-range width is given.
    public static func resolveMaxWidth(explicitMaxWidth: Int?, resolutionPresetRaw: String?) -> Int? {
        if let resolutionPresetRaw {
            guard ScreenCaptureResolutionPreset(rawValue: resolutionPresetRaw) != nil else {
                return nil
            }
        }
        if let explicitMaxWidth {
            guard (minimumWidth...maximumWidth).contains(explicitMaxWidth) else {
                return nil
            }
            return explicitMaxWidth
        }
        if let resolutionPresetRaw, let preset = ScreenCaptureResolutionPreset(rawValue: resolutionPresetRaw) {
            return preset.maxWidth
        }
        return defaultWidth
    }
}

import CoreFoundation
