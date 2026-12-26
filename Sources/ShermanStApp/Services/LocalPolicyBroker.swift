import Foundation
import os
import ShermanStCore

#if canImport(FoundationModels)
import FoundationModels
#endif

// MARK: - Conversation Turn & Translation Result

/// Compact, non-secret record of a prior Natural-Language Setup turn.
struct LocalPolicyConversationTurn: Equatable, Sendable {
    let userRequest: String
    let assistantSummary: String
    let activeConnectionIDRaw: String?
    let activeTargetIDRaw: String?
}

/// Identifies whether Layer 1 deterministic Swift translation or Layer 2 on-device AI produced a proposal.
enum LocalPolicyTranslationSource: String, Equatable, Sendable {
    case deterministic
    case appleFoundationModels

    var badgeLabel: String {
        switch self {
        case .deterministic: return "Instant"
        case .appleFoundationModels: return "On-Device AI"
        }
    }
}

struct LocalPolicyBrokerResult: Equatable, Sendable {
    let proposal: PolicyProposal
    let source: LocalPolicyTranslationSource
}

// MARK: - Broker Protocol & Availability

enum LocalPolicyBrokerAvailability: Equatable, Sendable {
    case available
    case unavailable(reason: String)

    var isAvailable: Bool {
        if case .available = self { return true }
        return false
    }

    var unavailableReason: String? {
        if case .unavailable(let reason) = self { return reason }
        return nil
    }
}

enum LocalPolicyBrokerError: Error, LocalizedError, Sendable {
    case unavailable(String)
    case generationFailed(String)

    var errorDescription: String? {
        switch self {
        case .unavailable(let reason):
            return reason
        case .generationFailed(let detail):
            return "On-device policy generation failed: \(detail)"
        }
    }
}

protocol LocalPolicyBroker: Sendable {
    func availability() -> LocalPolicyBrokerAvailability
    func propose(request: String, context: PolicyProposalContext) async throws -> PolicyProposal
    func propose(
        request: String,
        history: [LocalPolicyConversationTurn],
        context: PolicyProposalContext
    ) async throws -> PolicyProposal
    func proposeWithSource(
        request: String,
        history: [LocalPolicyConversationTurn],
        context: PolicyProposalContext,
        current: SettingsBundlePayload
    ) async throws -> LocalPolicyBrokerResult
}

extension LocalPolicyBroker {
    func propose(
        request: String,
        history: [LocalPolicyConversationTurn],
        context: PolicyProposalContext
    ) async throws -> PolicyProposal {
        try await propose(request: request, context: context)
    }

    func proposeWithSource(
        request: String,
        history: [LocalPolicyConversationTurn],
        context: PolicyProposalContext,
        current: SettingsBundlePayload
    ) async throws -> LocalPolicyBrokerResult {
        let proposal = try await propose(request: request, history: history, context: context)
        return LocalPolicyBrokerResult(proposal: proposal, source: .appleFoundationModels)
    }
}

// MARK: - Hybrid Layer 1 + Layer 2 Broker

/// Executes Layer 1 (`DeterministicPolicyTranslator`) first on macOS 14+, falling back to Layer 2
/// (`AppleFoundationModelsPolicyBroker`) only for open-ended or ambiguous prompts.
final class HybridLocalPolicyBroker: LocalPolicyBroker, Sendable {
    private let fallbackBroker: any LocalPolicyBroker

    init(fallbackBroker: any LocalPolicyBroker) {
        self.fallbackBroker = fallbackBroker
    }

    func availability() -> LocalPolicyBrokerAvailability {
        fallbackBroker.availability()
    }

    func propose(request: String, context: PolicyProposalContext) async throws -> PolicyProposal {
        try await propose(request: request, history: [], context: context)
    }

    func propose(
        request: String,
        history: [LocalPolicyConversationTurn],
        context: PolicyProposalContext
    ) async throws -> PolicyProposal {
        try await proposeWithSource(
            request: request,
            history: history,
            context: context,
            current: SettingsBundlePayload()
        ).proposal
    }

    func proposeWithSource(
        request: String,
        history: [LocalPolicyConversationTurn],
        context: PolicyProposalContext,
        current: SettingsBundlePayload
    ) async throws -> LocalPolicyBrokerResult {
        let trimmed = request.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw LocalPolicyBrokerError.generationFailed("Describe what you want to configure or inspect first.")
        }

