import Foundation
import Network

struct DiscoveredSSHHost: Identifiable, Equatable, Hashable, Sendable {
    let id: String
    let alias: String
    let user: String?
    let host: String
    let port: Int
    let source: SSHDiscoverySource
    let osSummary: String?
    let isOnline: Bool
    let isTailscaleSSH: Bool

    init(
        alias: String,
        user: String? = nil,
        host: String,
        port: Int = 22,
        source: SSHDiscoverySource,
        osSummary: String? = nil,
        isOnline: Bool = true,
        isTailscaleSSH: Bool = false
    ) {
        self.id = "\(source.rawValue):\(user ?? "")@\(host):\(port):\(alias)"
        self.alias = alias
        self.user = user
        self.host = host
        self.port = port
        self.source = source
        self.osSummary = osSummary
        self.isOnline = isOnline
        self.isTailscaleSSH = isTailscaleSSH
    }
}

/// Pure, read-only discovery parsers + Bonjour `_ssh._tcp` & Tailscale CLI readers
/// exposed strictly to native UI onboarding (never exposed as MCP tools).
@MainActor
final class SSHNetworkDiscoveryService: ObservableObject {
    @Published private(set) var discoveredHosts: [DiscoveredSSHHost] = []
    @Published private(set) var isScanning: Bool = false
    @Published private(set) var tailscaleAvailable: Bool = false
    @Published private(set) var lastScanError: String?

    private struct BonjourServiceKey: Hashable, Sendable {
        let name: String
        let type: String
        let domain: String
    }

    private struct ResolvedBonjourTarget: Sendable {
        let host: String
        let port: Int
    }

    private var bonjourBrowser: NWBrowser?
    private var discoveredBonjourServices: [BonjourServiceKey] = []
    private var resolvedBonjourTargets: [BonjourServiceKey: ResolvedBonjourTarget] = [:]
    private var activeBonjourResolvers: [BonjourServiceKey: BonjourServiceResolver] = [:]

    func refreshAllSources() async {
        isScanning = true
        lastScanError = nil
        startBonjourBrowse()

        let sshConfigURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".ssh/config", isDirectory: false)
        let configHosts: [DiscoveredSSHHost]
        if let rawConfig = try? String(contentsOf: sshConfigURL, encoding: .utf8) {
            configHosts = Self.parseSSHConfigHosts(rawConfig)
        } else {
            configHosts = []
        }

        let tsResult = await Self.queryTailscalePeers()
        tailscaleAvailable = tsResult.available

        mergeDiscoveredHosts(replacingSource: .sshConfig, with: configHosts)
        mergeDiscoveredHosts(replacingSource: .tailscale, with: tsResult.hosts)

