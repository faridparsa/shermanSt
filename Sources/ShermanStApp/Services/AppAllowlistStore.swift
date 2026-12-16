import Foundation

/// Locally persisted allowlist for `app.open` plus configurable sensitive-app
/// denylist for Supervised GUI Automation (/ ).
final class AppAllowlistStore: @unchecked Sendable {
    static let allowlistDefaultsKey = "apps.allowedBundleIdentifiers"
    static let guiSessionDurationDefaultsKey = "gui.sessionDurationSeconds"
    static let sensitiveAppDenylistDefaultsKey = "gui.sensitiveAppDenylist"

    static let defaultAllowedBundleIdentifiers: [String] = [
        "com.apple.finder",
        "com.apple.TextEdit",
        "com.apple.Preview",
        "com.apple.Terminal"
    ]

    static let shared = AppAllowlistStore()

    private let defaults: UserDefaults
    private let lock = NSLock()

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    static func isValidBundleIdentifier(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 255, !trimmed.contains("\0") else {
            return false
        }
        return trimmed.range(
            of: #"^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$"#,
            options: .regularExpression
        ) != nil
    }

    func allowedBundleIdentifiers() -> [String] {
        lock.lock(); defer { lock.unlock() }
        guard defaults.object(forKey: Self.allowlistDefaultsKey) != nil,
              let saved = defaults.stringArray(forKey: Self.allowlistDefaultsKey) else {
            return Self.defaultAllowedBundleIdentifiers
        }
        return Self.sanitizeBundleList(saved)
    }

    func isAllowed(bundleIdentifier: String) -> Bool {
        let trimmed = bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isValidBundleIdentifier(trimmed) else { return false }
        return allowedBundleIdentifiers().contains { $0.caseInsensitiveCompare(trimmed) == .orderedSame }
    }

    @discardableResult
    func addBundleIdentifier(_ bundleIdentifier: String) -> Bool {
        let trimmed = bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isValidBundleIdentifier(trimmed) else { return false }
        lock.lock(); defer { lock.unlock() }
        var list = currentAllowlistLocked()
        if !list.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            list.append(trimmed)
        }
        defaults.set(Self.sanitizeBundleList(list), forKey: Self.allowlistDefaultsKey)
        return true
    }

    func removeBundleIdentifier(_ bundleIdentifier: String) {
        let trimmed = bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        lock.lock(); defer { lock.unlock() }
        var list = currentAllowlistLocked()
        list.removeAll { $0.caseInsensitiveCompare(trimmed) == .orderedSame }
        defaults.set(Self.sanitizeBundleList(list), forKey: Self.allowlistDefaultsKey)
    }

    func resetAllowlistToDefaults() {
        lock.lock(); defer { lock.unlock() }
        defaults.removeObject(forKey: Self.allowlistDefaultsKey)
    }

    private func currentAllowlistLocked() -> [String] {
        guard defaults.object(forKey: Self.allowlistDefaultsKey) != nil,
              let saved = defaults.stringArray(forKey: Self.allowlistDefaultsKey) else {
            return Self.defaultAllowedBundleIdentifiers
        }
        return Self.sanitizeBundleList(saved)
    }

    private static func sanitizeBundleList(_ raw: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for entry in raw {
            let trimmed = entry.trimmingCharacters(in: .whitespacesAndNewlines)
            guard isValidBundleIdentifier(trimmed) else { continue }
            let lowered = trimmed.lowercased()
            if seen.insert(lowered).inserted {
                result.append(trimmed)
            }
        }
        return result
    }
}
