import Foundation

/// A fenced Markdown code block extracted from a documentation section.
public struct DocumentationCodeBlock: Codable, Equatable, Hashable, Sendable, Identifiable {
    public let id: String
    public let language: String
    public let code: String

    public init(id: String, language: String, code: String) {
        self.id = id
        self.language = language
        self.code = code
    }
}

/// Ordered content element inside a documentation section so prose and copyable
/// code blocks render in their original Markdown sequence.
public enum DocumentationContentBlock: Codable, Equatable, Hashable, Sendable, Identifiable {
    case prose(id: String, markdown: String)
    case code(DocumentationCodeBlock)

    public var id: String {
        switch self {
        case .prose(let id, _): return id
        case .code(let block): return block.id
        }
    }
}

/// A parsed H2/H3 section inside a user-guide Markdown document.
public struct DocumentationSection: Codable, Equatable, Hashable, Sendable, Identifiable {
    public let id: String
    public let level: Int
    public let heading: String
    public let body: String
    public let codeBlocks: [DocumentationCodeBlock]
    public let contentBlocks: [DocumentationContentBlock]

    public init(
        id: String,
        level: Int = 2,
        heading: String,
        body: String,
        codeBlocks: [DocumentationCodeBlock] = [],
        contentBlocks: [DocumentationContentBlock]? = nil
    ) {
        self.id = id
        self.level = level
        self.heading = heading
        self.body = body
        self.codeBlocks = codeBlocks
        if let contentBlocks {
            self.contentBlocks = contentBlocks
        } else {
            var built: [DocumentationContentBlock] = []
            let trimmedBody = body.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedBody.isEmpty {
                built.append(.prose(id: "\(id)-prose-0", markdown: trimmedBody))
            }
            for block in codeBlocks {
                built.append(.code(block))
            }
            self.contentBlocks = built
        }
    }
}

/// Parsed single-source-of-truth Markdown documentation entry.
public struct DocumentationDocument: Identifiable, Codable, Equatable, Hashable, Sendable {
    public let id: String
    public let fileName: String
    public let title: String
    public let category: String
    public let order: Int
    public let summary: String
    public let rawMarkdown: String
    public let sections: [DocumentationSection]

    public init(
        id: String,
        fileName: String,
        title: String,
        category: String,
        order: Int,
        summary: String,
        rawMarkdown: String,
        sections: [DocumentationSection]
    ) {
        self.id = id
        self.fileName = fileName
        self.title = title
        self.category = category
        self.order = order
        self.summary = summary
        self.rawMarkdown = rawMarkdown
        self.sections = sections
    }
}

/// Ranked documentation search result with highlighted snippet and jump target.
public struct DocumentationSearchResult: Identifiable, Codable, Equatable, Hashable, Sendable {
    public let id: String
    public let documentID: String
    public let fileName: String
    public let documentTitle: String
    public let category: String
    public let matchingSectionHeading: String?
    public let snippet: String
    public let rankScore: Int

    public init(
        id: String,
        documentID: String,
        fileName: String,
        documentTitle: String,
        category: String,
        matchingSectionHeading: String?,
        snippet: String,
        rankScore: Int
    ) {
        self.id = id
        self.documentID = documentID
        self.fileName = fileName
        self.documentTitle = documentTitle
        self.category = category
        self.matchingSectionHeading = matchingSectionHeading
        self.snippet = snippet
        self.rankScore = rankScore
    }
}

/// Pure, I/O-free Markdown parser for Sherman St's bundled user guides.
public enum DocumentationParser {
    public static func parse(fileName: String, markdown: String) -> DocumentationDocument {
        let normalized = markdown
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.components(separatedBy: "\n")
        let baseName = (fileName as NSString).lastPathComponent

        let order = parseOrder(from: baseName)
        var title: String?
        var explicitCategory: String?

        var sectionBuffers: [(level: Int, heading: String, lines: [String])] = []
        var introLines: [String] = []
        var activeHeading: (level: Int, heading: String, lines: [String])?
        var insideFence = false

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                insideFence.toggle()
                if activeHeading != nil {
                    activeHeading?.lines.append(line)
                } else {
                    introLines.append(line)
                }
                continue
            }

            if !insideFence {
                if title == nil, line.hasPrefix("# ") {
                    title = String(line.dropFirst(2)).trimmingCharacters(in: .whitespacesAndNewlines)
                    continue
                }
                if explicitCategory == nil, let extracted = parseCategoryDirective(line) {
                    explicitCategory = extracted
                    continue
                }
                if line.hasPrefix("## ") || line.hasPrefix("### ") {
                    if let current = activeHeading {
                        sectionBuffers.append(current)
                    }
                    let level = line.hasPrefix("### ") ? 3 : 2
                    let headingText = String(line.dropFirst(level + 1)).trimmingCharacters(in: .whitespacesAndNewlines)
                    activeHeading = (level: level, heading: headingText, lines: [])
                    continue
                }
            }

