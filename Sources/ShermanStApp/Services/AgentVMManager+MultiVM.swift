import Foundation
import ShermanStCore
import Virtualization

#if arch(arm64)
extension AgentVMPaths {
    var efiNVRAMURL: URL {
        baseDirectory.appendingPathComponent("EFI-NVRAM.bin")
    }

    var cloudInitSeedDirectoryURL: URL {
        baseDirectory.appendingPathComponent("cloud-init-seed", isDirectory: true)
    }

    var cloudInitISOURL: URL {
        baseDirectory.appendingPathComponent(CloudInitSeedBuilder.seedISOFileName)
    }

    var snapshotsDirectoryURL: URL {
        baseDirectory.appendingPathComponent("snapshots", isDirectory: true)
    }

    func isInstalled(for bootMode: AgentVMBootMode) -> Bool {
        let fm = FileManager.default
        switch bootMode {
        case .macOS:
            return fm.fileExists(atPath: diskURL.path)
                && fm.fileExists(atPath: auxiliaryStorageURL.path)
                && fm.fileExists(atPath: hardwareModelURL.path)
                && fm.fileExists(atPath: machineIdentifierURL.path)
        case .linuxEFI:
            return fm.fileExists(atPath: diskURL.path)
        }
    }
}

extension AgentVMManager {
    // MARK: - Multi-VM Library Management

    func reloadMultiVMLibrary(migrateLegacy: Bool) {
        if migrateLegacy {
            let loaded = AgentVMRegistryStore.loadOrMigrateIndex(at: paths.baseDirectory)
            vms = loaded.vms
            selectedVMID = loaded.selectedVMID ?? loaded.vms.first?.id
        } else {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let idxURL = AgentVMRegistryStore.indexURL(at: paths.baseDirectory)
            if let data = try? Data(contentsOf: idxURL),
               let loaded = try? decoder.decode(AgentVMIndex.self, from: data) {
                vms = loaded.vms
                selectedVMID = loaded.selectedVMID ?? loaded.vms.first?.id
            } else {
                vms = []
                selectedVMID = nil
            }
        }
        handleActiveProjectChanged()
    }

    func persistMultiVMIndex() {
        let idx = AgentVMIndex(selectedVMID: selectedVMID, vms: vms, updatedAt: Date())
        try? AgentVMRegistryStore.saveIndex(idx, at: paths.baseDirectory)
        if let selected = selectedVM {
            try? AgentVMRegistryStore.saveManifest(selected, at: paths.baseDirectory)
        }
    }

    func selectVM(id: String) {
        guard vms.contains(where: { $0.id == id }) else { return }
        selectedVMID = id
        persistMultiVMIndex()
        refreshInstallationStatus()
    }

    func switchToVMAndStart(id: String) async {
        if virtualMachineForDisplay != nil, runningVMID != id {
            await stopVM(force: false)
        }
        selectVM(id: id)
        await startVM(id: id)
    }

    func handleActiveProjectChanged() {
        guard let pinnedID = projectWorkspaceManager?.activeProject.pinnedVMID,
              !pinnedID.isEmpty,
              vms.contains(where: { $0.id == pinnedID }),
              pinnedID != selectedVMID else {
            return
        }
        if virtualMachineForDisplay == nil {
            selectedVMID = pinnedID
            persistMultiVMIndex()
            refreshInstallationStatus()
        }
    }

    func vmDirectoryURL(for manifest: AgentVMManifest) -> URL {
        AgentVMRegistryStore.vmDirectoryURL(slug: manifest.slug, at: paths.baseDirectory)
    }

    func updateVMHardware(
        vmID: String,
        name: String? = nil,
        hardware: AgentVMHardwareProfile,
        rosettaEnabled: Bool
    ) {
        guard let index = vms.firstIndex(where: { $0.id == vmID }) else { return }
        guard runningVMID != vmID else {
            lastErrorMessage = "Stop '\(vms[index].name)' before changing hardware configuration."
            return
        }
        let hostCPU = max(2, ProcessInfo.processInfo.activeProcessorCount)
        let hostRAM = max(2, Int(ProcessInfo.processInfo.physicalMemory / 1_073_741_824))
        let oldHardware = vms[index].hardware
        let clamped = hardware.clamped(for: vms[index].osFamily, hostMaxCPU: hostCPU, hostMaxMemoryGB: hostRAM)

        if let name {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                vms[index].name = String(trimmed.prefix(64))
            }
        }
        vms[index].hardware = clamped
        vms[index].rosettaEnabled = vms[index].osFamily.isLinux ? rosettaEnabled : false

