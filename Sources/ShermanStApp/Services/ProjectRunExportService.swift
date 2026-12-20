import AppKit
import CryptoKit
import Foundation
import ShermanStCore
import UniformTypeIdentifiers

enum RunExportFormat: String, CaseIterable, Identifiable, Equatable, Sendable {
    case pdf
    case docx
    case htmlZip
    case markdown
    case json

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .pdf: return "Executive PDF Report"
        case .docx: return "Word Document (.docx)"
        case .htmlZip: return "Interactive HTML + Media (.zip)"
        case .markdown: return "Markdown Dossier"
        case .json: return "Structured Audit JSON"
        }
    }

    var subtitle: String {
        switch self {
        case .pdf: return "Multi-page vector report with metadata, trace & screenshot thumbnails"
        case .docx: return "Native OOXML document with embedded screenshots for Word, Pages & Google Docs"
        case .htmlZip: return "Self-contained Obsidian web dossier with clickable lightbox & assets"
        case .markdown: return "Single .md when media off; .zip bundle with report.md + media when on"
        case .json: return "Single .json when media off; .zip bundle with audit.json + media when on"
        }
    }

    var symbolName: String {
        switch self {
        case .pdf: return "doc.richtext.fill"
        case .docx: return "doc.text.fill"
        case .htmlZip: return "safari.fill"
        case .markdown: return "text.document.fill"
        case .json: return "curlybraces.square.fill"
        }
    }

    func fileExtension(options: RunExportOptions) -> String {
        switch self {
        case .pdf: return "pdf"
        case .docx: return "docx"
        case .htmlZip: return "zip"
        case .markdown: return options.includesMediaBundle ? "zip" : "md"
        case .json: return options.includesMediaBundle ? "zip" : "json"
        }
    }

    func contentType(options: RunExportOptions) -> UTType {
        switch self {
        case .pdf: return .pdf
        case .docx:
            return UTType(filenameExtension: "docx") ?? .data
        case .htmlZip: return .zip
        case .markdown:
            return options.includesMediaBundle ? .zip : (UTType(filenameExtension: "md") ?? .plainText)
        case .json:
            return options.includesMediaBundle ? .zip : .json
        }
    }
}

struct RunExportOptions: Equatable, Sendable {
    var includeScreenshots: Bool = true
    var includeArtifacts: Bool = true
    var includeTerminalLogs: Bool = true
    var includeTrace: Bool = true
    var includeSharedFiles: Bool = false

    var includesMediaBundle: Bool {
        includeScreenshots || includeArtifacts || includeTerminalLogs || includeSharedFiles
    }
}

enum RunExportScope: Equatable, Sendable {
    case singleRun(project: ShermanProject, run: ShermanRun)
    case selectedRuns(project: ShermanProject, runs: [ShermanRun])
    case entireProject(project: ShermanProject, runs: [ShermanRun])

    var project: ShermanProject {
        switch self {
        case let .singleRun(project, _),
             let .selectedRuns(project, _),
             let .entireProject(project, _):
            return project
        }
    }

    var runs: [ShermanRun] {
        switch self {
        case let .singleRun(_, run): return [run]
        case let .selectedRuns(_, runs), let .entireProject(_, runs): return runs
        }
    }

    var isProjectScope: Bool {
        if case .entireProject = self { return true }
        return false
    }

    var headerTitle: String {
        switch self {
        case let .singleRun(_, run):
            return "Export Run: \(run.title)"
        case let .selectedRuns(project, runs):
            return "Export \(runs.count) Selected Runs — \(project.name)"
        case let .entireProject(project, runs):
            return "Export Project: \(project.name) (\(runs.count) run(s))"
        }
    }

    var suggestedFilenameBase: String {
        let projectSlug = ProjectWorkspaceSecurity.sanitizeSlug(project.slug, fallback: "project")
        switch self {
        case let .singleRun(_, run):
            let runSlug = ProjectWorkspaceSecurity.sanitizeSlug(run.title, fallback: run.folderName)
            return "\(projectSlug)-\(runSlug)"
        case let .selectedRuns(_, runs):
            return "\(projectSlug)-\(runs.count)-runs"
        case .entireProject:
            return "\(projectSlug)-full-export"
        }
    }
}

struct RunExportResult: Equatable, Sendable {
    let outputURL: URL
    let format: RunExportFormat
    let byteCount: Int
    let exportedRunCount: Int
    let copiedAssetCount: Int
}

struct ExportAssetManifestEntry: Codable, Equatable, Sendable {
    let relativePath: String
    let category: String
    let name: String
    let byteSize: UInt64
    let sha256: String
    let modifiedAt: Date
}

struct ExportRunPayload: Codable, Equatable, Sendable {
    let run: ShermanRun
    let steps: [SanitizedTraceStep]
    let screenshots: [ExportAssetManifestEntry]
    let artifacts: [ExportAssetManifestEntry]
    let terminalLogs: [ExportAssetManifestEntry]
}

struct StructuredAuditExportArchive: Codable, Equatable, Sendable {
    let formatVersion: Int
    let exportedAt: Date
    let scope: String
    let project: ShermanProject
    let runs: [ExportRunPayload]
    let sharedFiles: [ExportAssetManifestEntry]
}

enum ProjectRunExportError: LocalizedError {
    case workspaceUnavailable
    case emptySelection
    case pdfContextCreationFailed
    case zipPackagingFailed(String)
    case encodingFailed(String)

    var errorDescription: String? {
        switch self {
        case .workspaceUnavailable:
            return "Workspace root directory is unavailable or unmounted."
        case .emptySelection:
            return "At least one run or project scope is required for export."
        case .pdfContextCreationFailed:
            return "Unable to initialize macOS CoreGraphics PDF context."
        case let .zipPackagingFailed(detail):
            return "Archive packaging failed: \(detail)"
        case let .encodingFailed(detail):
            return "Document encoding failed: \(detail)"
        }
    }
}

/// Native, zero-dependency multi-format exporter for Sherman St runs and projects.
/// All source bytes are read strictly through descriptor-pinned `O_NOFOLLOW` `ProjectWorkspaceStore`.
enum ProjectRunExportService {
    private static let maximumAssetBytes = 32 * 1_048_576

    static func export(
        scope: RunExportScope,
        format: RunExportFormat,
        options: RunExportOptions,
        workspaceRootURL: URL,
        store: ProjectWorkspaceStore,
        destinationURL: URL
    ) throws -> RunExportResult {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: workspaceRootURL.path, isDirectory: &isDir), isDir.boolValue else {
            throw ProjectRunExportError.workspaceUnavailable
        }

        let runs = scope.runs.sorted { $0.startedAt > $1.startedAt }
        if !scope.isProjectScope && runs.isEmpty {
            throw ProjectRunExportError.emptySelection
        }

        let assembled = assembleArchive(
            scope: scope,
            runs: runs,
            options: options,
            workspaceRootURL: workspaceRootURL,
            store: store
        )

