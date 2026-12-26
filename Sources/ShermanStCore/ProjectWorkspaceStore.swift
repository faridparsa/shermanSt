import Darwin
import Foundation

// MARK: - Core Data Models

public struct WorkspaceIndex: Codable, Equatable, Sendable {
    public var activeProjectID: String
    public var activeRunID: String?
    public var createdAt: Date

    public init(activeProjectID: String, activeRunID: String? = nil, createdAt: Date = Date()) {
        self.activeProjectID = activeProjectID
        self.activeRunID = activeRunID
        self.createdAt = createdAt
    }
}

public struct ShermanProject: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public var slug: String
    public var name: String
    public var description: String
    public let createdAt: Date
    public var updatedAt: Date
    public var pinnedVMID: String?
    public var pinnedTargetID: String?

    public init(
        id: String = UUID().uuidString.lowercased(),
        slug: String,
        name: String,
        description: String = "",
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        pinnedVMID: String? = nil,
        pinnedTargetID: String? = nil
    ) {
        self.id = id
        self.slug = slug
        self.name = name
        self.description = description
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.pinnedVMID = pinnedVMID
        self.pinnedTargetID = pinnedTargetID
    }
}

public enum ShermanRunStatus: String, Codable, Equatable, Sendable {
    case active
    case completed
    case paused
    case failed
}

public enum ShermanRunOutcome: String, Codable, CaseIterable, Equatable, Sendable {
    case succeeded
    case partial
    case failed
    case blocked

    public var badgeLabel: String { rawValue.uppercased() }
}

public struct ShermanRun: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let folderName: String
    public let projectID: String
    public var title: String
    public var mode: ExecutionTargetMode
    public let startedAt: Date
    public var endedAt: Date?
    public var stepCount: Int
    public var artifactCount: Int
    public var status: ShermanRunStatus
    public var prompt: String?
    public var goalSummary: String?
    public var resultSummary: String?
    public var outcome: ShermanRunOutcome?
    public var resultHighlights: [String]?

    public init(
        id: String = UUID().uuidString.lowercased(),
        folderName: String,
        projectID: String,
        title: String,
        mode: ExecutionTargetMode,
        startedAt: Date = Date(),
        endedAt: Date? = nil,
        stepCount: Int = 0,
        artifactCount: Int = 0,
        status: ShermanRunStatus = .active,
        prompt: String? = nil,
        goalSummary: String? = nil,
        resultSummary: String? = nil,
        outcome: ShermanRunOutcome? = nil,
        resultHighlights: [String]? = nil
    ) {
        self.id = id
        self.folderName = folderName
        self.projectID = projectID
        self.title = title
        self.mode = mode
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.stepCount = stepCount
        self.artifactCount = artifactCount
        self.status = status
        self.prompt = prompt
        self.goalSummary = goalSummary
        self.resultSummary = resultSummary
        self.outcome = outcome
        self.resultHighlights = resultHighlights
    }
}

public struct SanitizedTraceStep: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let timestamp: Date
    public let operation: String
    public let targetSummary: String
    public let transport: String
    public let mode: ExecutionTargetMode
    public let status: String
    public let durationMs: Double?
    public let sanitizedArguments: String?
    public let responseSummary: String?
    public let errorMessage: String?
    public let clickPointX: Double?
    public let clickPointY: Double?
    public let executionContext: ExecutionContextMetadata?

    enum CodingKeys: String, CodingKey {
        case id
        case timestamp
        case operation
        case targetSummary
        case transport
        case mode
        case status
        case durationMs
        case sanitizedArguments
        case responseSummary
        case errorMessage
        case clickPointX
        case clickPointY
        case executionContext = "execution_context"
    }

    public init(
        id: String,
        timestamp: Date,
        operation: String,
        targetSummary: String,
        transport: String,
        mode: ExecutionTargetMode,
        status: String,
        durationMs: Double? = nil,
        sanitizedArguments: String? = nil,
        responseSummary: String? = nil,
        errorMessage: String? = nil,
        clickPointX: Double? = nil,
        clickPointY: Double? = nil,
        executionContext: ExecutionContextMetadata? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.operation = operation
        self.targetSummary = targetSummary
        self.transport = transport
        self.mode = mode
        self.status = status
        self.durationMs = durationMs
        self.sanitizedArguments = ProjectWorkspaceSecurity.sanitizeTraceArguments(
            operation: operation,
            rawArgumentsJSON: sanitizedArguments
        )
        self.responseSummary = responseSummary
        self.errorMessage = errorMessage
        self.clickPointX = clickPointX
        self.clickPointY = clickPointY
        self.executionContext = executionContext
    }
}

public struct ProjectTraceRecord: Codable, Equatable, Sendable {
    public let runID: String
    public let projectID: String
    public var exportedAt: Date
    public var steps: [SanitizedTraceStep]

    public init(
        runID: String,
        projectID: String,
        exportedAt: Date = Date(),
        steps: [SanitizedTraceStep] = []
    ) {
        self.runID = runID
        self.projectID = projectID
        self.exportedAt = exportedAt
        self.steps = steps
    }
}

public struct WorkspaceManagedEntry: Equatable, Identifiable, Sendable {
    public enum Kind: String, Equatable, Sendable {
        case file
        case directory
    }

    public var id: String { relativePath }
    public let name: String
    public let relativePath: String
    public let kind: Kind
    public let sizeBytes: UInt64
    public let modifiedAt: Date

    public init(
        name: String,
        relativePath: String,
        kind: Kind,
        sizeBytes: UInt64,
        modifiedAt: Date
    ) {
        self.name = name
        self.relativePath = relativePath
        self.kind = kind
        self.sizeBytes = sizeBytes
        self.modifiedAt = modifiedAt
    }
}

// MARK: - Path & Trace Sanitization

public enum ProjectWorkspaceFSError: Error, Equatable, Sendable {
    case invalidRootPath
    case invalidRelativePath
    case openRootFailed(Int32)
    case traversalBlocked(String)
    case symlinkBlocked(String)
    case openObjectFailed(Int32)
    case readFailed
    case writeFailed(Int32)
    case payloadTooLarge
    case encodingFailed
    case trashFailed(String)
    case targetAlreadyExists(String)
    case notDirectory(String)
    case notRegularFile(String)
    case editFailed(FileEditError)
}

