import Foundation
import Security

/// Safe, non-secret error categories for the local Runtime API credential store.
enum RuntimeCredentialStoreFailure: Error, Equatable {
    case mainThreadForbidden
    case invalidCredential
    case missingCredential
    case duplicateCredential
    case keychainLockedOrUnavailable
    case userCancelled
    case cancelled
    case missingEntitlement
    case storeFailed(OSStatus)
    case replaceFailed(OSStatus)
    case lookupFailed(OSStatus)
    case deleteFailed(OSStatus)
    case fifoHandoffFailed(DarwinTunnelRuntimeKeyFIFOFailure)
}

/// Maps Security.framework statuses without ever including item attributes or
/// secret bytes in an error or diagnostic.
enum RuntimeCredentialStatusMapper {
    static func failure(_ status: OSStatus, operation: Operation) -> RuntimeCredentialStoreFailure {
        switch status {
        case errSecInteractionNotAllowed:
            return .keychainLockedOrUnavailable
        case errSecUserCanceled:
            return .userCancelled
        case errSecMissingEntitlement:
            return .missingEntitlement
        case errSecDuplicateItem:
            return .duplicateCredential
        case errSecItemNotFound:
            return .missingCredential
        default:
            switch operation {
            case .store: return .storeFailed(status)
            case .replace: return .replaceFailed(status)
            case .lookup: return .lookupFailed(status)
            case .delete: return .deleteFailed(status)
            }
        }
    }

    enum Operation {
        case store
        case replace
        case lookup
        case delete
    }
}

/// Owns mutable secret bytes and zeros them immediately on consumption or deinit.
final class RuntimeCredentialInputBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: Data

    init(_ bytes: Data) {
        self.bytes = bytes
    }

    func consume<T>(_ body: (inout Data) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        defer { Self.clear(&bytes) }
        return body(&bytes)
    }

    var isEmpty: Bool {
        lock.lock()
        defer { lock.unlock() }
        return bytes.isEmpty
    }

    deinit {
        lock.lock()
        Self.clear(&bytes)
        lock.unlock()
    }

    private static func clear(_ data: inout Data) {
        if !data.isEmpty {
            data.resetBytes(in: 0..<data.count)
            data.removeAll(keepingCapacity: false)
        }
    }
}

final class RuntimeCredentialHandoffCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }
}

/// Storage backend for the local Runtime API key.
/// Signed Apple Development builds default to `.dataProtectionKeychain`.
/// Ad-hoc / unsigned local-dev builds may explicitly opt into `.localDevLoginKeychain`.
enum RuntimeCredentialStorageMode: String, Equatable, Sendable {
    case dataProtectionKeychain
    case localDevLoginKeychain
}

/// Owns exactly one Runtime API key item in the app's Data Protection Keychain
/// access group (or, when explicitly opted in for unsigned local-dev builds,
/// the standard macOS login Keychain). Deliberately exposes no raw secret getter.
final class DataProtectionKeychainCredentialStore: @unchecked Sendable {
    static let localDevFallbackDefaultsKey = "connection.allowLocalDevKeychainFallback"

    static let runtime = DataProtectionKeychainCredentialStore(
        service: "local.shermanst.app.runtime-credential",
        account: "secure-mcp-tunnel.runtime-api-key",
        mode: .dataProtectionKeychain
    )

    static let localDevFallback = DataProtectionKeychainCredentialStore(
        service: "local.shermanst.app.runtime-credential.local-dev",
        account: "secure-mcp-tunnel.runtime-api-key",
        mode: .localDevLoginKeychain
    )

    static func activeRuntimeStore() -> DataProtectionKeychainCredentialStore {
        if UserDefaults.standard.bool(forKey: localDevFallbackDefaultsKey) {
            return .localDevFallback
        }
        return .runtime
    }

