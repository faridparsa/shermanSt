import Foundation

enum RuntimeCredentialInputValidation {
    static let maximumUTF8Bytes = 8 * 1024

    static func isValid(_ value: String) -> Bool {
        !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && value.utf8.count <= maximumUTF8Bytes
    }
}
