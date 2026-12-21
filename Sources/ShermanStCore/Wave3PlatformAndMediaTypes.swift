import CryptoKit
import Foundation

// MARK: - In-App Release Update Checker Core Models

public struct SemanticVersion: Comparable, Codable, Equatable, Hashable, Sendable, CustomStringConvertible {
    public let major: Int
    public let minor: Int
    public let patch: Int
    public let prerelease: String?

    public init?(parsing raw: String) {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
            trimmed.removeFirst()
        }
        guard !trimmed.isEmpty else { return nil }

        // Strip build metadata (+...)
        if let plusIdx = trimmed.firstIndex(of: "+") {
            trimmed = String(trimmed[..<plusIdx])
        }

        let coreAndPre = trimmed.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        let coreParts = coreAndPre[0].split(separator: ".", omittingEmptySubsequences: false)
        guard coreParts.count >= 2 && coreParts.count <= 3 else { return nil }
        guard let maj = Int(coreParts[0]), maj >= 0,
              let min = Int(coreParts[1]), min >= 0 else { return nil }
        let pat: Int
        if coreParts.count == 3 {
            guard let p = Int(coreParts[2]), p >= 0 else { return nil }
            pat = p
        } else {
            pat = 0
        }

        let pre: String?
        if coreAndPre.count == 2 {
            let candidate = String(coreAndPre[1]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !candidate.isEmpty else { return nil }
            pre = candidate
        } else {
            pre = nil
        }

        self.major = maj
        self.minor = min
        self.patch = pat
        self.prerelease = pre
    }

    public init(major: Int, minor: Int, patch: Int, prerelease: String? = nil) {
        self.major = max(0, major)
        self.minor = max(0, minor)
        self.patch = max(0, patch)
        self.prerelease = prerelease?.isEmpty == false ? prerelease : nil
    }

    public var description: String {
        if let prerelease {
            return "\(major).\(minor).\(patch)-\(prerelease)"
        }
        return "\(major).\(minor).\(patch)"
    }

    public static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }

        switch (lhs.prerelease, rhs.prerelease) {
        case (nil, nil):
            return false
        case (_?, nil):
            // Prerelease precedes final release of same major.minor.patch
            return true
        case (nil, _?):
            return false
        case let (lPre?, rPre?):
            return comparePrerelease(lPre, rPre)
        }
    }

    private static func comparePrerelease(_ lhs: String, _ rhs: String) -> Bool {
        let lParts = lhs.split(separator: ".", omittingEmptySubsequences: false)
        let rParts = rhs.split(separator: ".", omittingEmptySubsequences: false)
        for idx in 0..<max(lParts.count, rParts.count) {
            if idx >= lParts.count { return true }
            if idx >= rParts.count { return false }
            let lStr = String(lParts[idx])
            let rStr = String(rParts[idx])
            let lInt = Int(lStr)
            let rInt = Int(rStr)
            switch (lInt, rInt) {
            case let (li?, ri?):
                if li != ri { return li < ri }
            case (_?, nil):
                return true
            case (nil, _?):
                return false
            case (nil, nil):
                if lStr != rStr { return lStr < rStr }
            }
        }
        return false
    }
}

public struct GitHubReleaseAsset: Codable, Equatable, Identifiable, Sendable {
    public var id: String { name }
    public let name: String
    public let downloadURL: String
    public let byteCount: Int64
    public let sha256: String?

    public init(name: String, downloadURL: String, byteCount: Int64, sha256: String? = nil) {
        self.name = name
        self.downloadURL = downloadURL
        self.byteCount = byteCount
        self.sha256 = sha256
    }
}

public struct GitHubReleaseInfo: Codable, Equatable, Sendable {
    public let tagName: String
    public let title: String
    public let body: String
    public let htmlURL: String
    public let publishedAt: Date?
    public let isPrerelease: Bool
    public let parsedVersion: SemanticVersion?
    public let expectedSHA256: String?
    public let assets: [GitHubReleaseAsset]

    public init(
        tagName: String,
        title: String,
        body: String,
        htmlURL: String,
        publishedAt: Date?,
        isPrerelease: Bool,
        parsedVersion: SemanticVersion?,
        expectedSHA256: String?,
        assets: [GitHubReleaseAsset]
    ) {
        self.tagName = tagName
        self.title = title
        self.body = body
        self.htmlURL = htmlURL
        self.publishedAt = publishedAt
        self.isPrerelease = isPrerelease
        self.parsedVersion = parsedVersion
        self.expectedSHA256 = expectedSHA256
        self.assets = assets
    }
}

public enum UpdateCheckStatus: String, Codable, Equatable, Sendable {
    case upToDate
    case updateAvailable
    case unableToCompare
}

public struct UpdateCheckEvaluation: Codable, Equatable, Sendable {
    public let currentVersion: String
    public let latestRelease: GitHubReleaseInfo
    public let status: UpdateCheckStatus
    public let summary: String

