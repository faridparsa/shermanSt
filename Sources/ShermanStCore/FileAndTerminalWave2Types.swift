import CryptoKit
import Foundation

public enum FileReadEncoding: String, Codable, Equatable, Sendable {
    case utf8
    case base64
}

public enum FileWriteMode: String, Codable, Equatable, Sendable {
    case overwrite
    case append
    case createExclusive = "create_exclusive"
}

public enum FileEditMode: Equatable, Sendable {
    case exactMatch(oldText: String, newText: String, replaceAll: Bool)
    case lineRange(startLine: Int, endLine: Int, replacement: String)
}

public enum FileEditError: Error, Equatable, Sendable {
    case invalidArguments(String)
    case conflictSHA256Mismatch(expected: String, actual: String)
    case matchNotFound
    case ambiguousMatch(count: Int)
    case invalidLineRange(startLine: Int, endLine: Int, totalLines: Int)

    public var message: String {
        switch self {
        case let .invalidArguments(detail):
            return "INVALID_ARGUMENT: \(detail)"
        case let .conflictSHA256Mismatch(expected, actual):
            return "CONFLICT_SHA256_MISMATCH: Expected SHA-256 '\(expected)' does not match current file SHA-256 '\(actual)'."
        case .matchNotFound:
            return "MATCH_NOT_FOUND: old_text was not found in target file."
        case let .ambiguousMatch(count):
            return "AMBIGUOUS_MATCH: old_text matched \(count) occurrences; set replace_all=true or include more surrounding context."
        case let .invalidLineRange(startLine, endLine, totalLines):
            return "INVALID_LINE_RANGE: Line range \(startLine)...\(endLine) is out of bounds for file with \(totalLines) line(s)."
        }
    }
}

public struct FileEditOutcome: Equatable, Sendable {
    public let updatedText: String
    public let replacements: Int
    public let linesBefore: Int
    public let linesAfter: Int
    public let sha256Before: String
    public let sha256After: String
    public let diffPreview: String
}

/// Pure text editing & bounded unified-diff generator used by `file.edit`.
public enum FileEditEngine {
    public static let maximumDiffPreviewBytes = 8 * 1024

    public static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public static func applyEdit(
        to originalText: String,
        expectedSHA256: String? = nil,
        mode: FileEditMode
    ) -> Result<FileEditOutcome, FileEditError> {
        let beforeData = Data(originalText.utf8)
        let beforeHash = sha256Hex(beforeData)
        if let expectedSHA256 {
            let normExpected = expectedSHA256.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !normExpected.isEmpty else {
                return .failure(.invalidArguments("expected_sha256 cannot be empty when supplied."))
            }
            if normExpected != beforeHash {
                return .failure(.conflictSHA256Mismatch(expected: normExpected, actual: beforeHash))
            }
        }

        let linesBefore = countLines(originalText)
        let updatedText: String
        let replacements: Int

        switch mode {
        case let .exactMatch(oldText, newText, replaceAll):
            guard !oldText.isEmpty else {
                return .failure(.invalidArguments("old_text cannot be empty."))
            }
            var ranges: [Range<String.Index>] = []
            var cursor = originalText.startIndex
            while cursor < originalText.endIndex,
                  let found = originalText.range(of: oldText, range: cursor..<originalText.endIndex) {
                ranges.append(found)
                cursor = found.upperBound
            }
            if ranges.isEmpty {
                return .failure(.matchNotFound)
            }
            if ranges.count > 1 && !replaceAll {
                return .failure(.ambiguousMatch(count: ranges.count))
            }
            if replaceAll {
                updatedText = originalText.replacingOccurrences(of: oldText, with: newText)
                replacements = ranges.count
            } else {
                var mutable = originalText
                mutable.replaceSubrange(ranges[0], with: newText)
                updatedText = mutable
                replacements = 1
            }

        case let .lineRange(startLine, endLine, replacement):
            guard startLine >= 1, endLine >= startLine else {
                return .failure(.invalidArguments("start_line must be >= 1 and end_line >= start_line."))
            }
            var lines = splitPreservingEmptyTrailing(originalText)
            let totalLines = lines.count
            guard startLine <= totalLines, endLine <= totalLines else {
                return .failure(.invalidLineRange(startLine: startLine, endLine: endLine, totalLines: totalLines))
            }
            let replacementLines = splitPreservingEmptyTrailing(replacement)
            lines.replaceSubrange((startLine - 1)..<endLine, with: replacementLines)
            updatedText = lines.joined(separator: "\n")
            replacements = 1
        }

        let afterData = Data(updatedText.utf8)
        let afterHash = sha256Hex(afterData)
        let linesAfter = countLines(updatedText)
        let diff = makeDiffPreview(original: originalText, updated: updatedText)

        return .success(FileEditOutcome(
            updatedText: updatedText,
            replacements: replacements,
            linesBefore: linesBefore,
            linesAfter: linesAfter,
            sha256Before: beforeHash,
            sha256After: afterHash,
            diffPreview: diff
        ))
    }

