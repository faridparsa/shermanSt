import CoreFoundation
import CryptoKit
import Darwin
import DiskArbitration
import Foundation
import ShermanStCore

struct MountedFilesystemID: Hashable, Sendable {
    let first: Int32
    let second: Int32

    init(_ value: fsid_t) {
        first = value.val.0
        second = value.val.1
    }

    init(first: Int32, second: Int32) {
        self.first = first
        self.second = second
    }
}

struct MountedVolumeRecognitionKey: Hashable, Sendable {
    let mountPath: String
    let volumeUUID: String
}

struct MountedVolumeIdentity: Hashable, Sendable {
    let volumeUUID: String?
    let foundationIdentifier: String?
    let mediaUUID: String?
    let bsdName: String?
    let filesystemType: String
    let filesystemSourceFingerprint: String
    let filesystemID: String
    let mountPath: String

    var recognitionKey: MountedVolumeRecognitionKey? {
        guard let volumeUUID, !volumeUUID.isEmpty else { return nil }
        return MountedVolumeRecognitionKey(mountPath: mountPath, volumeUUID: volumeUUID.lowercased())
    }

    var isSufficientlyIdentified: Bool {
        recognitionKey != nil
    }

    func recognizesSameMountedVolume(as other: MountedVolumeIdentity) -> Bool {
        guard let recognitionKey, let otherKey = other.recognitionKey else { return false }
        return recognitionKey == otherKey
    }
}

enum MountedVolumeLifecycle: String, Sendable {
    case active
    case quiescing
    case retired
}

struct MountedVolumeSnapshot: Sendable {
    let identity: MountedVolumeIdentity
    let generation: UUID
    let lifecycle: MountedVolumeLifecycle
    let isNetwork: Bool?
    let isRemovable: Bool?
    let isEjectable: Bool?
    let isReadOnly: Bool?
    let isEncrypted: Bool?
    let observedAt: Date
}

struct MountedVolumeCandidate {
    let identity: MountedVolumeIdentity
    let isBrowsable: Bool
    let isLocal: Bool?
    let isRemovable: Bool?
    let isEjectable: Bool?
    let isReadOnly: Bool?
    let isEncrypted: Bool?
    let root: ReadOnlyDescriptorRoot

    init(
        identity: MountedVolumeIdentity,
        isBrowsable: Bool,
        isLocal: Bool?,
        isRemovable: Bool?,
        isEjectable: Bool?,
        isReadOnly: Bool?,
        isEncrypted: Bool? = nil,
        root: ReadOnlyDescriptorRoot
    ) {
        self.identity = identity
        self.isBrowsable = isBrowsable
        self.isLocal = isLocal
        self.isRemovable = isRemovable
        self.isEjectable = isEjectable
        self.isReadOnly = isReadOnly
        self.isEncrypted = isEncrypted
        self.root = root
    }

    var isEligible: Bool {
        identity.isSufficientlyIdentified && isBrowsable &&
        MountedVolumeInventory.isCanonicalDirectVolumePath(identity.mountPath) &&
        root.metadata.kind == .directory
    }
}

/// Internal publication seam for deterministic lifecycle fixtures. Production
/// construction leaves this nil; it is not an authority callback and cannot
/// mutate canonical state.
protocol MountedVolumeRegistryPublicationGate: Sendable {
    func afterAuthorityTransitionBeforeMaterialization(
        retiring: [String], admitting: [CommitRootToken]
    ) -> Bool
}

/// Process-local mount registry. Only candidates produced by a fresh inventory
/// pass with a validated root descriptor can enter the active set.
final class MountedVolumeRegistry: @unchecked Sendable {
    private struct Entry {
        let snapshot: MountedVolumeSnapshot
        let root: ReadOnlyDescriptorRoot?
    }

    private let lock = NSLock()
    private let authority: CanonicalCommitAuthority
    private let publicationGate: (any MountedVolumeRegistryPublicationGate)?
    private var entries: [UUID: Entry] = [:]
    private var authoritySynchronized = true
    private var registryRevision: UInt64 = 0
    private var pendingAdmissions: [(UUID, MountedVolumeCandidate)] = []

    init(
        authority: CanonicalCommitAuthority = CanonicalCommitAuthority(),
        publicationGate: (any MountedVolumeRegistryPublicationGate)? = nil
    ) {
        self.authority = authority
        self.publicationGate = publicationGate
    }

