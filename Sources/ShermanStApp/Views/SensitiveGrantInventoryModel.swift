import Foundation
import Observation
import ShermanStCore

/// Main-actor presentation bridge for the app's process-local grant inventory.
/// It exposes metadata and coordinator revocation only; it never opens targets.
@MainActor
@Observable
final class SensitiveGrantInventoryModel {
    private let store: SensitiveGrantStore
    private let coordinator: SensitiveGrantCoordinator

    private(set) var records: [SensitiveGrantRecord] = []
    private(set) var isRefreshing = false
    private(set) var statusMessage: String?
    private(set) var pendingRevocationID: String?

    #if DEBUG
    @ObservationIgnored private var didSeedUITestFixture = false
    #endif

    var isShowingRevocationConfirmation: Bool {
        pendingRevocationID != nil
    }

    init(store: SensitiveGrantStore, coordinator: SensitiveGrantCoordinator) {
        self.store = store
        self.coordinator = coordinator
    }

    func refresh() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        #if DEBUG
        await seedUITestFixtureIfRequested()
        #endif
        records = await store.localRecords()
    }

    #if DEBUG
    /// Creates a synthetic, in-memory-only grant solely for local UI acceptance
    /// runs. It never resolves or opens the placeholder scope.
    private func seedUITestFixtureIfRequested() async {
        guard !didSeedUITestFixture,
              ProcessInfo.processInfo.arguments.contains("--shermanst-ui-test-seed-grant") else {
            return
        }
        didSeedUITestFixture = true

        let now = Date()
        let folder = ScopedLocation(
            rootIdentifier: "ui-test-fixture-root",
            pathComponents: ["synthetic-vault"]
        )
        guard let record = await store.createLocally(
            category: .privateKey,
            folder: folder,
            purpose: "UI acceptance fixture only; no file access",
            now: now,
            expiresAt: now.addingTimeInterval(60 * 60)
        ) else {
            return
        }

        let task = Task<Void, Never> {
            try? await Task.sleep(for: .seconds(600))
        }
        _ = await coordinator.registerOperation(
            operationID: "ui-test-fixture-operation",
            grantID: record.id,
            task: task,
            now: now
        )
    }
    #endif

    func requestRevocation(for grantID: String) {
        pendingRevocationID = grantID
    }

    func cancelRevocationRequest() {
        pendingRevocationID = nil
    }

    /// Captures and clears the pending identity synchronously before the
    /// confirmation sheet dismisses and its Binding setter runs.
    func takePendingRevocationID() -> String? {
        let grantID = pendingRevocationID
        pendingRevocationID = nil
        return grantID
    }

    func createLocalGrant(
        category: SensitiveDataCategory,
        rootIdentifier: String,
        relativePath: String,
        purpose: String,
        durationDays: Int = 30
    ) async -> Bool {
        let trimmedRootID = rootIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        var normalizedPath = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedRootID == "home" {
            let homePrefix = NSHomeDirectory()
            if normalizedPath.hasPrefix(homePrefix + "/") {
                normalizedPath = String(normalizedPath.dropFirst(homePrefix.count + 1))
            } else if normalizedPath.hasPrefix("~/") {
                normalizedPath = String(normalizedPath.dropFirst(2))
            }
        }
        let components = normalizedPath
            .split(separator: "/", omittingEmptySubsequences: true)
            .map(String.init)
            .filter { $0 != "." && $0 != ".." }
        let trimmedPurpose = purpose.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedRootID.isEmpty,
              !components.isEmpty,
              !trimmedPurpose.isEmpty else {
            statusMessage = "Provide a non-empty relative folder path and purpose."
            return false
        }
        let now = Date()
        let clampedDays = max(1, min(durationDays, 30))
        let folder = ScopedLocation(rootIdentifier: trimmedRootID, pathComponents: components)
        let created = await store.createLocally(
            category: category,
            folder: folder,
            purpose: trimmedPurpose,
            now: now,
            expiresAt: now.addingTimeInterval(TimeInterval(clampedDays * 24 * 60 * 60))
        )
        if created != nil {
            statusMessage = "Created a \(clampedDays)-day in-memory grant for /\(components.joined(separator: "/"))."
            await refresh()
            return true
        } else {
            statusMessage = "Grant could not be created (check scope and expiry bounds)."
            return false
        }
    }

    func revoke(grantID: String) async {
        guard let cancelledCount = await coordinator.revokeLocally(grantID: grantID) else {
            statusMessage = "This grant is no longer active or has already been revoked."
            await refresh()
            return
        }

        let taskWord = cancelledCount == 1 ? "operation" : "operations"
        statusMessage = "Grant revoked. \(cancelledCount) registered \(taskWord) cancelled."
        await refresh()
    }

    func status(for record: SensitiveGrantRecord, now: Date = .now) -> GrantDisplayStatus {
        if record.grant.revoked { return .revoked }
        if now >= record.grant.expiresAt { return .expired }
        if now < record.grant.createdAt { return .notYetActive }
        return .active
    }
}

enum GrantDisplayStatus: String {
    case active = "Active"
    case notYetActive = "Not yet active"
    case expired = "Expired"
    case revoked = "Revoked"

    var symbol: String {
        switch self {
        case .active: "checkmark.shield"
        case .notYetActive: "clock"
        case .expired: "clock.badge.exclamationmark"
        case .revoked: "xmark.shield"
        }
    }
}
