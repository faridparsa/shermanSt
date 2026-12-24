import SwiftUI
import ShermanStCore

@MainActor
private final class NewGrantSheetModel: ObservableObject {
    @Published var isPresented = false
    @Published var category: SensitiveDataCategory = .password
    @Published var rootIdentifier = "home"
    @Published var relativePath = ""
    @Published var purpose = ""
    @Published var durationDays = 30

    func reset() {
        category = .password
        rootIdentifier = "home"
        relativePath = ""
        purpose = ""
        durationDays = 30
    }
}

struct SensitiveGrantInventoryView: View {
    let model: SensitiveGrantInventoryModel
    @StateObject private var sheetModel = NewGrantSheetModel()
    @ObservedObject private var scopeStore = ScopedProfileStore.shared
    @ObservedObject private var scopeState = ProfileScopeUIState.shared

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "lock.shield.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(ObsidianPalette.emerald)
                        .padding(.top, 1)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("LOCAL & TEMPORARY (30-DAY MAX)")
                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                            .foregroundStyle(ObsidianPalette.emerald)
                        Text("Grants live only in memory inside CanonicalCommitAuthority and clear when Sherman St exits. Reading a classified secret still requires one-use disclosure approval in Approvals.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(ObsidianPalette.emerald.opacity(0.07), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(ObsidianPalette.emerald.opacity(0.24), lineWidth: 1))

                HStack(spacing: 8) {
                    Text("// GRANT INVENTORY (\(model.records.count))")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(ObsidianPalette.cyan)
                    Spacer()
                    Button {
                        sheetModel.reset()
                        sheetModel.isPresented = true
                    } label: {
                        Label("New 30-Day Grant", systemImage: "plus")
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    }
                    .buttonStyle(.obsidian(tint: ObsidianPalette.emerald, prominent: true, compact: true))
                    .help("Create a temporary local scoped folder grant (max 30 days)")

                    Button {
                        Task { await model.refresh() }
                    } label: {
                        Label("Refresh", systemImage: "arrow.clockwise")
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    }
                    .buttonStyle(.obsidian(compact: true))
                    .disabled(model.isRefreshing)
                    .help("Refresh in-memory sensitive grant inventory")
                }

                if model.records.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "checkmark.shield")
                            .font(.title2)
                            .foregroundStyle(ObsidianPalette.emerald.opacity(0.75))
                        Text("No In-Memory Grants")
                            .font(.caption.weight(.semibold))
                        Text("No sensitive-data grants are currently active. Click 'New 30-Day Grant' above to authorize scoped access to a specific folder.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 340)
                    }
                    .padding(24)
                    .frame(maxWidth: .infinity, minHeight: 160)
                    .background(ObsidianPalette.subtleFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(ObsidianPalette.hairline, lineWidth: 1))
                } else {
                    LazyVStack(spacing: 10) {
                        ForEach(model.records) { record in
                            grantCard(record)
                        }
                    }
                }

                let activeScope = scopeState.selectedScopeID
                let pairGrants = scopeStore.profile(for: activeScope).sensitiveDataGrants
                ObsidianGroupCard(title: "Active Pair Scoped Sensitive Grants (\(pairGrants.count))", tint: ObsidianPalette.teal) {
                    Text("30-day sensitive folder grants bound strictly to \(activeScope.connectionID.displayName) → \(activeScope.targetID.displayName). Other connections and targets stay locked.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    if pairGrants.isEmpty {
                        Text("No pair-scoped sensitive grants configured.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(pairGrants) { item in
                            HStack(spacing: 8) {
                                Image(systemName: item.revoked ? "xmark.shield" : "key.horizontal.fill")
                                    .foregroundStyle(item.revoked ? ObsidianPalette.crimson : ObsidianPalette.emerald)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("\(item.rootIdentifier):/\(item.pathComponents.joined(separator: "/")) · \(item.category.rawValue)")
                                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                    Text("\(item.purpose) · expires \(item.expiresAt.formatted(date: .abbreviated, time: .shortened))")
                                        .font(.system(size: 9.5, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                ObsidianActionButton(title: "Revoke", symbol: "trash", tint: ObsidianPalette.crimson, compact: true) {
                                    scopeStore.mutateProfile(for: activeScope) { profile in
                                        profile.sensitiveDataGrants.removeAll { $0.id == item.id }
                                    }
                                }
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                            .background(ObsidianPalette.subtleFill, in: RoundedRectangle(cornerRadius: 7))
                        }
                    }
                }

                if let statusMessage = model.statusMessage {
                    HStack(spacing: 6) {
                        Image(systemName: "info.circle")
                            .font(.caption2)
                            .foregroundStyle(ObsidianPalette.amber)
                        Text(statusMessage)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(ObsidianPalette.amber.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
                }
            }
            .padding(12)
            .padding(.bottom, 76)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(ObsidianPalette.terminalBg.opacity(0.45))
        .task {
            await model.refresh()
        }
        .onChange(of: sheetModel.isPresented) { _, presented in
            if presented {
                ObsidianFloatingWindowRegistry.shared.present(
                    id: "sensitive-grant-create",
                    title: "Create Sensitive-Data Grant",
                    subtitle: "UTILITY WINDOW",
                    symbolName: "key.horizontal.fill",
                    accentColor: ObsidianPalette.emerald,
                    defaultSize: CGSize(width: 480, height: 430),
                    minSize: CGSize(width: 440, height: 370),
                    onDidClose: {
                        sheetModel.isPresented = false
                    }
                ) { closeFn in
                    VStack(alignment: .leading, spacing: 14) {
                        HStack(spacing: 8) {
                            Image(systemName: "key.horizontal.fill")
                                .foregroundStyle(ObsidianPalette.emerald)
                            Text("// CREATE SCOPED SENSITIVE-DATA GRANT")
                                .font(.system(size: 11, weight: .bold, design: .monospaced))
                                .foregroundStyle(ObsidianPalette.emerald)
                        }
                        Text("Grants are created locally only, expire automatically in at most 30 days, and never bypass per-secret disclosure approval.")
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        VStack(alignment: .leading, spacing: 10) {
                            ObsidianSegmentedControl(
                                options: [SensitiveDataCategory.password, SensitiveDataCategory.privateKey],
                                selection: $sheetModel.category,
                                label: { (category: SensitiveDataCategory) -> String in
                                    category == .password ? "Password / Credentials" : "Private Key"
                                },
                                tint: ObsidianPalette.emerald
                            )

                            TextField("Root ID (e.g. home)", text: $sheetModel.rootIdentifier)
                                .textFieldStyle(.obsidian(accent: ObsidianPalette.emerald))
                                .font(.system(size: 11, design: .monospaced))

                            TextField("Relative Folder Path (e.g. Documents/Vault)", text: $sheetModel.relativePath)
                                .textFieldStyle(.obsidian(accent: ObsidianPalette.emerald))
                                .font(.system(size: 11, design: .monospaced))

                            TextField("Purpose (e.g. Local debugging)", text: $sheetModel.purpose)
                                .textFieldStyle(.obsidian(accent: ObsidianPalette.emerald, monospaced: false))
                                .font(.caption)

                            Stepper("Duration: \(sheetModel.durationDays) days", value: $sheetModel.durationDays, in: 1...30)
                                .font(.caption)
                        }
                        .padding(12)
                        .background(ObsidianPalette.subtleFill, in: RoundedRectangle(cornerRadius: 10))
                        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(ObsidianPalette.hairline, lineWidth: 1))

                        HStack {
                            Spacer()
                            Button("Cancel") {
                                sheetModel.isPresented = false
                                closeFn()
                            }
                            .buttonStyle(.obsidian(compact: true))
                            Button("Create Grant") {
                                let category = sheetModel.category
                                let rootID = sheetModel.rootIdentifier
                                let path = sheetModel.relativePath
                                let purpose = sheetModel.purpose
                                let days = sheetModel.durationDays
                                Task {
                                    let ok = await model.createLocalGrant(
                                        category: category,
                                        rootIdentifier: rootID,
                                        relativePath: path,
                                        purpose: purpose,
                                        durationDays: days
                                    )
                                    let comps = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
                                    if !comps.isEmpty {
                                        let now = Date()
                                        let clampedDays = min(max(1, days), 30)
                                        let scopedEntry = PersistedSensitiveGrant(
                                            category: category,
                                            rootIdentifier: rootID.trimmingCharacters(in: .whitespacesAndNewlines),
                                            pathComponents: comps,
                                            purpose: purpose.trimmingCharacters(in: .whitespacesAndNewlines),
                                            createdAt: now,
                                            expiresAt: now.addingTimeInterval(Double(clampedDays) * 86_400)
                                        )
                                        scopeStore.mutateProfile(for: scopeState.selectedScopeID) { profile in
                                            profile.sensitiveDataGrants.append(scopedEntry)
                                        }
                                    }
                                    if ok {
                                        sheetModel.isPresented = false
                                        closeFn()
                                    }
                                }
                            }
                            .buttonStyle(.obsidian(tint: ObsidianPalette.emerald, prominent: true, compact: true))
                        }
                    }
                    .padding(20)
                    .background(ObsidianPalette.canvas)
                    .preferredColorScheme(ShermanStThemeStore.shared.preferredColorScheme)
                }
            } else {
                ObsidianFloatingWindowRegistry.shared.close(id: "sensitive-grant-create")
            }
        }
        .confirmationDialog(
            "Revoke this sensitive-data grant?",
            isPresented: Binding(
                get: { model.isShowingRevocationConfirmation },
                set: { if !$0 { model.cancelRevocationRequest() } }
            ),
            titleVisibility: .visible
        ) {
            Button("Revoke Grant", role: .destructive) {
                guard let grantID = model.takePendingRevocationID() else { return }
                Task { await model.revoke(grantID: grantID) }
            }
            Button("Cancel", role: .cancel) {
                model.cancelRevocationRequest()
            }
        } message: {
            Text("Revocation takes effect in the local grant store and cancels registered operations. It cannot be undone.")
        }
    }

    @ViewBuilder
    private func grantCard(_ record: SensitiveGrantRecord) -> some View {
        let status = model.status(for: record)
        let statusColor: Color = (status == .active) ? ObsidianPalette.emerald : .secondary

        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Label(record.grant.category.rawValue.capitalized, systemImage: "key.horizontal")
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundStyle(ObsidianPalette.cyan)
                Spacer()
                Label(status.rawValue.uppercased(), systemImage: status.symbol)
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundStyle(statusColor)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(statusColor.opacity(0.14), in: Capsule())
            }

            HStack(spacing: 12) {
                metadataChip("SCOPE", value: record.grant.folder.rootIdentifier)
                metadataChip("PATH", value: "/" + record.grant.folder.pathComponents.joined(separator: "/"))
            }

            metadataChip("PURPOSE", value: record.grant.purpose)

            HStack(spacing: 12) {
                Text("Created: \(record.grant.createdAt.formatted(date: .abbreviated, time: .shortened))")
                Text("Expires: \(record.grant.expiresAt.formatted(date: .abbreviated, time: .shortened))")
                Spacer()
                Button(role: .destructive) {
                    model.requestRevocation(for: record.id)
                } label: {
                    Label("Revoke", systemImage: "xmark.shield")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                }
                .buttonStyle(.obsidian(tint: ObsidianPalette.crimson, compact: true))
                .disabled(status == .revoked || status == .expired)
                .help("Immediately revoke this temporary grant")
            }
            .font(.system(size: 9, design: .monospaced))
            .foregroundStyle(.secondary)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.black.opacity(0.28), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(statusColor.opacity(0.24), lineWidth: 1))
    }

    private func metadataChip(_ title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 8, weight: .bold, design: .monospaced))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 10, design: .monospaced))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
