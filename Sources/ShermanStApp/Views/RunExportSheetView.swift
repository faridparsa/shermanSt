import AppKit
import ShermanStCore
import SwiftUI
import UniformTypeIdentifiers

struct PresentedRunExportSheet: Identifiable {
    let id = UUID()
    let scope: RunExportScope
}

@MainActor
final class RunExportSheetModel: ObservableObject {
    @Published var format: RunExportFormat = .pdf
    @Published var options = RunExportOptions()
    @Published var isExporting: Bool = false
    @Published var lastResult: RunExportResult?
    @Published var errorMessage: String?

    init(isProjectScope: Bool) {
        self.options.includeSharedFiles = isProjectScope
    }

    func performExport(scope: RunExportScope, workspaceManager: ProjectWorkspaceManager) {
        let ext = format.fileExtension(options: options)
        let panel = NSSavePanel()
        panel.title = scope.headerTitle
        panel.nameFieldStringValue = "\(scope.suggestedFilenameBase).\(ext)"
        panel.allowedContentTypes = [format.contentType(options: options)]
        panel.canCreateDirectories = true

        guard panel.runModal() == .OK, let destinationURL = panel.url else {
            return
        }

        isExporting = true
        errorMessage = nil
        lastResult = nil

        let rootURL = workspaceManager.workspaceRootURL
        let selectedFormat = format
        let selectedOptions = options
        let store = workspaceManager.store

        Task {
            do {
                let result = try await Task.detached(priority: .userInitiated) {
                    try ProjectRunExportService.export(
                        scope: scope,
                        format: selectedFormat,
                        options: selectedOptions,
                        workspaceRootURL: rootURL,
                        store: store,
                        destinationURL: destinationURL
                    )
                }.value
                isExporting = false
                lastResult = result
                workspaceManager.activityLog.record(
                    transport: .localUI,
                    operation: "project.export",
                    targetSummary: destinationURL.lastPathComponent,
                    outcome: .succeeded,
                    detail: "Exported \(result.exportedRunCount) run(s) as \(selectedFormat.displayName) (\(result.byteCount) bytes)."
                )
            } catch {
                isExporting = false
                errorMessage = error.localizedDescription
            }
        }
    }
}

struct RunExportSheetView: View {
    let scope: RunExportScope
    @ObservedObject var workspaceManager: ProjectWorkspaceManager
    let onDismiss: () -> Void

    @StateObject private var model: RunExportSheetModel

