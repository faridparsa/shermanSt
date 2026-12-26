import AppKit
import ApplicationServices
import CryptoKit
import Darwin
import Foundation
import ShermanStCore

struct BrowserTabDescriptor: Sendable {
    let id: String
    let url: String
    let title: String
    let webSocketDebuggerURL: String?
    let cdpPort: Int

    init(
        id: String,
        url: String,
        title: String,
        webSocketDebuggerURL: String?,
        cdpPort: Int = BrowserDOMBridgeService.defaultCDPPort
    ) {
        self.id = id
        self.url = url
        self.title = title
        self.webSocketDebuggerURL = webSocketDebuggerURL
        self.cdpPort = cdpPort
    }

    func asJSONDictionary() -> [String: Any] {
        [
            "tab_id": id,
            "url": url,
            "title": title
        ]
    }
}

struct ManagedBrowserCandidate: Equatable, Sendable {
    let bundleID: String
    let displayName: String
    let executablePath: String
}

struct BrowserSnapshotEntry: Sendable {
    let refID: String
    let selector: String
}

struct BrowserBridgeJSONResponse: Sendable {
    let jsonText: String
    let targetURL: String?
}

private struct BrowserSnapshotCacheEntry: Sendable {
    let snapshotID: String
    let url: String
    let entriesByRefID: [String: BrowserSnapshotEntry]
    let createdAt: Date
}

enum BrowserBridgeError: Error, Sendable {
    case unavailable(String)
    case safariAppleEventsDisabled
    case invalidTab(String)
    case elementNotFound(String)
    case jsEvaluationFailed(String)
    case domainBlocked(code: String, reason: String)

    var message: String {
        switch self {
        case let .unavailable(detail):
            return "BROWSER_BRIDGE_UNAVAILABLE: \(detail)"
        case .safariAppleEventsDisabled:
            return "SAFARI_JS_APPLE_EVENTS_DISABLED: Safari blocked Apple Event JavaScript evaluation. Sherman St can evaluate JavaScript zero-config via its Managed Isolated Chromium browser (install Chrome/Brave/Edge, or pass browser='auto'), or enable 'Safari → Develop → Allow JavaScript from Apple Events'."
        case let .invalidTab(detail):
            return "BROWSER_TAB_NOT_FOUND: \(detail)"
        case let .elementNotFound(detail):
            return "BROWSER_ELEMENT_NOT_FOUND: \(detail)"
        case let .jsEvaluationFailed(detail):
            return "BROWSER_JS_ERROR: \(detail)"
        case let .domainBlocked(code, reason):
            return "\(code): \(reason)"
        }
    }
}

// MARK: - Tier 2 Native AXWebArea Fallback (Zero-Config Safari Accessibility)

@MainActor
private enum SafariAXWebAreaBridge {
    private struct SnapshotMetadata {
        let browserPID: pid_t
        let windowTitle: String
        let url: String
        let scopeKey: String
        let createdAt: Date
    }

    private static var refsBySnapshot: [String: [String: AXUIElement]] = [:]
    private static var snapshotMetadata: [String: SnapshotMetadata] = [:]
    private static var snapshotOrder: [String] = []

    private static let interactiveAXRoles: Set<String> = [
        "AXLink", "AXButton", "AXTextField", "AXTextArea",
        "AXPopUpButton", "AXCheckBox", "AXRadioButton",
        "AXComboBox", "AXSearchField", "AXMenuItem", "AXSwitch"
    ]

    private static let textAXRoles: Set<String> = [
        "AXStaticText", "AXHeading", "AXLink", "AXButton", "AXTextField", "AXTextArea"
    ]

