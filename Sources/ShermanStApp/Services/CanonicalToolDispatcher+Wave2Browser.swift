import CryptoKit
import Foundation
import ShermanStCore

extension CanonicalToolDispatcher {

    func handleBrowserNavigate(
        operationID: String,
        arguments: [String: Any],
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        let actionRaw = (arguments["action"] as? String) ?? "goto"
        let browserRaw = (arguments["browser"] as? String) ?? "auto"
        guard let action = BrowserNavigationAction(rawValue: actionRaw),
              let browser = BrowserKind(rawValue: browserRaw) else {
            return .error("Invalid browser.navigate arguments.")
        }
        let url = arguments["url"] as? String
        let tabID = arguments["tab_id"] as? String

        let scope = ScopedDispatchContext.current
        let routing = await evaluateRouting(for: .browserNavigate)
        if case let .failClosed(reason) = routing { return .error(reason) }
        if routing == .dispatchToGuestVM || routing == .dispatchToRemoteSSH {
            return .error("UNSUPPORTED_ON_TARGET: browser.navigate targets host macOS browsers; use gui.click/screen.capture on Agent VM or Remote SSH.")
        }

        // Pre-flight URL/domain governance check BEFORE approval or navigation.
        if action == .goto || (action == .newTab && url != nil) {
            let targetURL = url ?? ""
            if case let .denied(code, reason) = BrowserGovernancePolicy.evaluateURL(targetURL, profile: scope?.profile, allowAboutBlank: false) {
                let msg = "\(code): \(reason)"
                await record(transport: transport, operation: "browser.navigate", target: targetURL, outcome: .blocked, detail: msg)
                return .error(msg)
            }
        }

        if let denial = await authorizeGUIAction(
            operationID: operationID,
            operationName: "browser.navigate",
            actionSummary: "browser.navigate (\(action.rawValue))",
            point: nil,
            checkAntiSelfApproval: false,
            destructiveReason: nil,
            isVirtualDisplay: (routing == .dispatchToVirtualDisplay),
            transport: transport
        ) {
            return .error(denial)
        }

        let (allowedSet, allowUnlisted) = await MainActor.run { currentScopeAllowlistSet() }
        let scopeKey = scope?.scopeID.rawValue ?? ProfileScopeID.defaultScope.rawValue
        let vdm = (routing == .dispatchToVirtualDisplay) ? virtualDisplayManager : nil
        switch await BrowserDOMBridgeService.shared.resolveTransport(
            requested: browser,
            allowedBundles: allowedSet,
            allowUnlistedApps: allowUnlisted,
            scopeKey: scopeKey,
            virtualDisplayManager: vdm
        ) {
        case let .failure(err):
            await record(transport: transport, operation: "browser.navigate", target: action.rawValue, outcome: .blocked, detail: err.message)
            return .error(err.message)
        case let .success(resolved):
            switch await BrowserDOMBridgeService.shared.navigate(
                transport: resolved.transport,
                tab: resolved.activeTab,
                action: action,
                url: url,
                tabID: tabID,
                profile: scope?.profile
            ) {
            case let .failure(err):
                let outcome: ActivityOutcome = {
                    if case .domainBlocked = err { return .blocked }
                    return .failed
                }()
                await record(transport: transport, operation: "browser.navigate", target: url ?? action.rawValue, outcome: outcome, detail: err.message)
                return .error(err.message)
            case let .success(res):
                let resolvedURL = res.targetURL ?? (url ?? action.rawValue)
                await record(transport: transport, operation: "browser.navigate", target: resolvedURL, outcome: .succeeded, detail: "Browser \(action.rawValue) succeeded.")
                return .ok(res.jsonText)
            }
        }
    }

