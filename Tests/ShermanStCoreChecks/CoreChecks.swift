import Foundation
import ShermanStCore

func require(_ condition: Bool, _ message: String) {
    guard condition else {
        fputs("FAIL: \(message)\n", stderr)
        exit(EXIT_FAILURE)
    }
}

@main
struct ShermanStCoreChecks {
    static func main() async {
        let snapshot = AppSnapshot.initial
        require(snapshot.connectionState == .notConfigured, "initial connection must be not configured")
        require(snapshot.connectionState != .connected, "initial connection must not claim online state")
        require(snapshot.activityCount == 0, "initial activity count must be zero")
        require(!snapshot.capabilities.isEmpty, "initial capability list must be present")
        require(snapshot.capabilities.allSatisfy { $0.state == .notImplemented }, "all first-release capabilities must be marked not implemented")
        let identifiers = snapshot.capabilities.map(\.id)
        require(Set(identifiers).count == identifiers.count, "capability identifiers must be unique")

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let folder = ScopedLocation(rootIdentifier: "home-root", pathComponents: ["Users", "tester", "vault"])
        let child = ScopedLocation(rootIdentifier: "home-root", pathComponents: ["Users", "tester", "vault", "nested", "item.txt"])
        let siblingPrefixTrap = ScopedLocation(rootIdentifier: "home-root", pathComponents: ["Users", "tester", "vault-backup", "secret.txt"])
        let validGrant = SensitiveDataGrant(
            category: .password,
            folder: folder,
            purpose: "inspect requested credential metadata",
            createdAt: now.addingTimeInterval(-60),
            expiresAt: now.addingTimeInterval(OperationPolicy.maximumGrantLifetime - 60),
            origin: .localControlPanel
        )

        func evaluate(
            _ intent: OperationIntent,
            target: ScopedLocation? = nil,
            purpose: String? = nil,
            grant: SensitiveDataGrant? = nil,
            approvalAvailable: Bool = true
        ) -> PolicyDecision {
            OperationPolicy.evaluate(
                OperationContext(
                    intent: intent,
                    target: target,
                    purpose: purpose,
                    grant: grant,
                    localApprovalAvailable: approvalAvailable
                ),
                now: now
            )
        }

        require(evaluate(.routine) == .allow, "routine operations proceed without approval")
        require(evaluate(.moveToTrash) == .allow, "moving to Trash does not require permanent-deletion approval")
        require(evaluate(.permanentDelete) == .requireLocalApproval(.permanentDeletion), "permanent deletion requires local approval")
        require(evaluate(.permanentDelete, approvalAvailable: false) == .deny(.approvalInterfaceUnavailable), "permanent deletion fails closed if approval UI is unavailable")
        require(evaluate(.uncertainDestructiveEffect(summary: "command effect cannot be established")) == .requireLocalApproval(.uncertainDestructiveEffect(summary: "command effect cannot be established")), "uncertain destructive effects require local approval")
        require(evaluate(.criticalSecuritySettingChange(setting: "Firewall")) == .requireLocalApproval(.criticalSecuritySetting(setting: "Firewall")), "critical security changes require approval")
        require(evaluate(.criticalSecuritySettingChange(setting: "  ")) == .deny(.missingCriticalSettingName), "critical-setting approval cannot omit the setting name")
        require(evaluate(.uncertainDestructiveEffect(summary: "  ")) == .deny(.missingDestructiveSummary), "uncertain destructive action must identify its effect for local review")
        require(evaluate(.sensitiveRead(category: .password), target: child, purpose: "inspect requested credential metadata") == .requireLocalGrant(category: .password), "sensitive read without grant requires a local scoped grant")
        require(evaluate(.sensitiveRead(category: .password), target: child, purpose: "inspect requested credential metadata", approvalAvailable: false) == .deny(.approvalInterfaceUnavailable), "sensitive grant flow fails closed when local approval UI is unavailable")
        require(evaluate(.sensitiveRead(category: .password), target: child, purpose: "inspect requested credential metadata", grant: validGrant) == .allow, "matching, current grant allows in-scope read")
        require(evaluate(.sensitiveRead(category: .password), target: siblingPrefixTrap, purpose: "inspect requested credential metadata", grant: validGrant) == .deny(.grantScopeMismatch), "component-wise containment rejects sibling prefix")
        require(evaluate(.sensitiveRead(category: .privateKey), target: child, purpose: "inspect requested credential metadata", grant: validGrant) == .deny(.grantCategoryMismatch), "password grant does not authorize private-key access")
        require(evaluate(.sensitiveRead(category: .password), target: child, purpose: "different purpose", grant: validGrant) == .deny(.grantPurposeMismatch), "grant purpose is exact")
        let emptyPurposeGrant = SensitiveDataGrant(category: .password, folder: folder, purpose: " ", createdAt: validGrant.createdAt, expiresAt: validGrant.expiresAt, origin: .localControlPanel)
        require(evaluate(.sensitiveRead(category: .password), target: child, purpose: " ", grant: emptyPurposeGrant) == .deny(.grantPurposeMismatch), "sensitive grant cannot have an empty purpose")
        let remoteGrant = SensitiveDataGrant(category: .password, folder: folder, purpose: validGrant.purpose, createdAt: validGrant.createdAt, expiresAt: validGrant.expiresAt, origin: .remoteRequest)
        require(evaluate(.sensitiveRead(category: .password), target: child, purpose: validGrant.purpose, grant: remoteGrant) == .deny(.grantNotLocallyConfirmed), "remote-origin grant cannot authorize sensitive access")
        let revokedGrant = SensitiveDataGrant(category: .password, folder: folder, purpose: validGrant.purpose, createdAt: validGrant.createdAt, expiresAt: validGrant.expiresAt, origin: .localControlPanel, revoked: true)
        require(evaluate(.sensitiveRead(category: .password), target: child, purpose: validGrant.purpose, grant: revokedGrant) == .deny(.grantRevoked), "revoked grant is denied")
        let expiredGrant = SensitiveDataGrant(category: .password, folder: folder, purpose: validGrant.purpose, createdAt: now.addingTimeInterval(-100), expiresAt: now, origin: .localControlPanel)
        require(evaluate(.sensitiveRead(category: .password), target: child, purpose: validGrant.purpose, grant: expiredGrant) == .deny(.grantExpired), "grant expires at the exact expiry instant")
        let futureGrant = SensitiveDataGrant(category: .password, folder: folder, purpose: validGrant.purpose, createdAt: now.addingTimeInterval(10), expiresAt: now.addingTimeInterval(100), origin: .localControlPanel)
        require(evaluate(.sensitiveRead(category: .password), target: child, purpose: validGrant.purpose, grant: futureGrant) == .deny(.grantNotYetValid), "future-dated grant is not yet valid")
        let overlongGrant = SensitiveDataGrant(category: .password, folder: folder, purpose: validGrant.purpose, createdAt: now.addingTimeInterval(-60), expiresAt: now.addingTimeInterval(OperationPolicy.maximumGrantLifetime + 1), origin: .localControlPanel)
        require(evaluate(.sensitiveRead(category: .password), target: child, purpose: validGrant.purpose, grant: overlongGrant) == .deny(.invalidGrantLifetime), "grant lifetime cannot exceed 30 days")
        let malformedTarget = ScopedLocation(rootIdentifier: "home-root", pathComponents: ["Users", "tester", "..", "outside"])
        require(evaluate(.sensitiveRead(category: .password), target: malformedTarget, purpose: validGrant.purpose, grant: validGrant) == .deny(.missingSensitiveTarget), "noncanonical path components are rejected")
        require(evaluate(.sensitiveRead(category: .password), purpose: validGrant.purpose, grant: validGrant) == .deny(.missingSensitiveTarget), "sensitive read without a target is denied")
        require(evaluate(.secretDisclosure(destination: "ChatGPT conversation", purpose: "answer user request")) == .requireLocalApproval(.secretDisclosure(destination: "ChatGPT conversation", purpose: "answer user request")), "secret disclosure always requires separate just-in-time approval")
        require(evaluate(.secretDisclosure(destination: "", purpose: "answer user request")) == .deny(.missingSecretDisclosureDetails), "secret disclosure requires exact destination and purpose")
        require(evaluate(.secretDisclosure(destination: "ChatGPT conversation", purpose: "answer user request"), approvalAvailable: false) == .deny(.approvalInterfaceUnavailable), "secret disclosure fails closed if approval UI is unavailable")

        let deletionBinding = ApprovalBinding.deletionManifest(digest: "synthetic-manifest-sha256", itemCount: 3, totalBytes: 4096, targetSummaries: ["/Users/tester/a.txt", "/Users/tester/b.txt", "/Users/tester/folder/c.txt"])
        let missingTargetSummary = ApprovalChallenge(id: "approval-no-targets", requestID: "request-no-targets", requirement: .permanentDeletion, binding: .deletionManifest(digest: "manifest", itemCount: 1, totalBytes: 10, targetSummaries: []), issuedAt: now, expiresAt: now.addingTimeInterval(30))
        require(!(await OneUseApprovalLedger().issue(missingTargetSummary)), "deletion approval requires exact target summaries")
        let countMismatchSummary = ApprovalChallenge(id: "approval-count-mismatch", requestID: "request-count-mismatch", requirement: .permanentDeletion, binding: .deletionManifest(digest: "manifest", itemCount: 2, totalBytes: 10, targetSummaries: ["/Users/tester/a"]), issuedAt: now, expiresAt: now.addingTimeInterval(30))
        require(!(await OneUseApprovalLedger().issue(countMismatchSummary)), "deletion target summary count must match the enumerated manifest")
        let blankTargetSummary = ApprovalChallenge(id: "approval-blank-target", requestID: "request-blank-target", requirement: .permanentDeletion, binding: .deletionManifest(digest: "manifest", itemCount: 1, totalBytes: 10, targetSummaries: [" "]), issuedAt: now, expiresAt: now.addingTimeInterval(30))
        require(!(await OneUseApprovalLedger().issue(blankTargetSummary)), "deletion approval rejects blank target summaries")
        let challenge = ApprovalChallenge(id: "approval-001", requestID: "request-001", requirement: .permanentDeletion, binding: deletionBinding, issuedAt: now, expiresAt: now.addingTimeInterval(90))
        let approvalAuthority = CanonicalCommitAuthority()
        let ledger = OneUseApprovalLedger(authority: approvalAuthority)
        let secondLedgerFacade = OneUseApprovalLedger(authority: approvalAuthority)
        require(await ledger.issue(challenge), "well-formed short-lived challenge is issued")
        let duplicateAcrossFacade = ApprovalChallenge(id: "approval-duplicate-facade", requestID: challenge.requestID, requirement: challenge.requirement, binding: challenge.binding, issuedAt: now, expiresAt: now.addingTimeInterval(60))
        require(!(await secondLedgerFacade.issue(duplicateAcrossFacade)), "separate ledger façades share one canonical request-issuance state")
        let wrongKindChallenge = ApprovalChallenge(id: "approval-wrong-kind", requestID: "request-kind", requirement: .permanentDeletion, binding: .secretDisclosure(secretReference: "secret-1", secretRevision: "revision-1", destination: "ChatGPT", purpose: "answer"), issuedAt: now, expiresAt: now.addingTimeInterval(30))
        require(!(await ledger.issue(wrongKindChallenge)), "approval requirement cannot be paired with a different binding type")
        let wrongSettingChallenge = ApprovalChallenge(id: "approval-wrong-setting", requestID: "request-setting", requirement: .criticalSecuritySetting(setting: "Firewall"), binding: .criticalSetting(name: "Remote Login", requestedValueSummary: "Turn Remote Login off", requestedValueFingerprint: "disabled"), issuedAt: now, expiresAt: now.addingTimeInterval(30))
        require(!(await ledger.issue(wrongSettingChallenge)), "critical-setting approval must bind the exact setting name")
        let wrongDisclosureChallenge = ApprovalChallenge(id: "approval-wrong-disclosure", requestID: "request-disclosure", requirement: .secretDisclosure(destination: "ChatGPT", purpose: "answer"), binding: .secretDisclosure(secretReference: "secret-1", secretRevision: "revision-1", destination: "ChatGPT", purpose: "different purpose"), issuedAt: now, expiresAt: now.addingTimeInterval(30))
        require(!(await ledger.issue(wrongDisclosureChallenge)), "secret-disclosure approval must bind exact destination and purpose")
        require(!(await ledger.approveLocally(challengeID: challenge.id, requestID: "other-request", binding: deletionBinding, now: now)), "approval cannot be transferred to another request")
        let changedManifest = ApprovalBinding.deletionManifest(digest: "different-manifest", itemCount: 3, totalBytes: 4096, targetSummaries: ["/Users/tester/a.txt", "/Users/tester/b.txt", "/Users/tester/folder/c.txt"])
        require(!(await ledger.approveLocally(challengeID: challenge.id, requestID: challenge.requestID, binding: changedManifest, now: now)), "approval cannot be granted for a changed target manifest")
        let changedTargetList = ApprovalBinding.deletionManifest(digest: "synthetic-manifest-sha256", itemCount: 3, totalBytes: 4096, targetSummaries: ["/Users/tester/a.txt", "/Users/tester/replaced.txt", "/Users/tester/folder/c.txt"])
        require(!(await ledger.approveLocally(challengeID: challenge.id, requestID: challenge.requestID, binding: changedTargetList, now: now)), "approval binds the exact visible target list as well as the manifest digest")
        require(await ledger.approveLocally(challengeID: challenge.id, requestID: challenge.requestID, binding: deletionBinding, now: now), "exact local approval marks the challenge approved")
        require(!(await ledger.consume(challengeID: challenge.id, requestID: challenge.requestID, binding: changedManifest, now: now.addingTimeInterval(1))), "changed target manifest cannot consume an approval")
        require(await ledger.consume(challengeID: challenge.id, requestID: challenge.requestID, binding: deletionBinding, now: now.addingTimeInterval(1)), "exact approval is consumable once")
        require(!(await ledger.consume(challengeID: challenge.id, requestID: challenge.requestID, binding: deletionBinding, now: now.addingTimeInterval(2))), "consumed approval cannot be replayed")
        let longChallenge = ApprovalChallenge(id: "approval-long", requestID: "request-002", requirement: .permanentDeletion, binding: deletionBinding, issuedAt: now, expiresAt: now.addingTimeInterval(OneUseApprovalLedger.maximumChallengeLifetime + 1))
        require(!(await ledger.issue(longChallenge)), "approval challenge lifetime is capped at 120 seconds")
        let expiredChallenge = ApprovalChallenge(id: "approval-expired", requestID: "request-003", requirement: .permanentDeletion, binding: deletionBinding, issuedAt: now, expiresAt: now.addingTimeInterval(10))
        require(await ledger.issue(expiredChallenge), "short-lived expiry fixture is accepted")
        require(!(await ledger.approveLocally(challengeID: expiredChallenge.id, requestID: expiredChallenge.requestID, binding: deletionBinding, now: now.addingTimeInterval(10))), "approval at expiry instant is denied")
        let invalidatedChallenge = ApprovalChallenge(id: "approval-invalidated", requestID: "request-004", requirement: .permanentDeletion, binding: deletionBinding, issuedAt: now, expiresAt: now.addingTimeInterval(30))
        require(await ledger.issue(invalidatedChallenge), "invalidation fixture is accepted")
        await secondLedgerFacade.invalidate(challengeID: invalidatedChallenge.id)
        require(!(await ledger.approveLocally(challengeID: invalidatedChallenge.id, requestID: invalidatedChallenge.requestID, binding: deletionBinding, now: now)), "invalidated challenge cannot be approved")
        let secretBinding = ApprovalBinding.secretDisclosure(secretReference: "secret-ref-1", secretRevision: "revision-A", destination: "ChatGPT conversation", purpose: "answer the current request")
        let secretChallenge = ApprovalChallenge(id: "approval-secret", requestID: "request-secret", requirement: .secretDisclosure(destination: "ChatGPT conversation", purpose: "answer the current request"), binding: secretBinding, issuedAt: now, expiresAt: now.addingTimeInterval(60))
        require(await ledger.issue(secretChallenge), "per-secret disclosure challenge is accepted")
        require(await ledger.approveLocally(challengeID: secretChallenge.id, requestID: secretChallenge.requestID, binding: secretBinding, now: now), "per-secret disclosure is locally approved")
        let changedSecret = ApprovalBinding.secretDisclosure(secretReference: "secret-ref-1", secretRevision: "revision-B", destination: "ChatGPT conversation", purpose: "answer the current request")
        require(!(await ledger.consume(challengeID: secretChallenge.id, requestID: secretChallenge.requestID, binding: changedSecret, now: now.addingTimeInterval(1))), "secret replacement invalidates the earlier disclosure approval")
        require(await ledger.consume(challengeID: secretChallenge.id, requestID: secretChallenge.requestID, binding: secretBinding, now: now.addingTimeInterval(1)), "unchanged secret can be disclosed only to the approved destination and purpose")
        let missingSettingSummary = ApprovalChallenge(id: "approval-no-setting-summary", requestID: "request-no-setting-summary", requirement: .criticalSecuritySetting(setting: "Firewall"), binding: .criticalSetting(name: "Firewall", requestedValueSummary: " ", requestedValueFingerprint: "hash"), issuedAt: now, expiresAt: now.addingTimeInterval(30))
        require(!(await OneUseApprovalLedger().issue(missingSettingSummary)), "critical-setting approval requires a human-readable requested-value summary")
        let settingBinding = ApprovalBinding.criticalSetting(name: "Firewall", requestedValueSummary: "Enable firewall", requestedValueFingerprint: "enabled")
        let settingChallenge = ApprovalChallenge(id: "approval-setting", requestID: "request-setting-2", requirement: .criticalSecuritySetting(setting: "Firewall"), binding: settingBinding, issuedAt: now, expiresAt: now.addingTimeInterval(60))
        require(await ledger.issue(settingChallenge), "critical-setting challenge is accepted")
        require(await ledger.approveLocally(challengeID: settingChallenge.id, requestID: settingChallenge.requestID, binding: settingBinding, now: now), "critical-setting change is locally approved")
        let changedSetting = ApprovalBinding.criticalSetting(name: "Firewall", requestedValueSummary: "Disable firewall", requestedValueFingerprint: "disabled")
        require(!(await ledger.consume(challengeID: settingChallenge.id, requestID: settingChallenge.requestID, binding: changedSetting, now: now.addingTimeInterval(1))), "changed security-setting value invalidates the earlier approval")
        let concurrentBinding = ApprovalBinding.criticalSetting(name: "Remote Login", requestedValueSummary: "Turn Remote Login off", requestedValueFingerprint: "disabled")
        let concurrentChallenge = ApprovalChallenge(id: "approval-concurrent", requestID: "request-concurrent", requirement: .criticalSecuritySetting(setting: "Remote Login"), binding: concurrentBinding, issuedAt: now, expiresAt: now.addingTimeInterval(60))
        require(await ledger.issue(concurrentChallenge), "concurrent-consumption fixture is accepted")
        require(await ledger.approveLocally(challengeID: concurrentChallenge.id, requestID: concurrentChallenge.requestID, binding: concurrentBinding, now: now), "concurrent-consumption fixture is approved")
        async let firstConsume = ledger.consume(challengeID: concurrentChallenge.id, requestID: concurrentChallenge.requestID, binding: concurrentBinding, now: now.addingTimeInterval(1))
        async let secondConsume = ledger.consume(challengeID: concurrentChallenge.id, requestID: concurrentChallenge.requestID, binding: concurrentBinding, now: now.addingTimeInterval(1))
        let concurrentResults = await (firstConsume, secondConsume)
        require(concurrentResults.0 != concurrentResults.1, "actor ledger permits exactly one concurrent consumption")

        var lifecycle = OperationLifecycle(requestID: "lifecycle-001", createdAt: now)
        require(lifecycle.state == .received, "new operation lifecycle begins received")
        require(lifecycle.transition(to: .running, at: now.addingTimeInterval(1)) == .failure(.invalidTransition), "operation cannot bypass validation and queue")
        require(lifecycle.transition(to: .validated, at: now.addingTimeInterval(1), sanitizedSummary: "Request validated") == .success(true), "validated state follows receipt")
        require(lifecycle.transition(to: .awaitingLocalApproval, at: now.addingTimeInterval(2)) == .success(true), "validated operation may await local approval")
        require(lifecycle.transition(to: .running, at: now.addingTimeInterval(3)) == .failure(.invalidTransition), "approval-gated operation cannot run before returning to queue")
        require(lifecycle.transition(to: .queued, at: now.addingTimeInterval(3)) == .success(true), "approved operation can return to queue")
        require(lifecycle.transition(to: .running, at: now.addingTimeInterval(4)) == .success(true), "queued operation can start")
        require(lifecycle.transition(to: .cancelling, at: now.addingTimeInterval(5)) == .success(true), "running operation enters cancellation before stopping")
        require(lifecycle.transition(to: .cancelled, at: now.addingTimeInterval(6)) == .success(true) && lifecycle.state.isTerminal, "cancellation reaches a terminal state")
        require(lifecycle.transition(to: .running, at: now.addingTimeInterval(7)) == .failure(.alreadyTerminal), "terminal operation cannot restart")
        var completionRaceLifecycle = OperationLifecycle(requestID: "lifecycle-004", createdAt: now)
        require(completionRaceLifecycle.transition(to: .validated, at: now.addingTimeInterval(1)) == .success(true), "completion-race fixture validates")
        require(completionRaceLifecycle.transition(to: .queued, at: now.addingTimeInterval(2)) == .success(true), "completion-race fixture queues")
        require(completionRaceLifecycle.transition(to: .running, at: now.addingTimeInterval(3)) == .success(true), "completion-race fixture starts")
        require(completionRaceLifecycle.transition(to: .cancelling, at: now.addingTimeInterval(4)) == .success(true), "completion-race fixture observes cancellation")
        require(completionRaceLifecycle.transition(to: .succeeded, at: now.addingTimeInterval(5)) == .success(true), "verified completion may win a cancellation race")
        var regressingLifecycle = OperationLifecycle(requestID: "lifecycle-002", createdAt: now)
        require(regressingLifecycle.transition(to: .validated, at: now.addingTimeInterval(-1)) == .failure(.timestampRegression), "lifecycle timestamps cannot move backwards")
        let result = OperationResult(requestID: "lifecycle-003", outcome: .partiallyCompleted, code: .timedOut, sanitizedSummary: "Task stopped at its execution deadline", exitCode: 124, outputTruncated: true, completedSteps: 2, totalSteps: 4, terminalStartupMode: .userZshEnvironment, finishedAt: now)
        require(result.outcome == .partiallyCompleted && result.outputTruncated && result.completedSteps == 2, "operation result retains truthful bounded completion metadata")
        require(result.terminalStartupMode == .userZshEnvironment, "operation result preserves explicit user .zshenv execution provenance")

        let grantStoreChecks = await runSensitiveGrantStoreChecks(now: now)
        print("PASS: \(grantStoreChecks) sensitive-grant-store invariants")

        let grantCoordinatorChecks = await runSensitiveGrantCoordinatorChecks(now: now)
        print("PASS: \(grantCoordinatorChecks) sensitive-grant-coordinator invariants")

        let deletionManifestChecks = await runDeletionManifestChecks()
        print("PASS: \(deletionManifestChecks) deletion-manifest invariants")

        let terminalChecks = runTerminalClassifierChecks()
        print("PASS: \(terminalChecks) terminal-classifier invariants")

        let terminalEnvironmentChecks = runTerminalEnvironmentPolicyChecks()
        print("PASS: \(terminalEnvironmentChecks) terminal-environment-policy invariants")

        let classifierChecks = runSensitiveClassifierChecks()
        print("PASS: \(classifierChecks) sensitive-classifier invariants")

        let requestChecks = runRemoteRequestChecks()
        print("PASS: \(requestChecks) remote-request-envelope invariants")

        print("PASS: 6 app-state invariants")
        print("PASS: 25 operation-policy invariants")
        print("PASS: 28 one-use approval-ledger invariants")
        print("PASS: 13 operation-lifecycle/result invariants")

        let rootScopedOperationChecks = await runRootScopedOperationCoordinatorChecks()
        require(rootScopedOperationChecks > 0, "root-scoped operation coordinator checks must pass")
        print("PASS: \(rootScopedOperationChecks) root-scoped operation coordinator invariants")

        let canonicalCommitChecks = runCanonicalCommitAuthorityChecks()
        print("PASS: \(canonicalCommitChecks) canonical commit-authority invariants")

        let tunnelPeerChecks = runCanonicalTunnelPeerChecks()
        print("PASS: \(tunnelPeerChecks) canonical tunnel-peer invariants")
        let replayLedgerChecks = runCanonicalReplayLedgerChecks()
        print("PASS: \(replayLedgerChecks) canonical replay-ledger invariants")
        let tunnelProfileChecks = runTunnelClientProfileChecks()
        print("PASS: \(tunnelProfileChecks) tunnel-client profile invariants")
        let tunnelHandshakeChecks = runTunnelPeerHandshakeChecks()
        print("PASS: \(tunnelHandshakeChecks) tunnel-peer handshake invariants")
        let tunnelControlFrameChecks = runTunnelPeerControlFrameChecks()
        print("PASS: \(tunnelControlFrameChecks) tunnel-peer control-frame invariants")
        let mcpAdmissionChecks = runCanonicalMCPRequestAdmissionChecks()
        print("PASS: \(mcpAdmissionChecks) canonical MCP request-admission invariants")
        let guiSessionChecks = await runSupervisedGUISessionChecks()
        print("PASS: \(guiSessionChecks) supervised-gui-session invariants")
        let agentVMChecks = runAgentVMProtocolChecks()
        print("PASS: \(agentVMChecks) agent-vm-protocol invariants")
        let projectWorkspaceChecks = runProjectWorkspaceStoreChecks()
        print("PASS: \(projectWorkspaceChecks) project-workspace-store invariants")
        let multiVMChecks = runMultiVMCatalogChecks()
        print("PASS: \(multiVMChecks) multi-vm-catalog invariants")
        let aiClientCatalogChecks = runAIClientConnectionCatalogChecks()
        print("PASS: \(aiClientCatalogChecks) ai-client-catalog invariants")
        let docSearchChecks = runDocumentationSearchIndexChecks()
        print("PASS: \(docSearchChecks) documentation-search-index invariants")
        let profileScopeChecks = await runProfileScopeChecks()
        print("PASS: \(profileScopeChecks) profile-scope isolation & routing invariants")
        let wave1Checks = runGUIPrimitivesAndGeometryChecks()
        print("PASS: \(wave1Checks) wave1-gui-primitives-geometry invariants")
        let wave2Checks = runWave2BrowserFilesTerminalChecks()
        print("PASS: \(wave2Checks) wave2-browser-files-terminal invariants")
        let wave3Checks = runWave3AuditUpdatePlatformChecks()
        print("PASS: \(wave3Checks) wave3-audit-update-platform invariants")
        let settingsBundleChecks = runSettingsBundleChecks()
        print("PASS: \(settingsBundleChecks) settings-bundle invariants")
        let adminCLIProtocolChecks = runAdminCLIProtocolChecks()
        print("PASS: \(adminCLIProtocolChecks) admin-cli-protocol invariants")
        let policyProposalChecks = runPolicyProposalChecks()
        print("PASS: \(policyProposalChecks) policy-proposal invariants")
        let deterministicTranslatorChecks = runDeterministicPolicyTranslatorChecks()
        print("PASS: \(deterministicTranslatorChecks) deterministic-policy-translator invariants")
        let assistantCommandChecks = runAssistantCommandSchemaChecks()
        print("PASS: \(assistantCommandChecks) assistant-command-schema invariants")
    }
}