    private static func countLines(_ text: String) -> Int {
        if text.isEmpty { return 0 }
        return splitPreservingEmptyTrailing(text).count
    }

    private static func splitPreservingEmptyTrailing(_ text: String) -> [String] {
        text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    }

    public static func makeDiffPreview(original: String, updated: String) -> String {
        let oldLines = splitPreservingEmptyTrailing(original)
        let newLines = splitPreservingEmptyTrailing(updated)

        var prefixCount = 0
        let minCount = min(oldLines.count, newLines.count)
        while prefixCount < minCount && oldLines[prefixCount] == newLines[prefixCount] {
            prefixCount += 1
        }

        var oldSuffix = oldLines.count
        var newSuffix = newLines.count
        while oldSuffix > prefixCount && newSuffix > prefixCount && oldLines[oldSuffix - 1] == newLines[newSuffix - 1] {
            oldSuffix -= 1
            newSuffix -= 1
        }

        if prefixCount == oldLines.count && prefixCount == newLines.count {
            return "(no textual changes)"
        }

        let ctxStart = max(0, prefixCount - 2)
        let ctxEndOld = min(oldLines.count, oldSuffix + 2)
        let ctxEndNew = min(newLines.count, newSuffix + 2)
        var out: [String] = [
            "@@ -\(ctxStart + 1),\(max(0, ctxEndOld - ctxStart)) +\(ctxStart + 1),\(max(0, ctxEndNew - ctxStart)) @@"
        ]
        for idx in ctxStart..<prefixCount {
            out.append(" \(oldLines[idx])")
        }
        for idx in prefixCount..<oldSuffix {
            out.append("-\(oldLines[idx])")
        }
        for idx in prefixCount..<newSuffix {
            out.append("+\(newLines[idx])")
        }
        for idx in oldSuffix..<ctxEndOld {
            out.append(" \(oldLines[idx])")
        }

        var joined = out.joined(separator: "\n")
        if joined.utf8.count > maximumDiffPreviewBytes {
            let truncated = String(joined.prefix(maximumDiffPreviewBytes - 32))
            joined = truncated + "\n... [diff truncated]"
        }
        return joined
    }
}

/// Pure safe glob matcher (`*`, `**`, `?`) for `file.search` and `file.grep`.
public enum FileGlobMatcher {
    public static func matches(relativePath: String, filename: String, pattern: String) -> Bool {
        let trimmed = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        let target: String
        if trimmed.contains("/") {
            target = relativePath
        } else {
            target = filename
        }
        return matchGlob(pattern: trimmed.lowercased(), text: target.lowercased())
    }

    private static func matchGlob(pattern: String, text: String) -> Bool {
        if pattern.isEmpty {
            return text.isEmpty
        }
        // Handle `/**/` matching zero or more directories (e.g. `a/**/b` matching `a/b`).
        if let range = pattern.range(of: "/**/") {
            let collapsed = String(pattern[..<range.lowerBound]) + "/" + String(pattern[range.upperBound...])
            if matchGlob(pattern: collapsed, text: text) {
                return true
            }
        }
        // Normalize `**/` prefixes gracefully when matching shallow relative paths.
        if pattern.hasPrefix("**/") {
            let stripped = String(pattern.dropFirst(3))
            if !stripped.isEmpty && matchGlob(pattern: stripped, text: text) {
                return true
            }
        }

        let pChars = Array(pattern)
        let tChars = Array(text)
        let pCount = pChars.count
        let tCount = tChars.count

        var dp = Array(repeating: Array(repeating: false, count: tCount + 1), count: pCount + 1)
        dp[0][0] = true
        for i in 1...pCount {
            if pChars[i - 1] == "*" {
                dp[i][0] = dp[i - 1][0]
            }
        }
        guard tCount > 0 else {
            return dp[pCount][0]
        }

        for i in 1...pCount {
            let pc = pChars[i - 1]
            let isDoubleStar = (pc == "*" && i >= 2 && pChars[i - 2] == "*")
            for j in 1...tCount {
                let tc = tChars[j - 1]
                if pc == "*" {
                    let matchOne = isDoubleStar ? true : (tc != "/")
                    dp[i][j] = dp[i - 1][j] || (matchOne && dp[i][j - 1])
                } else if pc == "?" {
                    dp[i][j] = (tc != "/") && dp[i - 1][j - 1]
                } else {
                    dp[i][j] = (pc == tc) && dp[i - 1][j - 1]
                }
            }
        }
        return dp[pCount][tCount]
    }
}

