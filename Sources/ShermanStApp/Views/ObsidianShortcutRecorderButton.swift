import AppKit
import Carbon.HIToolbox
import SwiftUI

@MainActor
final class ObsidianShortcutRecorderModel: ObservableObject {
    @Published var isRecording: Bool = false
    @Published var validationError: String? = nil
    @Published var pulseBright: Bool = false

    nonisolated(unsafe) private var keyMonitor: Any?
    private var pulseTask: Task<Void, Never>?

    func toggleRecording(
        conflictsWith: CustomRecordedShortcut?,
        onRecord: @escaping (CustomRecordedShortcut) -> Void
    ) {
        if isRecording {
            stopRecording()
        } else {
            startRecording(conflictsWith: conflictsWith, onRecord: onRecord)
        }
    }

    func startRecording(
        conflictsWith: CustomRecordedShortcut?,
        onRecord: @escaping (CustomRecordedShortcut) -> Void
    ) {
        stopRecording()
        validationError = nil
        isRecording = true

        pulseTask = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled && self.isRecording {
                withAnimation(.easeInOut(duration: 0.55)) {
                    self.pulseBright.toggle()
                }
                try? await Task.sleep(nanoseconds: 550_000_000)
            }
        }

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            let relevant = event.modifierFlags.intersection(CustomRecordedShortcut.relevantModifierMask)
            if event.keyCode == UInt16(kVK_Escape) && relevant.isEmpty {
                Task { @MainActor [weak self] in
                    self?.stopRecording()
                }
                return nil
            }

            if let error = CustomRecordedShortcut.validate(
                keyCode: event.keyCode,
                modifierFlags: event.modifierFlags,
                conflictsWith: conflictsWith
            ) {
                Task { @MainActor [weak self] in
                    self?.validationError = error
                }
                return nil
            }

            let captured = CustomRecordedShortcut(
                keyCode: event.keyCode,
                modifierFlags: event.modifierFlags
            )
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.stopRecording()
                self.validationError = nil
                onRecord(captured)
            }
            return nil
        }
    }

    func stopRecording() {
        isRecording = false
        pulseBright = false
        pulseTask?.cancel()
        pulseTask = nil
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
    }

    deinit {
        if let monitor = keyMonitor {
            if Thread.isMainThread {
                NSEvent.removeMonitor(monitor)
            } else {
                nonisolated(unsafe) let captured = monitor
                DispatchQueue.main.async {
                    NSEvent.removeMonitor(captured)
                }
            }
        }
    }
}

/// User-recordable Obsidian shortcut button (Universal Rule C).
///
/// Clicking enters recording mode (`Press keys…`, pulsing cyan outline, `Esc` cancels);
/// captures keyCode + modifiers via `NSEvent` local monitor and persists immediately.
struct ObsidianShortcutRecorderButton: View {
    let title: String?
    let currentSymbol: String
    let defaultSymbol: String
    var tint: Color = ObsidianPalette.cyan
    var menuController: ObsidianMenuOverlayController? = nil
    var conflictsWith: (() -> CustomRecordedShortcut?)? = nil
    var onRecord: (CustomRecordedShortcut) -> Void
    var onReset: () -> Void
    var onClear: (() -> Void)? = nil

    @StateObject private var model = ObsidianShortcutRecorderModel()

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                if let title, !title.isEmpty {
                    Text(title)
                        .font(.system(size: 11, weight: .medium))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                    Spacer(minLength: 6)
                }

                shortcutRecorderTriggerButton