    @discardableResult
    func currentRevision() -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        return registryRevision
    }

    @discardableResult
    func reconcile(
        with candidates: [MountedVolumeCandidate]?,
        expectedRevision: UInt64? = nil,
        observedAt: Date = Date()
    ) -> Bool {
        guard let candidates else { return false }
        return reconcile(
            pass: MountedVolumePartitionedPass(candidates: candidates, inconclusiveMountPaths: []),
            expectedRevision: expectedRevision,
            observedAt: observedAt
        )
    }

    @discardableResult
    func reconcile(
        pass: MountedVolumePartitionedPass?,
        expectedRevision: UInt64? = nil,
        observedAt: Date = Date()
    ) -> Bool {
        // A failed inventory is not an empty inventory. Preserve the last
        // validated generations until a successful pass can prove absence.
        guard let pass else { return false }
        let candidates = pass.candidates
        let inconclusivePaths = pass.inconclusiveMountPaths
        lock.lock()
        defer { lock.unlock() }
        guard expectedRevision.map({ $0 == registryRevision }) ?? true else { return false }
        if !authoritySynchronized {
            return recoverMaterializationLocked(with: candidates, observedAt: observedAt)
        }

        var seenKeys = Set<MountedVolumeRecognitionKey>()
        let eligible = candidates.filter { candidate in
            guard candidate.isEligible, let key = candidate.identity.recognitionKey else { return false }
            return seenKeys.insert(key).inserted
        }

        var retained: [UUID: (MountedVolumeCandidate?, ReadOnlyDescriptorRoot)] = [:]
        var retainedSnapshots: [UUID: MountedVolumeSnapshot] = [:]
        var matchedKeys = Set<MountedVolumeRecognitionKey>()
        var retiring = Set<UUID>()

        for (generation, entry) in entries where entry.snapshot.lifecycle == .active {
            guard let key = entry.snapshot.identity.recognitionKey,
                  !matchedKeys.contains(key) else {
                retiring.insert(generation)
                continue
            }
            // If an individual mount (such as an unrelated TCC-protected backup volume)
            // returned an inconclusive observation, preserve any previously validated
            // generation at that path instead of poisoning unrelated clean volumes.
            if inconclusivePaths.contains(entry.snapshot.identity.mountPath),
               !eligible.contains(where: { $0.identity.recognitionKey == key }),
               let existingRoot = entry.root {
                retained[generation] = (nil, existingRoot)
                retainedSnapshots[generation] = entry.snapshot
                matchedKeys.insert(key)
                continue
            }
            guard let candidate = eligible.first(where: { $0.identity.recognitionKey == key }) else {
                retiring.insert(generation)
                continue
            }
            guard let existingRoot = entry.root,
                  existingRoot.identityFingerprint == candidate.root.identityFingerprint else {
                retiring.insert(generation)
                continue
            }
            retained[generation] = (candidate, existingRoot)
            matchedKeys.insert(key)
        }

        var admissions: [(UUID, MountedVolumeCandidate)] = []
        for candidate in eligible {
            guard let key = candidate.identity.recognitionKey, !matchedKeys.contains(key) else { continue }
            let generation = UUID()
            admissions.append((generation, candidate))
            matchedKeys.insert(key)
        }

        let retiringIDs = retiring.map(\.uuidString)
        let admittingTokens = admissions.map { generation, candidate in
            CommitRootToken(id: generation.uuidString, descriptor: candidate.root)
        }
        guard (retiring.isEmpty && admissions.isEmpty) ||
                authority.applyRootTransition(retiring: retiringIDs, admitting: admittingTokens) else {
            authoritySynchronized = false
            return false
        }

        if !(retiring.isEmpty && admissions.isEmpty),
           let publicationGate,
           !publicationGate.afterAuthorityTransitionBeforeMaterialization(
                retiring: retiringIDs, admitting: admittingTokens
           ) {
            // The authority transition is irreversible. Retired registry entries
            // are materialized as unavailable, but no new descriptor is exposed;
            // the registry stays fail-closed until a fresh inventory proves the exact staged descriptor set is still present.
            for generation in retiring {
                guard let entry = entries[generation] else { continue }
                entries[generation] = Entry(
                    snapshot: MountedVolumeSnapshot(
                        identity: entry.snapshot.identity,
                        generation: generation,
                        lifecycle: .retired,
                        isNetwork: entry.snapshot.isNetwork,
                        isRemovable: entry.snapshot.isRemovable,
                        isEjectable: entry.snapshot.isEjectable,
                        isReadOnly: entry.snapshot.isReadOnly,
                        isEncrypted: entry.snapshot.isEncrypted,
                        observedAt: observedAt
                    ),
                    root: nil
                )
            }
            pendingAdmissions = admissions
            registryRevision &+= 1
            authoritySynchronized = false
            return false
        }

        for generation in retiring {
            guard let entry = entries[generation] else { continue }
            entries[generation] = Entry(
                snapshot: MountedVolumeSnapshot(
                    identity: entry.snapshot.identity,
                    generation: generation,
                    lifecycle: .retired,
                    isNetwork: entry.snapshot.isNetwork,
                    isRemovable: entry.snapshot.isRemovable,
                    isEjectable: entry.snapshot.isEjectable,
                    isReadOnly: entry.snapshot.isReadOnly,
                    isEncrypted: entry.snapshot.isEncrypted,
                    observedAt: observedAt
                ),
                root: nil
            )
        }

        for (generation, value) in retained {
            if let candidate = value.0 {
                let refreshed = MountedVolumeSnapshot(
                    identity: candidate.identity,
                    generation: generation,
                    lifecycle: .active,
                    isNetwork: candidate.isLocal.map { !$0 },
                    isRemovable: candidate.isRemovable,
                    isEjectable: candidate.isEjectable,
                    isReadOnly: candidate.isReadOnly,
                    isEncrypted: candidate.isEncrypted,
                    observedAt: observedAt
                )
                // Retain the exact descriptor object already admitted for this
                // generation. A refresh candidate never substitutes a new handle.
                entries[generation] = Entry(snapshot: refreshed, root: value.1)
            } else if let priorSnapshot = retainedSnapshots[generation] {
                entries[generation] = Entry(snapshot: priorSnapshot, root: value.1)
            }
        }

        for (generation, candidate) in admissions {
            let snapshot = MountedVolumeSnapshot(
                identity: candidate.identity,
                generation: generation,
                lifecycle: .active,
                isNetwork: candidate.isLocal.map { !$0 },
                isRemovable: candidate.isRemovable,
                isEjectable: candidate.isEjectable,
                isReadOnly: candidate.isReadOnly,
                isEncrypted: candidate.isEncrypted,
                observedAt: observedAt
            )
            entries[generation] = Entry(snapshot: snapshot, root: candidate.root)
        }
        authoritySynchronized = true
        registryRevision &+= 1
        pruneRetiredEntries()
        return true
    }

    /// Completes a previously authority-committed admission only when a fresh
    /// inventory still contains the exact staged recognition keys and descriptor
    /// identities. It never guesses or reopens a replacement descriptor.
    private func recoverMaterializationLocked(
        with candidates: [MountedVolumeCandidate],
        observedAt: Date
    ) -> Bool {
        guard !pendingAdmissions.isEmpty else { return false }
        var seenKeys = Set<MountedVolumeRecognitionKey>()
        let eligible = candidates.filter { candidate in
            guard candidate.isEligible, let key = candidate.identity.recognitionKey else { return false }
            return seenKeys.insert(key).inserted
        }
        var matchedKeys = Set<MountedVolumeRecognitionKey>()
        var refreshedEntries: [(UUID, MountedVolumeCandidate, ReadOnlyDescriptorRoot)] = []

        for (generation, entry) in entries where entry.snapshot.lifecycle == .active {
            guard let key = entry.snapshot.identity.recognitionKey,
                  let existingRoot = entry.root,
                  let candidate = eligible.first(where: { $0.identity.recognitionKey == key }),
                  existingRoot.identityFingerprint == candidate.root.identityFingerprint,
                  matchedKeys.insert(key).inserted else { return false }
            refreshedEntries.append((generation, candidate, existingRoot))
        }

        for (_, pendingCandidate) in pendingAdmissions {
            guard let key = pendingCandidate.identity.recognitionKey,
                  let candidate = eligible.first(where: { $0.identity.recognitionKey == key }),
                  candidate.root === pendingCandidate.root,
                  matchedKeys.insert(key).inserted else { return false }
        }
        guard matchedKeys.count == eligible.count else { return false }

        for (generation, candidate, retainedRoot) in refreshedEntries {
            let snapshot = MountedVolumeSnapshot(
                identity: candidate.identity, generation: generation, lifecycle: .active,
                isNetwork: candidate.isLocal.map { !$0 }, isRemovable: candidate.isRemovable,
                isEjectable: candidate.isEjectable, isReadOnly: candidate.isReadOnly,
                isEncrypted: candidate.isEncrypted, observedAt: observedAt
            )
            entries[generation] = Entry(snapshot: snapshot, root: retainedRoot)
        }
        for (generation, candidate) in pendingAdmissions {
            let snapshot = MountedVolumeSnapshot(
                identity: candidate.identity, generation: generation, lifecycle: .active,
                isNetwork: candidate.isLocal.map { !$0 }, isRemovable: candidate.isRemovable,
                isEjectable: candidate.isEjectable, isReadOnly: candidate.isReadOnly,
                isEncrypted: candidate.isEncrypted, observedAt: observedAt
            )
            entries[generation] = Entry(snapshot: snapshot, root: candidate.root)
        }
        pendingAdmissions.removeAll()
        authoritySynchronized = true
        registryRevision &+= 1
        pruneRetiredEntries()
        return true
    }

    /// An observed disappearance immediately prevents future lookups using the
    /// old generation. A later appearance must pass fresh inventory and gets a
    /// new UUID even when the path and volume identifiers are reused.
    @discardableResult
    func noteDisappearance(volumeUUID: String? = nil, bsdName: String? = nil, mountPath: String? = nil) -> [UUID] {
        lock.lock()
        defer { lock.unlock() }
        let now = Date()
        let retiring = entries.compactMap { generation, entry -> UUID? in
            guard entry.snapshot.lifecycle == .active else { return nil }
            let identity = entry.snapshot.identity
            let comparablePairs: [(String?, String?)] = [
                (volumeUUID, identity.volumeUUID),
                (bsdName, identity.bsdName),
                (mountPath, identity.mountPath)
            ]
            let comparable = comparablePairs.filter { $0.0 != nil && $0.1 != nil }
            let hasConflict = comparable.contains { $0.0 != $0.1 }
            let hasStrongMatch = identity.volumeUUID.map { volumeUUID == $0 } ?? false
            return hasStrongMatch && !hasConflict ? generation : nil
        }

        guard !retiring.isEmpty else { return [] }
        guard authority.applyRootTransition(retiring: retiring.map(\.uuidString), admitting: []) else {
            authoritySynchronized = false
            return []
        }

        for generation in retiring {
            guard let entry = entries[generation] else { continue }
            entries[generation] = Entry(
                snapshot: MountedVolumeSnapshot(
                    identity: entry.snapshot.identity,
                    generation: generation,
                    lifecycle: .retired,
                    isNetwork: entry.snapshot.isNetwork,
                    isRemovable: entry.snapshot.isRemovable,
                    isEjectable: entry.snapshot.isEjectable,
                    isReadOnly: entry.snapshot.isReadOnly,
                    isEncrypted: entry.snapshot.isEncrypted,
                    observedAt: now
                ),
                root: nil
            )
        }
        registryRevision &+= 1
        pruneRetiredEntries()
        return retiring
    }

    private func pruneRetiredEntries() {
        let retired = entries.values
            .filter { $0.snapshot.lifecycle == .retired }
            .sorted { $0.snapshot.observedAt > $1.snapshot.observedAt }
        for entry in retired.dropFirst(128) {
            entries.removeValue(forKey: entry.snapshot.generation)
        }
    }

    func activeSnapshots() -> [MountedVolumeSnapshot] {
        lock.lock()
        defer { lock.unlock() }
        guard authoritySynchronized else { return [] }
        return entries.values.map(\.snapshot)
            .filter { $0.lifecycle == .active }
            .sorted { $0.identity.mountPath < $1.identity.mountPath }
    }

    func isActive(generation: UUID, identity: MountedVolumeIdentity) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard authoritySynchronized, let entry = entries[generation] else { return false }
        return entry.snapshot.lifecycle == .active &&
            entry.snapshot.identity.recognizesSameMountedVolume(as: identity)
    }

    func allSnapshots() -> [MountedVolumeSnapshot] {
        lock.lock()
        defer { lock.unlock() }
        return entries.values.map(\.snapshot).sorted { $0.generation.uuidString < $1.generation.uuidString }
    }

    func snapshot(for generation: UUID) -> MountedVolumeSnapshot? {
        lock.lock()
        defer { lock.unlock() }
        return entries[generation]?.snapshot
    }

    func root(for generation: UUID) -> ReadOnlyDescriptorRoot? {
        lock.lock()
        defer { lock.unlock() }
        guard authoritySynchronized, let entry = entries[generation], entry.snapshot.lifecycle == .active else { return nil }
        return entry.root
    }
}

