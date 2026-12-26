import AppKit
import Foundation
import ShermanStCore

struct WorkspaceRootVolumeInfo: Equatable, Sendable {
    let path: String
    let volumeName: String
    let isExternalVolume: Bool
    let isMounted: Bool
    let availableBytes: Int64?

    var formattedAvailableSpace: String {
        guard let availableBytes else { return "Unavailable" }
        return ByteCountFormatter.string(fromByteCount: availableBytes, countStyle: .file)
    }

    static func inspect(url: URL) -> WorkspaceRootVolumeInfo {
        let standardized = url.standardizedFileURL
        let path = standardized.path
        let isExternal = path.hasPrefix("/Volumes/")

        let probeURL = existingAncestor(for: standardized)
        let mounted: Bool
        if isExternal {
            let comps = path.split(separator: "/")
            if comps.count >= 2 {
                let mountPoint = "/Volumes/\(comps[1])"
                var isDir: ObjCBool = false
                mounted = FileManager.default.fileExists(atPath: mountPoint, isDirectory: &isDir) && isDir.boolValue
            } else {
                mounted = false
            }
        } else {
            mounted = probeURL != nil
        }

        let values = mounted ? (try? probeURL?.resourceValues(forKeys: [
            .volumeNameKey,
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey
        ])) : nil

        let volName = values?.volumeName ?? (isExternal ? String(path.split(separator: "/").dropFirst().first ?? "External Volume") : "Macintosh HD")
        let avail = values?.volumeAvailableCapacityForImportantUsage ?? values?.volumeAvailableCapacity.map(Int64.init)

        return WorkspaceRootVolumeInfo(
            path: path,
            volumeName: volName,
            isExternalVolume: isExternal,
            isMounted: mounted,
            availableBytes: avail
        )
    }

    private static func existingAncestor(for url: URL) -> URL? {
        var current = url.standardizedFileURL
        while true {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: current.path, isDirectory: &isDir) {
                return current
            }
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path {
                return nil
            }
            current = parent
        }
    }
}

enum ManagedTargetFolder: String, CaseIterable, Identifiable {
    case shared = "shared/"
    case runArtifacts = "artifacts/"

    var id: String { rawValue }
}

/// Host manager for Sherman St Projects, Runs & Descriptor-Pinned Artifacts (, ).
@MainActor
final class ProjectWorkspaceManager: ObservableObject {
    nonisolated static let workspaceRootDefaultsKey = "workspace.rootDirectoryPath"
    nonisolated static let workspaceRootBookmarkKey = "workspace.rootDirectoryBookmark"
    nonisolated static let autoStartNewRunDefaultsKey = "workspace.autoStartNewRunPerSession"
    nonisolated static let workspaceRootDidChangeNotification = Notification.Name("ShermanSt.workspaceRootDidChange")
    nonisolated static let activeProjectDidChangeNotification = Notification.Name("ShermanSt.activeProjectDidChange")

    @Published private(set) var workspaceRootURL: URL
    @Published private(set) var rootVolumeInfo: WorkspaceRootVolumeInfo
    @Published private(set) var projects: [ShermanProject] = []
    @Published private(set) var activeProject: ShermanProject
    @Published private(set) var runsForActiveProject: [ShermanRun] = []
    @Published private(set) var activeRun: ShermanRun?
    @Published private(set) var selectedRun: ShermanRun?
    @Published private(set) var sharedEntries: [WorkspaceManagedEntry] = []
    @Published private(set) var screenshotEntries: [WorkspaceManagedEntry] = []
    @Published private(set) var artifactEntries: [WorkspaceManagedEntry] = []
    @Published private(set) var terminalEntries: [WorkspaceManagedEntry] = []
    @Published private(set) var selectedRunTrace: ProjectTraceRecord?
    @Published var searchQuery: String = ""
    @Published var autoStartNewRunPerSession: Bool {
        didSet {
            defaults.set(autoStartNewRunPerSession, forKey: Self.autoStartNewRunDefaultsKey)
        }
    }
    @Published var statusMessage: String?

    var onRunStarted: ((ShermanRun, ShermanProject) -> Void)?
    var onRunManuallyCompleted: ((ShermanRun, ShermanProject) -> Void)?

    let store: ProjectWorkspaceStore
    private let defaults: UserDefaults
    let activityLog: LocalActivityLog
    private var securityScopedRootURL: URL?

    init(
        rootURL: URL? = nil,
        store: ProjectWorkspaceStore = ProjectWorkspaceStore(),
        defaults: UserDefaults = .standard,
        activityLog: LocalActivityLog = LocalActivityLog()
    ) {
        self.store = store
        self.defaults = defaults
        self.activityLog = activityLog

        let fallbackProject = ShermanProject(
            id: "project-inbox",
            slug: ProjectWorkspaceStore.defaultInboxSlug,
            name: ProjectWorkspaceStore.defaultInboxName,
            description: "Default Sherman St project."
        )
        self.activeProject = fallbackProject
        self.autoStartNewRunPerSession = defaults.bool(forKey: Self.autoStartNewRunDefaultsKey)

        let initialURL = Self.resolveInitialRootURL(override: rootURL, defaults: defaults)
        self.workspaceRootURL = initialURL.url
        self.securityScopedRootURL = initialURL.scopedURL
        self.rootVolumeInfo = WorkspaceRootVolumeInfo.inspect(url: initialURL.url)

        bootstrapAndReload()
    }

    private static func resolveInitialRootURL(
        override: URL?,
        defaults: UserDefaults
    ) -> (url: URL, scopedURL: URL?) {
        if let override {
            return (override.standardizedFileURL, nil)
        }
        if let bookmarkData = defaults.data(forKey: Self.workspaceRootBookmarkKey) {
            var stale = false
            if let resolved = try? URL(
                resolvingBookmarkData: bookmarkData,
                options: [.withSecurityScope],
                relativeTo: nil,
                bookmarkDataIsStale: &stale
            ) {
                if resolved.startAccessingSecurityScopedResource() {
                    return (resolved.standardizedFileURL, resolved)
                }
            }
        }
        if let raw = defaults.string(forKey: Self.workspaceRootDefaultsKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            return (URL(fileURLWithPath: raw, isDirectory: true).standardizedFileURL, nil)
        }
        return (ProjectWorkspaceStore.defaultWorkspaceRootURL.standardizedFileURL, nil)
    }

    var activeProjectRelativePrefix: String {
        "projects/\(activeProject.slug)"
    }

    var activeProjectDirectoryURL: URL {
        workspaceRootURL
            .appendingPathComponent("projects", isDirectory: true)
            .appendingPathComponent(activeProject.slug, isDirectory: true)
    }

    var activeProjectSharedDirectoryURL: URL {
        activeProjectDirectoryURL.appendingPathComponent("shared", isDirectory: true)
    }

    // MARK: - Root Selection

    func chooseWorkspaceRootDirectory() {
        let panel = NSOpenPanel()
        panel.title = "Choose Sherman St Workspace Root"
        panel.message = "Projects, shared input files, screenshots, terminal logs, and traces will be stored here."
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = workspaceRootURL

        guard panel.runModal() == .OK, let picked = panel.url else { return }
        let target = picked.lastPathComponent == "ShermanStWorkspace"
            ? picked
            : picked.appendingPathComponent("ShermanStWorkspace", isDirectory: true)
        setWorkspaceRootURL(target)
    }