        var copiedAssets = 0
        switch format {
        case .pdf:
            try writePDFReport(
                archive: assembled.archive,
                screenshotBytesByRelPath: assembled.assetDataByRelPath,
                destinationURL: destinationURL
            )
            copiedAssets = assembled.archive.runs.reduce(0) { $0 + $1.screenshots.count + $1.artifacts.count + $1.terminalLogs.count } + assembled.archive.sharedFiles.count

        case .docx:
            copiedAssets = try writeDOCXDocument(
                archive: assembled.archive,
                screenshotBytesByRelPath: assembled.assetDataByRelPath,
                destinationURL: destinationURL
            )

        case .htmlZip:
            copiedAssets = try writeHTMLZipBundle(
                archive: assembled.archive,
                assetDataByRelPath: assembled.assetDataByRelPath,
                rootFolderName: scope.suggestedFilenameBase,
                destinationURL: destinationURL
            )

        case .markdown:
            if options.includesMediaBundle {
                copiedAssets = try writeMarkdownZipBundle(
                    archive: assembled.archive,
                    assetDataByRelPath: assembled.assetDataByRelPath,
                    rootFolderName: scope.suggestedFilenameBase,
                    destinationURL: destinationURL
                )
            } else {
                let md = renderMarkdown(archive: assembled.archive, bundleRootRelative: false)
                try writeAtomicFile(Data(md.utf8), to: destinationURL)
            }

        case .json:
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(assembled.archive)
            if options.includesMediaBundle {
                copiedAssets = try writeJSONZipBundle(
                    jsonData: data,
                    assetDataByRelPath: assembled.assetDataByRelPath,
                    rootFolderName: scope.suggestedFilenameBase,
                    destinationURL: destinationURL
                )
            } else {
                try writeAtomicFile(data, to: destinationURL)
            }
        }

