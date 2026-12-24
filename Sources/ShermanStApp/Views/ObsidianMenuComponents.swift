import AppKit
import ShermanStCore
import SwiftUI

enum ObsidianContextMenuItem: Identifiable {
    case section(id: String, title: String)
    case divider(id: String)
    case action(
        id: String,
        title: String,
        subtitle: String? = nil,
        shortcut: String? = nil,
        symbol: String? = nil,
        tint: Color? = nil,
        isDestructive: Bool = false,
        isChecked: Bool = false,
        isDisabled: Bool = false,
        action: @MainActor () -> Void
    )

    var id: String {
        switch self {
        case .section(let id, _): return id
        case .divider(let id): return id
        case .action(let id, _, _, _, _, _, _, _, _, _): return id
        }
    }
}

/// Manages active Obsidian dropdown menus and floating dark-glass right-click context menus.
@MainActor
final class ObsidianMenuOverlayController: ObservableObject {
    static let shared = ObsidianMenuOverlayController()

    @Published var openMenuBarDropdownID: String? = nil
    @Published var contextMenuTitle: String? = nil
    @Published var contextMenuPoint: CGPoint? = nil
    @Published var contextMenuItems: [ObsidianContextMenuItem] = []

    // Reference view frame in window coordinates so right-click coordinates map accurately.
    weak var desktopHostView: NSView?

    var isAnyMenuOpen: Bool {
        openMenuBarDropdownID != nil || contextMenuPoint != nil
    }

    func toggleMenuBarDropdown(_ id: String) {
        contextMenuPoint = nil
        contextMenuItems = []
        if openMenuBarDropdownID == id {
            openMenuBarDropdownID = nil
        } else {
            openMenuBarDropdownID = id
        }
    }

    func presentContextMenu(
        title: String? = nil,
        at pointInDesktopRoot: CGPoint,
        items: [ObsidianContextMenuItem]
    ) {
        openMenuBarDropdownID = nil
        contextMenuTitle = title
        contextMenuPoint = pointInDesktopRoot
        contextMenuItems = items
    }

    func presentContextMenu(
        title: String? = nil,
        fromWindowPoint windowPoint: CGPoint,
        in window: NSWindow?,
        items: [ObsidianContextMenuItem]
    ) {
        if let host = desktopHostView, let window, host.window === window {
            let local = host.convert(windowPoint, from: nil)
            let yTop = host.isFlipped ? local.y : (host.bounds.height - local.y)
            presentContextMenu(title: title, at: CGPoint(x: local.x, y: yTop), items: items)
            return
        }
        if let contentView = window?.contentView {
            let local = contentView.convert(windowPoint, from: nil)
            let yTop = contentView.isFlipped ? local.y : (contentView.bounds.height - local.y)
            presentContextMenu(title: title, at: CGPoint(x: local.x, y: yTop), items: items)
            return
        }
        presentContextMenu(title: title, at: CGPoint(x: 160, y: 120), items: items)
    }

    func dismissAll() {
        openMenuBarDropdownID = nil
        contextMenuTitle = nil
        contextMenuPoint = nil
        contextMenuItems = []
    }
}

@MainActor
private final class ObsidianMenuHoverTracker: ObservableObject {
    @Published var hoveredItemID: String? = nil
}

struct ObsidianMenuPanelView: View {
    let title: String?
    let items: [ObsidianContextMenuItem]
    let minWidth: CGFloat
    let onDismiss: () -> Void

    @StateObject private var hoverTracker = ObsidianMenuHoverTracker()

