import Foundation
import ShermanStCore

func runSensitiveGrantCoordinatorChecks(now: Date) async -> Int {
    let store = SensitiveGrantStore()
    let coordinator = SensitiveGrantCoordinator(store: store)
    let folder = ScopedLocation(rootIdentifier: "home-root", pathComponents: ["Users", "tester", "vault"])
    let child = ScopedLocation(rootIdentifier: "home-root", pathComponents: ["Users", "tester", "vault", "item.pem"])
    let purpose = "inspect requested credential metadata"
    let record = await store.createLocally(
        category: .privateKey,
        folder: folder,
        purpose: purpose,
        now: now,
        expiresAt: now.addingTimeInterval(60 * 60)
    )
    require(record != nil, "coordinator fixture grant is created")
    var count = 1
    guard let record else { return count }

    let task = Task<Void, Never> {
        try? await Task.sleep(for: .seconds(60))
    }
    require(await coordinator.registerOperation(
        operationID: "read-001", grantID: record.id, task: task, now: now
    ), "coordinator registers operation against active grant")
    count += 1
    require(await coordinator.registeredOperationCount(for: record.id) == 1, "coordinator tracks registered operation")
    count += 1

    let duplicate = Task<Void, Never> {
        try? await Task.sleep(for: .seconds(60))
    }
    require(!(await coordinator.registerOperation(
        operationID: "read-001", grantID: record.id, task: duplicate, now: now
    )), "coordinator rejects duplicate operation identity")
    count += 1
    require(duplicate.isCancelled, "rejected task is cancelled rather than left running")
    count += 1

    let cancelledCount = await coordinator.revokeLocally(grantID: record.id)
    require(cancelledCount == 1, "revocation cancels every registered operation for the grant")
    count += 1
    require(task.isCancelled, "grant revocation propagates task cancellation")
    count += 1
    require(await coordinator.registeredOperationCount(for: record.id) == 0, "revoked operations are removed from registry")
    count += 1
    require(await store.evaluateRead(
        category: .privateKey, target: child, purpose: purpose, now: now
    ) == .deny(.grantRevoked), "coordinated revocation denies subsequent protected reads")
    count += 1

    let lateTask = Task<Void, Never> {
        try? await Task.sleep(for: .seconds(60))
    }
    require(!(await coordinator.registerOperation(
        operationID: "read-late", grantID: record.id, task: lateTask, now: now
    )), "coordinator rejects operation registration after revocation")
    count += 1
    require(lateTask.isCancelled, "late registration is cancelled fail-closed")
    count += 1
    require(await coordinator.revokeLocally(grantID: record.id) == nil, "duplicate coordinated revocation is rejected")
    count += 1
    return count
}
