import Foundation

/// Bounded, in-memory byte retention for a future supervisor's concurrently
/// drained stdout/stderr pipes. This type does not read descriptors or decode
/// bytes; callers must continue draining after the retention budget is full.
struct TerminalOutputCapture: Equatable, Sendable {
    enum Stream: Sendable {
        case stdout
        case stderr
    }

    struct Snapshot: Equatable, Sendable {
        let stdout: Data
        let stderr: Data
        let totalBytesRead: UInt64
        let truncated: Bool

        var retainedByteCount: Int { stdout.count + stderr.count }
    }

    static let defaultRetentionLimit = 1024 * 1024

    private let retentionLimit: Int
    private(set) var stdout = Data()
    private(set) var stderr = Data()
    private(set) var totalBytesRead: UInt64 = 0
    private(set) var truncated = false

    init(retentionLimit: Int = TerminalOutputCapture.defaultRetentionLimit) {
        self.retentionLimit = max(0, retentionLimit)
    }

    /// Records the number of bytes observed even after the retention budget is
    /// exhausted. The caller must keep draining the pipe to EOF independently.
    mutating func append(_ bytes: Data, from stream: Stream) {
        guard !bytes.isEmpty else { return }
        let (newTotal, overflow) = totalBytesRead.addingReportingOverflow(UInt64(bytes.count))
        totalBytesRead = overflow ? UInt64.max : newTotal

        let remaining = max(0, retentionLimit - stdout.count - stderr.count)
        let retainedCount = min(remaining, bytes.count)
        guard retainedCount > 0 else {
            truncated = true
            return
        }

        let prefix = bytes.prefix(retainedCount)
        switch stream {
        case .stdout: stdout.append(contentsOf: prefix)
        case .stderr: stderr.append(contentsOf: prefix)
        }
        if retainedCount < bytes.count { truncated = true }
    }

    var snapshot: Snapshot {
        Snapshot(
            stdout: stdout,
            stderr: stderr,
            totalBytesRead: totalBytesRead,
            truncated: truncated
        )
    }
}

#if DEBUG
func runTerminalOutputCaptureChecks() -> String {
    var passed = 0
    var failures: [String] = []
    func check(_ condition: Bool, _ name: String) {
        if condition { passed += 1 } else { failures.append(name) }
    }

    var capture = TerminalOutputCapture(retentionLimit: 8)
    check(capture.snapshot == .init(stdout: Data(), stderr: Data(), totalBytesRead: 0, truncated: false),
          "initial snapshot is empty")
    capture.append(Data(), from: .stdout)
    check(capture.totalBytesRead == 0 && !capture.truncated, "empty read changes no counters")
    capture.append(Data([1, 2, 3]), from: .stdout)
    capture.append(Data([7, 8]), from: .stderr)
    check(capture.stdout == Data([1, 2, 3]), "stdout bytes are retained independently")
    check(capture.stderr == Data([7, 8]), "stderr bytes are retained independently")
    check(capture.totalBytesRead == 5 && capture.snapshot.retainedByteCount == 5, "total and retained byte counts are distinct")
    check(!capture.truncated, "under-budget capture is not truncated")

    capture.append(Data([4, 5, 6]), from: .stdout)
    check(capture.stdout == Data([1, 2, 3, 4, 5, 6]), "exact remaining budget is retained")
    check(capture.snapshot.retainedByteCount == 8 && !capture.truncated, "exact limit is not marked truncated")
    capture.append(Data([9, 10, 11]), from: .stderr)
    check(capture.stderr == Data([7, 8]), "bytes beyond the combined budget are not retained")
    check(capture.totalBytesRead == 11, "bytes beyond the budget are still counted")
    check(capture.truncated, "overflow marks output truncated")
    capture.append(Data([12]), from: .stdout)
    check(capture.totalBytesRead == 12 && capture.stdout.count == 6, "draining continues after retention is full")

    var stderrFirst = TerminalOutputCapture(retentionLimit: 4)
    stderrFirst.append(Data([5, 6, 7]), from: .stderr)
    stderrFirst.append(Data([1, 2, 3]), from: .stdout)
    check(stderrFirst.stderr == Data([5, 6, 7]), "first drained stream consumes shared retention budget")
    check(stderrFirst.stdout == Data([1]), "later stream retains only remaining shared budget")
    check(stderrFirst.totalBytesRead == 6 && stderrFirst.truncated, "shared-budget overflow remains fully counted")

    var zeroLimit = TerminalOutputCapture(retentionLimit: 0)
    zeroLimit.append(Data([1, 2]), from: .stdout)
    check(zeroLimit.stdout.isEmpty && zeroLimit.totalBytesRead == 2 && zeroLimit.truncated,
          "zero retention limit still counts and truncates output")

    var exactSingle = TerminalOutputCapture(retentionLimit: 3)
    exactSingle.append(Data([3, 2, 1]), from: .stderr)
    check(exactSingle.stderr == Data([3, 2, 1]) && !exactSingle.truncated,
          "exact single-stream limit is retained without truncation")

    var independent = TerminalOutputCapture(retentionLimit: 5)
    independent.append(Data([1, 2]), from: .stdout)
    let before = independent.snapshot
    independent.append(Data([3, 4, 5]), from: .stderr)
    check(before.stdout == Data([1, 2]) && before.stderr.isEmpty, "snapshots are value copies")
    check(independent.snapshot.stdout == Data([1, 2]) && independent.snapshot.stderr == Data([3, 4, 5]),
          "later appends do not mutate earlier snapshots")

    return failures.isEmpty
        ? "PASS: \(passed) Terminal output-capture checks"
        : "FAIL: \(passed) passed; " + failures.joined(separator: "; ")
}
#endif
