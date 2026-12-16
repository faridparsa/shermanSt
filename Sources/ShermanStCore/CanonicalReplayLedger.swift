import Foundation

/// Atomic replay reservation keyed by stable authenticated peer identity and
/// JSON-RPC request ID. Process generation is retained as provenance, not used
/// in the key, so a tunnel-client restart cannot erase replay history.
package final class CanonicalReplayLedger: @unchecked Sendable {
    package static let defaultMaximumEntries = 4_096
    package static let defaultRetentionNanoseconds: UInt64 = 10 * 60 * 1_000_000_000
    package static let maximumRetentionNanoseconds: UInt64 = 60 * 60 * 1_000_000_000

    private struct Key: Hashable {
        let peerID: String
        let requestID: String
    }

    private enum State { case inFlight, completed }

    private struct Entry {
        let requestDigest: String
        let operationID: String
        let originGenerationID: String
        let expiresAt: UInt64
        var state: State
    }

    private let lock = NSLock()
    private let maximumEntries: Int
    private let retentionNanoseconds: UInt64
    private var entries: [Key: Entry] = [:]

    package init(
        maximumEntries: Int = CanonicalReplayLedger.defaultMaximumEntries,
        retentionNanoseconds: UInt64 = CanonicalReplayLedger.defaultRetentionNanoseconds
    ) {
        precondition((1...65_536).contains(maximumEntries))
        precondition(retentionNanoseconds > 0 && retentionNanoseconds <= Self.maximumRetentionNanoseconds)
        self.maximumEntries = maximumEntries
        self.retentionNanoseconds = retentionNanoseconds
    }

    /// Reserves a request before dispatch. The caller must supply a digest of
    /// the canonical, validated request and a locally generated operation ID.
    /// No remote-provided identity or operation authorization is accepted.
    package func reserve(
        peer: CanonicalTunnelPeerContext,
        requestID: String,
        requestDigest: String,
        operationID: String,
        now: UInt64
    ) -> CanonicalReplayReservation {
        guard Self.isSHA256(peer.peerID),
              Self.isSHA256(peer.processGenerationID),
              Self.isIdentifier(requestID),
              Self.isSHA256(requestDigest),
              Self.isIdentifier(operationID),
              let expiresAt = Self.adding(now, retentionNanoseconds) else {
            return .invalid
        }

        let key = Key(peerID: peer.peerID, requestID: requestID)
        lock.lock()
        defer { lock.unlock() }
        _ = pruneExpiredLocked(now: now)

        if let existing = entries[key] {
            switch existing.state {
            case .completed:
                if existing.requestDigest == requestDigest {
                    return .duplicateCompleted(operationID: existing.operationID)
                }
                entries[key] = Entry(
                    requestDigest: requestDigest,
                    operationID: operationID,
                    originGenerationID: peer.processGenerationID,
                    expiresAt: expiresAt,
                    state: .inFlight
                )
                return .reserved(operationID: operationID)
            case .inFlight:
                guard existing.requestDigest == requestDigest else { return .requestIDConflict }
                if existing.originGenerationID != peer.processGenerationID {
                    return .generationChangedInFlight(operationID: existing.operationID)
                }
                return .duplicateInFlight(operationID: existing.operationID)
            }
        }

        guard entries.count < maximumEntries else { return .capacityExceeded }
        entries[key] = Entry(
            requestDigest: requestDigest,
            operationID: operationID,
            originGenerationID: peer.processGenerationID,
            expiresAt: expiresAt,
            state: .inFlight
        )
        return .reserved(operationID: operationID)
    }

    /// Marks a reservation complete only after the canonical operation record
    /// has a terminal, authoritative result. Unknown/in-flight operations must
    /// remain reserved and be reconciled, never retried as new work.
    @discardableResult
    package func complete(
        peerID: String,
        requestID: String,
        requestDigest: String,
        operationID: String,
        now: UInt64
    ) -> Bool {
        guard Self.isSHA256(peerID), Self.isIdentifier(requestID),
              Self.isSHA256(requestDigest), Self.isIdentifier(operationID) else { return false }
        let key = Key(peerID: peerID, requestID: requestID)
        lock.lock()
        defer { lock.unlock() }
        _ = pruneExpiredLocked(now: now)
        guard var entry = entries[key],
              entry.requestDigest == requestDigest,
              entry.operationID == operationID,
              case .inFlight = entry.state else { return false }
        entry.state = .completed
        entries[key] = entry
        return true
    }

    /// Removes only entries whose monotonic retention deadline has passed.
    /// Capacity pressure never evicts a live reservation.
    @discardableResult
    package func pruneExpired(now: UInt64) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return pruneExpiredLocked(now: now)
    }

    private func pruneExpiredLocked(now: UInt64) -> Int {
        let oldCount = entries.count
        entries = entries.filter { $0.value.expiresAt > now }
        return oldCount - entries.count
    }

    package var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return entries.count
    }

    private static func adding(_ lhs: UInt64, _ rhs: UInt64) -> UInt64? {
        let (value, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? nil : value
    }

    private static func isIdentifier(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 128 &&
        value.unicodeScalars.allSatisfy {
            !CharacterSet.controlCharacters.contains($0) &&
            !CharacterSet.whitespacesAndNewlines.contains($0)
        }
    }

    private static func isSHA256(_ value: String) -> Bool {
        value.count == 64 && value.unicodeScalars.allSatisfy {
            (48...57).contains($0.value) || (97...102).contains($0.value)
        }
    }
}

package enum CanonicalReplayReservation: Equatable, Sendable {
    case reserved(operationID: String)
    case duplicateInFlight(operationID: String)
    case generationChangedInFlight(operationID: String)
    case duplicateCompleted(operationID: String)
    case requestIDConflict
    case capacityExceeded
    case invalid
}