    func handleBrowserReadDOM(
        operationID: String,
        arguments: [String: Any],
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        let modeRaw = (arguments["mode"] as? String) ?? "interactive"
        let browserRaw = (arguments["browser"] as? String) ?? "auto"
        guard let mode = BrowserDOMReadMode(rawValue: modeRaw),
              let browser = BrowserKind(rawValue: browserRaw) else {
            return .error("Invalid browser.read_dom arguments.")
        }
        let selector = arguments["selector"] as? String
        let maxElements = integerArgument(arguments["max_elements"], min: 1, max: 300) ?? 150
        let maxChars = integerArgument(arguments["max_chars"], min: 256, max: 64_000) ?? 16_000

        let scope = ScopedDispatchContext.current
        let routing = await evaluateRouting(for: .browserReadDOM)
        if case let .failClosed(reason) = routing { return .error(reason) }
        if routing == .dispatchToGuestVM || routing == .dispatchToRemoteSSH {
            return .error("UNSUPPORTED_ON_TARGET: browser.read_dom requires a host macOS browser bridge.")
        }

        let (allowedSet, allowUnlisted) = await MainActor.run { currentScopeAllowlistSet() }
        let scopeKey = scope?.scopeID.rawValue ?? ProfileScopeID.defaultScope.rawValue
        let vdm = (routing == .dispatchToVirtualDisplay) ? virtualDisplayManager : nil
        let resolvedBridge: (transport: BrowserKind, tabs: [BrowserTabDescriptor], activeTab: BrowserTabDescriptor?)
        switch await BrowserDOMBridgeService.shared.resolveTransport(
            requested: browser,
            allowedBundles: allowedSet,
            allowUnlistedApps: allowUnlisted,
            scopeKey: scopeKey,
            virtualDisplayManager: vdm
        ) {
        case let .failure(err):
            await record(transport: transport, operation: "browser.read_dom", target: mode.rawValue, outcome: .blocked, detail: err.message)
            return .error(err.message)
        case let .success(found):
            resolvedBridge = found
        }

        if case let .success(page) = await BrowserDOMBridgeService.shared.currentPageState(transport: resolvedBridge.transport, tab: resolvedBridge.activeTab),
           case let .denied(code, reason) = BrowserGovernancePolicy.evaluateURL(page.url, profile: scope?.profile, allowAboutBlank: true) {
            let msg = "\(code): \(reason)"
            await record(transport: transport, operation: "browser.read_dom", target: page.url, outcome: .blocked, detail: msg)
            return .error(msg)
        }

        if let denial = await authorizeGUIAction(
            operationID: operationID,
            operationName: "browser.read_dom",
            actionSummary: "browser.read_dom (\(mode.rawValue))",
            point: nil,
            checkAntiSelfApproval: false,
            destructiveReason: nil,
            isVirtualDisplay: (routing == .dispatchToVirtualDisplay),
            transport: transport
        ) {
            return .error(denial)
        }

        switch await BrowserDOMBridgeService.shared.readDOM(
            transport: resolvedBridge.transport,
            tab: resolvedBridge.activeTab,
            mode: mode,
            selector: selector,
            maxElements: maxElements,
            maxChars: maxChars,
            profile: scope?.profile
        ) {
        case let .failure(err):
            await record(transport: transport, operation: "browser.read_dom", target: mode.rawValue, outcome: .blocked, detail: err.message)
            return .error(err.message)
        case let .success(res):
            await record(transport: transport, operation: "browser.read_dom", target: res.targetURL ?? "-", outcome: .succeeded, detail: "Extracted DOM (\(mode.rawValue)).")
            return .ok(res.jsonText)
        }
    }