    init(
        title: String? = nil,
        items: [ObsidianContextMenuItem],
        minWidth: CGFloat = 224,
        onDismiss: @escaping () -> Void
    ) {
        self.title = title
        self.items = items
        self.minWidth = minWidth
        self.onDismiss = onDismiss
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let title, !title.isEmpty {
                Text(title.uppercased())
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundStyle(ObsidianPalette.cyan.opacity(0.85))
                    .padding(.horizontal, 10)
                    .padding(.top, 4)
                    .padding(.bottom, 2)
            }

            ForEach(items) { item in
                rowView(for: item)
            }
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 5)
        .frame(minWidth: minWidth, alignment: .leading)
        .fixedSize(horizontal: true, vertical: true)
        .background(
            ZStack {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(.ultraThinMaterial)
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(ObsidianPalette.canvas.opacity(0.94))
            }
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .stroke(ObsidianPalette.cyan.opacity(0.28), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.62), radius: 22, x: 0, y: 12)
        .shadow(color: ObsidianPalette.cyan.opacity(0.10), radius: 8, x: 0, y: 0)
        .preferredColorScheme(ShermanStThemeStore.shared.preferredColorScheme)
    }

    @ViewBuilder
    private func rowView(for item: ObsidianContextMenuItem) -> some View {
        switch item {
        case .section(_, let sectionTitle):
            Text(sectionTitle.uppercased())
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 9)
                .padding(.top, 5)
                .padding(.bottom, 2)

        case .divider:
            Divider()
                .overlay(ObsidianPalette.hairline)
                .padding(.vertical, 3)
                .padding(.horizontal, 6)

        case .action(
            let id,
            let label,
            let subtitle,
            let shortcut,
            let symbol,
            let tint,
            let isDestructive,
            let isChecked,
            let isDisabled,
            let action
        ):
            let isHovered = hoverTracker.hoveredItemID == id && !isDisabled
            let rowTint: Color = isDestructive
                ? ObsidianPalette.crimson
                : (tint ?? .white.opacity(0.90))

            Button {
                guard !isDisabled else { return }
                onDismiss()
                action()
            } label: {
                HStack(spacing: 8) {
                    if let symbol {
                        Image(systemName: symbol)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(isDisabled ? Color.secondary.opacity(0.45) : (isDestructive ? ObsidianPalette.crimson : (tint ?? ObsidianPalette.cyan)))
                            .frame(width: 15, alignment: .center)
                    } else if isChecked {
                        Image(systemName: "checkmark")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(ObsidianPalette.cyan)
                            .frame(width: 15, alignment: .center)
                    }

                    VStack(alignment: .leading, spacing: 1) {
                        Text(label)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(isDisabled ? Color.secondary.opacity(0.5) : rowTint)
                            .lineLimit(1)

                        if let subtitle, !subtitle.isEmpty {
                            Text(subtitle)
                                .font(.system(size: 9.5, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }

                    Spacer(minLength: 14)

                    if isChecked && symbol != nil {
                        Image(systemName: "checkmark")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(ObsidianPalette.cyan)
                    }

                    if let shortcut, !shortcut.isEmpty {
                        Text(shortcut)
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.secondary.opacity(0.85))
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, subtitle == nil ? 5.5 : 6)
                .contentShape(Rectangle())
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(isHovered ? (isDestructive ? ObsidianPalette.crimson.opacity(0.18) : ObsidianPalette.cyan.opacity(0.16)) : Color.clear)
                )
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .disabled(isDisabled)
            .onHover { hovering in
                if hovering {
                    hoverTracker.hoveredItemID = id
                } else if hoverTracker.hoveredItemID == id {
                    hoverTracker.hoveredItemID = nil
                }
            }
        }
    }
}

struct ObsidianContextMenuOverlay: View {
    @ObservedObject var controller: ObsidianMenuOverlayController
    let containerSize: CGSize

    var body: some View {
        if let anchor = controller.contextMenuPoint, !controller.contextMenuItems.isEmpty {
            ZStack(alignment: .topLeading) {
                Color.black.opacity(0.001)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        controller.dismissAll()
                    }

                let estimatedWidth: CGFloat = 248
                let estimatedHeight: CGFloat = CGFloat(min(440, max(90, controller.contextMenuItems.count * 29 + 24)))
                let clampedX = min(max(12, anchor.x), max(12, containerSize.width - estimatedWidth - 14))
                let clampedY = min(max(36, anchor.y), max(36, containerSize.height - estimatedHeight - 18))

                ObsidianMenuPanelView(
                    title: controller.contextMenuTitle,
                    items: controller.contextMenuItems,
                    minWidth: 232,
                    onDismiss: { controller.dismissAll() }
                )
                .offset(x: clampedX, y: clampedY)
                .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .topLeading)))
            }
            .zIndex(25_500)
        }
    }
}

/// Captures right-click / Control+click on the decorated view while letting every left click,
/// drag, scroll, and hover pass through completely untouched.
private struct ObsidianRightClickModifier: ViewModifier {
    @ObservedObject var controller: ObsidianMenuOverlayController
    let title: String?
    let isEnabled: Bool
    let itemsBuilder: @MainActor () -> [ObsidianContextMenuItem]