        try? await Task.sleep(nanoseconds: 600_000_000)
        isScanning = false
    }

    func stopBonjourBrowse() {
        bonjourBrowser?.cancel()
        bonjourBrowser = nil
        for resolver in activeBonjourResolvers.values {
            resolver.cancel()
        }
        activeBonjourResolvers.removeAll()
    }

    private func startBonjourBrowse() {
        stopBonjourBrowse()
        discoveredBonjourServices.removeAll()
        resolvedBonjourTargets.removeAll()

        let params = NWParameters()
        params.includePeerToPeer = true
        let browser = NWBrowser(for: .bonjour(type: "_ssh._tcp", domain: nil), using: params)
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            let keys: [BonjourServiceKey] = results.compactMap { result in
                guard case let .service(name, type, domain, _) = result.endpoint else { return nil }
                return BonjourServiceKey(name: name, type: type, domain: domain)
            }
            Task { @MainActor [weak self] in
                self?.handleBonjourBrowseResults(keys)
            }
        }
        browser.stateUpdateHandler = { [weak self] state in
            if case let .failed(err) = state {
                Task { @MainActor [weak self] in
                    self?.lastScanError = "Bonjour scan failed: \(err.localizedDescription)"
                }
            }
        }
        browser.start(queue: .global(qos: .utility))
        self.bonjourBrowser = browser
    }

    private func handleBonjourBrowseResults(_ keys: [BonjourServiceKey]) {
        let keySet = Set(keys)
        for (existingKey, resolver) in activeBonjourResolvers where !keySet.contains(existingKey) {
            resolver.cancel()
            activeBonjourResolvers.removeValue(forKey: existingKey)
        }
        resolvedBonjourTargets = resolvedBonjourTargets.filter { keySet.contains($0.key) }
        discoveredBonjourServices = keys

        for key in keys {
            guard resolvedBonjourTargets[key] == nil, activeBonjourResolvers[key] == nil else {
                continue
            }
            let resolver = BonjourServiceResolver(
                name: key.name,
                type: key.type,
                domain: key.domain,
                onResolve: { [weak self] resolvedHost, resolvedPort in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.resolvedBonjourTargets[key] = ResolvedBonjourTarget(
                            host: resolvedHost,
                            port: resolvedPort
                        )
                        self.publishBonjourHosts()
                    }
                },
                onFinish: { [weak self] in
                    Task { @MainActor [weak self] in
                        self?.activeBonjourResolvers.removeValue(forKey: key)
                    }
                }
            )
            activeBonjourResolvers[key] = resolver
        }

        publishBonjourHosts()
    }

    private func publishBonjourHosts() {
        var seen = Set<BonjourServiceKey>()
        var hosts: [DiscoveredSSHHost] = []
        for key in discoveredBonjourServices {
            guard seen.insert(key).inserted else { continue }
            let resolved = resolvedBonjourTargets[key]
            let host = resolved?.host ?? Self.sanitizeBonjourHostFallback(name: key.name, domain: key.domain)
            let port = resolved?.port ?? 22
            hosts.append(
                DiscoveredSSHHost(
                    alias: key.name,
                    user: nil,
                    host: host,
                    port: port,
                    source: .bonjour,
                    osSummary: "Bonjour LAN",
                    isOnline: true,
                    isTailscaleSSH: false
                )
            )
        }
        mergeDiscoveredHosts(replacingSource: .bonjour, with: hosts)
    }

    private func mergeDiscoveredHosts(replacingSource source: SSHDiscoverySource, with newItems: [DiscoveredSSHHost]) {
        var remaining = discoveredHosts.filter { $0.source != source }
        remaining.append(contentsOf: newItems)
        discoveredHosts = remaining.sorted { lhs, rhs in
            if lhs.source != rhs.source {
                return lhs.source.rawValue < rhs.source.rawValue
            }
            return lhs.alias.localizedCaseInsensitiveCompare(rhs.alias) == .orderedAscending
        }
    }

    // MARK: - Pure Parsers (Unit-Testable)

    /// Converts a Bonjour display name (e.g. "Alex's MacBook Pro") into an RFC-1123-safe
    /// `.local` fallback hostname (e.g. "Alexs-MacBook-Pro.local") while mDNS SRV resolution completes.
    nonisolated static func sanitizeBonjourHostFallback(name: String, domain: String) -> String {
        let strippedApostrophes = name
            .replacingOccurrences(of: "'", with: "")
            .replacingOccurrences(of: "\u{2019}", with: "")
            .replacingOccurrences(of: "`", with: "")
        var label = ""
        var previousWasHyphen = false
        for scalar in strippedApostrophes.unicodeScalars {
            let isASCIIAlphaNum = (scalar.value >= 48 && scalar.value <= 57)
                || (scalar.value >= 65 && scalar.value <= 90)
                || (scalar.value >= 97 && scalar.value <= 122)
            if isASCIIAlphaNum {
                label.unicodeScalars.append(scalar)
                previousWasHyphen = false
            } else if !previousWasHyphen {
                label.append("-")
                previousWasHyphen = true
            }
        }
        let cleanLabel = label.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        let safeLabel = cleanLabel.isEmpty ? "host" : cleanLabel
        let cleanDomain = domain.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return (cleanDomain.isEmpty || cleanDomain == "local")
            ? "\(safeLabel).local"
            : "\(safeLabel).\(cleanDomain)"
    }

    /// Parses `~/.ssh/config` `Host` blocks while ignoring wildcard patterns (`*`, `?`, `!`).
    nonisolated static func parseSSHConfigHosts(_ contents: String) -> [DiscoveredSSHHost] {
        var hosts: [DiscoveredSSHHost] = []
        var currentAlias: String?
        var currentHostName: String?
        var currentUser: String?
        var currentPort: Int = 22

        func flushCurrent() {
            guard let alias = currentAlias, !alias.isEmpty else { return }
            let resolvedHost = (currentHostName?.isEmpty == false) ? currentHostName! : alias
            guard !resolvedHost.hasPrefix("-"), !alias.hasPrefix("-") else { return }
            hosts.append(
                DiscoveredSSHHost(
                    alias: alias,
                    user: currentUser,
                    host: resolvedHost,
                    port: currentPort,
                    source: .sshConfig,
                    osSummary: "SSH Config",
                    isOnline: true,
                    isTailscaleSSH: false
                )
            )
        }

        for rawLine in contents.components(separatedBy: .newlines) {
            let strippedComment: String = {
                if let hashIdx = rawLine.firstIndex(of: "#") {
                    return String(rawLine[..<hashIdx])
                }
                return rawLine
            }()
            let line = strippedComment.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }

            let parts = line.split(maxSplits: 1, omittingEmptySubsequences: true, whereSeparator: { $0 == " " || $0 == "\t" || $0 == "=" })
            guard parts.count == 2 else { continue }
            let keyword = parts[0].lowercased()
            let value = String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)

            if keyword == "match" {
                flushCurrent()
                currentAlias = nil
                currentHostName = nil
                currentUser = nil
                currentPort = 22
                continue
            }

            if keyword == "host" {
                flushCurrent()
                let tokens = value.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
                let concrete = tokens.first { token in
                    !token.contains("*") && !token.contains("?") && !token.hasPrefix("!")
                }
                currentAlias = concrete
                currentHostName = nil
                currentUser = nil
                currentPort = 22
            } else if currentAlias != nil {
                switch keyword {
                case "hostname":
                    currentHostName = value
                case "user":
                    currentUser = value
                case "port":
                    if let p = Int(value), (1...65535).contains(p) {
                        currentPort = p
                    }
                default:
                    break
                }
            }
        }
        flushCurrent()
        return hosts
    }

    /// Parses `tailscale status --json` output into read-only tailnet peers.
    nonisolated static func parseTailscaleStatusJSON(_ data: Data) -> [DiscoveredSSHHost] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let peerMap = root["Peer"] as? [String: Any] else {
            return []
        }
        var peers: [DiscoveredSSHHost] = []
        for (_, rawPeer) in peerMap {
            guard let peer = rawPeer as? [String: Any] else { continue }
            let online = (peer["Online"] as? Bool) ?? false
            let dnsName = (peer["DNSName"] as? String)?.trimmingCharacters(in: CharacterSet(charactersIn: ".")) ?? ""
            let hostName = (peer["HostName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let tailscaleIPs = (peer["TailscaleIPs"] as? [String]) ?? []
            let resolvedHost = !dnsName.isEmpty ? dnsName : (tailscaleIPs.first ?? hostName)
            guard !resolvedHost.isEmpty else { continue }
            let alias = !hostName.isEmpty ? hostName : resolvedHost
            let os = peer["OS"] as? String
            let hasSSHTags = !(peer["sshHostKeys"] as? [Any] ?? []).isEmpty
            peers.append(
                DiscoveredSSHHost(
                    alias: alias,
                    user: nil,
                    host: resolvedHost,
                    port: 22,
                    source: .tailscale,
                    osSummary: os,
                    isOnline: online,
                    isTailscaleSSH: hasSSHTags
                )
            )
        }
        return peers.sorted { $0.alias.localizedCaseInsensitiveCompare($1.alias) == .orderedAscending }
    }

    nonisolated private static func queryTailscalePeers() async -> (available: Bool, hosts: [DiscoveredSSHHost]) {
        await Task.detached(priority: .utility) {
            let candidates = [
                "/usr/local/bin/tailscale",
                "/opt/homebrew/bin/tailscale",
                "/Applications/Tailscale.app/Contents/MacOS/Tailscale"
            ]
            guard let bin = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
                return (false, [])
            }
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: bin)
            proc.arguments = ["status", "--json"]
            let outPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = FileHandle.nullDevice
            proc.standardInput = FileHandle.nullDevice
            do {
                try proc.run()
            } catch {
                return (false, [])
            }
            let data = outPipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            guard proc.terminationStatus == 0 else {
                return (true, [])
            }
            return (true, parseTailscaleStatusJSON(data))
        }.value
    }
}

