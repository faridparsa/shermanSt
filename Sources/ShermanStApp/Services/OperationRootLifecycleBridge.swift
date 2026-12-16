import Foundation
import ShermanStCore

struct RootLaneRetirement: Sendable {
    let root: OperationRootKey
    let result: RootOperationQuiesceResult
}

/// Owns the app-target boundary between validated descriptor roots and the
/// path-free core operation scheduler. No raw path is accepted here.
actor OperationRootLifecycleBridge {
    private let authority: CanonicalCommitAuthority
    private let coordinator = RootScopedOperationCoordinator()
    private var homeRootToken: CommitRootToken?

    init(authority: CanonicalCommitAuthority = CanonicalCommitAuthority()) {
        self.authority = authority
    }

    func registerHomeRoot(_ root: ValidatedOperationRoot) async -> Bool {
        guard case let .home(identity) = root.key,
              identity == root.identity,
              root.descriptorRoot.isOwnedByCurrentUser(),
              descriptorRootIsUsable(root) else {
            return false
        }

        if let current = homeRootToken, current.descriptor === root.descriptorRoot {
            guard authority.isRootActive(current) else { return false }
            let registered = await coordinator.registerRoot(root.key)
            let laneState = await coordinator.snapshot(for: root.key)?.state
            return registered || laneState == .active
        }

        let next = CommitRootToken(id: "home-\(UUID().uuidString)", descriptor: root.descriptorRoot)
        let transitionSucceeded: Bool
        if let current = homeRootToken {
            transitionSucceeded = authority.applyRootTransition(retiring: [current.id], admitting: [next])
        } else {
            transitionSucceeded = authority.applyRootTransition(retiring: [], admitting: [next])
        }
        guard transitionSucceeded else { return false }

        if homeRootToken != nil {
            _ = await coordinator.retire(root.key)
        }
        homeRootToken = next
        let registered = await coordinator.registerRoot(root.key)
        let laneState = await coordinator.snapshot(for: root.key)?.state
        guard registered || laneState == .active else {
            _ = authority.applyRootTransition(retiring: [next.id], admitting: [])
            homeRootToken = nil
            return false
        }
        return true
    }

    @discardableResult
    func synchronizeMountedRoots(
        _ snapshots: [MountedVolumeSnapshot],
        descriptorBackedGenerations: Set<UUID>,
        inventorySucceeded: Bool = true
    ) async -> [RootLaneRetirement] {
        var retirements: [RootLaneRetirement] = []
        for snapshot in snapshots {
            let key = OperationRootKey.mountedVolume(generation: snapshot.generation)
            switch snapshot.lifecycle {
            case .active where descriptorBackedGenerations.contains(snapshot.generation):
                // A failed refresh may preserve an existing lane, but it may
                // never admit a generation that has not passed a fresh inventory.
                if inventorySucceeded { _ = await coordinator.registerRoot(key) }
            case .active where inventorySucceeded:
                if let result = await coordinator.retire(key) {
                    retirements.append(RootLaneRetirement(root: key, result: result))
                }
            case .active:
                break
            case .quiescing, .retired:
                if let result = await coordinator.retire(key) {
                    retirements.append(RootLaneRetirement(root: key, result: result))
                }
            }
        }
        return retirements
    }

    @discardableResult
    func retireMountedGenerations(_ generations: [UUID]) async -> [RootLaneRetirement] {
        var retirements: [RootLaneRetirement] = []
        for generation in generations {
            let key = OperationRootKey.mountedVolume(generation: generation)
            if let result = await coordinator.retire(key) {
                retirements.append(RootLaneRetirement(root: key, result: result))
            }
        }
        return retirements
    }

    func prepareMountedRoot(
        snapshot: MountedVolumeSnapshot,
        descriptorRoot: ReadOnlyDescriptorRoot
    ) async -> ValidatedOperationRoot? {
        guard snapshot.lifecycle == .active,
              descriptorRoot.metadata.identity.isValid else {
            return nil
        }
        let token = CommitRootToken(id: snapshot.generation.uuidString, descriptor: descriptorRoot)
        guard authority.isRootActive(token) else { return nil }
        let key = OperationRootKey.mountedVolume(generation: snapshot.generation)
        let registered = await coordinator.registerRoot(key)
        let laneState = await coordinator.snapshot(for: key)?.state
        guard (registered || laneState == .active),
              descriptorRootIsUsable(ValidatedOperationRoot(key: key, descriptorRoot: descriptorRoot)) else {
            return nil
        }
        return ValidatedOperationRoot(key: key, descriptorRoot: descriptorRoot)
    }

    func commitToken(for root: ValidatedOperationRoot) async -> CommitRootToken? {
        guard await isUsableActiveRoot(root) else { return nil }
        switch root.key {
        case .home:
            guard let token = homeRootToken, token.descriptor === root.descriptorRoot,
                  authority.isRootActive(token) else { return nil }
            return token
        case let .mountedVolume(generation):
            let token = CommitRootToken(id: generation.uuidString, descriptor: root.descriptorRoot)
            return authority.isRootActive(token) ? token : nil
        }
    }

    func prepareCommit(
        _ effect: CanonicalCommitEffect,
        authorization: CanonicalOperationAuthorization,
        on root: ValidatedOperationRoot
    ) async -> Bool {
        guard let token = await commitToken(for: root), token == effect.root else { return false }
        return authority.prepare(effect, authorization: authorization)
    }

    func commitPreparedOperation(operationID: String, now: Date = Date()) -> CanonicalCommitDisposition {
        authority.commit(operationID: operationID, now: now)
    }

    func executionHandle(operationID: String) -> (any CanonicalEffectExecutionHandle)? {
        authority.executionHandle(operationID: operationID)
    }

    func completeCanonicalOperation(operationID: String) -> Bool {
        authority.completeOperation(operationID: operationID)
    }

    func discardPreparedOperation(operationID: String) -> Bool {
        authority.discardPreparedOperation(operationID: operationID)
    }

    func enqueue(operationID: String, on root: ValidatedOperationRoot) async -> Bool {
        guard await isUsableActiveRoot(root) else { return false }
        return await coordinator.enqueue(operationID: operationID, on: root.key)
    }

    func startNext(on root: ValidatedOperationRoot) async -> String? {
        guard await isUsableActiveRoot(root) else { return nil }
        return await coordinator.startNext(on: root.key)
    }

    func attachRunningTask(_ task: Task<Void, Never>, operationID: String) async -> Bool {
        await coordinator.attachRunningTask(task, operationID: operationID)
    }

    func finishOperation(operationID: String) async -> Bool {
        await coordinator.finishOperation(operationID: operationID)
    }

    func laneSnapshot(for key: OperationRootKey) async -> RootOperationLaneSnapshot? {
        await coordinator.snapshot(for: key)
    }

    private func isUsableActiveRoot(_ root: ValidatedOperationRoot) async -> Bool {
        guard descriptorRootIsUsable(root),
              await coordinator.snapshot(for: root.key)?.state == .active else {
            return false
        }
        switch root.key {
        case let .home(identity):
            guard identity == root.identity,
                  root.descriptorRoot.isOwnedByCurrentUser(),
                  let token = homeRootToken,
                  token.descriptor === root.descriptorRoot else { return false }
            return authority.isRootActive(token)
        case let .mountedVolume(generation):
            return authority.isRootActive(
                CommitRootToken(id: generation.uuidString, descriptor: root.descriptorRoot)
            )
        }
    }

    private func descriptorRootIsUsable(_ root: ValidatedOperationRoot) -> Bool {
        guard root.identity.isValid,
              root.descriptorRoot.metadata.identity == root.identity else { return false }
        guard let opened = try? root.descriptorRoot.openRootDirectory() else { return false }
        withExtendedLifetime(opened) {}
        return true
    }
}
