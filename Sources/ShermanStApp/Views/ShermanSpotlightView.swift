import AppKit
import ShermanStCore
import SwiftUI

enum SpotlightResultKind: Equatable, Sendable {
    case app(ShermanAppKind)
    case run(DesktopRunReference)
    case artifact(relativePath: String, title: String)
    case doc(fileName: String, sectionHeading: String?, title: String)
    case executionMode(ExecutionTargetMode)
    case preset(ObsidianDesktopLayoutPreset)
    case quickAction(SpotlightQuickAction)
}

enum SpotlightQuickAction: String, CaseIterable, Equatable, Sendable {
    case toggleGUISession
    case toggleTerminalSession
    case toggleMiniHUD
    case toggleMissionControl
    case openQuickSetupGuide
    case openDocumentationHub
    case openReadinessChecklist
    case triggerKillSwitch

    var title: String {
        switch self {
        case .toggleGUISession: return "Start / Stop Supervised GUI Session"
        case .toggleTerminalSession: return "Start / Stop Supervised Terminal Session"
        case .toggleMiniHUD: return "Toggle Adaptive Mini HUD"
        case .toggleMissionControl: return "Open Mission Control"
        case .openQuickSetupGuide: return "Open 4-Step Quick Setup Guide"
        case .openDocumentationHub: return "Open Documentation Hub"
        case .openReadinessChecklist: return "Open System Readiness Checklist"
        case .triggerKillSwitch: return "Trigger Emergency Kill Switch"
        }
    }

    var subtitle: String {
        switch self {
        case .toggleGUISession: return "Supervision · Action"
        case .toggleTerminalSession: return "Terminal · Action"
        case .toggleMiniHUD: return "Floating Companion"
        case .toggleMissionControl: return "Desktop · ⌘⇧E"
        case .openQuickSetupGuide: return "Help · 4-Step Onboarding"
        case .openDocumentationHub: return "Help · Searchable Guides (⌘?)"
        case .openReadinessChecklist: return "Permissions & Setup"
        case .triggerKillSwitch: return "Immediate Revocation"
        }
    }

    var symbolName: String {
        switch self {
        case .toggleGUISession: return "play.circle"
        case .toggleTerminalSession: return "terminal"
        case .toggleMiniHUD: return "pip"
        case .toggleMissionControl: return "square.grid.3x2"
        case .openQuickSetupGuide: return "list.number"
        case .openDocumentationHub: return "book.pages.fill"
        case .openReadinessChecklist: return "checkmark.shield"
        case .triggerKillSwitch: return "xmark.octagon.fill"
        }
    }
}

struct SpotlightSearchResult: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let subtitle: String
    let categoryLabel: String
    let symbolName: String
    let accentColor: Color
    let payload: SpotlightResultKind
    let rankScore: Int
}

enum ShermanSpotlightSearchEngine {
    static func search(
        query: String,
        projectRuns: [(project: ShermanProject, run: ShermanRun)],
        recentEntries: [WorkspaceManagedEntry],
        documents: [DocumentationDocument] = [],
        limit: Int = 14
    ) -> [SpotlightSearchResult] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        func score(_ text: String, bonus: Int = 0) -> Int? {
            if q.isEmpty { return 50 + bonus }
            let lower = text.lowercased()
            if lower == q { return 1_000 + bonus }
            if lower.hasPrefix(q) { return 700 + bonus }
            if lower.contains(q) { return 400 + bonus }
            return nil
        }

        var results: [SpotlightSearchResult] = []

        // 1. Sherman Apps (exclude document-only unless user specifically searches for Replay/Inspector/Preview)
        for kind in ShermanAppKind.allCases {
            let matchScore = score(kind.title, bonus: kind.isSingleton ? 80 : 10)
                ?? (q.isEmpty ? nil : score(kind.rawValue.replacingOccurrences(of: "_", with: " "), bonus: 20))
            if let matchScore {
                results.append(SpotlightSearchResult(
                    id: "app.\(kind.rawValue)",
                    title: kind.title,
                    subtitle: kind.isSingleton ? "Sherman App" : "Document App Window",
                    categoryLabel: "APP",
                    symbolName: kind.symbolName,
                    accentColor: kind.accentColor,
                    payload: .app(kind),
                    rankScore: matchScore
                ))
            }
        }

