import AppKit
import ShermanStCore
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Export Sheet View Model & View

@MainActor
final class SettingsExportSheetModel: ObservableObject {
    @Published var mode: SettingsBundleMode = .personal
    @Published var encryptWithPassphrase: Bool = false
    @Published var passphrase: String = ""
    @Published var confirmPassphrase: String = ""
    @Published var errorMessage: String?

    var validationError: String? {
        guard encryptWithPassphrase else { return nil }
        if passphrase.isEmpty {
            return "Enter a passphrase to encrypt this .ssconfig.enc bundle."
        }
        if passphrase != confirmPassphrase {
            return "Passphrases do not match."
        }
        return nil
    }

    var canExport: Bool {
        validationError == nil
    }
}

struct SettingsBundleExportSheet: View {
    @ObservedObject var coordinator: SettingsBundleCoordinator
    @ObservedObject var themeStore: ShermanStThemeStore
    var onClose: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss

    @StateObject private var model = SettingsExportSheetModel()

    private func closeWindow() {
        if let onClose { onClose() } else { dismiss() }
    }

    var body: some View {
        ZStack {
            ObsidianTechnicalGridBackground(themeStore: themeStore)

            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 12) {
                    TintedIconBadge(systemName: "square.and.arrow.up.fill", color: ObsidianPalette.cyan, size: 32)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("// SETTINGS EXPORT")
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(ObsidianPalette.cyan)
                        Text("Export Settings Bundle")
                            .font(.title3.weight(.semibold))
                    }
                    Spacer()
                    if onClose == nil {
                        ObsidianActionButton(title: "Close", tint: .secondary, compact: true) {
                            closeWindow()
                        }
                    }
                }

                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        ThemedSurfaceCard(themeStore: themeStore) {
                            VStack(alignment: .leading, spacing: 10) {
                                Text("EXPORT MODE")
                                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                    .foregroundStyle(.secondary)

                                ObsidianRadioGroup(
                                    options: SettingsBundleMode.allCases,
                                    selection: $model.mode,
                                    label: { $0 == .personal ? "Personal Backup" : "Shareable Preset" },
                                    tint: ObsidianPalette.cyan,
                                    equalWidth: true
                                )

                                Text(model.mode == .personal
                                     ? "Preserves your local folder rules, mounted volume references, project bindings, routing, themes, Atmosphere, and configurable shortcuts."
                                     : "Strips local folder paths, volume UUIDs, project slugs, SSH hostnames, VM identifiers, and SSH agent forwarding so the preset can be shared safely.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }

                        ThemedSurfaceCard(themeStore: themeStore) {
                            VStack(alignment: .leading, spacing: 10) {
                                HStack(spacing: 10) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("Encrypt with passphrase (.ssconfig.enc)")
                                            .font(.subheadline.weight(.semibold))
                                        Text("Uses PBKDF2-HMAC-SHA256 + AES-GCM authenticated encryption.")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    ObsidianToggleSwitch(isOn: $model.encryptWithPassphrase, tint: ObsidianPalette.emerald)
                                }

                                if model.encryptWithPassphrase {
                                    SecureField("Passphrase", text: $model.passphrase)
                                        .textFieldStyle(.obsidian(accent: ObsidianPalette.emerald))
                                    SecureField("Confirm passphrase", text: $model.confirmPassphrase)
                                        .textFieldStyle(.obsidian(accent: ObsidianPalette.emerald))
                                }
                            }
                        }

                        ThemedSurfaceCard(themeStore: themeStore) {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("INCLUDED & EXCLUDED")
                                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                    .foregroundStyle(ObsidianPalette.amber)
                                Text("Included: Desktop themes, Atmosphere config, configurable shortcuts, Display & VM preset defaults, connection routing, and per-pair rules.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                                Text("Never exported: HTTP bearer tokens, tunnel secrets, SSH private keys, passwords, active one-use approval tokens, VM disk binaries, sensitive-data grants, or macOS TCC permissions.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }

                        if let err = model.errorMessage ?? model.validationError {
                            HStack(spacing: 8) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(ObsidianPalette.amber)
                                Text(err)
                                    .font(.caption)
                                    .foregroundStyle(ObsidianPalette.amber)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(ObsidianPalette.amber.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
                            .overlay(RoundedRectangle(cornerRadius: 8).stroke(ObsidianPalette.amber.opacity(0.32), lineWidth: 1))
                        }
                    }
                }

                HStack {
                    Spacer()
                    ObsidianActionButton(title: "Cancel", tint: .secondary) {
                        closeWindow()
                    }
                    ObsidianActionButton(
                        title: model.encryptWithPassphrase ? "Save .ssconfig.enc…" : "Save .ssconfig…",
                        symbol: "square.and.arrow.down",
                        tint: ObsidianPalette.cyan,
                        filled: true
                    ) {
                        presentSavePanel()
                    }
                    .disabled(!model.canExport)
                }
            }
            .padding(20)
        }
        .frame(minWidth: 520, idealWidth: 580, maxWidth: .infinity, minHeight: 420, idealHeight: 560, maxHeight: .infinity)
        .preferredColorScheme(ShermanStThemeStore.shared.preferredColorScheme)
    }

    private func presentSavePanel() {
        model.errorMessage = nil
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        let ext = model.encryptWithPassphrase ? "ssconfig.enc" : "ssconfig"
        let stamp = Self.filenameTimestamp()
        panel.nameFieldStringValue = "shermanst-\(model.mode.rawValue)-\(stamp).\(ext)"
        if let ssconfigType = UTType(filenameExtension: model.encryptWithPassphrase ? "enc" : "ssconfig") {
            panel.allowedContentTypes = [ssconfigType, .json]
        } else {
            panel.allowedContentTypes = [.data, .json]
        }
        panel.title = "Export Sherman St Settings"
        panel.message = "Choose where to save your \(model.mode.rawValue) settings bundle."

        guard panel.runModal() == .OK, var destinationURL = panel.url else {
            return
        }
        if model.encryptWithPassphrase {
            if !destinationURL.lastPathComponent.lowercased().hasSuffix(".ssconfig.enc") {
                if destinationURL.lastPathComponent.lowercased().hasSuffix(".ssconfig") {
                    destinationURL = destinationURL.appendingPathExtension("enc")
                } else {
                    destinationURL = destinationURL.deletingPathExtension().appendingPathExtension("ssconfig.enc")
                }
            }
        } else if !destinationURL.lastPathComponent.lowercased().hasSuffix(".ssconfig") {
            destinationURL = destinationURL.deletingPathExtension().appendingPathExtension("ssconfig")
        }

        do {
            let secret = model.encryptWithPassphrase ? model.passphrase : nil
            try coordinator.writeExport(to: destinationURL, mode: model.mode, passphrase: secret)
            closeWindow()
        } catch {
            model.errorMessage = error.localizedDescription
        }
    }

    private static func filenameTimestamp() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmm"
        return formatter.string(from: Date())
    }
}

