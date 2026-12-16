import Foundation

enum ActivityTransport: String, Sendable {
    case localStdio = "Local MCP Stdio"
    case localMCP = "Local Streamable HTTP MCP"
    case secureTunnel = "Secure MCP Tunnel"
    case localUI = "Local Control Panel"
}

enum ActivityOutcome: String, CaseIterable, Sendable {
    case succeeded = "Succeeded"
    case denied = "Denied"
    case blocked = "Blocked"
    case failed = "Failed"

    var symbol: String {
        switch self {
        case .succeeded: "checkmark.circle.fill"
        case .denied: "hand.raised.fill"
        case .blocked: "xmark.shield.fill"
        case .failed: "exclamationmark.triangle.fill"
        }
    }
}

/// Strictly non-secret audit record. Never stores file contents, command stdout,
/// credentials, or secret bytes.
struct LocalActivityEntry: Identifiable, Equatable, Sendable {
    let id: UUID
    let timestamp: Date
    let transport: ActivityTransport
    let operation: String
    let targetSummary: String
    let outcome: ActivityOutcome
    let detail: String

    init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        transport: ActivityTransport,
        operation: String,
        targetSummary: String,
        outcome: ActivityOutcome,
        detail: String
    ) {
        self.id = id
        self.timestamp = timestamp
        self.transport = transport
        self.operation = operation
        self.targetSummary = Self.sanitize(targetSummary, maxLength: 160)
        self.outcome = outcome
        self.detail = Self.sanitize(detail, maxLength: 240)
    }

    private static func sanitize(_ value: String, maxLength: Int) -> String {
        let filtered = value.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        let normalized = String(String.UnicodeScalarView(filtered)).trimmingCharacters(in: .whitespacesAndNewlines)
        return String(normalized.prefix(maxLength))
    }
}

/// In-memory ring buffer of non-secret operation audit entries for ActivityView.
@MainActor
final class LocalActivityLog: ObservableObject {
    static let maximumEntries = 500

    @Published private(set) var entries: [LocalActivityEntry] = []

    func record(
        transport: ActivityTransport,
        operation: String,
        targetSummary: String,
        outcome: ActivityOutcome,
        detail: String
    ) {
        let entry = LocalActivityEntry(
            transport: transport,
            operation: operation,
            targetSummary: targetSummary,
            outcome: outcome,
            detail: detail
        )
        entries.insert(entry, at: 0)
        if entries.count > Self.maximumEntries {
            entries.removeLast(entries.count - Self.maximumEntries)
        }
    }

    func clear() {
        entries.removeAll()
    }
}