        // 2. Projects & Runs
        for pair in projectRuns {
            let combined = "\(pair.project.name) \(pair.run.title) \(pair.run.folderName)"
            if let matchScore = score(pair.run.title, bonus: 60) ?? (q.isEmpty ? nil : score(combined, bonus: 30)) {
                let ref = DesktopRunReference(
                    projectID: pair.project.id,
                    projectSlug: pair.project.slug,
                    projectName: pair.project.name,
                    runID: pair.run.id,
                    runFolderName: pair.run.folderName,
                    runTitle: pair.run.title
                )
                results.append(SpotlightSearchResult(
                    id: "run.\(pair.project.slug).\(pair.run.id)",
                    title: pair.run.title,
                    subtitle: "\(pair.project.name) · \(pair.run.stepCount) steps · Open Replay + Inspector",
                    categoryLabel: "RUN",
                    symbolName: "play.rectangle.on.rectangle",
                    accentColor: ObsidianPalette.amber,
                    payload: .run(ref),
                    rankScore: matchScore
                ))
            }
        }

        // 3. Recent Artifacts / Files
        for entry in recentEntries where entry.kind == .file {
            if let matchScore = score(entry.name, bonus: 35) ?? (q.isEmpty ? nil : score(entry.relativePath, bonus: 15)) {
                results.append(SpotlightSearchResult(
                    id: "artifact.\(entry.relativePath)",
                    title: entry.name,
                    subtitle: entry.relativePath,
                    categoryLabel: "FILE",
                    symbolName: "doc.text.fill",
                    accentColor: ObsidianPalette.teal,
                    payload: .artifact(relativePath: entry.relativePath, title: entry.name),
                    rankScore: matchScore
                ))
            }
        }

        // 4. Execution Modes
        for mode in ExecutionTargetMode.allCases {
            if let matchScore = score(mode.displayName, bonus: 50) {
                results.append(SpotlightSearchResult(
                    id: "mode.\(mode.rawValue)",
                    title: "Switch to \(mode.displayName)",
                    subtitle: "Execution Mode",
                    categoryLabel: "MODE",
                    symbolName: mode == .agentVM ? "desktopcomputer" : (mode == .virtualDisplay ? "rectangle.dashed.badge.record" : "macwindow"),
                    accentColor: mode.modeAccentColor,
                    payload: .executionMode(mode),
                    rankScore: matchScore
                ))
            }
        }

        // 5. Presets
        for preset in ObsidianDesktopLayoutPreset.allCases {
            if let matchScore = score(preset.displayName, bonus: 25) {
                results.append(SpotlightSearchResult(
                    id: preset.id,
                    title: "Layout: \(preset.displayName)",
                    subtitle: "Obsidian Desktop Preset",
                    categoryLabel: "LAYOUT",
                    symbolName: preset.symbolName,
                    accentColor: ObsidianPalette.cyan,
                    payload: .preset(preset),
                    rankScore: matchScore
                ))
            }
        }

        // 6. Quick Actions
        for action in SpotlightQuickAction.allCases {
            if let matchScore = score(action.title, bonus: 25) {
                results.append(SpotlightSearchResult(
                    id: "action.\(action.rawValue)",
                    title: action.title,
                    subtitle: action.subtitle,
                    categoryLabel: "ACTION",
                    symbolName: action.symbolName,
                    accentColor: action == .triggerKillSwitch ? ObsidianPalette.crimson : ObsidianPalette.emerald,
                    payload: .quickAction(action),
                    rankScore: matchScore
                ))
            }
        }