        switch DeterministicPolicyTranslator.translate(request: trimmed, context: context, current: current) {
        case .resolved(let proposal, _):
            return LocalPolicyBrokerResult(proposal: proposal, source: .deterministic)

        case .fallback(let domain, let resolvedConn, let resolvedTarget):
            #if canImport(FoundationModels)
            if #available(macOS 26.0, *), let fmBroker = fallbackBroker as? AppleFoundationModelsPolicyBroker {
                let proposal = try await fmBroker.proposeDomainSplit(
                    request: trimmed,
                    domain: domain,
                    resolvedConnectionID: resolvedConn,
                    resolvedTargetID: resolvedTarget,
                    context: context
                )
                return LocalPolicyBrokerResult(proposal: proposal, source: .appleFoundationModels)
            }
            #endif
            return try await fallbackBroker.proposeWithSource(
                request: trimmed,
                history: history,
                context: context,
                current: current
            )
        }
    }
}

// MARK: - Deterministic Stub & Fallback Brokers

final class StubLocalPolicyBroker: LocalPolicyBroker, @unchecked Sendable {
    private let simulatedAvailability: LocalPolicyBrokerAvailability
    private let generator: @Sendable (String, [LocalPolicyConversationTurn], PolicyProposalContext) async throws -> PolicyProposal

    init(
        availability: LocalPolicyBrokerAvailability = .available,
        generator: @escaping @Sendable (String, PolicyProposalContext) async throws -> PolicyProposal
    ) {
        self.simulatedAvailability = availability
        self.generator = { req, _, ctx in
            try await generator(req, ctx)
        }
    }

    init(
        availability: LocalPolicyBrokerAvailability = .available,
        historyAwareGenerator: @escaping @Sendable (String, [LocalPolicyConversationTurn], PolicyProposalContext) async throws -> PolicyProposal
    ) {
        self.simulatedAvailability = availability
        self.generator = historyAwareGenerator
    }

    func availability() -> LocalPolicyBrokerAvailability {
        simulatedAvailability
    }

    func propose(request: String, context: PolicyProposalContext) async throws -> PolicyProposal {
        try await propose(request: request, history: [], context: context)
    }

    func propose(
        request: String,
        history: [LocalPolicyConversationTurn],
        context: PolicyProposalContext
    ) async throws -> PolicyProposal {
        guard case .available = simulatedAvailability else {
            throw LocalPolicyBrokerError.unavailable(
                simulatedAvailability.unavailableReason ?? "Local policy broker is unavailable."
            )
        }
        return try await generator(request, history, context)
    }
}

final class UnavailableLocalPolicyBroker: LocalPolicyBroker, Sendable {
    private let reason: String

    init(reason: String) {
        self.reason = reason
    }

    func availability() -> LocalPolicyBrokerAvailability {
        .unavailable(reason: reason)
    }

    func propose(request: String, context: PolicyProposalContext) async throws -> PolicyProposal {
        throw LocalPolicyBrokerError.unavailable(reason)
    }

    func propose(
        request: String,
        history: [LocalPolicyConversationTurn],
        context: PolicyProposalContext
    ) async throws -> PolicyProposal {
        throw LocalPolicyBrokerError.unavailable(reason)
    }
}

// MARK: - Apple Foundation Models Broker (macOS 26.0+)

#if canImport(FoundationModels)
@available(macOS 26.0, *)
final class AppleFoundationModelsPolicyBroker: LocalPolicyBroker, Sendable {
    private static let logger = Logger(subsystem: "local.shermanst.app", category: "LocalPolicyBroker")

    init() {}

    func availability() -> LocalPolicyBrokerAvailability {
        switch SystemLanguageModel.default.availability {
        case .available:
            return .available
        case .unavailable(let reason):
            switch reason {
            case .deviceNotEligible:
                return .unavailable(reason: "This Mac hardware does not support Apple Intelligence / Foundation Models.")
            case .appleIntelligenceNotEnabled:
                return .unavailable(reason: "Apple Intelligence is disabled in System Settings.")
            case .modelNotReady:
                return .unavailable(reason: "On-device Apple Foundation Models assets are still downloading or preparing.")
            @unknown default:
                return .unavailable(reason: "On-device Apple Foundation Models is currently unavailable.")
            }
        }
    }

    func propose(request: String, context: PolicyProposalContext) async throws -> PolicyProposal {
        try await propose(request: request, history: [], context: context)
    }

