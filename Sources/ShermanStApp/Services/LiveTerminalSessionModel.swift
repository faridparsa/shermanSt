import Foundation

/// Ephemeral in-memory live output buffer for an active or most-recent
/// `terminal.run` command. Never persists to disk or LocalActivityLog.
@MainActor
final class LiveTerminalSessionModel: ObservableObject {
    static let maximumLivePreviewBytes = 65_536

    @Published private(set) var isRunning = false
    @Published private(set) var commandSummary = ""
    @Published private(set) var workingDirectory = ""
    @Published private(set) var startedAt: Date?
    @Published private(set) var finishedAt: Date?
    @Published private(set) var elapsedSeconds: TimeInterval = 0
    @Published private(set) var stdoutText = ""
    @Published private(set) var stderrText = ""
    @Published private(set) var exitCode: Int32?
    @Published private(set) var outputTruncated = false

    private var stopHandler: (@Sendable () -> Void)?
    private var timer: Timer?

    var hasContent: Bool {
        isRunning || !commandSummary.isEmpty || !stdoutText.isEmpty || !stderrText.isEmpty
    }

    func begin(
        command: String,
        workingDirectory: String,
        onStop: @escaping @Sendable () -> Void
    ) {
        self.isRunning = true
        self.commandSummary = String(command.prefix(240))
        self.workingDirectory = workingDirectory
        self.startedAt = Date()
        self.finishedAt = nil
        self.elapsedSeconds = 0
        self.stdoutText = ""
        self.stderrText = ""
        self.exitCode = nil
        self.outputTruncated = false
        self.stopHandler = onStop

        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isRunning, let start = self.startedAt else { return }
                self.elapsedSeconds = Date().timeIntervalSince(start)
            }
        }
    }

    func appendStdout(_ chunk: String) {
        stdoutText = Self.appendBounded(existing: stdoutText, addition: chunk)
    }

    func appendStderr(_ chunk: String) {
        stderrText = Self.appendBounded(existing: stderrText, addition: chunk)
    }

    func finish(exitCode: Int32, truncated: Bool) {
        let now = Date()
        self.isRunning = false
        self.exitCode = exitCode
        self.outputTruncated = truncated
        self.finishedAt = now
        if let start = startedAt {
            self.elapsedSeconds = now.timeIntervalSince(start)
        }
        self.stopHandler = nil
        timer?.invalidate()
        timer = nil
    }

    func stopRunningCommand() {
        stopHandler?()
    }

    func clear() {
        guard !isRunning else { return }
        commandSummary = ""
        workingDirectory = ""
        startedAt = nil
        finishedAt = nil
        elapsedSeconds = 0
        stdoutText = ""
        stderrText = ""
        exitCode = nil
        outputTruncated = false
    }

    private static func appendBounded(existing: String, addition: String) -> String {
        guard !addition.isEmpty else { return existing }
        let combined = existing + addition
        if combined.utf8.count <= maximumLivePreviewBytes {
            return combined
        }
        return String(combined.suffix(maximumLivePreviewBytes / 2))
    }
}
