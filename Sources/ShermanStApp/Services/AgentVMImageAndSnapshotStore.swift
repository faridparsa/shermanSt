import Darwin
import Foundation
import ShermanStCore

/// Detects and natively unpacks official ARM64 Linux cloud disk images without external dependencies.
enum AgentVMImageFormatHelper {
    enum DetectedFormat: String, Equatable, Sendable {
        case raw
        case qcow2
        case rawXZ
        case rawGZ
        case tarGZ
        case tarXZ
        case iso
        case unsupportedContainer
        case unsupportedArchive
    }

    private static let qcow2Magic = Data([0x51, 0x46, 0x49, 0xFB])

    static func hasQCOW2Magic(at url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 4) else { return false }
        return header == qcow2Magic
    }

    static func detectFormat(for url: URL) -> DetectedFormat {
        let name = url.lastPathComponent.lowercased()
        if name.hasSuffix(".vmdk") || name.hasSuffix(".vdi") || name.hasSuffix(".vhd") {
            return .unsupportedContainer
        }
        if name.hasSuffix(".qcow2") {
            return .qcow2
        }
        if name.hasSuffix(".tar.gz") || name.hasSuffix(".tgz") || name.hasSuffix(".raw.tar.gz") {
            return .tarGZ
        }
        if name.hasSuffix(".tar.xz") || name.hasSuffix(".txz") || name.hasSuffix(".raw.tar.xz") {
            return .tarXZ
        }
        if name.hasSuffix(".raw.xz") || name.hasSuffix(".img.xz") || name.hasSuffix(".xz") {
            return .rawXZ
        }
        if name.hasSuffix(".raw.gz") || name.hasSuffix(".img.gz") || name.hasSuffix(".gz") {
            return .rawGZ
        }
        if name.hasSuffix(".raw") || name.hasSuffix(".img") {
            if hasQCOW2Magic(at: url) {
                return .qcow2
            }
            return .raw
        }
        if name.hasSuffix(".iso") {
            return .iso
        }
        if hasQCOW2Magic(at: url) {
            return .qcow2
        }
        return .unsupportedArchive
    }

    /// Unpacks a downloaded or local Linux image into `destinationRawURL` (`Disk.img`),
    /// then expands sparsely to at least `targetDiskBytes`.
    static func unpackToRawDisk(
        sourceURL: URL,
        destinationRawURL: URL,
        targetDiskBytes: UInt64
    ) throws {
        let format = detectFormat(for: sourceURL)
        let fm = FileManager.default
        if fm.fileExists(atPath: destinationRawURL.path) {
            try fm.removeItem(at: destinationRawURL)
        }
        let parentDir = destinationRawURL.deletingLastPathComponent()
        try fm.createDirectory(at: parentDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

        switch format {
        case .unsupportedContainer:
            throw NSError(
                domain: "ShermanSt.AgentVM",
                code: 301,
                userInfo: [
                    NSLocalizedDescriptionKey: "VMDK/VDI/VHD disk containers are not supported. Choose a .qcow2, .raw, .img, .raw.xz, .raw.gz, .tar.gz, .tar.xz, or .iso image."
                ]
            )
        case .unsupportedArchive, .iso:
            throw NSError(
                domain: "ShermanSt.AgentVM",
                code: 302,
                userInfo: [
                    NSLocalizedDescriptionKey: "Cannot extract raw disk from '\(sourceURL.lastPathComponent)'. Use .iso directly as an installer disc or provide a .qcow2 / .raw / .img image."
                ]
            )
        case .raw:
            try AgentVMAPFSCopyHelper.cloneOrCopyItem(from: sourceURL, to: destinationRawURL)
        case .qcow2:
            try runPythonQCOW2ToRaw(
                sourcePath: sourceURL.path,
                destPath: destinationRawURL.path
            )
        case .rawXZ:
            try runPythonDecompress(
                mode: "xz",
                sourcePath: sourceURL.path,
                destPath: destinationRawURL.path
            )
        case .rawGZ:
            try runPythonDecompress(
                mode: "gz",
                sourcePath: sourceURL.path,
                destPath: destinationRawURL.path
            )
        case .tarGZ, .tarXZ:
            try extractTarRawDisk(
                archiveURL: sourceURL,
                destinationRawURL: destinationRawURL,
                workDir: parentDir.appendingPathComponent(".unpack-\(UUID().uuidString.prefix(8))", isDirectory: true)
            )
        }

        try ensureMinimumDiskSize(at: destinationRawURL, targetDiskBytes: targetDiskBytes)
    }

    static func ensureMinimumDiskSize(at diskURL: URL, targetDiskBytes: UInt64) throws {
        let attrs = try FileManager.default.attributesOfItem(atPath: diskURL.path)
        let currentSize = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        guard targetDiskBytes > currentSize else { return }

        let handle = try FileHandle(forUpdating: diskURL)
        defer { try? handle.close() }
        try handle.truncate(atOffset: targetDiskBytes)
    }

    private static func runPythonQCOW2ToRaw(sourcePath: String, destPath: String) throws {
        let py = """
        import struct, sys, zlib

        src_path, dst_path = sys.argv[1], sys.argv[2]
        with open(src_path, 'rb') as src, open(dst_path, 'wb') as dst:
            hdr = src.read(112)
            if len(hdr) < 72:
                raise RuntimeError('QCOW2 header is truncated.')
            magic, version, backing_off, backing_sz, cluster_bits, virtual_size, crypt_method, l1_size, l1_offset = struct.unpack('>4sIQIIQIIQ', hdr[:48])
            if magic != b'QFI\\xfb':
                raise RuntimeError('Invalid QCOW2 magic header.')
            if version not in (2, 3):
                raise RuntimeError(f'Unsupported QCOW2 version: {version}')
            if backing_off != 0 or backing_sz != 0:
                raise RuntimeError('QCOW2 images with external backing files are not supported.')
            if crypt_method != 0:
                raise RuntimeError('Encrypted QCOW2 images are not supported.')

            incompat = 0
            compression_type = 0
            if version >= 3 and len(hdr) >= 104:
                incompat = struct.unpack('>Q', hdr[72:80])[0]
                hdr_len = struct.unpack('>I', hdr[96:100])[0]
                if hdr_len > 104 and len(hdr) >= 105:
                    compression_type = hdr[104]
            if compression_type != 0:
                raise RuntimeError(f'Unsupported QCOW2 compression type {compression_type} (only zlib is supported).')

            cluster_size = 1 << cluster_bits
            extended_l2 = (incompat & 0x10) != 0
            l2_entry_size = 16 if extended_l2 else 8
            l2_entries = cluster_size // l2_entry_size
            dst.truncate(virtual_size)

            src.seek(l1_offset)
            l1_raw = src.read(l1_size * 8)
            l1_table = struct.unpack(f'>{l1_size}Q', l1_raw)

            c_shift = 62 - (cluster_bits - 8)
            c_off_mask = (1 << c_shift) - 1
            c_sec_mask = (1 << (62 - c_shift)) - 1

            for l1_idx, l1_entry in enumerate(l1_table):
                l2_offset = l1_entry & 0x00fffffffffffe00
                if l2_offset == 0:
                    continue
                src.seek(l2_offset)
                l2_buf = src.read(cluster_size)
                for l2_idx in range(l2_entries):
                    l2_entry = struct.unpack_from('>Q', l2_buf, l2_idx * l2_entry_size)[0]
                    if l2_entry == 0:
                        continue
                    guest_off = (l1_idx * l2_entries + l2_idx) * cluster_size
                    if guest_off >= virtual_size:
                        break
                    to_write = min(cluster_size, virtual_size - guest_off)
                    if l2_entry & (1 << 62):
                        coffset = l2_entry & c_off_mask
                        nb_csectors = ((l2_entry >> c_shift) & c_sec_mask) + 1
                        csize = nb_csectors * 512 - (coffset & 511)
                        src.seek(coffset)
                        cdata = src.read(csize)
                        decompressor = zlib.decompressobj(-15)
                        raw_cluster = decompressor.decompress(cdata, cluster_size)
                        dst.seek(guest_off)
                        dst.write(raw_cluster[:to_write])
                    else:
                        if l2_entry & 1:
                            continue
                        host_off = l2_entry & 0x00fffffffffffe00
                        if host_off == 0:
                            continue
                        src.seek(host_off)
                        chunk = src.read(to_write)
                        dst.seek(guest_off)
                        dst.write(chunk)
        """
        try runProcess(
            executable: "/usr/bin/python3",
            arguments: ["-c", py, sourcePath, destPath],
            errorPrefix: "Failed converting QCOW2 image to raw disk"
        )
    }

    private static func runPythonDecompress(mode: String, sourcePath: String, destPath: String) throws {
        let py = mode == "xz"
            ? """
            import lzma, shutil, sys
            with lzma.open(sys.argv[1], 'rb') as src, open(sys.argv[2], 'wb') as dst:
                shutil.copyfileobj(src, dst, length=1024*1024)
            """
            : """
            import gzip, shutil, sys
            with gzip.open(sys.argv[1], 'rb') as src, open(sys.argv[2], 'wb') as dst:
                shutil.copyfileobj(src, dst, length=1024*1024)
            """
        try runProcess(
            executable: "/usr/bin/python3",
            arguments: ["-c", py, sourcePath, destPath],
            errorPrefix: "Failed decompressing \(mode) image"
        )
    }

    private static func extractTarRawDisk(
        archiveURL: URL,
        destinationRawURL: URL,
        workDir: URL
    ) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: workDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: workDir) }

        try runProcess(
            executable: "/usr/bin/tar",
            arguments: ["-xf", archiveURL.path, "-C", workDir.path],
            errorPrefix: "Failed unpacking tar image"
        )

        let enumerator = fm.enumerator(
            at: workDir,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        )
        var bestCandidate: (url: URL, size: Int64)?
        while let item = enumerator?.nextObject() as? URL {
            let values = try? item.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values?.isRegularFile == true else { continue }
            let size = Int64(values?.fileSize ?? 0)
            let lower = item.lastPathComponent.lowercased()
            let looksLikeDisk = lower.hasSuffix(".img") || lower.hasSuffix(".raw") || size > 32 * 1024 * 1024
            if looksLikeDisk {
                if let current = bestCandidate {
                    if size > current.size { bestCandidate = (item, size) }
                } else {
                    bestCandidate = (item, size)
                }
            }
        }

        guard let diskCandidate = bestCandidate?.url else {
            throw NSError(
                domain: "ShermanSt.AgentVM",
                code: 303,
                userInfo: [NSLocalizedDescriptionKey: "No .raw or .img disk image found inside archive '\(archiveURL.lastPathComponent)'."]
            )
        }
        try fm.moveItem(at: diskCandidate, to: destinationRawURL)
    }

    private static func runProcess(
        executable: String,
        arguments: [String],
        errorPrefix: String
    ) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let stderrPipe = Pipe()
        process.standardOutput = Pipe()
        process.standardError = stderrPipe
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let errText = String(data: stderrPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "exit \(process.terminationStatus)"
            throw NSError(
                domain: "ShermanSt.AgentVM",
                code: Int(process.terminationStatus),
                userInfo: [NSLocalizedDescriptionKey: "\(errorPrefix): \(errText.trimmingCharacters(in: .whitespacesAndNewlines))"]
            )
        }
    }
}

