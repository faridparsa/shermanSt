import AppKit
import Foundation
import ShermanStCore
import UserNotifications

/// Delivers interactive macOS Notification Center banners (with Approve & Decline
/// actions) whenever a local approval challenge is pending, and clears delivered
/// notifications automatically once each challenge is resolved.
@MainActor
final class ApprovalNotificationCoordinator: NSObject, UNUserNotificationCenterDelegate {
    static let categoryIdentifier = "SHERMANST_APPROVAL_CATEGORY"
    static let approveActionIdentifier = "SHERMANST_APPROVAL_APPROVE"
    static let declineActionIdentifier = "SHERMANST_APPROVAL_DECLINE"
    private static let notificationIDPrefix = "shermanst.approval."

    private weak var approvalCenterModel: LocalApprovalCenterModel?
    private var onFocusApprovalUI: (() -> Void)?
    private var hasConfiguredCenter = false
    private var notifiedChallengeIDs: Set<String> = []

    func attach(
        approvalCenterModel: LocalApprovalCenterModel,
        onFocusApprovalUI: @escaping () -> Void
    ) {
        self.approvalCenterModel = approvalCenterModel
        self.onFocusApprovalUI = onFocusApprovalUI
        configureNotificationCenterIfPossible()
    }

    /// Synchronizes macOS notifications with the active queue of pending challenges.
    /// Posts a banner for each newly arrived challenge and clears banners for any
    /// challenge that has been approved, declined, consumed, or expired.
    func syncNotifications(with pendingChallenges: [ApprovalChallenge]) {
        let activeIDs = Set(pendingChallenges.map(\.id))
        let resolvedIDs = notifiedChallengeIDs.subtracting(activeIDs)
        if !resolvedIDs.isEmpty {
            clearNotifications(for: Array(resolvedIDs))
            notifiedChallengeIDs.subtract(resolvedIDs)
        }

        guard SupervisedGUIPolicyStore.shared.approvalNotificationsEnabled else { return }

        for challenge in pendingChallenges where !notifiedChallengeIDs.contains(challenge.id) {
            notifiedChallengeIDs.insert(challenge.id)
            postNotification(for: challenge)
        }
    }

    static func compactTitle(for challenge: ApprovalChallenge) -> String {
        switch challenge.requirement {
        case let .supervisedTerminalSession(durationSeconds):
            return "Terminal Session (\(SupervisedDurationUnit.formatCompactDuration(seconds: durationSeconds)))"
        case let .supervisedGUISession(durationSeconds):
            return "GUI Session (\(SupervisedDurationUnit.formatCompactDuration(seconds: durationSeconds)))"
        case let .criticalSecuritySetting(setting):
            return "Security Setting: \(setting)"
        case .permanentDeletion:
            return "Permanent Deletion"
        case .secretDisclosure:
            return "Secret Disclosure"
        case .guiAction:
            return "Escalated GUI Action"
        case let .bridgeTransfer(direction, _, targetPath, _):
            return direction == "pull" ? "Pull File: \(targetPath)" : "Push File: \(targetPath)"
        case .uncertainDestructiveEffect:
            return "Terminal / Action Approval"
        }
    }

    static func compactBody(for challenge: ApprovalChallenge) -> String {
        switch challenge.binding {
        case let .supervisedTerminalSession(_, triggerSummary, _):
            return triggerSummary
        case let .supervisedGUISession(_, triggerSummary, _):
            return triggerSummary
        case let .criticalSetting(name, summary, _):
            return "\(name): \(summary)"
        case let .guiAction(action, targetSummary, _):
            return "\(action) on \(targetSummary)"
        case let .secretDisclosure(reference, _, destination, _):
            return "Disclose \(reference) to \(destination)"
        case let .deletionManifest(_, itemCount, _, _):
            return "Permanently delete \(itemCount) item(s)"
        case let .bridgeTransfer(direction, _, sourceSize, targetID, targetPath, purpose):
            return "\(direction.uppercased()) \(sourceSize)B (\(targetID):/\(targetPath)) — \(purpose)"
        case .uncertainDestructiveAction:
            if case let .uncertainDestructiveEffect(summary) = challenge.requirement {
                return summary
            }
            return "Review pending non-routine command"
        }
    }

    private func configureNotificationCenterIfPossible() {
        guard !hasConfiguredCenter,
              Bundle.main.bundleURL.pathExtension == "app" else {
            return
        }
        hasConfiguredCenter = true
        let center = UNUserNotificationCenter.current()
        center.delegate = self

        let approveAction = UNNotificationAction(
            identifier: Self.approveActionIdentifier,
            title: "Approve",
            options: []
        )
        let declineAction = UNNotificationAction(
            identifier: Self.declineActionIdentifier,
            title: "Decline",
            options: [.destructive]
        )
        let category = UNNotificationCategory(
            identifier: Self.categoryIdentifier,
            actions: [approveAction, declineAction],
            intentIdentifiers: [],
            options: []
        )
        center.setNotificationCategories([category])
        center.requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    private func postNotification(for challenge: ApprovalChallenge) {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        configureNotificationCenterIfPossible()

        let content = UNMutableNotificationContent()
        content.title = "Sherman St · Approval Required"
        content.subtitle = Self.compactTitle(for: challenge)
        content.body = String(Self.compactBody(for: challenge).prefix(220))
        content.sound = .default
        content.categoryIdentifier = Self.categoryIdentifier
        content.userInfo = ["challengeID": challenge.id]

        let request = UNNotificationRequest(
            identifier: Self.notificationIDPrefix + challenge.id,
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request) { _ in }
    }

    private func clearNotifications(for challengeIDs: [String]) {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        let identifiers = challengeIDs.map { Self.notificationIDPrefix + $0 }
        let center = UNUserNotificationCenter.current()
        center.removeDeliveredNotifications(withIdentifiers: identifiers)
        center.removePendingNotificationRequests(withIdentifiers: identifiers)
    }

    // MARK: - UNUserNotificationCenterDelegate

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound, .list])
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let actionID = response.actionIdentifier
        let challengeID = response.notification.request.content.userInfo["challengeID"] as? String

        Task { @MainActor [weak self] in
            guard let self else { return }
            if let challengeID, actionID == Self.approveActionIdentifier {
                await self.approvalCenterModel?.approve(challengeID: challengeID)
            } else if let challengeID, actionID == Self.declineActionIdentifier {
                await self.approvalCenterModel?.decline(challengeID: challengeID)
            } else {
                self.onFocusApprovalUI?()
            }
        }
        completionHandler()
    }
}