// MARK: - Import Sheet View Model & View

@MainActor
final class SettingsImportSheetModel: ObservableObject {
    @Published var selectedFileURL: URL?
    @Published var rawFileData: Data?
    @Published var needsPassphrase: Bool = false
    @Published var passphrase: String = ""
    @Published var envelope: SettingsBundleEnvelope?
    @Published var selectedSections: Set<SettingsBundleSection> = Set(SettingsBundleSection.allCases)
    @Published var strategy: SettingsBundleImportStrategy = .merge
    @Published var diff: SettingsBundleDiff = SettingsBundleDiff(items: [])
    @Published var privilegeExpansionConfirmed: Bool = false
    @Published var errorMessage: String?

    func loadFile(from url: URL, coordinator: SettingsBundleCoordinator) {
        errorMessage = nil
        envelope = nil
        diff = SettingsBundleDiff(items: [])
        privilegeExpansionConfirmed = false
        passphrase = ""
        selectedFileURL = url

        do {
            let data = try Data(contentsOf: url)
            rawFileData = data
            if SettingsBundleCoordinator.isEncryptedBundleData(data) || url.lastPathComponent.lowercased().hasSuffix(".ssconfig.enc") {
                needsPassphrase = true
            } else {
                needsPassphrase = false
                let decoded = try coordinator.decodeBundle(data: data, passphrase: nil)
                envelope = decoded
                recomputeDiff(coordinator: coordinator)
            }
        } catch let bundleError as SettingsBundleError {
            errorMessage = bundleError.description
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func decryptAndVerify(coordinator: SettingsBundleCoordinator) {
        errorMessage = nil
        guard let data = rawFileData else { return }
        do {
            let decoded = try coordinator.decodeBundle(data: data, passphrase: passphrase)
            envelope = decoded
            needsPassphrase = false
            recomputeDiff(coordinator: coordinator)
        } catch let bundleError as SettingsBundleError {
            errorMessage = bundleError.description
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func toggleSection(_ section: SettingsBundleSection, coordinator: SettingsBundleCoordinator) {
        if selectedSections.contains(section) {
            selectedSections.remove(section)
        } else {
            selectedSections.insert(section)
        }
        privilegeExpansionConfirmed = false
        recomputeDiff(coordinator: coordinator)
    }

    func setStrategy(_ newStrategy: SettingsBundleImportStrategy, coordinator: SettingsBundleCoordinator) {
        guard strategy != newStrategy else { return }
        strategy = newStrategy
        privilegeExpansionConfirmed = false
        recomputeDiff(coordinator: coordinator)
    }

    func recomputeDiff(coordinator: SettingsBundleCoordinator) {
        guard let envelope else {
            diff = SettingsBundleDiff(items: [])
            return
        }
        diff = coordinator.previewImport(
            envelope: envelope,
            sections: selectedSections,
            strategy: strategy
        )
    }

    var canApply: Bool {
        guard envelope != nil, !selectedSections.isEmpty else { return false }
        if diff.hasPrivilegeExpansions && !privilegeExpansionConfirmed {
            return false
        }
        return true
    }
}

struct SettingsBundleImportSheet: View {
    @ObservedObject var coordinator: SettingsBundleCoordinator
    @ObservedObject var themeStore: ShermanStThemeStore
    var onClose: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss

    @StateObject private var model = SettingsImportSheetModel()

    private func closeWindow() {
        if let onClose { onClose() } else { dismiss() }
    }

    var body: some View {
        ZStack {
            ObsidianTechnicalGridBackground(themeStore: themeStore)

            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 12) {
                    TintedIconBadge(systemName: "square.and.arrow.down.fill", color: ObsidianPalette.emerald, size: 32)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("// SETTINGS IMPORT & DIFF")
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(ObsidianPalette.emerald)
                        Text("Import Settings Bundle")
                            .font(.title3.weight(.semibold))
                    }
                    Spacer()
                    ObsidianActionButton(title: "Choose File…", symbol: "doc.badge.plus", tint: ObsidianPalette.cyan, compact: true) {
                        presentOpenPanel()
                    }
                    if onClose == nil {
                        ObsidianActionButton(title: "Close", tint: .secondary, compact: true) {
                            closeWindow()
                        }
                    }
                }

                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        fileStatusCard

                        if model.needsPassphrase {
                            encryptedPassphraseCard
                        }

                        if let envelope = model.envelope {
                            envelopeMetadataCard(envelope)
                            sectionsAndStrategyCard
                            diffPreviewCard
                        }

                        if let err = model.errorMessage {
                            HStack(spacing: 8) {
                                Image(systemName: "xmark.octagon.fill")
                                    .foregroundStyle(ObsidianPalette.crimson)
                                Text(err)
                                    .font(.caption)
                                    .foregroundStyle(ObsidianPalette.crimson)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(ObsidianPalette.crimson.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
                            .overlay(RoundedRectangle(cornerRadius: 8).stroke(ObsidianPalette.crimson.opacity(0.35), lineWidth: 1))
                        }
                    }
                }

                HStack(spacing: 10) {
                    if model.diff.hasPrivilegeExpansions {
                        Button {
                            model.privilegeExpansionConfirmed.toggle()
                        } label: {
                            HStack(spacing: 7) {
                                Image(systemName: model.privilegeExpansionConfirmed ? "checkmark.square.fill" : "square")
                                    .foregroundStyle(model.privilegeExpansionConfirmed ? ObsidianPalette.amber : .secondary)
                                Text("Confirm privilege expansions")
                                    .font(.caption.weight(.semibold))
                                    .lineLimit(1)
                            }
                            .fixedSize(horizontal: true, vertical: false)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .focusEffectDisabled()
                    }
                    Spacer()
                    ObsidianActionButton(title: "Cancel", tint: .secondary) {
                        closeWindow()
                    }
                    ObsidianActionButton(
                        title: "Apply Selected",
                        symbol: "checkmark.shield.fill",
                        tint: model.diff.hasPrivilegeExpansions ? ObsidianPalette.amber : ObsidianPalette.emerald,
                        filled: true
                    ) {
                        applySelected()
                    }
                    .disabled(!model.canApply)
                }
            }
            .padding(20)
        }
        .frame(minWidth: 560, idealWidth: 680, maxWidth: .infinity, minHeight: 460, idealHeight: 640, maxHeight: .infinity)
        .preferredColorScheme(ShermanStThemeStore.shared.preferredColorScheme)
        .onAppear {
            if model.selectedFileURL == nil {
                presentOpenPanel()
            }
        }
    }

    private var fileStatusCard: some View {
        ThemedSurfaceCard(themeStore: themeStore) {
            HStack(spacing: 12) {
                Image(systemName: model.selectedFileURL == nil ? "doc.text.magnifyingglass" : "doc.text.fill")
                    .font(.title3)
                    .foregroundStyle(ObsidianPalette.cyan)
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.selectedFileURL?.lastPathComponent ?? "No settings bundle selected")
                        .font(.subheadline.weight(.semibold))
                    Text(model.selectedFileURL?.path ?? "Select a .ssconfig or encrypted .ssconfig.enc bundle exported by Sherman St.")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
            }
        }
    }

    private var encryptedPassphraseCard: some View {
        ThemedSurfaceCard(themeStore: themeStore, borderOverride: ObsidianPalette.amber.opacity(0.45)) {
            VStack(alignment: .leading, spacing: 10) {
                Text("// ENCRYPTED BUNDLE (.SSCONFIG.ENC)")
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(ObsidianPalette.amber)
                Text("Enter the export passphrase to decrypt and verify the bundle SHA-256 checksum.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack(spacing: 10) {
                    SecureField("Passphrase", text: $model.passphrase)
                        .textFieldStyle(.obsidian(accent: ObsidianPalette.amber))
                    ObsidianActionButton(
                        title: "Decrypt & Verify",
                        symbol: "lock.open.fill",
                        tint: ObsidianPalette.amber,
                        filled: true,
                        compact: true
                    ) {
                        model.decryptAndVerify(coordinator: coordinator)
                    }
                    .disabled(model.passphrase.isEmpty)
                }
            }
        }
    }

    private func envelopeMetadataCard(_ envelope: SettingsBundleEnvelope) -> some View {
        ThemedSurfaceCard(themeStore: themeStore, borderOverride: ObsidianPalette.emerald.opacity(0.38)) {
            HStack(spacing: 12) {
                Image(systemName: "checkmark.seal.fill")
                    .foregroundStyle(ObsidianPalette.emerald)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Verified \(envelope.mode == .personal ? "Personal Backup" : "Shareable Preset") · App v\(envelope.appVersion)")
                        .font(.subheadline.weight(.semibold))
                    Text("SHA-256: \(String(envelope.payloadSha256.prefix(20)))… · Created \(envelope.createdAt.formatted(date: .abbreviated, time: .shortened))")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
        }
    }

    private var sectionsAndStrategyCard: some View {
        ThemedSurfaceCard(themeStore: themeStore) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("SECTIONS TO IMPORT")
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(.secondary)
                    Spacer()
                    ObsidianRadioGroup(
                        options: SettingsBundleImportStrategy.allCases,
                        selection: Binding(
                            get: { model.strategy },
                            set: { model.setStrategy($0, coordinator: coordinator) }
                        ),
                        label: { $0 == .merge ? "Merge" : "Replace" },
                        tint: ObsidianPalette.cyan
                    )
                }

                VStack(alignment: .leading, spacing: 6) {
                    ForEach(SettingsBundleSection.allCases, id: \.self) { section in
                        let checked = model.selectedSections.contains(section)
                        Button {
                            model.toggleSection(section, coordinator: coordinator)
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: checked ? "checkmark.square.fill" : "square")
                                    .foregroundStyle(checked ? ObsidianPalette.cyan : .secondary)
                                Text(section.displayName)
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(checked ? .primary : .secondary)
                                    .lineLimit(1)
                                Spacer()
                            }
                            .padding(.vertical, 3)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .focusEffectDisabled()
                    }
                }
            }
        }
    }

    private var diffPreviewCard: some View {
        ThemedSurfaceCard(themeStore: themeStore) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("// DIFF PREVIEW")
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(ObsidianPalette.cyan)
                    Spacer()
                    Text("\(model.diff.items.count) change\(model.diff.items.count == 1 ? "" : "s")")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(.secondary)
                }

                if model.diff.hasPrivilegeExpansions {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.shield.fill")
                            .foregroundStyle(ObsidianPalette.amber)
                        Text("This bundle expands permissions (such as enabling tools, widening budgets, unlocking folders/apps, or loosening routing). Review the items below and tick confirmation before applying.")
                            .font(.caption)
                            .foregroundStyle(ObsidianPalette.amber)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(10)
                    .background(ObsidianPalette.amber.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(ObsidianPalette.amber.opacity(0.38), lineWidth: 1))
                }

                if model.diff.isEmpty {
                    Text("No differences detected for the selected sections and strategy.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    diffGroupSection(
                        title: "Privilege Expansions",
                        tint: ObsidianPalette.crimson,
                        items: model.diff.items.filter { $0.risk == .privilegeExpansion }
                    )
                    diffGroupSection(
                        title: "Tightening / Limits",
                        tint: ObsidianPalette.teal,
                        items: model.diff.items.filter { $0.risk == .tightening }
                    )
                    diffGroupSection(
                        title: "Missing Local Paths",
                        tint: ObsidianPalette.amber,
                        items: model.diff.items.filter { $0.risk == .missingPath }
                    )
                    diffGroupSection(
                        title: "Preferences & Cosmetic Changes",
                        tint: ObsidianPalette.cyan,
                        items: model.diff.items.filter { $0.risk == .cosmetic }
                    )
                }
            }
        }
    }

    @ViewBuilder
    private func diffGroupSection(title: String, tint: Color, items: [SettingsDiffItem]) -> some View {
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 5) {
                Text("\(title.uppercased()) (\(items.count))")
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundStyle(tint)

                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(alignment: .top, spacing: 8) {
                            Text("[\(item.section.displayName)]")
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .foregroundStyle(.secondary)
                            Text("\(item.summary) (\(item.key))")
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer()
                        }
                        ForEach(Array(item.fieldDiffs.enumerated()), id: \.offset) { _, line in
                            Text("• \(line)")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(tint.opacity(0.07), in: RoundedRectangle(cornerRadius: 6))
                }
            }
        }
    }

    private func presentOpenPanel() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.title = "Select Sherman St Settings Bundle"
        panel.message = "Choose a .ssconfig or .ssconfig.enc file."
        var allowed: [UTType] = [.json, .data]
        if let s = UTType(filenameExtension: "ssconfig") { allowed.insert(s, at: 0) }
        if let e = UTType(filenameExtension: "enc") { allowed.insert(e, at: 0) }
        panel.allowedContentTypes = allowed

        guard panel.runModal() == .OK, let url = panel.url else {
            return
        }
        model.loadFile(from: url, coordinator: coordinator)
    }

    private func applySelected() {
        guard let envelope = model.envelope else { return }
        do {
            try coordinator.applyImport(
                envelope: envelope,
                sections: model.selectedSections,
                strategy: model.strategy
            )
            closeWindow()
        } catch let bundleError as SettingsBundleError {
            model.errorMessage = bundleError.description
        } catch {
            model.errorMessage = error.localizedDescription
        }
    }
}