    func propose(
        request: String,
        history: [LocalPolicyConversationTurn],
        context: PolicyProposalContext
    ) async throws -> PolicyProposal {
        let result = DeterministicPolicyTranslator.translate(request: request, context: context)
        if case .fallback(let domain, let resolvedConn, let resolvedTarget) = result {
            return try await proposeDomainSplit(
                request: request,
                domain: domain,
                resolvedConnectionID: resolvedConn,
                resolvedTargetID: resolvedTarget,
                context: context
            )
        }
        return try await proposeDomainSplit(
            request: request,
            domain: .connectionPolicy,
            resolvedConnectionID: context.defaultConnectionIDRaw,
            resolvedTargetID: context.defaultTargetIDRaw,
            context: context
        )
    }

    /// Runs a single-turn, domain-split `LanguageModelSession` (never carrying multi-turn prose history).
    func proposeDomainSplit(
        request: String,
        domain: PolicyTranslationDomain,
        resolvedConnectionID: String?,
        resolvedTargetID: String?,
        context: PolicyProposalContext
    ) async throws -> PolicyProposal {
        if case .unavailable(let reason) = availability() {
            throw LocalPolicyBrokerError.unavailable(reason)
        }

        let trimmedRequest = request.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedRequest.isEmpty else {
            throw LocalPolicyBrokerError.generationFailed("Describe what you want to configure or inspect first.")
        }

        let schema: GenerationSchema
        let instructions: String
        let prompt: String

        switch domain {
        case .visualGlobal:
            schema = try Self.buildVisualSchema()
            instructions = Self.buildVisualInstructions(for: context)
            prompt = Self.buildVisualPrompt(request: trimmedRequest, context: context)

        case .readOnlyInspect, .connectionPolicy, .ambiguous:
            schema = try Self.buildConnectionSchema(for: context)
            instructions = Self.buildConnectionInstructions(
                for: context,
                resolvedConnectionID: resolvedConnectionID,
                resolvedTargetID: resolvedTargetID
            )
            prompt = Self.buildConnectionPrompt(
                request: trimmedRequest,
                resolvedConnectionID: resolvedConnectionID,
                resolvedTargetID: resolvedTargetID,
                context: context
            )
        }

        // Fresh single-turn session keeps prompt latency fast and prevents cross-turn instruction drift.
        let session = LanguageModelSession(model: SystemLanguageModel.default, instructions: instructions)
        do {
            let response = try await session.respond(
                to: prompt,
                schema: schema,
                includeSchemaInPrompt: true,
                options: GenerationOptions(temperature: 0.1)
            )
            return Self.decodeProposal(
                from: response.content,
                domain: domain,
                resolvedConnectionID: resolvedConnectionID,
                resolvedTargetID: resolvedTargetID
            )
        } catch let brokerError as LocalPolicyBrokerError {
            throw brokerError
        } catch {
            throw LocalPolicyBrokerError.generationFailed(error.localizedDescription)
        }
    }

    // MARK: - Domain A: Visual / Global Preferences

    private static func buildVisualInstructions(for context: PolicyProposalContext) -> String {
        let keysList = context.allowedAppearanceKeys.sorted().joined(separator: ", ")
        return """
        You translate a user request into global Sherman St UI/Atmosphere/Mini HUD preference changes.
        Rules:
        - Output only `summary`, `appearancePreferencePairs` ('key=value' items), and optional `note`.
        - Never scope visual settings to a connection or target.
        - Examples:
          - Pause Atmosphere -> ["atmosphere.isPaused=true"]
          - Resume Atmosphere -> ["atmosphere.isPaused=false"]
          - Turn off telemetry reactivity -> ["atmosphere.telemetryReactive=false"]
          - Auto-hide Mini HUD when idle -> ["miniHUD.autoHideWhenIdle=true"]
          - Switch to Emerald Ops theme with teal accent -> ["theme.preset=emerald_ops", "theme.accentPalette=teal"]
        - Allowed keys: [\(keysList)].
        """
    }