    func body(content: Content) -> some View {
        content.overlay(
            ObsidianRightClickNSView(
                isEnabled: isEnabled,
                onRightClick: { event in
                    let items = itemsBuilder()
                    guard !items.isEmpty else { return }
                    controller.presentContextMenu(
                        title: title,
                        fromWindowPoint: event.locationInWindow,
                        in: event.window,
                        items: items
                    )
                }
            )
        )
    }
}

private struct ObsidianRightClickNSView: NSViewRepresentable {
    let isEnabled: Bool
    let onRightClick: @MainActor (NSEvent) -> Void

    func makeNSView(context: Context) -> RightClickCatcherNSView {
        let view = RightClickCatcherNSView()
        view.isEnabled = isEnabled
        view.onRightClick = onRightClick
        return view
    }

    func updateNSView(_ nsView: RightClickCatcherNSView, context: Context) {
        nsView.isEnabled = isEnabled
        nsView.onRightClick = onRightClick
    }

    final class RightClickCatcherNSView: NSView {
        var isEnabled: Bool = true
        var onRightClick: (@MainActor (NSEvent) -> Void)?

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard isEnabled else { return nil }
            guard bounds.contains(convert(point, from: superview)) else { return nil }
            guard let event = NSApp.currentEvent else { return nil }
            let isSecondary = event.type == .rightMouseDown
                || (event.type == .leftMouseDown && event.modifierFlags.contains(.control))
            return isSecondary ? self : nil
        }

        override func rightMouseDown(with event: NSEvent) {
            Task { @MainActor [weak self] in
                self?.onRightClick?(event)
            }
        }

        override func mouseDown(with event: NSEvent) {
            if event.modifierFlags.contains(.control) {
                Task { @MainActor [weak self] in
                    self?.onRightClick?(event)
                }
            } else {
                super.mouseDown(with: event)
            }
        }
    }
}

/// Registers the root view so window-space right-click locations map into desktop coordinates accurately.
struct ObsidianDesktopHostProbeView: NSViewRepresentable {
    @ObservedObject var controller: ObsidianMenuOverlayController

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            controller.desktopHostView = view
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if controller.desktopHostView !== nsView {
            DispatchQueue.main.async {
                controller.desktopHostView = nsView
            }
        }
    }
}

extension View {
    func obsidianContextMenu(
        controller: ObsidianMenuOverlayController,
        title: String? = nil,
        isEnabled: Bool = true,
        items: @escaping @MainActor () -> [ObsidianContextMenuItem]
    ) -> some View {
        modifier(ObsidianRightClickModifier(controller: controller, title: title, isEnabled: isEnabled, itemsBuilder: items))
    }
}

/// Reusable Obsidian-styled capsule / rounded pill button replacing default macOS bordered controls.
struct ObsidianActionButton: View {
    let title: String
    var symbol: String? = nil
    var tint: Color = ObsidianPalette.cyan
    var filled: Bool = false
    var compact: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: compact ? 4 : 5) {
                if let symbol {
                    Image(systemName: symbol)
                        .font(.system(size: compact ? 9.5 : 10.5, weight: .bold))
                }
                Text(title)
                    .font(.system(size: compact ? 10 : 11, weight: .semibold, design: .monospaced))
                    .lineLimit(1)
            }
            .fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(filled ? Color.black.opacity(0.90) : tint)
            .padding(.horizontal, compact ? 8 : 11)
            .padding(.vertical, compact ? 4.5 : 6)
            .contentShape(Rectangle())
            .background(
                RoundedRectangle(cornerRadius: compact ? 7 : 8, style: .continuous)
                    .fill(filled ? tint : tint.opacity(0.13))
            )
            .overlay(
                RoundedRectangle(cornerRadius: compact ? 7 : 8, style: .continuous)
                    .stroke(tint.opacity(filled ? 0.9 : 0.42), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
    }
}

/// Custom Obsidian toggle switch matching the futuristic command center styling.
struct ObsidianToggleSwitch: View {
    @Binding var isOn: Bool
    var tint: Color = ObsidianPalette.cyan

