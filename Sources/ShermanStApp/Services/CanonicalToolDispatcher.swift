import AppKit
import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import ShermanStCore

enum ToolDispatchContentItem: Sendable {
    case text(String)
    case image(base64Data: String, mimeType: String)

    func toJSONObject() -> [String: Any] {
        switch self {
        case let .text(text):
            return ["type": "text", "text": text]
        case let .image(data, mimeType):
            return ["type": "image", "data": data, "mimeType": mimeType]
        }
    }
}

struct ToolDispatchResponse: Sendable {
    let status: String
    let text: String?
    let content: [ToolDispatchContentItem]?
    let message: String?

    func encodeJSON() -> Data? {
        var payload: [String: Any] = ["status": status]
        if let text { payload["text"] = text }
        if let content { payload["content"] = content.map { $0.toJSONObject() } }
        if let message { payload["message"] = message }
        return try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
    }

    static func ok(_ text: String) -> ToolDispatchResponse {
        ToolDispatchResponse(status: "ok", text: text, content: nil, message: nil)
    }

    static func ok(content: [ToolDispatchContentItem]) -> ToolDispatchResponse {
        ToolDispatchResponse(status: "ok", text: nil, content: content, message: nil)
    }

    static func error(_ message: String) -> ToolDispatchResponse {
        ToolDispatchResponse(status: "tool_error", text: nil, content: nil, message: message)
    }
}

