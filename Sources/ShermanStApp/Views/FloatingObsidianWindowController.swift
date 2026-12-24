import AppKit
import SwiftUI

/// Transparent AppKit drag surface embedded in custom floating window headers so dragging
/// moves the window reliably while interactive buttons & scroll views stay responsive.
private final class FloatingWindowDragNSView: NSView {
    override var mouseDownCanMoveWindow: Bool { true }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            window?.zoom(nil)
            return
        }
        window?.performDrag(with: event)
    }
}

private struct FloatingWindowDragRepresentable: NSViewRepresentable {
    func makeNSView(context: Context) -> FloatingWindowDragNSView {
        FloatingWindowDragNSView(frame: .zero)
    }

    func updateNSView(_ nsView: FloatingWindowDragNSView, context: Context) {}
}

/// Custom Obsidian draggable title bar for always-on-top floating windows.
struct ObsidianFloatingWindowTitleBar<Accessory: View>: View {
    let title: String
    let subtitle: String?
    let symbolName: String
    let accentColor: Color
    let onClose: () -> Void
    @ViewBuilder let accessory: () -> Accessory

    init(
        title: String,
        subtitle: String? = nil,
        symbolName: String,
        accentColor: Color = ObsidianPalette.cyan,
        onClose: @escaping () -> Void,
        @ViewBuilder accessory: @escaping () -> Accessory = { EmptyView() }
    ) {
        self.title = title
        self.subtitle = subtitle
        self.symbolName = symbolName
        self.accentColor = accentColor
        self.onClose = onClose
        self.accessory = accessory
    }

    var body: some View {
        ZStack {
            FloatingWindowDragRepresentable()

            HStack(spacing: 10) {
                Image(systemName: symbolName)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(accentColor)

                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(ObsidianPalette.primaryText)
                        .lineLimit(1)
                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.system(size: 9, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .allowsHitTesting(false)

                Spacer(minLength: 8)

                accessory()

                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .background(ObsidianPalette.hoverFill, in: RoundedRectangle(cornerRadius: 6))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .strokeBorder(ObsidianPalette.hairlineStrong, lineWidth: 1)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .help("Close window")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
        }
        .frame(height: 40)
        .background(ObsidianPalette.canvas.opacity(0.94))
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(accentColor.opacity(0.24))
                .frame(height: 1)
        }
    }
}

/// Real non-blocking, movable, app-scoped floating `NSWindow` with custom Obsidian chrome.
/// Floats above Sherman St's main window by default without covering other macOS apps,
/// with an explicit "Pin over all apps" toggle to switch to global `.floating` level when needed.
@MainActor
final class ObsidianFloatingWindowController: NSObject, ObservableObject, NSWindowDelegate {
    let windowID: String
    @Published var pinOverAllApps: Bool = false {
        didSet {
            applyPinningBehavior()
        }
    }
    private(set) var window: NSWindow?
    private weak var attachedParentWindow: NSWindow?
    private let onDidClose: (() -> Void)?