        let attrs = try? FileManager.default.attributesOfItem(atPath: destinationURL.path)
        let bytes = (attrs?[.size] as? NSNumber)?.intValue ?? 0
        return RunExportResult(
            outputURL: destinationURL,
            format: format,
            byteCount: bytes,
            exportedRunCount: runs.count,
            copiedAssetCount: copiedAssets
        )
    }

    // MARK: - Assembly

    private struct AssembledExportData {
        let archive: StructuredAuditExportArchive
        let assetDataByRelPath: [String: Data]
    }

    private static func assembleArchive(
        scope: RunExportScope,
        runs: [ShermanRun],
        options: RunExportOptions,
        workspaceRootURL: URL,
        store: ProjectWorkspaceStore
    ) -> AssembledExportData {
        let project = scope.project
        var dataMap: [String: Data] = [:]

        var runPayloads: [ExportRunPayload] = []
        for run in runs {
            let traceSteps: [SanitizedTraceStep] = options.includeTrace
                ? ((try? store.readTrace(projectSlug: project.slug, runFolderName: run.folderName, in: workspaceRootURL).steps) ?? [])
                : []

            let shots = options.includeScreenshots
                ? collectEntries(
                    workspaceRootURL: workspaceRootURL,
                    store: store,
                    directoryRelativePath: "projects/\(project.slug)/runs/\(run.folderName)/screenshots",
                    archiveRelativePrefix: "runs/\(run.folderName)/screenshots",
                    category: "screenshots",
                    into: &dataMap
                )
                : []

            let artifacts = options.includeArtifacts
                ? collectEntries(
                    workspaceRootURL: workspaceRootURL,
                    store: store,
                    directoryRelativePath: "projects/\(project.slug)/runs/\(run.folderName)/artifacts",
                    archiveRelativePrefix: "runs/\(run.folderName)/artifacts",
                    category: "artifacts",
                    into: &dataMap
                )
                : []

            let termLogs = options.includeTerminalLogs
                ? collectEntries(
                    workspaceRootURL: workspaceRootURL,
                    store: store,
                    directoryRelativePath: "projects/\(project.slug)/runs/\(run.folderName)/terminal",
                    archiveRelativePrefix: "runs/\(run.folderName)/terminal",
                    category: "terminal",
                    into: &dataMap
                )
                : []

            runPayloads.append(ExportRunPayload(
                run: run,
                steps: traceSteps,
                screenshots: shots,
                artifacts: artifacts,
                terminalLogs: termLogs
            ))
        }

        let sharedFiles: [ExportAssetManifestEntry] = (scope.isProjectScope && options.includeSharedFiles)
            ? collectEntries(
                workspaceRootURL: workspaceRootURL,
                store: store,
                directoryRelativePath: "projects/\(project.slug)/shared",
                archiveRelativePrefix: "shared",
                category: "shared",
                into: &dataMap
            )
            : []

        let scopeLabel: String = {
            switch scope {
            case .singleRun: return "single_run"
            case .selectedRuns: return "selected_runs"
            case .entireProject: return "entire_project"
            }
        }()

        let archive = StructuredAuditExportArchive(
            formatVersion: 1,
            exportedAt: Date(),
            scope: scopeLabel,
            project: project,
            runs: runPayloads,
            sharedFiles: sharedFiles
        )
        return AssembledExportData(archive: archive, assetDataByRelPath: dataMap)
    }

    private static func collectEntries(
        workspaceRootURL: URL,
        store: ProjectWorkspaceStore,
        directoryRelativePath: String,
        archiveRelativePrefix: String,
        category: String,
        into dataMap: inout [String: Data]
    ) -> [ExportAssetManifestEntry] {
        guard let listed = try? store.listDirectory(rootURL: workspaceRootURL, relativePath: directoryRelativePath) else {
            return []
        }
        var results: [ExportAssetManifestEntry] = []
        for entry in listed where entry.kind == .file {
            let sourceRel = "\(directoryRelativePath)/\(entry.name)"
            let archiveRel = "\(archiveRelativePrefix)/\(entry.name)"
            if let data = try? store.readFile(rootURL: workspaceRootURL, relativePath: sourceRel, maxBytes: maximumAssetBytes) {
                let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                dataMap[archiveRel] = data
                results.append(ExportAssetManifestEntry(
                    relativePath: archiveRel,
                    category: category,
                    name: entry.name,
                    byteSize: UInt64(data.count),
                    sha256: hash,
                    modifiedAt: entry.modifiedAt
                ))
            }
        }
        return results
    }

    private static func autoCapturedSummary(for payload: ExportRunPayload) -> String? {
        let stepCount = max(payload.steps.count, payload.run.stepCount)
        let shotCount = payload.screenshots.count
        let artifactCount = payload.artifacts.count
        let termCount = payload.terminalLogs.count
        guard stepCount > 0 || shotCount > 0 || artifactCount > 0 || termCount > 0 else {
            return nil
        }
        var parts: [String] = []
        if stepCount > 0 { parts.append("\(stepCount) step(s)") }
        if shotCount > 0 { parts.append("\(shotCount) screenshot(s)") }
        if artifactCount > 0 {
            let names = payload.artifacts.prefix(4).map(\.name).joined(separator: ", ")
            parts.append("\(artifactCount) artifact(s) (\(names))")
        }
        if termCount > 0 { parts.append("\(termCount) terminal log(s)") }
        return "Auto-captured execution overview: \(parts.joined(separator: " · ")). (No AI summary recorded; use Edit Notes or run.complete to add one.)"
    }

    // MARK: - 1. Executive PDF Report (CoreGraphics Vector + Embedded Thumbnails)

    private static func writePDFReport(
        archive: StructuredAuditExportArchive,
        screenshotBytesByRelPath: [String: Data],
        destinationURL: URL
    ) throws {
        try FileManager.default.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        var mediaBox = CGRect(x: 0, y: 0, width: 612, height: 792) // US Letter
        guard let context = CGContext(destinationURL as CFURL, mediaBox: &mediaBox, nil) else {
            throw ProjectRunExportError.pdfContextCreationFailed
        }

        let margin: CGFloat = 44
        let contentWidth: CGFloat = mediaBox.width - margin * 2
        var pageNumber = 0
        var cursorY: CGFloat = margin
        var isPageOpen = false

        let isoFormatter = ISO8601DateFormatter()

        func beginPage() {
            if isPageOpen {
                context.restoreGState()
                context.endPDFPage()
            }
            context.beginPDFPage(nil)
            isPageOpen = true
            pageNumber += 1

            // Flip CoreGraphics PDF page coordinates from bottom-left to top-left
            // so AppKit text & NSImage(respectFlipped: true) render right-side-up.
            context.saveGState()
            context.translateBy(x: 0, y: mediaBox.height)
            context.scaleBy(x: 1, y: -1)

            let gfx = NSGraphicsContext(cgContext: context, flipped: true)
            NSGraphicsContext.current = gfx

            // Clean top header rule
            NSColor(calibratedWhite: 0.96, alpha: 1).setFill()
            NSRect(x: 0, y: 0, width: mediaBox.width, height: 34).fill()
            let headerAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedSystemFont(ofSize: 8.5, weight: .semibold),
                .foregroundColor: NSColor.darkGray
            ]
            NSString(string: "SHERMAN ST EXECUTIVE AUDIT REPORT · \(archive.project.name.uppercased())").draw(
                at: NSPoint(x: margin, y: 12),
                withAttributes: headerAttrs
            )
            NSString(string: "Page \(pageNumber)").draw(
                at: NSPoint(x: mediaBox.width - margin - 42, y: 12),
                withAttributes: headerAttrs
            )
            cursorY = margin + 6
        }

        func ensureSpace(_ heightNeeded: CGFloat) {
            if !isPageOpen || cursorY + heightNeeded > mediaBox.height - margin {
                beginPage()
            }
        }

        func drawTextBlock(
            _ text: String,
            font: NSFont,
            color: NSColor = NSColor(calibratedWhite: 0.14, alpha: 1),
            indent: CGFloat = 0,
            spacingAfter: CGFloat = 6
        ) {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = .byWordWrapping
            paragraph.lineSpacing = 2.0
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: color,
                .paragraphStyle: paragraph
            ]
            let attr = NSAttributedString(string: trimmed, attributes: attrs)
            let maxWidth = max(120, contentWidth - indent)
            let bounding = attr.boundingRect(
                with: NSSize(width: maxWidth, height: 4_000),
                options: [.usesLineFragmentOrigin, .usesFontLeading]
            )
            let needed = ceil(bounding.height)
            if needed <= mediaBox.height - margin * 2 {
                ensureSpace(needed + spacingAfter)
                attr.draw(with: NSRect(x: margin + indent, y: cursorY, width: maxWidth, height: needed + 2), options: [.usesLineFragmentOrigin, .usesFontLeading])
                cursorY += needed + spacingAfter
            } else {
                // Chunk long blocks cleanly across lines so nothing clips on huge prompts/summaries
                let lines = trimmed.components(separatedBy: .newlines)
                for line in lines {
                    let single = line.isEmpty ? " " : line
                    let lineAttr = NSAttributedString(string: single, attributes: attrs)
                    let lineBox = lineAttr.boundingRect(
                        with: NSSize(width: maxWidth, height: 600),
                        options: [.usesLineFragmentOrigin, .usesFontLeading]
                    )
                    let h = ceil(lineBox.height)
                    ensureSpace(h + 2)
                    lineAttr.draw(with: NSRect(x: margin + indent, y: cursorY, width: maxWidth, height: h + 2), options: [.usesLineFragmentOrigin, .usesFontLeading])
                    cursorY += h + 2
                }
                cursorY += spacingAfter
            }
        }

        func drawDivider(color: NSColor = NSColor(calibratedWhite: 0.84, alpha: 1)) {
            ensureSpace(10)
            color.setStroke()
            let path = NSBezierPath()
            path.move(to: NSPoint(x: margin, y: cursorY + 2))
            path.line(to: NSPoint(x: mediaBox.width - margin, y: cursorY + 2))
            path.lineWidth = 0.75
            path.stroke()
            cursorY += 10
        }

        let previousContext = NSGraphicsContext.current
        defer { NSGraphicsContext.current = previousContext }

        beginPage()

        // Cover Header
        drawTextBlock(
            "Sherman St — Run & Project Dossier",
            font: .systemFont(ofSize: 20, weight: .bold),
            color: NSColor(calibratedRed: 0.05, green: 0.16, blue: 0.25, alpha: 1),
            spacingAfter: 4
        )
        drawTextBlock(
            "Project: \(archive.project.name) (\(archive.project.slug))  ·  Exported: \(isoFormatter.string(from: archive.exportedAt))  ·  Runs: \(archive.runs.count)",
            font: .monospacedSystemFont(ofSize: 9.5, weight: .medium),
            color: NSColor.darkGray,
            spacingAfter: 8
        )
        if !archive.project.description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            drawTextBlock(archive.project.description, font: .systemFont(ofSize: 10.5), color: NSColor.secondaryLabelColor, spacingAfter: 8)
        }
        drawDivider()

        for payload in archive.runs {
            let run = payload.run
            let outcomeText = run.outcome?.badgeLabel ?? run.status.rawValue.uppercased()
            ensureSpace(56)
            drawTextBlock(
                "\(run.title)  [\(outcomeText)]",
                font: .systemFont(ofSize: 14, weight: .bold),
                color: NSColor(calibratedRed: 0.04, green: 0.24, blue: 0.34, alpha: 1),
                spacingAfter: 3
            )
            drawTextBlock(
                "Folder: \(run.folderName)  ·  Mode: \(run.mode.displayName)  ·  Steps: \(run.stepCount)  ·  Started: \(isoFormatter.string(from: run.startedAt))",
                font: .monospacedSystemFont(ofSize: 8.5, weight: .regular),
                color: NSColor.darkGray,
                spacingAfter: 6
            )

            if let goal = run.goalSummary, !goal.isEmpty {
                drawTextBlock("Goal: \(goal)", font: .systemFont(ofSize: 10, weight: .semibold), spacingAfter: 4)
            }
            if let prompt = run.prompt, !prompt.isEmpty {
                drawTextBlock("Prompt / Task Brief:", font: .systemFont(ofSize: 10, weight: .bold), color: NSColor(calibratedRed: 0.06, green: 0.30, blue: 0.42, alpha: 1), spacingAfter: 2)
                drawTextBlock(prompt, font: .systemFont(ofSize: 9.5), indent: 8, spacingAfter: 6)
            }
            if let result = run.resultSummary, !result.isEmpty {
                drawTextBlock("Result Summary:", font: .systemFont(ofSize: 10, weight: .bold), color: NSColor(calibratedRed: 0.04, green: 0.36, blue: 0.22, alpha: 1), spacingAfter: 2)
                drawTextBlock(result, font: .systemFont(ofSize: 9.5), indent: 8, spacingAfter: 5)
            } else if let autoSummary = autoCapturedSummary(for: payload) {
                drawTextBlock(autoSummary, font: .systemFont(ofSize: 9.0, weight: .regular), color: NSColor.darkGray, indent: 8, spacingAfter: 5)
            }
            if let highlights = run.resultHighlights, !highlights.isEmpty {
                drawTextBlock("Highlights:", font: .systemFont(ofSize: 9.5, weight: .bold), spacingAfter: 2)
                for bullet in highlights {
                    drawTextBlock("• \(bullet)", font: .systemFont(ofSize: 9.5), indent: 12, spacingAfter: 2)
                }
                cursorY += 3
            }

            if !payload.steps.isEmpty {
                drawTextBlock("Execution Timeline (\(payload.steps.count) steps):", font: .systemFont(ofSize: 10, weight: .bold), spacingAfter: 4)
                for (index, step) in payload.steps.enumerated() {
                    let ms = step.durationMs.map { String(format: "%.1fms", $0) } ?? "-"
                    let line = "\(index + 1). [\(step.status.uppercased())] \(step.operation) — \(step.targetSummary) (\(ms))"
                    drawTextBlock(line, font: .monospacedSystemFont(ofSize: 8.3, weight: .medium), indent: 8, spacingAfter: 2)
                    if let err = step.errorMessage, !err.isEmpty {
                        drawTextBlock("Error: \(err)", font: .monospacedSystemFont(ofSize: 8.0, weight: .regular), color: NSColor.systemRed, indent: 18, spacingAfter: 2)
                    }
                }
                cursorY += 4
            }

            if !payload.screenshots.isEmpty {
                drawTextBlock("Screenshots (\(payload.screenshots.count)):", font: .systemFont(ofSize: 10, weight: .bold), spacingAfter: 5)
                let thumbW: CGFloat = (contentWidth - 12) / 2.0
                let thumbH: CGFloat = 148
                var col = 0
                for shot in payload.screenshots {
                    if col == 0 {
                        ensureSpace(thumbH + 22)
                    }
                    let xOffset = margin + CGFloat(col) * (thumbW + 12)
                    let rect = NSRect(x: xOffset, y: cursorY, width: thumbW, height: thumbH)
                    NSColor(calibratedWhite: 0.94, alpha: 1).setFill()
                    rect.fill()
                    if let data = screenshotBytesByRelPath[shot.relativePath],
                       let image = NSImage(data: data) {
                        let imgSize = image.size
                        let scale = min(thumbW / max(1, imgSize.width), thumbH / max(1, imgSize.height))
                        let drawW = imgSize.width * scale
                        let drawH = imgSize.height * scale
                        let drawRect = NSRect(
                            x: rect.minX + (thumbW - drawW) / 2.0,
                            y: rect.minY + (thumbH - drawH) / 2.0,
                            width: drawW,
                            height: drawH
                        )
                        image.draw(
                            in: drawRect,
                            from: .zero,
                            operation: .sourceOver,
                            fraction: 1.0,
                            respectFlipped: true,
                            hints: nil
                        )
                    }
                    let captionAttrs: [NSAttributedString.Key: Any] = [
                        .font: NSFont.monospacedSystemFont(ofSize: 7.5, weight: .regular),
                        .foregroundColor: NSColor.darkGray
                    ]
                    NSString(string: shot.name).draw(at: NSPoint(x: xOffset, y: rect.maxY + 2), withAttributes: captionAttrs)
                    col += 1
                    if col == 2 {
                        col = 0
                        cursorY += thumbH + 18
                    }
                }
                if col == 1 {
                    cursorY += thumbH + 18
                }
            }

            let allFiles = payload.artifacts + payload.terminalLogs
            if !allFiles.isEmpty {
                drawTextBlock("Artifacts & Terminal Logs (\(allFiles.count)):", font: .systemFont(ofSize: 10, weight: .bold), spacingAfter: 3)
                for file in allFiles {
                    let sizeStr = ByteCountFormatter.string(fromByteCount: Int64(clamping: file.byteSize), countStyle: .file)
                    drawTextBlock("• \(file.relativePath) (\(sizeStr), sha256: \(file.sha256.prefix(12))…)", font: .monospacedSystemFont(ofSize: 8.2, weight: .regular), indent: 8, spacingAfter: 2)
                }
            }
            drawDivider()
        }

        if !archive.sharedFiles.isEmpty {
            drawTextBlock("Project shared/ Files (\(archive.sharedFiles.count)):", font: .systemFont(ofSize: 11, weight: .bold), spacingAfter: 4)
            for file in archive.sharedFiles {
                let sizeStr = ByteCountFormatter.string(fromByteCount: Int64(clamping: file.byteSize), countStyle: .file)
                drawTextBlock("• \(file.relativePath) (\(sizeStr), sha256: \(file.sha256.prefix(12))…)", font: .monospacedSystemFont(ofSize: 8.5, weight: .regular), indent: 8, spacingAfter: 2)
            }
        }

        if isPageOpen {
            context.restoreGState()
            context.endPDFPage()
        }
        context.closePDF()
    }

    // MARK: - 2. Native Word Document (.docx OOXML Package with Embedded Images)

    private struct DOCXImageAsset {
        let relID: String
        let mediaFilename: String
        let caption: String
        let widthEMU: Int64
        let heightEMU: Int64
        let docPrID: Int
    }

    private static func writeDOCXDocument(
        archive: StructuredAuditExportArchive,
        screenshotBytesByRelPath: [String: Data],
        destinationURL: URL
    ) throws -> Int {
        let iso = ISO8601DateFormatter()
        let stagingDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("shermanst-docx-\(UUID().uuidString.lowercased())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: stagingDir) }

        let relsDir = stagingDir.appendingPathComponent("_rels", isDirectory: true)
        let wordDir = stagingDir.appendingPathComponent("word", isDirectory: true)
        let wordRelsDir = wordDir.appendingPathComponent("_rels", isDirectory: true)
        let mediaDir = wordDir.appendingPathComponent("media", isDirectory: true)

        try FileManager.default.createDirectory(at: relsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: wordRelsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: mediaDir, withIntermediateDirectories: true)

        var bodyXML = ""
        var imageAssets: [DOCXImageAsset] = []
        var usedExtensions: Set<String> = []
        var nextImageIndex = 1

        func appendParagraph(
            _ text: String,
            halfPointsSize: Int = 21,
            bold: Bool = false,
            monospaced: Bool = false,
            hexColor: String = "222222",
            spaceBefore: Int = 0,
            spaceAfter: Int = 100
        ) {
            let fontName = monospaced ? "Menlo" : "Helvetica Neue"
            let lines = text.components(separatedBy: .newlines)
            var runsXML = ""
            for (idx, line) in lines.enumerated() {
                if idx > 0 {
                    runsXML += "<w:br/>"
                }
                runsXML += "<w:t xml:space=\"preserve\">\(escapeXML(line))</w:t>"
            }
            let boldXML = bold ? "<w:b/>" : ""
            bodyXML += """
            <w:p>
              <w:pPr><w:spacing w:before="\(spaceBefore)" w:after="\(spaceAfter)"/></w:pPr>
              <w:r>
                <w:rPr>
                  <w:rFonts w:ascii="\(fontName)" w:hAnsi="\(fontName)" w:cs="\(fontName)"/>
                  \(boldXML)
                  <w:color w:val="\(hexColor)"/>
                  <w:sz w:val="\(halfPointsSize)"/>
                  <w:szCs w:val="\(halfPointsSize)"/>
                </w:rPr>
                \(runsXML)
              </w:r>
            </w:p>
            """
        }

        func appendImage(_ asset: DOCXImageAsset) {
            bodyXML += """
            <w:p>
              <w:pPr><w:spacing w:before="80" w:after="40"/></w:pPr>
              <w:r>
                <w:drawing>
                  <wp:inline distT="0" distB="0" distL="0" distR="0">
                    <wp:extent cx="\(asset.widthEMU)" cy="\(asset.heightEMU)"/>
                    <wp:effectExtent l="0" t="0" r="0" b="0"/>
                    <wp:docPr id="\(asset.docPrID)" name="\(escapeXML(asset.mediaFilename))" descr="\(escapeXML(asset.caption))"/>
                    <wp:cNvGraphicFramePr>
                      <a:graphicFrameLocks xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" noChangeAspect="1"/>
                    </wp:cNvGraphicFramePr>
                    <a:graphic xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main">
                      <a:graphicData uri="http://schemas.openxmlformats.org/drawingml/2006/picture">
                        <pic:pic xmlns:pic="http://schemas.openxmlformats.org/drawingml/2006/picture">
                          <pic:nvPicPr>
                            <pic:cNvPr id="\(asset.docPrID)" name="\(escapeXML(asset.mediaFilename))"/>
                            <pic:cNvPicPr/>
                          </pic:nvPicPr>
                          <pic:blipFill>
                            <a:blip r:embed="\(asset.relID)"/>
                            <a:stretch><a:fillRect/></a:stretch>
                          </pic:blipFill>
                          <pic:spPr>
                            <a:xfrm>
                              <a:off x="0" y="0"/>
                              <a:ext cx="\(asset.widthEMU)" cy="\(asset.heightEMU)"/>
                            </a:xfrm>
                            <a:prstGeom prst="rect"><a:avLst/></a:prstGeom>
                          </pic:spPr>
                        </pic:pic>
                      </a:graphicData>
                    </a:graphic>
                  </wp:inline>
                </w:drawing>
              </w:r>
            </w:p>
            """
            appendParagraph(asset.caption, halfPointsSize: 16, monospaced: true, hexColor: "666666", spaceBefore: 0, spaceAfter: 140)
        }

        appendParagraph("Sherman St — Audit & Run Report", halfPointsSize: 40, bold: true, hexColor: "0D2E47", spaceBefore: 0, spaceAfter: 80)
        appendParagraph(
            "Project: \(archive.project.name) (\(archive.project.slug)) | Exported: \(iso.string(from: archive.exportedAt)) | Runs: \(archive.runs.count)",
            halfPointsSize: 18,
            monospaced: true,
            hexColor: "555555",
            spaceAfter: 160
        )
        if !archive.project.description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            appendParagraph(archive.project.description, halfPointsSize: 21, hexColor: "444444", spaceAfter: 160)
        }

        for payload in archive.runs {
            let run = payload.run
            let outcome = run.outcome?.badgeLabel ?? run.status.rawValue.uppercased()
            appendParagraph("\(run.title) [\(outcome)]", halfPointsSize: 30, bold: true, hexColor: "0A4761", spaceBefore: 160, spaceAfter: 60)
            appendParagraph(
                "Folder: \(run.folderName) | Mode: \(run.mode.displayName) | Steps: \(run.stepCount) | Started: \(iso.string(from: run.startedAt))",
                halfPointsSize: 17,
                monospaced: true,
                hexColor: "555555",
                spaceAfter: 120
            )

            if let goal = run.goalSummary, !goal.isEmpty {
                appendParagraph("Goal: \(goal)", halfPointsSize: 21, bold: true, spaceAfter: 80)
            }
            if let prompt = run.prompt, !prompt.isEmpty {
                appendParagraph("Prompt / Task Brief", halfPointsSize: 22, bold: true, hexColor: "0F4C6B", spaceBefore: 80, spaceAfter: 40)
                appendParagraph(prompt, halfPointsSize: 20, spaceAfter: 120)
            }
            if let summary = run.resultSummary, !summary.isEmpty {
                appendParagraph("Result Summary", halfPointsSize: 22, bold: true, hexColor: "0A5C38", spaceBefore: 80, spaceAfter: 40)
                appendParagraph(summary, halfPointsSize: 20, spaceAfter: 120)
            } else if let autoSummary = autoCapturedSummary(for: payload) {
                appendParagraph(autoSummary, halfPointsSize: 19, hexColor: "555555", spaceAfter: 120)
            }
            if let highlights = run.resultHighlights, !highlights.isEmpty {
                appendParagraph("Highlights", halfPointsSize: 21, bold: true, spaceBefore: 60, spaceAfter: 40)
                for item in highlights {
                    appendParagraph("• \(item)", halfPointsSize: 20, spaceAfter: 40)
                }
            }

            if !payload.screenshots.isEmpty {
                appendParagraph("Screenshots (\(payload.screenshots.count))", halfPointsSize: 22, bold: true, hexColor: "0F4C6B", spaceBefore: 120, spaceAfter: 60)
                let maxWidthEMU: Double = 5.8 * 914_400.0
                let maxHeightEMU: Double = 3.8 * 914_400.0

                for shot in payload.screenshots {
                    guard let imgBytes = screenshotBytesByRelPath[shot.relativePath], !imgBytes.isEmpty else { continue }
                    let rawExt = (shot.name as NSString).pathExtension.lowercased()
                    let ext: String = (rawExt == "jpg" || rawExt == "jpeg") ? "jpeg" : "png"
                    usedExtensions.insert(ext)

                    let mediaName = "image\(nextImageIndex).\(ext)"
                    let mediaURL = mediaDir.appendingPathComponent(mediaName, isDirectory: false)
                    try imgBytes.write(to: mediaURL, options: .atomic)

                    var pixelW: Double = 1280
                    var pixelH: Double = 720
                    if let nsImg = NSImage(data: imgBytes), nsImg.size.width > 0, nsImg.size.height > 0 {
                        pixelW = Double(nsImg.size.width)
                        pixelH = Double(nsImg.size.height)
                    }
                    let scale = min(maxWidthEMU / (pixelW * 9_525.0), maxHeightEMU / (pixelH * 9_525.0), 1.0)
                    let finalW = max(91_440, Int64((pixelW * 9_525.0 * scale).rounded()))
                    let finalH = max(91_440, Int64((pixelH * 9_525.0 * scale).rounded()))

                    let asset = DOCXImageAsset(
                        relID: "rId\(nextImageIndex)",
                        mediaFilename: mediaName,
                        caption: shot.name,
                        widthEMU: finalW,
                        heightEMU: finalH,
                        docPrID: nextImageIndex
                    )
                    imageAssets.append(asset)
                    appendImage(asset)
                    nextImageIndex += 1
                }
            }

            if !payload.steps.isEmpty {
                appendParagraph("Execution Trace (\(payload.steps.count) steps)", halfPointsSize: 22, bold: true, spaceBefore: 100, spaceAfter: 60)
                for (idx, step) in payload.steps.enumerated() {
                    let ms = step.durationMs.map { String(format: "%.1fms", $0) } ?? "-"
                    appendParagraph("\(idx + 1). [\(step.status.uppercased())] \(step.operation) — \(step.targetSummary) (\(ms))", halfPointsSize: 17, monospaced: true, spaceAfter: 35)
                }
            }

            let manifest = payload.screenshots + payload.artifacts + payload.terminalLogs
            if !manifest.isEmpty {
                appendParagraph("File Manifest (\(manifest.count) items)", halfPointsSize: 22, bold: true, spaceBefore: 100, spaceAfter: 60)
                for file in manifest {
                    let sizeStr = ByteCountFormatter.string(fromByteCount: Int64(clamping: file.byteSize), countStyle: .file)
                    appendParagraph("• \(file.relativePath) (\(sizeStr), sha256: \(file.sha256.prefix(16))…)", halfPointsSize: 17, monospaced: true, spaceAfter: 35)
                }
            }
            appendParagraph("────────────────────────────────────────", halfPointsSize: 16, hexColor: "CCCCCC", spaceBefore: 80, spaceAfter: 120)
        }

        if !archive.sharedFiles.isEmpty {
            appendParagraph("Project shared/ Files (\(archive.sharedFiles.count))", halfPointsSize: 24, bold: true, spaceBefore: 120, spaceAfter: 60)
            for file in archive.sharedFiles {
                let sizeStr = ByteCountFormatter.string(fromByteCount: Int64(clamping: file.byteSize), countStyle: .file)
                appendParagraph("• \(file.relativePath) (\(sizeStr), sha256: \(file.sha256.prefix(16))…)", halfPointsSize: 17, monospaced: true, spaceAfter: 35)
            }
        }

        // [Content_Types].xml
        var extraTypes = ""
        if usedExtensions.contains("png") {
            extraTypes += "\n  <Default Extension=\"png\" ContentType=\"image/png\"/>"
        }
        if usedExtensions.contains("jpeg") {
            extraTypes += "\n  <Default Extension=\"jpeg\" ContentType=\"image/jpeg\"/>"
        }
        let contentTypesXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
          <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
          <Default Extension="xml" ContentType="application/xml"/>\(extraTypes)
          <Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/>
        </Types>
        """

        // _rels/.rels
        let rootRelsXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
          <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/>
        </Relationships>
        """

        // word/_rels/document.xml.rels
        let imageRelLines = imageAssets.map { asset in
            "  <Relationship Id=\"\(asset.relID)\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/image\" Target=\"media/\(asset.mediaFilename)\"/>"
        }.joined(separator: "\n")
        let wordRelsXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
        \(imageRelLines)
        </Relationships>
        """

        // word/document.xml
        let documentXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"
                    xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"
                    xmlns:wp="http://schemas.openxmlformats.org/drawingml/2006/wordprocessingDrawing">
          <w:body>
            \(bodyXML)
            <w:sectPr>
              <w:pgSz w:w="12240" w:h="15840"/>
              <w:pgMar w:top="1080" w:right="1080" w:bottom="1080" w:left="1080" w:header="720" w:footer="720" w:gutter="0"/>
            </w:sectPr>
          </w:body>
        </w:document>
        """

        try Data(contentTypesXML.utf8).write(to: stagingDir.appendingPathComponent("[Content_Types].xml"), options: .atomic)
        try Data(rootRelsXML.utf8).write(to: relsDir.appendingPathComponent(".rels"), options: .atomic)
        try Data(wordRelsXML.utf8).write(to: wordRelsDir.appendingPathComponent("document.xml.rels"), options: .atomic)
        try Data(documentXML.utf8).write(to: wordDir.appendingPathComponent("document.xml"), options: .atomic)

        // Package contents directly at archive root (no parent folder) as required by OOXML .docx
        try packageWithDitto(sourceDirectory: stagingDir, destinationZipURL: destinationURL, keepParent: false)
        return imageAssets.count
    }

    // MARK: - 3. Interactive HTML + Media Package (.zip)

    private static func writeHTMLZipBundle(
        archive: StructuredAuditExportArchive,
        assetDataByRelPath: [String: Data],
        rootFolderName: String,
        destinationURL: URL
    ) throws -> Int {
        let stagingDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("shermanst-export-\(UUID().uuidString.lowercased())", isDirectory: true)
        let bundleRoot = stagingDir.appendingPathComponent(rootFolderName, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: stagingDir) }

        try FileManager.default.createDirectory(at: bundleRoot, withIntermediateDirectories: true)

        var copiedCount = 0
        for (relPath, bytes) in assetDataByRelPath {
            let target = bundleRoot.appendingPathComponent(relPath, isDirectory: false)
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: target, options: .atomic)
            copiedCount += 1
        }

        let html = renderInteractiveHTML(archive: archive)
        try Data(html.utf8).write(to: bundleRoot.appendingPathComponent("index.html"), options: .atomic)
        try packageWithDitto(sourceDirectory: bundleRoot, destinationZipURL: destinationURL, keepParent: true)
        return copiedCount
    }

    // MARK: - 4. Markdown Dossier (.md or .zip Bundle)

    private static func writeMarkdownZipBundle(
        archive: StructuredAuditExportArchive,
        assetDataByRelPath: [String: Data],
        rootFolderName: String,
        destinationURL: URL
    ) throws -> Int {
        let stagingDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("shermanst-md-export-\(UUID().uuidString.lowercased())", isDirectory: true)
        let bundleRoot = stagingDir.appendingPathComponent(rootFolderName, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: stagingDir) }

        try FileManager.default.createDirectory(at: bundleRoot, withIntermediateDirectories: true)

        var copiedCount = 0
        for (relPath, bytes) in assetDataByRelPath {
            let target = bundleRoot.appendingPathComponent(relPath, isDirectory: false)
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: target, options: .atomic)
            copiedCount += 1
        }

        let markdown = renderMarkdown(archive: archive, bundleRootRelative: true)
        try Data(markdown.utf8).write(to: bundleRoot.appendingPathComponent("report.md"), options: .atomic)
        try packageWithDitto(sourceDirectory: bundleRoot, destinationZipURL: destinationURL, keepParent: true)
        return copiedCount
    }

    // MARK: - 5. Structured Audit JSON (.json or .zip Bundle with Media)

    private static func writeJSONZipBundle(
        jsonData: Data,
        assetDataByRelPath: [String: Data],
        rootFolderName: String,
        destinationURL: URL
    ) throws -> Int {
        let stagingDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("shermanst-json-export-\(UUID().uuidString.lowercased())", isDirectory: true)
        let bundleRoot = stagingDir.appendingPathComponent(rootFolderName, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: stagingDir) }

        try FileManager.default.createDirectory(at: bundleRoot, withIntermediateDirectories: true)

        var copiedCount = 0
        for (relPath, bytes) in assetDataByRelPath {
            let target = bundleRoot.appendingPathComponent(relPath, isDirectory: false)
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: target, options: .atomic)
            copiedCount += 1
        }

        try jsonData.write(to: bundleRoot.appendingPathComponent("audit.json"), options: .atomic)
        try packageWithDitto(sourceDirectory: bundleRoot, destinationZipURL: destinationURL, keepParent: true)
        return copiedCount
    }

    private static func renderMarkdown(
        archive: StructuredAuditExportArchive,
        bundleRootRelative: Bool
    ) -> String {
        let iso = ISO8601DateFormatter()
        var lines: [String] = []
        lines.append("---")
        lines.append("project: \"\(archive.project.name.replacingOccurrences(of: "\"", with: "\\\""))\"")
        lines.append("project_slug: \"\(archive.project.slug)\"")
        lines.append("scope: \"\(archive.scope)\"")
        lines.append("runs_count: \(archive.runs.count)")
        lines.append("exported_at: \"\(iso.string(from: archive.exportedAt))\"")
        lines.append("---")
        lines.append("")
        lines.append("# Sherman St Report — \(archive.project.name)")
        if !archive.project.description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            lines.append("")
            lines.append(archive.project.description)
        }
        lines.append("")

        for payload in archive.runs {
            let run = payload.run
            let outcome = run.outcome?.badgeLabel ?? run.status.rawValue.uppercased()
            lines.append("## \(run.title) (`\(outcome)`)")
            lines.append("- **Run Folder:** `\(run.folderName)`")
            lines.append("- **Execution Mode:** `\(run.mode.displayName)`")
            lines.append("- **Started:** `\(iso.string(from: run.startedAt))`")
            lines.append("- **Steps / Outputs:** \(run.stepCount) steps · \(run.artifactCount) outputs")
            lines.append("")

            if let goal = run.goalSummary, !goal.isEmpty {
                lines.append("**Goal:** \(goal)")
                lines.append("")
            }
            if let prompt = run.prompt, !prompt.isEmpty {
                lines.append("### Prompt / Task Brief")
                for line in prompt.components(separatedBy: .newlines) {
                    lines.append("> \(line)")
                }
                lines.append("")
            }
            if let summary = run.resultSummary, !summary.isEmpty {
                lines.append("### Result Summary")
                lines.append(summary)
                lines.append("")
            } else if let autoSummary = autoCapturedSummary(for: payload) {
                lines.append("_\(autoSummary)_")
                lines.append("")
            }
            if let highlights = run.resultHighlights, !highlights.isEmpty {
                lines.append("### Highlights")
                for item in highlights {
                    lines.append("- \(item)")
                }
                lines.append("")
            }

            if !payload.steps.isEmpty {
                lines.append("### Execution Trace")
                lines.append("| # | Operation | Status | Target | Error / Context ID | Duration |")
                lines.append("| ---: | :--- | :--- | :--- | :--- | ---: |")
                for (i, step) in payload.steps.enumerated() {
                    let ms = step.durationMs.map { String(format: "%.1fms", $0) } ?? "-"
                    let targetEscaped = step.targetSummary.replacingOccurrences(of: "|", with: "\\|")
                    let upperStatus = step.status.uppercased()
                    var noteParts: [String] = []
                    if (upperStatus == "BLOCKED" || upperStatus == "FAILED"),
                       let err = step.errorMessage?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !err.isEmpty {
                        noteParts.append(err.replacingOccurrences(of: "|", with: "\\|").replacingOccurrences(of: "\n", with: " "))
                    }
                    if let ctxID = step.executionContext?.executionContextID, !ctxID.isEmpty {
                        noteParts.append("ctx:`\(ctxID)`")
                    }
                    let notesCell = noteParts.isEmpty ? "-" : noteParts.joined(separator: " · ")
                    lines.append("| \(i + 1) | `\(step.operation)` | `\(upperStatus)` | \(targetEscaped) | \(notesCell) | \(ms) |")
                }
                lines.append("")
            }

            if !payload.screenshots.isEmpty {
                lines.append("### Screenshots")
                for shot in payload.screenshots {
                    let ref = bundleRootRelative ? shot.relativePath : "projects/\(archive.project.slug)/\(shot.relativePath)"
                    lines.append("![\(shot.name)](\(ref))")
                }
                lines.append("")
            }

            let extras = payload.artifacts + payload.terminalLogs
            if !extras.isEmpty {
                lines.append("### Artifacts & Terminal Logs")
                for file in extras {
                    let ref = bundleRootRelative ? file.relativePath : "projects/\(archive.project.slug)/\(file.relativePath)"
                    lines.append("- [`\(file.name)`](\(ref)) (`\(file.byteSize)` bytes, sha256: `\(file.sha256.prefix(12))`)")
                }
                lines.append("")
            }
        }

        if !archive.sharedFiles.isEmpty {
            lines.append("## Project Shared Files")
            for file in archive.sharedFiles {
                let ref = bundleRootRelative ? file.relativePath : "projects/\(archive.project.slug)/\(file.relativePath)"
                lines.append("- [`\(file.name)`](\(ref)) (`\(file.byteSize)` bytes)")
            }
            lines.append("")
        }

        return lines.joined(separator: "\n")
    }

    // MARK: - Standalone Obsidian HTML Renderer

    private static func renderInteractiveHTML(archive: StructuredAuditExportArchive) -> String {
        let iso = ISO8601DateFormatter()
        var sections = ""
        var sidebarLinks = ""

        for (idx, payload) in archive.runs.enumerated() {
            let run = payload.run
            let anchor = "run-\(idx)"
            let outcomeLabel = run.outcome?.badgeLabel ?? run.status.rawValue.uppercased()
            let badgeClass: String = {
                switch run.outcome {
                case .succeeded: return "badge-emerald"
                case .partial: return "badge-amber"
                case .failed, .blocked: return "badge-crimson"
                case nil: return run.status == .active ? "badge-cyan" : "badge-slate"
                }
            }()

            sidebarLinks += """
            <a class="nav-item" href="#\(anchor)">
              <span class="nav-title">\(escapeHTML(run.title))</span>
              <span class="badge \(badgeClass)">\(escapeHTML(outcomeLabel))</span>
            </a>
            """

            var bodyHTML = ""
            if let goal = run.goalSummary, !goal.isEmpty {
                bodyHTML += "<p class=\"goal\"><strong>Goal:</strong> \(escapeHTML(goal))</p>"
            }
            if let prompt = run.prompt, !prompt.isEmpty {
                bodyHTML += "<div class=\"panel-sub\"><h4>PROMPT / TASK BRIEF</h4><pre class=\"prose-pre\">\(escapeHTML(prompt))</pre></div>"
            }
            if let result = run.resultSummary, !result.isEmpty {
                bodyHTML += "<div class=\"panel-sub emerald\"><h4>RESULT SUMMARY</h4><pre class=\"prose-pre\">\(escapeHTML(result))</pre></div>"
            } else if let autoSummary = autoCapturedSummary(for: payload) {
                bodyHTML += "<p class=\"meta\" style=\"margin-top:10px;\">\(escapeHTML(autoSummary))</p>"
            }
            if let highlights = run.resultHighlights, !highlights.isEmpty {
                bodyHTML += "<ul class=\"highlights\">" + highlights.map { "<li>\(escapeHTML($0))</li>" }.joined() + "</ul>"
            }

            if !payload.screenshots.isEmpty {
                let cards = payload.screenshots.map { shot in
                    """
                    <div class="shot-card" onclick="openLightbox('\(escapeHTML(shot.relativePath))', '\(escapeHTML(shot.name))')">
                      <img src="\(escapeHTML(shot.relativePath))" alt="\(escapeHTML(shot.name))" loading="lazy" />
                      <div class="shot-caption">\(escapeHTML(shot.name))</div>
                    </div>
                    """
                }.joined()
                bodyHTML += "<h4>SCREENSHOTS (\(payload.screenshots.count))</h4><div class=\"shot-grid\">\(cards)</div>"
            }

            if !payload.steps.isEmpty {
                let rows = payload.steps.enumerated().map { i, step in
                    let ms = step.durationMs.map { String(format: "%.1fms", $0) } ?? "-"
                    return """
                    <tr>
                      <td>\(i + 1)</td>
                      <td><code>\(escapeHTML(step.operation))</code></td>
                      <td><code>\(escapeHTML(step.status.uppercased()))</code></td>
                      <td>\(escapeHTML(step.targetSummary))</td>
                      <td class="num">\(ms)</td>
                    </tr>
                    """
                }.joined()
                bodyHTML += """
                <details open>
                  <summary>EXECUTION TRACE (\(payload.steps.count) steps)</summary>
                  <table>
                    <thead><tr><th>#</th><th>Tool</th><th>Status</th><th>Target</th><th>Latency</th></tr></thead>
                    <tbody>\(rows)</tbody>
                  </table>
                </details>
                """
            }

            let extras = payload.artifacts + payload.terminalLogs
            if !extras.isEmpty {
                let links = extras.map { file in
                    "<li><a href=\"\(escapeHTML(file.relativePath))\" target=\"_blank\">\(escapeHTML(file.name))</a> <span class=\"meta\">(\(file.byteSize) bytes · \(file.category))</span></li>"
                }.joined()
                bodyHTML += "<h4>ARTIFACTS & TERMINAL LOGS (\(extras.count))</h4><ul class=\"file-list\">\(links)</ul>"
            }

            sections += """
            <section id="\(anchor)" class="card run-card" data-title="\(escapeHTML(run.title.lowercased()))">
              <div class="run-header">
                <div>
                  <h2>\(escapeHTML(run.title))</h2>
                  <div class="meta">\(escapeHTML(run.folderName)) · \(escapeHTML(run.mode.displayName)) · \(run.stepCount) steps · \(escapeHTML(iso.string(from: run.startedAt)))</div>
                </div>
                <span class="badge \(badgeClass)">\(escapeHTML(outcomeLabel))</span>
              </div>
              \(bodyHTML)
            </section>
            """
        }

        let sharedSection: String = {
            guard !archive.sharedFiles.isEmpty else { return "" }
            let links = archive.sharedFiles.map { file in
                "<li><a href=\"\(escapeHTML(file.relativePath))\" target=\"_blank\">\(escapeHTML(file.name))</a> <span class=\"meta\">(\(file.byteSize) bytes)</span></li>"
            }.joined()
            return "<section class=\"card\"><h3>PROJECT SHARED FILES (\(archive.sharedFiles.count))</h3><ul class=\"file-list\">\(links)</ul></section>"
        }()

        return """
        <!DOCTYPE html>
        <html lang="en">
        <head>
          <meta charset="utf-8" />
          <meta name="viewport" content="width=device-width, initial-scale=1.0" />
          <title>Sherman St Export — \(escapeHTML(archive.project.name))</title>
          <style>
            :root { --bg: #090d12; --surface: #0f1722; --border: rgba(56,189,248,0.22); --cyan: #38bdf8; --emerald: #34d399; --amber: #fbbf24; --crimson: #f87171; --text: #e2e8f0; --muted: #94a3b8; }
            * { box-sizing: border-box; }
            body { margin: 0; font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", sans-serif; background: radial-gradient(circle at top right, #112133 0%, var(--bg) 55%); color: var(--text); display: flex; min-height: 100vh; }
            aside { width: 270px; background: rgba(11,18,32,0.9); border-right: 1px solid var(--border); padding: 18px 14px; position: sticky; top: 0; height: 100vh; overflow-y: auto; }
            main { flex: 1; padding: 24px 32px; max-width: 1180px; }
            h1 { font-size: 20px; margin: 0 0 4px; }
            h2 { font-size: 16px; margin: 0 0 4px; }
            h4 { font-family: ui-monospace, SFMono-Regular, Menlo, monospace; font-size: 11px; letter-spacing: 0.08em; color: var(--cyan); margin: 14px 0 8px; }
            .meta { font-family: ui-monospace, SFMono-Regular, Menlo, monospace; font-size: 11px; color: var(--muted); }
            .search { width: 100%; padding: 8px 10px; border-radius: 8px; border: 1px solid var(--border); background: #070b10; color: var(--text); margin: 12px 0; font-size: 12px; }
            .nav-item { display: flex; align-items: center; justify-content: space-between; gap: 6px; padding: 8px 9px; border-radius: 8px; color: var(--text); text-decoration: none; font-size: 12px; margin-bottom: 4px; border: 1px solid transparent; }
            .nav-item:hover { background: rgba(56,189,248,0.10); border-color: var(--border); }
            .card { background: rgba(15,23,34,0.82); border: 1px solid var(--border); border-radius: 14px; padding: 18px 20px; margin-bottom: 18px; }
            .run-header { display: flex; justify-content: space-between; align-items: flex-start; gap: 12px; border-bottom: 1px solid rgba(255,255,255,0.08); padding-bottom: 10px; }
            .badge { font-family: ui-monospace, SFMono-Regular, Menlo, monospace; font-size: 10px; font-weight: 700; padding: 3px 8px; border-radius: 999px; }
            .badge-emerald { background: rgba(52,211,153,0.18); color: var(--emerald); border: 1px solid rgba(52,211,153,0.45); }
            .badge-amber { background: rgba(251,191,36,0.18); color: var(--amber); border: 1px solid rgba(251,191,36,0.45); }
            .badge-crimson { background: rgba(248,113,113,0.18); color: var(--crimson); border: 1px solid rgba(248,113,113,0.45); }
            .badge-cyan { background: rgba(56,189,248,0.18); color: var(--cyan); border: 1px solid rgba(56,189,248,0.45); }
            .badge-slate { background: rgba(148,163,184,0.16); color: var(--muted); }
            .panel-sub { background: rgba(0,0,0,0.28); border: 1px solid rgba(255,255,255,0.08); border-radius: 10px; padding: 10px 12px; margin-top: 10px; }
            .panel-sub.emerald { border-color: rgba(52,211,153,0.35); }
            .prose-pre { white-space: pre-wrap; margin: 0; font-family: inherit; font-size: 12.5px; line-height: 1.48; }
            .shot-grid { display: grid; grid-template-columns: repeat(auto-fill, minmax(220px, 1fr)); gap: 12px; }
            .shot-card { cursor: pointer; background: rgba(0,0,0,0.35); border: 1px solid rgba(255,255,255,0.1); border-radius: 10px; overflow: hidden; }
            .shot-card img { width: 100%; height: 140px; object-fit: cover; display: block; }
            .shot-caption { padding: 6px 8px; font-family: ui-monospace, SFMono-Regular, Menlo, monospace; font-size: 10px; color: var(--muted); overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
            table { width: 100%; border-collapse: collapse; margin-top: 8px; font-size: 12px; }
            th, td { text-align: left; padding: 6px 8px; border-bottom: 1px solid rgba(255,255,255,0.07); }
            td.num { text-align: right; font-family: ui-monospace, SFMono-Regular, Menlo, monospace; }
            a { color: var(--cyan); }
            #lightbox { position: fixed; inset: 0; background: rgba(5,8,12,0.92); display: none; align-items: center; justify-content: center; flex-direction: column; z-index: 99; padding: 24px; }
            #lightbox img { max-width: 92vw; max-height: 82vh; border-radius: 10px; border: 1px solid var(--border); }
          </style>
        </head>
        <body>
          <aside>
            <div class="meta">// SHERMAN ST DOSSIER</div>
            <h2 style="margin-top:4px;">\(escapeHTML(archive.project.name))</h2>
            <input class="search" type="search" placeholder="Filter runs…" oninput="filterRuns(this.value)" />
            \(sidebarLinks)
          </aside>
          <main>
            <div class="card">
              <h1>\(escapeHTML(archive.project.name))</h1>
              <div class="meta">Exported \(escapeHTML(iso.string(from: archive.exportedAt))) · Scope: \(escapeHTML(archive.scope)) · \(archive.runs.count) run(s)</div>
            </div>
            \(sections)
            \(sharedSection)
          </main>
          <div id="lightbox" onclick="this.style.display='none'">
            <img id="lb-img" src="" alt="" />
            <div id="lb-cap" class="meta" style="margin-top:10px;"></div>
          </div>
          <script>
            function openLightbox(src, cap) {
              document.getElementById('lb-img').src = src;
              document.getElementById('lb-cap').textContent = cap;
              document.getElementById('lightbox').style.display = 'flex';
            }
            function filterRuns(q) {
              const needle = q.trim().toLowerCase();
              document.querySelectorAll('.run-card').forEach(el => {
                el.style.display = !needle || (el.dataset.title || '').includes(needle) ? '' : 'none';
              });
            }
          </script>
        </body>
        </html>
        """
    }

    private static func packageWithDitto(
        sourceDirectory: URL,
        destinationZipURL: URL,
        keepParent: Bool
    ) throws {
        try FileManager.default.createDirectory(at: destinationZipURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: destinationZipURL.path) {
            try FileManager.default.removeItem(at: destinationZipURL)
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        var args = ["-c", "-k"]
        if keepParent {
            args.append(contentsOf: ["--sequesterRsrc", "--keepParent"])
        } else {
            args.append("--norsrc")
        }
        args.append(contentsOf: [sourceDirectory.path, destinationZipURL.path])
        process.arguments = args
        let errPipe = Pipe()
        process.standardError = errPipe
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let errText = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "exit \(process.terminationStatus)"
            throw ProjectRunExportError.zipPackagingFailed(errText)
        }
    }

    private static func writeAtomicFile(_ data: Data, to destinationURL: URL) throws {
        try FileManager.default.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: destinationURL, options: .atomic)
    }

    private static func escapeHTML(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    private static func escapeXML(_ text: String) -> String {
        let filtered = String(text.unicodeScalars.filter { scalar in
            let v = scalar.value
            return v == 0x09 || v == 0x0A || v == 0x0D || v >= 0x20
        })
        return filtered
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }
}
