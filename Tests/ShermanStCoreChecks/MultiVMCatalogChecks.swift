import Foundation
import ShermanStCore

func runMultiVMCatalogChecks() -> Int {
    var count = 0

    // 1. OS catalog covers all 6 families with HTTPS natively unpackable Linux URLs (raw, tar, img, qcow2)
    let families = Set(AgentVMOSCatalog.entries.map(\.osFamily))
    require(families == Set(AgentVMOSFamily.allCases), "OS catalog covers every AgentVMOSFamily case")
    count += 1

    for entry in AgentVMOSCatalog.entries {
        require(!entry.versions.isEmpty, "Catalog entry \(entry.id) provides at least one version option")
        count += 1
        for version in entry.versions where version.installKind == .linuxCloudImage {
            guard let url = version.downloadURL else {
                require(false, "Linux cloud image \(version.id) must have valid HTTPS URL")
                continue
            }
            let path = url.path.lowercased()
            require(
                url.scheme == "https" && !path.hasSuffix(".vmdk") && !path.hasSuffix(".vdi") &&
                (path.hasSuffix(".raw") || path.hasSuffix(".raw.xz") || path.hasSuffix(".raw.gz") ||
                 path.hasSuffix(".tar.gz") || path.hasSuffix(".tar.xz") ||
                 path.hasSuffix(".img") || path.hasSuffix(".qcow2")),
                "Linux cloud image \(version.id) uses HTTPS natively unpackable format"
            )
            count += 1
        }
    }

    // 2. OS family boot modes, Linux CLI minimum disk vs macOS minimum disk floor
    require(AgentVMOSFamily.macOS.defaultBootMode == .macOS && !AgentVMOSFamily.macOS.isLinux, "macOS family uses macOS boot mode")
    require(AgentVMOSFamily.debian.defaultBootMode == .linuxEFI && AgentVMOSFamily.debian.isLinux, "Debian family uses Linux EFI boot mode")
    require(ExecutionTargetMode.agentVM.subtitle == "Isolated Multi-OS VM", "ExecutionTargetMode.agentVM subtitle reflects Multi-OS support")
    count += 3

    let smallDisk = AgentVMHardwareProfile(cpuCount: 1, memorySizeGB: 1, diskSizeGB: 4)
    let clampedAlpine = smallDisk.clamped(for: .alpine, hostMaxCPU: 8, hostMaxMemoryGB: 16)
    let clampedMac = smallDisk.clamped(for: .macOS, hostMaxCPU: 8, hostMaxMemoryGB: 16)
    require(clampedAlpine.diskSizeGB == AgentVMHardwareProfile.minimumDiskGB && AgentVMHardwareProfile.minimumDiskGB == 8, "Linux VM disk floor is 8 GB")
    require(clampedMac.diskSizeGB == AgentVMHardwareProfile.macOSMinimumDiskGB && AgentVMHardwareProfile.macOSMinimumDiskGB == 25, "macOS VM disk floor remains 25 GB")
    count += 2

    // 3. Slug sanitization and AgentVMIndex + AgentVMSnapshotMetadata JSON round-trip
    require(AgentVMManifest.sanitizeSlug(from: "  Debian 12 (Bookworm) / Agent! ") == "debian-12-bookworm-agent", "slug sanitization strips punctuation safely")
    require(AgentVMManifest.sanitizeSlug(from: "///", fallback: "custom") == "custom", "empty slug uses fallback")
    count += 2

    let snap = AgentVMSnapshotMetadata(id: "snap-1", name: "Clean Base", createdAt: Date(timeIntervalSince1970: 1_800_000_000), sizeBytes: 1_048_576)
    let manifest = AgentVMManifest(
        id: "vm-uuid-1",
        slug: "debian-12",
        name: "Debian 12 CLI",
        osFamily: .debian,
        osVersionID: "debian-12-bookworm",
        osVersionLabel: "Debian 12 (Bookworm)",
        variant: .minimalCLI,
        bootMode: .linuxEFI,
        hardware: clampedAlpine,
        rosettaEnabled: true,
        attachedISOPath: nil,
        createdAt: Date(timeIntervalSince1970: 1_800_000_000),
        lastStartedAt: Date(timeIntervalSince1970: 1_800_000_500),
        snapshots: [snap]
    )
    let index = AgentVMIndex(selectedVMID: manifest.id, vms: [manifest], updatedAt: Date(timeIntervalSince1970: 1_800_000_500))

    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601

    do {
        let encoded = try encoder.encode(index)
        let decoded = try decoder.decode(AgentVMIndex.self, from: encoded)
        require(decoded == index, "AgentVMIndex + snapshots round-trip cleanly via ISO-8601 JSON")
        count += 1
    } catch {
        require(false, "AgentVMIndex round-trip failed: \(error)")
    }

    return count
}
