import Foundation
import ShermanStCore

func runRemoteRequestChecks() -> Int {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let id = "123e4567-e89b-12d3-a456-426614174000"
    func envelope(_ operation: String = "file.permanent_delete",
                  _ payload: String = #"{"root_id":"home","path":"Documents/report.txt"}"#,
                  extra: String = "",
                  generation: Int = 7,
                  issued: Double = 1_799_999_990,
                  expires: Double = 1_800_000_100) -> Data {
        Data(#"{"version":1,"request_id":"\#(id)","connection_generation":\#(generation),"issued_at":\#(issued),"expires_at":\#(expires),"operation":"\#(operation)","payload":\#(payload)\#(extra)}"#.utf8)
    }
    func decode(_ data: Data) -> Result<ValidatedRemoteRequest, RemoteRequestValidationError> {
        RemoteRequestDecoder.decode(data, expectedConnectionGeneration: 7, now: now)
    }
    var checks = 0
    func check(_ condition: Bool, _ message: String) {
        require(condition, message)
        checks += 1
    }

    let valid = decode(envelope())
    if case let .success(request) = valid {
        check(request.operation == .filePermanentDelete, "known operation decodes")
        check(request.admissionClass == .permanentDeletion, "permanent deletion is classified locally")
        check(request.connectionGeneration == 7, "connection generation is retained")
    } else { check(false, "valid typed request accepted") }

    if case let .success(readRequest) = decode(envelope("file.read", #"{"root_id":"home","path":"Documents/notes.txt"}"#)) {
        check(readRequest.admissionClass == .sensitiveDataClassificationRequired, "file content is not presumed non-sensitive")
    } else { check(false, "file read request accepted for classification") }
    if case let .success(terminalRequest) = decode(envelope("terminal.run", #"{"command":"echo hello"}"#)) {
        check(terminalRequest.admissionClass == .commandEffectClassificationRequired, "arbitrary shell commands are not presumed routine")
    } else { check(false, "terminal request accepted for effect classification") }
    let wrongVersion = Data(String(data: envelope(), encoding: .utf8)!.replacingOccurrences(of: "\"version\":1", with: "\"version\":2").utf8)
    check(decode(wrongVersion) == .failure(.unsupportedVersion), "unsupported schema version rejected")
    let booleanVersion = Data(String(data: envelope(), encoding: .utf8)!.replacingOccurrences(of: "\"version\":1", with: "\"version\":true").utf8)
    check(decode(booleanVersion) == .failure(.unsupportedVersion), "boolean is not accepted as a schema version")
    let badRequestID = Data(String(data: envelope(), encoding: .utf8)!.replacingOccurrences(of: "123e4567-e89b-12d3-a456-426614174000", with: "not-a-uuid").utf8)
    check(decode(badRequestID) == .failure(.invalidRequestID), "malformed request UUID rejected")
    check(decode(envelope("file.delete")) == .failure(.unknownOperation), "unknown operation rejected")
    check(decode(envelope(extra: ",\"approval\":\"approved\"")) == .failure(.invalidTopLevelShape), "remote approval field rejected")
    check(decode(envelope(extra: ",\"intent\":\"routine\"")) == .failure(.invalidTopLevelShape), "remote policy intent rejected")
    check(decode(envelope(extra: ",\"risk\":\"low\"")) == .failure(.invalidTopLevelShape), "remote risk assertion rejected")
    check(decode(envelope(generation: 6)) == .failure(.connectionGenerationMismatch), "stale connection generation rejected")
    check(decode(envelope(issued: 1_800_000_040)) == .failure(.requestNotYetValid), "excessive future timestamp rejected")
    check(decode(envelope(expires: 1_799_999_999)) == .failure(.requestExpired), "expired request rejected")
    check(decode(envelope(expires: 1_800_000_400)) == .failure(.lifetimeTooLong), "overlong request lifetime rejected")
    check(decode(envelope("file.permanent_delete", #"{"root_id":"home","path":"../outside"}"#)) == .failure(.missingOrInvalidPayloadValue), "parent traversal path rejected")
    check(decode(envelope("file.permanent_delete", #"{"root_id":"home","path":"/etc/passwd"}"#)) == .failure(.missingOrInvalidPayloadValue), "absolute path rejected at ingress")
    check(decode(envelope("file.permanent_delete", #"{"root_id":"home","path":"ok","extra":true}"#)) == .failure(.missingOrInvalidPayloadValue), "unknown payload key rejected")
    check(decode(envelope("terminal.run", #"{"command":"   "}"#)) == .failure(.missingOrInvalidPayloadValue), "empty terminal command rejected")
    if case let .success(appRequest) = decode(envelope("app.open", #"{"bundle_identifier":"com.apple.finder"}"#)) {
        check(appRequest.payload == .appOpen(bundleIdentifier: "com.apple.finder"), "valid dotted bundle identifier accepted")
        check(appRequest.admissionClass == .routine, "app.open remains locally classified as routine")
    } else { check(false, "valid dotted bundle identifier accepted") }
    check(decode(envelope("app.open", #"{"bundle_identifier":"not a bundle id"}"#)) == .failure(.missingOrInvalidPayloadValue), "whitespace bundle identifier rejected")
    check(decode(envelope("app.open", #"{"bundle_identifier":"com\\apple\\finder"}"#)) == .failure(.missingOrInvalidPayloadValue), "backslash-separated bundle identifier rejected")
    check(decode(Data(String(repeating: " ", count: RemoteRequestDecoder.maximumEnvelopeBytes + 1).utf8)) == .failure(.envelopeTooLarge), "oversized envelope rejected")
    check(decode(Data("[]".utf8)) == .failure(.malformedJSON), "non-object envelope rejected")

    return checks
}
