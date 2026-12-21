import AppKit
import Foundation
import ShermanStCore
import UniformTypeIdentifiers

struct RunAuditBundleExportResult: Equatable, Sendable {
    let zipURL: URL
    let manifest: AuditBundleManifest
    let byteCount: Int
    let assetCount: Int
}

enum RunAuditBundleExportError: LocalizedError {
    case workspaceUnavailable
    case zipFailed(String)

    var errorDescription: String? {
        switch self {
        case .workspaceUnavailable:
            return "Workspace root directory is unavailable or unmounted."
        case let .zipFailed(detail):
            return "Audit bundle zip creation failed: \(detail)"
        }
    }
}

enum RunAuditBundleExporter {
    private static let maximumSingleAssetBytes = 128 * 1_048_576

    /// Builds a self-contained offline Run Audit Bundle (`index.html`, `manifest.json`,
    /// `trace.json`, `screenshots/`, `artifacts/`, `terminal/`, `recordings/`) and compresses
    /// it via `/usr/bin/zip` to `destinationZipURL`.
    static func exportRunAuditBundle(
        project: ShermanProject,
        run: ShermanRun,
        workspaceRootURL: URL,
        store: ProjectWorkspaceStore,
        approvals: [AuditBundleApprovalSummary] = [],
        to destinationZipURL: URL
    ) throws -> RunAuditBundleExportResult {
        guard WorkspaceRootVolumeInfo.inspect(url: workspaceRootURL).isMounted else {
            throw RunAuditBundleExportError.workspaceUnavailable
        }

        let runBaseRel = "projects/\(project.slug)/runs/\(run.folderName)"
        let trace = try? store.readTrace(projectSlug: project.slug, runFolderName: run.folderName, in: workspaceRootURL)
        let steps = trace?.steps ?? []

        let stagingRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("shermanst-audit-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: stagingRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: stagingRoot) }

        let screenshots = try collectCategory(
            store: store,
            workspaceRootURL: workspaceRootURL,
            runBaseRel: runBaseRel,
            subdirectory: "screenshots",
            category: "screenshot",
            stagingRoot: stagingRoot
        )
        let artifacts = try collectCategory(
            store: store,
            workspaceRootURL: workspaceRootURL,
            runBaseRel: runBaseRel,
            subdirectory: "artifacts",
            category: "artifact",
            stagingRoot: stagingRoot
        )
        let terminalLogs = try collectCategory(
            store: store,
            workspaceRootURL: workspaceRootURL,
            runBaseRel: runBaseRel,
            subdirectory: "terminal",
            category: "terminal",
            stagingRoot: stagingRoot
        )
        let recordings = try collectCategory(
            store: store,
            workspaceRootURL: workspaceRootURL,
            runBaseRel: runBaseRel,
            subdirectory: "recordings",
            category: "recording",
            stagingRoot: stagingRoot
        )

        var terminalPreview: String? = nil
        if let firstTerm = terminalLogs.first,
           let previewData = try? store.readFile(
               rootURL: workspaceRootURL,
               relativePath: "\(runBaseRel)/\(firstTerm.relativePath)",
               maxBytes: 32_768
           ) {
            terminalPreview = String(decoding: previewData, as: UTF8.self)
        }

        var manifestEntries: [AuditBundleManifestEntry] = (screenshots + artifacts + terminalLogs + recordings).map { item in
            AuditBundleManifestEntry(
                relativePath: item.relativePath,
                sha256: item.sha256,
                byteSize: item.byteSize,
                category: item.category
            )
        }

        if let traceData = try? store.readFile(
            rootURL: workspaceRootURL,
            relativePath: "\(runBaseRel)/trace.json",
            maxBytes: ProjectWorkspaceSecurity.maximumFileBytes
        ) {
            let traceDest = stagingRoot.appendingPathComponent("trace.json")
            try traceData.write(to: traceDest, options: .atomic)
            manifestEntries.append(AuditBundleManifestEntry(
                relativePath: "trace.json",
                sha256: RunAuditHTMLRenderer.sha256Hex(of: traceData),
                byteSize: UInt64(traceData.count),
                category: "trace"
            ))
        }

        let generatedAt = Date()
        let html = RunAuditHTMLRenderer.render(
            project: project,
            run: run,
            steps: steps,
            screenshots: screenshots,
            artifacts: artifacts,
            terminalLogs: terminalLogs,
            recordings: recordings,
            approvals: approvals,
            terminalPreviewText: terminalPreview,
            generatedAt: generatedAt
        )
        let htmlData = Data(html.utf8)
        let htmlDest = stagingRoot.appendingPathComponent("index.html")
        try htmlData.write(to: htmlDest, options: .atomic)
        manifestEntries.append(AuditBundleManifestEntry(
            relativePath: "index.html",
            sha256: RunAuditHTMLRenderer.sha256Hex(of: htmlData),
            byteSize: UInt64(htmlData.count),
            category: "report"
        ))

        let manifest = AuditBundleManifest(
            bundleID: UUID().uuidString.lowercased(),
            generatedAt: generatedAt,
            projectID: project.id,
            projectSlug: project.slug,
            projectName: project.name,
            runID: run.id,
            runFolderName: run.folderName,
            runTitle: run.title,
            executionMode: run.mode.rawValue,
            totalSteps: steps.count,
            entries: manifestEntries
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let manifestData = try encoder.encode(manifest)
        try manifestData.write(to: stagingRoot.appendingPathComponent("manifest.json"), options: .atomic)

        let zipStagingURL = stagingRoot.deletingLastPathComponent()
            .appendingPathComponent("shermanst-bundle-\(UUID().uuidString.lowercased()).zip")
        defer { try? FileManager.default.removeItem(at: zipStagingURL) }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        process.currentDirectoryURL = stagingRoot
        process.arguments = ["-r", "-q", zipStagingURL.path, "."]
        let errPipe = Pipe()
        process.standardError = errPipe
        process.standardOutput = Pipe()
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let errText = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "exit \(process.terminationStatus)"
            throw RunAuditBundleExportError.zipFailed(errText.trimmingCharacters(in: .whitespacesAndNewlines))
        }

        if FileManager.default.fileExists(atPath: destinationZipURL.path) {
            try FileManager.default.removeItem(at: destinationZipURL)
        }
        try FileManager.default.copyItem(at: zipStagingURL, to: destinationZipURL)
        let attrs = try FileManager.default.attributesOfItem(atPath: destinationZipURL.path)
        let byteCount = (attrs[.size] as? NSNumber)?.intValue ?? 0

        return RunAuditBundleExportResult(
            zipURL: destinationZipURL,
            manifest: manifest,
            byteCount: byteCount,
            assetCount: screenshots.count + artifacts.count + terminalLogs.count + recordings.count
        )
    }

    @MainActor
    static func collectApprovalSummaries(
        from activityLog: LocalActivityLog?,
        run: ShermanRun
    ) -> [AuditBundleApprovalSummary] {
        guard let activityLog else { return [] }
        let start = run.startedAt.addingTimeInterval(-5)
        let end = (run.endedAt ?? Date()).addingTimeInterval(5)
        return activityLog.entries.compactMap { entry -> AuditBundleApprovalSummary? in
            guard entry.timestamp >= start && entry.timestamp <= end else { return nil }
            let isRelevant = entry.outcome == .blocked
                || entry.operation.contains("approval")
                || entry.operation.contains("gui_session")
                || entry.operation.contains("terminal_session")
                || entry.operation == "macos.applescript"
                || entry.operation == "windows.registry_read"
                || entry.operation == "session.record_start"
                || entry.operation == "target.forward_port"
            guard isRelevant else { return nil }
            let scopeSummary: String = {
                if let conn = entry.connectionDisplayName, let tgt = entry.targetDisplayName {
                    return "\(conn) -> \(tgt)"
                }
                return entry.transport.rawValue
            }()
            return AuditBundleApprovalSummary(
                timestamp: entry.timestamp,
                summary: "\(entry.operation): \(entry.detail)",
                outcome: entry.outcome.rawValue,
                scopeLabel: scopeSummary
            )
        }
    }

    @MainActor
    static func presentSavePanelAndExport(
        project: ShermanProject,
        run: ShermanRun,
        workspaceManager: ProjectWorkspaceManager,
        activityLog: LocalActivityLog? = nil,
        onComplete: @escaping @MainActor (Result<RunAuditBundleExportResult, Error>) -> Void
    ) {
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.allowedContentTypes = [.zip]
        panel.nameFieldStringValue = "ShermanSt-Run-\(run.folderName)-Audit.zip"
        panel.title = "Export Run Audit Bundle"
        panel.message = "Creates a self-contained .zip archive containing index.html, manifest.json (SHA-256), trace.json, screenshots, artifacts, recordings, and terminal logs."

        guard panel.runModal() == .OK, let destURL = panel.url else {
            return
        }

        let rootURL = workspaceManager.workspaceRootURL
        let store = workspaceManager.store
        let approvals = collectApprovalSummaries(from: activityLog, run: run)

        Task { @MainActor in
            do {
                let result = try await Task.detached(priority: .userInitiated) {
                    try exportRunAuditBundle(
                        project: project,
                        run: run,
                        workspaceRootURL: rootURL,
                        store: store,
                        approvals: approvals,
                        to: destURL
                    )
                }.value
                activityLog?.record(
                    transport: .localUI,
                    operation: "run.export_audit_bundle",
                    targetSummary: "\(project.slug)/\(run.folderName)",
                    outcome: .succeeded,
                    detail: "Exported audit bundle (\(result.assetCount) assets, \(result.byteCount) bytes) to \(destURL.lastPathComponent)."
                )
                onComplete(.success(result))
            } catch {
                onComplete(.failure(error))
            }
        }
    }

    private static func collectCategory(
        store: ProjectWorkspaceStore,
        workspaceRootURL: URL,
        runBaseRel: String,
        subdirectory: String,
        category: String,
        stagingRoot: URL
    ) throws -> [AuditBundleMediaItem] {
        let sourceRelDir = "\(runBaseRel)/\(subdirectory)"
        let entries = (try? store.listDirectory(rootURL: workspaceRootURL, relativePath: sourceRelDir)) ?? []
        let fileEntries = entries.filter { $0.kind == .file }.sorted { $0.name < $1.name }
        guard !fileEntries.isEmpty else { return [] }

        let targetSubdir = stagingRoot.appendingPathComponent(subdirectory, isDirectory: true)
        try FileManager.default.createDirectory(at: targetSubdir, withIntermediateDirectories: true)

        var items: [AuditBundleMediaItem] = []
        for entry in fileEntries {
            guard let data = try? store.readFile(
                rootURL: workspaceRootURL,
                relativePath: "\(sourceRelDir)/\(entry.name)",
                maxBytes: maximumSingleAssetBytes
            ) else {
                continue
            }
            let safeName = ProjectWorkspaceSecurity.sanitizeFilename(entry.name)
            let destFile = targetSubdir.appendingPathComponent(safeName)
            try data.write(to: destFile, options: .atomic)
            let bundleRel = "\(subdirectory)/\(safeName)"
            items.append(AuditBundleMediaItem(
                relativePath: bundleRel,
                displayName: entry.name,
                category: category,
                byteSize: UInt64(data.count),
                sha256: RunAuditHTMLRenderer.sha256Hex(of: data)
            ))
        }
        return items
    }
}