    static func readDOM(
        mode: BrowserDOMReadMode,
        selector: String?,
        maxElements: Int,
        maxChars: Int,
        url: String,
        title: String
    ) -> Result<[String: Any], BrowserBridgeError> {
        guard DarwinScreenAndGUIDriver.hasAccessibilityPermission else {
            return .failure(.unavailable("Accessibility permission is required for Safari AXWebArea fallback."))
        }
        guard let root = safariWebAreaOrFrontWindow() else {
            return .failure(.unavailable("No accessible Safari web content area found."))
        }

        switch mode {
        case .interactive:
            let filterText = selector?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            var elements: [[String: Any]] = []
            var refMap: [String: AXUIElement] = [:]
            var visited = 0
            walkAX(root: root, depth: 0, maxDepth: 14, visitBudget: maxElements * 12, visited: &visited) { node, role in
                guard elements.count < maxElements,
                      interactiveAXRoles.contains(role) else { return }
                let subrole = copyString(node, kAXSubroleAttribute as CFString) ?? ""
                let isSecure = SkyLightSPI.isSecureTextField(node) || subrole == (kAXSecureTextFieldSubrole as String) || role == "AXSecureTextField"
                let axTitle = copyString(node, kAXTitleAttribute as CFString) ?? ""
                let axDesc = copyString(node, kAXDescriptionAttribute as CFString) ?? ""
                let label = !axTitle.isEmpty ? axTitle : axDesc
                if let filterText, !filterText.isEmpty,
                   !label.lowercased().contains(filterText),
                   !role.lowercased().contains(filterText) {
                    return
                }
                let rawValue = isSecure ? "" : (copyString(node, kAXValueAttribute as CFString) ?? "")
                let refID = "e\(elements.count + 1)"
                refMap[refID] = node
                var item: [String: Any] = [
                    "ref_id": refID,
                    "tag": tagForRole(role),
                    "role": role,
                    "type": isSecure ? "password" : "",
                    "name": "",
                    "label": isSecure ? "" : String(label.prefix(120)),
                    "text_preview": isSecure ? "" : String((!axTitle.isEmpty ? axTitle : rawValue).prefix(120)),
                    "selector": "ax:\(role):\(refID)",
                    "value_length": isSecure ? 0 : rawValue.count,
                    "is_password": isSecure,
                    "redacted": isSecure
                ]
                if let rect = copyBounds(node) {
                    item["bounds"] = [
                        "x": Int(rect.origin.x.rounded()),
                        "y": Int(rect.origin.y.rounded()),
                        "width": Int(rect.width.rounded()),
                        "height": Int(rect.height.rounded())
                    ]
                }
                elements.append(item)
            }

            let snapID = "axdom-\(UUID().uuidString.lowercased().prefix(10))"
            let liveContext = currentSafariAXContext()
            cacheSnapshot(
                snapID: snapID,
                refs: refMap,
                browserPID: liveContext.pid,
                windowTitle: liveContext.windowTitle,
                url: url,
                scopeKey: ScopedDispatchContext.current?.scopeID.rawValue ?? ProfileScopeID.defaultScope.rawValue
            )
            return encode([
                "status": "ok",
                "browser": "safari",
                "transport_fallback": "accessibility_axwebarea",
                "url": url,
                "title": title,
                "snapshot_id": snapID,
                "element_count": elements.count,
                "elements": elements
            ])
        case .text, .htmlExcerpt:
            var chunks: [String] = []
            var totalLen = 0
            var visited = 0
            walkAX(root: root, depth: 0, maxDepth: 14, visitBudget: 2_500, visited: &visited) { node, role in
                guard totalLen < maxChars, textAXRoles.contains(role) else { return }
                let subrole = copyString(node, kAXSubroleAttribute as CFString) ?? ""
                let isSecure = SkyLightSPI.isSecureTextField(node) || subrole == (kAXSecureTextFieldSubrole as String) || role == "AXSecureTextField"
                guard !isSecure else { return }
                let piece = copyString(node, kAXValueAttribute as CFString)
                    ?? copyString(node, kAXTitleAttribute as CFString)
                    ?? copyString(node, kAXDescriptionAttribute as CFString)
                    ?? ""
                let trimmed = piece.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return }
                chunks.append(trimmed)
                totalLen += trimmed.count + 1
            }
            let joined = chunks.joined(separator: "\n")
            let truncated = joined.count > maxChars
            let bounded = truncated ? String(joined.prefix(maxChars)) : joined
            var res: [String: Any] = [
                "status": "ok",
                "browser": "safari",
                "transport_fallback": "accessibility_axwebarea",
                "url": url,
                "title": title,
                "truncated": truncated
            ]
            if mode == .htmlExcerpt {
                res["html_excerpt"] = bounded
            } else {
                res["text"] = bounded
            }
            return encode(res)
        }
    }

    static func readDOMResponse(
        mode: BrowserDOMReadMode,
        selector: String?,
        maxElements: Int,
        maxChars: Int,
        url: String,
        title: String
    ) -> Result<BrowserBridgeJSONResponse, BrowserBridgeError> {
        switch readDOM(mode: mode, selector: selector, maxElements: maxElements, maxChars: maxChars, url: url, title: title) {
        case let .failure(e): return .failure(e)
        case let .success(dict): return encodeResult(dict)
        }
    }

    static func clickElementResponse(
        refID: String?,
        snapshotID: String?,
        textContains: String?,
        url: String,
        title: String
    ) -> Result<BrowserBridgeJSONResponse, BrowserBridgeError> {
        switch clickElement(refID: refID, snapshotID: snapshotID, textContains: textContains, url: url, title: title) {
        case let .failure(e): return .failure(e)
        case let .success(dict): return encodeResult(dict)
        }
    }

    static func fillElementResponse(
        refID: String?,
        snapshotID: String?,
        value: String,
        clearFirst: Bool,
        submit: Bool,
        url: String,
        title: String
    ) -> Result<BrowserBridgeJSONResponse, BrowserBridgeError> {
        switch fillElement(refID: refID, snapshotID: snapshotID, value: value, clearFirst: clearFirst, submit: submit, url: url, title: title) {
        case let .failure(e): return .failure(e)
        case let .success(dict): return encodeResult(dict)
        }
    }

    private static func encode(_ dict: [String: Any]) -> Result<[String: Any], BrowserBridgeError> {
        .success(dict)
    }

    private static func encodeResult(_ dict: [String: Any]) -> Result<BrowserBridgeJSONResponse, BrowserBridgeError> {
        let data = (try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys, .prettyPrinted])) ?? Data()
        let text = String(data: data, encoding: .utf8) ?? "{}"
        return .success(BrowserBridgeJSONResponse(jsonText: text, targetURL: dict["url"] as? String))
    }

    static func clickElement(
        refID: String?,
        snapshotID: String?,
        textContains: String?,
        url: String,
        title: String
    ) -> Result<[String: Any], BrowserBridgeError> {
        guard let target = resolveElement(refID: refID, snapshotID: snapshotID, textContains: textContains, expectedURL: url) else {
            return .failure(.elementNotFound("No Safari AXWebArea element matched target for the current window/URL/scope."))
        }
        // Only perform direct AXPress; never fall back to an unverified global coordinate click.
        let pressed = (AXUIElementPerformAction(target, kAXPressAction as CFString) == .success)
        let bounds = copyBounds(target)
        guard pressed else {
            return .failure(.elementNotFound("AXPress failed for Safari element (unverified global coordinate click fallback disabled)."))
        }
        var out: [String: Any] = [
            "status": "ok",
            "browser": "safari",
            "transport_fallback": "accessibility_axwebarea",
            "clicked": true,
            "url": url,
            "title": title
        ]
        if let bounds {
            out["bounds"] = [
                "x": Int(bounds.origin.x.rounded()),
                "y": Int(bounds.origin.y.rounded()),
                "width": Int(bounds.width.rounded()),
                "height": Int(bounds.height.rounded())
            ]
        }
        return .success(out)
    }

    static func fillElement(
        refID: String?,
        snapshotID: String?,
        value: String,
        clearFirst: Bool,
        submit: Bool,
        url: String,
        title: String
    ) -> Result<[String: Any], BrowserBridgeError> {
        guard let target = resolveElement(refID: refID, snapshotID: snapshotID, textContains: nil, expectedURL: url) else {
            return .failure(.elementNotFound("No Safari AXWebArea input matched ref_id for the current window/URL/scope."))
        }
        let subrole = copyString(target, kAXSubroleAttribute as CFString) ?? ""
        let role = copyString(target, kAXRoleAttribute as CFString) ?? ""
        let isSecure = SkyLightSPI.isSecureTextField(target) || subrole == (kAXSecureTextFieldSubrole as String) || role == "AXSecureTextField"

        _ = AXUIElementSetAttributeValue(target, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        let finalValue: String
        if clearFirst {
            finalValue = value
        } else {
            let existing = isSecure ? "" : (copyString(target, kAXValueAttribute as CFString) ?? "")
            finalValue = existing + value
        }
        let setErr = AXUIElementSetAttributeValue(target, kAXValueAttribute as CFString, finalValue as CFString)
        guard setErr == .success else {
            return .failure(.elementNotFound("AX value update failed for Safari element (unverified global coordinate click fallback disabled)."))
        }
        if submit {
            _ = DarwinScreenAndGUIDriver.performType(text: "", pressEnter: true)
        }
        return .success([
            "status": "ok",
            "browser": "safari",
            "transport_fallback": "accessibility_axwebarea",
            "filled": true,
            "value_length": value.count,
            "url": url,
            "title": title,
            "redacted": isSecure
        ])
    }

    private static func resolveElement(
        refID: String?,
        snapshotID: String?,
        textContains: String?,
        expectedURL: String
    ) -> AXUIElement? {
        pruneExpired()
        let liveContext = currentSafariAXContext()
        let activeScopeKey = ScopedDispatchContext.current?.scopeID.rawValue ?? ProfileScopeID.defaultScope.rawValue

        func matchesLiveContext(_ meta: SnapshotMetadata) -> Bool {
            guard meta.scopeKey == activeScopeKey,
                  meta.browserPID == liveContext.pid,
                  liveContext.pid > 0 else {
                return false
            }
            if !meta.windowTitle.isEmpty && !liveContext.windowTitle.isEmpty && meta.windowTitle != liveContext.windowTitle {
                return false
            }
            if !meta.url.isEmpty && !expectedURL.isEmpty && meta.url != expectedURL {
                return false
            }
            return true
        }

        if let refID {
            if let snapshotID {
                guard let meta = snapshotMetadata[snapshotID],
                      matchesLiveContext(meta),
                      let el = refsBySnapshot[snapshotID]?[refID] else {
                    return nil
                }
                return el
            }
            for sid in snapshotOrder.reversed() {
                if let meta = snapshotMetadata[sid],
                   matchesLiveContext(meta),
                   let el = refsBySnapshot[sid]?[refID] {
                    return el
                }
            }
            return nil
        }
        if let needle = textContains?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !needle.isEmpty,
           let root = safariWebAreaOrFrontWindow() {
            var matched: AXUIElement?
            var visited = 0
            walkAX(root: root, depth: 0, maxDepth: 14, visitBudget: 1_200, visited: &visited) { node, role in
                guard matched == nil, interactiveAXRoles.contains(role) else { return }
                let t = (copyString(node, kAXTitleAttribute as CFString) ?? copyString(node, kAXDescriptionAttribute as CFString) ?? "").lowercased()
                if t.contains(needle) {
                    matched = node
                }
            }
            return matched
        }
        return nil
    }

    private static func currentSafariAXContext() -> (pid: pid_t, windowTitle: String) {
        guard let safari = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Safari").first(where: { !$0.isTerminated }) else {
            return (0, "")
        }
        let appAX = AXUIElementCreateApplication(safari.processIdentifier)
        var focusedRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(appAX, kAXFocusedWindowAttribute as CFString, &focusedRef) == .success,
           let raw = focusedRef {
            let win = unsafeDowncast(raw, to: AXUIElement.self)
            return (safari.processIdentifier, copyString(win, kAXTitleAttribute as CFString) ?? "")
        }
        return (safari.processIdentifier, "")
    }

    private static func safariWebAreaOrFrontWindow() -> AXUIElement? {
        guard let safari = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Safari").first(where: { !$0.isTerminated }) else {
            return nil
        }
        let appAX = AXUIElementCreateApplication(safari.processIdentifier)
        let frontWin: AXUIElement? = {
            var focusedRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(appAX, kAXFocusedWindowAttribute as CFString, &focusedRef) == .success,
               let raw = focusedRef {
                return unsafeDowncast(raw, to: AXUIElement.self)
            }
            var winsRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(appAX, kAXWindowsAttribute as CFString, &winsRef) == .success,
               let wins = winsRef as? [AXUIElement] {
                return wins.first
            }
            return nil
        }()
        guard let frontWin else { return nil }
        var foundWebArea: AXUIElement?
        var visited = 0
        walkAX(root: frontWin, depth: 0, maxDepth: 10, visitBudget: 300, visited: &visited) { node, role in
            if foundWebArea == nil && role == "AXWebArea" {
                foundWebArea = node
            }
        }
        return foundWebArea ?? frontWin
    }

    private static func walkAX(
        root: AXUIElement,
        depth: Int,
        maxDepth: Int,
        visitBudget: Int,
        visited: inout Int,
        visitor: (AXUIElement, String) -> Void
    ) {
        guard depth <= maxDepth, visited < visitBudget else { return }
        visited += 1
        let role = copyString(root, kAXRoleAttribute as CFString) ?? ""
        visitor(root, role)
        var childrenRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(root, kAXChildrenAttribute as CFString, &childrenRef) == .success,
              let children = childrenRef as? [AXUIElement] else {
            return
        }
        for child in children {
            if visited >= visitBudget { break }
            walkAX(root: child, depth: depth + 1, maxDepth: maxDepth, visitBudget: visitBudget, visited: &visited, visitor: visitor)
        }
    }

    private static func cacheSnapshot(
        snapID: String,
        refs: [String: AXUIElement],
        browserPID: pid_t,
        windowTitle: String,
        url: String,
        scopeKey: String
    ) {
        pruneExpired()
        refsBySnapshot[snapID] = refs
        snapshotMetadata[snapID] = SnapshotMetadata(
            browserPID: browserPID,
            windowTitle: windowTitle,
            url: url,
            scopeKey: scopeKey,
            createdAt: Date()
        )
        snapshotOrder.removeAll { $0 == snapID }
        snapshotOrder.append(snapID)
        while snapshotOrder.count > BrowserDOMBridgeService.maxSnapshots {
            let oldest = snapshotOrder.removeFirst()
            refsBySnapshot.removeValue(forKey: oldest)
            snapshotMetadata.removeValue(forKey: oldest)
        }
    }

    private static func pruneExpired() {
        let cutoff = Date().addingTimeInterval(-BrowserDOMBridgeService.snapshotTTLSeconds)
        for (id, meta) in snapshotMetadata where meta.createdAt < cutoff {
            refsBySnapshot.removeValue(forKey: id)
            snapshotMetadata.removeValue(forKey: id)
            snapshotOrder.removeAll { $0 == id }
        }
    }

    private static func tagForRole(_ role: String) -> String {
        switch role {
        case "AXLink": return "a"
        case "AXButton": return "button"
        case "AXTextField", "AXSearchField", "AXSecureTextField": return "input"
        case "AXTextArea": return "textarea"
        case "AXPopUpButton", "AXComboBox": return "select"
        default: return role.lowercased()
        }
    }

    private static func copyString(_ el: AXUIElement, _ attr: CFString) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr, &ref) == .success else { return nil }
        return ref as? String
    }

    private static func copyBounds(_ el: AXUIElement) -> CGRect? {
        var pRef: CFTypeRef?
        var sRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &pRef) == .success,
              let rp = pRef, CFGetTypeID(rp) == AXValueGetTypeID(),
              AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sRef) == .success,
              let rs = sRef, CFGetTypeID(rs) == AXValueGetTypeID() else {
            return nil
        }
        var pt = CGPoint.zero
        var sz = CGSize.zero
        guard AXValueGetValue(unsafeDowncast(rp, to: AXValue.self), .cgPoint, &pt),
              AXValueGetValue(unsafeDowncast(rs, to: AXValue.self), .cgSize, &sz) else {
            return nil
        }
        return CGRect(origin: pt, size: sz)
    }
}