    init(
        scope: RunExportScope,
        workspaceManager: ProjectWorkspaceManager,
        onDismiss: @escaping () -> Void
    ) {
        self.scope = scope
        self.workspaceManager = workspaceManager
        self.onDismiss = onDismiss
        _model = StateObject(wrappedValue: RunExportSheetModel(isProjectScope: scope.isProjectScope))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "square.and.arrow.up.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(ObsidianPalette.cyan)
                VStack(alignment: .leading, spacing: 2) {
                    Text("// MULTI-FORMAT EXPORT")
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundStyle(ObsidianPalette.cyan)
                    Text(scope.headerTitle)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                }
                Spacer()
                Button {
                    onDismiss()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }

            ObsidianGroupCard(title: "Export Format", tint: ObsidianPalette.cyan) {
                VStack(spacing: 7) {
                    ForEach(RunExportFormat.allCases) { item in
                        let selected = (model.format == item)
                        Button {
                            model.format = item
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: item.symbolName)
                                    .font(.system(size: 14))
                                    .foregroundStyle(selected ? ObsidianPalette.cyan : .secondary)
                                    .frame(width: 24)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.displayName)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.primary)
                                    Text(item.subtitle)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                }
                                Spacer()
                                Text(".\(item.fileExtension(options: model.options))")
                                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                                    .foregroundStyle(selected ? ObsidianPalette.cyan : .secondary)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3)
                                    .background(ObsidianPalette.hoverFill, in: Capsule())
                            }
                            .padding(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                            .background(selected ? ObsidianPalette.cyan.opacity(0.14) : ObsidianPalette.subtleFill, in: RoundedRectangle(cornerRadius: 8))
                            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(selected ? ObsidianPalette.cyan.opacity(0.55) : ObsidianPalette.hairline, lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            ObsidianGroupCard(title: "Included Evidence & Files", tint: ObsidianPalette.teal) {
                VStack(alignment: .leading, spacing: 8) {
                    Toggle("Include Screenshots", isOn: $model.options.includeScreenshots)
                        .toggleStyle(.obsidian(tint: ObsidianPalette.teal))
                    Toggle("Include Run Artifacts", isOn: $model.options.includeArtifacts)
                        .toggleStyle(.obsidian(tint: ObsidianPalette.teal))
                    Toggle("Include Terminal Logs", isOn: $model.options.includeTerminalLogs)
                        .toggleStyle(.obsidian(tint: ObsidianPalette.teal))
                    Toggle("Include Step-by-Step Trace", isOn: $model.options.includeTrace)
                        .toggleStyle(.obsidian(tint: ObsidianPalette.teal))
                    if scope.isProjectScope {
                        Divider().overlay(ObsidianPalette.hairline)
                        Toggle("Include Project shared/ Files", isOn: $model.options.includeSharedFiles)
                            .toggleStyle(.obsidian(tint: ObsidianPalette.emerald))
                    }
                }
                .font(.caption)
            }

            if let errorMessage = model.errorMessage {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(ObsidianPalette.crimson)
                    Text(errorMessage)
                        .font(.caption2)
                        .foregroundStyle(ObsidianPalette.crimson)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(ObsidianPalette.crimson.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
            }

            if let result = model.lastResult {
                HStack(spacing: 10) {
                    Image(systemName: "checkmark.seal.fill")
                        .foregroundStyle(ObsidianPalette.emerald)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Exported \(result.outputURL.lastPathComponent)")
                            .font(.caption.weight(.semibold))
                        Text("\(ByteCountFormatter.string(fromByteCount: Int64(result.byteCount), countStyle: .file)) · \(result.exportedRunCount) run(s) · \(result.copiedAssetCount) asset(s)")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Reveal in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([result.outputURL])
                    }
                    .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, compact: true))
                    Button("Open Export") {
                        NSWorkspace.shared.open(result.outputURL)
                    }
                    .buttonStyle(.obsidian(tint: ObsidianPalette.emerald, prominent: true, compact: true))
                }
                .padding(10)
                .background(ObsidianPalette.emerald.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(ObsidianPalette.emerald.opacity(0.35), lineWidth: 1))
            }

            HStack {
                if model.isExporting {
                    ProgressView()
                        .controlSize(.small)
                    Text("Generating export…")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Close") {
                    onDismiss()
                }
                .buttonStyle(.obsidian())
                Button {
                    model.performExport(scope: scope, workspaceManager: workspaceManager)
                } label: {
                    Label("Export .\(model.format.fileExtension(options: model.options))…", systemImage: "square.and.arrow.up")
                }
                .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, prominent: true))
                .disabled(model.isExporting)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(minWidth: 480, maxWidth: .infinity, minHeight: 420, maxHeight: .infinity)
        .background(ObsidianPalette.canvas)
        .preferredColorScheme(ShermanStThemeStore.shared.preferredColorScheme)
    }
}

// MARK: - Shared Obsidian Run Outcome & Brief/Result Views

enum RunOutcomeBadgeStyle {
    static func resolve(for run: ShermanRun) -> (label: String, color: Color) {
        if let outcome = run.outcome {
            switch outcome {
            case .succeeded: return ("SUCCEEDED", ObsidianPalette.emerald)
            case .partial: return ("PARTIAL", ObsidianPalette.amber)
            case .failed: return ("FAILED", ObsidianPalette.crimson)
            case .blocked: return ("BLOCKED", ObsidianPalette.crimson)
            }
        }
        switch run.status {
        case .active: return ("ACTIVE", ObsidianPalette.cyan)
        case .completed: return ("COMPLETED", ObsidianPalette.emerald)
        case .paused: return ("PAUSED", ObsidianPalette.amber)
        case .failed: return ("FAILED", ObsidianPalette.crimson)
        }
    }
}

struct RunBriefReadOnlyCardView: View {
    let run: ShermanRun
    @Binding var isPromptExpanded: Bool
    let onEditNotes: () -> Void

