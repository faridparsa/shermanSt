import Foundation
import Observation
import ShermanStCore

/// Narrow dependency boundary so browser behavior can be verified with inert
/// synthetic volumes without consulting or changing the host mount table.
protocol MountedVolumeBrowserServicing: Sendable {
    func refreshInventory(notifyOperationService: Bool) async -> Bool
    func activeSnapshots() -> [MountedVolumeSnapshot]
    func revalidateGeneration(_ generation: UUID) async -> Bool
    func enumerateSnapshot(for generation: UUID) async throws -> MountedVolumeEnumerationSnapshot
}

extension MountedVolumeService: MountedVolumeBrowserServicing {}

@MainActor
protocol MountedVolumeApprovalRequesting {
    func requestPermanentDeletionApproval(for manifest: DeletionTargetManifest) async -> ApprovalChallenge?
    func invalidateRequest(requestID: String) async
}

extension LocalApprovalCenterModel: MountedVolumeApprovalRequesting {}

/// Local-only model for browsing mounted-volume metadata and requesting an
/// exact approval challenge. It has no filesystem mutation API.
@MainActor
@Observable
final class MountedVolumeBrowserModel {
    private let service: any MountedVolumeBrowserServicing
    private let approvalCenterModel: any MountedVolumeApprovalRequesting

    private(set) var volumes: [MountedVolumeSnapshot] = []
    private(set) var selectedGeneration: UUID?
    private(set) var snapshot: MountedVolumeEnumerationSnapshot?
    private(set) var isRefreshing = false
    private(set) var isScanning = false
    private(set) var isRequestingApproval = false
    private(set) var statusMessage: String?
    private(set) var selectedPaths: Set<[String]> = []
    private var pendingApprovalRequestID: String?
    private var pendingApprovalGeneration: UUID?

    init(service: any MountedVolumeBrowserServicing, approvalCenterModel: any MountedVolumeApprovalRequesting) {
        self.service = service
        self.approvalCenterModel = approvalCenterModel
    }

    func refreshVolumes() async {
        guard !isRefreshing, !isScanning, !isRequestingApproval else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        let inventorySucceeded = await service.refreshInventory(notifyOperationService: true)
        volumes = service.activeSnapshots()
        guard inventorySucceeded else {
            statusMessage = "Mount inventory refresh is unavailable. Previously validated volumes are retained, but cannot be treated as freshly validated."
            return
        }
        var invalidatedApproval = false
        if let requestID = pendingApprovalRequestID,
           let generation = pendingApprovalGeneration,
           !volumes.contains(where: { $0.generation == generation }) {
            await approvalCenterModel.invalidateRequest(requestID: requestID)
            pendingApprovalRequestID = nil
            pendingApprovalGeneration = nil
            invalidatedApproval = true
        }
        if let selectedGeneration,
           !volumes.contains(where: { $0.generation == selectedGeneration }) {
            self.selectedGeneration = nil
            snapshot = nil
            selectedPaths.removeAll()
            statusMessage = invalidatedApproval
                ? "The selected mount generation is no longer active; its pending approval request was invalidated. Rescan after refreshing inventory."
                : "The selected mount generation is no longer active. Rescan after refreshing inventory."
        } else if invalidatedApproval {
            statusMessage = "A pending approval request was invalidated because its mounted generation is no longer active. No operation was executed."
        } else if volumes.isEmpty {
            statusMessage = "No eligible direct-child mounted volumes are currently available under /Volumes."
        } else if statusMessage?.hasPrefix("Mount inventory refresh is unavailable.") == true ||
                    statusMessage == "No eligible direct-child mounted volumes are currently available under /Volumes." {
            statusMessage = nil
        }
    }

    func mountedGenerationsRetired(_ generations: Set<UUID>) async {
        guard !generations.isEmpty else { return }
        volumes = service.activeSnapshots()

        var invalidatedApproval = false
        if let requestID = pendingApprovalRequestID,
           let generation = pendingApprovalGeneration,
           generations.contains(generation) {
            await approvalCenterModel.invalidateRequest(requestID: requestID)
            pendingApprovalRequestID = nil
            pendingApprovalGeneration = nil
            invalidatedApproval = true
        }

        let selectedGenerationRetired = selectedGeneration.map(generations.contains) ?? false
        if selectedGenerationRetired {
            selectedGeneration = nil
            snapshot = nil
            selectedPaths.removeAll()
        }

        if invalidatedApproval {
            statusMessage = "A mounted generation retired. Its pending approval request was invalidated; no operation was executed."
        } else if selectedGenerationRetired {
            statusMessage = "The selected mounted generation retired. Its snapshot and selection were cleared."
        }
    }

    func selectVolume(_ volume: MountedVolumeSnapshot) {
        guard !isRequestingApproval, !isScanning, !isRefreshing else { return }
        selectedGeneration = volume.generation
        snapshot = nil
        selectedPaths.removeAll()
        statusMessage = "Selected \(volume.identity.mountPath). Metadata is not scanned until you choose Scan metadata."
    }