            if activeHeading != nil {
                activeHeading?.lines.append(line)
            } else {
                introLines.append(line)
            }
        }

        if let current = activeHeading {
            sectionBuffers.append(current)
        }

        let resolvedTitle = (title?.isEmpty == false ? title! : humanizedFileName(baseName))
        let resolvedCategory = explicitCategory ?? inferCategory(from: baseName)

        let introParsed = parseSectionLines(
            introLines,
            sectionIDPrefix: "\(baseName)-overview",
            level: 2,
            heading: "Overview"
        )
        let introSummary = extractSummary(from: introParsed.body, fallbackTitle: resolvedTitle)

        var sections: [DocumentationSection] = []
        // Only emit an Overview section if intro contains substantive lines beyond the 1-line summary
        // or contains a code block.
        let introMeaningful = !introParsed.codeBlocks.isEmpty ||
            introParsed.body
                .replacingOccurrences(of: "---", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .count > introSummary.count + 24
        if introMeaningful {
            sections.append(introParsed)
        }

        for (index, buffer) in sectionBuffers.enumerated() {
            let section = parseSectionLines(
                buffer.lines,
                sectionIDPrefix: "\(baseName)-sec-\(index)-\(slugify(buffer.heading))",
                level: buffer.level,
                heading: buffer.heading
            )
            sections.append(section)
        }

        if sections.isEmpty && !introParsed.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            sections.append(introParsed)
        }

        let fallbackSummary: String = {
            if !introSummary.isEmpty && introSummary != resolvedTitle {
                return introSummary
            }
            if let firstBody = sections.first?.body {
                return extractSummary(from: firstBody, fallbackTitle: resolvedTitle)
            }
            return resolvedTitle
        }()

        return DocumentationDocument(
            id: baseName,
            fileName: baseName,
            title: resolvedTitle,
            category: resolvedCategory,
            order: order,
            summary: fallbackSummary,
            rawMarkdown: normalized,
            sections: sections
        )
    }

    // MARK: - Section Parsing

    private static func parseSectionLines(
        _ lines: [String],
        sectionIDPrefix: String,
        level: Int,
        heading: String
    ) -> DocumentationSection {
        var proseFragments: [String] = []
        var codeBlocks: [DocumentationCodeBlock] = []
        var contentBlocks: [DocumentationContentBlock] = []

        var currentProse: [String] = []
        var inCode = false
        var codeLang = ""
        var codeLines: [String] = []

        func flushProse() {
            let joined = currentProse
                .joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            currentProse.removeAll()
            guard !joined.isEmpty else { return }
            let trimmedRule = joined.replacingOccurrences(of: "---", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedRule.isEmpty else { return }
            proseFragments.append(joined)
            contentBlocks.append(.prose(id: "\(sectionIDPrefix)-p\(contentBlocks.count)", markdown: joined))
        }

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                if !inCode {
                    flushProse()
                    inCode = true
                    codeLang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines)
                    codeLines = []
                } else {
                    inCode = false
                    let codeText = codeLines.joined(separator: "\n").trimmingCharacters(in: CharacterSet.newlines)
                    let block = DocumentationCodeBlock(
                        id: "\(sectionIDPrefix)-c\(codeBlocks.count)",
                        language: codeLang.isEmpty ? "text" : codeLang,
                        code: codeText
                    )
                    codeBlocks.append(block)
                    contentBlocks.append(.code(block))
                    codeLang = ""
                    codeLines = []
                }
                continue
            }

            if inCode {
                codeLines.append(line)
            } else {
                currentProse.append(line)
            }
        }

        if inCode && !codeLines.isEmpty {
            let codeText = codeLines.joined(separator: "\n").trimmingCharacters(in: CharacterSet.newlines)
            let block = DocumentationCodeBlock(
                id: "\(sectionIDPrefix)-c\(codeBlocks.count)",
                language: codeLang.isEmpty ? "text" : codeLang,
                code: codeText
            )
            codeBlocks.append(block)
            contentBlocks.append(.code(block))
        } else {
            flushProse()
        }

        return DocumentationSection(
            id: sectionIDPrefix,
            level: level,
            heading: heading,
            body: proseFragments.joined(separator: "\n\n"),
            codeBlocks: codeBlocks,
            contentBlocks: contentBlocks
        )
    }

    // MARK: - Metadata Helpers

    private static func parseOrder(from fileName: String) -> Int {
        let digits = fileName.prefix(while: { $0.isNumber })
        if !digits.isEmpty, let parsed = Int(digits) {
            return parsed
        }
        if fileName.localizedCaseInsensitiveContains("LINUX_VM_SETUP") {
            return 55
        }
        return 900
    }

    private static func parseCategoryDirective(_ line: String) -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("<!--"), let range = trimmed.range(of: "category:", options: .caseInsensitive) {
            let rest = trimmed[range.upperBound...].replacingOccurrences(of: "-->", with: "")
            let value = rest.trimmingCharacters(in: .whitespacesAndNewlines)
            return value.isEmpty ? nil : value
        }
        let prefixes = ["> **Category:**", "> Category:", "**Category:**", "Category:"]
        for prefix in prefixes {
            if trimmed.localizedCaseInsensitiveHasPrefix(prefix) {
                let value = String(trimmed.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                return value.isEmpty ? nil : value
            }
        }
        return nil
    }

    private static func inferCategory(from fileName: String) -> String {
        let lower = fileName.lowercased()
        if lower.hasPrefix("01-") || lower.hasPrefix("02-") { return "Getting Started" }
        if lower.hasPrefix("03-") { return "Connections" }
        if lower.hasPrefix("04-") { return "Supervision" }
        if lower.hasPrefix("05-") || lower.contains("linux_vm_setup") { return "Virtual Machines" }
        if lower.hasPrefix("06-") { return "Security" }
        if lower.hasPrefix("07-") { return "Troubleshooting" }
        return "Reference"
    }

    private static func humanizedFileName(_ fileName: String) -> String {
        let withoutExt = (fileName as NSString).deletingPathExtension
        let parts = withoutExt
            .split(whereSeparator: { $0 == "-" || $0 == "_" })
            .filter { part in !part.allSatisfy(\.isNumber) }
        if parts.isEmpty { return withoutExt }
        return parts.map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
    }

    private static func extractSummary(from body: String, fallbackTitle: String) -> String {
        let blocks = body.components(separatedBy: "\n\n")
        for block in blocks {
            let candidate = block
                .replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: "`", with: "")
                .replacingOccurrences(of: "**", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if candidate.isEmpty || candidate == "---" || candidate.hasPrefix(">") || candidate.hasPrefix("|") {
                continue
            }
            if candidate.count > 180 {
                return String(candidate.prefix(177)).trimmingCharacters(in: .whitespaces) + "…"
            }
            return candidate
        }
        return fallbackTitle
    }

    private static func slugify(_ text: String) -> String {
        let lowered = text.lowercased()
        var out = ""
        var lastHyphen = false
        for ch in lowered {
            if ch.isLetter || ch.isNumber {
                out.append(ch)
                lastHyphen = false
            } else if !lastHyphen {
                out.append("-")
                lastHyphen = true
            }
        }
        return out.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }
}

