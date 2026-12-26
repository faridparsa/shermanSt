import Darwin
import Dispatch
import Foundation
import ShermanStCore

// MARK: - Supervised Terminal PID Registry & Ancestry Inspector

/// Thread-safe registry of currently running supervised `terminal.run` and `terminal.spawn`
/// host child PIDs so `AdminCLISocketServer` can reject state-changing calls from descendants.
final class SupervisedTerminalProcessRegistry: @unchecked Sendable {
    static let shared = SupervisedTerminalProcessRegistry()

    private let lock = NSLock()
    private var pids: Set<Int32> = []

    init() {}

    func register(pid: Int32) {
        guard pid > 1 else { return }
        lock.withLock {
            _ = pids.insert(pid)
        }
    }

    func unregister(pid: Int32) {
        guard pid > 1 else { return }
        lock.withLock {
            _ = pids.remove(pid)
        }
    }

    func activePIDs() -> Set<Int32> {
        lock.withLock { pids }
    }
}

enum SupervisedTerminalAncestryStatus: Equatable, Sendable {
    case clean
    case descendsFromSupervisedTerminal(matchedPID: Int32)
    case unresolved(String)
}

enum SupervisedTerminalAncestryInspector {
    typealias ParentPIDProvider = @Sendable (Int32) -> Int32?

    static let darwinParentPIDProvider: ParentPIDProvider = { pid in
        guard pid > 1 else { return nil }
        var info = proc_bsdinfo()
        let expectedSize = Int32(MemoryLayout<proc_bsdinfo>.size)
        let received = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, expectedSize)
        if received == expectedSize {
            return Int32(info.pbi_ppid)
        }
        // Fallback: sysctl KERN_PROC_PID can read parent PIDs even for setuid-root
        // ancestors such as /usr/bin/login spawned by Terminal.app.
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var kinfo = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        let result = mib.withUnsafeMutableBufferPointer { mibPtr -> Int32 in
            guard let base = mibPtr.baseAddress else { return -1 }
            return sysctl(base, u_int(mibPtr.count), &kinfo, &size, nil, 0)
        }
        guard result == 0, size >= MemoryLayout<kinfo_proc>.size else { return nil }
        return kinfo.kp_eproc.e_ppid
    }

    static func inspect(
        peerPID: Int32,
        supervisedPIDs: Set<Int32>,
        parentPIDProvider: ParentPIDProvider = darwinParentPIDProvider,
        maxDepth: Int = 64
    ) -> SupervisedTerminalAncestryStatus {
        guard peerPID > 1 else {
            return .unresolved("Invalid peer PID (\(peerPID)).")
        }

        var current = peerPID
        var visited = Set<Int32>()

        for _ in 0..<maxDepth {
            if supervisedPIDs.contains(current) {
                return .descendsFromSupervisedTerminal(matchedPID: current)
            }
            if !visited.insert(current).inserted {
                return .unresolved("Cycle detected while inspecting process ancestry at PID \(current).")
            }
            guard let parent = parentPIDProvider(current) else {
                return .unresolved("Unable to resolve parent process for PID \(current).")
            }
            if parent <= 1 {
                if supervisedPIDs.contains(parent) {
                    return .descendsFromSupervisedTerminal(matchedPID: parent)
                }
                return .clean
            }
            current = parent
        }

        return .unresolved("Process ancestry exceeded maximum depth (\(maxDepth)).")
    }
}

// MARK: - Local Human Confirmation Coordinator for Privilege Writes

struct AdminPrivilegedConfirmationRequest: Identifiable, Sendable {
    let id: UUID
    let title: String
    let summary: String
    let details: [String]
    let command: AdminCLICommand
}

@MainActor
final class AdminPrivilegedConfirmationModel: ObservableObject {
    static let shared = AdminPrivilegedConfirmationModel()

    @Published var activeRequest: AdminPrivilegedConfirmationRequest?

    private var continuations: [UUID: CheckedContinuation<Bool, Never>] = [:]
    private var isInteractiveUIAvailable: Bool = false
    private var testOverrideHandler: (@Sendable (AdminPrivilegedConfirmationRequest) async -> Bool)?

    init() {}

    func markInteractiveUIAvailable(_ available: Bool) {
        isInteractiveUIAvailable = available
        if !available {
            cancelPending()
        }
    }

    func setTestConfirmationHandler(_ handler: (@Sendable (AdminPrivilegedConfirmationRequest) async -> Bool)?) {
        testOverrideHandler = handler
    }

    func requestConfirmation(
        title: String,
        summary: String,
        details: [String],
        command: AdminCLICommand,
        timeoutSeconds: TimeInterval = 120
    ) async -> Bool {
        let req = AdminPrivilegedConfirmationRequest(
            id: UUID(),
            title: title,
            summary: summary,
            details: details,
            command: command
        )

        if let testOverrideHandler {
            return await testOverrideHandler(req)
        }

        guard isInteractiveUIAvailable, activeRequest == nil else {
            return false
        }

        return await withCheckedContinuation { continuation in
            continuations[req.id] = continuation
            activeRequest = req
            NotificationCenter.default.post(name: AdminCLISocketServer.confirmationRequestedNotification, object: nil)

            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(max(1, timeoutSeconds) * 1_000_000_000))
                self?.resolve(requestID: req.id, approved: false)
            }
        }
    }

    func resolve(requestID: UUID, approved: Bool) {
        guard let continuation = continuations.removeValue(forKey: requestID) else { return }
        if activeRequest?.id == requestID {
            activeRequest = nil
        }
        continuation.resume(returning: approved)
    }

    func cancelPending() {
        let ids = Array(continuations.keys)
        for id in ids {
            resolve(requestID: id, approved: false)
        }
    }
}

