import AppKit
import ShermanStCore
import SwiftUI

@MainActor
private final class PromptTestBenchViewModel: ObservableObject {
    @Published var searchQuery: String = ""
    @Published var statusFilter: PromptTestStatus? = nil
    @Published var selectedPromptID: UUID? = nil
    @Published var isShowingNewComposer: Bool = false
    @Published var isEditingSelected: Bool = false
    @Published var draftTitle: String = ""
    @Published var draftCategory: String = "Capability"
    @Published var draftPromptText: String = ""
    @Published var feedbackBanner: String?

    func beginCreate() {
        isShowingNewComposer = true
        isEditingSelected = false
        draftTitle = ""
        draftCategory = "Capability"
        draftPromptText = ""
    }

    func beginEdit(_ item: PromptBenchItem) {
        isShowingNewComposer = false
        isEditingSelected = true
        selectedPromptID = item.id
        draftTitle = item.title
        draftCategory = item.category
        draftPromptText = item.promptText
    }
}

struct PromptTestBenchAppView: View {
    @ObservedObject var benchStore: PromptTestBenchStore
    @ObservedObject var workspaceManager: ProjectWorkspaceManager
    let onOpenRunInspector: (DesktopRunReference) -> Void

    @StateObject private var model = PromptTestBenchViewModel()

    private var filteredItems: [PromptBenchItem] {
        benchStore.filteredPrompts(query: model.searchQuery, statusFilter: model.statusFilter)
    }

    private var selectedItem: PromptBenchItem? {
        if let id = model.selectedPromptID,
           let match = benchStore.items.first(where: { $0.id == id }) {
            return match
        }
        return filteredItems.first
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbarBar
            Divider().overlay(ObsidianPalette.hairline)

            if let feedback = model.feedbackBanner {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.caption2)
                        .foregroundStyle(ObsidianPalette.emerald)
                    Text(feedback)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(ObsidianPalette.emerald)
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
                .background(ObsidianPalette.emerald.opacity(0.10))
            }