    private static func buildVisualPrompt(request: String, context: PolicyProposalContext) -> String {
        let currentPairs = context.currentAppearancePreferences
            .sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: ", ")
        return """
        Current appearance preferences: \(currentPairs.isEmpty ? "default" : currentPairs)

        User request:
        \(request)
        """
    }

    private static func buildVisualSchema() throws -> GenerationSchema {
        let root = DynamicGenerationSchema(
            name: "VisualPreferenceProposal",
            description: "Global Sherman St cosmetic, Atmosphere, and Mini HUD preferences.",
            properties: [
                .init(name: "summary", description: "Short summary of visual changes.", schema: DynamicGenerationSchema(type: String.self)),
                .init(
                    name: "appearancePreferencePairs",
                    description: "Array of 'key=value' entries, e.g. 'atmosphere.isPaused=true'.",
                    schema: DynamicGenerationSchema(arrayOf: DynamicGenerationSchema(type: String.self), maximumElements: 8)
                ),
                .init(name: "note", schema: DynamicGenerationSchema(type: String.self), isOptional: true)
            ]
        )
        return try GenerationSchema(root: root, dependencies: [])
    }

    // MARK: - Domain B: Scoped Connection × Target Policy

    private static func buildConnectionInstructions(
        for context: PolicyProposalContext,
        resolvedConnectionID: String?,
        resolvedTargetID: String?
    ) -> String {
        let connAliases = context.connectionIDs.map { id -> String in
            let label = context.connectionDisplayNames[id] ?? id
            return "\(label)=\(id)"
        }.joined(separator: ", ")
        let targetAliases = context.targetIDs.map { id -> String in
            let label = context.targetDisplayNames[id] ?? id
            return "\(label)=\(id)"
        }.joined(separator: ", ")
        let activeHint: String = {
            if let c = resolvedConnectionID, let t = resolvedTargetID {
                return "Pre-resolved scope from user prompt: connectionIDRaw=\(c), targetIDRaw=\(t)."
            }
            if let c = resolvedConnectionID {
                return "Pre-resolved connectionIDRaw=\(c)."
            }
            return "Choose exact connectionIDRaw and targetIDRaw from the alias tables."
        }()

        return """
        You translate a user's policy request into a minimal, least-privilege Sherman St PolicyProposal.
        Rules:
        - Output only the fields the user explicitly requested; leave unrelated fields omitted/nil.
        - \(activeHint)
        - Connections: [\(connAliases)]
        - Targets: [\(targetAliases)] ("This Mac" / "my computer" / "local" is always localMac:host).
        - Note: budget 0 means Unlimited; finite numbers (e.g. 5) cap actions per session.
        - Never propose credentials, tokens, passwords, permanent deletion, or raw shell commands.
        """
    }

    private static func buildConnectionPrompt(
        request: String,
        resolvedConnectionID: String?,
        resolvedTargetID: String?,
        context: PolicyProposalContext
    ) -> String {
        let matchingSnapshots: [PolicyProposalProfileSnapshot]
        if let connID = resolvedConnectionID, let targetID = resolvedTargetID {
            matchingSnapshots = context.profileSnapshots.filter {
                $0.connectionIDRaw == connID && $0.targetIDRaw == targetID
            }
        } else if let connID = resolvedConnectionID {
            matchingSnapshots = context.profileSnapshots.filter { $0.connectionIDRaw == connID }
        } else {
            matchingSnapshots = Array(context.profileSnapshots.prefix(6))
        }

        let snapshotText: String
        if matchingSnapshots.isEmpty {
            snapshotText = "Matching profile state: strictDefault (locked)"
        } else {
            let lines = matchingSnapshots.prefix(6).map { snap -> String in
                let apps = snap.allowedAppIdentifiers.isEmpty ? "none" : snap.allowedAppIdentifiers.joined(separator: ",")
                return "- \(snap.connectionIDRaw) @ \(snap.targetIDRaw): terminal=\(snap.terminalEnabled)(budget=\(snap.terminalCommandBudget)), screen=\(snap.screenCaptureEnabled), gui=\(snap.guiInputEnabled)(budget=\(snap.guiActionBudget)), bridgePush=\(snap.bridgePushEnabled), bridgePull=\(snap.bridgePullEnabled), apps=[\(apps)]"
            }
            snapshotText = "Relevant profile state:\n" + lines.joined(separator: "\n")
        }

        return """
        \(snapshotText)

        User request:
        \(request)
        """
    }

    private static func buildConnectionSchema(for context: PolicyProposalContext) throws -> GenerationSchema {
        let connSchema: DynamicGenerationSchema = context.connectionIDs.isEmpty
            ? DynamicGenerationSchema(type: String.self)
            : DynamicGenerationSchema(type: String.self, guides: [.anyOf(context.connectionIDs)])

        let targetSchema: DynamicGenerationSchema = context.targetIDs.isEmpty
            ? DynamicGenerationSchema(type: String.self)
            : DynamicGenerationSchema(type: String.self, guides: [.anyOf(context.targetIDs)])

        let presetSchema = DynamicGenerationSchema(
            type: String.self,
            guides: [.anyOf(ProfileStarterPreset.allCases.map(\.rawValue))]
        )

        let root = DynamicGenerationSchema(
            name: "ConnectionPolicyProposal",
            description: "Minimal least-privilege permission changes for one (Connection x Target) profile.",
            properties: [
                .init(name: "summary", description: "Short plain-English summary of proposed changes.", schema: DynamicGenerationSchema(type: String.self)),
                .init(name: "answer", description: "Optional short explanation or clarification question.", schema: DynamicGenerationSchema(type: String.self), isOptional: true),
                .init(name: "connectionIDRaw", schema: connSchema, isOptional: true),
                .init(name: "targetIDRaw", schema: targetSchema, isOptional: true),
                .init(name: "starterPresetRaw", schema: presetSchema, isOptional: true),
                .init(name: "terminalEnabled", schema: DynamicGenerationSchema(type: Bool.self), isOptional: true),
                .init(name: "terminalApprovalRequired", schema: DynamicGenerationSchema(type: Bool.self), isOptional: true),
                .init(name: "screenCaptureEnabled", schema: DynamicGenerationSchema(type: Bool.self), isOptional: true),
                .init(name: "guiInputEnabled", schema: DynamicGenerationSchema(type: Bool.self), isOptional: true),
                .init(name: "guiApprovalRequired", schema: DynamicGenerationSchema(type: Bool.self), isOptional: true),
                .init(name: "bridgePushEnabled", schema: DynamicGenerationSchema(type: Bool.self), isOptional: true),
                .init(name: "bridgePullEnabled", schema: DynamicGenerationSchema(type: Bool.self), isOptional: true),
                .init(
                    name: "terminalCommandBudget",
                    schema: DynamicGenerationSchema(type: Int.self, guides: [.range(0...context.maxTerminalCommandBudget)]),
                    isOptional: true
                ),
                .init(
                    name: "terminalSessionDuration",
                    schema: DynamicGenerationSchema(type: Int.self, guides: [.range(0...context.maxTerminalSessionDuration)]),
                    isOptional: true
                ),
                .init(
                    name: "guiActionBudget",
                    schema: DynamicGenerationSchema(type: Int.self, guides: [.range(0...context.maxGUIActionBudget)]),
                    isOptional: true
                ),
                .init(
                    name: "guiSessionDuration",
                    schema: DynamicGenerationSchema(type: Int.self, guides: [.range(0...context.maxGUISessionDuration)]),
                    isOptional: true
                ),
                .init(
                    name: "allowedAppIdentifiers",
                    schema: DynamicGenerationSchema(arrayOf: DynamicGenerationSchema(type: String.self), maximumElements: 12),
                    isOptional: true
                ),
                .init(
                    name: "readOnlyFolders",
                    schema: DynamicGenerationSchema(arrayOf: DynamicGenerationSchema(type: String.self), maximumElements: 12),
                    isOptional: true
                ),
                .init(
                    name: "readWriteFolders",
                    schema: DynamicGenerationSchema(arrayOf: DynamicGenerationSchema(type: String.self), maximumElements: 12),
                    isOptional: true
                ),
                .init(
                    name: "allowedBrowserDomains",
                    schema: DynamicGenerationSchema(arrayOf: DynamicGenerationSchema(type: String.self), maximumElements: 12),
                    isOptional: true
                ),
                .init(name: "note", schema: DynamicGenerationSchema(type: String.self), isOptional: true)
            ]
        )

        return try GenerationSchema(root: root, dependencies: [])
    }

    // MARK: - Strict Decode & Diagnostic Logging

    private static func decodeProposal(
        from content: GeneratedContent,
        domain: PolicyTranslationDomain,
        resolvedConnectionID: String?,
        resolvedTargetID: String?
    ) -> PolicyProposal {
        // Log only structured error categories and field names; never emit raw model output publicly.
        var diagnostics: [String] = []
        guard case .structure(let properties, _) = content.kind else {
            let msg = "Model returned non-structure GeneratedContent."
            logger.error("Structured decode failure category=non_structure")
            diagnostics.append(msg)
            return PolicyProposal(
                summary: "Unable to parse structured proposal",
                decodeWarnings: diagnostics
            )
        }

        func decodeOptional<Value: ConvertibleFromGeneratedContent>(
            _ name: String,
            as type: Value.Type
        ) -> Value? {
            guard let prop = properties[name] else { return nil }
            if case .null = prop.kind { return nil }
            do {
                return try prop.value(type)
            } catch {
                let errText = "Failed to decode property '\(name)'."
                logger.error("Structured decode failure category=invalid_field field=\(name, privacy: .public)")
                diagnostics.append(errText)
                return nil
            }
        }

        func decodeStringArray(_ name: String) -> [String] {
            guard let prop = properties[name] else { return [] }
            if case .null = prop.kind { return [] }
            do {
                return try prop.value([String].self)
            } catch {
                let errText = "Failed to decode array property '\(name)'."
                logger.error("Structured decode failure category=invalid_array_field field=\(name, privacy: .public)")
                diagnostics.append(errText)
                return []
            }
        }

        if domain == .visualGlobal {
            let pairs = decodeStringArray("appearancePreferencePairs")
            var appearanceDict: [String: String] = [:]
            for pair in pairs {
                let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                if parts.count == 2 {
                    let key = String(parts[0]).trimmingCharacters(in: .whitespacesAndNewlines)
                    let val = String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !key.isEmpty && !val.isEmpty {
                        appearanceDict[key] = val
                    } else {
                        diagnostics.append("Ignored empty key/value in appearancePreferencePairs entry '\(pair)'.")
                    }
                } else if !pair.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    diagnostics.append("Ignored malformed appearancePreferencePairs entry '\(pair)' (expected key=value).")
                }
            }

            let summary = decodeOptional("summary", as: String.self) ?? "Update visual preferences"
            return PolicyProposal(
                summary: summary,
                answer: nil,
                connectionIDRaw: nil,
                targetIDRaw: nil,
                appearancePreferences: appearanceDict,
                note: decodeOptional("note", as: String.self),
                decodeWarnings: diagnostics
            )
        }

        let summary = decodeOptional("summary", as: String.self) ?? "Proposed policy update"
        return PolicyProposal(
            summary: summary,
            answer: decodeOptional("answer", as: String.self),
            connectionIDRaw: decodeOptional("connectionIDRaw", as: String.self) ?? resolvedConnectionID,
            targetIDRaw: decodeOptional("targetIDRaw", as: String.self) ?? resolvedTargetID,
            starterPresetRaw: decodeOptional("starterPresetRaw", as: String.self),
            terminalEnabled: decodeOptional("terminalEnabled", as: Bool.self),
            terminalApprovalRequired: decodeOptional("terminalApprovalRequired", as: Bool.self),
            screenCaptureEnabled: decodeOptional("screenCaptureEnabled", as: Bool.self),
            guiInputEnabled: decodeOptional("guiInputEnabled", as: Bool.self),
            guiApprovalRequired: decodeOptional("guiApprovalRequired", as: Bool.self),
            bridgePushEnabled: decodeOptional("bridgePushEnabled", as: Bool.self),
            bridgePullEnabled: decodeOptional("bridgePullEnabled", as: Bool.self),
            terminalCommandBudget: decodeOptional("terminalCommandBudget", as: Int.self),
            terminalSessionDuration: decodeOptional("terminalSessionDuration", as: Int.self),
            guiActionBudget: decodeOptional("guiActionBudget", as: Int.self),
            guiSessionDuration: decodeOptional("guiSessionDuration", as: Int.self),
            allowedAppIdentifiers: decodeStringArray("allowedAppIdentifiers"),
            readOnlyFolders: decodeStringArray("readOnlyFolders"),
            readWriteFolders: decodeStringArray("readWriteFolders"),
            allowedBrowserDomains: decodeStringArray("allowedBrowserDomains"),
            appearancePreferences: [:],
            note: decodeOptional("note", as: String.self),
            decodeWarnings: diagnostics
        )
    }

    private static func sanitizeForDiagnosticLog(_ raw: String) -> String {
        String(raw.prefix(1500))
    }
}
#endif

// MARK: - Default Factory

func makeDefaultLocalPolicyBroker() -> any LocalPolicyBroker {
    #if canImport(FoundationModels)
    if #available(macOS 26.0, *) {
        return HybridLocalPolicyBroker(fallbackBroker: AppleFoundationModelsPolicyBroker())
    }
    return HybridLocalPolicyBroker(
        fallbackBroker: UnavailableLocalPolicyBroker(
            reason: "On-device Apple Foundation Models requires macOS 26.0 or newer."
        )
    )
    #else
    return HybridLocalPolicyBroker(
        fallbackBroker: UnavailableLocalPolicyBroker(
            reason: "Apple Foundation Models framework is not available in this build."
        )
    )
    #endif
}