    var body: some View {
        Button {
            withAnimation(.spring(response: 0.20, dampingFraction: 0.80)) {
                isOn.toggle()
            }
        } label: {
            ZStack(alignment: isOn ? .trailing : .leading) {
                Capsule(style: .continuous)
                    .fill(isOn ? tint.opacity(0.28) : ObsidianPalette.hoverFill)
                    .frame(width: 34, height: 19)
                    .overlay(
                        Capsule(style: .continuous)
                            .stroke(isOn ? tint.opacity(0.75) : ObsidianPalette.hairlineStrong, lineWidth: 1)
                    )

                Circle()
                    .fill(isOn ? tint : ObsidianPalette.secondaryText)
                    .frame(width: 13, height: 13)
                    .padding(.horizontal, 3)
                    .shadow(color: isOn ? tint.opacity(0.55) : .clear, radius: 4)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
    }
}

/// Obsidian ButtonStyle replacing default macOS `.bordered` / `.borderedProminent` buttons.
struct ObsidianButtonStyle: ButtonStyle {
    var tint: Color = ObsidianPalette.cyan
    var prominent: Bool = false
    var compact: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        ObsidianStyledButtonBody(
            configuration: configuration,
            tint: tint,
            prominent: prominent,
            compact: compact
        )
        .focusEffectDisabled()
    }

    private struct ObsidianStyledButtonBody: View {
        @Environment(\.isEnabled) private var isEnabled
        let configuration: ButtonStyle.Configuration
        let tint: Color
        let prominent: Bool
        let compact: Bool

        var body: some View {
            let fg: Color = prominent ? Color.black.opacity(0.92) : tint
            let bgOpacity: Double = prominent ? (configuration.isPressed ? 0.80 : 0.94) : (configuration.isPressed ? 0.22 : 0.13)
            let borderOpacity: Double = prominent ? 0.95 : 0.42

            configuration.label
                .font(.system(size: compact ? 10 : 11, weight: .semibold, design: .monospaced))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(fg)
                .padding(.horizontal, compact ? 8 : 11)
                .padding(.vertical, compact ? 4.5 : 6)
                .contentShape(Rectangle())
                .background(
                    RoundedRectangle(cornerRadius: compact ? 7 : 8, style: .continuous)
                        .fill(tint.opacity(bgOpacity))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: compact ? 7 : 8, style: .continuous)
                        .stroke(tint.opacity(borderOpacity), lineWidth: 1)
                )
                .opacity(isEnabled ? 1.0 : 0.44)
        }
    }
}

extension ButtonStyle where Self == ObsidianButtonStyle {
    static var obsidian: ObsidianButtonStyle { ObsidianButtonStyle() }
    static func obsidian(
        tint: Color = ObsidianPalette.cyan,
        prominent: Bool = false,
        compact: Bool = false
    ) -> ObsidianButtonStyle {
        ObsidianButtonStyle(tint: tint, prominent: prominent, compact: compact)
    }
}

/// Captures clicks anywhere inside a padded Obsidian TextField rounded box (even outside text glyphs),
/// forwards focus directly to the enclosed `NSTextField`, and renders the active focus border via AppKit CALayer.
private struct ObsidianTextFieldClickFocusOverlay: NSViewRepresentable {
    let accent: Color
    let cornerRadius: CGFloat

    func makeNSView(context: Context) -> FieldFocusHelperNSView {
        let view = FieldFocusHelperNSView()
        view.accentColor = NSColor(accent)
        view.boxCornerRadius = cornerRadius
        view.updateLayerBorder(focused: false)
        return view
    }

    func updateNSView(_ nsView: FieldFocusHelperNSView, context: Context) {
        nsView.accentColor = NSColor(accent)
        nsView.boxCornerRadius = cornerRadius
        nsView.syncFocusBorderFromResponder()
    }