public enum ProjectWorkspaceSecurity {
    public static let maximumPathLength = 4_096
    public static let maximumFileBytes = 64 * 1_048_576
    public static let maximumBridgeTransferBytes = maximumFileBytes
    private static let redactedKeys: Set<String> = [
        "password", "passwd", "secret", "token", "api_key", "apikey",
        "private_key", "privatekey", "authorization", "credentials", "ssh_auth_sock"
    ]

    public static func validatedRelativeComponents(_ relativePath: String) -> [String]? {
        guard !relativePath.isEmpty,
              relativePath.count <= maximumPathLength,
              !relativePath.contains("\0"),
              !relativePath.contains("\\"),
              !relativePath.hasPrefix("/") else {
            return nil
        }
        if relativePath == "." {
            return []
        }
        guard !relativePath.hasSuffix("/") else {
            return nil
        }
        let raw = relativePath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !raw.isEmpty,
              raw.allSatisfy({ component in
                  !component.isEmpty &&
                  component != "." &&
                  component != ".." &&
                  component.count <= 255
              }) else {
            return nil
        }
        return raw
    }

    public static func sanitizeSlug(_ raw: String, fallback: String = "inbox") -> String {
        let lower = raw.lowercased()
        var out = ""
        var prevHyphen = false
        for scalar in lower.unicodeScalars {
            if (scalar.value >= 97 && scalar.value <= 122) || (scalar.value >= 48 && scalar.value <= 57) {
                out.append(Character(scalar))
                prevHyphen = false
            } else if !prevHyphen && !out.isEmpty {
                out.append("-")
                prevHyphen = true
            }
        }
        while out.hasSuffix("-") {
            out.removeLast()
        }
        let trimmed = String(out.prefix(48))
        return trimmed.isEmpty ? fallback : trimmed
    }

    public static func sanitizeFilename(_ raw: String, fallback: String = "artifact") -> String {
        let disallowed = CharacterSet(charactersIn: "/\\:\0\n\r\t")
        let cleaned = raw.unicodeScalars.map { scalar in
            disallowed.contains(scalar) ? "_" : String(scalar)
        }.joined().trimmingCharacters(in: .whitespacesAndNewlines)

        let noDotPrefix = cleaned.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        if cleaned.isEmpty || cleaned == "." || cleaned == ".." || noDotPrefix.isEmpty {
            return fallback
        }
        return String(cleaned.prefix(120))
    }

    public static func makeRunDirectoryName(date: Date = Date(), runID: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone.current
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let ts = formatter.string(from: date)
        let shortID = sanitizeSlug(String(runID.prefix(6)), fallback: "run001")
        return "\(ts)_\(shortID)"
    }

    /// Ensures `trace.json` never persists typed `gui.type`, `browser.fill`, `file.write`, or secret-looking fields.
    public static func sanitizeTraceArguments(operation: String, rawArgumentsJSON: String?) -> String? {
        guard let rawArgumentsJSON, !rawArgumentsJSON.isEmpty else { return nil }
        guard let data = rawArgumentsJSON.data(using: .utf8),
              var dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            if operation == "gui.type" || operation == "gui.type_element" || operation == "clipboard.write" || operation == "browser.fill" || operation == "macos.applescript" {
                return "{\"redacted\": \"<redacted \(rawArgumentsJSON.count) chars>\"}"
            }
            return rawArgumentsJSON
        }

        if (operation == "gui.type" || operation == "gui.type_element" || operation == "clipboard.write"),
           let textValue = dict["text"] as? String {
            if !textValue.hasPrefix("<redacted ") {
                dict["text"] = "<redacted \(textValue.count) chars>"
            }
        }
        if operation == "macos.applescript", let scriptValue = dict["script"] as? String {
            if !scriptValue.hasPrefix("<redacted ") {
                dict["script"] = "<redacted \(scriptValue.count) chars>"
            }
        }
        if operation == "browser.fill", let fillValue = dict["value"] as? String {
            if !fillValue.hasPrefix("<redacted ") {
                dict["value"] = "<redacted \(fillValue.count) chars>"
            }
        }
        if operation == "file.write", let content = dict["content"] as? String {
            if !content.hasPrefix("<redacted ") {
                dict["content"] = "<redacted \(content.utf8.count) bytes>"
            }
        }
        if operation == "file.edit" {
            for key in ["old_text", "new_text", "replacement"] {
                if let val = dict[key] as? String, !val.hasPrefix("<redacted ") {
                    dict[key] = "<redacted \(val.utf8.count) bytes>"
                }
            }
        }
        if operation == "terminal.stdin", let input = dict["data"] as? String {
            if !input.hasPrefix("<redacted ") {
                dict["data"] = "<redacted \(input.count) chars>"
            }
        }

        dict = recursivelyRedactSecrets(in: dict)
        guard let encoded = try? JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted, .sortedKeys]) else {
            return nil
        }
        return String(data: encoded, encoding: .utf8)
    }

    private static func recursivelyRedactSecrets(in dictionary: [String: Any]) -> [String: Any] {
        var result: [String: Any] = [:]
        for (key, value) in dictionary {
            if redactedKeys.contains(key.lowercased()) {
                let count = (value as? String)?.count ?? 0
                result[key] = "<redacted secret (\(count) chars)>"
            } else if let nested = value as? [String: Any] {
                result[key] = recursivelyRedactSecrets(in: nested)
            } else {
                result[key] = value
            }
        }
        return result
    }
}

// MARK: - Descriptor-Pinned Workspace FS + Project/Run Store

/// Descriptor-pinned (`O_NOFOLLOW`) filesystem & project/run persistence store.
public final class ProjectWorkspaceStore: @unchecked Sendable {
    public static let defaultInboxSlug = "inbox"
    public static let defaultInboxName = "Inbox"

    let lock = NSLock()
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    public init() {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        self.encoder = enc

        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        self.decoder = dec
    }