// MARK: - Runtime Dependencies Container

@MainActor
final class AdminCLIRuntimeDeps {
    static let shared = AdminCLIRuntimeDeps()

    var coordinator: SettingsBundleCoordinator = .shared
    var scopeStore: ScopedProfileStore = .shared
    var scopeUIState: ProfileScopeUIState = .shared
    var guiPolicyStore: SupervisedGUIPolicyStore = .shared
    var confirmationModel: AdminPrivilegedConfirmationModel = .shared

    weak var hudController: SupervisionHUDController?
    weak var connectionManager: ControlPlaneConnectionManager?
    weak var projectWorkspaceManager: ProjectWorkspaceManager?
    weak var sshConnectionManager: SSHGuestConnectionManager?
    #if arch(arm64)
    weak var agentVMManager: AgentVMManager?
    #endif
}

// MARK: - Admin Unix Domain Socket Server (0600 + LOCAL_PEERCRED + Anti-Self-Escalation)

final class AdminCLISocketServer: @unchecked Sendable {
    static let shared = AdminCLISocketServer()
    static let confirmationRequestedNotification = Notification.Name("ShermanSt.adminCLIConfirmationRequested")

    static var defaultSocketPath: String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/ShermanSt", isDirectory: true)
            .appendingPathComponent(AdminCLIProtocol.socketFileName, isDirectory: false).path
    }

    private let socketPath: String
    private let registry: SupervisedTerminalProcessRegistry
    private let parentPIDProvider: SupervisedTerminalAncestryInspector.ParentPIDProvider
    private let strictAncestryMode: Bool
    private let runtimeDeps: AdminCLIRuntimeDeps?
    private let expectedUIDOverride: uid_t?

    private let lock = NSLock()
    private var listenFD: Int32 = -1
    private var running = false

    init(
        socketPath: String = AdminCLISocketServer.defaultSocketPath,
        registry: SupervisedTerminalProcessRegistry = .shared,
        parentPIDProvider: @escaping SupervisedTerminalAncestryInspector.ParentPIDProvider = SupervisedTerminalAncestryInspector.darwinParentPIDProvider,
        strictAncestryMode: Bool = true,
        runtimeDeps: AdminCLIRuntimeDeps? = nil,
        expectedUIDOverride: uid_t? = nil
    ) {
        self.socketPath = socketPath
        self.registry = registry
        self.parentPIDProvider = parentPIDProvider
        self.strictAncestryMode = strictAncestryMode
        self.runtimeDeps = runtimeDeps
        self.expectedUIDOverride = expectedUIDOverride
    }

    var isRunning: Bool {
        lock.withLock { running }
    }

    func start() -> Bool {
        lock.lock()
        if running {
            lock.unlock()
            return true
        }
        lock.unlock()

        let parentURL = URL(fileURLWithPath: socketPath).deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(
                at: parentURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parentURL.path)
        } catch {
            return false
        }

        // Safely check existing entry: never unlink a live listener or non-socket file/symlink.
        var existingStat = stat()
        if lstat(socketPath, &existingStat) == 0 {
            guard (existingStat.st_mode & S_IFMT) == S_IFSOCK else {
                return false
            }
            if isLiveSocketListener(at: socketPath) {
                return false
            }
            guard Darwin.unlink(socketPath) == 0 else {
                return false
            }
        }

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)

        var address = sockaddr_un()
        let pathBytes = Array(socketPath.utf8CString)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        let length = MemoryLayout<UInt8>.size + MemoryLayout<sa_family_t>.size + pathBytes.count
        guard pathBytes.count <= capacity, length <= Int(UInt8.max) else {
            _ = Darwin.close(fd)
            return false
        }
        address.sun_len = UInt8(length)
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            for (index, byte) in pathBytes.enumerated() {
                raw[index] = UInt8(bitPattern: byte)
            }
        }

        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(length))
            }
        }
        guard bound == 0 else {
            _ = Darwin.close(fd)
            return false
        }

        guard chmod(socketPath, 0o600) == 0,
              verifySocketPermissions(path: socketPath, fd: fd) else {
            _ = Darwin.close(fd)
            _ = Darwin.unlink(socketPath)
            return false
        }

        guard Darwin.listen(fd, 8) == 0 else {
            _ = Darwin.close(fd)
            _ = Darwin.unlink(socketPath)
            return false
        }

        lock.lock()
        listenFD = fd
        running = true
        lock.unlock()

        Thread.detachNewThread { [weak self] in
            self?.acceptLoop(listenFD: fd)
        }
        return true
    }

    func stop() {
        lock.lock()
        let fd = listenFD
        listenFD = -1
        running = false
        lock.unlock()

        if fd >= 0 {
            _ = Darwin.shutdown(fd, SHUT_RDWR)
            _ = Darwin.close(fd)
        }
        _ = Darwin.unlink(socketPath)
    }

    private func verifySocketPermissions(path: String, fd: Int32) -> Bool {
        var lst = stat()
        guard lstat(path, &lst) == 0,
              (lst.st_mode & S_IFMT) == S_IFSOCK,
              (lst.st_mode & 0o777) == 0o600,
              lst.st_uid == geteuid() else {
            return false
        }
        var fst = stat()
        guard fstat(fd, &fst) == 0,
              fst.st_uid == geteuid() else {
            return false
        }
        return true
    }

    private func isLiveSocketListener(at path: String) -> Bool {
        let probeFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard probeFD >= 0 else { return false }
        defer { _ = Darwin.close(probeFD) }

        var address = sockaddr_un()
        let pathBytes = Array(path.utf8CString)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        let length = MemoryLayout<UInt8>.size + MemoryLayout<sa_family_t>.size + pathBytes.count
        guard pathBytes.count <= capacity, length <= Int(UInt8.max) else { return false }
        address.sun_len = UInt8(length)
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            for (index, byte) in pathBytes.enumerated() {
                raw[index] = UInt8(bitPattern: byte)
            }
        }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(probeFD, $0, socklen_t(length))
            }
        }
        return connected == 0
    }

    private func acceptLoop(listenFD: Int32) {
        while isRunning {
            let clientFD = Darwin.accept(listenFD, nil, nil)
            if clientFD < 0 {
                if errno == EINTR { continue }
                break
            }
            _ = fcntl(clientFD, F_SETFD, FD_CLOEXEC)
            var noSigPipe: Int32 = 1
            _ = withUnsafePointer(to: &noSigPipe) {
                setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, $0, socklen_t(MemoryLayout<Int32>.size))
            }
            Thread.detachNewThread { [weak self] in
                self?.handleClient(fd: clientFD)
            }
        }
    }

    private func verifyPeerCredentials(fd: Int32) -> (uid: uid_t, pid: pid_t)? {
        let expectedUID = expectedUIDOverride ?? geteuid()

        var peerUID: uid_t = 0
        var peerGID: gid_t = 0
        guard getpeereid(fd, &peerUID, &peerGID) == 0,
              peerUID == expectedUID else {
            return nil
        }

        var cred = xucred()
        var credLen = socklen_t(MemoryLayout<xucred>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERCRED, &cred, &credLen) == 0,
              credLen == socklen_t(MemoryLayout<xucred>.size),
              cred.cr_version == XUCRED_VERSION,
              cred.cr_uid == expectedUID else {
            return nil
        }

        var peerPID: pid_t = 0
        var pidLen = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &peerPID, &pidLen) == 0,
              pidLen == socklen_t(MemoryLayout<pid_t>.size),
              peerPID > 1 else {
            return nil
        }

        return (peerUID, peerPID)
    }

    private func handleClient(fd: Int32) {
        defer { _ = Darwin.close(fd) }

        guard let peer = verifyPeerCredentials(fd: fd) else {
            return
        }

        guard let rawRequest = readLine(from: fd, maximumBytes: AdminCLIProtocol.maximumFrameBytes) else {
            return
        }

        let request: AdminCLIRequest
        do {
            request = try AdminCLIFrameCodec.decodeRequestLine(rawRequest)
        } catch let protoError as AdminCLIProtocolError {
            let errResp = AdminCLIResponse(
                requestID: "unknown",
                exitCode: .error,
                riskClass: .readOnly,
                message: protoError.description
            )
            if let encoded = try? AdminCLIFrameCodec.encodeResponseLine(errResp) {
                _ = writeAll(encoded, to: fd)
            }
            return
        } catch {
            return
        }

        let semaphore = DispatchSemaphore(value: 0)
        let box = ResponseBox()
        let depsOverride = runtimeDeps
        let registry = self.registry
        let parentProvider = self.parentPIDProvider
        let strict = self.strictAncestryMode

        Task { @MainActor in
            let deps = depsOverride ?? AdminCLIRuntimeDeps.shared
            let response = await Self.executeRequest(
                request,
                kernelPeerPID: peer.pid,
                registry: registry,
                parentPIDProvider: parentProvider,
                strictAncestryMode: strict,
                deps: deps
            )
            box.set(response)
            semaphore.signal()
        }
        semaphore.wait()

        if let response = box.get(),
           let encoded = try? AdminCLIFrameCodec.encodeResponseLine(response) {
            _ = writeAll(encoded, to: fd)
        }
    }

    // MARK: - Request Dispatch & Anti-Self-Escalation

    @MainActor
    static func executeRequest(
        _ request: AdminCLIRequest,
        kernelPeerPID: Int32,
        registry: SupervisedTerminalProcessRegistry,
        parentPIDProvider: SupervisedTerminalAncestryInspector.ParentPIDProvider,
        strictAncestryMode: Bool,
        deps: AdminCLIRuntimeDeps
    ) async -> AdminCLIResponse {
        // Resolve initial risk classification (and refine config.import after computing diff).
        var resolvedImportEnvelope: SettingsBundleEnvelope? = nil
        var resolvedImportStrategy: SettingsBundleImportStrategy = .merge
        var resolvedImportSections: Set<SettingsBundleSection> = Set(SettingsBundleSection.allCases)
        var resolvedImportDiff: SettingsBundleDiff? = nil
        var importHasPrivilegeExpansions: Bool? = nil

        if request.command == .configImport {
            // Authenticate / verify anti-self-escalation BEFORE reading any referenced payload file on disk.
            let preAncestry = SupervisedTerminalAncestryInspector.inspect(
                peerPID: kernelPeerPID,
                supervisedPIDs: registry.activePIDs(),
                parentPIDProvider: parentPIDProvider
            )
            switch preAncestry {
            case .clean:
                break
            case .descendsFromSupervisedTerminal(let matchedPID):
                return AdminCLIResponse(
                    requestID: request.requestID,
                    exitCode: .denied,
                    riskClass: .privilegeWrite,
                    message: "Denied: supervised terminal process (PID \(matchedPID)) cannot invoke 'config.import'."
                )
            case .unresolved(let reason):
                if strictAncestryMode {
                    return AdminCLIResponse(
                        requestID: request.requestID,
                        exitCode: .denied,
                        riskClass: .privilegeWrite,
                        message: "Denied: unable to verify caller ancestry for 'config.import' (\(reason))."
                    )
                }
            }
            if let rawStrategy = request.arguments["strategy"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               let parsed = SettingsBundleImportStrategy(rawValue: rawStrategy) {
                resolvedImportStrategy = parsed
            }
            if let rawSections = request.arguments["sections"], !rawSections.isEmpty {
                let parts = rawSections.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                let parsedSet = Set(parts.compactMap(SettingsBundleSection.init(rawValue:)))
                if !parsedSet.isEmpty {
                    resolvedImportSections = parsedSet
                }
            }
            do {
                let bundleData: Data
                if let inlineJSON = request.arguments["bundle_json"], let data = inlineJSON.data(using: .utf8) {
                    guard data.count <= SettingsBundleCodec.maximumEnvelopeBytes else {
                        return AdminCLIResponse(
                            requestID: request.requestID,
                            exitCode: .error,
                            riskClass: .privilegeWrite,
                            message: "config.import payload exceeds \(SettingsBundleCodec.maximumEnvelopeBytes) byte limit."
                        )
                    }
                    bundleData = data
                } else if let path = request.arguments["path"] {
                    let expanded = (path as NSString).expandingTildeInPath
                    let fd = expanded.withCString { Darwin.open($0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC) }
                    guard fd >= 0 else {
                        return AdminCLIResponse(
                            requestID: request.requestID,
                            exitCode: .error,
                            riskClass: .privilegeWrite,
                            message: "Unable to open config bundle (errno \(errno)). Symlinks are rejected."
                        )
                    }
                    defer { _ = Darwin.close(fd) }
                    var st = stat()
                    guard fstat(fd, &st) == 0,
                          (st.st_mode & S_IFMT) == S_IFREG,
                          st.st_size >= 0,
                          st.st_size <= Int64(SettingsBundleCodec.maximumEnvelopeBytes) else {
                        return AdminCLIResponse(
                            requestID: request.requestID,
                            exitCode: .error,
                            riskClass: .privilegeWrite,
                            message: "config.import path must be a regular file within \(SettingsBundleCodec.maximumEnvelopeBytes) bytes."
                        )
                    }
                    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
                    bundleData = (try handle.read(upToCount: SettingsBundleCodec.maximumEnvelopeBytes + 1)) ?? Data()
                    guard bundleData.count <= SettingsBundleCodec.maximumEnvelopeBytes else {
                        return AdminCLIResponse(
                            requestID: request.requestID,
                            exitCode: .error,
                            riskClass: .privilegeWrite,
                            message: "config.import file exceeds \(SettingsBundleCodec.maximumEnvelopeBytes) byte limit."
                        )
                    }
                } else {
                    return AdminCLIResponse(
                        requestID: request.requestID,
                        exitCode: .error,
                        riskClass: .privilegeWrite,
                        message: "config.import requires a bundle path or payload."
                    )
                }
                let envelope = try SettingsBundleCodec.decodeAndVerify(data: bundleData)
                let diff = deps.coordinator.previewImport(
                    envelope: envelope,
                    sections: resolvedImportSections,
                    strategy: resolvedImportStrategy
                )
                resolvedImportEnvelope = envelope
                resolvedImportDiff = diff
                importHasPrivilegeExpansions = diff.hasPrivilegeExpansions
            } catch let bundleErr as SettingsBundleError {
                return AdminCLIResponse(
                    requestID: request.requestID,
                    exitCode: .error,
                    riskClass: .privilegeWrite,
                    message: bundleErr.description
                )
            } catch {
                return AdminCLIResponse(
                    requestID: request.requestID,
                    exitCode: .error,
                    riskClass: .privilegeWrite,
                    message: "Failed to read settings bundle: \(error.localizedDescription)"
                )
            }
        }

        let riskResult = AdminCLIRiskClassifier.classify(
            command: request.command,
            arguments: request.arguments,
            importHasPrivilegeExpansions: importHasPrivilegeExpansions
        )

        let riskClass: AdminCommandRiskClass
        switch riskResult {
        case .success(let classified):
            riskClass = classified
        case .failure(let protoErr):
            let exitCode: AdminCLIExitCode = {
                if case .forbiddenKey = protoErr { return .denied }
                return .error
            }()
            return AdminCLIResponse(
                requestID: request.requestID,
                exitCode: exitCode,
                riskClass: .readOnly,
                message: protoErr.description
            )
        }

        // Anti-self-escalation: never allow supervised terminal descendants (or unverified ancestry in strict mode)
        // to invoke state-changing CLI commands (`tighten`, `cosmeticWrite`, `privilegeWrite`).
        if riskClass != .readOnly {
            let ancestry = SupervisedTerminalAncestryInspector.inspect(
                peerPID: kernelPeerPID,
                supervisedPIDs: registry.activePIDs(),
                parentPIDProvider: parentPIDProvider
            )
            switch ancestry {
            case .clean:
                break
            case .descendsFromSupervisedTerminal(let matchedPID):
                return AdminCLIResponse(
                    requestID: request.requestID,
                    exitCode: .denied,
                    riskClass: riskClass,
                    message: "Denied: supervised terminal process (PID \(matchedPID)) cannot invoke state-changing command '\(request.command.rawValue)'."
                )
            case .unresolved(let reason):
                if strictAncestryMode {
                    return AdminCLIResponse(
                        requestID: request.requestID,
                        exitCode: .denied,
                        riskClass: riskClass,
                        message: "Denied: process ancestry check failed (\(reason))."
                    )
                }
            }
        }

        switch request.command {
        case .status:
            return handleStatus(request, deps: deps)

        case .pause:
            deps.hudController?.pauseSession()
            deps.hudController?.pauseTerminalSession()
            return AdminCLIResponse(
                requestID: request.requestID,
                exitCode: .ok,
                riskClass: .tighten,
                message: "Paused active GUI and terminal supervision sessions.",
                jsonPayload: encodeJSONObject(["paused": true])
            )

        case .stop:
            deps.hudController?.stopSession()
            deps.hudController?.stopTerminalSession()
            InteractivePTYSessionManager.shared.terminateAll()
            return AdminCLIResponse(
                requestID: request.requestID,
                exitCode: .ok,
                riskClass: .tighten,
                message: "Stopped active supervision sessions and terminated supervised PTYs.",
                jsonPayload: encodeJSONObject(["stopped": true])
            )

        case .configGet:
            let key = request.arguments["key"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let payload = deps.coordinator.collectCurrentPayload()
            let val = payload.appearancePreferences[key]
                ?? payload.shortcuts[key]
                ?? payload.displayAndVMPresets[key]
            guard let val else {
                return AdminCLIResponse(
                    requestID: request.requestID,
                    exitCode: .error,
                    riskClass: .readOnly,
                    message: "Configuration key '\(key)' is not set."
                )
            }
            return AdminCLIResponse(
                requestID: request.requestID,
                exitCode: .ok,
                riskClass: .readOnly,
                message: "\(key) = \(val)",
                jsonPayload: encodeJSONObject(["key": key, "value": val])
            )

        case .configSet:
            let key = request.arguments["key"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let value = request.arguments["value"] ?? ""
            return await handleConfigSet(
                request,
                key: key,
                value: value,
                riskClass: riskClass,
                deps: deps
            )

        case .configExport:
            let rawMode = request.arguments["mode"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "personal"
            let mode = SettingsBundleMode(rawValue: rawMode) ?? .personal
            do {
                let envelope = try deps.coordinator.exportEnvelope(mode: mode)
                let data = try SettingsBundleCodec.encode(envelope: envelope, prettyPrinted: true)
                if let outPath = request.arguments["output_path"]?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !outPath.isEmpty {
                    let expanded = (outPath as NSString).expandingTildeInPath
                    try data.write(to: URL(fileURLWithPath: expanded), options: .atomic)
                    _ = chmod(expanded, 0o600)
                }
                return AdminCLIResponse(
                    requestID: request.requestID,
                    exitCode: .ok,
                    riskClass: .cosmeticWrite,
                    message: "Exported \(mode.rawValue) .ssconfig bundle (SHA-256: \(String(envelope.payloadSha256.prefix(16)))…).",
                    jsonPayload: String(data: data, encoding: .utf8)
                )
            } catch {
                return AdminCLIResponse(
                    requestID: request.requestID,
                    exitCode: .error,
                    riskClass: .cosmeticWrite,
                    message: "Config export failed: \(error.localizedDescription)"
                )
            }

        case .configImport:
            guard let envelope = resolvedImportEnvelope, let diff = resolvedImportDiff else {
                return AdminCLIResponse(
                    requestID: request.requestID,
                    exitCode: .error,
                    riskClass: riskClass,
                    message: "Settings bundle could not be decoded."
                )
            }
            if riskClass == .privilegeWrite {
                let expansionSummaries = diff.items
                    .filter { $0.risk == .privilegeExpansion }
                    .prefix(8)
                    .map { "[\($0.section.displayName)] \($0.summary) (\($0.key))" }
                let approved = await deps.confirmationModel.requestConfirmation(
                    title: "Confirm Privileged Settings Import",
                    summary: "A local `shermanst config import` request wants to expand permissions (\(diff.items.count) changes).",
                    details: Array(expansionSummaries),
                    command: .configImport
                )
                guard approved else {
                    return AdminCLIResponse(
                        requestID: request.requestID,
                        exitCode: .confirmationRequired,
                        riskClass: .privilegeWrite,
                        message: "Confirmation required or declined in Sherman St UI for privilege-expanding config import."
                    )
                }
            }
            do {
                try deps.coordinator.applyImport(
                    envelope: envelope,
                    sections: resolvedImportSections,
                    strategy: resolvedImportStrategy
                )
                return AdminCLIResponse(
                    requestID: request.requestID,
                    exitCode: .ok,
                    riskClass: riskClass,
                    message: "Imported \(resolvedImportSections.count) section(s) using \(resolvedImportStrategy.rawValue) strategy.",
                    jsonPayload: encodeJSONObject([
                        "applied_sections": resolvedImportSections.map(\.rawValue).sorted(),
                        "strategy": resolvedImportStrategy.rawValue,
                        "change_count": diff.items.count
                    ])
                )
            } catch {
                return AdminCLIResponse(
                    requestID: request.requestID,
                    exitCode: .error,
                    riskClass: riskClass,
                    message: "Config import failed: \(error.localizedDescription)"
                )
            }

        case .profileList:
            let sortedScopes = deps.scopeStore.profiles.keys.sorted { $0.rawValue < $1.rawValue }
            let rows: [[String: Any]] = sortedScopes.map { scope in
                let posture = deps.scopeStore.postureSummary(for: scope)
                return [
                    "scope": scope.rawValue,
                    "connection": scope.connectionID.rawValue,
                    "target": scope.targetID.rawValue,
                    "posture": posture.label,
                    "is_strict": posture.isStrict
                ]
            }
            let summaryLines = rows.map { row in
                "\(row["scope"] as? String ?? "")  [\(row["posture"] as? String ?? "")]"
            }
            return AdminCLIResponse(
                requestID: request.requestID,
                exitCode: .ok,
                riskClass: .readOnly,
                message: rows.isEmpty ? "No explicit per-pair profiles configured yet." : summaryLines.joined(separator: "\n"),
                jsonPayload: encodeJSONValue(rows)
            )

        case .profileShow:
            let rawScope = request.arguments["scope"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard let scope = ProfileScopeID.parse(rawScope) else {
                return AdminCLIResponse(
                    requestID: request.requestID,
                    exitCode: .error,
                    riskClass: .readOnly,
                    message: "Invalid profile scope '\(rawScope)'. Expected '<connection>|<target>'."
                )
            }
            let profile = deps.scopeStore.profile(for: scope)
            let encoder = SettingsBundleCodec.makeCanonicalEncoder(prettyPrinted: true)
            let json = (try? encoder.encode(profile)).flatMap { String(data: $0, encoding: .utf8) }
            let posture = deps.scopeStore.postureSummary(for: scope)
            return AdminCLIResponse(
                requestID: request.requestID,
                exitCode: .ok,
                riskClass: .readOnly,
                message: "\(scope.rawValue) [\(posture.label)]",
                jsonPayload: json
            )

        case .profileDiff:
            let rawA = request.arguments["a_scope"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let rawB = request.arguments["b_scope"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard let scopeA = ProfileScopeID.parse(rawA), let scopeB = ProfileScopeID.parse(rawB) else {
                return AdminCLIResponse(
                    requestID: request.requestID,
                    exitCode: .error,
                    riskClass: .readOnly,
                    message: "Invalid profile scope(s). Expected '<connection>|<target>'."
                )
            }
            var profileA = deps.scopeStore.profile(for: scopeA)
            var profileB = deps.scopeStore.profile(for: scopeB)
            let unifiedScope = ProfileScopeID(connectionID: scopeA.connectionID, targetID: scopeA.targetID)
            profileA = ScopedConnectionTargetProfile.cloned(from: profileA, to: unifiedScope)
            profileB = ScopedConnectionTargetProfile.cloned(from: profileB, to: unifiedScope)
            let diff = SettingsBundleDiffEngine.diff(
                current: SettingsBundlePayload(profiles: [profileA]),
                incoming: SettingsBundlePayload(profiles: [profileB]),
                sections: [.profiles],
                strategy: .replace,
                pathExists: { FileManager.default.fileExists(atPath: $0) }
            )
            let items: [[String: String]] = diff.items.map {
                ["key": $0.key, "risk": $0.risk.rawValue, "summary": $0.summary]
            }
            let summary = diff.isEmpty
                ? "Profiles \(scopeA.rawValue) and \(scopeB.rawValue) have identical policy settings."
                : diff.items.map { "[\($0.risk.rawValue)] \($0.summary)" }.joined(separator: "\n")
            return AdminCLIResponse(
                requestID: request.requestID,
                exitCode: .ok,
                riskClass: .readOnly,
                message: summary,
                jsonPayload: encodeJSONValue(items)
            )

        case .targetList:
            return handleTargetList(request, deps: deps)

        case .runList:
            return handleRunList(request, deps: deps)

        case .runExportAudit:
            return handleRunExportAudit(request, deps: deps)
        }
    }

    @MainActor
    private static func handleStatus(_ request: AdminCLIRequest, deps: AdminCLIRuntimeDeps) -> AdminCLIResponse {
        let mode = deps.guiPolicyStore.executionTargetMode
        let scope = deps.scopeUIState.selectedScopeID
        let guiActive = deps.hudController?.activeSession != nil
        let guiPaused = deps.hudController?.isPaused ?? false
        let termActive = deps.hudController?.activeTerminalSession != nil
        let termPaused = deps.hudController?.isTerminalPaused ?? false
        let localMCP = deps.connectionManager?.isLocalMCPListening ?? false
        let httpMCP = deps.connectionManager?.isHTTPMCPListening ?? false
        let projectSlug = deps.projectWorkspaceManager?.activeProject.slug ?? ""
        let activeRunID = deps.projectWorkspaceManager?.activeRun?.folderName ?? ""
        let sshCount = deps.sshConnectionManager?.profiles.count ?? 0
        #if arch(arm64)
        let vmCount = deps.agentVMManager?.vms.count ?? 0
        #else
        let vmCount = 0
        #endif

        let payload: [String: Any] = [
            "app_version": SettingsBundleCoordinator.currentAppVersion,
            "execution_mode": mode.rawValue,
            "active_scope": scope.rawValue,
            "gui_session_active": guiActive,
            "gui_session_paused": guiPaused,
            "terminal_session_active": termActive,
            "terminal_session_paused": termPaused,
            "local_mcp_listening": localMCP,
            "http_mcp_listening": httpMCP,
            "active_project": projectSlug,
            "active_run": activeRunID,
            "ssh_target_count": sshCount,
            "agent_vm_count": vmCount,
            "has_rollback_snapshot": deps.coordinator.hasRollbackSnapshot
        ]

        let text = """
        Sherman St v\(SettingsBundleCoordinator.currentAppVersion)
        Mode: \(mode.shortLabel) | Scope: \(scope.rawValue)
        GUI Session: \(guiActive ? (guiPaused ? "Paused" : "Active") : "Inactive") | Terminal Session: \(termActive ? (termPaused ? "Paused" : "Active") : "Inactive")
        Local MCP: \(localMCP ? "Listening" : "Stopped") | HTTP MCP: \(httpMCP ? "Listening" : "Stopped")
        Project: \(projectSlug.isEmpty ? "-" : projectSlug) | VMs: \(vmCount) | SSH Targets: \(sshCount)
        """
        return AdminCLIResponse(
            requestID: request.requestID,
            exitCode: .ok,
            riskClass: .readOnly,
            message: text,
            jsonPayload: encodeJSONObject(payload)
        )
    }

    @MainActor
    private static func handleConfigSet(
        _ request: AdminCLIRequest,
        key: String,
        value: String,
        riskClass: AdminCommandRiskClass,
        deps: AdminCLIRuntimeDeps
    ) async -> AdminCLIResponse {
        var delta = SettingsBundlePayload()
        let section: SettingsBundleSection
        if AdminCLIRiskClassifier.safeCosmeticConfigKeys.contains(key) {
            if key.hasPrefix("gui.") || key.hasPrefix("miniHUD.hotkey") {
                delta.shortcuts[key] = value
                section = .shortcuts
            } else {
                delta.appearancePreferences[key] = value
                section = .appearanceAndAtmosphere
            }
        } else if AdminCLIRiskClassifier.privilegedConfigKeys.contains(key) {
            if key.hasPrefix("gui.killSwitch") || key.hasPrefix("miniHUD.hotkey") {
                delta.shortcuts[key] = value
                section = .shortcuts
            } else {
                delta.displayAndVMPresets[key] = value
                section = .displayAndVMPresets
            }
        } else {
            return AdminCLIResponse(
                requestID: request.requestID,
                exitCode: .error,
                riskClass: riskClass,
                message: "Unknown configuration key '\(key)'."
            )
        }

        if riskClass == .privilegeWrite {
            let approved = await deps.confirmationModel.requestConfirmation(
                title: "Confirm Privileged Configuration Change",
                summary: "A local `shermanst config set` command wants to modify a security or execution setting.",
                details: ["Key: \(key)", "Requested value: \(value)"],
                command: .configSet
            )
            guard approved else {
                return AdminCLIResponse(
                    requestID: request.requestID,
                    exitCode: .confirmationRequired,
                    riskClass: .privilegeWrite,
                    message: "Confirmation required or declined in Sherman St UI for setting '\(key)'."
                )
            }
        }

        do {
            let env = try SettingsBundleCodec.buildEnvelope(
                payload: delta,
                mode: .personal,
                appVersion: SettingsBundleCoordinator.currentAppVersion
            )
            try deps.coordinator.applyImport(
                envelope: env,
                sections: [section],
                strategy: .merge
            )
            return AdminCLIResponse(
                requestID: request.requestID,
                exitCode: .ok,
                riskClass: riskClass,
                message: "Updated \(key) = \(value)",
                jsonPayload: encodeJSONObject(["key": key, "value": value])
            )
        } catch {
            return AdminCLIResponse(
                requestID: request.requestID,
                exitCode: .error,
                riskClass: riskClass,
                message: "Failed to update '\(key)': \(error.localizedDescription)"
            )
        }
    }

    @MainActor
    private static func handleTargetList(_ request: AdminCLIRequest, deps: AdminCLIRuntimeDeps) -> AdminCLIResponse {
        var rows: [[String: String]] = [
            ["id": TargetID.localMac.rawValue, "kind": "local_mac", "name": "This Mac"],
            ["id": TargetID.virtualDisplay.rawValue, "kind": "virtual_display", "name": "Virtual Display"]
        ]
        #if arch(arm64)
        if let vms = deps.agentVMManager?.vms {
            for vm in vms {
                rows.append([
                    "id": TargetID.agentVM(id: vm.id).rawValue,
                    "kind": "agent_vm",
                    "name": "\(vm.name) (\(vm.osFamily.displayName))"
                ])
            }
        }
        #endif
        if let profiles = deps.sshConnectionManager?.profiles {
            for ssh in profiles {
                rows.append([
                    "id": TargetID.remoteSSH(id: ssh.id).rawValue,
                    "kind": "remote_ssh",
                    "name": ssh.alias.isEmpty ? "\(ssh.user)@\(ssh.host)" : ssh.alias
                ])
            }
        }

        let lines = rows.map { "\($0["id"] ?? "")  [\($0["kind"] ?? "")]  \($0["name"] ?? "")" }
        return AdminCLIResponse(
            requestID: request.requestID,
            exitCode: .ok,
            riskClass: .readOnly,
            message: lines.joined(separator: "\n"),
            jsonPayload: encodeJSONValue(rows)
        )
    }

    @MainActor
    private static func handleRunList(_ request: AdminCLIRequest, deps: AdminCLIRuntimeDeps) -> AdminCLIResponse {
        guard let mgr = deps.projectWorkspaceManager else {
            return AdminCLIResponse(
                requestID: request.requestID,
                exitCode: .error,
                riskClass: .readOnly,
                message: "Project workspace manager is unavailable."
            )
        }
        let runs = mgr.runsForActiveProject
        let rows: [[String: String]] = runs.map { run in
            [
                "id": run.id,
                "folder": run.folderName,
                "title": run.title,
                "status": run.status.rawValue,
                "mode": run.mode.rawValue
            ]
        }
        let lines = rows.map { "\($0["folder"] ?? "")  [\($0["status"] ?? "")]  \($0["title"] ?? "")" }
        return AdminCLIResponse(
            requestID: request.requestID,
            exitCode: .ok,
            riskClass: .readOnly,
            message: runs.isEmpty ? "No runs found in project '\(mgr.activeProject.slug)'." : lines.joined(separator: "\n"),
            jsonPayload: encodeJSONValue(rows)
        )
    }

    @MainActor
    private static func handleRunExportAudit(_ request: AdminCLIRequest, deps: AdminCLIRuntimeDeps) -> AdminCLIResponse {
        guard let mgr = deps.projectWorkspaceManager else {
            return AdminCLIResponse(
                requestID: request.requestID,
                exitCode: .error,
                riskClass: .readOnly,
                message: "Project workspace manager is unavailable."
            )
        }
        let runQuery = request.arguments["run_id"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard let run = mgr.runsForActiveProject.first(where: {
            $0.folderName.caseInsensitiveCompare(runQuery) == .orderedSame ||
            $0.id.caseInsensitiveCompare(runQuery) == .orderedSame
        }) else {
            return AdminCLIResponse(
                requestID: request.requestID,
                exitCode: .error,
                riskClass: .readOnly,
                message: "Run '\(runQuery)' not found in active project '\(mgr.activeProject.slug)'."
            )
        }

        let destinationURL: URL
        if let rawOut = request.arguments["output_path"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawOut.isEmpty {
            let expanded = (rawOut as NSString).expandingTildeInPath
            destinationURL = URL(fileURLWithPath: expanded)
        } else {
            let exportsDir = mgr.workspaceRootURL
                .appendingPathComponent("projects/\(mgr.activeProject.slug)/exports", isDirectory: true)
            try? FileManager.default.createDirectory(at: exportsDir, withIntermediateDirectories: true)
            destinationURL = exportsDir.appendingPathComponent("\(run.folderName)-audit.zip", isDirectory: false)
        }

        do {
            let result = try RunAuditBundleExporter.exportRunAuditBundle(
                project: mgr.activeProject,
                run: run,
                workspaceRootURL: mgr.workspaceRootURL,
                store: ProjectWorkspaceStore(),
                to: destinationURL
            )
            return AdminCLIResponse(
                requestID: request.requestID,
                exitCode: .ok,
                riskClass: .readOnly,
                message: "Exported audit bundle (\(result.assetCount) assets, \(result.byteCount) bytes) to \(result.zipURL.path)",
                jsonPayload: encodeJSONObject([
                    "path": result.zipURL.path,
                    "asset_count": result.assetCount,
                    "bytes": result.byteCount
                ])
            )
        } catch {
            return AdminCLIResponse(
                requestID: request.requestID,
                exitCode: .error,
                riskClass: .readOnly,
                message: "Audit export failed: \(error.localizedDescription)"
            )
        }
    }

    // MARK: - Socket Framing & JSON Helpers

    private static func encodeJSONObject(_ dict: [String: Any]) -> String? {
        guard JSONSerialization.isValidJSONObject(dict),
              let data = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    private static func encodeJSONValue(_ obj: Any) -> String? {
        guard JSONSerialization.isValidJSONObject(obj),
              let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    private func readLine(from fd: Int32, maximumBytes: Int) -> Data? {
        var line = Data()
        var byte: UInt8 = 0
        while line.count <= maximumBytes {
            let n = Darwin.read(fd, &byte, 1)
            if n < 0 {
                if errno == EINTR { continue }
                return nil
            }
            guard n == 1 else { return nil }
            line.append(byte)
            if byte == 0x0A {
                return line
            }
        }
        return nil
    }

    private func writeAll(_ data: Data, to fd: Int32) -> Bool {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return false }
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

    private final class ResponseBox: @unchecked Sendable {
        private let lock = NSLock()
        private var response: AdminCLIResponse?
        func set(_ value: AdminCLIResponse) { lock.withLock { response = value } }
        func get() -> AdminCLIResponse? { lock.withLock { response } }
    }
}
