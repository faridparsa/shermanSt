import SwiftUI

struct MountedVolumesView: View {
    @Bindable var model: MountedVolumeBrowserModel
    @ObservedObject private var scopeStore = ScopedProfileStore.shared
    @ObservedObject private var scopeState = ProfileScopeUIState.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("// MOUNTED VOLUMES")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(ObsidianPalette.cyan)
                    Text("Metadata-only browsing. File contents are never opened or read.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    Task { await model.refreshVolumes() }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                }
                .buttonStyle(.obsidian(compact: true))
                .disabled(model.isRefreshing || model.isScanning || model.isRequestingApproval)
                .help("Refresh eligible mounted volumes under /Volumes")
                .accessibilityIdentifier("mountedVolumes.refresh")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color.white.opacity(0.02))

            Divider().overlay(Color.white.opacity(0.08))

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("// ELIGIBLE MOUNTED VOLUMES (\(model.volumes.count))")
                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                            .foregroundStyle(.secondary)

                        if model.volumes.isEmpty {
                            HStack(spacing: 8) {
                                Image(systemName: "externaldrive.badge.questionmark")
                                    .foregroundStyle(ObsidianPalette.cyan.opacity(0.75))
                                Text(model.isRefreshing ? "Refreshing mounted-volume inventory…" : "No eligible mounted volumes found under /Volumes.")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.black.opacity(0.24), in: RoundedRectangle(cornerRadius: 8))
                            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.white.opacity(0.07), lineWidth: 1))
                        } else {
                            LazyVStack(spacing: 8) {
                                ForEach(model.volumes, id: \.generation) { volume in
                                    HStack(spacing: 12) {
                                        VStack(alignment: .leading, spacing: 4) {
                                            HStack(spacing: 6) {
                                                Image(systemName: "externaldrive.fill")
                                                    .font(.caption)
                                                    .foregroundStyle(ObsidianPalette.teal)
                                                Text(URL(fileURLWithPath: volume.identity.mountPath).lastPathComponent)
                                                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                                                Text(volume.identity.filesystemType.uppercased())
                                                    .font(.system(size: 8, weight: .bold, design: .monospaced))
                                                    .foregroundStyle(ObsidianPalette.cyan)
                                                    .padding(.horizontal, 5)
                                                    .padding(.vertical, 1)
                                                    .background(ObsidianPalette.cyan.opacity(0.12), in: Capsule())
                                            }
                                            Text(volume.identity.mountPath)
                                                .font(.system(size: 10, design: .monospaced))
                                                .foregroundStyle(.secondary)
                                            HStack(spacing: 10) {
                                                Text("Gen \(volume.generation.uuidString.prefix(8))")
                                                Text("Encryption: " + (volume.isEncrypted.map { $0 ? "encrypted" : "not encrypted" } ?? "unknown"))
                                                    .accessibilityIdentifier("mountedVolumes.encryption.\(volume.generation.uuidString)")
                                                Text("Read-only mount: " + (volume.isReadOnly.map { $0 ? "yes" : "no" } ?? "unknown"))
                                                    .accessibilityIdentifier("mountedVolumes.readOnly.\(volume.generation.uuidString)")
                                            }
                                            .font(.system(size: 9, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                        }
                                        Spacer()
                                        if let volUUID = volume.identity.volumeUUID, !volUUID.isEmpty {
                                            let currentProfile = scopeStore.profile(for: scopeState.selectedScopeID)
                                            let isVolumeAllowed = currentProfile.isMountedVolumeAllowed(volUUID)
                                            HStack(spacing: 5) {
                                                Text("Allow Pair")
                                                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                                    .foregroundStyle(isVolumeAllowed ? ObsidianPalette.emerald : .secondary)
                                                ObsidianToggleSwitch(
                                                    isOn: Binding(
                                                        get: { isVolumeAllowed },
                                                        set: { enabled in
                                                            scopeStore.mutateProfile(for: scopeState.selectedScopeID) { profile in
                                                                profile.allowedMountedVolumeIDs.removeAll { $0.caseInsensitiveCompare(volUUID) == .orderedSame }
                                                                if enabled {
                                                                    profile.allowedMountedVolumeIDs.append(volUUID)
                                                                }
                                                            }
                                                        }
                                                    ),
                                                    tint: ObsidianPalette.emerald
                                                )
                                            }
                                            .help("Allow or block mounted volume '\(volUUID)' for \(scopeState.selectedScopeID.description)")
                                        }
                                        Button {
                                            model.selectVolume(volume)
                                            Task { await model.scanSelectedVolume() }
                                        } label: {
                                            if model.isScanning && model.selectedGeneration == volume.generation {
                                                ProgressView()
                                                    .controlSize(.small)
                                            } else {
                                                Label("Scan Metadata", systemImage: "folder.badge.gearshape")
                                                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                            }
                                        }
                                        .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, prominent: true, compact: true))
                                        .disabled(model.isScanning || model.isRefreshing || model.isRequestingApproval)
                                        .help("Scan directory metadata on this volume without opening file contents")
                                        .accessibilityIdentifier("mountedVolumes.scan.\(volume.generation.uuidString)")
                                    }
                                    .padding(10)
                                    .background(Color.black.opacity(0.28), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(ObsidianPalette.teal.opacity(0.24), lineWidth: 1))
                                }
                            }
                        }
                    }

                    if let snapshot = model.snapshot {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text("// METADATA SNAPSHOT · \(snapshot.itemCount) ENTRIES")
                                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                                    .foregroundStyle(ObsidianPalette.cyan)
                                Spacer()
                                Text(Self.byteCount(snapshot.totalBytes))
                                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }

                            LazyVStack(spacing: 5) {
                                ForEach(snapshot.targets, id: \.pathComponents) { target in
                                    Toggle(isOn: Binding(
                                        get: { model.isSelectedOrCovered(target.pathComponents) },
                                        set: { model.setSelected(target.pathComponents, selected: $0) }
                                    )) {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(target.pathComponents.joined(separator: "/"))
                                                .font(.system(size: 11, design: .monospaced))
                                                .textSelection(.enabled)
                                            HStack(spacing: 8) {
                                                Text(target.kind == .directory ? "Folder" : "File")
                                                if target.kind == .regularFile {
                                                    Text(Self.byteCount(target.logicalSize))
                                                }
                                                Text("Links: \(target.linkCount)")
                                            }
                                            .font(.system(size: 9, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                        }
                                        .padding(.leading, CGFloat(max(0, target.pathComponents.count - 1)) * 10)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .contentShape(Rectangle())
                                    }
                                    .toggleStyle(.obsidian(tint: ObsidianPalette.cyan))
                                    .disabled(model.isCoveredBySelectedAncestor(target.pathComponents) || model.isRequestingApproval)
                                    .padding(7)
                                    .background(Color.black.opacity(0.24), in: RoundedRectangle(cornerRadius: 7))
                                    .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.white.opacity(0.07), lineWidth: 1))
                                    .accessibilityIdentifier("mountedVolumes.target.\(target.pathComponents.joined(separator: "/"))")
                                }
                            }

                            Text("Selecting a folder includes every descendant in the approval manifest. Symlinks, special files, mountpoints, and incomplete scans fail closed.")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(12)
            }

            if let status = model.statusMessage {
                HStack(spacing: 6) {
                    Image(systemName: "info.circle")
                        .font(.caption2)
                        .foregroundStyle(ObsidianPalette.amber)
                    Text(status)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .accessibilityIdentifier("mountedVolumes.status")
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(ObsidianPalette.amber.opacity(0.08))
            }

            Divider().overlay(Color.white.opacity(0.08))

            HStack {
                Text("SELECTED ROOTS: \(model.selectedPaths.count)")
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    Task { await model.requestPermanentDeletionApproval() }
                } label: {
                    Label("Request Deletion Approval", systemImage: "checkmark.shield")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                }
                .buttonStyle(.obsidian(tint: ObsidianPalette.amber, prominent: true, compact: true))
                .disabled(model.snapshot == nil || model.selectedPaths.isEmpty || model.isRequestingApproval || model.isScanning)
                .help("Queue selected metadata roots for explicit local approval")
                .accessibilityIdentifier("mountedVolumes.requestApproval")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color.white.opacity(0.02))
        }
        .background(ObsidianPalette.terminalBg.opacity(0.45))
        .task { await model.refreshVolumes() }
    }

    private static func byteCount(_ value: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: value), countStyle: .file)
    }
}