    func handleBrowserClick(
        operationID: String,
        arguments: [String: Any],
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        let browserRaw = (arguments["browser"] as? String) ?? "auto"
        guard let browser = BrowserKind(rawValue: browserRaw) else {
            return .error("Invalid browser argument.")
        }
        let refID = arguments["ref_id"] as? String
        let snapshotID = arguments["snapshot_id"] as? String
        let selector = arguments["selector"] as? String
        let textContains = arguments["text_contains"] as? String

        let scope = ScopedDispatchContext.current
        let routing = await evaluateRouting(for: .browserClick)
        if case let .failClosed(reason) = routing { return .error(reason) }
        if routing == .dispatchToGuestVM || routing == .dispatchToRemoteSSH {
            return .error("UNSUPPORTED_ON_TARGET: browser.click requires a host macOS browser bridge.")
        }

        let (allowedSet, allowUnlisted) = await MainActor.run { currentScopeAllowlistSet() }
        let scopeKey = scope?.scopeID.rawValue ?? ProfileScopeID.defaultScope.rawValue
        let vdm = (routing == .dispatchToVirtualDisplay) ? virtualDisplayManager : nil
        let resolvedBridge: (transport: BrowserKind, tabs: [BrowserTabDescriptor], activeTab: BrowserTabDescriptor?)
        switch await BrowserDOMBridgeService.shared.resolveTransport(requested: browser, allowedBundles: allowedSet, allowUnlistedApps: allowUnlisted, scopeKey: scopeKey, virtualDisplayManager: vdm) {
        case let .failure(err):
            return .error(err.message)
        case let .success(found):
            resolvedBridge = found
        }

        if case let .success(page) = await BrowserDOMBridgeService.shared.currentPageState(transport: resolvedBridge.transport, tab: resolvedBridge.activeTab),
           case let .denied(code, reason) = BrowserGovernancePolicy.evaluateURL(page.url, profile: scope?.profile, allowAboutBlank: true) {
            let msg = "\(code): \(reason)"
            await record(transport: transport, operation: "browser.click", target: page.url, outcome: .blocked, detail: msg)
            return .error(msg)
        }

        if let denial = await authorizeGUIAction(
            operationID: operationID,
            operationName: "browser.click",
            actionSummary: "browser.click (\(refID ?? selector ?? textContains ?? "element"))",
            point: nil,
            checkAntiSelfApproval: false,
            destructiveReason: nil,
            isVirtualDisplay: (routing == .dispatchToVirtualDisplay),
            transport: transport
        ) {
            return .error(denial)
        }

        switch await BrowserDOMBridgeService.shared.clickElement(
            transport: resolvedBridge.transport,
            tab: resolvedBridge.activeTab,
            refID: refID,
            snapshotID: snapshotID,
            selector: selector,
            textContains: textContains,
            profile: scope?.profile
        ) {
        case let .failure(err):
            await record(transport: transport, operation: "browser.click", target: refID ?? selector ?? "-", outcome: .failed, detail: err.message)
            return .error(err.message)
        case let .success(res):
            await record(transport: transport, operation: "browser.click", target: refID ?? selector ?? textContains ?? "-", outcome: .succeeded, detail: "Clicked DOM element.")
            return .ok(res.jsonText)
        }
    }

    func handleBrowserFill(
        operationID: String,
        arguments: [String: Any],
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        let browserRaw = (arguments["browser"] as? String) ?? "auto"
        guard let browser = BrowserKind(rawValue: browserRaw),
              let value = arguments["value"] as? String else {
            return .error("Invalid browser.fill arguments.")
        }
        let refID = arguments["ref_id"] as? String
        let snapshotID = arguments["snapshot_id"] as? String
        let selector = arguments["selector"] as? String
        let clearFirst = arguments["clear_first"].flatMap { booleanArgument($0) } ?? true
        let submit = arguments["submit"].flatMap { booleanArgument($0) } ?? false

        let scope = ScopedDispatchContext.current
        let routing = await evaluateRouting(for: .browserFill)
        if case let .failClosed(reason) = routing { return .error(reason) }
        if routing == .dispatchToGuestVM || routing == .dispatchToRemoteSSH {
            return .error("UNSUPPORTED_ON_TARGET: browser.fill requires a host macOS browser bridge.")
        }

        let (allowedSet, allowUnlisted) = await MainActor.run { currentScopeAllowlistSet() }
        let scopeKey = scope?.scopeID.rawValue ?? ProfileScopeID.defaultScope.rawValue
        let vdm = (routing == .dispatchToVirtualDisplay) ? virtualDisplayManager : nil
        let resolvedBridge: (transport: BrowserKind, tabs: [BrowserTabDescriptor], activeTab: BrowserTabDescriptor?)
        switch await BrowserDOMBridgeService.shared.resolveTransport(requested: browser, allowedBundles: allowedSet, allowUnlistedApps: allowUnlisted, scopeKey: scopeKey, virtualDisplayManager: vdm) {
        case let .failure(err):
            return .error(err.message)
        case let .success(found):
            resolvedBridge = found
        }

        if case let .success(page) = await BrowserDOMBridgeService.shared.currentPageState(transport: resolvedBridge.transport, tab: resolvedBridge.activeTab),
           case let .denied(code, reason) = BrowserGovernancePolicy.evaluateURL(page.url, profile: scope?.profile, allowAboutBlank: true) {
            let msg = "\(code): \(reason)"
            await record(transport: transport, operation: "browser.fill", target: page.url, outcome: .blocked, detail: msg)
            return .error(msg)
        }

        if let denial = await authorizeGUIAction(
            operationID: operationID,
            operationName: "browser.fill",
            actionSummary: "browser.fill (<redacted \(value.count) chars>)",
            point: nil,
            checkAntiSelfApproval: false,
            destructiveReason: nil,
            isVirtualDisplay: (routing == .dispatchToVirtualDisplay),
            transport: transport
        ) {
            return .error(denial)
        }

        switch await BrowserDOMBridgeService.shared.fillElement(
            transport: resolvedBridge.transport,
            tab: resolvedBridge.activeTab,
            refID: refID,
            snapshotID: snapshotID,
            selector: selector,
            value: value,
            clearFirst: clearFirst,
            submit: submit,
            profile: scope?.profile
        ) {
        case let .failure(err):
            await record(transport: transport, operation: "browser.fill", target: refID ?? selector ?? "-", outcome: .failed, detail: err.message)
            return .error(err.message)
        case let .success(res):
            await record(transport: transport, operation: "browser.fill", target: refID ?? selector ?? "-", outcome: .succeeded, detail: "Filled DOM element (\(value.count) chars).")
            return .ok(res.jsonText)
        }
    }