/// Resolves a Bonjour `_ssh._tcp` service instance to its real mDNS SRV target hostname
/// (e.g. `Alexs-MacBook-Pro.local`) and TCP port via `NetService`.
@MainActor
private final class BonjourServiceResolver: NSObject, NetServiceDelegate {
    private let service: NetService
    private let onResolve: @Sendable (String, Int) -> Void
    private let onFinish: @Sendable () -> Void

    init(
        name: String,
        type: String,
        domain: String,
        onResolve: @escaping @Sendable (String, Int) -> Void,
        onFinish: @escaping @Sendable () -> Void
    ) {
        self.service = NetService(domain: domain, type: type, name: name)
        self.onResolve = onResolve
        self.onFinish = onFinish
        super.init()
        self.service.delegate = self
        self.service.resolve(withTimeout: 4.0)
    }

    func cancel() {
        service.stop()
        service.delegate = nil
    }

    nonisolated func netServiceDidResolveAddress(_ sender: NetService) {
        let rawHost = sender.hostName?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
        let resolvedPort = sender.port > 0 ? sender.port : 22
        sender.stop()
        sender.delegate = nil
        let onResolve = self.onResolve
        let onFinish = self.onFinish
        Task { @MainActor in
            if let host = rawHost, !host.isEmpty {
                onResolve(host, resolvedPort)
            }
            onFinish()
        }
    }

    nonisolated func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        sender.stop()
        sender.delegate = nil
        let onFinish = self.onFinish
        Task { @MainActor in
            onFinish()
        }
    }
}