// MARK: - Admin CLI Privileged Change Confirmation Sheet

struct AdminCLIPrivilegeConfirmationSheet: View {
    let request: AdminPrivilegedConfirmationRequest
    @ObservedObject var themeStore: ShermanStThemeStore
    let onConfirm: () -> Void
    let onDecline: () -> Void

    var body: some View {
        ZStack {
            ObsidianTechnicalGridBackground(themeStore: themeStore)

            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 12) {
                    TintedIconBadge(systemName: "terminal.fill", color: ObsidianPalette.amber, size: 32)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("// ADMIN CLI CONFIRMATION")
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(ObsidianPalette.amber)
                        Text(request.title)
                            .font(.title3.weight(.semibold))
                    }
                    Spacer()
                }

                ThemedSurfaceCard(themeStore: themeStore, borderOverride: ObsidianPalette.amber.opacity(0.42)) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(request.summary)
                            .font(.subheadline)
                            .fixedSize(horizontal: false, vertical: true)

                        if !request.details.isEmpty {
                            Divider().overlay(ObsidianPalette.hairline)
                            VStack(alignment: .leading, spacing: 5) {
                                ForEach(Array(request.details.enumerated()), id: \.offset) { _, detail in
                                    Text(detail)
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                    }
                }

                Text("This request came from the local shermanst Admin CLI and cannot be confirmed by synthetic GUI input.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack {
                    Spacer()
                    ObsidianActionButton(title: "Decline", symbol: "xmark", tint: ObsidianPalette.crimson) {
                        onDecline()
                    }
                    ObsidianActionButton(title: "Confirm Change", symbol: "checkmark.shield.fill", tint: ObsidianPalette.amber, filled: true) {
                        onConfirm()
                    }
                }
            }
            .padding(20)
        }
        .frame(width: 540, height: 340)
        .preferredColorScheme(ShermanStThemeStore.shared.preferredColorScheme)
    }
}