    public init(
        currentVersion: String,
        latestRelease: GitHubReleaseInfo,
        status: UpdateCheckStatus,
        summary: String
    ) {
        self.currentVersion = currentVersion
        self.latestRelease = latestRelease
        self.status = status
        self.summary = summary
    }
}

public enum ReleaseUpdateError: Error, Equatable, LocalizedError {
    case invalidJSON
    case missingTagName

    public var errorDescription: String? {
        switch self {
        case .invalidJSON:
            return "GitHub Releases response is not valid JSON."
        case .missingTagName:
            return "GitHub Releases response is missing tag_name."
        }
    }
}

public enum ReleaseUpdateEvaluator {
    public static func parseReleaseJSON(_ data: Data) throws -> GitHubReleaseInfo {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw ReleaseUpdateError.invalidJSON
        }
        guard let rawTag = (root["tag_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawTag.isEmpty else {
            throw ReleaseUpdateError.missingTagName
        }

        let title = ((root["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? rawTag
        let body = (root["body"] as? String) ?? ""
        let htmlURL = (root["html_url"] as? String) ?? ""
        let isPrerelease = (root["prerelease"] as? Bool) ?? false

        var publishedAt: Date? = nil
        if let rawDate = root["published_at"] as? String {
            let isoFractional = ISO8601DateFormatter()
            isoFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let isoBasic = ISO8601DateFormatter()
            isoBasic.formatOptions = [.withInternetDateTime]
            publishedAt = isoFractional.date(from: rawDate) ?? isoBasic.date(from: rawDate)
        }

        var assets: [GitHubReleaseAsset] = []
        if let rawAssets = root["assets"] as? [[String: Any]] {
            for item in rawAssets {
                guard let name = item["name"] as? String,
                      let dlURL = item["browser_download_url"] as? String else { continue }
                let size = (item["size"] as? NSNumber)?.int64Value ?? 0
                var digest: String? = nil
                if let rawDigest = item["digest"] as? String {
                    let cleaned = rawDigest.replacingOccurrences(of: "sha256:", with: "", options: [.caseInsensitive])
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if isValidSHA256Hex(cleaned) {
                        digest = cleaned.lowercased()
                    }
                }
                assets.append(GitHubReleaseAsset(name: name, downloadURL: dlURL, byteCount: size, sha256: digest))
            }
        }

        let dmgAssetDigest = assets.first(where: { $0.name.lowercased().hasSuffix(".dmg") })?.sha256
            ?? assets.first(where: { $0.sha256 != nil })?.sha256
        let bodyDigest = extractSHA256FromBody(body)
        let expectedSHA256 = dmgAssetDigest ?? bodyDigest

        return GitHubReleaseInfo(
            tagName: rawTag,
            title: title,
            body: body,
            htmlURL: htmlURL,
            publishedAt: publishedAt,
            isPrerelease: isPrerelease,
            parsedVersion: SemanticVersion(parsing: rawTag),
            expectedSHA256: expectedSHA256,
            assets: assets
        )
    }

    public static func evaluateUpdate(
        currentVersionString: String,
        latestRelease: GitHubReleaseInfo
    ) -> UpdateCheckEvaluation {
        guard let current = SemanticVersion(parsing: currentVersionString),
              let latest = latestRelease.parsedVersion else {
            return UpdateCheckEvaluation(
                currentVersion: currentVersionString,
                latestRelease: latestRelease,
                status: .unableToCompare,
                summary: "Current \(currentVersionString) vs. latest \(latestRelease.tagName)."
            )
        }
        if latest > current {
            return UpdateCheckEvaluation(
                currentVersion: currentVersionString,
                latestRelease: latestRelease,
                status: .updateAvailable,
                summary: "Sherman St \(latest) is available (current: \(current))."
            )
        }
        return UpdateCheckEvaluation(
            currentVersion: currentVersionString,
            latestRelease: latestRelease,
            status: .upToDate,
            summary: "Sherman St \(current) is up to date (latest: \(latest))."
        )
    }

    public static func extractSHA256FromBody(_ body: String) -> String? {
        let pattern = #"(?i)(?:sha[-_ ]?256[:\s`]*|`)([0-9a-f]{64})(?:`|\b)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let nsRange = NSRange(body.startIndex..<body.endIndex, in: body)
        if let match = regex.firstMatch(in: body, options: [], range: nsRange),
           match.numberOfRanges >= 2,
           let hexRange = Range(match.range(at: 1), in: body) {
            return String(body[hexRange]).lowercased()
        }
        return nil
    }

    public static func isValidSHA256Hex(_ raw: String) -> Bool {
        guard raw.count == 64 else { return false }
        return raw.unicodeScalars.allSatisfy { s in
            (s.value >= 48 && s.value <= 57) || (s.value >= 97 && s.value <= 102) || (s.value >= 65 && s.value <= 70)
        }
    }
}

// MARK: - Platform-Native Adapters, Session Recording & Scoped Port Forwarding Models

public enum AppleScriptLanguage: String, Codable, Equatable, CaseIterable, Sendable {
    case appleScript = "AppleScript"
    case javascript = "JavaScript"
}

public enum WindowsRegistryHive: String, Codable, Equatable, CaseIterable, Sendable {
    case hklm = "HKLM"
    case hkcu = "HKCU"
    case hkcr = "HKCR"
    case hku = "HKU"
    case hkcc = "HKCC"

    public static func parse(_ raw: String) -> WindowsRegistryHive? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() {
        case "HKLM", "HKEY_LOCAL_MACHINE": return .hklm
        case "HKCU", "HKEY_CURRENT_USER": return .hkcu
        case "HKCR", "HKEY_CLASSES_ROOT": return .hkcr
        case "HKU", "HKEY_USERS": return .hku
        case "HKCC", "HKEY_CURRENT_CONFIG": return .hkcc
        default: return nil
        }
    }
}

public enum WindowsRegistryGuardrail {
    public static let blockedHKLMPrefixes = ["SAM", "SECURITY"]

    public static func normalizedSubkey(_ raw: String) -> String {
        raw.replacingOccurrences(of: "/", with: "\\")
            .trimmingCharacters(in: CharacterSet(charactersIn: "\\ \t\r\n"))
    }

    public static func isValidSubkey(_ raw: String) -> Bool {
        let trimmed = normalizedSubkey(raw)
        guard !trimmed.isEmpty, trimmed.count <= 512, !trimmed.contains("\0") else { return false }
        let disallowed = CharacterSet(charactersIn: "\"'`$;|&<>\r\n")
        return trimmed.rangeOfCharacter(from: disallowed) == nil
    }

    public static func isBlockedKeyPath(hive: WindowsRegistryHive, subkey: String) -> Bool {
        guard hive == .hklm else { return false }
        let upper = normalizedSubkey(subkey).uppercased()
        for blocked in blockedHKLMPrefixes {
            if upper == blocked || upper.hasPrefix(blocked + "\\") {
                return true
            }
        }
        return false
    }
}

public struct PortForwardBinding: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let bindAddress: String
    public let localPort: UInt16
    public let remoteHost: String
    public let remotePort: UInt16
    public let targetKey: String
    public let scopeKey: String
    public let createdAt: Date
    public let expiresAt: Date?

    public init(
        id: String,
        bindAddress: String = "127.0.0.1",
        localPort: UInt16,
        remoteHost: String,
        remotePort: UInt16,
        targetKey: String,
        scopeKey: String,
        createdAt: Date = Date(),
        expiresAt: Date? = nil
    ) {
        self.id = id
        self.bindAddress = bindAddress
        self.localPort = localPort
        self.remoteHost = remoteHost
        self.remotePort = remotePort
        self.targetKey = targetKey
        self.scopeKey = scopeKey
        self.createdAt = createdAt
        self.expiresAt = expiresAt
    }

    public var specString: String {
        "\(bindAddress):\(localPort)->\(remoteHost):\(remotePort)"
    }
}

public enum ScopedPortForwardValidator {
    public static let strictLoopbackBindAddress = "127.0.0.1"
    public static let maximumForwardsPerScope = 4
    public static let maximumGlobalForwards = 8
    public static let defaultTTLSeconds = 900
    public static let minimumTTLSeconds = 30
    public static let maximumTTLSeconds = 3_600

