import Foundation
import ShermanStCore

#if DEBUG
private struct ProtectedReadFixtureRejectingEffectStarter: CanonicalEffectStarter, Sendable {
    func start(_ effect: CanonicalCommitEffect) -> CanonicalEffectStartResult {
        .definitelyNotStarted(code: "protected-read-fixture-effect-disabled")
    }
}

private final class BlockingProtectedReadFixtureAdapter: ProtectedReadSyscallAdapter, @unchecked Sendable {
    let entered = DispatchSemaphore(value: 0)
    let resume = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var invocationCount = 0

    var calls: Int {
        lock.lock(); defer { lock.unlock() }
        return invocationCount
    }

    func waitForEntry() -> Bool {
        entered.wait(timeout: .now() + 2) == .success
    }

    func read(descriptor: Int32, offset: UInt64, maximumBytes: Int) -> ProtectedReadOutcome {
        lock.lock()
        invocationCount += 1
        lock.unlock()
        entered.signal()
        guard resume.wait(timeout: .now() + 5) == .success else { return .denied }
        return .completed(ProtectedReadResult(bytes: Data("blocked-synthetic-fixture".utf8.prefix(maximumBytes))))
    }
}

func runCanonicalLocalOperationPlanResolverIntegrationChecks() async -> String {
    var passed = 0
    var failed: [String] = []
    func check(_ condition: Bool, _ label: String) {
        if condition { passed += 1 } else { failed.append(label) }
    }

    let authority = CanonicalCommitAuthority(
        effectStarter: ProtectedReadFixtureRejectingEffectStarter(),
        protectedReadAdapter: DarwinProtectedReadSyscallAdapter()
    )
    guard let mountedVolumeService = MountedVolumeService(authority: authority),
          let homeRoot = try? HomeRootResolver().resolve(),
          await mountedVolumeService.registerHomeRoot(homeRoot) else {
        return "FAIL: app-owned home root could not be registered for resolver integration"
    }
    let resolver = CanonicalLocalOperationPlanResolver(mountedVolumeService: mountedVolumeService)

    func makeAttestedPeer() -> CanonicalTunnelPeerContext {
        let clientHash = String(repeating: "a", count: 64)
        let childHash = String(repeating: "c", count: 64)
        let profileHash = String(repeating: "b", count: 64)
        let policy = CanonicalTunnelPeerPolicy(
            expectedUID: 501,
            expectedAppPID: 300,
            expectedClientPID: 410,
            expectedClientStartTime: 1_800_000_000,
            expectedClientExecutablePath: "/private/tmp/synthetic-tunnel-client",
            expectedClientExecutableSHA256: clientHash,
            expectedChildExecutablePath: "/private/tmp/synthetic-sherman-st-mcp-server",
            expectedChildExecutableSHA256: childHash,
            expectedProfilePath: "/private/tmp/synthetic-session-profile.yaml",
            expectedProfileSHA256: profileHash,
            expectedTunnelID: "tunnel_0123456789abcdef0123456789abcdef",
            expectedCredentialReferenceID: "runtime-key-ref-v3"
        )
        let evidence = CanonicalTunnelPeerEvidence(
            localPeerPID: 411,
            auditTokenPID: 411,
            auditTokenEUID: 501,
            childPID: 411,
            childUID: 501,
            childParentPID: 410,
            childStartTime: 1_800_000_001,
            childExecutablePath: "/private/tmp/synthetic-sherman-st-mcp-server",
            childExecutableSHA256: childHash,
            childPIDVersion: 7,
            clientPID: 410,
            clientUID: 501,
            clientParentPID: 300,
            clientStartTime: 1_800_000_000,
            clientExecutablePath: "/private/tmp/synthetic-tunnel-client",
            clientExecutableSHA256: clientHash,
            clientProfilePath: "/private/tmp/synthetic-session-profile.yaml",
            clientProfilePathArgument: "/private/tmp/synthetic-session-profile.yaml",
            clientProfileSHA256: profileHash,
            tunnelID: "tunnel_0123456789abcdef0123456789abcdef",
            credentialReferenceID: "runtime-key-ref-v3",
            credentialSource: .fileReference,
            inheritedCredentialEnvironmentKeys: []
        )
        guard case let .success(peer) = CanonicalTunnelPeerAttestor.attest(
            evidence: evidence,
            policy: policy
        ) else {
            preconditionFailure("synthetic tunnel peer must attest")
        }
        return peer
    }

    func decode(_ operation: String, _ payload: String) -> ValidatedRemoteRequest? {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let envelope = """
        {"version":1,"request_id":"\(UUID().uuidString)","connection_generation":7,"issued_at":1799999990,"expires_at":1800000100,"operation":"\(operation)","payload":\(payload)}
        """
        guard case let .success(request) = RemoteRequestDecoder.decode(
            Data(envelope.utf8),
            expectedConnectionGeneration: 7,
            now: now
        ) else { return nil }
        return request
    }

    guard let listingRequest = decode("file.list", #"{"root_id":"home","path":"."}"#),
          let appRequest = decode("app.open", #"{"bundle_identifier":"com.apple.finder"}"#),
          let rejectedAppRequest = decode("app.open", #"{"bundle_identifier":"com.apple.Safari"}"#),
          let readRequest = decode("file.read", #"{"root_id":"home","path":"Documents/notes.txt"}"#),
          let unknownRootRequest = decode("file.list", #"{"root_id":"other-root","path":"."}"#) else {
        return "FAIL: resolver integration requests could not be decoded"
    }

    let listingResult = await resolver.resolve(listingRequest)
    if case let .success(resolved) = listingResult,
       let plan = resolved.effect.plan as? CanonicalMetadataListingPlan {
        check(plan.pathComponents.isEmpty, "file.list dot path resolves to the retained home root")
        check(plan.root.descriptor === homeRoot.descriptorRoot, "file.list plan retains the exact app-owned home descriptor")
        check(plan.revalidateTarget(), "file.list plan target is revalidated before returning")
        check(resolved.authorization == CanonicalOperationAuthorization(), "routine metadata listing carries no invented approval or grant")
    } else {
        check(false, "validated file.list request resolves through the app-owned home root")
    }

    let appResult = await resolver.resolve(appRequest)
    if case let .success(resolved) = appResult,
       let plan = resolved.effect.plan as? CanonicalApplicationLaunchPlan {
        check(plan.bundleIdentifier == "com.apple.finder", "app.open request resolves the exact allowlisted bundle")
        check(plan.root.descriptor === homeRoot.descriptorRoot, "app.open plan binds the retained home root generation")
        check(resolved.authorization == CanonicalOperationAuthorization(), "routine app.open carries no invented approval or grant")
    } else {
        check(false, "validated app.open request resolves to a data-only launch plan")
    }

    let rejectedApp = await resolver.resolve(rejectedAppRequest)
    if case let .failure(error) = rejectedApp {
        check(error == .planConstructionFailed, "non-allowlisted app.open request is rejected by plan construction")
    } else {
        check(false, "non-allowlisted app.open request cannot produce a plan")
    }

    let unsupportedRead = await resolver.resolve(readRequest)
    if case let .failure(error) = unsupportedRead {
        check(error == .unsupportedOperation, "file.read is not routed through the metadata-only resolver")
    } else {
        check(false, "file.read cannot produce a metadata-listing plan")
    }

    let unknownRoot = await resolver.resolve(unknownRootRequest)
    if case let .failure(error) = unknownRoot {
        check(error == .invalidRootIdentifier, "unknown remote root identifier is rejected before root lookup")
    } else {
        check(false, "unknown remote root cannot produce a local plan")
    }

    let mcpOperationID = UUID().uuidString
    let mcpListingRequest = ValidatedMCPToolRequest(
        requestID: "s:remote-mcp-listing",
        operation: .fileList,
        payload: .fileList(rootID: "home", path: "."),
        requestDigest: "canonical-mcp-listing-digest"
    )
    let mcpListingResult = await resolver.resolve(
        mcpListingRequest,
        locallyGeneratedOperationID: mcpOperationID
    )
    if case let .success(resolved) = mcpListingResult,
       let plan = resolved.effect.plan as? CanonicalMetadataListingPlan {
        check(resolved.effect.operationID == mcpOperationID.lowercased(),
              "MCP file.list uses the locally generated operation ID")
        check(resolved.effect.operationID != mcpListingRequest.requestID,
              "MCP replay request ID is not reused as the local operation ID")
        check(plan.intentFingerprint == mcpListingRequest.requestDigest,
              "MCP canonical request digest is bound as plan intent")
        check(plan.revalidateTarget(), "MCP file.list target descriptor is revalidated")
    } else {
        check(false, "MCP file.list resolves to a descriptor-pinned metadata plan")
    }

    let mcpAppOperationID = UUID().uuidString
    let mcpAppRequest = ValidatedMCPToolRequest(
        requestID: "s:remote-mcp-app-open",
        operation: .appOpen,
        payload: .appOpen(bundleIdentifier: "com.apple.finder"),
        requestDigest: "canonical-mcp-app-open-digest"
    )
    let mcpAppResult = await resolver.resolve(
        mcpAppRequest,
        locallyGeneratedOperationID: mcpAppOperationID
    )
    if case let .success(resolved) = mcpAppResult,
       let plan = resolved.effect.plan as? CanonicalApplicationLaunchPlan {
        check(resolved.effect.operationID == mcpAppOperationID.lowercased(),
              "MCP app.open uses the locally generated operation ID")
        check(resolved.effect.operationID != mcpAppRequest.requestID,
              "MCP app.open replay ID is not reused as the local operation ID")
        check(plan.bundleIdentifier == "com.apple.finder",
              "MCP app.open retains the exact allowlisted bundle identifier")
    } else {
        check(false, "MCP app.open resolves to the allowlisted data-only launch plan")
    }

    // Protected-read resolver fixture: create a synthetic file under the retained
    // home root. The resolver only opens metadata descriptors and never reads bytes.
    let peer = makeAttestedPeer()
    let fixtureFolderName = ".shermanst-protected-read-resolver-\(UUID().uuidString.lowercased())"
    let fixtureFolderURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(fixtureFolderName, isDirectory: true)
    let fixtureFileURL = fixtureFolderURL.appendingPathComponent("secret.pem")
    do {
        try FileManager.default.createDirectory(at: fixtureFolderURL, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: fixtureFolderURL) }
        check(FileManager.default.createFile(
            atPath: fixtureFileURL.path,
            contents: Data("synthetic-only-protected-read-fixture".utf8)
        ), "protected-read resolver creates a private synthetic file fixture")

        guard let homeToken = await mountedVolumeService.commitToken(for: homeRoot),
              let pinnedDescriptor = try? homeRoot.descriptorRoot.openRegularFileForProtectedRead(
                pathComponents: [fixtureFolderName, "secret.pem"]
              ) else {
            return "FAIL: protected-read resolver fixture could not pin its synthetic file"
        }
        let protectedTarget = ScopedLocation(
            rootIdentifier: homeToken.id,
            pathComponents: [fixtureFolderName, "secret.pem"]
        )
        let protectedFolder = ScopedLocation(
            rootIdentifier: homeToken.id,
            pathComponents: [fixtureFolderName]
        )
        let protectedNow = Date()
        let protectedGrant = SensitiveDataGrant(
            category: .privateKey,
            folder: protectedFolder,
            purpose: "Inspect the synthetic fixture through an explicitly approved local disclosure",
            createdAt: protectedNow,
            expiresAt: protectedNow.addingTimeInterval(300),
            origin: .localControlPanel,
            revoked: false
        )
        let protectedRequest = ValidatedMCPToolRequest(
            requestID: "s:remote-protected-read",
            operation: .fileRead,
            payload: .fileRead(rootID: "home", path: "\(fixtureFolderName)/secret.pem"),
            requestDigest: String(repeating: "d", count: 64)
        )
        let operationID = UUID().uuidString.lowercased()

        let missingGrant = await resolver.resolveProtectedRead(
            protectedRequest,
            locallyGeneratedOperationID: operationID,
            peer: peer,
            authority: authority,
            now: protectedNow
        )
        if case let .failure(error) = missingGrant {
            check(error == .noMatchingLocalGrant,
                  "file.read without a local covering grant is rejected before approval")
        } else {
            check(false, "file.read without a local covering grant cannot produce a plan")
        }

        check(authority.installGrantRecord(
            id: "protected-read-resolver-grant",
            grant: protectedGrant,
            target: protectedTarget,
            descriptorIdentity: homeToken.descriptorIdentity,
            now: protectedNow
        ), "resolver fixture installs one exact local grant in the canonical authority")

        let protectedResult = await resolver.resolveProtectedRead(
            protectedRequest,
            locallyGeneratedOperationID: operationID,
            peer: peer,
            authority: authority,
            now: protectedNow
        )
        if case let .success(resolved) = protectedResult {
            let plan = resolved.plan
            let expectedDestination = "authenticated-mcp-peer:\(peer.peerID):\(peer.processGenerationID)"
            check(plan.operationID == operationID && plan.operationID != protectedRequest.requestID,
                  "file.read uses only the app-generated operation ID")
            check(plan.requestDigest == protectedRequest.requestDigest,
                  "protected-read plan binds the canonical MCP request digest")
            check(plan.intentFingerprint == plan.requiredApprovalBinding?.canonicalIntentFingerprint,
                  "protected-read effect intent matches its exact disclosure approval binding")
            check(plan.root == homeToken && resolved.root.descriptorRoot === homeRoot.descriptorRoot,
                  "protected-read plan retains the exact active home-root generation")
            check(plan.target == protectedTarget && plan.descriptor.identityFingerprint == pinnedDescriptor.identityFingerprint,
                  "protected-read plan binds the exact root-relative target and pinned file object")
            check(plan.requiredGrant?.id == "protected-read-resolver-grant" &&
                  plan.requiredGrant?.revision == 1,
                  "protected-read plan binds the authority-issued local grant revision")
            check(plan.destination == expectedDestination,
                  "disclosure destination is derived from attested peer and process generation")
            check(plan.requiredApprovalRequirement == .secretDisclosure(
                destination: expectedDestination,
                purpose: protectedGrant.purpose
            ), "resolved protected read requires separate local disclosure approval")
            check(plan.requiredApprovalBinding == .secretDisclosure(
                secretReference: "\(homeToken.id)/\(fixtureFolderName)/secret.pem",
                secretRevision: plan.secretRevision,
                destination: expectedDestination,
                purpose: protectedGrant.purpose
            ), "disclosure approval binds exact file revision, authenticated destination, and purpose")
            check(plan.revalidateDescriptor(),
                  "resolved protected-read descriptor and path pass immediate revalidation")

            let approvalCoordinator = LocalApprovalCoordinator(
                ledger: OneUseApprovalLedger(authority: authority)
            )
            let approvalModel = await MainActor.run {
                LocalApprovalCenterModel(coordinator: approvalCoordinator)
            }
            let challenge = await approvalModel.requestSecretDisclosureApproval(for: plan)
            if let challenge {
                check(challenge.requestID == plan.operationID &&
                      challenge.requirement == plan.requiredApprovalRequirement &&
                      challenge.binding == plan.requiredApprovalBinding,
                      "local approval center issues a challenge for the exact resolved plan")
                check(await approvalCoordinator.approveLocally(
                    challengeID: challenge.id,
                    now: Date()
                ), "synthetic local approval decision is accepted by the canonical ledger")

                let authorization = CanonicalOperationAuthorization(
                    approvalID: challenge.id,
                    approvalBinding: plan.requiredApprovalBinding,
                    approvalRequirement: plan.requiredApprovalRequirement,
                    grant: plan.requiredGrant
                )
                check(authority.isRootActive(plan.root),
                      "protected-read plan root remains active at preparation")
                check(authorization.grant == plan.requiredGrant,
                      "protected-read authorization carries the exact authority grant binding")
                check(authorization.approvalBinding == plan.requiredApprovalBinding &&
                      authorization.approvalRequirement == plan.requiredApprovalRequirement &&
                      authorization.approvalID == challenge.id,
                      "protected-read authorization carries the exact approved challenge")
                check(plan.requiredApprovalBinding?.canonicalIntentFingerprint == plan.intentFingerprint,
                      "protected-read approval fingerprint matches the effect intent fingerprint")
                check(authority.prepare(resolved.effect, authorization: authorization),
                      "approved protected-read plan prepares with the exact grant and challenge")
                check(authority.prepareApprovedProtectedRead(
                    operationID: plan.operationID,
                    grantID: plan.requiredGrant?.id ?? "",
                    root: plan.root,
                    descriptor: plan.descriptor,
                    target: plan.target,
                    purpose: plan.purpose,
                    maximumBytes: plan.maximumBytes,
                    now: Date()
                ), "canonical syscall gate consumes the exact local approval and pins root, file descriptor, grant, target, and purpose")
                check(await approvalModel.noteSecretDisclosurePrepared(
                    for: plan,
                    challengeID: challenge.id
                ), "local approval projection records authority consumption and releases the prompt slot")
                let pendingDisclosureQueueIsEmpty = await MainActor.run {
                    approvalModel.pendingChallenges.isEmpty
                }
                check(pendingDisclosureQueueIsEmpty,
                      "consumed disclosure challenge no longer appears in the local pending queue")
                check(!authority.prepareApprovedProtectedRead(
                    operationID: plan.operationID,
                    grantID: plan.requiredGrant?.id ?? "",
                    root: plan.root,
                    descriptor: plan.descriptor,
                    target: plan.target,
                    purpose: plan.purpose,
                    maximumBytes: plan.maximumBytes,
                    now: Date()
                ), "one-use disclosure approval cannot prepare a second syscall plan")
                let readClaim = authority.performProtectedRead(
                    operationID: plan.operationID,
                    grantID: plan.requiredGrant?.id ?? "",
                    expectedRevision: plan.requiredGrant?.revision ?? 0,
                    offset: 0,
                    byteCount: 16,
                    now: Date()
                )
                if case let .ready(sequence) = readClaim {
                    let released = authority.discloseProtectedReadResult(
                        operationID: plan.operationID,
                        grantID: plan.requiredGrant?.id ?? "",
                        expectedRevision: plan.requiredGrant?.revision ?? 0,
                        sequence: sequence,
                        now: Date()
                    )
                    if case let .completed(result) = released {
                        let expectedBytes = Data("synthetic-only-protected-read-fixture".utf8.prefix(16))
                        check(result.errorCode == nil && result.bytes == expectedBytes,
                              "approved single pread result is released only after authority revalidation")
                        check(authority.discloseProtectedReadResult(
                            operationID: plan.operationID,
                            grantID: plan.requiredGrant?.id ?? "",
                            expectedRevision: plan.requiredGrant?.revision ?? 0,
                            sequence: sequence,
                            now: Date()
                        ) == .denied, "a protected-read result sequence can be disclosed only once")
                    } else {
                        check(false, "completed protected-read bytes pass the separate result-release gate")
                    }
                } else {
                    check(false, "approved protected-read syscall returns one bounded result claim")
                }
                let commitDisposition = authority.commit(operationID: plan.operationID, now: Date())
                check(commitDisposition == .denied("protected-read-requires-syscall-gate"),
                      "protected-read commit remains blocked until the dedicated syscall gate exists")
                check(authority.cancelProtectedReadPlan(
                    operationID: plan.operationID,
                    grantID: plan.requiredGrant?.id ?? ""
                ), "protected-read syscall plan is cancelled after the one-use result release")
                check(authority.discardPreparedOperation(operationID: plan.operationID),
                      "protected-read effect preparation is discarded after local completion")


        check(authority.installGrantRecord(
            id: "protected-read-resolver-ambiguous-grant",
            grant: protectedGrant,
            now: protectedNow
        ), "second overlapping local grant can be installed for ambiguity regression")
        let ambiguousGrant = await resolver.resolveProtectedRead(
            protectedRequest,
            locallyGeneratedOperationID: UUID().uuidString.lowercased(),
            peer: peer,
            authority: authority,
            now: protectedNow
        )
        if case let .failure(error) = ambiguousGrant {
            check(error == .ambiguousLocalGrants,
                  "overlapping active grants are rejected rather than selected arbitrarily")
        } else {
            check(false, "ambiguous local grants cannot produce a protected-read plan")
        }
        check(authority.revokeGrant(id: "protected-read-resolver-ambiguous-grant"),
              "ambiguity fixture grant is revoked before isolated race cases")

                // Retire the first fixture grant so each subsequent resolver
                // pass observes exactly one covering local grant.
                check(authority.revokeGrant(id: "protected-read-resolver-grant"),
                      "completed primary read grant is revoked before isolated race cases")

                // Exercise the production approval-bound path's pre-syscall
                // cancellation, grant-revocation, and root-retirement gates.
                // Each case gets a fresh local grant, operation ID, and local
                // one-use disclosure challenge; no extra file bytes are read.
                func makeApprovedRacePlan(_ suffix: String) async -> (CanonicalProtectedReadPlan, String)? {
                    let grantID = "protected-read-race-grant-\(suffix)"
                    let request = ValidatedMCPToolRequest(
                        requestID: "s:remote-protected-read-race-\(suffix)",
                        operation: .fileRead,
                        payload: .fileRead(rootID: "home", path: "\(fixtureFolderName)/secret.pem"),
                        requestDigest: String(repeating: suffix == "cancel" ? "1" : suffix == "revoke" ? "2" : "3", count: 64)
                    )
                    let freshGrant = SensitiveDataGrant(
                        category: .privateKey,
                        folder: protectedFolder,
                        purpose: protectedGrant.purpose,
                        createdAt: Date(),
                        expiresAt: Date().addingTimeInterval(300),
                        origin: .localControlPanel,
                        revoked: false
                    )
                    guard authority.installGrantRecord(
                        id: grantID, grant: freshGrant, target: protectedTarget,
                        descriptorIdentity: homeToken.descriptorIdentity, now: Date()
                    ) else { return nil }
                    let localOperationID = UUID().uuidString.lowercased()
                    guard case let .success(freshResolved) = await resolver.resolveProtectedRead(
                        request, locallyGeneratedOperationID: localOperationID,
                        peer: peer, authority: authority, now: Date()
                    ) else { return nil }
                    let freshPlan = freshResolved.plan
                    guard let freshChallenge = await approvalModel.requestSecretDisclosureApproval(for: freshPlan),
                          await approvalCoordinator.approveLocally(challengeID: freshChallenge.id, now: Date()) else {
                        return nil
                    }
                    let freshAuthorization = CanonicalOperationAuthorization(
                        approvalID: freshChallenge.id,
                        approvalBinding: freshPlan.requiredApprovalBinding,
                        approvalRequirement: freshPlan.requiredApprovalRequirement,
                        grant: freshPlan.requiredGrant
                    )
                    guard authority.prepare(freshResolved.effect, authorization: freshAuthorization),
                          authority.prepareApprovedProtectedRead(
                            operationID: freshPlan.operationID, grantID: grantID,
                            root: freshPlan.root, descriptor: freshPlan.descriptor,
                            target: freshPlan.target, purpose: freshPlan.purpose,
                            maximumBytes: freshPlan.maximumBytes, now: Date()
                          ),
                          await approvalModel.noteSecretDisclosurePrepared(
                            for: freshPlan, challengeID: freshChallenge.id
                          ) else { return nil }
                    return (freshPlan, grantID)
                }

                if let (cancelPlan, cancelGrantID) = await makeApprovedRacePlan("cancel") {
                    check(authority.cancelProtectedReadPlan(
                        operationID: cancelPlan.operationID, grantID: cancelGrantID
                    ), "approved protected-read plan can be cancelled before its first syscall")
                    check(authority.performProtectedRead(
                        operationID: cancelPlan.operationID, grantID: cancelGrantID,
                        expectedRevision: cancelPlan.requiredGrant?.revision ?? 0,
                        offset: 0, byteCount: 8, now: Date()
                    ) == .denied, "cancelled approval-bound plan cannot claim a protected-read syscall")
                    check(authority.discardPreparedOperation(operationID: cancelPlan.operationID),
                          "cancelled protected-read operation preparation can be discarded")
                    check(authority.revokeGrant(id: cancelGrantID),
                          "cancel fixture grant is revoked before the next isolated race case")
                } else {
                    check(false, "fresh locally approved plan is available for cancellation coverage")
                }

                if let (revokedPlan, revokedGrantID) = await makeApprovedRacePlan("revoke") {
                    check(authority.revokeGrant(id: revokedGrantID),
                          "grant revocation invalidates a prepared approval-bound protected-read plan")
                    check(authority.performProtectedRead(
                        operationID: revokedPlan.operationID, grantID: revokedGrantID,
                        expectedRevision: revokedPlan.requiredGrant?.revision ?? 0,
                        offset: 0, byteCount: 8, now: Date()
                    ) == .denied, "revoked approval-bound plan cannot claim a protected-read syscall")
                } else {
                    check(false, "fresh locally approved plan is available for revocation coverage")
                }

                if let (retiredPlan, retiredGrantID) = await makeApprovedRacePlan("retire") {
                    check(authority.applyRootTransition(retiring: [retiredPlan.root.id], admitting: []),
                          "root retirement atomically invalidates a prepared approval-bound protected-read plan")
                    check(authority.performProtectedRead(
                        operationID: retiredPlan.operationID, grantID: retiredGrantID,
                        expectedRevision: retiredPlan.requiredGrant?.revision ?? 0,
                        offset: 0, byteCount: 8, now: Date()
                    ) == .denied, "retired-root approval-bound plan cannot claim a protected-read syscall")
                    check(authority.discloseProtectedReadResult(
                        operationID: retiredPlan.operationID, grantID: retiredGrantID,
                        expectedRevision: retiredPlan.requiredGrant?.revision ?? 0,
                        sequence: 1, now: Date()
                    ) == .denied, "retired-root approval-bound plan cannot disclose a staged result")
                    check(authority.revokeGrant(id: retiredGrantID),
                          "root-retired fixture grant is revoked after its root is retired")
                } else {
                    check(false, "fresh locally approved plan is available for root-retirement coverage")
                }


                // Repeat the three invalidations after the authority has claimed
                // a syscall and entered a deliberately blocked synthetic adapter.
                let blockingAdapter = BlockingProtectedReadFixtureAdapter()
                let inFlightAuthority = CanonicalCommitAuthority(
                    effectStarter: ProtectedReadFixtureRejectingEffectStarter(),
                    protectedReadAdapter: blockingAdapter
                )
                guard let inFlightVolumeService = MountedVolumeService(authority: inFlightAuthority),
                      await inFlightVolumeService.registerHomeRoot(homeRoot),
                      let inFlightRoot = await inFlightVolumeService.commitToken(for: homeRoot) else {
                    check(false, "in-flight race fixture admits the exact synthetic home root")
                    return "FAIL: in-flight protected-read fixture root could not be admitted"
                }
                let inFlightResolver = CanonicalLocalOperationPlanResolver(mountedVolumeService: inFlightVolumeService)
                let inFlightCoordinator = LocalApprovalCoordinator(
                    ledger: OneUseApprovalLedger(authority: inFlightAuthority)
                )
                let inFlightModel = await MainActor.run {
                    LocalApprovalCenterModel(coordinator: inFlightCoordinator)
                }
                let inFlightTarget = ScopedLocation(
                    rootIdentifier: inFlightRoot.id,
                    pathComponents: [fixtureFolderName, "secret.pem"]
                )
                let inFlightFolder = ScopedLocation(
                    rootIdentifier: inFlightRoot.id,
                    pathComponents: [fixtureFolderName]
                )

                func makeInFlightApprovedPlan(_ suffix: String) async -> (CanonicalProtectedReadPlan, String)? {
                    let grantID = "protected-read-inflight-grant-\(suffix)"
                    let now = Date()
                    let grant = SensitiveDataGrant(
                        category: .privateKey, folder: inFlightFolder,
                        purpose: protectedGrant.purpose, createdAt: now,
                        expiresAt: now.addingTimeInterval(300),
                        origin: .localControlPanel, revoked: false
                    )
                    guard inFlightAuthority.installGrantRecord(
                        id: grantID, grant: grant, target: inFlightTarget,
                        descriptorIdentity: inFlightRoot.descriptorIdentity, now: Date()
                    ) else { return nil }
                    let operationID = UUID().uuidString.lowercased()
                    let request = ValidatedMCPToolRequest(
                        requestID: "s:remote-protected-read-inflight-\(suffix)",
                        operation: .fileRead,
                        payload: .fileRead(rootID: "home", path: "\(fixtureFolderName)/secret.pem"),
                        requestDigest: String(repeating: suffix == "cancel" ? "4" : suffix == "revoke" ? "5" : "6", count: 64)
                    )
                    guard case let .success(resolvedPlan) = await inFlightResolver.resolveProtectedRead(
                        request, locallyGeneratedOperationID: operationID,
                        peer: peer, authority: inFlightAuthority, now: Date()
                    ), let challenge = await inFlightModel.requestSecretDisclosureApproval(for: resolvedPlan.plan),
                       await inFlightCoordinator.approveLocally(challengeID: challenge.id, now: Date()) else {
                        return nil
                    }
                    let plan = resolvedPlan.plan
                    let authorization = CanonicalOperationAuthorization(
                        approvalID: challenge.id, approvalBinding: plan.requiredApprovalBinding,
                        approvalRequirement: plan.requiredApprovalRequirement, grant: plan.requiredGrant
                    )
                    guard inFlightAuthority.prepare(resolvedPlan.effect, authorization: authorization),
                          inFlightAuthority.prepareApprovedProtectedRead(
                            operationID: plan.operationID, grantID: grantID, root: plan.root,
                            descriptor: plan.descriptor, target: plan.target, purpose: plan.purpose,
                            maximumBytes: plan.maximumBytes, now: Date()
                          ),
                          await inFlightModel.noteSecretDisclosurePrepared(for: plan, challengeID: challenge.id) else {
                        return nil
                    }
                    return (plan, grantID)
                }

                for race in ["cancel", "revoke", "retire"] {
                    if let (racePlan, raceGrantID) = await makeInFlightApprovedPlan(race) {
                        let readTask = Task.detached {
                            inFlightAuthority.performProtectedRead(
                                operationID: racePlan.operationID, grantID: raceGrantID,
                                expectedRevision: racePlan.requiredGrant?.revision ?? 0,
                                offset: 0, byteCount: 8, now: Date()
                            )
                        }
                        if blockingAdapter.waitForEntry() {
                            let invalidated: Bool
                            switch race {
                            case "cancel":
                                invalidated = inFlightAuthority.cancelProtectedReadPlan(
                                    operationID: racePlan.operationID, grantID: raceGrantID
                                )
                            case "revoke":
                                invalidated = inFlightAuthority.revokeGrant(id: raceGrantID)
                            default:
                                invalidated = inFlightAuthority.applyRootTransition(
                                    retiring: [racePlan.root.id], admitting: []
                                )
                            }
                            check(invalidated, "approval-bound in-flight read accepts the \(race) invalidation")
                            blockingAdapter.resume.signal()
                            check(await readTask.value == .denied,
                                  "approval-bound in-flight \(race) discards adapter bytes after invalidation")
                            check(inFlightAuthority.discloseProtectedReadResult(
                                operationID: racePlan.operationID, grantID: raceGrantID,
                                expectedRevision: racePlan.requiredGrant?.revision ?? 0,
                                sequence: 1, now: Date()
                            ) == .denied, "approval-bound in-flight \(race) cannot disclose a staged result")
                            if race != "revoke" {
                                check(inFlightAuthority.revokeGrant(id: raceGrantID),
                                      "approval-bound in-flight \(race) fixture grant is retired before the next case")
                            }
                        } else {
                            blockingAdapter.resume.signal()
                            _ = await readTask.value
                            check(false, "approval-bound in-flight \(race) reaches the blocked syscall adapter")
                        }
                    } else {
                        check(false, "fresh locally approved plan is available for in-flight \(race) coverage")
                    }
                }
                check(blockingAdapter.calls == 3,
                      "three approval-bound in-flight race cases each invoke exactly one synthetic syscall")
            } else {
                check(false, "local approval center issues the exact protected-read disclosure challenge")
            }
        } else {
            check(false, "one exact active local grant resolves to a protected-read plan")
        }

        let invalidOperationID = await resolver.resolveProtectedRead(
            protectedRequest,
            locallyGeneratedOperationID: "remote-request-id",
            peer: peer,
            authority: authority,
            now: protectedNow
        )
        if case let .failure(error) = invalidOperationID {
            check(error == .invalidOperationID,
                  "remote correlation IDs cannot be reused as app-generated operation IDs")
        } else {
            check(false, "remote correlation IDs cannot produce protected-read plans")
        }

        let remoteUUID = UUID().uuidString.lowercased()
        let remoteUUIDRequest = ValidatedMCPToolRequest(
            requestID: remoteUUID,
            operation: .fileRead,
            payload: .fileRead(rootID: "home", path: "\(fixtureFolderName)/secret.pem"),
            requestDigest: String(repeating: "f", count: 64)
        )
        let reusedRemoteUUID = await resolver.resolveProtectedRead(
            remoteUUIDRequest,
            locallyGeneratedOperationID: remoteUUID,
            peer: peer,
            authority: authority,
            now: protectedNow
        )
        if case let .failure(error) = reusedRemoteUUID {
            check(error == .invalidOperationID,
                  "a canonical UUID-shaped remote request ID is still rejected as an operation ID")
        } else {
            check(false, "a remote UUID cannot be reused as a protected-read operation ID")
        }


        let invalidPathRequest = ValidatedMCPToolRequest(
            requestID: "s:remote-protected-read-traversal",
            operation: .fileRead,
            payload: .fileRead(rootID: "home", path: "../secret.pem"),
            requestDigest: String(repeating: "e", count: 64)
        )
        let invalidPath = await resolver.resolveProtectedRead(
            invalidPathRequest,
            locallyGeneratedOperationID: UUID().uuidString.lowercased(),
            peer: peer,
            authority: authority,
            now: protectedNow
        )
        if case let .failure(error) = invalidPath {
            check(error == .invalidRelativePath,
                  "protected-read resolver rejects traversal before descriptor resolution")
        } else {
            check(false, "protected-read traversal cannot produce a plan")
        }
    } catch {
        failed.append("protected-read resolver fixture failed: \(error)")
    }

    if failed.isEmpty {
        return "PASS: \(passed) canonical local request-plan resolver integration checks"
    }
    return "FAIL: \(failed.count)/\(passed + failed.count) canonical local request-plan resolver integration checks\n" +
        failed.map { "- \($0)" }.joined(separator: "\n")
}
#endif