enum MountedVolumeCandidateFailure {
    case initialRootUnavailable(Int32)
    case initialRootRevalidationFailed
    case initialMountIdentityMismatch
    case foundationMetadataUnavailable
    case browsabilityUnknown
    case diskArbitrationDescriptionUnavailable
    case diskArbitrationPathMismatch
    case initialUUIDMismatch
    case initialIdentityUnavailable
    case finalMountInventoryUnavailable
    case finalMountTableInconsistent
    case finalRootRecordUnavailable
    case finalMountIdentityChanged
    case currentRootDescriptorUnavailable
    case currentRootIdentityMismatch
    case finalFoundationMetadataUnavailable
    case finalDiskArbitrationDescriptionUnavailable
    case finalDiskArbitrationPathMismatch
    case finalIdentityMismatch
    case finalRootDescriptorUnavailable
    case finalRootDescriptorRevalidationFailed
    case finalIdentityUnavailable
}

enum MountedVolumeCandidateExclusion: String {
    case finalPathAbsent
    case finallyNonBrowsable
    case finalMountBecameIneligible
    case missingVolumeUUID
}

enum MountedVolumeCandidateObservation {
    case candidate(MountedVolumeCandidate)
    case excluded(MountedVolumeCandidateExclusion)
    case inconclusive(MountedVolumeCandidateFailure)
}

enum MountedVolumeFinalMountObservation {
    case matching(MountedFilesystemRecord)
    case excluded(MountedVolumeCandidateExclusion)
    case inconclusive(MountedVolumeCandidateFailure)
}

struct MountedFilesystemRecord {
    let path: String
    let source: String
    let type: String
    let filesystemID: MountedFilesystemID
    let isRootFilesystem: Bool
    let isDontBrowse: Bool
}

/// Performs fresh getfsstat + Disk Arbitration + Foundation validation.
/// No recursive directory discovery or content reads are performed.
struct MountedVolumePartitionedPass {
    let candidates: [MountedVolumeCandidate]
    let inconclusiveMountPaths: Set<String>
}

final class MountedVolumeInventory {
    private let diskSession: DASession
    #if DEBUG
    private let diagnosticLock = NSLock()
    private var lastInconclusiveReasons: [String] = []
    #endif

    init?() {
        guard let session = DASessionCreate(kCFAllocatorDefault) else { return nil }
        diskSession = session
    }

    func candidates() -> [MountedVolumeCandidate]? {
        // nil means the system inventory could not be read; [] is a successful
        // inventory that found no eligible direct-child volumes.
        guard let pass = partitionedCandidates(requireAllMountsConclusive: true) else {
            return nil
        }
        return pass.candidates
    }

    func partitionedCandidates(requireAllMountsConclusive: Bool = false) -> MountedVolumePartitionedPass? {
        guard let mounts = currentMounts() else {
            #if DEBUG
            recordInconclusiveReasons(["initial-mount-inventory-unavailable"])
            #endif
            return nil
        }
        guard Self.duplicateMountRecordsAreConsistent(mounts) else {
            #if DEBUG
            recordInconclusiveReasons(["initial-mount-record-conflict"])
            #endif
            return nil
        }
        guard Self.rootFilesystemID(in: mounts) != nil else {
            #if DEBUG
            recordInconclusiveReasons(["root-filesystem-record-unavailable"])
            #endif
            return nil
        }
        var observations: [MountedVolumeCandidateObservation] = []
        var verifiedCandidates: [MountedVolumeCandidate] = []
        var inconclusivePaths: Set<String> = []
        #if DEBUG
        var canonicalDirectMountCount = 0
        var observationSummaries: [String] = []
        #endif
        for mount in mounts where Self.passesInitialMountFilters(path: mount.path) {
            #if DEBUG
            canonicalDirectMountCount += 1
            #endif
            let observation = makeCandidate(for: mount)
            observations.append(observation)
            switch observation {
            case let .candidate(candidate):
                verifiedCandidates.append(candidate)
                #if DEBUG
                observationSummaries.append("candidate@\(mount.path)")
                #endif
            case let .excluded(reason):
                #if DEBUG
                observationSummaries.append("excluded:\(String(describing: reason))@\(mount.path)")
                #endif
            case let .inconclusive(reason):
                inconclusivePaths.insert(mount.path)
                #if DEBUG
                observationSummaries.append("inconclusive:\(String(describing: reason))@\(mount.path)")
                #endif
            }
        }
        #if DEBUG
        recordInconclusiveReasons(["mount-records=\(mounts.count)", "canonical-direct-mount-paths=\(canonicalDirectMountCount)"] + observationSummaries)
        #endif
        if requireAllMountsConclusive {
            guard let result = Self.eligibleCandidates(from: observations) else { return nil }
            guard Self.duplicateIdentitiesAreConsistent(result) else {
                #if DEBUG
                recordInconclusiveReasons(["duplicate-candidate-identity-conflict"])
                #endif
                return nil
            }
            return MountedVolumePartitionedPass(candidates: result, inconclusiveMountPaths: [])
        }
        guard Self.duplicateIdentitiesAreConsistent(verifiedCandidates) else {
            #if DEBUG
            recordInconclusiveReasons(["duplicate-candidate-identity-conflict"])
            #endif
            return nil
        }
        return MountedVolumePartitionedPass(candidates: verifiedCandidates, inconclusiveMountPaths: inconclusivePaths)
    }

    #if DEBUG
    private func recordInconclusiveReasons(_ reasons: [String]) {
        diagnosticLock.lock()
        lastInconclusiveReasons = reasons
        diagnosticLock.unlock()
    }

    func diagnosticSummary() -> String {
        diagnosticLock.lock()
        defer { diagnosticLock.unlock() }
        return lastInconclusiveReasons.isEmpty ? "none" : lastInconclusiveReasons.sorted().joined(separator: ",")
    }
    #endif

    static func eligibleCandidates(
        from observations: [MountedVolumeCandidateObservation]
    ) -> [MountedVolumeCandidate]? {
        guard observations.allSatisfy({
            if case .inconclusive = $0 { return false }
            return true
        }) else { return nil }
        return observations.compactMap { observation in
            guard case let .candidate(candidate) = observation else { return nil }
            return candidate
        }
    }

    static func duplicateMountRecordsAreConsistent(_ mounts: [MountedFilesystemRecord]) -> Bool {
        var seen: [String: MountedFilesystemRecord] = [:]
        for mount in mounts {
            guard let prior = seen[mount.path] else {
                seen[mount.path] = mount
                continue
            }
            guard prior.source == mount.source,
                  prior.type == mount.type,
                  prior.filesystemID == mount.filesystemID,
                  prior.isRootFilesystem == mount.isRootFilesystem,
                  prior.isDontBrowse == mount.isDontBrowse else {
                return false
            }
        }
        return true
    }

