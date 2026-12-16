import Foundation

/// Coordinates the local grant registry with dependent in-process operations.
/// This actor is an internal control-panel primitive, not a remote API. The
/// app must call mutation methods only from its trusted local UI flow.
public actor SensitiveGrantCoordinator {
    private struct RegisteredOperation {
        let grantID: String
        let task: Task<Void, Never>
    }

    private let store: SensitiveGrantStore
    private var operations: [String: RegisteredOperation] = [:]
    private var pendingOperationIDs: Set<String> = []
    private var revokingGrantIDs: Set<String> = []

    public init(store: SensitiveGrantStore) {
        self.store = store
    }

    /// Registers a cancellable operation only while its referenced grant is
    /// active. Callers must still authorize immediately before protected I/O.
    @discardableResult
    package func registerOperation(
        operationID: String,
        grantID: String,
        task: Task<Void, Never>,
        now: Date
    ) async -> Bool {
        guard !operationID.isEmpty,
              operations[operationID] == nil,
              !revokingGrantIDs.contains(grantID),
              pendingOperationIDs.insert(operationID).inserted else {
            task.cancel()
            return false
        }

        let record = await store.localRecords().first(where: { $0.id == grantID })
        pendingOperationIDs.remove(operationID)
        guard !revokingGrantIDs.contains(grantID),
              let record,
              !record.grant.revoked,
              now >= record.grant.createdAt,
              now < record.grant.expiresAt else {
            task.cancel()
            return false
        }

        operations[operationID] = RegisteredOperation(grantID: grantID, task: task)
        return true
    }

    /// Revokes first, then cancels every queued/in-flight task registered
    /// against that grant. Task bodies must cooperate with cancellation.
    /// The in-progress marker closes the actor-reentrancy window while the
    /// underlying store actor performs its revocation.
    @discardableResult
    package func revokeLocally(grantID: String) async -> Int? {
        guard revokingGrantIDs.insert(grantID).inserted else { return nil }
        guard await store.revokeLocally(id: grantID) else {
            revokingGrantIDs.remove(grantID)
            return nil
        }
        let affected = operations.filter { $0.value.grantID == grantID }
        for (operationID, operation) in affected {
            operation.task.cancel()
            operations.removeValue(forKey: operationID)
        }
        revokingGrantIDs.remove(grantID)
        return affected.count
    }

    package func finishOperation(operationID: String) {
        operations.removeValue(forKey: operationID)
    }

    package func registeredOperationCount(for grantID: String) -> Int {
        operations.values.filter { $0.grantID == grantID }.count
    }
}
