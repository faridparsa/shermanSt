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

    private var bonjourBrowser: NWBrowser?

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
    }

    private func startBonjourBrowse() {
        stopBonjourBrowse()
        let params = NWParameters()
        params.includePeerToPeer = true
        let browser = NWBrowser(for: .bonjour(type: "_ssh._tcp", domain: nil), using: params)
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            let parsed: [DiscoveredSSHHost] = results.compactMap { result in
                guard case let .service(name, _, domain, _) = result.endpoint else { return nil }
                let cleanDomain = domain.trimmingCharacters(in: CharacterSet(charactersIn: "."))
                let hostFQDN = cleanDomain.isEmpty || cleanDomain == "local"
                    ? "\(name).local"
                    : "\(name).\(cleanDomain)"
                return DiscoveredSSHHost(
                    alias: name,
                    user: nil,
                    host: hostFQDN,
                    port: 22,
                    source: .bonjour,
                    osSummary: "Bonjour LAN",
                    isOnline: true,
                    isTailscaleSSH: false
                )
            }
            Task { @MainActor [weak self] in
                self?.mergeDiscoveredHosts(replacingSource: .bonjour, with: parsed)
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
