import AppKit
import ShermanStCore
import SwiftUI
import UniformTypeIdentifiers

enum ProjectsModuleTab: String, CaseIterable, Identifiable {
    case runsAndTrace = "Runs & Trace"
    case screenshots = "Screenshots"
    case sharedAndArtifacts = "Shared & Artifacts"
    case terminalLogs = "Terminal Logs"

    var id: String { rawValue }

    var symbolName: String {
        switch self {
        case .runsAndTrace: return "point.topleft.down.curvedto.point.bottomright.up"
        case .screenshots: return "photo.on.rectangle.angled"
        case .sharedAndArtifacts: return "folder.badge.plus"
        case .terminalLogs: return "doc.text.magnifyingglass"
        }
    }

    var persistenceKey: String {
        switch self {
        case .runsAndTrace: return "projects.splitFraction.runsAndTrace"
        case .screenshots: return "projects.splitFraction.screenshots"
        case .sharedAndArtifacts: return "projects.splitFraction.sharedAndArtifacts"
        case .terminalLogs: return "projects.splitFraction.terminalLogs"
        }
    }

    var helpDescription: String {
        switch self {
        case .runsAndTrace: return "Browse timestamped runs and sanitized trace.json execution steps"
        case .screenshots: return "View and manage auto-captured or manual screen snapshots"
        case .sharedAndArtifacts: return "Manage project shared/ files (VirtioFS) and run artifacts"
        case .terminalLogs: return "Inspect archived terminal.run stdout and stderr transcripts"
        }
    }
}

@MainActor
final class ProjectsAndFilesViewModel: ObservableObject {
    @Published var selectedTab: ProjectsModuleTab = .runsAndTrace
    @Published var isShowingNewProjectComposer: Bool = false
    @Published var newProjectName: String = ""
    @Published var newProjectDescription: String = ""

    @Published var isShowingRenameProjectBar: Bool = false
    @Published var renameProjectID: String?
    @Published var renameProjectDraft: String = ""

    @Published var isShowingNewFileComposer: Bool = false
    @Published var newFileNameDraft: String = "notes.md"
    @Published var newFileTargetFolder: ManagedTargetFolder = .shared
    @Published var newFileContentDraft: String = ""

    @Published var renamingEntryPath: String?
    @Published var renameEntryDraft: String = ""

    @Published var renamingRunID: String?
    @Published var renameRunDraft: String = ""

    @Published var isShowingPullFromSSHBar: Bool = false
    @Published var pullRemotePathDraft: String = ""
    @Published var isPullingFromSSH: Bool = false
    @Published var pullFromSSHFeedback: String?

    @Published var selectedEntryPath: String?
    @Published var previewImage: NSImage?
    @Published var previewText: String?
    @Published var isEditableTextEntry: Bool = false
    @Published var isEditingInline: Bool = false
    @Published var editorTextDraft: String = ""
    @Published var isEditorDirty: Bool = false
    @Published var inlineSaveFeedback: String?
    @Published var isDropTargeted: Bool = false

    @Published var isRunSelectionMode: Bool = false
    @Published var selectedRunIDsForExport: Set<String> = []
    @Published var isPromptExpanded: Bool = false
    @Published var editingNotesRunID: String?
    @Published var notesTitleDraft: String = ""
    @Published var notesPromptDraft: String = ""
    @Published var notesGoalDraft: String = ""
    @Published var notesResultDraft: String = ""
    @Published var notesOutcomeDraft: ShermanRunOutcome? = nil
    @Published var notesHighlightsDraft: String = ""
    @Published var presentedExport: PresentedRunExportSheet?
    @Published var auditBundleStatusMessage: String?
    @Published var exportedAuditBundleURL: URL?
    @Published var splitFractions: [ProjectsModuleTab: Double] = {
        var map: [ProjectsModuleTab: Double] = [:]
        for tab in ProjectsModuleTab.allCases {
            let stored = UserDefaults.standard.double(forKey: tab.persistenceKey)
            map[tab] = (stored >= 0.18 && stored <= 0.72) ? stored : 0.36
        }
        return map
    }()

    func splitFraction(for tab: ProjectsModuleTab) -> Double {
        splitFractions[tab] ?? 0.36
    }

    func setSplitFraction(_ fraction: Double, for tab: ProjectsModuleTab) {
        let clamped = min(max(0.18, fraction), 0.72)
        splitFractions[tab] = clamped
        UserDefaults.standard.set(clamped, forKey: tab.persistenceKey)
    }

    func beginEditingNotes(for run: ShermanRun) {
        editingNotesRunID = run.id
        notesTitleDraft = run.title
        notesPromptDraft = run.prompt ?? ""
        notesGoalDraft = run.goalSummary ?? ""
        notesResultDraft = run.resultSummary ?? ""
        notesOutcomeDraft = run.outcome
        notesHighlightsDraft = (run.resultHighlights ?? []).joined(separator: "\n")
    }

    func saveNotes(for runID: String, manager: ProjectWorkspaceManager) {
        let highlights = notesHighlightsDraft
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        _ = manager.updateRunNotes(
            runID: runID,
            title: notesTitleDraft,
            prompt: notesPromptDraft,
            goalSummary: notesGoalDraft,
            resultSummary: notesResultDraft,
            outcome: notesOutcomeDraft,
            resultHighlights: highlights
        )
        editingNotesRunID = nil
    }

    func toggleRunSelection(_ runID: String) {
        if selectedRunIDsForExport.contains(runID) {
            selectedRunIDsForExport.remove(runID)
        } else {
            selectedRunIDsForExport.insert(runID)
        }
    }

    private static let editableExtensions: Set<String> = [
        "txt", "md", "markdown", "json", "csv", "log", "yaml", "yml", "toml", "xml", "swift", "py", "sh", "zsh", "js", "ts"
    ]

    func clearPreview() {
        selectedEntryPath = nil
        previewImage = nil
        previewText = nil
        isEditableTextEntry = false
        isEditingInline = false
        editorTextDraft = ""
        isEditorDirty = false
        inlineSaveFeedback = nil
    }

    func inspectEntry(relativePath: String, manager: ProjectWorkspaceManager) {
        selectedEntryPath = relativePath
        previewImage = nil
        previewText = nil
        isEditableTextEntry = false
        isEditingInline = false
        editorTextDraft = ""
        isEditorDirty = false
        inlineSaveFeedback = nil

        guard let data = manager.readManagedEntryData(relativePath: relativePath, maxBytes: 4 * 1_048_576) else {
            previewText = "Unable to read preview (file may exceed 4 MiB or be unavailable)."
            return
        }
        let lower = relativePath.lowercased()
        if lower.hasSuffix(".png") || lower.hasSuffix(".jpg") || lower.hasSuffix(".jpeg"),
           let img = NSImage(data: data) {
            previewImage = img
            return
        }
        if let text = String(data: data, encoding: .utf8) {
            previewText = text
            editorTextDraft = text
            let ext = (relativePath as NSString).pathExtension.lowercased()
            isEditableTextEntry = Self.editableExtensions.contains(ext) || ext.isEmpty
        } else {
            previewText = "Binary file (\(ByteCountFormatter.string(fromByteCount: Int64(data.count), countStyle: .file)))"
        }
    }

    func beginInlineEdit(relativePath: String, manager: ProjectWorkspaceManager) {
        if selectedEntryPath != relativePath {
            inspectEntry(relativePath: relativePath, manager: manager)
        }
        if isEditableTextEntry {
            editorTextDraft = previewText ?? ""
            isEditorDirty = false
            isEditingInline = true
        }
    }

    func saveInlineEdits(manager: ProjectWorkspaceManager) {
        guard let path = selectedEntryPath, isEditingInline else { return }
        if manager.saveEditedTextEntry(relativePath: path, text: editorTextDraft) {
            previewText = editorTextDraft
            isEditorDirty = false
            inlineSaveFeedback = "Saved"
        }
    }

    func revertInlineEdits() {
        editorTextDraft = previewText ?? ""
        isEditorDirty = false
        inlineSaveFeedback = "Reverted"
    }
}

