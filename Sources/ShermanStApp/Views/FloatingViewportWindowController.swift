import AppKit
import SwiftUI
import ShermanStCore

/// Persisted user preferences for floating Screen and Terminal PiP windows.
final class FloatingViewportPreferences: @unchecked Sendable {
    static let minimumOpacity: Double = 0.35
    static let maximumOpacity: Double = 1.0
    static let defaultOpacity: Double = 0.95
    static let minimumWindowSize = NSSize(width: 360, height: 240)

    static let screenAlwaysOnTopKey = "floating.screen.alwaysOnTop"
    static let screenOpacityKey = "floating.screen.opacity"
    static let terminalAlwaysOnTopKey = "floating.terminal.alwaysOnTop"
    static let terminalOpacityKey = "floating.terminal.opacity"

    private let defaults: UserDefaults
    private let lock = NSLock()

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    static func clampedOpacity(_ value: Double) -> Double {
        guard value.isFinite else { return defaultOpacity }
        return min(max(value, minimumOpacity), maximumOpacity)
    }

    var screenAlwaysOnTop: Bool {
        get {
            lock.lock(); defer { lock.unlock() }
            if defaults.object(forKey: Self.screenAlwaysOnTopKey) == nil { return true }
            return defaults.bool(forKey: Self.screenAlwaysOnTopKey)
        }
        set {
            lock.lock(); defer { lock.unlock() }
            defaults.set(newValue, forKey: Self.screenAlwaysOnTopKey)
        }
    }

    var screenOpacity: Double {
        get {
            lock.lock(); defer { lock.unlock() }
            if defaults.object(forKey: Self.screenOpacityKey) == nil { return Self.defaultOpacity }
            return Self.clampedOpacity(defaults.double(forKey: Self.screenOpacityKey))
        }
        set {
            lock.lock(); defer { lock.unlock() }
            defaults.set(Self.clampedOpacity(newValue), forKey: Self.screenOpacityKey)
        }
    }

    var terminalAlwaysOnTop: Bool {
        get {
            lock.lock(); defer { lock.unlock() }
            if defaults.object(forKey: Self.terminalAlwaysOnTopKey) == nil { return true }
            return defaults.bool(forKey: Self.terminalAlwaysOnTopKey)
        }
        set {
            lock.lock(); defer { lock.unlock() }
            defaults.set(newValue, forKey: Self.terminalAlwaysOnTopKey)
        }
    }

    var terminalOpacity: Double {
        get {
            lock.lock(); defer { lock.unlock() }
            if defaults.object(forKey: Self.terminalOpacityKey) == nil { return Self.defaultOpacity }
            return Self.clampedOpacity(defaults.double(forKey: Self.terminalOpacityKey))
        }
        set {
            lock.lock(); defer { lock.unlock() }
            defaults.set(Self.clampedOpacity(newValue), forKey: Self.terminalOpacityKey)
        }
    }
}