    static func validatedMountRecord(at path: String, in mounts: [MountedFilesystemRecord]) -> MountedFilesystemRecord? {
        guard duplicateMountRecordsAreConsistent(mounts) else { return nil }
        return mounts.first { $0.path == path }
    }

    static func rootFilesystemID(in mounts: [MountedFilesystemRecord]) -> MountedFilesystemID? {
        guard duplicateMountRecordsAreConsistent(mounts),
              let rootMount = mounts.first(where: { $0.path == "/" }) else { return nil }
        return rootMount.filesystemID
    }

    static func finalMountObservation(
        initial: MountedFilesystemRecord,
        finalMounts: [MountedFilesystemRecord]
    ) -> MountedVolumeFinalMountObservation {
        guard duplicateMountRecordsAreConsistent(finalMounts) else {
            return .inconclusive(.finalMountTableInconsistent)
        }
        guard let finalRootFilesystemID = rootFilesystemID(in: finalMounts) else {
            return .inconclusive(.finalRootRecordUnavailable)
        }
        guard let finalMount = finalMounts.first(where: { $0.path == initial.path }) else {
            return .excluded(.finalPathAbsent)
        }
        guard finalMount.filesystemID == initial.filesystemID,
              finalMount.source == initial.source,
              finalMount.type == initial.type else {
            return .inconclusive(.finalMountIdentityChanged)
        }
        if finalMount.isRootFilesystem || finalMount.isDontBrowse ||
            finalMount.filesystemID == finalRootFilesystemID {
            return .excluded(.finalMountBecameIneligible)
        }
        return .matching(finalMount)
    }

    static func validatedNonRootMountRecord(
        at path: String,
        filesystemID: MountedFilesystemID,
        in mounts: [MountedFilesystemRecord]
    ) -> MountedFilesystemRecord? {
        guard let rootFilesystemID = rootFilesystemID(in: mounts),
              rootFilesystemID != filesystemID,
              let record = validatedMountRecord(at: path, in: mounts),
              record.filesystemID == filesystemID else { return nil }
        return record
    }

    static func candidateRootIdentityMatches(
        pinnedRoot: ReadOnlyDescriptorRoot,
        currentRoot: ReadOnlyDescriptorRoot
    ) -> Bool {
        pinnedRoot.metadata.identity == currentRoot.metadata.identity &&
            pinnedRoot.metadata.kind == currentRoot.metadata.kind &&
            pinnedRoot.metadata.filesystemDevice == currentRoot.metadata.filesystemDevice
    }

    static func duplicateIdentitiesAreConsistent(_ candidates: [MountedVolumeCandidate]) -> Bool {
        var seen: [MountedVolumeIdentity: MountedVolumeCandidate] = [:]
        // One mounted pathname cannot safely represent two competing identities.
        var identityByMountPath: [String: MountedVolumeIdentity] = [:]
        for candidate in candidates {
            if let priorIdentity = identityByMountPath[candidate.identity.mountPath],
               priorIdentity != candidate.identity {
                return false
            }
            identityByMountPath[candidate.identity.mountPath] = candidate.identity

            guard let prior = seen[candidate.identity] else {
                seen[candidate.identity] = candidate
                continue
            }
            guard prior.isBrowsable == candidate.isBrowsable,
                  prior.isLocal == candidate.isLocal,
                  prior.isRemovable == candidate.isRemovable,
                  prior.isEjectable == candidate.isEjectable,
                  prior.isReadOnly == candidate.isReadOnly,
                  prior.isEncrypted == candidate.isEncrypted,
                  prior.root.metadata.identity == candidate.root.metadata.identity,
                  prior.root.metadata.kind == candidate.root.metadata.kind,
                  prior.root.metadata.filesystemDevice == candidate.root.metadata.filesystemDevice else {
                return false
            }
        }
        return true
    }

    /// The initial pass only selects paths worth correlating. Mount eligibility
    /// flags and root-filesystem identity are decided from the final complete
    /// mount-table observation so stale initial flags cannot retire a generation.
    static func passesInitialMountFilters(path: String) -> Bool {
        isCanonicalDirectVolumePath(path)
    }

    static func isCanonicalDirectVolumePath(_ path: String) -> Bool {
        let prefix = "/Volumes/"
        guard path.hasPrefix(prefix) else { return false }
        let component = path.dropFirst(prefix.count)
        return !component.isEmpty &&
            !component.contains("/") &&
            component != "." &&
            component != ".." &&
            !component.contains("\0")
    }

    static func inventoryBufferIsComplete(returnedCount: Int, capacity: Int) -> Bool {
        returnedCount >= 0 && capacity > 0 && returnedCount < capacity
    }

    private func currentMounts() -> [MountedFilesystemRecord]? {
        let initialCount = getfsstat(nil, 0, MNT_NOWAIT)
        guard initialCount >= 0 else { return nil }
        var capacity = max(Int(initialCount) + 8, 8)

        // getfsstat fills only as many records as fit and does not report
        // truncation separately. A completely full buffer is therefore
        // ambiguous, even when the initial sizing call suggested it would fit.
        // Grow and retry; if the mount table keeps saturating the bounded
        // attempts, treat the inventory as unavailable rather than complete.
        for _ in 0..<4 {
            let byteCapacity = capacity.multipliedReportingOverflow(by: MemoryLayout<statfs>.stride)
            guard !byteCapacity.overflow, byteCapacity.partialValue <= Int(Int32.max) else {
                return nil
            }

            var values = Array(repeating: statfs(), count: capacity)
            let actual = values.withUnsafeMutableBufferPointer { buffer in
                getfsstat(buffer.baseAddress, Int32(byteCapacity.partialValue), MNT_NOWAIT)
            }
            guard actual >= 0, actual <= values.count else { return nil }

            guard Self.inventoryBufferIsComplete(returnedCount: Int(actual), capacity: values.count) else {
                let refreshedCount = getfsstat(nil, 0, MNT_NOWAIT)
                guard refreshedCount >= 0 else { return nil }
                let doubledCapacity = capacity.multipliedReportingOverflow(by: 2)
                guard !doubledCapacity.overflow else { return nil }
                capacity = max(doubledCapacity.partialValue, Int(refreshedCount) + 8)
                continue
            }

            return values.prefix(Int(actual)).map { value in
                MountedFilesystemRecord(
                    path: Self.stringFromFixedCString(value.f_mntonname),
                    source: Self.stringFromFixedCString(value.f_mntfromname),
                    type: Self.stringFromFixedCString(value.f_fstypename),
                    filesystemID: MountedFilesystemID(value.f_fsid),
                    isRootFilesystem: (value.f_flags & UInt32(truncatingIfNeeded: MNT_ROOTFS)) != 0,
                    isDontBrowse: (value.f_flags & UInt32(truncatingIfNeeded: MNT_DONTBROWSE)) != 0
                )
            }
        }
        return nil
    }

    private static func stringFromFixedCString<T>(_ value: T) -> String {
        withUnsafeBytes(of: value) { bytes in
            let characters = bytes.bindMemory(to: CChar.self)
            let end = characters.firstIndex(of: 0) ?? characters.endIndex
            return String(decoding: characters[..<end].map { UInt8(bitPattern: $0) }, as: UTF8.self)
        }
    }

    static func normalizedDiskArbitrationMountPath(_ url: URL?) -> String? {
        url?.standardizedFileURL.path
    }

    static func volumeUUIDsAreConsistent(
        diskArbitrationUUID: String?,
        foundationUUID: String?,
        descriptorUUID: String?
    ) -> Bool {
        if let diskArbitrationUUID, descriptorUUID != diskArbitrationUUID {
            return false
        }
        if let foundationUUID, descriptorUUID != foundationUUID {
            return false
        }
        return true
    }