/// Zero-copy APFS `clonefile` helper with automatic fallback for non-APFS volumes (e.g., exFAT external drives).
enum AgentVMAPFSCopyHelper {
    static func cloneOrCopyItem(from sourceURL: URL, to destinationURL: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: destinationURL.path) {
            try fm.removeItem(at: destinationURL)
        }
        let parent = destinationURL.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

        let rc = sourceURL.path.withCString { srcPtr in
            destinationURL.path.withCString { dstPtr in
                Darwin.clonefile(srcPtr, dstPtr, 0)
            }
        }
        if rc == 0 {
            return
        }
        try fm.copyItem(at: sourceURL, to: destinationURL)
    }
}

/// Manages APFS copy-on-write VM snapshots (`snapshots/<id>/`).
enum AgentVMSnapshotService {
    static func snapshotDirectoryURL(vmDirectoryURL: URL, snapshotID: String) -> URL {
        vmDirectoryURL
            .appendingPathComponent("snapshots", isDirectory: true)
            .appendingPathComponent(snapshotID, isDirectory: true)
    }

    static func createSnapshot(
        vmDirectoryURL: URL,
        bootMode: AgentVMBootMode,
        name: String
    ) throws -> AgentVMSnapshotMetadata {
        let fm = FileManager.default
        let diskURL = vmDirectoryURL.appendingPathComponent("Disk.img")
        guard fm.fileExists(atPath: diskURL.path) else {
            throw NSError(
                domain: "ShermanSt.AgentVM",
                code: 310,
                userInfo: [NSLocalizedDescriptionKey: "Cannot snapshot VM because Disk.img does not exist."]
            )
        }

        let snapshotID = UUID().uuidString.lowercased()
        let snapDir = snapshotDirectoryURL(vmDirectoryURL: vmDirectoryURL, snapshotID: snapshotID)
        try fm.createDirectory(at: snapDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

        let snapDisk = snapDir.appendingPathComponent("Disk.img")
        try AgentVMAPFSCopyHelper.cloneOrCopyItem(from: diskURL, to: snapDisk)

        let stateFileName = bootMode == .macOS ? "AuxiliaryStorage.img" : "EFI-NVRAM.bin"
        let stateSrc = vmDirectoryURL.appendingPathComponent(stateFileName)
        if fm.fileExists(atPath: stateSrc.path) {
            try AgentVMAPFSCopyHelper.cloneOrCopyItem(
                from: stateSrc,
                to: snapDir.appendingPathComponent(stateFileName)
            )
        }

        let attrs = try fm.attributesOfItem(atPath: snapDisk.path)
        let bytes = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return AgentVMSnapshotMetadata(
            id: snapshotID,
            name: trimmed.isEmpty ? "Snapshot" : String(trimmed.prefix(64)),
            createdAt: Date(),
            sizeBytes: bytes
        )
    }

    static func restoreSnapshot(
        vmDirectoryURL: URL,
        bootMode: AgentVMBootMode,
        snapshotID: String
    ) throws {
        let fm = FileManager.default
        let snapDir = snapshotDirectoryURL(vmDirectoryURL: vmDirectoryURL, snapshotID: snapshotID)
        let snapDisk = snapDir.appendingPathComponent("Disk.img")
        guard fm.fileExists(atPath: snapDisk.path) else {
            throw NSError(
                domain: "ShermanSt.AgentVM",
                code: 311,
                userInfo: [NSLocalizedDescriptionKey: "Snapshot disk image is missing."]
            )
        }

        let liveDisk = vmDirectoryURL.appendingPathComponent("Disk.img")
        let tempDisk = vmDirectoryURL.appendingPathComponent(".Disk.restore-\(UUID().uuidString.prefix(8)).img")
        defer { try? fm.removeItem(at: tempDisk) }

        try AgentVMAPFSCopyHelper.cloneOrCopyItem(from: snapDisk, to: tempDisk)
        if fm.fileExists(atPath: liveDisk.path) {
            try fm.removeItem(at: liveDisk)
        }
        try fm.moveItem(at: tempDisk, to: liveDisk)

        let stateFileName = bootMode == .macOS ? "AuxiliaryStorage.img" : "EFI-NVRAM.bin"
        let snapState = snapDir.appendingPathComponent(stateFileName)
        let liveState = vmDirectoryURL.appendingPathComponent(stateFileName)
        if fm.fileExists(atPath: snapState.path) {
            let tempState = vmDirectoryURL.appendingPathComponent(".\(stateFileName).restore-\(UUID().uuidString.prefix(8))")
            defer { try? fm.removeItem(at: tempState) }
            try AgentVMAPFSCopyHelper.cloneOrCopyItem(from: snapState, to: tempState)
            if fm.fileExists(atPath: liveState.path) {
                try fm.removeItem(at: liveState)
            }
            try fm.moveItem(at: tempState, to: liveState)
        }
    }

    static func deleteSnapshot(vmDirectoryURL: URL, snapshotID: String) throws {
        let snapDir = snapshotDirectoryURL(vmDirectoryURL: vmDirectoryURL, snapshotID: snapshotID)
        if FileManager.default.fileExists(atPath: snapDir.path) {
            try FileManager.default.removeItem(at: snapDir)
        }
    }

    static func cloneVMDirectory(
        from sourceDir: URL,
        to destinationDir: URL
    ) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: destinationDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let filesToClone = [
            "Disk.img",
            "AuxiliaryStorage.img",
            "HardwareModel.bin",
            "MachineIdentifier.bin",
            "EFI-NVRAM.bin",
            "seed-cidata.iso"
        ]
        for fileName in filesToClone {
            let src = sourceDir.appendingPathComponent(fileName)
            if fm.fileExists(atPath: src.path) {
                try AgentVMAPFSCopyHelper.cloneOrCopyItem(
                    from: src,
                    to: destinationDir.appendingPathComponent(fileName)
                )
            }
        }
        try fm.createDirectory(
            at: destinationDir.appendingPathComponent("Shared", isDirectory: true),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o755]
        )
    }
}