    func scanSelectedVolume() async {
        guard let generation = selectedGeneration,
              volumes.contains(where: { $0.generation == generation }) else {
            statusMessage = "Choose an active mounted volume before scanning."
            return
        }
        guard !isScanning, !isRefreshing, !isRequestingApproval else { return }
        isScanning = true
        defer { isScanning = false }
        let service = self.service
        do {
            let result = try await Task.detached(priority: .utility) {
                try await service.enumerateSnapshot(for: generation)
            }.value
            guard selectedGeneration == generation else { return }
            guard result.root.mountGeneration == generation.uuidString.lowercased() else {
                snapshot = nil
                selectedPaths.removeAll()
                statusMessage = "The metadata result belongs to a different mount generation. Scan rejected."
                return
            }
            snapshot = result
            selectedPaths.removeAll()
            statusMessage = "Metadata snapshot complete: \(result.itemCount) entries, \(Self.byteCount(result.totalBytes)). No file contents were read."
        } catch {
            guard selectedGeneration == generation else { return }
            snapshot = nil
            selectedPaths.removeAll()
            statusMessage = "Metadata scan failed closed: \(error). No operation was executed."
        }
    }

    func isSelectedOrCovered(_ path: [String]) -> Bool {
        selectedPaths.contains { selected in
            path.count >= selected.count && path.prefix(selected.count).elementsEqual(selected)
        }
    }

    func isCoveredBySelectedAncestor(_ path: [String]) -> Bool {
        selectedPaths.contains { selected in
            selected.count < path.count && path.prefix(selected.count).elementsEqual(selected)
        }
    }

    func setSelected(_ path: [String], selected: Bool) {
        guard !isRequestingApproval,
              let snapshot,
              let target = snapshot.targets.first(where: { $0.pathComponents == path }) else { return }
        if selected {
            guard !isCoveredBySelectedAncestor(path) else { return }
            if target.kind == .directory {
                selectedPaths = Set(selectedPaths.filter { existing in
                    !(existing.count > path.count && existing.prefix(path.count).elementsEqual(path))
                })
            }
            selectedPaths.insert(path)
        } else {
            guard !isCoveredBySelectedAncestor(path) else { return }
            selectedPaths.remove(path)
        }
    }

    func requestPermanentDeletionApproval() async {
        guard let snapshot, !selectedPaths.isEmpty,
              let generation = selectedGeneration,
              snapshot.root.mountGeneration == generation.uuidString.lowercased() else {
            statusMessage = "Select entries from a complete active metadata snapshot before requesting approval."
            return
        }
        guard !isRequestingApproval else { return }
        isRequestingApproval = true
        defer { isRequestingApproval = false }
        let selectedSnapshot = snapshot
        let selectedRoots = selectedPaths
        guard await service.revalidateGeneration(generation) else {
            self.snapshot = nil
            selectedPaths.removeAll()
            statusMessage = "The mounted-volume generation could not be freshly validated. Refresh and rescan before requesting approval. No operation was executed."
            return
        }
        guard selectedGeneration == generation,
              self.snapshot?.root.mountGeneration == generation.uuidString.lowercased(),
              selectedPaths == selectedRoots else {
            statusMessage = "The volume or selection changed during approval preparation. No request was issued."
            return
        }
        do {
            let paths = selectedRoots.sorted { $0.lexicographicallyPrecedes($1) }
            let manifest = try selectedSnapshot.manifest(forSelectedPaths: paths)
            let challenge = await approvalCenterModel.requestPermanentDeletionApproval(for: manifest)
            if let challenge {
                // Challenge issuance is asynchronous. Revalidate again after it
                // returns so a generation retired during the approval request
                // cannot remain as a pending challenge for a stale mount.
                let inventorySucceeded = await service.refreshInventory(notifyOperationService: false)
                let refreshedVolumes = service.activeSnapshots()
                if inventorySucceeded {
                    volumes = refreshedVolumes
                }
                let selectionStillBound = selectedGeneration == generation &&
                    self.snapshot?.root.mountGeneration == generation.uuidString.lowercased() &&
                    selectedPaths == selectedRoots
                guard selectionStillBound else {
                    await approvalCenterModel.invalidateRequest(requestID: challenge.requestID)
                    self.snapshot = nil
                    selectedPaths.removeAll()
                    statusMessage = "The volume or selection changed during approval issuance. The pending approval request was invalidated. No operation was executed."
                    return
                }
                if inventorySucceeded && !refreshedVolumes.contains(where: { $0.generation == generation }) {
                    await approvalCenterModel.invalidateRequest(requestID: challenge.requestID)
                    self.snapshot = nil
                    selectedPaths.removeAll()
                    statusMessage = "The mounted-volume generation retired during approval issuance. The pending approval request was invalidated. No operation was executed."
                    return
                }
                pendingApprovalRequestID = challenge.requestID
                pendingApprovalGeneration = generation
                statusMessage = inventorySucceeded
                    ? "A one-use approval request for \(manifest.itemCount) exact target(s) is waiting in Local Approvals. No deletion was performed."
                    : "A one-use approval request was issued, but mount inventory is unavailable. It remains pending until a fresh inventory can validate its generation. No operation was executed."
            } else {
                statusMessage = "The local approval request could not be issued. No operation was executed."
            }
        } catch {
            statusMessage = "The selected targets could not be converted into a complete approval manifest: \(error). No operation was executed."
        }
    }

    private static func byteCount(_ value: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: value), countStyle: .file)
    }
}
