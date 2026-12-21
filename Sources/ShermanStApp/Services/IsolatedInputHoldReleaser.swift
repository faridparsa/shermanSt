import AppKit
import CoreGraphics
import Foundation
import ShermanStCore

/// Coordinates bounded hold expiry monitoring and deterministic physical release
/// of any active `gui.mouse_down` / `gui.key_down` inputs on pause, stop,
/// session expiry, or emergency kill-switch.
@MainActor
final class IsolatedInputHoldReleaser {
    static let shared = IsolatedInputHoldReleaser()

    private var sweepTimer: Timer?
    private weak var virtualDisplayManager: VirtualDisplayManager?

    private init() {}

    func attachVirtualDisplayManager(_ manager: VirtualDisplayManager?) {
        self.virtualDisplayManager = manager
    }

    func ensureSweeperRunning() {
        guard sweepTimer == nil else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.releaseExpiredHolds()
            }
        }
        sweepTimer = timer
    }

    func releaseExpiredHolds(now: Date = Date()) {
        let expired = IsolatedInputHoldTracker.shared.drainExpiredHolds(now: now)
        for record in expired {
            performPhysicalRelease(for: record)
        }
        if IsolatedInputHoldTracker.shared.activeHolds().isEmpty {
            sweepTimer?.invalidate()
            sweepTimer = nil
        }
    }

    func releaseAllHolds(for scopeID: ProfileScopeID? = nil) {
        let drained = IsolatedInputHoldTracker.shared.drainAllHolds(for: scopeID)
        for record in drained {
            performPhysicalRelease(for: record)
        }
        if IsolatedInputHoldTracker.shared.activeHolds().isEmpty {
            sweepTimer?.invalidate()
            sweepTimer = nil
        }
    }

    private func performPhysicalRelease(for record: IsolatedInputHoldTracker.ActiveHoldRecord) {
        switch record.kind {
        case let .mouseButton(button, x, y, targetMode, boundPID):
            if let boundPID,
               let bound = BackgroundAppSessionManager.shared.boundApp,
               bound.pid == boundPID {
                _ = BackgroundAppSessionManager.shared.performBoundMouseTransition(
                    windowLocalX: x,
                    windowLocalY: y,
                    button: button,
                    modifiers: [],
                    isDown: false
                )
            } else if targetMode == .virtualDisplay {
                _ = virtualDisplayManager?.performMouseTransitionWithCursorSnapBack(
                    localX: x,
                    localY: y,
                    button: button,
                    modifiers: [],
                    isDown: false
                )
            } else if targetMode == .hostMac {
                _ = DarwinScreenAndGUIDriver.performMouseButtonTransition(
                    x: x,
                    y: y,
                    button: button,
                    modifiers: [],
                    isDown: false
                )
            }

        case let .key(key, targetMode, boundPID):
            if let boundPID,
               let bound = BackgroundAppSessionManager.shared.boundApp,
               bound.pid == boundPID {
                _ = BackgroundAppSessionManager.shared.performBoundKeyTransition(key: key, isDown: false)
            } else if targetMode == .virtualDisplay {
                _ = virtualDisplayManager?.performKeyTransitionOnVirtualDisplay(key: key, isDown: false)
            } else if targetMode == .hostMac {
                _ = DarwinScreenAndGUIDriver.performKeyTransition(key: key, isDown: false)
            }
        }
    }
}