/// Spatial module & Inspector tab `// PROJECTS & FILES` (/ )
/// providing prominent Workspace Root selection, instant search, full Project & Artifact CRUD,
/// inline quick editing (⌘S), full-box clickable rows, and comprehensive context menus.
struct ProjectsAndFilesModuleView: View {
    @ObservedObject var workspaceManager: ProjectWorkspaceManager
    @ObservedObject var themeStore: ShermanStThemeStore
    let selectedMode: ExecutionTargetMode
    #if arch(arm64)
    var agentVMManager: AgentVMManager? = nil
    #endif
    var sshConnectionManager: SSHGuestConnectionManager? = nil
    var onSelectRunForWorkspace: ((ShermanRun) -> Void)? = nil
    var onOpenRunReviewPair: ((ShermanProject, ShermanRun) -> Void)? = nil
    var onOpenRunReplay: ((ShermanProject, ShermanRun) -> Void)? = nil
    var onOpenRunInspector: ((ShermanProject, ShermanRun) -> Void)? = nil
    var onOpenArtifactPreview: ((String, String) -> Void)? = nil

    @StateObject private var model = ProjectsAndFilesViewModel()

    var body: some View {
        VStack(spacing: 0) {
            workspaceLocationBanner
            Divider().overlay(ObsidianPalette.cyan.opacity(0.18))

            topControlHeader
            Divider().overlay(ObsidianPalette.cyan.opacity(0.16))

            quickSearchAndAutoRunBar
            Divider().overlay(ObsidianPalette.cyan.opacity(0.14))

            if !workspaceManager.rootVolumeInfo.isMounted {
                unmountedBanner
                Divider().overlay(ObsidianPalette.crimson.opacity(0.3))
            }

            if model.isShowingNewProjectComposer {
                newProjectComposerBar
                Divider().overlay(ObsidianPalette.cyan.opacity(0.18))
            }

            if model.isShowingRenameProjectBar {
                renameProjectBar
                Divider().overlay(ObsidianPalette.cyan.opacity(0.18))
            }

            if model.isShowingNewFileComposer {
                newFileComposerBar
                Divider().overlay(ObsidianPalette.teal.opacity(0.24))
            }

            if model.isShowingPullFromSSHBar, let sshConnectionManager, sshConnectionManager.isConnected {
                pullFromSSHBar(sshConnectionManager: sshConnectionManager)
                Divider().overlay(ObsidianPalette.emerald.opacity(0.24))
            }

            if let renamingPath = model.renamingEntryPath {
                renameEntryBar(relativePath: renamingPath)
                Divider().overlay(ObsidianPalette.amber.opacity(0.24))
            }

            if let renamingRunID = model.renamingRunID {
                renameRunBar(runID: renamingRunID)
                Divider().overlay(ObsidianPalette.cyan.opacity(0.24))
            }

            if let status = workspaceManager.statusMessage, !status.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "info.circle")
                        .font(.caption)
                        .foregroundStyle(ObsidianPalette.amber)
                    Text(status)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(ObsidianPalette.amber.opacity(0.08))
            }

            tabPickerBar
            Divider().overlay(ObsidianPalette.hairline)

            tabBodyContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onDrop(of: [UTType.fileURL], isTargeted: $model.isDropTargeted) { providers in
            handleDrop(providers: providers)
        }
        .onChange(of: model.presentedExport?.id) { _, _ in
            if let item = model.presentedExport {
                ObsidianFloatingWindowRegistry.shared.present(
                    id: "projects-run-export",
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
                ObsidianFloatingWindowRegistry.shared.close(id: "projects-run-export")
            }
        }
    }

    // MARK: - Prominent Workspace Root Bar

