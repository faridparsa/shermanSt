import CryptoKit
import Foundation
import ShermanStCore

enum CanonicalLocalPlanResolutionError: Error, Equatable {
    case unsupportedOperation
    case invalidRootIdentifier
    case rootUnavailable
    case invalidRelativePath
    case rootAuthorityUnavailable
    case planConstructionFailed
    case targetChanged
    case invalidAuthenticatedPeer
    case invalidOperationID
    case noMatchingLocalGrant
    case ambiguousLocalGrants
    case protectedReadDescriptorUnavailable
}

struct ResolvedCanonicalLocalOperation: Sendable {
    let effect: CanonicalCommitEffect
    let authorization: CanonicalOperationAuthorization
    let root: ValidatedOperationRoot
}

/// Protected-read resolution stops before approval and before any content read.
/// The plan is returned separately because its one-use approval ID does not exist
/// until the local approval center issues a challenge.
struct ResolvedCanonicalProtectedRead: Sendable {
    let plan: CanonicalProtectedReadPlan
    let root: ValidatedOperationRoot

    var effect: CanonicalCommitEffect { CanonicalCommitEffect(plan: plan) }
}

/// Converts already-validated remote request data into immutable app-local
/// plans. It never accepts a path to an authority/root constructor and never
/// starts or dispatches an effect.
actor CanonicalLocalOperationPlanResolver {
    private let mountedVolumeService: MountedVolumeService

    init(mountedVolumeService: MountedVolumeService) {
        self.mountedVolumeService = mountedVolumeService
    }

    func resolve(
        _ request: ValidatedRemoteRequest
    ) async -> Result<ResolvedCanonicalLocalOperation, CanonicalLocalPlanResolutionError> {
        if request.operation == .appOpen,
           case let .appOpen(bundleIdentifier) = request.payload {
            guard let root = await mountedVolumeService.prepareHomeOperationRoot() else {
                return .failure(.rootUnavailable)
            }
            guard let token = await mountedVolumeService.commitToken(for: root) else {
                return .failure(.rootAuthorityUnavailable)
            }
            guard let plan = CanonicalApplicationLaunchPlan(
                operationID: request.requestID,
                bundleIdentifier: bundleIdentifier,
                root: token
            ) else {
                return .failure(.planConstructionFailed)
            }
            guard await mountedVolumeService.commitToken(for: root) == token else {
                return .failure(.rootAuthorityUnavailable)
            }
            return .success(ResolvedCanonicalLocalOperation(
                effect: CanonicalCommitEffect(plan: plan),
                authorization: CanonicalOperationAuthorization(),
                root: root
            ))
        }

        guard request.operation == .fileList,
              case let .fileList(rootIdentifier, relativePath) = request.payload else {
            return .failure(.unsupportedOperation)
        }

        guard Self.isSupportedRootIdentifier(rootIdentifier) else {
            return .failure(.invalidRootIdentifier)
        }
        guard let components = Self.pathComponents(relativePath) else {
            return .failure(.invalidRelativePath)
        }
        guard let root = await mountedVolumeService.prepareOperationRoot(identifier: rootIdentifier) else {
            return .failure(.rootUnavailable)
        }
        guard let token = await mountedVolumeService.commitToken(for: root) else {
            return .failure(.rootAuthorityUnavailable)
        }

        guard let plan = CanonicalMetadataListingPlan(
            operationID: request.requestID,
            intentFingerprint: Self.intentFingerprint(request),
            root: token,
            descriptorRoot: root.descriptorRoot,
            pathComponents: components
        ) else {
            return .failure(.planConstructionFailed)
        }
        guard plan.revalidateTarget() else {
            return .failure(.targetChanged)
        }
        guard await mountedVolumeService.commitToken(for: root) == token else {
            return .failure(.rootAuthorityUnavailable)
        }

        return .success(ResolvedCanonicalLocalOperation(
            effect: CanonicalCommitEffect(plan: plan),
            authorization: CanonicalOperationAuthorization(),
            root: root
        ))
    }

    /// Resolves the current MCP admission shape. The replay key remains the
    /// remote JSON-RPC ID; this method accepts only the app-generated operation
    /// ID returned by the authority reservation path.
    func resolve(
        _ request: ValidatedMCPToolRequest,
        locallyGeneratedOperationID: String
    ) async -> Result<ResolvedCanonicalLocalOperation, CanonicalLocalPlanResolutionError> {
        if request.operation == .appOpen,
           case let .appOpen(bundleIdentifier) = request.payload {
            guard let root = await mountedVolumeService.prepareHomeOperationRoot() else {
                return .failure(.rootUnavailable)
            }
            guard let token = await mountedVolumeService.commitToken(for: root) else {
                return .failure(.rootAuthorityUnavailable)
            }
            guard let plan = CanonicalApplicationLaunchPlan(
                operationID: locallyGeneratedOperationID,
                bundleIdentifier: bundleIdentifier,
                root: token
            ) else {
                return .failure(.planConstructionFailed)
            }
            guard await mountedVolumeService.commitToken(for: root) == token else {
                return .failure(.rootAuthorityUnavailable)
            }
            return .success(ResolvedCanonicalLocalOperation(
                effect: CanonicalCommitEffect(plan: plan),
                authorization: CanonicalOperationAuthorization(),
                root: root
            ))
        }

        guard request.operation == .fileList,
              case let .fileList(rootIdentifier, relativePath) = request.payload else {
            return .failure(.unsupportedOperation)
        }
        guard Self.isSupportedRootIdentifier(rootIdentifier) else {
            return .failure(.invalidRootIdentifier)
        }
        guard let components = Self.pathComponents(relativePath) else {
            return .failure(.invalidRelativePath)
        }
        guard let root = await mountedVolumeService.prepareOperationRoot(identifier: rootIdentifier) else {
            return .failure(.rootUnavailable)
        }
        guard let token = await mountedVolumeService.commitToken(for: root) else {
            return .failure(.rootAuthorityUnavailable)
        }
        guard let plan = CanonicalMetadataListingPlan(
            operationID: locallyGeneratedOperationID,
            intentFingerprint: request.requestDigest,
            root: token,
            descriptorRoot: root.descriptorRoot,
            pathComponents: components
        ) else {
            return .failure(.planConstructionFailed)
        }
        guard plan.revalidateTarget() else {
            return .failure(.targetChanged)
        }
        guard await mountedVolumeService.commitToken(for: root) == token else {
            return .failure(.rootAuthorityUnavailable)
        }
        return .success(ResolvedCanonicalLocalOperation(
            effect: CanonicalCommitEffect(plan: plan),
            authorization: CanonicalOperationAuthorization(),
            root: root
        ))
    }

    /// Resolves MCP file.read only when the request is accompanied by the
    /// app-attested tunnel peer and exactly one active local grant covers the
    /// descriptor-pinned target. The remote request cannot choose a destination,
    /// grant ID, category, or approval state.
    func resolveProtectedRead(
        _ request: ValidatedMCPToolRequest,
        locallyGeneratedOperationID: String,
        peer: CanonicalTunnelPeerContext,
        authority: CanonicalCommitAuthority,
        now: Date = Date()
    ) async -> Result<ResolvedCanonicalProtectedRead, CanonicalLocalPlanResolutionError> {
        guard request.operation == .fileRead,
              case let .fileRead(rootIdentifier, relativePath, _, _, _) = request.payload else {
            return .failure(.unsupportedOperation)
        }
        guard Self.isSHA256(request.requestDigest),
              Self.isSHA256(peer.peerID),
              Self.isSHA256(peer.processGenerationID) else {
            return .failure(.invalidAuthenticatedPeer)
        }
        guard UUID(uuidString: locallyGeneratedOperationID)?.uuidString.lowercased() == locallyGeneratedOperationID,
              locallyGeneratedOperationID != request.requestID else {
            return .failure(.invalidOperationID)
        }
        guard Self.isSupportedRootIdentifier(rootIdentifier) else {
            return .failure(.invalidRootIdentifier)
        }
        guard let components = Self.pathComponents(relativePath), !components.isEmpty else {
            return .failure(.invalidRelativePath)
        }
        guard let root = await mountedVolumeService.prepareOperationRoot(identifier: rootIdentifier) else {
            return .failure(.rootUnavailable)
        }
        guard let token = await mountedVolumeService.commitToken(for: root) else {
            return .failure(.rootAuthorityUnavailable)
        }
        guard let descriptor = try? root.descriptorRoot.openRegularFileForProtectedRead(
            pathComponents: components
        ) else {
            return .failure(.protectedReadDescriptorUnavailable)
        }

        let target = ScopedLocation(rootIdentifier: token.id, pathComponents: components)
        let matchingGrants = authority.localGrantRecords().filter { record in
            !record.grant.revoked &&
                record.grant.origin == .localControlPanel &&
                record.grant.createdAt <= now &&
                record.grant.expiresAt > now &&
                record.grant.folder.contains(target)
        }
        guard !matchingGrants.isEmpty else {
            return .failure(.noMatchingLocalGrant)
        }
        guard matchingGrants.count == 1, let record = matchingGrants.first else {
            return .failure(.ambiguousLocalGrants)
        }
        guard let grant = authority.canonicalGrantBinding(
            id: record.id,
            target: target,
            descriptorIdentity: token.descriptorIdentity,
            now: now
        ) else {
            return .failure(.noMatchingLocalGrant)
        }

        let destination = "authenticated-mcp-peer:\(peer.peerID):\(peer.processGenerationID)"
        guard let plan = CanonicalProtectedReadPlan(
            operationID: locallyGeneratedOperationID,
            requestDigest: request.requestDigest,
            root: token,
            target: target,
            descriptor: descriptor,
            grant: grant,
            destination: destination
        ) else {
            return .failure(.planConstructionFailed)
        }
        guard plan.revalidateDescriptor() else {
            return .failure(.targetChanged)
        }
        guard await mountedVolumeService.commitToken(for: root) == token else {
            return .failure(.rootAuthorityUnavailable)
        }

        return .success(ResolvedCanonicalProtectedRead(plan: plan, root: root))
    }

    static func isSupportedRootIdentifier(_ value: String) -> Bool {
        if value == "home" { return true }
        if ScopedConnectionTargetProfile.isValidFolderRootID(value) { return true }
        let prefix = "mounted-volume:"
        guard value.hasPrefix(prefix) else { return false }
        let raw = String(value.dropFirst(prefix.count))
        return UUID(uuidString: raw)?.uuidString.lowercased() == raw
    }

    static func pathComponents(_ path: String) -> [String]? {
        guard !path.isEmpty,
              !path.contains("\0"),
              !path.hasPrefix("/"),
              !path.hasSuffix("/") else { return nil }
        if path == "." { return [] }
        let components = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !components.isEmpty,
              components.allSatisfy({
                  !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("/")
              }) else { return nil }
        return components
    }

    private static func isSHA256(_ value: String) -> Bool {
        value.utf8.count == 64 &&
            value.utf8.allSatisfy {
                ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102)
            }
    }

    private static func intentFingerprint(_ request: ValidatedRemoteRequest) -> String {
        let payloadValues: [String]
        switch request.payload {
        case let .fileList(rootID, path):
            payloadValues = ["file.list", rootID, path]
        case let .appOpen(bundleIdentifier):
            payloadValues = ["app.open", bundleIdentifier]
        case .fileRead, .fileWrite, .fileMoveToTrash, .filePermanentDelete, .terminalRun, .terminalCancel,
             .screenCapture, .guiClick, .guiDrag, .guiType, .guiHotkey, .guiScroll,
             .runStart, .runComplete,
             .bridgePushToTarget, .bridgePullFromTarget, .sessionWait,
             .targetList, .targetSelect,
             .guiInspect, .guiClickElement, .guiTypeElement, .screenOCR, .screenWaitFor,
             .appList, .appQuit, .windowList, .windowFocus, .windowMove, .windowResize, .windowMinimize,
             .guiMove, .guiMouseDown, .guiMouseUp, .guiKeyDown, .guiKeyUp, .guiCursor,
             .clipboardRead, .clipboardWrite,
             .browserNavigate, .browserReadDOM, .browserClick, .browserFill, .browserEvalJS,
             .fileStat, .fileMkdir, .fileCopy, .fileRename, .fileEdit, .fileSearch, .fileGrep,
             .terminalSpawn, .terminalStdin, .terminalPoll,
             .macosApplescript, .windowsRegistryRead, .sessionRecordStart, .sessionRecordStop,
             .targetForwardPort, .targetListForwards, .targetCloseForward:
            payloadValues = [request.operation.rawValue]
        }
        let values = [
            "request-id", request.requestID,
            "connection-generation", String(request.connectionGeneration),
            "issued-at", String(request.issuedAt.timeIntervalSince1970),
            "expires-at", String(request.expiresAt.timeIntervalSince1970)
        ] + payloadValues
        var encoded = Data()
        for value in values {
            let bytes = Array(value.utf8)
            var length = UInt64(bytes.count).bigEndian
            withUnsafeBytes(of: &length) { encoded.append(contentsOf: $0) }
            encoded.append(contentsOf: bytes)
        }
        return SHA256.hash(data: encoded).map { String(format: "%02x", $0) }.joined()
    }
}