    var body: some View {
        let badge = RunOutcomeBadgeStyle.resolve(for: run)
        let hasPrompt = !(run.prompt?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let hasGoal = !(run.goalSummary?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let hasResult = !(run.resultSummary?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let highlights = run.resultHighlights ?? []

        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(badge.label)
                    .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(badge.color)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(badge.color.opacity(0.16), in: Capsule())
                    .overlay(Capsule().strokeBorder(badge.color.opacity(0.42), lineWidth: 1))

                if let goal = run.goalSummary, hasGoal {
                    Text(goal)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                } else {
                    Text(run.title)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer()

                Button {
                    onEditNotes()
                } label: {
                    Label("Edit Notes", systemImage: "square.and.pencil")
                        .font(.system(size: 10))
                }
                .buttonStyle(.obsidian(compact: true))
                .help("Edit prompt brief, goal, outcome, and result summary")
            }

            if let prompt = run.prompt, hasPrompt {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text("// PROMPT BRIEF")
                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                            .foregroundStyle(ObsidianPalette.cyan)
                        Spacer()
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(prompt, forType: .string)
                        } label: {
                            Label("Copy", systemImage: "doc.on.doc")
                                .font(.system(size: 9.5))
                        }
                        .buttonStyle(.obsidian(compact: true))

                        if prompt.count > 160 {
                            Button(isPromptExpanded ? "Collapse" : "Expand") {
                                isPromptExpanded.toggle()
                            }
                            .buttonStyle(.obsidian(compact: true))
                        }
                    }

                    Text(prompt)
                        .font(.caption2)
                        .foregroundStyle(.primary.opacity(0.92))
                        .lineLimit(isPromptExpanded ? nil : 3)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(8)
                .background(Color.black.opacity(0.24), in: RoundedRectangle(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(ObsidianPalette.cyan.opacity(0.18), lineWidth: 1))
            }

            if let result = run.resultSummary, hasResult {
                VStack(alignment: .leading, spacing: 4) {
                    Text("// RESULT SUMMARY")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundStyle(badge.color)
                    Text(result)
                        .font(.caption2)
                        .foregroundStyle(.primary.opacity(0.94))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    if !highlights.isEmpty {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(Array(highlights.enumerated()), id: \.offset) { _, bullet in
                                Text("• \(bullet)")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.top, 2)
                    }
                }
                .padding(8)
                .background(badge.color.opacity(0.08), in: RoundedRectangle(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(badge.color.opacity(0.28), lineWidth: 1))
            } else if !hasPrompt {
                Text("No AI prompt brief or final summary recorded yet. AI clients call run.start / run.complete automatically, or click Edit Notes to annotate.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(10)
        .background(ObsidianPalette.subtleFill)
    }
}

struct RunNotesEditorCardView: View {
    @Binding var titleDraft: String
    @Binding var goalDraft: String
    @Binding var promptDraft: String
    @Binding var resultDraft: String
    @Binding var outcomeDraft: ShermanRunOutcome?
    @Binding var highlightsDraft: String
    let onSave: () -> Void
    let onCancel: () -> Void

    private static let outcomeChoices: [String] = ["none", "succeeded", "partial", "failed", "blocked"]

    private var outcomeSelectionBinding: Binding<String> {
        Binding(
            get: { outcomeDraft?.rawValue ?? "none" },
            set: { newVal in
                outcomeDraft = (newVal == "none") ? nil : ShermanRunOutcome(rawValue: newVal)
            }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("// EDIT RUN BRIEF & RESULT")
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(ObsidianPalette.amber)
                Spacer()
                Button("Cancel", action: onCancel)
                    .buttonStyle(.obsidian(compact: true))
                Button("Save Notes", action: onSave)
                    .buttonStyle(.obsidian(tint: ObsidianPalette.emerald, prominent: true, compact: true))
            }

            HStack(spacing: 8) {
                TextField("Run Title", text: $titleDraft)
                    .textFieldStyle(.obsidian(monospaced: false, compact: true))
                    .font(.caption)
                TextField("1-line Goal Summary", text: $goalDraft)
                    .textFieldStyle(.obsidian(monospaced: false, compact: true))
                    .font(.caption)
            }

            Text("Outcome")
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .foregroundStyle(.secondary)
            ObsidianSegmentedControl(
                options: Self.outcomeChoices,
                selection: outcomeSelectionBinding,
                label: { $0 == "none" ? "Auto" : $0.uppercased() },
                tint: ObsidianPalette.cyan,
                wrap: true
            )

            Text("Prompt / Task Brief")
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .foregroundStyle(.secondary)
            TextEditor(text: $promptDraft)
                .font(.caption2)
                .frame(height: 54)
                .scrollContentBackground(.hidden)
                .padding(5)
                .background(ObsidianPalette.terminalBg, in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(ObsidianPalette.cyan.opacity(0.24), lineWidth: 1))

            Text("Result Summary & Highlights (one highlight per line below)")
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .foregroundStyle(.secondary)
            HStack(spacing: 8) {
                TextEditor(text: $resultDraft)
                    .font(.caption2)
                    .frame(height: 54)
                    .scrollContentBackground(.hidden)
                    .padding(5)
                    .background(ObsidianPalette.terminalBg, in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(ObsidianPalette.emerald.opacity(0.24), lineWidth: 1))
                TextEditor(text: $highlightsDraft)
                    .font(.caption2)
                    .frame(height: 54)
                    .scrollContentBackground(.hidden)
                    .padding(5)
                    .background(ObsidianPalette.terminalBg, in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(ObsidianPalette.teal.opacity(0.24), lineWidth: 1))
            }
        }
        .padding(10)
        .background(ObsidianPalette.amber.opacity(0.06))
    }
}

