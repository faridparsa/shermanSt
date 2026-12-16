import Foundation
import ShermanStCore

#if DEBUG
private final class ApplicationLaunchPlanTestRoot: CanonicalRootDescriptor, @unchecked Sendable {
    let identityFingerprint: String

    init(_ value: String) {
        identityFingerprint = value
    }
}

func runCanonicalApplicationLaunchPlanChecks() -> String {
    var passed = 0
    var failed: [String] = []
    func check(_ condition: Bool, _ label: String) {
        if condition { passed += 1 } else { failed.append(label) }
    }

    let descriptor = ApplicationLaunchPlanTestRoot("synthetic-home-root-identity")
    let root = CommitRootToken(id: "home-test-generation", descriptor: descriptor)
    let operationID = "5B2C3A6D-16F1-4D74-9B7C-6E6C6E3A1F21"
    let supported = [
        "com.apple.finder",
        "com.apple.TextEdit",
        "com.apple.Preview",
        "com.apple.Terminal"
    ]

    for bundleIdentifier in supported {
        let plan = CanonicalApplicationLaunchPlan(
            operationID: operationID,
            bundleIdentifier: bundleIdentifier,
            root: root
        )
        check(plan != nil, "allowlisted app plan is accepted: \(bundleIdentifier)")
        check(plan?.kind == .applicationLaunch, "app plan has applicationLaunch kind: \(bundleIdentifier)")
        check(plan?.bundleIdentifier == bundleIdentifier, "plan retains exact bundle identifier: \(bundleIdentifier)")
        check(plan?.requiredApprovalBinding == nil && plan?.requiredApprovalRequirement == nil && plan?.requiredGrant == nil,
              "routine launch plan does not invent approval or grant: \(bundleIdentifier)")
    }

    for bundleIdentifier in [
        "com.apple.Safari",
        "com.example.unknown",
        "COM.APPLE.FINDER",
        "com.apple.finder ",
        ""
    ] {
        check(
            CanonicalApplicationLaunchPlan(
                operationID: operationID,
                bundleIdentifier: bundleIdentifier,
                root: root
            ) == nil,
            "non-allowlisted or noncanonical bundle identifier is rejected: \(bundleIdentifier)"
        )
    }

    check(
        CanonicalApplicationLaunchPlan(
            operationID: "not-a-uuid",
            bundleIdentifier: "com.apple.finder",
            root: root
        ) == nil,
        "invalid operation identifier is rejected"
    )

    let first = CanonicalApplicationLaunchPlan(
        operationID: operationID,
        bundleIdentifier: "com.apple.finder",
        root: root
    )
    let same = CanonicalApplicationLaunchPlan(
        operationID: operationID.lowercased(),
        bundleIdentifier: "com.apple.finder",
        root: root
    )
    let otherRoot = CommitRootToken(
        id: "home-test-generation",
        descriptor: ApplicationLaunchPlanTestRoot("replacement-root-identity")
    )
    let replacement = CanonicalApplicationLaunchPlan(
        operationID: operationID,
        bundleIdentifier: "com.apple.finder",
        root: otherRoot
    )
    let otherApp = CanonicalApplicationLaunchPlan(
        operationID: operationID,
        bundleIdentifier: "com.apple.Preview",
        root: root
    )

    check(first?.planFingerprint == same?.planFingerprint,
          "canonical fingerprint is stable for the same operation/root/app")
    check(first?.intentFingerprint == same?.intentFingerprint,
          "intent fingerprint is stable for equivalent UUID casing")
    check(first?.planFingerprint != replacement?.planFingerprint,
          "plan fingerprint binds exact root descriptor identity")
    check(first?.planFingerprint != otherApp?.planFingerprint,
          "plan fingerprint binds exact application bundle identifier")
    check(first?.root == root, "plan retains exact root generation token")

    if failed.isEmpty {
        return "PASS: \(passed) canonical application-launch plan checks"
    }
    return "FAIL: \(failed.count)/\(passed + failed.count) canonical application-launch plan checks\n" +
        failed.map { "- \($0)" }.joined(separator: "\n")
}
#endif
