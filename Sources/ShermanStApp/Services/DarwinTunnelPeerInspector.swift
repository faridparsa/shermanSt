import CryptoKit
import Darwin
import Foundation
import ShermanStCore

/// App-owned launch facts captured when Sherman St directly starts tunnel-client.
/// The runtime API key is never stored in this record; credentialReferenceID is
/// an opaque, versioned local reference only.
struct TunnelClientLaunchRecord: Sendable {
    let appPID: Int32
    let clientPID: Int32
    let clientStartTime: UInt64
    let uid: UInt32
    let executablePath: String
    let executableSHA256: String
    let mcpServerExecutablePath: String
    let mcpServerExecutableSHA256: String
    let profilePath: String
    let profilePathArgument: String
    let profileSHA256: String
    let tunnelID: String
    let credentialReferenceID: String
    let credentialSource: CanonicalTunnelCredentialSource
    let inheritedCredentialEnvironmentKeys: Set<String>
}

enum DarwinTunnelPeerInspectionFailure: Error, Equatable, Sendable {
    case peerAuditTokenUnavailable
    case peerPIDUnavailable
    case peerIdentityMismatch
    case childProcessInfoUnavailable
    case tunnelClientProcessInfoUnavailable
    case childParentMismatch
    case tunnelClientParentMismatch
    case processOwnerMismatch
    case processStartTimeMismatch
    case executablePathMismatch
    case clientExecutablePathMismatch(actual: String?, expected: String)
    case childExecutablePathMismatch(actual: String?, expected: String)
    case executableFileUnsafe
    case executableDigestMismatch
    case unsupportedTunnelClientRelease
    case profileFileUnsafe
    case profileDigestMismatch
    case canonicalAttestation(CanonicalTunnelPeerAttestationFailure)
}