    public static func isValidRemoteHost(_ host: String) -> Bool {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.count <= 253,
              !trimmed.contains("\0"),
              !trimmed.contains(where: { $0.isWhitespace }) else {
            return false
        }
        return trimmed.range(of: #"^[A-Za-z0-9.\-:]+$"#, options: .regularExpression) != nil
    }

    public static func isValidLocalBindPort(_ port: Int) -> Bool {
        port == 0 || (port >= 1024 && port <= 65_535)
    }

    public static func isValidRemotePort(_ port: Int) -> Bool {
        port >= 1 && port <= 65_535
    }

    public static func isStrictlyLoopbackBindSpec(_ spec: String) -> Bool {
        spec.hasPrefix("127.0.0.1:")
    }
}

public struct SessionRecordingMetadata: Codable, Equatable, Sendable {
    public let recordingID: String
    public let includeAudio: Bool
    public let startedAt: Date
    public let maxDurationSeconds: Int
    public let relativePath: String
    public let targetDescription: String

    public init(
        recordingID: String,
        includeAudio: Bool,
        startedAt: Date,
        maxDurationSeconds: Int,
        relativePath: String,
        targetDescription: String
    ) {
        self.recordingID = recordingID
        self.includeAudio = includeAudio
        self.startedAt = startedAt
        self.maxDurationSeconds = maxDurationSeconds
        self.relativePath = relativePath
        self.targetDescription = targetDescription
    }
}
