#if DEBUG
import Darwin
import Foundation
import Security

func runDataProtectionKeychainCredentialStoreChecks(mainThreadRejectionVerified: Bool) -> String {
    var checks = 0
    func expect(_ condition: @autoclosure () -> Bool, _ label: String) -> String? {
        checks += 1
        return condition() ? nil : "FAIL: \(label)"
    }

    let store = DataProtectionKeychainCredentialStore(
        service: "local.shermanst.validation.credential-store",
        account: "synthetic-runtime-key"
    )
    let first = Data("SHERMAN-ST-SYNTHETIC-RUNTIME-KEY-V1".utf8)
    let replacement = Data("SHERMAN-ST-SYNTHETIC-RUNTIME-KEY-V2".utf8)

    guard case .success = store.clearRuntimeKey() else {
        return "FAIL: initial synthetic item cleanup failed"
    }
    guard case let .success(initialPresence) = store.hasRuntimeKey(), !initialPresence else {
        return "FAIL: synthetic item unexpectedly present before add"
    }
    guard case .success = store.storeRuntimeKey(first) else {
        return "FAIL: Data Protection Keychain store failed"
    }
    if let failure = expect(store.hasRuntimeKey() == .success(true), "stored item presence") { return failure }
    if let failure = expect({ if case .failure(.duplicateCredential) = store.storeRuntimeKey(first) { return true }; return false }(), "duplicate item rejection") { return failure }
    func verifyOneShotHandoff(expected: Data) -> (Bool, String) {
        let session: DarwinTunnelPeerSessionDirectory
        switch DarwinTunnelPeerSessionDirectory.createFromMainBundle() {
        case let .failure(error):
            return (false, "session create: \(error)")
        case let .success(value):
            session = value
        }
        guard case .success = session.writeProfile(
            tunnelID: "tunnel_0123456789abcdef0123456789abcdef"
        ) else {
            _ = session.cleanupAfterVerifiedExit()
            return (false, "synthetic profile staging failed")
        }
        guard let profileData = try? Data(contentsOf: URL(fileURLWithPath: session.paths.profile)),
              profileData.range(of: expected) == nil else {
            _ = session.cleanupAfterVerifiedExit()
            return (false, "synthetic credential marker appeared in profile bytes")
        }

        final class ReadBox: @unchecked Sendable {
            let lock = NSLock()
            var bytes = Data()
            var succeeded = false
        }
        let box = ReadBox()
        let fifoPath = session.paths.runtimeKeyFIFO
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let descriptor = Darwin.open(
                fifoPath,
                O_RDONLY | O_CLOEXEC | O_NOFOLLOW
            )
            guard descriptor >= 0 else {
                group.leave()
                return
            }
            var received = Data()
            var buffer = [UInt8](repeating: 0, count: 1_024)
            var valid = true
            while true {
                let count = Darwin.read(descriptor, &buffer, buffer.count)
                if count == 0 { break }
                if count < 0 {
                    if errno == EINTR { continue }
                    valid = false
                    break
                }
                received.append(contentsOf: buffer.prefix(count))
                if received.count > 8 * 1024 { valid = false; break }
            }
            _ = Darwin.close(descriptor)
            box.lock.lock()
            box.bytes = received
            box.succeeded = valid
            box.lock.unlock()
            group.leave()
        }

        let handoff: Bool
        let handoffReason: String
        switch store.handoffRuntimeKey(to: session) {
        case .success:
            handoff = true
            handoffReason = "handoff passed"
        case let .failure(error):
            handoff = false
            handoffReason = "handoff failed: \(error)"
        }
        let readerFinished = group.wait(timeout: .now() + 6) == .success
        box.lock.lock()
        let bytesMatch = box.succeeded && box.bytes == expected
        box.bytes.resetBytes(in: 0..<box.bytes.count)
        box.bytes.removeAll(keepingCapacity: false)
        box.lock.unlock()
        let cleanup: Bool
        if case .success = session.cleanupAfterVerifiedExit() { cleanup = true }
        else { cleanup = false }
        let passed = handoff && readerFinished && bytesMatch && cleanup
        return (passed, "\(handoffReason); readerFinished=\(readerFinished); bytesMatch=\(bytesMatch); cleanup=\(cleanup)")
    }

    let firstHandoff = verifyOneShotHandoff(expected: first)
    if let failure = expect(firstHandoff.0, "first stored credential reaches the FIFO reader exactly once (\(firstHandoff.1))") { return failure }
    let replacementInput = RuntimeCredentialInputBuffer(replacement)
    let replacementResult = replacementInput.consume {
        store.replaceRuntimeKey(consuming: &$0)
    }
    guard case .success = replacementResult else {
        return "FAIL: Data Protection Keychain replace failed"
    }
    if let failure = expect(replacementInput.isEmpty, "consuming UI credential buffer is zeroed after Keychain replace") { return failure }
    var invalidInput = Data()
    let invalidResult = store.replaceRuntimeKey(consuming: &invalidInput)
    if let failure = expect(
        { if case .failure(.invalidCredential) = invalidResult { return invalidInput.isEmpty }; return false }(),
        "invalid consuming credential input is zeroed on rejection"
    ) { return failure }
    if let failure = expect(store.hasRuntimeKey() == .success(true), "replacement item presence") { return failure }
    let replacementHandoff = verifyOneShotHandoff(expected: replacement)
    if let failure = expect(replacementHandoff.0, "replacement credential reaches the next FIFO reader (\(replacementHandoff.1))") { return failure }
    func containsMarker(_ marker: Data, in value: Any) -> Bool {
        if let data = value as? Data { return data.range(of: marker) != nil }
        if let string = value as? String { return Data(string.utf8).range(of: marker) != nil }
        return false
    }
    for marker in [first, replacement] {
        let inPreferences = UserDefaults.standard.dictionaryRepresentation().values.contains {
            containsMarker(marker, in: $0)
        }
        let inArguments = ProcessInfo.processInfo.arguments.contains {
            Data($0.utf8).range(of: marker) != nil
        }
        let inEnvironment = ProcessInfo.processInfo.environment.values.contains {
            Data($0.utf8).range(of: marker) != nil
        }
        if let failure = expect(!inPreferences, "synthetic credential marker absent from UserDefaults") { return failure }
        if let failure = expect(!inArguments, "synthetic credential marker absent from process arguments") { return failure }
        if let failure = expect(!inEnvironment, "synthetic credential marker absent from process environment") { return failure }
    }
    let cancellationSession: DarwinTunnelPeerSessionDirectory
    switch DarwinTunnelPeerSessionDirectory.createFromMainBundle() {
    case .failure:
        return "FAIL: unable to create cancellation fixture session"
    case let .success(value):
        cancellationSession = value
    }
    guard case .success = cancellationSession.writeProfile(
        tunnelID: "tunnel_0123456789abcdef0123456789abcdef"
    ) else {
        _ = cancellationSession.cleanupAfterVerifiedExit()
        return "FAIL: unable to stage cancellation fixture profile"
    }
    let cancellation = RuntimeCredentialHandoffCancellation()
    DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(50)) {
        cancellation.cancel()
    }
    let cancellationStart = DispatchTime.now().uptimeNanoseconds
    let cancellationResult = store.handoffRuntimeKey(to: cancellationSession, cancellation: cancellation)
    let cancellationElapsed = DispatchTime.now().uptimeNanoseconds - cancellationStart
    if let failure = expect(
        { if case .failure(.cancelled) = cancellationResult { return true }; return false }(),
        "user cancellation aborts a pending FIFO reader rendezvous"
    ) { _ = cancellationSession.cleanupAfterVerifiedExit(); return failure }
    if let failure = expect(cancellationElapsed < 2_000_000_000, "cancelled FIFO rendezvous returns before its five-second deadline") {
        _ = cancellationSession.cleanupAfterVerifiedExit(); return failure
    }
    if let failure = expect({ if case .success = cancellationSession.cleanupAfterVerifiedExit() { return true }; return false }(), "cancelled handoff session cleanup") { return failure }
    guard case .success = store.clearRuntimeKey() else {
        return "FAIL: Data Protection Keychain clear failed"
    }
    if let failure = expect(store.hasRuntimeKey() == .success(false), "clear removes item") { return failure }
    guard case .success = store.clearRuntimeKey() else {
        return "FAIL: repeated clear was not idempotent"
    }

    let operations: [RuntimeCredentialStatusMapper.Operation] = [.store, .replace, .lookup, .delete]
    let availabilityMappings: [(OSStatus, RuntimeCredentialStoreFailure)] = [
        (errSecInteractionNotAllowed, .keychainLockedOrUnavailable),
        (errSecUserCanceled, .userCancelled),
        (errSecMissingEntitlement, .missingEntitlement)
    ]
    var mappings: [(OSStatus, RuntimeCredentialStatusMapper.Operation, RuntimeCredentialStoreFailure)] = []
    for (status, expected) in availabilityMappings {
        for operation in operations {
            mappings.append((status, operation, expected))
        }
    }
    mappings.append(contentsOf: [
        (errSecDuplicateItem, .store, .duplicateCredential),
        (errSecItemNotFound, .lookup, .missingCredential),
        (errSecParam, .store, .storeFailed(errSecParam)),
        (errSecParam, .replace, .replaceFailed(errSecParam)),
        (errSecParam, .lookup, .lookupFailed(errSecParam)),
        (errSecParam, .delete, .deleteFailed(errSecParam))
    ])
    for (status, operation, expected) in mappings {
        if let failure = expect(
            RuntimeCredentialStatusMapper.failure(status, operation: operation) == expected,
            "safe status mapping \(status)"
        ) { return failure }
    }

    if let failure = expect(
        { if case .failure(.invalidCredential) = store.storeRuntimeKey(Data()) { return true }; return false }(),
        "empty credential rejected"
    ) { return failure }
    if let failure = expect(
        { if case .failure(.invalidCredential) = store.storeRuntimeKey(Data(repeating: 0x41, count: 8 * 1024 + 1)) { return true }; return false }(),
        "oversized credential rejected"
    ) { return failure }
    if let failure = expect(mainThreadRejectionVerified, "main-thread Keychain call rejected") { return failure }

    return "PASS: \(checks) Data Protection Keychain credential-store invariants; synthetic item deleted"
}
#endif