/// App-side inspector for a connection accepted on the private AF_UNIX peer
/// socket. The MCP child supplies no identity claims: all process facts are
/// obtained from LOCAL_PEERTOKEN/LOCAL_PEERPID and proc_pidinfo.
enum DarwinTunnelPeerInspector {
    static func attest(
        acceptedSocketFD: Int32,
        launch: TunnelClientLaunchRecord
    ) -> Result<CanonicalTunnelPeerContext, DarwinTunnelPeerInspectionFailure> {
        guard launch.executableSHA256 == TunnelClientReleasePin.executableSHA256 else {
            return .failure(.unsupportedTunnelClientRelease)
        }
        guard launch.appPID == getpid(), UInt32(geteuid()) == launch.uid else {
            return .failure(.tunnelClientParentMismatch)
        }

        var auditToken = audit_token_t()
        var auditTokenLength = socklen_t(MemoryLayout<audit_token_t>.size)
        guard getsockopt(
            acceptedSocketFD,
            SOL_LOCAL,
            LOCAL_PEERTOKEN,
            &auditToken,
            &auditTokenLength
        ) == 0, auditTokenLength == MemoryLayout<audit_token_t>.size else {
            return .failure(.peerAuditTokenUnavailable)
        }

        var localPeerPID: pid_t = 0
        var localPeerPIDLength = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(
            acceptedSocketFD,
            SOL_LOCAL,
            LOCAL_PEERPID,
            &localPeerPID,
            &localPeerPIDLength
        ) == 0, localPeerPIDLength == MemoryLayout<pid_t>.size else {
            return .failure(.peerPIDUnavailable)
        }

        let auditPID = audit_token_to_pid(auditToken)
        let auditEUID = audit_token_to_euid(auditToken)
        let auditPIDVersion = audit_token_to_pidversion(auditToken)
        guard auditPID > 1,
              localPeerPID > 1,
              auditPID == localPeerPID,
              auditPIDVersion > 0 else {
            return .failure(.peerIdentityMismatch)
        }

        guard let childInfo = processInfo(pid: auditPID) else {
            return .failure(.childProcessInfoUnavailable)
        }
        guard let clientInfo = processInfo(pid: launch.clientPID) else {
            return .failure(.tunnelClientProcessInfoUnavailable)
        }
        guard childInfo.pbi_pid == UInt32(auditPID),
              childInfo.pbi_ppid == UInt32(launch.clientPID) else {
            return .failure(.childParentMismatch)
        }
        guard clientInfo.pbi_pid == UInt32(launch.clientPID),
              clientInfo.pbi_ppid == UInt32(launch.appPID) else {
            return .failure(.tunnelClientParentMismatch)
        }
        guard auditEUID == launch.uid,
              childInfo.pbi_uid == launch.uid,
              clientInfo.pbi_uid == launch.uid else {
            return .failure(.processOwnerMismatch)
        }
        guard processStartTime(clientInfo) == launch.clientStartTime,
              processStartTime(childInfo) > 0 else {
            return .failure(.processStartTimeMismatch)
        }

        let executablePath = processPath(pid: launch.clientPID)
        guard let executablePath, executablePath == launch.executablePath else {
            return .failure(.clientExecutablePathMismatch(actual: executablePath, expected: launch.executablePath))
        }
        guard let executableDigest = safeFileSHA256(
            path: executablePath,
            expectedOwner: launch.uid,
            permissions: .executable,
            expectedProcessPID: launch.clientPID
        ) else {
            return .failure(.executableFileUnsafe)
        }
        guard executableDigest == launch.executableSHA256 else {
            return .failure(.executableDigestMismatch)
        }

        let childExecutablePath = processPath(pid: auditPID)
        guard let childExecutablePath, childExecutablePath == launch.mcpServerExecutablePath else {
            return .failure(.childExecutablePathMismatch(actual: childExecutablePath, expected: launch.mcpServerExecutablePath))
        }
        guard let childExecutableDigest = safeFileSHA256(
            path: childExecutablePath,
            expectedOwner: launch.uid,
            permissions: .mcpExecutable,
            expectedProcessPID: auditPID
        ) else {
            return .failure(.executableFileUnsafe)
        }
        guard childExecutableDigest == launch.mcpServerExecutableSHA256 else {
            return .failure(.executableDigestMismatch)
        }

        guard let profileDigest = safeFileSHA256(
            path: launch.profilePath,
            expectedOwner: launch.uid,
            permissions: .privateProfile
        ) else {
            return .failure(.profileFileUnsafe)
        }
        guard profileDigest == launch.profileSHA256 else {
            return .failure(.profileDigestMismatch)
        }

        let evidence = CanonicalTunnelPeerEvidence(
            localPeerPID: Int32(localPeerPID),
            auditTokenPID: Int32(auditPID),
            auditTokenEUID: UInt32(auditEUID),
            childPID: Int32(childInfo.pbi_pid),
            childUID: UInt32(childInfo.pbi_uid),
            childParentPID: Int32(childInfo.pbi_ppid),
            childStartTime: processStartTime(childInfo),
            childExecutablePath: childExecutablePath,
            childExecutableSHA256: childExecutableDigest,
            childPIDVersion: UInt32(auditPIDVersion),
            clientPID: Int32(clientInfo.pbi_pid),
            clientUID: UInt32(clientInfo.pbi_uid),
            clientParentPID: Int32(clientInfo.pbi_ppid),
            clientStartTime: processStartTime(clientInfo),
            clientExecutablePath: executablePath,
            clientExecutableSHA256: executableDigest,
            clientProfilePath: launch.profilePath,
            clientProfilePathArgument: launch.profilePathArgument,
            clientProfileSHA256: profileDigest,
            tunnelID: launch.tunnelID,
            credentialReferenceID: launch.credentialReferenceID,
            credentialSource: launch.credentialSource,
            inheritedCredentialEnvironmentKeys: launch.inheritedCredentialEnvironmentKeys
        )
        let policy = CanonicalTunnelPeerPolicy(
            expectedUID: launch.uid,
            expectedAppPID: launch.appPID,
            expectedClientPID: launch.clientPID,
            expectedClientStartTime: launch.clientStartTime,
            expectedClientExecutablePath: launch.executablePath,
            expectedClientExecutableSHA256: launch.executableSHA256,
            expectedChildExecutablePath: launch.mcpServerExecutablePath,
            expectedChildExecutableSHA256: launch.mcpServerExecutableSHA256,
            expectedProfilePath: launch.profilePath,
            expectedProfileSHA256: launch.profileSHA256,
            expectedTunnelID: launch.tunnelID,
            expectedCredentialReferenceID: launch.credentialReferenceID
        )

        switch CanonicalTunnelPeerAttestor.attest(evidence: evidence, policy: policy) {
        case let .success(context):
            return .success(context)
        case let .failure(reason):
            return .failure(.canonicalAttestation(reason))
        }
    }

