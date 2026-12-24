import SwiftUI
import ShermanStCore

@MainActor
final class TunnelConnectionSettingsModel: ObservableObject {
    @Published var tunnelIDDraft = ""
    @Published var runtimeKeyInput = ""
    @Published var hasRuntimeKey: Bool?
    @Published var entitlementMissing = false
    @Published var isWorking = false
    @Published var message = "Save your Tunnel ID and Runtime API key here, then connect from Overview."

    var savedTunnelID: String {
        get { UserDefaults.standard.string(forKey: ControlPlaneConnectionManager.savedTunnelIDKey) ?? "" }
        set {
            UserDefaults.standard.set(newValue, forKey: ControlPlaneConnectionManager.savedTunnelIDKey)
            NotificationCenter.default.post(name: ControlPlaneConnectionManager.tunnelIDDidChangeNotification, object: nil)
        }
    }

    var allowLocalDevFallback: Bool {
        get { UserDefaults.standard.bool(forKey: DataProtectionKeychainCredentialStore.localDevFallbackDefaultsKey) }
        set {
            objectWillChange.send()
            UserDefaults.standard.set(newValue, forKey: DataProtectionKeychainCredentialStore.localDevFallbackDefaultsKey)
            entitlementMissing = false
            refreshCredentialStatus()
        }
    }

    var credentialStore: DataProtectionKeychainCredentialStore {
        allowLocalDevFallback ? .localDevFallback : .runtime
    }

    var keyStatus: String {
        let backend = allowLocalDevFallback ? "Local-Dev Login Keychain" : "Data Protection Keychain"
        switch hasRuntimeKey {
        case .some(true): return "Runtime API key stored in \(backend)"
        case .some(false): return "No Runtime API key stored (\(backend))"
        case .none: return "Keychain status unknown — refresh to retry"
        }
    }

    func onAppear() {
        tunnelIDDraft = savedTunnelID
        refreshCredentialStatus()
    }

    func saveTunnelID() {
        guard Self.isValidTunnelID(tunnelIDDraft) else {
            message = "Enter a valid tunnel ID in the format tunnel_ followed by 32 lowercase letters or digits."
            return
        }
        savedTunnelID = tunnelIDDraft
        message = "Tunnel ID saved locally."
    }

    func refreshCredentialStatus() {
        let store = credentialStore
        hasRuntimeKey = nil
        isWorking = true
        Task.detached(priority: .userInitiated) {
            let result = store.hasRuntimeKey()
            await MainActor.run {
                self.isWorking = false
                switch result {
                case let .success(present):
                    self.entitlementMissing = false
                    self.hasRuntimeKey = present
                    self.message = present
                        ? "Credential status checked."
                        : "No Runtime API key is stored."
                case let .failure(error):
                    self.hasRuntimeKey = nil
                    self.entitlementMissing = (error == .missingEntitlement)
                    self.message = Self.safeMessage(for: error)
                }
            }
        }
    }

    func saveRuntimeKey() {
        guard RuntimeCredentialInputValidation.isValid(runtimeKeyInput) else {
            runtimeKeyInput = ""
            message = "Enter a non-blank Runtime API key no larger than 8 KiB."
            return
        }
        let store = credentialStore
        let input = RuntimeCredentialInputBuffer(Data(runtimeKeyInput.utf8))
        runtimeKeyInput = ""
        isWorking = true
        message = "Saving Runtime API key…"
        Task.detached(priority: .userInitiated) {
            let result = input.consume {
                store.replaceRuntimeKey(consuming: &$0)
            }
            await MainActor.run {
                self.isWorking = false
                switch result {
                case .success:
                    self.entitlementMissing = false
                    self.hasRuntimeKey = true
                    self.message = "Runtime API key saved."
                case let .failure(error):
                    self.hasRuntimeKey = nil
                    self.entitlementMissing = (error == .missingEntitlement)
                    self.message = Self.safeMessage(for: error)
                }
            }
        }
    }

    func clearRuntimeKey() {
        let store = credentialStore
        isWorking = true
        message = "Clearing Runtime API key…"
        Task.detached(priority: .userInitiated) {
            let result = store.clearRuntimeKey()
            await MainActor.run {
                self.isWorking = false
                switch result {
                case .success:
                    self.entitlementMissing = false
                    self.hasRuntimeKey = false
                    self.message = "Runtime API key cleared."
                case let .failure(error):
                    self.hasRuntimeKey = nil
                    self.entitlementMissing = (error == .missingEntitlement)
                    self.message = Self.safeMessage(for: error)
                }
            }
        }
    }

    static func isValidTunnelID(_ value: String) -> Bool {
        value.range(
            of: #"^tunnel_(?:[a-z0-9]{32}|[a-z0-9]{4}_[a-z0-9]{32})$"#,
            options: .regularExpression
        ) != nil
    }