    func resetWorkspaceRootToDefault() {
        setWorkspaceRootURL(nil)
    }

    func setWorkspaceRootURL(_ newURL: URL?) {
        securityScopedRootURL?.stopAccessingSecurityScopedResource()
        securityScopedRootURL = nil

        if let newURL {
            let standardized = newURL.standardizedFileURL
            defaults.set(standardized.path, forKey: Self.workspaceRootDefaultsKey)
            if let bookmark = try? standardized.bookmarkData(
                options: [.withSecurityScope],
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            ) {
                defaults.set(bookmark, forKey: Self.workspaceRootBookmarkKey)
            } else {
                defaults.removeObject(forKey: Self.workspaceRootBookmarkKey)
            }
            workspaceRootURL = standardized
        } else {
            defaults.removeObject(forKey: Self.workspaceRootDefaultsKey)
            defaults.removeObject(forKey: Self.workspaceRootBookmarkKey)
            workspaceRootURL = ProjectWorkspaceStore.defaultWorkspaceRootURL.standardizedFileURL
        }

        rootVolumeInfo = WorkspaceRootVolumeInfo.inspect(url: workspaceRootURL)
        activeRun = nil
        selectedRun = nil
        bootstrapAndReload()
        NotificationCenter.default.post(name: Self.workspaceRootDidChangeNotification, object: nil)
    }

    // MARK: - Bootstrap & Refresh

    func bootstrapAndReload() {
        rootVolumeInfo = WorkspaceRootVolumeInfo.inspect(url: workspaceRootURL)
        guard rootVolumeInfo.isMounted else {
            statusMessage = "Workspace volume '\(rootVolumeInfo.volumeName)' is unmounted."
            return
        }
        do {
            let (index, loadedProjects) = try store.bootstrapWorkspace(at: workspaceRootURL)
            store.cleanupStaleTemporaryFiles(in: workspaceRootURL)
            self.projects = loadedProjects
            if let matched = loadedProjects.first(where: { $0.id == index.activeProjectID }) {
                self.activeProject = matched
            } else if let first = loadedProjects.first {
                self.activeProject = first
            }
            reloadRunsAndEntries(preferredRunID: index.activeRunID)
            statusMessage = nil
            NotificationCenter.default.post(name: Self.activeProjectDidChangeNotification, object: activeProject.id)
        } catch {
            statusMessage = "Unable to initialize workspace at \(workspaceRootURL.path): \(error.localizedDescription)"
        }
    }

    func refreshActiveListings() {
        guard rootVolumeInfo.isMounted else { return }
        sharedEntries = (try? store.listDirectory(
            rootURL: workspaceRootURL,
            relativePath: "projects/\(activeProject.slug)/shared"
        )) ?? []

        if let run = selectedRun ?? activeRun {
            let base = "projects/\(activeProject.slug)/runs/\(run.folderName)"
            screenshotEntries = (try? store.listDirectory(rootURL: workspaceRootURL, relativePath: "\(base)/screenshots")) ?? []
            artifactEntries = (try? store.listDirectory(rootURL: workspaceRootURL, relativePath: "\(base)/artifacts")) ?? []
            terminalEntries = (try? store.listDirectory(rootURL: workspaceRootURL, relativePath: "\(base)/terminal")) ?? []
            selectedRunTrace = try? store.readTrace(
                projectSlug: activeProject.slug,
                runFolderName: run.folderName,
                in: workspaceRootURL
            )
        } else {
            screenshotEntries = []
            artifactEntries = []
            terminalEntries = []
            selectedRunTrace = nil
        }
    }

    private func reloadRunsAndEntries(preferredRunID: String?) {
        let loadedRuns = (try? store.listRuns(projectSlug: activeProject.slug, in: workspaceRootURL)) ?? []
        runsForActiveProject = loadedRuns

        if let preferredRunID,
           let matched = loadedRuns.first(where: { $0.id == preferredRunID }) {
            activeRun = matched.status == .active ? matched : nil
            selectedRun = matched
        } else if let live = loadedRuns.first(where: { $0.status == .active }) {
            activeRun = live
            selectedRun = live
        } else {
            activeRun = nil
            selectedRun = loadedRuns.first
        }
        refreshActiveListings()
    }

    // MARK: - Project CRUD

    // MARK: - Per-Connection / Per-Scope Active Project & Run Isolation (P0)

    /// Tracks each MCP connection/scope's own active project & run independently of the GUI window selection.
    private var scopedActiveProjectSlugByKey: [String: String] = [:]
    private var scopedActiveRunByKey: [String: (projectSlug: String, run: ShermanRun)] = [:]

    func project(forSlug slug: String) -> ShermanProject? {
        if let found = projects.first(where: { $0.slug.caseInsensitiveCompare(slug) == .orderedSame }) {
            return found
        }
        if let diskProjects = try? store.listProjects(in: workspaceRootURL) {
            projects = diskProjects
            return diskProjects.first(where: { $0.slug.caseInsensitiveCompare(slug) == .orderedSame })
        }
        return nil
    }

    func scopedActiveProjectSlug(for scopeKey: String) -> String? {
        scopedActiveProjectSlugByKey[scopeKey]
    }

    func scopedActiveRun(for scopeKey: String) -> (projectSlug: String, run: ShermanRun)? {
        scopedActiveRunByKey[scopeKey]
    }

    @discardableResult
    func createProject(name: String, description: String = "", selectGlobally: Bool = true) -> ShermanProject? {
        guard rootVolumeInfo.isMounted else { return nil }
        do {
            let created = try store.createProject(
                name: name,
                description: description,
                in: workspaceRootURL,
                updateGlobalIndex: selectGlobally
            )
            projects = try store.listProjects(in: workspaceRootURL)
            if selectGlobally {
                activeProject = created
                activeRun = nil
                selectedRun = nil
                reloadRunsAndEntries(preferredRunID: nil)
            }
            activityLog.record(
                transport: .localUI,
                operation: "project.create",
                targetSummary: created.slug,
                outcome: .succeeded,
                detail: "Created Sherman St project '\(created.name)'."
            )
            return created
        } catch {
            statusMessage = "Failed to create project: \(error.localizedDescription)"
            return nil
        }
    }

    func selectProject(id: String) {
        guard let target = projects.first(where: { $0.id == id }) else { return }
        activeProject = target
        activeRun = nil
        selectedRun = nil
        _ = try? store.saveWorkspaceIndex(WorkspaceIndex(activeProjectID: target.id, activeRunID: nil), in: workspaceRootURL)
        reloadRunsAndEntries(preferredRunID: nil)
        NotificationCenter.default.post(name: Self.activeProjectDidChangeNotification, object: target.id)
    }

    func setPinnedVM(projectID: String, vmID: String?) {
        guard let target = projects.first(where: { $0.id == projectID }) else { return }
        if let updated = try? store.updateProjectPinnedVM(slug: target.slug, pinnedVMID: vmID, in: workspaceRootURL) {
            projects = (try? store.listProjects(in: workspaceRootURL)) ?? projects
            if activeProject.id == updated.id {
                activeProject = updated
                NotificationCenter.default.post(name: Self.activeProjectDidChangeNotification, object: updated.id)
            }
            activityLog.record(
                transport: .localUI,
                operation: "project.pin_vm",
                targetSummary: updated.slug,
                outcome: .succeeded,
                detail: vmID.map { "Pinned VM \($0) to project '\(updated.name)'." }
                    ?? "Cleared pinned VM from project '\(updated.name)'."
            )
        }
    }

