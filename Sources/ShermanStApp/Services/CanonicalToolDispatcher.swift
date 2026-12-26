import AppKit
import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import ShermanStCore

struct ResolvedDispatchScope: Sendable {
    let connectionID: ConnectionID
    let targetID: TargetID
    let scopeID: ProfileScopeID
    let routing: ConnectionRoutingConfig
    let profile: ScopedConnectionTargetProfile
    let targetDisplayName: String
}

enum ScopedDispatchContext {
    @TaskLocal static var current: ResolvedDispatchScope?
}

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
    static let maximumReadBytes = Wave2FileConstants.maxChunkReadBytes
    static let maximumWriteBytes = Wave2FileConstants.maxSingleWriteBytes
    static let maximumTerminalOutputBytes = 1_048_576
    static let terminalTimeoutSeconds: TimeInterval = 30

    let authority: CanonicalCommitAuthority
    let mountedVolumeService: MountedVolumeService?
    let approvalCenterModel: LocalApprovalCenterModel
    let activityLog: LocalActivityLog
    let hudController: SupervisionHUDController?
    private let liveTerminalModel: LiveTerminalSessionModel?
    let screenPreviewModel: LiveScreenPreviewModel?
    let virtualDisplayManager: VirtualDisplayManager?
    let telemetryModel: ExecutionTelemetryModel?
    let projectWorkspaceManager: ProjectWorkspaceManager?
    private let taskCompletionMonitor: TaskCompletionMonitor?
    let sshConnectionManager: SSHGuestConnectionManager?
    #if arch(arm64)
    let agentVMManager: AgentVMManager?
    #endif
    let appAllowlistStore: AppAllowlistStore
    let guiPolicyStore: SupervisedGUIPolicyStore
    let scopedProfileStoreOverride: ScopedProfileStore?
    private var hintedUnlabeledRunIDs: Set<String> = []
    var lastAgentVMLogicalSize: CGSize = CGSize(width: 1920, height: 1080)
    var lastRemoteSSHLogicalSize: CGSize = CGSize(width: 1920, height: 1080)
    private var lastRemoteSSHLogicalSizeByTarget: [TargetID: CGSize] = [:]
    private var lastRemoteCWD: String?
    private var lastRemoteCWDByTarget: [TargetID: String] = [:]
    var lastScreenCaptureDimensions: (imageWidth: Int, imageHeight: Int, logicalWidth: Int, logicalHeight: Int, displayGeneration: UInt64)?
    private var lastScreenCaptureDimensionsByScope: [ProfileScopeID: (imageWidth: Int, imageHeight: Int, logicalWidth: Int, logicalHeight: Int, displayGeneration: UInt64)] = [:]
    let captureMetadataBuffer = CaptureMetadataRingBuffer()
    private var activeRemoteTerminalOperationID: String?
    private var activeLocalTerminalProcesses: [String: Process] = [:]
    private var canceledLocalTerminalOperations: Set<String> = []

    private struct TerminalExecutionResult: Sendable {
        let exitCode: Int32
        let stdout: String
        let stderr: String
        let truncated: Bool
        let stdoutTruncated: Bool
        let stderrTruncated: Bool
        let totalStdoutBytes: Int
        let totalStderrBytes: Int
        let captureLimitBytes: Int
        let timedOut: Bool
        let remoteStartedAtMs: Int64?
        let effectiveWorkingDirectory: String?
    }

    static func nowEpochMs() -> Int64 {
        Int64((Date().timeIntervalSince1970 * 1000.0).rounded())
    }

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
        sshConnectionManager: SSHGuestConnectionManager? = nil,
        appAllowlistStore: AppAllowlistStore = .shared,
        guiPolicyStore: SupervisedGUIPolicyStore = .shared,
        scopedProfileStore: ScopedProfileStore? = nil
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
        self.sshConnectionManager = sshConnectionManager
        self.appAllowlistStore = appAllowlistStore
        self.guiPolicyStore = guiPolicyStore
        self.scopedProfileStoreOverride = scopedProfileStore
        Task { @MainActor in
            IsolatedInputHoldReleaser.shared.attachVirtualDisplayManager(virtualDisplayManager)
        }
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
        sshConnectionManager: SSHGuestConnectionManager? = nil,
        appAllowlistStore: AppAllowlistStore = .shared,
        guiPolicyStore: SupervisedGUIPolicyStore = .shared,
        scopedProfileStore: ScopedProfileStore? = nil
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
        self.sshConnectionManager = sshConnectionManager
        self.appAllowlistStore = appAllowlistStore
        self.guiPolicyStore = guiPolicyStore
        self.scopedProfileStoreOverride = scopedProfileStore
        Task { @MainActor in
            IsolatedInputHoldReleaser.shared.attachVirtualDisplayManager(virtualDisplayManager)
        }
    }
    #endif

    /// Cancels any active remote/VM terminal operation over `0x04 rpcCancel` (e.g. from Kill-Switch).
    func cancelActiveTargetOperations(reason: String = "kill-switch") async {
        guard let opID = activeRemoteTerminalOperationID else { return }
        activeRemoteTerminalOperationID = nil
        await sshConnectionManager?.cancelRemoteOperation(operationID: opID)
        #if arch(arm64)
        await agentVMManager?.cancelGuestOperation(operationID: opID, reason: reason)
        #endif
    }

    /// Parses and dispatches a framed JSON-RPC `tools/call` payload.
    func dispatchRawToolCall(
        _ data: Data,
        transport: ActivityTransport,
        connectionID: ConnectionID? = nil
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

        let resolvedConnectionID: ConnectionID = {
            if let connectionID {
                return connectionID
            }
            switch transport {
            case .secureTunnel: return .chatGPT(tunnelID: "")
            case .localMCP: return .httpDefault
            case .localStdio: return .genericDefault
            case .localUI: return .genericDefault
            }
        }()

        let store = await MainActor.run { scopedProfileStoreOverride ?? ScopedProfileStore.shared }
        let routing = store.routingConfig(for: resolvedConnectionID)
        let targetID = routing.activeTargetID
        let scopeID = ProfileScopeID(connectionID: resolvedConnectionID, targetID: targetID)
        let profile = store.profile(for: scopeID)
        let sshProfiles = await MainActor.run { sshConnectionManager?.profiles ?? [] }
        #if arch(arm64)
        let agentVMs = await MainActor.run { agentVMManager?.vms ?? [] }
        #else
        let agentVMs: [AgentVMManifest] = []
        #endif
        let targetDisplayName = await MainActor.run {
            store.displayName(for: targetID, sshProfiles: sshProfiles, agentVMs: agentVMs)
        }
        let resolvedScope = ResolvedDispatchScope(
            connectionID: resolvedConnectionID,
            targetID: targetID,
            scopeID: scopeID,
            routing: routing,
            profile: profile,
            targetDisplayName: targetDisplayName
        )

        return await ScopedDispatchContext.$current.withValue(resolvedScope) {
            await dispatchRawToolCallInScope(
                name: name,
                arguments: arguments,
                transport: transport,
                store: store,
                scope: resolvedScope
            )
        }
    }

    private func dispatchRawToolCallInScope(
        name: String,
        arguments: [String: Any],
        transport: ActivityTransport,
        store: ScopedProfileStore,
        scope: ResolvedDispatchScope
    ) async -> ToolDispatchResponse {
        guard scope.routing.enabled else {
            await record(
                transport: transport,
                operation: name,
                target: scope.targetDisplayName,
                outcome: .blocked,
                detail: "Connection '\(scope.connectionID.displayName)' is disabled in Sherman St."
            )
            return .error("Connection '\(scope.connectionID.displayName)' is disabled in Sherman St.")
        }

        let operationID = UUID().uuidString.lowercased()
        let startedAt = CFAbsoluteTimeGetCurrent()
        let stepTarget = Self.telemetryTargetSummary(for: name, arguments: arguments)
        let sanitizedArgsJSON = Self.sanitizedArgumentsJSON(for: name, arguments: arguments)
        let transportDisplayLabel = Self.transportDisplayName(transport)
        let activeMode = scope.targetID.executionTargetMode
        let preContext = await buildExecutionContextMetadata()
        let telemetry = telemetryModel
        let completionMonitor = taskCompletionMonitor
        let activeScopeKey = scope.scopeID.rawValue
        let activeScopeTargetProjectSlug: String? = {
            if let explicitActive = scope.profile.activeProjectSlug, scope.profile.isProjectAllowed(explicitActive) {
                return explicitActive
            }
            return scope.profile.allowedProjectSlugs.first
        }()
        let (stepID, preDispatchRunID): (UUID?, String?) = await MainActor.run {
            if name != "run.complete" {
                _ = completionMonitor?.beginToolCall(mode: activeMode)
            }
            let sid = telemetry?.beginStep(
                operation: name,
                targetSummary: stepTarget,
                mode: activeMode,
                transportLabel: transportDisplayLabel,
                requestArgumentsJSON: sanitizedArgsJSON,
                executionContext: preContext,
                connectionIDRaw: scope.connectionID.rawValue,
                connectionDisplayName: scope.connectionID.displayName,
                targetIDRaw: scope.targetID.rawValue,
                targetDisplayName: scope.targetDisplayName
            )
            let scopedRunID = projectWorkspaceManager?.scopedActiveRun(for: activeScopeKey)?.run.id
            return (sid, scopedRunID)
        }

        let response: ToolDispatchResponse
        switch name {
        case "file.list":
            response = await handleFileList(operationID: operationID, arguments: arguments, transport: transport)
        case "file.read":
            response = await handleFileReadWave2(operationID: operationID, arguments: arguments, transport: transport)
        case "file.write":
            response = await handleFileWriteWave2(operationID: operationID, arguments: arguments, transport: transport)
        case "file.move_to_trash":
            response = await handleMoveToTrash(operationID: operationID, arguments: arguments, transport: transport)
        case "file.stat":
            response = await handleFileStat(operationID: operationID, arguments: arguments, transport: transport)
        case "file.mkdir":
            response = await handleFileMkdir(operationID: operationID, arguments: arguments, transport: transport)
        case "file.copy":
            response = await handleFileCopy(operationID: operationID, arguments: arguments, transport: transport)
        case "file.rename":
            response = await handleFileRename(operationID: operationID, arguments: arguments, transport: transport)
        case "file.edit":
            response = await handleFileEdit(operationID: operationID, arguments: arguments, transport: transport)
        case "file.search":
            response = await handleFileSearch(operationID: operationID, arguments: arguments, transport: transport)
        case "file.grep":
            response = await handleFileGrep(operationID: operationID, arguments: arguments, transport: transport)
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
            response = await handleTerminalRun(operationID: operationID, acceptedAtMs: Int64((Date().timeIntervalSince1970 * 1000.0).rounded()), arguments: arguments, transport: transport)
        case "terminal.cancel":
            response = await handleTerminalCancel(operationID: operationID, arguments: arguments, transport: transport)
        case "screen.capture":
            response = await handleScreenCapture(operationID: operationID, stepID: stepID, arguments: arguments, transport: transport)
        case "gui.click":
            response = await handleGUIClick(operationID: operationID, stepID: stepID, arguments: arguments, transport: transport)
        case "gui.drag":
            response = await handleGUIDrag(operationID: operationID, stepID: stepID, arguments: arguments, transport: transport)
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
        case "bridge.push_to_target":
            response = await handleBridgePushWave2(operationID: operationID, arguments: arguments, transport: transport)
        case "bridge.pull_from_target":
            response = await handleBridgePullWave2(operationID: operationID, arguments: arguments, transport: transport)
        case "session.wait":
            response = await handleSessionWait(arguments: arguments, transport: transport)
        case "target.list":
            response = await handleTargetList(store: store, scope: scope, transport: transport)
        case "target.select":
            response = await handleTargetSelect(arguments: arguments, store: store, scope: scope, transport: transport)
        case "gui.inspect":
            response = await handleGUIInspect(operationID: operationID, arguments: arguments, transport: transport)
        case "gui.click_element":
            response = await handleGUIClickElement(operationID: operationID, stepID: stepID, arguments: arguments, transport: transport)
        case "gui.type_element":
            response = await handleGUITypeElement(operationID: operationID, arguments: arguments, transport: transport)
        case "screen.ocr":
            response = await handleScreenOCR(operationID: operationID, arguments: arguments, transport: transport)
        case "screen.wait_for":
            response = await handleScreenWaitFor(operationID: operationID, arguments: arguments, transport: transport)
        case "app.list":
            response = await handleAppList(arguments: arguments, transport: transport)
        case "app.quit":
            response = await handleAppQuit(operationID: operationID, arguments: arguments, transport: transport)
        case "window.list":
            response = await handleWindowList(operationID: operationID, arguments: arguments, transport: transport)
        case "window.focus":
            response = await handleWindowFocus(operationID: operationID, arguments: arguments, transport: transport)
        case "window.move":
            response = await handleWindowMove(operationID: operationID, arguments: arguments, transport: transport)
        case "window.resize":
            response = await handleWindowResize(operationID: operationID, arguments: arguments, transport: transport)
        case "window.minimize":
            response = await handleWindowMinimize(operationID: operationID, arguments: arguments, transport: transport)
        case "gui.move":
            response = await handleGUIMove(operationID: operationID, stepID: stepID, arguments: arguments, transport: transport)
        case "gui.mouse_down":
            response = await handleGUIMouseTransition(operationID: operationID, arguments: arguments, isDown: true, transport: transport)
        case "gui.mouse_up":
            response = await handleGUIMouseTransition(operationID: operationID, arguments: arguments, isDown: false, transport: transport)
        case "gui.key_down":
            response = await handleGUIKeyTransition(operationID: operationID, arguments: arguments, isDown: true, transport: transport)
        case "gui.key_up":
            response = await handleGUIKeyTransition(operationID: operationID, arguments: arguments, isDown: false, transport: transport)
        case "gui.cursor":
            response = await handleGUICursor(operationID: operationID, arguments: arguments, transport: transport)
        case "clipboard.read":
            response = await handleClipboardRead(operationID: operationID, arguments: arguments, transport: transport)
        case "clipboard.write":
            response = await handleClipboardWrite(operationID: operationID, arguments: arguments, transport: transport)
        case "browser.navigate":
            response = await handleBrowserNavigate(operationID: operationID, arguments: arguments, transport: transport)
        case "browser.read_dom":
            response = await handleBrowserReadDOM(operationID: operationID, arguments: arguments, transport: transport)
        case "browser.click":
            response = await handleBrowserClick(operationID: operationID, arguments: arguments, transport: transport)
        case "browser.fill":
            response = await handleBrowserFill(operationID: operationID, arguments: arguments, transport: transport)
        case "browser.eval_js":
            response = await handleBrowserEvalJS(operationID: operationID, arguments: arguments, transport: transport)
        case "terminal.spawn":
            response = await handleTerminalSpawn(operationID: operationID, arguments: arguments, transport: transport)
        case "terminal.stdin":
            response = await handleTerminalStdin(operationID: operationID, arguments: arguments, transport: transport)
        case "terminal.poll":
            response = await handleTerminalPoll(arguments: arguments, transport: transport)
        case "macos.applescript":
            response = await handleMacOSApplescript(operationID: operationID, arguments: arguments, transport: transport)
        case "windows.registry_read":
            response = await handleWindowsRegistryRead(operationID: operationID, arguments: arguments, transport: transport)
        case "session.record_start":
            response = await handleSessionRecordStart(operationID: operationID, arguments: arguments, transport: transport)
        case "session.record_stop":
            response = await handleSessionRecordStop(arguments: arguments, transport: transport)
        case "target.forward_port":
            response = await handleTargetForwardPort(operationID: operationID, arguments: arguments, transport: transport)
        case "target.list_forwards":
            response = await handleTargetListForwards(arguments: arguments, transport: transport)
        case "target.close_forward":
            response = await handleTargetCloseForward(arguments: arguments, transport: transport)
        default:
            await record(
                transport: transport,
                operation: name,
                target: "-",
                outcome: .blocked,
                detail: "Unknown operation rejected by closed v1.2 tool vocabulary."
            )
            response = .error("Unknown tool '\(name)'.")
        }

        let hintedResponse: ToolDispatchResponse
        if response.status == "ok" && name != "run.start" && name != "run.complete" {
            hintedResponse = await attachRunBriefHintIfNeeded(to: response)
        } else {
            hintedResponse = response
        }
        let postContext = await buildExecutionContextMetadata()
        let finalResponse = Self.attachExecutionContext(postContext, to: hintedResponse)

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
            let scopedSteps = telemetry.steps.filter {
                $0.connectionIDRaw == scope.connectionID.rawValue && $0.targetIDRaw == scope.targetID.rawValue
            }
            if name == "run.complete" {
                projectWorkspaceManager?.recordExecutionSteps(
                    scopedSteps,
                    mode: activeMode,
                    targetRunID: preDispatchRunID,
                    allowCreatingNewRun: false,
                    projectSlug: activeScopeTargetProjectSlug,
                    scopeKey: activeScopeKey
                )
            } else {
                projectWorkspaceManager?.recordExecutionSteps(
                    scopedSteps,
                    mode: activeMode,
                    targetRunID: preDispatchRunID,
                    allowCreatingNewRun: false,
                    projectSlug: activeScopeTargetProjectSlug,
                    scopeKey: activeScopeKey
                )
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
        let scope = ScopedDispatchContext.current
        let unlabeledRunInfo: (id: String, folderName: String)? = await MainActor.run {
            let run: ShermanRun?
            if let scope {
                guard let scopedPair = mgr.scopedActiveRun(for: scope.scopeID.rawValue),
                      scope.profile.isProjectAllowed(scopedPair.projectSlug) else {
                    return nil
                }
                run = scopedPair.run
            } else {
                run = mgr.activeRun
            }
            guard let run,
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
        if (toolName == "gui.type" || toolName == "gui.type_element" || toolName == "clipboard.write"),
           let rawText = sanitized["text"] as? String {
            sanitized["text"] = "<redacted \(rawText.count) chars>"
        }
        if toolName == "browser.fill", let rawVal = sanitized["value"] as? String {
            sanitized["value"] = "<redacted \(rawVal.count) chars>"
        }
        if toolName == "terminal.stdin", let rawIn = sanitized["data"] as? String {
            sanitized["data"] = "<redacted \(rawIn.count) chars>"
        }
        if toolName == "file.write", let rawContent = sanitized["content"] as? String {
            sanitized["content"] = "<redacted \(rawContent.utf8.count) bytes>"
        }
        if toolName == "file.edit" {
            for key in ["old_text", "new_text", "replacement"] {
                if let val = sanitized[key] as? String {
                    sanitized[key] = "<redacted \(val.utf8.count) bytes>"
                }
            }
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
        case "file.list", "file.read", "file.write", "file.move_to_trash", "file.stat", "file.mkdir", "file.edit", "file.search", "file.grep":
            let root = (arguments["root_id"] as? String) ?? "home"
            let path = (arguments["path"] as? String) ?? "."
            return "\(root):/\(path)"
        case "file.copy":
            let sRoot = (arguments["source_root_id"] as? String) ?? "-"
            let sPath = (arguments["source_path"] as? String) ?? "-"
            return "\(sRoot):/\(sPath)"
        case "file.rename":
            let root = (arguments["root_id"] as? String) ?? "-"
            let sPath = (arguments["source_path"] as? String) ?? "-"
            return "\(root):/\(sPath)"
        case "browser.navigate":
            return (arguments["url"] as? String) ?? (arguments["action"] as? String) ?? "navigate"
        case "browser.read_dom", "browser.click", "browser.fill", "browser.eval_js":
            return (arguments["ref_id"] as? String) ?? (arguments["selector"] as? String) ?? (arguments["mode"] as? String) ?? toolName
        case "terminal.spawn":
            return String(((arguments["command"] as? String) ?? "").prefix(90))
        case "terminal.stdin", "terminal.poll":
            return (arguments["session_id"] as? String) ?? "-"
        case "app.open":
            return (arguments["bundle_identifier"] as? String) ?? "-"
        case "terminal.run":
            return String(((arguments["command"] as? String) ?? "").prefix(90))
        case "terminal.cancel":
            return (arguments["operation_id"] as? String) ?? "-"
        case "screen.capture":
            let width = (arguments["max_width"] as? Int) ?? 1280
            return "max_width=\(width)"
        case "gui.click", "gui.scroll", "gui.move", "gui.mouse_down", "gui.mouse_up":
            if let x = arguments["x"], let y = arguments["y"] {
                return "(\(x), \(y))"
            }
            return "-"
        case "gui.drag":
            if let pts = arguments["points"] as? [[String: Any]], let first = pts.first, let last = pts.last,
               let sx = first["x"], let sy = first["y"], let ex = last["x"], let ey = last["y"] {
                return "(\(sx), \(sy)) -> (\(ex), \(ey)) [\(pts.count)pts]"
            }
            if let sx = arguments["start_x"], let sy = arguments["start_y"], let ex = arguments["end_x"], let ey = arguments["end_y"] {
                return "(\(sx), \(sy)) -> (\(ex), \(ey))"
            }
            return "-"
        case "gui.type", "gui.type_element":
            let count = (arguments["text"] as? String)?.count ?? 0
            return "\(count) chars"
        case "gui.hotkey":
            if let keys = arguments["keys"] as? [String] {
                return keys.joined(separator: "+")
            }
            return "-"
        case "gui.inspect", "gui.click_element":
            return (arguments["app_bundle_id"] as? String) ?? (arguments["element_id"] as? String) ?? "active"
        case "screen.ocr", "screen.wait_for":
            return (arguments["condition"] as? String) ?? (arguments["query"] as? String) ?? "screen"
        case "app.list":
            return "running apps"
        case "app.quit":
            return (arguments["bundle_identifier"] as? String) ?? "-"
        case "window.list", "window.focus", "window.move", "window.resize", "window.minimize":
            if let id = arguments["window_id"] { return "window:\(id)" }
            return (arguments["app_bundle_id"] as? String) ?? "windows"
        case "gui.key_down", "gui.key_up":
            return (arguments["key"] as? String) ?? "-"
        case "clipboard.read", "clipboard.write":
            return "scope=\((arguments["scope"] as? String) ?? "agent")"
        case "run.start":
            return String(((arguments["title"] as? String) ?? "run.start").prefix(80))
        case "run.complete":
            return String(((arguments["outcome"] as? String) ?? "run.complete").prefix(40))
        case "macos.applescript":
            return (arguments["target_bundle_id"] as? String) ?? (arguments["language"] as? String) ?? "AppleScript"
        case "windows.registry_read":
            let h = (arguments["hive"] as? String) ?? "HKLM"
            let k = (arguments["subkey"] as? String) ?? ""
            return "\(h)\\\(k)"
        case "session.record_start":
            return (arguments["include_audio"] as? Bool) == true ? "video+audio" : "video"
        case "session.record_stop":
            return "recording"
        case "target.forward_port":
            let rHost = (arguments["remote_host"] as? String) ?? "127.0.0.1"
            let rPort = arguments["remote_port"].map { "\($0)" } ?? "?"
            return "\(rHost):\(rPort)"
        case "target.list_forwards":
            return "forwards"
        case "target.close_forward":
            return (arguments["forward_id"] as? String) ?? (arguments["local_port"].map { ":\($0)" } ?? "-")
        default:
            return "-"
        }
    }

    private func handleTargetList(
        store: ScopedProfileStore,
        scope: ResolvedDispatchScope,
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        let routing = scope.routing
        let allowedTargets: [TargetID] = (routing.mode == .pinned)
            ? [routing.pinnedTargetID]
            : routing.allowedTargetIDs
        let sshProfiles = await MainActor.run { sshConnectionManager?.profiles ?? [] }
        #if arch(arm64)
        let agentVMs = await MainActor.run { agentVMManager?.vms ?? [] }
        let activeVMID = await MainActor.run { agentVMManager?.activeVM?.id }
        let activeVMReady = await MainActor.run {
            (agentVMManager?.isVMRunning ?? false) && (agentVMManager?.guestAgentConnected ?? false)
        }
        #else
        let agentVMs: [AgentVMManifest] = []
        let activeVMID: String? = nil
        let activeVMReady = false
        #endif
        let virtualReady = await MainActor.run { virtualDisplayManager?.isReady ?? false }
        let topBarProjectSlug = await MainActor.run { projectWorkspaceManager?.activeProject.slug }
        let mountedVolumes = mountedVolumeService?.activeSnapshots() ?? []

        var entries: [[String: Any]] = []
        for targetID in allowedTargets {
            let name = await MainActor.run {
                store.displayName(for: targetID, sshProfiles: sshProfiles, agentVMs: agentVMs)
            }
            let ready: Bool
            switch targetID.kind {
            case .localMac:
                ready = true
            case .virtualDisplay:
                ready = virtualReady
            case .agentVM:
                ready = (activeVMID == targetID.instanceKey) && activeVMReady
            case .remoteSSH:
                ready = await MainActor.run { sshConnectionManager?.isTargetConnected(targetID.instanceKey) ?? false }
            }
            let pairScope = ProfileScopeID(connectionID: scope.connectionID, targetID: targetID)
            let pairProfile = store.profile(for: pairScope)

            var authorizedRoots: [[String: Any]] = []
            let resolvedProjectSlug: String? = {
                if let activeSlug = pairProfile.activeProjectSlug, pairProfile.isProjectAllowed(activeSlug) {
                    return activeSlug
                }
                if let firstAllowed = pairProfile.allowedProjectSlugs.first {
                    return firstAllowed
                }
                if let topBarProjectSlug, pairProfile.isProjectAllowed(topBarProjectSlug) {
                    return topBarProjectSlug
                }
                return nil
            }()
            if let resolvedProjectSlug {
                authorizedRoots.append([
                    "root_id": "project",
                    "kind": "project",
                    "label": "Active Project (\(resolvedProjectSlug))",
                    "access": "read_write",
                    "active_project_slug": resolvedProjectSlug
                ])
                authorizedRoots.append([
                    "root_id": "workspace",
                    "kind": "workspace",
                    "label": "Sherman St Managed Workspace",
                    "access": "read_write"
                ])
            }
            if targetID.kind == .remoteSSH || (targetID.kind == .agentVM && pairProfile.targetScopedFilesInVM) {
                authorizedRoots.append([
                    "root_id": "target",
                    "kind": "target",
                    "label": "\(name) Pinned Workspace",
                    "access": "read_write"
                ])
            }
            let homePath = NSHomeDirectory()
            if pairProfile.isFolderPermitted(folderPath: homePath, writeAccess: true) {
                authorizedRoots.append([
                    "root_id": "home",
                    "kind": "home",
                    "label": "Home Folder",
                    "access": "read_write"
                ])
            } else if pairProfile.isFolderPermitted(folderPath: homePath, writeAccess: false) {
                authorizedRoots.append([
                    "root_id": "home",
                    "kind": "home",
                    "label": "Home Folder",
                    "access": "read_only"
                ])
            }
            for folder in pairProfile.authorizedFolderRoots() {
                authorizedRoots.append([
                    "root_id": folder.rootID,
                    "kind": "folder",
                    "label": folder.path,
                    "access": folder.writeAccess ? "read_write" : "read_only"
                ])
            }
            for volumeID in pairProfile.allowedMountedVolumeIDs {
                let matchedVol = mountedVolumes.first {
                    $0.generation.uuidString.caseInsensitiveCompare(volumeID) == .orderedSame ||
                    ($0.identity.volumeUUID?.caseInsensitiveCompare(volumeID) == .orderedSame)
                }
                let volLabel = matchedVol.map { URL(fileURLWithPath: $0.identity.mountPath).lastPathComponent }
                    ?? "Mounted Volume (\(volumeID.prefix(8)))"
                authorizedRoots.append([
                    "root_id": "mounted-volume:\(volumeID.lowercased())",
                    "kind": "mounted_volume",
                    "label": volLabel,
                    "access": "read_write"
                ])
            }

            entries.append([
                "target_id": targetID.rawValue,
                "kind": targetID.kind.rawValue,
                "display_name": name,
                "is_active": targetID == routing.activeTargetID,
                "ready": ready,
                "posture": pairProfile.postureSummary,
                "authorized_roots": authorizedRoots
            ])
        }

        let payload: [String: Any] = [
            "status": "ok",
            "connection_id": scope.connectionID.rawValue,
            "connection_name": scope.connectionID.displayName,
            "routing_mode": routing.mode.protocolLabel,
            "active_target_id": routing.activeTargetID.rawValue,
            "targets": entries
        ]
        let jsonData = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .prettyPrinted])) ?? Data()
        await record(
            transport: transport,
            operation: "target.list",
            target: scope.connectionID.displayName,
            outcome: .succeeded,
            detail: "Listed \(entries.count) authorized destination(s) (\(routing.mode.protocolLabel))."
        )
        return .ok(String(data: jsonData, encoding: .utf8) ?? "{}")
    }

    private func handleTargetSelect(
        arguments: [String: Any],
        store: ScopedProfileStore,
        scope: ResolvedDispatchScope,
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        guard Set(arguments.keys) == Set(["target_id"]),
              let rawTargetID = boundedString(arguments["target_id"], max: 255),
              let requestedTarget = TargetID.parse(rawTargetID) else {
            await record(transport: transport, operation: "target.select", target: "-", outcome: .blocked, detail: "Invalid target_id.")
            return .error("INVALID_ARGUMENT: target.select requires a valid 'target_id'.")
        }

        switch store.selectTarget(requestedTarget, for: scope.connectionID) {
        case .failure(.targetSwitchForbidden):
            let msg = "\(RemoteTargetErrorCode.targetSwitchForbidden.rawValue): Connection '\(scope.connectionID.displayName)' is pinned to '\(scope.targetDisplayName)' and cannot switch targets."
            await record(transport: transport, operation: "target.select", target: requestedTarget.rawValue, outcome: .blocked, detail: msg)
            return .error(msg)
        case .failure(.targetNotAllowed):
            let msg = "\(RemoteTargetErrorCode.targetNotAllowed.rawValue): Target '\(requestedTarget.rawValue)' is not allowed for '\(scope.connectionID.displayName)'."
            await record(transport: transport, operation: "target.select", target: requestedTarget.rawValue, outcome: .blocked, detail: msg)
            return .error(msg)
        case .failure(let err):
            let msg = "\(err.rawValue): Unable to select target '\(requestedTarget.rawValue)'."
            await record(transport: transport, operation: "target.select", target: requestedTarget.rawValue, outcome: .blocked, detail: msg)
            return .error(msg)
        case .success(let selectedTarget):
            var targetReady = true
            var connectNote: String? = nil
            if selectedTarget.kind == .remoteSSH {
                let alreadyConnected = await MainActor.run {
                    sshConnectionManager?.isTargetConnected(selectedTarget.instanceKey) ?? false
                }
                if !alreadyConnected, let sshMgr = sshConnectionManager {
                    do {
                        _ = try await sshMgr.ensureConnected(targetID: selectedTarget.instanceKey)
                        targetReady = true
                    } catch {
                        targetReady = false
                        connectNote = error.localizedDescription
                    }
                }
            } else if selectedTarget.kind == .virtualDisplay {
                let alreadyReady = await MainActor.run { virtualDisplayManager?.isReady ?? false }
                if !alreadyReady, let vdm = virtualDisplayManager {
                    let isInactive = await MainActor.run { vdm.state == .inactive }
                    if isInactive {
                        await vdm.startVirtualDisplay()
                    }
                }
                targetReady = await MainActor.run { virtualDisplayManager?.isReady ?? false }
            } else if selectedTarget.kind == .agentVM {
                #if arch(arm64)
                targetReady = await MainActor.run {
                    agentVMManager?.activeVM?.id == selectedTarget.instanceKey && (agentVMManager?.isVMRunning ?? false)
                }
                #else
                targetReady = false
                #endif
            }

            let sshProfiles = await MainActor.run { sshConnectionManager?.profiles ?? [] }
            #if arch(arm64)
            let agentVMs = await MainActor.run { agentVMManager?.vms ?? [] }
            #else
            let agentVMs: [AgentVMManifest] = []
            #endif
            let newName = await MainActor.run {
                store.displayName(for: selectedTarget, sshProfiles: sshProfiles, agentVMs: agentVMs)
            }
            let newScope = ProfileScopeID(connectionID: scope.connectionID, targetID: selectedTarget)
            let newProfile = store.profile(for: newScope)
            // Also refresh task-local context metadata cleanly by constructing updated context below
            var payload: [String: Any] = [
                "status": "ok",
                "connection_id": scope.connectionID.rawValue,
                "active_target_id": selectedTarget.rawValue,
                "display_name": newName,
                "profile_scope_id": newScope.rawValue,
                "posture": newProfile.postureSummary,
                "ready": targetReady
            ]
            if let connectNote {
                payload["connection_note"] = connectNote
            }
            await record(
                transport: transport,
                operation: "target.select",
                target: selectedTarget.rawValue,
                outcome: .succeeded,
                detail: "Switched active target for '\(scope.connectionID.displayName)' to '\(newName)'."
            )
            let jsonData = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .prettyPrinted])) ?? Data()
            return .ok(String(data: jsonData, encoding: .utf8) ?? "{}")
        }
    }

    func enforceScopedFileAccess(
        rootID: String,
        path: String,
        writeAccess: Bool,
        operation: String,
        transport: ActivityTransport
    ) async -> String? {
        guard let scope = ScopedDispatchContext.current else { return nil }
        let profile = scope.profile

        if let matchedPattern = profile.isPathDenied(path) {
            await record(transport: transport, operation: operation, target: "\(rootID):/\(path)", outcome: .blocked, detail: "Path matched denied pattern '\(matchedPattern)'.")
            return "Access denied: path '\(path)' matches denied pattern '\(matchedPattern)' for \(scope.connectionID.displayName) → \(scope.targetDisplayName)."
        }

        if rootID == "home" {
            let targetUsesRemoteHome = (scope.targetID.kind == .remoteSSH) || (scope.targetID.kind == .agentVM && profile.targetScopedFilesInVM)
            if targetUsesRemoteHome {
                let allowsRemoteRead = !profile.readOnlyFolders.isEmpty
                    || !profile.readWriteFolders.isEmpty
                    || profile.presetOrigin != ProfileStarterPreset.strictDefault.rawValue
                let allowsRemoteWrite = !profile.readWriteFolders.isEmpty
                    || profile.presetOrigin == ProfileStarterPreset.workspaceTerminal.rawValue
                    || profile.presetOrigin == ProfileStarterPreset.fullSupervisedDesktop.rawValue
                let permitted = writeAccess ? allowsRemoteWrite : allowsRemoteRead
                if !permitted {
                    await record(transport: transport, operation: operation, target: "\(rootID):/\(path)", outcome: .denied, detail: "Folder not granted in pair profile (\(scope.scopeID.rawValue)).")
                    return "Access denied: '\(rootID):/\(path)' is not permitted for \(writeAccess ? "write" : "read") in \(scope.connectionID.displayName) → \(scope.targetDisplayName). Grant folder access in Sherman St Settings."
                }
            } else {
                let homePath = NSHomeDirectory()
                let candidatePath: String = (path == ".")
                    ? homePath
                    : URL(fileURLWithPath: homePath, isDirectory: true).appendingPathComponent(path).standardizedFileURL.path
                if let matchedPattern = profile.isPathDenied(candidatePath) {
                    await record(transport: transport, operation: operation, target: "\(rootID):/\(path)", outcome: .blocked, detail: "Path matched denied pattern '\(matchedPattern)'.")
                    return "Access denied: path '\(path)' matches denied pattern '\(matchedPattern)' for \(scope.connectionID.displayName) → \(scope.targetDisplayName)."
                }
                if !profile.isFolderPermitted(folderPath: candidatePath, writeAccess: writeAccess) {
                    await record(transport: transport, operation: operation, target: "\(rootID):/\(path)", outcome: .denied, detail: "Folder not granted in pair profile (\(scope.scopeID.rawValue)).")
                    return "Access denied: '\(rootID):/\(path)' is not permitted for \(writeAccess ? "write" : "read") in \(scope.connectionID.displayName) → \(scope.targetDisplayName). Grant folder access in Sherman St Settings."
                }
            }
        } else if rootID.hasPrefix("mounted-volume:") {
            let uuid = String(rootID.dropFirst("mounted-volume:".count))
            if !profile.isMountedVolumeAllowed(uuid) {
                await record(transport: transport, operation: operation, target: "\(rootID):/\(path)", outcome: .denied, detail: "Mounted volume '\(uuid)' not allowed in pair profile (\(scope.scopeID.rawValue)).")
                return "Access denied: mounted volume '\(uuid)' is not enabled for \(scope.connectionID.displayName) → \(scope.targetDisplayName). Enable it in Sherman St Access."
            }
        }
        return nil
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
        if rootID == "project" && projectWorkspaceManager != nil {
            if let blocked = await enforceScopedFileAccess(rootID: rootID, path: path, writeAccess: false, operation: "file.list", transport: transport) {
                return .error(blocked)
            }
            return await handleWorkspaceFileList(rootID: rootID, path: path, transport: transport)
        }
        let fileListRouting = await evaluateRouting(for: .fileList)
        switch fileListRouting {
        case let .failClosed(reason):
            await record(transport: transport, operation: "file.list", target: "\(rootID):/\(path)", outcome: .blocked, detail: reason)
            return .error(reason)
        case .dispatchToRemoteSSH, .dispatchToGuestVM:
            if let blocked = await enforceScopedFileAccess(rootID: rootID, path: path, writeAccess: false, operation: "file.list", transport: transport) {
                return .error(blocked)
            }
            return await handleRemoteTargetFileList(
                operationID: operationID,
                rootID: rootID,
                path: path,
                routing: fileListRouting,
                transport: transport
            )
        case .executeOnHost, .dispatchToVirtualDisplay:
            if let blocked = await enforceScopedFileAccess(rootID: rootID, path: path, writeAccess: false, operation: "file.list", transport: transport) {
                return .error(blocked)
            }
        }
        if ScopedConnectionTargetProfile.isValidFolderRootID(rootID) {
            return await handleGrantedFolderList(rootID: rootID, path: path, transport: transport)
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

    func handleFileRead(
        operationID: String,
        arguments: [String: Any],
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        guard let rootID = boundedString(arguments["root_id"], max: 255),
              let path = boundedString(arguments["path"], max: 4096) else {
            await record(transport: transport, operation: "file.read", target: "-", outcome: .blocked, detail: "Invalid root_id or relative file path.")
            return .error("Invalid file.read arguments.")
        }
        if rootID == "project" && projectWorkspaceManager != nil {
            if let blocked = await enforceScopedFileAccess(rootID: rootID, path: path, writeAccess: false, operation: "file.read", transport: transport) {
                return .error(blocked)
            }
            return await handleWorkspaceFileRead(operationID: operationID, rootID: rootID, path: path, transport: transport)
        }
        let fileReadRouting = await evaluateRouting(for: .fileRead)
        switch fileReadRouting {
        case let .failClosed(reason):
            await record(transport: transport, operation: "file.read", target: "\(rootID):/\(path)", outcome: .blocked, detail: reason)
            return .error(reason)
        case .dispatchToRemoteSSH, .dispatchToGuestVM:
            if let blocked = await enforceScopedFileAccess(rootID: rootID, path: path, writeAccess: false, operation: "file.read", transport: transport) {
                return .error(blocked)
            }
            return await handleRemoteTargetFileRead(
                operationID: operationID,
                rootID: rootID,
                path: path,
                routing: fileReadRouting,
                transport: transport
            )
        case .executeOnHost, .dispatchToVirtualDisplay:
            if let blocked = await enforceScopedFileAccess(rootID: rootID, path: path, writeAccess: false, operation: "file.read", transport: transport) {
                return .error(blocked)
            }
        }
        if ScopedConnectionTargetProfile.isValidFolderRootID(rootID) {
            return await handleGrantedFolderRead(operationID: operationID, rootID: rootID, path: path, transport: transport)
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

    func handleFileWrite(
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
        if rootID == "project" && projectWorkspaceManager != nil {
            if let blocked = await enforceScopedFileAccess(rootID: rootID, path: path, writeAccess: true, operation: "file.write", transport: transport) {
                return .error(blocked)
            }
            return await handleWorkspaceFileWrite(rootID: rootID, path: path, bytes: bytes, transport: transport)
        }
        let fileWriteRouting = await evaluateRouting(for: .fileWrite)
        switch fileWriteRouting {
        case let .failClosed(reason):
            await record(transport: transport, operation: "file.write", target: "\(rootID):/\(path)", outcome: .blocked, detail: reason)
            return .error(reason)
        case .dispatchToRemoteSSH, .dispatchToGuestVM:
            if let blocked = await enforceScopedFileAccess(rootID: rootID, path: path, writeAccess: true, operation: "file.write", transport: transport) {
                return .error(blocked)
            }
            return await handleRemoteTargetFileWrite(
                operationID: operationID,
                rootID: rootID,
                path: path,
                content: content,
                byteCount: bytes.count,
                routing: fileWriteRouting,
                transport: transport
            )
        case .executeOnHost, .dispatchToVirtualDisplay:
            if let blocked = await enforceScopedFileAccess(rootID: rootID, path: path, writeAccess: true, operation: "file.write", transport: transport) {
                return .error(blocked)
            }
        }
        if ScopedConnectionTargetProfile.isValidFolderRootID(rootID) {
            return await handleGrantedFolderWrite(rootID: rootID, path: path, bytes: bytes, transport: transport)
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
        operationID: String,
        arguments: [String: Any],
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        guard let rootID = boundedString(arguments["root_id"], max: 255),
              let path = boundedString(arguments["path"], max: 4096) else {
            await record(transport: transport, operation: "file.move_to_trash", target: "-", outcome: .blocked, detail: "Invalid file.move_to_trash arguments.")
            return .error("Invalid file.move_to_trash arguments.")
        }
        if rootID == "project" && projectWorkspaceManager != nil {
            if let blocked = await enforceScopedFileAccess(rootID: rootID, path: path, writeAccess: true, operation: "file.move_to_trash", transport: transport) {
                return .error(blocked)
            }
            return await handleWorkspaceMoveToTrash(rootID: rootID, path: path, transport: transport)
        }
        let trashRouting = await evaluateRouting(for: .fileMoveToTrash)
        switch trashRouting {
        case let .failClosed(reason):
            await record(transport: transport, operation: "file.move_to_trash", target: "\(rootID):/\(path)", outcome: .blocked, detail: reason)
            return .error(reason)
        case .dispatchToRemoteSSH, .dispatchToGuestVM:
            if let blocked = await enforceScopedFileAccess(rootID: rootID, path: path, writeAccess: true, operation: "file.move_to_trash", transport: transport) {
                return .error(blocked)
            }
            return await handleRemoteTargetMoveToTrash(
                operationID: operationID,
                rootID: rootID,
                path: path,
                routing: trashRouting,
                transport: transport
            )
        case .executeOnHost, .dispatchToVirtualDisplay:
            if let blocked = await enforceScopedFileAccess(rootID: rootID, path: path, writeAccess: true, operation: "file.move_to_trash", transport: transport) {
                return .error(blocked)
            }
        }
        if ScopedConnectionTargetProfile.isValidFolderRootID(rootID) {
            return await handleGrantedFolderMoveToTrash(rootID: rootID, path: path, transport: transport)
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

    // MARK: - Granted External Folders (`folder:<id>`)

    struct ResolvedGrantedFolderTarget {
        let rootURL: URL
        let store: ProjectWorkspaceStore
        let relativePath: String
        let components: [String]
        let writeAccess: Bool
    }

    enum GrantedFolderTargetResolution {
        case resolved(ResolvedGrantedFolderTarget)
        case invalid(String)
    }

    func resolveGrantedFolderTarget(
        rootID: String,
        path: String,
        writeAccess: Bool,
        allowRootDot: Bool,
        operation: String,
        transport: ActivityTransport
    ) async -> GrantedFolderTargetResolution {
        guard let scope = ScopedDispatchContext.current else {
            return .invalid("ACCESS_DENIED: '\(rootID)' requires an active (Connection, Target) profile.")
        }
        guard let grant = scope.profile.resolvedFolderGrant(for: rootID) else {
            let msg = "ACCESS_DENIED: Folder root '\(rootID)' is not granted for \(scope.connectionID.shortDisplayName) → \(scope.targetDisplayName)."
            await record(transport: transport, operation: operation, target: "\(rootID):/\(path)", outcome: .denied, detail: msg)
            return .invalid(msg)
        }
        if writeAccess && !grant.writeAccess {
            let msg = "READ_ONLY_FOLDER: Folder root '\(rootID)' is granted read-only for \(scope.connectionID.shortDisplayName) → \(scope.targetDisplayName)."
            await record(transport: transport, operation: operation, target: "\(rootID):/\(path)", outcome: .denied, detail: msg)
            return .invalid(msg)
        }
        guard let components = ProjectWorkspaceSecurity.validatedRelativeComponents(path) else {
            let msg = "Invalid relative path '\(path)' for '\(rootID)' (no leading '/', '..', '\\\\', or null bytes)."
            await record(transport: transport, operation: operation, target: "\(rootID):/\(path)", outcome: .blocked, detail: msg)
            return .invalid(msg)
        }
        if !allowRootDot && components.isEmpty {
            let msg = "A relative file path within '\(rootID)' is required."
            await record(transport: transport, operation: operation, target: "\(rootID):/\(path)", outcome: .blocked, detail: msg)
            return .invalid(msg)
        }

        let grantRootURL = URL(fileURLWithPath: grant.path, isDirectory: true).standardizedFileURL
        let candidateURL = components.reduce(grantRootURL) { $0.appendingPathComponent($1, isDirectory: false) }.standardizedFileURL
        if let denied = scope.profile.isPathDenied(candidateURL.path) {
            let msg = "Access denied: path '\(path)' matches denied pattern '\(denied)'."
            await record(transport: transport, operation: operation, target: "\(rootID):/\(path)", outcome: .blocked, detail: msg)
            return .invalid(msg)
        }

        // Canonicalize via realpath + O_NOFOLLOW ReadOnlyDescriptorRoot before constructing store.
        var resolvedBuf = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard grantRootURL.path.withCString({ realpath($0, &resolvedBuf) }) != nil else {
            return .invalid("Granted folder '\(rootID)' is unavailable on disk.")
        }
        let canonicalPath = String(decoding: resolvedBuf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        guard (try? ReadOnlyDescriptorRoot.openRoot(at: canonicalPath)) != nil else {
            return .invalid("Granted folder '\(rootID)' could not be pinned via O_NOFOLLOW.")
        }

        return .resolved(ResolvedGrantedFolderTarget(
            rootURL: URL(fileURLWithPath: canonicalPath, isDirectory: true),
            store: ProjectWorkspaceStore(),
            relativePath: components.isEmpty ? "." : components.joined(separator: "/"),
            components: components,
            writeAccess: grant.writeAccess
        ))
    }

    private func handleGrantedFolderList(rootID: String, path: String, transport: ActivityTransport) async -> ToolDispatchResponse {
        let target: ResolvedGrantedFolderTarget
        switch await resolveGrantedFolderTarget(rootID: rootID, path: path, writeAccess: false, allowRootDot: true, operation: "file.list", transport: transport) {
        case .invalid(let err): return .error(err)
        case .resolved(let resolved): target = resolved
        }
        do {
            let entries = try target.store.listDirectory(rootURL: target.rootURL, relativePath: target.relativePath)
            let jsonEntries: [[String: Any]] = entries.map { entry in
                ["name": entry.name, "kind": entry.kind.rawValue, "size_bytes": entry.sizeBytes]
            }
            let payload: [String: Any] = [
                "root_id": rootID,
                "access": target.writeAccess ? "read_write" : "read_only",
                "path": path,
                "entry_count": entries.count,
                "entries": jsonEntries
            ]
            let jsonData = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .prettyPrinted])) ?? Data()
            await record(transport: transport, operation: "file.list", target: "\(rootID):/\(path)", outcome: .succeeded, detail: "Listed \(entries.count) granted folder entries (O_NOFOLLOW).")
            return .ok(String(data: jsonData, encoding: .utf8) ?? "{}")
        } catch {
            await record(transport: transport, operation: "file.list", target: "\(rootID):/\(path)", outcome: .failed, detail: "Granted folder listing failed.")
            return .error("Failed to list '\(path)' in '\(rootID)': \(error)")
        }
    }

    private func handleGrantedFolderRead(operationID: String, rootID: String, path: String, transport: ActivityTransport) async -> ToolDispatchResponse {
        let target: ResolvedGrantedFolderTarget
        switch await resolveGrantedFolderTarget(rootID: rootID, path: path, writeAccess: false, allowRootDot: false, operation: "file.read", transport: transport) {
        case .invalid(let err): return .error(err)
        case .resolved(let resolved): target = resolved
        }
        let data: Data
        do {
            data = try target.store.readFile(rootURL: target.rootURL, relativePath: target.relativePath, maxBytes: Self.maximumReadBytes)
        } catch {
            await record(transport: transport, operation: "file.read", target: "\(rootID):/\(path)", outcome: .failed, detail: "Granted folder O_NOFOLLOW read failed.")
            return .error("Unable to open regular file '\(path)' safely in '\(rootID)'.")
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
        let textOutput = String(data: data, encoding: .utf8) ?? ("[binary file: \(data.count) bytes, base64]\n" + data.base64EncodedString())
        await record(transport: transport, operation: "file.read", target: "\(rootID):/\(path)", outcome: .succeeded, detail: "Read \(data.count) bytes from granted folder via O_NOFOLLOW.")
        return .ok(textOutput)
    }

    private func handleGrantedFolderWrite(rootID: String, path: String, bytes: Data, transport: ActivityTransport) async -> ToolDispatchResponse {
        let target: ResolvedGrantedFolderTarget
        switch await resolveGrantedFolderTarget(rootID: rootID, path: path, writeAccess: true, allowRootDot: false, operation: "file.write", transport: transport) {
        case .invalid(let err): return .error(err)
        case .resolved(let resolved): target = resolved
        }
        do {
            try target.store.writeFileAtomic(rootURL: target.rootURL, relativePath: target.relativePath, data: bytes, ensureDirectories: true)
            await record(transport: transport, operation: "file.write", target: "\(rootID):/\(path)", outcome: .succeeded, detail: "Atomically wrote \(bytes.count) bytes in granted folder via O_NOFOLLOW.")
            return .ok("Wrote \(bytes.count) bytes to \(rootID):/\(path).")
        } catch {
            await record(transport: transport, operation: "file.write", target: "\(rootID):/\(path)", outcome: .blocked, detail: "Granted folder atomic write failed: \(error).")
            return .error("Failed to write '\(path)' in '\(rootID)': \(error)")
        }
    }

    private func handleGrantedFolderMoveToTrash(rootID: String, path: String, transport: ActivityTransport) async -> ToolDispatchResponse {
        let target: ResolvedGrantedFolderTarget
        switch await resolveGrantedFolderTarget(rootID: rootID, path: path, writeAccess: true, allowRootDot: false, operation: "file.move_to_trash", transport: transport) {
        case .invalid(let err): return .error(err)
        case .resolved(let resolved): target = resolved
        }
        do {
            try target.store.moveToTrash(rootURL: target.rootURL, relativePath: target.relativePath)
            await record(transport: transport, operation: "file.move_to_trash", target: "\(rootID):/\(path)", outcome: .succeeded, detail: "Moved granted folder item to macOS Trash (recoverable).")
            return .ok("Moved '\(path)' in '\(rootID)' to macOS Trash.")
        } catch {
            await record(transport: transport, operation: "file.move_to_trash", target: "\(rootID):/\(path)", outcome: .failed, detail: "Granted folder Trash operation failed.")
            return .error("Failed to move '\(path)' in '\(rootID)' to Trash: \(error)")
        }
    }

    // MARK: - Sherman St Projects & Managed Workspace Helpers

    struct ResolvedWorkspaceTarget {
        let manager: ProjectWorkspaceManager
        let rootURL: URL
        let store: ProjectWorkspaceStore
        let scopedRelativePath: String
        let components: [String]
        let resolvedProjectSlug: String?
    }

    enum WorkspaceTargetResolution {
        case resolved(ResolvedWorkspaceTarget)
        case invalid(String)
    }

    func resolveWorkspaceTarget(
        rootID: String,
        path: String,
        allowRootDot: Bool,
        requestedProjectSlug: String? = nil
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
        let targetSlug: String
        if let scope = ScopedDispatchContext.current {
            if let requested = requestedProjectSlug?.trimmingCharacters(in: .whitespacesAndNewlines), !requested.isEmpty {
                guard scope.profile.isProjectAllowed(requested) else {
                    return .invalid("Access denied: project '\(requested)' is not permitted for \(scope.connectionID.shortDisplayName) → \(scope.targetDisplayName).")
                }
                targetSlug = requested
            } else if let explicitActive = scope.profile.activeProjectSlug, scope.profile.isProjectAllowed(explicitActive) {
                targetSlug = explicitActive
            } else if let scopedActive = await MainActor.run(body: { manager.scopedActiveProjectSlug(for: scope.scopeID.rawValue) }),
                      scope.profile.isProjectAllowed(scopedActive) {
                targetSlug = scopedActive
            } else if let firstAllowed = scope.profile.allowedProjectSlugs.first {
                targetSlug = firstAllowed
            } else {
                return .invalid("Access denied: no project grant enabled for \(scope.connectionID.shortDisplayName) → \(scope.targetDisplayName). Grant a project in Sherman St Access.")
            }
        } else {
            targetSlug = requestedProjectSlug ?? snapshot.3
        }
        let scopedRelativePath: String
        if rootID == "project" {
            if components.isEmpty {
                scopedRelativePath = "projects/\(targetSlug)"
            } else {
                scopedRelativePath = "projects/\(targetSlug)/" + components.joined(separator: "/")
            }
        } else {
            scopedRelativePath = components.isEmpty ? "." : components.joined(separator: "/")
        }
        return .resolved(ResolvedWorkspaceTarget(
            manager: manager,
            rootURL: snapshot.2,
            store: snapshot.4,
            scopedRelativePath: scopedRelativePath,
            components: components,
            resolvedProjectSlug: rootID == "project" ? targetSlug : nil
        ))
    }

    func authorizeSensitiveReadIfNeeded(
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
        let matchingGrants: [SensitiveGrantRecord]
        if let scope = ScopedDispatchContext.current {
            var scopedMatches: [SensitiveGrantRecord] = []
            for item in scope.profile.sensitiveDataGrants {
                let grant = item.toSensitiveDataGrant()
                guard !grant.revoked,
                      grant.origin == .localControlPanel,
                      grant.category == category,
                      grant.createdAt <= now,
                      grant.expiresAt > now,
                      grant.folder.contains(canonicalTarget) || grant.folder.contains(logicalTarget) else {
                    continue
                }
                scopedMatches.append(SensitiveGrantRecord(id: UUID().uuidString.lowercased(), grant: grant))
            }
            matchingGrants = scopedMatches
        } else {
            matchingGrants = authority.localGrantRecords().filter { record in
                !record.grant.revoked &&
                    record.grant.origin == .localControlPanel &&
                    record.grant.category == category &&
                    record.grant.createdAt <= now &&
                    record.grant.expiresAt > now &&
                    (record.grant.folder.contains(canonicalTarget) || record.grant.folder.contains(logicalTarget))
            }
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
            var payload: [String: Any] = [
                "root_id": rootID,
                "path": path,
                "entry_count": entries.count,
                "entries": jsonEntries
            ]
            if let slug = target.resolvedProjectSlug {
                payload["project_slug"] = slug
            }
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
        if let slug = target.resolvedProjectSlug {
            let metaPayload: [String: Any] = [
                "root_id": rootID,
                "project_slug": slug,
                "path": path,
                "byte_count": data.count
            ]
            if let metaData = try? JSONSerialization.data(withJSONObject: metaPayload, options: [.sortedKeys]),
               let metaText = String(data: metaData, encoding: .utf8) {
                return .ok(content: [.text(textOutput), .text(metaText)])
            }
        }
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
            if let slug = target.resolvedProjectSlug {
                let writePayload: [String: Any] = [
                    "status": "ok",
                    "root_id": rootID,
                    "project_slug": slug,
                    "path": effectiveDisplayPath,
                    "bytes_written": bytes.count
                ]
                if let jsonData = try? JSONSerialization.data(withJSONObject: writePayload, options: [.sortedKeys, .prettyPrinted]),
                   let jsonText = String(data: jsonData, encoding: .utf8) {
                    return .ok(jsonText)
                }
            }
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
        let scope = ScopedDispatchContext.current
        func isScopedAppAllowed(_ identifier: String) -> Bool {
            if let scope {
                return scope.profile.isAppAllowed(identifier: identifier, name: nil)
            }
            return appAllowlistStore.isAllowed(bundleIdentifier: identifier)
        }
        func appRuleForScope(_ identifier: String) -> ScopedAppRule? {
            scope?.profile.appRule(for: identifier, name: nil)
        }
        let scopeLabel = scope.map { "\($0.connectionID.displayName) → \($0.targetDisplayName)" } ?? "Sherman St"

        let targetIsVirtualDisplay: Bool
        switch routing {
        case let .failClosed(reason):
            await record(transport: transport, operation: "app.open", target: bundleID, outcome: .blocked, detail: reason)
            return .error(reason)
        case .dispatchToRemoteSSH:
            let validRemoteName = bundleID.range(of: #"^[A-Za-z0-9][A-Za-z0-9._+-]*$"#, options: .regularExpression) != nil
            guard validRemoteName else {
                await record(transport: transport, operation: "app.open", target: bundleID, outcome: .blocked, detail: "Invalid remote application identifier.")
                return .error("Invalid app.open arguments: application identifier must contain only letters, digits, '.', '_', '+', or '-'.")
            }
            guard isScopedAppAllowed(bundleID) else {
                await record(transport: transport, operation: "app.open", target: bundleID, outcome: .blocked, detail: "Application is not allowlisted for \(scopeLabel).")
                return .error("Application '\(bundleID)' is not allowlisted for \(scopeLabel). Manage allowed apps in Sherman St Settings.")
            }
            return await dispatchAppOpenToRemoteSSH(bundleID: bundleID, transport: transport)
        case .dispatchToGuestVM:
            #if arch(arm64)
            let isLinuxVM = await MainActor.run {
                if let scope, scope.targetID.kind == .agentVM {
                    return agentVMManager?.vms.first(where: { $0.id == scope.targetID.instanceKey })?.osFamily.isLinux == true
                }
                return agentVMManager?.activeVM?.osFamily.isLinux == true
            }
            if isLinuxVM {
                let validLinuxName = bundleID.range(of: #"^[A-Za-z0-9][A-Za-z0-9._+-]*$"#, options: .regularExpression) != nil
                guard validLinuxName else {
                    await record(transport: transport, operation: "app.open", target: bundleID, outcome: .blocked, detail: "Invalid Linux application name.")
                    return .error("Invalid app.open arguments: Linux application name must contain only letters, digits, '.', '_', '+', or '-'.")
                }
                guard isScopedAppAllowed(bundleID) else {
                    await record(transport: transport, operation: "app.open", target: bundleID, outcome: .blocked, detail: "Application is not allowlisted for \(scopeLabel).")
                    return .error("Application '\(bundleID)' is not allowlisted for \(scopeLabel). Manage allowed apps in Sherman St Settings.")
                }
                return await dispatchAppOpenToAgentVM(bundleID: bundleID, transport: transport)
            }
            #endif
            guard AppAllowlistStore.isValidBundleIdentifier(bundleID) else {
                await record(transport: transport, operation: "app.open", target: "-", outcome: .blocked, detail: "Missing or invalid bundle_identifier.")
                return .error("Invalid app.open arguments: a valid reverse-DNS bundle_identifier is required.")
            }
            guard isScopedAppAllowed(bundleID) else {
                await record(transport: transport, operation: "app.open", target: bundleID, outcome: .blocked, detail: "Application is not allowlisted for \(scopeLabel).")
                return .error("Application '\(bundleID)' is not allowlisted for \(scopeLabel). Manage allowed apps in Sherman St Settings.")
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
        guard isScopedAppAllowed(bundleID) else {
            await record(transport: transport, operation: "app.open", target: bundleID, outcome: .blocked, detail: "Application is not allowlisted for \(scopeLabel).")
            return .error("Application '\(bundleID)' is not allowlisted for \(scopeLabel). Manage allowed apps in Sherman St Settings.")
        }

        guard let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            await record(transport: transport, operation: "app.open", target: bundleID, outcome: .failed, detail: "Allowlisted application not installed.")
            return .error("Allowlisted application '\(bundleID)' was not found on this Mac.")
        }

        let matchedRule = appRuleForScope(bundleID)
        let ruleVirtual = (matchedRule?.windowPlacement == "virtual_display")
        let ruleHidden = (matchedRule?.windowPlacement == "hidden_mode") || (matchedRule?.hideCompletely == true)
        let (globalHideCompletely, hasBoundApp) = await MainActor.run {
            (BackgroundAppSessionManager.shared.hideCompletely, BackgroundAppSessionManager.shared.boundApp != nil)
        }
        let hideCompletely = (scope != nil) ? ruleHidden : globalHideCompletely
        let useVirtualBinding = targetIsVirtualDisplay || ruleVirtual
        let config = NSWorkspace.OpenConfiguration()
        config.activates = !useVirtualBinding && !hideCompletely
        do {
            let runningApp = try await NSWorkspace.shared.openApplication(at: appURL, configuration: config)
            if useVirtualBinding {
                await BackgroundAppSessionManager.shared.bindApp(
                    pid: runningApp.processIdentifier,
                    virtualDisplayManager: virtualDisplayManager,
                    isVirtualMode: true
                )
            } else if hideCompletely || hasBoundApp {
                await BackgroundAppSessionManager.shared.bindApp(
                    pid: runningApp.processIdentifier,
                    virtualDisplayManager: virtualDisplayManager,
                    isVirtualMode: false
                )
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
        acceptedAtMs: Int64,
        arguments: [String: Any],
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        guard Set(arguments.keys).isSubset(of: Set(["command", "working_directory", "idempotency_key"])),
              let rawCommand = arguments["command"] as? String,
              !rawCommand.contains("\0") else {
            await record(transport: transport, operation: "terminal.run", target: "-", outcome: .blocked, detail: "Invalid terminal.run arguments.")
            return .error("Invalid terminal.run arguments: non-empty command is required.")
        }
        let trimmed = rawCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            await record(transport: transport, operation: "terminal.run", target: "-", outcome: .blocked, detail: "Empty terminal command.")
            return .error("Invalid terminal.run arguments: non-empty command is required.")
        }
        if rawCommand.count > 16_384 {
            await record(transport: transport, operation: "terminal.run", target: String(rawCommand.prefix(120)), outcome: .blocked, detail: "Command exceeded 16,384 character limit (\(rawCommand.count) chars).")
            return .error("Invalid terminal.run arguments: command exceeds the 16,384-character limit (got \(rawCommand.count) chars). Write large scripts with file.write or bridge.push_to_target and execute that script file instead.")
        }
        let command = rawCommand
        let workingDirectory: String?
        if let rawWD = arguments["working_directory"] {
            guard let wd = boundedString(rawWD, max: 4_096) else {
                await record(transport: transport, operation: "terminal.run", target: "-", outcome: .blocked, detail: "Invalid working_directory argument.")
                return .error("Invalid terminal.run arguments: invalid working_directory.")
            }
            workingDirectory = wd
        } else {
            workingDirectory = nil
        }
        let idempotencyKey: String?
        if let rawIdem = arguments["idempotency_key"] {
            guard let key = boundedString(rawIdem, max: 256) else {
                await record(transport: transport, operation: "terminal.run", target: "-", outcome: .blocked, detail: "Invalid idempotency_key argument.")
                return .error("Invalid terminal.run arguments: invalid idempotency_key.")
            }
            idempotencyKey = key
        } else {
            idempotencyKey = nil
        }
        let classification = TerminalCommandEffectClassifier.classify(command)
        let targetSummary = String(command.prefix(120))

        if let scope = ScopedDispatchContext.current {
            guard scope.profile.terminalEnabled else {
                let msg = "Terminal execution is disabled for \(scope.connectionID.displayName) → \(scope.targetDisplayName)."
                await record(transport: transport, operation: "terminal.run", target: targetSummary, outcome: .denied, detail: msg)
                return .error(msg)
            }
            if let deniedPattern = scope.profile.isCommandDenied(command) {
                let msg = "Blocked: command matches denied pattern '\(deniedPattern)' in \(scope.connectionID.displayName) → \(scope.targetDisplayName)."
                await record(transport: transport, operation: "terminal.run", target: targetSummary, outcome: .blocked, detail: msg)
                return .error(msg)
            }
        }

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
        var effectiveWorkingDirectory: String
        let dispatchedAtMs = Self.nowEpochMs()
        let result: TerminalExecutionResult
        switch routingMode {
        case let .failClosed(reason):
            await record(transport: transport, operation: "terminal.run", target: targetSummary, outcome: .blocked, detail: reason)
            return .error(reason)
        case .dispatchToRemoteSSH:
            effectiveWorkingDirectory = workingDirectory ?? "~"
            result = await runTerminalOverSSH(operationID: operationID, command: command, workingDirectory: workingDirectory)
        case .dispatchToGuestVM:
            effectiveWorkingDirectory = workingDirectory ?? "/root"
            result = await runTerminalInAgentVM(operationID: operationID, command: command, workingDirectory: workingDirectory)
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
            // Execute in a supervised child with scrubbed environment and isolated TMPDIR.
            result = await runSupervisedCommand(operationID: operationID, command: command, workingDirectory: effectiveWorkingDirectory)
        }
        if let finalWD = result.effectiveWorkingDirectory, !finalWD.isEmpty {
            effectiveWorkingDirectory = finalWD
        }
        let completedAtMs = Self.nowEpochMs()
        let activeArtifactsRelativePath: String? = await MainActor.run {
            guard let mgr = projectWorkspaceManager,
                  let run = mgr.activeRun else { return nil }
            return "projects/\(mgr.activeProject.slug)/runs/\(run.folderName)/artifacts"
        }
        var payload: [String: Any] = [
            "request_id": operationID,
            "accepted_at_ms": acceptedAtMs,
            "dispatched_at_ms": dispatchedAtMs,
            "completed_at_ms": completedAtMs,
            "exit_code": result.exitCode,
            "stdout": result.stdout,
            "stderr": result.stderr,
            "output_truncated": result.truncated,
            "stdout_truncated": result.stdoutTruncated,
            "stderr_truncated": result.stderrTruncated,
            "total_stdout_bytes": result.totalStdoutBytes,
            "total_stderr_bytes": result.totalStderrBytes,
            "capture_limit_bytes": result.captureLimitBytes,
            "timed_out": result.timedOut,
            "working_directory": effectiveWorkingDirectory
        ]
        if let remoteStartedAtMs = result.remoteStartedAtMs {
            payload["remote_started_at_ms"] = remoteStartedAtMs
        }
        if let idempotencyKey {
            payload["idempotency_key"] = idempotencyKey
        }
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

        let limitLabel = result.captureLimitBytes >= 1_048_576
            ? "\(result.captureLimitBytes / 1_048_576) MiB"
            : "\(result.captureLimitBytes / 1024) KiB"
        await record(
            transport: transport,
            operation: "terminal.run",
            target: targetSummary,
            outcome: result.exitCode == 0 ? .succeeded : .failed,
            detail: "Exited with status \(result.exitCode)\(result.truncated ? " (output truncated at \(limitLabel))" : "")."
        )
        return .ok(text)
    }

    // MARK: - terminal.cancel

    private func handleTerminalCancel(
        operationID: String,
        arguments: [String: Any],
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        guard Set(arguments.keys) == Set(["operation_id"]),
              let targetOperationID = boundedString(arguments["operation_id"], max: 128) else {
            await record(transport: transport, operation: "terminal.cancel", target: "-", outcome: .blocked, detail: "Invalid terminal.cancel operation_id.")
            return .error("Invalid terminal.cancel arguments: operation_id is required.")
        }

        var canceledTarget: String? = nil
        if let proc = activeLocalTerminalProcesses.removeValue(forKey: targetOperationID) {
            canceledLocalTerminalOperations.insert(targetOperationID)
            if proc.isRunning {
                let pid = proc.processIdentifier
                if pid > 0 {
                    _ = Darwin.kill(-pid, SIGINT)
                    _ = Darwin.kill(pid, SIGTERM)
                }
                proc.terminate()
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.35) {
                    if proc.isRunning {
                        if pid > 0 {
                            _ = Darwin.kill(-pid, SIGKILL)
                            _ = Darwin.kill(pid, SIGKILL)
                        }
                    }
                }
            }
            canceledTarget = "host_mac"
        } else {
            let mode = await MainActor.run { guiPolicyStore.executionTargetMode }
            if mode == .remoteSSH {
                await sshConnectionManager?.cancelRemoteOperation(operationID: targetOperationID)
                if activeRemoteTerminalOperationID == targetOperationID {
                    activeRemoteTerminalOperationID = nil
                }
                canceledTarget = "remote_ssh"
            } else if mode == .agentVM {
                #if arch(arm64)
                await agentVMManager?.cancelGuestOperation(operationID: targetOperationID, reason: "terminal.cancel")
                if activeRemoteTerminalOperationID == targetOperationID {
                    activeRemoteTerminalOperationID = nil
                }
                canceledTarget = "agent_vm"
                #endif
            }
        }

        let payload: [String: Any] = [
            "status": "ok",
            "request_id": operationID,
            "operation_id": targetOperationID,
            "canceled": (canceledTarget != nil),
            "execution_target": canceledTarget ?? "none"
        ]
        await record(
            transport: transport,
            operation: "terminal.cancel",
            target: targetOperationID,
            outcome: .succeeded,
            detail: canceledTarget != nil
                ? "Sent cancellation signal to operation \(targetOperationID) (\(canceledTarget!))."
                : "Processed terminal.cancel for \(targetOperationID)."
        )
        let data = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .prettyPrinted])) ?? Data()
        return .ok(String(data: data, encoding: .utf8) ?? "{}")
    }

    func authorizeSupervisedTerminalCommand(
        operationID: String,
        command: String,
        targetSummary: String,
        effectSummary: String,
        transport: ActivityTransport
    ) async -> String? {
        let activeScope = ScopedDispatchContext.current
        let scopeID = activeScope?.scopeID ?? .defaultScope
        let configuredDurationSeconds: Int
        let commandBudgetLimit: Int?
        if let profile = activeScope?.profile {
            configuredDurationSeconds = max(0, profile.terminalSessionDuration)
            commandBudgetLimit = profile.terminalCommandBudget > 0 ? profile.terminalCommandBudget : nil
        } else {
            configuredDurationSeconds = guiPolicyStore.terminalSessionDurationSeconds
            let count = guiPolicyStore.terminalCommandBudgetCount
            commandBudgetLimit = count > 0 ? count : nil
        }
        let decision = authority.evaluateTerminalOperation(
            scopeID: scopeID,
            requestedDurationSeconds: configuredDurationSeconds,
            commandBudgetLimit: commandBudgetLimit,
            consumeCommandBudget: true,
            now: Date()
        )

        switch decision {
        case .allow:
            await MainActor.run { hudController?.syncWithAuthority(scopeID: scopeID) }
            return nil

        case .sessionPaused:
            let message = "Supervised Terminal Session for \(activeScope?.targetDisplayName ?? "target") is paused by the user. Resume or stop it in Sherman St."
            await record(transport: transport, operation: "terminal.run", target: targetSummary, outcome: .blocked, detail: message)
            return message

        case let .commandBudgetExhausted(count, limit):
            InteractivePTYSessionManager.shared.terminateAll(for: scopeID)
            let message = "Supervised Terminal Session auto-paused after reaching the command budget (\(count)/\(limit)). Click Resume or Stop in Sherman St to continue."
            await MainActor.run {
                hudController?.syncWithAuthority(scopeID: scopeID)
                NSApp.requestUserAttention(.criticalRequest)
            }
            await record(transport: transport, operation: "terminal.run", target: targetSummary, outcome: .blocked, detail: message)
            return message

        case let .requireSessionApproval(durationSeconds):
            let binding = ApprovalBinding.supervisedTerminalSession(
                durationSeconds: durationSeconds,
                triggerSummary: targetSummary,
                requestFingerprint: sha256Hex("terminal-session|\(scopeID.rawValue)|\(operationID)|\(command)")
            )
            let requirement = ApprovalRequirement.supervisedTerminalSession(durationSeconds: durationSeconds)
            let started = await requestAndAwaitTerminalSessionApproval(
                requestID: operationID,
                scopeID: scopeID,
                commandBudgetLimit: commandBudgetLimit,
                requirement: requirement,
                binding: binding,
                durationSeconds: durationSeconds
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
        scopeID: ProfileScopeID,
        commandBudgetLimit: Int?,
        requirement: ApprovalRequirement,
        binding: ApprovalBinding,
        durationSeconds: Int
    ) async -> Bool {
        let activeScope = ScopedDispatchContext.current
        let uiMeta: ApprovalChallengeUIMetadata? = activeScope.map {
            ApprovalChallengeUIMetadata(
                executionTargetBadge: $0.targetDisplayName.uppercased(),
                executionTargetTintKey: $0.targetID.kind == .localMac ? "amber" : "teal",
                connectionIDRaw: $0.connectionID.rawValue,
                connectionDisplayName: $0.connectionID.displayName,
                targetIDRaw: $0.targetID.rawValue,
                profileScopeIDRaw: $0.scopeID.rawValue
            )
        }
        let challenge = await approvalCenterModel.requestOperationApproval(
            requestID: requestID,
            requirement: requirement,
            binding: binding,
            uiMetadata: uiMeta
        )
        guard let challenge else { return false }

        let deadline = Date().addingTimeInterval(OneUseApprovalLedger.maximumChallengeLifetime)
        while Date() < deadline {
            let status = await approvalCenterModel.decisionStatus(challengeID: challenge.id)
            switch status {
            case .approved:
                let session = authority.startApprovedTerminalSession(
                    scopeID: scopeID,
                    approvalID: challenge.id,
                    requestID: requestID,
                    binding: binding,
                    durationSeconds: durationSeconds,
                    commandBudget: commandBudgetLimit,
                    now: Date()
                )
                if session != nil {
                    _ = await approvalCenterModel.noteOperationConsumed(
                        challengeID: challenge.id,
                        requestID: requestID,
                        binding: binding
                    )
                    await MainActor.run {
                        hudController?.syncWithAuthority(scopeID: scopeID)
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
        guard Set(arguments.keys).isSubset(of: Set(["display_id", "max_width", "resolution", "format", "label", "save_path", "region", "zoom", "grid_overlay"])) else {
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
        let explicitMaxWidth: Int?
        if let rawWidth = arguments["max_width"] {
            guard let parsed = integerArgument(
                rawWidth,
                min: ScreenCaptureResolutionPreset.minimumWidth,
                max: ScreenCaptureResolutionPreset.maximumWidth
            ) else {
                return .error("Invalid max_width for screen.capture (must be \(ScreenCaptureResolutionPreset.minimumWidth)...\(ScreenCaptureResolutionPreset.maximumWidth)).")
            }
            explicitMaxWidth = parsed
        } else {
            explicitMaxWidth = nil
        }
        let resolutionRaw: String?
        if let rawPreset = arguments["resolution"] {
            guard let value = rawPreset as? String,
                  ScreenCaptureResolutionPreset(rawValue: value) != nil else {
                return .error("Invalid resolution preset for screen.capture (expected 'low', 'medium', 'high', or 'native').")
            }
            resolutionRaw = value
        } else {
            resolutionRaw = nil
        }
        guard let maxWidth = ScreenCaptureResolutionPreset.resolveMaxWidth(
            explicitMaxWidth: explicitMaxWidth,
            resolutionPresetRaw: resolutionRaw
        ) else {
            return .error("Invalid resolution parameters for screen.capture.")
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
        let region: ScreenRegion?
        if let rawRegion = arguments["region"] {
            guard let parsed = parseScreenRegion(rawRegion) else {
                return .error("Invalid region for screen.capture (expected {x, y, width, height} with positive finite dimensions).")
            }
            region = parsed
        } else {
            region = nil
        }
        let zoom: Double?
        if let rawZoom = arguments["zoom"] {
            guard let parsed = doubleArgument(rawZoom, min: 1.0, max: 4.0) else {
                return .error("Invalid zoom for screen.capture (must be 1.0...4.0).")
            }
            zoom = parsed
        } else {
            zoom = nil
        }
        let gridOverlay: Bool
        if let rawGrid = arguments["grid_overlay"] {
            guard let flag = booleanArgument(rawGrid) else {
                return .error("Invalid grid_overlay flag for screen.capture.")
            }
            gridOverlay = flag
        } else {
            gridOverlay = false
        }

        let routing = await evaluateRouting(for: .screenCapture)
        if case let .failClosed(reason) = routing {
            let targetDesc = ScopedDispatchContext.current?.targetDisplayName ?? guiPolicyStore.executionTargetMode.displayName
            await record(transport: transport, operation: "screen.capture", target: targetDesc, outcome: .blocked, detail: reason)
            return .error(reason)
        }
        let targetIsAgentVM = (routing == .dispatchToGuestVM)
        let targetIsRemoteSSH = (routing == .dispatchToRemoteSSH)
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
            isRemoteSSH: targetIsRemoteSSH,
            isVirtualDisplay: targetIsVirtualDisplay,
            transport: transport
        ) {
            return .error(denial)
        }

        if targetIsRemoteSSH {
            return await dispatchScreenCaptureToRemoteSSH(
                displayID: displayID,
                maxWidth: maxWidth,
                format: format,
                label: label,
                savePath: savePath,
                stepID: stepID,
                transport: transport
            )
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
        let hasBoundLocalApp = await MainActor.run { BackgroundAppSessionManager.shared.boundApp != nil }
        if targetIsVirtualDisplay {
            guard let vdm = virtualDisplayManager else {
                return .error("Virtual display manager is unavailable.")
            }
            outcome = await vdm.captureSingleFrame(
                maxWidth: maxWidth,
                format: format,
                region: region,
                zoom: zoom,
                gridOverlay: gridOverlay
            )
        } else if hasBoundLocalApp {
            outcome = await BackgroundAppSessionManager.shared.captureBoundWindow(
                maxWidth: maxWidth,
                format: format,
                region: region,
                zoom: zoom,
                gridOverlay: gridOverlay
            )
        } else {
            let scope = ScopedDispatchContext.current
            let sensitivePolicy: SupervisedGUISensitiveAppPolicy
            let allowedIDs: [String]
            let redactNonAllowed: Bool
            if let profile = scope?.profile {
                sensitivePolicy = SupervisedGUISensitiveAppPolicy(denylistedBundleIdentifiers: profile.sensitiveAppIdentifiers)
                allowedIDs = profile.appRules.filter(\.allowed).map(\.identifier)
                redactNonAllowed = profile.redactNonAllowlistedAppsInScreenshots
            } else {
                sensitivePolicy = guiPolicyStore.currentSensitivePolicy()
                allowedIDs = appAllowlistStore.allowedBundleIdentifiers()
                redactNonAllowed = guiPolicyStore.redactNonAllowlistedAppsInScreenshots
            }
            outcome = await DarwinScreenAndGUIDriver.captureScreen(
                displayID: displayID,
                maxWidth: maxWidth,
                format: format,
                sensitivePolicy: sensitivePolicy,
                allowedBundleIdentifiers: allowedIDs,
                redactNonAllowlistedApps: redactNonAllowed,
                region: region,
                zoom: zoom,
                gridOverlay: gridOverlay
            )
        }
        switch outcome {
        case let .failure(error):
            await record(transport: transport, operation: "screen.capture", target: targetIsVirtualDisplay ? "Virtual Display" : "Display", outcome: .failed, detail: error.localizedDescription)
            return .error(error.localizedDescription)
        case let .success(capture):
            let captureGen = authority.displayStateSnapshot().generation
            authority.recordScreenCaptureCompleted(
                displayGeneration: captureGen,
                dimensions: ExecutionDisplaySize(width: capture.logicalWidth, height: capture.logicalHeight)
            )
            lastScreenCaptureDimensions = (
                imageWidth: capture.imageWidth,
                imageHeight: capture.imageHeight,
                logicalWidth: capture.logicalWidth,
                logicalHeight: capture.logicalHeight,
                displayGeneration: captureGen
            )
            let captureID = recordCapturedFrameMetadata(
                displayID: capture.displayID,
                logicalBounds: CGRect(x: 0, y: 0, width: capture.logicalWidth, height: capture.logicalHeight),
                imageWidth: capture.imageWidth,
                imageHeight: capture.imageHeight,
                regionRect: capture.regionRect,
                displayGeneration: captureGen
            )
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
                "capture_id": captureID,
                "execution_target": targetIsVirtualDisplay ? "virtual_display" : "host_mac",
                "display_id": capture.displayID,
                "logical_width": capture.logicalWidth,
                "logical_height": capture.logicalHeight,
                "scale_factor": capture.scaleFactor,
                "image_width": capture.imageWidth,
                "image_height": capture.imageHeight,
                "mime_type": capture.mimeType,
                "redacted_window_count": capture.redactedWindowCount,
                "display_generation": captureGen,
                "grid_overlay": gridOverlay,
                "saved": (persistence.savedRel != nil || persistence.customSaved != nil),
                "captured_at": capturedAt
            ]
            if let rect = capture.regionRect {
                meta["region"] = [
                    "x": Double(rect.origin.x),
                    "y": Double(rect.origin.y),
                    "width": Double(rect.width),
                    "height": Double(rect.height)
                ]
            }
            if let zoom { meta["zoom"] = zoom }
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

    /// Converts `'image'` (last `screen.capture` pixel space) or `'normalized_1000'` (`0...1000`)
    /// coordinates into logical display coordinates so callers never need manual scaling math.
    private func resolveLogicalCoordinates(rawX: Double, rawY: Double, coordinateSpace: String) -> (Double, Double) {
        let logicalW: Double
        let logicalH: Double
        if let last = lastScreenCaptureDimensions, last.logicalWidth > 0, last.logicalHeight > 0 {
            logicalW = Double(last.logicalWidth)
            logicalH = Double(last.logicalHeight)
        } else if let dim = authority.displayStateSnapshot().dimensions, dim.width > 0, dim.height > 0 {
            logicalW = Double(dim.width)
            logicalH = Double(dim.height)
        } else {
            logicalW = 1920
            logicalH = 1080
        }

        switch coordinateSpace {
        case "normalized_1000":
            return ((rawX / 1000.0) * logicalW, (rawY / 1000.0) * logicalH)
        case "image":
            if let last = lastScreenCaptureDimensions, last.imageWidth > 0, last.imageHeight > 0 {
                let sx = logicalW / Double(last.imageWidth)
                let sy = logicalH / Double(last.imageHeight)
                return (rawX * sx, rawY * sy)
            }
            return (rawX, rawY)
        default:
            return (rawX, rawY)
        }
    }

    private func handleGUIClick(
        operationID: String,
        stepID: UUID? = nil,
        arguments: [String: Any],
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        guard Set(arguments.keys).isSubset(of: Set(["x", "y", "button", "modifiers", "display_generation", "coordinate_space", "capture_id", "auto_click_through"])),
              let rawX = coordinateArgument(arguments["x"]),
              let rawY = coordinateArgument(arguments["y"]) else {
            await record(transport: transport, operation: "gui.click", target: "-", outcome: .blocked, detail: "Invalid gui.click coordinates.")
            return .error("Invalid gui.click arguments: finite x and y coordinates are required.")
        }
        let coordinateSpace: String
        if let rawSpace = arguments["coordinate_space"] {
            guard let space = rawSpace as? String,
                  space == "logical" || space == "image" || space == "normalized_1000" else {
                return .error("Invalid coordinate_space for gui.click (expected 'logical', 'image', or 'normalized_1000').")
            }
            coordinateSpace = space
        } else {
            coordinateSpace = "logical"
        }
        let captureID: String?
        if let rawCap = arguments["capture_id"] {
            guard let value = boundedString(rawCap, max: 64) else {
                return .error("Invalid capture_id for gui.click.")
            }
            captureID = value.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            captureID = nil
        }
        let x: Double
        let y: Double
        let pinnedCapGen: UInt64?
        let coordinateWarning: String?
        switch resolveCoordinatesWithCapture(rawX: rawX, rawY: rawY, coordinateSpace: coordinateSpace, captureID: captureID) {
        case let .resolved(rx, ry, pGen, warn):
            x = rx; y = ry; pinnedCapGen = pGen; coordinateWarning = warn
        case let .invalidCaptureID(errMsg):
            await record(transport: transport, operation: "gui.click", target: "-", outcome: .blocked, detail: errMsg)
            return .error(errMsg)
        }
        let suppliedDisplayGen: UInt64?
        if let rawGen = arguments["display_generation"] {
            guard let parsed = integerArgument(rawGen, min: 1, max: Int.max) else {
                return .error("Invalid display_generation for gui.click.")
            }
            suppliedDisplayGen = UInt64(parsed)
        } else {
            suppliedDisplayGen = nil
        }
        let expectedDisplayGen = suppliedDisplayGen ?? pinnedCapGen ?? lastScreenCaptureDimensions?.displayGeneration
        if case let .failClosed(_, _, _, reason) = authority.validateDisplayCoordinates(
            x: x,
            y: y,
            expectedDisplayGeneration: expectedDisplayGen
        ) {
            await record(transport: transport, operation: "gui.click", target: "(\(Int(x)), \(Int(y)))", outcome: .blocked, detail: reason)
            return .error(reason)
        }
        let button: String
        if let rawButton = arguments["button"] {
            guard let value = rawButton as? String,
                  ["left", "right", "middle", "double", "triple"].contains(value) else {
                return .error("Invalid button for gui.click (expected 'left', 'right', 'middle', 'double', or 'triple').")
            }
            button = value
        } else {
            button = "left"
        }
        let autoClickThrough: Bool
        if let rawAuto = arguments["auto_click_through"] {
            guard let flag = booleanArgument(rawAuto) else {
                return .error("Invalid auto_click_through flag for gui.click.")
            }
            autoClickThrough = flag
        } else {
            autoClickThrough = false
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
        let targetIsRemoteSSH = (routing == .dispatchToRemoteSSH)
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
                return .error("\(RemoteTargetErrorCode.coordinatesOutOfBounds.rawValue): Target coordinates (\(Int(x)), \(Int(y))) are outside the virtual display bounds.")
            }
            authPoint = mappedPoint
        } else {
            if !targetIsAgentVM && !targetIsRemoteSSH {
                guard DarwinScreenAndGUIDriver.isPointWithinDisplayBounds(x: x, y: y) else {
                    await record(transport: transport, operation: "gui.click", target: "(\(Int(x)), \(Int(y)))", outcome: .blocked, detail: "Coordinates outside active display bounds.")
                    return .error("\(RemoteTargetErrorCode.coordinatesOutOfBounds.rawValue): Target coordinates (\(Int(x)), \(Int(y))) are outside active display bounds.")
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
            checkAntiSelfApproval: true,
            destructiveReason: nil,
            isAgentVM: targetIsAgentVM,
            isRemoteSSH: targetIsRemoteSSH,
            isVirtualDisplay: targetIsVirtualDisplay,
            transport: transport
        ) {
            return .error(denial)
        }

        if targetIsRemoteSSH {
            return await dispatchGUIClickToRemoteSSH(
                x: x,
                y: y,
                button: button,
                modifiers: modifiers,
                summary: summary,
                stepID: stepID,
                transport: transport
            )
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

        let priorFrontPID = await MainActor.run { NSWorkspace.shared.frontmostApplication?.processIdentifier }
        let patchDisplayID: CGDirectDisplayID? = targetIsVirtualDisplay
            ? await MainActor.run { virtualDisplayManager?.virtualDisplayID }
            : CGMainDisplayID()
        let boundWinID = await MainActor.run { BackgroundAppSessionManager.shared.boundApp?.windowID }
        let beforePatch = await DarwinScreenAndGUIDriver.captureActionPatch(
            displayID: patchDisplayID,
            logicalLocalPoint: localPoint,
            boundWindowID: boundWinID
        )

        var clickExtra: [String: Any] = ["button": button, "modifiers": modifiers]
        if let coordinateWarning { clickExtra["coordinate_warning"] = coordinateWarning }
        if let captureID { clickExtra["capture_id"] = captureID }

        if targetIsVirtualDisplay {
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
            let afterPID = await MainActor.run {
                virtualDisplayManager?.frontmostWindowOnVirtualDisplay()?.pid ?? NSWorkspace.shared.frontmostApplication?.processIdentifier
            }
            let afterPatch = await DarwinScreenAndGUIDriver.captureActionPatch(displayID: vDisplayID, logicalLocalPoint: localPoint, boundWindowID: nil)
            let feedback = await buildGUIActionFeedback(
                targetPID: afterPID,
                windowActivated: (afterPID != nil && afterPID != priorFrontPID),
                beforePatch: beforePatch,
                afterPatch: afterPatch,
                isTyping: false
            )
            feedback.mergeInto(&clickExtra)
            let focusedLabel = await sanitizedFocusedAppLabel(at: authPoint, fallback: nil)
            await recordReticleAndFlightFrame(localPoint: localPoint, logicalSize: vBounds.size, sourceLabel: "VIRTUAL DISPLAY", actionLabel: summary, stepID: stepID, snapshotImage: liveImg)
            await record(transport: transport, operation: "gui.click", target: "VirtualDisplay (\(Int(x)), \(Int(y)))", outcome: .succeeded, detail: "Performed zero-interruption \(button) click on Virtual Display\(modSuffix).")
            return .ok(structuredGUIActionJSON(
                action: "gui.click",
                x: x,
                y: y,
                extra: clickExtra,
                executionTarget: "virtual_display",
                displayID: Int(vDisplayID),
                logicalWidth: Int(vBounds.width),
                logicalHeight: Int(vBounds.height),
                focusedApp: focusedLabel
            ))
        }

        if let boundTarget = await MainActor.run(body: { BackgroundAppSessionManager.shared.boundApp }) {
            let failure = await MainActor.run {
                BackgroundAppSessionManager.shared.performBoundClick(
                    windowLocalX: x,
                    windowLocalY: y,
                    button: button,
                    modifiers: modifiers
                )
            }
            if let failure {
                await record(transport: transport, operation: "gui.click", target: "\(boundTarget.displayName) (\(Int(x)), \(Int(y)))", outcome: .failed, detail: failure)
                return .error(failure)
            }
            let (boundImg, boundSize) = await MainActor.run {
                (BackgroundAppSessionManager.shared.liveBoundWindowImage, BackgroundAppSessionManager.shared.liveBoundWindowSize)
            }
            let afterPatch = await DarwinScreenAndGUIDriver.captureActionPatch(displayID: nil, logicalLocalPoint: localPoint, boundWindowID: boundTarget.windowID)
            let feedback = await buildGUIActionFeedback(
                targetPID: boundTarget.pid,
                windowActivated: false,
                beforePatch: beforePatch,
                afterPatch: afterPatch,
                isTyping: false
            )
            feedback.mergeInto(&clickExtra)
            await recordReticleAndFlightFrame(localPoint: localPoint, logicalSize: boundSize, sourceLabel: "BACKGROUND · \(boundTarget.displayName.uppercased())", actionLabel: summary, stepID: stepID, snapshotImage: boundImg)
            await record(transport: transport, operation: "gui.click", target: "\(boundTarget.displayName) (\(Int(x)), \(Int(y)))", outcome: .succeeded, detail: "Performed zero-interruption background \(button) click in \(boundTarget.displayName)\(modSuffix).")
            return .ok(structuredGUIActionJSON(
                action: "gui.click",
                x: x,
                y: y,
                extra: clickExtra,
                executionTarget: "local_background_app",
                displayID: Int(CGMainDisplayID()),
                logicalWidth: Int(boundSize.width),
                logicalHeight: Int(boundSize.height),
                focusedApp: boundTarget.displayName
            ))
        }

        if let failure = DarwinScreenAndGUIDriver.performClick(x: x, y: y, button: button, modifiers: modifiers) {
            await record(transport: transport, operation: "gui.click", target: "(\(Int(x)), \(Int(y)))", outcome: .failed, detail: failure)
            return .error(failure)
        }
        var midFrontPID = await MainActor.run { NSWorkspace.shared.frontmostApplication?.processIdentifier }
        var windowActivated = (midFrontPID != nil && midFrontPID != priorFrontPID && midFrontPID != ProcessInfo.processInfo.processIdentifier)
        if autoClickThrough && windowActivated {
            try? await Task.sleep(nanoseconds: 80_000_000)
            _ = DarwinScreenAndGUIDriver.performClick(x: x, y: y, button: button, modifiers: modifiers)
            midFrontPID = await MainActor.run { NSWorkspace.shared.frontmostApplication?.processIdentifier }
            windowActivated = true
        }
        let afterPatch = await DarwinScreenAndGUIDriver.captureActionPatch(displayID: CGMainDisplayID(), logicalLocalPoint: localPoint, boundWindowID: nil)
        let feedback = await buildGUIActionFeedback(
            targetPID: midFrontPID,
            windowActivated: windowActivated,
            beforePatch: beforePatch,
            afterPatch: afterPatch,
            isTyping: false
        )
        feedback.mergeInto(&clickExtra)

        let (hostSize, hostDisplayID) = await MainActor.run {
            (NSScreen.main?.frame.size ?? CGSize(width: 1920, height: 1080), CGMainDisplayID())
        }
        let hostFocused = await sanitizedFocusedAppLabel(at: authPoint, fallback: nil)
        await MainActor.run {
            hudController?.showActionIndicator(at: authPoint, summary: summary)
        }
        await recordReticleAndFlightFrame(localPoint: localPoint, logicalSize: hostSize, sourceLabel: "LOCAL MAC", actionLabel: summary, stepID: stepID, snapshotImage: nil)
        await record(transport: transport, operation: "gui.click", target: "(\(Int(x)), \(Int(y)))", outcome: .succeeded, detail: "Performed \(button) click\(modSuffix).")
        return .ok(structuredGUIActionJSON(
            action: "gui.click",
            x: x,
            y: y,
            extra: clickExtra,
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
              let text = boundedString(arguments["text"], max: CanonicalMCPRequestAdmission.maximumGUITypeLength) else {
            await record(transport: transport, operation: "gui.type", target: "-", outcome: .blocked, detail: "Invalid gui.type text.")
            return .error("Invalid gui.type arguments: non-empty text (max 65,536 chars) is required.")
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
        let targetIsRemoteSSH = (routing == .dispatchToRemoteSSH)
        let targetIsVirtualDisplay = (routing == .dispatchToVirtualDisplay)

        let summary = "gui.type (\(text.count) chars\(pressEnter ? " + Enter" : ""))"
        if let denial = await authorizeGUIAction(
            operationID: operationID,
            operationName: "gui.type",
            actionSummary: summary,
            point: nil,
            checkAntiSelfApproval: true,
            destructiveReason: nil,
            isAgentVM: targetIsAgentVM,
            isRemoteSSH: targetIsRemoteSSH,
            isVirtualDisplay: targetIsVirtualDisplay,
            transport: transport
        ) {
            return .error(denial)
        }

        if targetIsRemoteSSH {
            return await dispatchSimpleGUIActionToRemoteSSH(
                method: "gui.type",
                operation: "gui.type",
                targetSummary: "Remote SSH",
                arguments: [
                    "text": .string(text),
                    "press_enter": .bool(pressEnter)
                ],
                successText: "Typed \(text.count) character(s) on Remote SSH target.",
                summary: "SSH \(summary)",
                transport: transport
            )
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

        var extra: [String: Any] = ["typed_chars": text.count, "press_enter": pressEnter]
        if targetIsVirtualDisplay {
            let failure = await MainActor.run {
                virtualDisplayManager?.performBackgroundTypeOnVirtualDisplay(text: text, pressEnter: pressEnter)
            }
            if let failure {
                await record(transport: transport, operation: "gui.type", target: "VirtualDisplay", outcome: .failed, detail: failure)
                return .error(failure)
            }
            let targetPID = await MainActor.run { virtualDisplayManager?.frontmostWindowOnVirtualDisplay()?.pid }
            let feedback = await buildGUIActionFeedback(targetPID: targetPID, windowActivated: false, beforePatch: nil, afterPatch: nil, isTyping: true)
            feedback.mergeInto(&extra)
            let (vBounds, vDisplayID) = await MainActor.run {
                (virtualDisplayManager?.virtualBounds ?? CGRect(x: 0, y: 0, width: 1920, height: 1080), virtualDisplayManager?.virtualDisplayID ?? CGMainDisplayID())
            }
            await record(transport: transport, operation: "gui.type", target: "VirtualDisplay", outcome: .succeeded, detail: "Typed \(text.count) character(s) in background on Virtual Display.")
            return .ok(structuredGUIActionJSON(action: "gui.type", x: 0, y: 0, extra: extra, executionTarget: "virtual_display", displayID: Int(vDisplayID), logicalWidth: Int(vBounds.width), logicalHeight: Int(vBounds.height), focusedApp: "virtual_display"))
        }

        if let boundTarget = await MainActor.run(body: { BackgroundAppSessionManager.shared.boundApp }) {
            let failure = await MainActor.run {
                BackgroundAppSessionManager.shared.performBoundType(text: text, pressEnter: pressEnter)
            }
            if let failure {
                await record(transport: transport, operation: "gui.type", target: boundTarget.displayName, outcome: .failed, detail: failure)
                return .error(failure)
            }
            let boundSize = await MainActor.run { BackgroundAppSessionManager.shared.liveBoundWindowSize }
            let feedback = await buildGUIActionFeedback(targetPID: boundTarget.pid, windowActivated: false, beforePatch: nil, afterPatch: nil, isTyping: true)
            feedback.mergeInto(&extra)
            await record(transport: transport, operation: "gui.type", target: boundTarget.displayName, outcome: .succeeded, detail: "Typed \(text.count) character(s) in background in \(boundTarget.displayName).")
            return .ok(structuredGUIActionJSON(action: "gui.type", x: 0, y: 0, extra: extra, executionTarget: "local_background_app", displayID: Int(CGMainDisplayID()), logicalWidth: Int(boundSize.width), logicalHeight: Int(boundSize.height), focusedApp: boundTarget.displayName))
        }

        if let failure = await MainActor.run(body: { DarwinScreenAndGUIDriver.performType(text: text, pressEnter: pressEnter) }) {
            await record(transport: transport, operation: "gui.type", target: "frontmost app", outcome: .failed, detail: failure)
            return .error(failure)
        }
        let frontPID = await MainActor.run { NSWorkspace.shared.frontmostApplication?.processIdentifier }
        let feedback = await buildGUIActionFeedback(targetPID: frontPID, windowActivated: false, beforePatch: nil, afterPatch: nil, isTyping: true)
        feedback.mergeInto(&extra)
        let (hostSize, hostDisplayID) = await MainActor.run {
            hudController?.showActionIndicator(at: nil, summary: summary)
            return (NSScreen.main?.frame.size ?? CGSize(width: 1920, height: 1080), CGMainDisplayID())
        }
        let hostFocused = await sanitizedFocusedAppLabel(at: nil, fallback: nil)
        // Never log typed text contents in LocalActivityLog.
        await record(transport: transport, operation: "gui.type", target: "frontmost app", outcome: .succeeded, detail: "Typed \(text.count) characters\(pressEnter ? " + Return" : "").")
        return .ok(structuredGUIActionJSON(action: "gui.type", x: 0, y: 0, extra: extra, executionTarget: "host_mac", displayID: Int(hostDisplayID), logicalWidth: Int(hostSize.width), logicalHeight: Int(hostSize.height), focusedApp: hostFocused))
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
        let targetIsRemoteSSH = (routing == .dispatchToRemoteSSH)
        let targetIsVirtualDisplay = (routing == .dispatchToVirtualDisplay)

        let normalizedCombo = keys.map(GUIDestructiveShortcutClassifier.normalizeKey).joined(separator: "+")
        let destructiveReason = GUIDestructiveShortcutClassifier.destructiveReason(for: keys)
        let summary = "gui.hotkey [\(normalizedCombo)]"

        if let denial = await authorizeGUIAction(
            operationID: operationID,
            operationName: "gui.hotkey",
            actionSummary: summary,
            point: nil,
            checkAntiSelfApproval: true,
            destructiveReason: destructiveReason,
            isAgentVM: targetIsAgentVM,
            isRemoteSSH: targetIsRemoteSSH,
            isVirtualDisplay: targetIsVirtualDisplay,
            transport: transport
        ) {
            return .error(denial)
        }

        if targetIsRemoteSSH {
            return await dispatchSimpleGUIActionToRemoteSSH(
                method: "gui.hotkey",
                operation: "gui.hotkey",
                targetSummary: "Remote SSH [\(normalizedCombo)]",
                arguments: ["keys": .array(keys.map(AgentVMJSONValue.string))],
                successText: "Pressed hotkey [\(normalizedCombo)] on Remote SSH target.",
                summary: "SSH \(summary)",
                transport: transport
            )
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

        var hotkeyExtra: [String: Any] = ["keys": normalizedCombo]
        if targetIsVirtualDisplay {
            let failure = await MainActor.run {
                virtualDisplayManager?.performBackgroundHotkeyOnVirtualDisplay(keys: keys)
            }
            if let failure {
                await record(transport: transport, operation: "gui.hotkey", target: "VirtualDisplay [\(normalizedCombo)]", outcome: .failed, detail: failure)
                return .error(failure)
            }
            let targetPID = await MainActor.run { virtualDisplayManager?.frontmostWindowOnVirtualDisplay()?.pid }
            let feedback = await buildGUIActionFeedback(targetPID: targetPID, windowActivated: false, beforePatch: nil, afterPatch: nil, isTyping: false)
            feedback.mergeInto(&hotkeyExtra)
            let (vBounds, vDisplayID) = await MainActor.run {
                (virtualDisplayManager?.virtualBounds ?? CGRect(x: 0, y: 0, width: 1920, height: 1080), virtualDisplayManager?.virtualDisplayID ?? CGMainDisplayID())
            }
            await record(transport: transport, operation: "gui.hotkey", target: "VirtualDisplay [\(normalizedCombo)]", outcome: .succeeded, detail: "Sent background hotkey [\(normalizedCombo)] on Virtual Display.")
            return .ok(structuredGUIActionJSON(action: "gui.hotkey", x: 0, y: 0, extra: hotkeyExtra, executionTarget: "virtual_display", displayID: Int(vDisplayID), logicalWidth: Int(vBounds.width), logicalHeight: Int(vBounds.height), focusedApp: "virtual_display"))
        }

        if let boundTarget = await MainActor.run(body: { BackgroundAppSessionManager.shared.boundApp }) {
            let failure = await MainActor.run {
                BackgroundAppSessionManager.shared.performBoundHotkey(keys: keys)
            }
            if let failure {
                await record(transport: transport, operation: "gui.hotkey", target: "\(boundTarget.displayName) [\(normalizedCombo)]", outcome: .failed, detail: failure)
                return .error(failure)
            }
            let boundSize = await MainActor.run { BackgroundAppSessionManager.shared.liveBoundWindowSize }
            let feedback = await buildGUIActionFeedback(targetPID: boundTarget.pid, windowActivated: false, beforePatch: nil, afterPatch: nil, isTyping: false)
            feedback.mergeInto(&hotkeyExtra)
            await record(transport: transport, operation: "gui.hotkey", target: "\(boundTarget.displayName) [\(normalizedCombo)]", outcome: .succeeded, detail: "Sent background hotkey [\(normalizedCombo)] in \(boundTarget.displayName).")
            return .ok(structuredGUIActionJSON(action: "gui.hotkey", x: 0, y: 0, extra: hotkeyExtra, executionTarget: "local_background_app", displayID: Int(CGMainDisplayID()), logicalWidth: Int(boundSize.width), logicalHeight: Int(boundSize.height), focusedApp: boundTarget.displayName))
        }

        if let failure = DarwinScreenAndGUIDriver.performHotkey(keys: keys) {
            await record(transport: transport, operation: "gui.hotkey", target: normalizedCombo, outcome: .failed, detail: failure)
            return .error(failure)
        }
        let frontPID = await MainActor.run { NSWorkspace.shared.frontmostApplication?.processIdentifier }
        let feedback = await buildGUIActionFeedback(targetPID: frontPID, windowActivated: false, beforePatch: nil, afterPatch: nil, isTyping: false)
        feedback.mergeInto(&hotkeyExtra)
        let (hostSize, hostDisplayID) = await MainActor.run {
            hudController?.showActionIndicator(at: nil, summary: summary)
            return (NSScreen.main?.frame.size ?? CGSize(width: 1920, height: 1080), CGMainDisplayID())
        }
        let hostFocused = await sanitizedFocusedAppLabel(at: nil, fallback: nil)
        await record(transport: transport, operation: "gui.hotkey", target: normalizedCombo, outcome: .succeeded, detail: "Sent hotkey [\(normalizedCombo)].")
        return .ok(structuredGUIActionJSON(action: "gui.hotkey", x: 0, y: 0, extra: hotkeyExtra, executionTarget: "host_mac", displayID: Int(hostDisplayID), logicalWidth: Int(hostSize.width), logicalHeight: Int(hostSize.height), focusedApp: hostFocused))
    }

    private func handleGUIDrag(
        operationID: String,
        stepID: UUID? = nil,
        arguments: [String: Any],
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        guard Set(arguments.keys).isSubset(of: Set(["start_x", "start_y", "end_x", "end_y", "points", "interpolation", "button", "duration_ms", "display_generation", "coordinate_space", "capture_id"])) else {
            await record(transport: transport, operation: "gui.drag", target: "-", outcome: .blocked, detail: "Unexpected gui.drag arguments.")
            return .error("Invalid gui.drag arguments.")
        }
        let rawWaypoints: [GUIWaypoint]
        if let rawPoints = arguments["points"] {
            guard let list = rawPoints as? [[String: Any]], list.count >= 2, list.count <= 64 else {
                return .error("Invalid points array for gui.drag (expected 2...64 {x, y} objects).")
            }
            var parsed: [GUIWaypoint] = []
            for item in list {
                guard Set(item.keys) == Set(["x", "y"]),
                      let px = coordinateArgument(item["x"]),
                      let py = coordinateArgument(item["y"]) else {
                    return .error("Invalid waypoint in gui.drag points array.")
                }
                parsed.append(GUIWaypoint(x: px, y: py))
            }
            rawWaypoints = parsed
        } else if let rawStartX = coordinateArgument(arguments["start_x"]),
                  let rawStartY = coordinateArgument(arguments["start_y"]),
                  let rawEndX = coordinateArgument(arguments["end_x"]),
                  let rawEndY = coordinateArgument(arguments["end_y"]) {
            rawWaypoints = [GUIWaypoint(x: rawStartX, y: rawStartY), GUIWaypoint(x: rawEndX, y: rawEndY)]
        } else {
            await record(transport: transport, operation: "gui.drag", target: "-", outcome: .blocked, detail: "Invalid gui.drag coordinates.")
            return .error("Invalid gui.drag arguments: either points ([{x, y}]) or start_x/start_y/end_x/end_y are required.")
        }

        let interpolation: String
        if let rawInterp = arguments["interpolation"] {
            guard let value = rawInterp as? String, value == "linear" || value == "smooth" else {
                return .error("Invalid interpolation for gui.drag (expected 'linear' or 'smooth').")
            }
            interpolation = value
        } else {
            interpolation = "linear"
        }

        let coordinateSpace: String
        if let rawSpace = arguments["coordinate_space"] {
            guard let space = rawSpace as? String,
                  space == "logical" || space == "image" || space == "normalized_1000" else {
                return .error("Invalid coordinate_space for gui.drag (expected 'logical', 'image', or 'normalized_1000').")
            }
            coordinateSpace = space
        } else {
            coordinateSpace = "logical"
        }
        let captureID: String?
        if let rawCap = arguments["capture_id"] {
            guard let value = boundedString(rawCap, max: 64) else {
                return .error("Invalid capture_id for gui.drag.")
            }
            captureID = value.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            captureID = nil
        }

        var resolvedWaypoints: [GUIWaypoint] = []
        var pinnedCapGen: UInt64?
        var coordinateWarning: String?
        for rawWp in rawWaypoints {
            switch resolveCoordinatesWithCapture(rawX: rawWp.x, rawY: rawWp.y, coordinateSpace: coordinateSpace, captureID: captureID) {
            case let .resolved(rx, ry, pGen, warn):
                resolvedWaypoints.append(GUIWaypoint(x: rx, y: ry))
                if pinnedCapGen == nil { pinnedCapGen = pGen }
                if coordinateWarning == nil { coordinateWarning = warn }
            case let .invalidCaptureID(errMsg):
                await record(transport: transport, operation: "gui.drag", target: "-", outcome: .blocked, detail: errMsg)
                return .error(errMsg)
            }
        }
        let sx = resolvedWaypoints[0].x
        let sy = resolvedWaypoints[0].y
        let ex = resolvedWaypoints[resolvedWaypoints.count - 1].x
        let ey = resolvedWaypoints[resolvedWaypoints.count - 1].y

        let suppliedDisplayGen: UInt64?
        if let rawGen = arguments["display_generation"] {
            guard let parsed = integerArgument(rawGen, min: 1, max: Int.max) else {
                return .error("Invalid display_generation for gui.drag.")
            }
            suppliedDisplayGen = UInt64(parsed)
        } else {
            suppliedDisplayGen = nil
        }
        let expectedDisplayGen = suppliedDisplayGen ?? pinnedCapGen ?? lastScreenCaptureDimensions?.displayGeneration
        for wp in resolvedWaypoints {
            if case let .failClosed(_, _, _, reason) = authority.validateDisplayCoordinates(
                x: wp.x,
                y: wp.y,
                expectedDisplayGeneration: expectedDisplayGen
            ) {
                await record(transport: transport, operation: "gui.drag", target: "(\(Int(wp.x)), \(Int(wp.y)))", outcome: .blocked, detail: reason)
                return .error(reason)
            }
        }
        let button: String
        if let rawButton = arguments["button"] {
            guard let value = rawButton as? String, value == "left" || value == "right" else {
                return .error("Invalid button for gui.drag (expected 'left' or 'right').")
            }
            button = value
        } else {
            button = "left"
        }
        let durationMs: Int
        if let rawDuration = arguments["duration_ms"] {
            guard let parsed = integerArgument(rawDuration, min: 50, max: 3_000) else {
                return .error("Invalid duration_ms for gui.drag (50...3000).")
            }
            durationMs = parsed
        } else {
            durationMs = 300
        }

        let routing = await evaluateRouting(for: .guiDrag)
        if case let .failClosed(reason) = routing {
            await record(transport: transport, operation: "gui.drag", target: "(\(Int(sx)), \(Int(sy))) -> (\(Int(ex)), \(Int(ey)))", outcome: .blocked, detail: reason)
            return .error(reason)
        }
        let targetIsAgentVM = (routing == .dispatchToGuestVM)
        let targetIsRemoteSSH = (routing == .dispatchToRemoteSSH)
        let targetIsVirtualDisplay = (routing == .dispatchToVirtualDisplay)

        var authWaypoints: [CGPoint] = []
        if targetIsVirtualDisplay {
            let mappedList = await MainActor.run { () -> [CGPoint]? in
                guard let vdm = virtualDisplayManager else { return nil }
                var pts: [CGPoint] = []
                for wp in resolvedWaypoints {
                    guard vdm.isLocalPointWithinVirtualBounds(x: wp.x, y: wp.y),
                          let g = vdm.globalQuartzPoint(localX: wp.x, localY: wp.y) else {
                        return nil
                    }
                    pts.append(g)
                }
                return pts
            }
            guard let mappedList else {
                await record(transport: transport, operation: "gui.drag", target: "(\(Int(sx)), \(Int(sy))) -> (\(Int(ex)), \(Int(ey)))", outcome: .blocked, detail: "Drag coordinates outside virtual display bounds.")
                return .error("\(RemoteTargetErrorCode.coordinatesOutOfBounds.rawValue): Target drag coordinates are outside virtual display bounds.")
            }
            authWaypoints = mappedList
        } else {
            if !targetIsAgentVM && !targetIsRemoteSSH {
                for wp in resolvedWaypoints {
                    guard DarwinScreenAndGUIDriver.isPointWithinDisplayBounds(x: wp.x, y: wp.y) else {
                        await record(transport: transport, operation: "gui.drag", target: "(\(Int(wp.x)), \(Int(wp.y)))", outcome: .blocked, detail: "Drag coordinates outside active display bounds.")
                        return .error("\(RemoteTargetErrorCode.coordinatesOutOfBounds.rawValue): Target drag coordinates are outside active display bounds.")
                    }
                }
            }
            authWaypoints = resolvedWaypoints.map(\.cgPoint)
        }
        let authStartPoint = authWaypoints[0]
        let authEndPoint = authWaypoints[authWaypoints.count - 1]

        let summary = "gui.drag \(button) (\(Int(sx)), \(Int(sy))) -> (\(Int(ex)), \(Int(ey))) [\(resolvedWaypoints.count)pts, \(interpolation)]"
        if let denial = await authorizeGUIAction(
            operationID: operationID,
            operationName: "gui.drag",
            actionSummary: summary,
            point: authStartPoint,
            checkAntiSelfApproval: true,
            destructiveReason: nil,
            isAgentVM: targetIsAgentVM,
            isRemoteSSH: targetIsRemoteSSH,
            isVirtualDisplay: targetIsVirtualDisplay,
            transport: transport
        ) {
            return .error(denial)
        }
        if !targetIsAgentVM && !targetIsRemoteSSH && authEndPoint != authStartPoint {
            let endInspect = await inspectTargetWindow(point: authEndPoint, sensitivePolicy: await MainActor.run { guiPolicyStore.currentSensitivePolicy() })
            if let hardBlock = endInspect.antiSelfApprovalBlockReason {
                await record(transport: transport, operation: "gui.drag", target: "(\(Int(ex)), \(Int(ey)))", outcome: .blocked, detail: hardBlock)
                return .error("Blocked (Anti-Self-Approval): \(hardBlock)")
            }
        }

        let localEndPoint = CGPoint(x: ex, y: ey)
        let vmPointsValue: AgentVMJSONValue = .array(resolvedWaypoints.map {
            .object(["x": .double($0.x), "y": .double($0.y)])
        })
        if targetIsRemoteSSH {
            return await dispatchGUIDragToRemoteSSH(
                startX: sx, startY: sy, endX: ex, endY: ey,
                points: resolvedWaypoints, interpolation: interpolation,
                button: button, durationMs: durationMs,
                summary: summary, stepID: stepID, transport: transport
            )
        }

        if targetIsAgentVM {
            let response = await dispatchSimpleGUIActionToAgentVM(
                method: "gui.drag",
                operation: "gui.drag",
                targetSummary: "VM (\(Int(sx)), \(Int(sy))) -> (\(Int(ex)), \(Int(ey)))",
                arguments: [
                    "start_x": .double(sx),
                    "start_y": .double(sy),
                    "end_x": .double(ex),
                    "end_y": .double(ey),
                    "points": vmPointsValue,
                    "interpolation": .string(interpolation),
                    "button": .string(button),
                    "duration_ms": .int(durationMs)
                ],
                successText: "Dragged (\(Int(sx)), \(Int(sy))) -> (\(Int(ex)), \(Int(ey))) [\(button)] inside Agent VM.",
                summary: "VM \(summary)",
                transport: transport
            )
            if response.status == "ok" {
                let vmSize = lastAgentVMLogicalSize
                await recordReticleAndFlightFrame(localPoint: localEndPoint, logicalSize: vmSize, sourceLabel: "AGENT VM", actionLabel: summary, stepID: stepID, snapshotImage: nil)
                return .ok(structuredGUIActionJSON(
                    action: "gui.drag",
                    x: ex,
                    y: ey,
                    extra: ["start_x": sx, "start_y": sy, "end_x": ex, "end_y": ey, "waypoint_count": resolvedWaypoints.count, "interpolation": interpolation, "button": button, "duration_ms": durationMs],
                    executionTarget: "agent_vm",
                    displayID: 1,
                    logicalWidth: Int(vmSize.width),
                    logicalHeight: Int(vmSize.height),
                    focusedApp: "agent-vm"
                ))
            }
            return response
        }

        let priorFrontPID = await MainActor.run { NSWorkspace.shared.frontmostApplication?.processIdentifier }
        let patchDisplayID: CGDirectDisplayID? = targetIsVirtualDisplay
            ? await MainActor.run { virtualDisplayManager?.virtualDisplayID }
            : CGMainDisplayID()
        let boundWinID = await MainActor.run { BackgroundAppSessionManager.shared.boundApp?.windowID }
        let beforePatch = await DarwinScreenAndGUIDriver.captureActionPatch(displayID: patchDisplayID, logicalLocalPoint: localEndPoint, boundWindowID: boundWinID)

        var dragExtra: [String: Any] = [
            "start_x": sx, "start_y": sy, "end_x": ex, "end_y": ey,
            "waypoint_count": resolvedWaypoints.count, "interpolation": interpolation,
            "button": button, "duration_ms": durationMs
        ]
        if let coordinateWarning { dragExtra["coordinate_warning"] = coordinateWarning }
        if let captureID { dragExtra["capture_id"] = captureID }

        if targetIsVirtualDisplay {
            let failure = await MainActor.run {
                virtualDisplayManager?.performDragPolylineWithCursorSnapBack(
                    localPoints: resolvedWaypoints,
                    button: button,
                    durationMs: durationMs,
                    interpolation: interpolation
                )
            }
            if let failure {
                await record(transport: transport, operation: "gui.drag", target: "VirtualDisplay (\(Int(sx)), \(Int(sy))) -> (\(Int(ex)), \(Int(ey)))", outcome: .failed, detail: failure)
                return .error(failure)
            }
            let (liveImg, vBounds, vDisplayID) = await MainActor.run {
                (
                    virtualDisplayManager?.liveFrameImage,
                    virtualDisplayManager?.virtualBounds ?? CGRect(x: 0, y: 0, width: 1920, height: 1080),
                    virtualDisplayManager?.virtualDisplayID ?? CGMainDisplayID()
                )
            }
            let afterPID = await MainActor.run { virtualDisplayManager?.frontmostWindowOnVirtualDisplay()?.pid }
            let afterPatch = await DarwinScreenAndGUIDriver.captureActionPatch(displayID: vDisplayID, logicalLocalPoint: localEndPoint, boundWindowID: nil)
            let feedback = await buildGUIActionFeedback(targetPID: afterPID, windowActivated: (afterPID != nil && afterPID != priorFrontPID), beforePatch: beforePatch, afterPatch: afterPatch, isTyping: false)
            feedback.mergeInto(&dragExtra)
            let focusedLabel = await sanitizedFocusedAppLabel(at: authStartPoint, fallback: nil)
            await recordReticleAndFlightFrame(localPoint: localEndPoint, logicalSize: vBounds.size, sourceLabel: "VIRTUAL DISPLAY", actionLabel: summary, stepID: stepID, snapshotImage: liveImg)
            await record(transport: transport, operation: "gui.drag", target: "VirtualDisplay (\(Int(sx)), \(Int(sy))) -> (\(Int(ex)), \(Int(ey)))", outcome: .succeeded, detail: "Dragged in background on Virtual Display.")
            return .ok(structuredGUIActionJSON(
                action: "gui.drag",
                x: ex,
                y: ey,
                extra: dragExtra,
                executionTarget: "virtual_display",
                displayID: Int(vDisplayID),
                logicalWidth: Int(vBounds.width),
                logicalHeight: Int(vBounds.height),
                focusedApp: focusedLabel
            ))
        }

        if let boundTarget = await MainActor.run(body: { BackgroundAppSessionManager.shared.boundApp }) {
            let failure = await MainActor.run {
                BackgroundAppSessionManager.shared.performBoundDragPolyline(
                    windowLocalPoints: resolvedWaypoints,
                    button: button,
                    durationMs: durationMs,
                    interpolation: interpolation
                )
            }
            if let failure {
                await record(transport: transport, operation: "gui.drag", target: "\(boundTarget.displayName)", outcome: .failed, detail: failure)
                return .error(failure)
            }
            let (boundImg, boundSize) = await MainActor.run {
                (BackgroundAppSessionManager.shared.liveBoundWindowImage, BackgroundAppSessionManager.shared.liveBoundWindowSize)
            }
            let afterPatch = await DarwinScreenAndGUIDriver.captureActionPatch(displayID: nil, logicalLocalPoint: localEndPoint, boundWindowID: boundTarget.windowID)
            let feedback = await buildGUIActionFeedback(targetPID: boundTarget.pid, windowActivated: false, beforePatch: beforePatch, afterPatch: afterPatch, isTyping: false)
            feedback.mergeInto(&dragExtra)
            await recordReticleAndFlightFrame(localPoint: localEndPoint, logicalSize: boundSize, sourceLabel: "BACKGROUND · \(boundTarget.displayName.uppercased())", actionLabel: summary, stepID: stepID, snapshotImage: boundImg)
            await record(transport: transport, operation: "gui.drag", target: "\(boundTarget.displayName)", outcome: .succeeded, detail: "Dragged in background in \(boundTarget.displayName).")
            return .ok(structuredGUIActionJSON(
                action: "gui.drag",
                x: ex,
                y: ey,
                extra: dragExtra,
                executionTarget: "local_background_app",
                displayID: Int(CGMainDisplayID()),
                logicalWidth: Int(boundSize.width),
                logicalHeight: Int(boundSize.height),
                focusedApp: boundTarget.displayName
            ))
        }

        if let failure = DarwinScreenAndGUIDriver.performDragPolyline(
            waypoints: resolvedWaypoints,
            button: button,
            durationMs: durationMs,
            interpolation: interpolation
        ) {
            await record(transport: transport, operation: "gui.drag", target: "(\(Int(sx)), \(Int(sy))) -> (\(Int(ex)), \(Int(ey)))", outcome: .failed, detail: failure)
            return .error(failure)
        }
        let afterPID = await MainActor.run { NSWorkspace.shared.frontmostApplication?.processIdentifier }
        let afterPatch = await DarwinScreenAndGUIDriver.captureActionPatch(displayID: CGMainDisplayID(), logicalLocalPoint: localEndPoint, boundWindowID: nil)
        let feedback = await buildGUIActionFeedback(targetPID: afterPID, windowActivated: (afterPID != nil && afterPID != priorFrontPID), beforePatch: beforePatch, afterPatch: afterPatch, isTyping: false)
        feedback.mergeInto(&dragExtra)
        let (hostSize, hostDisplayID) = await MainActor.run {
            (NSScreen.main?.frame.size ?? CGSize(width: 1920, height: 1080), CGMainDisplayID())
        }
        let hostFocused = await sanitizedFocusedAppLabel(at: authStartPoint, fallback: nil)
        await MainActor.run {
            hudController?.showActionIndicator(at: authEndPoint, summary: summary)
        }
        await recordReticleAndFlightFrame(localPoint: localEndPoint, logicalSize: hostSize, sourceLabel: "LOCAL MAC", actionLabel: summary, stepID: stepID, snapshotImage: nil)
        await record(transport: transport, operation: "gui.drag", target: "(\(Int(sx)), \(Int(sy))) -> (\(Int(ex)), \(Int(ey)))", outcome: .succeeded, detail: "Dragged (\(Int(sx)), \(Int(sy))) -> (\(Int(ex)), \(Int(ey))).")
        return .ok(structuredGUIActionJSON(
            action: "gui.drag",
            x: ex,
            y: ey,
            extra: dragExtra,
            executionTarget: "host_mac",
            displayID: Int(hostDisplayID),
            logicalWidth: Int(hostSize.width),
            logicalHeight: Int(hostSize.height),
            focusedApp: hostFocused
        ))
    }

    private func handleGUIScroll(
        operationID: String,
        stepID: UUID? = nil,
        arguments: [String: Any],
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        guard Set(arguments.keys).isSubset(of: Set(["x", "y", "delta_x", "delta_y", "direction", "amount", "display_generation", "coordinate_space", "capture_id"])),
              let rawX = coordinateArgument(arguments["x"]),
              let rawY = coordinateArgument(arguments["y"]) else {
            await record(transport: transport, operation: "gui.scroll", target: "-", outcome: .blocked, detail: "Invalid gui.scroll arguments.")
            return .error("Invalid gui.scroll arguments: finite x, y and either delta_y or direction are required.")
        }
        let direction: String?
        if let rawDir = arguments["direction"] {
            guard let value = rawDir as? String, ["up", "down", "left", "right"].contains(value) else {
                return .error("Invalid direction for gui.scroll (expected 'up', 'down', 'left', or 'right').")
            }
            direction = value
        } else {
            direction = nil
        }
        let amount: Int?
        if let rawAmt = arguments["amount"] {
            guard let parsed = integerArgument(rawAmt, min: 1, max: 100) else {
                return .error("Invalid amount for gui.scroll (1...100).")
            }
            amount = parsed
        } else {
            amount = nil
        }
        let rawDeltaX: Int?
        if let rawDX = arguments["delta_x"] {
            guard let parsed = integerArgument(rawDX, min: -1_000, max: 1_000) else {
                return .error("Invalid delta_x for gui.scroll.")
            }
            rawDeltaX = parsed
        } else {
            rawDeltaX = nil
        }
        let rawDeltaY: Int?
        if let rawDY = arguments["delta_y"] {
            guard let parsed = integerArgument(rawDY, min: -1_000, max: 1_000) else {
                return .error("Invalid delta_y for gui.scroll.")
            }
            rawDeltaY = parsed
        } else {
            rawDeltaY = nil
        }
        guard let resolvedScroll = GUIScrollTranslator.resolve(direction: direction, amount: amount, deltaX: rawDeltaX, deltaY: rawDeltaY) else {
            return .error("Invalid gui.scroll arguments: provide delta_y (-1000...1000) or direction ('up'|'down'|'left'|'right').")
        }
        let deltaX = resolvedScroll.deltaX
        let deltaY = resolvedScroll.deltaY

        let coordinateSpace: String
        if let rawSpace = arguments["coordinate_space"] {
            guard let space = rawSpace as? String,
                  space == "logical" || space == "image" || space == "normalized_1000" else {
                return .error("Invalid coordinate_space for gui.scroll (expected 'logical', 'image', or 'normalized_1000').")
            }
            coordinateSpace = space
        } else {
            coordinateSpace = "logical"
        }
        let captureID: String?
        if let rawCap = arguments["capture_id"] {
            guard let value = boundedString(rawCap, max: 64) else {
                return .error("Invalid capture_id for gui.scroll.")
            }
            captureID = value.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            captureID = nil
        }
        let x: Double
        let y: Double
        let pinnedCapGen: UInt64?
        let coordinateWarning: String?
        switch resolveCoordinatesWithCapture(rawX: rawX, rawY: rawY, coordinateSpace: coordinateSpace, captureID: captureID) {
        case let .resolved(rx, ry, pGen, warn):
            x = rx; y = ry; pinnedCapGen = pGen; coordinateWarning = warn
        case let .invalidCaptureID(errMsg):
            await record(transport: transport, operation: "gui.scroll", target: "-", outcome: .blocked, detail: errMsg)
            return .error(errMsg)
        }
        let suppliedDisplayGen: UInt64?
        if let rawGen = arguments["display_generation"] {
            guard let parsed = integerArgument(rawGen, min: 1, max: Int.max) else {
                return .error("Invalid display_generation for gui.scroll.")
            }
            suppliedDisplayGen = UInt64(parsed)
        } else {
            suppliedDisplayGen = nil
        }
        let expectedDisplayGen = suppliedDisplayGen ?? pinnedCapGen ?? lastScreenCaptureDimensions?.displayGeneration
        if case let .failClosed(_, _, _, reason) = authority.validateDisplayCoordinates(
            x: x,
            y: y,
            expectedDisplayGeneration: expectedDisplayGen
        ) {
            await record(transport: transport, operation: "gui.scroll", target: "(\(Int(x)), \(Int(y)))", outcome: .blocked, detail: reason)
            return .error(reason)
        }

        let routing = await evaluateRouting(for: .guiScroll)
        if case let .failClosed(reason) = routing {
            await record(transport: transport, operation: "gui.scroll", target: "(\(Int(x)), \(Int(y)))", outcome: .blocked, detail: reason)
            return .error(reason)
        }
        let targetIsAgentVM = (routing == .dispatchToGuestVM)
        let targetIsRemoteSSH = (routing == .dispatchToRemoteSSH)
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
                return .error("\(RemoteTargetErrorCode.coordinatesOutOfBounds.rawValue): Target coordinates (\(Int(x)), \(Int(y))) are outside virtual display bounds.")
            }
            authPoint = mapped
        } else {
            if !targetIsAgentVM && !targetIsRemoteSSH {
                guard DarwinScreenAndGUIDriver.isPointWithinDisplayBounds(x: x, y: y) else {
                    await record(transport: transport, operation: "gui.scroll", target: "(\(Int(x)), \(Int(y)))", outcome: .blocked, detail: "Scroll coordinates outside active display bounds.")
                    return .error("\(RemoteTargetErrorCode.coordinatesOutOfBounds.rawValue): Target coordinates (\(Int(x)), \(Int(y))) are outside active display bounds.")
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
            checkAntiSelfApproval: true,
            destructiveReason: nil,
            isAgentVM: targetIsAgentVM,
            isRemoteSSH: targetIsRemoteSSH,
            isVirtualDisplay: targetIsVirtualDisplay,
            transport: transport
        ) {
            return .error(denial)
        }

        if targetIsRemoteSSH {
            return await dispatchGUIScrollToRemoteSSH(
                x: x,
                y: y,
                deltaX: deltaX,
                deltaY: deltaY,
                summary: summary,
                stepID: stepID,
                transport: transport
            )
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
            let focusedLabel = await sanitizedFocusedAppLabel(at: authPoint, fallback: nil)
            var scrollExtra: [String: Any] = ["delta_x": deltaX, "delta_y": deltaY]
            if let coordinateWarning { scrollExtra["coordinate_warning"] = coordinateWarning }
            if let captureID { scrollExtra["capture_id"] = captureID }
            let afterPID = await MainActor.run { virtualDisplayManager?.frontmostWindowOnVirtualDisplay()?.pid }
            let feedback = await buildGUIActionFeedback(targetPID: afterPID, windowActivated: false, beforePatch: nil, afterPatch: nil, isTyping: false)
            feedback.mergeInto(&scrollExtra)
            await recordReticleAndFlightFrame(
                localPoint: localPoint,
                logicalSize: vBounds.size,
                sourceLabel: "VIRTUAL DISPLAY",
                actionLabel: summary,
                stepID: stepID,
                snapshotImage: liveImg
            )
            await record(transport: transport, operation: "gui.scroll", target: "VirtualDisplay (\(Int(x)), \(Int(y)))", outcome: .succeeded, detail: "Scrolled dx=\(deltaX), dy=\(deltaY) in background on Virtual Display.")
            return .ok(structuredGUIActionJSON(
                action: "gui.scroll",
                x: x,
                y: y,
                extra: scrollExtra,
                executionTarget: "virtual_display",
                displayID: Int(vDisplayID),
                logicalWidth: Int(vBounds.width),
                logicalHeight: Int(vBounds.height),
                focusedApp: focusedLabel
            ))
        }

        if let boundTarget = await MainActor.run(body: { BackgroundAppSessionManager.shared.boundApp }) {
            let failure = await MainActor.run {
                BackgroundAppSessionManager.shared.performBoundScroll(
                    windowLocalX: x,
                    windowLocalY: y,
                    deltaX: deltaX,
                    deltaY: deltaY
                )
            }
            if let failure {
                await record(transport: transport, operation: "gui.scroll", target: "\(boundTarget.displayName) (\(Int(x)), \(Int(y)))", outcome: .failed, detail: failure)
                return .error(failure)
            }
            let (boundImg, boundSize) = await MainActor.run {
                (BackgroundAppSessionManager.shared.liveBoundWindowImage, BackgroundAppSessionManager.shared.liveBoundWindowSize)
            }
            var scrollExtra: [String: Any] = ["delta_x": deltaX, "delta_y": deltaY]
            if let coordinateWarning { scrollExtra["coordinate_warning"] = coordinateWarning }
            if let captureID { scrollExtra["capture_id"] = captureID }
            let feedback = await buildGUIActionFeedback(targetPID: boundTarget.pid, windowActivated: false, beforePatch: nil, afterPatch: nil, isTyping: false)
            feedback.mergeInto(&scrollExtra)
            await recordReticleAndFlightFrame(
                localPoint: localPoint,
                logicalSize: boundSize,
                sourceLabel: "BACKGROUND · \(boundTarget.displayName.uppercased())",
                actionLabel: summary,
                stepID: stepID,
                snapshotImage: boundImg
            )
            await record(transport: transport, operation: "gui.scroll", target: "\(boundTarget.displayName) (\(Int(x)), \(Int(y)))", outcome: .succeeded, detail: "Scrolled dx=\(deltaX), dy=\(deltaY) in background in \(boundTarget.displayName).")
            return .ok(structuredGUIActionJSON(
                action: "gui.scroll",
                x: x,
                y: y,
                extra: scrollExtra,
                executionTarget: "local_background_app",
                displayID: Int(CGMainDisplayID()),
                logicalWidth: Int(boundSize.width),
                logicalHeight: Int(boundSize.height),
                focusedApp: boundTarget.displayName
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
        var scrollExtra: [String: Any] = ["delta_x": deltaX, "delta_y": deltaY]
        if let coordinateWarning { scrollExtra["coordinate_warning"] = coordinateWarning }
        if let captureID { scrollExtra["capture_id"] = captureID }
        let frontPID = await MainActor.run { NSWorkspace.shared.frontmostApplication?.processIdentifier }
        let feedback = await buildGUIActionFeedback(targetPID: frontPID, windowActivated: false, beforePatch: nil, afterPatch: nil, isTyping: false)
        feedback.mergeInto(&scrollExtra)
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
            extra: scrollExtra,
            executionTarget: "host_mac",
            displayID: Int(hostDisplayID),
            logicalWidth: Int(hostSize.width),
            logicalHeight: Int(hostSize.height),
            focusedApp: hostFocused
        ))
    }

    func sanitizedFocusedAppLabel(at point: CGPoint?, fallback: String?) async -> String {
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

    func structuredGUIActionJSON(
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

    func recordReticleAndFlightFrame(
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

    func authorizeGUIAction(
        operationID: String,
        operationName: String,
        actionSummary: String,
        point: CGPoint?,
        checkAntiSelfApproval: Bool,
        destructiveReason: String?,
        isAgentVM: Bool = false,
        isRemoteSSH: Bool = false,
        isVirtualDisplay: Bool = false,
        transport: ActivityTransport
    ) async -> String? {
        let activeScope = ScopedDispatchContext.current
        let scopeID = activeScope?.scopeID ?? .defaultScope
        if let profile = activeScope?.profile {
            if operationName == "screen.capture" {
                guard profile.screenCaptureEnabled else {
                    let msg = "Screen capture is disabled for \(activeScope?.connectionID.displayName ?? "connection") → \(activeScope?.targetDisplayName ?? "target")."
                    await record(transport: transport, operation: operationName, target: activeScope?.targetDisplayName ?? "-", outcome: .denied, detail: msg)
                    return msg
                }
            } else {
                guard profile.guiInputEnabled else {
                    let msg = "GUI input automation is disabled for \(activeScope?.connectionID.displayName ?? "connection") → \(activeScope?.targetDisplayName ?? "target")."
                    await record(transport: transport, operation: operationName, target: activeScope?.targetDisplayName ?? "-", outcome: .denied, detail: msg)
                    return msg
                }
            }
        }

        let sensitivePolicy: SupervisedGUISensitiveAppPolicy
        let configuredDurationSeconds: Int
        let actionBudgetLimit: Int?
        if let profile = activeScope?.profile {
            sensitivePolicy = SupervisedGUISensitiveAppPolicy(denylistedBundleIdentifiers: profile.sensitiveAppIdentifiers)
            configuredDurationSeconds = max(0, profile.guiSessionDuration)
            actionBudgetLimit = profile.guiActionBudget > 0 ? profile.guiActionBudget : nil
        } else {
            sensitivePolicy = guiPolicyStore.currentSensitivePolicy()
            configuredDurationSeconds = guiPolicyStore.sessionDurationSeconds
            let count = guiPolicyStore.actionBudgetCount
            actionBudgetLimit = count > 0 ? count : nil
        }
        let isRemoteTarget = isAgentVM || isRemoteSSH

        let (targetBadge, targetTint) = await MainActor.run { () -> (String, String) in
            if let activeScope {
                switch activeScope.targetID.kind {
                case .localMac:
                    return ("LOCAL MAC", "amber")
                case .virtualDisplay:
                    return ("VIRTUAL DISPLAY", "cyan")
                case .agentVM:
                    return ("AGENT VM · \(activeScope.targetDisplayName)", "cyan")
                case .remoteSSH:
                    return ("REMOTE SSH · \(activeScope.targetDisplayName)", "teal")
                }
            }
            let mode = guiPolicyStore.executionTargetMode
            switch mode {
            case .hostMac:
                return ("LOCAL MAC", "amber")
            case .virtualDisplay:
                return ("VIRTUAL DISPLAY", "cyan")
            case .agentVM:
                return ("AGENT VM", "cyan")
            case .remoteSSH:
                let alias = sshConnectionManager?.selectedProfile?.alias ?? "SSH Target"
                return ("REMOTE SSH · \(alias)", "teal")
            }
        }

        let inspection: WindowInspectionResult
        var nonAllowlistedReason: String?
        var nonAllowlistedID: String?
        var nonAllowlistedName: String?

        if isRemoteTarget {
            if checkAntiSelfApproval {
                let remoteCheck = await inspectRemoteTargetWindow(
                    isRemoteSSH: isRemoteSSH,
                    point: point,
                    sensitivePolicy: sensitivePolicy
                )
                inspection = WindowInspectionResult(
                    hitTarget: nil,
                    frontmostTarget: nil,
                    antiSelfApprovalBlockReason: nil,
                    sensitiveAppReason: remoteCheck.sensitiveReason,
                    targetDescription: remoteCheck.targetDescription
                )
                nonAllowlistedReason = remoteCheck.nonAllowlistedReason
                nonAllowlistedID = remoteCheck.appIdentifier
                nonAllowlistedName = remoteCheck.appName
            } else {
                inspection = WindowInspectionResult(
                    hitTarget: nil,
                    frontmostTarget: nil,
                    antiSelfApprovalBlockReason: nil,
                    sensitiveAppReason: nil,
                    targetDescription: isRemoteSSH ? (activeScope?.targetDisplayName ?? "Remote SSH Target") : (activeScope?.targetDisplayName ?? "Agent VM")
                )
            }
        } else {
            inspection = await inspectTargetWindow(point: point, sensitivePolicy: sensitivePolicy, isVirtualDisplay: isVirtualDisplay)
            if checkAntiSelfApproval {
                if let profile = activeScope?.profile {
                    if let eff = inspection.effectiveTarget {
                        let ownBundle = Bundle.main.bundleIdentifier
                        let isSelf = (ownBundle != nil && eff.bundleIdentifier?.caseInsensitiveCompare(ownBundle!) == .orderedSame)
                        let isNonEscalatedSystem = DarwinScreenAndGUIDriver.isNonEscalatedSystemBundle(eff.bundleIdentifier)
                        if !isSelf && !isNonEscalatedSystem && !profile.isAppAllowed(identifier: eff.bundleIdentifier, name: eff.processName) {
                            let label = eff.processName ?? eff.bundleIdentifier ?? "Application"
                            nonAllowlistedReason = "Open window '\(label)' is not on the allowlist for \(activeScope?.connectionID.displayName ?? "connection") → \(activeScope?.targetDisplayName ?? "target")."
                            nonAllowlistedID = eff.bundleIdentifier ?? eff.processName
                            nonAllowlistedName = eff.processName
                        }
                    }
                } else {
                    nonAllowlistedReason = inspection.nonAllowlistedReason(
                        using: appAllowlistStore,
                        ownBundleIdentifier: Bundle.main.bundleIdentifier
                    )
                    if nonAllowlistedReason != nil, let eff = inspection.effectiveTarget {
                        nonAllowlistedID = eff.bundleIdentifier ?? eff.processName
                        nonAllowlistedName = eff.processName
                    }
                }
            }
        }

        let antiSelfHit = (!isRemoteTarget && checkAntiSelfApproval) ? inspection.antiSelfApprovalBlockReason : nil
        let sensitiveReason = checkAntiSelfApproval ? inspection.sensitiveAppReason : nil

        let uiMetadata: ApprovalChallengeUIMetadata = {
            let addAction: (@Sendable () -> Void)?
            if let idToAdd = (nonAllowlistedID ?? nonAllowlistedName),
               !idToAdd.isEmpty,
               (AppAllowlistStore.isValidBundleIdentifier(idToAdd) || AppAllowlistStore.isValidTargetAppName(idToAdd)) {
                if let activeScope {
                    let displayLabel = nonAllowlistedName ?? idToAdd
                    let overrideStore = self.scopedProfileStoreOverride
                    addAction = {
                        Task { @MainActor in
                            let store = overrideStore ?? ScopedProfileStore.shared
                            store.mutateProfile(for: activeScope.scopeID) { profile in
                                if !profile.appRules.contains(where: { $0.identifier.caseInsensitiveCompare(idToAdd) == .orderedSame }) {
                                    profile.appRules.append(ScopedAppRule(identifier: idToAdd, displayName: displayLabel, allowed: true))
                                } else {
                                    for idx in profile.appRules.indices where profile.appRules[idx].identifier.caseInsensitiveCompare(idToAdd) == .orderedSame {
                                        profile.appRules[idx].allowed = true
                                    }
                                }
                            }
                        }
                    }
                } else {
                    let store = appAllowlistStore
                    addAction = {
                        _ = store.addTargetAppIdentifier(idToAdd)
                    }
                }
            } else {
                addAction = nil
            }
            return ApprovalChallengeUIMetadata(
                executionTargetBadge: targetBadge,
                executionTargetTintKey: targetTint,
                nonAllowlistedIdentifier: nonAllowlistedID,
                nonAllowlistedAppName: nonAllowlistedName,
                addToAllowlistAction: addAction,
                connectionIDRaw: activeScope?.connectionID.rawValue,
                connectionDisplayName: activeScope?.connectionID.displayName,
                targetIDRaw: activeScope?.targetID.rawValue,
                profileScopeIDRaw: activeScope?.scopeID.rawValue
            )
        }()

        let preEffective = inspection.effectiveTarget
        let preApprovalSnapshot = ApprovedGUITargetSnapshot(
            targetIDRaw: activeScope?.targetID.rawValue ?? TargetID.localMac.rawValue,
            isRemoteTarget: isRemoteTarget,
            targetDescription: inspection.targetDescription,
            appIdentifier: isRemoteTarget ? nonAllowlistedID : preEffective?.bundleIdentifier,
            appName: isRemoteTarget ? nonAllowlistedName : preEffective?.processName,
            appPID: isRemoteTarget ? nil : preEffective?.processIdentifier,
            windowTitle: isRemoteTarget ? nil : preEffective?.windowTitle,
            frontmostBundleID: isRemoteTarget ? nil : inspection.frontmostTarget?.bundleIdentifier,
            frontmostPID: isRemoteTarget ? nil : inspection.frontmostTarget?.processIdentifier,
            wasSensitiveApp: sensitiveReason != nil
        )

        let decision = authority.evaluateGUIOperation(
            scopeID: scopeID,
            antiSelfApprovalHit: antiSelfHit,
            destructiveReason: destructiveReason,
            sensitiveAppReason: sensitiveReason,
            nonAllowlistedAppReason: nonAllowlistedReason,
            requestedDurationSeconds: configuredDurationSeconds,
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
                IsolatedInputHoldReleaser.shared.releaseAllHolds(for: scopeID)
                hudController?.syncWithAuthority(scopeID: scopeID, actionSummary: "Action budget reached (\(count)/\(limit))")
                NSApp.requestUserAttention(.criticalRequest)
            }
            await record(transport: transport, operation: operationName, target: inspection.targetDescription, outcome: .blocked, detail: message)
            return message

        case let .requireSessionApproval(durationSeconds):
            let previousApp = await MainActor.run { NSWorkspace.shared.frontmostApplication }
            let binding = ApprovalBinding.supervisedGUISession(
                durationSeconds: durationSeconds,
                triggerSummary: "\(actionSummary) on \(inspection.targetDescription)",
                requestFingerprint: sha256Hex("gui-session|\(scopeID.rawValue)|\(operationID)|\(actionSummary)")
            )
            let requirement = ApprovalRequirement.supervisedGUISession(durationSeconds: durationSeconds)
            let started = await requestAndAwaitSessionApproval(
                requestID: operationID,
                scopeID: scopeID,
                actionBudgetLimit: actionBudgetLimit,
                requirement: requirement,
                binding: binding,
                durationSeconds: durationSeconds,
                uiMetadata: uiMetadata
            )
            guard started else {
                await record(transport: transport, operation: operationName, target: inspection.targetDescription, outcome: .denied, detail: "Supervised GUI Session request was declined or expired.")
                return "Supervised GUI Session denied or expired. No GUI action was executed."
            }
            let effectiveMode = activeScope?.targetID.executionTargetMode ?? guiPolicyStore.executionTargetMode
            await MainActor.run {
                _ = projectWorkspaceManager?.ensureActiveRun(mode: effectiveMode)
            }
            if !isRemoteTarget {
                await restoreFocusAfterApproval(previousApp: previousApp)
            }
            if let abortReason = await verifyPostApprovalTarget(
                approvedSnapshot: preApprovalSnapshot,
                point: point,
                sensitivePolicy: sensitivePolicy,
                checkAntiSelfApproval: checkAntiSelfApproval,
                isRemoteTarget: isRemoteTarget,
                isRemoteSSH: isRemoteSSH,
                isVirtualDisplay: isVirtualDisplay,
                transport: transport,
                operationName: operationName
            ) {
                return abortReason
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
                binding: binding,
                uiMetadata: uiMetadata
            )
            guard approved else {
                await record(transport: transport, operation: operationName, target: inspection.targetDescription, outcome: .denied, detail: "Per-action GUI approval was declined or expired: \(reason)")
                return "GUI action denied or expired: \(reason)"
            }
            if !isRemoteTarget {
                await restoreFocusAfterApproval(previousApp: previousApp)
            }
            if let abortReason = await verifyPostApprovalTarget(
                approvedSnapshot: preApprovalSnapshot,
                point: point,
                sensitivePolicy: sensitivePolicy,
                checkAntiSelfApproval: checkAntiSelfApproval,
                isRemoteTarget: isRemoteTarget,
                isRemoteSSH: isRemoteSSH,
                isVirtualDisplay: isVirtualDisplay,
                transport: transport,
                operationName: operationName
            ) {
                return abortReason
            }
            return nil
        }
    }

    struct ApprovedGUITargetSnapshot: Equatable, Sendable {
        let targetIDRaw: String
        let isRemoteTarget: Bool
        let targetDescription: String
        let appIdentifier: String?
        let appName: String?
        let appPID: pid_t?
        let windowTitle: String?
        let frontmostBundleID: String?
        let frontmostPID: pid_t?
        let wasSensitiveApp: Bool

        static func driftReason(
            approved: ApprovedGUITargetSnapshot,
            current: ApprovedGUITargetSnapshot
        ) -> String? {
            if approved.targetIDRaw != current.targetIDRaw || approved.isRemoteTarget != current.isRemoteTarget {
                return "GUI action aborted because the execution target changed after approval (\(approved.targetIDRaw) -> \(current.targetIDRaw))."
            }
            if let approvedID = normalized(approved.appIdentifier),
               let currentID = normalized(current.appIdentifier),
               approvedID.caseInsensitiveCompare(currentID) != .orderedSame {
                return "GUI action aborted because the target application changed after approval (\(approved.appIdentifier ?? "unknown") -> \(current.appIdentifier ?? "unknown"))."
            }
            if let approvedPID = approved.appPID, approvedPID > 0,
               let currentPID = current.appPID, currentPID > 0,
               approvedPID != currentPID {
                return "GUI action aborted because the target process identity changed after approval (PID \(approvedPID) -> \(currentPID))."
            }
            if let approvedFront = normalized(approved.frontmostBundleID),
               let currentFront = normalized(current.frontmostBundleID),
               approvedFront.caseInsensitiveCompare(currentFront) != .orderedSame {
                return "GUI action aborted because the frontmost application changed after approval (\(approved.frontmostBundleID ?? "unknown") -> \(current.frontmostBundleID ?? "unknown"))."
            }
            if let approvedFrontPID = approved.frontmostPID, approvedFrontPID > 0,
               let currentFrontPID = current.frontmostPID, currentFrontPID > 0,
               approvedFrontPID != currentFrontPID {
                return "GUI action aborted because the frontmost process changed after approval (PID \(approvedFrontPID) -> \(currentFrontPID))."
            }
            if let approvedWindow = normalized(approved.windowTitle),
               let currentWindow = normalized(current.windowTitle),
               approvedWindow != currentWindow {
                return "GUI action aborted because the target window changed after approval."
            }
            if !approved.wasSensitiveApp && current.wasSensitiveApp {
                return "GUI action aborted because the target became a sensitive application after approval."
            }
            return nil
        }

        private static func normalized(_ value: String?) -> String? {
            guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !trimmed.isEmpty else {
                return nil
            }
            return trimmed
        }
    }

    private func verifyPostApprovalTarget(
        approvedSnapshot: ApprovedGUITargetSnapshot,
        point: CGPoint?,
        sensitivePolicy: SupervisedGUISensitiveAppPolicy,
        checkAntiSelfApproval: Bool,
        isRemoteTarget: Bool,
        isRemoteSSH: Bool,
        isVirtualDisplay: Bool,
        transport: ActivityTransport,
        operationName: String
    ) async -> String? {
        let currentTargetIDRaw = ScopedDispatchContext.current?.targetID.rawValue ?? TargetID.localMac.rawValue
        if isRemoteTarget {
            guard checkAntiSelfApproval else {
                if approvedSnapshot.targetIDRaw != currentTargetIDRaw {
                    let msg = "GUI action aborted because the remote target changed after approval (\(approvedSnapshot.targetIDRaw) -> \(currentTargetIDRaw))."
                    await record(transport: transport, operation: operationName, target: currentTargetIDRaw, outcome: .blocked, detail: msg)
                    return msg
                }
                return nil
            }
            let remoteCheck = await inspectRemoteTargetWindow(
                isRemoteSSH: isRemoteSSH,
                point: point,
                sensitivePolicy: sensitivePolicy
            )
            if let postSensitive = remoteCheck.sensitiveReason, !approvedSnapshot.wasSensitiveApp {
                await record(transport: transport, operation: operationName, target: remoteCheck.targetDescription, outcome: .denied, detail: postSensitive)
                return "GUI action aborted after approval: \(postSensitive)"
            }
            let postSnapshot = ApprovedGUITargetSnapshot(
                targetIDRaw: currentTargetIDRaw,
                isRemoteTarget: true,
                targetDescription: remoteCheck.targetDescription,
                appIdentifier: remoteCheck.appIdentifier,
                appName: remoteCheck.appName,
                appPID: nil,
                windowTitle: nil,
                frontmostBundleID: nil,
                frontmostPID: nil,
                wasSensitiveApp: remoteCheck.sensitiveReason != nil
            )
            if let drift = ApprovedGUITargetSnapshot.driftReason(approved: approvedSnapshot, current: postSnapshot) {
                await record(transport: transport, operation: operationName, target: remoteCheck.targetDescription, outcome: .blocked, detail: drift)
                return drift
            }
            return nil
        }

        guard checkAntiSelfApproval else {
            if approvedSnapshot.targetIDRaw != currentTargetIDRaw {
                let msg = "GUI action aborted because the execution target changed after approval (\(approvedSnapshot.targetIDRaw) -> \(currentTargetIDRaw))."
                await record(transport: transport, operation: operationName, target: currentTargetIDRaw, outcome: .blocked, detail: msg)
                return msg
            }
            return nil
        }

        let postInspection = await inspectTargetWindow(point: point, sensitivePolicy: sensitivePolicy, isVirtualDisplay: isVirtualDisplay)
        if let postHit = postInspection.antiSelfApprovalBlockReason {
            await record(transport: transport, operation: operationName, target: postInspection.targetDescription, outcome: .blocked, detail: postHit)
            return postHit
        }
        if let postSensitive = postInspection.sensitiveAppReason, !approvedSnapshot.wasSensitiveApp {
            await record(transport: transport, operation: operationName, target: postInspection.targetDescription, outcome: .denied, detail: postSensitive)
            return "GUI action aborted after approval: \(postSensitive)"
        }
        let postEffective = postInspection.effectiveTarget
        let postSnapshot = ApprovedGUITargetSnapshot(
            targetIDRaw: currentTargetIDRaw,
            isRemoteTarget: false,
            targetDescription: postInspection.targetDescription,
            appIdentifier: postEffective?.bundleIdentifier,
            appName: postEffective?.processName,
            appPID: postEffective?.processIdentifier,
            windowTitle: postEffective?.windowTitle,
            frontmostBundleID: postInspection.frontmostTarget?.bundleIdentifier,
            frontmostPID: postInspection.frontmostTarget?.processIdentifier,
            wasSensitiveApp: postInspection.sensitiveAppReason != nil
        )
        if let drift = ApprovedGUITargetSnapshot.driftReason(approved: approvedSnapshot, current: postSnapshot) {
            await record(transport: transport, operation: operationName, target: postInspection.targetDescription, outcome: .blocked, detail: drift)
            return drift
        }
        return nil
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
        } else if (ScopedDispatchContext.current?.targetID.kind == .virtualDisplay) || guiPolicyStore.executionTargetMode == .virtualDisplay {
            _ = await virtualDisplayManager?.focusFrontmostAppOnVirtualDisplay()
        }
    }

    func inspectTargetWindow(
        point: CGPoint?,
        sensitivePolicy: SupervisedGUISensitiveAppPolicy,
        isVirtualDisplay: Bool = false
    ) async -> WindowInspectionResult {
        await MainActor.run {
            let ignored = hudController?.clickThroughOverlayWindowNumbers ?? []
            var overrideTarget: AntiSelfApprovalTarget? = nil
            if point == nil {
                if isVirtualDisplay {
                    if let vTarget = virtualDisplayManager?.frontmostWindowOnVirtualDisplay() {
                        overrideTarget = AntiSelfApprovalTarget(
                            bundleIdentifier: vTarget.bundleID,
                            processIdentifier: vTarget.pid,
                            processName: vTarget.ownerName,
                            windowTitle: nil
                        )
                    } else {
                        return WindowInspectionResult(
                            hitTarget: nil,
                            frontmostTarget: nil,
                            antiSelfApprovalBlockReason: nil,
                            sensitiveAppReason: nil,
                            targetDescription: "Virtual Display (no window)"
                        )
                    }
                } else if let bound = BackgroundAppSessionManager.shared.refreshBoundAppWindowMetadata() {
                    overrideTarget = AntiSelfApprovalTarget(
                        bundleIdentifier: bound.bundleIdentifier,
                        processIdentifier: bound.pid,
                        processName: bound.displayName,
                        windowTitle: nil
                    )
                }
            }
            return DarwinScreenAndGUIDriver.inspectTarget(
                at: point,
                sensitivePolicy: sensitivePolicy,
                ignoredWindowNumbers: ignored,
                overrideTarget: overrideTarget
            )
        }
    }

    private func requestAndAwaitSessionApproval(
        requestID: String,
        scopeID: ProfileScopeID,
        actionBudgetLimit: Int?,
        requirement: ApprovalRequirement,
        binding: ApprovalBinding,
        durationSeconds: Int,
        uiMetadata: ApprovalChallengeUIMetadata? = nil
    ) async -> Bool {
        let challenge = await approvalCenterModel.requestOperationApproval(
            requestID: requestID,
            requirement: requirement,
            binding: binding,
            uiMetadata: uiMetadata
        )
        guard let challenge else { return false }

        let deadline = Date().addingTimeInterval(OneUseApprovalLedger.maximumChallengeLifetime)
        while Date() < deadline {
            let status = await approvalCenterModel.decisionStatus(challengeID: challenge.id)
            switch status {
            case .approved:
                let session = authority.startApprovedGUISession(
                    scopeID: scopeID,
                    approvalID: challenge.id,
                    requestID: requestID,
                    binding: binding,
                    durationSeconds: durationSeconds,
                    actionBudget: actionBudgetLimit,
                    now: Date()
                )
                if session != nil {
                    _ = await approvalCenterModel.noteOperationConsumed(
                        challengeID: challenge.id,
                        requestID: requestID,
                        binding: binding
                    )
                    await MainActor.run {
                        hudController?.syncWithAuthority(scopeID: scopeID, actionSummary: "Supervised GUI session started")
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

    func requestAndAwaitApproval(
        requestID: String,
        requirement: ApprovalRequirement,
        binding: ApprovalBinding,
        uiMetadata: ApprovalChallengeUIMetadata? = nil
    ) async -> Bool {
        let effectiveUIMeta: ApprovalChallengeUIMetadata? = {
            if let uiMetadata {
                if uiMetadata.connectionIDRaw == nil, let scope = ScopedDispatchContext.current {
                    return ApprovalChallengeUIMetadata(
                        executionTargetBadge: uiMetadata.executionTargetBadge,
                        executionTargetTintKey: uiMetadata.executionTargetTintKey,
                        nonAllowlistedIdentifier: uiMetadata.nonAllowlistedIdentifier,
                        nonAllowlistedAppName: uiMetadata.nonAllowlistedAppName,
                        addToAllowlistAction: uiMetadata.addToAllowlistAction,
                        connectionIDRaw: scope.connectionID.rawValue,
                        connectionDisplayName: scope.connectionID.displayName,
                        targetIDRaw: scope.targetID.rawValue,
                        profileScopeIDRaw: scope.scopeID.rawValue
                    )
                }
                return uiMetadata
            }
            guard let scope = ScopedDispatchContext.current else { return nil }
            let tint: String = switch scope.targetID.kind {
            case .localMac: "amber"
            case .virtualDisplay, .agentVM: "cyan"
            case .remoteSSH: "teal"
            }
            return ApprovalChallengeUIMetadata(
                executionTargetBadge: scope.targetDisplayName.uppercased(),
                executionTargetTintKey: tint,
                connectionIDRaw: scope.connectionID.rawValue,
                connectionDisplayName: scope.connectionID.displayName,
                targetIDRaw: scope.targetID.rawValue,
                profileScopeIDRaw: scope.scopeID.rawValue
            )
        }()
        let challenge = await approvalCenterModel.requestOperationApproval(
            requestID: requestID,
            requirement: requirement,
            binding: binding,
            uiMetadata: effectiveUIMeta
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
        operationID: String,
        command: String,
        workingDirectory: String?
    ) async -> TerminalExecutionResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        if let profile = ScopedDispatchContext.current?.profile {
            process.arguments = TerminalExecutionPolicy.zshArguments(
                for: command,
                loadUserZshStartupFiles: profile.loadUserZshStartupFiles,
                forwardSSHAgentSocket: profile.forwardSSHAgentSocket
            )
        } else {
            process.arguments = TerminalExecutionPolicy.zshArguments(for: command)
        }

        let cwdPath = workingDirectory ?? NSHomeDirectory()
        process.currentDirectoryURL = URL(fileURLWithPath: cwdPath, isDirectory: true)

        // Scrubbed child environment (never passes API keys or control-plane secrets).
        let isolatedTempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("shermanst-term-\(UUID().uuidString.lowercased())", isDirectory: true)
        try? FileManager.default.createDirectory(at: isolatedTempDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

        if let profile = ScopedDispatchContext.current?.profile {
            process.environment = TerminalExecutionPolicy.buildSubprocessEnvironment(
                homeDirectory: NSHomeDirectory(),
                isolatedTempDirectory: isolatedTempDir.path,
                forwardSSHAgentSocket: profile.forwardSSHAgentSocket
            )
        } else {
            process.environment = TerminalExecutionPolicy.buildSubprocessEnvironment(
                homeDirectory: NSHomeDirectory(),
                isolatedTempDirectory: isolatedTempDir.path
            )
        }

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

        let startedMs = Self.nowEpochMs()
        do {
            try process.run()
            activeLocalTerminalProcesses[operationID] = process
            SupervisedTerminalProcessRegistry.shared.register(pid: process.processIdentifier)
        } catch {
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            if let liveModel {
                await MainActor.run { liveModel.finish(exitCode: 127, truncated: false) }
            }
            return TerminalExecutionResult(
                exitCode: 127,
                stdout: "",
                stderr: "Failed to spawn terminal process: \(error.localizedDescription)",
                truncated: false,
                stdoutTruncated: false,
                stderrTruncated: false,
                totalStdoutBytes: 0,
                totalStderrBytes: 0,
                captureLimitBytes: Self.maximumTerminalOutputBytes,
                timedOut: false,
                remoteStartedAtMs: startedMs,
                effectiveWorkingDirectory: cwdPath
            )
        }
        defer {
            SupervisedTerminalProcessRegistry.shared.unregister(pid: process.processIdentifier)
            activeLocalTerminalProcesses.removeValue(forKey: operationID)
            canceledLocalTerminalOperations.remove(operationID)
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

        let (outData, outTruncated, outTotal) = outAccumulator.snapshot()
        let (errData, errTruncated, errTotal) = errAccumulator.snapshot()
        let truncated = outTruncated || errTruncated
        let outString = Self.decodeCleanUTF8(outData, truncated: outTruncated)
        var errString = Self.decodeCleanUTF8(errData, truncated: errTruncated)
        if timedOut {
            errString += (errString.isEmpty ? "" : "\n") + "[Sherman St: process terminated after \(Int(Self.terminalTimeoutSeconds))s timeout]"
        } else if stopFlag.isStopped || canceledLocalTerminalOperations.contains(operationID) {
            errString += (errString.isEmpty ? "" : "\n") + "[Sherman St: process stopped by local user]"
        }
        if let liveModel {
            let finalExit = process.terminationStatus
            await MainActor.run { liveModel.finish(exitCode: finalExit, truncated: truncated) }
        }
        // Note: isolatedTempDir is intentionally preserved after child creation
        // per Sherman St's escaped-descendant lifetime safety finding.
        return TerminalExecutionResult(
            exitCode: process.terminationStatus,
            stdout: outString,
            stderr: errString,
            truncated: truncated,
            stdoutTruncated: outTruncated,
            stderrTruncated: errTruncated,
            totalStdoutBytes: outTotal,
            totalStderrBytes: errTotal,
            captureLimitBytes: Self.maximumTerminalOutputBytes,
            timedOut: timedOut,
            remoteStartedAtMs: startedMs,
            effectiveWorkingDirectory: cwdPath
        )
    }

    private static func decodeCleanUTF8(_ data: Data, truncated: Bool) -> String {
        guard !data.isEmpty else { return "" }
        var end = data.count
        if truncated {
            var i = max(0, end - 3)
            while i < end {
                let b = data[i]
                if b < 0x80 {
                    i += 1
                    continue
                }
                let seqLen: Int
                if (b & 0xE0) == 0xC0 { seqLen = 2 }
                else if (b & 0xF0) == 0xE0 { seqLen = 3 }
                else if (b & 0xF8) == 0xF0 { seqLen = 4 }
                else {
                    i += 1
                    continue
                }
                if i + seqLen > end {
                    end = i
                    break
                }
                i += seqLen
            }
        }
        return String(decoding: data.prefix(end), as: UTF8.self)
    }

    private final class BoundedStreamAccumulator: @unchecked Sendable {
        private let lock = NSLock()
        private let limit: Int
        private var data = Data()
        private var truncated = false
        private var totalBytes = 0
        private var eofReached = false

        init(limit: Int) {
            self.limit = limit
        }

        func append(_ chunk: Data) {
            guard !chunk.isEmpty else { return }
            lock.lock(); defer { lock.unlock() }
            totalBytes += chunk.count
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

        func snapshot() -> (Data, Bool, Int) {
            lock.lock(); defer { lock.unlock() }
            return (data, truncated, totalBytes)
        }
    }

    private final class StopFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var stopped = false
        func markStopped() { lock.lock(); stopped = true; lock.unlock() }
        var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }
    }

    func integerArgument(_ value: Any?, min: Int, max: Int) -> Int? {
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

    func coordinateArgument(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite,
              abs(number.doubleValue) <= 16_384 else { return nil }
        return number.doubleValue
    }

    func booleanArgument(_ value: Any?) -> Bool? {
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

    func boundedString(_ value: Any?, max: Int) -> String? {
        guard let string = value as? String,
              !string.isEmpty,
              string.count <= max,
              !string.contains("\0") else { return nil }
        return string
    }

    func sha256Hex(_ string: String) -> String {
        sha256Hex(Data(string.utf8))
    }

    func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Agent VM Routing & vsock Dispatch

    func evaluateRouting(for operation: RemoteOperation) async -> AgentVMRoutingDecision {
        let activeScope = ScopedDispatchContext.current
        let mode: ExecutionTargetMode
        let targetScopedFiles: Bool
        if let activeScope {
            mode = activeScope.targetID.executionTargetMode
            targetScopedFiles = activeScope.profile.targetScopedFilesInVM
        } else {
            let (m, t) = await MainActor.run {
                (guiPolicyStore.executionTargetMode, guiPolicyStore.targetScopedFilesInAgentVM)
            }
            mode = m
            targetScopedFiles = t
        }
        #if arch(arm64)
        let (isRunning, isConnected) = await MainActor.run { () -> (Bool, Bool) in
            if let activeScope, activeScope.targetID.kind == .agentVM {
                let matchesActive = agentVMManager?.activeVM?.id.lowercased() == activeScope.targetID.instanceKey.lowercased()
                return (
                    matchesActive && (agentVMManager?.isVMRunning ?? false),
                    matchesActive && (agentVMManager?.guestAgentConnected ?? false)
                )
            }
            return (agentVMManager?.isVMRunning ?? false, agentVMManager?.guestAgentConnected ?? false)
        }
        #else
        let isRunning = false
        let isConnected = false
        #endif
        let isStartingVirtual = await MainActor.run {
            mode == .virtualDisplay && virtualDisplayManager?.state == .starting
        }
        if isStartingVirtual {
            for _ in 0..<30 {
                try? await Task.sleep(nanoseconds: 100_000_000)
                let settled = await MainActor.run { virtualDisplayManager?.state != .starting }
                if settled { break }
            }
        }
        let (isVirtualDisplayReady, isSSHConnected) = await MainActor.run { () -> (Bool, Bool) in
            let vReady = virtualDisplayManager?.isReady ?? false
            let sshReady: Bool
            if let activeScope, activeScope.targetID.kind == .remoteSSH {
                sshReady = sshConnectionManager?.isTargetConnected(activeScope.targetID.instanceKey) ?? false
            } else {
                sshReady = sshConnectionManager?.isConnected ?? false
            }
            return (vReady, sshReady)
        }
        return AgentVMRoutingPolicy.evaluate(
            operation: operation,
            mode: mode,
            isVMRunning: isRunning,
            isGuestAgentConnected: isConnected,
            isVirtualDisplayReady: isVirtualDisplayReady,
            targetScopedFilesInAgentVM: targetScopedFiles,
            isRemoteSSHConnected: isSSHConnected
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
        operationID: String,
        command: String,
        workingDirectory: String?
    ) async -> TerminalExecutionResult {
        #if arch(arm64)
        guard let agentVMManager else {
            return TerminalExecutionResult(
                exitCode: 127, stdout: "", stderr: "Agent VM manager is unavailable.",
                truncated: false, stdoutTruncated: false, stderrTruncated: false,
                totalStdoutBytes: 0, totalStderrBytes: 0, captureLimitBytes: 128 * 1024,
                timedOut: false, remoteStartedAtMs: nil, effectiveWorkingDirectory: workingDirectory
            )
        }
        activeRemoteTerminalOperationID = operationID
        defer {
            if activeRemoteTerminalOperationID == operationID {
                activeRemoteTerminalOperationID = nil
            }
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
                    Task {
                        await agentVMManager.cancelGuestOperation(operationID: operationID, reason: "user-stop")
                    }
                    Task { @MainActor in
                        liveModel.finish(exitCode: 130, truncated: false)
                    }
                }
            }
        }

        do {
            let response = try await agentVMManager.dispatchGuestTool(
                id: operationID,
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
            let stdoutTrunc = response.metadata?["stdout_truncated"]?.boolValue ?? false
            let stderrTrunc = response.metadata?["stderr_truncated"]?.boolValue ?? false
            let anyTrunc = response.metadata?["truncated"]?.boolValue ?? (stdoutTrunc || stderrTrunc)
            let captureLimit = response.metadata?["capture_limit_bytes"]?.intValue ?? (128 * 1024)
            let totalOut = response.metadata?["total_stdout_bytes"]?.intValue ?? stdout.utf8.count
            let totalErr = response.metadata?["total_stderr_bytes"]?.intValue ?? stderr.utf8.count
            let timedOut = response.metadata?["timed_out"]?.boolValue ?? false
            let remoteStarted = response.metadata?["remote_started_at_ms"]?.intValue.map(Int64.init)
            let finalWD = response.metadata?["working_directory"]?.stringValue ?? workingDirectory
            if let liveModel {
                await MainActor.run { liveModel.finish(exitCode: exitCode, truncated: anyTrunc) }
            }
            return TerminalExecutionResult(
                exitCode: exitCode,
                stdout: stdout,
                stderr: stderr,
                truncated: anyTrunc,
                stdoutTruncated: stdoutTrunc,
                stderrTruncated: stderrTrunc,
                totalStdoutBytes: totalOut,
                totalStderrBytes: totalErr,
                captureLimitBytes: captureLimit,
                timedOut: timedOut,
                remoteStartedAtMs: remoteStarted,
                effectiveWorkingDirectory: finalWD
            )
        } catch {
            if let liveModel {
                await MainActor.run { liveModel.finish(exitCode: 127, truncated: false) }
            }
            return TerminalExecutionResult(
                exitCode: 127, stdout: "", stderr: error.localizedDescription,
                truncated: false, stdoutTruncated: false, stderrTruncated: false,
                totalStdoutBytes: 0, totalStderrBytes: 0, captureLimitBytes: 128 * 1024,
                timedOut: false, remoteStartedAtMs: nil, effectiveWorkingDirectory: workingDirectory
            )
        }
        #else
        return TerminalExecutionResult(
            exitCode: 127, stdout: "", stderr: "Agent VM requires Apple Silicon arm64.",
            truncated: false, stdoutTruncated: false, stderrTruncated: false,
            totalStdoutBytes: 0, totalStderrBytes: 0, captureLimitBytes: 128 * 1024,
            timedOut: false, remoteStartedAtMs: nil, effectiveWorkingDirectory: workingDirectory
        )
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
            let captureGen = authority.displayStateSnapshot().generation
            authority.recordScreenCaptureCompleted(
                displayGeneration: captureGen,
                dimensions: ExecutionDisplaySize(width: logicalWidth, height: logicalHeight)
            )
            lastScreenCaptureDimensions = (
                imageWidth: imageWidth,
                imageHeight: imageHeight,
                logicalWidth: logicalWidth,
                logicalHeight: logicalHeight,
                displayGeneration: captureGen
            )
            let vmDisplayID = UInt32(response.metadata?["display_id"]?.intValue ?? 1)
            let captureID = recordCapturedFrameMetadata(
                displayID: vmDisplayID,
                logicalBounds: CGRect(x: 0, y: 0, width: logicalWidth, height: logicalHeight),
                imageWidth: imageWidth,
                imageHeight: imageHeight,
                regionRect: nil,
                displayGeneration: captureGen
            )
            var meta: [String: Any] = [
                "capture_id": captureID,
                "execution_target": "agent_vm",
                "display_id": Int(vmDisplayID),
                "logical_width": logicalWidth,
                "logical_height": logicalHeight,
                "scale_factor": scaleFactor,
                "image_width": imageWidth,
                "image_height": imageHeight,
                "mime_type": mimeType,
                "redacted_window_count": redacted,
                "display_generation": captureGen,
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

        enum RunLookupResult {
            case success((projectSlug: String, projectName: String, run: ShermanRun))
            case failure(String)
        }
        let scope = ScopedDispatchContext.current
        let requestedSlug = (arguments["project_slug"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let startedResult: RunLookupResult = await MainActor.run {
            guard let mgr = projectWorkspaceManager else {
                return .failure("Unable to start run: Sherman St workspace is unavailable.")
            }
            let mode = guiPolicyStore.executionTargetMode
            if let scope {
                let targetSlug: String
                if let requestedSlug, !requestedSlug.isEmpty {
                    guard scope.profile.isProjectAllowed(requestedSlug) else {
                        return .failure("Access denied: project '\(requestedSlug)' is not permitted for \(scope.connectionID.shortDisplayName) → \(scope.targetDisplayName).")
                    }
                    targetSlug = requestedSlug
                } else if let explicitActive = scope.profile.activeProjectSlug, scope.profile.isProjectAllowed(explicitActive) {
                    targetSlug = explicitActive
                } else if let scopedActive = mgr.scopedActiveProjectSlug(for: scope.scopeID.rawValue),
                          scope.profile.isProjectAllowed(scopedActive) {
                    targetSlug = scopedActive
                } else if let firstAllowed = scope.profile.allowedProjectSlugs.first {
                    targetSlug = firstAllowed
                } else {
                    return .failure("Access denied: no project grant enabled for \(scope.connectionID.shortDisplayName) → \(scope.targetDisplayName). Grant a project in Sherman St Access.")
                }
                guard let targetProject = mgr.project(forSlug: targetSlug),
                      let run = mgr.startMCPRun(
                        title: title,
                        prompt: prompt,
                        goal: goal,
                        mode: mode,
                        projectSlug: targetProject.slug,
                        scopeKey: scope.scopeID.rawValue
                      ) else {
                    return .failure("Unable to start run: project '\(targetSlug)' is unavailable.")
                }
                return .success((targetProject.slug, targetProject.name, run))
            }
            guard let run = mgr.startMCPRun(title: title, prompt: prompt, goal: goal, mode: mode) else {
                return .failure("Unable to start run: Sherman St workspace is unavailable.")
            }
            return .success((mgr.activeProject.slug, mgr.activeProject.name, run))
        }
        let started: (projectSlug: String, projectName: String, run: ShermanRun)
        switch startedResult {
        case .success(let value):
            started = value
        case .failure(let message):
            await record(transport: transport, operation: "run.start", target: title, outcome: .failed, detail: message)
            return .error(message)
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

        enum RunCompleteResult {
            case success((projectSlug: String, projectName: String, run: ShermanRun))
            case failure(String)
        }
        let scope = ScopedDispatchContext.current
        let completedResult: RunCompleteResult = await MainActor.run {
            guard let mgr = projectWorkspaceManager else {
                return .failure("Unable to complete run: workspace is unavailable.")
            }
            if let scope {
                guard let targetSlug = mgr.scopedActiveRun(for: scope.scopeID.rawValue)?.projectSlug
                    ?? (scope.profile.activeProjectSlug.flatMap { scope.profile.isProjectAllowed($0) ? $0 : nil })
                    ?? scope.profile.allowedProjectSlugs.first else {
                    return .failure("Access denied: no project grant enabled for \(scope.connectionID.shortDisplayName) → \(scope.targetDisplayName).")
                }
                guard scope.profile.isProjectAllowed(targetSlug) else {
                    return .failure("Access denied: project '\(targetSlug)' is not permitted for \(scope.connectionID.shortDisplayName) → \(scope.targetDisplayName).")
                }
                guard let targetProject = mgr.project(forSlug: targetSlug),
                      let run = mgr.completeMCPRun(
                        summary: summary,
                        outcome: outcome,
                        highlights: highlights,
                        markCompleted: markCompleted,
                        projectSlug: targetProject.slug,
                        scopeKey: scope.scopeID.rawValue
                      ) else {
                    return .failure("Unable to complete run: no active run exists in project '\(targetSlug)'.")
                }
                return .success((targetProject.slug, targetProject.name, run))
            }
            guard let run = mgr.completeMCPRun(
                summary: summary,
                outcome: outcome,
                highlights: highlights,
                markCompleted: markCompleted
            ) else {
                return .failure("Unable to complete run: no active or recent run exists in the active project.")
            }
            return .success((mgr.activeProject.slug, mgr.activeProject.name, run))
        }
        let completed: (projectSlug: String, projectName: String, run: ShermanRun)
        switch completedResult {
        case .success(let value):
            completed = value
        case .failure(let message):
            await record(transport: transport, operation: "run.complete", target: "-", outcome: .failed, detail: message)
            return .error(message)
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

    func dispatchSimpleGUIActionToAgentVM(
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

    // MARK: - v1.1 Target-Scoped Files, Remote SSH, Bridge & Context Helpers

    private static let maximumBridgeTransferBytes = ProjectWorkspaceSecurity.maximumBridgeTransferBytes

    private func buildExecutionContextMetadata() async -> ExecutionContextMetadata {
        let displayState = authority.displayStateSnapshot()
        let activeScope = ScopedDispatchContext.current
        let resolvedRoute: ConnectionRoutingConfig?
        if let activeScope {
            let store = await MainActor.run { scopedProfileStoreOverride ?? ScopedProfileStore.shared }
            resolvedRoute = store.routingConfig(for: activeScope.connectionID)
        } else {
            resolvedRoute = nil
        }
        let effectiveTargetID = resolvedRoute?.activeTargetID ?? activeScope?.targetID
        let effectiveScopeID = activeScope.map {
            ProfileScopeID(connectionID: $0.connectionID, targetID: effectiveTargetID ?? $0.targetID)
        }
        let mode = await MainActor.run {
            effectiveTargetID?.executionTargetMode ?? guiPolicyStore.executionTargetMode
        }
        let connRaw = activeScope?.connectionID.rawValue
        let targetRaw = effectiveTargetID?.rawValue
        let scopeRaw = effectiveScopeID?.rawValue
        let routeLabel = resolvedRoute?.mode.protocolLabel

        switch mode {
        case .hostMac:
            let size = await MainActor.run { NSScreen.main?.frame.size ?? CGSize(width: 1920, height: 1080) }
            let did = await MainActor.run { Int(CGMainDisplayID()) }
            return ExecutionContextMetadata(
                executionContextID: "host:\(ProcessInfo.processInfo.hostName)",
                targetMode: mode,
                hostname: ProcessInfo.processInfo.hostName,
                displayID: did,
                displayGeneration: displayState.generation,
                displaySize: ExecutionDisplaySize(width: Int(size.width), height: Int(size.height)),
                cwd: NSHomeDirectory(),
                connectionID: connRaw,
                targetID: targetRaw,
                profileScopeID: scopeRaw,
                routingMode: routeLabel
            )
        case .virtualDisplay:
            let (did, bounds) = await MainActor.run {
                (
                    Int(virtualDisplayManager?.virtualDisplayID ?? CGMainDisplayID()),
                    virtualDisplayManager?.virtualBounds.size ?? CGSize(width: 1920, height: 1080)
                )
            }
            return ExecutionContextMetadata(
                executionContextID: "virtual-display:\(did)",
                targetMode: mode,
                hostname: ProcessInfo.processInfo.hostName,
                displayID: did,
                displayGeneration: displayState.generation,
                displaySize: ExecutionDisplaySize(width: Int(bounds.width), height: Int(bounds.height)),
                cwd: NSHomeDirectory(),
                connectionID: connRaw,
                targetID: targetRaw,
                profileScopeID: scopeRaw,
                routingMode: routeLabel
            )
        case .agentVM:
            #if arch(arm64)
            let (vmID, vmName) = await MainActor.run { () -> (String, String?) in
                if let effectiveTargetID, effectiveTargetID.kind == .agentVM {
                    let vm = agentVMManager?.vms.first { $0.id.lowercased() == effectiveTargetID.instanceKey.lowercased() }
                    return (vm?.id ?? effectiveTargetID.instanceKey, vm?.name)
                }
                return (agentVMManager?.activeVM?.id ?? "none", agentVMManager?.activeVM?.name)
            }
            #else
            let (vmID, vmName): (String, String?) = (effectiveTargetID?.instanceKey ?? "none", nil)
            #endif
            return ExecutionContextMetadata(
                executionContextID: "agent-vm:\(vmID)",
                targetMode: mode,
                hostname: vmName,
                displayID: 1,
                displayGeneration: displayState.generation,
                displaySize: ExecutionDisplaySize(width: Int(lastAgentVMLogicalSize.width), height: Int(lastAgentVMLogicalSize.height)),
                cwd: effectiveTargetID.flatMap { lastRemoteCWDByTarget[$0] } ?? lastRemoteCWD,
                connectionID: connRaw,
                targetID: targetRaw,
                profileScopeID: scopeRaw,
                routingMode: routeLabel
            )
        case .remoteSSH:
            let (profile, telemetry) = await MainActor.run { () -> (SSHTargetProfile?, SSHTargetTelemetrySnapshot?) in
                if let effectiveTargetID, effectiveTargetID.kind == .remoteSSH,
                   let match = sshConnectionManager?.profile(forTargetID: effectiveTargetID.instanceKey) {
                    let meta = sshConnectionManager?.sessionMetadata(forTargetID: match.id)
                    let snap = meta.map { SSHTargetTelemetrySnapshot(metadata: $0, rttMs: nil) }
                    return (match, snap)
                }
                return (sshConnectionManager?.selectedProfile, sshConnectionManager?.telemetry)
            }
            let targetID = profile?.id ?? effectiveTargetID?.instanceKey ?? "none"
            let dSize: ExecutionDisplaySize = {
                if let t = telemetry, t.logicalWidth > 0, t.logicalHeight > 0 {
                    return ExecutionDisplaySize(width: t.logicalWidth, height: t.logicalHeight)
                }
                let cachedSize = effectiveTargetID.flatMap { lastRemoteSSHLogicalSizeByTarget[$0] } ?? lastRemoteSSHLogicalSize
                return ExecutionDisplaySize(
                    width: Int(cachedSize.width),
                    height: Int(cachedSize.height)
                )
            }()
            return ExecutionContextMetadata(
                executionContextID: "remote-ssh:\(targetID)",
                targetMode: mode,
                userAtHost: profile?.userAtHost,
                hostname: telemetry?.hostname ?? profile?.host,
                displayID: 1,
                displayGeneration: displayState.generation,
                displaySize: dSize,
                cwd: (effectiveTargetID.flatMap { lastRemoteCWDByTarget[$0] } ?? lastRemoteCWD) ?? profile?.pinnedRemoteRoot,
                connectionID: connRaw,
                targetID: targetRaw,
                profileScopeID: scopeRaw,
                routingMode: routeLabel
            )
        }
    }

    private static func attachExecutionContext(
        _ metadata: ExecutionContextMetadata,
        to response: ToolDispatchResponse
    ) -> ToolDispatchResponse {
        guard response.status == "ok" else { return response }
        let contextDict = metadata.asJSONDictionary()

        if let text = response.text,
           let raw = text.data(using: .utf8),
           var obj = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any] {
            obj["execution_context"] = contextDict
            if let encoded = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys, .prettyPrinted]),
               let updated = String(data: encoded, encoding: .utf8) {
                return .ok(updated)
            }
        }
        if let content = response.content {
            let updated: [ToolDispatchContentItem] = content.map { item in
                guard case let .text(str) = item,
                      let raw = str.data(using: .utf8),
                      var obj = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any] else {
                    return item
                }
                obj["execution_context"] = contextDict
                if let encoded = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys, .prettyPrinted]),
                   let updatedText = String(data: encoded, encoding: .utf8) {
                    return .text(updatedText)
                }
                return item
            }
            return .ok(content: updated)
        }
        return response
    }

    func dispatchTargetRPC(
        method: String,
        arguments: [String: AgentVMJSONValue],
        isRemoteSSH: Bool,
        operationID: String = UUID().uuidString.lowercased(),
        timeoutSeconds: Int = 20,
        onStdoutChunk: (@Sendable (String) -> Void)? = nil,
        onStderrChunk: (@Sendable (String) -> Void)? = nil
    ) async throws -> AgentVMVsockResponse {
        if isRemoteSSH {
            let scopedSSHTargetID = ScopedDispatchContext.current?.targetID.instanceKey
            guard let transport = await MainActor.run(body: { () -> SSHGuestTransport? in
                if let scopedSSHTargetID {
                    return sshConnectionManager?.transport(forTargetID: scopedSSHTargetID)
                }
                return sshConnectionManager?.currentTransport
            }) else {
                throw NSError(
                    domain: "ShermanSt.RemoteSSH",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "\(RemoteTargetErrorCode.agentUnreachable.rawValue): Remote SSH target is not connected."]
                )
            }
            return try await transport.dispatchRPC(
                id: operationID,
                method: method,
                arguments: arguments,
                timeoutSeconds: timeoutSeconds,
                onChunk: { chunk in
                    guard let text = chunk.text, !text.isEmpty else { return }
                    if chunk.kind == .stdoutChunk {
                        onStdoutChunk?(text)
                    } else if chunk.kind == .stderrChunk {
                        onStderrChunk?(text)
                    }
                }
            )
        } else {
            #if arch(arm64)
            guard let agentVMManager else {
                throw NSError(domain: "ShermanSt.AgentVM", code: 20, userInfo: [NSLocalizedDescriptionKey: "Agent VM manager is unavailable."])
            }
            return try await agentVMManager.dispatchGuestTool(
                id: operationID,
                method: method,
                arguments: arguments,
                timeoutSeconds: timeoutSeconds,
                onStdoutChunk: onStdoutChunk,
                onStderrChunk: onStderrChunk
            )
            #else
            throw NSError(domain: "ShermanSt.AgentVM", code: 20, userInfo: [NSLocalizedDescriptionKey: "Agent VM requires Apple Silicon arm64."])
            #endif
        }
    }

    func validatedTargetRelativePath(_ path: String, allowDot: Bool) -> String? {
        guard let components = ProjectWorkspaceSecurity.validatedRelativeComponents(path) else {
            return nil
        }
        if !allowDot && components.isEmpty {
            return nil
        }
        return components.isEmpty ? "." : components.joined(separator: "/")
    }

    private func handleRemoteTargetFileList(
        operationID: String,
        rootID: String,
        path: String,
        routing: AgentVMRoutingDecision,
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        guard let normalized = validatedTargetRelativePath(path, allowDot: true) else {
            await record(transport: transport, operation: "file.list", target: "\(rootID):/\(path)", outcome: .blocked, detail: "Invalid relative target path.")
            return .error("Invalid relative path '\(path)' for target root.")
        }
        let isSSH = (routing == .dispatchToRemoteSSH)
        let targetLabel = isSSH ? "remote-ssh" : "agent-vm"
        do {
            let response = try await dispatchTargetRPC(
                method: "file.list",
                arguments: ["path": .string(normalized)],
                isRemoteSSH: isSSH,
                operationID: operationID,
                timeoutSeconds: 20
            )
            guard response.ok else {
                let err = response.errorMessage ?? "Target file.list failed."
                await record(transport: transport, operation: "file.list", target: "\(targetLabel):/\(normalized)", outcome: .failed, detail: err)
                return .error(err)
            }
            let rawEntries = response.metadata?["entries"]?.arrayValue ?? []
            let jsonEntries: [[String: Any]] = rawEntries.compactMap { item in
                guard case let .object(dict) = item,
                      let name = dict["name"]?.stringValue,
                      let kind = dict["kind"]?.stringValue else { return nil }
                return [
                    "name": name,
                    "kind": kind,
                    "size_bytes": dict["size_bytes"]?.intValue ?? 0
                ]
            }
            let payload: [String: Any] = [
                "root_id": "target_pinned_root",
                "target_mode": isSSH ? "remote_ssh" : "agent_vm",
                "path": normalized,
                "entry_count": jsonEntries.count,
                "entries": jsonEntries
            ]
            let jsonData = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .prettyPrinted])) ?? Data()
            let text = String(data: jsonData, encoding: .utf8) ?? "{}"
            await record(
                transport: transport,
                operation: "file.list",
                target: "\(targetLabel):/\(normalized)",
                outcome: .succeeded,
                detail: "Listed \(jsonEntries.count) target entries via pinned O_NOFOLLOW."
            )
            return .ok(text)
        } catch {
            await record(transport: transport, operation: "file.list", target: "\(targetLabel):/\(normalized)", outcome: .failed, detail: error.localizedDescription)
            return .error(error.localizedDescription)
        }
    }

    private func handleRemoteTargetFileRead(
        operationID: String,
        rootID: String,
        path: String,
        routing: AgentVMRoutingDecision,
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        guard let normalized = validatedTargetRelativePath(path, allowDot: false) else {
            await record(transport: transport, operation: "file.read", target: "\(rootID):/\(path)", outcome: .blocked, detail: "Invalid relative target path.")
            return .error("Invalid relative file path '\(path)' for target root.")
        }
        let isSSH = (routing == .dispatchToRemoteSSH)
        let targetLabel = isSSH ? "remote-ssh" : "agent-vm"
        do {
            let response = try await dispatchTargetRPC(
                method: "file.read",
                arguments: ["path": .string(normalized)],
                isRemoteSSH: isSSH,
                operationID: operationID,
                timeoutSeconds: 20
            )
            guard response.ok else {
                let err = response.errorMessage ?? "Target file.read failed."
                await record(transport: transport, operation: "file.read", target: "\(targetLabel):/\(normalized)", outcome: .failed, detail: err)
                return .error(err)
            }
            let base64 = response.metadata?["content_base64"]?.stringValue ?? response.text ?? ""
            guard let data = Data(base64Encoded: base64) else {
                await record(transport: transport, operation: "file.read", target: "\(targetLabel):/\(normalized)", outcome: .failed, detail: "Invalid base64 payload from target file.read.")
                return .error("Target file.read returned invalid base64 payload.")
            }

            let components = normalized.split(separator: "/").map(String.init)
            let authResult = await authorizeSensitiveReadIfNeeded(
                data: data,
                components: components,
                canonicalRootID: targetLabel,
                rootID: targetLabel,
                path: normalized,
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
                target: "\(targetLabel):/\(normalized)",
                outcome: .succeeded,
                detail: "Read \(data.count) bytes from target pinned root via O_NOFOLLOW."
            )
            return .ok(textOutput)
        } catch {
            await record(transport: transport, operation: "file.read", target: "\(targetLabel):/\(normalized)", outcome: .failed, detail: error.localizedDescription)
            return .error(error.localizedDescription)
        }
    }

    private func handleRemoteTargetFileWrite(
        operationID: String,
        rootID: String,
        path: String,
        content: String,
        byteCount: Int,
        routing: AgentVMRoutingDecision,
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        guard let normalized = validatedTargetRelativePath(path, allowDot: false) else {
            await record(transport: transport, operation: "file.write", target: "\(rootID):/\(path)", outcome: .blocked, detail: "Invalid relative target path.")
            return .error("Invalid relative file path '\(path)' for target root.")
        }
        let isSSH = (routing == .dispatchToRemoteSSH)
        let targetLabel = isSSH ? "remote-ssh" : "agent-vm"
        do {
            let response = try await dispatchTargetRPC(
                method: "file.write",
                arguments: [
                    "path": .string(normalized),
                    "content": .string(content)
                ],
                isRemoteSSH: isSSH,
                operationID: operationID,
                timeoutSeconds: 20
            )
            guard response.ok else {
                let err = response.errorMessage ?? "Target file.write failed."
                await record(transport: transport, operation: "file.write", target: "\(targetLabel):/\(normalized)", outcome: .failed, detail: err)
                return .error(err)
            }
            await record(
                transport: transport,
                operation: "file.write",
                target: "\(targetLabel):/\(normalized)",
                outcome: .succeeded,
                detail: "Atomically wrote \(byteCount) bytes in target pinned root via O_NOFOLLOW."
            )
            return .ok("Wrote \(byteCount) bytes to \(targetLabel):/\(normalized).")
        } catch {
            await record(transport: transport, operation: "file.write", target: "\(targetLabel):/\(normalized)", outcome: .failed, detail: error.localizedDescription)
            return .error(error.localizedDescription)
        }
    }

    private func handleRemoteTargetMoveToTrash(
        operationID: String,
        rootID: String,
        path: String,
        routing: AgentVMRoutingDecision,
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        guard let normalized = validatedTargetRelativePath(path, allowDot: false) else {
            await record(transport: transport, operation: "file.move_to_trash", target: "\(rootID):/\(path)", outcome: .blocked, detail: "Invalid relative target path.")
            return .error("Invalid relative file path '\(path)' for target root.")
        }
        let isSSH = (routing == .dispatchToRemoteSSH)
        let targetLabel = isSSH ? "remote-ssh" : "agent-vm"
        do {
            let response = try await dispatchTargetRPC(
                method: "file.move_to_trash",
                arguments: ["path": .string(normalized)],
                isRemoteSSH: isSSH,
                operationID: operationID,
                timeoutSeconds: 20
            )
            guard response.ok else {
                let err = response.errorMessage ?? "Target file.move_to_trash failed."
                await record(transport: transport, operation: "file.move_to_trash", target: "\(targetLabel):/\(normalized)", outcome: .failed, detail: err)
                return .error(err)
            }
            await record(
                transport: transport,
                operation: "file.move_to_trash",
                target: "\(targetLabel):/\(normalized)",
                outcome: .succeeded,
                detail: "Moved target item to recoverable target trash."
            )
            return .ok("Moved '\(normalized)' in \(targetLabel) to recoverable trash.")
        } catch {
            await record(transport: transport, operation: "file.move_to_trash", target: "\(targetLabel):/\(normalized)", outcome: .failed, detail: error.localizedDescription)
            return .error(error.localizedDescription)
        }
    }

    // MARK: - Remote SSH Tool Handlers

    private func remoteSSHDisplayFailClosedReason() async -> String? {
        let scopedTargetKey = ScopedDispatchContext.current?.targetID.instanceKey
        let canAttemptAutoWake: Bool = await MainActor.run {
            guard let mgr = sshConnectionManager else {
                return false
            }
            if let scopedTargetKey, let meta = mgr.sessionMetadata(forTargetID: scopedTargetKey) {
                let state = meta["display_state"]?.stringValue ?? "active"
                let detail = meta["display_state_detail"]?.stringValue ?? ""
                return state == "locked_or_blanked" && detail.localizedCaseInsensitiveContains("DPMS")
            }
            let detail = mgr.displayStateDetail
            let isDPMSOnly = (detail ?? "").localizedCaseInsensitiveContains("DPMS")
            return mgr.displayState == .lockedOrBlanked && isDPMSOnly
        }
        if canAttemptAutoWake, let mgr = sshConnectionManager {
            await mgr.wakeExistingDisplay(unlockSessionWithSudo: false, sudoPassword: nil)
        }
        return await MainActor.run {
            guard let mgr = sshConnectionManager else { return nil }
            if let scopedTargetKey, let meta = mgr.sessionMetadata(forTargetID: scopedTargetKey) {
                let stateRaw = meta["display_state"]?.stringValue ?? ((meta["has_display"]?.boolValue ?? true) ? "active" : "headless")
                let detail = meta["display_state_detail"]?.stringValue
                if stateRaw == "locked_or_blanked" {
                    let base = detail ?? "DISPLAY_LOCKED: Remote desktop display is locked or blanked."
                    if base.contains("Unlock") || base.contains("Virtual Desktop") { return base }
                    return "\(base) Unlock the screen locally, click Wake / Enter Sudo Password in Sherman St, or switch Remote Desktop mode to Virtual Desktop."
                }
                if stateRaw == "portal_consent_required" {
                    return detail ?? "PORTAL_CONSENT_REQUIRED: Remote Wayland desktop requires ScreenCast portal consent. Switch to Virtual Desktop in Sherman St."
                }
                return nil
            }
            switch mgr.displayState {
            case .lockedOrBlanked:
                let base = mgr.displayStateDetail
                    ?? "DISPLAY_LOCKED: Remote desktop display is locked or blanked."
                if base.contains("Unlock") || base.contains("Virtual Desktop") {
                    return base
                }
                return "\(base) Unlock the screen locally, click Wake / Enter Sudo Password in Sherman St, or switch Remote Desktop mode to Virtual Desktop."
            case .portalConsentRequired:
                return mgr.displayStateDetail
                    ?? "PORTAL_CONSENT_REQUIRED: Remote Wayland desktop requires ScreenCast portal consent. Switch to Virtual Desktop in Sherman St."
            case .active, .headless:
                return nil
            }
        }
    }

    private func dispatchAppOpenToRemoteSSH(
        bundleID: String,
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        if let blockedReason = await remoteSSHDisplayFailClosedReason() {
            await record(transport: transport, operation: "app.open", target: "SSH:\(bundleID)", outcome: .blocked, detail: blockedReason)
            return .error(blockedReason)
        }
        do {
            let response = try await dispatchTargetRPC(
                method: "app.open",
                arguments: ["bundle_identifier": .string(bundleID)],
                isRemoteSSH: true,
                timeoutSeconds: 15
            )
            if response.ok {
                await record(transport: transport, operation: "app.open", target: "SSH:\(bundleID)", outcome: .succeeded, detail: "Launched application on Remote SSH target.")
                return .ok("Opened \(bundleID) on Remote SSH target.")
            } else {
                let err = response.errorMessage ?? "Remote app.open failed."
                await record(transport: transport, operation: "app.open", target: "SSH:\(bundleID)", outcome: .failed, detail: err)
                return .error(err)
            }
        } catch {
            await record(transport: transport, operation: "app.open", target: "SSH:\(bundleID)", outcome: .failed, detail: error.localizedDescription)
            return .error(error.localizedDescription)
        }
    }

    private func runTerminalOverSSH(
        operationID: String,
        command: String,
        workingDirectory: String?
    ) async -> TerminalExecutionResult {
        activeRemoteTerminalOperationID = operationID
        defer {
            if activeRemoteTerminalOperationID == operationID {
                activeRemoteTerminalOperationID = nil
            }
        }
        var args: [String: AgentVMJSONValue] = [
            "command": .string(command),
            "timeout_seconds": .int(Int(Self.terminalTimeoutSeconds))
        ]
        let targetIDKey = ScopedDispatchContext.current?.targetID
        let cachedCWD = targetIDKey.flatMap { lastRemoteCWDByTarget[$0] } ?? lastRemoteCWD
        let effectiveCWD = (workingDirectory?.isEmpty == false) ? workingDirectory : cachedCWD
        if let effectiveCWD, !effectiveCWD.isEmpty {
            args["working_directory"] = .string(effectiveCWD)
        }
        let targetAlias = await MainActor.run {
            if let key = targetIDKey?.instanceKey,
               let match = sshConnectionManager?.profile(forTargetID: key) {
                return match.alias
            }
            return sshConnectionManager?.selectedProfile?.alias ?? "Remote SSH"
        }
        let liveModel = self.liveTerminalModel
        if let liveModel {
            let manager = self.sshConnectionManager
            await MainActor.run {
                liveModel.begin(command: command, workingDirectory: "[SSH: \(targetAlias)] \(effectiveCWD ?? "~")") {
                    Task {
                        await manager?.cancelRemoteOperation(operationID: operationID)
                    }
                    Task { @MainActor in
                        liveModel.finish(exitCode: 130, truncated: false)
                    }
                }
            }
        }

        do {
            let response = try await dispatchTargetRPC(
                method: "terminal.run",
                arguments: args,
                isRemoteSSH: true,
                operationID: operationID,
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
            let finalWD = response.metadata?["working_directory"]?.stringValue
                ?? response.metadata?["cwd"]?.stringValue
                ?? effectiveCWD
            if let finalWD, !finalWD.isEmpty {
                lastRemoteCWD = finalWD
                if let targetIDKey {
                    lastRemoteCWDByTarget[targetIDKey] = finalWD
                }
            }
            let exitCode = Int32(response.metadata?["exit_code"]?.intValue ?? (response.ok ? 0 : 1))
            let stdout = response.metadata?["stdout"]?.stringValue ?? response.text ?? ""
            let stderr = response.metadata?["stderr"]?.stringValue ?? response.errorMessage ?? ""
            let stdoutTrunc = response.metadata?["stdout_truncated"]?.boolValue ?? false
            let stderrTrunc = response.metadata?["stderr_truncated"]?.boolValue ?? false
            let anyTrunc = response.metadata?["truncated"]?.boolValue ?? (stdoutTrunc || stderrTrunc)
            let captureLimit = response.metadata?["capture_limit_bytes"]?.intValue ?? (128 * 1024)
            let totalOut = response.metadata?["total_stdout_bytes"]?.intValue ?? stdout.utf8.count
            let totalErr = response.metadata?["total_stderr_bytes"]?.intValue ?? stderr.utf8.count
            let timedOut = response.metadata?["timed_out"]?.boolValue ?? false
            let remoteStarted = response.metadata?["remote_started_at_ms"]?.intValue.map(Int64.init)
            if let liveModel {
                await MainActor.run { liveModel.finish(exitCode: exitCode, truncated: anyTrunc) }
            }
            return TerminalExecutionResult(
                exitCode: exitCode,
                stdout: stdout,
                stderr: stderr,
                truncated: anyTrunc,
                stdoutTruncated: stdoutTrunc,
                stderrTruncated: stderrTrunc,
                totalStdoutBytes: totalOut,
                totalStderrBytes: totalErr,
                captureLimitBytes: captureLimit,
                timedOut: timedOut,
                remoteStartedAtMs: remoteStarted,
                effectiveWorkingDirectory: finalWD
            )
        } catch {
            if let liveModel {
                await MainActor.run { liveModel.finish(exitCode: 127, truncated: false) }
            }
            return TerminalExecutionResult(
                exitCode: 127, stdout: "", stderr: error.localizedDescription,
                truncated: false, stdoutTruncated: false, stderrTruncated: false,
                totalStdoutBytes: 0, totalStderrBytes: 0, captureLimitBytes: 128 * 1024,
                timedOut: false, remoteStartedAtMs: nil, effectiveWorkingDirectory: effectiveCWD
            )
        }
    }

    private func dispatchScreenCaptureToRemoteSSH(
        displayID: Int?,
        maxWidth: Int,
        format: String,
        label: String? = nil,
        savePath: String? = nil,
        stepID: UUID? = nil,
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        if let blockedReason = await remoteSSHDisplayFailClosedReason() {
            await record(transport: transport, operation: "screen.capture", target: "Remote SSH Display", outcome: .blocked, detail: blockedReason)
            return .error(blockedReason)
        }
        var args: [String: AgentVMJSONValue] = [
            "max_width": .int(maxWidth),
            "format": .string(format)
        ]
        if let displayID {
            args["display_id"] = .int(displayID)
        }
        do {
            let response = try await dispatchTargetRPC(
                method: "screen.capture",
                arguments: args,
                isRemoteSSH: true,
                timeoutSeconds: 20
            )
            guard response.ok,
                  let base64 = response.imageBase64,
                  let mimeType = response.imageMimeType else {
                let err = response.errorMessage ?? "\(RemoteTargetErrorCode.headlessNoDisplay.rawValue): Remote SSH screen.capture failed."
                await record(transport: transport, operation: "screen.capture", target: "Remote SSH Display", outcome: .failed, detail: err)
                return .error(err)
            }

            let logicalWidth = response.metadata?["logical_width"]?.intValue ?? 1920
            let logicalHeight = response.metadata?["logical_height"]?.intValue ?? 1080
            if logicalWidth > 0 && logicalHeight > 0 {
                lastRemoteSSHLogicalSize = CGSize(width: logicalWidth, height: logicalHeight)
            }
            let imageWidth = response.metadata?["image_width"]?.intValue ?? logicalWidth
            let imageHeight = response.metadata?["image_height"]?.intValue ?? logicalHeight
            let scaleFactor = response.metadata?["scale_factor"]?.doubleValue ?? 1.0
            let redacted = response.metadata?["redacted_window_count"]?.intValue ?? 0

            let persistence: (savedRel: String?, customSaved: String?, customError: String?, projectSlug: String?, runFolder: String?) = await MainActor.run {
                let mgr = projectWorkspaceManager
                let savedRel = mgr?.saveScreenshotCapture(
                    base64Data: base64,
                    mimeType: mimeType,
                    sourceLabel: "remote-ssh",
                    logicalWidth: logicalWidth,
                    logicalHeight: logicalHeight,
                    mode: .remoteSSH,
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
                    sourceLabel: "REMOTE SSH",
                    logicalWidth: logicalWidth,
                    logicalHeight: logicalHeight,
                    stepID: stepID,
                    actionLabel: "screen.capture (\(format))",
                    savedRelativePath: savedRel
                )
                hudController?.syncWithAuthority(actionSummary: "SSH screen.capture (\(imageWidth)x\(imageHeight))")
                return (projectRel, customPath, customErr, mgr?.activeProject.slug, mgr?.activeRun?.folderName)
            }
            if let customErr = persistence.customError {
                await record(transport: transport, operation: "screen.capture", target: savePath ?? "-", outcome: .blocked, detail: customErr)
                return .error("screen.capture failed to write save_path '\(savePath ?? "")': \(customErr)")
            }

            let capturedAt = ISO8601DateFormatter().string(from: Date())
            let captureGen = authority.displayStateSnapshot().generation
            authority.recordScreenCaptureCompleted(
                displayGeneration: captureGen,
                dimensions: ExecutionDisplaySize(width: logicalWidth, height: logicalHeight)
            )
            lastScreenCaptureDimensions = (
                imageWidth: imageWidth,
                imageHeight: imageHeight,
                logicalWidth: logicalWidth,
                logicalHeight: logicalHeight,
                displayGeneration: captureGen
            )
            let sshDisplayID = UInt32(response.metadata?["display_id"]?.intValue ?? 1)
            let captureID = recordCapturedFrameMetadata(
                displayID: sshDisplayID,
                logicalBounds: CGRect(x: 0, y: 0, width: logicalWidth, height: logicalHeight),
                imageWidth: imageWidth,
                imageHeight: imageHeight,
                regionRect: nil,
                displayGeneration: captureGen
            )
            var meta: [String: Any] = [
                "capture_id": captureID,
                "execution_target": "remote_ssh",
                "display_id": Int(sshDisplayID),
                "logical_width": logicalWidth,
                "logical_height": logicalHeight,
                "scale_factor": scaleFactor,
                "image_width": imageWidth,
                "image_height": imageHeight,
                "mime_type": mimeType,
                "redacted_window_count": redacted,
                "display_generation": captureGen,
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
                target: "Remote SSH Display",
                outcome: .succeeded,
                detail: "Captured Remote SSH \(imageWidth)x\(imageHeight) \(mimeType) over SSH."
            )
            return .ok(content: [
                .image(base64Data: base64, mimeType: mimeType),
                .text(metaText)
            ])
        } catch {
            await record(transport: transport, operation: "screen.capture", target: "Remote SSH Display", outcome: .failed, detail: error.localizedDescription)
            return .error(error.localizedDescription)
        }
    }

    private func dispatchGUIClickToRemoteSSH(
        x: Double,
        y: Double,
        button: String,
        modifiers: [String],
        summary: String,
        stepID: UUID?,
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        let response = await dispatchSimpleGUIActionToRemoteSSH(
            method: "gui.click",
            operation: "gui.click",
            targetSummary: "Remote SSH (\(Int(x)), \(Int(y)))",
            arguments: [
                "x": .double(x),
                "y": .double(y),
                "button": .string(button),
                "modifiers": .array(modifiers.map(AgentVMJSONValue.string))
            ],
            successText: "Clicked (\(Int(x)), \(Int(y))) [\(button)] on Remote SSH target.",
            summary: "SSH \(summary)",
            transport: transport
        )
        if response.status == "ok" {
            let sshSize = lastRemoteSSHLogicalSize
            await recordReticleAndFlightFrame(
                localPoint: CGPoint(x: x, y: y),
                logicalSize: sshSize,
                sourceLabel: "REMOTE SSH",
                actionLabel: summary,
                stepID: stepID,
                snapshotImage: nil
            )
            return .ok(structuredGUIActionJSON(
                action: "gui.click",
                x: x,
                y: y,
                extra: ["button": button, "modifiers": modifiers],
                executionTarget: "remote_ssh",
                displayID: 1,
                logicalWidth: Int(sshSize.width),
                logicalHeight: Int(sshSize.height),
                focusedApp: "remote-ssh"
            ))
        }
        return response
    }

    private func dispatchGUIScrollToRemoteSSH(
        x: Double,
        y: Double,
        deltaX: Int,
        deltaY: Int,
        summary: String,
        stepID: UUID?,
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        let response = await dispatchSimpleGUIActionToRemoteSSH(
            method: "gui.scroll",
            operation: "gui.scroll",
            targetSummary: "Remote SSH (\(Int(x)), \(Int(y)))",
            arguments: [
                "x": .double(x),
                "y": .double(y),
                "delta_x": .int(deltaX),
                "delta_y": .int(deltaY)
            ],
            successText: "Scrolled at (\(Int(x)), \(Int(y))) dx=\(deltaX) dy=\(deltaY) on Remote SSH target.",
            summary: "SSH \(summary)",
            transport: transport
        )
        if response.status == "ok" {
            let sshSize = lastRemoteSSHLogicalSize
            await recordReticleAndFlightFrame(
                localPoint: CGPoint(x: x, y: y),
                logicalSize: sshSize,
                sourceLabel: "REMOTE SSH",
                actionLabel: summary,
                stepID: stepID,
                snapshotImage: nil
            )
            return .ok(structuredGUIActionJSON(
                action: "gui.scroll",
                x: x,
                y: y,
                extra: ["delta_x": deltaX, "delta_y": deltaY],
                executionTarget: "remote_ssh",
                displayID: 1,
                logicalWidth: Int(sshSize.width),
                logicalHeight: Int(sshSize.height),
                focusedApp: "remote-ssh"
            ))
        }
        return response
    }

    private func dispatchGUIDragToRemoteSSH(
        startX: Double,
        startY: Double,
        endX: Double,
        endY: Double,
        points: [GUIWaypoint] = [],
        interpolation: String = "linear",
        button: String,
        durationMs: Int,
        summary: String,
        stepID: UUID?,
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        var rpcArgs: [String: AgentVMJSONValue] = [
            "start_x": .double(startX),
            "start_y": .double(startY),
            "end_x": .double(endX),
            "end_y": .double(endY),
            "interpolation": .string(interpolation),
            "button": .string(button),
            "duration_ms": .int(durationMs)
        ]
        if points.count >= 2 {
            rpcArgs["points"] = .array(points.map { .object(["x": .double($0.x), "y": .double($0.y)]) })
        }
        let response = await dispatchSimpleGUIActionToRemoteSSH(
            method: "gui.drag",
            operation: "gui.drag",
            targetSummary: "Remote SSH (\(Int(startX)), \(Int(startY))) -> (\(Int(endX)), \(Int(endY)))",
            arguments: rpcArgs,
            successText: "Dragged (\(Int(startX)), \(Int(startY))) -> (\(Int(endX)), \(Int(endY))) [\(button)] on Remote SSH target.",
            summary: "SSH \(summary)",
            transport: transport
        )
        if response.status == "ok" {
            let sshSize = lastRemoteSSHLogicalSize
            await recordReticleAndFlightFrame(
                localPoint: CGPoint(x: endX, y: endY),
                logicalSize: sshSize,
                sourceLabel: "REMOTE SSH",
                actionLabel: summary,
                stepID: stepID,
                snapshotImage: nil
            )
            return .ok(structuredGUIActionJSON(
                action: "gui.drag",
                x: endX,
                y: endY,
                extra: ["start_x": startX, "start_y": startY, "end_x": endX, "end_y": endY, "button": button, "duration_ms": durationMs],
                executionTarget: "remote_ssh",
                displayID: 1,
                logicalWidth: Int(sshSize.width),
                logicalHeight: Int(sshSize.height),
                focusedApp: "remote-ssh"
            ))
        }
        return response
    }

    func dispatchSimpleGUIActionToRemoteSSH(
        method: String,
        operation: String,
        targetSummary: String,
        arguments: [String: AgentVMJSONValue],
        successText: String,
        summary: String,
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        if let blockedReason = await remoteSSHDisplayFailClosedReason() {
            await record(transport: transport, operation: operation, target: targetSummary, outcome: .blocked, detail: blockedReason)
            return .error(blockedReason)
        }
        do {
            let response = try await dispatchTargetRPC(
                method: method,
                arguments: arguments,
                isRemoteSSH: true,
                timeoutSeconds: 15
            )
            if response.ok {
                if let w = response.metadata?["logical_width"]?.intValue,
                   let h = response.metadata?["logical_height"]?.intValue,
                   w > 0 && h > 0 {
                    lastRemoteSSHLogicalSize = CGSize(width: w, height: h)
                }
                await MainActor.run {
                    hudController?.syncWithAuthority(actionSummary: summary)
                }
                await record(transport: transport, operation: operation, target: targetSummary, outcome: .succeeded, detail: successText)
                return .ok(successText)
            } else {
                let err = response.errorMessage ?? "Remote SSH \(method) failed."
                await record(transport: transport, operation: operation, target: targetSummary, outcome: .failed, detail: err)
                return .error(err)
            }
        } catch {
            await record(transport: transport, operation: operation, target: targetSummary, outcome: .failed, detail: error.localizedDescription)
            return .error(error.localizedDescription)
        }
    }

    private func inspectRemoteTargetWindow(
        isRemoteSSH: Bool,
        point: CGPoint?,
        sensitivePolicy: SupervisedGUISensitiveAppPolicy
    ) async -> (
        appIdentifier: String?,
        appName: String?,
        sensitiveReason: String?,
        nonAllowlistedReason: String?,
        targetDescription: String
    ) {
        let modeLabel = isRemoteSSH ? "Remote SSH Target" : "Agent VM"
        var args: [String: AgentVMJSONValue] = [:]
        if let point {
            args["x"] = .double(Double(point.x))
            args["y"] = .double(Double(point.y))
        }
        guard let response = try? await dispatchTargetRPC(
            method: "gui.inspect_target",
            arguments: args,
            isRemoteSSH: isRemoteSSH,
            timeoutSeconds: 5
        ), response.ok else {
            return (nil, nil, nil, nil, modeLabel)
        }

        let appID = response.metadata?["target_identifier"]?.stringValue
            ?? response.metadata?["bundle_identifier"]?.stringValue
            ?? response.metadata?["wm_class"]?.stringValue
        let appName = response.metadata?["app_name"]?.stringValue
            ?? response.metadata?["window_title"]?.stringValue
        let cleanedID = appID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanedName = appName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveID = (cleanedID?.isEmpty == false) ? cleanedID : nil
        let effectiveName = (cleanedName?.isEmpty == false) ? cleanedName : nil
        guard effectiveID != nil || effectiveName != nil else {
            return (nil, nil, nil, nil, modeLabel)
        }

        let label = effectiveName ?? effectiveID ?? modeLabel
        let targetDesc = "\(label) (\(modeLabel))"
        let windowTitle = response.metadata?["window_title"]?.stringValue
        let sensitiveHit = sensitivePolicy.escalationReason(
            for: AntiSelfApprovalTarget(
                bundleIdentifier: effectiveID,
                processIdentifier: 0,
                processName: effectiveName,
                windowTitle: windowTitle
            )
        )
        let allowlisted: Bool
        if let activeScope = ScopedDispatchContext.current {
            allowlisted = activeScope.profile.isAppAllowed(identifier: effectiveID, name: effectiveName)
        } else {
            allowlisted = appAllowlistStore.isAllowedTargetApp(identifier: effectiveID, name: effectiveName)
        }
        let nonAllowlisted = allowlisted
            ? nil
            : "Open window '\(label)' on \(modeLabel) is not on Sherman St's allowlist."
        return (effectiveID, effectiveName, sensitiveHit, nonAllowlisted, targetDesc)
    }

    // MARK: - Approval-Gated File Bridge & Bounded Wait

    private static func isBlockedBridgeMacPath(_ components: [String]) -> Bool {
        let lowered = components.map { $0.lowercased() }
        if lowered.contains(".ssh") { return true }
        if lowered.count >= 2 && lowered[0] == "library" && lowered[1] == "keychains" { return true }
        if lowered.contains("keychains") { return true }
        return false
    }

    func handleBridgePushToTarget(
        operationID: String,
        arguments: [String: Any],
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        let acceptedAtMs = Self.nowEpochMs()
        guard Set(arguments.keys).isSubset(of: Set(["source_root", "relative_path", "target_path", "purpose", "idempotency_key"])),
              let sourceRoot = boundedString(arguments["source_root"], max: 64),
              ["workspace", "project", "home"].contains(sourceRoot),
              let relativePath = boundedString(arguments["relative_path"], max: 4_096),
              let targetPath = boundedString(arguments["target_path"], max: 4_096),
              let purpose = boundedString(arguments["purpose"], max: 512),
              let sourceComponents = ProjectWorkspaceSecurity.validatedRelativeComponents(relativePath),
              !sourceComponents.isEmpty,
              let normalizedTargetPath = validatedTargetRelativePath(targetPath, allowDot: false) else {
            await record(transport: transport, operation: "bridge.push_to_target", target: "-", outcome: .blocked, detail: "Invalid bridge.push_to_target arguments.")
            return .error("Invalid bridge.push_to_target arguments: source_root ('workspace'|'project'|'home'), relative_path, target_path, and purpose are required.")
        }
        let idempotencyKey: String?
        if let rawIdem = arguments["idempotency_key"] {
            guard let key = boundedString(rawIdem, max: 256) else {
                await record(transport: transport, operation: "bridge.push_to_target", target: normalizedTargetPath, outcome: .blocked, detail: "Invalid idempotency_key.")
                return .error("Invalid bridge.push_to_target arguments: invalid idempotency_key.")
            }
            idempotencyKey = key
        } else {
            idempotencyKey = nil
        }

        if Self.isBlockedBridgeMacPath(sourceComponents) {
            await record(transport: transport, operation: "bridge.push_to_target", target: "\(sourceRoot):/\(relativePath)", outcome: .blocked, detail: "Refused bridging credential directory (.ssh or Keychains).")
            return .error("Access denied: Sherman St blocks bridging credential directories (.ssh, Keychains).")
        }

        if let activeScope = ScopedDispatchContext.current {
            guard activeScope.profile.bridgePushEnabled else {
                let msg = "Bridge uploads are disabled for \(activeScope.connectionID.displayName) → \(activeScope.targetDisplayName)."
                await record(transport: transport, operation: "bridge.push_to_target", target: normalizedTargetPath, outcome: .denied, detail: msg)
                return .error(msg)
            }
        }
        let routing = await evaluateRouting(for: .bridgePushToTarget)
        let isSSH: Bool
        switch routing {
        case let .failClosed(reason):
            await record(transport: transport, operation: "bridge.push_to_target", target: normalizedTargetPath, outcome: .blocked, detail: reason)
            return .error(reason)
        case .dispatchToRemoteSSH:
            isSSH = true
        case .dispatchToGuestVM:
            isSSH = false
        case .executeOnHost, .dispatchToVirtualDisplay:
            return .error("bridge.push_to_target requires Remote SSH or Agent VM mode.")
        }

        // 1. Read descriptor-pinned host source bytes (O_NOFOLLOW) before approval so SHA-256 & size bind strictly.
        let fileData: Data
        if sourceRoot == "workspace" || sourceRoot == "project" {
            switch await resolveWorkspaceTarget(rootID: sourceRoot, path: relativePath, allowRootDot: false) {
            case let .invalid(err):
                await record(transport: transport, operation: "bridge.push_to_target", target: "\(sourceRoot):/\(relativePath)", outcome: .blocked, detail: err)
                return .error(err)
            case let .resolved(resolved):
                do {
                    fileData = try resolved.store.readFile(rootURL: resolved.rootURL, relativePath: resolved.scopedRelativePath, maxBytes: Self.maximumBridgeTransferBytes)
                } catch let fsErr as ProjectWorkspaceFSError {
                    let msg = fsErr.localizedDescription
                    let code = RemoteTargetErrorCode.classify(errorMessage: msg)
                    let formatted = msg.hasPrefix("\(code.rawValue):") ? msg : "\(code.rawValue): \(msg)"
                    await record(transport: transport, operation: "bridge.push_to_target", target: "\(sourceRoot):/\(relativePath)", outcome: .failed, detail: formatted)
                    return .error(formatted)
                } catch {
                    await record(transport: transport, operation: "bridge.push_to_target", target: "\(sourceRoot):/\(relativePath)", outcome: .failed, detail: "Host source read failed.")
                    return .error("Unable to read source file '\(relativePath)' safely in '\(sourceRoot)'.")
                }
            }
        } else {
            guard let mountedVolumeService,
                  let root = await mountedVolumeService.prepareOperationRoot(identifier: "home"),
                  let descriptor = try? root.descriptorRoot.openRegularFileForProtectedRead(pathComponents: sourceComponents) else {
                await record(transport: transport, operation: "bridge.push_to_target", target: "home:/\(relativePath)", outcome: .failed, detail: "Host home source file unavailable or symlink.")
                return .error("\(RemoteTargetErrorCode.pathNotFound.rawValue): Unable to open regular file '\(relativePath)' safely in 'home' (symlinks and missing files are rejected).")
            }
            var st = stat()
            if Darwin.fstat(descriptor.descriptor, &st) == 0,
               st.st_size > Int64(Self.maximumBridgeTransferBytes) {
                let msg = "\(RemoteTargetErrorCode.payloadTooLarge.rawValue): Source file 'home:/\(relativePath)' (\(st.st_size) bytes) exceeds 64 MiB bridge transfer limit."
                await record(transport: transport, operation: "bridge.push_to_target", target: "home:/\(relativePath)", outcome: .blocked, detail: msg)
                return .error(msg)
            }
            guard let bytes = readBoundedBytes(from: descriptor.descriptor, maxBytes: Self.maximumBridgeTransferBytes) else {
                let msg = "\(RemoteTargetErrorCode.payloadTooLarge.rawValue): Unable to read regular file 'home:/\(relativePath)' (exceeds 64 MiB bridge limit)."
                await record(transport: transport, operation: "bridge.push_to_target", target: "home:/\(relativePath)", outcome: .failed, detail: msg)
                return .error(msg)
            }
            if case .privateKey = PrivateKeyFormatProbe.inspect(bytes, inspectionAuthorized: true) {
                await record(transport: transport, operation: "bridge.push_to_target", target: "home:/\(relativePath)", outcome: .blocked, detail: "Refused bridging private key file.")
                return .error("Access denied: private key files cannot be bridged to remote targets.")
            }
            fileData = bytes
        }

        let sha256 = sha256Hex(fileData)
        let scopedTargetKey = ScopedDispatchContext.current?.targetID.instanceKey
        let (targetID, targetBadge, targetTint) = await MainActor.run { () -> (String, String, String) in
            if isSSH {
                let p = scopedTargetKey.flatMap { sshConnectionManager?.profile(forTargetID: $0) } ?? sshConnectionManager?.selectedProfile
                return (p?.id ?? "remote-ssh", "REMOTE SSH · \(p?.alias ?? "SSH")", "teal")
            } else {
                #if arch(arm64)
                let vm = scopedTargetKey.flatMap { key in agentVMManager?.vms.first { $0.id.lowercased() == key.lowercased() } } ?? agentVMManager?.activeVM
                return (vm?.id ?? "agent-vm", "AGENT VM · \(vm?.name ?? "VM")", "cyan")
                #else
                return ("agent-vm", "AGENT VM", "cyan")
                #endif
            }
        }

        let binding = ApprovalBinding.bridgeTransfer(
            direction: "push",
            sourceSHA256: sha256,
            sourceSize: UInt64(fileData.count),
            targetID: targetID,
            targetPath: normalizedTargetPath,
            purpose: purpose
        )
        let requirement = ApprovalRequirement.bridgeTransfer(
            direction: "push",
            targetID: targetID,
            targetPath: normalizedTargetPath,
            purpose: purpose
        )
        let uiMeta = ApprovalChallengeUIMetadata(executionTargetBadge: targetBadge, executionTargetTintKey: targetTint)
        let approved = await requestAndAwaitApproval(
            requestID: operationID,
            requirement: requirement,
            binding: binding,
            uiMetadata: uiMeta
        )
        guard approved else {
            await record(transport: transport, operation: "bridge.push_to_target", target: normalizedTargetPath, outcome: .denied, detail: "Bridge upload approval declined or expired.")
            return .error("File push to target denied or expired.")
        }

        // Stream binary chunks over 0x10 fileChunk + verify SHA-256 commit ack.
        let dispatchedAtMs = Self.nowEpochMs()
        do {
            let total = UInt64(fileData.count)
            if isSSH {
                guard let sshTransport = await MainActor.run(body: { () -> SSHGuestTransport? in
                    if let scopedTargetKey {
                        return sshConnectionManager?.transport(forTargetID: scopedTargetKey)
                    }
                    return sshConnectionManager?.currentTransport
                }) else {
                    return .error("\(RemoteTargetErrorCode.agentUnreachable.rawValue): Remote SSH disconnected before upload.")
                }
                let manager = self.sshConnectionManager
                let ack = try await sshTransport.pushBinaryData(
                    fileData,
                    transferID: operationID,
                    targetPath: normalizedTargetPath,
                    expectedSHA256: sha256,
                    onProgress: { sent in
                        Task { @MainActor in
                            manager?.updateTransferProgress(BridgeTransferProgress(
                                transferID: operationID,
                                direction: "push",
                                fileName: normalizedTargetPath,
                                bytesTransferred: sent,
                                totalBytes: total
                            ))
                        }
                    }
                )
                await MainActor.run { manager?.updateTransferProgress(nil) }
                let completedAtMs = Self.nowEpochMs()
                await record(transport: transport, operation: "bridge.push_to_target", target: normalizedTargetPath, outcome: .succeeded, detail: "Pushed \(fileData.count) bytes (SHA-256 verified).")
                var payload: [String: Any] = [
                    "status": "ok",
                    "request_id": operationID,
                    "accepted_at_ms": acceptedAtMs,
                    "dispatched_at_ms": dispatchedAtMs,
                    "completed_at_ms": completedAtMs,
                    "direction": "push",
                    "target_path": normalizedTargetPath,
                    "bytes_transferred": fileData.count,
                    "sha256": ack.sha256 ?? sha256,
                    "committed": ack.committed
                ]
                if let idempotencyKey { payload["idempotency_key"] = idempotencyKey }
                let data = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .prettyPrinted])) ?? Data()
                return .ok(String(data: data, encoding: .utf8) ?? "{}")
            } else {
                #if arch(arm64)
                guard let agentVMManager else { return .error("Agent VM manager is unavailable.") }
                let ack = try await agentVMManager.pushBinaryData(
                    fileData,
                    transferID: operationID,
                    targetPath: normalizedTargetPath,
                    expectedSHA256: sha256
                )
                let completedAtMs = Self.nowEpochMs()
                await record(transport: transport, operation: "bridge.push_to_target", target: normalizedTargetPath, outcome: .succeeded, detail: "Pushed \(fileData.count) bytes to Agent VM (SHA-256 verified).")
                var payload: [String: Any] = [
                    "status": "ok",
                    "request_id": operationID,
                    "accepted_at_ms": acceptedAtMs,
                    "dispatched_at_ms": dispatchedAtMs,
                    "completed_at_ms": completedAtMs,
                    "direction": "push",
                    "target_path": normalizedTargetPath,
                    "bytes_transferred": fileData.count,
                    "sha256": ack.sha256 ?? sha256,
                    "committed": ack.committed
                ]
                if let idempotencyKey { payload["idempotency_key"] = idempotencyKey }
                let data = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .prettyPrinted])) ?? Data()
                return .ok(String(data: data, encoding: .utf8) ?? "{}")
                #else
                return .error("Agent VM requires Apple Silicon arm64.")
                #endif
            }
        } catch {
            await MainActor.run { sshConnectionManager?.updateTransferProgress(nil) }
            await record(transport: transport, operation: "bridge.push_to_target", target: normalizedTargetPath, outcome: .failed, detail: error.localizedDescription)
            return .error(error.localizedDescription)
        }
    }

    func handleBridgePullFromTarget(
        operationID: String,
        arguments: [String: Any],
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        let acceptedAtMs = Self.nowEpochMs()
        guard Set(arguments.keys).isSubset(of: Set(["target_path", "destination_root", "relative_path", "purpose", "idempotency_key"])),
              let targetPath = boundedString(arguments["target_path"], max: 4_096),
              let destRoot = boundedString(arguments["destination_root"], max: 64),
              (destRoot == "workspace" || destRoot == "project"),
              let relativePath = boundedString(arguments["relative_path"], max: 4_096),
              let purpose = boundedString(arguments["purpose"], max: 512),
              let normalizedTargetPath = validatedTargetRelativePath(targetPath, allowDot: false) else {
            await record(transport: transport, operation: "bridge.pull_from_target", target: "-", outcome: .blocked, detail: "Invalid bridge.pull_from_target arguments.")
            return .error("Invalid bridge.pull_from_target arguments: target_path, destination_root ('workspace'|'project'), relative_path, and purpose are required.")
        }
        let idempotencyKey: String?
        if let rawIdem = arguments["idempotency_key"] {
            guard let key = boundedString(rawIdem, max: 256) else {
                await record(transport: transport, operation: "bridge.pull_from_target", target: normalizedTargetPath, outcome: .blocked, detail: "Invalid idempotency_key.")
                return .error("Invalid bridge.pull_from_target arguments: invalid idempotency_key.")
            }
            idempotencyKey = key
        } else {
            idempotencyKey = nil
        }

        let resolvedDest: ResolvedWorkspaceTarget
        switch await resolveWorkspaceTarget(rootID: destRoot, path: relativePath, allowRootDot: false) {
        case let .invalid(err):
            await record(transport: transport, operation: "bridge.pull_from_target", target: "\(destRoot):/\(relativePath)", outcome: .blocked, detail: err)
            return .error(err)
        case let .resolved(resolved):
            resolvedDest = resolved
        }

        if let activeScope = ScopedDispatchContext.current {
            guard activeScope.profile.bridgePullEnabled else {
                let msg = "Bridge downloads are disabled for \(activeScope.connectionID.displayName) → \(activeScope.targetDisplayName)."
                await record(transport: transport, operation: "bridge.pull_from_target", target: normalizedTargetPath, outcome: .denied, detail: msg)
                return .error(msg)
            }
        }
        let routing = await evaluateRouting(for: .bridgePullFromTarget)
        let isSSH: Bool
        switch routing {
        case let .failClosed(reason):
            await record(transport: transport, operation: "bridge.pull_from_target", target: normalizedTargetPath, outcome: .blocked, detail: reason)
            return .error(reason)
        case .dispatchToRemoteSSH:
            isSSH = true
        case .dispatchToGuestVM:
            isSSH = false
        case .executeOnHost, .dispatchToVirtualDisplay:
            return .error("bridge.pull_from_target requires Remote SSH or Agent VM mode.")
        }

        // Pull into isolated memory buffer first so we can verify SHA-256 and exact byte count BEFORE requesting host disk write approval.
        let scopedPullTargetKey = ScopedDispatchContext.current?.targetID.instanceKey
        let dispatchedAtMs = Self.nowEpochMs()
        let downloaded: (data: Data, sha256: String)
        do {
            if isSSH {
                guard let sshTransport = await MainActor.run(body: { () -> SSHGuestTransport? in
                    if let scopedPullTargetKey {
                        return sshConnectionManager?.transport(forTargetID: scopedPullTargetKey)
                    }
                    return sshConnectionManager?.currentTransport
                }) else {
                    return .error("\(RemoteTargetErrorCode.agentUnreachable.rawValue): Remote SSH disconnected.")
                }
                let manager = self.sshConnectionManager
                downloaded = try await sshTransport.pullBinaryData(
                    transferID: operationID,
                    targetPath: normalizedTargetPath,
                    onProgress: { received, total in
                        Task { @MainActor in
                            manager?.updateTransferProgress(BridgeTransferProgress(
                                transferID: operationID,
                                direction: "pull",
                                fileName: normalizedTargetPath,
                                bytesTransferred: received,
                                totalBytes: total ?? received
                            ))
                        }
                    }
                )
                await MainActor.run { manager?.updateTransferProgress(nil) }
            } else {
                #if arch(arm64)
                guard let agentVMManager else { return .error("Agent VM manager is unavailable.") }
                downloaded = try await agentVMManager.pullBinaryData(
                    transferID: operationID,
                    targetPath: normalizedTargetPath
                )
                #else
                return .error("Agent VM requires Apple Silicon arm64.")
                #endif
            }
        } catch {
            await MainActor.run { sshConnectionManager?.updateTransferProgress(nil) }
            await record(transport: transport, operation: "bridge.pull_from_target", target: normalizedTargetPath, outcome: .failed, detail: error.localizedDescription)
            return .error(error.localizedDescription)
        }

        guard downloaded.data.count <= Self.maximumBridgeTransferBytes else {
            return .error("Pulled file exceeds 64 MiB bridge transfer bound.")
        }

        let (targetID, targetBadge, targetTint) = await MainActor.run { () -> (String, String, String) in
            if isSSH {
                let p = scopedPullTargetKey.flatMap { sshConnectionManager?.profile(forTargetID: $0) } ?? sshConnectionManager?.selectedProfile
                return (p?.id ?? "remote-ssh", "REMOTE SSH · \(p?.alias ?? "SSH")", "teal")
            } else {
                #if arch(arm64)
                let vm = scopedPullTargetKey.flatMap { key in agentVMManager?.vms.first { $0.id.lowercased() == key.lowercased() } } ?? agentVMManager?.activeVM
                return (vm?.id ?? "agent-vm", "AGENT VM · \(vm?.name ?? "VM")", "cyan")
                #else
                return ("agent-vm", "AGENT VM", "cyan")
                #endif
            }
        }

        let binding = ApprovalBinding.bridgeTransfer(
            direction: "pull",
            sourceSHA256: downloaded.sha256,
            sourceSize: UInt64(downloaded.data.count),
            targetID: targetID,
            targetPath: normalizedTargetPath,
            purpose: purpose
        )
        let requirement = ApprovalRequirement.bridgeTransfer(
            direction: "pull",
            targetID: targetID,
            targetPath: normalizedTargetPath,
            purpose: purpose
        )
        let uiMeta = ApprovalChallengeUIMetadata(executionTargetBadge: targetBadge, executionTargetTintKey: targetTint)
        let approved = await requestAndAwaitApproval(
            requestID: operationID,
            requirement: requirement,
            binding: binding,
            uiMetadata: uiMeta
        )
        guard approved else {
            await record(transport: transport, operation: "bridge.pull_from_target", target: normalizedTargetPath, outcome: .denied, detail: "Bridge download approval declined or expired (zero host bytes written).")
            return .error("File pull from target denied or expired; nothing written to host Mac.")
        }

        do {
            try resolvedDest.store.writeFileAtomic(
                rootURL: resolvedDest.rootURL,
                relativePath: resolvedDest.scopedRelativePath,
                data: downloaded.data,
                ensureDirectories: true
            )
            await MainActor.run {
                resolvedDest.manager.refreshActiveListings()
            }
            await record(transport: transport, operation: "bridge.pull_from_target", target: "\(destRoot):/\(relativePath)", outcome: .succeeded, detail: "Pulled \(downloaded.data.count) bytes (SHA-256 verified) to host workspace.")
            let completedAtMs = Self.nowEpochMs()
            var payload: [String: Any] = [
                "status": "ok",
                "request_id": operationID,
                "accepted_at_ms": acceptedAtMs,
                "dispatched_at_ms": dispatchedAtMs,
                "completed_at_ms": completedAtMs,
                "direction": "pull",
                "target_path": normalizedTargetPath,
                "destination_root": destRoot,
                "relative_path": relativePath,
                "bytes_transferred": downloaded.data.count,
                "sha256": downloaded.sha256
            ]
            if let idempotencyKey { payload["idempotency_key"] = idempotencyKey }
            let data = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .prettyPrinted])) ?? Data()
            return .ok(String(data: data, encoding: .utf8) ?? "{}")
        } catch {
            await record(transport: transport, operation: "bridge.pull_from_target", target: "\(destRoot):/\(relativePath)", outcome: .failed, detail: "Host atomic write failed after pull.")
            return .error("Failed to commit pulled file to host '\(destRoot):/\(relativePath)': \(error)")
        }
    }

    private func handleSessionWait(
        arguments: [String: Any],
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        guard Set(arguments.keys) == Set(["seconds"]),
              let seconds = integerArgument(arguments["seconds"], min: 1, max: 30) else {
            await record(transport: transport, operation: "session.wait", target: "-", outcome: .blocked, detail: "Invalid session.wait seconds (1...30).")
            return .error("Invalid session.wait arguments: seconds must be an integer between 1 and 30.")
        }
        try? await Task.sleep(nanoseconds: UInt64(seconds) * 1_000_000_000)
        await record(transport: transport, operation: "session.wait", target: "\(seconds)s", outcome: .succeeded, detail: "Bounded wait completed (\(seconds)s, approval-free).")
        let payload: [String: Any] = [
            "status": "ok",
            "waited_seconds": seconds
        ]
        let data = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .prettyPrinted])) ?? Data()
        return .ok(String(data: data, encoding: .utf8) ?? "{}")
    }

    func record(
        transport: ActivityTransport,
        operation: String,
        target: String,
        outcome: ActivityOutcome,
        detail: String
    ) async {
        let activeScope = ScopedDispatchContext.current
        await MainActor.run {
            activityLog.record(
                transport: transport,
                operation: operation,
                targetSummary: target,
                outcome: outcome,
                detail: detail,
                connectionIDRaw: activeScope?.connectionID.rawValue,
                connectionDisplayName: activeScope?.connectionID.displayName,
                targetIDRaw: activeScope?.targetID.rawValue,
                targetDisplayName: activeScope?.targetDisplayName
            )
        }
    }
}