/// Governed v1.0 tool dispatcher shared by both Direct Local MCP Stdio and
/// OpenAI Secure MCP Tunnel. Every tool executes through the app's single
/// CanonicalCommitAuthority, MountedVolumeService, descriptor-pinned roots,
/// SensitiveDataClassifier, TerminalCommandEffectClassifier, and
/// LocalApprovalCenterModel, and records non-secret entries in LocalActivityLog.
actor CanonicalToolDispatcher {
    static let maximumReadBytes = 1_048_576
    static let maximumWriteBytes = 1_048_576
    static let maximumTerminalOutputBytes = 1_048_576
    static let terminalTimeoutSeconds: TimeInterval = 30

    private let authority: CanonicalCommitAuthority
    private let mountedVolumeService: MountedVolumeService?
    private let approvalCenterModel: LocalApprovalCenterModel
    private let activityLog: LocalActivityLog
    private let hudController: SupervisionHUDController?
    private let liveTerminalModel: LiveTerminalSessionModel?
    private let screenPreviewModel: LiveScreenPreviewModel?
    private let virtualDisplayManager: VirtualDisplayManager?
    private let telemetryModel: ExecutionTelemetryModel?
    private let projectWorkspaceManager: ProjectWorkspaceManager?
    private let taskCompletionMonitor: TaskCompletionMonitor?
    #if arch(arm64)
    private let agentVMManager: AgentVMManager?
    #endif
    private let appAllowlistStore: AppAllowlistStore
    private let guiPolicyStore: SupervisedGUIPolicyStore
    private var hintedUnlabeledRunIDs: Set<String> = []
    private var lastAgentVMLogicalSize: CGSize = CGSize(width: 1920, height: 1080)

    #if arch(arm64)
    init(
        authority: CanonicalCommitAuthority,
        mountedVolumeService: MountedVolumeService?,
        approvalCenterModel: LocalApprovalCenterModel,
        activityLog: LocalActivityLog,
        hudController: SupervisionHUDController? = nil,
        liveTerminalModel: LiveTerminalSessionModel? = nil,
        screenPreviewModel: LiveScreenPreviewModel? = nil,
        virtualDisplayManager: VirtualDisplayManager? = nil,
        telemetryModel: ExecutionTelemetryModel? = nil,
        projectWorkspaceManager: ProjectWorkspaceManager? = nil,
        taskCompletionMonitor: TaskCompletionMonitor? = nil,
        agentVMManager: AgentVMManager? = nil,
        appAllowlistStore: AppAllowlistStore = .shared,
        guiPolicyStore: SupervisedGUIPolicyStore = .shared
    ) {
        self.authority = authority
        self.mountedVolumeService = mountedVolumeService
        self.approvalCenterModel = approvalCenterModel
        self.activityLog = activityLog
        self.hudController = hudController
        self.liveTerminalModel = liveTerminalModel
        self.screenPreviewModel = screenPreviewModel
        self.virtualDisplayManager = virtualDisplayManager
        self.telemetryModel = telemetryModel
        self.projectWorkspaceManager = projectWorkspaceManager
        self.taskCompletionMonitor = taskCompletionMonitor
        self.agentVMManager = agentVMManager
        self.appAllowlistStore = appAllowlistStore
        self.guiPolicyStore = guiPolicyStore
    }
    #else
    init(
        authority: CanonicalCommitAuthority,
        mountedVolumeService: MountedVolumeService?,
        approvalCenterModel: LocalApprovalCenterModel,
        activityLog: LocalActivityLog,
        hudController: SupervisionHUDController? = nil,
        liveTerminalModel: LiveTerminalSessionModel? = nil,
        screenPreviewModel: LiveScreenPreviewModel? = nil,
        virtualDisplayManager: VirtualDisplayManager? = nil,
        telemetryModel: ExecutionTelemetryModel? = nil,
        projectWorkspaceManager: ProjectWorkspaceManager? = nil,
        taskCompletionMonitor: TaskCompletionMonitor? = nil,
        appAllowlistStore: AppAllowlistStore = .shared,
        guiPolicyStore: SupervisedGUIPolicyStore = .shared
    ) {
        self.authority = authority
        self.mountedVolumeService = mountedVolumeService
        self.approvalCenterModel = approvalCenterModel
        self.activityLog = activityLog
        self.hudController = hudController
        self.liveTerminalModel = liveTerminalModel
        self.screenPreviewModel = screenPreviewModel
        self.virtualDisplayManager = virtualDisplayManager
        self.telemetryModel = telemetryModel
        self.projectWorkspaceManager = projectWorkspaceManager
        self.taskCompletionMonitor = taskCompletionMonitor
        self.appAllowlistStore = appAllowlistStore
        self.guiPolicyStore = guiPolicyStore
    }
    #endif

    /// Parses and dispatches a framed JSON-RPC `tools/call` payload.
    func dispatchRawToolCall(
        _ data: Data,
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        guard data.count <= CanonicalMCPRequestAdmission.maximumEnvelopeBytes,
              let decoded = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              decoded["jsonrpc"] as? String == "2.0",
              decoded["method"] as? String == "tools/call",
              let params = decoded["params"] as? [String: Any],
              let name = params["name"] as? String,
              let arguments = params["arguments"] as? [String: Any] else {
            await record(
                transport: transport,
                operation: "unknown",
                target: "-",
                outcome: .blocked,
                detail: "Rejected malformed JSON-RPC tools/call envelope"
            )
            return .error("Invalid JSON-RPC tools/call envelope.")
        }

        let operationID = UUID().uuidString.lowercased()
        let startedAt = CFAbsoluteTimeGetCurrent()
        let stepTarget = Self.telemetryTargetSummary(for: name, arguments: arguments)
        let sanitizedArgsJSON = Self.sanitizedArgumentsJSON(for: name, arguments: arguments)
        let transportDisplayLabel = Self.transportDisplayName(transport)
        let activeMode = guiPolicyStore.executionTargetMode
        let telemetry = telemetryModel
        let completionMonitor = taskCompletionMonitor
        let (stepID, preDispatchRunID): (UUID?, String?) = await MainActor.run {
            if name != "run.complete" {
                _ = completionMonitor?.beginToolCall(mode: activeMode)
            }
            let sid = telemetry?.beginStep(
                operation: name,
                targetSummary: stepTarget,
                mode: activeMode,
                transportLabel: transportDisplayLabel,
                requestArgumentsJSON: sanitizedArgsJSON
            )
            return (sid, projectWorkspaceManager?.activeRun?.id)
        }

        let response: ToolDispatchResponse
        switch name {
        case "file.list":
            response = await handleFileList(operationID: operationID, arguments: arguments, transport: transport)
        case "file.read":
            response = await handleFileRead(operationID: operationID, arguments: arguments, transport: transport)
        case "file.write":
            response = await handleFileWrite(operationID: operationID, arguments: arguments, transport: transport)
        case "file.move_to_trash":
            response = await handleMoveToTrash(arguments: arguments, transport: transport)
        case "file.permanent_delete":
            await record(
                transport: transport,
                operation: "file.permanent_delete",
                target: (arguments["path"] as? String) ?? "-",
                outcome: .blocked,
                detail: "Disabled in v1.0: macOS APFS lacks an atomic expected-identity unlink primitive."
            )
            response = .error("file.permanent_delete is disabled in Sherman St v1.0 due to macOS APFS atomic expected-identity unlink limitations. Use file.move_to_trash instead.")
        case "app.open":
            response = await handleAppOpen(operationID: operationID, arguments: arguments, transport: transport)
        case "terminal.run":
            response = await handleTerminalRun(operationID: operationID, arguments: arguments, transport: transport)
        case "screen.capture":
            response = await handleScreenCapture(operationID: operationID, stepID: stepID, arguments: arguments, transport: transport)
        case "gui.click":
            response = await handleGUIClick(operationID: operationID, stepID: stepID, arguments: arguments, transport: transport)
        case "gui.type":
            response = await handleGUIType(operationID: operationID, arguments: arguments, transport: transport)
        case "gui.hotkey":
            response = await handleGUIHotkey(operationID: operationID, arguments: arguments, transport: transport)
        case "gui.scroll":
            response = await handleGUIScroll(operationID: operationID, stepID: stepID, arguments: arguments, transport: transport)
        case "run.start":
            response = await handleRunStart(arguments: arguments, transport: transport)
        case "run.complete":
            response = await handleRunComplete(arguments: arguments, transport: transport)
        default:
            await record(
                transport: transport,
                operation: name,
                target: "-",
                outcome: .blocked,
                detail: "Unknown operation rejected by closed v1.0 tool vocabulary."
            )
            response = .error("Unknown tool '\(name)'.")
        }

        let finalResponse: ToolDispatchResponse
        if response.status == "ok" && name != "run.start" && name != "run.complete" {
            finalResponse = await attachRunBriefHintIfNeeded(to: response)
        } else {
            finalResponse = response
        }

        if let stepID {
            let elapsedMs = max(0.01, (CFAbsoluteTimeGetCurrent() - startedAt) * 1000.0)
            let finalStatus: ExecutionStepStatus = {
                if finalResponse.status == "ok" {
                    return .succeeded
                }
                let msg = (finalResponse.message ?? "").lowercased()
                if msg.contains("blocked") || msg.contains("anti-self-approval") || msg.contains("denied") || msg.contains("paused") {
                    return .blocked
                }
                return .failed
            }()
            let responsePreview = Self.telemetryResponseSummary(for: finalResponse)
            let errorText = (finalResponse.status == "ok") ? nil : finalResponse.message
            await MainActor.run {
                if let telemetry {
                    telemetry.updateStep(
                        id: stepID,
                        status: finalStatus,
                        durationMs: elapsedMs,
                        responseSummary: responsePreview,
                        errorMessage: errorText
                    )
                    if name == "run.complete" {
                        projectWorkspaceManager?.recordExecutionSteps(
                            telemetry.steps,
                            mode: activeMode,
                            targetRunID: preDispatchRunID,
                            allowCreatingNewRun: false
                        )
                    } else {
                        projectWorkspaceManager?.recordExecutionSteps(telemetry.steps, mode: activeMode)
                    }
                }
                if name != "run.complete" {
                    completionMonitor?.endToolCall()
                }
            }
        } else {
            await MainActor.run {
                if name != "run.complete" {
                    completionMonitor?.endToolCall()
                }
            }
        }
        return finalResponse
    }

    private func attachRunBriefHintIfNeeded(to response: ToolDispatchResponse) async -> ToolDispatchResponse {
        guard let mgr = projectWorkspaceManager else { return response }
        let unlabeledRunInfo: (id: String, folderName: String)? = await MainActor.run {
            guard let run = mgr.activeRun,
                  run.status == .active,
                  (run.prompt?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) else {
                return nil
            }
            return (run.id, run.folderName)
        }
        guard let runInfo = unlabeledRunInfo, !hintedUnlabeledRunIDs.contains(runInfo.id) else {
            return response
        }
        hintedUnlabeledRunIDs.insert(runInfo.id)
        let artifactsPath = "runs/\(runInfo.folderName)/artifacts"
        let hint = "Sherman St note: This active run has no prompt brief yet. Call run.start(title, prompt, goal) now (approval-free) to record the user's request, save run outputs under project:/\(artifactsPath)/ (rather than shared/), and call run.complete(summary, outcome, highlights) (approval-free) before your final reply."
        if let text = response.text {
            if let data = text.data(using: .utf8),
               var obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                obj["run_brief_missing"] = true
                obj["active_run_artifacts_path"] = artifactsPath
                obj["run_lifecycle_hint"] = hint
                if let updated = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys, .prettyPrinted]),
                   let updatedText = String(data: updated, encoding: .utf8) {
                    return .ok(updatedText)
                }
            }
            return .ok(text + "\n[" + hint + "]")
        }
        if var items = response.content {
            var injected = false
            for idx in items.indices {
                if case let .text(existing) = items[idx],
                   let data = existing.data(using: .utf8),
                   var obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                    obj["run_brief_missing"] = true
                    obj["active_run_artifacts_path"] = artifactsPath
                    obj["run_lifecycle_hint"] = hint
                    if let updated = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys, .prettyPrinted]),
                       let updatedText = String(data: updated, encoding: .utf8) {
                        items[idx] = .text(updatedText)
                        injected = true
                        break
                    }
                }
            }
            if !injected {
                items.append(.text("[" + hint + "]"))
            }
            return .ok(content: items)
        }
        return response
    }

    private static func transportDisplayName(_ transport: ActivityTransport) -> String {
        transport.rawValue
    }

    private static func sanitizedArgumentsJSON(for toolName: String, arguments: [String: Any]) -> String? {
        var sanitized = arguments
        if toolName == "gui.type", let rawText = sanitized["text"] as? String {
            sanitized["text"] = "<redacted \(rawText.count) chars>"
        }
        if toolName == "file.write", let rawContent = sanitized["content"] as? String, rawContent.count > 512 {
            sanitized["content"] = String(rawContent.prefix(512)) + "\n… (\(rawContent.count) chars total)"
        }
        guard !sanitized.isEmpty,
              let data = try? JSONSerialization.data(withJSONObject: sanitized, options: [.prettyPrinted, .sortedKeys]) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    private static func telemetryResponseSummary(for response: ToolDispatchResponse) -> String? {
        if let text = response.text, !text.isEmpty {
            return String(text.prefix(2_000))
        }
        if let items = response.content, !items.isEmpty {
            var parts: [String] = []
            for item in items {
                switch item {
                case let .text(t):
                    parts.append(String(t.prefix(1_500)))
                case let .image(base64Data, mimeType):
                    let approxKB = max(1, (base64Data.count * 3 / 4) / 1024)
                    parts.append("[\(mimeType) · ~\(approxKB) KB]")
                }
            }
            return parts.joined(separator: "\n")
        }
        return response.message
    }

    private static func telemetryTargetSummary(for toolName: String, arguments: [String: Any]) -> String {
        switch toolName {
        case "file.list", "file.read", "file.write", "file.move_to_trash":
            let root = (arguments["root_id"] as? String) ?? "home"
            let path = (arguments["path"] as? String) ?? "."
            return "\(root):/\(path)"
        case "app.open":
            return (arguments["bundle_identifier"] as? String) ?? "-"
        case "terminal.run":
            return String(((arguments["command"] as? String) ?? "").prefix(90))
        case "screen.capture":
            let width = (arguments["max_width"] as? Int) ?? 1280
            return "max_width=\(width)"
        case "gui.click", "gui.scroll":
            if let x = arguments["x"], let y = arguments["y"] {
                return "(\(x), \(y))"
            }
            return "-"
        case "gui.type":
            let count = (arguments["text"] as? String)?.count ?? 0
            return "\(count) chars"
        case "gui.hotkey":
            if let keys = arguments["keys"] as? [String] {
                return keys.joined(separator: "+")
            }
            return "-"
        case "run.start":
            return String(((arguments["title"] as? String) ?? "run.start").prefix(80))
        case "run.complete":
            return String(((arguments["outcome"] as? String) ?? "run.complete").prefix(40))
        default:
            return "-"
        }
    }

    // MARK: - file.list

    private func handleFileList(
        operationID: String,
        arguments: [String: Any],
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        guard let rootID = boundedString(arguments["root_id"], max: 255),
              let path = boundedString(arguments["path"], max: 4096) else {
            await record(transport: transport, operation: "file.list", target: "-", outcome: .blocked, detail: "Invalid root_id or relative path.")
            return .error("Invalid file.list arguments: root_id must be 'home', 'workspace', 'project', or 'mounted-volume:<uuid>' and path must be a relative path without '..'.")
        }
        if rootID == "workspace" || rootID == "project" {
            return await handleWorkspaceFileList(rootID: rootID, path: path, transport: transport)
        }
        guard CanonicalLocalOperationPlanResolver.isSupportedRootIdentifier(rootID),
              let components = CanonicalLocalOperationPlanResolver.pathComponents(path) else {
            await record(transport: transport, operation: "file.list", target: "-", outcome: .blocked, detail: "Invalid root_id or relative path.")
            return .error("Invalid file.list arguments: root_id must be 'home', 'workspace', 'project', or 'mounted-volume:<uuid>' and path must be a relative path without '..'.")
        }
        guard let mountedVolumeService,
              let root = await mountedVolumeService.prepareOperationRoot(identifier: rootID),
              let token = await mountedVolumeService.commitToken(for: root) else {
            await record(transport: transport, operation: "file.list", target: "\(rootID):/\(path)", outcome: .failed, detail: "Authorized root unavailable.")
            return .error("Requested root '\(rootID)' is unavailable.")
        }

        let digest = sha256Hex("file.list|\(rootID)|\(path)|\(operationID)")
        guard let plan = CanonicalMetadataListingPlan(
            operationID: operationID,
            intentFingerprint: digest,
            root: token,
            descriptorRoot: root.descriptorRoot,
            pathComponents: components
        ) else {
            await record(transport: transport, operation: "file.list", target: "\(rootID):/\(path)", outcome: .failed, detail: "Directory could not be pinned via O_NOFOLLOW.")
            return .error("Unable to open directory '\(path)' safely within '\(rootID)'.")
        }

        let enumerator = MountedVolumeDirectoryEnumerator()
        do {
            let listing = try enumerator.enumerateDirectory(plan: plan, isRootCurrent: { true })
            let jsonEntries: [[String: Any]] = listing.entries.map { entry in
                [
                    "name": entry.name,
                    "kind": entry.kind.rawValue,
                    "size_bytes": entry.logicalSize
                ]
            }
            let payload: [String: Any] = [
                "root_id": listing.rootIdentifier,
                "path": path,
                "entry_count": listing.entries.count,
                "entries": jsonEntries
            ]
            let jsonData = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .prettyPrinted])) ?? Data()
            let text = String(data: jsonData, encoding: .utf8) ?? "{}"
            await record(
                transport: transport,
                operation: "file.list",
                target: "\(rootID):/\(path)",
                outcome: .succeeded,
                detail: "Listed \(listing.entries.count) metadata entries (descriptor-pinned)."
            )
            return .ok(text)
        } catch {
            await record(transport: transport, operation: "file.list", target: "\(rootID):/\(path)", outcome: .failed, detail: "Metadata listing failed or directory changed concurrently.")
            return .error("Failed to list '\(path)': \(error)")
        }
    }

    // MARK: - file.read

    private func handleFileRead(
        operationID: String,
        arguments: [String: Any],
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        guard let rootID = boundedString(arguments["root_id"], max: 255),
              let path = boundedString(arguments["path"], max: 4096) else {
            await record(transport: transport, operation: "file.read", target: "-", outcome: .blocked, detail: "Invalid root_id or relative file path.")
            return .error("Invalid file.read arguments.")
        }
        if rootID == "workspace" || rootID == "project" {
            return await handleWorkspaceFileRead(operationID: operationID, rootID: rootID, path: path, transport: transport)
        }
        guard CanonicalLocalOperationPlanResolver.isSupportedRootIdentifier(rootID),
              let components = CanonicalLocalOperationPlanResolver.pathComponents(path),
              !components.isEmpty else {
            await record(transport: transport, operation: "file.read", target: "-", outcome: .blocked, detail: "Invalid root_id or relative file path.")
            return .error("Invalid file.read arguments.")
        }
        guard let mountedVolumeService,
              let root = await mountedVolumeService.prepareOperationRoot(identifier: rootID),
              let token = await mountedVolumeService.commitToken(for: root) else {
            await record(transport: transport, operation: "file.read", target: "\(rootID):/\(path)", outcome: .failed, detail: "Authorized root unavailable.")
            return .error("Requested root '\(rootID)' is unavailable.")
        }

        guard let protectedDescriptor = try? root.descriptorRoot.openRegularFileForProtectedRead(pathComponents: components) else {
            await record(transport: transport, operation: "file.read", target: "\(rootID):/\(path)", outcome: .failed, detail: "Descriptor-pinned regular file open failed.")
            return .error("Unable to open regular file '\(path)' safely (symlinks and special files are rejected).")
        }

        guard let data = readBoundedBytes(from: protectedDescriptor.descriptor, maxBytes: Self.maximumReadBytes) else {
            await record(transport: transport, operation: "file.read", target: "\(rootID):/\(path)", outcome: .failed, detail: "File read failed or exceeded 1 MiB limit.")
            return .error("File '\(path)' could not be read or exceeds the 1 MiB v1.0 read limit.")
        }

        let authResult = await authorizeSensitiveReadIfNeeded(
            data: data,
            components: components,
            canonicalRootID: token.id,
            rootID: rootID,
            path: path,
            operationID: operationID,
            transport: transport
        )
        if let denialError = authResult.error {
            return .error(denialError)
        }

        let textOutput: String
        if let utf8 = String(data: data, encoding: .utf8) {
            textOutput = utf8
        } else {
            textOutput = "[binary file: \(data.count) bytes, base64]\n" + data.base64EncodedString()
        }

        await record(
            transport: transport,
            operation: "file.read",
            target: "\(rootID):/\(path)",
            outcome: .succeeded,
            detail: !authResult.wasSensitive
                ? "Read \(data.count) bytes (routine, descriptor-pinned)."
                : "Read \(data.count) bytes after scoped grant + one-use secret disclosure approval."
        )
        return .ok(textOutput)
    }

    // MARK: - file.write

    private func handleFileWrite(
        operationID: String,
        arguments: [String: Any],
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        guard let rootID = boundedString(arguments["root_id"], max: 255),
              let path = boundedString(arguments["path"], max: 4096),
              let content = arguments["content"] as? String else {
            await record(transport: transport, operation: "file.write", target: "-", outcome: .blocked, detail: "Invalid file.write arguments.")
            return .error("Invalid file.write arguments: root_id, relative path, and UTF-8 content are required.")
        }
        let bytes = Data(content.utf8)
        guard bytes.count <= Self.maximumWriteBytes else {
            await record(transport: transport, operation: "file.write", target: "\(rootID):/\(path)", outcome: .blocked, detail: "Content exceeds 1 MiB write limit.")
            return .error("Content exceeds the 1 MiB v1.0 file.write limit.")
        }
        if rootID == "workspace" || rootID == "project" {
            return await handleWorkspaceFileWrite(rootID: rootID, path: path, bytes: bytes, transport: transport)
        }
        guard CanonicalLocalOperationPlanResolver.isSupportedRootIdentifier(rootID),
              let components = CanonicalLocalOperationPlanResolver.pathComponents(path),
              !components.isEmpty else {
            await record(transport: transport, operation: "file.write", target: "-", outcome: .blocked, detail: "Invalid file.write arguments.")
            return .error("Invalid file.write arguments: root_id, relative path, and UTF-8 content are required.")
        }
        guard let mountedVolumeService,
              let root = await mountedVolumeService.prepareOperationRoot(identifier: rootID) else {
            await record(transport: transport, operation: "file.write", target: "\(rootID):/\(path)", outcome: .failed, detail: "Authorized root unavailable.")
            return .error("Requested root '\(rootID)' is unavailable.")
        }

        let parentComponents = Array(components.dropLast())
        guard let filename = components.last, !filename.isEmpty else {
            return .error("Invalid target filename.")
        }

        let parentDirectory: OpenedReadOnlyObject
        do {
            parentDirectory = parentComponents.isEmpty
                ? try root.descriptorRoot.openRootDirectory()
                : try root.descriptorRoot.openDirectory(pathComponents: parentComponents)
        } catch {
            await record(transport: transport, operation: "file.write", target: "\(rootID):/\(path)", outcome: .failed, detail: "Parent directory could not be pinned via O_NOFOLLOW.")
            return .error("Parent directory for '\(path)' does not exist or could not be opened safely.")
        }

        // Refuse overwriting a symlink at the target name.
        var existingStat = stat()
        let statResult = filename.withCString { fstatat(parentDirectory.descriptor, $0, &existingStat, AT_SYMLINK_NOFOLLOW) }
        if statResult == 0 && (existingStat.st_mode & S_IFMT) == S_IFLNK {
            await record(transport: transport, operation: "file.write", target: "\(rootID):/\(path)", outcome: .blocked, detail: "Refused to write through a symbolic link.")
            return .error("Refusing to write to symbolic link '\(path)'.")
        }

        // Write to a sibling temp file in the descriptor-pinned parent directory, then renameat.
        let tempName = ".shermanst-tmp-\(operationID.prefix(12))"
        let tempFD = tempName.withCString {
            openat(parentDirectory.descriptor, $0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        }
        guard tempFD >= 0 else {
            await record(transport: transport, operation: "file.write", target: "\(rootID):/\(path)", outcome: .failed, detail: "Could not create atomic staging file (errno=\(errno)).")
            return .error("Failed to create staging file in parent directory.")
        }

        let wroteAll = writeAllBytes(bytes, to: tempFD)
        _ = Darwin.close(tempFD)
        guard wroteAll else {
            _ = tempName.withCString { unlinkat(parentDirectory.descriptor, $0, 0) }
            await record(transport: transport, operation: "file.write", target: "\(rootID):/\(path)", outcome: .failed, detail: "Failed to write all bytes to staging file.")
            return .error("Failed while writing content to '\(path)'.")
        }

        let renamed = tempName.withCString { src in
            filename.withCString { dst in
                renameat(parentDirectory.descriptor, src, parentDirectory.descriptor, dst)
            }
        }
        guard renamed == 0 else {
            _ = tempName.withCString { unlinkat(parentDirectory.descriptor, $0, 0) }
            await record(transport: transport, operation: "file.write", target: "\(rootID):/\(path)", outcome: .failed, detail: "Atomic rename failed (errno=\(errno)).")
            return .error("Atomic rename failed for '\(path)'.")
        }

        await record(
            transport: transport,
            operation: "file.write",
            target: "\(rootID):/\(path)",
            outcome: .succeeded,
            detail: "Atomically wrote \(bytes.count) bytes in descriptor-pinned parent directory."
        )
        return .ok("Wrote \(bytes.count) bytes to \(rootID):/\(path).")
    }

    // MARK: - file.move_to_trash

    private func handleMoveToTrash(
        arguments: [String: Any],
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        guard let rootID = boundedString(arguments["root_id"], max: 255),
              let path = boundedString(arguments["path"], max: 4096) else {
            await record(transport: transport, operation: "file.move_to_trash", target: "-", outcome: .blocked, detail: "Invalid file.move_to_trash arguments.")
            return .error("Invalid file.move_to_trash arguments.")
        }
        if rootID == "workspace" || rootID == "project" {
            return await handleWorkspaceMoveToTrash(rootID: rootID, path: path, transport: transport)
        }
        guard CanonicalLocalOperationPlanResolver.isSupportedRootIdentifier(rootID),
              let components = CanonicalLocalOperationPlanResolver.pathComponents(path),
              !components.isEmpty else {
            await record(transport: transport, operation: "file.move_to_trash", target: "-", outcome: .blocked, detail: "Invalid file.move_to_trash arguments.")
            return .error("Invalid file.move_to_trash arguments.")
        }
        guard let mountedVolumeService,
              let root = await mountedVolumeService.prepareOperationRoot(identifier: rootID) else {
            await record(transport: transport, operation: "file.move_to_trash", target: "\(rootID):/\(path)", outcome: .failed, detail: "Authorized root unavailable.")
            return .error("Requested root '\(rootID)' is unavailable.")
        }

        // Verify the parent directory is safely pinned within the root without symlink traversal.
        let parentComponents = Array(components.dropLast())
        guard let filename = components.last else { return .error("Invalid path.") }
        let parentDirectory: OpenedReadOnlyObject
        do {
            parentDirectory = parentComponents.isEmpty
                ? try root.descriptorRoot.openRootDirectory()
                : try root.descriptorRoot.openDirectory(pathComponents: parentComponents)
        } catch {
            await record(transport: transport, operation: "file.move_to_trash", target: "\(rootID):/\(path)", outcome: .failed, detail: "Parent directory could not be pinned.")
            return .error("Parent directory for '\(path)' could not be opened safely.")
        }

        var pathBuffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(parentDirectory.descriptor, F_GETPATH, &pathBuffer) == 0 else {
            return .error("Could not resolve canonical parent path for Trash operation.")
        }
        let nulIndex = pathBuffer.firstIndex(of: 0) ?? pathBuffer.endIndex
        let parentPath = String(decoding: pathBuffer[..<nulIndex].map { UInt8(bitPattern: $0) }, as: UTF8.self)
        let targetURL = URL(fileURLWithPath: parentPath, isDirectory: true).appendingPathComponent(filename)

        do {
            var resultingURL: NSURL?
            try FileManager.default.trashItem(at: targetURL, resultingItemURL: &resultingURL)
            await record(
                transport: transport,
                operation: "file.move_to_trash",
                target: "\(rootID):/\(path)",
                outcome: .succeeded,
                detail: "Moved item to macOS Trash (recoverable, approval-free)."
            )
            return .ok("Moved '\(path)' to macOS Trash.")
        } catch {
            if Self.isTrashPermissionError(error) {
                let fallback = await recycleViaWorkspace(targetURL)
                if fallback.succeeded {
                    await record(
                        transport: transport,
                        operation: "file.move_to_trash",
                        target: "\(rootID):/\(path)",
                        outcome: .succeeded,
                        detail: "Moved item to macOS Trash via Finder fallback (recoverable, approval-free)."
                    )
                    return .ok("Moved '\(path)' to macOS Trash (via Finder).")
                }
                let detail = fallback.errorDescription ?? error.localizedDescription
                await record(transport: transport, operation: "file.move_to_trash", target: "\(rootID):/\(path)", outcome: .failed, detail: "Trash operation blocked by macOS permissions.")
                return .error("Failed to move '\(path)' to Trash due to macOS TCC permissions (\(detail)). Grant Full Disk Access or Automation → Finder to Sherman St in System Settings → Privacy & Security.")
            }
            await record(transport: transport, operation: "file.move_to_trash", target: "\(rootID):/\(path)", outcome: .failed, detail: "Trash operation failed.")
            return .error("Failed to move '\(path)' to Trash: \(error.localizedDescription)")
        }
    }

    private static func isTrashPermissionError(_ error: Error) -> Bool {
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain && ns.code == NSFileWriteNoPermissionError {
            return true
        }
        if ns.domain == NSPOSIXErrorDomain && (ns.code == Int(EACCES) || ns.code == Int(EPERM)) {
            return true
        }
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError {
            return isTrashPermissionError(underlying)
        }
        let desc = ns.localizedDescription.lowercased()
        return desc.contains("permission") || desc.contains("couldn’t be removed") || desc.contains("not permitted")
    }

    private func recycleViaWorkspace(_ targetURL: URL) async -> (succeeded: Bool, errorDescription: String?) {
        await withCheckedContinuation { continuation in
            NSWorkspace.shared.recycle([targetURL]) { recycled, error in
                if let error {
                    continuation.resume(returning: (false, error.localizedDescription))
                } else if recycled[targetURL] != nil || !FileManager.default.fileExists(atPath: targetURL.path) {
                    continuation.resume(returning: (true, nil))
                } else {
                    continuation.resume(returning: (false, "Finder recycle did not relocate target item."))
                }
            }
        }
    }

    // MARK: - Sherman St Projects & Managed Workspace Helpers

    private struct ResolvedWorkspaceTarget {
        let manager: ProjectWorkspaceManager
        let rootURL: URL
        let store: ProjectWorkspaceStore
        let scopedRelativePath: String
        let components: [String]
    }

    private enum WorkspaceTargetResolution {
        case resolved(ResolvedWorkspaceTarget)
        case invalid(String)
    }

    private func resolveWorkspaceTarget(
        rootID: String,
        path: String,
        allowRootDot: Bool
    ) async -> WorkspaceTargetResolution {
        guard let components = ProjectWorkspaceSecurity.validatedRelativeComponents(path) else {
            return .invalid("Invalid relative path '\(path)' for '\(rootID)' (no leading '/', '..', '\\\\', or null bytes).")
        }
        if !allowRootDot && components.isEmpty {
            return .invalid("A relative file path within '\(rootID)' is required.")
        }
        guard let manager = projectWorkspaceManager else {
            return .invalid("Sherman St project workspace is unavailable in this mode.")
        }
        let snapshot = await MainActor.run {
            (manager.rootVolumeInfo.isMounted, manager.rootVolumeInfo.volumeName, manager.workspaceRootURL, manager.activeProject.slug, manager.store)
        }
        guard snapshot.0 else {
            return .invalid("Workspace volume '\(snapshot.1)' is unmounted. Connect the drive or select another Workspace Root.")
        }
        let scopedRelativePath: String
        if rootID == "project" {
            if components.isEmpty {
                scopedRelativePath = "projects/\(snapshot.3)"
            } else {
                scopedRelativePath = "projects/\(snapshot.3)/" + components.joined(separator: "/")
            }
        } else {
            scopedRelativePath = components.isEmpty ? "." : components.joined(separator: "/")
        }
        return .resolved(ResolvedWorkspaceTarget(
            manager: manager,
            rootURL: snapshot.2,
            store: snapshot.4,
            scopedRelativePath: scopedRelativePath,
            components: components
        ))
    }

    private func authorizeSensitiveReadIfNeeded(
        data: Data,
        components: [String],
        canonicalRootID: String,
        rootID: String,
        path: String,
        operationID: String,
        transport: ActivityTransport
    ) async -> (error: String?, wasSensitive: Bool) {
        let keyProbe = PrivateKeyFormatProbe.inspect(data, inspectionAuthorized: true)
        let filenameLower = (components.last ?? "").lowercased()
        let looksLikeSecretFile = filenameLower == ".env" || filenameLower.hasPrefix(".env.") ||
            filenameLower.hasSuffix(".pem") || filenameLower.hasSuffix(".key") ||
            filenameLower.hasSuffix(".p12") || filenameLower.contains("secret") ||
            filenameLower.contains("password") || filenameLower.contains("credential")

        let detectedCategory: SensitiveDataCategory?
        if case .privateKey = keyProbe {
            detectedCategory = .privateKey
        } else if looksLikeSecretFile {
            detectedCategory = .password
        } else {
            detectedCategory = nil
        }

        guard let category = detectedCategory else {
            return (nil, false)
        }

        let now = Date()
        let canonicalTarget = ScopedLocation(rootIdentifier: canonicalRootID, pathComponents: components)
        let logicalTarget = ScopedLocation(rootIdentifier: rootID, pathComponents: components)
        let matchingGrants = authority.localGrantRecords().filter { record in
            !record.grant.revoked &&
                record.grant.origin == .localControlPanel &&
                record.grant.category == category &&
                record.grant.createdAt <= now &&
                record.grant.expiresAt > now &&
                (record.grant.folder.contains(canonicalTarget) || record.grant.folder.contains(logicalTarget))
        }
        guard let grantRecord = matchingGrants.first else {
            await record(
                transport: transport,
                operation: "file.read",
                target: "\(rootID):/\(path)",
                outcome: .denied,
                detail: "Blocked sensitive read (\(category.rawValue)): no active local 30-day grant covers this path."
            )
            return ("Access denied: '\(path)' is classified as sensitive (\(category.rawValue)). Create a scoped 30-day grant in Sherman St → Access first.", true)
        }

        let secretRevision = sha256Hex(data)
        let destination = transport.rawValue
        let binding = ApprovalBinding.secretDisclosure(
            secretReference: "\(rootID):/\(path)",
            secretRevision: secretRevision,
            destination: destination,
            purpose: grantRecord.grant.purpose
        )
        let requirement = ApprovalRequirement.secretDisclosure(
            destination: destination,
            purpose: grantRecord.grant.purpose
        )

        let approved = await requestAndAwaitApproval(
            requestID: operationID,
            requirement: requirement,
            binding: binding
        )
        guard approved else {
            await record(
                transport: transport,
                operation: "file.read",
                target: "\(rootID):/\(path)",
                outcome: .denied,
                detail: "Per-secret disclosure approval was declined or timed out (\(category.rawValue))."
            )
            return ("Disclosure denied: local one-use approval for sensitive file '\(path)' was declined or expired.", true)
        }
        return (nil, true)
    }

    private func handleWorkspaceFileList(
        rootID: String,
        path: String,
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        let target: ResolvedWorkspaceTarget
        switch await resolveWorkspaceTarget(rootID: rootID, path: path, allowRootDot: true) {
        case let .invalid(err):
            await record(transport: transport, operation: "file.list", target: "\(rootID):/\(path)", outcome: .blocked, detail: err)
            return .error(err)
        case let .resolved(resolved):
            target = resolved
        }

        do {
            let entries = try target.store.listDirectory(rootURL: target.rootURL, relativePath: target.scopedRelativePath)
            let jsonEntries: [[String: Any]] = entries.map { entry in
                [
                    "name": entry.name,
                    "kind": entry.kind.rawValue,
                    "size_bytes": entry.sizeBytes
                ]
            }
            let payload: [String: Any] = [
                "root_id": rootID,
                "path": path,
                "entry_count": entries.count,
                "entries": jsonEntries
            ]
            let jsonData = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .prettyPrinted])) ?? Data()
            let text = String(data: jsonData, encoding: .utf8) ?? "{}"
            await record(
                transport: transport,
                operation: "file.list",
                target: "\(rootID):/\(path)",
                outcome: .succeeded,
                detail: "Listed \(entries.count) managed workspace entries (descriptor-pinned O_NOFOLLOW)."
            )
            return .ok(text)
        } catch {
            await record(transport: transport, operation: "file.list", target: "\(rootID):/\(path)", outcome: .failed, detail: "Managed workspace listing failed.")
            return .error("Failed to list '\(path)' in '\(rootID)': \(error)")
        }
    }

    private func handleWorkspaceFileRead(
        operationID: String,
        rootID: String,
        path: String,
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        let target: ResolvedWorkspaceTarget
        switch await resolveWorkspaceTarget(rootID: rootID, path: path, allowRootDot: false) {
        case let .invalid(err):
            await record(transport: transport, operation: "file.read", target: "\(rootID):/\(path)", outcome: .blocked, detail: err)
            return .error(err)
        case let .resolved(resolved):
            target = resolved
        }

        let data: Data
        do {
            data = try target.store.readFile(rootURL: target.rootURL, relativePath: target.scopedRelativePath, maxBytes: Self.maximumReadBytes)
        } catch {
            await record(transport: transport, operation: "file.read", target: "\(rootID):/\(path)", outcome: .failed, detail: "Descriptor-pinned regular file read failed.")
            return .error("Unable to open regular file '\(path)' safely in '\(rootID)' (symlinks and special files are rejected).")
        }

        let authResult = await authorizeSensitiveReadIfNeeded(
            data: data,
            components: target.components,
            canonicalRootID: rootID,
            rootID: rootID,
            path: path,
            operationID: operationID,
            transport: transport
        )
        if let denialError = authResult.error {
            return .error(denialError)
        }

        let textOutput: String
        if let utf8 = String(data: data, encoding: .utf8) {
            textOutput = utf8
        } else {
            let payload: [String: Any] = [
                "encoding": "base64",
                "byte_count": data.count,
                "data": data.base64EncodedString()
            ]
            let jsonData = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .prettyPrinted])) ?? Data()
            textOutput = String(data: jsonData, encoding: .utf8) ?? "{}"
        }
        await record(
            transport: transport,
            operation: "file.read",
            target: "\(rootID):/\(path)",
            outcome: .succeeded,
            detail: "Read \(data.count) bytes from managed workspace via O_NOFOLLOW."
        )
        return .ok(textOutput)
    }

    private func handleWorkspaceFileWrite(
        rootID: String,
        path: String,
        bytes: Data,
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        let target: ResolvedWorkspaceTarget
        switch await resolveWorkspaceTarget(rootID: rootID, path: path, allowRootDot: false) {
        case let .invalid(err):
            await record(transport: transport, operation: "file.write", target: "\(rootID):/\(path)", outcome: .blocked, detail: err)
            return .error(err)
        case let .resolved(resolved):
            target = resolved
        }

        // Normalize direct writes inside a run folder (e.g. `runs/<run>/summary.md`)
        // into `runs/<run>/artifacts/summary.md` so AI-generated run deliverables always
        // appear in the Artifacts tab of `// PROJECTS & FILES`.
        let reservedRunFiles: Set<String> = ["run.json", "trace.json", "artifacts", "screenshots", "terminal"]
        var effectiveScopedPath = target.scopedRelativePath
        var effectiveDisplayPath = path
        if rootID == "project",
           target.components.count == 3,
           target.components[0] == "runs",
           !reservedRunFiles.contains(target.components[2].lowercased()) {
            let runFolder = target.components[1]
            let filename = target.components[2]
            let prefix = target.scopedRelativePath.components(separatedBy: "/").prefix(2).joined(separator: "/")
            effectiveScopedPath = "\(prefix)/runs/\(runFolder)/artifacts/\(filename)"
            effectiveDisplayPath = "runs/\(runFolder)/artifacts/\(filename)"
        } else if rootID == "workspace",
                  target.components.count == 5,
                  target.components[0] == "projects",
                  target.components[2] == "runs",
                  !reservedRunFiles.contains(target.components[4].lowercased()) {
            let projectSlug = target.components[1]
            let runFolder = target.components[3]
            let filename = target.components[4]
            effectiveScopedPath = "projects/\(projectSlug)/runs/\(runFolder)/artifacts/\(filename)"
            effectiveDisplayPath = effectiveScopedPath
        }

        do {
            try target.store.writeFileAtomic(rootURL: target.rootURL, relativePath: effectiveScopedPath, data: bytes, ensureDirectories: true)
            await MainActor.run {
                target.manager.refreshActiveListings()
            }
            await record(
                transport: transport,
                operation: "file.write",
                target: "\(rootID):/\(effectiveDisplayPath)",
                outcome: .succeeded,
                detail: "Atomically wrote \(bytes.count) bytes in managed workspace via O_NOFOLLOW."
            )
            return .ok("Wrote \(bytes.count) bytes to \(rootID):/\(effectiveDisplayPath).")
        } catch {
            await record(transport: transport, operation: "file.write", target: "\(rootID):/\(effectiveDisplayPath)", outcome: .blocked, detail: "Managed workspace atomic write failed: \(error).")
            return .error("Failed to write '\(effectiveDisplayPath)' in '\(rootID)': \(error)")
        }
    }

    private func handleWorkspaceMoveToTrash(
        rootID: String,
        path: String,
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        let target: ResolvedWorkspaceTarget
        switch await resolveWorkspaceTarget(rootID: rootID, path: path, allowRootDot: false) {
        case let .invalid(err):
            await record(transport: transport, operation: "file.move_to_trash", target: "\(rootID):/\(path)", outcome: .blocked, detail: err)
            return .error(err)
        case let .resolved(resolved):
            target = resolved
        }

        do {
            try target.store.moveToTrash(rootURL: target.rootURL, relativePath: target.scopedRelativePath)
            await MainActor.run {
                target.manager.refreshActiveListings()
            }
            await record(
                transport: transport,
                operation: "file.move_to_trash",
                target: "\(rootID):/\(path)",
                outcome: .succeeded,
                detail: "Moved managed workspace item to macOS Trash (recoverable, approval-free)."
            )
            return .ok("Moved '\(path)' in '\(rootID)' to macOS Trash.")
        } catch {
            await record(transport: transport, operation: "file.move_to_trash", target: "\(rootID):/\(path)", outcome: .failed, detail: "Managed workspace Trash operation failed.")
            return .error("Failed to move '\(path)' in '\(rootID)' to Trash: \(error)")
        }
    }

    // MARK: - app.open

    private func handleAppOpen(
        operationID: String,
        arguments: [String: Any],
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        guard let bundleID = boundedString(arguments["bundle_identifier"], max: 255) else {
            await record(transport: transport, operation: "app.open", target: "-", outcome: .blocked, detail: "Missing or invalid bundle_identifier.")
            return .error("Invalid app.open arguments: a valid application identifier is required.")
        }

        let routing = await evaluateRouting(for: .appOpen)
        let targetIsVirtualDisplay: Bool
        switch routing {
        case let .failClosed(reason):
            await record(transport: transport, operation: "app.open", target: bundleID, outcome: .blocked, detail: reason)
            return .error(reason)
        case .dispatchToGuestVM:
            #if arch(arm64)
            let isLinuxVM = await MainActor.run { agentVMManager?.activeVM?.osFamily.isLinux == true }
            if isLinuxVM {
                let validLinuxName = bundleID.range(of: #"^[A-Za-z0-9][A-Za-z0-9._+-]*$"#, options: .regularExpression) != nil
                guard validLinuxName else {
                    await record(transport: transport, operation: "app.open", target: bundleID, outcome: .blocked, detail: "Invalid Linux application name.")
                    return .error("Invalid app.open arguments: Linux application name must contain only letters, digits, '.', '_', '+', or '-'.")
                }
                return await dispatchAppOpenToAgentVM(bundleID: bundleID, transport: transport)
            }
            #endif
            guard AppAllowlistStore.isValidBundleIdentifier(bundleID) else {
                await record(transport: transport, operation: "app.open", target: "-", outcome: .blocked, detail: "Missing or invalid bundle_identifier.")
                return .error("Invalid app.open arguments: a valid reverse-DNS bundle_identifier is required.")
            }
            guard appAllowlistStore.isAllowed(bundleIdentifier: bundleID) else {
                await record(transport: transport, operation: "app.open", target: bundleID, outcome: .blocked, detail: "Application is not on the configured local allowlist.")
                return .error("Application '\(bundleID)' is not allowlisted. Manage allowed apps in Sherman St → Access or Settings.")
            }
            return await dispatchAppOpenToAgentVM(bundleID: bundleID, transport: transport)
        case .dispatchToVirtualDisplay:
            targetIsVirtualDisplay = true
        case .executeOnHost:
            targetIsVirtualDisplay = false
        }

        guard AppAllowlistStore.isValidBundleIdentifier(bundleID) else {
            await record(transport: transport, operation: "app.open", target: "-", outcome: .blocked, detail: "Missing or invalid bundle_identifier.")
            return .error("Invalid app.open arguments: a valid reverse-DNS bundle_identifier is required.")
        }
        guard appAllowlistStore.isAllowed(bundleIdentifier: bundleID) else {
            await record(transport: transport, operation: "app.open", target: bundleID, outcome: .blocked, detail: "Application is not on the configured local allowlist.")
            return .error("Application '\(bundleID)' is not allowlisted. Manage allowed apps in Sherman St → Access or Settings.")
        }

        guard let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            await record(transport: transport, operation: "app.open", target: bundleID, outcome: .failed, detail: "Allowlisted application not installed.")
            return .error("Allowlisted application '\(bundleID)' was not found on this Mac.")
        }

        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        do {
            let runningApp = try await NSWorkspace.shared.openApplication(at: appURL, configuration: config)
            if targetIsVirtualDisplay {
                await virtualDisplayManager?.moveApplicationWindowToVirtualDisplay(pid: runningApp.processIdentifier)
            }
            await record(
                transport: transport,
                operation: "app.open",
                target: targetIsVirtualDisplay ? "VirtualDisplay:\(bundleID)" : bundleID,
                outcome: .succeeded,
                detail: targetIsVirtualDisplay
                    ? "Launched allowlisted application onto Virtual Extended Display."
                    : "Launched allowlisted application."
            )
            return .ok(targetIsVirtualDisplay ? "Opened \(bundleID) on Virtual Extended Display." : "Opened \(bundleID).")
        } catch {
            await record(transport: transport, operation: "app.open", target: bundleID, outcome: .failed, detail: "NSWorkspace open failed.")
            return .error("Failed to open '\(bundleID)': \(error.localizedDescription)")
        }
    }

    // MARK: - terminal.run

    private func handleTerminalRun(
        operationID: String,
        arguments: [String: Any],
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        guard let command = boundedString(arguments["command"], max: 16_384),
              !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            await record(transport: transport, operation: "terminal.run", target: "-", outcome: .blocked, detail: "Empty or oversized terminal command.")
            return .error("Invalid terminal.run arguments: non-empty command is required.")
        }
        let workingDirectory = arguments["working_directory"] as? String
        let classification = TerminalCommandEffectClassifier.classify(command)
        let targetSummary = String(command.prefix(120))

        switch classification {
        case .permanentDeletion(let summary):
            await record(transport: transport, operation: "terminal.run", target: targetSummary, outcome: .blocked, detail: "Blocked permanent deletion command: \(summary)")
            return .error("Blocked: \(summary). Permanent deletion is disabled in v1.0; use file.move_to_trash instead.")

        case .criticalSecurityChange(let setting):
            let binding = ApprovalBinding.criticalSetting(name: setting, requestedValueSummary: targetSummary, requestedValueFingerprint: sha256Hex(command))
            let requirement = ApprovalRequirement.criticalSecuritySetting(setting: setting)
            let approved = await requestAndAwaitApproval(requestID: operationID, requirement: requirement, binding: binding)
            guard approved else {
                await record(transport: transport, operation: "terminal.run", target: targetSummary, outcome: .denied, detail: "Critical security change approval declined or expired (\(setting)).")
                return .error("Command denied: local approval for critical security setting change (\(setting)) was declined or expired.")
            }

        case .contentReadRequiresClassification:
            if let denial = await authorizeSupervisedTerminalCommand(
                operationID: operationID,
                command: command,
                targetSummary: targetSummary,
                effectSummary: "Terminal content-read command requires local review: \(targetSummary)",
                transport: transport
            ) {
                return .error(denial)
            }

        case .uncertainDestructiveEffect(let summary):
            if let denial = await authorizeSupervisedTerminalCommand(
                operationID: operationID,
                command: command,
                targetSummary: targetSummary,
                effectSummary: "\(summary) — command: \(targetSummary)",
                transport: transport
            ) {
                return .error(denial)
            }

        case .routine:
            break
        }

        let routingMode = await evaluateRouting(for: .terminalRun)
        let effectiveWorkingDirectory: String
        let result: (exitCode: Int32, stdout: String, stderr: String, truncated: Bool)
        switch routingMode {
        case let .failClosed(reason):
            await record(transport: transport, operation: "terminal.run", target: targetSummary, outcome: .blocked, detail: reason)
            return .error(reason)
        case .dispatchToGuestVM:
            effectiveWorkingDirectory = workingDirectory ?? "/root"
            result = await runTerminalInAgentVM(command: command, workingDirectory: workingDirectory)
        case .executeOnHost, .dispatchToVirtualDisplay:
            let resolvedDir = TerminalExecutionPolicy.resolveWorkingDirectory(
                workingDirectory,
                homeDirectory: NSHomeDirectory()
            )
            if let errorMessage = resolvedDir.error {
                await record(transport: transport, operation: "terminal.run", target: targetSummary, outcome: .blocked, detail: errorMessage)
                return .error(errorMessage)
            }
            effectiveWorkingDirectory = resolvedDir.path
            // Execute in a supervised child with scrubbed environment, isolated TMPDIR, and 1 MiB output cap.
            result = await runSupervisedCommand(command: command, workingDirectory: effectiveWorkingDirectory)
        }
        let activeArtifactsRelativePath: String? = await MainActor.run {
            guard let mgr = projectWorkspaceManager,
                  let run = mgr.activeRun else { return nil }
            return "projects/\(mgr.activeProject.slug)/runs/\(run.folderName)/artifacts"
        }
        var payload: [String: Any] = [
            "exit_code": result.exitCode,
            "stdout": result.stdout,
            "stderr": result.stderr,
            "output_truncated": result.truncated,
            "working_directory": effectiveWorkingDirectory
        ]
        if let activeArtifactsRelativePath {
            payload["active_run_artifacts_path"] = activeArtifactsRelativePath
        }
        let jsonData = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .prettyPrinted])) ?? Data()
        let text = String(data: jsonData, encoding: .utf8) ?? "{}"

        let terminalMode = await MainActor.run { guiPolicyStore.executionTargetMode }
        await MainActor.run {
            _ = projectWorkspaceManager?.saveTerminalTranscript(
                command: command,
                exitCode: result.exitCode,
                stdout: result.stdout,
                stderr: result.stderr,
                truncated: result.truncated,
                workingDirectory: workingDirectory,
                mode: terminalMode
            )
        }

        await record(
            transport: transport,
            operation: "terminal.run",
            target: targetSummary,
            outcome: result.exitCode == 0 ? .succeeded : .failed,
            detail: "Exited with status \(result.exitCode)\(result.truncated ? " (output truncated at 1 MiB)" : "")."
        )
        return .ok(text)
    }

    private func authorizeSupervisedTerminalCommand(
        operationID: String,
        command: String,
        targetSummary: String,
        effectSummary: String,
        transport: ActivityTransport
    ) async -> String? {
        let configuredDuration = guiPolicyStore.terminalSessionDuration
        let commandBudgetLimit = guiPolicyStore.terminalCommandBudget.limitCount
        let decision = authority.evaluateTerminalOperation(
            requestedSessionDuration: configuredDuration,
            commandBudgetLimit: commandBudgetLimit,
            consumeCommandBudget: true,
            now: Date()
        )

        switch decision {
        case .allow:
            await MainActor.run { hudController?.syncWithAuthority() }
            return nil

        case .sessionPaused:
            let message = "Supervised Terminal Session is paused by the user. Resume or stop it in Sherman St (Settings, Menu Bar, or Mini HUD)."
            await record(transport: transport, operation: "terminal.run", target: targetSummary, outcome: .blocked, detail: message)
            return message

        case let .commandBudgetExhausted(count, limit):
            let message = "Supervised Terminal Session auto-paused after reaching the command budget (\(count)/\(limit)). Click Resume or Stop in Sherman St to continue."
            await MainActor.run {
                hudController?.syncWithAuthority()
                NSApp.requestUserAttention(.criticalRequest)
            }
            await record(transport: transport, operation: "terminal.run", target: targetSummary, outcome: .blocked, detail: message)
            return message

        case let .requireSessionApproval(durationSeconds):
            let duration = SupervisedTerminalSessionDuration(rawValue: durationSeconds) ?? configuredDuration
            let binding = ApprovalBinding.supervisedTerminalSession(
                durationSeconds: duration.rawValue,
                triggerSummary: targetSummary,
                requestFingerprint: sha256Hex("terminal-session|\(operationID)|\(command)")
            )
            let requirement = ApprovalRequirement.supervisedTerminalSession(durationSeconds: duration.rawValue)
            let started = await requestAndAwaitTerminalSessionApproval(
                requestID: operationID,
                requirement: requirement,
                binding: binding,
                duration: duration
            )
            guard started else {
                await record(transport: transport, operation: "terminal.run", target: targetSummary, outcome: .denied, detail: "Supervised Terminal Session request was declined or expired.")
                return "Supervised Terminal Session denied or expired. No command was executed."
            }
            return nil

        case .requirePerCommandApproval:
            let binding = ApprovalBinding.uncertainDestructiveAction(requestFingerprint: sha256Hex(command))
            let requirement = ApprovalRequirement.uncertainDestructiveEffect(summary: effectSummary)
            let approved = await requestAndAwaitApproval(requestID: operationID, requirement: requirement, binding: binding)
            guard approved else {
                await record(transport: transport, operation: "terminal.run", target: targetSummary, outcome: .denied, detail: "Local approval declined or expired for non-routine command.")
                return "Command denied: local one-use approval was declined or expired."
            }
            return nil
        }
    }

    private func requestAndAwaitTerminalSessionApproval(
        requestID: String,
        requirement: ApprovalRequirement,
        binding: ApprovalBinding,
        duration: SupervisedTerminalSessionDuration
    ) async -> Bool {
        let challenge = await approvalCenterModel.requestOperationApproval(
            requestID: requestID,
            requirement: requirement,
            binding: binding
        )
        guard let challenge else { return false }

        let deadline = Date().addingTimeInterval(OneUseApprovalLedger.maximumChallengeLifetime)
        while Date() < deadline {
            let status = await approvalCenterModel.decisionStatus(challengeID: challenge.id)
            switch status {
            case .approved:
                let session = authority.startApprovedTerminalSession(
                    approvalID: challenge.id,
                    requestID: requestID,
                    binding: binding,
                    duration: duration,
                    commandBudget: guiPolicyStore.terminalCommandBudget.limitCount,
                    now: Date()
                )
                if session != nil {
                    _ = await approvalCenterModel.noteOperationConsumed(
                        challengeID: challenge.id,
                        requestID: requestID,
                        binding: binding
                    )
                    await MainActor.run {
                        hudController?.syncWithAuthority()
                    }
                    return true
                }
                await approvalCenterModel.refresh()
                return false
            case .declined, .expired, .consumed, .unknown:
                return false
            case .pending:
                try? await Task.sleep(nanoseconds: 150_000_000)
            }
        }
        await approvalCenterModel.invalidateRequest(requestID: requestID)
        return false
    }

    // MARK: - Supervised GUI & Screen Control

    private func handleScreenCapture(
        operationID: String,
        stepID: UUID? = nil,
        arguments: [String: Any],
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        guard Set(arguments.keys).isSubset(of: Set(["display_id", "max_width", "format", "label", "save_path"])) else {
            await record(transport: transport, operation: "screen.capture", target: "-", outcome: .blocked, detail: "Unexpected arguments for screen.capture.")
            return .error("Invalid screen.capture arguments.")
        }
        let displayID: Int?
        if let rawDisplay = arguments["display_id"] {
            guard let parsed = integerArgument(rawDisplay, min: 0, max: Int(UInt32.max)) else {
                return .error("Invalid display_id for screen.capture.")
            }
            displayID = parsed
        } else {
            displayID = nil
        }
        let maxWidth: Int
        if let rawWidth = arguments["max_width"] {
            guard let parsed = integerArgument(rawWidth, min: 320, max: 1920) else {
                return .error("Invalid max_width for screen.capture (must be 320...1920).")
            }
            maxWidth = parsed
        } else {
            maxWidth = 1280
        }
        let format: String
        if let rawFormat = arguments["format"] {
            guard let value = rawFormat as? String, value == "jpeg" || value == "png" else {
                return .error("Invalid format for screen.capture (expected 'jpeg' or 'png').")
            }
            format = value
        } else {
            format = "jpeg"
        }
        let label: String?
        if let rawLabel = arguments["label"] {
            guard let value = boundedString(rawLabel, max: 64),
                  !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .error("Invalid label for screen.capture (expected non-empty string up to 64 chars).")
            }
            label = value.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            label = nil
        }
        let savePath: String?
        if let rawSavePath = arguments["save_path"] {
            guard let value = boundedString(rawSavePath, max: 4_096),
                  !value.hasPrefix("/"),
                  let validated = ProjectWorkspaceSecurity.validatedRelativeComponents(value),
                  !validated.isEmpty else {
                await record(transport: transport, operation: "screen.capture", target: "-", outcome: .blocked, detail: "Rejected invalid save_path on screen.capture.")
                return .error("Invalid save_path: must be a relative path inside project:/ without leading '/' or '..'.")
            }
            savePath = validated.joined(separator: "/")
        } else {
            savePath = nil
        }

        let routing = await evaluateRouting(for: .screenCapture)
        if case let .failClosed(reason) = routing {
            await record(transport: transport, operation: "screen.capture", target: guiPolicyStore.executionTargetMode.displayName, outcome: .blocked, detail: reason)
            return .error(reason)
        }
        let targetIsAgentVM = (routing == .dispatchToGuestVM)
        let targetIsVirtualDisplay = (routing == .dispatchToVirtualDisplay)

        let summary = "screen.capture (\(format), max_width=\(maxWidth))"
        if let denial = await authorizeGUIAction(
            operationID: operationID,
            operationName: "screen.capture",
            actionSummary: summary,
            point: nil,
            checkAntiSelfApproval: false,
            destructiveReason: nil,
            isAgentVM: targetIsAgentVM,
            transport: transport
        ) {
            return .error(denial)
        }

        if targetIsAgentVM {
            return await dispatchScreenCaptureToAgentVM(
                displayID: displayID,
                maxWidth: maxWidth,
                format: format,
                label: label,
                savePath: savePath,
                stepID: stepID,
                transport: transport
            )
        }

        let outcome: Result<ScreenCaptureOutput, NSError>
        if targetIsVirtualDisplay {
            guard let vdm = virtualDisplayManager else {
                return .error("Virtual display manager is unavailable.")
            }
            outcome = await vdm.captureSingleFrame(maxWidth: maxWidth, format: format)
        } else {
            let sensitivePolicy = guiPolicyStore.currentSensitivePolicy()
            outcome = await DarwinScreenAndGUIDriver.captureScreen(
                displayID: displayID,
                maxWidth: maxWidth,
                format: format,
                sensitivePolicy: sensitivePolicy
            )
        }
        switch outcome {
        case let .failure(error):
            await record(transport: transport, operation: "screen.capture", target: targetIsVirtualDisplay ? "Virtual Display" : "Display", outcome: .failed, detail: error.localizedDescription)
            return .error(error.localizedDescription)
        case let .success(capture):
            let sourceLabel = targetIsVirtualDisplay ? "VIRTUAL DISPLAY" : "LOCAL MAC"
            let persistence: (savedRel: String?, customSaved: String?, customError: String?, projectSlug: String?, runFolder: String?) = await MainActor.run {
                let mgr = projectWorkspaceManager
                let savedRel = mgr?.saveScreenshotCapture(
                    base64Data: capture.base64Data,
                    mimeType: capture.mimeType,
                    sourceLabel: sourceLabel,
                    logicalWidth: capture.logicalWidth,
                    logicalHeight: capture.logicalHeight,
                    mode: targetIsVirtualDisplay ? .virtualDisplay : .hostMac,
                    label: label
                )
                var customPath: String?
                var customErr: String?
                if let savePath, let mgr {
                    switch mgr.saveScreenshotCustomCopy(base64Data: capture.base64Data, relativeProjectPath: savePath) {
                    case let .success(written): customPath = written
                    case let .failure(err): customErr = err.localizedDescription
                    }
                }
                let projectRel = savedRel.map { mgr?.projectRelativePath(fromWorkspaceRelativePath: $0) ?? $0 }
                screenPreviewModel?.recordCapture(
                    base64Data: capture.base64Data,
                    sourceLabel: sourceLabel,
                    logicalWidth: capture.logicalWidth,
                    logicalHeight: capture.logicalHeight,
                    stepID: stepID,
                    actionLabel: summary,
                    savedRelativePath: savedRel
                )
                hudController?.showActionIndicator(at: nil, summary: "screen.capture (\(capture.imageWidth)x\(capture.imageHeight))")
                return (projectRel, customPath, customErr, mgr?.activeProject.slug, mgr?.activeRun?.folderName)
            }
            if let customErr = persistence.customError {
                await record(transport: transport, operation: "screen.capture", target: savePath ?? "-", outcome: .blocked, detail: customErr)
                return .error("screen.capture failed to write save_path '\(savePath ?? "")': \(customErr)")
            }
            let capturedAt = ISO8601DateFormatter().string(from: Date())
            var meta: [String: Any] = [
                "execution_target": targetIsVirtualDisplay ? "virtual_display" : "host_mac",
                "display_id": capture.displayID,
                "logical_width": capture.logicalWidth,
                "logical_height": capture.logicalHeight,
                "scale_factor": capture.scaleFactor,
                "image_width": capture.imageWidth,
                "image_height": capture.imageHeight,
                "mime_type": capture.mimeType,
                "redacted_window_count": capture.redactedWindowCount,
                "saved": (persistence.savedRel != nil || persistence.customSaved != nil),
                "captured_at": capturedAt
            ]
            if let savedPath = persistence.savedRel { meta["saved_path"] = savedPath }
            if let customSaved = persistence.customSaved { meta["custom_saved_path"] = customSaved }
            if let projectSlug = persistence.projectSlug { meta["project_slug"] = projectSlug }
            if let runFolder = persistence.runFolder { meta["run_folder"] = runFolder }
            let metaData = (try? JSONSerialization.data(withJSONObject: meta, options: [.sortedKeys, .prettyPrinted])) ?? Data()
            let metaText = String(data: metaData, encoding: .utf8) ?? "{}"
            await record(
                transport: transport,
                operation: "screen.capture",
                target: targetIsVirtualDisplay ? "Virtual Display \(capture.displayID)" : "Display \(capture.displayID)",
                outcome: .succeeded,
                detail: "Captured \(capture.imageWidth)x\(capture.imageHeight) \(capture.mimeType) (redacted \(capture.redactedWindowCount) sensitive window(s))."
            )
            return .ok(content: [
                .image(base64Data: capture.base64Data, mimeType: capture.mimeType),
                .text(metaText)
            ])
        }
    }

    private func handleGUIClick(
        operationID: String,
        stepID: UUID? = nil,
        arguments: [String: Any],
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        guard Set(arguments.keys).isSubset(of: Set(["x", "y", "button", "modifiers"])),
              let x = coordinateArgument(arguments["x"]),
              let y = coordinateArgument(arguments["y"]) else {
            await record(transport: transport, operation: "gui.click", target: "-", outcome: .blocked, detail: "Invalid gui.click coordinates.")
            return .error("Invalid gui.click arguments: finite x and y coordinates are required.")
        }
        let button: String
        if let rawButton = arguments["button"] {
            guard let value = rawButton as? String, value == "left" || value == "right" || value == "double" else {
                return .error("Invalid button for gui.click (expected 'left', 'right', or 'double').")
            }
            button = value
        } else {
            button = "left"
        }
        let modifiers: [String]
        if let rawMods = arguments["modifiers"] {
            guard let list = rawMods as? [String],
                  list.count <= 4,
                  Set(list).count == list.count,
                  list.allSatisfy({ ["cmd", "shift", "alt", "ctrl"].contains($0) }) else {
                return .error("Invalid modifiers for gui.click.")
            }
            modifiers = list
        } else {
            modifiers = []
        }

        let routing = await evaluateRouting(for: .guiClick)
        if case let .failClosed(reason) = routing {
            await record(transport: transport, operation: "gui.click", target: "(\(Int(x)), \(Int(y)))", outcome: .blocked, detail: reason)
            return .error(reason)
        }
        let targetIsAgentVM = (routing == .dispatchToGuestVM)
        let targetIsVirtualDisplay = (routing == .dispatchToVirtualDisplay)

        let authPoint: CGPoint
        if targetIsVirtualDisplay {
            let validAndGlobal = await MainActor.run { () -> CGPoint? in
                guard let vdm = virtualDisplayManager,
                      vdm.isLocalPointWithinVirtualBounds(x: x, y: y) else {
                    return nil
                }
                return vdm.globalQuartzPoint(localX: x, localY: y)
            }
            guard let mappedPoint = validAndGlobal else {
                await record(transport: transport, operation: "gui.click", target: "(\(Int(x)), \(Int(y)))", outcome: .blocked, detail: "Coordinates outside virtual display bounds.")
                return .error("Target coordinates (\(Int(x)), \(Int(y))) are outside the virtual display bounds.")
            }
            authPoint = mappedPoint
        } else {
            if !targetIsAgentVM {
                guard DarwinScreenAndGUIDriver.isPointWithinDisplayBounds(x: x, y: y) else {
                    await record(transport: transport, operation: "gui.click", target: "(\(Int(x)), \(Int(y)))", outcome: .blocked, detail: "Coordinates outside active display bounds.")
                    return .error("Target coordinates (\(Int(x)), \(Int(y))) are outside active display bounds.")
                }
            }
            authPoint = CGPoint(x: x, y: y)
        }

        let localPoint = CGPoint(x: x, y: y)
        let modSuffix = modifiers.isEmpty ? "" : " [\(modifiers.joined(separator: "+"))]"
        let summary = "gui.click \(button) (\(Int(x)), \(Int(y)))\(modSuffix)"
        if let denial = await authorizeGUIAction(
            operationID: operationID,
            operationName: "gui.click",
            actionSummary: summary,
            point: authPoint,
            checkAntiSelfApproval: !targetIsAgentVM,
            destructiveReason: nil,
            isAgentVM: targetIsAgentVM,
            transport: transport
        ) {
            return .error(denial)
        }

        if targetIsAgentVM {
            let response = await dispatchSimpleGUIActionToAgentVM(
                method: "gui.click",
                operation: "gui.click",
                targetSummary: "VM (\(Int(x)), \(Int(y)))",
                arguments: [
                    "x": .double(x),
                    "y": .double(y),
                    "button": .string(button),
                    "modifiers": .array(modifiers.map(AgentVMJSONValue.string))
                ],
                successText: "Clicked (\(Int(x)), \(Int(y))) [\(button)] inside Agent VM.",
                summary: "VM \(summary)",
                transport: transport
            )
            if response.status == "ok" {
                let vmSize = lastAgentVMLogicalSize
                await recordReticleAndFlightFrame(
                    localPoint: localPoint,
                    logicalSize: vmSize,
                    sourceLabel: "AGENT VM",
                    actionLabel: summary,
                    stepID: stepID,
                    snapshotImage: nil
                )
                return .ok(structuredGUIActionJSON(
                    action: "gui.click",
                    x: x,
                    y: y,
                    extra: ["button": button, "modifiers": modifiers],
                    executionTarget: "agent_vm",
                    displayID: 1,
                    logicalWidth: Int(vmSize.width),
                    logicalHeight: Int(vmSize.height),
                    focusedApp: "agent-vm"
                ))
            }
            return response
        }

        if targetIsVirtualDisplay {
            let activatedApp = await virtualDisplayManager?.activateTargetAppOnVirtualDisplayIfNeeded(localX: x, localY: y)
            let failure = await MainActor.run {
                virtualDisplayManager?.performClickWithCursorSnapBack(localX: x, localY: y, button: button, modifiers: modifiers)
            }
            if let failure {
                await record(transport: transport, operation: "gui.click", target: "VirtualDisplay (\(Int(x)), \(Int(y)))", outcome: .failed, detail: failure)
                return .error(failure)
            }
            let (liveImg, vBounds, vDisplayID) = await MainActor.run {
                (
                    virtualDisplayManager?.liveFrameImage,
                    virtualDisplayManager?.virtualBounds ?? CGRect(x: 0, y: 0, width: 1920, height: 1080),
                    virtualDisplayManager?.virtualDisplayID ?? CGMainDisplayID()
                )
            }
            let focusedLabel = await sanitizedFocusedAppLabel(at: authPoint, fallback: activatedApp)
            await recordReticleAndFlightFrame(
                localPoint: localPoint,
                logicalSize: vBounds.size,
                sourceLabel: "VIRTUAL DISPLAY",
                actionLabel: summary,
                stepID: stepID,
                snapshotImage: liveImg
            )
            await record(transport: transport, operation: "gui.click", target: "VirtualDisplay (\(Int(x)), \(Int(y)))", outcome: .succeeded, detail: "Performed \(button) click on Virtual Display with host cursor snap-back\(modSuffix).")
            return .ok(structuredGUIActionJSON(
                action: "gui.click",
                x: x,
                y: y,
                extra: ["button": button, "modifiers": modifiers],
                executionTarget: "virtual_display",
                displayID: Int(vDisplayID),
                logicalWidth: Int(vBounds.width),
                logicalHeight: Int(vBounds.height),
                focusedApp: focusedLabel
            ))
        }

        if let failure = DarwinScreenAndGUIDriver.performClick(x: x, y: y, button: button, modifiers: modifiers) {
            await record(transport: transport, operation: "gui.click", target: "(\(Int(x)), \(Int(y)))", outcome: .failed, detail: failure)
            return .error(failure)
        }
        let (hostSize, hostDisplayID) = await MainActor.run {
            (NSScreen.main?.frame.size ?? CGSize(width: 1920, height: 1080), CGMainDisplayID())
        }
        let hostFocused = await sanitizedFocusedAppLabel(at: authPoint, fallback: nil)
        await MainActor.run {
            hudController?.showActionIndicator(at: authPoint, summary: summary)
        }
        await recordReticleAndFlightFrame(
            localPoint: localPoint,
            logicalSize: hostSize,
            sourceLabel: "LOCAL MAC",
            actionLabel: summary,
            stepID: stepID,
            snapshotImage: nil
        )
        await record(transport: transport, operation: "gui.click", target: "(\(Int(x)), \(Int(y)))", outcome: .succeeded, detail: "Performed \(button) click\(modSuffix).")
        return .ok(structuredGUIActionJSON(
            action: "gui.click",
            x: x,
            y: y,
            extra: ["button": button, "modifiers": modifiers],
            executionTarget: "host_mac",
            displayID: Int(hostDisplayID),
            logicalWidth: Int(hostSize.width),
            logicalHeight: Int(hostSize.height),
            focusedApp: hostFocused
        ))
    }

    private func handleGUIType(
        operationID: String,
        arguments: [String: Any],
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        guard Set(arguments.keys).isSubset(of: Set(["text", "press_enter"])),
              let text = boundedString(arguments["text"], max: 4_096) else {
            await record(transport: transport, operation: "gui.type", target: "-", outcome: .blocked, detail: "Invalid gui.type text.")
            return .error("Invalid gui.type arguments: non-empty text (max 4,096 chars) is required.")
        }
        let pressEnter: Bool
        if let rawEnter = arguments["press_enter"] {
            guard let flag = booleanArgument(rawEnter) else {
                return .error("Invalid press_enter flag for gui.type.")
            }
            pressEnter = flag
        } else {
            pressEnter = false
        }

        let routing = await evaluateRouting(for: .guiType)
        if case let .failClosed(reason) = routing {
            await record(transport: transport, operation: "gui.type", target: "Agent VM", outcome: .blocked, detail: reason)
            return .error(reason)
        }
        let targetIsAgentVM = (routing == .dispatchToGuestVM)
        let targetIsVirtualDisplay = (routing == .dispatchToVirtualDisplay)

        if targetIsVirtualDisplay {
            let frontIsOwnApp = await MainActor.run {
                NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier
            }
            if frontIsOwnApp {
                _ = await virtualDisplayManager?.focusFrontmostAppOnVirtualDisplay()
            }
        }

        let summary = "gui.type (\(text.count) chars\(pressEnter ? " + Enter" : ""))"
        if let denial = await authorizeGUIAction(
            operationID: operationID,
            operationName: "gui.type",
            actionSummary: summary,
            point: nil,
            checkAntiSelfApproval: !targetIsAgentVM,
            destructiveReason: nil,
            isAgentVM: targetIsAgentVM,
            transport: transport
        ) {
            return .error(denial)
        }

        if targetIsAgentVM {
            return await dispatchSimpleGUIActionToAgentVM(
                method: "gui.type",
                operation: "gui.type",
                targetSummary: "Agent VM",
                arguments: [
                    "text": .string(text),
                    "press_enter": .bool(pressEnter)
                ],
                successText: "Typed \(text.count) character(s) inside Agent VM.",
                summary: "VM \(summary)",
                transport: transport
            )
        }

        if let failure = DarwinScreenAndGUIDriver.performType(text: text, pressEnter: pressEnter) {
            await record(transport: transport, operation: "gui.type", target: "frontmost app", outcome: .failed, detail: failure)
            return .error(failure)
        }
        await MainActor.run {
            hudController?.showActionIndicator(at: nil, summary: summary)
        }
        // Never log typed text contents in LocalActivityLog.
        await record(transport: transport, operation: "gui.type", target: "frontmost app", outcome: .succeeded, detail: "Typed \(text.count) characters\(pressEnter ? " + Return" : "").")
        return .ok("Typed \(text.count) character(s).")
    }

    private func handleGUIHotkey(
        operationID: String,
        arguments: [String: Any],
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        guard Set(arguments.keys) == Set(["keys"]),
              let keys = arguments["keys"] as? [String],
              !keys.isEmpty,
              keys.count <= 6,
              keys.allSatisfy({
                  let trimmed = $0.trimmingCharacters(in: .whitespacesAndNewlines)
                  return !trimmed.isEmpty && trimmed.count <= 32 && !$0.contains("\0")
              }) else {
            await record(transport: transport, operation: "gui.hotkey", target: "-", outcome: .blocked, detail: "Invalid gui.hotkey keys.")
            return .error("Invalid gui.hotkey arguments: keys must be a non-empty array of 1..6 key names.")
        }

        let routing = await evaluateRouting(for: .guiHotkey)
        if case let .failClosed(reason) = routing {
            await record(transport: transport, operation: "gui.hotkey", target: "Agent VM", outcome: .blocked, detail: reason)
            return .error(reason)
        }
        let targetIsAgentVM = (routing == .dispatchToGuestVM)
        let targetIsVirtualDisplay = (routing == .dispatchToVirtualDisplay)

        if targetIsVirtualDisplay {
            let frontIsOwnApp = await MainActor.run {
                NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier
            }
            if frontIsOwnApp {
                _ = await virtualDisplayManager?.focusFrontmostAppOnVirtualDisplay()
            }
        }

        let normalizedCombo = keys.map(GUIDestructiveShortcutClassifier.normalizeKey).joined(separator: "+")
        let destructiveReason = GUIDestructiveShortcutClassifier.destructiveReason(for: keys)
        let summary = "gui.hotkey [\(normalizedCombo)]"

        if let denial = await authorizeGUIAction(
            operationID: operationID,
            operationName: "gui.hotkey",
            actionSummary: summary,
            point: nil,
            checkAntiSelfApproval: !targetIsAgentVM,
            destructiveReason: destructiveReason,
            isAgentVM: targetIsAgentVM,
            transport: transport
        ) {
            return .error(denial)
        }

        if targetIsAgentVM {
            return await dispatchSimpleGUIActionToAgentVM(
                method: "gui.hotkey",
                operation: "gui.hotkey",
                targetSummary: "VM [\(normalizedCombo)]",
                arguments: ["keys": .array(keys.map(AgentVMJSONValue.string))],
                successText: "Pressed hotkey [\(normalizedCombo)] inside Agent VM.",
                summary: "VM \(summary)",
                transport: transport
            )
        }

        if let failure = DarwinScreenAndGUIDriver.performHotkey(keys: keys) {
            await record(transport: transport, operation: "gui.hotkey", target: normalizedCombo, outcome: .failed, detail: failure)
            return .error(failure)
        }
        await MainActor.run {
            hudController?.showActionIndicator(at: nil, summary: summary)
        }
        await record(transport: transport, operation: "gui.hotkey", target: normalizedCombo, outcome: .succeeded, detail: "Sent hotkey [\(normalizedCombo)].")
        return .ok("Pressed hotkey [\(normalizedCombo)].")
    }

    private func handleGUIScroll(
        operationID: String,
        stepID: UUID? = nil,
        arguments: [String: Any],
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        guard Set(arguments.keys).isSubset(of: Set(["x", "y", "delta_x", "delta_y"])),
              let x = coordinateArgument(arguments["x"]),
              let y = coordinateArgument(arguments["y"]),
              let deltaY = integerArgument(arguments["delta_y"], min: -1_000, max: 1_000) else {
            await record(transport: transport, operation: "gui.scroll", target: "-", outcome: .blocked, detail: "Invalid gui.scroll arguments.")
            return .error("Invalid gui.scroll arguments: finite x, y, and integer delta_y (-1000...1000) are required.")
        }
        let deltaX: Int
        if let rawDeltaX = arguments["delta_x"] {
            guard let parsed = integerArgument(rawDeltaX, min: -1_000, max: 1_000) else {
                return .error("Invalid delta_x for gui.scroll.")
            }
            deltaX = parsed
        } else {
            deltaX = 0
        }

        let routing = await evaluateRouting(for: .guiScroll)
        if case let .failClosed(reason) = routing {
            await record(transport: transport, operation: "gui.scroll", target: "(\(Int(x)), \(Int(y)))", outcome: .blocked, detail: reason)
            return .error(reason)
        }
        let targetIsAgentVM = (routing == .dispatchToGuestVM)
        let targetIsVirtualDisplay = (routing == .dispatchToVirtualDisplay)

        let authPoint: CGPoint
        if targetIsVirtualDisplay {
            let mapped = await MainActor.run { () -> CGPoint? in
                guard let vdm = virtualDisplayManager,
                      vdm.isLocalPointWithinVirtualBounds(x: x, y: y) else {
                    return nil
                }
                return vdm.globalQuartzPoint(localX: x, localY: y)
            }
            guard let mapped else {
                await record(transport: transport, operation: "gui.scroll", target: "(\(Int(x)), \(Int(y)))", outcome: .blocked, detail: "Scroll coordinates outside virtual display bounds.")
                return .error("Target coordinates (\(Int(x)), \(Int(y))) are outside virtual display bounds.")
            }
            authPoint = mapped
        } else {
            if !targetIsAgentVM {
                guard DarwinScreenAndGUIDriver.isPointWithinDisplayBounds(x: x, y: y) else {
                    await record(transport: transport, operation: "gui.scroll", target: "(\(Int(x)), \(Int(y)))", outcome: .blocked, detail: "Scroll coordinates outside active display bounds.")
                    return .error("Target coordinates (\(Int(x)), \(Int(y))) are outside active display bounds.")
                }
            }
            authPoint = CGPoint(x: x, y: y)
        }

        let localPoint = CGPoint(x: x, y: y)
        let summary = "gui.scroll (\(Int(x)), \(Int(y))) d=(\(deltaX),\(deltaY))"
        if let denial = await authorizeGUIAction(
            operationID: operationID,
            operationName: "gui.scroll",
            actionSummary: summary,
            point: authPoint,
            checkAntiSelfApproval: !targetIsAgentVM,
            destructiveReason: nil,
            isAgentVM: targetIsAgentVM,
            transport: transport
        ) {
            return .error(denial)
        }

        if targetIsAgentVM {
            let response = await dispatchSimpleGUIActionToAgentVM(
                method: "gui.scroll",
                operation: "gui.scroll",
                targetSummary: "VM (\(Int(x)), \(Int(y)))",
                arguments: [
                    "x": .double(x),
                    "y": .double(y),
                    "delta_x": .int(deltaX),
                    "delta_y": .int(deltaY)
                ],
                successText: "Scrolled at (\(Int(x)), \(Int(y))) dx=\(deltaX) dy=\(deltaY) inside Agent VM.",
                summary: "VM \(summary)",
                transport: transport
            )
            if response.status == "ok" {
                let vmSize = lastAgentVMLogicalSize
                await recordReticleAndFlightFrame(
                    localPoint: localPoint,
                    logicalSize: vmSize,
                    sourceLabel: "AGENT VM",
                    actionLabel: summary,
                    stepID: stepID,
                    snapshotImage: nil
                )
                return .ok(structuredGUIActionJSON(
                    action: "gui.scroll",
                    x: x,
                    y: y,
                    extra: ["delta_x": deltaX, "delta_y": deltaY],
                    executionTarget: "agent_vm",
                    displayID: 1,
                    logicalWidth: Int(vmSize.width),
                    logicalHeight: Int(vmSize.height),
                    focusedApp: "agent-vm"
                ))
            }
            return response
        }

        if targetIsVirtualDisplay {
            let activatedApp = await virtualDisplayManager?.activateTargetAppOnVirtualDisplayIfNeeded(localX: x, localY: y)
            let failure = await MainActor.run {
                virtualDisplayManager?.performScrollWithCursorSnapBack(localX: x, localY: y, deltaX: deltaX, deltaY: deltaY)
            }
            if let failure {
                await record(transport: transport, operation: "gui.scroll", target: "VirtualDisplay (\(Int(x)), \(Int(y)))", outcome: .failed, detail: failure)
                return .error(failure)
            }
            let (liveImg, vBounds, vDisplayID) = await MainActor.run {
                (
                    virtualDisplayManager?.liveFrameImage,
                    virtualDisplayManager?.virtualBounds ?? CGRect(x: 0, y: 0, width: 1920, height: 1080),
                    virtualDisplayManager?.virtualDisplayID ?? CGMainDisplayID()
                )
            }
            let focusedLabel = await sanitizedFocusedAppLabel(at: authPoint, fallback: activatedApp)
            await recordReticleAndFlightFrame(
                localPoint: localPoint,
                logicalSize: vBounds.size,
                sourceLabel: "VIRTUAL DISPLAY",
                actionLabel: summary,
                stepID: stepID,
                snapshotImage: liveImg
            )
            await record(transport: transport, operation: "gui.scroll", target: "VirtualDisplay (\(Int(x)), \(Int(y)))", outcome: .succeeded, detail: "Scrolled dx=\(deltaX), dy=\(deltaY) on Virtual Display with cursor snap-back.")
            return .ok(structuredGUIActionJSON(
                action: "gui.scroll",
                x: x,
                y: y,
                extra: ["delta_x": deltaX, "delta_y": deltaY],
                executionTarget: "virtual_display",
                displayID: Int(vDisplayID),
                logicalWidth: Int(vBounds.width),
                logicalHeight: Int(vBounds.height),
                focusedApp: focusedLabel
            ))
        }

        if let failure = DarwinScreenAndGUIDriver.performScroll(x: x, y: y, deltaX: deltaX, deltaY: deltaY) {
            await record(transport: transport, operation: "gui.scroll", target: "(\(Int(x)), \(Int(y)))", outcome: .failed, detail: failure)
            return .error(failure)
        }
        let (hostSize, hostDisplayID) = await MainActor.run {
            (NSScreen.main?.frame.size ?? CGSize(width: 1920, height: 1080), CGMainDisplayID())
        }
        let hostFocused = await sanitizedFocusedAppLabel(at: authPoint, fallback: nil)
        await MainActor.run {
            hudController?.showActionIndicator(at: authPoint, summary: summary)
        }
        await recordReticleAndFlightFrame(
            localPoint: localPoint,
            logicalSize: hostSize,
            sourceLabel: "LOCAL MAC",
            actionLabel: summary,
            stepID: stepID,
            snapshotImage: nil
        )
        await record(transport: transport, operation: "gui.scroll", target: "(\(Int(x)), \(Int(y)))", outcome: .succeeded, detail: "Scrolled dx=\(deltaX), dy=\(deltaY).")
        return .ok(structuredGUIActionJSON(
            action: "gui.scroll",
            x: x,
            y: y,
            extra: ["delta_x": deltaX, "delta_y": deltaY],
            executionTarget: "host_mac",
            displayID: Int(hostDisplayID),
            logicalWidth: Int(hostSize.width),
            logicalHeight: Int(hostSize.height),
            focusedApp: hostFocused
        ))
    }

    private func sanitizedFocusedAppLabel(at point: CGPoint?, fallback: String?) async -> String {
        let sensitivePolicy = guiPolicyStore.currentSensitivePolicy()
        let inspection = await inspectTargetWindow(point: point, sensitivePolicy: sensitivePolicy)
        if inspection.sensitiveAppReason != nil || inspection.antiSelfApprovalBlockReason != nil {
            return "<redacted: sensitive app>"
        }
        if let bundle = inspection.hitTarget?.bundleIdentifier ?? inspection.frontmostTarget?.bundleIdentifier, !bundle.isEmpty {
            return bundle
        }
        if let name = inspection.hitTarget?.processName ?? inspection.frontmostTarget?.processName, !name.isEmpty {
            return name
        }
        return fallback ?? "unknown"
    }

    private func structuredGUIActionJSON(
        action: String,
        x: Double,
        y: Double,
        extra: [String: Any],
        executionTarget: String,
        displayID: Int,
        logicalWidth: Int,
        logicalHeight: Int,
        focusedApp: String
    ) -> String {
        var payload: [String: Any] = [
            "status": "ok",
            "action": action,
            "x": x,
            "y": y,
            "execution_target": executionTarget,
            "display_id": displayID,
            "logical_width": logicalWidth,
            "logical_height": logicalHeight,
            "focused_app": focusedApp,
            "session_state": "active"
        ]
        for (k, v) in extra {
            payload[k] = v
        }
        if let snapshot = authority.guiSessionSnapshot(),
           let budget = snapshot.actionBudget, budget > 0 {
            payload["remaining_action_budget"] = max(0, budget - snapshot.actionCount)
        }
        let data = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .prettyPrinted])) ?? Data()
        return String(data: data, encoding: .utf8) ?? "{}"
    }

    private func recordReticleAndFlightFrame(
        localPoint: CGPoint,
        logicalSize: CGSize,
        sourceLabel: String,
        actionLabel: String,
        stepID: UUID?,
        snapshotImage: NSImage?
    ) async {
        await MainActor.run {
            telemetryModel?.recordClickReticle(
                point: localPoint,
                logicalDisplaySize: logicalSize,
                label: actionLabel
            )
            if let image = snapshotImage ?? screenPreviewModel?.latestImage {
                screenPreviewModel?.recordCapturedImage(
                    image,
                    sourceLabel: sourceLabel,
                    logicalWidth: Int(logicalSize.width),
                    logicalHeight: Int(logicalSize.height),
                    stepID: stepID,
                    clickPoint: localPoint,
                    actionLabel: actionLabel
                )
            }
        }
    }

    private func authorizeGUIAction(
        operationID: String,
        operationName: String,
        actionSummary: String,
        point: CGPoint?,
        checkAntiSelfApproval: Bool,
        destructiveReason: String?,
        isAgentVM: Bool = false,
        transport: ActivityTransport
    ) async -> String? {
        let sensitivePolicy = guiPolicyStore.currentSensitivePolicy()
        let configuredDuration = guiPolicyStore.sessionDuration
        let actionBudgetLimit = guiPolicyStore.actionBudget.limitCount

        let inspection: WindowInspectionResult
        if isAgentVM {
            inspection = WindowInspectionResult(
                hitTarget: nil,
                frontmostTarget: nil,
                antiSelfApprovalBlockReason: nil,
                sensitiveAppReason: nil,
                targetDescription: "Agent VM"
            )
        } else {
            inspection = await inspectTargetWindow(point: point, sensitivePolicy: sensitivePolicy)
        }
        let antiSelfHit = (!isAgentVM && checkAntiSelfApproval) ? inspection.antiSelfApprovalBlockReason : nil
        let sensitiveReason = (!isAgentVM && checkAntiSelfApproval) ? inspection.sensitiveAppReason : nil

        let decision = authority.evaluateGUIOperation(
            antiSelfApprovalHit: antiSelfHit,
            destructiveReason: destructiveReason,
            sensitiveAppReason: sensitiveReason,
            requestedSessionDuration: configuredDuration,
            actionBudgetLimit: actionBudgetLimit,
            consumeActionBudget: true,
            now: Date()
        )

        switch decision {
        case .allow:
            return nil

        case let .hardBlocked(reason):
            await record(transport: transport, operation: operationName, target: inspection.targetDescription, outcome: .blocked, detail: reason)
            return reason

        case .sessionPaused:
            let message = "Supervised GUI session is paused by the user. Resume or stop the session in Sherman St's supervision HUD."
            await record(transport: transport, operation: operationName, target: inspection.targetDescription, outcome: .blocked, detail: message)
            return message

        case let .actionBudgetExhausted(count, limit):
            let message = "Supervised GUI session auto-paused after reaching the consecutive action budget (\(count)/\(limit)). Click Resume or Stop in Sherman St to continue."
            await MainActor.run {
                hudController?.syncWithAuthority(actionSummary: "Action budget reached (\(count)/\(limit))")
                NSApp.requestUserAttention(.criticalRequest)
            }
            await record(transport: transport, operation: operationName, target: inspection.targetDescription, outcome: .blocked, detail: message)
            return message

        case let .requireSessionApproval(durationSeconds):
            let previousApp = await MainActor.run { NSWorkspace.shared.frontmostApplication }
            let duration = SupervisedGUISessionDuration(rawValue: durationSeconds) ?? configuredDuration
            let binding = ApprovalBinding.supervisedGUISession(
                durationSeconds: duration.rawValue,
                triggerSummary: "\(actionSummary) on \(inspection.targetDescription)",
                requestFingerprint: sha256Hex("gui-session|\(operationID)|\(actionSummary)")
            )
            let requirement = ApprovalRequirement.supervisedGUISession(durationSeconds: duration.rawValue)
            let started = await requestAndAwaitSessionApproval(
                requestID: operationID,
                requirement: requirement,
                binding: binding,
                duration: duration
            )
            guard started else {
                await record(transport: transport, operation: operationName, target: inspection.targetDescription, outcome: .denied, detail: "Supervised GUI Session request was declined or expired.")
                return "Supervised GUI Session denied or expired. No GUI action was executed."
            }
            await MainActor.run {
                _ = projectWorkspaceManager?.ensureActiveRun(mode: guiPolicyStore.executionTargetMode)
            }
            if !isAgentVM {
                await restoreFocusAfterApproval(previousApp: previousApp)
            }
            // Re-inspect live window target after approval so nothing swapped to Sherman St / SecurityAgent.
            if !isAgentVM && checkAntiSelfApproval {
                let postInspection = await inspectTargetWindow(point: point, sensitivePolicy: sensitivePolicy)
                if let postHit = postInspection.antiSelfApprovalBlockReason {
                    await record(transport: transport, operation: operationName, target: postInspection.targetDescription, outcome: .blocked, detail: postHit)
                    return postHit
                }
                if let postSensitive = postInspection.sensitiveAppReason {
                    await record(transport: transport, operation: operationName, target: postInspection.targetDescription, outcome: .denied, detail: postSensitive)
                    return postSensitive
                }
            }
            return nil

        case let .requirePerActionApproval(reason):
            let previousApp = await MainActor.run { NSWorkspace.shared.frontmostApplication }
            let binding = ApprovalBinding.guiAction(
                action: actionSummary,
                targetSummary: inspection.targetDescription,
                requestFingerprint: sha256Hex("gui-action|\(operationID)|\(actionSummary)|\(inspection.targetDescription)")
            )
            let requirement = ApprovalRequirement.guiAction(summary: reason)
            let approved = await requestAndAwaitApproval(
                requestID: operationID,
                requirement: requirement,
                binding: binding
            )
            guard approved else {
                await record(transport: transport, operation: operationName, target: inspection.targetDescription, outcome: .denied, detail: "Per-action GUI approval was declined or expired: \(reason)")
                return "GUI action denied or expired: \(reason)"
            }
            if !isAgentVM {
                await restoreFocusAfterApproval(previousApp: previousApp)
            }
            if !isAgentVM && checkAntiSelfApproval {
                let postInspection = await inspectTargetWindow(point: point, sensitivePolicy: sensitivePolicy)
                if let postHit = postInspection.antiSelfApprovalBlockReason {
                    await record(transport: transport, operation: operationName, target: postInspection.targetDescription, outcome: .blocked, detail: postHit)
                    return postHit
                }
            }
            return nil
        }
    }

    private func restoreFocusAfterApproval(previousApp: NSRunningApplication?) async {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let restored = await MainActor.run { () -> Bool in
            guard let previousApp,
                  previousApp.processIdentifier != ownPID,
                  !previousApp.isTerminated else {
                return false
            }
            return previousApp.activate(options: [])
        }
        if restored {
            try? await Task.sleep(nanoseconds: 200_000_000)
        } else if guiPolicyStore.executionTargetMode == .virtualDisplay {
            _ = await virtualDisplayManager?.focusFrontmostAppOnVirtualDisplay()
        }
    }

    private func inspectTargetWindow(
        point: CGPoint?,
        sensitivePolicy: SupervisedGUISensitiveAppPolicy
    ) async -> WindowInspectionResult {
        await MainActor.run {
            let ignored = hudController?.clickThroughOverlayWindowNumbers ?? []
            return DarwinScreenAndGUIDriver.inspectTarget(
                at: point,
                sensitivePolicy: sensitivePolicy,
                ignoredWindowNumbers: ignored
            )
        }
    }

    private func requestAndAwaitSessionApproval(
        requestID: String,
        requirement: ApprovalRequirement,
        binding: ApprovalBinding,
        duration: SupervisedGUISessionDuration
    ) async -> Bool {
        let challenge = await approvalCenterModel.requestOperationApproval(
            requestID: requestID,
            requirement: requirement,
            binding: binding
        )
        guard let challenge else { return false }

        let deadline = Date().addingTimeInterval(OneUseApprovalLedger.maximumChallengeLifetime)
        while Date() < deadline {
            let status = await approvalCenterModel.decisionStatus(challengeID: challenge.id)
            switch status {
            case .approved:
                let session = authority.startApprovedGUISession(
                    approvalID: challenge.id,
                    requestID: requestID,
                    binding: binding,
                    duration: duration,
                    actionBudget: guiPolicyStore.actionBudget.limitCount,
                    now: Date()
                )
                if session != nil {
                    _ = await approvalCenterModel.noteOperationConsumed(
                        challengeID: challenge.id,
                        requestID: requestID,
                        binding: binding
                    )
                    await MainActor.run {
                        hudController?.syncWithAuthority(actionSummary: "Supervised GUI session started")
                    }
                    return true
                }
                await approvalCenterModel.refresh()
                return false
            case .declined, .expired, .consumed, .unknown:
                return false
            case .pending:
                try? await Task.sleep(nanoseconds: 150_000_000)
            }
        }
        await approvalCenterModel.invalidateRequest(requestID: requestID)
        return false
    }

    // MARK: - Helpers

    private func requestAndAwaitApproval(
        requestID: String,
        requirement: ApprovalRequirement,
        binding: ApprovalBinding
    ) async -> Bool {
        let challenge = await approvalCenterModel.requestOperationApproval(
            requestID: requestID,
            requirement: requirement,
            binding: binding
        )
        guard let challenge else { return false }

        let deadline = Date().addingTimeInterval(OneUseApprovalLedger.maximumChallengeLifetime)
        while Date() < deadline {
            let status = await approvalCenterModel.decisionStatus(challengeID: challenge.id)
            switch status {
            case .approved:
                return await approvalCenterModel.consumeApproved(
                    challengeID: challenge.id,
                    requestID: requestID,
                    binding: binding
                )
            case .declined, .expired, .consumed, .unknown:
                return false
            case .pending:
                try? await Task.sleep(nanoseconds: 150_000_000)
            }
        }
        await approvalCenterModel.invalidateRequest(requestID: requestID)
        return false
    }

    private func runSupervisedCommand(
        command: String,
        workingDirectory: String?
    ) async -> (exitCode: Int32, stdout: String, stderr: String, truncated: Bool) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = TerminalExecutionPolicy.zshArguments(for: command)

        let cwdPath = workingDirectory ?? NSHomeDirectory()
        process.currentDirectoryURL = URL(fileURLWithPath: cwdPath, isDirectory: true)

        // Scrubbed child environment (never passes API keys or control-plane secrets).
        let isolatedTempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("shermanst-term-\(UUID().uuidString.lowercased())", isDirectory: true)
        try? FileManager.default.createDirectory(at: isolatedTempDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

        process.environment = TerminalExecutionPolicy.buildSubprocessEnvironment(
            homeDirectory: NSHomeDirectory(),
            isolatedTempDirectory: isolatedTempDir.path
        )

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let outAccumulator = BoundedStreamAccumulator(limit: Self.maximumTerminalOutputBytes)
        let errAccumulator = BoundedStreamAccumulator(limit: Self.maximumTerminalOutputBytes)
        let liveModel = self.liveTerminalModel

        stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                outAccumulator.markEOF()
                return
            }
            outAccumulator.append(chunk)
            if let liveModel {
                let text = String(decoding: chunk, as: UTF8.self)
                Task { @MainActor in liveModel.appendStdout(text) }
            }
        }
        stderrPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                errAccumulator.markEOF()
                return
            }
            errAccumulator.append(chunk)
            if let liveModel {
                let text = String(decoding: chunk, as: UTF8.self)
                Task { @MainActor in liveModel.appendStderr(text) }
            }
        }

        let stopFlag = StopFlag()
        if let liveModel {
            await MainActor.run {
                liveModel.begin(command: command, workingDirectory: cwdPath) {
                    stopFlag.markStopped()
                    if process.isRunning {
                        process.terminate()
                    }
                }
            }
        }

        do {
            try process.run()
        } catch {
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            if let liveModel {
                await MainActor.run { liveModel.finish(exitCode: 127, truncated: false) }
            }
            return (exitCode: 127, stdout: "", stderr: "Failed to spawn terminal process: \(error.localizedDescription)", truncated: false)
        }

        let deadline = Date().addingTimeInterval(Self.terminalTimeoutSeconds)
        while process.isRunning && Date() < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        var timedOut = false
        if process.isRunning {
            timedOut = true
            process.terminate()
            try? await Task.sleep(nanoseconds: 200_000_000)
            if process.isRunning {
                _ = kill(process.processIdentifier, SIGKILL)
            }
        }
        process.waitUntilExit()
        for _ in 0..<30 where !(outAccumulator.hasReachedEOF && errAccumulator.hasReachedEOF) {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        stdoutPipe.fileHandleForReading.readabilityHandler = nil
        stderrPipe.fileHandleForReading.readabilityHandler = nil

        let (outData, outTruncated) = outAccumulator.snapshot()
        let (errData, errTruncated) = errAccumulator.snapshot()
        let truncated = outTruncated || errTruncated
        let outString = String(data: outData, encoding: .utf8) ?? String(decoding: outData, as: UTF8.self)
        var errString = String(data: errData, encoding: .utf8) ?? String(decoding: errData, as: UTF8.self)
        if timedOut {
            errString += (errString.isEmpty ? "" : "\n") + "[Sherman St: process terminated after \(Int(Self.terminalTimeoutSeconds))s timeout]"
        } else if stopFlag.isStopped {
            errString += (errString.isEmpty ? "" : "\n") + "[Sherman St: process stopped by local user]"
        }
        if let liveModel {
            let finalExit = process.terminationStatus
            await MainActor.run { liveModel.finish(exitCode: finalExit, truncated: truncated) }
        }
        // Note: isolatedTempDir is intentionally preserved after child creation
        // per Sherman St's escaped-descendant lifetime safety finding.
        return (process.terminationStatus, outString, errString, truncated)
    }

    private final class BoundedStreamAccumulator: @unchecked Sendable {
        private let lock = NSLock()
        private let limit: Int
        private var data = Data()
        private var truncated = false
        private var eofReached = false

        init(limit: Int) {
            self.limit = limit
        }

        func append(_ chunk: Data) {
            guard !chunk.isEmpty else { return }
            lock.lock(); defer { lock.unlock() }
            if data.count < limit {
                let remaining = limit - data.count
                data.append(chunk.prefix(remaining))
                if chunk.count > remaining {
                    truncated = true
                }
            } else {
                truncated = true
            }
        }

        func markEOF() {
            lock.lock(); eofReached = true; lock.unlock()
        }

        var hasReachedEOF: Bool {
            lock.lock(); defer { lock.unlock() }
            return eofReached
        }

        func snapshot() -> (Data, Bool) {
            lock.lock(); defer { lock.unlock() }
            return (data, truncated)
        }
    }

    private final class StopFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var stopped = false
        func markStopped() { lock.lock(); stopped = true; lock.unlock() }
        var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }
    }

    private func integerArgument(_ value: Any?, min: Int, max: Int) -> Int? {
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

    private func coordinateArgument(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite,
              abs(number.doubleValue) <= 16_384 else { return nil }
        return number.doubleValue
    }

    private func booleanArgument(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    private func readBoundedBytes(from descriptor: Int32, maxBytes: Int) -> Data? {
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            if count < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if count == 0 { break }
            if result.count + count > maxBytes { return nil }
            result.append(contentsOf: buffer.prefix(count))
        }
        return result
    }

    private func writeAllBytes(_ data: Data, to fd: Int32) -> Bool {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return data.isEmpty }
            var offset = 0
            while offset < raw.count {
                let written = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                guard written > 0 else { return false }
                offset += written
            }
            return true
        }
    }

    private func boundedString(_ value: Any?, max: Int) -> String? {
        guard let string = value as? String,
              !string.isEmpty,
              string.count <= max,
              !string.contains("\0") else { return nil }
        return string
    }

    private func sha256Hex(_ string: String) -> String {
        sha256Hex(Data(string.utf8))
    }

    private func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Agent VM Routing & vsock Dispatch

    private func evaluateRouting(for operation: RemoteOperation) async -> AgentVMRoutingDecision {
        let mode = guiPolicyStore.executionTargetMode
        #if arch(arm64)
        let (isRunning, isConnected) = await MainActor.run {
            (agentVMManager?.isVMRunning ?? false, agentVMManager?.guestAgentConnected ?? false)
        }
        #else
        let isRunning = false
        let isConnected = false
        #endif
        let isVirtualDisplayReady = await MainActor.run {
            virtualDisplayManager?.isReady ?? false
        }
        return AgentVMRoutingPolicy.evaluate(
            operation: operation,
            mode: mode,
            isVMRunning: isRunning,
            isGuestAgentConnected: isConnected,
            isVirtualDisplayReady: isVirtualDisplayReady
        )
    }

    private func dispatchAppOpenToAgentVM(
        bundleID: String,
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        #if arch(arm64)
        guard let agentVMManager else {
            return .error("Agent VM manager is unavailable.")
        }
        do {
            let response = try await agentVMManager.dispatchGuestTool(
                method: "app.open",
                arguments: ["bundle_identifier": .string(bundleID)],
                timeoutSeconds: 15
            )
            if response.ok {
                await record(
                    transport: transport,
                    operation: "app.open",
                    target: "VM:\(bundleID)",
                    outcome: .succeeded,
                    detail: "Launched allowlisted application inside Agent VM."
                )
                return .ok("Opened \(bundleID) inside Agent VM.")
            } else {
                let err = response.errorMessage ?? "Guest app.open failed."
                await record(transport: transport, operation: "app.open", target: "VM:\(bundleID)", outcome: .failed, detail: err)
                return .error(err)
            }
        } catch {
            await record(transport: transport, operation: "app.open", target: "VM:\(bundleID)", outcome: .failed, detail: error.localizedDescription)
            return .error(error.localizedDescription)
        }
        #else
        return .error("Agent VM requires Apple Silicon arm64.")
        #endif
    }

    private func runTerminalInAgentVM(
        command: String,
        workingDirectory: String?
    ) async -> (exitCode: Int32, stdout: String, stderr: String, truncated: Bool) {
        #if arch(arm64)
        guard let agentVMManager else {
            return (127, "", "Agent VM manager is unavailable.", false)
        }
        let loadStartup = TerminalExecutionPolicy.startupMode() == .userZshEnvironment
        var args: [String: AgentVMJSONValue] = [
            "command": .string(command),
            "timeout_seconds": .int(Int(Self.terminalTimeoutSeconds)),
            "load_user_zsh_startup_files": .bool(loadStartup),
            "forward_ssh_auth_sock": .bool(false)
        ]
        if let workingDirectory, !workingDirectory.isEmpty {
            args["working_directory"] = .string(workingDirectory)
        }

        let liveModel = self.liveTerminalModel
        if let liveModel {
            await MainActor.run {
                liveModel.begin(command: command, workingDirectory: "[Agent VM] \(workingDirectory ?? "~")") {
                    Task { @MainActor in
                        liveModel.finish(exitCode: 130, truncated: false)
                    }
                }
            }
        }

        do {
            let response = try await agentVMManager.dispatchGuestTool(
                method: "terminal.run",
                arguments: args,
                timeoutSeconds: Int(Self.terminalTimeoutSeconds) + 10,
                onStdoutChunk: { chunk in
                    if let liveModel {
                        Task { @MainActor in liveModel.appendStdout(chunk) }
                    }
                },
                onStderrChunk: { chunk in
                    if let liveModel {
                        Task { @MainActor in liveModel.appendStderr(chunk) }
                    }
                }
            )
            let exitCode = Int32(response.metadata?["exit_code"]?.intValue ?? (response.ok ? 0 : 1))
            let stdout = response.metadata?["stdout"]?.stringValue ?? response.text ?? ""
            let stderr = response.metadata?["stderr"]?.stringValue ?? response.errorMessage ?? ""
            if let liveModel {
                await MainActor.run { liveModel.finish(exitCode: exitCode, truncated: false) }
            }
            return (exitCode, stdout, stderr, false)
        } catch {
            if let liveModel {
                await MainActor.run { liveModel.finish(exitCode: 127, truncated: false) }
            }
            return (127, "", error.localizedDescription, false)
        }
        #else
        return (127, "", "Agent VM requires Apple Silicon arm64.", false)
        #endif
    }

    private func dispatchScreenCaptureToAgentVM(
        displayID: Int?,
        maxWidth: Int,
        format: String,
        label: String? = nil,
        savePath: String? = nil,
        stepID: UUID? = nil,
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        #if arch(arm64)
        guard let agentVMManager else {
            return .error("Agent VM manager is unavailable.")
        }
        var args: [String: AgentVMJSONValue] = [
            "max_width": .int(maxWidth),
            "format": .string(format)
        ]
        if let displayID {
            args["display_id"] = .int(displayID)
        }
        do {
            let response = try await agentVMManager.dispatchGuestTool(
                method: "screen.capture",
                arguments: args,
                timeoutSeconds: 20
            )
            guard response.ok,
                  let base64 = response.imageBase64,
                  let mimeType = response.imageMimeType else {
                let err = response.errorMessage ?? "Agent VM screen.capture failed."
                await record(transport: transport, operation: "screen.capture", target: "Agent VM Display", outcome: .failed, detail: err)
                return .error(err)
            }

            let logicalWidth = response.metadata?["logical_width"]?.intValue ?? 1920
            let logicalHeight = response.metadata?["logical_height"]?.intValue ?? 1080
            if logicalWidth > 0 && logicalHeight > 0 {
                lastAgentVMLogicalSize = CGSize(width: logicalWidth, height: logicalHeight)
            }
            let imageWidth = response.metadata?["image_width"]?.intValue ?? logicalWidth
            let imageHeight = response.metadata?["image_height"]?.intValue ?? logicalHeight
            let scaleFactor = response.metadata?["scale_factor"]?.doubleValue ?? 2.0
            let redacted = response.metadata?["redacted_window_count"]?.intValue ?? 0

            let persistence: (savedRel: String?, customSaved: String?, customError: String?, projectSlug: String?, runFolder: String?) = await MainActor.run {
                let mgr = projectWorkspaceManager
                let savedRel = mgr?.saveScreenshotCapture(
                    base64Data: base64,
                    mimeType: mimeType,
                    sourceLabel: "agent-vm",
                    logicalWidth: logicalWidth,
                    logicalHeight: logicalHeight,
                    mode: .agentVM,
                    label: label
                )
                var customPath: String?
                var customErr: String?
                if let savePath, let mgr {
                    switch mgr.saveScreenshotCustomCopy(base64Data: base64, relativeProjectPath: savePath) {
                    case let .success(written): customPath = written
                    case let .failure(err): customErr = err.localizedDescription
                    }
                }
                let projectRel = savedRel.map { mgr?.projectRelativePath(fromWorkspaceRelativePath: $0) ?? $0 }
                screenPreviewModel?.recordCapture(
                    base64Data: base64,
                    sourceLabel: "AGENT VM",
                    logicalWidth: logicalWidth,
                    logicalHeight: logicalHeight,
                    stepID: stepID,
                    actionLabel: "screen.capture (\(format))",
                    savedRelativePath: savedRel
                )
                hudController?.syncWithAuthority(actionSummary: "VM screen.capture (\(imageWidth)x\(imageHeight))")
                return (projectRel, customPath, customErr, mgr?.activeProject.slug, mgr?.activeRun?.folderName)
            }
            if let customErr = persistence.customError {
                await record(transport: transport, operation: "screen.capture", target: savePath ?? "-", outcome: .blocked, detail: customErr)
                return .error("screen.capture failed to write save_path '\(savePath ?? "")': \(customErr)")
            }

            let capturedAt = ISO8601DateFormatter().string(from: Date())
            var meta: [String: Any] = [
                "execution_target": "agent_vm",
                "display_id": response.metadata?["display_id"]?.intValue ?? 1,
                "logical_width": logicalWidth,
                "logical_height": logicalHeight,
                "scale_factor": scaleFactor,
                "image_width": imageWidth,
                "image_height": imageHeight,
                "mime_type": mimeType,
                "redacted_window_count": redacted,
                "saved": (persistence.savedRel != nil || persistence.customSaved != nil),
                "captured_at": capturedAt
            ]
            if let savedPath = persistence.savedRel { meta["saved_path"] = savedPath }
            if let customSaved = persistence.customSaved { meta["custom_saved_path"] = customSaved }
            if let projectSlug = persistence.projectSlug { meta["project_slug"] = projectSlug }
            if let runFolder = persistence.runFolder { meta["run_folder"] = runFolder }
            let metaData = (try? JSONSerialization.data(withJSONObject: meta, options: [.sortedKeys, .prettyPrinted])) ?? Data()
            let metaText = String(data: metaData, encoding: .utf8) ?? "{}"
            await record(
                transport: transport,
                operation: "screen.capture",
                target: "Agent VM Display",
                outcome: .succeeded,
                detail: "Captured VM \(imageWidth)x\(imageHeight) \(mimeType) over vsock."
            )
            return .ok(content: [
                .image(base64Data: base64, mimeType: mimeType),
                .text(metaText)
            ])
        } catch {
            await record(transport: transport, operation: "screen.capture", target: "Agent VM Display", outcome: .failed, detail: error.localizedDescription)
            return .error(error.localizedDescription)
        }
        #else
        return .error("Agent VM requires Apple Silicon arm64.")
        #endif
    }

    // MARK: - Run Lifecycle Tools

    private func handleRunStart(
        arguments: [String: Any],
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        guard Set(arguments.keys).isSubset(of: Set(["title", "prompt", "goal"])),
              let title = boundedString(arguments["title"], max: 120),
              !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let prompt = boundedString(arguments["prompt"], max: 8_192),
              !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            await record(transport: transport, operation: "run.start", target: "-", outcome: .blocked, detail: "Invalid run.start arguments.")
            return .error("Invalid run.start arguments: non-empty title (<=120 chars) and prompt (<=8192 chars) are required.")
        }
        let goal: String?
        if let rawGoal = arguments["goal"] {
            guard let value = rawGoal as? String, value.count <= 400, !value.contains("\0") else {
                return .error("Invalid goal argument on run.start (max 400 chars).")
            }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            goal = trimmed.isEmpty ? nil : trimmed
        } else {
            goal = nil
        }

        let started: (projectSlug: String, projectName: String, run: ShermanRun)? = await MainActor.run {
            guard let mgr = projectWorkspaceManager else { return nil }
            let mode = guiPolicyStore.executionTargetMode
            guard let run = mgr.startMCPRun(title: title, prompt: prompt, goal: goal, mode: mode) else {
                return nil
            }
            return (mgr.activeProject.slug, mgr.activeProject.name, run)
        }
        guard let started else {
            await record(transport: transport, operation: "run.start", target: title, outcome: .failed, detail: "Workspace is unavailable to create run.")
            return .error("Unable to start run: Sherman St workspace is unavailable.")
        }

        let payload: [String: Any] = [
            "status": "ok",
            "project_slug": started.projectSlug,
            "project_name": started.projectName,
            "run_id": started.run.id,
            "run_folder": started.run.folderName,
            "title": started.run.title,
            "artifacts_path": "runs/\(started.run.folderName)/artifacts",
            "screenshots_path": "runs/\(started.run.folderName)/screenshots",
            "next_step": "When finished, call run.complete(summary, outcome, highlights) (approval-free) before your final reply so the user can inspect and export the result."
        ]
        let data = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .prettyPrinted])) ?? Data()
        let text = String(data: data, encoding: .utf8) ?? "{}"
        await record(
            transport: transport,
            operation: "run.start",
            target: "\(started.projectSlug)/\(started.run.folderName)",
            outcome: .succeeded,
            detail: "Started run '\(started.run.title)'."
        )
        return .ok(text)
    }

    private func handleRunComplete(
        arguments: [String: Any],
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        guard Set(arguments.keys).isSubset(of: Set(["summary", "outcome", "highlights", "mark_completed"])),
              let summary = boundedString(arguments["summary"], max: 8_192),
              !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let outcomeRaw = arguments["outcome"] as? String,
              let outcome = ShermanRunOutcome(rawValue: outcomeRaw) else {
            await record(transport: transport, operation: "run.complete", target: "-", outcome: .blocked, detail: "Invalid run.complete arguments.")
            return .error("Invalid run.complete arguments: summary and outcome ('succeeded', 'partial', 'failed', or 'blocked') are required.")
        }
        let highlights: [String]
        if let rawHighlights = arguments["highlights"] {
            guard let list = rawHighlights as? [String],
                  list.count <= 12,
                  list.allSatisfy({
                      let trimmed = $0.trimmingCharacters(in: .whitespacesAndNewlines)
                      return !trimmed.isEmpty && trimmed.count <= 400 && !$0.contains("\0")
                  }) else {
                return .error("Invalid highlights argument on run.complete (max 12 non-empty items <=400 chars).")
            }
            highlights = list.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        } else {
            highlights = []
        }
        let markCompleted: Bool
        if let rawMark = arguments["mark_completed"] {
            guard let flag = rawMark as? Bool else {
                return .error("Invalid mark_completed boolean on run.complete.")
            }
            markCompleted = flag
        } else {
            markCompleted = true
        }

        let completed: (projectSlug: String, projectName: String, run: ShermanRun)? = await MainActor.run {
            guard let mgr = projectWorkspaceManager,
                  let run = mgr.completeMCPRun(
                    summary: summary,
                    outcome: outcome,
                    highlights: highlights,
                    markCompleted: markCompleted
                  ) else {
                return nil
            }
            return (mgr.activeProject.slug, mgr.activeProject.name, run)
        }
        guard let completed else {
            await record(transport: transport, operation: "run.complete", target: "-", outcome: .failed, detail: "No active or recent run available to complete.")
            return .error("Unable to complete run: no active or recent run exists in the active project.")
        }

        var payload: [String: Any] = [
            "status": "ok",
            "project_slug": completed.projectSlug,
            "project_name": completed.projectName,
            "run_id": completed.run.id,
            "run_folder": completed.run.folderName,
            "title": completed.run.title,
            "run_status": completed.run.status.rawValue,
            "outcome": outcome.rawValue,
            "step_count": completed.run.stepCount,
            "artifact_count": completed.run.artifactCount
        ]
        if !highlights.isEmpty {
            payload["highlights_count"] = highlights.count
        }
        let data = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .prettyPrinted])) ?? Data()
        let text = String(data: data, encoding: .utf8) ?? "{}"
        await record(
            transport: transport,
            operation: "run.complete",
            target: "\(completed.projectSlug)/\(completed.run.folderName)",
            outcome: .succeeded,
            detail: "Saved run result (\(outcome.rawValue))."
        )
        return .ok(text)
    }

    private func dispatchSimpleGUIActionToAgentVM(
        method: String,
        operation: String,
        targetSummary: String,
        arguments: [String: AgentVMJSONValue],
        successText: String,
        summary: String,
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        #if arch(arm64)
        guard let agentVMManager else {
            return .error("Agent VM manager is unavailable.")
        }
        do {
            let response = try await agentVMManager.dispatchGuestTool(
                method: method,
                arguments: arguments,
                timeoutSeconds: 15
            )
            if response.ok {
                if let w = response.metadata?["logical_width"]?.intValue,
                   let h = response.metadata?["logical_height"]?.intValue,
                   w > 0 && h > 0 {
                    lastAgentVMLogicalSize = CGSize(width: w, height: h)
                }
                await MainActor.run {
                    hudController?.syncWithAuthority(actionSummary: summary)
                }
                await record(transport: transport, operation: operation, target: targetSummary, outcome: .succeeded, detail: successText)
                return .ok(successText)
            } else {
                let err = response.errorMessage ?? "Agent VM \(method) failed."
                await record(transport: transport, operation: operation, target: targetSummary, outcome: .failed, detail: err)
                return .error(err)
            }
        } catch {
            await record(transport: transport, operation: operation, target: targetSummary, outcome: .failed, detail: error.localizedDescription)
            return .error(error.localizedDescription)
        }
        #else
        return .error("Agent VM requires Apple Silicon arm64.")
        #endif
    }

    private func record(
        transport: ActivityTransport,
        operation: String,
        target: String,
        outcome: ActivityOutcome,
        detail: String
    ) async {
        await MainActor.run {
            activityLog.record(
                transport: transport,
                operation: operation,
                targetSummary: target,
                outcome: outcome,
                detail: detail
            )
        }
    }
}