    final class FieldFocusHelperNSView: NSView {
        var accentColor: NSColor = .systemCyan
        var boxCornerRadius: CGFloat = 8
        private weak var trackedTextField: NSTextField?
        private var observersInstalled = false

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            layer?.backgroundColor = NSColor.clear.cgColor
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow == nil && observersInstalled {
                NotificationCenter.default.removeObserver(self, name: NSControl.textDidBeginEditingNotification, object: nil)
                NotificationCenter.default.removeObserver(self, name: NSControl.textDidEndEditingNotification, object: nil)
                observersInstalled = false
            }
            super.viewWillMove(toWindow: newWindow)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil && !observersInstalled {
                NotificationCenter.default.addObserver(
                    self,
                    selector: #selector(handleTextDidBegin(_:)),
                    name: NSControl.textDidBeginEditingNotification,
                    object: nil
                )
                NotificationCenter.default.addObserver(
                    self,
                    selector: #selector(handleTextDidEnd(_:)),
                    name: NSControl.textDidEndEditingNotification,
                    object: nil
                )
                observersInstalled = true
            }
            syncFocusBorderFromResponder()
        }

        @objc private func handleTextDidBegin(_ notification: Notification) {
            let target = resolveSiblingTextField()
            if let obj = notification.object as? NSTextField, obj === target {
                updateLayerBorder(focused: true)
            }
        }

        @objc private func handleTextDidEnd(_ notification: Notification) {
            if let obj = notification.object as? NSTextField, obj === trackedTextField {
                updateLayerBorder(focused: false)
            }
        }

        func syncFocusBorderFromResponder() {
            guard let window else {
                updateLayerBorder(focused: false)
                return
            }
            let target = resolveSiblingTextField()
            let focused: Bool
            if let target {
                if window.firstResponder === target {
                    focused = true
                } else if let textView = window.firstResponder as? NSTextView,
                          textView.delegate as AnyObject? === target {
                    focused = true
                } else {
                    focused = false
                }
            } else {
                focused = false
            }
            updateLayerBorder(focused: focused)
        }

        func updateLayerBorder(focused: Bool) {
            wantsLayer = true
            layer?.cornerRadius = boxCornerRadius
            layer?.cornerCurve = .continuous
            layer?.borderWidth = focused ? 1.25 : 1.0
            layer?.borderColor = accentColor.withAlphaComponent(focused ? 0.80 : 0.32).cgColor
        }

        override func hitTest(_ point: NSPoint) -> NSView? {
            let local = convert(point, from: superview)
            guard bounds.contains(local) else { return nil }
            if let tf = resolveSiblingTextField() {
                let ptInTF = tf.convert(point, from: superview)
                if tf.bounds.contains(ptInTF) {
                    return nil
                }
                return self
            }
            return nil
        }

        override func mouseDown(with event: NSEvent) {
            if let tf = resolveSiblingTextField() {
                tf.window?.makeFirstResponder(tf)
                if let editor = tf.currentEditor() as? NSTextView {
                    let len = (editor.string as NSString).length
                    editor.setSelectedRange(NSRange(location: len, length: 0))
                }
                updateLayerBorder(focused: true)
            } else {
                super.mouseDown(with: event)
            }
        }

        private func resolveSiblingTextField() -> NSTextField? {
            if let trackedTextField, trackedTextField.window != nil {
                return trackedTextField
            }
            guard window != nil else { return nil }
            let boxRectInWin = convert(bounds, to: nil)
            var container: NSView? = superview
            for _ in 0..<4 {
                guard let current = container else { break }
                if let found = findBestTextField(in: current, boxRectInWindow: boxRectInWin) {
                    trackedTextField = found
                    return found
                }
                container = current.superview
            }
            return nil
        }

        private func findBestTextField(in root: NSView, boxRectInWindow: NSRect) -> NSTextField? {
            if let tf = root as? NSTextField, tf.isEditable {
                let tfRect = tf.convert(tf.bounds, to: nil)
                if tfRect.intersects(boxRectInWindow) {
                    return tf
                }
            }
            for child in root.subviews {
                if let found = findBestTextField(in: child, boxRectInWindow: boxRectInWindow) {
                    return found
                }
            }
            return nil
        }
    }
}

/// Obsidian TextFieldStyle replacing `.roundedBorder` across TextField & SecureField.
struct ObsidianTextFieldStyle: TextFieldStyle {
    var accent: Color = ObsidianPalette.cyan
    var monospaced: Bool = true
    var compact: Bool = false

