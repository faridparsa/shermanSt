#if DEBUG
import Foundation
import Security

enum DataProtectionKeychainProbe {
    private static var configuredAccessGroup: String? {
        let candidate = ProcessInfo.processInfo.environment["SHERMANST_KEYCHAIN_ACCESS_GROUP"]
            ?? (Bundle.main.object(forInfoDictionaryKey: "ShermanStKeychainAccessGroup") as? String)
        let trimmed = candidate?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    private static let service = "local.shermanst.validation.data-protection-keychain"
    private static let account = "synthetic-account-v1"
    private static let firstValue = Data((0..<32).map { UInt8(truncatingIfNeeded: $0 * 17 + 29) })
    private static let updatedValue = Data((0..<32).map { UInt8(truncatingIfNeeded: $0 * 31 + 7) })

    private static var itemQuery: [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: true
        ]
        if let accessGroup = configuredAccessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        return query
    }

    static func run(stage: String) -> String {
        guard Bundle.main.bundleIdentifier == "local.shermanst.app" else {
            return "FAIL: unexpected app bundle identifier"
        }

        switch stage {
        case "write":
            _ = SecItemDelete(itemQuery as CFDictionary)
            var addQuery = itemQuery
            addQuery[kSecValueData as String] = firstValue
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
            let status = SecItemAdd(addQuery as CFDictionary, nil)
            guard status == errSecSuccess else {
                return "FAIL: Data Protection Keychain add returned OSStatus \(status)"
            }
            return "PASS: synthetic Data Protection Keychain add; relaunch before verify"

        case "verify":
            defer { _ = SecItemDelete(itemQuery as CFDictionary) }
            guard copyValue() == firstValue else {
                return "FAIL: Data Protection Keychain copy after relaunch did not return the synthetic value"
            }
            let update = [kSecValueData as String: updatedValue] as CFDictionary
            let updateStatus = SecItemUpdate(itemQuery as CFDictionary, update)
            guard updateStatus == errSecSuccess else {
                return "FAIL: Data Protection Keychain update returned OSStatus \(updateStatus)"
            }
            guard copyValue() == updatedValue else {
                return "FAIL: Data Protection Keychain copy after update did not return the updated synthetic value"
            }
            let deleteStatus = SecItemDelete(itemQuery as CFDictionary)
            guard deleteStatus == errSecSuccess else {
                return "FAIL: Data Protection Keychain delete returned OSStatus \(deleteStatus)"
            }
            let missingStatus = copyStatus()
            guard missingStatus == errSecItemNotFound else {
                return "FAIL: missing-item lookup returned OSStatus \(missingStatus), expected \(errSecItemNotFound)"
            }
            return "PASS: Data Protection Keychain relaunch copy, update, delete, and missing-item behavior"

        case "denied-group":
            var deniedQuery = itemQuery
            deniedQuery[kSecAttrAccessGroup as String] = "UNENTITLED.local.shermanst.unentitled"
            deniedQuery[kSecValueData as String] = firstValue
            deniedQuery[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
            let status = SecItemAdd(deniedQuery as CFDictionary, nil)
            guard status == errSecMissingEntitlement else {
                return "FAIL: unauthorized access group returned OSStatus \(status), expected \(errSecMissingEntitlement)"
            }
            return "PASS: unauthorized Data Protection Keychain group rejected with errSecMissingEntitlement"

        default:
            return "FAIL: unknown Data Protection Keychain probe stage"
        }
    }

    private static func copyValue() -> Data? {
        var result: CFTypeRef?
        var query = itemQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else {
            return nil
        }
        return result as? Data
    }

    private static func copyStatus() -> OSStatus {
        var result: CFTypeRef?
        var query = itemQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        return SecItemCopyMatching(query as CFDictionary, &result)
    }
}
#endif
