import Foundation
import ShermanStCore

#if DEBUG
func runCanonicalProtectedReadPlanChecks() -> String {
    var passed = 0
    var failed: [String] = []
    func check(_ condition: Bool, _ label: String) {
        if condition { passed += 1 } else { failed.append(label) }
    }

    let base = FileManager.default.temporaryDirectory
        .appendingPathComponent("ShermanSt-ProtectedReadPlan-\(UUID().uuidString)", isDirectory: true)
    let secrets = base.appendingPathComponent("Secrets", isDirectory: true)
    let file = secrets.appendingPathComponent("key.pem")
    do {
        try FileManager.default.createDirectory(at: secrets, withIntermediateDirectories: true)
        check(FileManager.default.createFile(atPath: file.path, contents: Data("synthetic-key".utf8)),
              "synthetic protected file is created")
        defer { try? FileManager.default.removeItem(at: base) }

        var pathBuffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard realpath(base.path, &pathBuffer) != nil else {
            return "FAIL: synthetic protected-read root could not be canonicalized"
        }
        let rootPath = String(decoding: pathBuffer.prefix { $0 != 0 }.map {
            UInt8(bitPattern: $0)
        }, as: UTF8.self)
        let descriptorRoot = try ReadOnlyDescriptorRoot.openRoot(at: rootPath)
        let root = CommitRootToken(id: "protected-read-plan-root", descriptor: descriptorRoot)
        let descriptor = try descriptorRoot.openRegularFileForProtectedRead(pathComponents: ["Secrets", "key.pem"])
        let target = ScopedLocation(rootIdentifier: root.id, pathComponents: ["Secrets", "key.pem"])
        let folder = ScopedLocation(rootIdentifier: root.id, pathComponents: ["Secrets"])
        let now = Date()
        let grant = SensitiveDataGrant(
            category: .privateKey,
            folder: folder,
            purpose: "Inspect the synthetic key metadata and content locally",
            createdAt: now,
            expiresAt: now.addingTimeInterval(300),
            origin: .localControlPanel,
            revoked: false
        )
        let authority = CanonicalCommitAuthority()
        check(authority.applyRootTransition(retiring: [], admitting: [root]),
              "protected-read plan root is admitted")
        check(authority.installGrantRecord(
            id: "protected-read-plan-grant",
            grant: grant,
            target: target,
            descriptorIdentity: root.descriptorIdentity,
            now: now
        ), "exact local grant is installed")
        let binding = authority.canonicalGrantBinding(
            id: "protected-read-plan-grant",
            target: target,
            descriptorIdentity: root.descriptorIdentity,
            now: now
        )
        guard let binding else {
            return "FAIL: authority did not return the active exact grant binding"
        }

        let digest = String(repeating: "a", count: 64)
        let operationID = UUID().uuidString.lowercased()
        guard let plan = CanonicalProtectedReadPlan(
            operationID: operationID,
            requestDigest: digest,
            root: root,
            target: target,
            descriptor: descriptor,
            grant: binding,
            destination: "authenticated-mcp-peer:synthetic-peer"
        ) else {
            return "FAIL: valid protected-read plan could not be constructed"
        }

        check(plan.kind == .protectedRead, "plan is explicitly typed as a protected read")
        check(plan.operationID == operationID && plan.requestDigest == digest,
              "plan binds the app-generated operation ID and canonical MCP request digest")
        check(plan.intentFingerprint == plan.requiredApprovalBinding?.canonicalIntentFingerprint,
              "effect intent fingerprint equals the exact disclosure approval binding fingerprint")
        check(plan.root == root && plan.root.descriptor === descriptorRoot,
              "plan retains the exact admitted root descriptor object")
        check(plan.descriptor === descriptor && plan.descriptor.rootIdentityFingerprint == root.descriptorIdentity,
              "plan retains the exact read-only file descriptor under the admitted root")
        check(plan.target == target && plan.descriptorMetadata == descriptor.metadata,
              "plan binds exact root-relative target and metadata snapshot")
        check(plan.requiredGrant == binding && plan.requiredGrant?.revision == binding.revision &&
              binding.descriptorIdentity == root.descriptorIdentity &&
              binding.descriptorIdentity != descriptor.identityFingerprint,
              "plan binds the authority grant to the root while retaining the exact file descriptor separately")
        check(plan.maximumBytes == CanonicalProtectedReadPlan.maximumBytesPerSyscall,
              "plan uses the fixed implementation byte maximum")
        check(plan.requiredApprovalRequirement == .secretDisclosure(
            destination: "authenticated-mcp-peer:synthetic-peer",
            purpose: grant.purpose
        ), "plan requires a separate local secret-disclosure approval")
        check(plan.requiredApprovalBinding == .secretDisclosure(
            secretReference: "protected-read-plan-root/Secrets/key.pem",
            secretRevision: plan.secretRevision,
            destination: "authenticated-mcp-peer:synthetic-peer",
            purpose: grant.purpose
        ), "approval binding identifies exact file revision, destination, and purpose")
        check(plan.revalidateDescriptor(), "unchanged descriptor metadata passes revalidation")

        let alternateDestination = CanonicalProtectedReadPlan(
            operationID: operationID,
            requestDigest: digest,
            root: root,
            target: target,
            descriptor: descriptor,
            grant: binding,
            destination: "authenticated-mcp-peer:other-peer"
        )
        check(alternateDestination?.planFingerprint != plan.planFingerprint,
              "changing the disclosure destination changes the immutable plan fingerprint")
        check(alternateDestination?.requiredApprovalBinding != plan.requiredApprovalBinding,
              "changing the disclosure destination requires a distinct approval binding")

        check(CanonicalProtectedReadPlan(
            operationID: operationID,
            requestDigest: digest,
            root: root,
            target: target,
            descriptor: descriptor,
            grant: binding,
            destination: "authenticated-mcp-peer:synthetic-peer",
            maximumBytes: 0
        ) == nil, "zero-byte plans are rejected")
        check(CanonicalProtectedReadPlan(
            operationID: operationID,
            requestDigest: digest,
            root: root,
            target: target,
            descriptor: descriptor,
            grant: binding,
            destination: "authenticated-mcp-peer:synthetic-peer",
            maximumBytes: CanonicalProtectedReadPlan.maximumBytesPerSyscall + 1
        ) == nil, "caller cannot increase the fixed per-syscall byte maximum")
        check(CanonicalProtectedReadPlan(
            operationID: operationID,
            requestDigest: "not-a-digest",
            root: root,
            target: target,
            descriptor: descriptor,
            grant: binding,
            destination: "authenticated-mcp-peer:synthetic-peer"
        ) == nil, "malformed request digests are rejected")
        check(CanonicalProtectedReadPlan(
            operationID: "remote-request-id",
            requestDigest: digest,
            root: root,
            target: target,
            descriptor: descriptor,
            grant: binding,
            destination: "authenticated-mcp-peer:synthetic-peer"
        ) == nil, "remote correlation IDs cannot be used as app operation IDs")
        check(CanonicalProtectedReadPlan(
            operationID: operationID,
            requestDigest: digest,
            root: root,
            target: target,
            descriptor: descriptor,
            grant: binding,
            destination: "   "
        ) == nil, "empty disclosure destinations are rejected")

        let wrongTarget = ScopedLocation(rootIdentifier: root.id, pathComponents: ["Secrets", "other.pem"])
        check(CanonicalProtectedReadPlan(
            operationID: operationID,
            requestDigest: digest,
            root: root,
            target: wrongTarget,
            descriptor: descriptor,
            grant: binding,
            destination: "authenticated-mcp-peer:synthetic-peer"
        ) == nil, "a grant for a different exact target cannot construct this plan")

        let wrongRoot = CommitRootToken(
            id: root.id,
            descriptor: try ReadOnlyDescriptorRoot.openRoot(at: rootPath)
        )
        check(CanonicalProtectedReadPlan(
            operationID: operationID,
            requestDigest: digest,
            root: wrongRoot,
            target: target,
            descriptor: descriptor,
            grant: binding,
            destination: "authenticated-mcp-peer:synthetic-peer"
        ) == nil, "a descriptor opened beneath a different root object cannot be rebound")

        let revokedGrant = CanonicalGrantBinding(
            id: binding.id,
            revision: binding.revision + 1,
            grant: SensitiveDataGrant(
                category: grant.category,
                folder: grant.folder,
                purpose: grant.purpose,
                createdAt: grant.createdAt,
                expiresAt: grant.expiresAt,
                origin: .localControlPanel,
                revoked: true
            ),
            target: target,
            descriptorIdentity: descriptor.identityFingerprint
        )
        check(CanonicalProtectedReadPlan(
            operationID: operationID,
            requestDigest: digest,
            root: root,
            target: target,
            descriptor: descriptor,
            grant: revokedGrant,
            destination: "authenticated-mcp-peer:synthetic-peer"
        ) == nil, "revoked grant records cannot construct a protected-read plan")

        let remoteGrant = CanonicalGrantBinding(
            id: binding.id,
            revision: binding.revision,
            grant: SensitiveDataGrant(
                category: grant.category,
                folder: grant.folder,
                purpose: grant.purpose,
                createdAt: grant.createdAt,
                expiresAt: grant.expiresAt,
                origin: .remoteRequest,
                revoked: false
            ),
            target: target,
            descriptorIdentity: descriptor.identityFingerprint
        )
        check(CanonicalProtectedReadPlan(
            operationID: operationID,
            requestDigest: digest,
            root: root,
            target: target,
            descriptor: descriptor,
            grant: remoteGrant,
            destination: "authenticated-mcp-peer:synthetic-peer"
        ) == nil, "remote-origin grants cannot construct a protected-read plan")

        let expiredGrant = CanonicalGrantBinding(
            id: binding.id,
            revision: binding.revision,
            grant: SensitiveDataGrant(
                category: grant.category,
                folder: grant.folder,
                purpose: grant.purpose,
                createdAt: now.addingTimeInterval(-600),
                expiresAt: now.addingTimeInterval(-300),
                origin: .localControlPanel,
                revoked: false
            ),
            target: target,
            descriptorIdentity: descriptor.identityFingerprint
        )
        check(CanonicalProtectedReadPlan(
            operationID: operationID,
            requestDigest: digest,
            root: root,
            target: target,
            descriptor: descriptor,
            grant: expiredGrant,
            destination: "authenticated-mcp-peer:synthetic-peer"
        ) == nil, "expired grant records cannot construct a protected-read plan")

        let wrongRootTarget = ScopedLocation(rootIdentifier: "other-root", pathComponents: target.pathComponents)
        check(CanonicalProtectedReadPlan(
            operationID: operationID,
            requestDigest: digest,
            root: root,
            target: wrongRootTarget,
            descriptor: descriptor,
            grant: binding,
            destination: "authenticated-mcp-peer:synthetic-peer"
        ) == nil, "target root identifiers must match the exact admitted root")

        try FileHandle(forWritingTo: file).write(contentsOf: Data("-changed".utf8))
        check(!plan.revalidateDescriptor(),
              "in-place file metadata changes invalidate the locally approved content revision")

        let pathTargetFile = secrets.appendingPathComponent("path-replacement.pem")
        let movedPathTargetFile = secrets.appendingPathComponent("path-replacement-moved.pem")
        check(FileManager.default.createFile(atPath: pathTargetFile.path, contents: Data("path-version-one".utf8)),
              "path-replacement fixture file is created")
        let pathDescriptor = try descriptorRoot.openRegularFileForProtectedRead(pathComponents: ["Secrets", "path-replacement.pem"])
        let pathTarget = ScopedLocation(rootIdentifier: root.id, pathComponents: ["Secrets", "path-replacement.pem"])
        let pathGrant = SensitiveDataGrant(
            category: .privateKey,
            folder: folder,
            purpose: grant.purpose,
            createdAt: now,
            expiresAt: now.addingTimeInterval(300),
            origin: .localControlPanel,
            revoked: false
        )
        check(authority.installGrantRecord(
            id: "protected-read-path-grant",
            grant: pathGrant,
            target: pathTarget,
            descriptorIdentity: root.descriptorIdentity,
            now: now
        ), "path-replacement exact grant is installed")
        let pathBinding = authority.canonicalGrantBinding(
            id: "protected-read-path-grant",
            target: pathTarget,
            descriptorIdentity: root.descriptorIdentity,
            now: now
        )
        if let pathBinding,
           let pathPlan = CanonicalProtectedReadPlan(
                operationID: UUID().uuidString.lowercased(),
                requestDigest: digest,
                root: root,
                target: pathTarget,
                descriptor: pathDescriptor,
                grant: pathBinding,
                destination: "authenticated-mcp-peer:synthetic-peer"
           ) {
            check(pathPlan.revalidateDescriptor(), "unchanged path resolves to the exact pinned file object")
            try FileManager.default.moveItem(at: pathTargetFile, to: movedPathTargetFile)
            check(FileManager.default.createFile(atPath: pathTargetFile.path, contents: Data("path-version-two".utf8)),
                  "same-path replacement is created after plan approval")
            check(!pathPlan.revalidateDescriptor(),
                  "same-path replacement invalidates the approved protected-read plan")
        } else {
            failed.append("path-replacement protected-read plan could not be prepared")
        }
    } catch {
        failed.append("synthetic protected-read plan fixture failed: \(error)")
    }

    if failed.isEmpty {
        return "PASS: \(passed) canonical protected-read plan checks"
    }
    return "FAIL: \(failed.count)/\(passed + failed.count) canonical protected-read plan checks\n" +
        failed.map { "- \($0)" }.joined(separator: "\n")
}
#endif