    // swiftlint:disable:next identifier_name
    func _body(configuration: TextField<Self._Label>) -> some View {
        configuration
            .textFieldStyle(.plain)
            .font(.system(size: compact ? 11 : 12, design: monospaced ? .monospaced : .default))
            .foregroundStyle(ObsidianPalette.primaryText)
            .padding(.horizontal, compact ? 8 : 10)
            .padding(.vertical, compact ? 5 : 6.5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .background(
                RoundedRectangle(cornerRadius: compact ? 7 : 8, style: .continuous)
                    .fill(ObsidianPalette.terminalBg.opacity(0.95))
            )
            .overlay(
                ObsidianTextFieldClickFocusOverlay(
                    accent: accent,
                    cornerRadius: compact ? 7 : 8
                )
            )
    }
}

extension TextFieldStyle where Self == ObsidianTextFieldStyle {
    static var obsidian: ObsidianTextFieldStyle { ObsidianTextFieldStyle() }
    static func obsidian(
        accent: Color = ObsidianPalette.cyan,
        monospaced: Bool = true,
        compact: Bool = false
    ) -> ObsidianTextFieldStyle {
        ObsidianTextFieldStyle(accent: accent, monospaced: monospaced, compact: compact)
    }
}

/// Obsidian ToggleStyle replacing default gray macOS switches.
/// Makes the entire toggle row (label + switch) one full-width clickable target with single-line text.
struct ObsidianToggleStyle: ToggleStyle {
    var tint: Color = ObsidianPalette.cyan

    func makeBody(configuration: Configuration) -> some View {
        Button {
            withAnimation(.spring(response: 0.20, dampingFraction: 0.80)) {
                configuration.isOn.toggle()
            }
        } label: {
            HStack(spacing: 10) {
                configuration.label
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .foregroundStyle(.primary.opacity(0.92))
                Spacer(minLength: 8)
                ZStack(alignment: configuration.isOn ? .trailing : .leading) {
                    Capsule(style: .continuous)
                        .fill(configuration.isOn ? tint.opacity(0.28) : ObsidianPalette.hoverFill)
                        .frame(width: 34, height: 19)
                        .overlay(
                            Capsule(style: .continuous)
                                .stroke(configuration.isOn ? tint.opacity(0.75) : ObsidianPalette.hairlineStrong, lineWidth: 1)
                        )

                    Circle()
                        .fill(configuration.isOn ? tint : ObsidianPalette.secondaryText)
                        .frame(width: 13, height: 13)
                        .padding(.horizontal, 3)
                        .shadow(color: configuration.isOn ? tint.opacity(0.55) : .clear, radius: 4)
                }
            }
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
    }
}

extension ToggleStyle where Self == ObsidianToggleStyle {
    static var obsidian: ObsidianToggleStyle { ObsidianToggleStyle() }
    static func obsidian(tint: Color = ObsidianPalette.cyan) -> ObsidianToggleStyle {
        ObsidianToggleStyle(tint: tint)
    }
}

/// Grouped Obsidian radio / segmented control (Universal Rule B).
/// Styled like the Cooldown bar (`[3s | 5s | 8s | 15s | 30s]`): single outer rounded
/// container with subtle vertical dividers, highlighted active segment, and strictly
/// single-line text-fitted labels (`Rule A`).
struct ObsidianRadioGroup<Option: Hashable>: View {
    let options: [Option]
    @Binding var selection: Option
    let label: (Option) -> String
    var tint: Color = ObsidianPalette.cyan
    var equalWidth: Bool = false

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(options.enumerated()), id: \.offset) { index, option in
                let isSelected = (selection == option)
                let nextSelected = index + 1 < options.count && selection == options[index + 1]

                Button {
                    selection = option
                } label: {
                    Text(label(option))
                        .font(.system(size: 10, weight: isSelected ? .bold : .medium, design: .monospaced))
                        .lineLimit(1)
                        .fixedSize(horizontal: !equalWidth, vertical: false)
                        .foregroundStyle(isSelected ? tint : Color.secondary.opacity(0.92))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5.5)
                        .frame(maxWidth: equalWidth ? .infinity : nil)
                        .contentShape(Rectangle())
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(isSelected ? tint.opacity(0.20) : Color.clear)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .stroke(isSelected ? tint.opacity(0.62) : Color.clear, lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()

                if index < options.count - 1 {
                    Rectangle()
                        .fill((isSelected || nextSelected) ? Color.clear : ObsidianPalette.hoverFill)
                        .frame(width: 1, height: 14)
                }
            }
        }
        .padding(3)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(ObsidianPalette.terminalBg.opacity(0.94))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .stroke(ObsidianPalette.hairlineStrong, lineWidth: 1)
        )
    }
}

