import Foundation
import ShermanStCore

enum DarwinTunnelPeerAdmissionSessionFailure: Error, Equatable {
    case peerClosed
    case framing(DarwinTunnelPeerControlChannelFailure)
    case responseEncoding
    case responseTransport(DarwinTunnelPeerControlChannelFailure)
}

enum DarwinTunnelPeerAdmissionSessionExit: Equatable {
    case peerClosed
    case locallyClosed
    case failed
}

struct DarwinTunnelPeerAdmissionSession {
    let connection: DarwinTunnelPeerConnection
    let authority: CanonicalCommitAuthority
    let admissionEnabled: Bool
    let toolDispatcher: CanonicalToolDispatcher?
    let connectionID: ConnectionID

    init(
        connection: DarwinTunnelPeerConnection,
        authority: CanonicalCommitAuthority,
        admissionEnabled: Bool = false,
        toolDispatcher: CanonicalToolDispatcher? = nil,
        connectionID: ConnectionID = .chatGPT(tunnelID: "")
    ) {
        self.connection = connection
        self.authority = authority
        self.admissionEnabled = admissionEnabled
        self.toolDispatcher = toolDispatcher
        self.connectionID = connectionID
    }

    /// Runs the app-side receive/admission loop until the child disconnects,
    /// the connection is locally closed, or a protocol/transport failure occurs.
    func runUntilClosed() -> DarwinTunnelPeerAdmissionSessionExit {
        while connection.isOpen {
            switch handleNextRequest() {
            case .success:
                continue
            case .failure(.peerClosed):
                connection.close()
                return .peerClosed
            case .failure:
                connection.close()
                return .failed
            }
        }
        return .locallyClosed
    }

    /// Handles exactly one framed tools/call request. When `toolDispatcher` is
    /// configured and `admissionEnabled` is true, reserved requests execute
    /// through `CanonicalToolDispatcher` and return the governed tool output.
    func handleNextRequest(
        monotonicNow: UInt64 = DispatchTime.now().uptimeNanoseconds,
        locallyGeneratedOperationID: String = UUID().uuidString.lowercased()
    ) -> Result<CanonicalMCPRequestAdmissionResult, DarwinTunnelPeerAdmissionSessionFailure> {
        let frame: TunnelPeerControlFrame
        switch connection.receiveRequestFrame() {
        case let .success(value):
            frame = value
        case let .failure(error):
            return .failure(error == .peerClosed ? .peerClosed : .framing(error))
        }

        let result: CanonicalMCPRequestAdmissionResult
        if admissionEnabled {
            result = CanonicalMCPRequestAdmission.reserve(
                frame.payload,
                peer: connection.context,
                authority: authority,
                locallyGeneratedOperationID: locallyGeneratedOperationID,
                monotonicNow: monotonicNow
            )
        } else {
            result = .dispatchUnavailable
        }

        let response: Data?
        if let dispatcher = toolDispatcher, admissionEnabled {
            switch result {
            case let .reserved(request, operationID):
                let dispatched = Self.dispatchSync(
                    dispatcher: dispatcher,
                    payload: frame.payload,
                    connectionID: connectionID
                )
                _ = authority.completeRemoteRequest(
                    peerID: connection.context.peerID,
                    requestID: request.requestID,
                    requestDigest: request.requestDigest,
                    operationID: operationID,
                    now: DispatchTime.now().uptimeNanoseconds
                )
                response = dispatched.encodeJSON()
            case .duplicateCompleted:
                // Never redispatch a completed effectful duplicate; return an explicit
                // duplicate disposition with the original request_id and operation_id.
                response = Self.responsePayload(for: result)
            case .invalid(.unknownOperation):
                // Restrict legacy fallback strictly to known, non-deleted governed catalog tools.
                if Self.isAllowedLegacyCatalogOperation(in: frame.payload) {
                    let dispatched = Self.dispatchSync(
                        dispatcher: dispatcher,
                        payload: frame.payload,
                        connectionID: connectionID
                    )
                    response = dispatched.encodeJSON()
                } else {
                    response = Self.responsePayload(for: result)
                }
            default:
                response = Self.responsePayload(for: result)
            }
        } else {
            response = Self.responsePayload(for: result)
        }

        guard let response, !response.isEmpty else {
            connection.close()
            return .failure(.responseEncoding)
        }
        switch connection.sendAdmissionFrame(payload: response) {
        case .success:
            return .success(result)
        case let .failure(error):
            connection.close()
            return .failure(.responseTransport(error))
        }
    }

    private static func dispatchSync(
        dispatcher: CanonicalToolDispatcher,
        payload: Data,
        connectionID: ConnectionID
    ) -> ToolDispatchResponse {
        final class Box: @unchecked Sendable {
            private let lock = NSLock()
            private var value: ToolDispatchResponse = .error("Tool dispatch produced no response.")
            func set(_ v: ToolDispatchResponse) { lock.lock(); value = v; lock.unlock() }
            func get() -> ToolDispatchResponse { lock.lock(); defer { lock.unlock() }; return value }
        }
        let box = Box()
        let semaphore = DispatchSemaphore(value: 0)
        Task {
            let outcome = await dispatcher.dispatchRawToolCall(
                payload,
                transport: .secureTunnel,
                connectionID: connectionID
            )
            box.set(outcome)
            semaphore.signal()
        }
        semaphore.wait()
        return box.get()
    }

    static func isAllowedLegacyCatalogOperation(in payload: Data) -> Bool {
        guard let root = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
              let params = root["params"] as? [String: Any],
              let name = params["name"] as? String else {
            return false
        }
        guard name != "file.permanent_delete" else { return false }
        return allowedLegacyOperations.contains(name)
    }

    private static let allowedLegacyOperations: Set<String> = [
        "file.move_to_trash"
    ]

    private static func responsePayload(for result: CanonicalMCPRequestAdmissionResult) -> Data? {
        var response: [String: Any]
        switch result {
        case .dispatchUnavailable:
            response = ["status": "dispatch_unavailable"]
        case let .invalid(error):
            response = ["status": "invalid_request", "code": error.rawValue]
        case let .reserved(request, operationID):
            response = ["status": "reserved", "request_id": request.requestID, "operation_id": operationID]
        case let .duplicateInFlight(request, operationID):
            response = ["status": "duplicate_in_flight", "request_id": request.requestID, "operation_id": operationID]
        case let .generationChangedInFlight(request, operationID):
            response = ["status": "reconciliation_required", "request_id": request.requestID, "operation_id": operationID]
        case let .duplicateCompleted(request, operationID):
            response = ["status": "completed_duplicate", "request_id": request.requestID, "operation_id": operationID]
        case .requestIDConflict:
            response = ["status": "request_id_conflict"]
        case .capacityExceeded:
            response = ["status": "capacity_exceeded"]
        case .authorityRejected:
            response = ["status": "authority_unavailable"]
        }
        return try? JSONSerialization.data(withJSONObject: response, options: [.sortedKeys])
    }
}
