import Foundation

/// Opaque scheduling identity for one validated root. No filesystem path is
/// accepted or retained; the resolver must establish the identity first.
public enum OperationRootKey: Hashable, Sendable {
    case home(identity: FileObjectIdentity)
    case mountedVolume(generation: UUID)

    fileprivate var isValid: Bool {
        switch self {
        case .home(let identity): identity.isValid
        case .mountedVolume: true
        }
    }
}

public enum RootOperationLaneState: String, Equatable, Sendable {
    case active
    case quiescing
    case retired
}

public struct RootOperationLaneSnapshot: Equatable, Sendable {
    public let root: OperationRootKey
    public let state: RootOperationLaneState
    public let queuedOperationIDs: [String]
    public let runningOperationID: String?
    public let runningTaskCancellationRequested: Bool
}

/// Result of closing a root lane. Queued IDs are cancelled before start;
/// a running task is only signalled and remains tracked until finishOperation.
public struct RootOperationQuiesceResult: Equatable, Sendable {
    public let cancelledQueuedOperationIDs: [String]
    public let runningOperationID: String?
    public let runningTaskCancellationSignalled: Bool
}

/// Process-local, path-free operation scheduling. Each validated root has an
/// independent FIFO lane and at most one running operation. Different roots
/// may progress concurrently. This actor is not an authorization boundary or
/// filesystem executor; task bodies must cooperate with cancellation.
public actor RootScopedOperationCoordinator {
    private struct Lane {
        var state: RootOperationLaneState = .active
        var queuedOperationIDs: [String] = []
        var runningOperationID: String?
        var runningTask: Task<Void, Never>?
    }

    private var lanes: [OperationRootKey: Lane] = [:]
    private var operationRoots: [String: OperationRootKey] = [:]

    public init() {}

    /// Registers a new root instance. A retired key cannot be reactivated;
    /// a remounted volume must supply its new generation UUID.
    @discardableResult
    package func registerRoot(_ root: OperationRootKey) -> Bool {
        guard root.isValid, lanes[root] == nil else { return false }
        lanes[root] = Lane()
        return true
    }

    /// Adds an operation to the root's FIFO queue only while that lane is active.
    /// IDs are unique across all currently queued/running lanes.
    @discardableResult
    package func enqueue(operationID: String, on root: OperationRootKey) -> Bool {
        guard !operationID.isEmpty,
              operationRoots[operationID] == nil,
              var lane = lanes[root],
              lane.state == .active else {
            return false
        }
        lane.queuedOperationIDs.append(operationID)
        lanes[root] = lane
        operationRoots[operationID] = root
        return true
    }

    /// Starts the next queued operation if the lane is active and idle.
    /// The caller executes it outside this actor and attaches its Task handle.
    package func startNext(on root: OperationRootKey) -> String? {
        guard var lane = lanes[root],
              lane.state == .active,
              lane.runningOperationID == nil,
              !lane.queuedOperationIDs.isEmpty else {
            return nil
        }
        let operationID = lane.queuedOperationIDs.removeFirst()
        lane.runningOperationID = operationID
        lanes[root] = lane
        return operationID
    }

    /// Attaches the cancellable task for the currently running operation.
    /// If retirement/quiesce won the race, the supplied task is cancelled.
    @discardableResult
    package func attachRunningTask(_ task: Task<Void, Never>, operationID: String) -> Bool {
        guard let root = operationRoots[operationID],
              var lane = lanes[root],
              lane.runningOperationID == operationID,
              lane.state == .active else {
            task.cancel()
            return false
        }
        guard case nil = lane.runningTask else {
            task.cancel()
            return false
        }
        lane.runningTask = task
        lanes[root] = lane
        return true
    }

    /// Completes a running operation after its task has acknowledged its
    /// terminal result. A cancellation request alone does not finish it.
    @discardableResult
    package func finishOperation(operationID: String) -> Bool {
        guard let root = operationRoots[operationID],
              var lane = lanes[root],
              lane.runningOperationID == operationID else {
            return false
        }
        lane.runningOperationID = nil
        lane.runningTask = nil
        lanes[root] = lane
        operationRoots.removeValue(forKey: operationID)
        return true
    }

    /// Closes admission for one root, removes all queued work, and signals
    /// cancellation to its running task. Other root lanes are untouched.
    @discardableResult
    package func quiesce(_ root: OperationRootKey) -> RootOperationQuiesceResult? {
        guard var lane = lanes[root] else { return nil }
        if lane.state == .active { lane.state = .quiescing }
        let queued = lane.queuedOperationIDs
        lane.queuedOperationIDs.removeAll(keepingCapacity: false)
        for operationID in queued { operationRoots.removeValue(forKey: operationID) }
        let runningID = lane.runningOperationID
        let signalled: Bool
        if let runningTask = lane.runningTask {
            signalled = true
            runningTask.cancel()
        } else {
            signalled = false
        }
        lanes[root] = lane
        return RootOperationQuiesceResult(
            cancelledQueuedOperationIDs: queued,
            runningOperationID: runningID,
            runningTaskCancellationSignalled: signalled
        )
    }

    /// Permanently retires one lane after closing admission and cancelling
    /// its queued/running work. Running work remains tracked until finished.
    @discardableResult
    package func retire(_ root: OperationRootKey) -> RootOperationQuiesceResult? {
        guard let result = quiesce(root), var lane = lanes[root] else { return nil }
        lane.state = .retired
        lanes[root] = lane
        return result
    }

    package func snapshot(for root: OperationRootKey) -> RootOperationLaneSnapshot? {
        guard let lane = lanes[root] else { return nil }
        return RootOperationLaneSnapshot(
            root: root,
            state: lane.state,
            queuedOperationIDs: lane.queuedOperationIDs,
            runningOperationID: lane.runningOperationID,
            runningTaskCancellationRequested: lane.runningTask?.isCancelled ?? false
        )
    }
}