    func setPinnedTarget(projectID: String, targetID: String?) {
        guard let target = projects.first(where: { $0.id == projectID }) else { return }
        if let updated = try? store.updateProjectPinnedTarget(slug: target.slug, pinnedTargetID: targetID, in: workspaceRootURL) {
            projects = (try? store.listProjects(in: workspaceRootURL)) ?? projects
            if activeProject.id == updated.id {
                activeProject = updated
                NotificationCenter.default.post(name: Self.activeProjectDidChangeNotification, object: updated.id)
            }
            activityLog.record(
                transport: .localUI,
                operation: "project.pin_ssh_target",
                targetSummary: updated.slug,
                outcome: .succeeded,
                detail: targetID.map { "Pinned Remote SSH target \($0) to project '\(updated.name)'." }
                    ?? "Cleared pinned Remote SSH target from project '\(updated.name)'."
            )
        }
    }

    func renameProject(id: String, newName: String) {
        guard let target = projects.first(where: { $0.id == id }) else { return }
        if let updated = try? store.renameProject(slug: target.slug, newName: newName, in: workspaceRootURL) {
            projects = (try? store.listProjects(in: workspaceRootURL)) ?? projects
            if activeProject.id == updated.id {
                activeProject = updated
            }
            activityLog.record(
                transport: .localUI,
                operation: "project.rename",
                targetSummary: updated.slug,
                outcome: .succeeded,
                detail: "Renamed project to '\(updated.name)'."
            )
        }
    }

    @discardableResult
    func duplicateProject(id: String) -> ShermanProject? {
        guard rootVolumeInfo.isMounted,
              let target = projects.first(where: { $0.id == id }) else { return nil }
        do {
            let copy = try store.duplicateProject(sourceSlug: target.slug, in: workspaceRootURL)
            projects = (try? store.listProjects(in: workspaceRootURL)) ?? projects
            selectProject(id: copy.id)
            activityLog.record(
                transport: .localUI,
                operation: "project.duplicate",
                targetSummary: copy.slug,
                outcome: .succeeded,
                detail: "Duplicated project '\(target.slug)' as '\(copy.slug)'."
            )
            return copy
        } catch {
            statusMessage = "Failed to duplicate project: \(error.localizedDescription)"
            return nil
        }
    }

    func canTrashProject(_ project: ShermanProject) -> Bool {
        projects.count > 1 && project.slug != ProjectWorkspaceStore.defaultInboxSlug
    }

    func moveProjectToTrash(id: String) {
        guard let target = projects.first(where: { $0.id == id }),
              canTrashProject(target) else {
            statusMessage = "Default Inbox project (or the only remaining project) cannot be trashed."
            return
        }
        do {
            try store.moveToTrash(rootURL: workspaceRootURL, relativePath: "projects/\(target.slug)")
            projects = (try? store.listProjects(in: workspaceRootURL)) ?? []
            if activeProject.id == target.id, let fallback = projects.first {
                selectProject(id: fallback.id)
            }
            activityLog.record(
                transport: .localUI,
                operation: "project.trash",
                targetSummary: target.slug,
                outcome: .succeeded,
                detail: "Moved project folder to macOS Trash."
            )
        } catch {
            statusMessage = "Failed to move project to Trash: \(error.localizedDescription)"
        }
    }

    // MARK: - Search & Filter Helpers

