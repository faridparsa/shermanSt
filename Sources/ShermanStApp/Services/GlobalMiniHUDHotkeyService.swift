import AppKit
import Carbon.HIToolbox
import Foundation

private func shermanStMiniHUDCarbonHotKeyHandler(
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
          hotKeyID.signature == GlobalMiniHUDHotkeyService.hotKeySignature,
          hotKeyID.id == GlobalMiniHUDHotkeyService.hotKeyIdentifier else {
        return OSStatus(eventNotHandledErr)
    }
    NotificationCenter.default.post(
        name: GlobalMiniHUDHotkeyService.carbonHotKeyFiredNotification,
        object: nil
    )
    return noErr
}

/// System-wide Carbon HotKey listener (`RegisterEventHotKey`) that lets the user
/// summon or dismiss the Context-Aware Mini HUD from any macOS Space or app without
/// requiring Input Monitoring prompts.
@MainActor
final class GlobalMiniHUDHotkeyService: ObservableObject {
    nonisolated static let hotKeySignature: OSType = 0x5348_4D48 // 'SHMH'
    nonisolated static let hotKeyIdentifier: UInt32 = 1
    nonisolated static let carbonHotKeyFiredNotification = Notification.Name("ShermanSt.miniHUDCarbonHotKeyFired")

    @Published private(set) var activeShortcut: MiniHUDHotkeyShortcut
    @Published private(set) var activeEffectiveHotkey: CustomRecordedShortcut?
    @Published private(set) var isRegistered: Bool = false
    @Published private(set) var registrationConflictMessage: String?

    private let policyStore: SupervisedGUIPolicyStore
    private let onTrigger: @MainActor () -> Void
    private var hotKeyRef: EventHotKeyRef?
    private var eventHandlerRef: EventHandlerRef?
    private var observers: [NSObjectProtocol] = []

    init(
        policyStore: SupervisedGUIPolicyStore = .shared,
        onTrigger: @escaping @MainActor () -> Void
    ) {
        self.policyStore = policyStore
        self.onTrigger = onTrigger
        self.activeShortcut = policyStore.miniHUDHotkeyShortcut
        self.activeEffectiveHotkey = policyStore.effectiveMiniHUDHotkey
        installObservers()
        installEventHandlerIfNeeded()
        registerCurrentHotkey()
    }

    func registerCurrentHotkey() {
        unregisterHotKeyOnly()
        activeShortcut = policyStore.miniHUDHotkeyShortcut
        let effective = policyStore.effectiveMiniHUDHotkey
        activeEffectiveHotkey = effective
        let killSwitch = policyStore.effectiveKillSwitchShortcutForMatching

        guard let effective else {
            isRegistered = false
            registrationConflictMessage = nil
            return
        }

        if let killSwitch, effective == killSwitch {
            isRegistered = false
            registrationConflictMessage = "\(effective.displaySymbol) conflicts with the Emergency Kill-Switch (\(killSwitch.displaySymbol)). Choose a different shortcut."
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
        } else {
            hotKeyRef = nil
            isRegistered = false
            registrationConflictMessage = "macOS could not register \(effective.displaySymbol) globally (OSStatus \(status))."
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
        var eventSpec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        var handler: EventHandlerRef?
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            shermanStMiniHUDCarbonHotKeyHandler,
            1,
            &eventSpec,
            nil,
            &handler
        )
        if status == noErr, let handler {
            eventHandlerRef = handler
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
        observers.append(
            nc.addObserver(
                forName: Self.carbonHotKeyFiredNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.onTrigger()
                }
            }
        )
        observers.append(
            nc.addObserver(
                forName: SupervisedGUIPolicyStore.miniHUDHotkeyDidChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.registerCurrentHotkey()
                }
            }
        )
        observers.append(
            nc.addObserver(
                forName: SupervisedGUIPolicyStore.killSwitchDidChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.registerCurrentHotkey()
                }
            }
        )
    }
}