// MARK: - Zero-Config Browser DOM Bridge

/// Native 2-tier zero-config browser automation bridge:
/// - Tier 1: Auto-launched isolated Chromium-family browser (`--user-data-dir` under ShermanSt
///   Application Support, `--remote-debugging-address=127.0.0.1` ephemeral loopback port),
///   plus reuse of any manually launched CDP endpoint on `127.0.0.1:<port>`.
/// - Tier 2: Safari AppleScript + automatic native `AXWebArea` Accessibility fallback
///   when "Allow JavaScript from Apple Events" is disabled.
actor BrowserDOMBridgeService {
    static let shared = BrowserDOMBridgeService()
    static let defaultCDPPort: Int = 9222
    static let snapshotTTLSeconds: TimeInterval = 60
    static let maxSnapshots = 12
    static let maxEvalResultBytes = 65_536

    nonisolated static let chromiumCandidates: [ManagedBrowserCandidate] = [
        ManagedBrowserCandidate(bundleID: "com.google.chrome", displayName: "Google Chrome", executablePath: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"),
        ManagedBrowserCandidate(bundleID: "com.brave.browser", displayName: "Brave Browser", executablePath: "/Applications/Brave Browser.app/Contents/MacOS/Brave Browser"),
        ManagedBrowserCandidate(bundleID: "com.microsoft.edgemac", displayName: "Microsoft Edge", executablePath: "/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge"),
        ManagedBrowserCandidate(bundleID: "org.chromium.chromium", displayName: "Chromium", executablePath: "/Applications/Chromium.app/Contents/MacOS/Chromium")
    ]

    private struct ManagedBrowserRuntime {
        let scopeKey: String
        let bundleID: String
        let pid: pid_t
        let port: Int
        let userDataDirPath: String
        let process: Process
    }

    nonisolated static func isAllowedLoopbackCDPWebSocketURL(_ raw: String, expectedPort: Int) -> Bool {
        guard let components = URLComponents(string: raw),
              components.scheme?.lowercased() == "ws",
              let host = components.host?.lowercased(),
              host == "127.0.0.1",
              components.port == expectedPort,
              components.user == nil,
              components.password == nil else {
            return false
        }
        return true
    }

    private func isReusableManagedRuntime(_ runtime: ManagedBrowserRuntime, scopeKey: String) -> Bool {
        let expectedProfile = Self.managedProfileDirectoryURL(for: scopeKey).path
        return runtime.process.isRunning
            && runtime.scopeKey == scopeKey
            && runtime.pid == runtime.process.processIdentifier
            && runtime.userDataDirPath == expectedProfile
    }

    private var snapshots: [String: BrowserSnapshotCacheEntry] = [:]
    private var snapshotOrder: [String] = []
    private var managedBrowsersByScope: [String: ManagedBrowserRuntime] = [:]

    private init() {}

    nonisolated static func discoverInstalledChromium(
        allowedBundles: Set<String>,
        allowUnlistedApps: Bool,
        executableExists: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> ManagedBrowserCandidate? {
        for candidate in chromiumCandidates {
            let allowed = allowUnlistedApps || allowedBundles.contains(candidate.bundleID.lowercased())
            if allowed && executableExists(candidate.executablePath) {
                return candidate
            }
        }
        return nil
    }

    nonisolated static func managedProfileDirectoryURL(for scopeKey: String) -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let digest = SHA256.hash(data: Data(scopeKey.utf8)).map { String(format: "%02x", $0) }.joined()
        return base
            .appendingPathComponent("ShermanSt", isDirectory: true)
            .appendingPathComponent("ManagedBrowserProfile", isDirectory: true)
            .appendingPathComponent(String(digest.prefix(16)), isDirectory: true)
    }

    nonisolated static func buildManagedLaunchArguments(port: Int, userDataDirPath: String) -> [String] {
        [
            "--remote-debugging-port=\(port)",
            "--remote-debugging-address=127.0.0.1",
            "--user-data-dir=\(userDataDirPath)",
            "--no-first-run",
            "--no-default-browser-check",
            "--new-window",
            "about:blank"
        ]
    }

    func resolvedCDPPort() -> Int {
        if let raw = UserDefaults.standard.object(forKey: "ShermanSt.BrowserCDPPort") as? Int,
           (1_024...65_535).contains(raw) {
            return raw
        }
        return Self.defaultCDPPort
    }

    func terminateManagedBrowsers(forScopeKey scopeKey: String) {
        if let runtime = managedBrowsersByScope.removeValue(forKey: scopeKey) {
            if runtime.process.isRunning {
                runtime.process.terminate()
            }
        }
    }

    func terminateAllManagedBrowsers() {
        for key in Array(managedBrowsersByScope.keys) {
            terminateManagedBrowsers(forScopeKey: key)
        }
    }

    func resolveTransport(
        requested: BrowserKind,
        allowedBundles: Set<String>,
        allowUnlistedApps: Bool,
        scopeKey: String = ProfileScopeID.defaultScope.rawValue,
        virtualDisplayManager: VirtualDisplayManager? = nil
    ) async -> Result<(transport: BrowserKind, tabs: [BrowserTabDescriptor], activeTab: BrowserTabDescriptor?), BrowserBridgeError> {
        let configuredPort = resolvedCDPPort()

        func isBundleAllowed(_ bundleID: String) -> Bool {
            if allowUnlistedApps { return true }
            return allowedBundles.contains(bundleID.lowercased())
        }

        let chromiumAllowed = isBundleAllowed("com.google.chrome")
            || isBundleAllowed("org.chromium.chromium")
            || isBundleAllowed("com.brave.browser")
            || isBundleAllowed("company.thebrowser.browser")
            || isBundleAllowed("com.microsoft.edgemac")
        let safariAllowed = isBundleAllowed("com.apple.safari")

        switch requested {
        case .chrome, .chromium:
            if let existingManaged = managedBrowsersByScope[scopeKey],
               isReusableManagedRuntime(existingManaged, scopeKey: scopeKey),
               let tabs = await fetchCDPTabs(port: existingManaged.port), !tabs.isEmpty {
                return .success((requested, tabs, tabs.first))
            }
            if chromiumAllowed, let tabs = await fetchCDPTabs(port: configuredPort), !tabs.isEmpty {
                return .success((requested, tabs, tabs.first))
            }
            if let launched = await launchManagedChromiumIfAvailable(
                allowedBundles: allowedBundles,
                allowUnlistedApps: allowUnlistedApps,
                scopeKey: scopeKey,
                virtualDisplayManager: virtualDisplayManager
            ) {
                return .success((requested, launched, launched.first))
            }
            guard chromiumAllowed else {
                return .failure(.unavailable("Chrome/Chromium is not on Allowed Apps for this connection profile."))
            }
            return .failure(.unavailable("No Chromium-family browser (Chrome, Brave, Edge, Chromium) was found at /Applications or listening on 127.0.0.1:\(configuredPort)."))

        case .safari:
            guard safariAllowed else {
                return .failure(.unavailable("Safari (com.apple.Safari) is not on Allowed Apps for this connection profile."))
            }
            if await ensureSafariRunning() {
                return .success((.safari, [], nil))
            }
            return .failure(.unavailable("Unable to launch or connect to Safari."))

        case .auto:
            if let existingManaged = managedBrowsersByScope[scopeKey],
               isReusableManagedRuntime(existingManaged, scopeKey: scopeKey),
               let tabs = await fetchCDPTabs(port: existingManaged.port), !tabs.isEmpty {
                return .success((.chrome, tabs, tabs.first))
            }
            if chromiumAllowed, let tabs = await fetchCDPTabs(port: configuredPort), !tabs.isEmpty {
                return .success((.chrome, tabs, tabs.first))
            }
            if safariAllowed, await isSafariRunning() {
                return .success((.safari, [], nil))
            }
            if let launched = await launchManagedChromiumIfAvailable(
                allowedBundles: allowedBundles,
                allowUnlistedApps: allowUnlistedApps,
                scopeKey: scopeKey,
                virtualDisplayManager: virtualDisplayManager
            ) {
                return .success((.chrome, launched, launched.first))
            }
            if safariAllowed, await ensureSafariRunning() {
                return .success((.safari, [], nil))
            }
            return .failure(.unavailable("Neither an allowed Chromium-family browser nor Safari is available on this Mac."))
        }
    }

    private func launchManagedChromiumIfAvailable(
        allowedBundles: Set<String>,
        allowUnlistedApps: Bool,
        scopeKey: String,
        virtualDisplayManager: VirtualDisplayManager?
    ) async -> [BrowserTabDescriptor]? {
        guard let candidate = Self.discoverInstalledChromium(
            allowedBundles: allowedBundles,
            allowUnlistedApps: allowUnlistedApps
        ),
              let port = Self.reserveEphemeralLoopbackPort() else {
            return nil
        }

        let profileDir = Self.managedProfileDirectoryURL(for: scopeKey)
        try? FileManager.default.createDirectory(
            at: profileDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: candidate.executablePath)
        proc.arguments = Self.buildManagedLaunchArguments(port: Int(port), userDataDirPath: profileDir.path)
        proc.standardOutput = Pipe()
        proc.standardError = Pipe()
        proc.standardInput = FileHandle.nullDevice

        do {
            try proc.run()
        } catch {
            return nil
        }

        let pid = proc.processIdentifier
        managedBrowsersByScope[scopeKey] = ManagedBrowserRuntime(
            scopeKey: scopeKey,
            bundleID: candidate.bundleID,
            pid: pid,
            port: Int(port),
            userDataDirPath: profileDir.path,
            process: proc
        )

        if let vdm = virtualDisplayManager {
            Task { @MainActor in
                await vdm.moveApplicationWindowToVirtualDisplay(pid: pid)
            }
        }

        // Poll 127.0.0.1:<port>/json/list up to ~4.0 seconds
        for _ in 0..<40 {
            guard proc.isRunning else { break }
            if let tabs = await fetchCDPTabs(port: Int(port)), !tabs.isEmpty {
                if let vdm = virtualDisplayManager {
                    await vdm.moveApplicationWindowToVirtualDisplay(pid: pid)
                }
                return tabs
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return nil
    }

    func currentPageState(
        transport: BrowserKind,
        tab: BrowserTabDescriptor?
    ) async -> Result<(url: String, title: String), BrowserBridgeError> {
        switch transport {
        case .chrome, .chromium, .auto:
            let port = tab?.cdpPort ?? activeManagedCDPPort() ?? resolvedCDPPort()
            let targetTab: BrowserTabDescriptor?
            if let tab {
                targetTab = tab
            } else {
                targetTab = await fetchCDPTabs(port: port)?.first
            }
            guard let active = targetTab else {
                return .failure(.unavailable("No active Chrome/Chromium page tab found."))
            }
            return .success((active.url, active.title))

        case .safari:
            let script = """
            tell application "Safari"
                if (count of windows) is 0 then error "NO_SAFARI_WINDOW"
                set t to current tab of front window
                set u to ""
                set n to ""
                try
                    set u to (URL of t as text)
                end try
                try
                    set n to (name of t as text)
                end try
                return u & linefeed & n
            end tell
            """
            switch await runAppleScript(script) {
            case let .success(output):
                let parts = output.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
                let url = parts.first ?? ""
                let title = parts.count > 1 ? parts[1] : ""
                return .success((url, title))
            case let .failure(err):
                return .failure(err)
            }
        }
    }

    func navigate(
        transport: BrowserKind,
        tab: BrowserTabDescriptor?,
        action: BrowserNavigationAction,
        url: String?,
        tabID: String?,
        profile: ScopedConnectionTargetProfile?
    ) async -> Result<BrowserBridgeJSONResponse, BrowserBridgeError> {
        Self.encodeResponse(await navigateDict(transport: transport, tab: tab, action: action, url: url, tabID: tabID, profile: profile))
    }

    private func navigateDict(
        transport: BrowserKind,
        tab: BrowserTabDescriptor?,
        action: BrowserNavigationAction,
        url: String?,
        tabID: String?,
        profile: ScopedConnectionTargetProfile?
    ) async -> Result<[String: Any], BrowserBridgeError> {
        if action == .goto || (action == .newTab && url != nil) {
            let targetURL = url ?? ""
            if case let .denied(code, reason) = BrowserGovernancePolicy.evaluateURL(targetURL, profile: profile, allowAboutBlank: false) {
                return .failure(.domainBlocked(code: code, reason: reason))
            }
        }

        switch transport {
        case .chrome, .chromium, .auto:
            let port = tab?.cdpPort ?? activeManagedCDPPort() ?? resolvedCDPPort()
            let tabs = await fetchCDPTabs(port: port) ?? []
            switch action {
            case .listTabs:
                let filteredTabs = tabs.map { item -> [String: Any] in
                    let decision = BrowserGovernancePolicy.evaluateURL(item.url, profile: profile, allowAboutBlank: true)
                    return [
                        "tab_id": item.id,
                        "url": decision.isAllowed ? item.url : "<redacted: blocked domain>",
                        "title": decision.isAllowed ? item.title : "<redacted>"
                    ]
                }
                return .success([
                    "status": "ok",
                    "browser": "chrome",
                    "action": "list_tabs",
                    "tabs": filteredTabs
                ])

            case .switchTab:
                guard let tabID, let target = tabs.first(where: { $0.id == tabID }) else {
                    return .failure(.invalidTab("Tab '\(tabID ?? "")' not found."))
                }
                if case let .denied(code, reason) = BrowserGovernancePolicy.evaluateURL(target.url, profile: profile, allowAboutBlank: true) {
                    return .failure(.domainBlocked(code: code, reason: reason))
                }
                _ = await httpRequest(urlString: "http://127.0.0.1:\(port)/json/activate/\(tabID)")
                return .success([
                    "status": "ok",
                    "browser": "chrome",
                    "tab_id": target.id,
                    "url": target.url,
                    "title": target.title
                ])

            case .newTab:
                let destURL = url ?? "about:blank"
                let encoded = destURL.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "about:blank"
                if let respData = await httpRequest(urlString: "http://127.0.0.1:\(port)/json/new?\(encoded)", method: "PUT"),
                   let obj = try? JSONSerialization.jsonObject(with: respData) as? [String: Any] {
                    return .success([
                        "status": "ok",
                        "browser": "chrome",
                        "tab_id": (obj["id"] as? String) ?? "",
                        "url": (obj["url"] as? String) ?? destURL,
                        "title": (obj["title"] as? String) ?? ""
                    ])
                }
                return .failure(.unavailable("Failed to open new Chrome tab via CDP."))

            case .goto, .back, .forward, .reload:
                guard let active = tab ?? tabs.first, let wsURL = active.webSocketDebuggerURL else {
                    return .failure(.unavailable("No active Chrome CDP debuggable tab found."))
                }
                if action != .goto {
                    if case let .denied(code, reason) = BrowserGovernancePolicy.evaluateURL(active.url, profile: profile, allowAboutBlank: true) {
                        return .failure(.domainBlocked(code: code, reason: reason))
                    }
                }
                switch action {
                case .goto:
                    let js = "window.location.href = \(Self.jsStringLiteral(url ?? "")); true;"
                    _ = try? await cdpEvaluateJS(wsURL: wsURL, expression: js, timeoutMs: 5_000)
                case .back:
                    _ = try? await cdpEvaluateJS(wsURL: wsURL, expression: "history.back(); true;", timeoutMs: 4_000)
                case .forward:
                    _ = try? await cdpEvaluateJS(wsURL: wsURL, expression: "history.forward(); true;", timeoutMs: 4_000)
                case .reload:
                    _ = try? await cdpEvaluateJS(wsURL: wsURL, expression: "location.reload(); true;", timeoutMs: 5_000)
                default:
                    break
                }
                try? await Task.sleep(nanoseconds: 350_000_000)
                let meta = (try? await cdpEvaluateJS(wsURL: wsURL, expression: "JSON.stringify({url: location.href, title: document.title})", timeoutMs: 3_000)) ?? [:]
                let parsedMeta = Self.parseJSONStringDict(meta["value"] as? String) ?? [:]
                let finalURL = (parsedMeta["url"] as? String) ?? (url ?? active.url)
                let finalTitle = (parsedMeta["title"] as? String) ?? active.title
                return .success([
                    "status": "ok",
                    "browser": "chrome",
                    "tab_id": active.id,
                    "url": finalURL,
                    "title": finalTitle
                ])
            }

        case .safari:
            switch action {
            case .listTabs:
                let script = """
                tell application "Safari"
                    set out to ""
                    set wIdx to 0
                    repeat with w in windows
                        set wIdx to wIdx + 1
                        set tIdx to 0
                        repeat with t in tabs of w
                            set tIdx to tIdx + 1
                            set tid to ("w" & wIdx & "t" & tIdx)
                            set u to ""
                            set n to ""
                            try
                                set u to (URL of t as text)
                            end try
                            try
                                set n to (name of t as text)
                            end try
                            set out to out & tid & tab & u & tab & n & linefeed
                        end repeat
                    end repeat
                    return out
                end tell
                """
                switch await runAppleScript(script) {
                case let .failure(err):
                    return .failure(err)
                case let .success(text):
                    var tabs: [[String: Any]] = []
                    for line in text.split(separator: "\n") {
                        let cols = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
                        guard cols.count >= 1 else { continue }
                        let tid = cols[0]
                        let tURL = cols.count > 1 ? cols[1] : ""
                        let tTitle = cols.count > 2 ? cols[2] : ""
                        let decision = BrowserGovernancePolicy.evaluateURL(tURL, profile: profile, allowAboutBlank: true)
                        tabs.append([
                            "tab_id": tid,
                            "url": decision.isAllowed ? tURL : "<redacted: blocked domain>",
                            "title": decision.isAllowed ? tTitle : "<redacted>"
                        ])
                    }
                    return .success([
                        "status": "ok",
                        "browser": "safari",
                        "action": "list_tabs",
                        "tabs": tabs
                    ])
                }

            case .switchTab:
                guard let tabID,
                      let parsed = Self.parseSafariTabID(tabID) else {
                    return .failure(.invalidTab("Invalid Safari tab_id '\(tabID ?? "")'. Expected format from list_tabs."))
                }
                let checkScript = """
                tell application "Safari"
                    set t to tab \(parsed.tabIndex) of window \(parsed.windowIndex)
                    return (URL of t as text) & linefeed & (name of t as text)
                end tell
                """
                switch await runAppleScript(checkScript) {
                case let .failure(err):
                    return .failure(err)
                case let .success(out):
                    let parts = out.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
                    let tURL = parts.first ?? ""
                    let tTitle = parts.count > 1 ? parts[1] : ""
                    if case let .denied(code, reason) = BrowserGovernancePolicy.evaluateURL(tURL, profile: profile, allowAboutBlank: true) {
                        return .failure(.domainBlocked(code: code, reason: reason))
                    }
                    _ = await runAppleScript("""
                    tell application "Safari"
                        set current tab of window \(parsed.windowIndex) to tab \(parsed.tabIndex) of window \(parsed.windowIndex)
                        set index of window \(parsed.windowIndex) to 1
                    end tell
                    """)
                    return .success([
                        "status": "ok",
                        "browser": "safari",
                        "tab_id": tabID,
                        "url": tURL,
                        "title": tTitle
                    ])
                }

            case .newTab:
                let dest = url ?? "about:blank"
                let escaped = Self.appleScriptEscaped(dest)
                let script = """
                tell application "Safari"
                    if (count of windows) is 0 then
                        make new document with properties {URL:"\(escaped)"}
                    else
                        tell front window
                            set current tab to (make new tab with properties {URL:"\(escaped)"})
                        end tell
                    end if
                    delay 0.35
                    set t to current tab of front window
                    return (URL of t as text) & linefeed & (name of t as text)
                end tell
                """
                switch await runAppleScript(script) {
                case let .failure(err): return .failure(err)
                case let .success(out):
                    let parts = out.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
                    return .success([
                        "status": "ok",
                        "browser": "safari",
                        "tab_id": "current",
                        "url": parts.first ?? dest,
                        "title": parts.count > 1 ? parts[1] : ""
                    ])
                }

            case .goto, .back, .forward, .reload:
                if action != .goto {
                    if case let .success(state) = await currentPageState(transport: .safari, tab: nil),
                       case let .denied(code, reason) = BrowserGovernancePolicy.evaluateURL(state.url, profile: profile, allowAboutBlank: true) {
                        return .failure(.domainBlocked(code: code, reason: reason))
                    }
                }
                let script: String
                switch action {
                case .goto:
                    let escaped = Self.appleScriptEscaped(url ?? "")
                    script = """
                    tell application "Safari"
                        if (count of windows) is 0 then
                            make new document with properties {URL:"\(escaped)"}
                        else
                            set URL of current tab of front window to "\(escaped)"
                        end if
                        delay 0.4
                        set t to current tab of front window
                        return (URL of t as text) & linefeed & (name of t as text)
                    end tell
                    """
                case .back:
                    script = """
                    tell application "Safari"
                        do JavaScript "history.back()" in current tab of front window
                        delay 0.35
                        set t to current tab of front window
                        return (URL of t as text) & linefeed & (name of t as text)
                    end tell
                    """
                case .forward:
                    script = """
                    tell application "Safari"
                        do JavaScript "history.forward()" in current tab of front window
                        delay 0.35
                        set t to current tab of front window
                        return (URL of t as text) & linefeed & (name of t as text)
                    end tell
                    """
                case .reload:
                    script = """
                    tell application "Safari"
                        do JavaScript "location.reload()" in current tab of front window
                        delay 0.4
                        set t to current tab of front window
                        return (URL of t as text) & linefeed & (name of t as text)
                    end tell
                    """
                default:
                    script = ""
                }
                switch await runAppleScript(script) {
                case let .failure(err): return .failure(err)
                case let .success(out):
                    let parts = out.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
                    return .success([
                        "status": "ok",
                        "browser": "safari",
                        "tab_id": "current",
                        "url": parts.first ?? (url ?? ""),
                        "title": parts.count > 1 ? parts[1] : ""
                    ])
                }
            }
        }
    }

    func readDOM(
        transport: BrowserKind,
        tab: BrowserTabDescriptor?,
        mode: BrowserDOMReadMode,
        selector: String?,
        maxElements: Int,
        maxChars: Int,
        profile: ScopedConnectionTargetProfile?
    ) async -> Result<BrowserBridgeJSONResponse, BrowserBridgeError> {
        let dictRes = await readDOMDict(transport: transport, tab: tab, mode: mode, selector: selector, maxElements: maxElements, maxChars: maxChars, profile: profile)
        if case .failure(.safariAppleEventsDisabled) = dictRes {
            let page = (try? await currentPageState(transport: transport, tab: tab).get()) ?? (url: "", title: "")
            return await MainActor.run {
                SafariAXWebAreaBridge.readDOMResponse(
                    mode: mode,
                    selector: selector,
                    maxElements: maxElements,
                    maxChars: maxChars,
                    url: page.url,
                    title: page.title
                )
            }
        }
        return Self.encodeResponse(dictRes)
    }

    private func readDOMDict(
        transport: BrowserKind,
        tab: BrowserTabDescriptor?,
        mode: BrowserDOMReadMode,
        selector: String?,
        maxElements: Int,
        maxChars: Int,
        profile: ScopedConnectionTargetProfile?
    ) async -> Result<[String: Any], BrowserBridgeError> {
        let state: (url: String, title: String)
        switch await currentPageState(transport: transport, tab: tab) {
        case let .failure(err):
            return .failure(err)
        case let .success(found):
            state = found
        }
        if case let .denied(code, reason) = BrowserGovernancePolicy.evaluateURL(state.url, profile: profile, allowAboutBlank: true) {
            return .failure(.domainBlocked(code: code, reason: reason))
        }

        let selectorJS = selector.map { Self.jsStringLiteral($0) } ?? "null"
        let js: String
        switch mode {
        case .interactive:
            js = """
            (function() {
                var rootSel = \(selectorJS);
                var root = rootSel ? document.querySelector(rootSel) : document;
                if (!root) return JSON.stringify({error: 'SELECTOR_NOT_FOUND'});
                var nodes = root.querySelectorAll('a,button,input,textarea,select,[role="button"],[role="link"],[role="textbox"],[contenteditable="true"]');
                var out = [];
                var maxEl = \(maxElements);
                var sensitiveNames = ['password','passwd','passcode','secret','token','api_key','apikey','cvv','cvc','csc','cardnumber','card_number','ssn','pin'];
                var sensitiveAC = ['current-password','new-password','one-time-code','cc-number','cc-csc','cc-exp','cc-exp-month','cc-exp-year'];
                function cssPath(el) {
                    if (el.id && document.querySelectorAll('#' + CSS.escape(el.id)).length === 1) return '#' + CSS.escape(el.id);
                    var parts = [];
                    var cur = el;
                    while (cur && cur.nodeType === 1 && parts.length < 5) {
                        var tag = cur.tagName.toLowerCase();
                        var p = cur.parentElement;
                        if (p) {
                            var sibs = Array.from(p.children).filter(function(c){ return c.tagName === cur.tagName; });
                            if (sibs.length > 1) tag += ':nth-of-type(' + (sibs.indexOf(cur) + 1) + ')';
                        }
                        parts.unshift(tag);
                        cur = p;
                    }
                    return parts.join(' > ');
                }
                for (var i = 0; i < nodes.length && out.length < maxEl; i++) {
                    var el = nodes[i];
                    var r = el.getBoundingClientRect();
                    var cs = getComputedStyle(el);
                    if (cs.display === 'none' || cs.visibility === 'hidden' || r.width <= 0 || r.height <= 0) continue;
                    var refId = 'e' + (out.length + 1);
                    el.setAttribute('data-shermanst-ref', refId);
                    var tag = el.tagName.toLowerCase();
                    var tp = (el.getAttribute('type') || '').toLowerCase();
                    var nm = el.getAttribute('name') || '';
                    var ac = (el.getAttribute('autocomplete') || '').toLowerCase();
                    var isPwd = (tp === 'password') || sensitiveAC.indexOf(ac) !== -1 || sensitiveNames.some(function(tok){ return nm.toLowerCase().indexOf(tok) !== -1; });
                    var lbl = el.getAttribute('aria-label') || el.getAttribute('placeholder') || '';
                    var txt = isPwd ? '' : ((el.innerText || el.textContent || '').trim().slice(0, 120));
                    var vlen = isPwd ? 0 : ((typeof el.value === 'string') ? el.value.length : 0);
                    out.push({
                        ref_id: refId,
                        tag: tag,
                        role: el.getAttribute('role') || tag,
                        type: tp,
                        name: nm,
                        label: lbl.slice(0, 120),
                        text_preview: txt,
                        selector: cssPath(el),
                        value_length: vlen,
                        is_password: isPwd,
                        redacted: isPwd,
                        bounds: { x: Math.round(r.left), y: Math.round(r.top), width: Math.round(r.width), height: Math.round(r.height) }
                    });
                }
                return JSON.stringify({ url: location.href, title: document.title, elements: out });
            })();
            """
        case .text:
            js = """
            (function() {
                var rootSel = \(selectorJS);
                var root = rootSel ? document.querySelector(rootSel) : document.body;
                if (!root) return JSON.stringify({error: 'SELECTOR_NOT_FOUND'});
                var raw = (root.innerText || '').trim();
                var truncated = raw.length > \(maxChars);
                return JSON.stringify({ url: location.href, title: document.title, text: raw.slice(0, \(maxChars)), truncated: truncated });
            })();
            """
        case .htmlExcerpt:
            js = """
            (function() {
                var rootSel = \(selectorJS);
                var root = rootSel ? document.querySelector(rootSel) : document.body;
                if (!root) return JSON.stringify({error: 'SELECTOR_NOT_FOUND'});
                var clone = root.cloneNode(true);
                var sensitiveNames = ['password','passwd','passcode','secret','token','api_key','apikey','cvv','cvc','csc','cardnumber','card_number','ssn','pin'];
                var sensitiveAC = ['current-password','new-password','one-time-code','cc-number','cc-csc','cc-exp','cc-exp-month','cc-exp-year'];
                function scrubNode(el) {
                    if (!el || el.nodeType !== 1) return;
                    var tp = (el.getAttribute('type') || '').toLowerCase();
                    var ac = (el.getAttribute('autocomplete') || '').toLowerCase();
                    var nm = (el.getAttribute('name') || '').toLowerCase();
                    var isSensitive = (tp === 'password' || tp === 'hidden')
                        || (ac.length > 0 && sensitiveAC.indexOf(ac) !== -1)
                        || sensitiveNames.some(function(tok){ return nm.indexOf(tok) !== -1; });
                    if (isSensitive) {
                        el.removeAttribute('value');
                        el.removeAttribute('data-value');
                        el.setAttribute('data-shermanst-redacted', 'true');
                    }
                }
                scrubNode(clone);
                clone.querySelectorAll('input,textarea,select,[name],[autocomplete]').forEach(scrubNode);
                var raw = clone.outerHTML || '';
                var truncated = raw.length > \(maxChars);
                return JSON.stringify({ url: location.href, title: document.title, html_excerpt: raw.slice(0, \(maxChars)), truncated: truncated });
            })();
            """
        }

        switch await executeJS(transport: transport, tab: tab, script: js, timeoutMs: 5_000) {
        case let .failure(err):
            return .failure(err)
        case let .success(rawString):
            guard let obj = Self.parseJSONStringDict(rawString) else {
                return .failure(.jsEvaluationFailed("DOM reader returned malformed JSON."))
            }
            if let err = obj["error"] as? String {
                return .failure(.elementNotFound(err))
            }
            let pageURL = (obj["url"] as? String) ?? state.url
            if case let .denied(code, reason) = BrowserGovernancePolicy.evaluateURL(pageURL, profile: profile, allowAboutBlank: true) {
                return .failure(.domainBlocked(code: code, reason: reason))
            }
            var response = obj
            response["status"] = "ok"
            response["browser"] = (transport == .safari) ? "safari" : "chrome"
            if mode == .interactive, let elements = obj["elements"] as? [[String: Any]] {
                let snapID = "dom-\(UUID().uuidString.lowercased().prefix(10))"
                var map: [String: BrowserSnapshotEntry] = [:]
                for el in elements {
                    if let refID = el["ref_id"] as? String,
                       let sel = el["selector"] as? String {
                        map[refID] = BrowserSnapshotEntry(refID: refID, selector: sel)
                    }
                }
                cacheSnapshot(BrowserSnapshotCacheEntry(
                    snapshotID: snapID,
                    url: pageURL,
                    entriesByRefID: map,
                    createdAt: Date()
                ))
                response["snapshot_id"] = snapID
                response["element_count"] = elements.count
            }
            return .success(response)
        }
    }

    func clickElement(
        transport: BrowserKind,
        tab: BrowserTabDescriptor?,
        refID: String?,
        snapshotID: String?,
        selector: String?,
        textContains: String?,
        profile: ScopedConnectionTargetProfile?
    ) async -> Result<BrowserBridgeJSONResponse, BrowserBridgeError> {
        let dictRes = await clickElementDict(transport: transport, tab: tab, refID: refID, snapshotID: snapshotID, selector: selector, textContains: textContains, profile: profile)
        if case .failure(.safariAppleEventsDisabled) = dictRes {
            let page = (try? await currentPageState(transport: transport, tab: tab).get()) ?? (url: "", title: "")
            return await MainActor.run {
                SafariAXWebAreaBridge.clickElementResponse(
                    refID: refID,
                    snapshotID: snapshotID,
                    textContains: textContains,
                    url: page.url,
                    title: page.title
                )
            }
        }
        return Self.encodeResponse(dictRes)
    }

    private func clickElementDict(
        transport: BrowserKind,
        tab: BrowserTabDescriptor?,
        refID: String?,
        snapshotID: String?,
        selector: String?,
        textContains: String?,
        profile: ScopedConnectionTargetProfile?
    ) async -> Result<[String: Any], BrowserBridgeError> {
        guard case let .success(state) = await currentPageState(transport: transport, tab: tab) else {
            return .failure(.unavailable("Could not query current browser tab URL."))
        }
        if case let .denied(code, reason) = BrowserGovernancePolicy.evaluateURL(state.url, profile: profile, allowAboutBlank: true) {
            return .failure(.domainBlocked(code: code, reason: reason))
        }

        let resolvedSelector = resolveCachedSelector(refID: refID, snapshotID: snapshotID) ?? selector
        let js = """
        (function() {
            var refId = \(refID.map { Self.jsStringLiteral($0) } ?? "null");
            var sel = \(resolvedSelector.map { Self.jsStringLiteral($0) } ?? "null");
            var textSub = \(textContains.map { Self.jsStringLiteral($0.lowercased()) } ?? "null");
            var el = null;
            if (refId) el = document.querySelector('[data-shermanst-ref="' + refId.replace(/"/g, '') + '"]');
            if (!el && sel) el = document.querySelector(sel);
            if (!el && textSub) {
                var cand = document.querySelectorAll('a,button,input,textarea,select,[role="button"],[role="link"]');
                for (var i = 0; i < cand.length; i++) {
                    var t = (cand[i].innerText || cand[i].getAttribute('aria-label') || '').toLowerCase();
                    if (t.indexOf(textSub) !== -1) { el = cand[i]; break; }
                }
            }
            if (!el) return JSON.stringify({error: 'No DOM element matched target.'});
            var beforeURL = location.href;
            el.scrollIntoView({block: 'center', inline: 'center', behavior: 'instant'});
            if (typeof el.focus === 'function') el.focus();
            el.click();
            var r = el.getBoundingClientRect();
            return JSON.stringify({
                clicked: true,
                url: location.href,
                title: document.title,
                focused_tag: (document.activeElement && document.activeElement.tagName) ? document.activeElement.tagName.toLowerCase() : el.tagName.toLowerCase(),
                changed: (location.href !== beforeURL),
                bounds: { x: Math.round(r.left), y: Math.round(r.top), width: Math.round(r.width), height: Math.round(r.height) }
            });
        })();
        """
        switch await executeJS(transport: transport, tab: tab, script: js, timeoutMs: 5_000) {
        case let .failure(err):
            return .failure(err)
        case let .success(raw):
            guard var obj = Self.parseJSONStringDict(raw) else {
                return .failure(.jsEvaluationFailed("Click returned invalid JSON."))
            }
            if let err = obj["error"] as? String {
                return .failure(.elementNotFound(err))
            }
            obj["status"] = "ok"
            obj["browser"] = (transport == .safari) ? "safari" : "chrome"
            return .success(obj)
        }
    }

    func fillElement(
        transport: BrowserKind,
        tab: BrowserTabDescriptor?,
        refID: String?,
        snapshotID: String?,
        selector: String?,
        value: String,
        clearFirst: Bool,
        submit: Bool,
        profile: ScopedConnectionTargetProfile?
    ) async -> Result<BrowserBridgeJSONResponse, BrowserBridgeError> {
        let dictRes = await fillElementDict(transport: transport, tab: tab, refID: refID, snapshotID: snapshotID, selector: selector, value: value, clearFirst: clearFirst, submit: submit, profile: profile)
        if case .failure(.safariAppleEventsDisabled) = dictRes {
            let page = (try? await currentPageState(transport: transport, tab: tab).get()) ?? (url: "", title: "")
            return await MainActor.run {
                SafariAXWebAreaBridge.fillElementResponse(
                    refID: refID,
                    snapshotID: snapshotID,
                    value: value,
                    clearFirst: clearFirst,
                    submit: submit,
                    url: page.url,
                    title: page.title
                )
            }
        }
        return Self.encodeResponse(dictRes)
    }

    private func fillElementDict(
        transport: BrowserKind,
        tab: BrowserTabDescriptor?,
        refID: String?,
        snapshotID: String?,
        selector: String?,
        value: String,
        clearFirst: Bool,
        submit: Bool,
        profile: ScopedConnectionTargetProfile?
    ) async -> Result<[String: Any], BrowserBridgeError> {
        guard case let .success(state) = await currentPageState(transport: transport, tab: tab) else {
            return .failure(.unavailable("Could not query current browser tab URL."))
        }
        if case let .denied(code, reason) = BrowserGovernancePolicy.evaluateURL(state.url, profile: profile, allowAboutBlank: true) {
            return .failure(.domainBlocked(code: code, reason: reason))
        }

        let resolvedSelector = resolveCachedSelector(refID: refID, snapshotID: snapshotID) ?? selector
        let js = """
        (function() {
            var refId = \(refID.map { Self.jsStringLiteral($0) } ?? "null");
            var sel = \(resolvedSelector.map { Self.jsStringLiteral($0) } ?? "null");
            var el = null;
            if (refId) el = document.querySelector('[data-shermanst-ref="' + refId.replace(/"/g, '') + '"]');
            if (!el && sel) el = document.querySelector(sel);
            if (!el) return JSON.stringify({error: 'No DOM input matched target.'});
            el.scrollIntoView({block: 'center', inline: 'center', behavior: 'instant'});
            if (typeof el.focus === 'function') el.focus();
            var tp = (el.getAttribute('type') || '').toLowerCase();
            var nm = (el.getAttribute('name') || '').toLowerCase();
            var redacted = (tp === 'password' || nm.indexOf('password') !== -1 || nm.indexOf('secret') !== -1 || nm.indexOf('token') !== -1);
            var val = \(Self.jsStringLiteral(value));
            var clearFirst = \(clearFirst ? "true" : "false");
            if (el.isContentEditable) {
                el.textContent = clearFirst ? val : ((el.textContent || '') + val);
            } else {
                var nextVal = clearFirst ? val : ((el.value || '') + val);
                var proto = (el.tagName === 'TEXTAREA') ? window.HTMLTextAreaElement.prototype : window.HTMLInputElement.prototype;
                var desc = Object.getOwnPropertyDescriptor(proto, 'value');
                if (desc && typeof desc.set === 'function') {
                    desc.set.call(el, nextVal);
                } else {
                    el.value = nextVal;
                }
            }
            el.dispatchEvent(new Event('input', { bubbles: true }));
            el.dispatchEvent(new Event('change', { bubbles: true }));
            if (\(submit ? "true" : "false")) {
                el.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', code: 'Enter', keyCode: 13, which: 13, bubbles: true }));
                el.dispatchEvent(new KeyboardEvent('keyup', { key: 'Enter', code: 'Enter', keyCode: 13, which: 13, bubbles: true }));
                if (el.form && typeof el.form.requestSubmit === 'function') {
                    el.form.requestSubmit();
                } else if (el.form && typeof el.form.submit === 'function') {
                    el.form.submit();
                }
            }
            return JSON.stringify({
                filled: true,
                value_length: val.length,
                url: location.href,
                title: document.title,
                redacted: redacted
            });
        })();
        """
        switch await executeJS(transport: transport, tab: tab, script: js, timeoutMs: 5_000) {
        case let .failure(err):
            return .failure(err)
        case let .success(raw):
            guard var obj = Self.parseJSONStringDict(raw) else {
                return .failure(.jsEvaluationFailed("Fill returned invalid JSON."))
            }
            if let err = obj["error"] as? String {
                return .failure(.elementNotFound(err))
            }
            obj["status"] = "ok"
            obj["browser"] = (transport == .safari) ? "safari" : "chrome"
            return .success(obj)
        }
    }

    func evalJS(
        transport: BrowserKind,
        tab: BrowserTabDescriptor?,
        expression: String,
        timeoutMs: Int,
        profile: ScopedConnectionTargetProfile?
    ) async -> Result<BrowserBridgeJSONResponse, BrowserBridgeError> {
        Self.encodeResponse(await evalJSDict(transport: transport, tab: tab, expression: expression, timeoutMs: timeoutMs, profile: profile))
    }

    private func evalJSDict(
        transport: BrowserKind,
        tab: BrowserTabDescriptor?,
        expression: String,
        timeoutMs: Int,
        profile: ScopedConnectionTargetProfile?
    ) async -> Result<[String: Any], BrowserBridgeError> {
        guard case let .success(state) = await currentPageState(transport: transport, tab: tab) else {
            return .failure(.unavailable("Could not query current browser tab URL."))
        }
        if case let .denied(code, reason) = BrowserGovernancePolicy.evaluateURL(state.url, profile: profile, allowAboutBlank: true) {
            return .failure(.domainBlocked(code: code, reason: reason))
        }

        let wrapped = """
        (function() {
            try {
                var __res = (function() { return (\(expression)); })();
                if (__res === undefined) {
                    try { __res = eval(\(Self.jsStringLiteral(expression))); } catch (e2) {}
                }
                var serialized = (typeof __res === 'string') ? __res : JSON.stringify(__res === undefined ? null : __res);
                if (typeof serialized !== 'string') serialized = String(__res);
                return JSON.stringify({ result: serialized, url: location.href });
            } catch (e) {
                return JSON.stringify({ error: String(e && e.message ? e.message : e) });
            }
        })();
        """
        switch await executeJS(transport: transport, tab: tab, script: wrapped, timeoutMs: timeoutMs) {
        case let .failure(err):
            return .failure(err)
        case let .success(raw):
            guard let obj = Self.parseJSONStringDict(raw) else {
                return .failure(.jsEvaluationFailed("JS evaluation returned non-JSON result."))
            }
            if let err = obj["error"] as? String {
                return .failure(.jsEvaluationFailed(err))
            }
            let rawResult = (obj["result"] as? String) ?? ""
            let truncated = rawResult.utf8.count > Self.maxEvalResultBytes
            let bounded = truncated ? String(rawResult.prefix(Self.maxEvalResultBytes)) : rawResult
            return .success([
                "status": "ok",
                "browser": (transport == .safari) ? "safari" : "chrome",
                "result": bounded,
                "truncated": truncated,
                "url": (obj["url"] as? String) ?? state.url
            ])
        }
    }

    // MARK: - Snapshot Cache

    private func cacheSnapshot(_ entry: BrowserSnapshotCacheEntry) {
        pruneSnapshots()
        snapshots[entry.snapshotID] = entry
        snapshotOrder.removeAll { $0 == entry.snapshotID }
        snapshotOrder.append(entry.snapshotID)
        while snapshotOrder.count > Self.maxSnapshots {
            let oldest = snapshotOrder.removeFirst()
            snapshots.removeValue(forKey: oldest)
        }
    }

    private func resolveCachedSelector(refID: String?, snapshotID: String?) -> String? {
        pruneSnapshots()
        guard let refID else { return nil }
        if let snapshotID, let entry = snapshots[snapshotID]?.entriesByRefID[refID] {
            return entry.selector
        }
        for sid in snapshotOrder.reversed() {
            if let entry = snapshots[sid]?.entriesByRefID[refID] {
                return entry.selector
            }
        }
        return nil
    }

    private func pruneSnapshots() {
        let cutoff = Date().addingTimeInterval(-Self.snapshotTTLSeconds)
        let expired = snapshots.values.filter { $0.createdAt < cutoff }.map(\.snapshotID)
        for id in expired {
            snapshots.removeValue(forKey: id)
            snapshotOrder.removeAll { $0 == id }
        }
    }

    // MARK: - Underlying Transports (CDP + Safari AppleScript)

    private func activeManagedCDPPort() -> Int? {
        managedBrowsersByScope.values.first(where: { $0.process.isRunning })?.port
    }

    private func executeJS(
        transport: BrowserKind,
        tab: BrowserTabDescriptor?,
        script: String,
        timeoutMs: Int
    ) async -> Result<String, BrowserBridgeError> {
        switch transport {
        case .chrome, .chromium, .auto:
            let port = tab?.cdpPort ?? activeManagedCDPPort() ?? resolvedCDPPort()
            let targetTab: BrowserTabDescriptor?
            if let tab {
                targetTab = tab
            } else {
                targetTab = await fetchCDPTabs(port: port)?.first
            }
            guard let active = targetTab, let wsURL = active.webSocketDebuggerURL else {
                return .failure(.unavailable("No active Chrome/Chromium CDP debuggable tab found."))
            }
            do {
                let res = try await cdpEvaluateJS(wsURL: wsURL, expression: script, timeoutMs: timeoutMs)
                if let val = res["value"] as? String {
                    return .success(val)
                }
                if let val = res["value"] {
                    return .success(String(describing: val))
                }
                return .failure(.jsEvaluationFailed("CDP evaluation returned no string value."))
            } catch {
                return .failure(.jsEvaluationFailed(error.localizedDescription))
            }

        case .safari:
            let appleScript = """
            tell application "Safari"
                if (count of windows) is 0 then error "NO_SAFARI_WINDOW"
                do JavaScript "\(Self.appleScriptEscaped(script))" in current tab of front window
            end tell
            """
            return await runAppleScript(appleScript)
        }
    }

    private func isSafariRunning() async -> Bool {
        await MainActor.run {
            NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Safari").contains { !$0.isTerminated }
        }
    }

    private func ensureSafariRunning() async -> Bool {
        if await isSafariRunning() {
            return true
        }
        guard let safariURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Safari") else {
            return false
        }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        _ = try? await NSWorkspace.shared.openApplication(at: safariURL, configuration: config)
        for _ in 0..<20 {
            if await isSafariRunning() {
                return true
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return false
    }

    private func fetchCDPTabs(port: Int) async -> [BrowserTabDescriptor]? {
        guard let data = await httpRequest(urlString: "http://127.0.0.1:\(port)/json/list", timeoutSeconds: 0.45),
              let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return nil
        }
        return list.compactMap { item in
            guard (item["type"] as? String) == "page",
                  let id = item["id"] as? String else { return nil }
            let rawWS = item["webSocketDebuggerUrl"] as? String
            if let ws = rawWS, !Self.isAllowedLoopbackCDPWebSocketURL(ws, expectedPort: port) {
                return nil
            }
            return BrowserTabDescriptor(
                id: id,
                url: (item["url"] as? String) ?? "",
                title: (item["title"] as? String) ?? "",
                webSocketDebuggerURL: rawWS,
                cdpPort: port
            )
        }
    }

    private static func reserveEphemeralLoopbackPort() -> UInt16? {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { _ = Darwin.close(fd) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else { return nil }

        var assigned = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let got = withUnsafeMutablePointer(to: &assigned) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.getsockname(fd, sockPtr, &len)
            }
        }
        guard got == 0 else { return nil }
        return UInt16(bigEndian: assigned.sin_port)
    }

    private func httpRequest(urlString: String, method: String = "GET", timeoutSeconds: TimeInterval = 1.5) async -> Data? {
        guard let url = URL(string: urlString) else { return nil }
        var req = URLRequest(url: url, timeoutInterval: timeoutSeconds)
        req.httpMethod = method
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeoutSeconds
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        guard let (data, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse,
              (200...299).contains(http.statusCode) else {
            return nil
        }
        return data
    }

    private func cdpEvaluateJS(
        wsURL: String,
        expression: String,
        timeoutMs: Int
    ) async throws -> [String: Any] {
        guard let url = URL(string: wsURL) else {
            throw BrowserBridgeError.unavailable("Invalid CDP WebSocket URL.")
        }
        let session = URLSession(configuration: .ephemeral)
        let ws = session.webSocketTask(with: url)
        ws.resume()
        defer {
            ws.cancel(with: .normalClosure, reason: nil)
            session.invalidateAndCancel()
        }

        let rpcPayload: [String: Any] = [
            "id": 1,
            "method": "Runtime.evaluate",
            "params": [
                "expression": expression,
                "returnByValue": true,
                "awaitPromise": true
            ]
        ]
        let reqData = try JSONSerialization.data(withJSONObject: rpcPayload)
        guard let reqText = String(data: reqData, encoding: .utf8) else {
            throw BrowserBridgeError.jsEvaluationFailed("Failed to encode CDP message.")
        }
        try await ws.send(.string(reqText))

        let deadline = Date().addingTimeInterval(Double(max(500, timeoutMs)) / 1000.0)
        while Date() < deadline {
            let msg = try await ws.receive()
            let msgData: Data?
            switch msg {
            case let .string(text): msgData = text.data(using: .utf8)
            case let .data(data): msgData = data
            @unknown default: msgData = nil
            }
            guard let msgData,
                  let obj = try? JSONSerialization.jsonObject(with: msgData) as? [String: Any],
                  (obj["id"] as? Int) == 1 else {
                continue
            }
            if let rpcErr = obj["error"] as? [String: Any] {
                let errMsg = (rpcErr["message"] as? String) ?? "Unknown CDP error"
                throw BrowserBridgeError.jsEvaluationFailed(errMsg)
            }
            if let result = obj["result"] as? [String: Any],
               let inner = result["result"] as? [String: Any] {
                return inner
            }
            return [:]
        }
        throw BrowserBridgeError.jsEvaluationFailed("Timed out waiting for CDP Runtime.evaluate response.")
    }

    private func runAppleScript(_ source: String) async -> Result<String, BrowserBridgeError> {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                proc.arguments = ["-e", source]
                let stdout = Pipe()
                let stderr = Pipe()
                proc.standardOutput = stdout
                proc.standardError = stderr
                do {
                    try proc.run()
                    proc.waitUntilExit()
                    let outData = stdout.fileHandleForReading.readDataToEndOfFile()
                    let errData = stderr.fileHandleForReading.readDataToEndOfFile()
                    if proc.terminationStatus == 0 {
                        let text = String(data: outData, encoding: .utf8)?.trimmingCharacters(in: .newlines) ?? ""
                        continuation.resume(returning: .success(text))
                    } else {
                        let errText = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "AppleScript failed"
                        if errText.contains("Allow JavaScript from Apple Events") || errText.contains("-1743") || errText.contains("not authorized") {
                            continuation.resume(returning: .failure(.safariAppleEventsDisabled))
                        } else {
                            continuation.resume(returning: .failure(.jsEvaluationFailed(errText)))
                        }
                    }
                } catch {
                    continuation.resume(returning: .failure(.unavailable(error.localizedDescription)))
                }
            }
        }
    }

    private static func encodeResponse(_ result: Result<[String: Any], BrowserBridgeError>) -> Result<BrowserBridgeJSONResponse, BrowserBridgeError> {
        switch result {
        case let .failure(err):
            return .failure(err)
        case let .success(dict):
            let data = (try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys, .prettyPrinted])) ?? Data()
            let text = String(data: data, encoding: .utf8) ?? "{}"
            return .success(BrowserBridgeJSONResponse(jsonText: text, targetURL: dict["url"] as? String))
        }
    }

    private static func jsStringLiteral(_ value: String) -> String {
        if let data = try? JSONSerialization.data(withJSONObject: [value]),
           let arr = String(data: data, encoding: .utf8),
           arr.count >= 2 {
            return String(arr.dropFirst().dropLast())
        }
        return "\"\""
    }

    private static func appleScriptEscaped(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "")
    }

    private static func parseJSONStringDict(_ text: String?) -> [String: Any]? {
        guard let text, let data = text.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private static func parseSafariTabID(_ raw: String) -> (windowIndex: Int, tabIndex: Int)? {
        guard raw.hasPrefix("w"),
              let tPos = raw.firstIndex(of: "t"),
              let w = Int(raw[raw.index(after: raw.startIndex)..<tPos]),
              let t = Int(raw[raw.index(after: tPos)...]),
              w >= 1, t >= 1 else {
            return nil
        }
        return (w, t)
    }
}