    init(
        windowID: String,
        title: String,
        subtitle: String? = nil,
        symbolName: String,
        accentColor: Color = ObsidianPalette.cyan,
        defaultSize: CGSize,
        minSize: CGSize,
        initialOrigin: NSPoint? = nil,
        autosaveOriginKey: String? = nil,
        showsTitleBar: Bool = true,
        pinOverAllApps: Bool = false,
        onDidClose: (() -> Void)? = nil,
        rootViewBuilder: (@escaping () -> Void) -> AnyView
    ) {
        self.windowID = windowID
        self.pinOverAllApps = pinOverAllApps
        self.onDidClose = onDidClose
        super.init()

        let win = NSWindow(
            contentRect: NSRect(origin: initialOrigin ?? .zero, size: defaultSize),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.title = title
        win.titlebarAppearsTransparent = true
        win.titleVisibility = .hidden
        win.standardWindowButton(.closeButton)?.isHidden = true
        win.standardWindowButton(.miniaturizeButton)?.isHidden = true
        win.standardWindowButton(.zoomButton)?.isHidden = true
        win.isMovable = true
        win.isMovableByWindowBackground = false
        win.isOpaque = false
        win.backgroundColor = .clear
        win.hasShadow = true
        win.level = pinOverAllApps ? .floating : .normal
        win.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        win.isReleasedWhenClosed = false
        win.minSize = minSize
        if let autosaveOriginKey {
            win.setFrameAutosaveName(autosaveOriginKey)
        }
        win.delegate = self

        let closeAction: () -> Void = { [weak self] in
            self?.close()
        }

        let wrappedContent = ZStack {
            ObsidianPalette.canvas
            VStack(spacing: 0) {
                if showsTitleBar {
                    ObsidianFloatingWindowTitleBar(
                        title: title,
                        subtitle: subtitle,
                        symbolName: symbolName,
                        accentColor: accentColor,
                        onClose: closeAction,
                        accessory: {
                            ObsidianFloatingPinToggleButton(controller: self, accentColor: accentColor)
                        }
                    )
                }
                rootViewBuilder(closeAction)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(accentColor.opacity(0.32), lineWidth: 1)
        )
        .preferredColorScheme(ShermanStThemeStore.shared.preferredColorScheme)

        let hosting = NSHostingView(rootView: wrappedContent)
        hosting.sizingOptions = []
        win.contentView = hosting
        win.minSize = minSize

        if initialOrigin == nil && autosaveOriginKey == nil {
            win.center()
        } else if let autosaveOriginKey,
                  !UserDefaults.standard.dictionaryRepresentation().keys.contains("NSWindow Frame \(autosaveOriginKey)") {
            if let initialOrigin {
                win.setFrameOrigin(initialOrigin)
            } else {
                win.center()
            }
        }
        self.window = win
    }

    var isVisible: Bool {
        window?.isVisible == true
    }

    func showAndFocus() {
        guard let window else { return }
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        applyPinningBehavior()
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    func close() {
        detachFromParentWindow()
        window?.close()
    }

    func windowWillClose(_ notification: Notification) {
        detachFromParentWindow()
        onDidClose?()
    }

    private func applyPinningBehavior() {
        guard let window else { return }
        if pinOverAllApps {
            detachFromParentWindow()
            window.level = .floating
            window.orderFrontRegardless()
        } else {
            window.level = .normal
            attachToMainHostWindowIfNeeded()
        }
    }

    private func attachToMainHostWindowIfNeeded() {
        guard let window, !pinOverAllApps else { return }
        let candidate = NSApp.windows.first { host in
            host !== window
                && host.isVisible
                && host.level == .normal
                && !(host is NSPanel)
                && host.parent == nil
                && host.title != window.title
        }
        guard let host = candidate else { return }
        if attachedParentWindow !== host {
            detachFromParentWindow()
            host.addChildWindow(window, ordered: .above)
            attachedParentWindow = host
        }
        window.order(.above, relativeTo: host.windowNumber)
    }

    private func detachFromParentWindow() {
        guard let window else { return }
        if let parent = window.parent {
            parent.removeChildWindow(window)
        }
        attachedParentWindow = nil
    }
}

private struct ObsidianFloatingPinToggleButton: View {
    @ObservedObject var controller: ObsidianFloatingWindowController
    let accentColor: Color

    var body: some View {
        Button {
            controller.pinOverAllApps.toggle()
        } label: {
            Image(systemName: controller.pinOverAllApps ? "pin.fill" : "pin")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(controller.pinOverAllApps ? accentColor : .secondary)
                .frame(width: 24, height: 24)
                .background(
                    (controller.pinOverAllApps ? accentColor.opacity(0.18) : ObsidianPalette.hoverFill),
                    in: RoundedRectangle(cornerRadius: 6)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(
                            (controller.pinOverAllApps ? accentColor.opacity(0.55) : ObsidianPalette.hairlineStrong),
                            lineWidth: 1
                        )
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .help(controller.pinOverAllApps ? "Pinned above all macOS apps (click to scope inside Sherman St)" : "Pin over all apps")
    }
}

/// Central registry ensuring each floating dialog stays a real non-blocking always-on-top window.
@MainActor
final class ObsidianFloatingWindowRegistry: ObservableObject {
    static let shared = ObsidianFloatingWindowRegistry()

    @Published private(set) var openWindowIDs: Set<String> = []
    private var controllers: [String: ObsidianFloatingWindowController] = [:]

    func controller(for id: String) -> ObsidianFloatingWindowController? {
        controllers[id]
    }

    func isOpen(_ id: String) -> Bool {
        controllers[id] != nil && openWindowIDs.contains(id)
    }

    func present<Content: View>(
        id: String,
        title: String,
        subtitle: String? = nil,
        symbolName: String,
        accentColor: Color = ObsidianPalette.cyan,
        defaultSize: CGSize,
        minSize: CGSize,
        initialOrigin: NSPoint? = nil,
        autosaveOriginKey: String? = nil,
        showsTitleBar: Bool = true,
        pinOverAllApps: Bool = false,
        onDidClose: (() -> Void)? = nil,
        @ViewBuilder content: @escaping (@escaping () -> Void) -> Content
    ) {
        if let existing = controllers[id], existing.isVisible {
            existing.showAndFocus()
            return
        }

        let ctrl = ObsidianFloatingWindowController(
            windowID: id,
            title: title,
            subtitle: subtitle,
            symbolName: symbolName,
            accentColor: accentColor,
            defaultSize: defaultSize,
            minSize: minSize,
            initialOrigin: initialOrigin,
            autosaveOriginKey: autosaveOriginKey,
            showsTitleBar: showsTitleBar,
            pinOverAllApps: pinOverAllApps,
            onDidClose: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.controllers.removeValue(forKey: id)
                    self?.openWindowIDs.remove(id)
                    onDidClose?()
                }
            },
            rootViewBuilder: { closeFn in
                AnyView(content(closeFn))
            }
        )
        controllers[id] = ctrl
        openWindowIDs.insert(id)
        ctrl.showAndFocus()
    }

    func close(id: String) {
        guard let existing = controllers[id] else { return }
        existing.close()
        controllers.removeValue(forKey: id)
        openWindowIDs.remove(id)
    }

    func closeAll() {
        let all = Array(controllers.values)
        controllers.removeAll()
        openWindowIDs.removeAll()
        for ctrl in all {
            ctrl.close()
        }
    }
}
