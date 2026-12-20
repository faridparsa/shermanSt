import Darwin
import Foundation

/// Universal Wake-on-LAN (WoL) magic packet broadcaster supporting macOS, Windows, and Linux LAN targets.
enum WakeOnLANService {
    enum WoLError: LocalizedError, Sendable {
        case invalidMACAddress(String)
        case socketCreationFailed(Int32)
        case sendFailed(Int32)

        var errorDescription: String? {
            switch self {
            case .invalidMACAddress(let mac):
                return "Invalid MAC address '\(mac)' for Wake-on-LAN."
            case .socketCreationFailed(let code):
                return "Unable to open UDP socket for Wake-on-LAN (errno \(code))."
            case .sendFailed(let code):
                return "Failed to broadcast Wake-on-LAN magic packet (errno \(code))."
            }
        }
    }

    /// Normalizes a MAC address string (e.g. `aa-bb-cc-dd-ee-ff` or `aa:bb:cc:dd:ee:ff`)
    /// to uppercase `AA:BB:CC:DD:EE:FF`, returning `nil` for invalid, zero, or broadcast addresses.
    static func normalizeMACAddress(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let parts = trimmed.split(whereSeparator: { $0 == ":" || $0 == "-" })
        let bytes: [UInt8]
        if parts.count == 6 {
            var parsed: [UInt8] = []
            for p in parts {
                guard p.count <= 2, let b = UInt8(p, radix: 16) else { return nil }
                parsed.append(b)
            }
            bytes = parsed
        } else if trimmed.count == 12 {
            var parsed: [UInt8] = []
            var idx = trimmed.startIndex
            for _ in 0..<6 {
                let next = trimmed.index(idx, offsetBy: 2)
                guard let b = UInt8(trimmed[idx..<next], radix: 16) else { return nil }
                parsed.append(b)
                idx = next
            }
            bytes = parsed
        } else {
            return nil
        }
        guard bytes.count == 6 else { return nil }
        if bytes.allSatisfy({ $0 == 0x00 }) || bytes.allSatisfy({ $0 == 0xFF }) {
            return nil
        }
        // Reject Apple's privacy-redacted placeholder MAC address (02:00:00:00:00:00).
        if bytes == [0x02, 0x00, 0x00, 0x00, 0x00, 0x00] {
            return nil
        }
        return bytes.map { String(format: "%02X", $0) }.joined(separator: ":")
    }

    /// Resolves a LAN hostname or IPv4 address and checks the local macOS ARP cache for its real hardware MAC.
    static func lookupMACAddressInARP(host: String) async -> String? {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty else { return nil }
        return await Task.detached(priority: .utility) {
            guard let ipv4 = resolveIPv4Address(for: trimmedHost) else { return nil }
            let proc = Process()
            let pipe = Pipe()
            proc.executableURL = URL(fileURLWithPath: "/usr/sbin/arp")
            proc.arguments = ["-n", ipv4]
            proc.standardInput = FileHandle.nullDevice
            proc.standardOutput = pipe
            proc.standardError = FileHandle.nullDevice
            do {
                try proc.run()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                proc.waitUntilExit()
                guard let output = String(data: data, encoding: .utf8) else { return nil }
                // Format: "? (10.0.0.130) at 1c:91:80:e5:5d:9b on en1 ifscope [ethernet]"
                let tokens = output.split(whereSeparator: { $0.isWhitespace })
                if let atIdx = tokens.firstIndex(of: "at"), tokens.index(after: atIdx) < tokens.endIndex {
                    let candidate = String(tokens[tokens.index(after: atIdx)])
                    return normalizeMACAddress(candidate)
                }
            } catch {
                return nil
            }
            return nil
        }.value
    }

