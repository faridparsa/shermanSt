import AppKit
import ShermanStCore
import SwiftUI

enum RunInspectorTab: String, CaseIterable, Identifiable {
    case trace = "Execution Trace"
    case terminal = "Terminal Logs"
    case artifacts = "Artifacts"

    var id: String { rawValue }

    var symbolName: String {
        switch self {
        case .trace: return "waveform.path.ecg"
        case .terminal: return "terminal"
        case .artifacts: return "doc.on.doc"
        }
    }
}

/// Strictly isolated per-window Run Inspector model.
/// Never modifies live `ExecutionTelemetryModel`, `LiveTerminalSessionModel`, or `LiveScreenPreviewModel`.
@MainActor
final class RunInspectorSessionModel: ObservableObject {
    @Published private(set) var activeRunRef: DesktopRunReference?
    @Published var selectedTab: RunInspectorTab = .trace
    @Published var traceFilterQuery: String = ""
    @Published var expandedStepIDs: Set<String> = []
    @Published private(set) var traceSteps: [SanitizedTraceStep] = []
    @Published private(set) var terminalEntries: [WorkspaceManagedEntry] = []
    @Published private(set) var artifactAndScreenshotEntries: [WorkspaceManagedEntry] = []
    @Published var selectedTerminalPath: String?
    @Published var selectedTerminalText: String = ""
    @Published var selectedArtifactPath: String?
    @Published var loadedRun: ShermanRun?
    @Published var isPromptExpanded: Bool = false
    @Published var isEditingNotes: Bool = false
    @Published var notesTitleDraft: String = ""
    @Published var notesPromptDraft: String = ""
    @Published var notesGoalDraft: String = ""
    @Published var notesResultDraft: String = ""
    @Published var notesOutcomeDraft: ShermanRunOutcome? = nil
    @Published var notesHighlightsDraft: String = ""
    @Published var presentedExport: PresentedRunExportSheet?
    @Published var auditBundleStatusMessage: String?
    @Published var exportedAuditBundleURL: URL?

    init(runRef: DesktopRunReference? = nil) {
        self.activeRunRef = runRef
    }

    func beginEditingNotes(for run: ShermanRun) {
        notesTitleDraft = run.title
        notesPromptDraft = run.prompt ?? ""
        notesGoalDraft = run.goalSummary ?? ""
        notesResultDraft = run.resultSummary ?? ""
        notesOutcomeDraft = run.outcome
        notesHighlightsDraft = (run.resultHighlights ?? []).joined(separator: "\n")
        isEditingNotes = true
    }

    func saveNotes(using manager: ProjectWorkspaceManager) {
        guard let ref = activeRunRef else { return }
        let highlights = notesHighlightsDraft
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if let updated = manager.updateRunNotes(
            runID: ref.runID,
            projectSlug: ref.projectSlug,
            title: notesTitleDraft,
            prompt: notesPromptDraft,
            goalSummary: notesGoalDraft,
            resultSummary: notesResultDraft,
            outcome: notesOutcomeDraft,
            resultHighlights: highlights
        ) {
            loadedRun = updated
        }
        isEditingNotes = false
    }

