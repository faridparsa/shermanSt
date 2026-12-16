import Darwin
import Foundation
import ShermanStCore

#if DEBUG
func runCanonicalMetadataListingPlanChecks() -> String {
    var passed = 0
    var failed: [String] = []
    func check(_ condition: Bool, _ label: String) {
        if condition { passed += 1 } else { failed.append(label) }
    }

    let base = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
        .appendingPathComponent("shermanst-metadata-plan-\(UUID().uuidString)", isDirectory: true)
    let nested = base.appendingPathComponent("nested", isDirectory: true)
    let link = base.appendingPathComponent("nested-link", isDirectory: true)
    do {
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: nested)
        defer { try? FileManager.default.removeItem(at: base) }

        let descriptorRoot = try ReadOnlyDescriptorRoot.openRoot(at: base.path)
        let root = CommitRootToken(
            id: "synthetic-root-\(UUID().uuidString)",
            descriptor: descriptorRoot
        )
        let operationID = UUID().uuidString
        let rootPlan = CanonicalMetadataListingPlan(
            operationID: operationID,
            intentFingerprint: "synthetic-file-list-intent",
            root: root,
            descriptorRoot: descriptorRoot,
            pathComponents: []
        )
        let nestedPlan = CanonicalMetadataListingPlan(
            operationID: operationID,
            intentFingerprint: "synthetic-file-list-intent",
            root: root,
            descriptorRoot: descriptorRoot,
            pathComponents: ["nested"]
        )

        check(rootPlan != nil, "empty relative path opens the admitted root directory")
        check(nestedPlan != nil, "canonical descendant directory opens beneath the admitted root")
        check(rootPlan?.kind == .metadataOperation && nestedPlan?.kind == .metadataOperation,
              "listing plans use the metadata-operation effect family")
        check(rootPlan?.directory.metadata.kind == .directory && nestedPlan?.directory.metadata.kind == .directory,
              "plans retain opened directory descriptors, not path-only references")
        check(rootPlan?.revalidateTarget() == true && nestedPlan?.revalidateTarget() == true,
              "root and nested target descriptors revalidate against their original relative paths")
        check(nestedPlan?.directory.rootIdentityFingerprint == root.descriptorIdentity,
              "opened target descriptor is bound to the exact root identity")
        check(rootPlan?.planFingerprint != nestedPlan?.planFingerprint,
              "plan fingerprint binds the relative target path and descriptor identity")
        check(nestedPlan?.requiredApprovalBinding == nil &&
              nestedPlan?.requiredApprovalRequirement == nil &&
              nestedPlan?.requiredGrant == nil,
              "metadata-only listing plan does not invent approval or sensitive grant")
        check(
            CanonicalMetadataListingPlan(
                operationID: "invalid",
                intentFingerprint: "intent",
                root: root,
                descriptorRoot: descriptorRoot,
                pathComponents: ["nested"]
            ) == nil,
            "invalid operation ID is rejected"
        )
        check(
            CanonicalMetadataListingPlan(
                operationID: operationID,
                intentFingerprint: "",
                root: root,
                descriptorRoot: descriptorRoot,
                pathComponents: ["nested"]
            ) == nil,
            "empty intent fingerprint is rejected"
        )
        check(
            CanonicalMetadataListingPlan(
                operationID: operationID,
                intentFingerprint: "intent",
                root: root,
                descriptorRoot: descriptorRoot,
                pathComponents: [".."]
            ) == nil,
            "parent traversal component is rejected"
        )
        check(
            CanonicalMetadataListingPlan(
                operationID: operationID,
                intentFingerprint: "intent",
                root: root,
                descriptorRoot: descriptorRoot,
                pathComponents: ["nested-link"]
            ) == nil,
            "symlinked directory is rejected by descriptor-relative no-follow open"
        )
        let substitutedRoot = try ReadOnlyDescriptorRoot.openRoot(at: base.path)
        let mismatched = CanonicalMetadataListingPlan(
            operationID: operationID,
            intentFingerprint: "intent",
            root: root,
            descriptorRoot: substitutedRoot,
            pathComponents: ["nested"]
        )
        check(mismatched == nil, "a different descriptor object cannot substitute for the root token")

        if let nestedPlan {
            let moved = base.appendingPathComponent("moved", isDirectory: true)
            try FileManager.default.moveItem(at: nested, to: moved)
            try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
            check(!nestedPlan.revalidateTarget(), "replacement directory at the same relative path invalidates the pinned plan")
        } else {
            check(false, "nested plan remains available for replacement revalidation")
        }
    } catch {
        failed.append("synthetic directory fixture setup failed: \(error)")
    }

    if failed.isEmpty {
        return "PASS: \(passed) canonical metadata-listing plan checks"
    }
    return "FAIL: \(failed.count)/\(passed + failed.count) canonical metadata-listing plan checks\n" +
        failed.map { "- \($0)" }.joined(separator: "\n")
}
#endif