    private func makeCandidate(for mount: MountedFilesystemRecord) -> MountedVolumeCandidateObservation {
        let url = URL(fileURLWithPath: mount.path, isDirectory: true)
        guard let resources = try? url.resourceValues(forKeys: [
            .volumeIdentifierKey, .volumeUUIDStringKey, .volumeIsBrowsableKey,
            .volumeIsLocalKey, .volumeIsRemovableKey, .volumeIsEjectableKey,
            .volumeIsReadOnlyKey, .volumeIsEncryptedKey
        ]) else { return .inconclusive(.foundationMetadataUnavailable) }
        // An initial `false` is not yet a stable exclusion: browsability can
        // change while the listed mount is being correlated. Require the
        // property to be available, then decide eligibility from the final
        // Foundation observation after mount-table and identity revalidation.
        guard resources.volumeIsBrowsable != nil else {
            return .inconclusive(.browsabilityUnknown)
        }

        let root: ReadOnlyDescriptorRoot
        do {
            root = try ReadOnlyDescriptorRoot.openRoot(at: mount.path)
        } catch let error as ReadOnlyDescriptorResolverError {
            if case let .openRootFailed(code) = error {
                // Permission denial is not proof that a listed mount is absent
                // or permanently ineligible. TCC/ACL/process-context changes
                // can make a previously admitted root temporarily unavailable;
                // preserve the last validated generation on every open failure.
                return .inconclusive(.initialRootUnavailable(code))
            }
            return .inconclusive(.initialRootRevalidationFailed)
        } catch {
            return .inconclusive(.initialRootRevalidationFailed)
        }
        guard root.matchesMountedFilesystem(
            first: mount.filesystemID.first,
            second: mount.filesystemID.second,
            mountPath: mount.path,
            source: mount.source,
            filesystemType: mount.type
        ) else { return .inconclusive(.initialMountIdentityMismatch) }

        let disk = DADiskCreateFromVolumePath(kCFAllocatorDefault, diskSession, url as CFURL)
        guard let disk, let description = DADiskCopyDescription(disk) else {
            return .inconclusive(.diskArbitrationDescriptionUnavailable)
        }
        let values = description as NSDictionary
        let daPath = Self.normalizedDiskArbitrationMountPath(
            values[kDADiskDescriptionVolumePathKey as String] as? URL
        )
        guard daPath == mount.path else { return .inconclusive(.diskArbitrationPathMismatch) }

        let daVolumeUUID = Self.uuidString(values[kDADiskDescriptionVolumeUUIDKey as String])
        let foundationVolumeUUID = resources.volumeUUIDString?.lowercased()
        let descriptorVolumeUUID = root.volumeUUID()
        guard Self.volumeUUIDsAreConsistent(
            diskArbitrationUUID: daVolumeUUID,
            foundationUUID: foundationVolumeUUID,
            descriptorUUID: descriptorVolumeUUID
        ) else { return .inconclusive(.initialUUIDMismatch) }

        let identity = MountedVolumeIdentity(
            volumeUUID: daVolumeUUID ?? foundationVolumeUUID ?? descriptorVolumeUUID,
            foundationIdentifier: Self.stableFoundationIdentifier(resources.volumeIdentifier),
            mediaUUID: Self.uuidString(values[kDADiskDescriptionMediaUUIDKey as String]),
            bsdName: values[kDADiskDescriptionMediaBSDNameKey as String] as? String,
            filesystemType: mount.type,
            filesystemSourceFingerprint: SHA256.hash(data: Data(mount.source.utf8)).map { String(format: "%02x", $0) }.joined(),
            filesystemID: "\(mount.filesystemID.first):\(mount.filesystemID.second)",
            mountPath: mount.path
        )
        // A stable mount path without a volume UUID (e.g., SMB/Time Machine or
        // FAT/exFAT without a UUID) is never admitted, but since Foundation,
        // Disk Arbitration, and the pinned descriptor all succeeded cleanly,
        // exclude this mount rather than failing the entire inventory.
        guard identity.recognitionKey != nil else { return .excluded(.missingVolumeUUID) }

        guard let finalMounts = currentMounts() else {
            return .inconclusive(.finalMountInventoryUnavailable)
        }
        // A newer complete mount table can positively confirm disappearance
        // or ineligibility, but a replacement at the same path is inconclusive.
        let finalMount: MountedFilesystemRecord
        switch Self.finalMountObservation(initial: mount, finalMounts: finalMounts) {
        case let .matching(record):
            finalMount = record
        case let .excluded(reason):
            return .excluded(reason)
        case let .inconclusive(reason):
            return .inconclusive(reason)
        }

        guard let currentRoot = try? ReadOnlyDescriptorRoot.openRoot(at: mount.path) else {
            return .inconclusive(.currentRootDescriptorUnavailable)
        }
        guard Self.candidateRootIdentityMatches(pinnedRoot: root, currentRoot: currentRoot),
              currentRoot.matchesMountedFilesystem(
                first: finalMount.filesystemID.first,
                second: finalMount.filesystemID.second,
                mountPath: finalMount.path,
                source: finalMount.source,
                filesystemType: finalMount.type
              ) else { return .inconclusive(.currentRootIdentityMismatch) }

        let finalURL = URL(fileURLWithPath: finalMount.path, isDirectory: true)
        guard let finalResources = try? finalURL.resourceValues(forKeys: [
            .volumeIdentifierKey, .volumeUUIDStringKey, .volumeIsBrowsableKey,
            .volumeIsLocalKey, .volumeIsRemovableKey, .volumeIsEjectableKey,
            .volumeIsReadOnlyKey, .volumeIsEncryptedKey
        ]) else { return .inconclusive(.finalFoundationMetadataUnavailable) }
        guard let finalIsBrowsable = finalResources.volumeIsBrowsable else {
            return .inconclusive(.browsabilityUnknown)
        }

        let finalDisk = DADiskCreateFromVolumePath(kCFAllocatorDefault, diskSession, finalURL as CFURL)
        guard let finalDisk, let finalDescription = DADiskCopyDescription(finalDisk) else {
            return .inconclusive(.finalDiskArbitrationDescriptionUnavailable)
        }
        let finalValues = finalDescription as NSDictionary
        let finalDAPath = Self.normalizedDiskArbitrationMountPath(
            finalValues[kDADiskDescriptionVolumePathKey as String] as? URL
        )
        guard finalDAPath == finalMount.path else { return .inconclusive(.finalDiskArbitrationPathMismatch) }

        let finalDAVolumeUUID = Self.uuidString(finalValues[kDADiskDescriptionVolumeUUIDKey as String])
        let finalFoundationVolumeUUID = finalResources.volumeUUIDString?.lowercased()
        let currentDescriptorVolumeUUID = currentRoot.volumeUUID()
        let finalFoundationIdentifier = Self.stableFoundationIdentifier(finalResources.volumeIdentifier)
        let finalMediaUUID = Self.uuidString(finalValues[kDADiskDescriptionMediaUUIDKey as String])
        let finalBSDName = finalValues[kDADiskDescriptionMediaBSDNameKey as String] as? String
        guard currentDescriptorVolumeUUID == descriptorVolumeUUID,
              Self.volumeUUIDsAreConsistent(
                diskArbitrationUUID: finalDAVolumeUUID,
                foundationUUID: finalFoundationVolumeUUID,
                descriptorUUID: currentDescriptorVolumeUUID
              ) else {
            return .inconclusive(.finalIdentityMismatch)
        }

        // Foundation and Disk Arbitration are path-based observations. Reopen
        // once more after both observations and retain only a descriptor that
        // still names the same mounted root and UUID.
        guard let verifiedRoot = try? ReadOnlyDescriptorRoot.openRoot(at: finalMount.path) else {
            return .inconclusive(.finalRootDescriptorUnavailable)
        }
        guard Self.candidateRootIdentityMatches(pinnedRoot: currentRoot, currentRoot: verifiedRoot),
              verifiedRoot.matchesMountedFilesystem(
                first: finalMount.filesystemID.first,
                second: finalMount.filesystemID.second,
                mountPath: finalMount.path,
                source: finalMount.source,
                filesystemType: finalMount.type
              ),
              verifiedRoot.volumeUUID() == currentDescriptorVolumeUUID else {
            return .inconclusive(.finalRootDescriptorRevalidationFailed)
        }

        // A non-browsable Foundation value is an exclusion only after the
        // path-based Foundation and Disk Arbitration observations have both
        // been correlated to a final descriptor for the same mounted root.
        guard finalIsBrowsable else { return .excluded(.finallyNonBrowsable) }

        let finalIsNetwork = (finalValues[kDADiskDescriptionVolumeNetworkKey as String] as? NSNumber)?.boolValue
            ?? finalResources.volumeIsLocal.map { !$0 }
        let finalIdentity = MountedVolumeIdentity(
            volumeUUID: finalDAVolumeUUID ?? finalFoundationVolumeUUID ?? currentDescriptorVolumeUUID,
            foundationIdentifier: finalFoundationIdentifier,
            mediaUUID: finalMediaUUID,
            bsdName: finalBSDName,
            filesystemType: finalMount.type,
            filesystemSourceFingerprint: SHA256.hash(data: Data(finalMount.source.utf8)).map { String(format: "%02x", $0) }.joined(),
            filesystemID: "\(finalMount.filesystemID.first):\(finalMount.filesystemID.second)",
            mountPath: finalMount.path
        )
        guard identity.recognizesSameMountedVolume(as: finalIdentity) else {
            return .inconclusive(.finalIdentityMismatch)
        }
        guard finalIdentity.recognitionKey != nil else { return .inconclusive(.finalIdentityUnavailable) }

        return .candidate(MountedVolumeCandidate(
            identity: finalIdentity,
            isBrowsable: finalIsBrowsable && !finalMount.isDontBrowse && !finalMount.isRootFilesystem,
            isLocal: finalIsNetwork.map { !$0 },
            isRemovable: finalResources.volumeIsRemovable,
            isEjectable: finalResources.volumeIsEjectable,
            isReadOnly: finalResources.volumeIsReadOnly,
            isEncrypted: finalResources.volumeIsEncrypted,
            root: verifiedRoot
        ))
    }

