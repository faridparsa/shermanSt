import AppKit
import CoreGraphics
import Foundation
import ShermanStCore

extension CanonicalToolDispatcher {

    // MARK: - Phase 2: App & Window Lifecycle

    func handleAppList(
        arguments: [String: Any],
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        guard arguments.isEmpty else {
            return .error("app.list accepts no arguments.")
        }
        let routing = await evaluateRouting(for: .appList)
        if case let .failClosed(reason) = routing {
            return .error(reason)
        }
        if routing == .dispatchToGuestVM || routing == .dispatchToRemoteSSH {
            return await dispatchForwardedGuestJSON(
                operation: "app.list",
                operationID: UUID().uuidString.lowercased(),
                arguments: arguments,
                isRemoteSSH: (routing == .dispatchToRemoteSSH),
                targetLabel: "Running Apps",
                transport: transport
            )
        }

        let scope = ScopedDispatchContext.current
        let (appCount, data): (Int, Data) = await MainActor.run {
            let sensitivePolicy = currentScopeSensitivePolicy()
            let vBounds = (virtualDisplayManager?.isReady == true) ? virtualDisplayManager?.virtualBounds : nil
            let boundPID = BackgroundAppSessionManager.shared.boundApp?.pid
            let apps = WindowManagementService.listApplications(
                profile: scope?.profile,
                allowlistStore: appAllowlistStore,
                sensitivePolicy: sensitivePolicy,
                virtualDisplayBounds: vBounds,
                boundPID: boundPID
            )
            let payload: [String: Any] = [
                "status": "ok",
                "app_count": apps.count,
                "applications": apps
            ]
            let encoded = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .prettyPrinted])) ?? Data()
            return (apps.count, encoded)
        }
        await record(transport: transport, operation: "app.list", target: "Running Apps", outcome: .succeeded, detail: "Listed \(appCount) regular application(s).")
        return .ok(String(data: data, encoding: .utf8) ?? "{}")
    }

    func handleAppQuit(
        operationID: String,
        arguments: [String: Any],
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        guard Set(arguments.keys).isSubset(of: Set(["bundle_identifier", "force"])),
              let bundleID = boundedString(arguments["bundle_identifier"], max: 255),
              AppAllowlistStore.isValidBundleIdentifier(bundleID) else {
            return .error("Invalid app.quit arguments: reverse-DNS bundle_identifier required.")
        }
        let force = arguments["force"].flatMap { booleanArgument($0) } ?? false

        let routing = await evaluateRouting(for: .appQuit)
        if case let .failClosed(reason) = routing { return .error(reason) }
        if routing == .dispatchToGuestVM || routing == .dispatchToRemoteSSH {
            if let denial = await authorizeGUIAction(
                operationID: operationID,
                operationName: "app.quit",
                actionSummary: "app.quit \(bundleID)\(force ? " (force)" : "")",
                point: nil,
                checkAntiSelfApproval: false,
                destructiveReason: "Quit remote application '\(bundleID)'\(force ? " [FORCE]" : "").",
                isVirtualDisplay: false,
                transport: transport
            ) {
                return .error(denial)
            }
            return await dispatchForwardedGuestJSON(
                operation: "app.quit",
                operationID: operationID,
                arguments: arguments,
                isRemoteSSH: (routing == .dispatchToRemoteSSH),
                targetLabel: bundleID,
                transport: transport
            )
        }

        let scope = ScopedDispatchContext.current
        let validated = await MainActor.run {
            WindowManagementService.validateQuitTarget(
                bundleIdentifier: bundleID,
                profile: scope?.profile,
                allowlistStore: appAllowlistStore
            )
        }
        let targetApp: NSRunningApplication
        switch validated {
        case let .failure(err):
            await record(transport: transport, operation: "app.quit", target: bundleID, outcome: .blocked, detail: err.localizedDescription)
            return .error(err.localizedDescription)
        case let .success(app):
            targetApp = app
        }

        let isBoundTarget = await MainActor.run { BackgroundAppSessionManager.shared.boundApp?.pid == targetApp.processIdentifier }
        let escalationReason: String? = (force || !isBoundTarget)
            ? "Quit application '\(targetApp.localizedName ?? bundleID)' (\(bundleID))\(force ? " [FORCE]" : "")."
            : nil

        if let denial = await authorizeGUIAction(
            operationID: operationID,
            operationName: "app.quit",
            actionSummary: "app.quit \(bundleID)\(force ? " (force)" : "")",
            point: nil,
            checkAntiSelfApproval: true,
            destructiveReason: escalationReason,
            isVirtualDisplay: (routing == .dispatchToVirtualDisplay),
            transport: transport
        ) {
            return .error(denial)
        }

        let ok = await MainActor.run { force ? targetApp.forceTerminate() : targetApp.terminate() }
        if !ok {
            await record(transport: transport, operation: "app.quit", target: bundleID, outcome: .failed, detail: "macOS declined quit for '\(bundleID)'.")
            return .error("Unable to quit '\(bundleID)'\(force ? "" : " cleanly (retry with force: true if unresponsive)").")
        }
        await record(transport: transport, operation: "app.quit", target: bundleID, outcome: .succeeded, detail: "Quit '\(bundleID)'\(force ? " (forced)" : "").")
        return .ok("{\"status\":\"ok\",\"action\":\"app.quit\",\"bundle_identifier\":\"\(bundleID)\",\"force\":\(force)}")
    }

    func handleWindowList(
        operationID: String,
        arguments: [String: Any],
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        guard Set(arguments.keys).isSubset(of: Set(["app_bundle_id", "include_minimized"])) else {
            return .error("Invalid window.list arguments.")
        }
        let appBundleID = arguments["app_bundle_id"].flatMap { boundedString($0, max: 255) }
        let includeMinimized = arguments["include_minimized"].flatMap { booleanArgument($0) } ?? false

        let routing = await evaluateRouting(for: .windowList)
        if case let .failClosed(reason) = routing { return .error(reason) }
        if routing == .dispatchToGuestVM || routing == .dispatchToRemoteSSH {
            if let denial = await authorizeGUIAction(
                operationID: operationID,
                operationName: "window.list",
                actionSummary: "window.list",
                point: nil,
                checkAntiSelfApproval: false,
                destructiveReason: nil,
                isVirtualDisplay: false,
                transport: transport
            ) {
                return .error(denial)
            }
            return await dispatchForwardedGuestJSON(
                operation: "window.list",
                operationID: operationID,
                arguments: arguments,
                isRemoteSSH: (routing == .dispatchToRemoteSSH),
                targetLabel: appBundleID ?? "all windows",
                transport: transport
            )
        }

        if let denial = await authorizeGUIAction(
            operationID: operationID,
            operationName: "window.list",
            actionSummary: "window.list",
            point: nil,
            checkAntiSelfApproval: false,
            destructiveReason: nil,
            isVirtualDisplay: (routing == .dispatchToVirtualDisplay),
            transport: transport
        ) {
            return .error(denial)
        }

        let windows: [ManagedWindowDescriptor] = await MainActor.run {
            let sensitivePolicy = currentScopeSensitivePolicy()
            return WindowManagementService.listWindows(
                appBundleID: appBundleID,
                includeMinimized: includeMinimized,
                virtualDisplayID: virtualDisplayManager?.virtualDisplayID,
                virtualDisplayBounds: (virtualDisplayManager?.isReady == true) ? virtualDisplayManager?.virtualBounds : nil,
                sensitivePolicy: sensitivePolicy
            )
        }

        let payload: [String: Any] = [
            "status": "ok",
            "window_count": windows.count,
            "windows": windows.map { $0.asJSONDictionary() }
        ]
        let data = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .prettyPrinted])) ?? Data()
        await record(transport: transport, operation: "window.list", target: appBundleID ?? "all windows", outcome: .succeeded, detail: "Listed \(windows.count) window(s).")
        return .ok(String(data: data, encoding: .utf8) ?? "{}")
    }

    func handleWindowFocus(operationID: String, arguments: [String: Any], transport: ActivityTransport) async -> ToolDispatchResponse {
        await performWindowMutation(operationID: operationID, operation: .windowFocus, opName: "window.focus", arguments: arguments, transport: transport)
    }

    func handleWindowMove(operationID: String, arguments: [String: Any], transport: ActivityTransport) async -> ToolDispatchResponse {
        await performWindowMutation(operationID: operationID, operation: .windowMove, opName: "window.move", arguments: arguments, transport: transport)
    }

    func handleWindowResize(operationID: String, arguments: [String: Any], transport: ActivityTransport) async -> ToolDispatchResponse {
        await performWindowMutation(operationID: operationID, operation: .windowResize, opName: "window.resize", arguments: arguments, transport: transport)
    }

    func handleWindowMinimize(operationID: String, arguments: [String: Any], transport: ActivityTransport) async -> ToolDispatchResponse {
        await performWindowMutation(operationID: operationID, operation: .windowMinimize, opName: "window.minimize", arguments: arguments, transport: transport)
    }

    private func performWindowMutation(
        operationID: String,
        operation: RemoteOperation,
        opName: String,
        arguments: [String: Any],
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        let windowID = arguments["window_id"].flatMap { integerArgument($0, min: 1, max: Int(UInt32.max)) }
        let appBundleID = arguments["app_bundle_id"].flatMap { boundedString($0, max: 255) }
        let titleContains = arguments["title_contains"].flatMap { boundedString($0, max: 256) }
        guard windowID != nil || appBundleID != nil else {
            return .error("Invalid \(opName) arguments: window_id or app_bundle_id required.")
        }

        let routing = await evaluateRouting(for: operation)
        if case let .failClosed(reason) = routing { return .error(reason) }
        if routing == .dispatchToGuestVM || routing == .dispatchToRemoteSSH {
            if let denial = await authorizeGUIAction(
                operationID: operationID,
                operationName: opName,
                actionSummary: "\(opName) (\(appBundleID ?? "window:\(windowID ?? 0)"))",
                point: nil,
                checkAntiSelfApproval: false,
                destructiveReason: nil,
                isVirtualDisplay: false,
                transport: transport
            ) {
                return .error(denial)
            }
            return await dispatchForwardedGuestJSON(
                operation: opName,
                operationID: operationID,
                arguments: arguments,
                isRemoteSSH: (routing == .dispatchToRemoteSSH),
                targetLabel: appBundleID ?? "window:\(windowID ?? 0)",
                transport: transport
            )
        }

        if let denial = await authorizeGUIAction(
            operationID: operationID,
            operationName: opName,
            actionSummary: "\(opName) (\(appBundleID ?? "window:\(windowID ?? 0)"))",
            point: nil,
            checkAntiSelfApproval: true,
            destructiveReason: nil,
            isVirtualDisplay: (routing == .dispatchToVirtualDisplay),
            transport: transport
        ) {
            return .error(denial)
        }

        let dest = arguments["destination"] as? String
        let tx = arguments["x"].flatMap { coordinateArgument($0) }
        let ty = arguments["y"].flatMap { coordinateArgument($0) }
        let resizeWidth: Double?
        let resizeHeight: Double?
        if operation == .windowResize {
            guard let width = doubleArgument(arguments["width"], min: 100, max: 7_680),
                  let height = doubleArgument(arguments["height"], min: 100, max: 4_320) else {
                return .error("Invalid width/height for window.resize.")
            }
            resizeWidth = width
            resizeHeight = height
        } else {
            resizeWidth = nil
            resizeHeight = nil
        }
        let minimizedFlag = arguments["minimized"].flatMap { booleanArgument($0) } ?? true

        let scope = ScopedDispatchContext.current
        let controlResult = await executeWindowControlOnMainActor(
            operation: operation,
            opName: opName,
            windowID: windowID,
            appBundleID: appBundleID,
            titleContains: titleContains,
            profile: scope?.profile,
            destination: dest,
            x: tx,
            y: ty,
            resizeWidth: resizeWidth,
            resizeHeight: resizeHeight,
            minimized: minimizedFlag
        )

        switch controlResult {
        case let .failure(err):
            let msg = err.localizedDescription
            let outcome: ActivityOutcome = (err.domain == "ShermanSt.WindowManagement" && err.code == 12) ? .blocked : .failed
            await record(transport: transport, operation: opName, target: appBundleID ?? "-", outcome: outcome, detail: msg)
            return .error(msg)
        case let .success(ok):
            await record(transport: transport, operation: opName, target: ok.descriptor.appBundleID, outcome: .succeeded, detail: "\(opName) succeeded on window \(ok.descriptor.windowID).")
            return .ok(String(data: ok.jsonData, encoding: .utf8) ?? "{}")
        }
    }

    @MainActor
    private func executeWindowControlOnMainActor(
        operation: RemoteOperation,
        opName: String,
        windowID: Int?,
        appBundleID: String?,
        titleContains: String?,
        profile: ScopedConnectionTargetProfile?,
        destination: String?,
        x: Double?,
        y: Double?,
        resizeWidth: Double?,
        resizeHeight: Double?,
        minimized: Bool
    ) async -> Result<(descriptor: ManagedWindowDescriptor, jsonData: Data), NSError> {
        let sp = currentScopeSensitivePolicy()
        let resolved = WindowManagementService.resolveAllowlistedAXWindow(
            windowID: windowID,
            appBundleID: appBundleID,
            titleContains: titleContains,
            profile: profile,
            allowlistStore: appAllowlistStore,
            sensitivePolicy: sp,
            virtualDisplayID: virtualDisplayManager?.virtualDisplayID,
            virtualDisplayBounds: (virtualDisplayManager?.isReady == true) ? virtualDisplayManager?.virtualBounds : nil
        )

        let app: NSRunningApplication
        let axWindow: AXUIElement
        let descriptor: ManagedWindowDescriptor
        switch resolved {
        case let .failure(err):
            return .failure(err)
        case let .success(tuple):
            (app, axWindow, descriptor) = tuple
        }

        var responsePayload: [String: Any] = [
            "status": "ok",
            "action": opName,
            "window_id": descriptor.windowID,
            "app_bundle_id": descriptor.appBundleID
        ]

        switch operation {
        case .windowFocus:
            guard WindowManagementService.focusWindow(app: app, window: axWindow) else {
                return .failure(NSError(domain: "ShermanSt.WindowManagement", code: 30, userInfo: [NSLocalizedDescriptionKey: "Unable to focus target window."]))
            }
        case .windowMove:
            let moveRes = await WindowManagementService.moveWindow(
                app: app,
                window: axWindow,
                x: x,
                y: y,
                destination: destination,
                virtualDisplayManager: virtualDisplayManager
            )
            switch moveRes {
            case let .failure(err): return .failure(err)
            case let .success(pt):
                responsePayload["x"] = Double(pt.x)
                responsePayload["y"] = Double(pt.y)
                if let destination { responsePayload["destination"] = destination }
            }
        case .windowResize:
            guard let width = resizeWidth, let height = resizeHeight else {
                return .failure(NSError(domain: "ShermanSt.WindowManagement", code: 31, userInfo: [NSLocalizedDescriptionKey: "Invalid width/height for window.resize."]))
            }
            let res = WindowManagementService.resizeWindow(window: axWindow, descriptor: descriptor, width: width, height: height)
            switch res {
            case let .failure(err): return .failure(err)
            case let .success(sz):
                responsePayload["width"] = Double(sz.width)
                responsePayload["height"] = Double(sz.height)
            }
        case .windowMinimize:
            guard WindowManagementService.minimizeWindow(window: axWindow, minimized: minimized) else {
                return .failure(NSError(domain: "ShermanSt.WindowManagement", code: 32, userInfo: [NSLocalizedDescriptionKey: "Unable to update minimized state for target window."]))
            }
            responsePayload["minimized"] = minimized
        default:
            break
        }

        let data = (try? JSONSerialization.data(withJSONObject: responsePayload, options: [.sortedKeys, .prettyPrinted])) ?? Data()
        return .success((descriptor, data))
    }

    // MARK: - Phase 3: Isolated Agent Clipboard (clipboard.read / clipboard.write)

    func handleClipboardRead(
        operationID: String,
        arguments: [String: Any],
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        guard Set(arguments.keys).isSubset(of: Set(["scope"])) else {
            return .error("Invalid clipboard.read arguments.")
        }
        let clipScope = (arguments["scope"] as? String) ?? "agent"
        guard clipScope == "agent" || clipScope == "host" else {
            return .error("Invalid clipboard.read scope (expected 'agent' or 'host').")
        }

        let routing = await evaluateRouting(for: .clipboardRead)
        if case let .failClosed(reason) = routing { return .error(reason) }

        let hostReason: String? = (clipScope == "host")
            ? "Read user's personal macOS clipboard (NSPasteboard.general)."
            : nil

        if let denial = await authorizeGUIAction(
            operationID: operationID,
            operationName: "clipboard.read",
            actionSummary: "clipboard.read (scope=\(clipScope))",
            point: nil,
            checkAntiSelfApproval: false,
            destructiveReason: hostReason,
            isAgentVM: (routing == .dispatchToGuestVM),
            isRemoteSSH: (routing == .dispatchToRemoteSSH),
            isVirtualDisplay: (routing == .dispatchToVirtualDisplay),
            transport: transport
        ) {
            return .error(denial)
        }

        let profileScopeID = ScopedDispatchContext.current?.scopeID ?? .defaultScope
        if clipScope == "agent" {
            let text = IsolatedAgentClipboardStore.shared.read(scopeID: profileScopeID)
            await record(transport: transport, operation: "clipboard.read", target: "agent:\(profileScopeID.rawValue)", outcome: .succeeded, detail: "Read \(text.utf8.count) byte(s) from isolated agent clipboard.")
            let payload: [String: Any] = [
                "status": "ok",
                "scope": "agent",
                "byte_count": text.utf8.count,
                "text": text
            ]
            let data = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .prettyPrinted])) ?? Data()
            return .ok(String(data: data, encoding: .utf8) ?? "{}")
        }

        let hostText: String = await MainActor.run {
            NSPasteboard.general.string(forType: .string) ?? ""
        }
        let bounded = hostText.count > IsolatedAgentClipboardStore.maximumTextLength
            ? String(hostText.prefix(IsolatedAgentClipboardStore.maximumTextLength))
            : hostText
        let keyProbe = PrivateKeyFormatProbe.inspect(Data(bounded.utf8), inspectionAuthorized: true)
        let looksSecret: Bool = {
            if case .privateKey = keyProbe { return true }
            let lower = bounded.lowercased()
            return lower.contains("-----begin ") || lower.contains("password=") || lower.contains("api_key=")
        }()

        await record(transport: transport, operation: "clipboard.read", target: "host:NSPasteboard.general", outcome: .succeeded, detail: "Read \(bounded.utf8.count) byte(s) from approved host clipboard (sensitive_flag=\(looksSecret)).")
        let payload: [String: Any] = [
            "status": "ok",
            "scope": "host",
            "byte_count": bounded.utf8.count,
            "sensitive_detected": looksSecret,
            "text": looksSecret ? "<redacted: clipboard content resembles secret or private key>" : bounded
        ]
        let data = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .prettyPrinted])) ?? Data()
        return .ok(String(data: data, encoding: .utf8) ?? "{}")
    }

    func handleClipboardWrite(
        operationID: String,
        arguments: [String: Any],
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        guard Set(arguments.keys).isSubset(of: Set(["text", "scope"])),
              let text = boundedString(arguments["text"], max: IsolatedAgentClipboardStore.maximumTextLength) else {
            return .error("Invalid clipboard.write arguments: text (1...65,536 chars) required.")
        }
        let clipScope = (arguments["scope"] as? String) ?? "agent"
        guard clipScope == "agent" || clipScope == "host" else {
            return .error("Invalid clipboard.write scope (expected 'agent' or 'host').")
        }

        let routing = await evaluateRouting(for: .clipboardWrite)
        if case let .failClosed(reason) = routing { return .error(reason) }

        let hostReason: String? = (clipScope == "host")
            ? "Write \(text.utf8.count) byte(s) to user's personal macOS clipboard."
            : nil

        if let denial = await authorizeGUIAction(
            operationID: operationID,
            operationName: "clipboard.write",
            actionSummary: "clipboard.write (scope=\(clipScope), \(text.count) chars)",
            point: nil,
            checkAntiSelfApproval: false,
            destructiveReason: hostReason,
            isAgentVM: (routing == .dispatchToGuestVM),
            isRemoteSSH: (routing == .dispatchToRemoteSSH),
            isVirtualDisplay: (routing == .dispatchToVirtualDisplay),
            transport: transport
        ) {
            return .error(denial)
        }

        let profileScopeID = ScopedDispatchContext.current?.scopeID ?? .defaultScope
        if clipScope == "agent" {
            let byteCount = IsolatedAgentClipboardStore.shared.write(text, scopeID: profileScopeID)
            // Never log clipboard plaintext in LocalActivityLog.
            await record(transport: transport, operation: "clipboard.write", target: "agent:\(profileScopeID.rawValue)", outcome: .succeeded, detail: "Wrote \(byteCount) byte(s) to isolated agent clipboard.")
            return .ok("{\"status\":\"ok\",\"scope\":\"agent\",\"byte_count\":\(byteCount)}")
        }

        await MainActor.run {
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(text, forType: .string)
        }
        await record(transport: transport, operation: "clipboard.write", target: "host:NSPasteboard.general", outcome: .succeeded, detail: "Wrote \(text.utf8.count) byte(s) to approved host clipboard.")
        return .ok("{\"status\":\"ok\",\"scope\":\"host\",\"byte_count\":\(text.utf8.count)}")
    }
}