            HSplitView {
                leftListPane
                    .frame(minWidth: 215, idealWidth: 250)

                rightDetailPane
                    .frame(minWidth: 320)
            }
        }
        .background(ObsidianPalette.terminalBg)
    }

    private var toolbarBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 5) {
                Image(systemName: "magnifyingglass")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                TextField("Search prompts…", text: $model.searchQuery)
                    .textFieldStyle(.plain)
                    .font(.system(size: 11, design: .monospaced))
                if !model.searchQuery.isEmpty {
                    Button { model.searchQuery = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Color.black.opacity(0.28), in: RoundedRectangle(cornerRadius: 6))

            ObsidianDropdownMenuButton(
                title: model.statusFilter?.label ?? "All Statuses",
                tint: ObsidianPalette.cyan,
                compact: true,
                menuTitle: "Filter Status",
                minWidth: 180
            ) {
                var items: [ObsidianContextMenuItem] = [
                    .action(
                        id: "pt.all",
                        title: "All Statuses",
                        isChecked: model.statusFilter == nil
                    ) {
                        model.statusFilter = nil
                    },
                    .divider(id: "pt.div")
                ]
                for st in PromptTestStatus.allCases {
                    items.append(
                        .action(
                            id: "pt.\(st.rawValue)",
                            title: st.label,
                            isChecked: model.statusFilter == st
                        ) {
                            model.statusFilter = st
                        }
                    )
                }
                return items
            }

            Spacer()

            Button {
                model.beginCreate()
            } label: {
                Label("New Prompt", systemImage: "plus")
            }
            .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, prominent: true, compact: true))

            Button("Reset Seeds") {
                benchStore.resetDefaults()
                model.feedbackBanner = "Restored default Sherman St test prompts."
            }
            .buttonStyle(.obsidian(tint: .secondary, compact: true))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(ObsidianPalette.subtleFill)
    }

    private var leftListPane: some View {
        ScrollView {
            LazyVStack(spacing: 6) {
                ForEach(filteredItems) { item in
                    let isSelected = (selectedItem?.id == item.id && !model.isShowingNewComposer)
                    HStack(alignment: .top, spacing: 7) {
                        Image(systemName: item.status.symbolName)
                            .font(.caption)
                            .foregroundStyle(item.status.tintColor)
                            .padding(.top, 2)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.title)
                                .font(.caption.weight(.semibold))
                                .lineLimit(1)
                            Text(item.category)
                                .font(.system(size: 9, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .background(isSelected ? ObsidianPalette.cyan.opacity(0.16) : ObsidianPalette.subtleFill, in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(isSelected ? ObsidianPalette.cyan.opacity(0.48) : ObsidianPalette.hairline, lineWidth: 1))
                    .onTapGesture {
                        model.isShowingNewComposer = false
                        model.isEditingSelected = false
                        model.selectedPromptID = item.id
                    }
                }
            }
            .padding(8)
            .padding(.bottom, 76)
        }
    }

    @ViewBuilder
    private var rightDetailPane: some View {
        if model.isShowingNewComposer || model.isEditingSelected {
            VStack(alignment: .leading, spacing: 10) {
                Text(model.isShowingNewComposer ? "CREATE TEST PROMPT" : "EDIT PROMPT")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(ObsidianPalette.cyan)

                TextField("Prompt title", text: $model.draftTitle)
                    .textFieldStyle(.obsidian)
                TextField("Category (e.g. Guardrails, Virtual Display, Terminal)", text: $model.draftCategory)
                    .textFieldStyle(.obsidian(compact: true))

                TextEditor(text: $model.draftPromptText)
                    .font(.system(size: 11.5, design: .monospaced))
                    .scrollContentBackground(.hidden)
                    .padding(8)
                    .background(Color.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(ObsidianPalette.hairlineStrong, lineWidth: 1))

                HStack {
                    Button("Cancel") {
                        model.isShowingNewComposer = false
                        model.isEditingSelected = false
                    }
                    .controlSize(.small)

                    Spacer()

                    Button("Save Prompt") {
                        if model.isShowingNewComposer {
                            if let created = benchStore.addPrompt(title: model.draftTitle, category: model.draftCategory, promptText: model.draftPromptText) {
                                model.selectedPromptID = created.id
                                model.isShowingNewComposer = false
                                model.feedbackBanner = "Saved prompt '\(created.title)'."
                            }
                        } else if let current = selectedItem {
                            benchStore.updatePrompt(id: current.id, title: model.draftTitle, category: model.draftCategory, promptText: model.draftPromptText)
                            model.isEditingSelected = false
                            model.feedbackBanner = "Updated prompt '\(model.draftTitle)'."
                        }
                    }
                    .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, prominent: true, compact: true))
                    .disabled(model.draftTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.draftPromptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(14)
        } else if let item = selectedItem {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.title)
                            .font(.headline)
                        Text(item.category.uppercased())
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(ObsidianPalette.cyan)
                    }
                    Spacer()

                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(item.promptText, forType: .string)
                        model.feedbackBanner = "Copied '\(item.title)' to clipboard."
                    } label: {
                        Label("Copy Prompt", systemImage: "doc.on.doc")
                    }
                    .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, prominent: true, compact: true))

                    Button("Edit") {
                        model.beginEdit(item)
                    }
                    .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, compact: true))

                    Button(role: .destructive) {
                        benchStore.deletePrompt(id: item.id)
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.obsidian(tint: ObsidianPalette.crimson, compact: true))
                }

                ScrollView {
                    Text(item.promptText)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(.primary.opacity(0.95))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                }
                .background(Color.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(ObsidianPalette.hairline, lineWidth: 1))

                HStack(spacing: 8) {
                    Text("STATUS:")
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(.secondary)
                    ForEach(PromptTestStatus.allCases) { st in
                        let active = (item.status == st)
                        Button {
                            benchStore.setStatus(id: item.id, status: st)
                        } label: {
                            Label(st.label, systemImage: st.symbolName)
                                .font(.caption2.weight(active ? .bold : .regular))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(active ? st.tintColor.opacity(0.22) : ObsidianPalette.subtleFill, in: Capsule())
                                .overlay(Capsule().strokeBorder(active ? st.tintColor.opacity(0.6) : ObsidianPalette.hairline, lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                    }

                    Spacer()
                }

                HStack(spacing: 8) {
                    if let slug = item.linkedProjectSlug,
                       let runID = item.linkedRunID,
                       let folder = item.linkedRunFolderName,
                       let title = item.linkedRunTitle {
                        Button {
                            let ref = DesktopRunReference(
                                projectID: slug,
                                projectSlug: slug,
                                projectName: slug,
                                runID: runID,
                                runFolderName: folder,
                                runTitle: title
                            )
                            onOpenRunInspector(ref)
                        } label: {
                            Label("Linked Run: \(title) (Inspect)", systemImage: "doc.text.magnifyingglass")
                        }
                        .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, compact: true))

                        ObsidianActionButton(title: "Unlink", symbol: "link.badge.plus", tint: ObsidianPalette.amber, compact: true) {
                            benchStore.unlinkRun(id: item.id)
                        }
                        .help("Clear linked run")
                    }

                    ObsidianDropdownMenuButton(
                        title: "Link Run…",
                        symbol: "link",
                        tint: ObsidianPalette.cyan,
                        compact: true,
                        menuTitle: "Link Run",
                        minWidth: 260
                    ) {
                        var items: [ObsidianContextMenuItem] = []
                        if let active = workspaceManager.activeRun ?? workspaceManager.selectedRun {
                            items.append(
                                .action(
                                    id: "pt.linkActive.\(active.id)",
                                    title: "Link Current (\(active.title))",
                                    symbol: "star.fill",
                                    tint: ObsidianPalette.emerald
                                ) {
                                    benchStore.linkRun(id: item.id, project: workspaceManager.activeProject, run: active)
                                }
                            )
                            items.append(.divider(id: "pt.linkDiv"))
                        }
                        for pair in workspaceManager.allProjectRuns().prefix(12) {
                            items.append(
                                .action(
                                    id: "pt.link.\(pair.project.id).\(pair.run.id)",
                                    title: "\(pair.project.name) · \(pair.run.title)",
                                    symbol: "play.rectangle"
                                ) {
                                    benchStore.linkRun(id: item.id, project: pair.project, run: pair.run)
                                }
                            )
                        }
                        return items
                    }
                }
            }
            .padding(14)
        } else {
            Text("Select or create a prompt to test Sherman St capabilities.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