    var filteredProjects: [ShermanProject] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return projects }
        return projects.filter {
            $0.name.lowercased().contains(q)
            || $0.slug.lowercased().contains(q)
            || $0.description.lowercased().contains(q)
        }
    }

    var filteredRuns: [ShermanRun] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return runsForActiveProject }
        return runsForActiveProject.filter {
            $0.title.lowercased().contains(q)
            || $0.folderName.lowercased().contains(q)
            || $0.mode.displayName.lowercased().contains(q)
            || $0.status.rawValue.lowercased().contains(q)
        }
    }

    func filteredEntries(from entries: [WorkspaceManagedEntry]) -> [WorkspaceManagedEntry] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return entries }
        return entries.filter {
            $0.name.lowercased().contains(q)
            || $0.relativePath.lowercased().contains(q)
        }
    }

    // MARK: - Run Lifecycle

    @discardableResult
    func startNewRunForNewAISessionIfConfigured(
        mode: ExecutionTargetMode = SupervisedGUIPolicyStore.shared.executionTargetMode,
        title: String? = nil
    ) -> ShermanRun? {
        guard autoStartNewRunPerSession else {
            return ensureActiveRun(mode: mode, title: title)
        }
        if let activeRun, activeRun.status == .active, activeRun.stepCount == 0 && activeRun.artifactCount == 0 {
            return activeRun
        }
        return startNewRun(title: title, mode: mode)
    }

    @discardableResult
    func startNewRun(
        title: String? = nil,
        mode: ExecutionTargetMode = SupervisedGUIPolicyStore.shared.executionTargetMode
    ) -> ShermanRun? {
        guard rootVolumeInfo.isMounted else { return nil }
        if var previous = activeRun, previous.status == .active {
            previous.status = .completed
            previous.endedAt = Date()
            try? store.updateRun(previous, projectSlug: activeProject.slug, in: workspaceRootURL)
        }

        let count = runsForActiveProject.count + 1
        let resolvedTitle = (title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? title!
            : "Run #\(count)"

        do {
            let run = try store.createRun(
                projectSlug: activeProject.slug,
                projectID: activeProject.id,
                title: resolvedTitle,
                mode: mode,
                in: workspaceRootURL
            )
            activeRun = run
            selectedRun = run
            runsForActiveProject = (try? store.listRuns(projectSlug: activeProject.slug, in: workspaceRootURL)) ?? [run]
            refreshActiveListings()
            onRunStarted?(run, activeProject)
            return run
        } catch {
            statusMessage = "Unable to start run: \(error.localizedDescription)"
            return nil
        }
    }

    @discardableResult
    func ensureActiveRun(
        mode: ExecutionTargetMode = SupervisedGUIPolicyStore.shared.executionTargetMode,
        title: String? = nil
    ) -> ShermanRun? {
        if let activeRun, activeRun.status == .active, activeRun.projectID == activeProject.id {
            return activeRun
        }
        return startNewRun(title: title, mode: mode)
    }

    func completeActiveRun() {
        guard var run = activeRun else { return }
        run.status = .completed
        run.endedAt = Date()
        try? store.updateRun(run, projectSlug: activeProject.slug, in: workspaceRootURL)
        activeRun = nil
        runsForActiveProject = (try? store.listRuns(projectSlug: activeProject.slug, in: workspaceRootURL)) ?? runsForActiveProject
        if selectedRun?.id == run.id {
            selectedRun = run
        }
        _ = try? store.saveWorkspaceIndex(WorkspaceIndex(activeProjectID: activeProject.id, activeRunID: nil), in: workspaceRootURL)
        onRunManuallyCompleted?(run, activeProject)
    }

    func startMCPRun(
        title: String,
        prompt: String,
        goal: String?,
        mode: ExecutionTargetMode = SupervisedGUIPolicyStore.shared.executionTargetMode,
        projectSlug: String? = nil,
        scopeKey: String? = nil
    ) -> ShermanRun? {
        guard rootVolumeInfo.isMounted else { return nil }
        let cleanTitle = String(title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(120))
        let cleanPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanGoal = goal?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty, !cleanPrompt.isEmpty else { return nil }

        // Scoped path: never hijack global activeProject/workspace.json when invoked with scopeKey or explicit projectSlug.
        if let scopeKey {
            let targetProject: ShermanProject
            if let projectSlug {
                guard let resolved = project(forSlug: projectSlug) else { return nil }
                targetProject = resolved
            } else {
                targetProject = activeProject
            }
            if let existingPair = scopedActiveRunByKey[scopeKey],
               existingPair.projectSlug == targetProject.slug,
               existingPair.run.status == .active,
               (existingPair.run.prompt?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) {
                var existing = existingPair.run
                existing.title = cleanTitle
                existing.prompt = cleanPrompt
                existing.goalSummary = (cleanGoal?.isEmpty == false) ? cleanGoal : existing.goalSummary
                try? store.updateRun(existing, projectSlug: targetProject.slug, in: workspaceRootURL)
                scopedActiveRunByKey[scopeKey] = (targetProject.slug, existing)
                if activeProject.slug == targetProject.slug {
                    syncUpdatedRun(existing)
                    refreshActiveListings()
                }
                return existing
            }
            do {
                var created = try store.createRun(
                    projectSlug: targetProject.slug,
                    projectID: targetProject.id,
                    title: cleanTitle,
                    mode: mode,
                    in: workspaceRootURL,
                    updateGlobalIndex: false
                )
                created.prompt = cleanPrompt
                created.goalSummary = (cleanGoal?.isEmpty == false) ? cleanGoal : nil
                try? store.updateRun(created, projectSlug: targetProject.slug, in: workspaceRootURL)
                scopedActiveProjectSlugByKey[scopeKey] = targetProject.slug
                scopedActiveRunByKey[scopeKey] = (targetProject.slug, created)
                if activeProject.slug == targetProject.slug {
                    runsForActiveProject = (try? store.listRuns(projectSlug: targetProject.slug, in: workspaceRootURL)) ?? [created]
                    refreshActiveListings()
                }
                onRunStarted?(created, targetProject)
                return created
            } catch {
                statusMessage = "Unable to start scoped run: \(error.localizedDescription)"
                return nil
            }
        }

        // Legacy unscoped path (GUI / direct callers)
        if var existing = activeRun,
           existing.projectID == activeProject.id,
           existing.status == .active,
           (existing.prompt?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) {
            existing.title = cleanTitle
            existing.prompt = cleanPrompt
            existing.goalSummary = (cleanGoal?.isEmpty == false) ? cleanGoal : existing.goalSummary
            try? store.updateRun(existing, projectSlug: activeProject.slug, in: workspaceRootURL)
            syncUpdatedRun(existing)
            refreshActiveListings()
            return existing
        }

        guard var created = startNewRun(title: cleanTitle, mode: mode) else {
            return nil
        }
        created.prompt = cleanPrompt
        created.goalSummary = (cleanGoal?.isEmpty == false) ? cleanGoal : nil
        try? store.updateRun(created, projectSlug: activeProject.slug, in: workspaceRootURL)
        syncUpdatedRun(created)
        return created
    }

    func completeMCPRun(
        summary: String,
        outcome: ShermanRunOutcome,
        highlights: [String],
        markCompleted: Bool = true,
        projectSlug: String? = nil,
        scopeKey: String? = nil
    ) -> ShermanRun? {
        guard rootVolumeInfo.isMounted else { return nil }
        let cleanSummary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanSummary.isEmpty else { return nil }

        if let scopeKey {
            let targetSlug = projectSlug ?? scopedActiveRunByKey[scopeKey]?.projectSlug ?? scopedActiveProjectSlugByKey[scopeKey]
            guard let targetSlug, let targetProject = project(forSlug: targetSlug) else { return nil }
            let candidateRun: ShermanRun?
            if let scoped = scopedActiveRunByKey[scopeKey], scoped.projectSlug == targetProject.slug {
                candidateRun = scoped.run
            } else {
                candidateRun = (try? store.listRuns(projectSlug: targetProject.slug, in: workspaceRootURL))?.first(where: { $0.status == .active })
            }
            guard var run = candidateRun else { return nil }
            run.resultSummary = cleanSummary
            run.outcome = outcome
            run.resultHighlights = highlights.isEmpty ? nil : highlights
            if markCompleted {
                run.status = (outcome == .failed) ? .failed : .completed
                run.endedAt = run.endedAt ?? Date()
                scopedActiveRunByKey.removeValue(forKey: scopeKey)
            } else {
                scopedActiveRunByKey[scopeKey] = (targetProject.slug, run)
            }
            try? store.updateRun(run, projectSlug: targetProject.slug, in: workspaceRootURL)
            if markCompleted {
                onRunManuallyCompleted?(run, targetProject)
            }
            if activeProject.slug == targetProject.slug {
                syncUpdatedRun(run)
                refreshActiveListings()
            }
            return run
        }

        guard var run = activeRun ?? runsForActiveProject.first else {
            return nil
        }

        run.resultSummary = cleanSummary
        run.outcome = outcome
        run.resultHighlights = highlights.isEmpty ? nil : highlights
        if markCompleted {
            run.status = (outcome == .failed) ? .failed : .completed
            run.endedAt = run.endedAt ?? Date()
        }
        try? store.updateRun(run, projectSlug: activeProject.slug, in: workspaceRootURL)
        if markCompleted && activeRun?.id == run.id {
            activeRun = nil
            _ = try? store.saveWorkspaceIndex(
                WorkspaceIndex(activeProjectID: activeProject.id, activeRunID: nil),
                in: workspaceRootURL
            )
            onRunManuallyCompleted?(run, activeProject)
        }
        syncUpdatedRun(run)
        refreshActiveListings()
        return run
    }

    @discardableResult
    func updateRunNotes(
        runID: String,
        projectSlug: String? = nil,
        title: String? = nil,
        prompt: String?,
        goalSummary: String?,
        resultSummary: String?,
        outcome: ShermanRunOutcome?,
        resultHighlights: [String]?
    ) -> ShermanRun? {
        guard rootVolumeInfo.isMounted else { return nil }
        let slug = projectSlug ?? activeProject.slug
        guard var run = (try? store.listRuns(projectSlug: slug, in: workspaceRootURL))?.first(where: { $0.id == runID }) else {
            return nil
        }
        if let title {
            let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedTitle.isEmpty {
                run.title = String(trimmedTitle.prefix(120))
            }
        }
        let cleanPrompt = prompt?.trimmingCharacters(in: .whitespacesAndNewlines)
        run.prompt = (cleanPrompt?.isEmpty == false) ? cleanPrompt : nil
        let cleanGoal = goalSummary?.trimmingCharacters(in: .whitespacesAndNewlines)
        run.goalSummary = (cleanGoal?.isEmpty == false) ? cleanGoal : nil
        let cleanResult = resultSummary?.trimmingCharacters(in: .whitespacesAndNewlines)
        run.resultSummary = (cleanResult?.isEmpty == false) ? cleanResult : nil
        run.outcome = outcome
        let cleanedHighlights = (resultHighlights ?? [])
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        run.resultHighlights = cleanedHighlights.isEmpty ? nil : cleanedHighlights

        do {
            try store.updateRun(run, projectSlug: slug, in: workspaceRootURL)
            if slug == activeProject.slug {
                syncUpdatedRun(run)
            }
            return run
        } catch {
            statusMessage = "Failed to update run notes: \(error.localizedDescription)"
            return nil
        }
    }

    func moveRunToTrash(id: String) {
        guard rootVolumeInfo.isMounted,
              let target = runsForActiveProject.first(where: { $0.id == id }) else { return }
        do {
            try store.moveToTrash(rootURL: workspaceRootURL, relativePath: "projects/\(activeProject.slug)/runs/\(target.folderName)")
            if activeRun?.id == id { activeRun = nil }
            if selectedRun?.id == id { selectedRun = nil }
            reloadRunsAndEntries(preferredRunID: activeRun?.id)
            _ = try? store.saveWorkspaceIndex(WorkspaceIndex(activeProjectID: activeProject.id, activeRunID: activeRun?.id), in: workspaceRootURL)
            activityLog.record(
                transport: .localUI,
                operation: "run.trash",
                targetSummary: target.folderName,
                outcome: .succeeded,
                detail: "Moved run directory to macOS Trash."
            )
        } catch {
            statusMessage = "Failed to move run to Trash: \(error.localizedDescription)"
        }
    }

    @discardableResult
    func renameRun(id: String, projectSlug: String? = nil, newTitle: String) -> ShermanRun? {
        let trimmed = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, rootVolumeInfo.isMounted else { return nil }
        let slug = projectSlug ?? activeProject.slug
        guard var run = (try? store.listRuns(projectSlug: slug, in: workspaceRootURL))?.first(where: { $0.id == id }) else {
            return nil
        }
        run.title = String(trimmed.prefix(120))
        do {
            try store.updateRun(run, projectSlug: slug, in: workspaceRootURL)
            if slug == activeProject.slug {
                syncUpdatedRun(run)
            }
            activityLog.record(
                transport: .localUI,
                operation: "run.rename",
                targetSummary: run.folderName,
                outcome: .succeeded,
                detail: "Renamed run to '\(run.title)'."
            )
            return run
        } catch {
            statusMessage = "Failed to rename run: \(error.localizedDescription)"
            return nil
        }
    }

    /// Loads `trace.json` for any arbitrary `(projectSlug, runFolderName)` without altering
    /// `selectedRun`, `activeRun`, or any live workspace feed.
    func loadRunTrace(projectSlug: String, runFolderName: String) -> ProjectTraceRecord? {
        guard rootVolumeInfo.isMounted else { return nil }
        return try? store.readTrace(projectSlug: projectSlug, runFolderName: runFolderName, in: workspaceRootURL)
    }

    /// Lists files inside a run's subfolder (`screenshots`, `artifacts`, `terminal`) without
    /// altering live workspace feeds.
    func listRunSubfolderEntries(projectSlug: String, runFolderName: String, subfolder: String) -> [WorkspaceManagedEntry] {
        guard rootVolumeInfo.isMounted else { return [] }
        let rel = "projects/\(projectSlug)/runs/\(runFolderName)/\(subfolder)"
        return (try? store.listDirectory(rootURL: workspaceRootURL, relativePath: rel)) ?? []
    }

    /// Enumerates runs across all projects for Sherman Spotlight & Prompt Test Bench linking.
    func allProjectRuns() -> [(project: ShermanProject, run: ShermanRun)] {
        guard rootVolumeInfo.isMounted else { return [] }
        var items: [(project: ShermanProject, run: ShermanRun)] = []
        for proj in projects {
            let runs = (try? store.listRuns(projectSlug: proj.slug, in: workspaceRootURL)) ?? []
            for r in runs {
                items.append((project: proj, run: r))
            }
        }
        return items.sorted { $0.run.startedAt > $1.run.startedAt }
    }

    func fullFileURL(forRelativePath relativePath: String) -> URL? {
        guard let comps = ProjectWorkspaceSecurity.validatedRelativeComponents(relativePath) else { return nil }
        var target = workspaceRootURL
        for c in comps {
            target.appendPathComponent(c)
        }
        return target
    }

    @discardableResult
    func createTextArtifact(
        filename: String,
        content: String,
        targetFolder: ManagedTargetFolder = .shared,
        mode: ExecutionTargetMode = SupervisedGUIPolicyStore.shared.executionTargetMode
    ) -> String? {
        guard rootVolumeInfo.isMounted else { return nil }
        let cleanName = ProjectWorkspaceSecurity.sanitizeFilename(filename, fallback: "note.md")
        let relativePath: String
        switch targetFolder {
        case .shared:
            relativePath = "projects/\(activeProject.slug)/shared/\(cleanName)"
            do {
                try store.writeFileAtomic(rootURL: workspaceRootURL, relativePath: relativePath, data: Data(content.utf8))
                refreshActiveListings()
                activityLog.record(
                    transport: .localUI,
                    operation: "project.create_file",
                    targetSummary: relativePath,
                    outcome: .succeeded,
                    detail: "Created file in project shared/."
                )
                return relativePath
            } catch {
                statusMessage = "Failed to create file: \(error.localizedDescription)"
                return nil
            }
        case .runArtifacts:
            guard var run = ensureActiveRun(mode: mode) else { return nil }
            relativePath = "projects/\(activeProject.slug)/runs/\(run.folderName)/artifacts/\(cleanName)"
            do {
                try store.writeFileAtomic(rootURL: workspaceRootURL, relativePath: relativePath, data: Data(content.utf8))
                run.artifactCount += 1
                try? store.updateRun(run, projectSlug: activeProject.slug, in: workspaceRootURL)
                syncUpdatedRun(run)
                refreshActiveListings()
                activityLog.record(
                    transport: .localUI,
                    operation: "project.create_artifact",
                    targetSummary: relativePath,
                    outcome: .succeeded,
                    detail: "Created artifact in active run."
                )
                return relativePath
            } catch {
                statusMessage = "Failed to create artifact: \(error.localizedDescription)"
                return nil
            }
        }
    }

    @discardableResult
    func renameManagedEntry(relativePath: String, newName: String) -> String? {
        guard rootVolumeInfo.isMounted else { return nil }
        do {
            let updatedPath = try store.renameEntry(rootURL: workspaceRootURL, relativePath: relativePath, newName: newName)
            refreshActiveListings()
            activityLog.record(
                transport: .localUI,
                operation: "project.rename_file",
                targetSummary: updatedPath,
                outcome: .succeeded,
                detail: "Renamed managed file via descriptor-pinned renameat."
            )
            return updatedPath
        } catch {
            statusMessage = "Failed to rename file: \(error.localizedDescription)"
            return nil
        }
    }

    @discardableResult
    func duplicateManagedEntry(relativePath: String) -> String? {
        guard rootVolumeInfo.isMounted else { return nil }
        do {
            let copyPath = try store.duplicateEntry(rootURL: workspaceRootURL, relativePath: relativePath)
            refreshActiveListings()
            activityLog.record(
                transport: .localUI,
                operation: "project.duplicate_file",
                targetSummary: copyPath,
                outcome: .succeeded,
                detail: "Duplicated managed file atomically."
            )
            return copyPath
        } catch {
            statusMessage = "Failed to duplicate file: \(error.localizedDescription)"
            return nil
        }
    }

    @discardableResult
    func saveEditedTextEntry(relativePath: String, text: String) -> Bool {
        guard rootVolumeInfo.isMounted else { return false }
        let data = Data(text.utf8)
        guard data.count <= ProjectWorkspaceSecurity.maximumFileBytes else {
            statusMessage = "Edited text exceeds 32 MiB limit."
            return false
        }
        do {
            try store.writeFileAtomic(rootURL: workspaceRootURL, relativePath: relativePath, data: data, ensureDirectories: false)
            refreshActiveListings()
            activityLog.record(
                transport: .localUI,
                operation: "project.save_inline_edit",
                targetSummary: relativePath,
                outcome: .succeeded,
                detail: "Saved inline text edits (\(data.count) bytes)."
            )
            return true
        } catch {
            statusMessage = "Failed to save edits: \(error.localizedDescription)"
            return false
        }
    }

    func openManagedEntryInDefaultApp(relativePath: String) {
        guard let url = fullFileURL(forRelativePath: relativePath) else { return }
        NSWorkspace.shared.open(url)
    }

    func copyPathToClipboard(relativePath: String, fullPath: Bool = true) {
        let value = fullPath
            ? (fullFileURL(forRelativePath: relativePath)?.path ?? relativePath)
            : relativePath
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
        statusMessage = "Copied path to clipboard."
    }

    func selectRun(id: String) {
        selectedRun = runsForActiveProject.first(where: { $0.id == id })
        refreshActiveListings()
    }

    func project(withSlug slug: String) -> ShermanProject? {
        projects.first(where: { $0.slug == slug })
    }

    func run(withID id: String, projectSlug: String) -> ShermanRun? {
        if projectSlug == activeProject.slug,
           let cached = runsForActiveProject.first(where: { $0.id == id }) {
            return cached
        }
        return (try? store.listRuns(projectSlug: projectSlug, in: workspaceRootURL))?.first(where: { $0.id == id })
    }

    // MARK: - Auto-Persisted Run Evidence (Screenshots, Trace, Terminal, Artifacts)

    @discardableResult
    func saveScreenshotCapture(
        base64Data: String,
        mimeType: String,
        sourceLabel: String,
        logicalWidth: Int,
        logicalHeight: Int,
        mode: ExecutionTargetMode,
        label: String? = nil
    ) -> String? {
        guard rootVolumeInfo.isMounted,
              let imageData = Data(base64Encoded: base64Data),
              !imageData.isEmpty,
              var run = ensureActiveRun(mode: mode) else {
            return nil
        }
        let existing = (try? store.listDirectory(
            rootURL: workspaceRootURL,
            relativePath: "projects/\(activeProject.slug)/runs/\(run.folderName)/screenshots"
        )) ?? []
        let seq = String(format: "%03d", existing.count + 1)
        let preferredLabel = (label?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? label!
            : sourceLabel
        let slugLabel = ProjectWorkspaceSecurity.sanitizeSlug(preferredLabel, fallback: "capture")
        let ext = (mimeType.lowercased().contains("png")) ? "png" : "jpg"
        let filename = "\(seq)_\(slugLabel)_\(logicalWidth)x\(logicalHeight).\(ext)"
        let relativePath = "projects/\(activeProject.slug)/runs/\(run.folderName)/screenshots/\(filename)"

        do {
            try store.writeFileAtomic(rootURL: workspaceRootURL, relativePath: relativePath, data: imageData)
            run.artifactCount += 1
            try? store.updateRun(run, projectSlug: activeProject.slug, in: workspaceRootURL)
            syncUpdatedRun(run)
            refreshActiveListings()
            return relativePath
        } catch {
            statusMessage = "Failed to save screenshot: \(error.localizedDescription)"
            return nil
        }
    }

    func projectRelativePath(fromWorkspaceRelativePath workspaceRelativePath: String) -> String {
        let prefix = "projects/\(activeProject.slug)/"
        if workspaceRelativePath.hasPrefix(prefix) {
            return String(workspaceRelativePath.dropFirst(prefix.count))
        }
        return workspaceRelativePath
    }

    func saveScreenshotCustomCopy(
        base64Data: String,
        relativeProjectPath: String
    ) -> Result<String, Error> {
        guard rootVolumeInfo.isMounted else {
            return .failure(ProjectWorkspaceFSError.invalidRootPath)
        }
        guard let imageData = Data(base64Encoded: base64Data), !imageData.isEmpty else {
            return .failure(ProjectWorkspaceFSError.invalidRelativePath)
        }
        guard let components = ProjectWorkspaceSecurity.validatedRelativeComponents(relativeProjectPath),
              !components.isEmpty else {
            return .failure(ProjectWorkspaceFSError.invalidRelativePath)
        }
        let normalizedProjectRelative = components.joined(separator: "/")
        let fullWorkspaceRelative = "projects/\(activeProject.slug)/\(normalizedProjectRelative)"
        do {
            try store.writeFileAtomic(rootURL: workspaceRootURL, relativePath: fullWorkspaceRelative, data: imageData)
            if var run = activeRun,
               normalizedProjectRelative.hasPrefix("runs/\(run.folderName)/") {
                run.artifactCount += 1
                try? store.updateRun(run, projectSlug: activeProject.slug, in: workspaceRootURL)
                syncUpdatedRun(run)
            }
            refreshActiveListings()
            return .success(normalizedProjectRelative)
        } catch {
            return .failure(error)
        }
    }

    func recordExecutionSteps(
        _ telemetrySteps: [ExecutionTimelineStep],
        mode: ExecutionTargetMode,
        targetRunID: String? = nil,
        allowCreatingNewRun: Bool = true,
        projectSlug: String? = nil,
        scopeKey: String? = nil
    ) {
        guard rootVolumeInfo.isMounted,
              !telemetrySteps.isEmpty else {
            return
        }

        // Scoped MCP recording: write strictly into the connection's own allowed project/run.
        if let scopeKey {
            let scopedSlug = projectSlug ?? scopedActiveRunByKey[scopeKey]?.projectSlug ?? scopedActiveProjectSlugByKey[scopeKey]
            guard let scopedSlug, let targetProject = project(forSlug: scopedSlug) else { return }
            let targetRun: ShermanRun?
            if let targetRunID,
               let scoped = scopedActiveRunByKey[scopeKey],
               scoped.projectSlug == targetProject.slug,
               scoped.run.id == targetRunID {
                targetRun = scoped.run
            } else if let scoped = scopedActiveRunByKey[scopeKey], scoped.projectSlug == targetProject.slug {
                targetRun = scoped.run
            } else if let targetRunID {
                targetRun = (try? store.listRuns(projectSlug: targetProject.slug, in: workspaceRootURL))?.first(where: { $0.id == targetRunID })
            } else {
                targetRun = nil
            }
            guard var run = targetRun else { return }
            let orderedSteps = telemetrySteps.reversed().map { step in
                SanitizedTraceStep(
                    id: step.id.uuidString.lowercased(),
                    timestamp: step.timestamp,
                    operation: step.operation,
                    targetSummary: step.targetSummary,
                    transport: step.transportLabel,
                    mode: step.mode,
                    status: step.status.rawValue,
                    durationMs: step.durationMs,
                    sanitizedArguments: step.requestArgumentsJSON,
                    responseSummary: step.responseSummary,
                    errorMessage: step.errorMessage,
                    clickPointX: step.clickPoint.map { Double($0.x) },
                    clickPointY: step.clickPoint.map { Double($0.y) },
                    executionContext: step.executionContext
                )
            }
            let trace = ProjectTraceRecord(
                runID: run.id,
                projectID: targetProject.id,
                exportedAt: Date(),
                steps: orderedSteps
            )
            do {
                try store.writeTrace(trace, projectSlug: targetProject.slug, runFolderName: run.folderName, in: workspaceRootURL)
                run.stepCount = orderedSteps.count
                try? store.updateRun(run, projectSlug: targetProject.slug, in: workspaceRootURL)
                if scopedActiveRunByKey[scopeKey]?.run.id == run.id {
                    scopedActiveRunByKey[scopeKey] = (targetProject.slug, run)
                }
                if activeProject.slug == targetProject.slug {
                    syncUpdatedRun(run)
                    if selectedRun?.id == run.id {
                        selectedRunTrace = trace
                    }
                }
            } catch {
                statusMessage = "Failed to update scoped run trace.json: \(error.localizedDescription)"
            }
            return
        }

        var resolvedRun: ShermanRun?
        if let targetRunID {
            resolvedRun = runsForActiveProject.first(where: { $0.id == targetRunID })
                ?? (activeRun?.id == targetRunID ? activeRun : nil)
        } else if allowCreatingNewRun {
            resolvedRun = ensureActiveRun(mode: mode)
        } else {
            resolvedRun = activeRun ?? runsForActiveProject.first
        }
        guard var run = resolvedRun else {
            return
        }
        let orderedSteps = telemetrySteps.reversed().map { step in
            SanitizedTraceStep(
                id: step.id.uuidString.lowercased(),
                timestamp: step.timestamp,
                operation: step.operation,
                targetSummary: step.targetSummary,
                transport: step.transportLabel,
                mode: step.mode,
                status: step.status.rawValue,
                durationMs: step.durationMs,
                sanitizedArguments: step.requestArgumentsJSON,
                responseSummary: step.responseSummary,
                errorMessage: step.errorMessage,
                clickPointX: step.clickPoint.map { Double($0.x) },
                clickPointY: step.clickPoint.map { Double($0.y) },
                executionContext: step.executionContext
            )
        }
        let trace = ProjectTraceRecord(
            runID: run.id,
            projectID: activeProject.id,
            exportedAt: Date(),
            steps: orderedSteps
        )
        do {
            try store.writeTrace(trace, projectSlug: activeProject.slug, runFolderName: run.folderName, in: workspaceRootURL)
            run.stepCount = orderedSteps.count
            try? store.updateRun(run, projectSlug: activeProject.slug, in: workspaceRootURL)
            syncUpdatedRun(run)
            if selectedRun?.id == run.id || selectedRun == nil {
                selectedRunTrace = trace
            }
        } catch {
            statusMessage = "Failed to update run trace.json: \(error.localizedDescription)"
        }
    }

    @discardableResult
    func saveTerminalTranscript(
        command: String,
        exitCode: Int32,
        stdout: String,
        stderr: String,
        truncated: Bool,
        workingDirectory: String?,
        mode: ExecutionTargetMode
    ) -> String? {
        guard rootVolumeInfo.isMounted,
              var run = ensureActiveRun(mode: mode) else {
            return nil
        }
        let existing = (try? store.listDirectory(
            rootURL: workspaceRootURL,
            relativePath: "projects/\(activeProject.slug)/runs/\(run.folderName)/terminal"
        )) ?? []
        let seq = String(format: "%03d", existing.count + 1)
        let cmdSlug = ProjectWorkspaceSecurity.sanitizeSlug(String(command.prefix(32)), fallback: "cmd")
        let filename = "\(seq)_\(cmdSlug).log"
        let relativePath = "projects/\(activeProject.slug)/runs/\(run.folderName)/terminal/\(filename)"

        let transcript = """
        # Sherman St Terminal Transcript
        Command: \(command)
        Working Directory: \(workingDirectory ?? "~")
        Mode: \(mode.displayName)
        Exit Code: \(exitCode)\(truncated ? " (truncated at 1 MiB)" : "")
        Timestamp: \(ISO8601DateFormatter().string(from: Date()))

        --- STDOUT ---
        \(stdout)
        --- STDERR ---
        \(stderr)
        """
        do {
            try store.writeFileAtomic(rootURL: workspaceRootURL, relativePath: relativePath, data: Data(transcript.utf8))
            run.artifactCount += 1
            try? store.updateRun(run, projectSlug: activeProject.slug, in: workspaceRootURL)
            syncUpdatedRun(run)
            refreshActiveListings()
            return relativePath
        } catch {
            statusMessage = "Failed to save terminal log: \(error.localizedDescription)"
            return nil
        }
    }

    @discardableResult
    func saveArtifact(filename: String, data: Data) -> String? {
        guard rootVolumeInfo.isMounted,
              var run = ensureActiveRun() else {
            return nil
        }
        let cleanName = ProjectWorkspaceSecurity.sanitizeFilename(filename, fallback: "artifact.txt")
        let relativePath = "projects/\(activeProject.slug)/runs/\(run.folderName)/artifacts/\(cleanName)"
        do {
            try store.writeFileAtomic(rootURL: workspaceRootURL, relativePath: relativePath, data: data)
            run.artifactCount += 1
            try? store.updateRun(run, projectSlug: activeProject.slug, in: workspaceRootURL)
            syncUpdatedRun(run)
            refreshActiveListings()
            return relativePath
        } catch {
            statusMessage = "Failed to save artifact: \(error.localizedDescription)"
            return nil
        }
    }

    @discardableResult
    func importFileToShared(from sourceURL: URL) -> Bool {
        guard rootVolumeInfo.isMounted else { return false }
        let accessing = sourceURL.startAccessingSecurityScopedResource()
        defer { if accessing { sourceURL.stopAccessingSecurityScopedResource() } }

        guard let data = try? Data(contentsOf: sourceURL),
              data.count <= ProjectWorkspaceSecurity.maximumFileBytes else {
            statusMessage = "Unable to import file (missing or exceeds 32 MiB)."
            return false
        }
        let cleanName = ProjectWorkspaceSecurity.sanitizeFilename(sourceURL.lastPathComponent, fallback: "input.dat")
        let relativePath = "projects/\(activeProject.slug)/shared/\(cleanName)"
        do {
            try store.writeFileAtomic(rootURL: workspaceRootURL, relativePath: relativePath, data: data)
            refreshActiveListings()
            activityLog.record(
                transport: .localUI,
                operation: "project.import_shared",
                targetSummary: relativePath,
                outcome: .succeeded,
                detail: "Imported \(data.count) bytes into project shared folder."
            )
            return true
        } catch {
            statusMessage = "Failed to import file: \(error.localizedDescription)"
            return false
        }
    }

    func pickAndImportSharedFile() {
        let panel = NSOpenPanel()
        panel.title = "Import File into '\(activeProject.name)' Shared Folder"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            _ = importFileToShared(from: url)
        }
    }

    func moveManagedEntryToTrash(relativePath: String) {
        do {
            try store.moveToTrash(rootURL: workspaceRootURL, relativePath: relativePath)
            refreshActiveListings()
            activityLog.record(
                transport: .localUI,
                operation: "project.move_to_trash",
                targetSummary: relativePath,
                outcome: .succeeded,
                detail: "Moved managed file to macOS Trash."
            )
        } catch {
            statusMessage = "Unable to move to Trash: \(error.localizedDescription)"
        }
    }

    func readManagedEntryData(relativePath: String, maxBytes: Int = 1_048_576) -> Data? {
        try? store.readFile(rootURL: workspaceRootURL, relativePath: relativePath, maxBytes: maxBytes)
    }

    func revealInFinder(relativePath: String) {
        guard let comps = ProjectWorkspaceSecurity.validatedRelativeComponents(relativePath) else { return }
        var target = workspaceRootURL
        for c in comps {
            target.appendPathComponent(c)
        }
        NSWorkspace.shared.activateFileViewerSelecting([target])
    }

    var mountedProjectSharedDirectoryURL: URL? {
        guard rootVolumeInfo.isMounted else { return nil }
        let url = workspaceRootURL
            .appendingPathComponent("projects", isDirectory: true)
            .appendingPathComponent(activeProject.slug, isDirectory: true)
            .appendingPathComponent("shared", isDirectory: true)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
            return nil
        }
        return url
    }

    @discardableResult
    func captureAndSaveManualSnapshot(
        mode: ExecutionTargetMode,
        screenPreviewModel: LiveScreenPreviewModel,
        virtualDisplayManager: VirtualDisplayManager
    ) async -> String? {
        var resolvedImage: NSImage?
        var width = 1920
        var height = 1080
        var source = mode.displayName

        switch mode {
        case .virtualDisplay:
            if let live = virtualDisplayManager.liveFrameImage {
                resolvedImage = live
                width = Int(virtualDisplayManager.virtualBounds.width)
                height = Int(virtualDisplayManager.virtualBounds.height)
            } else if case let .success(capture) = await virtualDisplayManager.captureSingleFrame(maxWidth: 1920, format: "png"),
                      let data = Data(base64Encoded: capture.base64Data) {
                resolvedImage = NSImage(data: data)
                width = capture.logicalWidth
                height = capture.logicalHeight
            }
        case .hostMac:
            let outcome = await DarwinScreenAndGUIDriver.captureScreen(
                displayID: nil,
                maxWidth: 1920,
                format: "png",
                sensitivePolicy: SupervisedGUIPolicyStore.shared.currentSensitivePolicy(),
                allowedBundleIdentifiers: AppAllowlistStore.shared.allowedBundleIdentifiers(),
                redactNonAllowlistedApps: SupervisedGUIPolicyStore.shared.redactNonAllowlistedAppsInScreenshots
            )
            if case let .success(capture) = outcome,
               let data = Data(base64Encoded: capture.base64Data) {
                resolvedImage = NSImage(data: data)
                width = capture.logicalWidth
                height = capture.logicalHeight
            } else {
                resolvedImage = screenPreviewModel.latestImage
            }
        case .agentVM:
            resolvedImage = screenPreviewModel.latestImage
            source = "AGENT VM"
        case .remoteSSH:
            resolvedImage = screenPreviewModel.latestImage
            source = "REMOTE SSH"
        }

        guard let image = resolvedImage ?? screenPreviewModel.latestImage,
              let tiff = image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff),
              let pngData = bitmap.representation(using: .png, properties: [:]) else {
            screenPreviewModel.showToast("No live frame available to capture")
            return nil
        }

        let base64 = pngData.base64EncodedString()
        let savedPath = saveScreenshotCapture(
            base64Data: base64,
            mimeType: "image/png",
            sourceLabel: source,
            logicalWidth: width,
            logicalHeight: height,
            mode: mode
        )
        screenPreviewModel.recordCapturedImage(
            image,
            sourceLabel: source,
            logicalWidth: width,
            logicalHeight: height,
            stepID: nil,
            clickPoint: nil,
            actionLabel: "manual.snapshot",
            savedRelativePath: savedPath
        )
        if let savedPath {
            let fileName = (savedPath as NSString).lastPathComponent
            screenPreviewModel.showToast("Saved \(fileName)")
            activityLog.record(
                transport: .localUI,
                operation: "screen.manual_snapshot",
                targetSummary: savedPath,
                outcome: .succeeded,
                detail: "Saved manual screen snapshot to active run screenshots/."
            )
        } else {
            screenPreviewModel.showToast("Snapshot failed (workspace unavailable)")
        }
        return savedPath
    }

    /// Loads the selected run's `trace.json` steps into `ExecutionTelemetryModel` and its
    /// saved screenshots into `LiveScreenPreviewModel` so selecting a run in `// PROJECTS & FILES`
    /// immediately drives both `// EXECUTION MATRIX` and `// LIVE SCREEN FEED` (Replay Deck).
    func loadSelectedRunIntoWorkspace(
        run: ShermanRun,
        telemetryModel: ExecutionTelemetryModel,
        screenPreviewModel: LiveScreenPreviewModel
    ) {
        if selectedRun?.id != run.id {
            selectRun(id: run.id)
        }
        let traceSteps = selectedRunTrace?.steps ?? []
        telemetryModel.loadSavedRun(title: run.title, traceSteps: traceSteps)

        let imageEntries = screenshotEntries
            .filter { entry in
                let lower = entry.name.lowercased()
                return entry.kind == .file && (lower.hasSuffix(".png") || lower.hasSuffix(".jpg") || lower.hasSuffix(".jpeg"))
            }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }

        let matrixSteps = telemetryModel.steps
        var loadedFrames: [CapturedFlightFrame] = []
        loadedFrames.reserveCapacity(imageEntries.count)

        for entry in imageEntries {
            guard let data = readManagedEntryData(relativePath: entry.relativePath, maxBytes: 8 * 1_048_576),
                  let image = NSImage(data: data) else {
                continue
            }
            let matchedStep = matrixSteps.min(by: {
                abs($0.timestamp.timeIntervalSince(entry.modifiedAt)) < abs($1.timestamp.timeIntervalSince(entry.modifiedAt))
            })
            let linkedStepID: UUID? = {
                guard let matchedStep,
                      abs(matchedStep.timestamp.timeIntervalSince(entry.modifiedAt)) <= 5.0 else {
                    return nil
                }
                return matchedStep.id
            }()
            loadedFrames.append(CapturedFlightFrame(
                id: UUID(),
                stepID: linkedStepID,
                image: image,
                sourceLabel: "\(run.mode.displayName) · \(run.title)",
                logicalWidth: Int(max(1, image.size.width)),
                logicalHeight: Int(max(1, image.size.height)),
                clickPoint: matchedStep?.clickPoint,
                actionLabel: entry.name,
                timestamp: entry.modifiedAt,
                savedRelativePath: entry.relativePath
            ))
        }

        screenPreviewModel.loadSavedRunFrames(runTitle: run.title, frames: loadedFrames)
    }

    private func syncUpdatedRun(_ run: ShermanRun) {
        activeRun = (run.status == .active) ? run : activeRun
        if let idx = runsForActiveProject.firstIndex(where: { $0.id == run.id }) {
            runsForActiveProject[idx] = run
        } else {
            runsForActiveProject.insert(run, at: 0)
        }
        if selectedRun?.id == run.id {
            selectedRun = run
        }
    }
}