/// Manages Multi-VM library index (`vms-index.json`), per-VM manifests (`vms/<slug>/vm-config.json`),
/// and safe non-destructive migration of single-slot macOS VMs.
enum AgentVMRegistryStore {
    static let indexFileName = "vms-index.json"
    static let vmsFolderName = "vms"
    static let manifestFileName = "vm-config.json"

    static func indexURL(at rootDirectory: URL) -> URL {
        rootDirectory.appendingPathComponent(indexFileName)
    }

    static func vmsDirectoryURL(at rootDirectory: URL) -> URL {
        rootDirectory.appendingPathComponent(vmsFolderName, isDirectory: true)
    }

    static func vmDirectoryURL(slug: String, at rootDirectory: URL) -> URL {
        vmsDirectoryURL(at: rootDirectory).appendingPathComponent(slug, isDirectory: true)
    }

    static func manifestURL(slug: String, at rootDirectory: URL) -> URL {
        vmDirectoryURL(slug: slug, at: rootDirectory).appendingPathComponent(manifestFileName)
    }

    static func loadOrMigrateIndex(at rootDirectory: URL) -> AgentVMIndex {
        let fm = FileManager.default
        let idxURL = indexURL(at: rootDirectory)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        if let data = try? Data(contentsOf: idxURL),
           var decoded = try? decoder.decode(AgentVMIndex.self, from: data) {
            if decoded.selectedVMID == nil || !decoded.vms.contains(where: { $0.id == decoded.selectedVMID }) {
                decoded.selectedVMID = decoded.vms.first?.id
            }
            return decoded
        }

        // Check for legacy single-slot VM directly under `rootDirectory`.
        let legacyDisk = rootDirectory.appendingPathComponent("Disk.img")
        let legacyAux = rootDirectory.appendingPathComponent("AuxiliaryStorage.img")
        let legacyHW = rootDirectory.appendingPathComponent("HardwareModel.bin")
        let legacyMachine = rootDirectory.appendingPathComponent("MachineIdentifier.bin")

        let hasLegacyMacVM = fm.fileExists(atPath: legacyDisk.path) &&
            fm.fileExists(atPath: legacyAux.path) &&
            fm.fileExists(atPath: legacyHW.path) &&
            fm.fileExists(atPath: legacyMachine.path)

        guard hasLegacyMacVM else {
            return AgentVMIndex(selectedVMID: nil, vms: [])
        }

        let slug = uniqueSlug(base: "macos-agent", existing: [])
        let targetDir = vmDirectoryURL(slug: slug, at: rootDirectory)
        do {
            try fm.createDirectory(at: targetDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let itemsToMove = [
                "Disk.img",
                "AuxiliaryStorage.img",
                "HardwareModel.bin",
                "MachineIdentifier.bin",
                "RestoreImage.ipsw",
                "Shared",
                "vm-config.json"
            ]
            for name in itemsToMove {
                let src = rootDirectory.appendingPathComponent(name)
                let dst = targetDir.appendingPathComponent(name)
                if fm.fileExists(atPath: src.path), !fm.fileExists(atPath: dst.path) {
                    try? fm.moveItem(at: src, to: dst)
                }
            }

            let legacyHWProfile: AgentVMHardwareProfile = {
                let migratedConfig = targetDir.appendingPathComponent(manifestFileName)
                if let cfgData = try? Data(contentsOf: migratedConfig),
                   let profile = try? JSONDecoder().decode(AgentVMHardwareProfile.self, from: cfgData) {
                    return profile
                }
                return AgentVMHardwareProfile(cpuCount: 4, memorySizeGB: 8, diskSizeGB: 40, displayWidth: 1920, displayHeight: 1080)
            }()

            let migratedManifest = AgentVMManifest(
                slug: slug,
                name: "macOS Agent VM",
                osFamily: .macOS,
                osVersionID: "macos-migrated",
                osVersionLabel: "macOS (Migrated)",
                variant: .macOSStandard,
                bootMode: .macOS,
                hardware: legacyHWProfile,
                rosettaEnabled: false
            )
            try saveManifest(migratedManifest, at: rootDirectory)
            let newIndex = AgentVMIndex(selectedVMID: migratedManifest.id, vms: [migratedManifest])
            try saveIndex(newIndex, at: rootDirectory)
            return newIndex
        } catch {
            return AgentVMIndex(selectedVMID: nil, vms: [])
        }
    }

    static func saveManifest(_ manifest: AgentVMManifest, at rootDirectory: URL) throws {
        let dir = vmDirectoryURL(slug: manifest.slug, at: rootDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(manifest)
        try data.write(to: manifestURL(slug: manifest.slug, at: rootDirectory), options: .atomic)
    }

    static func saveIndex(_ index: AgentVMIndex, at rootDirectory: URL) throws {
        try FileManager.default.createDirectory(at: rootDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(index)
        try data.write(to: indexURL(at: rootDirectory), options: .atomic)
    }

    static func uniqueSlug(base: String, existing: [AgentVMManifest]) -> String {
        let sanitized = AgentVMManifest.sanitizeSlug(from: base, fallback: "agent-vm")
        let used = Set(existing.map(\.slug))
        if !used.contains(sanitized) {
            return sanitized
        }
        var suffix = 2
        while used.contains("\(sanitized)-\(suffix)") {
            suffix += 1
        }
        return "\(sanitized)-\(suffix)"
    }
}
