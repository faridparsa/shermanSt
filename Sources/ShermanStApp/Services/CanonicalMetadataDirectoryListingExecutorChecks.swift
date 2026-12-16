import Foundation
import ShermanStCore

#if DEBUG
func runCanonicalMetadataDirectoryListingExecutorChecks() -> String {
    var passed = 0
    var failed: [String] = []
    func check(_ condition: Bool, _ label: String) {
        if condition { passed += 1 } else { failed.append(label) }
    }

    let base = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
        .appendingPathComponent("shermanst-listing-executor-\(UUID().uuidString)", isDirectory: true)
    let nested = base.appendingPathComponent("nested", isDirectory: true)
    let file = base.appendingPathComponent("sample.txt")
    let link = base.appendingPathComponent("sample-link")
    do {
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        check(FileManager.default.createFile(atPath: file.path, contents: Data("synthetic".utf8)),
              "synthetic file entry is created")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        defer { try? FileManager.default.removeItem(at: base) }

        let descriptorRoot = try ReadOnlyDescriptorRoot.openRoot(at: base.path)
        let root = CommitRootToken(
            id: "synthetic-listing-root-\(UUID().uuidString)",
            descriptor: descriptorRoot
        )
        let plan = CanonicalMetadataListingPlan(
            operationID: UUID().uuidString,
            intentFingerprint: "synthetic-listing-request-digest",
            root: root,
            descriptorRoot: descriptorRoot,
            pathComponents: []
        )
        guard let plan else {
            return "FAIL: metadata listing plan fixture could not be constructed"
        }

        let enumerator = MountedVolumeDirectoryEnumerator()
        check(enumerator.maximumEntries == 100_000, "metadata enumerator uses the configured bounded entry limit")
        let diagnosticDirectory = try descriptorRoot.openRootDirectory()
        let diagnosticEntries = try enumerator.readEntries(from: diagnosticDirectory, isGenerationActive: { true })
        check(diagnosticEntries.count == 3, "shared getattrlistbulk parser reads exactly the three synthetic entries")
        let result = try enumerator.enumerateDirectory(plan: plan, isRootCurrent: { true })
        check(result.operationID == plan.operationID, "result retains the canonical operation ID")
        check(result.rootIdentifier == root.id, "result retains the canonical root identifier")
        check(result.rootDescriptorIdentity == root.descriptorIdentity,
              "result binds the exact admitted root descriptor identity")
        check(result.directoryDescriptorIdentity == plan.directory.identityFingerprint,
              "result binds the exact target directory descriptor identity")
        check(result.pathComponents.isEmpty, "root listing preserves empty relative path")
        check(result.entries.map(\.name) == ["nested", "sample-link", "sample.txt"],
              "directory entries are returned in deterministic name order")
        check(result.entries.first(where: { $0.name == "nested" })?.kind == .directory,
              "directory entries are identified without recursion")
        check(result.entries.first(where: { $0.name == "sample-link" })?.kind == .symbolicLink,
              "symbolic links are identified without following them")
        check(result.entries.first(where: { $0.name == "sample.txt" })?.kind == .regularFile,
              "regular files are identified from no-follow metadata")
        check(result.entries.first(where: { $0.name == "sample.txt" })?.logicalSize == 9,
              "regular-file size is taken from metadata without reading contents")
        check(plan.revalidateTarget(), "listing plan remains valid after stable enumeration")

        do {
            _ = try enumerator.enumerateDirectory(plan: plan, isRootCurrent: { false })
            check(false, "retired root is rejected before enumeration")
        } catch let error as CanonicalMetadataListingExecutionError {
            check(error == .rootRetired, "retired root is rejected before enumeration")
        }

        var rootChecks = 0
        do {
            _ = try enumerator.enumerateDirectory(plan: plan) {
                rootChecks += 1
                return rootChecks < 3
            }
            check(false, "root retirement during bulk enumeration prevents a result")
        } catch let error as CanonicalMetadataListingExecutionError {
            check(error == .rootRetired, "root retirement during bulk enumeration prevents a result")
        }

        let boundedEnumerator = MountedVolumeDirectoryEnumerator(maximumEntries: 2)
        do {
            _ = try boundedEnumerator.enumerateDirectory(plan: plan, isRootCurrent: { true })
            check(false, "metadata listing rejects a directory exceeding its entry budget")
        } catch let error as CanonicalMetadataListingExecutionError {
            check(error == .entryLimitExceeded, "metadata listing rejects a directory exceeding its entry budget")
        }

        var mutationChecks = 0
        var mutationSucceeded = false
        do {
            _ = try enumerator.enumerateDirectory(plan: plan) {
                mutationChecks += 1
                if mutationChecks == 4 {
                    mutationSucceeded = FileManager.default.createFile(
                        atPath: base.appendingPathComponent("race-file").path,
                        contents: Data("race".utf8)
                    )
                }
                return true
            }
            check(false, "directory mutation during enumeration prevents a stable result")
        } catch let error as CanonicalMetadataListingExecutionError {
            check(mutationSucceeded && error == .directoryChanged,
                  "directory mutation during enumeration prevents a stable result")
        }

        let nestedPlan = CanonicalMetadataListingPlan(
            operationID: UUID().uuidString,
            intentFingerprint: "nested-listing-digest",
            root: root,
            descriptorRoot: descriptorRoot,
            pathComponents: ["nested"]
        )
        if let nestedPlan {
            let moved = base.appendingPathComponent("nested-moved", isDirectory: true)
            try FileManager.default.moveItem(at: nested, to: moved)
            try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
            do {
                _ = try enumerator.enumerateDirectory(plan: nestedPlan, isRootCurrent: { true })
                check(false, "same-path directory replacement invalidates listing")
            } catch let error as CanonicalMetadataListingExecutionError {
                check(error == .targetChanged, "same-path directory replacement invalidates listing")
            }
            try FileManager.default.removeItem(at: nested)
            try FileManager.default.moveItem(at: moved, to: nested)
        } else {
            check(false, "nested metadata plan is constructed for replacement test")
        }
    } catch {
        failed.append("synthetic listing fixture setup failed: \(error)")
    }

    if failed.isEmpty {
        return "PASS: \(passed) canonical metadata directory-listing executor checks"
    }
    return "FAIL: \(failed.count)/\(passed + failed.count) canonical metadata directory-listing executor checks\n" +
        failed.map { "- \($0)" }.joined(separator: "\n")
}
#endif