    private static func resolveIPv4Address(for host: String) -> String? {
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_STREAM
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &res) == 0, let first = res else { return nil }
        defer { freeaddrinfo(first) }
        var cursor: UnsafeMutablePointer<addrinfo>? = first
        while let current = cursor {
            if let sa = current.pointee.ai_addr, sa.pointee.sa_family == sa_family_t(AF_INET) {
                var sin = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                if inet_ntop(AF_INET, &sin.sin_addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil {
                    let ip = buf.withUnsafeBufferPointer { ptr -> String in
                        ptr.baseAddress.map { String(cString: $0) } ?? ""
                    }
                    if !ip.isEmpty && !ip.hasPrefix("127.") {
                        return ip
                    }
                }
            }
            cursor = current.pointee.ai_next
        }
        return nil
    }

    /// Builds a standard 102-byte Wake-on-LAN magic packet (`0xFF` × 6 + MAC × 16).
    static func buildMagicPacket(macAddress: String) -> Data? {
        guard let normalized = normalizeMACAddress(macAddress) else { return nil }
        let bytes = normalized.split(separator: ":").compactMap { UInt8($0, radix: 16) }
        guard bytes.count == 6 else { return nil }
        var packet = Data(repeating: 0xFF, count: 6)
        packet.reserveCapacity(102)
        for _ in 0..<16 {
            packet.append(contentsOf: bytes)
        }
        return packet
    }

    /// Broadcasts the Wake-on-LAN magic packet across `255.255.255.255` and all active local IPv4
    /// subnet broadcast addresses on UDP ports 9 and 7 (3 short bursts for Wi-Fi/Ethernet reliability).
    static func sendMagicPacket(macAddress: String) async throws {
        guard let packet = buildMagicPacket(macAddress: macAddress) else {
            throw WoLError.invalidMACAddress(macAddress)
        }
        try await Task.detached(priority: .userInitiated) {
            let sock = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
            guard sock >= 0 else {
                throw WoLError.socketCreationFailed(errno)
            }
            defer { _ = Darwin.close(sock) }

            var broadcastEnable: Int32 = 1
            _ = Darwin.setsockopt(
                sock,
                SOL_SOCKET,
                SO_BROADCAST,
                &broadcastEnable,
                socklen_t(MemoryLayout<Int32>.size)
            )

            var targets = localBroadcastAddresses()
            targets.insert("255.255.255.255")

            var sentAny = false
            var lastErrno: Int32 = 0
            for burst in 0..<3 {
                for addrStr in targets {
                    for port: UInt16 in [9, 7] {
                        var dest = sockaddr_in()
                        dest.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                        dest.sin_family = sa_family_t(AF_INET)
                        dest.sin_port = port.bigEndian
                        guard inet_pton(AF_INET, addrStr, &dest.sin_addr) == 1 else { continue }
                        let result = packet.withUnsafeBytes { rawBuf in
                            withUnsafePointer(to: &dest) { destPtr in
                                destPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                                    Darwin.sendto(
                                        sock,
                                        rawBuf.baseAddress,
                                        rawBuf.count,
                                        0,
                                        saPtr,
                                        socklen_t(MemoryLayout<sockaddr_in>.size)
                                    )
                                }
                            }
                        }
                        if result >= 0 {
                            sentAny = true
                        } else {
                            lastErrno = errno
                        }
                    }
                }
                if burst < 2 {
                    usleep(140_000)
                }
            }
            guard sentAny else {
                throw WoLError.sendFailed(lastErrno)
            }
        }.value
    }

    private static func localBroadcastAddresses() -> Set<String> {
        var result = Set<String>()
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return result }
        defer { freeifaddrs(first) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            let flags = Int32(current.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0
            let hasBroadcast = (flags & IFF_BROADCAST) != 0
            if isUp && !isLoopback && hasBroadcast,
               let dst = current.pointee.ifa_dstaddr,
               dst.pointee.sa_family == sa_family_t(AF_INET) {
                var sin = dst.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                if inet_ntop(AF_INET, &sin.sin_addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil {
                    let s = buf.withUnsafeBufferPointer { ptr -> String in
                        ptr.baseAddress.map { String(cString: $0) } ?? ""
                    }
                    if !s.isEmpty && s != "0.0.0.0" {
                        result.insert(s)
                    }
                }
            }
            cursor = current.pointee.ifa_next
        }
        return result
    }
}