    func handleBrowserEvalJS(
        operationID: String,
        arguments: [String: Any],
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        let browserRaw = (arguments["browser"] as? String) ?? "auto"
        guard let browser = BrowserKind(rawValue: browserRaw),
              let expression = boundedString(arguments["expression"], max: 16_384) else {
            return .error("Invalid browser.eval_js arguments.")
        }
        let timeoutMs = integerArgument(arguments["timeout_ms"], min: 100, max: 15_000) ?? 5_000

        let scope = ScopedDispatchContext.current
        let routing = await evaluateRouting(for: .browserEvalJS)
        if case let .failClosed(reason) = routing { return .error(reason) }
        if routing == .dispatchToGuestVM || routing == .dispatchToRemoteSSH {
            return .error("UNSUPPORTED_ON_TARGET: browser.eval_js requires a host macOS browser bridge.")
        }

        let (allowedSet, allowUnlisted) = await MainActor.run { currentScopeAllowlistSet() }
        let scopeKey = scope?.scopeID.rawValue ?? ProfileScopeID.defaultScope.rawValue
        let vdm = (routing == .dispatchToVirtualDisplay) ? virtualDisplayManager : nil
        let resolvedBridge: (transport: BrowserKind, tabs: [BrowserTabDescriptor], activeTab: BrowserTabDescriptor?)
        switch await BrowserDOMBridgeService.shared.resolveTransport(requested: browser, allowedBundles: allowedSet, allowUnlistedApps: allowUnlisted, scopeKey: scopeKey, virtualDisplayManager: vdm) {
        case let .failure(err):
            return .error(err.message)
        case let .success(found):
            resolvedBridge = found
        }

        let pageURLForApproval: String
        if case let .success(page) = await BrowserDOMBridgeService.shared.currentPageState(transport: resolvedBridge.transport, tab: resolvedBridge.activeTab) {
            if case let .denied(code, reason) = BrowserGovernancePolicy.evaluateURL(page.url, profile: scope?.profile, allowAboutBlank: true) {
                let msg = "\(code): \(reason)"
                await record(transport: transport, operation: "browser.eval_js", target: page.url, outcome: .blocked, detail: msg)
                return .error(msg)
            }
            pageURLForApproval = page.url
        } else {
            pageURLForApproval = "unknown"
        }

        let scriptHash = SHA256.hash(data: Data(expression.utf8)).map { String(format: "%02x", $0) }.joined()

        // browser.eval_js ALWAYS requires explicit per-action local user approval showing the full script, hash, and page URL.
        if let denial = await authorizeGUIAction(
            operationID: operationID,
            operationName: "browser.eval_js",
            actionSummary: "browser.eval_js on \(pageURLForApproval) [sha256:\(scriptHash.prefix(16))]\n\(expression)",
            point: nil,
            checkAntiSelfApproval: false,
            destructiveReason: "Execute custom JavaScript on \(pageURLForApproval) (sha256: \(scriptHash))",
            isVirtualDisplay: (routing == .dispatchToVirtualDisplay),
            transport: transport
        ) {
            return .error(denial)
        }

        switch await BrowserDOMBridgeService.shared.evalJS(
            transport: resolvedBridge.transport,
            tab: resolvedBridge.activeTab,
            expression: expression,
            timeoutMs: timeoutMs,
            profile: scope?.profile
        ) {
        case let .failure(err):
            await record(transport: transport, operation: "browser.eval_js", target: "-", outcome: .failed, detail: err.message)
            return .error(err.message)
        case let .success(res):
            await record(transport: transport, operation: "browser.eval_js", target: res.targetURL ?? "-", outcome: .succeeded, detail: "Evaluated JavaScript in approved browser tab.")
            return .ok(res.jsonText)
        }
    }
}