                if onClear != nil {
                    ObsidianActionButton(title: "Reset", symbol: "arrow.counterclockwise", tint: .secondary, compact: true) {
                        performReset()
                    }
                    .disabled(currentSymbol == defaultSymbol)
                    .opacity(currentSymbol == defaultSymbol ? 0.45 : 1.0)
                    .help("Reset shortcut to default (\(defaultSymbol))")

                    ObsidianActionButton(title: "Clear", tint: .secondary, compact: true) {
                        performClear()
                    }
                    .disabled(currentSymbol == "Off" || currentSymbol == "Unbound")
                    .opacity((currentSymbol == "Off" || currentSymbol == "Unbound") ? 0.45 : 1.0)
                    .help("Disable global shortcut")
                } else if currentSymbol != defaultSymbol {
                    ObsidianActionButton(title: "Reset", symbol: "arrow.counterclockwise", tint: .secondary, compact: true) {
                        performReset()
                    }
                    .help("Reset shortcut to default (\(defaultSymbol))")
                }
            }

            if let error = model.validationError, !error.isEmpty {
                Text(error)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(ObsidianPalette.crimson)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onDisappear {
            model.stopRecording()
        }
    }

    private var shortcutRecorderTriggerButton: some View {
        let activeTint: Color = model.isRecording ? ObsidianPalette.cyan : tint
        let borderOpacity: Double = model.isRecording ? (model.pulseBright ? 0.95 : 0.45) : 0.48
        let buttonLabel: String = model.isRecording
            ? "Press keys… (Esc)"
            : (currentSymbol.isEmpty ? "Record Shortcut" : currentSymbol)
        let fillOpacity: Double = model.isRecording ? 0.18 : 0.12
        let strokeWidth: CGFloat = model.isRecording ? 1.5 : 1
        let helpText: String = model.isRecording
            ? "Press modifier (⌘/⌥/⌃) + key, or Esc to cancel"
            : "Click to record custom keyboard shortcut (Default: \(defaultSymbol))"

        let buttonView = Button(action: handleRecorderTap) {
            shortcutRecorderLabel(
                activeTint: activeTint,
                buttonLabel: buttonLabel,
                fillOpacity: fillOpacity,
                borderOpacity: borderOpacity,
                strokeWidth: strokeWidth
            )
        }
        .buttonStyle(.plain)
        .help(helpText)

        return applyingContextMenu(buttonView)
    }

    @ViewBuilder
    private func applyingContextMenu<Content: View>(_ content: Content) -> some View {
        if let controller = menuController {
            content.obsidianContextMenu(controller: controller, title: "Shortcut") {
                var items: [ObsidianContextMenuItem] = [
                    .action(
                        id: "shortcut.reset",
                        title: "Reset to Default (\(defaultSymbol))",
                        symbol: "arrow.counterclockwise",
                        tint: ObsidianPalette.cyan
                    ) {
                        performReset()
                    }
                ]
                if onClear != nil {
                    items.append(
                        .action(
                            id: "shortcut.clear",
                            title: "Clear / Disable Shortcut",
                            symbol: "xmark.circle",
                            isDestructive: true
                        ) {
                            performClear()
                        }
                    )
                }
                return items
            }
        } else {
            content
        }
    }

    private func handleRecorderTap() {
        model.toggleRecording(
            conflictsWith: conflictsWith?(),
            onRecord: onRecord
        )
    }

    private func shortcutRecorderLabel(
        activeTint: Color,
        buttonLabel: String,
        fillOpacity: Double,
        borderOpacity: Double,
        strokeWidth: CGFloat
    ) -> some View {
        HStack(spacing: 6) {
            Image(systemName: model.isRecording ? "record.circle.fill" : "keyboard")
                .font(.system(size: 10.5, weight: .bold))
                .foregroundStyle(activeTint)
            Text(buttonLabel)
                .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(model.isRecording ? ObsidianPalette.cyan : Color.primary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5.5)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(activeTint.opacity(fillOpacity))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(activeTint.opacity(borderOpacity), lineWidth: strokeWidth)
        )
        .contentShape(Rectangle())
    }

    private func performReset() {
        model.stopRecording()
        model.validationError = nil
        onReset()
    }

    private func performClear() {
        model.stopRecording()
        model.validationError = nil
        onClear?()
    }
}