    private var workspaceLocationBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: workspaceManager.rootVolumeInfo.isExternalVolume ? "externaldrive.fill.badge.checkmark" : "folder.fill")
                .font(.caption)
                .foregroundStyle(workspaceManager.rootVolumeInfo.isExternalVolume ? ObsidianPalette.teal : ObsidianPalette.emerald)

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text("WORKSPACE ROOT")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundStyle(.secondary)
                    Text("\(workspaceManager.rootVolumeInfo.volumeName) · \(workspaceManager.rootVolumeInfo.formattedAvailableSpace) free")
                        .font(.system(size: 9, weight: .semibold, design: .monospaced))
                        .foregroundStyle(ObsidianPalette.teal)
                }
                Text(workspaceManager.rootVolumeInfo.path)
                    .font(.system(size: 10, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }

            Spacer(minLength: 6)

            Button {
                workspaceManager.chooseWorkspaceRootDirectory()
                model.clearPreview()
            } label: {
                Label("Change Workspace Location…", systemImage: "folder.badge.gearshape")
                    .font(.caption2.weight(.semibold))
            }
            .buttonStyle(.obsidian(tint: ObsidianPalette.teal, prominent: true, compact: true))
            .help("Choose the folder or external volume where all Sherman St projects, screenshots, logs, and artifacts are stored")

            Button {
                if workspaceManager.rootVolumeInfo.isMounted {
                    NSWorkspace.shared.open(workspaceManager.workspaceRootURL)
                }
            } label: {
                Image(systemName: "arrow.up.forward.app")
                    .font(.caption2)
            }
            .buttonStyle(.obsidian(compact: true))
            .disabled(!workspaceManager.rootVolumeInfo.isMounted)
            .help("Open unified Workspace Root folder in macOS Finder")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(ObsidianPalette.teal.opacity(0.06))
    }

    // MARK: - Top Project & Run Header

    private var topControlHeader: some View {
        VStack(alignment: .leading, spacing: 7) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 7) {
                    ObsidianDropdownMenuButton(
                        title: workspaceManager.activeProject.name,
                        symbol: "folder.fill",
                        tint: ObsidianPalette.cyan,
                        compact: true,
                        menuTitle: "Projects",
                        minWidth: 240
                    ) {
                        var items: [ObsidianContextMenuItem] = []
                        for proj in workspaceManager.filteredProjects {
                            items.append(.action(
                                id: "proj.select.\(proj.id)",
                                title: proj.name,
                                symbol: "folder",
                                isChecked: proj.id == workspaceManager.activeProject.id
                            ) {
                                workspaceManager.selectProject(id: proj.id)
                                model.clearPreview()
                            })
                        }
                        items.append(.divider(id: "proj.div1"))
                        items.append(.action(id: "proj.new", title: "New Project…", symbol: "plus", tint: ObsidianPalette.emerald) {
                            model.isShowingNewProjectComposer = true
                        })
                        items.append(.action(id: "proj.rename", title: "Rename '\(workspaceManager.activeProject.name)'…", symbol: "pencil") {
                            model.renameProjectID = workspaceManager.activeProject.id
                            model.renameProjectDraft = workspaceManager.activeProject.name
                            model.isShowingRenameProjectBar = true
                        })
                        items.append(.action(id: "proj.dup", title: "Duplicate '\(workspaceManager.activeProject.name)'", symbol: "plus.square.on.square") {
                            _ = workspaceManager.duplicateProject(id: workspaceManager.activeProject.id)
                            model.clearPreview()
                        })
                        items.append(.action(id: "proj.export", title: "Export Entire Project…", symbol: "square.and.arrow.up", tint: ObsidianPalette.cyan) {
                            model.presentedExport = PresentedRunExportSheet(
                                scope: .entireProject(
                                    project: workspaceManager.activeProject,
                                    runs: workspaceManager.runsForActiveProject
                                )
                            )
                        })
                        items.append(.action(id: "proj.reveal", title: "Reveal Project in Finder", symbol: "folder") {
                            workspaceManager.revealInFinder(relativePath: "projects/\(workspaceManager.activeProject.slug)")
                        })
                        #if arch(arm64)
                        if let agentVMManager, !agentVMManager.vms.isEmpty {
                            items.append(.divider(id: "proj.divPin"))
                            items.append(.section(id: "proj.secPin", title: "Pinned VM"))
                            items.append(.action(
                                id: "proj.pin.none",
                                title: "None (Global Selected VM)",
                                isChecked: workspaceManager.activeProject.pinnedVMID == nil
                            ) {
                                workspaceManager.setPinnedVM(projectID: workspaceManager.activeProject.id, vmID: nil)
                            })
                            for vm in agentVMManager.vms {
                                items.append(.action(
                                    id: "proj.pin.\(vm.id)",
                                    title: "\(vm.name) (\(vm.osFamily.shortName))",
                                    symbol: vm.osFamily.sfSymbol,
                                    isChecked: workspaceManager.activeProject.pinnedVMID == vm.id
                                ) {
                                    workspaceManager.setPinnedVM(projectID: workspaceManager.activeProject.id, vmID: vm.id)
                                    agentVMManager.handleActiveProjectChanged()
                                })
                            }
                        }
                        #endif
                        if let sshConnectionManager, !sshConnectionManager.profiles.isEmpty {
                            items.append(.divider(id: "proj.divSSHPinned"))
                            items.append(.section(id: "proj.secSSHPinned", title: "Pinned Remote SSH Target"))
                            items.append(.action(
                                id: "proj.ssh.none",
                                title: "None (Global Selected Target)",
                                isChecked: workspaceManager.activeProject.pinnedTargetID == nil
                            ) {
                                workspaceManager.setPinnedTarget(projectID: workspaceManager.activeProject.id, targetID: nil)
                            })
                            for profile in sshConnectionManager.profiles {
                                items.append(.action(
                                    id: "proj.ssh.\(profile.id)",
                                    title: "\(profile.alias) (\(profile.userAtHost))",
                                    symbol: "network",
                                    isChecked: workspaceManager.activeProject.pinnedTargetID == profile.id
                                ) {
                                    workspaceManager.setPinnedTarget(projectID: workspaceManager.activeProject.id, targetID: profile.id)
                                    Task { await sshConnectionManager.selectProfile(id: profile.id) }
                                })
                            }
                        }
                        if workspaceManager.canTrashProject(workspaceManager.activeProject) {
                            items.append(.divider(id: "proj.divTrash"))
                            items.append(.action(id: "proj.trash", title: "Move Project to Trash", symbol: "trash", isDestructive: true) {
                                workspaceManager.moveProjectToTrash(id: workspaceManager.activeProject.id)
                                model.clearPreview()
                            })
                        }
                        return items
                    }
                    .help("Switch active project or rename, duplicate, reveal, or trash projects")
                    .obsidianContextMenu(controller: .shared, title: workspaceManager.activeProject.name) {
                        projectMenuItems(for: workspaceManager.activeProject)
                    }

                    #if arch(arm64)
                    if let agentVMManager,
                       let pinnedID = workspaceManager.activeProject.pinnedVMID,
                       let pinnedVM = agentVMManager.vms.first(where: { $0.id == pinnedID }) {
                        HStack(spacing: 4) {
                            Image(systemName: "pin.fill")
                                .font(.system(size: 8))
                                .foregroundStyle(ObsidianPalette.amber)
                            Image(systemName: pinnedVM.osFamily.sfSymbol)
                                .font(.system(size: 9))
                                .foregroundStyle(ObsidianPalette.cyan)
                            Text(pinnedVM.name)
                                .font(.system(size: 9, weight: .semibold, design: .monospaced))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(ObsidianPalette.amber.opacity(0.10), in: Capsule())
                        .overlay(Capsule().strokeBorder(ObsidianPalette.amber.opacity(0.32), lineWidth: 1))
                        .help("This project automatically selects VM '\(pinnedVM.name)' (\(pinnedVM.osVersionLabel)).")
                    }
                    #endif

                    if let sshConnectionManager,
                       let pinnedSSHID = workspaceManager.activeProject.pinnedTargetID,
                       let pinnedProfile = sshConnectionManager.profiles.first(where: { $0.id == pinnedSSHID }) {
                        HStack(spacing: 4) {
                            Image(systemName: "pin.fill")
                                .font(.system(size: 8))
                                .foregroundStyle(ObsidianPalette.emerald)
                            Image(systemName: "network")
                                .font(.system(size: 9))
                                .foregroundStyle(ObsidianPalette.emerald)
                            Text(pinnedProfile.alias)
                                .font(.system(size: 9, weight: .semibold, design: .monospaced))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(ObsidianPalette.emerald.opacity(0.10), in: Capsule())
                        .overlay(Capsule().strokeBorder(ObsidianPalette.emerald.opacity(0.32), lineWidth: 1))
                        .help("This project automatically pins Remote SSH target '\(pinnedProfile.alias)' (\(pinnedProfile.userAtHost)).")
                    }

                    ObsidianActionButton(title: "New Project", symbol: "plus", tint: ObsidianPalette.cyan, compact: true) {
                        withAnimation(.easeInOut(duration: 0.15)) {
                            model.isShowingNewProjectComposer.toggle()
                        }
                    }
                    .help("Create a new Sherman St project directory")

                    ObsidianActionButton(title: "New Run", symbol: "play.circle.fill", tint: ObsidianPalette.emerald, filled: true, compact: true) {
                        _ = workspaceManager.startNewRun(mode: selectedMode)
                        model.clearPreview()
                    }
                    .help("Close any active run and start a fresh timestamped run folder")

                    if workspaceManager.activeRun != nil {
                        ObsidianActionButton(title: "Complete Run", symbol: "checkmark.circle", tint: ObsidianPalette.cyan, compact: true) {
                            workspaceManager.completeActiveRun()
                        }
                        .help("Mark the current active run as completed and record final summary")
                    }

                    ObsidianActionButton(title: "Export Project…", symbol: "square.and.arrow.up", tint: ObsidianPalette.cyan, compact: true) {
                        model.presentedExport = PresentedRunExportSheet(
                            scope: .entireProject(
                                project: workspaceManager.activeProject,
                                runs: workspaceManager.runsForActiveProject
                            )
                        )
                    }
                    .help("Export all runs and shared/ files in this project as PDF, DOCX, HTML ZIP, Markdown, or JSON")

                    if let sshConnectionManager, sshConnectionManager.isConnected {
                        ObsidianActionButton(
                            title: "Pull from \(sshConnectionManager.selectedProfile?.alias ?? "SSH")",
                            symbol: "arrow.down.doc.fill",
                            tint: ObsidianPalette.emerald,
                            compact: true
                        ) {
                            withAnimation(.easeInOut(duration: 0.15)) {
                                model.isShowingPullFromSSHBar.toggle()
                                model.pullFromSSHFeedback = nil
                            }
                        }
                        .help("Pull a file from the connected Remote SSH pinned root directly into this project's shared/ folder")
                    }

                    ObsidianActionButton(title: "Finder", symbol: "arrow.up.forward.app", tint: ObsidianPalette.teal, compact: true) {
                        workspaceManager.revealInFinder(relativePath: "projects/\(workspaceManager.activeProject.slug)")
                    }
                    .help("Reveal the active project folder in macOS Finder")
                }
            }

            if workspaceManager.filteredProjects.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(workspaceManager.filteredProjects) { project in
                            let isSelected = (project.id == workspaceManager.activeProject.id)
                            Button {
                                workspaceManager.selectProject(id: project.id)
                                model.clearPreview()
                            } label: {
                                HStack(spacing: 4) {
                                    Circle()
                                        .fill(isSelected ? ObsidianPalette.emerald : Color.secondary.opacity(0.45))
                                        .frame(width: 5, height: 5)
                                    Text(project.name)
                                        .font(.system(size: 10, weight: isSelected ? .bold : .medium, design: .monospaced))
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .contentShape(Rectangle())
                                .background(isSelected ? ObsidianPalette.cyan.opacity(0.14) : ObsidianPalette.subtleFill, in: Capsule())
                                .overlay(Capsule().strokeBorder(isSelected ? ObsidianPalette.cyan.opacity(0.42) : ObsidianPalette.hairline, lineWidth: 1))
                            }
                            .buttonStyle(.plain)
                            .help("Switch to project '\(project.name)' (right-click for Rename / Duplicate / Trash)")
                            .obsidianContextMenu(controller: .shared, title: project.name) {
                                projectMenuItems(for: project)
                            }
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(ObsidianPalette.subtleFill)
    }

    private var quickSearchAndAutoRunBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.caption2)
                    .foregroundStyle(ObsidianPalette.cyan)
                TextField("Search projects, runs, screenshots, files…", text: $workspaceManager.searchQuery)
                    .textFieldStyle(.plain)
                    .font(.system(size: 11, design: .monospaced))
                if !workspaceManager.searchQuery.isEmpty {
                    Button {
                        workspaceManager.searchQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .help("Clear search filter (Esc)")
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(Color.black.opacity(0.28), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(ObsidianPalette.cyan.opacity(0.22), lineWidth: 1))
            .help("Filter projects, runs, screenshots, shared files, and terminal logs live")

            Toggle(
                "Auto-start new Run per GUI session",
                isOn: $workspaceManager.autoStartNewRunPerSession
            )
            .toggleStyle(.obsidian(tint: ObsidianPalette.emerald))
            .font(.caption2)
            .fixedSize()
            .help("When enabled, each newly started supervised AI task session automatically closes the previous run and opens a fresh Run folder")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(ObsidianPalette.subtleFill)
    }

    private func projectMenuItems(for project: ShermanProject) -> [ObsidianContextMenuItem] {
        var items: [ObsidianContextMenuItem] = [
            .action(id: "pctx.switch.\(project.id)", title: "Switch Active Project", symbol: "folder.fill", tint: ObsidianPalette.cyan) {
                workspaceManager.selectProject(id: project.id)
                model.clearPreview()
            },
            .action(id: "pctx.newRun.\(project.id)", title: "New Run", symbol: "play.circle.fill", tint: ObsidianPalette.emerald) {
                workspaceManager.selectProject(id: project.id)
                _ = workspaceManager.startNewRun(mode: selectedMode)
                model.clearPreview()
            },
            .action(id: "pctx.rename.\(project.id)", title: "Rename Project…", symbol: "pencil") {
                model.renameProjectID = project.id
                model.renameProjectDraft = project.name
                model.isShowingRenameProjectBar = true
            },
            .action(id: "pctx.dup.\(project.id)", title: "Duplicate Project", symbol: "plus.square.on.square") {
                _ = workspaceManager.duplicateProject(id: project.id)
                model.clearPreview()
            },
            .action(id: "pctx.finder.\(project.id)", title: "Reveal in Finder", symbol: "folder") {
                workspaceManager.revealInFinder(relativePath: "projects/\(project.slug)")
            }
        ]
        if workspaceManager.canTrashProject(project) {
            items.append(.divider(id: "pctx.div.\(project.id)"))
            items.append(.action(id: "pctx.trash.\(project.id)", title: "Move to Trash", symbol: "trash", isDestructive: true) {
                workspaceManager.moveProjectToTrash(id: project.id)
                model.clearPreview()
            })
        }
        return items
    }

    private var unmountedBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.octagon.fill")
                .foregroundStyle(ObsidianPalette.crimson)
            Text("Workspace drive '\(workspaceManager.rootVolumeInfo.volumeName)' is unmounted. Connect the drive or choose another Workspace Root.")
                .font(.caption2.weight(.medium))
            Spacer()
            Button("Choose Root…") {
                workspaceManager.chooseWorkspaceRootDirectory()
            }
            .buttonStyle(.obsidian(tint: ObsidianPalette.crimson, prominent: true, compact: true))
            .help("Select a mounted drive or directory for Sherman St Workspace")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(ObsidianPalette.crimson.opacity(0.14))
    }

    private var newProjectComposerBar: some View {
        HStack(spacing: 8) {
            TextField("Project name (e.g. Q4 Research)", text: $model.newProjectName)
                .textFieldStyle(.obsidian(monospaced: false, compact: true))
                .font(.caption)
            TextField("Optional description", text: $model.newProjectDescription)
                .textFieldStyle(.obsidian(monospaced: false, compact: true))
                .font(.caption)
            Button("Create") {
                let name = model.newProjectName.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { return }
                _ = workspaceManager.createProject(name: name, description: model.newProjectDescription)
                model.newProjectName = ""
                model.newProjectDescription = ""
                model.isShowingNewProjectComposer = false
                model.clearPreview()
            }
            .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, prominent: true, compact: true))
            .disabled(model.newProjectName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            .help("Create project folder and set it active")

            Button("Cancel") {
                model.isShowingNewProjectComposer = false
            }
            .buttonStyle(.obsidian(compact: true))
            .help("Cancel project creation")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(ObsidianPalette.cyan.opacity(0.06))
    }

    private func renameRunBar(runID: String) -> some View {
        HStack(spacing: 8) {
            Text("RENAME RUN:")
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundStyle(ObsidianPalette.cyan)
            TextField("Run title", text: $model.renameRunDraft)
                .textFieldStyle(.obsidian(monospaced: false, compact: true))
                .font(.caption)
            Button("Save") {
                let clean = model.renameRunDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                if !clean.isEmpty {
                    _ = workspaceManager.renameRun(id: runID, newTitle: clean)
                }
                model.renamingRunID = nil
            }
            .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, prominent: true, compact: true))
            .disabled(model.renameRunDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Cancel") {
                model.renamingRunID = nil
            }
            .buttonStyle(.obsidian(compact: true))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(ObsidianPalette.cyan.opacity(0.07))
    }

    private var renameProjectBar: some View {
        HStack(spacing: 8) {
            Text("RENAME PROJECT:")
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundStyle(ObsidianPalette.cyan)
            TextField("Project display name", text: $model.renameProjectDraft)
                .textFieldStyle(.obsidian(monospaced: false, compact: true))
                .font(.caption)
            Button("Save") {
                if let id = model.renameProjectID {
                    workspaceManager.renameProject(id: id, newName: model.renameProjectDraft)
                }
                model.isShowingRenameProjectBar = false
            }
            .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, prominent: true, compact: true))
            .help("Update project display name in project.json")

            Button("Cancel") {
                model.isShowingRenameProjectBar = false
            }
            .buttonStyle(.obsidian(compact: true))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(ObsidianPalette.cyan.opacity(0.06))
    }

    private func pullFromSSHBar(sshConnectionManager: SSHGuestConnectionManager) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "arrow.down.doc.fill")
                    .font(.caption)
                    .foregroundStyle(ObsidianPalette.emerald)
                Text("Pull from \(sshConnectionManager.selectedProfile?.alias ?? "Remote SSH") pinned root:")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                TextField("e.g. output.log or data/results.csv", text: $model.pullRemotePathDraft)
                    .textFieldStyle(.plain)
                    .font(.system(size: 11.5, design: .monospaced))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(ObsidianPalette.terminalBg, in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(ObsidianPalette.hairlineStrong, lineWidth: 1))
                Button(model.isPullingFromSSH ? "Pulling…" : "Pull to shared/") {
                    let remotePath = model.pullRemotePathDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !remotePath.isEmpty else { return }
                    let baseName = URL(fileURLWithPath: remotePath).lastPathComponent
                    let destDir = workspaceManager.workspaceRootURL
                        .appendingPathComponent("projects/\(workspaceManager.activeProject.slug)/shared", isDirectory: true)
                    let destURL = destDir.appendingPathComponent(baseName, isDirectory: false)
                    model.isPullingFromSSH = true
                    model.pullFromSSHFeedback = nil
                    Task {
                        do {
                            try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
                            let bytes = try await sshConnectionManager.pullFileFromUI(
                                targetRelativePath: remotePath,
                                destinationURL: destURL
                            )
                            await MainActor.run {
                                model.isPullingFromSSH = false
                                model.pullFromSSHFeedback = "Pulled \(baseName) (\(bytes) bytes, SHA-256 verified) into shared/."
                                model.pullRemotePathDraft = ""
                                workspaceManager.refreshActiveListings()
                            }
                        } catch {
                            await MainActor.run {
                                model.isPullingFromSSH = false
                                model.pullFromSSHFeedback = error.localizedDescription
                            }
                        }
                    }
                }
                .buttonStyle(.obsidian(tint: ObsidianPalette.emerald, prominent: true, compact: true))
                .disabled(model.isPullingFromSSH || model.pullRemotePathDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                Button("Cancel") {
                    model.isShowingPullFromSSHBar = false
                    model.pullFromSSHFeedback = nil
                }
                .buttonStyle(.obsidian(compact: true))
            }
            if let feedback = model.pullFromSSHFeedback, !feedback.isEmpty {
                Text(feedback)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(ObsidianPalette.emerald.opacity(0.06))
    }

    private var newFileComposerBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                ObsidianSegmentedControl(
                    options: ManagedTargetFolder.allCases,
                    selection: $model.newFileTargetFolder,
                    label: { $0.rawValue },
                    tint: ObsidianPalette.teal
                )
                .help("Choose whether to create the new file in project shared/ or active run artifacts/")

                TextField("Filename (e.g. prompt.md, config.json)", text: $model.newFileNameDraft)
                    .textFieldStyle(.obsidian(accent: ObsidianPalette.teal, compact: true))
                    .font(.caption.monospaced())

                Button("Create & Edit") {
                    let name = model.newFileNameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !name.isEmpty else { return }
                    if let rel = workspaceManager.createTextArtifact(
                        filename: name,
                        content: model.newFileContentDraft,
                        targetFolder: model.newFileTargetFolder,
                        mode: selectedMode
                    ) {
                        model.isShowingNewFileComposer = false
                        model.newFileContentDraft = ""
                        model.beginInlineEdit(relativePath: rel, manager: workspaceManager)
                    }
                }
                .buttonStyle(.obsidian(tint: ObsidianPalette.teal, prominent: true, compact: true))
                .help("Atomically create this file and open it in the inline quick editor")

                Button("Cancel") {
                    model.isShowingNewFileComposer = false
                }
                .buttonStyle(.obsidian(compact: true))
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(ObsidianPalette.teal.opacity(0.08))
    }

    private func renameEntryBar(relativePath: String) -> some View {
        HStack(spacing: 8) {
            Text("RENAME FILE:")
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundStyle(ObsidianPalette.amber)
            TextField("New filename", text: $model.renameEntryDraft)
                .textFieldStyle(.obsidian(accent: ObsidianPalette.amber, compact: true))
                .font(.caption.monospaced())
            Button("Apply") {
                if let updated = workspaceManager.renameManagedEntry(relativePath: relativePath, newName: model.renameEntryDraft) {
                    if model.selectedEntryPath == relativePath {
                        model.inspectEntry(relativePath: updated, manager: workspaceManager)
                    }
                }
                model.renamingEntryPath = nil
            }
            .buttonStyle(.obsidian(tint: ObsidianPalette.amber, prominent: true, compact: true))

            Button("Cancel") {
                model.renamingEntryPath = nil
            }
            .buttonStyle(.obsidian(compact: true))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(ObsidianPalette.amber.opacity(0.08))
    }

    private var tabPickerBar: some View {
        HStack(spacing: 6) {
            ForEach(ProjectsModuleTab.allCases) { tab in
                let isSelected = (model.selectedTab == tab)
                Button {
                    model.selectedTab = tab
                    model.clearPreview()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: tab.symbolName)
                            .font(.system(size: 10))
                        Text(tab.rawValue)
                            .font(.system(size: 10, weight: isSelected ? .bold : .medium, design: .monospaced))
                    }
                    .foregroundStyle(isSelected ? ObsidianPalette.cyan : .secondary)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .contentShape(Rectangle())
                    .background(isSelected ? ObsidianPalette.cyan.opacity(0.14) : Color.clear, in: Capsule())
                    .overlay(Capsule().strokeBorder(isSelected ? ObsidianPalette.cyan.opacity(0.42) : Color.clear, lineWidth: 1))
                }
                .buttonStyle(.plain)
                .help(tab.helpDescription)
            }
            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    // MARK: - Tab Contents

    @ViewBuilder
    private var tabBodyContent: some View {
        switch model.selectedTab {
        case .runsAndTrace:
            runsAndTraceView
        case .screenshots:
            screenshotsView
        case .sharedAndArtifacts:
            sharedAndArtifactsView
        case .terminalLogs:
            terminalLogsView
        }
    }

    private var runsAndTraceView: some View {
        let runs = workspaceManager.filteredRuns
        let targetRun = workspaceManager.selectedRun ?? workspaceManager.activeRun
        return ObsidianPersistentHSplitView(
            tab: .runsAndTrace,
            viewModel: model,
            minLeadingWidth: 210,
            minTrailingWidth: 260
        ) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 6) {
                    Text("// RUNS (\(runs.count))")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    if model.isRunSelectionMode && !model.selectedRunIDsForExport.isEmpty {
                        let chosen = runs.filter { model.selectedRunIDsForExport.contains($0.id) }
                        ObsidianActionButton(title: "Export (\(chosen.count))", tint: ObsidianPalette.emerald, filled: true, compact: true) {
                            model.presentedExport = PresentedRunExportSheet(
                                scope: .selectedRuns(project: workspaceManager.activeProject, runs: chosen)
                            )
                        }
                        .help("Export selected runs")
                    }
                    ObsidianActionButton(title: model.isRunSelectionMode ? "Done" : "Select", tint: ObsidianPalette.cyan, compact: true) {
                        model.isRunSelectionMode.toggle()
                        if !model.isRunSelectionMode {
                            model.selectedRunIDsForExport.removeAll()
                        }
                    }
                    .help("Toggle multi-run selection mode for batch export")
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)

                Divider().overlay(ObsidianPalette.hairline)

                if runs.isEmpty {
                    emptyHint(icon: "clock.arrow.circlepath", title: "No Matching Runs", detail: "Runs are created automatically on MCP actions or by clicking New Run.")
                } else {
                    ScrollView {
                        LazyVStack(spacing: 6) {
                            ForEach(runs) { run in
                                let isSelected = workspaceManager.selectedRun?.id == run.id
                                let isChecked = model.selectedRunIDsForExport.contains(run.id)
                                let outcomeBadge = runOutcomeBadge(for: run)
                                let summaryLine = (run.resultSummary?.isEmpty == false ? run.resultSummary : nil)
                                    ?? (run.goalSummary?.isEmpty == false ? run.goalSummary : nil)
                                    ?? "\(run.stepCount) steps · \(run.artifactCount) outputs"
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 5) {
                                        if model.isRunSelectionMode {
                                            Image(systemName: isChecked ? "checkmark.square.fill" : "square")
                                                .font(.caption)
                                                .foregroundStyle(isChecked ? ObsidianPalette.emerald : .secondary)
                                        } else {
                                            Circle()
                                                .fill(outcomeBadge.color)
                                                .frame(width: 6, height: 6)
                                        }
                                        Text(run.title)
                                            .font(.caption.weight(.semibold))
                                            .lineLimit(1)
                                        Spacer()
                                        Text(outcomeBadge.label)
                                            .font(.system(size: 8, weight: .bold, design: .monospaced))
                                            .lineLimit(1)
                                            .fixedSize(horizontal: true, vertical: false)
                                            .foregroundStyle(outcomeBadge.color)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1.5)
                                            .background(outcomeBadge.color.opacity(0.14), in: Capsule())
                                    }
                                    Text(summaryLine)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                    HStack(spacing: 8) {
                                        Text(run.mode.displayName)
                                            .foregroundStyle(ObsidianPalette.cyan)
                                        Text("\(run.stepCount) steps")
                                        Text("\(run.artifactCount) outputs")
                                        Spacer()
                                        Text(run.folderName)
                                            .lineLimit(1)
                                    }
                                    .font(.system(size: 8.5, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                }
                                .padding(8)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                                .background((model.isRunSelectionMode && isChecked ? ObsidianPalette.emerald.opacity(0.14) : (isSelected ? ObsidianPalette.cyan.opacity(0.14) : ObsidianPalette.subtleFill)), in: RoundedRectangle(cornerRadius: 8))
                                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder((model.isRunSelectionMode && isChecked ? ObsidianPalette.emerald.opacity(0.55) : (isSelected ? ObsidianPalette.cyan.opacity(0.45) : ObsidianPalette.hairline)), lineWidth: 1))
                                .onTapGesture(count: 2) {
                                    workspaceManager.selectRun(id: run.id)
                                    if let onOpenRunReviewPair {
                                        onOpenRunReviewPair(workspaceManager.activeProject, run)
                                    } else {
                                        onSelectRunForWorkspace?(run)
                                    }
                                }
                                .onTapGesture {
                                    if model.isRunSelectionMode {
                                        model.toggleRunSelection(run.id)
                                    } else {
                                        workspaceManager.selectRun(id: run.id)
                                    }
                                }
                                .help("Click to inspect run; double-click to open Run Replay + Run Inspector (\(run.stepCount) steps, \(run.artifactCount) outputs)")
                                .obsidianContextMenu(controller: .shared, title: run.title) {
                                    runMenuItems(for: run)
                                }
                            }
                        }
                        .padding(8)
                        .padding(.bottom, 76)
                    }
                }
            }
        } trailing: {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 6) {
                    Text("// RUN DETAILS & TRACE")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    if let auditMsg = model.auditBundleStatusMessage {
                    HStack(spacing: 8) {
                        Image(systemName: "shippingbox.fill")
                            .font(.caption)
                            .foregroundStyle(ObsidianPalette.emerald)
                        Text(auditMsg)
                            .font(.caption)
                            .lineLimit(1)
                        Spacer()
                        if let url = model.exportedAuditBundleURL {
                            ObsidianActionButton(title: "Reveal in Finder", symbol: "folder", tint: ObsidianPalette.emerald, compact: true) {
                                NSWorkspace.shared.activateFileViewerSelecting([url])
                            }
                        }
                        ObsidianActionButton(title: "Dismiss", tint: .secondary, compact: true) {
                            model.auditBundleStatusMessage = nil
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(ObsidianPalette.emerald.opacity(0.10))
                }

                if let run = targetRun {
                        HStack(spacing: 5) {
                            ObsidianActionButton(title: "Edit Notes", symbol: "square.and.pencil", tint: ObsidianPalette.cyan, compact: true) {
                                if model.editingNotesRunID == run.id {
                                    model.editingNotesRunID = nil
                                } else {
                                    model.beginEditingNotes(for: run)
                                }
                            }
                            .help("Edit prompt, goal, result summary, or outcome for this run")

                            ObsidianActionButton(title: "Export", symbol: "square.and.arrow.up", tint: ObsidianPalette.cyan, compact: true) {
                                model.presentedExport = PresentedRunExportSheet(
                                    scope: .singleRun(project: workspaceManager.activeProject, run: run)
                                )
                            }
                            .help("Export this run as PDF, DOCX, HTML ZIP, Markdown, or JSON")

                            ObsidianActionButton(title: "Export Audit Bundle", symbol: "shippingbox.fill", tint: ObsidianPalette.emerald, compact: true) {
                                RunAuditBundleExporter.presentSavePanelAndExport(
                                    project: workspaceManager.activeProject,
                                    run: run,
                                    workspaceManager: workspaceManager
                                ) { result in
                                    switch result {
                                    case let .success(exported):
                                        model.exportedAuditBundleURL = exported.zipURL
                                        model.auditBundleStatusMessage = "Audit Bundle saved: \(exported.zipURL.lastPathComponent) (\(exported.assetCount) assets)"
                                    case let .failure(err):
                                        model.exportedAuditBundleURL = nil
                                        model.auditBundleStatusMessage = err.localizedDescription
                                    }
                                }
                            }
                            .help("Create a standalone offline Run Audit Bundle (.zip with Obsidian HTML report, SVG reticles & SHA-256 manifest)")

                            Button {
                                workspaceManager.openManagedEntryInDefaultApp(relativePath: "projects/\(workspaceManager.activeProject.slug)/runs/\(run.folderName)/trace.json")
                            } label: {
                                Image(systemName: "curlybraces")
                            }
                            .buttonStyle(.obsidian(tint: ObsidianPalette.teal, compact: true))
                            .help("Open trace.json in your default macOS editor")

                            Button {
                                workspaceManager.revealInFinder(relativePath: "projects/\(workspaceManager.activeProject.slug)/runs/\(run.folderName)")
                            } label: {
                                Image(systemName: "folder")
                            }
                            .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, compact: true))
                            .help("Reveal this run's folder (screenshots, artifacts, terminal logs, trace.json) in Finder")
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)

                Divider().overlay(ObsidianPalette.hairline)

                if let auditMsg = model.auditBundleStatusMessage {
                    HStack(spacing: 8) {
                        Image(systemName: "shippingbox.fill")
                            .font(.caption)
                            .foregroundStyle(ObsidianPalette.emerald)
                        Text(auditMsg)
                            .font(.caption)
                            .lineLimit(1)
                        Spacer()
                        if let url = model.exportedAuditBundleURL {
                            ObsidianActionButton(title: "Reveal in Finder", symbol: "folder", tint: ObsidianPalette.emerald, compact: true) {
                                NSWorkspace.shared.activateFileViewerSelecting([url])
                            }
                        }
                        ObsidianActionButton(title: "Dismiss", tint: .secondary, compact: true) {
                            model.auditBundleStatusMessage = nil
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(ObsidianPalette.emerald.opacity(0.10))
                }

                if let run = targetRun {
                    runBriefAndResultCard(for: run)
                    Divider().overlay(ObsidianPalette.hairline)
                }

                if let trace = workspaceManager.selectedRunTrace, !trace.steps.isEmpty {
                    ScrollView {
                        LazyVStack(spacing: 6) {
                            ForEach(trace.steps) { step in
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 6) {
                                        Text(step.operation)
                                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                                            .foregroundStyle(ObsidianPalette.cyan)
                                        Text(step.status.uppercased())
                                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                                            .foregroundStyle(stepStatusColor(step.status))
                                        Spacer()
                                        if let ms = step.durationMs {
                                            Text(String(format: "%.1fms", ms))
                                                .font(.system(size: 9, design: .monospaced))
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    Text(step.targetSummary)
                                        .font(.caption2)
                                        .foregroundStyle(.primary)
                                    if let args = step.sanitizedArguments, !args.isEmpty {
                                        Text(args)
                                            .font(.system(size: 9, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                            .textSelection(.enabled)
                                    }
                                    if let err = step.errorMessage, !err.isEmpty {
                                        Text(err)
                                            .font(.system(size: 9, design: .monospaced))
                                            .foregroundStyle(ObsidianPalette.crimson)
                                    }
                                }
                                .padding(8)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                                .background(Color.black.opacity(0.24), in: RoundedRectangle(cornerRadius: 8))
                                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(ObsidianPalette.hairline, lineWidth: 1))
                            }
                        }
                        .padding(8)
                        .padding(.bottom, 76)
                    }
                } else {
                    emptyHint(icon: "doc.plaintext", title: "No Trace Recorded", detail: "Sanitized MCP steps (with typed text and secrets redacted) appear here as runs execute.")
                }
            }
            .frame(minWidth: 250)
        }
    }

    private var screenshotsView: some View {
        managedEntriesBrowser(
            entries: workspaceManager.filteredEntries(from: workspaceManager.screenshotEntries),
            emptyIcon: "photo.on.rectangle.angled",
            emptyTitle: "No Matching Screenshots",
            emptyDetail: "Screenshots captured via screen.capture or Save Snapshot are stored under screenshots/ for the active run."
        )
    }

    private var sharedAndArtifactsView: some View {
        let combined = workspaceManager.filteredEntries(from: workspaceManager.sharedEntries + workspaceManager.artifactEntries)
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                Label("Shared Inputs (VM: shermanst-project-shared) & Run Artifacts", systemImage: "square.and.arrow.down.on.square")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(ObsidianPalette.teal)
                Spacer()

                Button {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        model.isShowingNewFileComposer.toggle()
                    }
                } label: {
                    Label("New File…", systemImage: "doc.badge.plus")
                        .font(.caption2.weight(.semibold))
                }
                .buttonStyle(.obsidian(compact: true))
                .help("Create a new text, Markdown, or JSON file directly inside shared/ or artifacts/")

                Button {
                    workspaceManager.pickAndImportSharedFile()
                } label: {
                    Label("Import File…", systemImage: "plus.rectangle.on.folder")
                        .font(.caption2.weight(.semibold))
                }
                .buttonStyle(.obsidian(tint: ObsidianPalette.teal, prominent: true, compact: true))
                .help("Import one or more files from your Mac into this project's shared/ folder")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(model.isDropTargeted ? ObsidianPalette.teal.opacity(0.20) : ObsidianPalette.teal.opacity(0.07))

            Divider().overlay(ObsidianPalette.hairline)

            managedEntriesBrowser(
                entries: combined,
                emptyIcon: "tray.and.arrow.down",
                emptyTitle: "Drop Files Here, Create New, or Import",
                emptyDetail: "Files added to shared/ are readable via MCP root_id 'project' and mounted read-write in the Agent VM."
            )
        }
    }

    private var terminalLogsView: some View {
        managedEntriesBrowser(
            entries: workspaceManager.filteredEntries(from: workspaceManager.terminalEntries),
            emptyIcon: "terminal",
            emptyTitle: "No Matching Terminal Logs",
            emptyDetail: "Executed terminal.run commands automatically archive their transcripts in runs/<run>/terminal/."
        )
    }

    private func runMenuItems(for run: ShermanRun) -> [ObsidianContextMenuItem] {
        var items: [ObsidianContextMenuItem] = []
        if onOpenRunReviewPair != nil {
            items.append(.action(id: "run.pair.\(run.id)", title: "Open Run (Replay + Inspector)", symbol: "play.rectangle.on.rectangle", tint: ObsidianPalette.cyan) {
                workspaceManager.selectRun(id: run.id)
                onOpenRunReviewPair?(workspaceManager.activeProject, run)
            })
            items.append(.action(id: "run.replay.\(run.id)", title: "Open in Run Replay", symbol: "play.rectangle.fill", tint: ObsidianPalette.amber) {
                workspaceManager.selectRun(id: run.id)
                onOpenRunReplay?(workspaceManager.activeProject, run)
            })
            items.append(.action(id: "run.inspect.\(run.id)", title: "Open in Run Inspector", symbol: "doc.text.magnifyingglass") {
                workspaceManager.selectRun(id: run.id)
                onOpenRunInspector?(workspaceManager.activeProject, run)
            })
            items.append(.divider(id: "run.divOpen.\(run.id)"))
        } else {
            items.append(.action(id: "run.load.\(run.id)", title: "Load Run in Matrix & Replay", symbol: "play.circle", tint: ObsidianPalette.cyan) {
                workspaceManager.selectRun(id: run.id)
                onSelectRunForWorkspace?(run)
            })
        }
        items.append(.action(id: "run.export.\(run.id)", title: "Export Run…", symbol: "square.and.arrow.up", tint: ObsidianPalette.cyan) {
            model.presentedExport = PresentedRunExportSheet(
                scope: .singleRun(project: workspaceManager.activeProject, run: run)
            )
        })
        items.append(.action(id: "run.notes.\(run.id)", title: "Edit Run Brief / Result…", symbol: "square.and.pencil") {
            workspaceManager.selectRun(id: run.id)
            model.beginEditingNotes(for: run)
        })
        items.append(.action(id: "run.rename.\(run.id)", title: "Rename Run…", symbol: "pencil") {
            model.renamingRunID = run.id
            model.renameRunDraft = run.title
        })
        if run.status == .active && workspaceManager.activeRun?.id == run.id {
            items.append(.action(id: "run.complete.\(run.id)", title: "Complete Run", symbol: "checkmark.circle", tint: ObsidianPalette.emerald) {
                workspaceManager.completeActiveRun()
            })
        }
        items.append(.action(id: "run.json.\(run.id)", title: "Open trace.json", symbol: "curlybraces") {
            model.selectedTab = .runsAndTrace
            workspaceManager.selectRun(id: run.id)
            workspaceManager.openManagedEntryInDefaultApp(relativePath: "projects/\(workspaceManager.activeProject.slug)/runs/\(run.folderName)/trace.json")
        })
        items.append(.action(id: "run.finder.\(run.id)", title: "Reveal Run Folder in Finder", symbol: "folder") {
            workspaceManager.revealInFinder(relativePath: "projects/\(workspaceManager.activeProject.slug)/runs/\(run.folderName)")
        })
        items.append(.action(id: "run.copy.\(run.id)", title: "Copy Run Path", symbol: "doc.on.doc") {
            workspaceManager.copyPathToClipboard(relativePath: "projects/\(workspaceManager.activeProject.slug)/runs/\(run.folderName)")
        })
        items.append(.divider(id: "run.divTrash.\(run.id)"))
        items.append(.action(id: "run.trash.\(run.id)", title: "Move Run to Trash", symbol: "trash", isDestructive: true) {
            workspaceManager.moveRunToTrash(id: run.id)
        })
        return items
    }

    private func managedEntriesBrowser(
        entries: [WorkspaceManagedEntry],
        emptyIcon: String,
        emptyTitle: String,
        emptyDetail: String
    ) -> some View {
        ObsidianPersistentHSplitView(
            tab: model.selectedTab,
            viewModel: model,
            minLeadingWidth: 200,
            minTrailingWidth: 220
        ) {
            Group {
                if entries.isEmpty {
                    emptyHint(icon: emptyIcon, title: emptyTitle, detail: emptyDetail)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 6) {
                            ForEach(entries) { entry in
                                let isSelected = model.selectedEntryPath == entry.relativePath
                                HStack(spacing: 8) {
                                    Image(systemName: entry.kind == .directory ? "folder.fill" : "doc.fill")
                                        .foregroundStyle(entry.kind == .directory ? ObsidianPalette.cyan : .secondary)
                                        .font(.caption)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(entry.name)
                                            .font(.caption.weight(.semibold))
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
                                .background(isSelected ? ObsidianPalette.cyan.opacity(0.14) : ObsidianPalette.subtleFill, in: RoundedRectangle(cornerRadius: 8))
                                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(isSelected ? ObsidianPalette.cyan.opacity(0.45) : ObsidianPalette.hairline, lineWidth: 1))
                                .onTapGesture(count: 2) {
                                    model.inspectEntry(relativePath: entry.relativePath, manager: workspaceManager)
                                    if entry.kind == .file {
                                        onOpenArtifactPreview?(entry.relativePath, entry.name)
                                    }
                                }
                                .onTapGesture {
                                    model.inspectEntry(relativePath: entry.relativePath, manager: workspaceManager)
                                }
                                .help("Click to inspect '\(entry.name)', double-click to open in Artifact Preview, or right-click for actions")
                                .obsidianContextMenu(controller: .shared, title: entry.name) {
                                    entryMenuItems(for: entry)
                                }
                            }
                        }
                        .padding(8)
                        .padding(.bottom, 76)
                    }
                }
            }
        } trailing: {
            previewAndInlineEditorPane
        }
    }

    @ViewBuilder
    private var previewAndInlineEditorPane: some View {
        if let selectedPath = model.selectedEntryPath {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Text((selectedPath as NSString).lastPathComponent)
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .lineLimit(1)
                    if model.isEditorDirty {
                        Circle()
                            .fill(ObsidianPalette.amber)
                            .frame(width: 6, height: 6)
                            .help("Unsaved inline edits (press ⌘S to save)")
                    }
                    if let feedback = model.inlineSaveFeedback {
                        Text(feedback)
                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                            .foregroundStyle(ObsidianPalette.emerald)
                    }
                    Spacer()

                    if model.isEditableTextEntry {
                        if model.isEditingInline {
                            Button("Save (⌘S)") {
                                model.saveInlineEdits(manager: workspaceManager)
                            }
                            .buttonStyle(.obsidian(tint: ObsidianPalette.emerald, prominent: true, compact: true))
                            .keyboardShortcut("s", modifiers: .command)
                            .help("Save inline edits atomically (⌘S)")

                            Button("Revert") {
                                model.revertInlineEdits()
                            }
                            .buttonStyle(.obsidian(compact: true))
                            .help("Discard unsaved inline edits")

                            Button("Done") {
                                model.isEditingInline = false
                            }
                            .buttonStyle(.obsidian(compact: true))
                            .help("Return to read-only preview")
                        } else {
                            Button {
                                model.beginInlineEdit(relativePath: selectedPath, manager: workspaceManager)
                            } label: {
                                Label("Edit", systemImage: "pencil")
                                    .font(.caption2)
                            }
                            .buttonStyle(.obsidian(compact: true))
                            .help("Edit this text/Markdown/JSON file inline inside Sherman St")
                        }
                    }

                    Button {
                        workspaceManager.openManagedEntryInDefaultApp(relativePath: selectedPath)
                    } label: {
                        Label("Open in App", systemImage: "arrow.up.right.square")
                            .font(.caption2)
                    }
                    .buttonStyle(.obsidian(compact: true))
                    .help("Open this file in its default macOS app (e.g., TextEdit, Preview, VS Code)")

                    Button {
                        workspaceManager.revealInFinder(relativePath: selectedPath)
                    } label: {
                        Image(systemName: "arrow.up.forward.app")
                            .font(.caption2)
                    }
                    .controlSize(.mini)
                    .help("Reveal file in macOS Finder")

                    Button(role: .destructive) {
                        workspaceManager.moveManagedEntryToTrash(relativePath: selectedPath)
                        model.clearPreview()
                    } label: {
                        Image(systemName: "trash")
                            .font(.caption2)
                    }
                    .controlSize(.mini)
                    .help("Move file to macOS Trash (recoverable)")
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(ObsidianPalette.subtleFill)

                Divider().overlay(ObsidianPalette.hairline)

                if let img = model.previewImage {
                    ScrollView([.horizontal, .vertical]) {
                        Image(nsImage: img)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .padding(10)
                    }
                    .background(Color.black.opacity(0.35))
                } else if model.isEditingInline {
                    TextEditor(
                        text: Binding(
                            get: { model.editorTextDraft },
                            set: { newVal in
                                model.editorTextDraft = newVal
                                model.isEditorDirty = (newVal != model.previewText)
                                model.inlineSaveFeedback = nil
                            }
                        )
                    )
                    .font(.system(size: 11, design: .monospaced))
                    .scrollContentBackground(.hidden)
                    .padding(8)
                    .background(Color(red: 6 / 255.0, green: 9 / 255.0, blue: 14 / 255.0))
                } else if let text = model.previewText {
                    ScrollView {
                        Text(text)
                            .font(.system(size: 11, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(10)
                            .padding(.bottom, 76)
                    }
                    .background(Color(red: 6 / 255.0, green: 9 / 255.0, blue: 14 / 255.0))
                }
            }
        } else {
            emptyHint(icon: "eye", title: "Select an Entry", detail: "Click anywhere inside an entry row to preview or edit it, or drag files here to import into shared/.")
        }
    }

    private func entryMenuItems(for entry: WorkspaceManagedEntry) -> [ObsidianContextMenuItem] {
        var items: [ObsidianContextMenuItem] = []
        if entry.kind == .file, let onOpenArtifactPreview {
            items.append(.action(id: "ent.art.\(entry.relativePath)", title: "Open in Artifact Preview", symbol: "eye", tint: ObsidianPalette.cyan) {
                onOpenArtifactPreview(entry.relativePath, entry.name)
            })
        }
        items.append(.action(id: "ent.prev.\(entry.relativePath)", title: "Preview", symbol: "doc.text.magnifyingglass") {
            model.inspectEntry(relativePath: entry.relativePath, manager: workspaceManager)
        })
        if entry.kind == .file {
            items.append(.action(id: "ent.edit.\(entry.relativePath)", title: "Edit Inline", symbol: "square.and.pencil", tint: ObsidianPalette.teal) {
                model.beginInlineEdit(relativePath: entry.relativePath, manager: workspaceManager)
            })
            items.append(.action(id: "ent.open.\(entry.relativePath)", title: "Open in Default App", symbol: "arrow.up.forward.app") {
                workspaceManager.openManagedEntryInDefaultApp(relativePath: entry.relativePath)
            })
            items.append(.action(id: "ent.rename.\(entry.relativePath)", title: "Rename…", symbol: "pencil") {
                model.renamingEntryPath = entry.relativePath
                model.renameEntryDraft = entry.name
            })
            items.append(.action(id: "ent.dup.\(entry.relativePath)", title: "Duplicate", symbol: "plus.square.on.square") {
                if let copy = workspaceManager.duplicateManagedEntry(relativePath: entry.relativePath) {
                    model.inspectEntry(relativePath: copy, manager: workspaceManager)
                }
            })
        }
        items.append(.action(id: "ent.copyFull.\(entry.relativePath)", title: "Copy Full Path", symbol: "doc.on.doc") {
            workspaceManager.copyPathToClipboard(relativePath: entry.relativePath, fullPath: true)
        })
        items.append(.action(id: "ent.copyRel.\(entry.relativePath)", title: "Copy Relative Path", symbol: "link") {
            workspaceManager.copyPathToClipboard(relativePath: entry.relativePath, fullPath: false)
        })
        items.append(.action(id: "ent.finder.\(entry.relativePath)", title: "Reveal in Finder", symbol: "folder") {
            workspaceManager.revealInFinder(relativePath: entry.relativePath)
        })
        if entry.kind == .file, let sshConnectionManager, sshConnectionManager.isConnected {
            items.append(.action(id: "ent.pushSSH.\(entry.relativePath)", title: "Send to \(sshConnectionManager.selectedProfile?.alias ?? "Remote SSH")", symbol: "paperplane.fill", tint: ObsidianPalette.emerald) {
                let sourceURL = workspaceManager.workspaceRootURL.appendingPathComponent(entry.relativePath)
                let destName = URL(fileURLWithPath: entry.relativePath).lastPathComponent
                Task {
                    _ = try? await sshConnectionManager.pushFileFromUI(localURL: sourceURL, targetRelativePath: destName)
                }
            })
        }
        items.append(.divider(id: "ent.div.\(entry.relativePath)"))
        items.append(.action(id: "ent.trash.\(entry.relativePath)", title: "Move to Trash", symbol: "trash", isDestructive: true) {
            workspaceManager.moveManagedEntryToTrash(relativePath: entry.relativePath)
            if model.selectedEntryPath == entry.relativePath {
                model.clearPreview()
            }
        })
        return items
    }

    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        var handled = false
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            handled = true
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                guard let data = item as? Data,
                      let url = URL(dataRepresentation: data, relativeTo: nil) else { return }
                Task { @MainActor in
                    _ = workspaceManager.importFileToShared(from: url)
                }
            }
        }
        return handled
    }

    private func emptyHint(icon: String, title: String, detail: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: icon)
                .font(.title2)
                .foregroundStyle(ObsidianPalette.cyan.opacity(0.72))
            Text(title)
                .font(.caption.weight(.semibold))
            Text(detail)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(18)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func runOutcomeBadge(for run: ShermanRun) -> (label: String, color: Color) {
        RunOutcomeBadgeStyle.resolve(for: run)
    }

    @ViewBuilder
    private func runBriefAndResultCard(for run: ShermanRun) -> some View {
        if model.editingNotesRunID == run.id {
            RunNotesEditorCardView(
                titleDraft: $model.notesTitleDraft,
                goalDraft: $model.notesGoalDraft,
                promptDraft: $model.notesPromptDraft,
                resultDraft: $model.notesResultDraft,
                outcomeDraft: $model.notesOutcomeDraft,
                highlightsDraft: $model.notesHighlightsDraft,
                onSave: { model.saveNotes(for: run.id, manager: workspaceManager) },
                onCancel: { model.editingNotesRunID = nil }
            )
        } else {
            RunBriefReadOnlyCardView(
                run: run,
                isPromptExpanded: $model.isPromptExpanded,
                onEditNotes: { model.beginEditingNotes(for: run) }
            )
        }
    }

    private func stepStatusColor(_ raw: String) -> Color {
        switch raw.lowercased() {
        case "succeeded": return ObsidianPalette.emerald
        case "blocked", "failed": return ObsidianPalette.crimson
        case "awaitingapproval", "running": return ObsidianPalette.amber
        default: return ObsidianPalette.cyan
        }
    }
}

