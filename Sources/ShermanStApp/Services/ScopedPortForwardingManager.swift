import Darwin
import Foundation
import ShermanStCore

enum ScopedPortForwardError: LocalizedError {
    case capacityExceeded(String)
    case nonLoopbackBindRejected
    case ephemeralPortAllocationFailed
    case sshLaunchFailed(String)
    case forwardDidNotEstablish(String)

    var errorDescription: String? {
        switch self {
        case let .capacityExceeded(detail):
            return detail
        case .nonLoopbackBindRejected:
            return "SECURITY_BLOCK: Scoped port forwards must bind strictly to 127.0.0.1."
        case .ephemeralPortAllocationFailed:
            return "Unable to allocate an ephemeral loopback port on 127.0.0.1."
        case let .sshLaunchFailed(detail):
            return "SSH port forward failed to launch: \(detail)"
        case let .forwardDidNotEstablish(detail):
            return "SSH port forward terminated before becoming ready: \(detail)"
        }
    }
}

/// Manages strictly loopback-only (`127.0.0.1`) SSH `-L` forwards scoped per `(Connection, Target)`.
/// Forwards automatically tear down on target disconnect, mode switch, Emergency Kill-Switch (`⌃⌥K`),
/// or TTL expiry.
@MainActor
final class ScopedPortForwardingManager: ObservableObject {
    static let shared = ScopedPortForwardingManager()

    @Published private(set) var activeForwards: [PortForwardBinding] = []

    private struct ForwardRuntime {
        var binding: PortForwardBinding
        var process: Process
        var stderrPipe: Pipe
        var expiryTask: Task<Void, Never>?
    }

    private var runtimesByID: [String: ForwardRuntime] = [:]
    private var reservedScopeCounts: [String: Int] = [:]
    private var reservedGlobalCount: Int = 0

    private init() {}

    func openForward(
        profile: SSHTargetProfile,
        knownHostsPath: String,
        privateKeyPath: String?,
        requestedLocalPort: Int,
        remoteHost: String,
        remotePort: Int,
        ttlSeconds: Int,
        scopeKey: String,
        targetKey: String,
        activityLog: LocalActivityLog? = nil
    ) async -> Result<PortForwardBinding, Error> {
        let activeScopeCount = runtimesByID.values.filter { $0.binding.scopeKey == scopeKey }.count
        let totalScopeCount = activeScopeCount + (reservedScopeCounts[scopeKey] ?? 0)
        if totalScopeCount >= ScopedPortForwardValidator.maximumForwardsPerScope {
            return .failure(ScopedPortForwardError.capacityExceeded(
                "Scope port-forward limit reached (\(ScopedPortForwardValidator.maximumForwardsPerScope) active forwards)."
            ))
        }
        if (runtimesByID.count + reservedGlobalCount) >= ScopedPortForwardValidator.maximumGlobalForwards {
            return .failure(ScopedPortForwardError.capacityExceeded(
                "Global port-forward limit reached (\(ScopedPortForwardValidator.maximumGlobalForwards) active forwards)."
            ))
        }

        // Reserve capacity BEFORE any suspension/await so concurrent opens cannot oversubscribe.
        reservedScopeCounts[scopeKey, default: 0] += 1
        reservedGlobalCount += 1
        defer {
            if let remaining = reservedScopeCounts[scopeKey], remaining > 1 {
                reservedScopeCounts[scopeKey] = remaining - 1
            } else {
                reservedScopeCounts.removeValue(forKey: scopeKey)
            }
            reservedGlobalCount = max(0, reservedGlobalCount - 1)
        }

        let resolvedLocalPort: UInt16
        if requestedLocalPort == 0 {
            guard let ephemeral = Self.reserveEphemeralLoopbackPort() else {
                return .failure(ScopedPortForwardError.ephemeralPortAllocationFailed)
            }
            resolvedLocalPort = ephemeral
        } else {
            guard ScopedPortForwardValidator.isValidLocalBindPort(requestedLocalPort) else {
                return .failure(ScopedPortForwardError.nonLoopbackBindRejected)
            }
            resolvedLocalPort = UInt16(requestedLocalPort)
            if Self.canConnectLoopback(port: resolvedLocalPort) {
                return .failure(ScopedPortForwardError.forwardDidNotEstablish(
                    "Local port \(resolvedLocalPort) on 127.0.0.1 is already in use."
                ))
            }
        }

        let bindSpec = "\(ScopedPortForwardValidator.strictLoopbackBindAddress):\(resolvedLocalPort):\(remoteHost):\(remotePort)"
        guard ScopedPortForwardValidator.isStrictlyLoopbackBindSpec(bindSpec) else {
            return .failure(ScopedPortForwardError.nonLoopbackBindRejected)
        }

        var args: [String] = [
            "-N",
            "-T",
            "-F", "/dev/null",
            "-o", "ExitOnForwardFailure=yes",
            "-o", "RequestTTY=no",
            "-o", "RemoteCommand=none",
            "-o", "BatchMode=yes",
            "-o", "ControlMaster=no",
            "-o", "ControlPath=none",
            "-o", "ForwardAgent=no",
            "-o", "ForwardX11=no",
            "-o", "ClearAllForwardings=no",
            "-o", "StrictHostKeyChecking=yes",
            "-o", "UserKnownHostsFile=\"\(knownHostsPath)\"",
            "-o", "ServerAliveInterval=15",
            "-o", "ServerAliveCountMax=3",
            "-o", "ConnectTimeout=10",
            "-o", "SendEnv=-*",
            "-p", "\(profile.port)"
        ]
        if profile.authMethod == .dedicatedKey,
           let privateKeyPath,
           !privateKeyPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            args.append(contentsOf: ["-o", "IdentitiesOnly=yes", "-i", privateKeyPath])
        }
        args.append(contentsOf: ["-L", bindSpec, "--", profile.userAtHost])

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = args
        let stderrPipe = Pipe()
        process.standardError = stderrPipe
        process.standardOutput = Pipe()
        process.standardInput = Pipe()