/// Optional-selection variant of `ObsidianRadioGroup` so when a custom manual value is active
/// none of the preset buttons highlight falsely.
struct ObsidianOptionalRadioGroup<Option: Hashable>: View {
    let options: [Option]
    let selection: Option?
    let onSelect: (Option) -> Void
    let label: (Option) -> String
    var tint: Color = ObsidianPalette.cyan
    var equalWidth: Bool = false

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(options.enumerated()), id: \.offset) { index, option in
                let isSelected = (selection == option)
                let nextSelected = index + 1 < options.count && selection == options[index + 1]

                Button {
                    onSelect(option)
                } label: {
                    Text(label(option))
                        .font(.system(size: 10, weight: isSelected ? .bold : .medium, design: .monospaced))
                        .lineLimit(1)
                        .fixedSize(horizontal: !equalWidth, vertical: false)
                        .foregroundStyle(isSelected ? tint : Color.secondary.opacity(0.92))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5.5)
                        .frame(maxWidth: equalWidth ? .infinity : nil)
                        .contentShape(Rectangle())
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(isSelected ? tint.opacity(0.20) : Color.clear)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .stroke(isSelected ? tint.opacity(0.62) : Color.clear, lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()

                if index < options.count - 1 {
                    Rectangle()
                        .fill((isSelected || nextSelected) ? Color.clear : ObsidianPalette.hoverFill)
                        .frame(width: 1, height: 14)
                }
            }
        }
        .padding(3)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(ObsidianPalette.terminalBg.opacity(0.94))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .stroke(ObsidianPalette.hairlineStrong, lineWidth: 1)
        )
    }
}

