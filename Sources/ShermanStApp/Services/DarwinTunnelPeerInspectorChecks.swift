import Darwin
import Foundation

#if DEBUG
func runDarwinTunnelPeerInspectorChecks() -> String {
    var checks = 0
    func check(_ condition: @autoclosure () -> Bool, _ name: String) {
        checks += 1
        if !condition() {
            fputs("FAIL: tunnel-peer inspector: \\(name)\\n", stderr)
        }
    }

    check(
        DarwinTunnelPeerInspector.verifyCurrentProcessExecutableEvidenceForChecks(),
        "current process executable maps the exact vnode that is incrementally hashed"
    )

    var directoryTemplate = Array("/tmp/sherman-inspector-check-XXXXXX".utf8CString)
    guard let directoryPointer = mkdtemp(&directoryTemplate) else {
        return "FAIL: tunnel-peer inspector fixture could not create a private directory"
    }
    let directory = String(cString: directoryPointer)
    defer { _ = Darwin.rmdir(directory) }

    let candidatePath = directory + "/not-the-running-image"
    let candidateBytes = Data("synthetic-not-running-image".utf8)
    do {
        try candidateBytes.write(to: URL(fileURLWithPath: candidatePath), options: .withoutOverwriting)
    } catch {
        return "FAIL: tunnel-peer inspector fixture could not create candidate file"
    }
    guard chmod(candidatePath, mode_t(S_IRUSR | S_IWUSR | S_IXUSR)) == 0 else {
        _ = Darwin.unlink(candidatePath)
        return "FAIL: tunnel-peer inspector fixture could not set candidate permissions"
    }
    defer { _ = Darwin.unlink(candidatePath) }

    check(
        !DarwinTunnelPeerInspector.verifyCurrentProcessExecutableEvidenceForChecks(candidatePath: candidatePath),
        "same-owner executable candidate with a different vnode is rejected"
    )

    return checks == 2
        ? "PASS: \(checks) Darwin tunnel-peer inspector executable-vnode checks"
        : "FAIL: Darwin tunnel-peer inspector executable-vnode checks (\(checks))"
}
#endif