    var filteredTraceSteps: [SanitizedTraceStep] {
        let q = traceFilterQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return traceSteps }
        return traceSteps.filter { step in
            step.operation.lowercased().contains(q)
                || step.targetSummary.lowercased().contains(q)
                || step.status.lowercased().contains(q)
                || (step.errorMessage?.lowercased().contains(q) ?? false)
        }
    }

    func toggleStep(_ id: String) {
        if expandedStepIDs.contains(id) {
            expandedStepIDs.remove(id)
        } else {
            expandedStepIDs.insert(id)
        }
    }

    func load(runRef: DesktopRunReference, using manager: ProjectWorkspaceManager) {
        self.activeRunRef = runRef
        self.loadedRun = manager.run(withID: runRef.runID, projectSlug: runRef.projectSlug)
        let trace = manager.loadRunTrace(projectSlug: runRef.projectSlug, runFolderName: runRef.runFolderName)
        self.traceSteps = trace?.steps ?? []

        let term = manager.listRunSubfolderEntries(
            projectSlug: runRef.projectSlug,
            runFolderName: runRef.runFolderName,
            subfolder: "terminal"
        )
        self.terminalEntries = term

        let artifacts = manager.listRunSubfolderEntries(
            projectSlug: runRef.projectSlug,
            runFolderName: runRef.runFolderName,
            subfolder: "artifacts"
        )
        let shots = manager.listRunSubfolderEntries(
            projectSlug: runRef.projectSlug,
            runFolderName: runRef.runFolderName,
            subfolder: "screenshots"
        )
        self.artifactAndScreenshotEntries = artifacts + shots

        if let firstTerm = term.first(where: { $0.kind == .file }) {
            selectTerminalEntry(firstTerm.relativePath, using: manager)
        } else {
            selectedTerminalPath = nil
            selectedTerminalText = ""
        }
    }

    func selectTerminalEntry(_ relativePath: String, using manager: ProjectWorkspaceManager) {
        selectedTerminalPath = relativePath
        if let data = manager.readManagedEntryData(relativePath: relativePath, maxBytes: 512_000),
           let decoded = String(data: data, encoding: .utf8) {
            selectedTerminalText = decoded
        } else {
            selectedTerminalText = "(Unable to decode transcript bytes)"
        }
    }
}

struct RunInspectorAppView: View {
    let initialRunRef: DesktopRunReference?
    @ObservedObject var workspaceManager: ProjectWorkspaceManager
    let onOpenRunReplay: (DesktopRunReference) -> Void
    let onOpenArtifactPreview: (String, String) -> Void
    let onOpenProjectsAndFiles: () -> Void

    @StateObject private var model = RunInspectorSessionModel()

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            headerBar
            if let auditStatus = model.auditBundleStatusMessage {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.seal.fill")
                        .font(.caption)
                        .foregroundStyle(ObsidianPalette.emerald)
                    Text(auditStatus)
                        .font(.caption)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer()
                    if let zipURL = model.exportedAuditBundleURL {
                        Button("Reveal in Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting([zipURL])
                        }
                        .buttonStyle(.obsidian(tint: ObsidianPalette.emerald, compact: true))
                    }
                    Button("Dismiss") {
                        model.auditBundleStatusMessage = nil
                    }
                    .buttonStyle(.obsidian(tint: .secondary, compact: true))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(ObsidianPalette.emerald.opacity(0.10))
            }
            Divider().overlay(ObsidianPalette.cyan.opacity(0.22))