@MainActor
private final class PersistentHSplitDragState: ObservableObject {
    @Published var transientWidth: CGFloat? = nil
    @Published var isHovered: Bool = false
    var dragStartWidth: CGFloat? = nil
}

/// Persistent Obsidian horizontal split view saving divider position per tab
/// in `UserDefaults` across tab switches and app restarts.
private struct ObsidianPersistentHSplitView<Leading: View, Trailing: View>: View {
    let tab: ProjectsModuleTab
    @ObservedObject var viewModel: ProjectsAndFilesViewModel
    let minLeadingWidth: CGFloat
    let minTrailingWidth: CGFloat
    @ViewBuilder let leading: () -> Leading
    @ViewBuilder let trailing: () -> Trailing

    @StateObject private var dragState = PersistentHSplitDragState()
    private let dividerWidth: CGFloat = 6

    var body: some View {
        GeometryReader { geo in
            let totalW = max(1, geo.size.width)
            let maxLeading = max(minLeadingWidth, totalW - minTrailingWidth - dividerWidth)
            let persistedWidth = CGFloat(viewModel.splitFraction(for: tab)) * (totalW - dividerWidth)
            let rawLeadingW = dragState.transientWidth ?? persistedWidth
            let leadingW = min(max(minLeadingWidth, rawLeadingW), maxLeading)
            let trailingW = max(0, totalW - leadingW - dividerWidth)

            HStack(spacing: 0) {
                leading()
                    .frame(width: leadingW, height: geo.size.height)
                    .clipped()

                Rectangle()
                    .fill((dragState.isHovered || dragState.transientWidth != nil) ? ObsidianPalette.cyan.opacity(0.45) : ObsidianPalette.hoverFill)
                    .frame(width: 1)
                    .padding(.horizontal, 2.5)
                    .frame(width: dividerWidth, height: geo.size.height)
                    .contentShape(Rectangle())
                    .onHover { hovering in
                        dragState.isHovered = hovering
                        if hovering {
                            NSCursor.resizeLeftRight.set()
                        } else if dragState.transientWidth == nil {
                            NSCursor.arrow.set()
                        }
                    }
                    .highPriorityGesture(
                        DragGesture(minimumDistance: 1, coordinateSpace: .named("obsidianPersistentSplit.\(tab.rawValue)"))
                            .onChanged { value in
                                if dragState.dragStartWidth == nil {
                                    dragState.dragStartWidth = leadingW
                                }
                                let base = dragState.dragStartWidth ?? leadingW
                                dragState.transientWidth = min(max(minLeadingWidth, base + value.translation.width), maxLeading)
                                NSCursor.resizeLeftRight.set()
                            }
                            .onEnded { value in
                                let base = dragState.dragStartWidth ?? leadingW
                                let finalWidth = min(max(minLeadingWidth, base + value.translation.width), maxLeading)
                                let newFraction = Double(finalWidth / max(1, totalW - dividerWidth))
                                viewModel.setSplitFraction(newFraction, for: tab)
                                dragState.dragStartWidth = nil
                                dragState.transientWidth = nil
                                if !dragState.isHovered {
                                    NSCursor.arrow.set()
                                }
                            }
                    )

                trailing()
                    .frame(width: trailingW, height: geo.size.height)
                    .clipped()
            }
            .coordinateSpace(name: "obsidianPersistentSplit.\(tab.rawValue)")
        }
    }
}