    static func uuidString(_ value: Any?) -> String? {
        guard let value else { return nil }
        if let uuid = value as? UUID { return uuid.uuidString.lowercased() }
        if let uuid = value as? NSUUID { return uuid.uuidString.lowercased() }
        if let str = value as? String, UUID(uuidString: str) != nil {
            return str.lowercased()
        }
        let cfValue = value as AnyObject
        if CFGetTypeID(cfValue) == CFUUIDGetTypeID() {
            let cfUUID = unsafeDowncast(cfValue, to: CFUUID.self)
            if let str = CFUUIDCreateString(kCFAllocatorDefault, cfUUID) as String? {
                return str.lowercased()
            }
        }
        return nil
    }

    private static func stableFoundationIdentifier(_ value: Any?) -> String? {
        guard let value else { return nil }
        if let uuid = value as? UUID { return "uuid:\(uuid.uuidString.lowercased())" }
        if let uuid = value as? NSUUID { return "uuid:\(uuid.uuidString.lowercased())" }
        if let string = value as? String, !string.isEmpty { return "string:\(string)" }
        if let data = value as? Data, !data.isEmpty { return "data:\(data.base64EncodedString())" }
        if let number = value as? NSNumber { return "number:\(number.stringValue)" }
        return nil
    }
}

enum MountedVolumeEvent: Sendable, Equatable {
    case appeared
    case disappeared(volumeUUID: String?, bsdName: String?, mountPath: String?)
    case descriptionChanged
    case refreshRequested(notifyOperationService: Bool)
}

/// Converts Disk Arbitration hints into immediate safe retirement (for a
/// matching disappearance) followed by mandatory fresh inventory reconciliation.
actor MountedVolumeEventRouter {
    let registry: MountedVolumeRegistry
    let operationBridge: OperationRootLifecycleBridge
    let onRetirement: @Sendable ([RootLaneRetirement]) async -> Void
    let scheduleRefresh: @Sendable (Bool) async -> Bool

    private var eventTail: Task<Bool, Never>?
    private var pendingEventCount = 0

    init(
        registry: MountedVolumeRegistry,
        operationBridge: OperationRootLifecycleBridge,
        onRetirement: @escaping @Sendable ([RootLaneRetirement]) async -> Void = { _ in },
        scheduleRefresh: @escaping @Sendable (Bool) async -> Bool
    ) {
        self.registry = registry
        self.operationBridge = operationBridge
        self.onRetirement = onRetirement
        self.scheduleRefresh = scheduleRefresh
    }

    /// Serializes the complete retirement → notification → inventory → resume
    /// sequence. Disk Arbitration invokes callbacks on a serial queue, but the
    /// service forwards them through independent Tasks; without this chain,
    /// actor/async suspension points could let a later event resume work while
    /// an earlier disappearance is still notifying the operation service.
    func handle(_ event: MountedVolumeEvent) async {
        _ = await enqueue(event)
    }

    /// Routes explicit UI/service refreshes through the same ordering boundary
    /// as Disk Arbitration callbacks so they cannot resume work ahead of a
    /// pending disappearance notification.
    func refreshInventory(notifyOperationService: Bool = true) async -> Bool {
        await enqueue(.refreshRequested(notifyOperationService: notifyOperationService))
    }

    /// Internal deterministic-test visibility; this is the number of callback
    /// and explicit-refresh events accepted but not yet fully reconciled.
    func queuedEventCount() -> Int {
        pendingEventCount
    }

    private func enqueue(_ event: MountedVolumeEvent) async -> Bool {
        pendingEventCount += 1
        let previous = eventTail
        let task = Task { [self] in
            _ = await previous?.value
            let succeeded = await process(event)
            pendingEventCount -= 1
            return succeeded
        }
        eventTail = task
        return await task.value
    }

    private func process(_ event: MountedVolumeEvent) async -> Bool {
        switch event {
        case let .disappeared(volumeUUID, bsdName, mountPath):
            let retiredGenerations = registry.noteDisappearance(
                volumeUUID: volumeUUID,
                bsdName: bsdName,
                mountPath: mountPath
            )
            let retirements = await operationBridge.retireMountedGenerations(retiredGenerations)
            await onRetirement(retirements)
            return await scheduleRefresh(true)
        case .appeared, .descriptionChanged:
            return await scheduleRefresh(true)
        case let .refreshRequested(notifyOperationService):
            return await scheduleRefresh(notifyOperationService)
        }
    }
}

/// Disk Arbitration callbacks are hints only. The owner must follow every
/// event with a fresh MountedVolumeInventory pass before changing registry state.
///
/// This is an app-lifetime observer: MountedVolumeService retains the monitor,
/// and ShermanStApp retains that service. The session stays scheduled on the
/// private serial queue until process exit; it is not a polling loop or a
/// separate process. If service lifetime ever becomes shorter than the app,
/// teardown must unregister all three callbacks, unschedule the session with a
/// nil dispatch queue, drain any in-flight callback work, then release context
/// and session ownership in that order.
final class DiskArbitrationVolumeMonitor {
    private let session: DASession
    private let queue = DispatchQueue(label: "com.shermanst.volume-monitor")
    private let onEvent: (MountedVolumeEvent) -> Void

    init?(onEvent: @escaping (MountedVolumeEvent) -> Void) {
        guard let session = DASessionCreate(kCFAllocatorDefault) else { return nil }
        self.session = session
        self.onEvent = onEvent

        let context = Unmanaged.passUnretained(self).toOpaque()
        DARegisterDiskAppearedCallback(session, nil, { _, rawContext in
            guard let rawContext else { return }
            let monitor = Unmanaged<DiskArbitrationVolumeMonitor>.fromOpaque(rawContext).takeUnretainedValue()
            monitor.onEvent(.appeared)
        }, context)
        DARegisterDiskDisappearedCallback(session, nil, { disk, rawContext in
            guard let rawContext else { return }
            let monitor = Unmanaged<DiskArbitrationVolumeMonitor>.fromOpaque(rawContext).takeUnretainedValue()
            let description = DADiskCopyDescription(disk) as NSDictionary?
            let volumeUUID = MountedVolumeInventory.uuidString(description?[kDADiskDescriptionVolumeUUIDKey as String])
            let bsdName = DADiskGetBSDName(disk).map { String(cString: $0) }
            let path = MountedVolumeInventory.normalizedDiskArbitrationMountPath(
                description?[kDADiskDescriptionVolumePathKey as String] as? URL
            )
            monitor.onEvent(.disappeared(volumeUUID: volumeUUID, bsdName: bsdName, mountPath: path))
        }, context)
        DARegisterDiskDescriptionChangedCallback(session, nil, nil, { _, _, rawContext in
            guard let rawContext else { return }
            let monitor = Unmanaged<DiskArbitrationVolumeMonitor>.fromOpaque(rawContext).takeUnretainedValue()
            monitor.onEvent(.descriptionChanged)
        }, context)
        DASessionSetDispatchQueue(session, queue)
    }
}

