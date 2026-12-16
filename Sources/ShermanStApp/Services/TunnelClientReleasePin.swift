import Foundation

/// Provenance-verified OpenAI tunnel-client release pin for this Apple Silicon
/// deployment. Update only after verifying the upstream Sigstore bundle,
/// checksum manifest, release archive, and extracted executable.
enum TunnelClientReleasePin {
    private static let productionExecutablePath = "/opt/homebrew/bin/tunnel-client"
    private static let productionExecutableSHA256 =
        "a0cfc55fe7068849167fc42fd7e7d68d28643d5673ebfb677755c23d8030d059"
    #if DEBUG
    private static let overrideLock = NSLock()
    nonisolated(unsafe) private static var syntheticOverride: (path: String, digest: String)?

    static func installSyntheticOverride(path: String, digest: String) -> Bool {
        guard path.hasPrefix("/"), digest.count == 64,
              digest.allSatisfy({ $0.isHexDigit }) else { return false }
        overrideLock.lock()
        syntheticOverride = (path, digest.lowercased())
        overrideLock.unlock()
        return true
    }

    static func clearSyntheticOverride() {
        overrideLock.lock()
        syntheticOverride = nil
        overrideLock.unlock()
    }
    #endif

    static var executablePath: String {
        #if DEBUG
        overrideLock.lock()
        let path = syntheticOverride?.path
        overrideLock.unlock()
        if let path { return path }
        #endif
        return productionExecutablePath
    }
    static let releaseTag = "v0.0.21"
    static let version = "0.0.21+714f2d67844b660af25754f1d19b0360b346b13b"
    static let sourceCommit = "714f2d67844b660af25754f1d19b0360b346b13b"
    static let architecture = "darwin-arm64"

    static var executableSHA256: String {
        #if DEBUG
        overrideLock.lock()
        let digest = syntheticOverride?.digest
        overrideLock.unlock()
        if let digest { return digest }
        #endif
        return productionExecutableSHA256
    }
    static let releaseArchiveSHA256 =
        "353a535d2513f599f9fe7897606e89b3248611453b30203ebddfb6e62fd4f58b"
    static let checksumManifestSHA256 =
        "7c1ea37ab3f0247cb31e6f68b3e06be1fd766a067ace4467143b87e92a592dae"
    static let provenanceBundleSHA256 =
        "07e3d9c5f61ab271a9169cdd4952e0005c920bd03fb7b5a110ad08b5b10502f9"

    /// Must be called before posix_spawn. The process inspector repeats this
    /// check after the MCP child connects, preventing path replacement between
    /// preflight and peer attestation.
    static func verifyExecutable(at path: String, ownerUID: UInt32) -> Bool {
        guard path == executablePath else { return false }
        return DarwinTunnelPeerInspector.verifyPinnedTunnelClientExecutable(
            at: path,
            ownerUID: ownerUID
        )
    }
}
