import Foundation

/// How a catalog OS image is sourced and provisioned into a VM directory.
public enum AgentVMOSInstallKind: String, Codable, Equatable, Sendable {
    /// Download raw or compressed ARM64 cloud disk image over HTTPS and configure with cloud-init.
    case linuxCloudImage
    /// Fetch latest Apple-signed IPSW restore image via `VZMacOSRestoreImage`.
    case macOSLatestIPSW
    /// Provision from a user-selected local `.ipsw` restore image.
    case macOSLocalIPSW
    /// Provision from a user-selected local ARM64 `.iso`, `.img`, or `.raw` file.
    case customLocalImage
}

/// Specific version option within an OS catalog family.
public struct AgentVMOSVersionOption: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let versionLabel: String
    public let downloadURLString: String?
    public let estimatedDownloadMB: Int
    public let installKind: AgentVMOSInstallKind
    public let notes: String

    public init(
        id: String,
        versionLabel: String,
        downloadURLString: String?,
        estimatedDownloadMB: Int,
        installKind: AgentVMOSInstallKind,
        notes: String
    ) {
        self.id = id
        self.versionLabel = versionLabel
        self.downloadURLString = downloadURLString
        self.estimatedDownloadMB = estimatedDownloadMB
        self.installKind = installKind
        self.notes = notes
    }

    public var downloadURL: URL? {
        guard let downloadURLString, !downloadURLString.isEmpty else { return nil }
        return URL(string: downloadURLString)
    }
}

/// Catalog entry for a supported VM OS family in Sherman St Multi-VM Studio.
public struct AgentVMOSCatalogEntry: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let osFamily: AgentVMOSFamily
    public let title: String
    public let subtitle: String
    public let summary: String
    public let versions: [AgentVMOSVersionOption]
    public let supportedVariants: [AgentVMInstallVariant]
    public let supportsCloudInit: Bool
    public let supportsRosetta: Bool

    public init(
        id: String,
        osFamily: AgentVMOSFamily,
        title: String,
        subtitle: String,
        summary: String,
        versions: [AgentVMOSVersionOption],
        supportedVariants: [AgentVMInstallVariant],
        supportsCloudInit: Bool,
        supportsRosetta: Bool
    ) {
        self.id = id
        self.osFamily = osFamily
        self.title = title
        self.subtitle = subtitle
        self.summary = summary
        self.versions = versions
        self.supportedVariants = supportedVariants
        self.supportsCloudInit = supportsCloudInit
        self.supportsRosetta = supportsRosetta
    }

    public func defaultHardware(for variant: AgentVMInstallVariant) -> AgentVMHardwareProfile {
        switch (osFamily, variant) {
        case (.macOS, _):
            return AgentVMHardwareProfile(
                cpuCount: 4,
                memorySizeGB: 8,
                diskSizeGB: 40,
                displayWidth: 1920,
                displayHeight: 1080
            )
        case (.alpine, .minimalCLI):
            return AgentVMHardwareProfile(
                cpuCount: 2,
                memorySizeGB: 2,
                diskSizeGB: 8,
                displayWidth: 1280,
                displayHeight: 800
            )
        case (_, .minimalCLI):
            return AgentVMHardwareProfile(
                cpuCount: 2,
                memorySizeGB: 2,
                diskSizeGB: 16,
                displayWidth: 1280,
                displayHeight: 800
            )
        case (_, .desktopGUI):
            return AgentVMHardwareProfile(
                cpuCount: 4,
                memorySizeGB: 4,
                diskSizeGB: 24,
                displayWidth: 1920,
                displayHeight: 1080
            )
        case (_, .macOSStandard), (_, .customISO):
            return AgentVMHardwareProfile(
                cpuCount: 4,
                memorySizeGB: 4,
                diskSizeGB: 24,
                displayWidth: 1920,
                displayHeight: 1080
            )
        }
    }
}

