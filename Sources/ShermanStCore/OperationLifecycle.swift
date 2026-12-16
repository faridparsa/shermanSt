import Foundation

public enum ShermanOperationState: String, Equatable, Sendable {
    case received
    case validated
    case queued
    case awaitingLocalGrant
    case awaitingLocalApproval
    case running
    case cancelling
    case succeeded
    case failed
    case cancelled
    case partiallyCompleted

    public var isTerminal: Bool {
        switch self {
        case .succeeded, .failed, .cancelled, .partiallyCompleted:
            true
        default:
            false
        }
    }
}

public enum OperationTransitionError: String, Error, Equatable, Sendable {
    case invalidTransition
    case timestampRegression
    case alreadyTerminal
}

/// In-memory lifecycle state for one request. The service owns this value and
/// records only sanitized, non-secret summaries.
public struct OperationLifecycle: Equatable, Sendable {
    public let requestID: String
    public let createdAt: Date
    public private(set) var updatedAt: Date
    public private(set) var state: ShermanOperationState
    public private(set) var safeSummary: String?

    public init(requestID: String, createdAt: Date) {
        self.requestID = requestID
        self.createdAt = createdAt
        self.updatedAt = createdAt
        self.state = .received
        self.safeSummary = nil
    }

    @discardableResult
    public mutating func transition(
        to next: ShermanOperationState,
        at time: Date,
        sanitizedSummary: String? = nil
    ) -> Result<Bool, OperationTransitionError> {
        guard !state.isTerminal else {
            return .failure(.alreadyTerminal)
        }
        guard time >= updatedAt else {
            return .failure(.timestampRegression)
        }
        guard Self.allowedTransitions[state, default: []].contains(next) else {
            return .failure(.invalidTransition)
        }
        state = next
        updatedAt = time
        if let sanitizedSummary {
            safeSummary = sanitizedSummary
        }
        return .success(true)
    }

    private static let allowedTransitions: [ShermanOperationState: Set<ShermanOperationState>] = [
        .received: [.validated, .failed, .cancelled],
        .validated: [.queued, .awaitingLocalGrant, .awaitingLocalApproval, .failed, .cancelled],
        .queued: [.running, .cancelled],
        .awaitingLocalGrant: [.queued, .failed, .cancelled],
        .awaitingLocalApproval: [.queued, .failed, .cancelled],
        .running: [.cancelling, .succeeded, .failed, .partiallyCompleted],
        .cancelling: [.succeeded, .cancelled, .partiallyCompleted, .failed]
    ]
}

public enum OperationOutcome: String, Equatable, Sendable {
    case succeeded
    case failed
    case cancelled
    case partiallyCompleted
}

public enum OperationResultCode: String, Equatable, Sendable {
    case invalidRequest
    case unavailable
    case denied
    case approvalDeclined
    case approvalExpired
    case permissionDenied
    case destinationConflict
    case ioFailure
    case processFailed
    case timedOut
    case cancelled
    case internalFailure
}

/// Result metadata only. Output text and secret-bearing payloads are deliberately
/// excluded; adapters must sanitize any user-visible summary before constructing it.
public struct OperationResult: Equatable, Sendable {
    public let requestID: String
    public let outcome: OperationOutcome
    public let code: OperationResultCode?
    public let sanitizedSummary: String
    public let exitCode: Int32?
    public let outputTruncated: Bool
    public let completedSteps: Int?
    public let totalSteps: Int?
    /// Present for Terminal commands; explicitly records whether user .zshenv code ran.
    public let terminalStartupMode: TerminalStartupMode?
    public let finishedAt: Date

    public init(
        requestID: String,
        outcome: OperationOutcome,
        code: OperationResultCode? = nil,
        sanitizedSummary: String,
        exitCode: Int32? = nil,
        outputTruncated: Bool = false,
        completedSteps: Int? = nil,
        totalSteps: Int? = nil,
        terminalStartupMode: TerminalStartupMode? = nil,
        finishedAt: Date
    ) {
        self.requestID = requestID
        self.outcome = outcome
        self.code = code
        self.sanitizedSummary = sanitizedSummary
        self.exitCode = exitCode
        self.outputTruncated = outputTruncated
        self.completedSteps = completedSteps
        self.totalSteps = totalSteps
        self.terminalStartupMode = terminalStartupMode
        self.finishedAt = finishedAt
    }
}