// MARK: - Optional CLI Symlink Installer Sheet

@MainActor
final class SettingsCLIInstallSheetModel: ObservableObject {
    @Published var statusMessage: String?
    @Published var errorMessage: String?
}

struct SettingsCLIInstallSheet: View {
    @ObservedObject var coordinator: SettingsBundleCoordinator
    @ObservedObject var themeStore: ShermanStThemeStore
    var onClose: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss

    @StateObject private var model = SettingsCLIInstallSheetModel()

    private func closeWindow() {
        if let onClose { onClose() } else { dismiss() }
    }

    private var userLocalBinURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/bin/shermanst", isDirectory: false)
    }

    private var systemLocalBinURL: URL {
        URL(fileURLWithPath: "/usr/local/bin/shermanst", isDirectory: false)
    }

    var body: some View {
        ZStack {
            ObsidianTechnicalGridBackground(themeStore: themeStore)

            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 12) {
                    TintedIconBadge(systemName: "terminal.fill", color: ObsidianPalette.teal, size: 32)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("// SHERMANST ADMIN CLI")
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(ObsidianPalette.teal)
                        Text("Install shermanst CLI Link")
                            .font(.title3.weight(.semibold))
                    }
                    Spacer()
                    if onClose == nil {
                        ObsidianActionButton(title: "Close", tint: .secondary, compact: true) {
                            closeWindow()
                        }
                    }
                }

                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        ThemedSurfaceCard(themeStore: themeStore) {
                            VStack(alignment: .leading, spacing: 10) {
                                Text("Create a symlink to Sherman St's bundled CLI helper so you can run `shermanst status` or `shermanst config export` from Terminal.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)

                                Text(SettingsBundleCoordinator.bundledCLIHelperURL?.path ?? "Not running from built .app bundle (Contents/Helpers/shermanst not found).")
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(SettingsBundleCoordinator.bundledCLIHelperURL == nil ? ObsidianPalette.amber : ObsidianPalette.cyan)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .textSelection(.enabled)
                            }
                        }

                        ThemedSurfaceCard(themeStore: themeStore) {
                            VStack(alignment: .leading, spacing: 10) {
                                Text("CHOOSE DESTINATION")
                                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                    .foregroundStyle(.secondary)

                                HStack(spacing: 8) {
                                    ObsidianActionButton(
                                        title: "Link ~/.local/bin/shermanst",
                                        symbol: "link.badge.plus",
                                        tint: ObsidianPalette.emerald,
                                        filled: true,
                                        compact: true
                                    ) {
                                        installLink(to: userLocalBinURL)
                                    }
                                    ObsidianActionButton(
                                        title: "Link /usr/local/bin/shermanst",
                                        symbol: "link",
                                        tint: ObsidianPalette.cyan,
                                        compact: true
                                    ) {
                                        installLink(to: systemLocalBinURL)
                                    }
                                    ObsidianActionButton(
                                        title: "Choose Folder…",
                                        symbol: "folder",
                                        tint: ObsidianPalette.teal,
                                        compact: true
                                    ) {
                                        chooseCustomFolder()
                                    }
                                    Spacer(minLength: 0)
                                }

                                Text("If ~/.local/bin is not in your PATH, add `export PATH=\"$HOME/.local/bin:$PATH\"` to ~/.zshrc.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }

                        if let status = model.statusMessage {
                            Text(status)
                                .font(.caption.monospaced())
                                .foregroundStyle(ObsidianPalette.emerald)
                                .fixedSize(horizontal: false, vertical: true)
                        } else if let err = model.errorMessage {
                            Text(err)
                                .font(.caption)
                                .foregroundStyle(ObsidianPalette.amber)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }

                HStack {
                    Spacer()
                    ObsidianActionButton(title: "Done", tint: .secondary) {
                        closeWindow()
                    }
                }
            }
            .padding(20)
        }
        .frame(minWidth: 660, idealWidth: 740, maxWidth: .infinity, minHeight: 440, idealHeight: 500, maxHeight: .infinity)
        .preferredColorScheme(ShermanStThemeStore.shared.preferredColorScheme)
    }

    private func installLink(to destinationURL: URL) {
        model.errorMessage = nil
        model.statusMessage = nil
        do {
            model.statusMessage = try coordinator.installCLISymlink(to: destinationURL)
        } catch {
            model.errorMessage = error.localizedDescription
        }
    }

    private func chooseCustomFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.title = "Select Folder for shermanst Symlink"
        guard panel.runModal() == .OK, let dirURL = panel.url else { return }
        installLink(to: dirURL.appendingPathComponent("shermanst", isDirectory: false))
    }
}
