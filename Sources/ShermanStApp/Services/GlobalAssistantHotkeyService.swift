import AppKit
import Carbon.HIToolbox
import Foundation

private func shermanStAssistantCarbonHotKeyHandler(
    _ nextHandler: EventHandlerCallRef?,
    _ event: EventRef?,
    _ userData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let event else { return OSStatus(eventNotHandledErr) }
    var hotKeyID = EventHotKeyID()
    let status = GetEventParameter(
        event,
        EventParamName(kEventParamDirectObject),
        EventParamType(typeEventHotKeyID),
        nil,
        MemoryLayout<EventHotKeyID>.size,
        nil,
        &hotKeyID
    )
    guard status == noErr,
          hotKeyID.signature == GlobalAssistantHotkeyService.hotKeySignature,
          hotKeyID.id == GlobalAssistantHotkeyService.hotKeyIdentifier else {
        return OSStatus(eventNotHandledErr)
    }
    NotificationCenter.default.post(
        name: GlobalAssistantHotkeyService.carbonHotKeyFiredNotification,
        object: nil
    )
    return noErr
}

/// System-wide Carbon HotKey listener (`RegisterEventHotKey`) for toggling the Mini Assistant
/// whenever the user binds a custom shortcut in Settings → Assistant Settings.
@MainActor
final class GlobalAssistantHotkeyService: ObservableObject {
    nonisolated static let hotKeySignature: OSType = 0x5348_4153 // 'SHAS'
    nonisolated static let hotKeyIdentifier: UInt32 = 2
    nonisolated static let carbonHotKeyFiredNotification = Notification.Name("ShermanSt.assistantCarbonHotKeyFired")

    @Published private(set) var activeHotkey: CustomRecordedShortcut?
    @Published private(set) var isRegistered: Bool = false
    @Published private(set) var registrationConflictMessage: String?

    private let preferencesStore: AssistantPreferencesStore
    private let policyStore: SupervisedGUIPolicyStore
    private let onTrigger: @MainActor () -> Void
    private var hotKeyRef: EventHotKeyRef?
    private var eventHandlerRef: EventHandlerRef?
    private var observers: [NSObjectProtocol] = []

    init(
        preferencesStore: AssistantPreferencesStore = .shared,
        policyStore: SupervisedGUIPolicyStore = .shared,
        onTrigger: @escaping @MainActor () -> Void
    ) {
        self.preferencesStore = preferencesStore
        self.policyStore = policyStore
        self.onTrigger = onTrigger
        self.activeHotkey = preferencesStore.customHotkey
        installObservers()
        installEventHandlerIfNeeded()
        registerCurrentHotkey()
    }

    func registerCurrentHotkey() {
        unregisterHotKeyOnly()
        let effective = preferencesStore.customHotkey
        activeHotkey = effective

        guard let effective else {
            isRegistered = false
            registrationConflictMessage = nil
            preferencesStore.hotkeyRegistrationError = nil
            return
        }

        if let killSwitch = policyStore.effectiveKillSwitchShortcutForMatching, effective == killSwitch {
            isRegistered = false
            let msg = "\(effective.displaySymbol) conflicts with the Emergency Kill-Switch (\(killSwitch.displaySymbol)). Choose a different shortcut."
            registrationConflictMessage = msg
            preferencesStore.hotkeyRegistrationError = msg
            return
        }

        if let miniHUD = policyStore.effectiveMiniHUDHotkey, effective == miniHUD {
            isRegistered = false
            let msg = "\(effective.displaySymbol) conflicts with the Mini HUD hotkey (\(miniHUD.displaySymbol)). Choose a different shortcut."
            registrationConflictMessage = msg
            preferencesStore.hotkeyRegistrationError = msg
            return
        }

        installEventHandlerIfNeeded()

        var ref: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(
            signature: Self.hotKeySignature,
            id: Self.hotKeyIdentifier
        )
        let status = RegisterEventHotKey(
            effective.carbonKeyCode,
            effective.carbonModifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &ref
        )
        if status == noErr, let ref {
            hotKeyRef = ref
            isRegistered = true
            registrationConflictMessage = nil
            preferencesStore.hotkeyRegistrationError = nil
        } else {
            hotKeyRef = nil
            isRegistered = false
            let msg = "macOS could not register \(effective.displaySymbol) globally (OSStatus \(status))."
            registrationConflictMessage = msg
            preferencesStore.hotkeyRegistrationError = msg
        }
    }

    func shutdown() {
        unregisterHotKeyOnly()
        if let eventHandlerRef {
            RemoveEventHandler(eventHandlerRef)
            self.eventHandlerRef = nil
        }
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        observers.removeAll()
        isRegistered = false
    }

    private func installEventHandlerIfNeeded() {
        guard eventHandlerRef == nil else { return }
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        var ref: EventHandlerRef?
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            shermanStAssistantCarbonHotKeyHandler,
            1,
            &eventType,
            nil,
            &ref
        )
        if status == noErr, let ref {
            eventHandlerRef = ref
        }
    }

    private func unregisterHotKeyOnly() {
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
            self.hotKeyRef = nil
        }
        isRegistered = false
    }

    private func installObservers() {
        let nc = NotificationCenter.default
        let changeObs = nc.addObserver(
            forName: AssistantPreferencesStore.assistantHotkeyDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.registerCurrentHotkey()
            }
        }
        observers.append(changeObs)

        let miniHUDObs = nc.addObserver(
            forName: SupervisedGUIPolicyStore.miniHUDHotkeyDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.registerCurrentHotkey()
            }
        }
        observers.append(miniHUDObs)

        let killObs = nc.addObserver(
            forName: SupervisedGUIPolicyStore.killSwitchDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.registerCurrentHotkey()
            }
        }
        observers.append(killObs)

        let fireObs = nc.addObserver(
            forName: Self.carbonHotKeyFiredNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.onTrigger()
            }
        }
        observers.append(fireObs)
    }
}