private extension String {
    func localizedCaseInsensitiveHasPrefix(_ prefix: String) -> Bool {
        guard count >= prefix.count else { return false }
        return self.prefix(prefix.count).localizedCaseInsensitiveCompare(prefix) == .orderedSame
    }
}

/// Pure ranked full-text search over parsed `DocumentationDocument` entries.
///
/// Ranking hierarchy (guaranteed strict ordering):
/// `Title Match` (10,000+) > `Section Heading Match` (3,000+) > `Body / Code Match` (100–2,000).
public enum DocumentationSearchEngine {
    public static func search(
        query: String,
        in documents: [DocumentationDocument],
        limit: Int = 20
    ) -> [DocumentationSearchResult] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let sortedDocs = documents.sorted {
            if $0.order != $1.order { return $0.order < $1.order }
            return $0.fileName.localizedCaseInsensitiveCompare($1.fileName) == .orderedAscending
        }

        if trimmed.isEmpty {
            return Array(sortedDocs.prefix(limit).map { doc in
                DocumentationSearchResult(
                    id: doc.id,
                    documentID: doc.id,
                    fileName: doc.fileName,
                    documentTitle: doc.title,
                    category: doc.category,
                    matchingSectionHeading: nil,
                    snippet: doc.summary,
                    rankScore: max(1, 1_000 - doc.order)
                )
            })
        }

        let lowerQuery = trimmed.lowercased()
        let tokens = lowerQuery
            .split(whereSeparator: { $0.isWhitespace || $0 == "/" || $0 == ":" })
            .map(String.init)
            .filter { !$0.isEmpty }

        var scored: [DocumentationSearchResult] = []