/// Serializes inventory refreshes, coalesces overlapping schedule requests,
/// and delivers every waiting completion the result of the final pass in that burst.
final class MountedVolumeRefreshCoordinator: @unchecked Sendable {
    private let queue: DispatchQueue
    private let delay: DispatchTimeInterval
    private let performInventory: @Sendable () -> Bool
    private let lock = NSLock()
    private var isRunning = false
    private var refreshRequested = false
    private var completions: [@Sendable (Bool) -> Void] = []

    init(
        delay: DispatchTimeInterval = .milliseconds(100),
        queueLabel: String = "com.shermanst.volume-inventory",
        performInventory: @escaping @Sendable () -> Bool
    ) {
        self.delay = delay
        self.queue = DispatchQueue(label: queueLabel)
        self.performInventory = performInventory
    }

    func schedule(completion: (@Sendable (Bool) -> Void)? = nil) {
        lock.lock()
        if let completion { completions.append(completion) }
        refreshRequested = true
        guard !isRunning else {
            lock.unlock()
            return
        }
        isRunning = true
        lock.unlock()

        queue.asyncAfter(deadline: .now() + delay) { [self] in
            var latestInventorySucceeded = false
            while true {
                lock.lock()
                refreshRequested = false
                lock.unlock()

                latestInventorySucceeded = performInventory()

                lock.lock()
                if refreshRequested {
                    lock.unlock()
                    continue
                }
                isRunning = false
                let pendingCompletions = completions
                completions.removeAll()
                lock.unlock()
                pendingCompletions.forEach { $0(latestInventorySucceeded) }
                return
            }
        }
    }
}

/// Serializes monitor callbacks and explicit inventory requests in the order
/// they are synchronously enqueued by their callers. Each operation is awaited
/// to completion before the next is admitted, preserving retirement-before-refresh
/// ordering; consequently a Disk Arbitration callback burst is not coalesced by
/// the refresh coordinator, which only coalesces overlapping direct requests.
final class MountedVolumeLifecycleTaskQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var tail: Task<Bool, Never>?

    func enqueue(_ operation: @escaping @Sendable () async -> Bool) -> Task<Bool, Never> {
        lock.lock()
        defer { lock.unlock() }
        let previous = tail
        let task = Task {
            _ = await previous?.value
            return await operation()
        }
        tail = task
        return task
    }
}

/// Owns the live process-local inventory and monitor. The service is deliberately
/// not exposed to the UI or remote request ingress in this milestone.
final class MountedVolumeService: @unchecked Sendable {
    let registry: MountedVolumeRegistry
    private let inventory: MountedVolumeInventory
    private var refreshCoordinator: MountedVolumeRefreshCoordinator?
    private let refreshLock = NSLock()
    private let lifecycleTaskQueue = MountedVolumeLifecycleTaskQueue()
    private var started = false
    private var monitor: DiskArbitrationVolumeMonitor?
    private var homeRootContext: ValidatedOperationRoot?
    private var rootRetirementHandler: (@Sendable ([RootLaneRetirement]) async -> Void)?
    private var mountedGenerationRetirementHandler: (@Sendable (Set<UUID>) async -> Void)?
    private var rootInventorySuccessHandler: (@Sendable () async -> Void)?
    private let operationBridge: OperationRootLifecycleBridge
    private lazy var eventRouter = MountedVolumeEventRouter(
        registry: registry,
        operationBridge: operationBridge,
        onRetirement: { [weak self] retirements in
            await self?.notifyRootRetirements(retirements)
        }
    ) { [weak self] notifyOperationService in
        guard let self else { return false }
        return await self.performRefreshInventory(notifyOperationService: notifyOperationService)
    }

    init?(authority: CanonicalCommitAuthority) {
        guard let inventory = MountedVolumeInventory() else { return nil }
        self.inventory = inventory
        self.registry = MountedVolumeRegistry(authority: authority)
        self.operationBridge = OperationRootLifecycleBridge(authority: authority)
        self.refreshCoordinator = MountedVolumeRefreshCoordinator { [weak self] in
            guard let self else { return false }
            let stagedRevision = self.registry.currentRevision()
            let pass = self.inventory.partitionedCandidates()
            if self.registry.reconcile(pass: pass, expectedRevision: stagedRevision) {
                return true
            }
            guard pass != nil else { return false }
            let currentRevision = self.registry.currentRevision()
            guard currentRevision != stagedRevision else { return false }
            let rebuiltPass = self.inventory.partitionedCandidates()
            return self.registry.reconcile(pass: rebuiltPass, expectedRevision: currentRevision)
        }
    }

    /// Appends monitor callbacks and explicit refresh requests to one
    /// service-owned task chain. The Disk Arbitration monitor invokes its
    /// callback on a serial queue, so this synchronous enqueue preserves that
    /// delivery order before any task hops to the actor executor.
    private func enqueueLifecycleEvent(_ event: MountedVolumeEvent) -> Task<Bool, Never> {
        lifecycleTaskQueue.enqueue { [weak self] in
            guard let self else { return false }
            if case let .refreshRequested(notifyOperationService) = event {
                return await self.eventRouter.refreshInventory(notifyOperationService: notifyOperationService)
            }
            await self.eventRouter.handle(event)
            return true
        }
    }

    @discardableResult
    func start() -> Bool {
        refreshLock.lock()
        guard !started else {
            let isMonitoring = monitor != nil
            refreshLock.unlock()
            return isMonitoring
        }
        started = true
        refreshLock.unlock()

        guard let monitor = DiskArbitrationVolumeMonitor(
            onEvent: { [weak self] event in
                guard let self else { return }
                _ = self.enqueueLifecycleEvent(event)
            }
        ) else {
            refreshLock.lock()
            started = false
            refreshLock.unlock()
            // Inventory remains independently usable, but callers must not
            // mistake this state for an active Disk Arbitration monitor.
            Task { [weak self] in await self?.initializeRootLifecycle() }
            return false
        }
        refreshLock.lock()
        self.monitor = monitor
        refreshLock.unlock()
        Task { [weak self] in await self?.initializeRootLifecycle() }
        return true
    }

    #if DEBUG
    func inventoryDiagnosticSummary() -> String {
        inventory.diagnosticSummary()
    }
    #endif

    func activeSnapshots() -> [MountedVolumeSnapshot] {
        registry.activeSnapshots()
    }

    func revalidateGeneration(_ generation: UUID) async -> Bool {
        await prepareOperationRoot(for: generation) != nil
    }

    func registerHomeRoot(_ root: ValidatedOperationRoot) async -> Bool {
        guard await operationBridge.registerHomeRoot(root) else { return false }
        retainHomeRoot(root)
        return true
    }

    private func retainHomeRoot(_ root: ValidatedOperationRoot) {
        refreshLock.lock()
        homeRootContext = root
        refreshLock.unlock()
    }

    private func initializeRootLifecycle() async {
        if let homeRoot = try? HomeRootResolver().resolve() {
            _ = await registerHomeRoot(homeRoot)
        }
        _ = await refreshInventory()
    }

    func setRootRetirementHandler(
        _ handler: (@Sendable ([RootLaneRetirement]) async -> Void)?
    ) {
        refreshLock.lock()
        rootRetirementHandler = handler
        refreshLock.unlock()
    }

    private func currentRootRetirementHandler() -> (@Sendable ([RootLaneRetirement]) async -> Void)? {
        refreshLock.lock()
        defer { refreshLock.unlock() }
        return rootRetirementHandler
    }