#if DEBUG
func runDataProtectionKeychainResignPrepare() -> String {
    let store = DataProtectionKeychainCredentialStore(
        service: "local.shermanst.validation.resign",
        account: "synthetic-resign-key"
    )
    guard case .success = store.clearRuntimeKey(),
          case .success = store.storeRuntimeKey(Data("SHERMAN-ST-SYNTHETIC-RESIGN-CHECK".utf8)),
          case .success(true) = store.hasRuntimeKey() else {
        _ = store.clearRuntimeKey()
        return "FAIL: unable to prepare synthetic Keychain re-sign persistence fixture"
    }
    return "PASS: synthetic Data Protection Keychain item prepared for same-team app re-sign check"
}

func runDataProtectionKeychainResignVerify() -> String {
    let store = DataProtectionKeychainCredentialStore(
        service: "local.shermanst.validation.resign",
        account: "synthetic-resign-key"
    )
    guard case .success(true) = store.hasRuntimeKey() else {
        _ = store.clearRuntimeKey()
        return "FAIL: synthetic Data Protection Keychain item did not survive app re-sign"
    }
    guard case .success = store.clearRuntimeKey(),
          case .success(false) = store.hasRuntimeKey() else {
        _ = store.clearRuntimeKey()
        return "FAIL: synthetic Data Protection Keychain re-sign fixture cleanup failed"
    }
    return "PASS: synthetic Data Protection Keychain item survived same-team app re-sign and was deleted"
}

func runDataProtectionKeychainResignCleanup() -> String {
    let store = DataProtectionKeychainCredentialStore(
        service: "local.shermanst.validation.resign",
        account: "synthetic-resign-key"
    )
    guard case .success = store.clearRuntimeKey(),
          case .success(false) = store.hasRuntimeKey() else {
        return "FAIL: synthetic re-sign fixture cleanup failed"
    }
    return "PASS: synthetic re-sign fixture cleanup confirmed"
}
#endif