    private static var configuredAccessGroup: String? {
        guard let value = Bundle.main.object(forInfoDictionaryKey: "ShermanStKeychainAccessGroup") as? String else {
            return nil
        }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static let maximumCredentialBytes = 8 * 1024
    private static let serialQueue = DispatchQueue(label: "local.shermanst.keychain-credentials", qos: .userInitiated)

    let mode: RuntimeCredentialStorageMode
    private let service: String
    private let account: String

    /// Internal initializer permits a separate synthetic service in DEBUG tests.
    init(
        service: String,
        account: String = "runtime-api-key",
        mode: RuntimeCredentialStorageMode = .dataProtectionKeychain
    ) {
        self.service = service
        self.account = account
        self.mode = mode
    }

    /// Stores a new item and refuses to overwrite an existing credential.
    func storeRuntimeKey(_ credential: Data) -> Result<Void, RuntimeCredentialStoreFailure> {
        guard !credential.isEmpty, credential.count <= Self.maximumCredentialBytes else {
            return .failure(.invalidCredential)
        }
        guard !Thread.isMainThread else { return .failure(.mainThreadForbidden) }
        return Self.serialQueue.sync {
            var mutable = credential
            defer { Self.clear(&mutable) }
            var attributes = baseQuery
            attributes[kSecValueData as String] = mutable
            attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            let status = SecItemAdd(attributes as CFDictionary, nil)
            guard status == errSecSuccess else {
                return .failure(RuntimeCredentialStatusMapper.failure(status, operation: .store))
            }
            return .success(())
        }
    }

    /// Convenience wrapper for synthetic callers that already own an immutable
    /// Data value. Production UI uses the consuming overload below.
    func replaceRuntimeKey(_ credential: Data) -> Result<Void, RuntimeCredentialStoreFailure> {
        var mutable = credential
        return replaceRuntimeKey(consuming: &mutable)
    }

    /// Replaces the existing item, or creates it if it does not yet exist.
    /// The caller's mutable input is zeroed on every return path.
    /// A duplicate race is reconciled with one bounded update retry.
    func replaceRuntimeKey(consuming credential: inout Data) -> Result<Void, RuntimeCredentialStoreFailure> {
        guard !credential.isEmpty, credential.count <= Self.maximumCredentialBytes else {
            Self.clear(&credential)
            return .failure(.invalidCredential)
        }
        guard !Thread.isMainThread else {
            Self.clear(&credential)
            return .failure(.mainThreadForbidden)
        }
        return Self.serialQueue.sync {
            defer { Self.clear(&credential) }
            let update = [kSecValueData as String: credential] as CFDictionary
            let firstUpdate = SecItemUpdate(baseQuery as CFDictionary, update)
            if firstUpdate == errSecSuccess { return .success(()) }
            guard firstUpdate == errSecItemNotFound else {
                return .failure(RuntimeCredentialStatusMapper.failure(firstUpdate, operation: .replace))
            }

            var attributes = baseQuery
            attributes[kSecValueData as String] = credential
            attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            let addStatus = SecItemAdd(attributes as CFDictionary, nil)
            if addStatus == errSecSuccess { return .success(()) }
            guard addStatus == errSecDuplicateItem else {
                return .failure(RuntimeCredentialStatusMapper.failure(addStatus, operation: .replace))
            }
            let retryStatus = SecItemUpdate(baseQuery as CFDictionary, update)
            guard retryStatus == errSecSuccess else {
                return .failure(RuntimeCredentialStatusMapper.failure(retryStatus, operation: .replace))
            }
            return .success(())
        }
    }

    /// Checks item presence without returning secret bytes.
    func hasRuntimeKey() -> Result<Bool, RuntimeCredentialStoreFailure> {
        guard !Thread.isMainThread else { return .failure(.mainThreadForbidden) }
        return Self.serialQueue.sync {
            var query = baseQuery
            query[kSecReturnAttributes as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            let status = SecItemCopyMatching(query as CFDictionary, nil)
            if status == errSecSuccess { return .success(true) }
            if status == errSecItemNotFound { return .success(false) }
            return .failure(RuntimeCredentialStatusMapper.failure(status, operation: .lookup))
        }
    }

    /// Deletes the item. Missing is an idempotent successful clear.
    func clearRuntimeKey() -> Result<Void, RuntimeCredentialStoreFailure> {
        guard !Thread.isMainThread else { return .failure(.mainThreadForbidden) }
        return Self.serialQueue.sync {
            let status = SecItemDelete(baseQuery as CFDictionary)
            if status == errSecSuccess || status == errSecItemNotFound { return .success(()) }
            return .failure(RuntimeCredentialStatusMapper.failure(status, operation: .delete))
        }
    }

    /// Retrieves the key only inside this module and immediately consumes it
    /// through the session's one-shot FIFO writer. No getter is exposed.
    func handoffRuntimeKey(
        to session: DarwinTunnelPeerSessionDirectory,
        cancellation: RuntimeCredentialHandoffCancellation = RuntimeCredentialHandoffCancellation()
    ) -> Result<Void, RuntimeCredentialStoreFailure> {
        guard !Thread.isMainThread else { return .failure(.mainThreadForbidden) }
        return Self.serialQueue.sync {
            guard !cancellation.isCancelled else { return .failure(.cancelled) }
            var query = baseQuery
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            var result: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            guard status == errSecSuccess else {
                return .failure(RuntimeCredentialStatusMapper.failure(status, operation: .lookup))
            }
            guard var credential = result as? Data,
                  !credential.isEmpty,
                  credential.count <= Self.maximumCredentialBytes else {
                return .failure(.invalidCredential)
            }
            result = nil
            defer { Self.clear(&credential) }
            switch session.writeRuntimeKeyOnce(
                credential: &credential,
                isCancelled: { cancellation.isCancelled }
            ) {
            case .success:
                return .success(())
            case .failure(.cancelled):
                return .failure(.cancelled)
            case let .failure(error):
                return .failure(.fifoHandoffFailed(error))
            }
        }
    }

    private var baseQuery: [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        if mode == .dataProtectionKeychain {
            if let accessGroup = Self.configuredAccessGroup {
                query[kSecAttrAccessGroup as String] = accessGroup
            }
            query[kSecUseDataProtectionKeychain as String] = true
        }
        return query
    }

    private static func clear(_ data: inout Data) {
        if !data.isEmpty {
            data.resetBytes(in: 0..<data.count)
            data.removeAll(keepingCapacity: false)
        }
    }
}