        if clamped.diskSizeGB > oldHardware.diskSizeGB {
            let diskURL = AgentVMPaths(baseDirectory: vmDirectoryURL(for: vms[index])).diskURL
            try? AgentVMImageFormatHelper.ensureMinimumDiskSize(at: diskURL, targetDiskBytes: clamped.diskBytes)
        }

        try? AgentVMRegistryStore.saveManifest(vms[index], at: paths.baseDirectory)
        persistMultiVMIndex()
        refreshInstallationStatus()
    }

    func attachISO(to vmID: String, url: URL) {
        guard let index = vms.firstIndex(where: { $0.id == vmID }) else { return }
        guard runningVMID != vmID else {
            lastErrorMessage = "Stop '\(vms[index].name)' before changing attached ISO."
            return
        }
        vms[index].attachedISOPath = url.standardizedFileURL.path
        try? AgentVMRegistryStore.saveManifest(vms[index], at: paths.baseDirectory)
        persistMultiVMIndex()
    }

    func ejectISO(from vmID: String) {
        guard let index = vms.firstIndex(where: { $0.id == vmID }) else { return }
        guard runningVMID != vmID else {
            lastErrorMessage = "Stop '\(vms[index].name)' before ejecting the installer ISO."
            return
        }
        vms[index].attachedISOPath = nil
        try? AgentVMRegistryStore.saveManifest(vms[index], at: paths.baseDirectory)
        persistMultiVMIndex()
    }

    func deleteVM(id: String) async {
        guard let idx = vms.firstIndex(where: { $0.id == id }) else { return }
        let target = vms[idx]
        if runningVMID == id || virtualMachineForDisplay != nil && selectedVMID == id {
            await stopVM(force: true)
        }
        let dir = vmDirectoryURL(for: target)
        try? FileManager.default.removeItem(at: dir)
        vms.remove(at: idx)
        if selectedVMID == id {
            selectedVMID = vms.first?.id
        }
        persistMultiVMIndex()
        refreshInstallationStatus()
        activityLog.record(
            transport: .localUI,
            operation: "agent_vm.delete",
            targetSummary: target.slug,
            outcome: .succeeded,
            detail: "Deleted VM '\(target.name)' (\(target.osFamily.shortName))."
        )
    }

    @discardableResult
    func cloneVM(id: String, newName: String? = nil) async -> AgentVMManifest? {
        guard let source = vms.first(where: { $0.id == id }) else { return nil }
        guard runningVMID != id else {
            lastErrorMessage = "Stop '\(source.name)' before cloning its disk."
            return nil
        }
        let candidateName = (newName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? newName!.trimmingCharacters(in: .whitespacesAndNewlines)
            : "\(source.name) Copy"
        let newSlug = AgentVMRegistryStore.uniqueSlug(base: candidateName, existing: vms)
        let sourceDir = vmDirectoryURL(for: source)
        let destDir = AgentVMRegistryStore.vmDirectoryURL(slug: newSlug, at: paths.baseDirectory)

        do {
            try await Task.detached(priority: .userInitiated) {
                try AgentVMSnapshotService.cloneVMDirectory(from: sourceDir, to: destDir)
            }.value

            var cloned = AgentVMManifest(
                slug: newSlug,
                name: String(candidateName.prefix(64)),
                osFamily: source.osFamily,
                osVersionID: source.osVersionID,
                osVersionLabel: source.osVersionLabel,
                variant: source.variant,
                bootMode: source.bootMode,
                hardware: source.hardware,
                rosettaEnabled: source.rosettaEnabled,
                attachedISOPath: source.attachedISOPath,
                createdAt: Date(),
                lastStartedAt: nil,
                snapshots: []
            )
            if cloned.bootMode == .macOS {
                let machineID = VZMacMachineIdentifier()
                try machineID.dataRepresentation.write(
                    to: AgentVMPaths(baseDirectory: destDir).machineIdentifierURL,
                    options: .atomic
                )
            }
            cloned.snapshots = []
            try AgentVMRegistryStore.saveManifest(cloned, at: paths.baseDirectory)
            vms.append(cloned)
            selectedVMID = cloned.id
            persistMultiVMIndex()
            refreshInstallationStatus()
            activityLog.record(
                transport: .localUI,
                operation: "agent_vm.clone",
                targetSummary: cloned.slug,
                outcome: .succeeded,
                detail: "Cloned '\(source.name)' -> '\(cloned.name)'."
            )
            return cloned
        } catch {
            lastErrorMessage = error.localizedDescription
            return nil
        }
    }

    // MARK: - APFS Snapshots

    @discardableResult
    func createSnapshot(vmID: String, name: String) async -> AgentVMSnapshotMetadata? {
        guard let idx = vms.firstIndex(where: { $0.id == vmID }) else { return nil }
        guard runningVMID != vmID else {
            lastErrorMessage = "Stop or pause cleanly before taking a disk snapshot of '\(vms[idx].name)'."
            return nil
        }
        let manifest = vms[idx]
        let dir = vmDirectoryURL(for: manifest)
        let bootMode = manifest.bootMode
        do {
            let snapshot = try await Task.detached(priority: .userInitiated) {
                try AgentVMSnapshotService.createSnapshot(vmDirectoryURL: dir, bootMode: bootMode, name: name)
            }.value
            vms[idx].snapshots.insert(snapshot, at: 0)
            try? AgentVMRegistryStore.saveManifest(vms[idx], at: paths.baseDirectory)
            persistMultiVMIndex()
            activityLog.record(
                transport: .localUI,
                operation: "agent_vm.snapshot.create",
                targetSummary: manifest.slug,
                outcome: .succeeded,
                detail: "Created snapshot '\(snapshot.name)'."
            )
            return snapshot
        } catch {
            lastErrorMessage = error.localizedDescription
            return nil
        }
    }

    func restoreSnapshot(vmID: String, snapshotID: String) async -> Bool {
        guard let idx = vms.firstIndex(where: { $0.id == vmID }) else { return false }
        if runningVMID == vmID {
            await stopVM(force: true)
        }
        let manifest = vms[idx]
        let dir = vmDirectoryURL(for: manifest)
        let bootMode = manifest.bootMode
        do {
            try await Task.detached(priority: .userInitiated) {
                try AgentVMSnapshotService.restoreSnapshot(
                    vmDirectoryURL: dir,
                    bootMode: bootMode,
                    snapshotID: snapshotID
                )
            }.value
            activityLog.record(
                transport: .localUI,
                operation: "agent_vm.snapshot.restore",
                targetSummary: manifest.slug,
                outcome: .succeeded,
                detail: "Restored VM disk from snapshot \(snapshotID)."
            )
            refreshInstallationStatus()
            return true
        } catch {
            lastErrorMessage = error.localizedDescription
            return false
        }
    }

    func deleteSnapshot(vmID: String, snapshotID: String) {
        guard let idx = vms.firstIndex(where: { $0.id == vmID }) else { return }
        let dir = vmDirectoryURL(for: vms[idx])
        try? AgentVMSnapshotService.deleteSnapshot(vmDirectoryURL: dir, snapshotID: snapshotID)
        vms[idx].snapshots.removeAll { $0.id == snapshotID }
        try? AgentVMRegistryStore.saveManifest(vms[idx], at: paths.baseDirectory)
        persistMultiVMIndex()
    }

    // MARK: - Multi-OS Provisioning

    func createAndProvisionVM(
        name: String,
        osFamily: AgentVMOSFamily,
        version: AgentVMOSVersionOption,
        variant: AgentVMInstallVariant,
        hardware: AgentVMHardwareProfile,
        rosettaEnabled: Bool,
        localSourceURL: URL?
    ) async {
        guard isSupportedOnHost else {
            vmState = .error
            lastErrorMessage = "Apple Virtualization.framework requires Apple Silicon macOS with virtualization support."
            return
        }
        let currentStorage = paths.inspectStorageVolume()
        storageInfo = currentStorage
        guard currentStorage.isMounted else {
            vmState = .error
            let msg = "Storage volume '\(currentStorage.volumeName)' is not mounted. Connect the drive or choose another VM location."
            lastErrorMessage = msg
            statusDetail = msg
            return
        }
        guard virtualMachineForDisplay == nil else {
            lastErrorMessage = "Stop the running VM before installing a new VM."
            return
        }

        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = trimmedName.isEmpty ? "\(osFamily.shortName) Sandbox" : String(trimmedName.prefix(64))
        let slug = AgentVMRegistryStore.uniqueSlug(base: finalName, existing: vms)
        let hostCPU = max(2, ProcessInfo.processInfo.activeProcessorCount)
        let hostRAM = max(2, Int(ProcessInfo.processInfo.physicalMemory / 1_073_741_824))
        let safeHW = hardware.clamped(for: osFamily, hostMaxCPU: hostCPU, hostMaxMemoryGB: hostRAM)

        let vmDir = AgentVMRegistryStore.vmDirectoryURL(slug: slug, at: paths.baseDirectory)
        let vmPaths = AgentVMPaths(baseDirectory: vmDir)

        var manifest = AgentVMManifest(
            slug: slug,
            name: finalName,
            osFamily: osFamily,
            osVersionID: version.id,
            osVersionLabel: version.versionLabel,
            variant: variant,
            bootMode: osFamily.defaultBootMode,
            hardware: safeHW,
            rosettaEnabled: osFamily.isLinux ? rosettaEnabled : false,
            attachedISOPath: (osFamily == .customLinux && localSourceURL?.pathExtension.lowercased() == "iso")
                ? localSourceURL?.standardizedFileURL.path
                : nil
        )

        isProvisioningCancelled = false
        lastErrorMessage = nil
        progressFraction = 0
        downloadProgressMetrics = nil
        provisioningPhaseTitle = "Preparing \(finalName)…"

        do {
            try FileManager.default.createDirectory(at: vmDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try stageSharedGuestTools(into: vmPaths.sharedDirectoryURL)

            switch version.installKind {
            case .linuxCloudImage:
                guard let remoteURL = version.downloadURL else {
                    throw NSError(domain: "ShermanSt.AgentVM", code: 320, userInfo: [NSLocalizedDescriptionKey: "Missing download URL for \(version.versionLabel)."])
                }
                let downloadName = remoteURL.lastPathComponent.isEmpty ? "cloud-image.raw" : remoteURL.lastPathComponent
                let downloadedURL = vmDir.appendingPathComponent(".\(downloadName)")
                defer { try? FileManager.default.removeItem(at: downloadedURL) }

                vmState = .downloadingRestoreImage
                provisioningPhaseTitle = "Downloading \(version.versionLabel)…"
                statusDetail = "Streaming \(downloadName) directly to \(currentStorage.volumeName)…"
                let expectedFallback = version.estimatedDownloadMB > 0 ? Int64(version.estimatedDownloadMB) * 1_048_576 : nil
                try await downloadRestoreImage(from: remoteURL, to: downloadedURL, expectedBytesFallback: expectedFallback)
                if isProvisioningCancelled {
                    try? FileManager.default.removeItem(at: vmDir)
                    refreshInstallationStatus()
                    return
                }

                vmState = .installingMacOS
                provisioningPhaseTitle = "Unpacking \(version.versionLabel)…"
                progressFraction = 0.82
                statusDetail = "Extracting raw ARM64 disk image onto \(currentStorage.volumeName)…"
                let diskBytes = safeHW.diskBytes
                try await Task.detached(priority: .userInitiated) {
                    try AgentVMImageFormatHelper.unpackToRawDisk(
                        sourceURL: downloadedURL,
                        destinationRawURL: vmPaths.diskURL,
                        targetDiskBytes: diskBytes
                    )
                }.value

                provisioningPhaseTitle = "Configuring cloud-init Seed…"
                progressFraction = 0.94
                statusDetail = "Building unattended cloud-init ISO & guest agent service…"
                let seedConfig = CloudInitSeedConfig(
                    vmID: manifest.id,
                    hostname: manifest.slug,
                    osFamily: osFamily,
                    variant: variant
                )
                try CloudInitSeedBuilder.buildSeedISO(
                    config: seedConfig,
                    seedDirectoryURL: vmPaths.cloudInitSeedDirectoryURL,
                    outputISOURL: vmPaths.cloudInitISOURL
                )

            case .customLocalImage:
                guard let localSourceURL else {
                    throw NSError(domain: "ShermanSt.AgentVM", code: 321, userInfo: [NSLocalizedDescriptionKey: "Select a local .iso, .raw, or .img file."])
                }
                vmState = .installingMacOS
                progressFraction = 0.45
                let fmt = AgentVMImageFormatHelper.detectFormat(for: localSourceURL)
                if fmt == .iso {
                    provisioningPhaseTitle = "Preparing \(finalName)…"
                    statusDetail = "Creating sparse disk image and attaching \(localSourceURL.lastPathComponent)…"
                    try Self.createSparseDiskImage(at: vmPaths.diskURL, bytes: safeHW.diskBytes)
                    manifest.attachedISOPath = localSourceURL.standardizedFileURL.path
                } else {
                    provisioningPhaseTitle = "Importing \(localSourceURL.lastPathComponent)…"
                    statusDetail = "Unpacking disk image onto \(currentStorage.volumeName)…"
                    let diskBytes = safeHW.diskBytes
                    try await Task.detached(priority: .userInitiated) {
                        try AgentVMImageFormatHelper.unpackToRawDisk(
                            sourceURL: localSourceURL,
                            destinationRawURL: vmPaths.diskURL,
                            targetDiskBytes: diskBytes
                        )
                    }.value
                }

            case .macOSLatestIPSW, .macOSLocalIPSW:
                let restoreImage: VZMacOSRestoreImage
                if version.installKind == .macOSLocalIPSW {
                    guard let localSourceURL else {
                        throw NSError(domain: "ShermanSt.AgentVM", code: 322, userInfo: [NSLocalizedDescriptionKey: "Select a local .ipsw restore image."])
                    }
                    vmState = .downloadingRestoreImage
                    provisioningPhaseTitle = "Validating macOS Restore Image…"
                    progressFraction = 0.25
                    statusDetail = "Validating \(localSourceURL.lastPathComponent)…"
                    restoreImage = try await loadRestoreImage(at: localSourceURL)
                    try await installMacOSIntoVMDirectory(
                        manifest: &manifest,
                        vmPaths: vmPaths,
                        restoreImage: restoreImage,
                        restoreImageURL: localSourceURL,
                        deleteRestoreImageAfterInstall: false
                    )
                } else {
                    vmState = .downloadingRestoreImage
                    provisioningPhaseTitle = "Fetching macOS Restore Image…"
                    statusDetail = "Querying Apple's latest supported macOS restore image…"
                    let latest = try await fetchLatestRestoreImage()
                    if isProvisioningCancelled {
                        try? FileManager.default.removeItem(at: vmDir)
                        refreshInstallationStatus()
                        return
                    }
                    provisioningPhaseTitle = "Downloading macOS (\(latest.buildVersion))…"
                    statusDetail = "Streaming macOS IPSW directly to \(currentStorage.volumeName)…"
                    let expectedFallback = version.estimatedDownloadMB > 0 ? Int64(version.estimatedDownloadMB) * 1_048_576 : nil
                    try await downloadRestoreImage(from: latest.url, to: vmPaths.restoreImageURL, expectedBytesFallback: expectedFallback)
                    if isProvisioningCancelled {
                        try? FileManager.default.removeItem(at: vmDir)
                        refreshInstallationStatus()
                        return
                    }
                    provisioningPhaseTitle = "Validating macOS (\(latest.buildVersion))…"
                    restoreImage = try await loadRestoreImage(at: vmPaths.restoreImageURL)
                    try await installMacOSIntoVMDirectory(
                        manifest: &manifest,
                        vmPaths: vmPaths,
                        restoreImage: restoreImage,
                        restoreImageURL: vmPaths.restoreImageURL,
                        deleteRestoreImageAfterInstall: true
                    )
                }
            }

            try AgentVMRegistryStore.saveManifest(manifest, at: paths.baseDirectory)
            vms.append(manifest)
            selectedVMID = manifest.id
            persistMultiVMIndex()
            progressFraction = 1.0
            provisioningPhaseTitle = ""
            downloadProgressMetrics = nil
            if virtualMachineForDisplay == nil {
                vmState = .stopped
                statusDetail = "\(manifest.name) is ready. Click Start VM to boot."
            }
            activityLog.record(
                transport: .localUI,
                operation: "agent_vm.provision",
                targetSummary: manifest.slug,
                outcome: .succeeded,
                detail: "os=\(osFamily.rawValue) version=\(version.id) variant=\(variant.rawValue)"
            )
        } catch {
            provisioningPhaseTitle = ""
            downloadProgressMetrics = nil
            if vmState != .running {
                virtualMachineForDisplay = nil
                vmState = .error
                lastErrorMessage = error.localizedDescription
                statusDetail = "VM setup failed: \(error.localizedDescription)"
            }
        }
    }

    private func installMacOSIntoVMDirectory(
        manifest: inout AgentVMManifest,
        vmPaths: AgentVMPaths,
        restoreImage: VZMacOSRestoreImage,
        restoreImageURL: URL,
        deleteRestoreImageAfterInstall: Bool
    ) async throws {
        guard let requirements = restoreImage.mostFeaturefulSupportedConfiguration else {
            throw NSError(
                domain: "ShermanSt.AgentVM",
                code: 10,
                userInfo: [NSLocalizedDescriptionKey: "No supported macOS VM hardware configuration found in restore image."]
            )
        }
        guard requirements.hardwareModel.isSupported else {
            throw NSError(
                domain: "ShermanSt.AgentVM",
                code: 11,
                userInfo: [NSLocalizedDescriptionKey: "Restore image hardware model is not supported on this Mac."]
            )
        }

        try requirements.hardwareModel.dataRepresentation.write(to: vmPaths.hardwareModelURL, options: .atomic)
        let machineID = VZMacMachineIdentifier()
        try machineID.dataRepresentation.write(to: vmPaths.machineIdentifierURL, options: .atomic)

        _ = try VZMacAuxiliaryStorage(
            creatingStorageAt: vmPaths.auxiliaryStorageURL,
            hardwareModel: requirements.hardwareModel,
            options: [.allowOverwrite]
        )

        var profile = manifest.hardware
        profile.cpuCount = max(profile.cpuCount, Int(requirements.minimumSupportedCPUCount))
        let minRAMGB = Int(ceil(Double(requirements.minimumSupportedMemorySize) / 1_073_741_824.0))
        profile.memorySizeGB = max(profile.memorySizeGB, minRAMGB)
        let hostCPU = max(2, ProcessInfo.processInfo.activeProcessorCount)
        let hostRAM = max(2, Int(ProcessInfo.processInfo.physicalMemory / 1_073_741_824))
        profile = profile.clamped(for: .macOS, hostMaxCPU: hostCPU, hostMaxMemoryGB: hostRAM)
        manifest.hardware = profile

        try Self.createSparseDiskImage(at: vmPaths.diskURL, bytes: profile.diskBytes)

        let projectSharedURL = projectWorkspaceManager?.mountedProjectSharedDirectoryURL
        let vmConfig = try Self.buildVirtualMachineConfiguration(
            hardwareModel: requirements.hardwareModel,
            machineIdentifier: machineID,
            auxiliaryStorageURL: vmPaths.auxiliaryStorageURL,
            diskURL: vmPaths.diskURL,
            sharedDirectoryURL: vmPaths.sharedDirectoryURL,
            projectSharedDirectoryURL: projectSharedURL,
            profile: profile
        )
        try vmConfig.validate()

        let vm = VZVirtualMachine(configuration: vmConfig)
        vm.delegate = self
        virtualMachineForDisplay = vm

        vmState = .installingMacOS
        provisioningPhaseTitle = "Installing macOS…"
        downloadProgressMetrics = nil
        progressFraction = 0
        statusDetail = "Installing macOS into \(manifest.name)…"

        try await installMacOS(vm: vm, restoreImageURL: restoreImageURL)
        if deleteRestoreImageAfterInstall {
            try? FileManager.default.removeItem(at: restoreImageURL)
        }
        if vm.state == .running {
            configureVsockListener(on: vm)
            runningVMID = manifest.id
            vmState = .running
            statusDetail = "\(manifest.name) installed and running. Complete macOS Setup Assistant inside the VM."
        } else {
            virtualMachineForDisplay = nil
        }
    }

    // MARK: - Linux ARM64 EFI Boot Engine

    func startLinuxVM(manifest: AgentVMManifest) async {
        let vmPaths = AgentVMPaths(baseDirectory: vmDirectoryURL(for: manifest))
        guard vmPaths.isInstalled(for: .linuxEFI) else {
            refreshInstallationStatus()
            return
        }
        guard vmState == .stopped || vmState == .error else { return }

        lastErrorMessage = nil
        clearSerialConsoleLog()
        vmState = .starting
        statusDetail = "Booting \(manifest.name) (\(manifest.osFamily.shortName))…"

        do {
            try stageSharedGuestTools(into: vmPaths.sharedDirectoryURL)

            let outPipe = Pipe()
            let inPipe = Pipe()
            serialStdoutPipe = outPipe
            serialStdinPipe = inPipe

            outPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
                let data = handle.availableData
                guard !data.isEmpty, let chunk = String(data: data, encoding: .utf8) else { return }
                Task { @MainActor [weak self] in
                    self?.appendSerialConsoleLog(chunk)
                }
            }

            let projectSharedURL = projectWorkspaceManager?.mountedProjectSharedDirectoryURL
            let vmConfig = try Self.buildLinuxVirtualMachineConfiguration(
                manifest: manifest,
                vmPaths: vmPaths,
                projectSharedDirectoryURL: projectSharedURL,
                serialReadHandle: inPipe.fileHandleForReading,
                serialWriteHandle: outPipe.fileHandleForWriting
            )
            try vmConfig.validate()

            let vm = VZVirtualMachine(configuration: vmConfig)
            vm.delegate = self
            configureVsockListener(on: vm)
            virtualMachineForDisplay = vm
            runningVMID = manifest.id

            try await startVirtualMachine(vm)
            vmState = .running
            markVMStarted(id: manifest.id)
            statusDetail = guestAgentConnected
                ? "\(manifest.name) running · Guest Agent connected"
                : "\(manifest.name) running · Waiting for shermanst-guest-agent on vsock"
        } catch {
            closeSerialConsolePipes()
            virtualMachineForDisplay = nil
            runningVMID = nil
            vmState = .error
            lastErrorMessage = error.localizedDescription
            statusDetail = "Unable to boot Linux VM: \(error.localizedDescription)"
        }
    }

    static func buildLinuxVirtualMachineConfiguration(
        manifest: AgentVMManifest,
        vmPaths: AgentVMPaths,
        projectSharedDirectoryURL: URL?,
        serialReadHandle: FileHandle?,
        serialWriteHandle: FileHandle?
    ) throws -> VZVirtualMachineConfiguration {
        let config = VZVirtualMachineConfiguration()
        config.platform = VZGenericPlatformConfiguration()

        let bootLoader = VZEFIBootLoader()
        if FileManager.default.fileExists(atPath: vmPaths.efiNVRAMURL.path) {
            bootLoader.variableStore = VZEFIVariableStore(url: vmPaths.efiNVRAMURL)
        } else {
            bootLoader.variableStore = try VZEFIVariableStore(creatingVariableStoreAt: vmPaths.efiNVRAMURL, options: [])
        }
        config.bootLoader = bootLoader

        let hostCPU = max(2, ProcessInfo.processInfo.activeProcessorCount)
        let hostRAM = max(2, Int(ProcessInfo.processInfo.physicalMemory / 1_073_741_824))
        let safe = manifest.hardware.clamped(for: manifest.osFamily, hostMaxCPU: hostCPU, hostMaxMemoryGB: hostRAM)
        config.cpuCount = max(
            VZVirtualMachineConfiguration.minimumAllowedCPUCount,
            min(safe.cpuCount, VZVirtualMachineConfiguration.maximumAllowedCPUCount)
        )
        config.memorySize = max(
            VZVirtualMachineConfiguration.minimumAllowedMemorySize,
            min(safe.memoryBytes, VZVirtualMachineConfiguration.maximumAllowedMemorySize)
        )

        let graphics = VZVirtioGraphicsDeviceConfiguration()
        graphics.scanouts = [
            VZVirtioGraphicsScanoutConfiguration(
                widthInPixels: safe.displayWidth,
                heightInPixels: safe.displayHeight
            )
        ]
        config.graphicsDevices = [graphics]

        var storageDevices: [VZStorageDeviceConfiguration] = []
        let primaryDisk = try VZDiskImageStorageDeviceAttachment(url: vmPaths.diskURL, readOnly: false)
        storageDevices.append(VZVirtioBlockDeviceConfiguration(attachment: primaryDisk))

        if FileManager.default.fileExists(atPath: vmPaths.cloudInitISOURL.path) {
            let seedAttachment = try VZDiskImageStorageDeviceAttachment(url: vmPaths.cloudInitISOURL, readOnly: true)
            storageDevices.append(VZVirtioBlockDeviceConfiguration(attachment: seedAttachment))
        }

        if let isoPath = manifest.attachedISOPath,
           !isoPath.isEmpty,
           FileManager.default.fileExists(atPath: isoPath) {
            let isoAttachment = try VZDiskImageStorageDeviceAttachment(
                url: URL(fileURLWithPath: isoPath),
                readOnly: true
            )
            storageDevices.append(VZUSBMassStorageDeviceConfiguration(attachment: isoAttachment))
        }
        config.storageDevices = storageDevices

        let network = VZVirtioNetworkDeviceConfiguration()
        network.attachment = VZNATNetworkDeviceAttachment()
        config.networkDevices = [network]

        config.pointingDevices = [VZUSBScreenCoordinatePointingDeviceConfiguration()]
        config.keyboards = [VZUSBKeyboardConfiguration()]
        config.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]
        config.socketDevices = [VZVirtioSocketDeviceConfiguration()]

        var sharingDevices: [VZDirectorySharingDeviceConfiguration] = []
        let sharedFS = VZVirtioFileSystemDeviceConfiguration(tag: "shermanst-shared")
        sharedFS.share = VZSingleDirectoryShare(directory: VZSharedDirectory(url: vmPaths.sharedDirectoryURL, readOnly: false))
        sharingDevices.append(sharedFS)

        if let projectSharedDirectoryURL {
            let projectFS = VZVirtioFileSystemDeviceConfiguration(tag: "shermanst-project-shared")
            projectFS.share = VZSingleDirectoryShare(directory: VZSharedDirectory(url: projectSharedDirectoryURL, readOnly: false))
            sharingDevices.append(projectFS)
        }

        if manifest.rosettaEnabled,
           VZLinuxRosettaDirectoryShare.availability == .installed,
           let rosettaShare = try? VZLinuxRosettaDirectoryShare() {
            let rosettaFS = VZVirtioFileSystemDeviceConfiguration(tag: "rosetta")
            rosettaFS.share = rosettaShare
            sharingDevices.append(rosettaFS)
        }
        config.directorySharingDevices = sharingDevices

        if let serialReadHandle, let serialWriteHandle {
            let serialConfig = VZVirtioConsoleDeviceSerialPortConfiguration()
            serialConfig.attachment = VZFileHandleSerialPortAttachment(
                fileHandleForReading: serialReadHandle,
                fileHandleForWriting: serialWriteHandle
            )
            config.serialPorts = [serialConfig]
        }

        return config
    }

    func appendSerialConsoleLog(_ text: String) {
        let maxChars = 48_000
        serialConsoleLog.append(text)
        if serialConsoleLog.count > maxChars {
            serialConsoleLog = String(serialConsoleLog.suffix(maxChars))
        }
    }

    func clearSerialConsoleLog() {
        serialConsoleLog = ""
    }

    func closeSerialConsolePipes() {
        serialStdoutPipe?.fileHandleForReading.readabilityHandler = nil
        serialStdoutPipe = nil
        serialStdinPipe = nil
    }

    func markVMStarted(id: String?) {
        guard let id, let idx = vms.firstIndex(where: { $0.id == id }) else { return }
        vms[idx].lastStartedAt = Date()
        try? AgentVMRegistryStore.saveManifest(vms[idx], at: paths.baseDirectory)
        persistMultiVMIndex()
    }
}
#endif