    private func notifyRootRetirements(_ retirements: [RootLaneRetirement]) async {
        guard !retirements.isEmpty else { return }
        if let handler = currentRootRetirementHandler() {
            await handler(retirements)
        }
        let generations = Set(retirements.compactMap { retirement -> UUID? in
            guard case let .mountedVolume(generation) = retirement.root else { return nil }
            return generation
        })
        if !generations.isEmpty {
            await currentMountedGenerationRetirementHandler()?(generations)
        }
    }

    func setMountedGenerationRetirementHandler(
        _ handler: (@Sendable (Set<UUID>) async -> Void)?
    ) {
        refreshLock.lock()
        mountedGenerationRetirementHandler = handler
        refreshLock.unlock()
    }

    private func currentMountedGenerationRetirementHandler() -> (@Sendable (Set<UUID>) async -> Void)? {
        refreshLock.lock()
        defer { refreshLock.unlock() }
        return mountedGenerationRetirementHandler
    }

    func setRootInventorySuccessHandler(_ handler: (@Sendable () async -> Void)?) {
        refreshLock.lock()
        rootInventorySuccessHandler = handler
        refreshLock.unlock()
    }

    private func currentRootInventorySuccessHandler() -> (@Sendable () async -> Void)? {
        refreshLock.lock()
        defer { refreshLock.unlock() }
        return rootInventorySuccessHandler
    }

    private func notifyRootInventorySucceeded() async {
        await currentRootInventorySuccessHandler()?()
    }

    func connectOperationService(_ service: LocalOperationService) {
        setRootRetirementHandler { [weak service] retirements in
            await service?.handleRootRetirements(retirements)
        }
        setRootInventorySuccessHandler { [weak service] in
            await service?.resumePendingOperations()
        }
    }

    private func retainedHomeRoot() -> ValidatedOperationRoot? {
        refreshLock.lock()
        defer { refreshLock.unlock() }
        return homeRootContext
    }

    func prepareHomeOperationRoot() async -> ValidatedOperationRoot? {
        guard let root = retainedHomeRoot(),
              await isPreparedOperationRootCurrent(root) else { return nil }
        return root
    }

    /// Resolves only the stable, locally defined root identifiers accepted by
    /// the app resolver. Remote callers cannot supply a filesystem path here.
    func prepareOperationRoot(identifier: String) async -> ValidatedOperationRoot? {
        if identifier == "home" {
            return await prepareHomeOperationRoot()
        }
        let prefix = "mounted-volume:"
        guard identifier.hasPrefix(prefix) else { return nil }
        let rawGeneration = String(identifier.dropFirst(prefix.count))
        guard let generation = UUID(uuidString: rawGeneration),
              generation.uuidString.lowercased() == rawGeneration else { return nil }
        return await prepareOperationRoot(for: generation)
    }

    func commitToken(for root: ValidatedOperationRoot) async -> CommitRootToken? {
        await operationBridge.commitToken(for: root)
    }

    func isPreparedOperationRootCurrent(_ root: ValidatedOperationRoot) async -> Bool {
        guard root.identity.isValid,
              root.descriptorRoot.metadata.identity == root.identity,
              let opened = try? root.descriptorRoot.openRootDirectory() else { return false }
        withExtendedLifetime(opened) {}

        switch root.key {
        case let .home(identity):
            guard identity == root.identity,
                  root.descriptorRoot.isOwnedByCurrentUser(),
                  let currentHome = try? HomeRootResolver().resolve(),
                  currentHome.identity == identity else { return false }
        case let .mountedVolume(generation):
            guard await refreshInventory(notifyOperationService: false),
                  registry.snapshot(for: generation)?.lifecycle == .active,
                  registry.root(for: generation) === root.descriptorRoot else { return false }
        }
        return await operationBridge.laneSnapshot(for: root.key)?.state == .active
    }

    func makeLocalOperationService(
        workHandler: LocalOperationService.WorkHandler? = nil,
        approvalCenterModel: LocalApprovalCenterModel? = nil
    ) -> LocalOperationService {
        let service = LocalOperationService(
            rootBridge: operationBridge,
            rootValidator: { [weak self] root in
                guard let self else { return false }
                return await self.isPreparedOperationRootCurrent(root)
            },
            workHandler: workHandler,
            approvalCenterModel: approvalCenterModel
        )
        connectOperationService(service)
        return service
    }

    func operationLaneSnapshot(for key: OperationRootKey) async -> RootOperationLaneSnapshot? {
        await operationBridge.laneSnapshot(for: key)
    }

    func prepareOperationRoot(for generation: UUID) async -> ValidatedOperationRoot? {
        // Preparing a browser/operation context is validation only. It must
        // reconcile retirement and descriptor state without independently
        // resuming unrelated queued work as a side effect of the check.
        guard await refreshInventory(notifyOperationService: false),
              let snapshot = registry.snapshot(for: generation),
              snapshot.lifecycle == .active,
              let root = registry.root(for: generation) else {
            return nil
        }
        return await operationBridge.prepareMountedRoot(snapshot: snapshot, descriptorRoot: root)
    }

    func refreshInventory() async -> Bool {
        await enqueueLifecycleEvent(.refreshRequested(notifyOperationService: true)).value
    }

    func refreshInventory(notifyOperationService: Bool) async -> Bool {
        await enqueueLifecycleEvent(.refreshRequested(notifyOperationService: notifyOperationService)).value
    }

    private func performRefreshInventory(notifyOperationService: Bool) async -> Bool {
        let succeeded = await withCheckedContinuation { continuation in
            scheduleRefresh { succeeded in continuation.resume(returning: succeeded) }
        }
        let retirements = await synchronizeOperationLanes(inventorySucceeded: succeeded)
        await notifyRootRetirements(retirements)
        if succeeded && notifyOperationService { await notifyRootInventorySucceeded() }
        return succeeded
    }

    func enumerateSnapshot(for generation: UUID) async throws -> MountedVolumeEnumerationSnapshot {
        guard let initial = registry.snapshot(for: generation), initial.lifecycle == .active,
              let root = registry.root(for: generation) else {
            throw MountedVolumeEnumerationError.generationUnavailable
        }
        let snapshot = try MountedVolumeDirectoryEnumerator().enumerate(
            root: root,
            identity: initial.identity,
            generation: generation,
            isGenerationActive: { [registry] in registry.isActive(generation: generation, identity: initial.identity) }
        )
        guard let current = registry.snapshot(for: generation),
              current.lifecycle == .active,
              current.identity.recognizesSameMountedVolume(as: initial.identity) else {
            throw MountedVolumeEnumerationError.generationRetired
        }

        // Rebuild from a fresh, event-router-serialized inventory at the end
        // of the traversal. A stale or replaced mount cannot produce a complete
        // snapshot, and the final success notification cannot overtake a pending
        // disappearance retirement.
        // This is a final validation pass for the metadata snapshot, not a
        // user-requested lifecycle refresh; do not resume unrelated queued work.
        guard await refreshInventory(notifyOperationService: false) else {
            throw MountedVolumeEnumerationError.inventoryUnavailable
        }
        guard let final = registry.snapshot(for: generation),
              final.lifecycle == .active,
              final.identity.recognizesSameMountedVolume(as: initial.identity) else {
            throw MountedVolumeEnumerationError.generationRetired
        }
        return snapshot
    }

    private func synchronizeOperationLanes(inventorySucceeded: Bool) async -> [RootLaneRetirement] {
        let snapshots = registry.allSnapshots()
        let descriptorBackedGenerations = Set(
            registry.activeSnapshots().compactMap { snapshot in
                registry.root(for: snapshot.generation) == nil ? nil : snapshot.generation
            }
        )
        return await operationBridge.synchronizeMountedRoots(
            snapshots,
            descriptorBackedGenerations: descriptorBackedGenerations,
            inventorySucceeded: inventorySucceeded
        )
    }

    private func scheduleRefresh(completion: (@Sendable (Bool) -> Void)? = nil) {
        guard let refreshCoordinator else {
            completion?(false)
            return
        }
        refreshCoordinator.schedule(completion: completion)
    }
}