    static func verifyPinnedTunnelClientExecutable(at path: String, ownerUID: UInt32) -> Bool {
        safeFileSHA256(
            path: path,
            expectedOwner: ownerUID,
            permissions: .executable
        ) == TunnelClientReleasePin.executableSHA256
    }

    #if DEBUG
    static func verifyCurrentProcessExecutableEvidenceForChecks(candidatePath: String? = nil) -> Bool {
        let pid = getpid()
        guard let path = candidatePath ?? processPath(pid: pid) else { return false }
        return safeFileSHA256(
            path: path,
            expectedOwner: UInt32(geteuid()),
            permissions: .executable,
            expectedProcessPID: pid
        ) != nil
    }
    #endif

    private enum FilePermissions {
        case executable
        case mcpExecutable
        case privateProfile
    }

    private static func processInfo(pid: pid_t) -> proc_bsdinfo? {
        guard pid > 1 else { return nil }
        var info = proc_bsdinfo()
        let expectedSize = Int32(MemoryLayout<proc_bsdinfo>.size)
        let receivedSize = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, expectedSize)
        guard receivedSize == expectedSize else { return nil }
        return info
    }

    private static func processStartTime(_ info: proc_bsdinfo) -> UInt64 {
        let (seconds, overflow) = info.pbi_start_tvsec.multipliedReportingOverflow(by: 1_000_000)
        guard !overflow else { return 0 }
        let (total, additionOverflow) = seconds.addingReportingOverflow(info.pbi_start_tvusec)
        return additionOverflow ? 0 : total
    }

    private static func processPath(pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4096)
        let count = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard count > 0 else { return nil }
        let pathBytes = buffer.prefix(Int(count)).prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        guard let path = String(bytes: pathBytes, encoding: .utf8) else { return nil }
        guard isCanonicalExistingPath(path) else { return nil }
        return path
    }

    private static func isCanonicalExistingPath(_ path: String) -> Bool {
        guard path.hasPrefix("/"), !path.contains("\0"),
              let resolved = realpath(path, nil) else { return false }
        let canonical = String(cString: resolved)
        free(resolved)
        return canonical == path
    }

    private static func safeFileSHA256(
        path: String,
        expectedOwner: UInt32,
        permissions: FilePermissions,
        expectedProcessPID: pid_t? = nil
    ) -> String? {
        guard isCanonicalExistingPath(path) else { return nil }
        let descriptor = Darwin.open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else { return nil }
        defer { _ = Darwin.close(descriptor) }

        var info = stat()
        guard fstat(descriptor, &info) == 0,
              (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
              UInt32(info.st_uid) == expectedOwner,
              info.st_size > 0 else {
            return nil
        }

        let forbiddenMode: mode_t
        let maximumBytes: off_t
        switch permissions {
        case .executable:
            forbiddenMode = mode_t(S_IWGRP | S_IWOTH)
            maximumBytes = 128 * 1024 * 1024
        case .mcpExecutable:
            forbiddenMode = mode_t(S_IWGRP | S_IWOTH)
            maximumBytes = 128 * 1024 * 1024
        case .privateProfile:
            forbiddenMode = mode_t(S_IRWXG | S_IRWXO)
            maximumBytes = 1024 * 1024
        }
        let ownerIsAllowed: Bool
        switch permissions {
        case .executable, .privateProfile:
            ownerIsAllowed = UInt32(info.st_uid) == expectedOwner
        case .mcpExecutable:
            ownerIsAllowed = UInt32(info.st_uid) == expectedOwner || info.st_uid == 0
        }
        guard ownerIsAllowed,
              (info.st_mode & forbiddenMode) == 0,
              info.st_size <= maximumBytes else {
            return nil
        }

        if let expectedProcessPID,
           !processMapsExecutableVnode(pid: expectedProcessPID, descriptorInfo: info) {
            return nil
        }

        // Hash incrementally: the pinned tunnel executable may be large, and
        // attestation must not duplicate up to 128 MiB of executable bytes in RAM.
        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        var bytesRead: off_t = 0
        while true {
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            if count == 0 { break }
            if count < 0 {
                if errno == EINTR { continue }
                return nil
            }
            let (nextByteCount, overflow) = bytesRead.addingReportingOverflow(off_t(count))
            guard !overflow, nextByteCount <= maximumBytes else { return nil }
            hasher.update(data: Data(buffer.prefix(count)))
            bytesRead = nextByteCount
        }

        // Reject truncation, growth, or in-place mutation during the read. The
        // open descriptor pins the vnode even if its pathname is concurrently
        // replaced; the before/after stat comparison pins its observed metadata.
        var finalInfo = stat()
        guard fstat(descriptor, &finalInfo) == 0,
              bytesRead == info.st_size,
              sameFileSnapshot(info, finalInfo) else {
            return nil
        }
        if let expectedProcessPID,
           !processMapsExecutableVnode(pid: expectedProcessPID, descriptorInfo: finalInfo) {
            return nil
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Requires at least one executable VM region in the target process to
    /// report the exact device/inode of the opened file descriptor. Unlike
    /// proc_pidpath, PROC_PIDREGIONPATHINFO returns vnode metadata for mapped
    /// regions, allowing the running image to be bound to the hashed vnode.
    private static func processMapsExecutableVnode(pid: pid_t, descriptorInfo: stat) -> Bool {
        guard pid > 1 else { return false }
        var address: UInt64 = 0
        let expectedSize = Int32(MemoryLayout<proc_regionwithpathinfo>.size)
        for _ in 0..<16_384 {
            var region = proc_regionwithpathinfo()
            let received = proc_pidinfo(
                pid,
                PROC_PIDREGIONPATHINFO,
                address,
                &region,
                expectedSize
            )
            guard received == expectedSize else { return false }
            let mapping = region.prp_prinfo
            let size = mapping.pri_size
            guard size > 0 else { return false }
            if (mapping.pri_protection & UInt32(VM_PROT_EXECUTE)) != 0,
               region.prp_vip.vip_vi.vi_stat.vst_dev == UInt32(descriptorInfo.st_dev),
               region.prp_vip.vip_vi.vi_stat.vst_ino == UInt64(descriptorInfo.st_ino),
               region.prp_vip.vip_vi.vi_stat.vst_gen == descriptorInfo.st_gen {
                return true
            }
            let (nextAddress, overflow) = mapping.pri_address.addingReportingOverflow(size)
            guard !overflow, nextAddress > address else { return false }
            address = nextAddress
        }
        return false
    }

    private static func sameFileSnapshot(_ lhs: stat, _ rhs: stat) -> Bool {
        lhs.st_dev == rhs.st_dev &&
        lhs.st_ino == rhs.st_ino &&
        lhs.st_mode == rhs.st_mode &&
        lhs.st_uid == rhs.st_uid &&
        lhs.st_gid == rhs.st_gid &&
        lhs.st_nlink == rhs.st_nlink &&
        lhs.st_gen == rhs.st_gen &&
        lhs.st_size == rhs.st_size &&
        lhs.st_mtimespec.tv_sec == rhs.st_mtimespec.tv_sec &&
        lhs.st_mtimespec.tv_nsec == rhs.st_mtimespec.tv_nsec &&
        lhs.st_ctimespec.tv_sec == rhs.st_ctimespec.tv_sec &&
        lhs.st_ctimespec.tv_nsec == rhs.st_ctimespec.tv_nsec
    }
}