/// Manages resizable, always-on-top, opacity-adjustable floating PiP windows
/// for the Agent Screen (`⌘⇧F`) and Live Terminal (`⌘⇧T`).
@MainActor
final class FloatingViewportWindowController: NSObject, ObservableObject, NSWindowDelegate {
    @Published private(set) var isScreenFloating: Bool = false
    @Published private(set) var isTerminalFloating: Bool = false
    @Published private(set) var detachedSpatialNodes: Set<SpatialNodeID> = []
    @Published var detachedNodeAlwaysOnTop: [SpatialNodeID: Bool] = [:]
    @Published var detachedNodeOpacity: [SpatialNodeID: Double] = [:]
    @Published var screenAlwaysOnTop: Bool {
        didSet {
            preferences.screenAlwaysOnTop = screenAlwaysOnTop
            applyWindowStyle(screenWindow, alwaysOnTop: screenAlwaysOnTop, opacity: screenOpacity)
        }
    }
    @Published var screenOpacity: Double {
        didSet {
            let clamped = FloatingViewportPreferences.clampedOpacity(screenOpacity)
            if clamped != screenOpacity {
                screenOpacity = clamped
                return
            }
            preferences.screenOpacity = clamped
            applyWindowStyle(screenWindow, alwaysOnTop: screenAlwaysOnTop, opacity: clamped)
        }
    }
    @Published var terminalAlwaysOnTop: Bool {
        didSet {
            preferences.terminalAlwaysOnTop = terminalAlwaysOnTop
            applyWindowStyle(terminalWindow, alwaysOnTop: terminalAlwaysOnTop, opacity: terminalOpacity)
        }
    }
    @Published var terminalOpacity: Double {
        didSet {
            let clamped = FloatingViewportPreferences.clampedOpacity(terminalOpacity)
            if clamped != terminalOpacity {
                terminalOpacity = clamped
                return
            }
            preferences.terminalOpacity = clamped
            applyWindowStyle(terminalWindow, alwaysOnTop: terminalAlwaysOnTop, opacity: clamped)
        }
    }

    let preferences: FloatingViewportPreferences
    private let screenPreviewModel: LiveScreenPreviewModel
    private let liveTerminalModel: LiveTerminalSessionModel
    private let hudController: SupervisionHUDController
    private let policyStore: SupervisedGUIPolicyStore
    private let themeStore: ShermanStThemeStore
    private let virtualDisplayManager: VirtualDisplayManager
    private let sshConnectionManager: SSHGuestConnectionManager?
    private let telemetryModel: ExecutionTelemetryModel?
    #if arch(arm64)
    private let agentVMManager: AgentVMManager
    #endif

    private var screenWindow: NSWindow?
    private var terminalWindow: NSWindow?
    private var detachedModuleWindows: [SpatialNodeID: NSWindow] = [:]

    #if arch(arm64)
    init(
        preferences: FloatingViewportPreferences = FloatingViewportPreferences(),
        screenPreviewModel: LiveScreenPreviewModel,
        liveTerminalModel: LiveTerminalSessionModel,
        hudController: SupervisionHUDController,
        virtualDisplayManager: VirtualDisplayManager,
        agentVMManager: AgentVMManager,
        sshConnectionManager: SSHGuestConnectionManager? = nil,
        telemetryModel: ExecutionTelemetryModel? = nil,
        policyStore: SupervisedGUIPolicyStore = .shared,
        themeStore: ShermanStThemeStore = .shared
    ) {
        self.preferences = preferences
        self.screenPreviewModel = screenPreviewModel
        self.liveTerminalModel = liveTerminalModel
        self.hudController = hudController
        self.virtualDisplayManager = virtualDisplayManager
        self.agentVMManager = agentVMManager
        self.sshConnectionManager = sshConnectionManager
        self.telemetryModel = telemetryModel
        self.policyStore = policyStore
        self.themeStore = themeStore
        self.screenAlwaysOnTop = preferences.screenAlwaysOnTop
        self.screenOpacity = preferences.screenOpacity
        self.terminalAlwaysOnTop = preferences.terminalAlwaysOnTop
        self.terminalOpacity = preferences.terminalOpacity
        super.init()
    }
    #else
    init(
        preferences: FloatingViewportPreferences = FloatingViewportPreferences(),
        screenPreviewModel: LiveScreenPreviewModel,
        liveTerminalModel: LiveTerminalSessionModel,
        hudController: SupervisionHUDController,
        virtualDisplayManager: VirtualDisplayManager,
        sshConnectionManager: SSHGuestConnectionManager? = nil,
        telemetryModel: ExecutionTelemetryModel? = nil,
        policyStore: SupervisedGUIPolicyStore = .shared,
        themeStore: ShermanStThemeStore = .shared
    ) {
        self.preferences = preferences
        self.screenPreviewModel = screenPreviewModel
        self.liveTerminalModel = liveTerminalModel
        self.hudController = hudController
        self.virtualDisplayManager = virtualDisplayManager
        self.sshConnectionManager = sshConnectionManager
        self.telemetryModel = telemetryModel
        self.policyStore = policyStore
        self.themeStore = themeStore
        self.screenAlwaysOnTop = preferences.screenAlwaysOnTop
        self.screenOpacity = preferences.screenOpacity
        self.terminalAlwaysOnTop = preferences.terminalAlwaysOnTop
        self.terminalOpacity = preferences.terminalOpacity
        super.init()
    }
    #endif