    static func safeMessage(for error: RuntimeCredentialStoreFailure) -> String {
        switch error {
        case .mainThreadForbidden:
            return "Keychain work was refused on the UI thread. Retry the action."
        case .invalidCredential:
            return "The Runtime API key is empty or exceeds the supported size."
        case .missingCredential:
            return "No Runtime API key is stored."
        case .duplicateCredential:
            return "A Runtime API key is already stored. Use Save / Replace Key to replace it."
        case .keychainLockedOrUnavailable:
            return "The Keychain is locked or unavailable. Unlock the Mac and retry."
        case .userCancelled, .cancelled:
            return "The Keychain operation was cancelled."
        case .missingEntitlement:
            return "This build is unsigned/ad-hoc and lacks the Data Protection Keychain entitlement. Enable Local-Dev Keychain Fallback below or rebuild with Apple Development signing."
        case .storeFailed, .replaceFailed, .lookupFailed, .deleteFailed:
            return "The Keychain operation failed. No plaintext fallback was attempted."
        case .fifoHandoffFailed:
            return "The one-shot credential handoff failed. The tunnel must remain stopped."
        }
    }
}

@MainActor
struct TunnelConnectionSettingsView: View {
    @StateObject private var model = TunnelConnectionSettingsModel()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                ObsidianGroupCard(title: "OpenAI Secure MCP Tunnel", tint: ObsidianPalette.cyan) {
                    TextField("Tunnel ID", text: $model.tunnelIDDraft)
                        .textFieldStyle(.obsidian)
                        .accessibilityIdentifier("connection.tunnelID")
                    Button("Save Tunnel ID") {
                        model.saveTunnelID()
                    }
                    .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, prominent: true, compact: true))
                    .disabled(model.isWorking || !TunnelConnectionSettingsModel.isValidTunnelID(model.tunnelIDDraft))
                }

                ObsidianGroupCard(title: "Runtime API Key", tint: ObsidianPalette.emerald) {
                    SecureField("Paste Runtime API key here", text: $model.runtimeKeyInput)
                        .textFieldStyle(.obsidian)
                        .accessibilityIdentifier("connection.runtimeAPIKey")
                    HStack(spacing: 8) {
                        Button("Save / Replace Key") { model.saveRuntimeKey() }
                            .buttonStyle(.obsidian(tint: ObsidianPalette.emerald, prominent: true, compact: true))
                            .disabled(model.isWorking || !RuntimeCredentialInputValidation.isValid(model.runtimeKeyInput))
                        Button("Clear Key", role: .destructive) { model.clearRuntimeKey() }
                            .buttonStyle(.obsidian(tint: ObsidianPalette.crimson, compact: true))
                            .disabled(model.isWorking || model.hasRuntimeKey != true)
                        Button("Refresh Status") { model.refreshCredentialStatus() }
                            .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, compact: true))
                            .disabled(model.isWorking)
                    }
                    HStack(spacing: 8) {
                        Image(systemName: model.hasRuntimeKey == true ? "key.fill" : "key")
                            .foregroundStyle(ObsidianPalette.cyan)
                        Text(model.keyStatus)
                    }
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                }

                ObsidianGroupCard(title: "Keychain Backend", tint: ObsidianPalette.amber) {
                    Toggle(
                        "Local-dev login Keychain fallback (unsigned / ad-hoc builds)",
                        isOn: Binding(
                            get: { model.allowLocalDevFallback },
                            set: { model.allowLocalDevFallback = $0 }
                        )
                    )
                    .toggleStyle(.obsidian(tint: ObsidianPalette.amber))
                    if model.entitlementMissing && !model.allowLocalDevFallback {
                        Button("Enable Local-Dev Keychain Fallback") {
                            model.allowLocalDevFallback = true
                        }
                        .buttonStyle(.obsidian(tint: ObsidianPalette.amber, prominent: true, compact: true))
                    }
                    Label(
                        model.allowLocalDevFallback
                            ? "Local-dev fallback active: stores the key in the standard macOS login Keychain without requiring an Apple Development provisioning profile."
                            : "Strict mode active: credentials are stored only in the signed app's Data Protection Keychain group.",
                        systemImage: model.allowLocalDevFallback ? "wrench.and.screwdriver" : "lock.shield"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }

                ObsidianGroupCard(title: "Status", tint: ObsidianPalette.teal) {
                    Text(model.message)
                        .font(.caption.monospaced())
                        .fixedSize(horizontal: false, vertical: true)
                    if model.isWorking {
                        ProgressView()
                            .controlSize(.small)
                    }
                    Label("The Runtime API key is never displayed after entry and never saved in preferences or tunnel profiles.", systemImage: "info.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(20)
        }
        .background(ObsidianPalette.canvas)
        .preferredColorScheme(ShermanStThemeStore.shared.preferredColorScheme)
        .formStyle(.grouped)
        .padding(20)
        .frame(maxWidth: 620)
        .navigationTitle("Connection Settings")
        .onAppear {
            model.onAppear()
        }
    }
}