    public static var defaultWorkspaceRootURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("ShermanStWorkspace", isDirectory: true)
    }

    // MARK: - Workspace Bootstrap & Project / Run Management

    public func bootstrapWorkspace(at rootURL: URL) throws -> (index: WorkspaceIndex, projects: [ShermanProject]) {
        lock.lock(); defer { lock.unlock() }
        try ensureDirectoryExists(at: rootURL, permissions: 0o700)

        let rootFD = try openPinnedRootDirectory(at: rootURL)
        defer { _ = Darwin.close(rootFD) }

        _ = try openOrCreateDirectoryTree(parentFD: rootFD, components: ["projects"])

        var projects = try scanProjects(rootFD: rootFD, rootURL: rootURL)
        if !projects.contains(where: { $0.slug == Self.defaultInboxSlug }) {
            let inbox = ShermanProject(
                id: "project-inbox",
                slug: Self.defaultInboxSlug,
                name: Self.defaultInboxName,
                description: "Default Sherman St project for ad-hoc tasks, screenshots, and quick artifacts."
            )
            try persistProjectLocked(inbox, rootFD: rootFD)
            projects.insert(inbox, at: 0)
        }

        let existingIndex: WorkspaceIndex? = try? readJSONLocked(WorkspaceIndex.self, rootFD: rootFD, components: ["workspace.json"])
        var resolvedIndex: WorkspaceIndex
        if let existingIndex, projects.contains(where: { $0.id == existingIndex.activeProjectID }) {
            resolvedIndex = existingIndex
        } else {
            let defaultID = projects.first(where: { $0.slug == Self.defaultInboxSlug })?.id ?? projects[0].id
            resolvedIndex = WorkspaceIndex(activeProjectID: defaultID, activeRunID: nil)
            try writeJSONLocked(resolvedIndex, rootFD: rootFD, components: ["workspace.json"])
        }

        return (resolvedIndex, sortProjects(projects))
    }

    public func createProject(
        name: String,
        description: String = "",
        in rootURL: URL,
        updateGlobalIndex: Bool = true
    ) throws -> ShermanProject {
        lock.lock(); defer { lock.unlock() }
        let rootFD = try openPinnedRootDirectory(at: rootURL)
        defer { _ = Darwin.close(rootFD) }

        let existing = try scanProjects(rootFD: rootFD, rootURL: rootURL)
        let baseSlug = ProjectWorkspaceSecurity.sanitizeSlug(name, fallback: "project")
        var candidateSlug = baseSlug
        var suffix = 2
        while existing.contains(where: { $0.slug == candidateSlug }) {
            candidateSlug = "\(baseSlug)-\(suffix)"
            suffix += 1
        }

        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let project = ShermanProject(
            slug: candidateSlug,
            name: trimmedName.isEmpty ? "Untitled Project" : String(trimmedName.prefix(80)),
            description: String(description.prefix(300))
        )
        try persistProjectLocked(project, rootFD: rootFD)

        if updateGlobalIndex {
            let updatedIndex = WorkspaceIndex(activeProjectID: project.id, activeRunID: nil)
            try writeJSONLocked(updatedIndex, rootFD: rootFD, components: ["workspace.json"])
        }
        return project
    }

    public func listProjects(in rootURL: URL) throws -> [ShermanProject] {
        lock.lock(); defer { lock.unlock() }
        let rootFD = try openPinnedRootDirectory(at: rootURL)
        defer { _ = Darwin.close(rootFD) }
        return sortProjects(try scanProjects(rootFD: rootFD, rootURL: rootURL))
    }

    public func renameProject(slug: String, newName: String, in rootURL: URL) throws -> ShermanProject {
        lock.lock(); defer { lock.unlock() }
        guard let slugComponents = ProjectWorkspaceSecurity.validatedRelativeComponents("projects/\(slug)/project.json") else {
            throw ProjectWorkspaceFSError.invalidRelativePath
        }
        let rootFD = try openPinnedRootDirectory(at: rootURL)
        defer { _ = Darwin.close(rootFD) }

        var project = try readJSONLocked(ShermanProject.self, rootFD: rootFD, components: slugComponents)
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            project.name = String(trimmed.prefix(80))
            project.updatedAt = Date()
            try writeJSONLocked(project, rootFD: rootFD, components: slugComponents)
        }
        return project
    }

    public func updateProjectPinnedVM(
        slug: String,
        pinnedVMID: String?,
        in rootURL: URL
    ) throws -> ShermanProject {
        lock.lock(); defer { lock.unlock() }
        guard let slugComponents = ProjectWorkspaceSecurity.validatedRelativeComponents("projects/\(slug)/project.json") else {
            throw ProjectWorkspaceFSError.invalidRelativePath
        }
        let rootFD = try openPinnedRootDirectory(at: rootURL)
        defer { _ = Darwin.close(rootFD) }

        var project = try readJSONLocked(ShermanProject.self, rootFD: rootFD, components: slugComponents)
        let normalized = pinnedVMID?.trimmingCharacters(in: .whitespacesAndNewlines)
        project.pinnedVMID = (normalized?.isEmpty == false) ? normalized : nil
        project.updatedAt = Date()
        try writeJSONLocked(project, rootFD: rootFD, components: slugComponents)
        return project
    }

    public func updateProjectPinnedTarget(
        slug: String,
        pinnedTargetID: String?,
        in rootURL: URL
    ) throws -> ShermanProject {
        lock.lock(); defer { lock.unlock() }
        guard let slugComponents = ProjectWorkspaceSecurity.validatedRelativeComponents("projects/\(slug)/project.json") else {
            throw ProjectWorkspaceFSError.invalidRelativePath
        }
        let rootFD = try openPinnedRootDirectory(at: rootURL)
        defer { _ = Darwin.close(rootFD) }

        var project = try readJSONLocked(ShermanProject.self, rootFD: rootFD, components: slugComponents)
        let normalized = pinnedTargetID?.trimmingCharacters(in: .whitespacesAndNewlines)
        project.pinnedTargetID = (normalized?.isEmpty == false) ? normalized : nil
        project.updatedAt = Date()
        try writeJSONLocked(project, rootFD: rootFD, components: slugComponents)
        return project
    }

    public func saveWorkspaceIndex(_ index: WorkspaceIndex, in rootURL: URL) throws {
        lock.lock(); defer { lock.unlock() }
        let rootFD = try openPinnedRootDirectory(at: rootURL)
        defer { _ = Darwin.close(rootFD) }
        try writeJSONLocked(index, rootFD: rootFD, components: ["workspace.json"])
    }

    public func loadWorkspaceIndex(in rootURL: URL) throws -> WorkspaceIndex {
        lock.lock(); defer { lock.unlock() }
        let rootFD = try openPinnedRootDirectory(at: rootURL)
        defer { _ = Darwin.close(rootFD) }
        return try readJSONLocked(WorkspaceIndex.self, rootFD: rootFD, components: ["workspace.json"])
    }

    public func createRun(
        projectSlug: String,
        projectID: String,
        title: String,
        mode: ExecutionTargetMode,
        in rootURL: URL,
        now: Date = Date(),
        updateGlobalIndex: Bool = true
    ) throws -> ShermanRun {
        lock.lock(); defer { lock.unlock() }
        let rootFD = try openPinnedRootDirectory(at: rootURL)
        defer { _ = Darwin.close(rootFD) }

        let runID = UUID().uuidString.lowercased()
        let folderName = ProjectWorkspaceSecurity.makeRunDirectoryName(date: now, runID: runID)
        let baseComponents = ["projects", projectSlug, "runs", folderName]
        guard ProjectWorkspaceSecurity.validatedRelativeComponents(baseComponents.joined(separator: "/")) != nil else {
            throw ProjectWorkspaceFSError.invalidRelativePath
        }

        let runFD = try openOrCreateDirectoryTree(parentFD: rootFD, components: baseComponents)
        _ = Darwin.close(runFD)

        for sub in ["screenshots", "artifacts", "terminal"] {
            let subFD = try openOrCreateDirectoryTree(parentFD: rootFD, components: baseComponents + [sub])
            _ = Darwin.close(subFD)
        }

        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let run = ShermanRun(
            id: runID,
            folderName: folderName,
            projectID: projectID,
            title: cleanTitle.isEmpty ? "Run \(folderName)" : String(cleanTitle.prefix(100)),
            mode: mode,
            startedAt: now,
            status: .active
        )
        try writeJSONLocked(run, rootFD: rootFD, components: baseComponents + ["run.json"])

        let initialTrace = ProjectTraceRecord(runID: runID, projectID: projectID, exportedAt: now, steps: [])
        try writeJSONLocked(initialTrace, rootFD: rootFD, components: baseComponents + ["trace.json"])

        if updateGlobalIndex {
            let updatedIndex = WorkspaceIndex(activeProjectID: projectID, activeRunID: run.id)
            try writeJSONLocked(updatedIndex, rootFD: rootFD, components: ["workspace.json"])
        }
        return run
    }

    public func updateRun(_ run: ShermanRun, projectSlug: String, in rootURL: URL) throws {
        lock.lock(); defer { lock.unlock() }
        let components = ["projects", projectSlug, "runs", run.folderName, "run.json"]
        guard ProjectWorkspaceSecurity.validatedRelativeComponents(components.joined(separator: "/")) != nil else {
            throw ProjectWorkspaceFSError.invalidRelativePath
        }
        let rootFD = try openPinnedRootDirectory(at: rootURL)
        defer { _ = Darwin.close(rootFD) }
        try writeJSONLocked(run, rootFD: rootFD, components: components)
    }

    public func listRuns(projectSlug: String, in rootURL: URL) throws -> [ShermanRun] {
        lock.lock(); defer { lock.unlock() }
        let rootFD = try openPinnedRootDirectory(at: rootURL)
        defer { _ = Darwin.close(rootFD) }

        let runsPath = "projects/\(projectSlug)/runs"
        guard let runDirs = try? listDirectoryLocked(rootFD: rootFD, relativePath: runsPath) else {
            return []
        }
        var runs: [ShermanRun] = []
        for entry in runDirs where entry.kind == .directory {
            let components = ["projects", projectSlug, "runs", entry.name, "run.json"]
            if let decoded = try? readJSONLocked(ShermanRun.self, rootFD: rootFD, components: components) {
                runs.append(decoded)
            }
        }
        return runs.sorted { $0.startedAt > $1.startedAt }
    }

    public func writeTrace(
        _ trace: ProjectTraceRecord,
        projectSlug: String,
        runFolderName: String,
        in rootURL: URL
    ) throws {
        lock.lock(); defer { lock.unlock() }
        let sanitizedSteps = trace.steps.map { step in
            SanitizedTraceStep(
                id: step.id,
                timestamp: step.timestamp,
                operation: step.operation,
                targetSummary: step.targetSummary,
                transport: step.transport,
                mode: step.mode,
                status: step.status,
                durationMs: step.durationMs,
                sanitizedArguments: ProjectWorkspaceSecurity.sanitizeTraceArguments(
                    operation: step.operation,
                    rawArgumentsJSON: step.sanitizedArguments
                ),
                responseSummary: step.responseSummary,
                errorMessage: step.errorMessage,
                clickPointX: step.clickPointX,
                clickPointY: step.clickPointY
            )
        }
        let sanitizedRecord = ProjectTraceRecord(
            runID: trace.runID,
            projectID: trace.projectID,
            exportedAt: Date(),
            steps: sanitizedSteps
        )
        let components = ["projects", projectSlug, "runs", runFolderName, "trace.json"]
        guard ProjectWorkspaceSecurity.validatedRelativeComponents(components.joined(separator: "/")) != nil else {
            throw ProjectWorkspaceFSError.invalidRelativePath
        }
        let rootFD = try openPinnedRootDirectory(at: rootURL)
        defer { _ = Darwin.close(rootFD) }
        try writeJSONLocked(sanitizedRecord, rootFD: rootFD, components: components)
    }

    public func readTrace(
        projectSlug: String,
        runFolderName: String,
        in rootURL: URL
    ) throws -> ProjectTraceRecord {
        lock.lock(); defer { lock.unlock() }
        let components = ["projects", projectSlug, "runs", runFolderName, "trace.json"]
        guard ProjectWorkspaceSecurity.validatedRelativeComponents(components.joined(separator: "/")) != nil else {
            throw ProjectWorkspaceFSError.invalidRelativePath
        }
        let rootFD = try openPinnedRootDirectory(at: rootURL)
        defer { _ = Darwin.close(rootFD) }
        return try readJSONLocked(ProjectTraceRecord.self, rootFD: rootFD, components: components)
    }

    // MARK: - Descriptor-Pinned Managed File System API (O_NOFOLLOW)

    public func listDirectory(rootURL: URL, relativePath: String) throws -> [WorkspaceManagedEntry] {
        lock.lock(); defer { lock.unlock() }
        let rootFD = try openPinnedRootDirectory(at: rootURL)
        defer { _ = Darwin.close(rootFD) }
        return try listDirectoryLocked(rootFD: rootFD, relativePath: relativePath)
    }

    public func readFile(
        rootURL: URL,
        relativePath: String,
        maxBytes: Int = ProjectWorkspaceSecurity.maximumFileBytes
    ) throws -> Data {
        lock.lock(); defer { lock.unlock() }
        guard let components = ProjectWorkspaceSecurity.validatedRelativeComponents(relativePath),
              !components.isEmpty else {
            throw ProjectWorkspaceFSError.invalidRelativePath
        }
        let rootFD = try openPinnedRootDirectory(at: rootURL)
        defer { _ = Darwin.close(rootFD) }
        return try readFileLocked(rootFD: rootFD, components: components, maxBytes: maxBytes)
    }

    public func writeFileAtomic(
        rootURL: URL,
        relativePath: String,
        data: Data,
        ensureDirectories: Bool = true
    ) throws {
        lock.lock(); defer { lock.unlock() }
        guard data.count <= ProjectWorkspaceSecurity.maximumFileBytes else {
            throw ProjectWorkspaceFSError.payloadTooLarge
        }
        guard let components = ProjectWorkspaceSecurity.validatedRelativeComponents(relativePath),
              !components.isEmpty else {
            throw ProjectWorkspaceFSError.invalidRelativePath
        }
        let rootFD = try openPinnedRootDirectory(at: rootURL)
        defer { _ = Darwin.close(rootFD) }
        try writeFileAtomicLocked(
            rootFD: rootFD,
            components: components,
            data: data,
            ensureDirectories: ensureDirectories
        )
    }

    public func duplicateProject(sourceSlug: String, in rootURL: URL) throws -> ShermanProject {
        lock.lock(); defer { lock.unlock() }
        let rootFD = try openPinnedRootDirectory(at: rootURL)
        defer { _ = Darwin.close(rootFD) }

        let metaPath = ["projects", sourceSlug, "project.json"]
        guard ProjectWorkspaceSecurity.validatedRelativeComponents(metaPath.joined(separator: "/")) != nil else {
            throw ProjectWorkspaceFSError.invalidRelativePath
        }
        let sourceProject = try readJSONLocked(ShermanProject.self, rootFD: rootFD, components: metaPath)

        let existingDirs = try listDirectoryLocked(rootFD: rootFD, relativePath: "projects")
        let existingSlugs = Set(existingDirs.filter { $0.kind == .directory }.map(\.name))
        let baseCopyName = "\(sourceProject.name) Copy"
        let baseSlug = ProjectWorkspaceSecurity.sanitizeSlug(baseCopyName, fallback: "project-copy")
        var candidateSlug = baseSlug
        var suffix = 2
        while existingSlugs.contains(candidateSlug) {
            candidateSlug = String("\(baseSlug)-\(suffix)".prefix(48))
            suffix += 1
        }

        let now = Date()
        let copyProject = ShermanProject(
            id: UUID().uuidString.lowercased(),
            slug: candidateSlug,
            name: String(baseCopyName.prefix(80)),
            description: sourceProject.description,
            createdAt: now,
            updatedAt: now
        )
        let targetBase = ["projects", candidateSlug]
        let dirFD = try openOrCreateDirectoryTree(parentFD: rootFD, components: targetBase)
        _ = Darwin.close(dirFD)
        for sub in ["shared", "runs"] {
            let subFD = try openOrCreateDirectoryTree(parentFD: rootFD, components: targetBase + [sub])
            _ = Darwin.close(subFD)
        }
        try writeJSONLocked(copyProject, rootFD: rootFD, components: targetBase + ["project.json"])

        let sourceSharedRel = "projects/\(sourceSlug)/shared"
        if let sharedItems = try? listDirectoryLocked(rootFD: rootFD, relativePath: sourceSharedRel) {
            for item in sharedItems where item.kind == .file {
                if let itemComps = ProjectWorkspaceSecurity.validatedRelativeComponents(item.relativePath),
                   let data = try? readFileLocked(rootFD: rootFD, components: itemComps, maxBytes: ProjectWorkspaceSecurity.maximumFileBytes) {
                    try writeFileAtomicLocked(
                        rootFD: rootFD,
                        components: targetBase + ["shared", item.name],
                        data: data,
                        ensureDirectories: true
                    )
                }
            }
        }
        return copyProject
    }

    public func renameEntry(rootURL: URL, relativePath: String, newName: String) throws -> String {
        lock.lock(); defer { lock.unlock() }
        guard let components = ProjectWorkspaceSecurity.validatedRelativeComponents(relativePath),
              let oldName = components.last,
              !components.isEmpty else {
            throw ProjectWorkspaceFSError.invalidRelativePath
        }
        let cleanNewName = ProjectWorkspaceSecurity.sanitizeFilename(newName, fallback: oldName)
        guard cleanNewName != oldName else {
            return relativePath
        }

        let parentComponents = Array(components.dropLast())
        let rootFD = try openPinnedRootDirectory(at: rootURL)
        defer { _ = Darwin.close(rootFD) }

        let parentFD = parentComponents.isEmpty
            ? dup(rootFD)
            : try openExistingDirectoryTreeLocked(rootFD: rootFD, components: parentComponents)
        guard parentFD >= 0 else {
            throw ProjectWorkspaceFSError.openObjectFailed(errno)
        }
        defer { _ = Darwin.close(parentFD) }

        var oldStat = stat()
        guard oldName.withCString({ fstatat(parentFD, $0, &oldStat, AT_SYMLINK_NOFOLLOW) }) == 0 else {
            throw ProjectWorkspaceFSError.openObjectFailed(errno)
        }
        guard (oldStat.st_mode & S_IFMT) != S_IFLNK else {
            throw ProjectWorkspaceFSError.symlinkBlocked(oldName)
        }

        var dstStat = stat()
        if cleanNewName.withCString({ fstatat(parentFD, $0, &dstStat, AT_SYMLINK_NOFOLLOW) }) == 0 {
            throw ProjectWorkspaceFSError.writeFailed(EEXIST)
        }

        let rc = oldName.withCString { srcPtr in
            cleanNewName.withCString { dstPtr in
                renameat(parentFD, srcPtr, parentFD, dstPtr)
            }
        }
        guard rc == 0 else {
            throw ProjectWorkspaceFSError.writeFailed(errno)
        }

        return (parentComponents + [cleanNewName]).joined(separator: "/")
    }

    public func duplicateEntry(rootURL: URL, relativePath: String) throws -> String {
        lock.lock(); defer { lock.unlock() }
        guard let components = ProjectWorkspaceSecurity.validatedRelativeComponents(relativePath),
              let oldName = components.last,
              !components.isEmpty else {
            throw ProjectWorkspaceFSError.invalidRelativePath
        }
        let rootFD = try openPinnedRootDirectory(at: rootURL)
        defer { _ = Darwin.close(rootFD) }

        let data = try readFileLocked(rootFD: rootFD, components: components, maxBytes: ProjectWorkspaceSecurity.maximumFileBytes)
        let parentComponents = Array(components.dropLast())
        let parentRel = parentComponents.isEmpty ? "." : parentComponents.joined(separator: "/")
        let existingNames = Set((try? listDirectoryLocked(rootFD: rootFD, relativePath: parentRel).map(\.name)) ?? [])

        let nsName = oldName as NSString
        let ext = nsName.pathExtension
        let stem = nsName.deletingPathExtension
        let copyBase = ext.isEmpty ? "\(stem)-copy" : "\(stem)-copy.\(ext)"
        var candidate = copyBase
        var idx = 2
        while existingNames.contains(candidate) {
            candidate = ext.isEmpty ? "\(stem)-copy-\(idx)" : "\(stem)-copy-\(idx).\(ext)"
            idx += 1
        }
        let targetComponents = parentComponents + [candidate]
        try writeFileAtomicLocked(rootFD: rootFD, components: targetComponents, data: data, ensureDirectories: false)
        return targetComponents.joined(separator: "/")
    }

    public func moveToTrash(rootURL: URL, relativePath: String) throws {
        lock.lock(); defer { lock.unlock() }
        guard let components = ProjectWorkspaceSecurity.validatedRelativeComponents(relativePath),
              let filename = components.last,
              !components.isEmpty else {
            throw ProjectWorkspaceFSError.invalidRelativePath
        }
        let rootFD = try openPinnedRootDirectory(at: rootURL)
        defer { _ = Darwin.close(rootFD) }

        let parentComponents = Array(components.dropLast())
        let parentFD = parentComponents.isEmpty
            ? dup(rootFD)
            : try openExistingDirectoryTreeLocked(rootFD: rootFD, components: parentComponents)
        guard parentFD >= 0 else {
            throw ProjectWorkspaceFSError.openObjectFailed(errno)
        }
        defer { _ = Darwin.close(parentFD) }

        // Ensure target exists at this pinned parent directory without following symlinks on parent.
        var targetStat = stat()
        let statOK = filename.withCString { fstatat(parentFD, $0, &targetStat, AT_SYMLINK_NOFOLLOW) }
        guard statOK == 0 else {
            throw ProjectWorkspaceFSError.openObjectFailed(errno)
        }

        var pathBuffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(parentFD, F_GETPATH, &pathBuffer) == 0 else {
            throw ProjectWorkspaceFSError.trashFailed("Unable to resolve pinned parent directory path.")
        }
        let nulIndex = pathBuffer.firstIndex(of: 0) ?? pathBuffer.endIndex
        let parentPath = String(decoding: pathBuffer[..<nulIndex].map { UInt8(bitPattern: $0) }, as: UTF8.self)
        let targetURL = URL(fileURLWithPath: parentPath, isDirectory: true).appendingPathComponent(filename)

        var resultingURL: NSURL?
        do {
            try FileManager.default.trashItem(at: targetURL, resultingItemURL: &resultingURL)
        } catch {
            throw ProjectWorkspaceFSError.trashFailed(error.localizedDescription)
        }
    }

    // MARK: - Internal Locked Primitives

    private func persistProjectLocked(_ project: ShermanProject, rootFD: Int32) throws {
        let projectComponents = ["projects", project.slug]
        let projFD = try openOrCreateDirectoryTree(parentFD: rootFD, components: projectComponents)
        _ = Darwin.close(projFD)

        for sub in ["shared", "runs"] {
            let subFD = try openOrCreateDirectoryTree(parentFD: rootFD, components: projectComponents + [sub])
            _ = Darwin.close(subFD)
        }
        try writeJSONLocked(project, rootFD: rootFD, components: projectComponents + ["project.json"])
    }

    private func scanProjects(rootFD: Int32, rootURL: URL) throws -> [ShermanProject] {
        guard let dirs = try? listDirectoryLocked(rootFD: rootFD, relativePath: "projects") else {
            return []
        }
        var projects: [ShermanProject] = []
        for entry in dirs where entry.kind == .directory {
            let components = ["projects", entry.name, "project.json"]
            if let decoded = try? readJSONLocked(ShermanProject.self, rootFD: rootFD, components: components) {
                projects.append(decoded)
            }
        }
        return projects
    }

    private func sortProjects(_ projects: [ShermanProject]) -> [ShermanProject] {
        projects.sorted { lhs, rhs in
            if lhs.slug == Self.defaultInboxSlug && rhs.slug != Self.defaultInboxSlug { return true }
            if rhs.slug == Self.defaultInboxSlug && lhs.slug != Self.defaultInboxSlug { return false }
            return lhs.updatedAt > rhs.updatedAt
        }
    }

    private func ensureDirectoryExists(at url: URL, permissions: Int) throws {
        guard url.isFileURL, !url.path.isEmpty, !url.path.contains("\0") else {
            throw ProjectWorkspaceFSError.invalidRootPath
        }
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) {
            if !isDir.boolValue {
                throw ProjectWorkspaceFSError.invalidRootPath
            }
            return
        }
        try FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: permissions]
        )
    }

    func openPinnedRootDirectory(at rootURL: URL) throws -> Int32 {
        guard rootURL.isFileURL, !rootURL.path.isEmpty, !rootURL.path.contains("\0") else {
            throw ProjectWorkspaceFSError.invalidRootPath
        }
        let fd = rootURL.path.withCString {
            Darwin.open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard fd >= 0 else {
            if errno == ELOOP {
                throw ProjectWorkspaceFSError.symlinkBlocked(rootURL.path)
            }
            throw ProjectWorkspaceFSError.openRootFailed(errno)
        }
        return fd
    }

    private static func verifySameDevice(fd: Int32, expectedDevice: dev_t, component: String) throws {
        var st = stat()
        guard fstat(fd, &st) == 0 else {
            throw ProjectWorkspaceFSError.openObjectFailed(errno)
        }
        guard st.st_dev == expectedDevice else {
            throw ProjectWorkspaceFSError.symlinkBlocked("cross_mount:\(component)")
        }
    }

    func openExistingDirectoryTreeLocked(rootFD: Int32, components: [String]) throws -> Int32 {
        var rootStat = stat()
        guard fstat(rootFD, &rootStat) == 0 else {
            throw ProjectWorkspaceFSError.openRootFailed(errno)
        }
        let expectedDevice = rootStat.st_dev

        var currentFD = dup(rootFD)
        guard currentFD >= 0 else { throw ProjectWorkspaceFSError.openRootFailed(errno) }

        for component in components {
            let nextFD = component.withCString {
                openat(currentFD, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            }
            _ = Darwin.close(currentFD)
            guard nextFD >= 0 else {
                if errno == ELOOP {
                    throw ProjectWorkspaceFSError.symlinkBlocked(component)
                }
                throw ProjectWorkspaceFSError.openObjectFailed(errno)
            }
            do {
                try Self.verifySameDevice(fd: nextFD, expectedDevice: expectedDevice, component: component)
            } catch {
                _ = Darwin.close(nextFD)
                throw error
            }
            currentFD = nextFD
        }
        return currentFD
    }

    func openOrCreateDirectoryTree(parentFD: Int32, components: [String]) throws -> Int32 {
        var rootStat = stat()
        guard fstat(parentFD, &rootStat) == 0 else {
            throw ProjectWorkspaceFSError.openRootFailed(errno)
        }
        let expectedDevice = rootStat.st_dev

        var currentFD = dup(parentFD)
        guard currentFD >= 0 else { throw ProjectWorkspaceFSError.openRootFailed(errno) }

        for component in components {
            var nextFD = component.withCString {
                openat(currentFD, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            }
            if nextFD < 0 && errno == ENOENT {
                let mkResult = component.withCString {
                    mkdirat(currentFD, $0, 0o700)
                }
                if mkResult == 0 || errno == EEXIST {
                    nextFD = component.withCString {
                        openat(currentFD, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                    }
                }
            }
            _ = Darwin.close(currentFD)
            guard nextFD >= 0 else {
                if errno == ELOOP {
                    throw ProjectWorkspaceFSError.symlinkBlocked(component)
                }
                throw ProjectWorkspaceFSError.openObjectFailed(errno)
            }
            do {
                try Self.verifySameDevice(fd: nextFD, expectedDevice: expectedDevice, component: component)
            } catch {
                _ = Darwin.close(nextFD)
                throw error
            }
            currentFD = nextFD
        }
        return currentFD
    }

    private func listDirectoryLocked(rootFD: Int32, relativePath: String) throws -> [WorkspaceManagedEntry] {
        guard let components = ProjectWorkspaceSecurity.validatedRelativeComponents(relativePath) else {
            throw ProjectWorkspaceFSError.invalidRelativePath
        }
        let dirFD = components.isEmpty
            ? dup(rootFD)
            : try openExistingDirectoryTreeLocked(rootFD: rootFD, components: components)
        guard dirFD >= 0 else {
            throw ProjectWorkspaceFSError.openObjectFailed(errno)
        }

        guard let dirStream = fdopendir(dirFD) else {
            _ = Darwin.close(dirFD)
            throw ProjectWorkspaceFSError.openObjectFailed(errno)
        }
        defer { closedir(dirStream) }

        let streamFD = dirfd(dirStream)
        let prefix = components.isEmpty ? "" : components.joined(separator: "/") + "/"
        var entries: [WorkspaceManagedEntry] = []

        while let rawEntry = readdir(dirStream) {
            var entry = rawEntry.pointee
            let nameLength = Int(entry.d_namlen)
            let name = withUnsafePointer(to: &entry.d_name) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: nameLength + 1) { cPtr in
                    String(cString: cPtr)
                }
            }
            if name == "." || name == ".." || name == ".DS_Store" || name.hasPrefix(".shermanst-tmp-") {
                continue
            }

            var st = stat()
            guard name.withCString({ fstatat(streamFD, $0, &st, AT_SYMLINK_NOFOLLOW) }) == 0 else {
                continue
            }
            let fileType = st.st_mode & S_IFMT
            // Skip symlinks and special files fail-closed.
            guard fileType == S_IFREG || fileType == S_IFDIR else {
                continue
            }

            let kind: WorkspaceManagedEntry.Kind = (fileType == S_IFDIR) ? .directory : .file
            let size = (fileType == S_IFREG) ? UInt64(max(0, st.st_size)) : 0
            let modDate = Date(
                timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec)
                    + (TimeInterval(st.st_mtimespec.tv_nsec) / 1_000_000_000.0)
            )
            entries.append(WorkspaceManagedEntry(
                name: name,
                relativePath: prefix + name,
                kind: kind,
                sizeBytes: size,
                modifiedAt: modDate
            ))
        }

        return entries.sorted { lhs, rhs in
            if lhs.kind != rhs.kind { return lhs.kind == .directory }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    func readFileLocked(rootFD: Int32, components: [String], maxBytes: Int) throws -> Data {
        guard let filename = components.last, !filename.isEmpty else {
            throw ProjectWorkspaceFSError.invalidRelativePath
        }
        let parentComponents = Array(components.dropLast())
        let parentFD = parentComponents.isEmpty
            ? dup(rootFD)
            : try openExistingDirectoryTreeLocked(rootFD: rootFD, components: parentComponents)
        guard parentFD >= 0 else {
            throw ProjectWorkspaceFSError.openObjectFailed(errno)
        }
        defer { _ = Darwin.close(parentFD) }

        let fileFD = filename.withCString {
            openat(parentFD, $0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard fileFD >= 0 else {
            if errno == ELOOP {
                throw ProjectWorkspaceFSError.symlinkBlocked(filename)
            }
            throw ProjectWorkspaceFSError.openObjectFailed(errno)
        }
        defer { _ = Darwin.close(fileFD) }

        var st = stat()
        guard fstat(fileFD, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            throw ProjectWorkspaceFSError.readFailed
        }
        if st.st_size > Int64(maxBytes) {
            throw ProjectWorkspaceFSError.payloadTooLarge
        }

        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
            let count = Darwin.read(fileFD, &buffer, buffer.count)
            if count < 0 {
                if errno == EINTR { continue }
                throw ProjectWorkspaceFSError.readFailed
            }
            if count == 0 { break }
            if result.count + count > maxBytes {
                throw ProjectWorkspaceFSError.payloadTooLarge
            }
            result.append(contentsOf: buffer.prefix(count))
        }
        return result
    }

    func writeFileAtomicLocked(
        rootFD: Int32,
        components: [String],
        data: Data,
        ensureDirectories: Bool
    ) throws {
        guard let filename = components.last, !filename.isEmpty else {
            throw ProjectWorkspaceFSError.invalidRelativePath
        }
        let parentComponents = Array(components.dropLast())
        let parentFD: Int32
        if parentComponents.isEmpty {
            parentFD = dup(rootFD)
        } else if ensureDirectories {
            parentFD = try openOrCreateDirectoryTree(parentFD: rootFD, components: parentComponents)
        } else {
            parentFD = try openExistingDirectoryTreeLocked(rootFD: rootFD, components: parentComponents)
        }
        guard parentFD >= 0 else {
            throw ProjectWorkspaceFSError.openObjectFailed(errno)
        }
        defer { _ = Darwin.close(parentFD) }

        var existingStat = stat()
        if filename.withCString({ fstatat(parentFD, $0, &existingStat, AT_SYMLINK_NOFOLLOW) }) == 0,
           (existingStat.st_mode & S_IFMT) == S_IFLNK {
            throw ProjectWorkspaceFSError.symlinkBlocked(filename)
        }

        let tempName = ".shermanst-tmp-\(UUID().uuidString.lowercased().prefix(12))"
        let tempFD = tempName.withCString {
            openat(parentFD, $0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        }
        guard tempFD >= 0 else {
            throw ProjectWorkspaceFSError.writeFailed(errno)
        }

        let wroteAll = Self.writeAll(data, to: tempFD)
        if wroteAll {
            _ = Darwin.fsync(tempFD)
        }
        _ = Darwin.close(tempFD)
        guard wroteAll else {
            _ = tempName.withCString { unlinkat(parentFD, $0, 0) }
            throw ProjectWorkspaceFSError.writeFailed(EIO)
        }

        let renamed = tempName.withCString { src in
            filename.withCString { dst in
                renameat(parentFD, src, parentFD, dst)
            }
        }
        guard renamed == 0 else {
            let err = errno
            _ = tempName.withCString { unlinkat(parentFD, $0, 0) }
            throw ProjectWorkspaceFSError.writeFailed(err)
        }
        _ = Darwin.fsync(parentFD)
    }

    /// Removes orphaned `.shermanst-tmp-*` files older than `maxAgeSeconds` inside the pinned root subtree.
    public func cleanupStaleTemporaryFiles(
        in rootURL: URL,
        olderThanSeconds maxAgeSeconds: TimeInterval = 3_600
    ) {
        lock.lock(); defer { lock.unlock() }
        guard let rootFD = try? openPinnedRootDirectory(at: rootURL) else { return }
        defer { _ = Darwin.close(rootFD) }
        cleanupStaleTemporaryFilesLocked(dirFD: rootFD, cutoffTimestamp: Date().timeIntervalSince1970 - maxAgeSeconds)
    }

    private func cleanupStaleTemporaryFilesLocked(dirFD: Int32, cutoffTimestamp: TimeInterval) {
        let dupFD = dup(dirFD)
        guard dupFD >= 0, let stream = fdopendir(dupFD) else {
            if dupFD >= 0 { _ = Darwin.close(dupFD) }
            return
        }
        defer { closedir(stream) }
        let streamFD = dirfd(stream)
        while let rawEntry = readdir(stream) {
            var entry = rawEntry.pointee
            let nameLength = Int(entry.d_namlen)
            let name = withUnsafePointer(to: &entry.d_name) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: nameLength + 1) { String(cString: $0) }
            }
            if name == "." || name == ".." { continue }
            var st = stat()
            guard name.withCString({ fstatat(streamFD, $0, &st, AT_SYMLINK_NOFOLLOW) }) == 0 else { continue }
            let fileType = st.st_mode & S_IFMT
            if fileType == S_IFREG && name.hasPrefix(".shermanst-tmp-") {
                let mtime = TimeInterval(st.st_mtimespec.tv_sec)
                if mtime <= cutoffTimestamp {
                    _ = name.withCString { unlinkat(streamFD, $0, 0) }
                }
            } else if fileType == S_IFDIR {
                let subFD = name.withCString { openat(streamFD, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
                if subFD >= 0 {
                    cleanupStaleTemporaryFilesLocked(dirFD: subFD, cutoffTimestamp: cutoffTimestamp)
                    _ = Darwin.close(subFD)
                }
            }
        }
    }

    private func writeJSONLocked<T: Encodable>(_ value: T, rootFD: Int32, components: [String]) throws {
        let data: Data
        do {
            data = try encoder.encode(value)
        } catch {
            throw ProjectWorkspaceFSError.encodingFailed
        }
        try writeFileAtomicLocked(rootFD: rootFD, components: components, data: data, ensureDirectories: true)
    }

    private func readJSONLocked<T: Decodable>(_ type: T.Type, rootFD: Int32, components: [String]) throws -> T {
        let data = try readFileLocked(rootFD: rootFD, components: components, maxBytes: ProjectWorkspaceSecurity.maximumFileBytes)
        return try decoder.decode(T.self, from: data)
    }

    private static func writeAll(_ data: Data, to fd: Int32) -> Bool {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return data.isEmpty }
            var offset = 0
            while offset < raw.count {
                let n = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                guard n > 0 else { return false }
                offset += n
            }
            return true
        }
    }
}