    func toggleScreenFloating() {
        if isScreenFloating {
            dockScreen()
        } else {
            floatScreen()
        }
    }

    func toggleTerminalFloating() {
        if isTerminalFloating {
            dockTerminal()
        } else {
            floatTerminal()
        }
    }

    func floatScreen() {
        if let existing = screenWindow {
            applyWindowStyle(existing, alwaysOnTop: screenAlwaysOnTop, opacity: screenOpacity)
            existing.makeKeyAndOrderFront(nil)
            isScreenFloating = true
            return
        }

        let visibleFrame = NSScreen.main?.visibleFrame ?? NSRect(x: 80, y: 80, width: 1280, height: 800)
        let size = NSSize(width: 600, height: 390)
        let origin = NSPoint(
            x: visibleFrame.maxX - size.width - 28,
            y: visibleFrame.maxY - size.height - 28
        )
        let window = NSWindow(
            contentRect: NSRect(origin: origin, size: size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Sherman St — Floating Screen"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.minSize = FloatingViewportPreferences.minimumWindowSize
        window.delegate = self

        #if arch(arm64)
        let rootView = FloatingScreenPiPView(
            floatingController: self,
            screenPreviewModel: screenPreviewModel,
            hudController: hudController,
            virtualDisplayManager: virtualDisplayManager,
            agentVMManager: agentVMManager,
            sshConnectionManager: sshConnectionManager,
            telemetryModel: telemetryModel,
            themeStore: themeStore,
            policyStore: policyStore
        )
        #else
        let rootView = FloatingScreenPiPView(
            floatingController: self,
            screenPreviewModel: screenPreviewModel,
            hudController: hudController,
            virtualDisplayManager: virtualDisplayManager,
            sshConnectionManager: sshConnectionManager,
            telemetryModel: telemetryModel,
            themeStore: themeStore,
            policyStore: policyStore
        )
        #endif
        window.contentView = NSHostingView(rootView: rootView)
        applyWindowStyle(window, alwaysOnTop: screenAlwaysOnTop, opacity: screenOpacity)
        window.makeKeyAndOrderFront(nil)
        screenWindow = window
        isScreenFloating = true
    }

    func dockScreen() {
        screenWindow?.orderOut(nil)
        isScreenFloating = false
    }

    func floatTerminal() {
        if let existing = terminalWindow {
            applyWindowStyle(existing, alwaysOnTop: terminalAlwaysOnTop, opacity: terminalOpacity)
            existing.makeKeyAndOrderFront(nil)
            isTerminalFloating = true
            return
        }

        let visibleFrame = NSScreen.main?.visibleFrame ?? NSRect(x: 80, y: 80, width: 1280, height: 800)
        let size = NSSize(width: 520, height: 300)
        let origin = NSPoint(
            x: visibleFrame.maxX - size.width - 28,
            y: visibleFrame.minY + 28
        )
        let window = NSWindow(
            contentRect: NSRect(origin: origin, size: size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Sherman St — Floating Terminal"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.minSize = FloatingViewportPreferences.minimumWindowSize
        window.delegate = self

        let rootView = FloatingTerminalPiPView(
            floatingController: self,
            liveTerminalModel: liveTerminalModel,
            themeStore: themeStore
        )
        window.contentView = NSHostingView(rootView: rootView)
        applyWindowStyle(window, alwaysOnTop: terminalAlwaysOnTop, opacity: terminalOpacity)
        window.makeKeyAndOrderFront(nil)
        terminalWindow = window
        isTerminalFloating = true
    }

    func dockTerminal() {
        terminalWindow?.orderOut(nil)
        isTerminalFloating = false
    }

    func dockAll() {
        dockScreen()
        dockTerminal()
        for nodeID in Array(detachedModuleWindows.keys) {
            dockSpatialNode(nodeID)
        }
    }

    func isNodeDetached(_ nodeID: SpatialNodeID) -> Bool {
        switch nodeID {
        case .screenFeed: return isScreenFloating
        case .terminal: return isTerminalFloating
        default: return detachedSpatialNodes.contains(nodeID)
        }
    }

    func floatSpatialNode(
        _ nodeID: SpatialNodeID,
        preferredSize: CGSize = CGSize(width: 560, height: 420),
        @ViewBuilder content: @escaping () -> AnyView
    ) {
        if nodeID == .screenFeed {
            floatScreen()
            return
        }
        if nodeID == .terminal {
            floatTerminal()
            return
        }
        let alwaysOnTop = detachedNodeAlwaysOnTop[nodeID] ?? true
        let opacity = FloatingViewportPreferences.clampedOpacity(detachedNodeOpacity[nodeID] ?? FloatingViewportPreferences.defaultOpacity)
        if detachedNodeAlwaysOnTop[nodeID] == nil { detachedNodeAlwaysOnTop[nodeID] = alwaysOnTop }
        if detachedNodeOpacity[nodeID] == nil { detachedNodeOpacity[nodeID] = opacity }

        if let existing = detachedModuleWindows[nodeID] {
            applyWindowStyle(existing, alwaysOnTop: alwaysOnTop, opacity: opacity)
            existing.makeKeyAndOrderFront(nil)
            detachedSpatialNodes.insert(nodeID)
            return
        }

        let visibleFrame = NSScreen.main?.visibleFrame ?? NSRect(x: 80, y: 80, width: 1280, height: 800)
        let size = NSSize(
            width: max(380, min(preferredSize.width, 960)),
            height: max(260, min(preferredSize.height, 740))
        )
        let cascadeOffset = CGFloat(detachedModuleWindows.count * 26)
        let origin = NSPoint(
            x: visibleFrame.midX - size.width / 2.0 + cascadeOffset,
            y: visibleFrame.midY - size.height / 2.0 - cascadeOffset
        )
        let window = NSWindow(
            contentRect: NSRect(origin: origin, size: size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Sherman St — \(nodeID.shortLabel)"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.minSize = FloatingViewportPreferences.minimumWindowSize
        window.delegate = self

        let rootView = FloatingSpatialModuleWindowView(
            nodeID: nodeID,
            floatingController: self,
            themeStore: themeStore,
            contentBuilder: content
        )
        window.contentView = NSHostingView(rootView: rootView)
        applyWindowStyle(window, alwaysOnTop: alwaysOnTop, opacity: opacity)
        window.makeKeyAndOrderFront(nil)
        detachedModuleWindows[nodeID] = window
        detachedSpatialNodes.insert(nodeID)
    }

    func dockSpatialNode(_ nodeID: SpatialNodeID) {
        if nodeID == .screenFeed {
            dockScreen()
            return
        }
        if nodeID == .terminal {
            dockTerminal()
            return
        }
        detachedModuleWindows[nodeID]?.orderOut(nil)
        detachedSpatialNodes.remove(nodeID)
    }

    func setDetachedAlwaysOnTop(_ enabled: Bool, for nodeID: SpatialNodeID) {
        detachedNodeAlwaysOnTop[nodeID] = enabled
        applyWindowStyle(
            detachedModuleWindows[nodeID],
            alwaysOnTop: enabled,
            opacity: detachedNodeOpacity[nodeID] ?? FloatingViewportPreferences.defaultOpacity
        )
    }

    func setDetachedOpacity(_ opacity: Double, for nodeID: SpatialNodeID) {
        let clamped = FloatingViewportPreferences.clampedOpacity(opacity)
        detachedNodeOpacity[nodeID] = clamped
        applyWindowStyle(
            detachedModuleWindows[nodeID],
            alwaysOnTop: detachedNodeAlwaysOnTop[nodeID] ?? true,
            opacity: clamped
        )
    }

    func windowWillClose(_ notification: Notification) {
        guard let closedWindow = notification.object as? NSWindow else { return }
        if closedWindow === screenWindow {
            isScreenFloating = false
        } else if closedWindow === terminalWindow {
            isTerminalFloating = false
        } else if let pair = detachedModuleWindows.first(where: { $0.value === closedWindow }) {
            detachedSpatialNodes.remove(pair.key)
        }
    }

    private func applyWindowStyle(_ window: NSWindow?, alwaysOnTop: Bool, opacity: Double) {
        guard let window else { return }
        window.appearance = NSAppearance(named: .darkAqua)
        window.level = alwaysOnTop ? .floating : .normal
        window.collectionBehavior = alwaysOnTop
            ? [.canJoinAllSpaces, .fullScreenAuxiliary]
            : [.fullScreenAuxiliary]
        window.alphaValue = CGFloat(FloatingViewportPreferences.clampedOpacity(opacity))
    }
}

private struct FloatingScreenPiPView: View {
    @ObservedObject var floatingController: FloatingViewportWindowController
    @ObservedObject var screenPreviewModel: LiveScreenPreviewModel
    @ObservedObject var hudController: SupervisionHUDController
    @ObservedObject var virtualDisplayManager: VirtualDisplayManager
    #if arch(arm64)
    @ObservedObject var agentVMManager: AgentVMManager
    #endif
    let sshConnectionManager: SSHGuestConnectionManager?
    let telemetryModel: ExecutionTelemetryModel?
    @ObservedObject var themeStore: ShermanStThemeStore
    let policyStore: SupervisedGUIPolicyStore

    var body: some View {
        VStack(spacing: 0) {
            // Compact PiP header bar
            HStack(spacing: 10) {
                Image(systemName: policyStore.executionTargetMode.sfSymbol)
                    .foregroundStyle(.secondary)
                Text(policyStore.executionTargetMode.shortLabel)
                    .font(.caption.weight(.semibold))

                if hudController.activeSession != nil {
                    Text(hudController.remainingTimeText)
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.green.opacity(0.2), in: Capsule())

                    Button(hudController.isPaused ? "Resume" : "Pause") {
                        if hudController.isPaused {
                            hudController.resumeSession()
                        } else {
                            hudController.pauseSession()
                        }
                    }
                    .controlSize(.mini)

                    Button("Stop", role: .destructive) {
                        hudController.stopSession()
                    }
                    .controlSize(.mini)
                }

                Spacer(minLength: 4)

                HStack(spacing: 4) {
                    Image(systemName: "circle.lefthalf.filled")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Slider(
                        value: $floatingController.screenOpacity,
                        in: FloatingViewportPreferences.minimumOpacity...FloatingViewportPreferences.maximumOpacity
                    )
                    .frame(width: 72)
                    Text("\(Int(round(floatingController.screenOpacity * 100)))%")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 34, alignment: .trailing)
                }
                .help("Adjust floating window opacity (35%–100%)")

                Button {
                    floatingController.screenAlwaysOnTop.toggle()
                } label: {
                    Image(systemName: floatingController.screenAlwaysOnTop ? "pin.fill" : "pin")
                }
                .buttonStyle(.borderless)
                .foregroundStyle(floatingController.screenAlwaysOnTop ? Color.accentColor : Color.secondary)
                .help(floatingController.screenAlwaysOnTop ? "Pinned on top" : "Pin window on top")

                Button("Dock") {
                    floatingController.dockScreen()
                }
                .controlSize(.mini)
            }
            .padding(.leading, 72) // clear traffic-light buttons
            .padding(.trailing, 12)
            .padding(.vertical, 8)
            .background(.ultraThinMaterial)

            Divider()

            ZStack {
                themeStore.canvasBackground
                #if arch(arm64)
                if policyStore.executionTargetMode == .agentVM {
                    if let vm = agentVMManager.virtualMachineForDisplay,
                       agentVMManager.vmState == .running || agentVMManager.vmState == .paused {
                        AgentVMDisplayView(
                            virtualMachine: vm,
                            capturesSystemKeys: agentVMManager.captureSystemKeysInView || agentVMManager.isDirectControlKeyboardFocused,
                            onFocusChanged: { focused in
                                agentVMManager.isDirectControlKeyboardFocused = focused
                            }
                        )
                    } else {
                        VStack(spacing: 8) {
                            Image(systemName: "desktopcomputer")
                                .font(.title)
                                .foregroundStyle(themeStore.accentColor)
                            Text("Agent VM is \(agentVMManager.vmState.displayTitle)")
                                .font(.subheadline.weight(.medium))
                            Text("Return to Workspace to start or provision your isolated macOS VM.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding()
                    }
                } else if policyStore.executionTargetMode == .virtualDisplay {
                    if let liveImg = virtualDisplayManager.liveFrameImage {
                        Image(nsImage: liveImg)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                    } else {
                        VStack(spacing: 8) {
                            Image(systemName: "rectangle.dashed.badge.record")
                                .font(.title)
                                .foregroundStyle(ObsidianPalette.teal)
                            Text(virtualDisplayManager.statusDetail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding()
                    }
                } else if policyStore.executionTargetMode == .remoteSSH,
                          let sshConnectionManager,
                          let telemetryModel {
                    RemoteSSHLiveViewportCard(
                        sshConnectionManager: sshConnectionManager,
                        screenPreviewModel: screenPreviewModel,
                        telemetryModel: telemetryModel
                    )
                } else {
                    hostPreviewBody
                }
                #else
                if policyStore.executionTargetMode == .virtualDisplay, let liveImg = virtualDisplayManager.liveFrameImage {
                    Image(nsImage: liveImg)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                } else if policyStore.executionTargetMode == .remoteSSH,
                          let sshConnectionManager,
                          let telemetryModel {
                    RemoteSSHLiveViewportCard(
                        sshConnectionManager: sshConnectionManager,
                        screenPreviewModel: screenPreviewModel,
                        telemetryModel: telemetryModel
                    )
                } else {
                    hostPreviewBody
                }
                #endif
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .preferredColorScheme(themeStore.preferredColorScheme)
        .tint(themeStore.accentColor)
    }

    @ViewBuilder
    private var hostPreviewBody: some View {
        if let image = screenPreviewModel.latestImage {
            Image(nsImage: image)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(spacing: 8) {
                Image(systemName: "camera.viewfinder")
                    .font(.title)
                    .foregroundStyle(themeStore.accentColor)
                Text("No screen frame captured yet")
                    .font(.subheadline.weight(.medium))
                Text("Latest `screen.capture` frames appear here live during My Mac supervision.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .padding()
        }
    }
}

private struct FloatingTerminalPiPView: View {
    @ObservedObject var floatingController: FloatingViewportWindowController
    @ObservedObject var liveTerminalModel: LiveTerminalSessionModel
    @ObservedObject var themeStore: ShermanStThemeStore

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "terminal")
                    .foregroundStyle(.secondary)
                Text("Live Terminal")
                    .font(.caption.weight(.semibold))

                Spacer(minLength: 4)

                HStack(spacing: 4) {
                    Image(systemName: "circle.lefthalf.filled")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Slider(
                        value: $floatingController.terminalOpacity,
                        in: FloatingViewportPreferences.minimumOpacity...FloatingViewportPreferences.maximumOpacity
                    )
                    .frame(width: 72)
                    Text("\(Int(round(floatingController.terminalOpacity * 100)))%")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 34, alignment: .trailing)
                }

                Button {
                    floatingController.terminalAlwaysOnTop.toggle()
                } label: {
                    Image(systemName: floatingController.terminalAlwaysOnTop ? "pin.fill" : "pin")
                }
                .buttonStyle(.borderless)
                .foregroundStyle(floatingController.terminalAlwaysOnTop ? Color.accentColor : Color.secondary)
                .help(floatingController.terminalAlwaysOnTop ? "Pinned on top" : "Pin window on top")

                Button("Dock") {
                    floatingController.dockTerminal()
                }
                .controlSize(.mini)
                .help("Dock Live Terminal back into the main Sherman St Workspace (⌘⇧T)")
            }
            .padding(.leading, 72)
            .padding(.trailing, 12)
            .padding(.vertical, 8)
            .background(.ultraThinMaterial)

            Divider()

            LiveTerminalPaneView(liveTerminal: liveTerminalModel, themeStore: themeStore, isCompact: true)
        }
        .preferredColorScheme(themeStore.preferredColorScheme)
        .tint(themeStore.accentColor)
    }
}

private struct FloatingSpatialModuleWindowView: View {
    let nodeID: SpatialNodeID
    @ObservedObject var floatingController: FloatingViewportWindowController
    @ObservedObject var themeStore: ShermanStThemeStore
    let contentBuilder: () -> AnyView

    var body: some View {
        let alwaysOnTop = floatingController.detachedNodeAlwaysOnTop[nodeID] ?? true
        let opacity = floatingController.detachedNodeOpacity[nodeID] ?? FloatingViewportPreferences.defaultOpacity

        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: nodeID.symbolName)
                    .foregroundStyle(ObsidianPalette.cyan)
                Text(nodeID.title)
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundStyle(ObsidianPalette.cyan)

                Spacer(minLength: 4)

                HStack(spacing: 4) {
                    Image(systemName: "circle.lefthalf.filled")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Slider(
                        value: Binding(
                            get: { opacity },
                            set: { floatingController.setDetachedOpacity($0, for: nodeID) }
                        ),
                        in: FloatingViewportPreferences.minimumOpacity...FloatingViewportPreferences.maximumOpacity
                    )
                    .frame(width: 72)
                    Text("\(Int(round(opacity * 100)))%")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 34, alignment: .trailing)
                }
                .help("Adjust floating window opacity (35%–100%)")

                Button {
                    floatingController.setDetachedAlwaysOnTop(!alwaysOnTop, for: nodeID)
                } label: {
                    Image(systemName: alwaysOnTop ? "pin.fill" : "pin")
                }
                .buttonStyle(.borderless)
                .foregroundStyle(alwaysOnTop ? ObsidianPalette.cyan : .secondary)
                .help(alwaysOnTop ? "Pinned Always-on-Top across Spaces" : "Pin window Always-on-Top")

                Button("Dock Back") {
                    floatingController.dockSpatialNode(nodeID)
                }
                .controlSize(.mini)
                .help("Dock \(nodeID.shortLabel) back into the main Sherman St canvas")
            }
            .padding(.leading, 72)
            .padding(.trailing, 12)
            .padding(.vertical, 8)
            .background(ObsidianPalette.canvas.opacity(0.9))
            .background(.ultraThinMaterial)

            Divider().overlay(ObsidianPalette.cyan.opacity(0.24))

            contentBuilder()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(ObsidianPalette.canvas)
        }
        .preferredColorScheme(themeStore.preferredColorScheme)
        .tint(themeStore.accentColor)
    }
}