/// Curated catalog of Apple Silicon macOS and native ARM64 Linux distributions.
public enum AgentVMOSCatalog {
    public static let entries: [AgentVMOSCatalogEntry] = [
        AgentVMOSCatalogEntry(
            id: "debian",
            osFamily: .debian,
            title: "Debian ARM64 (Raspberry Pi OS Base)",
            subtitle: "Official ARM64 Cloud Image · Zero-Wizard cloud-init",
            summary: "Rock-solid Debian userland matching Raspberry Pi OS ARM64 packages. Boots at native Apple Silicon speed with Apt, Python 3, and optional XFCE desktop.",
            versions: [
                AgentVMOSVersionOption(
                    id: "debian-12-bookworm",
                    versionLabel: "Debian 12 (Bookworm)",
                    downloadURLString: "https://cloud.debian.org/images/cloud/bookworm/latest/debian-12-generic-arm64.raw",
                    estimatedDownloadMB: 360,
                    installKind: .linuxCloudImage,
                    notes: "Official Debian 12 Bookworm generic-arm64 raw cloud image."
                ),
                AgentVMOSVersionOption(
                    id: "debian-13-trixie",
                    versionLabel: "Debian 13 (Trixie)",
                    downloadURLString: "https://cloud.debian.org/images/cloud/trixie/latest/debian-13-generic-arm64.raw",
                    estimatedDownloadMB: 380,
                    installKind: .linuxCloudImage,
                    notes: "Official Debian 13 Trixie generic-arm64 raw cloud image."
                )
            ],
            supportedVariants: [.minimalCLI, .desktopGUI],
            supportsCloudInit: true,
            supportsRosetta: true
        ),
        AgentVMOSCatalogEntry(
            id: "ubuntu",
            osFamily: .ubuntu,
            title: "Ubuntu ARM64",
            subtitle: "Official LTS Cloud Image · Zero-Wizard cloud-init",
            summary: "Broad ecosystem support for Python, Node.js, toolchains, and Chromium/Firefox headless or desktop automation.",
            versions: [
                AgentVMOSVersionOption(
                    id: "ubuntu-24.04-noble",
                    versionLabel: "Ubuntu 24.04 LTS (Noble Numbat)",
                    downloadURLString: "https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-arm64.img",
                    estimatedDownloadMB: 620,
                    installKind: .linuxCloudImage,
                    notes: "Official Ubuntu 24.04 LTS ARM64 UEFI/GPT bootable cloud image."
                ),
                AgentVMOSVersionOption(
                    id: "ubuntu-22.04-jammy",
                    versionLabel: "Ubuntu 22.04 LTS (Jammy Jellyfish)",
                    downloadURLString: "https://cloud-images.ubuntu.com/jammy/current/jammy-server-cloudimg-arm64.img",
                    estimatedDownloadMB: 590,
                    installKind: .linuxCloudImage,
                    notes: "Official Ubuntu 22.04 LTS ARM64 UEFI/GPT bootable cloud image."
                )
            ],
            supportedVariants: [.minimalCLI, .desktopGUI],
            supportsCloudInit: true,
            supportsRosetta: true
        ),
        AgentVMOSCatalogEntry(
            id: "alpine",
            osFamily: .alpine,
            title: "Alpine Linux ARM64",
            subtitle: "Ultra-Lightweight · ~90 MB Download",
            summary: "Minimal musl/OpenRC ARM64 Linux image that unpacks in seconds and runs with 1–2 GB RAM.",
            versions: [
                AgentVMOSVersionOption(
                    id: "alpine-3.21-cloudinit",
                    versionLabel: "Alpine 3.21.10 (UEFI Cloud-Init)",
                    downloadURLString: "https://dl-cdn.alpinelinux.org/alpine/v3.21/releases/cloud/alpine-3.21.10-aarch64-uefi-cloudinit-r0.raw.tar.gz",
                    estimatedDownloadMB: 95,
                    installKind: .linuxCloudImage,
                    notes: "Official Alpine 3.21 ARM64 UEFI cloud-init raw image tarball."
                ),
                AgentVMOSVersionOption(
                    id: "alpine-3.21-tiny",
                    versionLabel: "Alpine 3.21.10 (Tiny Cloud-Init)",
                    downloadURLString: "https://dl-cdn.alpinelinux.org/alpine/v3.21/releases/cloud/alpine-3.21.10-aarch64-uefi-tiny-r0.raw.tar.gz",
                    estimatedDownloadMB: 55,
                    installKind: .linuxCloudImage,
                    notes: "Compact Alpine 3.21 ARM64 UEFI tiny cloud-init raw image tarball."
                )
            ],
            supportedVariants: [.minimalCLI, .desktopGUI],
            supportsCloudInit: true,
            supportsRosetta: false
        ),
        AgentVMOSCatalogEntry(
            id: "fedora",
            osFamily: .fedora,
            title: "Fedora Cloud ARM64",
            subtitle: "Official ARM64 Cloud Raw · Zero-Wizard cloud-init",
            summary: "Modern Red Hat / DNF Linux distribution with recent kernels, GCC/Python toolchains, and native ARM64 speed.",
            versions: [
                AgentVMOSVersionOption(
                    id: "fedora-45-cloud",
                    versionLabel: "Fedora 45 Cloud ARM64",
                    downloadURLString: "https://download.fedoraproject.org/pub/fedora/linux/releases/45/Cloud/aarch64/images/Fedora-Cloud-Base-AmazonEC2-45-1.4.aarch64.raw.xz",
                    estimatedDownloadMB: 420,
                    installKind: .linuxCloudImage,
                    notes: "Official Fedora 45 Cloud ARM64 raw.xz disk image (EFI + cloud-init)."
                ),
                AgentVMOSVersionOption(
                    id: "fedora-44-cloud",
                    versionLabel: "Fedora 44 Cloud ARM64",
                    downloadURLString: "https://download.fedoraproject.org/pub/fedora/linux/releases/44/Cloud/aarch64/images/Fedora-Cloud-Base-AmazonEC2-44-1.7.aarch64.raw.xz",
                    estimatedDownloadMB: 410,
                    installKind: .linuxCloudImage,
                    notes: "Official Fedora 44 Cloud ARM64 raw.xz disk image (EFI + cloud-init)."
                )
            ],
            supportedVariants: [.minimalCLI, .desktopGUI],
            supportsCloudInit: true,
            supportsRosetta: true
        ),
        AgentVMOSCatalogEntry(
            id: "macos",
            osFamily: .macOS,
            title: "macOS (Apple Silicon)",
            subtitle: "Native Virtualization · Apple-Signed IPSW",
            summary: "Full isolated macOS environment for Safari, AppKit, Xcode CLI, and native macOS workflows alongside ShermanStGuestAgent.",
            versions: [
                AgentVMOSVersionOption(
                    id: "macos-latest-ipsw",
                    versionLabel: "Latest Supported macOS (Auto IPSW)",
                    downloadURLString: nil,
                    estimatedDownloadMB: 14_500,
                    installKind: .macOSLatestIPSW,
                    notes: "Downloads the latest Apple-signed macOS restore image compatible with this Mac."
                ),
                AgentVMOSVersionOption(
                    id: "macos-local-ipsw",
                    versionLabel: "Local .ipsw Restore Image",
                    downloadURLString: nil,
                    estimatedDownloadMB: 0,
                    installKind: .macOSLocalIPSW,
                    notes: "Install from a pre-downloaded UniversalMac*.ipsw file on internal or external storage."
                )
            ],
            supportedVariants: [.macOSStandard],
            supportsCloudInit: false,
            supportsRosetta: false
        ),
        AgentVMOSCatalogEntry(
            id: "custom-linux",
            osFamily: .customLinux,
            title: "Custom Linux ISO / Raw Disk",
            subtitle: "Local .iso · .raw · .img (ARM64 UEFI)",
            summary: "Boot Kali Linux ARM64, Arch Linux ARM, NixOS, Rocky Linux, openSUSE, or any prebuilt raw ARM64 image.",
            versions: [
                AgentVMOSVersionOption(
                    id: "custom-local-iso-or-img",
                    versionLabel: "Local ARM64 .iso / .raw / .img File",
                    downloadURLString: nil,
                    estimatedDownloadMB: 0,
                    installKind: .customLocalImage,
                    notes: "Select an ARM64 .iso installer (creates a blank Disk.img) or a prebuilt .raw/.img disk image."
                )
            ],
            supportedVariants: [.customISO],
            supportsCloudInit: false,
            supportsRosetta: true
        )
    ]

    public static func entry(for family: AgentVMOSFamily) -> AgentVMOSCatalogEntry {
        entries.first(where: { $0.osFamily == family }) ?? entries[0]
    }

    public static func versionOption(
        family: AgentVMOSFamily,
        versionID: String
    ) -> AgentVMOSVersionOption? {
        entry(for: family).versions.first(where: { $0.id == versionID })
    }
}
