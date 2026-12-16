import CoreFoundation
import Foundation

/// Minimal local app↔MCP-child attestation handshake. Identity is deliberately
/// absent from the wire: the app derives it from the accepted AF_UNIX socket.
public enum TunnelPeerHandshake {
    public static let protocolVersion = 1
    public static let maximumLineBytes = 4_096
    private static let newline = String(UnicodeScalar(10)!)

    public static let helloLine = Data((#"{"type":"hello","version":1}"# + newline).utf8)
    public static let readyLine = Data((#"{"type":"ready","version":1}"# + newline).utf8)

    public static func isHello(_ line: Data) -> Bool {
        isMessage(line, expectedType: "hello")
    }

    public static func isReady(_ line: Data) -> Bool {
        isMessage(line, expectedType: "ready")
    }

    private static func isMessage(_ line: Data, expectedType: String) -> Bool {
        guard !line.isEmpty,
              line.count <= maximumLineBytes,
              let value = try? JSONSerialization.jsonObject(with: line),
              let object = value as? [String: Any],
              Set(object.keys) == Set(["type", "version"]),
              object["type"] as? String == expectedType,
              let version = object["version"] as? NSNumber,
              CFGetTypeID(version) != CFBooleanGetTypeID(),
              version.intValue == protocolVersion,
              version.doubleValue == Double(protocolVersion) else {
            return false
        }
        return true
    }
}