        // 7. Documentation Guides
        if !documents.isEmpty && !q.isEmpty {
            let docHits = DocumentationSearchEngine.search(query: query, in: documents, limit: 6)
            for (idx, hit) in docHits.enumerated() {
                let normalizedRank = max(250, 620 - (idx * 35))
                let sectionSuffix = hit.matchingSectionHeading.map { " · \($0)" } ?? ""
                results.append(SpotlightSearchResult(
                    id: "doc.\(hit.fileName)",
                    title: hit.documentTitle,
                    subtitle: "\(hit.category)\(sectionSuffix) — \(hit.snippet)",
                    categoryLabel: "GUIDE",
                    symbolName: "book.pages.fill",
                    accentColor: ObsidianPalette.cyan,
                    payload: .doc(
                        fileName: hit.fileName,
                        sectionHeading: hit.matchingSectionHeading,
                        title: hit.documentTitle
                    ),
                    rankScore: normalizedRank
                ))
            }
        }

        return Array(
            results
                .sorted {
                    if $0.rankScore != $1.rankScore { return $0.rankScore > $1.rankScore }
                    return $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending
                }
                .prefix(limit)
        )
    }
}

@MainActor
private final class ShermanSpotlightModel: ObservableObject {
    @Published var query: String = ""
    @Published var selectedIndex: Int = 0
}

struct ShermanSpotlightView: View {
    @ObservedObject var desktopStore: ObsidianDesktopStore
    @ObservedObject var projectWorkspaceManager: ProjectWorkspaceManager
    @ObservedObject var docStore: DocumentationStore = .shared
    let onSelectResult: (SpotlightSearchResult) -> Void

    @StateObject private var model = ShermanSpotlightModel()
    @FocusState private var isSearchFocused: Bool

    private var results: [SpotlightSearchResult] {
        let combinedEntries = projectWorkspaceManager.sharedEntries
            + projectWorkspaceManager.artifactEntries
            + projectWorkspaceManager.screenshotEntries
        return ShermanSpotlightSearchEngine.search(
            query: model.query,
            projectRuns: projectWorkspaceManager.allProjectRuns(),
            recentEntries: combinedEntries,
            documents: docStore.documents
        )
    }

    var body: some View {
        ZStack {
            Color.black.opacity(0.45)
                .ignoresSafeArea()
                .onTapGesture {
                    desktopStore.isSpotlightOpen = false
                }

            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass")
                        .font(.title3)
                        .foregroundStyle(ObsidianPalette.cyan)

                    TextField("Search Sherman Apps, Runs, Artifacts, Modes, or Actions…", text: $model.query)
                        .textFieldStyle(.plain)
                        .font(.system(size: 15, weight: .medium))
                        .focused($isSearchFocused)
                        .onChange(of: model.query) { _, _ in
                            model.selectedIndex = 0
                        }
                        .onSubmit {
                            executeSelected()
                        }

                    if !model.query.isEmpty {
                        Button {
                            model.query = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                    }

                    Text("ESC")
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 4))
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)

                Divider().overlay(ObsidianPalette.cyan.opacity(0.24))