        let forwardID = "fwd-\(UUID().uuidString.lowercased().prefix(10))"
        process.terminationHandler = { [weak self] _ in
            Task { @MainActor in
                self?.handleUnexpectedTermination(forwardID: forwardID)
            }
        }

        do {
            try process.run()
        } catch {
            return .failure(ScopedPortForwardError.sshLaunchFailed(error.localizedDescription))
        }

        // Require positive readiness within 1.5s; terminate timed-out SSH processes cleanly (no fallthrough).
        var isReady = false
        for _ in 0..<15 {
            if !process.isRunning {
                let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                let msg = String(data: errData, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? "exit code \(process.terminationStatus)"
                return .failure(ScopedPortForwardError.forwardDidNotEstablish(msg))
            }
            if Self.canConnectLoopback(port: resolvedLocalPort) {
                isReady = true
                break
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }

        if !process.isRunning {
            let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            let msg = String(data: errData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? "exit code \(process.terminationStatus)"
            return .failure(ScopedPortForwardError.forwardDidNotEstablish(msg))
        }
        if !isReady {
            process.terminate()
            return .failure(ScopedPortForwardError.forwardDidNotEstablish(
                "Timed out waiting for SSH loopback port 127.0.0.1:\(resolvedLocalPort) to accept connections."
            ))
        }

        let now = Date()
        let expiresAt = now.addingTimeInterval(TimeInterval(ttlSeconds))
        let binding = PortForwardBinding(
            id: forwardID,
            bindAddress: ScopedPortForwardValidator.strictLoopbackBindAddress,
            localPort: resolvedLocalPort,
            remoteHost: remoteHost,
            remotePort: UInt16(remotePort),
            targetKey: targetKey,
            scopeKey: scopeKey,
            createdAt: now,
            expiresAt: expiresAt
        )

        let expiryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(ttlSeconds) * 1_000_000_000)
            guard !Task.isCancelled else { return }
            _ = self?.closeForward(scopeKey: scopeKey, forwardID: forwardID, localPort: nil, reason: "TTL expired (\(ttlSeconds)s)")
            activityLog?.record(
                transport: .localUI,
                operation: "target.close_forward",
                targetSummary: binding.specString,
                outcome: .succeeded,
                detail: "Auto-closed scoped port forward after \(ttlSeconds)s TTL."
            )
        }

        runtimesByID[forwardID] = ForwardRuntime(
            binding: binding,
            process: process,
            stderrPipe: stderrPipe,
            expiryTask: expiryTask
        )
        syncPublished()
        return .success(binding)
    }

    func listForwards(scopeKey: String) -> [PortForwardBinding] {
        activeForwards.filter { $0.scopeKey == scopeKey }
    }

    @discardableResult
    func closeForward(
        scopeKey: String,
        forwardID: String?,
        localPort: Int?,
        reason: String = "Explicit close"
    ) -> PortForwardBinding? {
        guard let matched = runtimesByID.values.first(where: { runtime in
            guard runtime.binding.scopeKey == scopeKey else { return false }
            if let forwardID, runtime.binding.id == forwardID { return true }
            if let localPort, Int(runtime.binding.localPort) == localPort { return true }
            return false
        }) else {
            return nil
        }

        let binding = matched.binding
        terminateRuntime(id: binding.id)
        syncPublished()
        return binding
    }

    func closeAll(forTargetKey targetKey: String) {
        let lower = targetKey.lowercased()
        let matchingIDs = runtimesByID.values
            .filter { $0.binding.targetKey.lowercased() == lower }
            .map { $0.binding.id }
        guard !matchingIDs.isEmpty else { return }
        for id in matchingIDs {
            terminateRuntime(id: id)
        }
        syncPublished()
    }

    func closeAll(forScopeKey scopeKey: String) {
        let matchingIDs = runtimesByID.values
            .filter { $0.binding.scopeKey == scopeKey }
            .map { $0.binding.id }
        guard !matchingIDs.isEmpty else { return }
        for id in matchingIDs {
            terminateRuntime(id: id)
        }
        syncPublished()
    }

    func closeAll(reason: String = "Session teardown") {
        guard !runtimesByID.isEmpty else { return }
        for id in Array(runtimesByID.keys) {
            terminateRuntime(id: id)
        }
        syncPublished()
    }

    private func terminateRuntime(id: String) {
        guard let runtime = runtimesByID.removeValue(forKey: id) else { return }
        runtime.expiryTask?.cancel()
        if runtime.process.isRunning {
            runtime.process.terminate()
        }
    }

    private func handleUnexpectedTermination(forwardID: String) {
        guard let runtime = runtimesByID.removeValue(forKey: forwardID) else { return }
        runtime.expiryTask?.cancel()
        syncPublished()
    }

    private func syncPublished() {
        activeForwards = runtimesByID.values
            .map(\.binding)
            .sorted { $0.createdAt < $1.createdAt }
    }

    private static func reserveEphemeralLoopbackPort() -> UInt16? {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { _ = Darwin.close(fd) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else { return nil }

        var assigned = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let got = withUnsafeMutablePointer(to: &assigned) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.getsockname(fd, sockPtr, &len)
            }
        }
        guard got == 0 else { return nil }
        return UInt16(bigEndian: assigned.sin_port)
    }

    private static func canConnectLoopback(port: UInt16) -> Bool {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { _ = Darwin.close(fd) }

        var tv = timeval(tv_sec: 0, tv_usec: 100_000)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let res = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return res == 0
    }
}