/// Reusable Obsidian custom numeric duration input bar with Minutes/Hours/Days unit picker.
struct ObsidianCustomDurationInputRow: View {
    @Binding var valueText: String
    let unit: SupervisedDurationUnit
    let onChangeUnit: (SupervisedDurationUnit) -> Void
    let effectiveSeconds: Int
    let errorMessage: String?
    var tint: Color = ObsidianPalette.cyan
    let onCommit: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Text("Custom:")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                TextField("0", text: $valueText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .multilineTextAlignment(.trailing)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .frame(width: 64)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(ObsidianPalette.terminalBg.opacity(0.95))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .stroke((errorMessage != nil ? ObsidianPalette.crimson : tint).opacity(0.45), lineWidth: 1)
                    )
                    .onSubmit {
                        onCommit()
                    }
                    .onChange(of: valueText) { _, newValue in
                        if !newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            onCommit()
                        }
                    }

                ObsidianRadioGroup(
                    options: SupervisedDurationUnit.allCases,
                    selection: Binding(
                        get: { unit },
                        set: { onChangeUnit($0) }
                    ),
                    label: { $0.displayName },
                    tint: tint
                )

                ObsidianActionButton(title: "Apply", tint: tint, compact: true) {
                    onCommit()
                }

                Text(SupervisedDurationUnit.formatCompactDuration(seconds: effectiveSeconds))
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(tint)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)

                Spacer(minLength: 0)
            }

            if let errorMessage, !errorMessage.isEmpty {
                Text(errorMessage)
                    .font(.caption2.monospaced())
                    .foregroundStyle(ObsidianPalette.crimson)
            } else {
                Text("0 = Per-command (always prompt). Maximum 30 days.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// Reusable Obsidian custom numeric count budget input bar (`0 = Unlimited`).
struct ObsidianCustomBudgetInputRow: View {
    @Binding var valueText: String
    let unitNoun: String
    let effectiveCount: Int
    let errorMessage: String?
    var tint: Color = ObsidianPalette.cyan
    let onCommit: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Text("Custom:")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                TextField("0", text: $valueText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .multilineTextAlignment(.trailing)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .frame(width: 72)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(ObsidianPalette.terminalBg.opacity(0.95))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .stroke((errorMessage != nil ? ObsidianPalette.crimson : tint).opacity(0.45), lineWidth: 1)
                    )
                    .onSubmit {
                        onCommit()
                    }
                    .onChange(of: valueText) { _, newValue in
                        if !newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            onCommit()
                        }
                    }

                Text(unitNoun)
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                ObsidianActionButton(title: "Apply", tint: tint, compact: true) {
                    onCommit()
                }

                Text(effectiveCount == 0 ? "Unlimited" : "\(effectiveCount) \(unitNoun)")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(tint)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)

                Spacer(minLength: 0)
            }

            if let errorMessage, !errorMessage.isEmpty {
                Text(errorMessage)
                    .font(.caption2.monospaced())
                    .foregroundStyle(ObsidianPalette.crimson)
            } else {
                Text("Enter 0 for Unlimited, or any positive integer limit.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// Obsidian segmented pill bar replacing default gray macOS segmented Pickers.
struct ObsidianSegmentedControl<Option: Hashable>: View {
    let options: [Option]
    @Binding var selection: Option
    let label: (Option) -> String
    var tint: Color = ObsidianPalette.cyan
    var wrap: Bool = false

    var body: some View {
        if wrap {
            WrapGridHStack(spacing: 6) {
                pillButtons
            }
        } else {
            HStack(spacing: 4) {
                pillButtons
            }
            .padding(3)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(ObsidianPalette.terminalBg.opacity(0.90))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .stroke(ObsidianPalette.hairline, lineWidth: 1)
            )
        }
    }

    @ViewBuilder
    private var pillButtons: some View {
        ForEach(Array(options.enumerated()), id: \.offset) { _, option in
            pillButton(for: option)
        }
    }

    @ViewBuilder
    private func pillButton(for option: Option) -> some View {
        let isSelected = (selection == option)
        let fillColor: Color = isSelected ? tint.opacity(0.18) : (wrap ? ObsidianPalette.subtleFill : Color.clear)
        let strokeColor: Color = isSelected ? tint.opacity(0.55) : (wrap ? ObsidianPalette.hoverFill : Color.clear)
        Button {
            selection = option
        } label: {
            Text(label(option))
                .font(.system(size: 10.5, weight: isSelected ? .bold : .medium, design: .monospaced))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(isSelected ? tint : .secondary)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .frame(maxWidth: wrap ? nil : .infinity)
                .contentShape(Rectangle())
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(fillColor)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .stroke(strokeColor, lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
    }
}

/// Obsidian dark-glass container card replacing default `GroupBox`.
struct ObsidianGroupCard<Content: View>: View {
    var title: String? = nil
    var tint: Color = ObsidianPalette.cyan
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let title, !title.isEmpty {
                Text("// \(title.uppercased())")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(tint)
            }
            content()
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(ObsidianPalette.subtleFill)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .stroke(tint.opacity(0.22), lineWidth: 1)
        )
    }
}

@MainActor
private final class ObsidianDropdownButtonModel: ObservableObject {
    @Published var isPresented: Bool = false
}

/// Custom Obsidian dropdown button hosting `ObsidianMenuPanelView` inside a dark popover,
/// replacing stock SwiftUI `Menu`. Zero `@State` macros.
struct ObsidianDropdownMenuButton: View {
    let title: String?
    var symbol: String? = nil
    var showChevron: Bool = true
    var tint: Color = ObsidianPalette.cyan
    var compact: Bool = true
    var menuTitle: String? = nil
    var minWidth: CGFloat = 215
    let items: @MainActor () -> [ObsidianContextMenuItem]

    @StateObject private var model = ObsidianDropdownButtonModel()

    var body: some View {
        Button {
            model.isPresented.toggle()
        } label: {
            HStack(spacing: 5) {
                if let symbol {
                    Image(systemName: symbol)
                        .font(.system(size: compact ? 10 : 11, weight: .bold))
                        .foregroundStyle(tint)
                }
                if let title, !title.isEmpty {
                    Text(title)
                        .font(.system(size: compact ? 10.5 : 11.5, weight: .bold, design: .monospaced))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundStyle(.primary)
                }
                if showChevron {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, compact ? 9 : 11)
            .padding(.vertical, compact ? 5 : 6)
            .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(tint.opacity(0.32), lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .popover(isPresented: $model.isPresented, arrowEdge: .bottom) {
            ObsidianMenuPanelView(
                title: menuTitle,
                items: items(),
                minWidth: minWidth,
                onDismiss: { model.isPresented = false }
            )
            .background(ObsidianPalette.canvas)
            .preferredColorScheme(ShermanStThemeStore.shared.preferredColorScheme)
        }
    }
}
