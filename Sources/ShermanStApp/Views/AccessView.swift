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
}

/// Unified Obsidian-styled access manager combining Folders & Drives,
/// 30-day Sensitive Grants, and `app.open` Allowed Apps (, ).
struct AccessView: View {
    let mountedVolumeBrowserModel: MountedVolumeBrowserModel
    let grantInventoryModel: SensitiveGrantInventoryModel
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
                    Text("LOCAL BOUNDARY")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundStyle(ObsidianPalette.cyan)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(ObsidianPalette.cyan.opacity(0.12), in: Capsule())
                        .overlay(Capsule().strokeBorder(ObsidianPalette.cyan.opacity(0.32), lineWidth: 1))
                }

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
                            .background(isSelected ? ObsidianPalette.cyan.opacity(0.14) : Color.white.opacity(0.03), in: Capsule())
                            .overlay(
                                Capsule().strokeBorder(
                                    isSelected ? ObsidianPalette.cyan.opacity(0.42) : Color.white.opacity(0.08),
                                    lineWidth: 1
                                )
                            )
                        }
                        .buttonStyle(.plain)
                        .help("Switch to \(tab.rawValue)")
                    }
                    Spacer()
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(Color.white.opacity(0.02))

            Divider()
                .overlay(ObsidianPalette.cyan.opacity(0.18))

            switch tabModel.selectedTab {
            case .foldersAndDrives:
                MountedVolumesView(model: mountedVolumeBrowserModel)
            case .sensitiveGrants:
                SensitiveGrantInventoryView(model: grantInventoryModel)
            case .allowedApps:
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        ObsidianGroupCard(title: "Screenshot & Agent File Isolation", tint: ObsidianPalette.cyan) {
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

                            Divider().overlay(Color.white.opacity(0.08))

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
                        }
                        AllowedAppsSectionView(model: appsModel)
                    }
                    .padding(14)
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
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .background(ObsidianPalette.terminalBg.opacity(0.45))
                .onAppear {
                    appsModel.reload()
                }
            }
        }
        .background(ObsidianPalette.canvas.opacity(0.65))
    }
}