        for doc in sortedDocs {
            let titleScore = scoreTextTier(
                doc.title,
                query: lowerQuery,
                tokens: tokens,
                exactScore: 20_000,
                prefixScore: 16_000,
                phraseScore: 13_000,
                allTokensScore: 10_000
            )
            let categoryScore = scoreTextTier(
                doc.category,
                query: lowerQuery,
                tokens: tokens,
                exactScore: 9_000,
                prefixScore: 8_000,
                phraseScore: 7_000,
                allTokensScore: 5_500
            )

            var bestSectionScore = 0
            var bestSectionHeading: String?
            var bestBodyScore = 0
            var bestBodySectionHeading: String?
            var bestSnippetSource: String?

            for section in doc.sections {
                let headingTier = scoreTextTier(
                    section.heading,
                    query: lowerQuery,
                    tokens: tokens,
                    exactScore: 5_000,
                    prefixScore: 4_400,
                    phraseScore: 3_800,
                    allTokensScore: 3_100
                )
                if headingTier > bestSectionScore {
                    bestSectionScore = headingTier
                    bestSectionHeading = section.heading
                    if !section.body.isEmpty {
                        bestSnippetSource = section.body
                    } else if let firstCode = section.codeBlocks.first?.code {
                        bestSnippetSource = firstCode
                    }
                }

                let combinedSectionContent = ([section.body] + section.codeBlocks.map(\.code))
                    .filter { !$0.isEmpty }
                    .joined(separator: "\n")
                let bodyTier = scoreTextTier(
                    combinedSectionContent,
                    query: lowerQuery,
                    tokens: tokens,
                    exactScore: 2_000,
                    prefixScore: 1_800,
                    phraseScore: 1_400,
                    allTokensScore: 800
                )
                if bodyTier > bestBodyScore {
                    bestBodyScore = bodyTier
                    bestBodySectionHeading = section.heading
                    if bestSectionScore == 0 {
                        bestSnippetSource = combinedSectionContent
                    }
                }
            }

            // Fallback check against summary / filename when sections didn't match directly
            let summaryScore = scoreTextTier(
                "\(doc.summary) \(doc.fileName)",
                query: lowerQuery,
                tokens: tokens,
                exactScore: 1_200,
                prefixScore: 1_000,
                phraseScore: 700,
                allTokensScore: 400
            )

            let topTierScore = max(titleScore, categoryScore, bestSectionScore, bestBodyScore, summaryScore)
            guard topTierScore > 0 else { continue }

            // Preserve strict tier separation while letting secondary hits break ties cleanly.
            let tieBreaker = (bestSectionScore / 100) + (bestBodyScore / 100) + max(0, 50 - doc.order)
            let finalScore = topTierScore + tieBreaker

            let jumpHeading = bestSectionHeading ?? bestBodySectionHeading
            let snippet = buildSnippet(
                from: bestSnippetSource ?? doc.summary,
                query: lowerQuery,
                tokens: tokens,
                fallback: doc.summary
            )

            scored.append(DocumentationSearchResult(
                id: doc.id,
                documentID: doc.id,
                fileName: doc.fileName,
                documentTitle: doc.title,
                category: doc.category,
                matchingSectionHeading: jumpHeading,
                snippet: snippet,
                rankScore: finalScore
            ))
        }

        return Array(
            scored
                .sorted {
                    if $0.rankScore != $1.rankScore { return $0.rankScore > $1.rankScore }
                    return $0.documentTitle.localizedCaseInsensitiveCompare($1.documentTitle) == .orderedAscending
                }
                .prefix(limit)
        )
    }

    private static func scoreTextTier(
        _ text: String,
        query: String,
        tokens: [String],
        exactScore: Int,
        prefixScore: Int,
        phraseScore: Int,
        allTokensScore: Int
    ) -> Int {
        guard !text.isEmpty, !query.isEmpty else { return 0 }
        let lower = text.lowercased()
        if lower == query { return exactScore }
        if lower.hasPrefix(query) { return prefixScore }
        if lower.contains(query) { return phraseScore }
        if tokens.count > 1, tokens.allSatisfy({ lower.contains($0) }) {
            return allTokensScore
        }
        return 0
    }

    private static func buildSnippet(
        from source: String,
        query: String,
        tokens: [String],
        fallback: String
    ) -> String {
        let cleaned = source
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "`", with: "")
            .replacingOccurrences(of: "**", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return fallback }

        let lower = cleaned.lowercased()
        let matchRange = lower.range(of: query) ?? tokens.compactMap { lower.range(of: $0) }.first
        guard let matchRange else {
            return cleaned.count > 150 ? String(cleaned.prefix(147)) + "…" : cleaned
        }

        let matchStartOffset = cleaned.distance(from: cleaned.startIndex, to: matchRange.lowerBound)
        let windowStartOffset = max(0, matchStartOffset - 45)
        let startIdx = cleaned.index(cleaned.startIndex, offsetBy: windowStartOffset)
        let endIdx = cleaned.index(startIdx, offsetBy: min(145, cleaned.distance(from: startIdx, to: cleaned.endIndex)))
        var snippet = String(cleaned[startIdx..<endIdx]).trimmingCharacters(in: .whitespaces)
        if windowStartOffset > 0 {
            snippet = "…" + snippet
        }
        if endIdx < cleaned.endIndex {
            snippet += "…"
        }
        return snippet
    }
}
