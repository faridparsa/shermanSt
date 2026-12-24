import AppKit
import ShermanStCore
import SwiftUI

@MainActor
private final class AccessSectionModel: ObservableObject {
    enum Tab: String, CaseIterable, Identifiable {
        case foldersAndDrives = "Folders & Drives"
        case sensitiveGrants = "Sensitive Grants"
        case allowedApps = "Allowed Apps"
        case sensitiveDenylist = "Sensitive-App Denylist"

        var id: String { rawValue }

        var symbolName: String {
            switch self {
            case .foldersAndDrives: return "externaldrive.connected.to.line.below"
            case .sensitiveGrants: return "key.horizontal"
            case .allowedApps: return "app.badge.checkmark"
            case .sensitiveDenylist: return "hand.raised.shield.fill"
            }
        }
    }

    @Published var selectedTab: Tab = .foldersAndDrives
    @Published var projectSlugDraft: String = ""
    @Published var showCustomProjectField: Bool = false
    @Published var deniedPathPatternDraft: String = ""
}

/// Unified Obsidian-styled access manager combining Pair-Scoped Folders & Drives,
/// 30-day Sensitive Grants, `app.open` Allowed Apps, and Sensitive-App Denylist.
struct AccessView: View {
    let mountedVolumeBrowserModel: MountedVolumeBrowserModel
    let grantInventoryModel: SensitiveGrantInventoryModel
    var projectWorkspaceManager: ProjectWorkspaceManager? = nil
    @ObservedObject private var scopeStore = ScopedProfileStore.shared
    @ObservedObject private var scopeState = ProfileScopeUIState.shared
    @StateObject private var tabModel = AccessSectionModel()
    @StateObject private var appsModel = AppsSettingsModel()

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "folder.badge.gearshape")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(ObsidianPalette.emerald)
                    Text("// ACCESS CONTROL")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(ObsidianPalette.emerald)
                    Spacer()
                    Text("PAIR-ISOLATED")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundStyle(ObsidianPalette.cyan)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(ObsidianPalette.cyan.opacity(0.12), in: Capsule())
                        .overlay(Capsule().strokeBorder(ObsidianPalette.cyan.opacity(0.32), lineWidth: 1))
                }

                ProfileScopeSelectorBar(compact: true, showLifecycleActions: true)

                HStack(spacing: 6) {
                    ForEach(AccessSectionModel.Tab.allCases) { tab in
                        let isSelected = (tabModel.selectedTab == tab)
                        Button {
                            tabModel.selectedTab = tab
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: tab.symbolName)
                                    .font(.system(size: 10))
                                Text(tab.rawValue)
                                    .font(.system(size: 10, weight: isSelected ? .bold : .medium, design: .monospaced))
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                            .foregroundStyle(isSelected ? ObsidianPalette.cyan : .secondary)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .contentShape(Rectangle())
                            .background(isSelected ? ObsidianPalette.cyan.opacity(0.14) : ObsidianPalette.subtleFill, in: Capsule())
                            .overlay(
                                Capsule().strokeBorder(
                                    isSelected ? ObsidianPalette.cyan.opacity(0.42) : ObsidianPalette.hoverFill,
                                    lineWidth: 1
                                )
                            )
                        }
                        .buttonStyle(.plain)
                        .focusEffectDisabled()
                        .help("Switch to \(tab.rawValue)")
                    }
                    Spacer()
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(ObsidianPalette.subtleFill)

            Divider()
                .overlay(ObsidianPalette.cyan.opacity(0.18))

            switch tabModel.selectedTab {
            case .foldersAndDrives:
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        pairFoldersAndProjectsSection
                        MountedVolumesView(model: mountedVolumeBrowserModel)
                    }
                    .padding(12)
                    .padding(.bottom, 76)
                }
                .background(ObsidianPalette.terminalBg.opacity(0.45))

            case .sensitiveGrants:
                SensitiveGrantInventoryView(model: grantInventoryModel)

            case .allowedApps:
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        ObsidianGroupCard(title: "Screenshot, VM Files & File Bridge (Active Pair)", tint: ObsidianPalette.cyan) {
                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Redact non-allowlisted apps in screenshots")
                                        .font(.caption.weight(.semibold))
                                    Text("Masks non-allowlisted open windows from screen.capture on Host Mac & Virtual Display.")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                ObsidianToggleSwitch(
                                    isOn: Binding(
                                        get: { appsModel.redactNonAllowlistedAppsInScreenshots },
                                        set: { appsModel.updateRedactNonAllowlistedApps($0) }
                                    ),
                                    tint: ObsidianPalette.cyan
                                )
                            }

                            Divider().overlay(ObsidianPalette.hairline)

                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Target-scoped file.* in Agent VM")
                                        .font(.caption.weight(.semibold))
                                    Text("Routes file.list, file.read, file.write, and file.move_to_trash strictly into the VM guest pinned root.")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                ObsidianToggleSwitch(
                                    isOn: Binding(
                                        get: { appsModel.targetScopedFilesInAgentVM },
                                        set: { appsModel.updateTargetScopedFilesInAgentVM($0) }
                                    ),
                                    tint: ObsidianPalette.emerald
                                )
                            }

                            Divider().overlay(ObsidianPalette.hairline)

                            HStack(spacing: 18) {
                                HStack(spacing: 8) {
                                    Text("Bridge Push")
                                        .font(.caption.weight(.semibold))
                                    ObsidianToggleSwitch(
                                        isOn: Binding(
                                            get: { appsModel.bridgePushEnabled },
                                            set: { appsModel.setBridgePushEnabled($0) }
                                        ),
                                        tint: ObsidianPalette.teal
                                    )
                                }
                                HStack(spacing: 8) {
                                    Text("Bridge Pull")
                                        .font(.caption.weight(.semibold))
                                    ObsidianToggleSwitch(
                                        isOn: Binding(
                                            get: { appsModel.bridgePullEnabled },
                                            set: { appsModel.setBridgePullEnabled($0) }
                                        ),
                                        tint: ObsidianPalette.teal
                                    )
                                }
                                Spacer()
                            }
                        }
                        AllowedAppsSectionView(model: appsModel)
                    }
                    .padding(14)
                    .padding(.bottom, 76)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .background(ObsidianPalette.terminalBg.opacity(0.45))
                .onAppear {
                    appsModel.reload()
                }

            case .sensitiveDenylist:
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        SensitiveAppDenylistSectionView(model: appsModel)
                    }
                    .padding(14)
                    .padding(.bottom, 76)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .background(ObsidianPalette.terminalBg.opacity(0.45))
                .onAppear {
                    appsModel.reload()
                }
            }
        }
        .background(ObsidianPalette.canvas.opacity(0.65))
        .onReceive(NotificationCenter.default.publisher(for: ObsidianDesktopStore.accessTabDidChangeNotification)) { note in
            if let raw = note.userInfo?["tabRaw"] as? String,
               let tab = AccessSectionModel.Tab(rawValue: raw) {
                tabModel.selectedTab = tab
            }
        }
    }

    @ViewBuilder
    private var pairFoldersAndProjectsSection: some View {
        let _ = scopeStore.revision
        let scopeID = scopeState.selectedScopeID
        let profile = scopeStore.profile(for: scopeID)

        ObsidianGroupCard(title: "Folder, Project & Deny Grants (Active Pair)", tint: ObsidianPalette.emerald) {
            Text("Only folders, projects, and mounted volumes explicitly listed below are accessible to \(scopeStore.shortDisplayName(for: scopeID.connectionID)) on \(scopeStore.shortDisplayName(for: scopeID.targetID)).")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                ObsidianActionButton(title: "Add Read/Write Folder…", symbol: "folder.badge.plus", tint: ObsidianPalette.emerald, filled: true, compact: true) {
                    pickFolder(writeAccess: true, scopeID: scopeID)
                }
                ObsidianActionButton(title: "Add Read-Only Folder…", symbol: "folder", tint: ObsidianPalette.cyan, compact: true) {
                    pickFolder(writeAccess: false, scopeID: scopeID)
                }
                ObsidianActionButton(title: "Grant Home (~)", symbol: "house", tint: ObsidianPalette.teal, compact: true) {
                    scopeStore.mutateProfile(for: scopeID) { p in
                        let home = NSHomeDirectory()
                        if !p.readWriteFolders.contains(home) {
                            p.readWriteFolders.append(home)
                        }
                    }
                }
                Spacer()
            }

            if !profile.readWriteFolders.isEmpty {
                folderList(title: "READ / WRITE FOLDERS", folders: profile.readWriteFolders, tint: ObsidianPalette.emerald) { path in
                    scopeStore.mutateProfile(for: scopeID) { $0.readWriteFolders.removeAll { $0 == path } }
                }
            }
            if !profile.readOnlyFolders.isEmpty {
                folderList(title: "READ-ONLY FOLDERS", folders: profile.readOnlyFolders, tint: ObsidianPalette.cyan) { path in
                    scopeStore.mutateProfile(for: scopeID) { $0.readOnlyFolders.removeAll { $0 == path } }
                }
            }

            Divider().overlay(ObsidianPalette.hairline)

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text("ALLOWED PROJECT SLUGS (\(profile.allowedProjectSlugs.count))")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .lineLimit(1)
                        .foregroundStyle(.secondary)
                    Spacer()

                    if let manager = projectWorkspaceManager, !manager.projects.isEmpty {
                        ObsidianDropdownMenuButton(
                            title: "Add Project",
                            symbol: "plus",
                            tint: ObsidianPalette.emerald,
                            compact: true,
                            menuTitle: "Grant Project Access",
                            minWidth: 240
                        ) {
                            var items: [ObsidianContextMenuItem] = [
                                .section(id: "proj.sec", title: "Sherman St Projects")
                            ]
                            for project in manager.projects {
                                let granted = profile.isProjectAllowed(project.slug)
                                items.append(
                                    .action(
                                        id: "proj.\(project.slug)",
                                        title: "\(project.name) (\(project.slug))",
                                        subtitle: project.id == manager.activeProject.id ? "Currently Active in Top Bar" : nil,
                                        symbol: granted ? "folder.fill.badge.minus" : "folder.fill.badge.plus",
                                        tint: granted ? ObsidianPalette.emerald : ObsidianPalette.cyan,
                                        isChecked: granted
                                    ) {
                                        scopeStore.mutateProfile(for: scopeID) { p in
                                            if granted {
                                                p.allowedProjectSlugs.removeAll { $0 == project.slug }
                                                if p.activeProjectSlug == project.slug {
                                                    p.activeProjectSlug = p.allowedProjectSlugs.first
                                                }
                                            } else {
                                                if !p.allowedProjectSlugs.contains(project.slug) {
                                                    p.allowedProjectSlugs.append(project.slug)
                                                }
                                                if p.activeProjectSlug == nil {
                                                    p.activeProjectSlug = project.slug
                                                }
                                            }
                                        }
                                    }
                                )
                            }
                            return items
                        }
                    }

                    ObsidianActionButton(
                        title: tabModel.showCustomProjectField ? "Hide Slug" : "Custom Slug",
                        tint: .secondary,
                        compact: true
                    ) {
                        tabModel.showCustomProjectField.toggle()
                    }
                }

                if let manager = projectWorkspaceManager,
                   !profile.isProjectAllowed(manager.activeProject.slug) {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 10.5))
                            .foregroundStyle(ObsidianPalette.amber)
                        Text("Top-bar project '\(manager.activeProject.name)' is not allowed on this pair.")
                            .font(.system(size: 10, design: .monospaced))
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .foregroundStyle(ObsidianPalette.amber)
                        Spacer()
                        ObsidianActionButton(title: "Allow Current Project", tint: ObsidianPalette.amber, filled: true, compact: true) {
                            let activeSlug = manager.activeProject.slug
                            scopeStore.mutateProfile(for: scopeID) { p in
                                if !p.allowedProjectSlugs.contains(activeSlug) {
                                    p.allowedProjectSlugs.append(activeSlug)
                                }
                                p.activeProjectSlug = activeSlug
                            }
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(ObsidianPalette.amber.opacity(0.10), in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(ObsidianPalette.amber.opacity(0.32), lineWidth: 1))
                }

                if !profile.allowedProjectSlugs.isEmpty {
                    ForEach(profile.allowedProjectSlugs, id: \.self) { slug in
                        let displayName = projectWorkspaceManager?.projects.first(where: { $0.slug == slug })?.name
                        HStack(spacing: 8) {
                            Text(displayName.map { "\($0) (\(slug))" } ?? slug)
                                .font(.system(size: 10.5, design: .monospaced))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            if profile.activeProjectSlug == slug {
                                Text("ACTIVE")
                                    .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                                    .lineLimit(1)
                                    .foregroundStyle(ObsidianPalette.emerald)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(ObsidianPalette.emerald.opacity(0.14), in: Capsule())
                            } else {
                                ObsidianActionButton(title: "Set Active", tint: ObsidianPalette.cyan, compact: true) {
                                    scopeStore.mutateProfile(for: scopeID) { $0.activeProjectSlug = slug }
                                }
                            }
                            ObsidianActionButton(title: "Remove", symbol: "trash", tint: ObsidianPalette.crimson, compact: true) {
                                scopeStore.mutateProfile(for: scopeID) { p in
                                    p.allowedProjectSlugs.removeAll { $0 == slug }
                                    if p.activeProjectSlug == slug { p.activeProjectSlug = p.allowedProjectSlugs.first }
                                }
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(ObsidianPalette.subtleFill, in: RoundedRectangle(cornerRadius: 6))
                    }
                } else {
                    Text("No projects granted to this pair yet.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                if tabModel.showCustomProjectField || (projectWorkspaceManager?.projects.isEmpty ?? true) {
                    HStack(spacing: 8) {
                        TextField("Custom project slug (e.g., default)", text: $tabModel.projectSlugDraft)
                            .textFieldStyle(.obsidian(accent: ObsidianPalette.emerald))
                        ObsidianActionButton(title: "Allow Slug", symbol: "plus", tint: ObsidianPalette.emerald, compact: true) {
                            let slug = tabModel.projectSlugDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !slug.isEmpty else { return }
                            scopeStore.mutateProfile(for: scopeID) { p in
                                if !p.allowedProjectSlugs.contains(slug) { p.allowedProjectSlugs.append(slug) }
                                if p.activeProjectSlug == nil { p.activeProjectSlug = slug }
                            }
                            tabModel.projectSlugDraft = ""
                        }
                    }
                }
            }

            Divider().overlay(ObsidianPalette.hairline)

            VStack(alignment: .leading, spacing: 6) {
                Text("DENIED PATH PATTERNS (\(profile.deniedPathPatterns.count))")
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundStyle(ObsidianPalette.crimson)
                ForEach(profile.deniedPathPatterns, id: \.self) { pattern in
                    HStack {
                        Text(pattern)
                            .font(.system(size: 10.5, design: .monospaced))
                        Spacer()
                        ObsidianActionButton(title: "Remove", symbol: "trash", tint: ObsidianPalette.crimson, compact: true) {
                            scopeStore.mutateProfile(for: scopeID) { $0.deniedPathPatterns.removeAll { $0 == pattern } }
                        }
                    }
                }
                HStack(spacing: 8) {
                    TextField("Deny pattern (e.g., ~/.ssh or *.pem)", text: $tabModel.deniedPathPatternDraft)
                        .textFieldStyle(.obsidian(accent: ObsidianPalette.crimson))
                    ObsidianActionButton(title: "Add Deny Rule", symbol: "xmark.shield", tint: ObsidianPalette.crimson, compact: true) {
                        let pattern = tabModel.deniedPathPatternDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !pattern.isEmpty else { return }
                        scopeStore.mutateProfile(for: scopeID) { p in
                            if !p.deniedPathPatterns.contains(pattern) { p.deniedPathPatterns.append(pattern) }
                        }
                        tabModel.deniedPathPatternDraft = ""
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func folderList(title: String, folders: [String], tint: Color, onRemove: @escaping (String) -> Void) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .foregroundStyle(tint)
            ForEach(folders, id: \.self) { folder in
                HStack {
                    Text(folder)
                        .font(.system(size: 10.5, design: .monospaced))
                        .lineLimit(1)
                    Spacer()
                    ObsidianActionButton(title: "Remove", symbol: "trash", tint: ObsidianPalette.crimson, compact: true) {
                        onRemove(folder)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(ObsidianPalette.subtleFill, in: RoundedRectangle(cornerRadius: 6))
            }
        }
    }

    private func pickFolder(writeAccess: Bool, scopeID: ProfileScopeID) {
        let panel = NSOpenPanel()
        panel.title = writeAccess ? "Grant Read/Write Folder" : "Grant Read-Only Folder"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let path = url.standardizedFileURL.path
        scopeStore.mutateProfile(for: scopeID) { profile in
            if writeAccess {
                if !profile.readWriteFolders.contains(path) { profile.readWriteFolders.append(path) }
            } else {
                if !profile.readOnlyFolders.contains(path) { profile.readOnlyFolders.append(path) }
            }
        }
    }
}
