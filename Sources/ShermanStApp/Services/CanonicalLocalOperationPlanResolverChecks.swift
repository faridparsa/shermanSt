import Foundation

#if DEBUG
func runCanonicalLocalOperationPlanResolverChecks() -> String {
    var passed = 0
    var failed: [String] = []
    func check(_ condition: Bool, _ label: String) {
        if condition { passed += 1 } else { failed.append(label) }
    }

    let generation = UUID()
    let mountedID = "mounted-volume:\(generation.uuidString.lowercased())"
    check(CanonicalLocalOperationPlanResolver.isSupportedRootIdentifier("home"),
          "stable home root identifier is accepted")
    check(CanonicalLocalOperationPlanResolver.isSupportedRootIdentifier(mountedID),
          "canonical mounted-generation root identifier is accepted")
    check(!CanonicalLocalOperationPlanResolver.isSupportedRootIdentifier(
        "mounted-volume:\(generation.uuidString)"
    ), "noncanonical uppercase mounted-generation identifier is rejected")
    check(!CanonicalLocalOperationPlanResolver.isSupportedRootIdentifier("mounted-volume:"),
          "empty mounted-generation identifier is rejected")
    check(!CanonicalLocalOperationPlanResolver.isSupportedRootIdentifier("/Users/example"),
          "filesystem path cannot be used as a root identifier")
    check(!CanonicalLocalOperationPlanResolver.isSupportedRootIdentifier("other-root"),
          "unknown root identifier is rejected")

    check(CanonicalLocalOperationPlanResolver.pathComponents(".") == [],
          "dot denotes the already-admitted root directory")
    check(CanonicalLocalOperationPlanResolver.pathComponents("Documents/Work") == ["Documents", "Work"],
          "nested canonical relative path is split into components")
    check(CanonicalLocalOperationPlanResolver.pathComponents("one") == ["one"],
          "single-component relative path is preserved")
    check(CanonicalLocalOperationPlanResolver.pathComponents("../outside") == nil,
          "parent traversal is rejected")
    check(CanonicalLocalOperationPlanResolver.pathComponents("one/./two") == nil,
          "dot path component is rejected")
    check(CanonicalLocalOperationPlanResolver.pathComponents("one//two") == nil,
          "empty interior path component is rejected")
    check(CanonicalLocalOperationPlanResolver.pathComponents("one/two/") == nil,
          "trailing separator is rejected")
    check(CanonicalLocalOperationPlanResolver.pathComponents("/absolute/path") == nil,
          "absolute path is rejected")
    check(CanonicalLocalOperationPlanResolver.pathComponents("one\0two") == nil,
          "NUL-containing path is rejected")
    check(CanonicalLocalOperationPlanResolver.pathComponents("") == nil,
          "empty path is rejected")

    if failed.isEmpty {
        return "PASS: \(passed) canonical local plan resolver checks"
    }
    return "FAIL: \(failed.count)/\(passed + failed.count) canonical local plan resolver checks\n" +
        failed.map { "- \($0)" }.joined(separator: "\n")
}
#endif