public enum BinaryContentProbe {
    public static func looksBinary(_ data: Data) -> Bool {
        let sample = data.prefix(8_192)
        if sample.contains(0) {
            return true
        }
        return String(data: data, encoding: .utf8) == nil
    }
}

public enum PTYSessionState: String, Codable, Equatable, Sendable {
    case running
    case exited
    case terminated
}

public enum PTYSignalKind: String, Codable, Equatable, Sendable {
    case sigint = "SIGINT"
    case sigterm = "SIGTERM"
    case eof = "EOF"
}

public enum Wave2FileConstants {
    public static let defaultChunkReadBytes = 1_048_576
    public static let maxChunkReadBytes = 4 * 1_048_576
    public static let maxSingleWriteBytes = 4 * 1_048_576
    public static let defaultBridgeSyncMaxBytes = 64 * 1_048_576
    public static let maxBridgeSyncMaxBytes = 256 * 1_048_576
    public static let defaultBridgeExcludePatterns: [String] = [
        ".DS_Store",
        ".git",
        ".ssh",
        "Keychains",
        ".shermanst-tmp-*"
    ]
}

extension ProjectWorkspaceSecurity {
    private static let privateKeyPEMMarkers: [String] = [
        "-----BEGIN OPENSSH PRIVATE KEY-----",
        "-----BEGIN ENCRYPTED PRIVATE KEY-----",
        "-----BEGIN EC PRIVATE KEY-----",
        "-----BEGIN RSA PRIVATE KEY-----",
        "-----BEGIN PRIVATE KEY-----"
    ]

    private static let sourceCodeExemptExtensions: Set<String> = [
        "swift", "py", "js", "jsx", "ts", "tsx", "go", "rs", "java", "kt",
        "c", "cc", "cpp", "h", "hpp", "m", "mm", "rb", "sh", "zsh", "md", "txt"
    ]

    /// Single source of truth sensitive-file detector combining PrivateKeyFormatProbe,
    /// OpenSSH/PEM content markers, path/filename indicators, and SensitiveDataClassifier.
    /// Source-code files that only match substring tokens (`credential`, `secret`, `password`)
    /// are exempted only after passing a full content scan with zero secret/private-key markers.
    public static func isSensitiveCandidate(components: [String], data: Data) -> Bool {
        if case .privateKey = PrivateKeyFormatProbe.inspect(data, inspectionAuthorized: true) {
            return true
        }
        if !data.isEmpty, let text = String(data: data, encoding: .utf8) {
            let upper = text.uppercased()
            if privateKeyPEMMarkers.contains(where: { upper.contains($0) }) {
                return true
            }
        }
        let lowerComponents = components.map { $0.lowercased() }
        if lowerComponents.contains(".ssh") {
            return true
        }
        let filenameLower = lowerComponents.last ?? ""
        let isExplicitKeyFile = filenameLower == ".env" || filenameLower.hasPrefix(".env.") ||
            filenameLower.hasSuffix(".pem") || filenameLower.hasSuffix(".key") ||
            filenameLower.hasSuffix(".p12") || filenameLower.hasSuffix(".pfx") ||
            filenameLower == "id_rsa" || filenameLower.hasPrefix("id_rsa.") ||
            filenameLower == "id_ed25519" || filenameLower.hasPrefix("id_ed25519.") ||
            filenameLower == "id_ecdsa" || filenameLower.hasPrefix("id_ecdsa.") ||
            filenameLower == "id_dsa" || filenameLower.hasPrefix("id_dsa.")
        if isExplicitKeyFile {
            return true
        }
        let matchesSubstringOnly = filenameLower.contains("secret") ||
            filenameLower.contains("password") || filenameLower.contains("credential")
        if matchesSubstringOnly {
            // Exempt source-code files only after a full content scan finds zero secret markers.
            let ext = (filenameLower as NSString).pathExtension
            if !data.isEmpty && sourceCodeExemptExtensions.contains(ext) {
                if let text = String(data: data, encoding: .utf8) {
                    let upper = text.uppercased()
                    let hasContentSecret = privateKeyPEMMarkers.contains(where: { upper.contains($0) })
                    if !hasContentSecret {
                        return false
                    }
                }
            }
            return true
        }
        let meta = SensitiveItemMetadata(
            itemIdentifier: components.last ?? "unknown",
            structuredField: nil,
            itemIsAuthoritativelyMarkedPrivateKey: false,
            isContainerOnlyEvidence: false,
            filenameOrExtensionLooksKeyLike: false,
            hasPasswordLikeLabelOnly: false
        )
        switch SensitiveDataClassifier.classify(metadata: meta) {
        case .password, .privateKey:
            return true
        case .ambiguous, .notSensitive:
            return false
        }
    }
}