                if results.isEmpty {
                    Text("No matching apps, runs, files, or actions.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(28)
                        .frame(maxWidth: .infinity)
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(spacing: 4) {
                                ForEach(Array(results.enumerated()), id: \.element.id) { idx, item in
                                    let selected = (idx == min(model.selectedIndex, results.count - 1))
                                    Button {
                                        model.selectedIndex = idx
                                        executeResult(item)
                                    } label: {
                                        HStack(spacing: 10) {
                                            Image(systemName: item.symbolName)
                                                .font(.system(size: 13, weight: .semibold))
                                                .foregroundStyle(item.accentColor)
                                                .frame(width: 24, height: 24)
                                                .background(item.accentColor.opacity(0.16), in: RoundedRectangle(cornerRadius: 6))

                                            VStack(alignment: .leading, spacing: 1) {
                                                Text(item.title)
                                                    .font(.system(size: 12.5, weight: .semibold))
                                                    .foregroundStyle(.primary)
                                                    .lineLimit(1)
                                                Text(item.subtitle)
                                                    .font(.system(size: 10, design: .monospaced))
                                                    .foregroundStyle(.secondary)
                                                    .lineLimit(1)
                                            }

                                            Spacer()

                                            Text(item.categoryLabel)
                                                .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                                                .foregroundStyle(item.accentColor)
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(item.accentColor.opacity(0.14), in: Capsule())
                                        }
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 7)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .contentShape(Rectangle())
                                        .background(selected ? ObsidianPalette.cyan.opacity(0.18) : Color.clear, in: RoundedRectangle(cornerRadius: 8))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 8)
                                                .strokeBorder(selected ? ObsidianPalette.cyan.opacity(0.45) : Color.clear, lineWidth: 1)
                                        )
                                    }
                                    .buttonStyle(.plain)
                                    .id(item.id)
                                }
                            }
                            .padding(8)
                        }
                        .frame(maxHeight: 330)
                        .onChange(of: model.selectedIndex) { _, newIdx in
                            if newIdx >= 0 && newIdx < results.count {
                                proxy.scrollTo(results[newIdx].id, anchor: .center)
                            }
                        }
                    }
                }
            }
            .frame(width: 580)
            .background(ObsidianPalette.canvas.opacity(0.95), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(ObsidianPalette.cyan.opacity(0.42), lineWidth: 1.2)
            )
            .shadow(color: Color.black.opacity(0.65), radius: 28, y: 12)
            .offset(y: -40)
            .background(
                SpotlightKeyMonitorBridge(
                    onMoveUp: {
                        guard !results.isEmpty else { return }
                        model.selectedIndex = max(0, model.selectedIndex - 1)
                    },
                    onMoveDown: {
                        guard !results.isEmpty else { return }
                        model.selectedIndex = min(results.count - 1, model.selectedIndex + 1)
                    },
                    onReturn: { executeSelected() },
                    onEscape: { desktopStore.isSpotlightOpen = false }
                )
            )
        }
        .onAppear {
            model.query = ""
            model.selectedIndex = 0
            isSearchFocused = true
        }
    }

    private func executeSelected() {
        let items = results
        guard !items.isEmpty else { return }
        let idx = min(max(0, model.selectedIndex), items.count - 1)
        executeResult(items[idx])
    }

    private func executeResult(_ result: SpotlightSearchResult) {
        desktopStore.isSpotlightOpen = false
        onSelectResult(result)
    }
}

private struct SpotlightKeyMonitorBridge: NSViewRepresentable {
    let onMoveUp: () -> Void
    let onMoveDown: () -> Void
    let onReturn: () -> Void
    let onEscape: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onMoveUp: onMoveUp, onMoveDown: onMoveDown, onReturn: onReturn, onEscape: onEscape)
    }

    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        context.coordinator.attach(to: v)
        return v
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.onMoveUp = onMoveUp
        context.coordinator.onMoveDown = onMoveDown
        context.coordinator.onReturn = onReturn
        context.coordinator.onEscape = onEscape
        context.coordinator.attach(to: nsView)
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.detach()
    }

    @MainActor
    final class Coordinator {
        var onMoveUp: () -> Void
        var onMoveDown: () -> Void
        var onReturn: () -> Void
        var onEscape: () -> Void
        private weak var view: NSView?
        private var token: Any?

        init(onMoveUp: @escaping () -> Void, onMoveDown: @escaping () -> Void, onReturn: @escaping () -> Void, onEscape: @escaping () -> Void) {
            self.onMoveUp = onMoveUp
            self.onMoveDown = onMoveDown
            self.onReturn = onReturn
            self.onEscape = onEscape
        }

        func attach(to view: NSView) {
            self.view = view
            guard token == nil else { return }
            token = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let win = self.view?.window, event.window === win else { return event }
                switch event.keyCode {
                case 126: // Up arrow
                    self.onMoveUp()
                    return nil
                case 125: // Down arrow
                    self.onMoveDown()
                    return nil
                case 36: // Return
                    self.onReturn()
                    return nil
                case 53: // Escape
                    self.onEscape()
                    return nil
                default:
                    return event
                }
            }
        }

        func detach() {
            if let token {
                NSEvent.removeMonitor(token)
                self.token = nil
            }
        }
    }
}