            if let ref = model.activeRunRef {
                if let run = model.loadedRun {
                    inspectorRunBriefCard(run: run, ref: ref)
                    Divider().overlay(ObsidianPalette.hairline)
                }
                tabStrip
                Divider().overlay(ObsidianPalette.hairline)

                switch model.selectedTab {
                case .trace:
                    traceTabView
                case .terminal:
                    terminalLogsTabView
                case .artifacts:
                    artifactsTabView(runRef: ref)
                }
            } else {
                runChooserView
            }
        }
        .background(ObsidianPalette.terminalBg)
        .onAppear {
            if let initialRunRef, model.activeRunRef?.runID != initialRunRef.runID {
                model.load(runRef: initialRunRef, using: workspaceManager)
            }
        }
        .onChange(of: model.presentedExport?.id) { _, _ in
            if let item = model.presentedExport {
                ObsidianFloatingWindowRegistry.shared.present(
                    id: "inspector-run-export",
                    title: "Export Run / Project",
                    subtitle: "UTILITY WINDOW",
                    symbolName: "square.and.arrow.up.fill",
                    accentColor: ObsidianPalette.cyan,
                    defaultSize: CGSize(width: 560, height: 540),
                    minSize: CGSize(width: 480, height: 420),
                    onDidClose: {
                        model.presentedExport = nil
                    }
                ) { closeFn in
                    RunExportSheetView(
                        scope: item.scope,
                        workspaceManager: workspaceManager,
                        onDismiss: {
                            model.presentedExport = nil
                            closeFn()
                        }
                    )
                }
            } else {
                ObsidianFloatingWindowRegistry.shared.close(id: "inspector-run-export")
            }
        }
    }

    private var headerBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "doc.text.magnifyingglass")
                .font(.caption)
                .foregroundStyle(ObsidianPalette.cyan)

            if let ref = model.activeRunRef {
                VStack(alignment: .leading, spacing: 1) {
                    Text(ref.runTitle)
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                    Text("\(ref.projectName) · \(model.traceSteps.count) steps · \(model.terminalEntries.count) logs · \(model.artifactAndScreenshotEntries.count) files")
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            } else {
                Text("Select a Run to Inspect")
                    .font(.caption.weight(.semibold))
            }

            Spacer()

            if let ref = model.activeRunRef {
                Button {
                    model.load(runRef: ref, using: workspaceManager)
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, compact: true))
                .help("Reload trace, terminal logs, and artifacts")

                Button {
                    if let run = model.loadedRun ?? workspaceManager.run(withID: ref.runID, projectSlug: ref.projectSlug),
                       let project = workspaceManager.project(withSlug: ref.projectSlug) ?? Optional(workspaceManager.activeProject) {
                        model.presentedExport = PresentedRunExportSheet(
                            scope: .singleRun(project: project, run: run)
                        )
                    }
                } label: {
                    Label("Export", systemImage: "square.and.arrow.up")
                }
                .buttonStyle(.obsidian(tint: ObsidianPalette.teal, compact: true))
                .help("Export this run as PDF, DOCX, HTML ZIP, Markdown, or JSON")

                Button {
                    if let run = model.loadedRun ?? workspaceManager.run(withID: ref.runID, projectSlug: ref.projectSlug),
                       let project = workspaceManager.project(withSlug: ref.projectSlug) ?? Optional(workspaceManager.activeProject) {
                        RunAuditBundleExporter.presentSavePanelAndExport(
                            project: project,
                            run: run,
                            workspaceManager: workspaceManager
                        ) { result in
                            switch result {
                            case let .success(exported):
                                model.exportedAuditBundleURL = exported.zipURL
                                model.auditBundleStatusMessage = "Audit Bundle ready: \(exported.zipURL.lastPathComponent) (\(exported.assetCount) assets)."
                            case let .failure(err):
                                model.exportedAuditBundleURL = nil
                                model.auditBundleStatusMessage = err.localizedDescription
                            }
                        }
                    }
                } label: {
                    Label("Export Audit Bundle", systemImage: "shippingbox.fill")
                }
                .buttonStyle(.obsidian(tint: ObsidianPalette.emerald, compact: true))
                .help("Export self-contained offline Run Audit Bundle (.zip with index.html, manifest.json SHA-256, trace.json, screenshots & recordings)")

                Button {
                    workspaceManager.revealInFinder(relativePath: "projects/\(ref.projectSlug)/runs/\(ref.runFolderName)")
                } label: {
                    Image(systemName: "folder")
                }
                .buttonStyle(.obsidian(tint: .secondary, compact: true))
                .help("Reveal run folder in macOS Finder")

                Button {
                    onOpenRunReplay(ref)
                } label: {
                    Label("Run Replay", systemImage: "play.rectangle.fill")
                }
                .buttonStyle(.obsidian(tint: ObsidianPalette.amber, prominent: true, compact: true))
                .help("Open synchronized Run Replay player for this run")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(ObsidianPalette.subtleFill)
    }

    private var tabStrip: some View {
        HStack(spacing: 6) {
            ForEach(RunInspectorTab.allCases) { tab in
                let isSelected = (model.selectedTab == tab)
                Button {
                    model.selectedTab = tab
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: tab.symbolName)
                            .font(.system(size: 10))
                        Text(tab.rawValue)
                            .font(.system(size: 10.5, weight: isSelected ? .semibold : .regular))
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(isSelected ? ObsidianPalette.cyan.opacity(0.16) : Color.clear, in: RoundedRectangle(cornerRadius: 7))
                    .overlay(
                        RoundedRectangle(cornerRadius: 7)
                            .strokeBorder(isSelected ? ObsidianPalette.cyan.opacity(0.45) : Color.clear, lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
            }
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(ObsidianPalette.subtleFill)
    }

    private var traceTabView: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                TextField("Filter trace steps (operation, target, status, error)…", text: $model.traceFilterQuery)
                    .textFieldStyle(.plain)
                    .font(.system(size: 11, design: .monospaced))
                if !model.traceFilterQuery.isEmpty {
                    Button {
                        model.traceFilterQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Color.black.opacity(0.25))

            Divider().overlay(ObsidianPalette.hairline)

            if model.filteredTraceSteps.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "doc.plaintext")
                        .font(.title2)
                        .foregroundStyle(ObsidianPalette.cyan.opacity(0.65))
                    Text(model.traceSteps.isEmpty ? "No Trace Steps Recorded" : "No Matching Trace Steps")
                        .font(.caption.weight(.semibold))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(model.filteredTraceSteps) { step in
                            let expanded = model.expandedStepIDs.contains(step.id)
                            let isErr = step.status.lowercased() == "blocked" || step.status.lowercased() == "failed"
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 8) {
                                    Text(step.operation)
                                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                                        .foregroundStyle(ObsidianPalette.cyan)
                                    Text(step.status.uppercased())
                                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                                        .foregroundStyle(isErr ? ObsidianPalette.crimson : ObsidianPalette.emerald)
                                    if let connRaw = step.executionContext?.connectionID,
                                       let tgtRaw = step.executionContext?.targetID {
                                        let connName = ConnectionID.parse(connRaw)?.displayName ?? connRaw
                                        let tgtName = TargetID.parse(tgtRaw)?.displayName ?? tgtRaw
                                        Text("\(connName) → \(tgtName)")
                                            .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                                            .lineLimit(1)
                                            .foregroundStyle(ObsidianPalette.teal)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(ObsidianPalette.teal.opacity(0.14), in: Capsule())
                                    }
                                    Spacer()
                                    if let ms = step.durationMs {
                                        Text(String(format: "%.1f ms", ms))
                                            .font(.system(size: 9.5, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                    }
                                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                                        .font(.system(size: 9))
                                        .foregroundStyle(.secondary)
                                }
                                Text(step.targetSummary)
                                    .font(.caption2)
                                    .foregroundStyle(.primary.opacity(0.88))
                                    .lineLimit(expanded ? 5 : 1)

                                if expanded {
                                    if let args = step.sanitizedArguments, !args.isEmpty {
                                        Text("ARGUMENTS (sanitized):\n\(args)")
                                            .font(.system(size: 10, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                            .textSelection(.enabled)
                                            .padding(6)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .background(Color.black.opacity(0.32), in: RoundedRectangle(cornerRadius: 6))
                                    }
                                    if let resp = step.responseSummary, !resp.isEmpty {
                                        Text("RESPONSE:\n\(resp)")
                                            .font(.system(size: 10, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                            .textSelection(.enabled)
                                            .padding(6)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .background(Color.black.opacity(0.32), in: RoundedRectangle(cornerRadius: 6))
                                    }
                                    if let err = step.errorMessage, !err.isEmpty {
                                        Text("ERROR: \(err)")
                                            .font(.system(size: 10, design: .monospaced))
                                            .foregroundStyle(ObsidianPalette.crimson)
                                            .textSelection(.enabled)
                                    }
                                }
                            }
                            .padding(9)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                            .background(ObsidianPalette.subtleFill, in: RoundedRectangle(cornerRadius: 8))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8)
                                    .strokeBorder((isErr ? ObsidianPalette.crimson : ObsidianPalette.cyan).opacity(0.22), lineWidth: 1)
                            )
                            .onTapGesture {
                                withAnimation(.easeInOut(duration: 0.14)) {
                                    model.toggleStep(step.id)
                                }
                            }
                        }
                    }
                    .padding(10)
                }
            }
        }
    }

    private var terminalLogsTabView: some View {
        HSplitView {
            Group {
                if model.terminalEntries.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "terminal")
                            .font(.title2)
                            .foregroundStyle(ObsidianPalette.teal.opacity(0.75))
                        Text("No Saved Terminal Logs")
                            .font(.caption.weight(.semibold))
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 6) {
                            ForEach(model.terminalEntries) { entry in
                                let selected = (model.selectedTerminalPath == entry.relativePath)
                                HStack {
                                    Image(systemName: "doc.plaintext")
                                        .font(.caption2)
                                        .foregroundStyle(ObsidianPalette.teal)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(entry.name)
                                            .font(.caption2.weight(.semibold))
                                            .lineLimit(1)
                                        Text(ByteCountFormatter.string(fromByteCount: Int64(entry.sizeBytes), countStyle: .file))
                                            .font(.system(size: 9, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                }
                                .padding(8)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                                .background(selected ? ObsidianPalette.teal.opacity(0.18) : ObsidianPalette.subtleFill, in: RoundedRectangle(cornerRadius: 7))
                                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(selected ? ObsidianPalette.teal.opacity(0.45) : ObsidianPalette.hairline, lineWidth: 1))
                                .onTapGesture {
                                    model.selectTerminalEntry(entry.relativePath, using: workspaceManager)
                                }
                                .obsidianContextMenu(controller: .shared, title: entry.name) {
                                    [
                                        .action(id: "insTerm.preview.\(entry.relativePath)", title: "Open in Artifact Preview", symbol: "eye", tint: ObsidianPalette.cyan) {
                                            onOpenArtifactPreview(entry.relativePath, entry.name)
                                        },
                                        .action(id: "insTerm.finder.\(entry.relativePath)", title: "Reveal in Finder", symbol: "folder") {
                                            workspaceManager.revealInFinder(relativePath: entry.relativePath)
                                        },
                                        .action(id: "insTerm.copy.\(entry.relativePath)", title: "Copy Path", symbol: "doc.on.doc") {
                                            workspaceManager.copyPathToClipboard(relativePath: entry.relativePath, fullPath: true)
                                        }
                                    ]
                                }
                            }
                        }
                        .padding(8)
                    }
                }
            }
            .frame(minWidth: 185, idealWidth: 215)

            ScrollView {
                Text(model.selectedTerminalText.isEmpty ? "Select a terminal log on the left to inspect stdout/stderr." : model.selectedTerminalText)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.primary.opacity(0.92))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
            }
            .frame(minWidth: 260)
            .background(Color.black.opacity(0.32))
        }
    }

    private func artifactsTabView(runRef: DesktopRunReference) -> some View {
        Group {
            if model.artifactAndScreenshotEntries.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "doc.on.doc")
                        .font(.title2)
                        .foregroundStyle(ObsidianPalette.cyan.opacity(0.7))
                    Text("No Run Artifacts or Screenshots")
                        .font(.caption.weight(.semibold))
                    Text("Double-click any saved file in a run to inspect it inside Artifact Preview.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(model.artifactAndScreenshotEntries) { entry in
                            let selected = (model.selectedArtifactPath == entry.relativePath)
                            HStack(spacing: 8) {
                                Image(systemName: entry.relativePath.contains("/screenshots/") ? "photo.fill" : "doc.text.fill")
                                    .foregroundStyle(entry.relativePath.contains("/screenshots/") ? ObsidianPalette.amber : ObsidianPalette.teal)
                                    .font(.caption)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(entry.name)
                                        .font(.caption.weight(.semibold))
                                        .lineLimit(1)
                                    Text("\(entry.relativePath.contains("/screenshots/") ? "screenshots/" : "artifacts/") · \(ByteCountFormatter.string(fromByteCount: Int64(entry.sizeBytes), countStyle: .file))")
                                        .font(.system(size: 9, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text("Double-click to Preview")
                                    .font(.system(size: 9, design: .monospaced))
                                    .foregroundStyle(.secondary.opacity(0.75))
                            }
                            .padding(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                            .background(selected ? ObsidianPalette.cyan.opacity(0.14) : ObsidianPalette.subtleFill, in: RoundedRectangle(cornerRadius: 8))
                            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(selected ? ObsidianPalette.cyan.opacity(0.45) : ObsidianPalette.hairline, lineWidth: 1))
                            .onTapGesture(count: 2) {
                                model.selectedArtifactPath = entry.relativePath
                                onOpenArtifactPreview(entry.relativePath, entry.name)
                            }
                            .onTapGesture {
                                model.selectedArtifactPath = entry.relativePath
                            }
                            .obsidianContextMenu(controller: .shared, title: entry.name) {
                                [
                                    .action(id: "insArt.preview.\(entry.relativePath)", title: "Open in Artifact Preview", symbol: "eye", tint: ObsidianPalette.cyan) {
                                        onOpenArtifactPreview(entry.relativePath, entry.name)
                                    },
                                    .action(id: "insArt.open.\(entry.relativePath)", title: "Open in Default App", symbol: "arrow.up.forward.app") {
                                        workspaceManager.openManagedEntryInDefaultApp(relativePath: entry.relativePath)
                                    },
                                    .action(id: "insArt.finder.\(entry.relativePath)", title: "Reveal in Finder", symbol: "folder") {
                                        workspaceManager.revealInFinder(relativePath: entry.relativePath)
                                    },
                                    .action(id: "insArt.copy.\(entry.relativePath)", title: "Copy Path", symbol: "doc.on.doc") {
                                        workspaceManager.copyPathToClipboard(relativePath: entry.relativePath, fullPath: true)
                                    }
                                ]
                            }
                        }
                    }
                    .padding(10)
                }
            }
        }
    }

    @ViewBuilder
    private func inspectorRunBriefCard(run: ShermanRun, ref: DesktopRunReference) -> some View {
        if model.isEditingNotes {
            RunNotesEditorCardView(
                titleDraft: $model.notesTitleDraft,
                goalDraft: $model.notesGoalDraft,
                promptDraft: $model.notesPromptDraft,
                resultDraft: $model.notesResultDraft,
                outcomeDraft: $model.notesOutcomeDraft,
                highlightsDraft: $model.notesHighlightsDraft,
                onSave: { model.saveNotes(using: workspaceManager) },
                onCancel: { model.isEditingNotes = false }
            )
        } else {
            RunBriefReadOnlyCardView(
                run: run,
                isPromptExpanded: $model.isPromptExpanded,
                onEditNotes: { model.beginEditingNotes(for: run) }
            )
        }
    }

    private var runChooserView: some View {
        let allRuns = workspaceManager.allProjectRuns()
        return VStack(spacing: 10) {
            if allRuns.isEmpty {
                Text("No saved runs found yet. Start or complete a run in Projects & Files.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("Open Projects & Files", action: onOpenProjectsAndFiles)
                    .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, prominent: true, compact: true))
            } else {
                Text("Choose a saved run to open in Run Inspector:")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.top, 12)

                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(allRuns, id: \.run.id) { item in
                            let ref = DesktopRunReference(
                                projectID: item.project.id,
                                projectSlug: item.project.slug,
                                projectName: item.project.name,
                                runID: item.run.id,
                                runFolderName: item.run.folderName,
                                runTitle: item.run.title
                            )
                            Button {
                                model.load(runRef: ref, using: workspaceManager)
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(item.run.title)
                                            .font(.caption.weight(.semibold))
                                        Text("\(item.project.name) · \(item.run.stepCount) steps · \(item.run.folderName)")
                                            .font(.system(size: 9.5, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Image(systemName: "doc.text.magnifyingglass")
                                        .foregroundStyle(ObsidianPalette.cyan)
                                }
                                .padding(9)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                                .background(ObsidianPalette.subtleFill, in: RoundedRectangle(cornerRadius: 8))
                                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(ObsidianPalette.hairline, lineWidth: 1))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.bottom, 12)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
