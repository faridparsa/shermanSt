import AppKit
import Carbon.HIToolbox
import Foundation
import ShermanStCore
import SwiftUI

#if DEBUG
@MainActor
func runAgentVMAndFloatingPiPChecks() -> String {
    var passed = 0

    func check(_ condition: Bool, _ label: String) -> String? {
        guard condition else { return "FAIL: \(label)" }
        passed += 1
        return nil
    }

    // 1. FloatingViewportPreferences opacity clamping and persistence
    let suiteName = "shermanst.test.vm-pip.\(UUID().uuidString.lowercased())"
    guard let isolatedDefaults = UserDefaults(suiteName: suiteName) else {
        return "FAIL: unable to create isolated UserDefaults suite"
    }
    defer { isolatedDefaults.removePersistentDomain(forName: suiteName) }

    if let err = check(FloatingViewportPreferences.clampedOpacity(0.10) == 0.35, "opacity clamps lower bound to 0.35") { return err }
    if let err = check(FloatingViewportPreferences.clampedOpacity(1.45) == 1.00, "opacity clamps upper bound to 1.00") { return err }
    if let err = check(FloatingViewportPreferences.clampedOpacity(Double.nan) == 0.95, "opacity handles NaN cleanly") { return err }

    let prefsWriter = FloatingViewportPreferences(defaults: isolatedDefaults)
    if let err = check(prefsWriter.screenAlwaysOnTop == true && prefsWriter.terminalAlwaysOnTop == true, "always-on-top defaults true") { return err }
    prefsWriter.screenAlwaysOnTop = false
    prefsWriter.screenOpacity = 0.2
    prefsWriter.terminalAlwaysOnTop = false
    prefsWriter.terminalOpacity = 0.72

    let prefsReader = FloatingViewportPreferences(defaults: isolatedDefaults)
    if let err = check(prefsReader.screenAlwaysOnTop == false, "screen always-on-top persists") { return err }
    if let err = check(abs(prefsReader.screenOpacity - 0.35) < 0.0001, "clamped screen opacity persists") { return err }
    if let err = check(prefsReader.terminalAlwaysOnTop == false, "terminal always-on-top persists") { return err }
    if let err = check(abs(prefsReader.terminalOpacity - 0.72) < 0.0001, "terminal opacity persists") { return err }

    // 2. ExecutionTargetMode and VM hardware profile persistence + notifications
    let policyStore = SupervisedGUIPolicyStore(defaults: isolatedDefaults)
    if let err = check(policyStore.executionTargetMode == .hostMac, "executionTargetMode defaults to hostMac") { return err }

    final class NotificationFlagBox: @unchecked Sendable {
        var notified = false
    }
    let flagBox = NotificationFlagBox()
    let observer = NotificationCenter.default.addObserver(
        forName: SupervisedGUIPolicyStore.executionTargetModeDidChangeNotification,
        object: nil,
        queue: nil
    ) { _ in
        flagBox.notified = true
    }
    policyStore.executionTargetMode = .agentVM
    NotificationCenter.default.removeObserver(observer)

    if let err = check(flagBox.notified, "changing executionTargetMode posts notification") { return err }
    let reloadedStore = SupervisedGUIPolicyStore(defaults: isolatedDefaults)
    if let err = check(reloadedStore.executionTargetMode == .agentVM, "executionTargetMode persists across store reload") { return err }

    reloadedStore.vmHardwareProfile = AgentVMHardwareProfile(cpuCount: 1, memorySizeGB: 1, diskSizeGB: 200)
    let clampedProfile = reloadedStore.vmHardwareProfile
    if let err = check(clampedProfile.cpuCount >= AgentVMHardwareProfile.minimumCPUCores, "persisted VM CPU profile respects floor") { return err }
    if let err = check(clampedProfile.diskSizeGB == 200, "persisted VM disk size reloads") { return err }

    #if arch(arm64)
    // 3. AgentVMPaths layout, sparse disk creation, and VirtioFS Shared script staging
    let tempRoot = URL(fileURLWithPath: "/private/tmp/shermanst-vm-check-\(UUID().uuidString.lowercased())", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tempRoot) }

    do {
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let paths = AgentVMPaths(baseDirectory: tempRoot)
        if let err = check(!paths.isInstalled, "empty VM base directory reports not installed") { return err }

        try AgentVMManager.createSparseDiskImage(at: paths.diskURL, bytes: 64 * 1024 * 1024)
        let attrs = try FileManager.default.attributesOfItem(atPath: paths.diskURL.path)
        let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        if let err = check(size == 64 * 1024 * 1024, "sparse disk image reports expected virtual size") { return err }

        let manager = AgentVMManager(paths: paths, policyStore: reloadedStore, activityLog: LocalActivityLog())
        try manager.stageSharedGuestTools()
        let commandScriptURL = paths.sharedDirectoryURL.appendingPathComponent("ShermanStGuestAgent.command")
        if let err = check(FileManager.default.isExecutableFile(atPath: commandScriptURL.path), "VirtioFS shared launcher script is executable") { return err }
        let scriptText = try String(contentsOf: commandScriptURL, encoding: .utf8)
        if let err = check(scriptText.contains("ShermanStGuestAgent") && scriptText.contains("--port 5050"), "launcher script references ShermanStGuestAgent on vsock port 5050") { return err }

        // Selectable external VM directory resolution & unmounted drive fail-closed checks
        let unmountedExternal = URL(fileURLWithPath: "/Volumes/UnmountedShermanDrive-\(UUID().uuidString.lowercased())/AgentVM", isDirectory: true)
        reloadedStore.vmStorageDirectoryURL = unmountedExternal
        if let err = check(AgentVMPaths.resolvedBaseDirectory(from: reloadedStore).path == unmountedExternal.path, "custom VM storage path persists via SupervisedGUIPolicyStore") { return err }
        let unmountedInfo = AgentVMPaths(baseDirectory: unmountedExternal).inspectStorageVolume()
        if let err = check(!unmountedInfo.isMounted && unmountedInfo.isExternalVolume && !unmountedInfo.isInstalled, "unmounted /Volumes path fails closed with isMounted == false") { return err }

        // Pointing to an existing populated VM directory detects installation automatically
        try Data("aux".utf8).write(to: paths.auxiliaryStorageURL)
        try Data("hw".utf8).write(to: paths.hardwareModelURL)
        try Data("id".utf8).write(to: paths.machineIdentifierURL)
        reloadedStore.vmStorageDirectoryURL = tempRoot
        let dynamicManager = AgentVMManager(paths: nil, policyStore: reloadedStore, activityLog: LocalActivityLog())
        let detail = "isMounted=\(dynamicManager.storageInfo.isMounted) isInstalled=\(dynamicManager.paths.isInstalled) base=\(dynamicManager.paths.baseDirectory.path) expected=\(tempRoot.standardizedFileURL.path)"
        if let err = check(dynamicManager.isVMInstalled && dynamicManager.paths.baseDirectory.standardizedFileURL.path == tempRoot.standardizedFileURL.path, "existing VM directory on selected storage auto-detects installation (\(detail))") { return err }
        reloadedStore.vmStorageDirectoryURL = nil
        if let err = check(AgentVMPaths.resolvedBaseDirectory(from: reloadedStore).path == AgentVMPaths.defaultBaseDirectory.path, "clearing custom storage path restores default Application Support location") { return err }
    } catch {
        return "FAIL: AgentVM staging threw unexpected error: \(error.localizedDescription)"
    }
    #endif

    // 4. WorkspaceLayoutStore persistence, clamping, reordering, and saved profiles
    let layoutStore = WorkspaceLayoutStore(defaults: isolatedDefaults)
    if let err = check(abs(layoutStore.splitRatio - 0.72) < 0.0001 && layoutStore.arrangement == .screenTopTerminalBottom, "WorkspaceLayoutStore defaults to 72/28 Screen Top / Terminal Bottom") { return err }
    if let err = check(WorkspaceLayoutStore.clampedSplitRatio(0.10) == 0.45 && WorkspaceLayoutStore.clampedSplitRatio(0.99) == 0.85, "split ratio clamps smoothly within 0.45...0.85") { return err }

    layoutStore.arrangement = .screenLeftTerminalRight
    layoutStore.splitRatio = 0.62
    layoutStore.isTerminalCollapsed = true
    layoutStore.moveModule(.permissionsBar, offset: -1)
    layoutStore.setModuleVisible(.permissionsBar, visible: false)
    layoutStore.setModuleVisible(.screenAndTerminalSplit, visible: false)

    let reloadedLayout = WorkspaceLayoutStore(defaults: isolatedDefaults)
    if let err = check(reloadedLayout.arrangement == .screenLeftTerminalRight, "arrangement persists across store reloads") { return err }
    if let err = check(abs(reloadedLayout.splitRatio - 0.62) < 0.0001, "split ratio persists across store reloads") { return err }
    if let err = check(reloadedLayout.isTerminalCollapsed == true, "terminal collapsed state persists") { return err }
    if let err = check(reloadedLayout.moduleOrder.first == .permissionsBar, "module order persists") { return err }
    if let err = check(!reloadedLayout.isModuleVisible(.permissionsBar) && reloadedLayout.isModuleVisible(.screenAndTerminalSplit), "module visibility persists while keeping main split visible") { return err }

    // 5. ShermanStThemeStore persistence + saved layout profile round-trip
    let themeStore = ShermanStThemeStore(defaults: isolatedDefaults)
    if let err = check(themeStore.themePreset == .obsidianSpatial && themeStore.accentPalette == .cyan, "theme store defaults properly to Obsidian Spatial + Cyan") { return err }
    themeStore.themePreset = .oceanGlass
    themeStore.accentPalette = .teal
    themeStore.surfaceStyle = .elevatedCards
    themeStore.cornerStyle = .rounded

    let savedProfile = reloadedLayout.saveCurrentLayout(named: "External VM Side-by-Side", floatingController: nil, themeStore: themeStore)
    if let err = check(savedProfile != nil, "saving named workspace layout profile succeeds") { return err }

    let reloadedTheme = ShermanStThemeStore(defaults: isolatedDefaults)
    let profileReloadedLayout = WorkspaceLayoutStore(defaults: isolatedDefaults)
    if let err = check(reloadedTheme.themePreset == .oceanGlass && reloadedTheme.accentPalette == .teal && reloadedTheme.surfaceStyle == .elevatedCards && reloadedTheme.cornerStyle == .rounded, "theme settings persist cleanly") { return err }
    if let err = check(profileReloadedLayout.customProfiles.contains(where: { $0.name == "External VM Side-by-Side" }), "saved layout profile persists") { return err }

    if let builtinSideBySide = SavedWorkspaceLayoutProfile.builtInProfiles.first(where: { $0.id == "builtin.side_by_side" }) {
        profileReloadedLayout.applyProfile(builtinSideBySide, floatingController: nil, themeStore: reloadedTheme)
        if let err = check(reloadedTheme.themePreset == .emeraldOps && abs(profileReloadedLayout.splitRatio - 0.64) < 0.0001, "applying built-in layout profile updates split & theme") { return err }
    }
    if let customID = savedProfile?.id {
        profileReloadedLayout.deleteCustomProfile(id: customID)
        if let err = check(!profileReloadedLayout.customProfiles.contains(where: { $0.id == customID }), "deleting custom layout profile removes it") { return err }
    }

    // 6. Spatial Canvas persistence, Option+Space kill-switch,
    // Action Budget persistence, Flight Recorder ring buffer, ExecutionTelemetryModel, and VirtualDisplay
    if let err = check(EmergencyKillSwitchShortcut.optionSpace.keyCode == 49 && EmergencyKillSwitchShortcut.optionSpace.modifierFlags == [.option], "Option+Space kill-switch uses keyCode 49 + Option") { return err }
    policyStore.killSwitchShortcut = .optionSpace
    policyStore.actionBudget = .thirty
    let reloadedPolicyStore = SupervisedGUIPolicyStore(defaults: isolatedDefaults)
    if let err = check(reloadedPolicyStore.killSwitchShortcut == .optionSpace && reloadedPolicyStore.actionBudget == .thirty, "Option+Space shortcut and 30-action budget persist") { return err }

    if let err = check(layoutStore.canvasMode == .obsidianDesktop, "WorkspaceLayoutStore defaults to Obsidian Desktop mode") { return err }
    layoutStore.canvasMode = .classicSplit
    layoutStore.canvasZoom = WorkspaceLayoutStore.clampedCanvasZoom(2.5)
    layoutStore.setFrame(SpatialNodeFrame(x: 110, y: 80, width: 420, height: 310), for: .executionStream)
    let spatialReloaded = WorkspaceLayoutStore(defaults: isolatedDefaults)
    if let err = check(spatialReloaded.canvasMode == .classicSplit && abs(spatialReloaded.canvasZoom - WorkspaceLayoutStore.maximumCanvasZoom) < 0.0001, "Spatial Canvas mode & clamped zoom persist") { return err }
    if let err = check(abs(spatialReloaded.frame(for: .executionStream).x - 110) < 0.0001, "Spatial node frame persists across reloads") { return err }
    spatialReloaded.snapNodesToGrid()
    if let err = check(spatialReloaded.canvasZoom == 1.0 && spatialReloaded.frame(for: .executionStream) == SpatialNodeFrame.defaultCanvasFrames[.executionStream], "snapNodesToGrid resets node positions and zoom cleanly") { return err }

    // Flight Recorder bounded 30-frame ring buffer & step lookup
    let previewModel = LiveScreenPreviewModel()
    var lastStepID = UUID()
    for i in 1...35 {
        let stepID = UUID()
        lastStepID = stepID
        let img = NSImage(size: NSSize(width: 16, height: 16))
        previewModel.recordCapturedImage(
            img,
            sourceLabel: "VIRTUAL DISPLAY",
            logicalWidth: 1920,
            logicalHeight: 1080,
            stepID: stepID,
            clickPoint: CGPoint(x: Double(i * 10), y: 200),
            actionLabel: "gui.click \(i)"
        )
    }
    if let err = check(previewModel.flightFrames.count == LiveScreenPreviewModel.maximumFlightFrames && previewModel.flightFrames.count == 30, "Flight Recorder keeps bounded 30-frame ring buffer") { return err }
    if let err = check(previewModel.jumpToStep(lastStepID) && previewModel.displayedFlightFrame?.stepID == lastStepID, "Flight Recorder jumps to matching step frame") { return err }
    previewModel.returnToLive()
    if let err = check(previewModel.selectedFlightFrameIndex == nil && previewModel.displayedFlightFrame == nil, "returnToLive clears scrub selection cleanly") { return err }

    // ExecutionTelemetryModel real step tracking & Human Takeover
    let telemetry = ExecutionTelemetryModel(startSampling: false)
    let stepID = telemetry.beginStep(operation: "gui.click", targetSummary: "(420, 310)", mode: .virtualDisplay, clickPoint: CGPoint(x: 420, y: 310), logicalDisplaySize: CGSize(width: 1920, height: 1080))
    telemetry.updateStep(id: stepID, status: .succeeded, durationMs: 12.5)
    if let err = check(telemetry.steps.first?.status == .succeeded && abs((telemetry.latestMCPLatencyMs ?? 0) - 12.5) < 0.001, "ExecutionTelemetryModel tracks step status and real latency") { return err }
    if let err = check(telemetry.cpuTotalPercentIsValidOrSampled(cpu: telemetry.cpuUsagePercent) && telemetry.memoryTotalGB > 1.0, "ExecutionTelemetryModel samples real host CPU & RAM bounds") { return err }

    let testAuthority = CanonicalCommitAuthority()
    let testLog = LocalActivityLog()
    let testHUD = SupervisionHUDController(authority: testAuthority, activityLog: testLog)
    _ = testAuthority.startLocalGUISession(duration: .fiveMinutes, actionBudget: 15, now: Date())
    telemetry.enterHumanTakeover(mode: .agentVM, authority: testAuthority, activityLog: testLog, hudController: testHUD)
    if let err = check(telemetry.isHumanTakeoverActive && testAuthority.guiSessionSnapshot()?.isPaused == true, "enterHumanTakeover pauses supervised GUI session") { return err }
    telemetry.handBackToAI(mode: .agentVM, authority: testAuthority, activityLog: testLog, hudController: testHUD)
    if let err = check(!telemetry.isHumanTakeoverActive && telemetry.steps.first?.operation == "human.hand_back", "handBackToAI resumes session and records hand-back marker") { return err }

    // VirtualDisplayManager runtime availability & inactive fail-closed coordinates
    let vdm = VirtualDisplayManager(policyStore: policyStore, activityLog: testLog)
    if let err = check(!vdm.isReady && !vdm.isLocalPointWithinVirtualBounds(x: 100, y: 100) && VirtualDisplayManager.isRuntimeClassAvailable, "VirtualDisplayManager starts inactive and detects macOS CGVirtualDisplay classes") { return err }

    // 7. Responsive Grid Snap, Toggleable Dock Modules, Z-Order, 120 FPS Transient Drag & Startup Readiness
    func nonOverlappingPrimaryFrames(in size: CGSize) -> Bool {
        spatialReloaded.snapNodesToGrid(in: size)
        let primaries: [SpatialNodeID] = [.executionStream, .screenFeed, .governanceTelemetry, .terminal]
        let rects = primaries.map { id -> CGRect in
            let f = spatialReloaded.frame(for: id)
            return CGRect(x: f.x, y: f.y, width: f.width, height: f.height)
        }
        let allBounded = zip(primaries, rects).allSatisfy { id, r in
            let minSz = SpatialNodeFrame.minimumSize(for: id)
            let maxSz = SpatialNodeFrame.maximumSize(for: id)
            return r.minX >= 0 && r.minY >= 0 &&
                r.maxX <= size.width + 0.5 && r.maxY <= size.height + 0.5 &&
                r.width >= Double(minSz.width) && r.height >= Double(minSz.height) &&
                r.width <= Double(maxSz.width) && r.height <= Double(maxSz.height)
        }
        guard allBounded else { return false }
        for i in 0..<rects.count {
            for j in (i + 1)..<rects.count {
                if rects[i].intersects(rects[j]) {
                    return false
                }
            }
        }
        return true
    }

    if let err = check(nonOverlappingPrimaryFrames(in: CGSize(width: 980, height: 660)), "responsive snapNodesToGrid produces bounded non-overlapping frames at 980x660") { return err }
    if let err = check(nonOverlappingPrimaryFrames(in: CGSize(width: 1600, height: 980)), "responsive snapNodesToGrid produces bounded non-overlapping frames at 1600x980") { return err }

    // Default open set keeps dockable modules uncluttered until toggled
    if let err = check(spatialReloaded.openSpatialNodes == Set(SpatialNodeID.defaultOpenNodes), "fresh canvas defaults to clean 4-module workspace") { return err }
    spatialReloaded.toggleNode(.activityAndApprovals)
    spatialReloaded.toggleNode(.quickSettings)
    spatialReloaded.bringToFront(.accessControl)
    let dockReloaded = WorkspaceLayoutStore(defaults: isolatedDefaults)
    if let err = check(dockReloaded.isNodeOpen(.activityAndApprovals) && dockReloaded.isNodeOpen(.quickSettings) && !dockReloaded.isNodeOpen(.accessControl), "toggleable spatial dock modules persist open/closed state") { return err }
    if let err = check(dockReloaded.nodeZOrder.last == .accessControl && dockReloaded.zIndex(for: .accessControl) > dockReloaded.zIndex(for: .screenFeed), "bringToFront Z-ordering persists") { return err }

    // Transient drag updates liveFrames without mutating UserDefaults-backed frame until endDrag
    let interaction = SpatialNodeInteractionModel()
    let preDragFrame = dockReloaded.frame(for: .executionStream)
    interaction.updateDrag(nodeID: .executionStream, baseFrame: preDragFrame, translation: CGSize(width: 45, height: 30), zoom: 1.0, store: dockReloaded)
    let draggedX = interaction.displayedFrame(for: .executionStream, store: dockReloaded).x
    if let err = check(abs(dockReloaded.frame(for: .executionStream).x - preDragFrame.x) < 0.0001 && draggedX > preDragFrame.x + 30.0, "live drag updates transient RAM frame without hitting UserDefaults") { return err }
    interaction.endDrag(nodeID: .executionStream, store: dockReloaded)
    if let err = check(abs(dockReloaded.frame(for: .executionStream).x - draggedX) < 0.0001 && interaction.liveFrames.isEmpty, "endDrag commits final frame cleanly to WorkspaceLayoutStore") { return err }

    // StartupReadinessSnapshot & Model evaluation
    let missingPermSnapshot = StartupReadinessSnapshot(screenRecordingGranted: false, accessibilityGranted: true, vmStorageMounted: true)
    if let err = check(!missingPermSnapshot.requiredPermissionsReady && missingPermSnapshot.missingRequiredCount == 1 && missingPermSnapshot.shouldAutoPresentOnLaunch(suppressWhenReady: true), "StartupReadinessSnapshot auto-presents whenever Screen Recording or Accessibility is missing") { return err }
    let unmountedVMSnapshot = StartupReadinessSnapshot(screenRecordingGranted: true, accessibilityGranted: true, vmStorageMounted: false)
    if let err = check(unmountedVMSnapshot.shouldAutoPresentOnLaunch(suppressWhenReady: true), "StartupReadinessSnapshot auto-presents when configured VM storage is unmounted") { return err }
    let readySnapshot = StartupReadinessSnapshot(screenRecordingGranted: true, accessibilityGranted: true, vmStorageMounted: true)
    if let err = check(readySnapshot.requiredPermissionsReady && !readySnapshot.shouldAutoPresentOnLaunch(suppressWhenReady: true) && readySnapshot.shouldAutoPresentOnLaunch(suppressWhenReady: false), "StartupReadinessSnapshot respects suppressWhenReady on healthy launches") { return err }
    let readinessModel = StartupReadinessModel(defaults: isolatedDefaults)
    if let err = check(readinessModel.suppressWhenReady == true, "StartupReadinessModel defaults suppressWhenReady to true") { return err }
    readinessModel.suppressWhenReady = false
    if let err = check(StartupReadinessModel(defaults: isolatedDefaults).suppressWhenReady == false, "StartupReadinessModel persists suppressWhenReady preference") { return err }

    // 3b. ProjectWorkspaceManager persistence, external-drive inspection & auto-capture
    let workspaceTempBase = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
        .appendingPathComponent("shermanst-app-ws-\(UUID().uuidString.lowercased().prefix(10))", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: workspaceTempBase) }
    let workspaceManager = ProjectWorkspaceManager(rootURL: workspaceTempBase, defaults: isolatedDefaults)
    if let err = check(workspaceManager.projects.count == 1 && workspaceManager.activeProject.slug == "inbox", "ProjectWorkspaceManager bootstraps default Inbox project") { return err }

    let customProj = workspaceManager.createProject(name: "Release Audit", description: "Checks")
    if let err = check(customProj != nil && workspaceManager.activeProject.slug == "release-audit", "ProjectWorkspaceManager creates and selects slugged project") { return err }

    let samplePNGBase64 = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]).base64EncodedString()
    let savedScreenshotRel = workspaceManager.saveScreenshotCapture(
        base64Data: samplePNGBase64,
        mimeType: "image/png",
        sourceLabel: "virtual-display",
        logicalWidth: 1920,
        logicalHeight: 1080,
        mode: .virtualDisplay
    )
    if let err = check(savedScreenshotRel != nil && !workspaceManager.screenshotEntries.isEmpty, "saveScreenshotCapture auto-persists PNG under active run screenshots/") { return err }

    let savedLogRel = workspaceManager.saveTerminalTranscript(
        command: "uname -a",
        exitCode: 0,
        stdout: "Darwin arm64",
        stderr: "",
        truncated: false,
        workingDirectory: "/private/tmp",
        mode: .virtualDisplay
    )
    if let err = check(savedLogRel != nil && !workspaceManager.terminalEntries.isEmpty, "saveTerminalTranscript auto-persists stdout/stderr under active run terminal/") { return err }

    let syntheticStep = ExecutionTimelineStep(
        id: UUID(),
        timestamp: Date(),
        operation: "gui.type",
        targetSummary: "Frontmost App",
        transportLabel: "local_stdio",
        requestArgumentsJSON: "{\"text\": \"secret-typed-input-xyz\"}",
        responseSummary: "Typed",
        errorMessage: nil,
        status: .succeeded,
        durationMs: 4.5,
        mode: .virtualDisplay,
        clickPoint: nil,
        logicalDisplaySize: CGSize(width: 1920, height: 1080)
    )
    workspaceManager.recordExecutionSteps([syntheticStep], mode: .virtualDisplay)
    if let run = workspaceManager.activeRun {
        let traceRel = "projects/\(workspaceManager.activeProject.slug)/runs/\(run.folderName)/trace.json"
        let traceText = workspaceManager.readManagedEntryData(relativePath: traceRel).flatMap { String(data: $0, encoding: .utf8) } ?? ""
        if let err = check(!traceText.contains("secret-typed-input-xyz") && traceText.contains("<redacted 22 chars>"), "recordExecutionSteps writes sanitized trace.json without typed plaintext") { return err }
    } else {
        return "FAIL: expected activeRun after auto-captured screenshot and terminal log"
    }

    let missingExternalInfo = WorkspaceRootVolumeInfo.inspect(url: URL(fileURLWithPath: "/Volumes/ShermanStMissingExternalSSD-\(UUID().uuidString.prefix(6))/Workspace"))
    if let err = check(missingExternalInfo.isExternalVolume && !missingExternalInfo.isMounted, "WorkspaceRootVolumeInfo fails closed when external volume is unmounted") { return err }

    dockReloaded.toggleNode(.projectsAndFiles)
    if let err = check(WorkspaceLayoutStore(defaults: isolatedDefaults).isNodeOpen(.projectsAndFiles), ".projectsAndFiles dock module state persists") { return err }

    // 3c. Dock-orientation-aware Virtual Display placement & Dock-edge clamping
    let sampleMainBounds = CGRect(x: 0, y: 0, width: 1920, height: 1080)
    let rightDockOrigin = VirtualDisplayManager.computeVirtualDisplayOrigin(mainBounds: sampleMainBounds, dockOrientation: "right")
    let leftDockOrigin = VirtualDisplayManager.computeVirtualDisplayOrigin(mainBounds: sampleMainBounds, dockOrientation: "left")
    let bottomDockOrigin = VirtualDisplayManager.computeVirtualDisplayOrigin(mainBounds: sampleMainBounds, dockOrientation: "bottom")
    if let err = check(rightDockOrigin == CGPoint(x: -1920, y: 0), "right Dock orientation places Virtual Display to left of main") { return err }
    if let err = check(leftDockOrigin == CGPoint(x: 1920, y: 0), "left Dock orientation places Virtual Display to right of main") { return err }
    if let err = check(bottomDockOrigin == CGPoint(x: 0, y: -1080), "bottom Dock orientation places Virtual Display above main") { return err }

    let clampRight = VirtualDisplayManager.clampLocalPoint(localX: 1919, localY: 500, bounds: sampleMainBounds, dockOrientation: "right", clampAwayFromDock: true)
    let clampLeft = VirtualDisplayManager.clampLocalPoint(localX: 0, localY: 500, bounds: sampleMainBounds, dockOrientation: "left", clampAwayFromDock: true)
    let clampBottom = VirtualDisplayManager.clampLocalPoint(localX: 500, localY: 1079, bounds: sampleMainBounds, dockOrientation: "bottom", clampAwayFromDock: true)
    if let err = check(clampRight.x <= 1917.0 && clampLeft.x >= 2.0 && clampBottom.y <= 1077.0, "clampLocalPoint avoids active Dock trigger edge across all orientations") { return err }

    // 3d. Workspace per-node opacity, collapse, lock, snap layouts & backward-compatible profile decoding
    let proLayoutWriter = WorkspaceLayoutStore(defaults: isolatedDefaults)
    proLayoutWriter.setNodeOpacity(0.55, for: .executionStream)
    proLayoutWriter.toggleNodeCollapsed(.terminal)
    proLayoutWriter.toggleNodeLocked(.screenFeed)
    proLayoutWriter.splitLeftColumnFraction = 0.30
    proLayoutWriter.splitRightColumnFraction = 0.32
    let proLayoutReader = WorkspaceLayoutStore(defaults: isolatedDefaults)
    if let err = check(
        abs(proLayoutReader.nodeOpacity(for: .executionStream) - 0.55) < 0.001 &&
        proLayoutReader.isNodeCollapsed(.terminal) &&
        proLayoutReader.isNodeLocked(.screenFeed) &&
        abs(proLayoutReader.splitLeftColumnFraction - 0.30) < 0.001 &&
        abs(proLayoutReader.splitRightColumnFraction - 0.32) < 0.001,
        "WorkspaceLayoutStore persists per-node opacity, collapse, lock & split fractions"
    ) { return err }

    proLayoutReader.applySnapLayout(.focus, in: CGSize(width: 1280, height: 800))
    if let err = check(proLayoutReader.openSpatialNodes == [.executionStream, .screenFeed], "Focus snap layout focuses Screen & Matrix cleanly") { return err }
    proLayoutReader.applySnapLayout(.debug, in: CGSize(width: 1280, height: 800))
    if let err = check(proLayoutReader.openSpatialNodes == [.executionStream, .screenFeed, .terminal, .projectsAndFiles], "Debug snap layout opens Matrix, Screen, Terminal & Projects") { return err }

    let snapEdge = SpatialNodeSnapEngine.snapMove(
        proposedFrame: SpatialNodeFrame(x: 2, y: 120, width: 400, height: 300),
        nodeID: .executionStream,
        siblingFrames: [],
        canvasBounds: CGSize(width: 1200, height: 800),
        bypassSnapping: false
    )
    let snapBypassed = SpatialNodeSnapEngine.snapMove(
        proposedFrame: SpatialNodeFrame(x: 2, y: 120, width: 400, height: 300),
        nodeID: .executionStream,
        siblingFrames: [],
        canvasBounds: CGSize(width: 1200, height: 800),
        bypassSnapping: true
    )
    if let err = check(snapEdge.zonePreview != nil && snapBypassed.zonePreview == nil, "SpatialNodeSnapEngine emits left-half preview near edge and respects Option bypass") { return err }

    // Legacy profile without extended keys decodes cleanly with safe defaults
    let legacyProfile = SavedWorkspaceLayoutProfile(
        id: "legacy.test",
        name: "Legacy",
        isBuiltIn: false,
        arrangement: .screenTopTerminalBottom,
        splitRatio: 0.72,
        isTerminalCollapsed: false,
        moduleOrder: WorkspaceModuleID.allCases,
        hiddenModules: [],
        screenFloating: false,
        terminalFloating: false,
        screenAlwaysOnTop: true,
        screenOpacity: 0.95,
        terminalAlwaysOnTop: true,
        terminalOpacity: 0.95,
        themePreset: .obsidianSpatial,
        accentPalette: .cyan
    )
    let encodedLegacy = try? JSONEncoder().encode(legacyProfile)
    let decodedLegacy = encodedLegacy.flatMap { try? JSONDecoder().decode(SavedWorkspaceLayoutProfile.self, from: $0) }
    if let err = check(decodedLegacy != nil && decodedLegacy?.spatialNodeOpacities.isEmpty == true && decodedLegacy?.collapsedNodes.isEmpty == true, "SavedWorkspaceLayoutProfile decodes cleanly with fields") { return err }

    // 3e. Project & artifact CRUD, live search filtering & autoStartNewRunPerSession toggle
    workspaceManager.renameProject(id: customProj!.id, newName: "Release Audit Renamed")
    if let err = check(workspaceManager.activeProject.name == "Release Audit Renamed", "ProjectWorkspaceManager renameProject updates display name") { return err }
    let dupProject = workspaceManager.duplicateProject(id: customProj!.id)
    if let err = check(dupProject != nil && dupProject!.name.contains("Copy"), "ProjectWorkspaceManager duplicateProject creates Copy project") { return err }

    let createdRel = workspaceManager.createTextArtifact(filename: "checklist.md", content: "initial line", targetFolder: .shared)
    if let err = check(createdRel != nil, "createTextArtifact atomically creates file in project shared/") { return err }
    let renamedRel = workspaceManager.renameManagedEntry(relativePath: createdRel!, newName: "checklist-v2.md")
    if let err = check(renamedRel?.hasSuffix("checklist-v2.md") == true, "renameManagedEntry renames shared file cleanly") { return err }
    let dupEntryRel = workspaceManager.duplicateManagedEntry(relativePath: renamedRel!)
    if let err = check(dupEntryRel?.contains("-copy") == true, "duplicateManagedEntry copies file cleanly") { return err }
    let editSaved = workspaceManager.saveEditedTextEntry(relativePath: renamedRel!, text: "updated inline line")
    let editedText = workspaceManager.readManagedEntryData(relativePath: renamedRel!).flatMap { String(data: $0, encoding: .utf8) }
    if let err = check(editSaved && editedText == "updated inline line", "saveEditedTextEntry persists inline text edits atomically") { return err }

    workspaceManager.searchQuery = "checklist-v2"
    if let err = check(workspaceManager.filteredEntries(from: workspaceManager.sharedEntries).count >= 2, "searchQuery filters managed entries live") { return err }
    workspaceManager.searchQuery = ""

    workspaceManager.autoStartNewRunPerSession = true
    let firstAutoRun = workspaceManager.startNewRun(title: "First", mode: .virtualDisplay)
    workspaceManager.saveArtifact(filename: "out.txt", data: Data("ok".utf8))
    let secondAutoRun = workspaceManager.startNewRunForNewAISessionIfConfigured(mode: .virtualDisplay, title: "Second")
    if let err = check(
        ProjectWorkspaceManager(rootURL: workspaceTempBase, defaults: isolatedDefaults).autoStartNewRunPerSession == true &&
        firstAutoRun != nil && secondAutoRun != nil && firstAutoRun?.id != secondAutoRun?.id,
        "autoStartNewRunPerSession persists and rotates non-empty runs for new sessions"
    ) { return err }

    // 3f. TaskCompletionMonitor idle-burst detector & Pro Replay Deck controls
    let t0 = Date(timeIntervalSince1970: 1_000)
    let blockedByInFlight = TaskCompletionMonitor.evaluateIdleCompletion(
        inFlightToolCalls: 1, hasPendingApprovals: false, isTerminalRunning: false,
        burstStepCount: 3, lastToolCompletedAt: t0, now: t0.addingTimeInterval(20), cooldownSeconds: 8, alreadyNotifiedForBurst: false
    )
    let blockedByApproval = TaskCompletionMonitor.evaluateIdleCompletion(
        inFlightToolCalls: 0, hasPendingApprovals: true, isTerminalRunning: false,
        burstStepCount: 3, lastToolCompletedAt: t0, now: t0.addingTimeInterval(20), cooldownSeconds: 8, alreadyNotifiedForBurst: false
    )
    let blockedByTerminal = TaskCompletionMonitor.evaluateIdleCompletion(
        inFlightToolCalls: 0, hasPendingApprovals: false, isTerminalRunning: true,
        burstStepCount: 3, lastToolCompletedAt: t0, now: t0.addingTimeInterval(20), cooldownSeconds: 8, alreadyNotifiedForBurst: false
    )
    let blockedBeforeCooldown = TaskCompletionMonitor.evaluateIdleCompletion(
        inFlightToolCalls: 0, hasPendingApprovals: false, isTerminalRunning: false,
        burstStepCount: 3, lastToolCompletedAt: t0, now: t0.addingTimeInterval(4), cooldownSeconds: 8, alreadyNotifiedForBurst: false
    )
    let readyAfterCooldown = TaskCompletionMonitor.evaluateIdleCompletion(
        inFlightToolCalls: 0, hasPendingApprovals: false, isTerminalRunning: false,
        burstStepCount: 3, lastToolCompletedAt: t0, now: t0.addingTimeInterval(8.1), cooldownSeconds: 8, alreadyNotifiedForBurst: false
    )
    let blockedAfterDuplicate = TaskCompletionMonitor.evaluateIdleCompletion(
        inFlightToolCalls: 0, hasPendingApprovals: false, isTerminalRunning: false,
        burstStepCount: 3, lastToolCompletedAt: t0, now: t0.addingTimeInterval(15), cooldownSeconds: 8, alreadyNotifiedForBurst: true
    )
    if let err = check(
        !blockedByInFlight && !blockedByApproval && !blockedByTerminal && !blockedBeforeCooldown && readyAfterCooldown && !blockedAfterDuplicate,
        "TaskCompletionMonitor idle-burst detector honors in-flight, approval, terminal, cooldown, and deduplication guards"
    ) { return err }

    let rotateWhenNoActiveRun = TaskCompletionMonitor.shouldAutoRotateRunForNewBurst(
        hasActiveRun: false, lastToolCompletedAt: t0, now: t0.addingTimeInterval(12)
    )
    let noRotateDuringShortThinkPause = TaskCompletionMonitor.shouldAutoRotateRunForNewBurst(
        hasActiveRun: true, lastToolCompletedAt: t0, now: t0.addingTimeInterval(25)
    )
    let rotateAfterLongSessionIdleGap = TaskCompletionMonitor.shouldAutoRotateRunForNewBurst(
        hasActiveRun: true, lastToolCompletedAt: t0, now: t0.addingTimeInterval(TaskCompletionMonitor.sessionRotationIdleGapSeconds + 1)
    )
    if let err = check(
        rotateWhenNoActiveRun && !noRotateDuringShortThinkPause && rotateAfterLongSessionIdleGap,
        "TaskCompletionMonitor does not split active runs on short LLM think pauses and rotates after 5-minute idle gap or completion"
    ) { return err }

    let replayModel = LiveScreenPreviewModel()
    let replayImg = NSImage(size: NSSize(width: 64, height: 64))
    replayModel.recordCapturedImage(replayImg, sourceLabel: "VIRTUAL DISPLAY", logicalWidth: 1920, logicalHeight: 1080, savedRelativePath: "screenshots/001.png")
    replayModel.recordCapturedImage(replayImg, sourceLabel: "VIRTUAL DISPLAY", logicalWidth: 1920, logicalHeight: 1080, savedRelativePath: "screenshots/002.png")
    replayModel.stepForward()
    replayModel.stepForward()
    if let err = check(replayModel.selectedFlightFrameIndex == 1 && replayModel.displayedFlightFrame?.savedRelativePath == "screenshots/002.png", "LiveScreenPreviewModel Pro Replay Deck steps frames and tracks savedRelativePath") { return err }
    replayModel.returnToLive()
    if let err = check(replayModel.selectedFlightFrameIndex == nil && !replayModel.isPlayingReplay, "LiveScreenPreviewModel returnToLive exits replay cleanly") { return err }

    // 3g. Context-Aware Mini HUD state priority, Standby Auto-Hide, Hover-Hold & Carbon Hotkey Policy
    let hudNow = Date(timeIntervalSince1970: 10_000)
    let approvalID = UUID().uuidString.lowercased()
    let blockedStep = ExecutionTimelineStep(
        id: UUID(), timestamp: hudNow.addingTimeInterval(-1.0), operation: "terminal.run", targetSummary: "rm -rf /",
        transportLabel: "local", requestArgumentsJSON: nil, responseSummary: nil, errorMessage: "Blocked deletion",
        status: .blocked, durationMs: 1.0, mode: .hostMac, clickPoint: nil, logicalDisplaySize: nil
    )
    let guiSnap = SupervisedGUISessionSnapshot(
        sessionID: "g1", startedAt: hudNow.addingTimeInterval(-30), expiresAt: hudNow.addingTimeInterval(270),
        isPaused: false, actionCount: 2, actionBudget: 15
    )
    let termSnap = SupervisedTerminalSessionSnapshot(
        sessionID: "t1", startedAt: hudNow.addingTimeInterval(-10), expiresAt: hudNow.addingTimeInterval(290),
        isPaused: false, commandCount: 1, commandBudget: 10
    )
    let fileStep = ExecutionTimelineStep(
        id: UUID(), timestamp: hudNow.addingTimeInterval(-1.5), operation: "file.write", targetSummary: "report.md",
        transportLabel: "local", requestArgumentsJSON: nil, responseSummary: "Written", errorMessage: nil,
        status: .succeeded, durationMs: 2.0, mode: .virtualDisplay, clickPoint: nil, logicalDisplaySize: nil
    )
    let completionEvent = TaskCompletionEvent(
        projectName: "Inbox", runTitle: "Run 1", stepCount: 4, durationSeconds: 3.2, completedAt: hudNow.addingTimeInterval(-2)
    )

    func resolveHUD(
        pending: [String] = [],
        step: ExecutionTimelineStep? = nil,
        localPath: String? = nil,
        dismissedAlert: UUID? = nil,
        takeover: Bool = false,
        gui: SupervisedGUISessionSnapshot? = nil,
        termRunning: Bool = false,
        termRecent: Bool = false,
        termFinishedAt: Date? = nil,
        termSess: SupervisedTerminalSessionSnapshot? = nil,
        banner: TaskCompletionEvent? = nil,
        pulse: Bool = false,
        completionVisible: Bool = false,
        evalNow: Date = hudNow
    ) -> MiniHUDContextState {
        MiniHUDContextState.resolve(
            pendingChallengeIDs: pending,
            newestStep: step,
            resolvedFileOrAppLocalPath: localPath,
            dismissedAlertStepID: dismissedAlert,
            isHumanTakeoverActive: takeover,
            mode: .virtualDisplay,
            activeGUISession: gui,
            guiRemainingTimeText: "04:30",
            lastGUIActionSummary: "gui.click (200, 300)",
            liveTerminalIsRunning: termRunning,
            liveTerminalCommand: "swift build",
            liveTerminalWorkingDir: "/tmp/proj",
            liveTerminalHasRecentOutput: termRecent,
            liveTerminalElapsedSeconds: 1.4,
            liveTerminalExitCode: termRunning ? nil : 0,
            liveTerminalFinishedAt: termFinishedAt,
            activeTerminalSession: termSess,
            terminalRemainingTimeText: "04:50",
            activeCompletionBanner: banner,
            miniHUDCompletionPulseActive: pulse,
            completionVisibleWithinWindow: completionVisible,
            localMCPListening: true,
            tunnelConnected: false,
            killSwitchSymbol: "⌃⌥K",
            now: evalNow
        )
    }

    let state1 = resolveHUD(
        pending: [approvalID], step: blockedStep, takeover: true, gui: guiSnap,
        termRunning: true, termSess: termSnap, banner: completionEvent, pulse: true, completionVisible: true
    )
    let state2 = resolveHUD(
        step: blockedStep, takeover: true, gui: guiSnap, termRunning: true,
        termSess: termSnap, banner: completionEvent, pulse: true, completionVisible: true
    )
    let state2Dismissed = resolveHUD(step: blockedStep, dismissedAlert: blockedStep.id, takeover: true)
    let state2Expired = resolveHUD(step: blockedStep, evalNow: hudNow.addingTimeInterval(6.0))
    let state3 = resolveHUD(takeover: true, gui: guiSnap, termRunning: true, banner: completionEvent, completionVisible: true)
    let state4 = resolveHUD(gui: guiSnap, termRunning: true, banner: completionEvent, completionVisible: true)
    let state5 = resolveHUD(termRunning: true, termSess: termSnap, banner: completionEvent, completionVisible: true)
    let state5RecentTail = resolveHUD(
        step: fileStep, termRunning: false, termRecent: true,
        termFinishedAt: hudNow.addingTimeInterval(-3.0), termSess: termSnap
    )
    let state6 = resolveHUD(step: fileStep, localPath: "/tmp/proj/report.md", banner: completionEvent, completionVisible: true)
    let state6Expired = resolveHUD(step: fileStep, banner: completionEvent, completionVisible: true, evalNow: hudNow.addingTimeInterval(3.5))
    let state7 = resolveHUD(banner: completionEvent, pulse: true, completionVisible: true)
    let state8 = resolveHUD()

    if let err = check({
        guard case .pendingApproval(let count, let firstID) = state1,
              count == 1,
              firstID == approvalID else { return false }
        return true
    }(), "MiniHUDContextState prioritizes pendingApproval over all other states") { return err }
    if let err = check({
        guard case .securityAlert(let alertID, let op, _, let paused) = state2,
              alertID == blockedStep.id,
              op == "terminal.run",
              !paused else { return false }
        return true
    }(), "MiniHUDContextState prioritizes securityAlert over takeover, GUI, terminal, and completion") { return err }
    if let err = check({
        guard case .humanTakeover = state2Dismissed, case .standby = state2Expired else { return false }
        return true
    }(), "MiniHUDContextState clears securityAlert when dismissed or after 6s expiry") { return err }
    if let err = check({
        guard case .humanTakeover = state3, case .activeGUI = state4, case .activeTerminal = state5, case .activeTerminal = state5RecentTail else { return false }
        return true
    }(), "MiniHUDContextState enforces takeover > activeGUI > activeTerminal (live + 6s tail) priority") { return err }
    if let err = check({
        guard case .activeFileOrApp(_, let fileOp, let fileVerb, _, let fileLocalPath, let fileRunning) = state6,
              fileOp == "file.write",
              fileVerb == "Writing",
              fileLocalPath == "/tmp/proj/report.md",
              !fileRunning,
              case .taskCompleted = state6Expired,
              case .taskCompleted(let evt) = state7, evt == completionEvent,
              case .standby = state8 else { return false }
        return true
    }(), "MiniHUDContextState resolves activeFileOrApp (with 4s window), taskCompleted, and standby in priority order") { return err }

    // Standby auto-hide vs manual summon & hover hold
    if let err = check(
        MiniHUDContextState.shouldAutoHideOnStandby(state: state8, autoHideWhenIdle: true, isManuallySummonedInStandby: false, isHovered: false, isVisible: true) &&
        !MiniHUDContextState.shouldAutoHideOnStandby(state: state8, autoHideWhenIdle: true, isManuallySummonedInStandby: false, isHovered: true, isVisible: true) &&
        !MiniHUDContextState.shouldAutoHideOnStandby(state: state8, autoHideWhenIdle: true, isManuallySummonedInStandby: true, isHovered: false, isVisible: true) &&
        !MiniHUDContextState.shouldAutoHideOnStandby(state: state8, autoHideWhenIdle: false, isManuallySummonedInStandby: false, isHovered: false, isVisible: true) &&
        !MiniHUDContextState.shouldAutoHideOnStandby(state: state4, autoHideWhenIdle: true, isManuallySummonedInStandby: false, isHovered: false, isVisible: true),
        "MiniHUD standby auto-hide honors hover-to-hold, manual hotkey summon pin, and active state suppression"
    ) { return err }

    // MiniHUDHotkeyShortcut Carbon mappings, policy persistence & kill-switch conflict detection
    let miniPolicyWriter = SupervisedGUIPolicyStore(defaults: isolatedDefaults)
    if let err = check(
        miniPolicyWriter.miniHUDHotkeyShortcut == .controlOptionM &&
        miniPolicyWriter.miniHUDAutoHideWhenIdle == true &&
        miniPolicyWriter.miniHUDAutoShowOnActivity == true,
        "SupervisedGUIPolicyStore Mini HUD hotkey & auto-hide/show defaults match expected defaults"
    ) { return err }
    if let err = check(
        MiniHUDHotkeyShortcut.controlOptionM.carbonKeyCode == UInt32(kVK_ANSI_M) &&
        MiniHUDHotkeyShortcut.controlOptionM.carbonModifiers == UInt32(controlKey | optionKey) &&
        MiniHUDHotkeyShortcut.optionSpace.carbonKeyCode == UInt32(kVK_Space) &&
        MiniHUDHotkeyShortcut.optionSpace.carbonModifiers == UInt32(optionKey) &&
        MiniHUDHotkeyShortcut.disabled.carbonKeyCode == nil &&
        MiniHUDHotkeyShortcut.disabled.carbonModifiers == nil,
        "MiniHUDHotkeyShortcut Carbon keyCodes and modifier masks map accurately"
    ) { return err }
    if let err = check(
        MiniHUDHotkeyShortcut.optionSpace.conflicts(with: .optionSpace) &&
        !MiniHUDHotkeyShortcut.controlOptionM.conflicts(with: .controlOptionK) &&
        !MiniHUDHotkeyShortcut.disabled.conflicts(with: .optionSpace),
        "MiniHUDHotkeyShortcut detects kill-switch conflicts accurately"
    ) { return err }

    miniPolicyWriter.miniHUDHotkeyShortcut = .commandShiftM
    miniPolicyWriter.miniHUDAutoHideWhenIdle = false
    miniPolicyWriter.miniHUDAutoShowOnActivity = false
    let miniPolicyReader = SupervisedGUIPolicyStore(defaults: isolatedDefaults)
    if let err = check(
        miniPolicyReader.miniHUDHotkeyShortcut == .commandShiftM &&
        miniPolicyReader.miniHUDAutoHideWhenIdle == false &&
        miniPolicyReader.miniHUDAutoShowOnActivity == false,
        "SupervisedGUIPolicyStore persists Mini HUD hotkey & visibility preferences"
    ) { return err }

    let hudControllerAuthority = CanonicalCommitAuthority()
    let hudApprovalModel = LocalApprovalCenterModel(
        coordinator: LocalApprovalCoordinator(ledger: OneUseApprovalLedger(authority: hudControllerAuthority))
    )
    let hudDispatcher = CanonicalToolDispatcher(
        authority: hudControllerAuthority,
        mountedVolumeService: nil,
        approvalCenterModel: hudApprovalModel,
        activityLog: testLog
    )
    let hudConnMgr = ControlPlaneConnectionManager(
        authority: hudControllerAuthority,
        dispatcher: hudDispatcher,
        activityLog: testLog
    )
    let cleanHUD = SupervisionHUDController(authority: hudControllerAuthority, activityLog: testLog)
    let cleanTelemetry = ExecutionTelemetryModel(startSampling: false)
    let miniController = MiniSupervisionHUDController(
        defaults: isolatedDefaults,
        policyStore: miniPolicyReader,
        screenPreviewModel: replayModel,
        virtualDisplayManager: vdm,
        hudController: cleanHUD,
        telemetryModel: cleanTelemetry,
        liveTerminalModel: LiveTerminalSessionModel(),
        projectWorkspaceManager: workspaceManager,
        connectionManager: hudConnMgr,
        activityLog: testLog,
        taskCompletionMonitor: TaskCompletionMonitor(defaults: isolatedDefaults),
        approvalCenterModel: hudApprovalModel,
        onToggleTakeover: {},
        onExpandMainWindow: {}
    )
    if let err = check(miniController.contextState.isStandby && !miniController.isVisible, "MiniSupervisionHUDController starts hidden in standby") { return err }
    miniController.toggleFromHotkey()
    if let err = check(miniController.isVisible && miniController.contextState.isStandby, "toggleFromHotkey shows Mini HUD in standby pin mode") { return err }
    miniController.toggleFromHotkey()
    if let err = check(!miniController.isVisible, "second toggleFromHotkey hides Mini HUD cleanly") { return err }
    miniController.hide()

    // 3h. ObsidianDesktopStore lifecycle, presets, multi-instance Run Review & isolation, Spotlight, PromptTestBench
    let desktopStore = ObsidianDesktopStore(defaults: isolatedDefaults)
    desktopStore.desktopBounds = CGSize(width: 1280, height: 760)
    let initialCount = desktopStore.windows.count
    let approvalsWin = desktopStore.openOrFocusApp(.approvals)
    if let err = check(
        desktopStore.windows.count == initialCount + 1 &&
        desktopStore.focusedWindowID == approvalsWin.id &&
        desktopStore.isAppOpen(.approvals),
        "ObsidianDesktopStore openOrFocusApp spawns singleton window and focuses it"
    ) { return err }

    desktopStore.minimizeWindow(id: approvalsWin.id)
    let minimizedFocusChanged = desktopStore.windows.first(where: { $0.id == approvalsWin.id })?.isMinimized == true &&
        desktopStore.focusedWindowID != approvalsWin.id
    desktopStore.restoreWindow(id: approvalsWin.id)
    let restoredCleanly = desktopStore.windows.first(where: { $0.id == approvalsWin.id })?.isMinimized == false &&
        desktopStore.focusedWindowID == approvalsWin.id
    if let err = check(minimizedFocusChanged && restoredCleanly, "ObsidianDesktopStore minimizeWindow & restoreWindow update visibility and focus") { return err }

    let preZoomFrame = desktopStore.windows.first(where: { $0.id == approvalsWin.id })!.frame
    desktopStore.toggleZoomWindow(id: approvalsWin.id, desktopBounds: CGSize(width: 1280, height: 760))
    let zoomedWin = desktopStore.windows.first(where: { $0.id == approvalsWin.id })!
    let didZoom = zoomedWin.isZoomed && zoomedWin.frame.width > preZoomFrame.width && zoomedWin.savedNormalFrame == preZoomFrame
    desktopStore.toggleZoomWindow(id: approvalsWin.id, desktopBounds: CGSize(width: 1280, height: 760))
    let unzoomedWin = desktopStore.windows.first(where: { $0.id == approvalsWin.id })!
    if let err = check(didZoom && !unzoomedWin.isZoomed && unzoomedWin.savedNormalFrame == nil, "ObsidianDesktopStore toggleZoomWindow zooms and restores cleanly") { return err }

    let termWin = desktopStore.openOrFocusApp(.structuredTerminal)
    desktopStore.tileWindow(id: approvalsWin.id, edge: .left, desktopBounds: CGSize(width: 1280, height: 760))
    desktopStore.tileWindow(id: termWin.id, edge: .right, desktopBounds: CGSize(width: 1280, height: 760))
    let leftTile = desktopStore.windows.first(where: { $0.id == approvalsWin.id })!.frame
    let rightTile = desktopStore.windows.first(where: { $0.id == termWin.id })!.frame
    if let err = check(
        leftTile.x < rightTile.x && (leftTile.x + leftTile.width) <= rightTile.x,
        "ObsidianDesktopStore tileWindow splits left and right cleanly without overlap"
    ) { return err }

    // Multi-instance Run Replay, Run Inspector & Artifact Preview deduplication + live feed isolation
    let liveFramesCountBefore = replayModel.flightFrames.count
    let liveStepsCountBefore = cleanTelemetry.steps.count
    let activeProj = workspaceManager.activeProject
    desktopStore.openRunReviewPair(project: activeProj, run: firstAutoRun!)
    desktopStore.openRunReviewPair(project: activeProj, run: firstAutoRun!) // deduplicate same run
    let replayWinsForRun1 = desktopStore.windows.filter { $0.appKind == .runReplay }
    let inspectorWinsForRun1 = desktopStore.windows.filter { $0.appKind == .runInspector }
    desktopStore.openRunReviewPair(project: activeProj, run: secondAutoRun!)
    let replayWinsBothRuns = desktopStore.windows.filter { $0.appKind == .runReplay }
    let inspectorWinsBothRuns = desktopStore.windows.filter { $0.appKind == .runInspector }
    if let err = check(
        replayWinsForRun1.count == 1 &&
        inspectorWinsForRun1.count == 1 &&
        replayWinsBothRuns.count == 2 &&
        inspectorWinsBothRuns.count == 2,
        "ObsidianDesktopStore deduplicates identical run windows while allowing multi-instance review side-by-side"
    ) { return err }

    let isoReplayModel = RunReplaySessionModel()
    let isoInspectorModel = RunInspectorSessionModel()
    let ref1 = DesktopRunReference(
        projectID: activeProj.id, projectSlug: activeProj.slug, projectName: activeProj.name,
        runID: firstAutoRun!.id, runFolderName: firstAutoRun!.folderName, runTitle: firstAutoRun!.title
    )
    isoReplayModel.load(runRef: ref1, using: workspaceManager)
    isoInspectorModel.load(runRef: ref1, using: workspaceManager)
    if let err = check(
        replayModel.flightFrames.count == liveFramesCountBefore &&
        cleanTelemetry.steps.count == liveStepsCountBefore &&
        cleanTelemetry.inspectedRunTitle == nil,
        "RunReplaySessionModel & RunInspectorSessionModel load saved runs without mutating live feeds"
    ) { return err }

    _ = desktopStore.openArtifactPreview(relativePath: renamedRel!, title: "checklist-v2.md")
    _ = desktopStore.openArtifactPreview(relativePath: renamedRel!, title: "checklist-v2.md")
    _ = desktopStore.openArtifactPreview(relativePath: dupEntryRel!, title: "copy")
    if let err = check(
        desktopStore.windows.filter { $0.appKind == .artifactPreview }.count == 2,
        "ObsidianDesktopStore deduplicates Artifact Preview by relativePath and allows multiple files"
    ) { return err }

    // Presets & Custom Layout Persistence
    desktopStore.applyPreset(.coding, desktopBounds: CGSize(width: 1280, height: 760))
    let codingKinds = Set(desktopStore.windows.map(\.appKind))
    desktopStore.applyPreset(.securityAudit, desktopBounds: CGSize(width: 1280, height: 760))
    let auditKinds = Set(desktopStore.windows.map(\.appKind))
    desktopStore.applyPreset(.runReview, desktopBounds: CGSize(width: 1280, height: 760))
    let reviewKinds = Set(desktopStore.windows.map(\.appKind))
    let savedCustomDesktop = desktopStore.saveCustomLayout(name: "Audit Custom")
    if let err = check(
        codingKinds == [.executionMatrix, .structuredTerminal, .projectsAndFiles] &&
        auditKinds == [.securityMonitor, .approvals, .activityLog, .accessControl] &&
        reviewKinds == [.projectsAndFiles, .runReplay, .runInspector] &&
        savedCustomDesktop != nil &&
        ObsidianDesktopStore(defaults: isolatedDefaults).customLayouts.count == 1,
        "ObsidianDesktopStore presets and custom layouts apply and persist across reloads"
    ) { return err }

    // ShermanSpotlightSearchEngine filtering & ranking
    let spotlightSecurity = ShermanSpotlightSearchEngine.search(
        query: "Security Monitor",
        projectRuns: workspaceManager.allProjectRuns(),
        recentEntries: workspaceManager.sharedEntries
    )
    let spotlightArtifact = ShermanSpotlightSearchEngine.search(
        query: "checklist-v2",
        projectRuns: workspaceManager.allProjectRuns(),
        recentEntries: workspaceManager.sharedEntries
    )
    if let err = check(
        spotlightSecurity.first?.payload == .app(.securityMonitor) &&
        spotlightArtifact.contains(where: {
            if case .artifact(let rel, _) = $0.payload { return rel == renamedRel! }
            return false
        }),
        "ShermanSpotlightSearchEngine ranks Sherman Apps and finds managed artifacts accurately"
    ) { return err }

    // PromptTestBenchStore seeds, CRUD, status tagging, run linking & persistence
    let bench = PromptTestBenchStore(defaults: isolatedDefaults)
    let seedCount = bench.items.count
    let addedPrompt = bench.addPrompt(title: "Desktop Smoke Check", category: "Desktop", promptText: "Run pwd and capture screen")
    if let err = check(seedCount >= 4 && addedPrompt != nil, "PromptTestBenchStore pre-seeds prompts and adds custom prompt") { return err }
    bench.updatePrompt(id: addedPrompt!.id, title: "Desktop Smoke Check v2", category: "OS", promptText: "Run sw_vers")
    bench.setStatus(id: addedPrompt!.id, status: .passed)
    bench.linkRun(id: addedPrompt!.id, project: activeProj, run: firstAutoRun!)
    let benchReloaded = PromptTestBenchStore(defaults: isolatedDefaults)
    let reloadedItem = benchReloaded.items.first(where: { $0.id == addedPrompt!.id })
    if let err = check(
        reloadedItem?.title == "Desktop Smoke Check v2" &&
        reloadedItem?.status == .passed &&
        reloadedItem?.linkedRunID == firstAutoRun!.id,
        "PromptTestBenchStore edits, pass/fail status, and linked run persist across reloads"
    ) { return err }
    benchReloaded.deletePrompt(id: addedPrompt!.id)
    if let err = check(benchReloaded.items.count == seedCount, "PromptTestBenchStore deletePrompt removes custom prompt cleanly") { return err }

    // 4. End-to-end GuestAgent socketpair test binary execution when co-located
    let guestBinaryURL = AgentVMManager.locateHostGuestAgentBinary()
    if let guestBinaryURL {
        let proc = Process()
        proc.executableURL = guestBinaryURL
        proc.arguments = ["--self-test"]
        let outPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            proc.waitUntilExit()
            let output = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            if let err = check(proc.terminationStatus == 0 && output.contains("PASS:"), "co-located ShermanStGuestAgent --self-test passes") { return err }
        } catch {
            return "FAIL: unable to launch co-located ShermanStGuestAgent: \(error.localizedDescription)"
        }
    }

    // checks: persistent window memory, shade/lock/opacity, editable layouts, Atmosphere backdrop, 7 Settings categories
    let f21Defaults = UserDefaults(suiteName: "shermanst.feature021.checks.\(UUID().uuidString)")!
    let f21Desktop = ObsidianDesktopStore(defaults: f21Defaults)
    f21Desktop.desktopBounds = CGSize(width: 1280, height: 760)
    let f21Term = f21Desktop.openOrFocusApp(.structuredTerminal)
    let customFrame = SpatialNodeFrame(x: 112, y: 140, width: 520, height: 240)
    f21Desktop.commitFrame(customFrame, for: f21Term.id)
    f21Desktop.setWindowOpacity(0.10, for: f21Term.id) // should clamp to 0.35
    f21Desktop.toggleShadeWindow(id: f21Term.id)
    f21Desktop.toggleLockWindow(id: f21Term.id)
    let termAfterFlags = f21Desktop.windows.first(where: { $0.id == f21Term.id })
    f21Desktop.commitFrame(SpatialNodeFrame(x: 10, y: 10, width: 400, height: 200), for: f21Term.id) // ignored while locked
    let lockedFrameStillIntact = f21Desktop.windows.first(where: { $0.id == f21Term.id })?.frame == DesktopSnapEngine.clampedFrame(customFrame, for: .structuredTerminal, in: CGSize(width: 1280, height: 760))
    if let err = check(
        termAfterFlags?.opacity == 0.35 &&
        termAfterFlags?.isShaded == true &&
        termAfterFlags?.isLocked == true &&
        lockedFrameStillIntact,
        "ObsidianDesktopWindow opacity clamping, shade, and lock enforcement work cleanly"
    ) { return err }

    f21Desktop.toggleLockWindow(id: f21Term.id)
    f21Desktop.closeWindow(id: f21Term.id)
    let f21Reloaded = ObsidianDesktopStore(defaults: f21Defaults)
    f21Reloaded.desktopBounds = CGSize(width: 1280, height: 760)
    let reopenedTerm = f21Reloaded.openOrFocusApp(.structuredTerminal)
    if let err = check(
        reopenedTerm.opacity == 0.35 &&
        abs(reopenedTerm.frame.x - customFrame.x) < 1.0 &&
        abs(reopenedTerm.frame.width - customFrame.width) < 1.0,
        "ObsidianDesktopStore remembers singleton frame & opacity across close and reload"
    ) { return err }
    f21Reloaded.clearRememberedWindowPositions()
    if let err = check(
        f21Reloaded.rememberedFrames.isEmpty && f21Reloaded.rememberedOpacities.isEmpty,
        "clearRememberedWindowPositions resets saved frame & opacity memory"
    ) { return err }

    // Editable custom layouts + preset cloning
    let clonedPreset = f21Reloaded.clonePresetAsCustomLayout(.coding, named: "Coding Edited")
    f21Reloaded.renameCustomLayout(id: clonedPreset.id, newName: "Coding Pro")
    let hadAtmosphereInitially = clonedPreset.windows.contains(where: { $0.appKind == .atmosphere })
    f21Reloaded.toggleApp(.atmosphere, inCustomLayout: clonedPreset.id)
    let dupCustom = f21Reloaded.duplicateCustomLayout(id: clonedPreset.id)
    let f21LayoutsReloaded = ObsidianDesktopStore(defaults: f21Defaults)
    let editedLayout = f21LayoutsReloaded.customLayouts.first(where: { $0.id == clonedPreset.id })
    if let err = check(
        !hadAtmosphereInitially &&
        editedLayout?.name == "Coding Pro" &&
        editedLayout?.windows.contains(where: { $0.appKind == .atmosphere }) == true &&
        dupCustom != nil &&
        f21LayoutsReloaded.customLayouts.count == 2,
        "Editable Obsidian desktop layouts support preset cloning, rename, app toggling, duplication & persistence"
    ) { return err }

    // DesktopWindowInteractionModel + BackdropStudioStore + 7 Settings categories + 60 telemetry samples
    let winInteraction = DesktopWindowInteractionModel()
    let previewZone = DesktopTileZone(kind: .left, frame: DesktopSnapEngine.tiledFrame(edge: .left, in: CGSize(width: 1280, height: 760)))
    winInteraction.beginOrUpdate(windowID: reopenedTerm.id, frame: customFrame, dropZone: previewZone)
    let interactionActive = winInteraction.activeDragWindowID == reopenedTerm.id && winInteraction.liveDropZonePreview == previewZone
    winInteraction.clear()

    let backdropStore = BackdropStudioStore(defaults: f21Defaults)
    backdropStore.config.colorPreset = .emeraldTerminal
    backdropStore.config.glyphPreset = .custom
    backdropStore.config.customGlyphRamp = " .:+*#"
    backdropStore.config.restingOpacity = 0.90 // should clamp to 0.25
    backdropStore.recordPointerMove(at: CGPoint(x: 200, y: 200), now: 100.0)
    backdropStore.emitShockwave(at: CGPoint(x: 240, y: 240), now: 100.0)
    let backdropReloaded = BackdropStudioStore(defaults: f21Defaults)
    backdropStore.pruneExpired(now: 110.0)
    if let err = check(
        interactionActive &&
        winInteraction.activeDragWindowID == nil &&
        backdropReloaded.config.colorPreset == .emeraldTerminal &&
        backdropReloaded.config.restingOpacity == 0.25 &&
        backdropReloaded.config.effectiveGlyphRamp == " .:+*#" &&
        backdropStore.trailSamples.isEmpty &&
        backdropStore.shockwaves.isEmpty &&
        ShermanAppKind.pinnedDockApps.contains(.atmosphere) &&
        ShermanAppKind.pinnedDockApps.contains(.assistant) &&
        SettingsSection.allCases.count == 10 &&
        SettingsSection.allCases.contains(.assistantSettings) &&
        SettingsSection.allCases.contains(.updates) &&
        SettingsSection.allCases.contains(.backupAndTransfer) &&
        ExecutionTelemetryModel.maximumMetricSamples == 60,
        "interaction model, BackdropStudioStore, Atmosphere & Assistant dock items, 10 Settings categories & 60 telemetry samples verified"
    ) { return err }

    // checks: Dock hover vector magnification metrics + aligned Sherman Default preset
    let dockHover0 = DockMagnificationMetrics.forDistance(0)
    let dockHover1 = DockMagnificationMetrics.forDistance(1)
    let dockHover2 = DockMagnificationMetrics.forDistance(2)
    let dockIdle = DockMagnificationMetrics.forDistance(nil)
    if let err = check(
        dockHover0.boxSize == 48 && dockHover0.symbolSize == 21 && dockHover0.liftY == -6 && dockHover0.zIndex == 30 && dockHover0.isHovered &&
        dockHover1.boxSize == 42 && dockHover1.symbolSize == 18.5 && dockHover1.liftY == -2 && dockHover1.zIndex == 5 && !dockHover1.isHovered &&
        dockHover2.boxSize == 38 && dockHover2 == dockIdle && dockIdle.zIndex == 1,
        "DockMagnificationMetrics provides crisp vector sizing and z-order hierarchy"
    ) { return err }

    let f22Defaults = UserDefaults(suiteName: "shermanst.feature022.checks.\(UUID().uuidString)")!
    let f22Desktop = ObsidianDesktopStore(defaults: f22Defaults)
    let defaultKinds = Set(f22Desktop.windows.map(\.appKind))
    if let err = check(
        ObsidianDesktopLayoutPreset.allCases.first == .shermanDefault &&
        f22Desktop.activePresetID == ObsidianDesktopLayoutPreset.shermanDefault.rawValue &&
        defaultKinds == [.executionMatrix, .liveScreenFeed, .structuredTerminal, .projectsAndFiles],
        "ObsidianDesktopStore defaults to aligned Sherman Default preset with user's 4 workspace apps"
    ) { return err }

    for bounds in [CGSize(width: 1260, height: 740), CGSize(width: 1844, height: 800)] {
        let aligned = ObsidianDesktopStore.buildPresetWindows(.shermanDefault, in: bounds)
        let exec = aligned.first(where: { $0.appKind == .executionMatrix })!
        let screen = aligned.first(where: { $0.appKind == .liveScreenFeed })!
        let term = aligned.first(where: { $0.appKind == .structuredTerminal })!
        let proj = aligned.first(where: { $0.appKind == .projectsAndFiles })!

        let execMaxX = exec.frame.x + exec.frame.width
        let screenMaxX = screen.frame.x + screen.frame.width
        let projMaxX = proj.frame.x + proj.frame.width
        let execMaxY = exec.frame.y + exec.frame.height
        let screenMaxY = screen.frame.y + screen.frame.height
        let termMaxY = term.frame.y + term.frame.height
        let projMaxY = proj.frame.y + proj.frame.height

        let alignedOK = abs(exec.frame.y - 12.0) < 0.01 &&
            abs(screen.frame.y - 12.0) < 0.01 &&
            abs(proj.frame.y - 12.0) < 0.01 &&
            abs(execMaxY - termMaxY) < 0.01 &&
            abs(projMaxY - termMaxY) < 0.01 &&
            abs(screen.frame.x - execMaxX - 12.0) < 0.01 &&
            abs(proj.frame.x - screenMaxX - 12.0) < 0.01 &&
            abs((bounds.width - projMaxX) - 12.0) < 0.01 &&
            abs(term.frame.x - screen.frame.x) < 0.01 &&
            abs(term.frame.width - screen.frame.width) < 0.01 &&
            abs(term.frame.y - screenMaxY - 12.0) < 0.01 &&
            screen.opacity == 1.0 &&
            exec.opacity == 0.96 &&
            screen.zIndex > proj.zIndex &&
            proj.zIndex > term.zIndex &&
            term.zIndex > exec.zIndex

        if let err = check(alignedOK, "Sherman Default preset aligns all 4 windows with uniform 12pt gutters at \(Int(bounds.width))x\(Int(bounds.height))") {
            return err
        }
    }

    // checks: MenuBarConnectionDisplayState resolution across all 6 transport combinations + GUI duration parity
    let bothConn = MenuBarConnectionDisplayState.resolve(isLocalMCPListening: true, tunnelState: .connected(tunnelID: "tunnel_1"))
    let tunnelOnlyConn = MenuBarConnectionDisplayState.resolve(isLocalMCPListening: false, tunnelState: .connected(tunnelID: "tunnel_1"))
    let mcpOnlyConn = MenuBarConnectionDisplayState.resolve(isLocalMCPListening: true, tunnelState: .disconnected)
    let connectingConn = MenuBarConnectionDisplayState.resolve(isLocalMCPListening: false, tunnelState: .connecting)
    let errorConn = MenuBarConnectionDisplayState.resolve(isLocalMCPListening: false, tunnelState: .error("bad token"))
    let offlineConn = MenuBarConnectionDisplayState.resolve(isLocalMCPListening: false, tunnelState: .disconnected)
    let pausedOfflineConn = MenuBarConnectionDisplayState.resolve(isLocalMCPListening: false, tunnelState: .paused)
    if let err = check(
        bothConn == MenuBarConnectionDisplayState(label: "MCP · Tunnel", isActiveOrAttention: true, tintHexKey: "emerald") &&
        tunnelOnlyConn == MenuBarConnectionDisplayState(label: "Tunnel", isActiveOrAttention: true, tintHexKey: "emerald") &&
        mcpOnlyConn == MenuBarConnectionDisplayState(label: "MCP", isActiveOrAttention: true, tintHexKey: "emerald") &&
        connectingConn == MenuBarConnectionDisplayState(label: "Connecting", isActiveOrAttention: true, tintHexKey: "amber") &&
        errorConn == MenuBarConnectionDisplayState(label: "Error", isActiveOrAttention: true, tintHexKey: "crimson") &&
        offlineConn == MenuBarConnectionDisplayState(label: "Offline", isActiveOrAttention: false, tintHexKey: "secondary") &&
        pausedOfflineConn == MenuBarConnectionDisplayState(label: "Offline", isActiveOrAttention: false, tintHexKey: "secondary") &&
        SupervisedGUISessionDuration.allCases == [.perCommand, .fiveMinutes, .tenMinutes, .fifteenMinutes, .thirtyMinutes, .sixtyMinutes],
        "MenuBarConnectionDisplayState resolves all 6 states accurately and SupervisedGUISessionDuration matches Terminal parity"
    ) { return err }

    // checks: Virtual Display strict bounds, screenshot label/save_path, run.start/run.complete, & Multi-Format Exporter
    let vdRect = CGRect(x: 0, y: 0, width: 1920, height: 1080)
    if let err = check(
        !VirtualDisplayManager.isPointWithinBounds(x: -1, y: 500, bounds: vdRect) &&
        !VirtualDisplayManager.isPointWithinBounds(x: 1920, y: 500, bounds: vdRect) &&
        !VirtualDisplayManager.isPointWithinBounds(x: 500, y: -1, bounds: vdRect) &&
        !VirtualDisplayManager.isPointWithinBounds(x: 500, y: 1080, bounds: vdRect) &&
        VirtualDisplayManager.isPointWithinBounds(x: 0, y: 0, bounds: vdRect) &&
        VirtualDisplayManager.isPointWithinBounds(x: 1919.5, y: 1079.5, bounds: vdRect),
        "VirtualDisplayManager.isPointWithinBounds enforces strict 0..<width and 0..<height edges"
    ) { return err }

    let exportWorkspaceDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("shermanst-f24-export-\(UUID().uuidString.lowercased())", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: exportWorkspaceDir) }
    let f24Defaults = UserDefaults(suiteName: "shermanst.feature024.checks.\(UUID().uuidString)")!
    let f24Mgr = ProjectWorkspaceManager(rootURL: exportWorkspaceDir, defaults: f24Defaults, activityLog: testLog)
    let startedMCPRun = f24Mgr.startMCPRun(
        title: "Homepage Visual Audit",
        prompt: "Inspect homepage hero contrast and capture labeled screenshot.",
        goal: "Produce executive report",
        mode: .virtualDisplay
    )
    if let err = check(
        startedMCPRun != nil &&
        startedMCPRun?.projectID == f24Mgr.activeProject.id &&
        startedMCPRun?.prompt == "Inspect homepage hero contrast and capture labeled screenshot.",
        "ProjectWorkspaceManager.startMCPRun initializes run scoped strictly to active project"
    ) { return err }

    // Create 16x16 PNG data cleanly for screenshot + PDF thumbnail verification
    let tinyImg = NSImage(size: NSSize(width: 16, height: 16))
    tinyImg.lockFocus()
    NSColor.systemTeal.setFill()
    NSRect(x: 0, y: 0, width: 16, height: 16).fill()
    tinyImg.unlockFocus()
    let tinyPNG = tinyImg.tiffRepresentation.flatMap { NSBitmapImageRep(data: $0)?.representation(using: .png, properties: [:]) } ?? Data([0x89, 0x50, 0x4E, 0x47])
    let tinyB64 = tinyPNG.base64EncodedString()

    let labeledShot = f24Mgr.saveScreenshotCapture(
        base64Data: tinyB64,
        mimeType: "image/png",
        sourceLabel: "VIRTUAL DISPLAY",
        logicalWidth: 1280,
        logicalHeight: 800,
        mode: .virtualDisplay,
        label: "Zara Homepage"
    )
    let projectShotPath = labeledShot.map { f24Mgr.projectRelativePath(fromWorkspaceRelativePath: $0) } ?? ""
    if let err = check(
        projectShotPath.contains("zara-homepage") && projectShotPath.hasPrefix("runs/"),
        "saveScreenshotCapture embeds sanitized label slug and maps project:/ relative path"
    ) { return err }

    let customOK: Bool = {
        if case let .success(written) = f24Mgr.saveScreenshotCustomCopy(base64Data: tinyB64, relativeProjectPath: "shared/hero-shot.png") {
            return written == "shared/hero-shot.png"
        }
        return false
    }()
    let customTraversalRejected: Bool = {
        if case .failure = f24Mgr.saveScreenshotCustomCopy(base64Data: tinyB64, relativeProjectPath: "../outside.png") {
            return true
        }
        return false
    }()
    let customAbsRejected: Bool = {
        if case .failure = f24Mgr.saveScreenshotCustomCopy(base64Data: tinyB64, relativeProjectPath: "/tmp/outside.png") {
            return true
        }
        return false
    }()
    if let err = check(customOK && customTraversalRejected && customAbsRejected, "saveScreenshotCustomCopy enforces O_NOFOLLOW relative paths and rejects '..' / leading '/'") { return err }

    _ = f24Mgr.saveArtifact(filename: "findings.md", data: Data("# Findings\n- Contrast OK\n".utf8))
    _ = f24Mgr.saveTerminalTranscript(command: "pwd", exitCode: 0, stdout: "/tmp\n", stderr: "", truncated: false, workingDirectory: "/tmp", mode: .virtualDisplay)
    f24Mgr.recordExecutionSteps([
        ExecutionTimelineStep(
            id: UUID(),
            timestamp: Date(),
            operation: "screen.capture",
            targetSummary: "Virtual Display",
            transportLabel: "Local MCP",
            requestArgumentsJSON: nil,
            responseSummary: "Captured 1280x800",
            errorMessage: nil,
            status: .succeeded,
            durationMs: 24.5,
            mode: .virtualDisplay,
            clickPoint: nil,
            logicalDisplaySize: CGSize(width: 1280, height: 800)
        )
    ], mode: .virtualDisplay)

    let completedRun = f24Mgr.completeMCPRun(
        summary: "Homepage hero passed visual verification.",
        outcome: .succeeded,
        highlights: ["Hero Contrast 7.2:1", "Screenshot saved cleanly"],
        markCompleted: true
    )
    if let err = check(
        completedRun != nil &&
        completedRun?.outcome == .succeeded &&
        completedRun?.status == .completed &&
        completedRun?.resultHighlights?.count == 2 &&
        f24Mgr.activeRun == nil,
        "completeMCPRun saves outcome, summary, highlights, and marks run completed"
    ) { return err }

    let runCountBeforeCompleteTrace = f24Mgr.runsForActiveProject.count
    f24Mgr.recordExecutionSteps([
        ExecutionTimelineStep(
            id: UUID(),
            timestamp: Date(),
            operation: "run.complete",
            targetSummary: "succeeded",
            transportLabel: "Local MCP",
            requestArgumentsJSON: nil,
            responseSummary: "Completed",
            errorMessage: nil,
            status: .succeeded,
            durationMs: 3.0,
            mode: .virtualDisplay,
            clickPoint: nil,
            logicalDisplaySize: nil
        )
    ], mode: .virtualDisplay, targetRunID: completedRun!.id, allowCreatingNewRun: false)
    if let err = check(
        f24Mgr.runsForActiveProject.count == runCountBeforeCompleteTrace &&
        f24Mgr.activeRun == nil,
        "recordExecutionSteps for run.complete updates completed run without spawning a ghost Run #2"
    ) { return err }

    // Retroactive run.start test: an unlabeled auto-created run with existing artifacts gets labeled in place
    let unlabeledRun = f24Mgr.startNewRun(title: nil, mode: .virtualDisplay)
    _ = f24Mgr.saveArtifact(filename: "early.txt", data: Data("early".utf8))
    let retroLabeled = f24Mgr.startMCPRun(
        title: "Retroactively Labeled Run",
        prompt: "User prompt arrived after first tool call.",
        goal: "Keep work in one run",
        mode: .virtualDisplay
    )
    if let err = check(
        unlabeledRun != nil &&
        retroLabeled?.id == unlabeledRun?.id &&
        retroLabeled?.title == "Retroactively Labeled Run" &&
        retroLabeled?.prompt == "User prompt arrived after first tool call.",
        "startMCPRun retroactively labels an active unlabeled run in place instead of splitting"
    ) { return err }
    _ = f24Mgr.completeMCPRun(summary: "Retroactive run completed.", outcome: .succeeded, highlights: [], markCompleted: true)

    let exportOutDir = exportWorkspaceDir.appendingPathComponent("exports", isDirectory: true)
    let exportScope = RunExportScope.entireProject(project: f24Mgr.activeProject, runs: [completedRun!])
    let mediaOpts = RunExportOptions(includeScreenshots: true, includeArtifacts: true, includeTerminalLogs: true, includeTrace: true, includeSharedFiles: true)
    let textOnlyOpts = RunExportOptions(includeScreenshots: false, includeArtifacts: false, includeTerminalLogs: false, includeTrace: true, includeSharedFiles: false)

    do {
        let pdfRes = try ProjectRunExportService.export(scope: exportScope, format: .pdf, options: mediaOpts, workspaceRootURL: f24Mgr.workspaceRootURL, store: f24Mgr.store, destinationURL: exportOutDir.appendingPathComponent("report.pdf"))
        let docxRes = try ProjectRunExportService.export(scope: exportScope, format: .docx, options: mediaOpts, workspaceRootURL: f24Mgr.workspaceRootURL, store: f24Mgr.store, destinationURL: exportOutDir.appendingPathComponent("report.docx"))
        let htmlRes = try ProjectRunExportService.export(scope: exportScope, format: .htmlZip, options: mediaOpts, workspaceRootURL: f24Mgr.workspaceRootURL, store: f24Mgr.store, destinationURL: exportOutDir.appendingPathComponent("report-html.zip"))
        let mdSingleRes = try ProjectRunExportService.export(scope: exportScope, format: .markdown, options: textOnlyOpts, workspaceRootURL: f24Mgr.workspaceRootURL, store: f24Mgr.store, destinationURL: exportOutDir.appendingPathComponent("report.md"))
        let mdZipRes = try ProjectRunExportService.export(scope: exportScope, format: .markdown, options: mediaOpts, workspaceRootURL: f24Mgr.workspaceRootURL, store: f24Mgr.store, destinationURL: exportOutDir.appendingPathComponent("report-md.zip"))
        let jsonSingleRes = try ProjectRunExportService.export(scope: exportScope, format: .json, options: textOnlyOpts, workspaceRootURL: f24Mgr.workspaceRootURL, store: f24Mgr.store, destinationURL: exportOutDir.appendingPathComponent("report.json"))
        let jsonZipRes = try ProjectRunExportService.export(scope: exportScope, format: .json, options: mediaOpts, workspaceRootURL: f24Mgr.workspaceRootURL, store: f24Mgr.store, destinationURL: exportOutDir.appendingPathComponent("report-json.zip"))

        func zipEntries(at url: URL) -> String {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
            p.arguments = ["-l", url.path]
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = FileHandle.nullDevice
            try? p.run()
            p.waitUntilExit()
            return String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        }

        let docxListing = zipEntries(at: docxRes.outputURL)
        let jsonZipListing = zipEntries(at: jsonZipRes.outputURL)
        let jsonDecoded = (try? Data(contentsOf: jsonSingleRes.outputURL)).flatMap {
            try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
        }
        let mdText = (try? String(contentsOf: mdSingleRes.outputURL, encoding: .utf8)) ?? ""
        let pdfData = (try? Data(contentsOf: pdfRes.outputURL)) ?? Data()
        let pdfHeader = String(decoding: pdfData.prefix(4), as: UTF8.self)
        let pdfDoc = CGPDFDocument(pdfRes.outputURL as CFURL)

        if let err = check(
            pdfRes.byteCount > 500 && pdfHeader == "%PDF" && (pdfDoc?.numberOfPages ?? 0) >= 1 &&
            docxRes.byteCount > 500 && docxRes.copiedAssetCount == 1 &&
            docxListing.contains("word/document.xml") && docxListing.contains("word/media/image1.png") &&
            htmlRes.byteCount > 500 && htmlRes.copiedAssetCount >= 3 &&
            mdSingleRes.byteCount > 100 && mdText.contains("Homepage hero passed visual verification.") &&
            mdZipRes.byteCount > 500 && mdZipRes.copiedAssetCount >= 3 &&
            jsonSingleRes.byteCount > 200 && (jsonDecoded?["runs"] as? [[String: Any]])?.count == 1 &&
            jsonZipRes.byteCount > 500 && jsonZipRes.copiedAssetCount >= 3 &&
            jsonZipListing.contains("audit.json") && jsonZipListing.contains("zara-homepage") &&
            RunExportFormat.json.fileExtension(options: mediaOpts) == "zip" &&
            RunExportFormat.json.fileExtension(options: textOnlyOpts) == "json",
            "ProjectRunExportService produces upright .pdf, image-embedded .docx, HTML+media .zip, Markdown .md/.zip, and JSON .json/.zip exports"
        ) { return err }
    } catch {
        return "FAIL: ProjectRunExportService threw unexpected error: \(error.localizedDescription)"
    }

    // 14. Multi-VM, Linux Guest Agent, Cloud-Init, Image Unpack, APFS Snapshots & Per-Project Pinning
    let multiVMTempRoot = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
        .appendingPathComponent("shermanst-multivm-checks-\(UUID().uuidString.lowercased().prefix(12))", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: multiVMTempRoot) }

    do {
        try FileManager.default.createDirectory(at: multiVMTempRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

        // 14a. Python guest agent staging, syntax compile check, and real --self-test over unix socketpair
        let sharedToolsDir = multiVMTempRoot.appendingPathComponent("SharedTools", isDirectory: true)
        try LinuxGuestAgentScript.writeFiles(to: sharedToolsDir)
        let pyURL = sharedToolsDir.appendingPathComponent(LinuxGuestAgentScript.fileName)
        let installerURL = sharedToolsDir.appendingPathComponent(LinuxGuestAgentScript.installerFileName)
        if let err = check(
            FileManager.default.fileExists(atPath: pyURL.path) && FileManager.default.fileExists(atPath: installerURL.path),
            "LinuxGuestAgentScript writes shermanst-guest-agent.py and install-guest-agent.sh"
        ) { return err }

        let pyCompileProc = Process()
        pyCompileProc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        pyCompileProc.arguments = ["-m", "py_compile", pyURL.path]
        pyCompileProc.standardOutput = Pipe()
        pyCompileProc.standardError = Pipe()
        try pyCompileProc.run()
        pyCompileProc.waitUntilExit()
        if let err = check(pyCompileProc.terminationStatus == 0, "shermanst-guest-agent.py passes python3 -m py_compile") { return err }

        let pySelfTestProc = Process()
        pySelfTestProc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        pySelfTestProc.arguments = [pyURL.path, "--self-test"]
        let pyOutPipe = Pipe()
        pySelfTestProc.standardOutput = pyOutPipe
        pySelfTestProc.standardError = Pipe()
        try pySelfTestProc.run()
        pySelfTestProc.waitUntilExit()
        let pySelfOut = String(data: pyOutPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        if let err = check(
            pySelfTestProc.terminationStatus == 0 && pySelfOut.contains("PASS:"),
            "shermanst-guest-agent.py --self-test passes ping + streaming terminal.run framing"
        ) { return err }

        // 14b. CloudInitSeedBuilder minimalCLI vs desktopGUI + real hdiutil ISO generation
        let cliCfg = CloudInitSeedConfig(vmID: "vm-cli-1", hostname: "debian-cli", osFamily: .debian, variant: .minimalCLI)
        let guiCfg = CloudInitSeedConfig(vmID: "vm-gui-1", hostname: "ubuntu-gui", osFamily: .ubuntu, variant: .desktopGUI)
        let fedoraGuiCfg = CloudInitSeedConfig(vmID: "vm-fedora-1", hostname: "fedora-gui", osFamily: .fedora, variant: .desktopGUI)
        let cliUserData = CloudInitSeedBuilder.renderUserData(config: cliCfg)
        let guiUserData = CloudInitSeedBuilder.renderUserData(config: guiCfg)
        let fedoraUserData = CloudInitSeedBuilder.renderUserData(config: fedoraGuiCfg)
        let agentStartRange = guiUserData.range(of: "systemctl enable --now shermanst-guest-agent.service")
        let guiAptRange = guiUserData.range(of: "apt-get install -y --no-install-recommends xorg xfce4")
        if let err = check(
            cliUserData.contains("#cloud-config") && !cliUserData.contains("xfce4") &&
            guiUserData.contains("xfce4") && guiUserData.contains("lightdm-gtk-greeter") && guiUserData.contains("autologin-session=xfce") &&
            guiUserData.contains("xdotool") && guiUserData.contains("scrot") &&
            agentStartRange != nil && guiAptRange != nil && agentStartRange!.lowerBound < guiAptRange!.lowerBound &&
            fedoraUserData.contains("dnf clean all") && fedoraUserData.contains("--setopt=install_weak_deps=False") && fedoraUserData.contains("lightdm-gtk") && fedoraUserData.contains("autologin-session=xfce") &&
            LinuxGuestAgentScript.scriptSource.contains("getdisplaygeometry") && LinuxGuestAgentScript.scriptSource.contains("/run/lightdm/root/:0") &&
            cliUserData.contains("shermanst-guest-agent.service") && cliUserData.contains("/etc/init.d/shermanst-guest-agent"),
            "CloudInitSeedBuilder starts guest agent before GUI install, hardens Debian/Ubuntu/Fedora Desktop GUI, and guest agent supports xdotool/LightDM Xauthority"
        ) { return err }

        let seedDir = multiVMTempRoot.appendingPathComponent("cloud-init-seed", isDirectory: true)
        let seedISO = multiVMTempRoot.appendingPathComponent("seed-cidata.iso")
        try CloudInitSeedBuilder.buildSeedISO(config: cliCfg, seedDirectoryURL: seedDir, outputISOURL: seedISO)
        let isoAttrs = try FileManager.default.attributesOfItem(atPath: seedISO.path)
        let isoBytes = (isoAttrs[.size] as? NSNumber)?.int64Value ?? 0
        if let err = check(FileManager.default.fileExists(atPath: seedISO.path) && isoBytes > 10_000, "CloudInitSeedBuilder packages valid cidata ISO via /usr/bin/hdiutil") { return err }

        // 14c. AgentVMImageFormatHelper format detection, native QCOW2-to-raw conversion, and .raw.gz unpack + resize
        if let err = check(
            AgentVMImageFormatHelper.detectFormat(for: URL(fileURLWithPath: "/tmp/a.raw")) == .raw &&
            AgentVMImageFormatHelper.detectFormat(for: URL(fileURLWithPath: "/tmp/a.raw.xz")) == .rawXZ &&
            AgentVMImageFormatHelper.detectFormat(for: URL(fileURLWithPath: "/tmp/a.raw.gz")) == .rawGZ &&
            AgentVMImageFormatHelper.detectFormat(for: URL(fileURLWithPath: "/tmp/a.tar.gz")) == .tarGZ &&
            AgentVMImageFormatHelper.detectFormat(for: URL(fileURLWithPath: "/tmp/a.qcow2")) == .qcow2 &&
            AgentVMImageFormatHelper.detectFormat(for: URL(fileURLWithPath: "/tmp/a.vmdk")) == .unsupportedContainer &&
            AgentVMImageFormatHelper.detectFormat(for: URL(fileURLWithPath: "/tmp/a.iso")) == .iso,
            "AgentVMImageFormatHelper identifies raw, qcow2, xz, gz, tar, iso, and unsupported containers"
        ) { return err }

        // Build a synthetic QCOW2 v3 image named `.img` (matching Ubuntu cloudimg) with 1 uncompressed + 1 zlib-compressed cluster
        let synthQCOW2 = multiVMTempRoot.appendingPathComponent("ubuntu-synth.img")
        let buildQcowPy = """
        import struct, sys, zlib
        cluster_bits = 16
        cluster_size = 1 << cluster_bits
        virtual_size = cluster_size * 2
        l1_offset = cluster_size
        l2_offset = cluster_size * 2
        c0_offset = cluster_size * 3
        c1_offset = cluster_size * 4
        c0_data = b'UNCOMPRESSED-GPT-CLUSTER-0' + b'\\x00' * (cluster_size - 26)
        c1_plain = b'COMPRESSED-EXT4-CLUSTER-1' + b'\\x00' * (cluster_size - 25)
        co = zlib.compressobj(level=6, method=zlib.DEFLATED, wbits=-15)
        c1_comp = co.compress(c1_plain) + co.flush()
        nb_csectors = (len(c1_comp) + 511) // 512
        c_shift = 62 - (cluster_bits - 8)
        l2_e0 = c0_offset
        l2_e1 = (1 << 62) | ((nb_csectors - 1) << c_shift) | c1_offset
        hdr = struct.pack('>4sIQIIQIIQ', b'QFI\\xfb', 3, 0, 0, cluster_bits, virtual_size, 0, 1, l1_offset)
        hdr += b'\\x00' * (96 - len(hdr)) + struct.pack('>I', 112) + b'\\x00' * 12
        with open(sys.argv[1], 'wb') as f:
            f.write(hdr)
            f.seek(l1_offset); f.write(struct.pack('>Q', l2_offset))
            f.seek(l2_offset); f.write(struct.pack('>QQ', l2_e0, l2_e1))
            f.seek(c0_offset); f.write(c0_data)
            f.seek(c1_offset); f.write(c1_comp)
        """
        let synthProc = Process()
        synthProc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        synthProc.arguments = ["-c", buildQcowPy, synthQCOW2.path]
        try synthProc.run()
        synthProc.waitUntilExit()
        let qcowUnpackedDisk = multiVMTempRoot.appendingPathComponent("qcow-unpacked-Disk.img")
        try AgentVMImageFormatHelper.unpackToRawDisk(sourceURL: synthQCOW2, destinationRawURL: qcowUnpackedDisk, targetDiskBytes: 262_144)
        let qcowRawData = try Data(contentsOf: qcowUnpackedDisk)
        if let err = check(
            AgentVMImageFormatHelper.detectFormat(for: synthQCOW2) == .qcow2 &&
            qcowRawData.count == 262_144 &&
            qcowRawData.starts(with: Data("UNCOMPRESSED-GPT-CLUSTER-0".utf8)) &&
            qcowRawData.subdata(in: 65_536..<(65_536 + 25)) == Data("COMPRESSED-EXT4-CLUSTER-1".utf8),
            "AgentVMImageFormatHelper sniffs QCOW2 magic on .img files and converts uncompressed + zlib-compressed clusters to raw"
        ) { return err }

        let sampleRaw = multiVMTempRoot.appendingPathComponent("sample.raw")
        try Data("RAW-DISK-HEADER-0123456789".utf8).write(to: sampleRaw)
        let gzProc = Process()
        gzProc.executableURL = URL(fileURLWithPath: "/usr/bin/gzip")
        gzProc.arguments = ["-f", sampleRaw.path]
        try gzProc.run()
        gzProc.waitUntilExit()
        let sampleGZ = multiVMTempRoot.appendingPathComponent("sample.raw.gz")
        let unpackedDisk = multiVMTempRoot.appendingPathComponent("unpacked-Disk.img")
        try AgentVMImageFormatHelper.unpackToRawDisk(sourceURL: sampleGZ, destinationRawURL: unpackedDisk, targetDiskBytes: 1_048_576)
        let unpackedData = try Data(contentsOf: unpackedDisk)
        if let err = check(
            unpackedData.count == 1_048_576 && unpackedData.starts(with: Data("RAW-DISK-HEADER-0123456789".utf8)),
            "AgentVMImageFormatHelper decompresses .raw.gz cleanly and resizes sparsely"
        ) { return err }

        // 14d. Multi-VM Registry Migration, APFS clonefile Snapshots & Per-Project Pinning
        let vmRoot = multiVMTempRoot.appendingPathComponent("MultiVMRoot", isDirectory: true)
        try FileManager.default.createDirectory(at: vmRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try Data("LEGACY-MAC-DISK".utf8).write(to: vmRoot.appendingPathComponent("Disk.img"))
        try Data("AUX".utf8).write(to: vmRoot.appendingPathComponent("AuxiliaryStorage.img"))
        try Data("HW".utf8).write(to: vmRoot.appendingPathComponent("HardwareModel.bin"))
        try Data("MACH".utf8).write(to: vmRoot.appendingPathComponent("MachineIdentifier.bin"))

        let migratedIndex = AgentVMRegistryStore.loadOrMigrateIndex(at: vmRoot)
        if let err = check(
            migratedIndex.vms.count == 1 &&
            migratedIndex.vms[0].osFamily == .macOS &&
            FileManager.default.fileExists(atPath: vmRoot.appendingPathComponent("vms/macos-agent/Disk.img").path) &&
            !FileManager.default.fileExists(atPath: vmRoot.appendingPathComponent("Disk.img").path),
            "AgentVMRegistryStore non-destructively migrates legacy single-slot macOS VM into vms/<slug>/"
        ) { return err }

        let vmSlugDir = vmRoot.appendingPathComponent("vms/debian-snap-test", isDirectory: true)
        try FileManager.default.createDirectory(at: vmSlugDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let liveDiskURL = vmSlugDir.appendingPathComponent("Disk.img")
        try Data("BASELINE-DISK-CONTENT".utf8).write(to: liveDiskURL)

        let snapMeta = try AgentVMSnapshotService.createSnapshot(vmDirectoryURL: vmSlugDir, bootMode: .linuxEFI, name: "Clean Install")
        try Data("MUTATED-BY-AGENT-SESSION".utf8).write(to: liveDiskURL)
        try AgentVMSnapshotService.restoreSnapshot(vmDirectoryURL: vmSlugDir, bootMode: .linuxEFI, snapshotID: snapMeta.id)
        let restoredText = try String(contentsOf: liveDiskURL, encoding: .utf8)
        if let err = check(restoredText == "BASELINE-DISK-CONTENT", "AgentVMSnapshotService APFS clonefile snapshot restores exact disk bytes") { return err }
        try AgentVMSnapshotService.deleteSnapshot(vmDirectoryURL: vmSlugDir, snapshotID: snapMeta.id)

        // 14e. MenuBarActiveVMDisplayState & Per-Project VM Pinning auto-switch
        let sampleDeb = AgentVMManifest(
            id: "vm-deb-pin-1",
            slug: "debian-pin",
            name: "Debian Pinned",
            osFamily: .debian,
            osVersionID: "debian-12-bookworm",
            osVersionLabel: "Debian 12",
            variant: .minimalCLI,
            bootMode: .linuxEFI,
            hardware: AgentVMHardwareProfile(cpuCount: 2, memorySizeGB: 2, diskSizeGB: 16)
        )
        let sampleMac = migratedIndex.vms[0]

        let pillRunning = MenuBarActiveVMDisplayState.resolve(
            vmsCount: 2, runningVM: sampleDeb, selectedVM: sampleDeb, vmState: .running, guestAgentConnected: true, isStorageMounted: true
        )
        let pillUnmounted = MenuBarActiveVMDisplayState.resolve(
            vmsCount: 2, runningVM: nil, selectedVM: sampleDeb, vmState: .stopped, guestAgentConnected: false, isStorageMounted: false
        )
        let pillEmpty = MenuBarActiveVMDisplayState.resolve(
            vmsCount: 0, runningVM: nil, selectedVM: nil, vmState: .notInstalled, guestAgentConnected: false, isStorageMounted: true
        )
        if let err = check(
            pillRunning.title == "Debian · Running" && pillRunning.vsockConnected &&
            pillUnmounted.title == "VM Offline" && pillEmpty.title == "No VM",
            "MenuBarActiveVMDisplayState resolves running vsock, unmounted drive, and empty states accurately"
        ) { return err }

        // Wire sampleDeb into vmRoot index and verify ProjectWorkspaceManager.selectProject auto-switches selectedVMID
        var twoVMIndex = migratedIndex
        twoVMIndex.vms.append(sampleDeb)
        try AgentVMRegistryStore.saveManifest(sampleDeb, at: vmRoot)
        try AgentVMRegistryStore.saveIndex(twoVMIndex, at: vmRoot)

        let pinSuiteDefaults = UserDefaults(suiteName: "shermanst.multivm.pin.\(UUID().uuidString)")!
        let pinPolicyStore = SupervisedGUIPolicyStore(defaults: pinSuiteDefaults)
        pinPolicyStore.vmStorageDirectoryURL = vmRoot

        let pinWorkspaceRoot = multiVMTempRoot.appendingPathComponent("PinWorkspace", isDirectory: true)
        let pinWorkspaceMgr = ProjectWorkspaceManager(rootURL: pinWorkspaceRoot, defaults: pinSuiteDefaults)
        let projA = pinWorkspaceMgr.createProject(name: "Mac Safari Task")!
        let projB = pinWorkspaceMgr.createProject(name: "Debian Scraper")!
        pinWorkspaceMgr.setPinnedVM(projectID: projA.id, vmID: sampleMac.id)
        pinWorkspaceMgr.setPinnedVM(projectID: projB.id, vmID: sampleDeb.id)

        let pinVMManager = AgentVMManager(policyStore: pinPolicyStore, activityLog: LocalActivityLog())
        pinVMManager.projectWorkspaceManager = pinWorkspaceMgr
        pinWorkspaceMgr.selectProject(id: projA.id)
        let selectedAfterA = pinVMManager.selectedVMID
        pinWorkspaceMgr.selectProject(id: projB.id)
        let selectedAfterB = pinVMManager.selectedVMID
        if let err = check(
            selectedAfterA == sampleMac.id && selectedAfterB == sampleDeb.id,
            "Project switch auto-selects per-project pinnedVMID in AgentVMManager"
        ) { return err }
        // 14f. Direct-to-volume download telemetry metrics & OS-neutral VMState display titles
        let dlMetrics = AgentVMDownloadProgressMetrics(
            bytesReceived: 250_000_000,
            totalBytesExpected: 500_000_000,
            bytesPerSecond: 10_000_000
        )
        let dlUnknown = AgentVMDownloadProgressMetrics(
            bytesReceived: 1_048_576,
            totalBytesExpected: nil,
            bytesPerSecond: 0
        )
        if let err = check(
            dlMetrics.percentageText == "50%" &&
            dlMetrics.etaText == "~25s left" &&
            AgentVMDownloadProgressMetrics.formatETA(seconds: 125) == "~2m 05s left" &&
            AgentVMDownloadProgressMetrics.formatETA(seconds: 3_720) == "~1h 02m left" &&
            dlUnknown.speedText == "Calculating…" &&
            dlUnknown.etaText == "Estimating…" &&
            !AgentVMManager.VMState.downloadingRestoreImage.displayTitle.contains("macOS") &&
            !AgentVMManager.VMState.installingMacOS.displayTitle.contains("macOS"),
            "AgentVMDownloadProgressMetrics formats percentage/speed/ETA accurately and VMState titles are OS-neutral"
        ) { return err }

        // 14g. Linux Guest Agent staging helpers & install command constant
        let stagedRootDir = pinVMManager.stageLinuxGuestAgentFiles(preferRootPaths: true, openInFinder: false)
        pinWorkspaceMgr.selectProject(id: projB.id)
        let stagedActiveDir = pinVMManager.stageLinuxGuestAgentFiles(preferRootPaths: false, openInFinder: false)
        let cmdText = AgentVMManager.linuxGuestAgentInstallCommand
        if let err = check(
            cmdText.contains("mount -t virtiofs shermanst-shared /mnt/shermanst-shared") &&
            cmdText.contains("/mnt/shermanst-shared/install-guest-agent.sh") &&
            stagedRootDir != nil &&
            stagedActiveDir != nil &&
            stagedRootDir?.standardizedFileURL.path != stagedActiveDir?.standardizedFileURL.path &&
            FileManager.default.fileExists(atPath: stagedRootDir!.appendingPathComponent(LinuxGuestAgentScript.fileName).path) &&
            FileManager.default.fileExists(atPath: stagedRootDir!.appendingPathComponent(LinuxGuestAgentScript.installerFileName).path) &&
            FileManager.default.fileExists(atPath: stagedActiveDir!.appendingPathComponent(LinuxGuestAgentScript.fileName).path) &&
            FileManager.default.fileExists(atPath: stagedActiveDir!.appendingPathComponent(LinuxGuestAgentScript.installerFileName).path),
            "AgentVMManager stages Linux guest agent files for root and active VM and exposes mount/install command"
        ) { return err }

        // 15. DocumentationStore repo loading, search, Spotlight GUIDE hits & Setup hide-on-startup persistence
        let docStore = DocumentationStore()
        if let err = check(
            docStore.documents.count >= 8 &&
            docStore.documents.contains(where: { $0.fileName == "01-quick-start.md" }) &&
            docStore.documents.contains(where: { $0.fileName == "LINUX_VM_SETUP.md" }) &&
            docStore.documents.allSatisfy { !$0.title.isEmpty && !$0.sections.isEmpty },
            "DocumentationStore parses all single-source-of-truth Markdown guides with titles and sections"
        ) { return err }

        docStore.openGuide(
            fileName: "02-first-launch-gatekeeper-and-permissions.md",
            sectionHeading: "Bypassing macOS Gatekeeper",
            presentHub: false
        )
        if let err = check(
            docStore.selectedDocumentID == "02-first-launch-gatekeeper-and-permissions.md" &&
            docStore.targetSectionHeading == "Bypassing macOS Gatekeeper",
            "DocumentationStore.openGuide targets exact document and section heading"
        ) { return err }

        let spotlightQueries = ["gemini cli", "codex", "gatekeeper", "scrot", "virtual display"]
        let spotlightDocsOK = spotlightQueries.allSatisfy { q in
            let hits = ShermanSpotlightSearchEngine.search(
                query: q,
                projectRuns: [],
                recentEntries: [],
                documents: docStore.documents
            )
            return hits.contains(where: {
                if case .doc = $0.payload { return true }
                return false
            })
        }
        if let err = check(spotlightDocsOK, "ShermanSpotlightSearchEngine surfaces Documentation Hub hits for common queries") { return err }

        let f27Defaults = UserDefaults(suiteName: "shermanst.feature027.checks.\(UUID().uuidString)")!
        let readinessSetupModel = StartupReadinessModel(defaults: f27Defaults)
        readinessSetupModel.hideSetupGuideOnStartup = true
        let readinessReloaded = StartupReadinessModel(defaults: f27Defaults)
        if let err = check(
            readinessReloaded.hideSetupGuideOnStartup == true &&
            StartupReadinessSnapshot(screenRecordingGranted: false, accessibilityGranted: false).shouldAutoPresentOnLaunch(suppressWhenReady: true) == true,
            "StartupReadinessModel persists hideSetupGuideOnStartup cleanly while preserving preflight invariants"
        ) { return err }

        // 16. terminal.run working_directory resolution, CustomRecordedShortcut, Dock groups & Quick Settings width
        let fakeHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("shermanst-cwd-test-\(UUID().uuidString.lowercased())", isDirectory: true)
        let fakeDesktopProject = fakeHome.appendingPathComponent("Desktop/sherman-test", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeDesktopProject, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fakeHome) }
        let canonicalFakeProject = fakeDesktopProject.resolvingSymlinksInPath().standardizedFileURL.path
        let canonicalFakeHome = fakeHome.resolvingSymlinksInPath().standardizedFileURL.path

        let relResolved = TerminalExecutionPolicy.resolveWorkingDirectory("Desktop/sherman-test", homeDirectory: fakeHome.path)
        let tildeResolved = TerminalExecutionPolicy.resolveWorkingDirectory("~/Desktop/sherman-test", homeDirectory: fakeHome.path)
        let bareTilde = TerminalExecutionPolicy.resolveWorkingDirectory("~", homeDirectory: fakeHome.path)
        let escapeRejected = TerminalExecutionPolicy.resolveWorkingDirectory("../../etc", homeDirectory: fakeHome.path)
        let missingRejected = TerminalExecutionPolicy.resolveWorkingDirectory("Desktop/missing-dir-999", homeDirectory: fakeHome.path)
        if let err = check(
            relResolved.error == nil && relResolved.path == canonicalFakeProject &&
            tildeResolved.error == nil && tildeResolved.path == canonicalFakeProject &&
            bareTilde.error == nil && bareTilde.path == canonicalFakeHome &&
            escapeRejected.error != nil &&
            missingRejected.error != nil,
            "TerminalExecutionPolicy.resolveWorkingDirectory expands relative and ~ paths and fails closed on escapes/missing directories"
        ) { return err }

        let customConflictErr = CustomRecordedShortcut.validate(keyCode: 40, modifierFlags: [])
        let reservedCmdQErr = CustomRecordedShortcut.validate(keyCode: 12, modifierFlags: [.command])
        let validKill = CustomRecordedShortcut(keyCode: 7, modifierFlags: [.command, .option, .shift]) // ⌥⇧⌘X
        let siblingConflictErr = CustomRecordedShortcut.validate(keyCode: 7, modifierFlags: [.command, .option, .shift], conflictsWith: validKill)
        let validMini = CustomRecordedShortcut(keyCode: 46, modifierFlags: [.control, .option]) // ⌃⌥M
        if let err = check(
            customConflictErr != nil &&
            reservedCmdQErr != nil &&
            siblingConflictErr != nil &&
            CustomRecordedShortcut.validate(keyCode: 7, modifierFlags: [.command, .option, .shift], conflictsWith: validMini) == nil &&
            validKill.displaySymbol == "⌥⇧⌘X" &&
            validKill.carbonKeyCode == 7 &&
            validKill.carbonModifiers != 0,
            "CustomRecordedShortcut validates modifier requirements, reserved OS keys, conflicts, and Carbon codes"
        ) { return err }

        let f28Defaults = UserDefaults(suiteName: "shermanst.feature028.checks.\(UUID().uuidString)")!
        let f28Policy = SupervisedGUIPolicyStore(defaults: f28Defaults)
        f28Policy.customKillSwitchShortcut = validKill
        f28Policy.customMiniHUDHotkey = validMini
        let f28Reload = SupervisedGUIPolicyStore(defaults: f28Defaults)
        if let err = check(
            f28Reload.effectiveKillSwitchShortcut == validKill &&
            f28Reload.effectiveMiniHUDHotkey == validMini &&
            ShermanAppKind.pinnedDockGroups.count == 4 &&
            ShermanAppKind.pinnedDockGroups.flatMap({ $0 }) == ShermanAppKind.pinnedDockApps &&
            SettingsSection.guiAndVM.rawValue == "GUI Supervision" &&
            ShermanAppKind.quickSettings.defaultSize.width >= 480,
            "Custom shortcut persistence, 4-group Dock layout, SettingsSection.guiAndVM label, and Quick Settings width verified"
        ) { return err }

        // 17. v1.1 Remote SSH parsing, hardened OpenSSH args (I_9), discovery parsers & fail-closed routing (I_8 / I_12 / I_13)
        let ep1 = SSHTargetProfile.parseEndpoint("pi@192.168.1.42")
        let ep2 = SSHTargetProfile.parseEndpoint("alice@box.local:2222")
        let epBad = SSHTargetProfile.parseEndpoint("bad host")
        let epFlag = SSHTargetProfile.parseEndpoint("-oProxyCommand=bad")
        if let err = check(
            ep1?.user == "pi" && ep1?.host == "192.168.1.42" && ep1?.port == 22 &&
            ep2?.user == "alice" && ep2?.host == "box.local" && ep2?.port == 2222 &&
            epBad == nil && epFlag == nil,
            "SSHTargetProfile.parseEndpoint validates host[:port] and rejects malformed/flag-like inputs"
        ) { return err }

        let sshProfile = SSHTargetProfile(
            alias: "Lab Pi",
            user: "pi",
            host: "192.168.1.42",
            port: 2222,
            authMethod: .dedicatedKey,
            pinnedRemoteRoot: "~/shermanst-workspace"
        )
        let sshArgs = SSHGuestTransport.hardenedSSHArguments(
            profile: sshProfile,
            knownHostsPath: "/tmp/shermanst-known-hosts",
            privateKeyPath: "/tmp/shermanst-id-ed25519",
            remoteCommand: "python3 -u agent.py"
        )
        let joinedSSHArgs = sshArgs.joined(separator: " ")
        if let err = check(
            sshArgs.contains("-T") &&
            joinedSSHArgs.contains("RequestTTY=no") &&
            joinedSSHArgs.contains("RemoteCommand=none") &&
            joinedSSHArgs.contains("BatchMode=yes") &&
            joinedSSHArgs.contains("ControlMaster=no") &&
            joinedSSHArgs.contains("ControlPath=none") &&
            joinedSSHArgs.contains("ForwardAgent=no") &&
            joinedSSHArgs.contains("ForwardX11=no") &&
            joinedSSHArgs.contains("ClearAllForwardings=yes") &&
            joinedSSHArgs.contains("StrictHostKeyChecking=yes") &&
            joinedSSHArgs.contains("UserKnownHostsFile=\"/tmp/shermanst-known-hosts\"") &&
            joinedSSHArgs.contains("IdentitiesOnly=yes") &&
            sshArgs.contains("-i") &&
            joinedSSHArgs.contains("SendEnv=-*"),
            "Hardened OpenSSH args enforce non-interactive BatchMode, disabled agent/X11/port forwarding & pinned known_hosts (I_9)"
        ) { return err }

        let authErr = SSHGuestTransport.classifySSHFailure(stderr: "Permission denied (publickey,password).", exitCode: 255)
        let hostKeyErr = SSHGuestTransport.classifySSHFailure(stderr: "REMOTE HOST IDENTIFICATION HAS CHANGED! Host key verification failed.", exitCode: 255)
        let timeoutErr = SSHGuestTransport.classifySSHFailure(stderr: "ssh: connect to host 10.0.0.5 port 22: Operation timed out", exitCode: 255)
        let bootstrapProbe = SSHGuestTransport.bootstrapProbeCommand(expectedSHA256: LinuxGuestAgentScript.agentSHA256, pinnedRoot: "~/shermanst-workspace")
        let sampleHelloPayload = Data(#"{"kind":"hello","ok":true,"metadata":{"protocol_version":2,"os":"Ubuntu 24.04","capabilities":{"terminal":true,"files":true,"screen":false,"gui":false,"app_open":false,"clipboard":false}}}"#.utf8)
        let decodedHello = SSHGuestTransport.decodeHelloEventPayload(from: sampleHelloPayload)
        if let err = check(
            authErr.code == .authFailed &&
            hostKeyErr.code == .hostKeyRejected &&
            timeoutErr.code == .sshTimeout &&
            bootstrapProbe.contains(LinuxGuestAgentScript.agentSHA256) &&
            decodedHello?["protocol_version"]?.intValue == 2 &&
            decodedHello?["os"]?.stringValue == "Ubuntu 24.04",
            "SSH error classifier distinguishes auth, host-key & timeout cleanly, bootstrap probe verifies exact agent SHA-256, and unsolicited hello frames decode without id"
        ) { return err }

        let sampleSSHConfig = """
        Host *
            ServerAliveInterval 60

        Host dev-pi pi-prod
            HostName 10.0.1.50
            User pi
            Port 2222
        """
        let parsedConfigHosts = SSHNetworkDiscoveryService.parseSSHConfigHosts(sampleSSHConfig)
        let tailscaleSampleJSON = Data("""
        {
          "Peer": {
            "node-1": {
              "HostName": "ubuntu-arm",
              "DNSName": "ubuntu-arm.tailnet.ts.net.",
              "TailscaleIPs": ["100.64.0.12"],
              "OS": "linux",
              "Online": true
            },
            "node-offline": {
              "HostName": "offline-box",
              "DNSName": "offline-box.tailnet.ts.net.",
              "TailscaleIPs": ["100.64.0.99"],
              "OS": "linux",
              "Online": false
            }
          }
        }
        """.utf8)
        let parsedTailscale = SSHNetworkDiscoveryService.parseTailscaleStatusJSON(tailscaleSampleJSON)
        let tsOnline = parsedTailscale.first(where: { $0.alias == "ubuntu-arm" })
        let tsOffline = parsedTailscale.first(where: { $0.alias == "offline-box" })
        if let err = check(
            parsedConfigHosts.count == 1 &&
            parsedConfigHosts[0].alias == "dev-pi" &&
            parsedConfigHosts[0].host == "10.0.1.50" &&
            parsedConfigHosts[0].user == "pi" &&
            parsedConfigHosts[0].port == 2222 &&
            parsedTailscale.count == 2 &&
            tsOnline?.isOnline == true &&
            tsOffline?.isOnline == false,
            "SSH config & Tailscale status parsers extract concrete hosts and flag online/offline peers accurately"
        ) { return err }

        // Non-allowlisted open-app GUI escalation (I_13) & target-app allowlist support
        let v11Defaults = UserDefaults(suiteName: "shermanst.v11.checks.\(UUID().uuidString)")!
        let v11Allowlist = AppAllowlistStore(defaults: v11Defaults)
        let nonAllowInspect = WindowInspectionResult(
            hitTarget: AntiSelfApprovalTarget(bundleIdentifier: "com.example.Untrusted", processIdentifier: 1234, processName: "UntrustedApp", windowTitle: "Untitled"),
            frontmostTarget: nil,
            antiSelfApprovalBlockReason: nil,
            sensitiveAppReason: nil,
            targetDescription: "UntrustedApp"
        )
        let allowInspect = WindowInspectionResult(
            hitTarget: AntiSelfApprovalTarget(bundleIdentifier: "com.apple.TextEdit", processIdentifier: 1235, processName: "TextEdit", windowTitle: "Notes"),
            frontmostTarget: nil,
            antiSelfApprovalBlockReason: nil,
            sensitiveAppReason: nil,
            targetDescription: "TextEdit"
        )
        if let err = check(
            nonAllowInspect.nonAllowlistedReason(using: v11Allowlist, ownBundleIdentifier: "local.shermanst.app") != nil &&
            allowInspect.nonAllowlistedReason(using: v11Allowlist, ownBundleIdentifier: "local.shermanst.app") == nil &&
            v11Allowlist.addTargetAppIdentifier("firefox") &&
            v11Allowlist.isAllowedTargetApp(identifier: "firefox", name: "Firefox"),
            "Non-allowlisted open-app escalation detects unapproved apps and target-app allowlist admits Linux/remote names (I_13)"
        ) { return err }

        // Zero host fallback policy verification (I_8) + MiniHUD .remoteSSH state
        let v11Authority = CanonicalCommitAuthority()
        let v11Policy = SupervisedGUIPolicyStore(defaults: v11Defaults)
        v11Policy.executionTargetMode = .remoteSSH
        let gen1 = v11Authority.bumpDisplayGeneration(dimensions: ExecutionDisplaySize(width: 1920, height: 1080))
        v11Authority.recordScreenCaptureCompleted(displayGeneration: gen1, dimensions: ExecutionDisplaySize(width: 1920, height: 1080))
        _ = v11Authority.bumpDisplayGeneration(dimensions: ExecutionDisplaySize(width: 1440, height: 900))
        let staleValidate = v11Authority.validateDisplayCoordinates(x: 100, y: 100, expectedDisplayGeneration: gen1)
        let termRoutingFail = AgentVMRoutingPolicy.evaluate(
            operation: .terminalRun,
            mode: .remoteSSH,
            isVMRunning: false,
            isGuestAgentConnected: false,
            isVirtualDisplayReady: false,
            targetScopedFilesInAgentVM: true,
            isRemoteSSHConnected: false
        )
        let fileRoutingFail = AgentVMRoutingPolicy.evaluate(
            operation: .fileList,
            mode: .remoteSSH,
            isVMRunning: false,
            isGuestAgentConnected: false,
            isVirtualDisplayReady: false,
            targetScopedFilesInAgentVM: true,
            isRemoteSSHConnected: false
        )
        guard case .failClosed = termRoutingFail,
              case .failClosed = fileRoutingFail,
              case let .failClosed(code: staleCode, currentGeneration: _, currentDimensions: _, reason: _) = staleValidate,
              staleCode == .displayChangedRecaptureRequired else {
            return "FAIL: Remote SSH disconnected routing or stale display generation did not fail closed"
        }
        passed += 1

        // MiniHUD state resolution in .remoteSSH mode
        let hudSSHStandby = MiniHUDContextState.resolve(
            pendingChallengeIDs: [],
            newestStep: nil,
            resolvedFileOrAppLocalPath: nil,
            dismissedAlertStepID: nil,
            isHumanTakeoverActive: false,
            mode: .remoteSSH,
            activeGUISession: nil,
            guiRemainingTimeText: "00:00",
            lastGUIActionSummary: "",
            liveTerminalIsRunning: false,
            liveTerminalCommand: "",
            liveTerminalWorkingDir: "",
            liveTerminalHasRecentOutput: false,
            liveTerminalElapsedSeconds: 0,
            liveTerminalExitCode: nil,
            liveTerminalFinishedAt: nil,
            activeTerminalSession: nil,
            terminalRemainingTimeText: "00:00",
            activeCompletionBanner: nil,
            miniHUDCompletionPulseActive: false,
            completionVisibleWithinWindow: false,
            localMCPListening: true,
            tunnelConnected: false,
            killSwitchSymbol: "⌃⌥K",
            now: Date()
        )
        if let err = check(
            hudSSHStandby == .standby(mode: .remoteSSH, localMCPListening: true, tunnelConnected: false, killSwitchSymbol: "⌃⌥K"),
            "MiniHUDContextState resolves .remoteSSH standby state cleanly"
        ) { return err }

        // 18. Phase 5: Universal Linux Desktop Backend profile defaults, legacy decode & telemetry metadata
        let newPhase5Profile = SSHTargetProfile(
            alias: "Oracle VPS",
            user: "ubuntu",
            host: "100.64.0.42"
        )
        let legacyProfileJSON = Data("""
        {
          "id": "legacy-ssh-1",
          "alias": "Legacy Pi",
          "user": "pi",
          "host": "192.168.1.10",
          "port": 22,
          "authMethod": "dedicated_key",
          "pinnedRemoteRoot": "~/shermanst-workspace"
        }
        """.utf8)
        let decodedLegacySSH = try? JSONDecoder().decode(SSHTargetProfile.self, from: legacyProfileJSON)
        let phase5Meta: [String: AgentVMJSONValue] = [
            "os": .string("Ubuntu 24.04"),
            "arch": .string("x86_64"),
            "hostname": .string("linux-box"),
            "has_display": .bool(true),
            "logical_width": .int(1440),
            "logical_height": .int(900),
            "display_backend": .string("virtual_x11"),
            "display_state": .string("active"),
            "active_desktop_mode": .string("virtual"),
            "virtual_desktop_available": .bool(true)
        ]
        let phase5Telemetry = SSHTargetTelemetrySnapshot(metadata: phase5Meta)
        let lockedMeta: [String: AgentVMJSONValue] = [
            "has_display": .bool(true),
            "display_backend": .string("x11"),
            "display_state": .string("locked_or_blanked"),
            "display_state_detail": .string("DISPLAY_LOCKED: DPMS Off"),
            "active_desktop_mode": .string("existing"),
            "virtual_desktop_available": .bool(false)
        ]
        let lockedTelemetry = SSHTargetTelemetrySnapshot(metadata: lockedMeta)
        if let err = check(
            newPhase5Profile.preferredDesktopMode == .virtualDesktop &&
            newPhase5Profile.virtualDesktopResolution == .wxga900 &&
            decodedLegacySSH?.preferredDesktopMode == .existingDesktop &&
            decodedLegacySSH?.virtualDesktopResolution == .wxga900 &&
            phase5Telemetry.displayBackend == .virtualX11 &&
            phase5Telemetry.displayBackend.isVirtual &&
            phase5Telemetry.displayBackend.badgeLabel == "VIRTUAL X11" &&
            phase5Telemetry.displayState == .active &&
            phase5Telemetry.activeDesktopMode == .virtualDesktop &&
            phase5Telemetry.virtualDesktopAvailable &&
            lockedTelemetry.displayBackend == .x11 &&
            !lockedTelemetry.displayBackend.isVirtual &&
            lockedTelemetry.displayState == .lockedOrBlanked &&
            lockedTelemetry.displayStateDetail == "DISPLAY_LOCKED: DPMS Off" &&
            RemoteDisplayBackend.waylandWlroots.badgeLabel == "WAYLAND" &&
            RemoteDisplayBackend.waylandPortal.badgeLabel == "WAYLAND PORTAL",
            "Phase 5 SSHTargetProfile defaults, legacy decode compatibility, and Universal Linux Desktop telemetry parse cleanly"
        ) { return err }

        // B1/B2/B3/B8 Portability Checks (v1.1.1)
        let pinCandidates = TunnelClientReleasePin.candidateExecutablePaths()
        let parsedDefaultUser = SSHTargetProfile.parseEndpoint("workstation.local:2222")
        let termEnv = TerminalExecutionPolicy.buildSubprocessEnvironment(
            homeDirectory: NSHomeDirectory(),
            isolatedTempDirectory: "/private/tmp"
        )
        let cloudInitUserData = CloudInitSeedBuilder.renderUserData(
            config: CloudInitSeedConfig(
                vmID: "vm-portable-check",
                hostname: "portable-linux",
                osFamily: .debian,
                variant: .minimalCLI
            )
        )
        if let err = check(
            pinCandidates.contains("/opt/homebrew/bin/tunnel-client") &&
            pinCandidates.contains("/usr/local/bin/tunnel-client") &&
            parsedDefaultUser?.user == NSUserName() &&
            (termEnv["PATH"] ?? "").contains("/opt/homebrew/bin") &&
            (termEnv["PATH"] ?? "").contains("/usr/local/bin") &&
            cloudInitUserData.contains("/usr/bin/env python3") &&
            !cloudInitUserData.contains("ExecStart=/usr/bin/python3"),
            "v1.1.1 portability checks: dual-arch tunnel-client & PATH, NSUserName() SSH default, /usr/bin/env python3 cloud-init"
        ) { return err }

        // v1.2.1 Bug #2, #8, #9 Regression Checks (resetToStrict posture, window sizes, friendly short/full names)
        let v12SuiteDir = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("shermanst-v121-pip-\(UUID().uuidString.lowercased().prefix(8))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: v12SuiteDir) }
        let v12Scope = ProfileScopeID(connectionID: .chatGPT(tunnelID: "tunnel_abcdef123456"), targetID: .remoteSSH(id: "uuid-target-12345678"))
        let sampleSSH = SSHTargetProfile(
            id: "uuid-target-12345678",
            alias: "dev-linux-host",
            user: "tester",
            host: "198.51.100.10",
            pinnedRemoteRoot: "/home/tester/workspace"
        )
        let v12Result: Bool = MainActor.assumeIsolated {
            let store = ScopedProfileStore(baseDirectoryURL: v12SuiteDir, migrateLegacyDefaults: false)
            store.applyPreset(.fullSupervisedDesktop, to: v12Scope, defaultProjectSlug: "inbox")
            let customPosture = store.postureSummary(for: v12Scope)
            store.resetToStrict(scopeID: v12Scope)
            let resetPosture = store.postureSummary(for: v12Scope)
            let shortTarget = store.shortDisplayName(for: v12Scope.targetID, sshProfiles: [sampleSSH], agentVMs: [])
            let fullTarget = store.fullDisplayName(for: v12Scope.targetID, sshProfiles: [sampleSSH], agentVMs: [])
            let shortConn = store.shortDisplayName(for: v12Scope.connectionID, httpClients: [])
            let fullConn = store.fullDisplayName(for: v12Scope.connectionID, httpClients: [])
            return !customPosture.isStrict &&
                resetPosture.isStrict &&
                resetPosture.label == "Strict Default" &&
                shortTarget == "dev-linux-host" &&
                fullTarget == "dev-linux-host (tester@198.51.100.10)" &&
                shortConn == "ChatGPT Web" &&
                fullConn == "ChatGPT Web (tunnel_abcdef123456)"
        }
        if let err = check(
            v12Result &&
            ShermanAppKind.accessControl.defaultSize == CGSize(width: 840, height: 580) &&
            ShermanAppKind.settings.defaultSize == CGSize(width: 1060, height: 700),
            "v1.2.1 checks: resetToStrict restores 'Strict Default', short/full target+connection formatting, and right-sized default window sizes"
        ) { return err }

        // SettingsBundleCoordinator export, diff, apply & 0600 rollback checks
        let bundleSuiteName = "shermanst.ssconfig.app.checks.\(UUID().uuidString)"
        let bundleDefaults = UserDefaults(suiteName: bundleSuiteName)!
        let bundleTempDir = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("shermanst-ssconfig-check-\(UUID().uuidString.lowercased().prefix(8))", isDirectory: true)
        defer {
            bundleDefaults.removePersistentDomain(forName: bundleSuiteName)
            try? FileManager.default.removeItem(at: bundleTempDir)
        }
        let bundleCheckPassed: Bool = MainActor.assumeIsolated {
            let testTheme = ShermanStThemeStore(defaults: bundleDefaults)
            testTheme.themePreset = .obsidianSpatial
            let testBackdrop = BackdropStudioStore(defaults: bundleDefaults)
            let testLayout = WorkspaceLayoutStore(defaults: bundleDefaults)
            let testDesktop = ObsidianDesktopStore(defaults: bundleDefaults)
            let testScope = ScopedProfileStore(
                baseDirectoryURL: bundleTempDir.appendingPathComponent("profiles", isDirectory: true),
                migrateLegacyDefaults: false
            )
            let testAllowlist = AppAllowlistStore(defaults: bundleDefaults)
            let testPolicy = SupervisedGUIPolicyStore(defaults: bundleDefaults)
            testPolicy.vmStorageDirectoryURL = URL(fileURLWithPath: "/private/tmp/custom-vm-store", isDirectory: true)

            let rollbackURL = bundleTempDir.appendingPathComponent("settings-rollback-latest.ssconfig", isDirectory: false)
            let coordinator = SettingsBundleCoordinator(
                themeStore: testTheme,
                backdropStore: testBackdrop,
                layoutStore: testLayout,
                desktopStore: testDesktop,
                scopeStore: testScope,
                appAllowlistStore: testAllowlist,
                guiPolicyStore: testPolicy,
                rollbackFileURL: rollbackURL,
                vmRootDirectoryProvider: { bundleTempDir.appendingPathComponent("vms", isDirectory: true) },
                tccStatusProvider: { (accessibility: false, screenRecording: true) }
            )
            let checkScope = ProfileScopeID(connectionID: .claudeDesktopDefault, targetID: .localMac)
            var existingProfile = ScopedConnectionTargetProfile.strictDefault(for: checkScope)
            existingProfile.sensitiveDataGrants = [
                PersistedSensitiveGrant(
                    category: .password,
                    rootIdentifier: "folder:deadbeef",
                    pathComponents: ["vault"],
                    purpose: "test",
                    createdAt: Date(),
                    expiresAt: Date().addingTimeInterval(600)
                )
            ]
            testScope.updateProfile(existingProfile)

            guard let personalEnv = try? coordinator.exportEnvelope(mode: .personal, appVersion: "1.4.1"),
                  let presetEnv = try? coordinator.exportEnvelope(mode: .preset, appVersion: "1.4.1") else {
                return false
            }
            let grantsStripped = personalEnv.payload.profiles.first?.sensitiveDataGrants.isEmpty == true
            let presetStrippedVMPath = presetEnv.payload.displayAndVMPresets["vm.storageDirectoryPath"] == nil

            var incomingPayload = personalEnv.payload
            incomingPayload.appearancePreferences["theme.preset"] = AppThemePreset.emeraldOps.rawValue
            var expandedProfile = ScopedConnectionTargetProfile.fromPreset(.fullSupervisedDesktop, for: checkScope)
            expandedProfile.readWriteFolders = ["/private/tmp/nonexistent-ssconfig-folder-\(UUID().uuidString)"]
            incomingPayload.profiles = [expandedProfile]

            guard let incomingEnv = try? SettingsBundleCodec.buildEnvelope(
                payload: incomingPayload,
                mode: .personal,
                appVersion: "1.4.1"
            ) else {
                return false
            }

            let previewDiff = coordinator.previewImport(
                envelope: incomingEnv,
                sections: [.appearanceAndAtmosphere, .profiles],
                strategy: .merge
            )
            guard previewDiff.hasPrivilegeExpansions,
                  previewDiff.hasMissingPaths,
                  !coordinator.hasRollbackSnapshot else {
                return false
            }

            do {
                try coordinator.applyImport(
                    envelope: incomingEnv,
                    sections: [.appearanceAndAtmosphere, .profiles],
                    strategy: .merge,
                    appVersion: "1.4.1"
                )
            } catch {
                return false
            }

            let rollbackAttrs = try? FileManager.default.attributesOfItem(atPath: rollbackURL.path)
            let rollbackMode = (rollbackAttrs?[.posixPermissions] as? NSNumber)?.intValue ?? 0
            let appliedOK = coordinator.hasRollbackSnapshot
                && (rollbackMode & 0o777) == 0o600
                && testTheme.themePreset == .emeraldOps
                && testScope.profile(for: checkScope).terminalEnabled
                && coordinator.missingTCCPermissions == ["Accessibility"]

            do {
                try coordinator.restorePreviousSettings()
            } catch {
                return false
            }

            let rolledBackOK = !coordinator.hasRollbackSnapshot
                && testTheme.themePreset == .obsidianSpatial
                && !testScope.profile(for: checkScope).terminalEnabled

            return grantsStripped && presetStrippedVMPath && appliedOK && rolledBackOK
        }
        if let err = check(
            bundleCheckPassed,
            "SettingsBundleCoordinator export, secret/grant stripping, diff preview, 0600 rollback, apply, and restore verified"
        ) { return err }

        // AdminCLISocketServer: 0600 socket, LOCAL_PEERCRED/UID mismatch rejection, anti-self-escalation,
        // TerminalExecutionPolicy scrubbing, and privilegeWrite exit code 3 gate
        let scrubbedEnv = TerminalExecutionPolicy.buildSubprocessEnvironment(
            homeDirectory: NSHomeDirectory(),
            isolatedTempDirectory: "/private/tmp",
            forwardSSHAgentSocket: false,
            hostEnvironment: [
                AdminCLIProtocol.adminSocketEnvironmentKey: "/tmp/leaked-admin.sock",
                AdminCLIProtocol.localMCPSocketEnvironmentKey: "/tmp/leaked-mcp.sock",
                "OPENAI_API_KEY": "sk-secret"
            ]
        )
        if let err = check(
            scrubbedEnv[AdminCLIProtocol.adminSocketEnvironmentKey] == nil &&
            scrubbedEnv[AdminCLIProtocol.localMCPSocketEnvironmentKey] == nil &&
            scrubbedEnv["OPENAI_API_KEY"] == nil,
            "TerminalExecutionPolicy omits SHERMANST_ADMIN_SOCKET, SHERMANST_LOCAL_MCP_SOCKET, and API keys"
        ) { return err }

        let adminSockDir = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("shermanst-admin-sock-\(UUID().uuidString.lowercased().prefix(8))", isDirectory: true)
        let adminSockPath = adminSockDir.appendingPathComponent("admin-cli.sock", isDirectory: false).path
        defer { try? FileManager.default.removeItem(at: adminSockDir) }

        let adminRegistry = SupervisedTerminalProcessRegistry()
        let adminTestServer = AdminCLISocketServer(
            socketPath: adminSockPath,
            registry: adminRegistry
        )
        let startedAdminServer = adminTestServer.start()
        defer { adminTestServer.stop() }
        var adminSockStat = stat()
        let adminSockExists = lstat(adminSockPath, &adminSockStat) == 0
        let adminSockIs0600 = (adminSockStat.st_mode & S_IFMT) == S_IFSOCK && (adminSockStat.st_mode & 0o777) == 0o600
        if let err = check(
            startedAdminServer && adminSockExists && adminSockIs0600,
            "AdminCLISocketServer binds AF_UNIX socket with strict 0600 permissions"
        ) { return err }

        // Test wrong-UID server rejection over real AF_UNIX socket
        let mismatchSockPath = adminSockDir.appendingPathComponent("mismatch.sock", isDirectory: false).path
        let mismatchServer = AdminCLISocketServer(
            socketPath: mismatchSockPath,
            expectedUIDOverride: geteuid() + 12345
        )
        let mismatchStarted = mismatchServer.start()
        defer { mismatchServer.stop() }
        let mismatchClosedPromptly: Bool = {
            guard mismatchStarted else { return false }
            let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { return false }
            defer { _ = Darwin.close(fd) }
            var noSigPipe: Int32 = 1
            _ = withUnsafePointer(to: &noSigPipe) {
                setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, $0, socklen_t(MemoryLayout<Int32>.size))
            }
            var addr = sockaddr_un()
            let bytes = Array(mismatchSockPath.utf8CString)
            let len = MemoryLayout<UInt8>.size + MemoryLayout<sa_family_t>.size + bytes.count
            addr.sun_len = UInt8(len)
            addr.sun_family = sa_family_t(AF_UNIX)
            withUnsafeMutableBytes(of: &addr.sun_path) { raw in
                for (i, b) in bytes.enumerated() { raw[i] = UInt8(bitPattern: b) }
            }
            let conn = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd, $0, socklen_t(len))
                }
            }
            guard conn == 0 else { return false }
            let req = try! AdminCLIFrameCodec.encodeRequestLine(AdminCLIRequest(command: .status, callerPID: getpid()))
            _ = req.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, req.count) }
            var buf = [UInt8](repeating: 0, count: 1024)
            let n = Darwin.read(fd, &buf, buf.count)
            return n == 0
        }()
        if let err = check(
            mismatchClosedPromptly,
            "AdminCLISocketServer closes immediately when peer UID mismatches"
        ) { return err }

        // Test anti-self-escalation ancestry and privilegeWrite exit code 3 gate
        adminRegistry.register(pid: 9001)
        let ancestryParentMap: @Sendable (Int32) -> Int32? = { pid in
            switch pid {
            case 9003: return 9002
            case 9002: return 9001
            case 9001: return 1
            case 5002: return 5001
            case 5001: return 1
            default: return nil
            }
        }
        let descResult = SupervisedTerminalAncestryInspector.inspect(
            peerPID: 9003,
            supervisedPIDs: adminRegistry.activePIDs(),
            parentPIDProvider: ancestryParentMap
        )
        let cleanResult = SupervisedTerminalAncestryInspector.inspect(
            peerPID: 5002,
            supervisedPIDs: adminRegistry.activePIDs(),
            parentPIDProvider: ancestryParentMap
        )
        let unresolvedResult = SupervisedTerminalAncestryInspector.inspect(
            peerPID: 7777,
            supervisedPIDs: adminRegistry.activePIDs(),
            parentPIDProvider: ancestryParentMap
        )

        final class AdminCheckBox: @unchecked Sendable {
            var done = false
            var result = false
        }
        let adminBox = AdminCheckBox()
        let adminCheckSuite = "shermanst.admin.checks.\(UUID().uuidString)"
        let ud = UserDefaults(suiteName: adminCheckSuite)!
        defer { ud.removePersistentDomain(forName: adminCheckSuite) }
        let tempRoot = adminSockDir.appendingPathComponent("runtime", isDirectory: true)
        let deps = AdminCLIRuntimeDeps()
        deps.scopeStore = ScopedProfileStore(baseDirectoryURL: tempRoot.appendingPathComponent("profiles", isDirectory: true), migrateLegacyDefaults: false)
        deps.guiPolicyStore = SupervisedGUIPolicyStore(defaults: ud)
        deps.coordinator = SettingsBundleCoordinator(
            themeStore: ShermanStThemeStore(defaults: ud),
            backdropStore: BackdropStudioStore(defaults: ud),
            layoutStore: WorkspaceLayoutStore(defaults: ud),
            scopeStore: deps.scopeStore,
            appAllowlistStore: AppAllowlistStore(defaults: ud),
            guiPolicyStore: deps.guiPolicyStore,
            rollbackFileURL: tempRoot.appendingPathComponent("rollback.ssconfig", isDirectory: false)
        )
        deps.confirmationModel = AdminPrivilegedConfirmationModel()

        Task { @MainActor in
            let deniedPause = await AdminCLISocketServer.executeRequest(
                AdminCLIRequest(command: .pause, callerPID: 1),
                kernelPeerPID: 9003,
                registry: adminRegistry,
                parentPIDProvider: ancestryParentMap,
                strictAncestryMode: true,
                deps: deps
            )
            let deniedConfigSet = await AdminCLISocketServer.executeRequest(
                AdminCLIRequest(command: .configSet, arguments: ["key": "theme.preset", "value": "emerald_ops"], callerPID: 1),
                kernelPeerPID: 9003,
                registry: adminRegistry,
                parentPIDProvider: ancestryParentMap,
                strictAncestryMode: true,
                deps: deps
            )
            let cleanStatus = await AdminCLISocketServer.executeRequest(
                AdminCLIRequest(command: .status, callerPID: 5002),
                kernelPeerPID: 5002,
                registry: adminRegistry,
                parentPIDProvider: ancestryParentMap,
                strictAncestryMode: true,
                deps: deps
            )
            let cleanCosmeticSet = await AdminCLISocketServer.executeRequest(
                AdminCLIRequest(command: .configSet, arguments: ["key": "theme.preset", "value": "emerald_ops"], callerPID: 5002),
                kernelPeerPID: 5002,
                registry: adminRegistry,
                parentPIDProvider: ancestryParentMap,
                strictAncestryMode: true,
                deps: deps
            )
            let privDeniedNoUI = await AdminCLISocketServer.executeRequest(
                AdminCLIRequest(command: .configSet, arguments: ["key": "gui.sessionDurationSeconds", "value": "600"], callerPID: 5002),
                kernelPeerPID: 5002,
                registry: adminRegistry,
                parentPIDProvider: ancestryParentMap,
                strictAncestryMode: true,
                deps: deps
            )
            adminBox.result = deniedPause.exitCode == .denied &&
                deniedConfigSet.exitCode == .denied &&
                cleanStatus.exitCode == .ok &&
                cleanCosmeticSet.exitCode == .ok &&
                privDeniedNoUI.exitCode == .confirmationRequired
            adminBox.done = true
        }
        let spinDeadline = Date().addingTimeInterval(5.0)
        while !adminBox.done && Date() < spinDeadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        let adminDispatchCheck = adminBox.done && adminBox.result

        if let err = check(
            descResult == .descendsFromSupervisedTerminal(matchedPID: 9001) &&
            cleanResult == .clean &&
            { if case .unresolved = unresolvedResult { return true }; return false }() &&
            adminDispatchCheck,
            "AdminCLISocketServer anti-self-escalation, clean routing, and privilege confirmation gating verified"
        ) { return err }

        // Real `shermanst` binary E2E over live 0600 AF_UNIX socket verifying exit codes 0, 1, 2, 3
        if let cliURL = SettingsBundleCoordinator.bundledCLIHelperURL {
            let cliE2ESockPath = adminSockDir.appendingPathComponent("cli-e2e.sock", isDirectory: false).path
            let cliE2EServer = AdminCLISocketServer(
                socketPath: cliE2ESockPath,
                registry: SupervisedTerminalProcessRegistry(),
                runtimeDeps: deps
            )
            let cliStarted = cliE2EServer.start()
            defer { cliE2EServer.stop() }

            func runCLI(_ args: [String]) -> (status: Int32, stdout: String, stderr: String) {
                let p = Process()
                p.executableURL = cliURL
                p.arguments = args
                let outPipe = Pipe()
                let errPipe = Pipe()
                p.standardOutput = outPipe
                p.standardError = errPipe
                p.standardInput = FileHandle.nullDevice
                do {
                    try p.run()
                    let deadline = Date().addingTimeInterval(5.0)
                    while p.isRunning && Date() < deadline {
                        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
                    }
                    if p.isRunning {
                        p.terminate()
                        return (-2, "", "Timed out waiting for shermanst")
                    }
                    let out = String(decoding: outPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                    let err = String(decoding: errPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                    return (p.terminationStatus, out, err)
                } catch {
                    return (-1, "", error.localizedDescription)
                }
            }

            let helpRes = runCLI(["--help"])
            let statusRes = runCLI(["--json", "--socket", cliE2ESockPath, "status"])
            let badCmdRes = runCLI(["--socket", cliE2ESockPath, "unknown-verb"])
            let secretRes = runCLI(["--socket", cliE2ESockPath, "config", "get", "tunnel.secret"])
            let confirmReqRes = runCLI(["--socket", cliE2ESockPath, "config", "set", "gui.sessionDurationSeconds", "600"])

            if let err = check(
                cliStarted &&
                helpRes.status == 0 &&
                helpRes.stdout.contains("Usage: shermanst") &&
                statusRes.status == 0 &&
                statusRes.stdout.contains("\"exit_code\" : 0") &&
                badCmdRes.status == 1 &&
                secretRes.status == 2 &&
                confirmReqRes.status == 3,
                "Real shermanst CLI binary E2E verified exit codes 0, 1, 2, and 3 over 0600 AF_UNIX socket"
            ) { return err }
        }

        // Idea 5 Phase 1: StubLocalPolicyBroker -> PolicyProposalValidator -> SettingsBundleCoordinator apply + rollback
        final class NLBrokerCheckBox: @unchecked Sendable {
            var done = false
            var passed = false
            var failureDetail = "timed out"
        }
        let nlBox = NLBrokerCheckBox()
        let nlScope = ProfileScopeID(connectionID: .claudeDesktopDefault, targetID: .localMac)
        let nlFolder = adminSockDir.appendingPathComponent("nl-demo-folder", isDirectory: true)
        try? FileManager.default.createDirectory(at: nlFolder, withIntermediateDirectories: true)

        let stubBroker = StubLocalPolicyBroker { _, ctx in
            PolicyProposal(
                summary: "Allow Claude Desktop read-only access to nl-demo-folder.",
                connectionIDRaw: ctx.defaultConnectionIDRaw ?? ctx.connectionIDs.first,
                targetIDRaw: ctx.defaultTargetIDRaw ?? ctx.targetIDs.first,
                starterPresetRaw: ProfileStarterPreset.readOnlySafe.rawValue,
                terminalEnabled: false,
                readOnlyFolders: [nlFolder.path],
                appearancePreferences: [
                    "theme.accentPalette": "teal",
                    "api.token": "must-strip"
                ]
            )
        }
        let nlScopeStore = deps.scopeStore
        let nlCoordinator = deps.coordinator
        Task { @MainActor in
            let nlContext = nlCoordinator.buildPolicyProposalContext(
                scopeStore: nlScopeStore,
                activeConnectionIDRaw: nlScope.connectionID.rawValue,
                activeTargetIDRaw: nlScope.targetID.rawValue
            )
            do {
                let proposal = try await stubBroker.propose(request: "read only access to nl-demo-folder", context: nlContext)
                let currentPayload = nlCoordinator.collectCurrentPayload()
                let validation = PolicyProposalValidator.validate(
                    proposal: proposal,
                    current: currentPayload,
                    context: nlContext
                )
                guard validation.isValid,
                      validation.payloadDelta.appearancePreferences["api.token"] == nil,
                      !validation.diff.isEmpty else {
                    nlBox.failureDetail = "validation invalid: \(validation.rejectedReason ?? "empty diff")"
                    nlBox.done = true
                    return
                }
                let envelope = try SettingsBundleCodec.buildEnvelope(
                    payload: validation.payloadDelta,
                    mode: .personal,
                    appVersion: "1.4.1"
                )
                try nlCoordinator.applyImport(
                    envelope: envelope,
                    sections: [.appearanceAndAtmosphere, .profiles],
                    strategy: .merge
                )
                let appliedFolders = nlScopeStore.profile(for: nlScope).readOnlyFolders
                let afterApply = appliedFolders == [nlFolder.standardizedFileURL.path]
                try nlCoordinator.restorePreviousSettings()
                let restoredFolders = nlScopeStore.profile(for: nlScope).readOnlyFolders
                let afterRestore = restoredFolders.isEmpty
                nlBox.passed = afterApply && afterRestore
                nlBox.failureDetail = "afterApply=\(afterApply) (\(appliedFolders)), afterRestore=\(afterRestore) (\(restoredFolders))"
            } catch {
                nlBox.passed = false
                nlBox.failureDetail = "threw: \(error)"
            }
            nlBox.done = true
        }
        let nlDeadline = Date().addingTimeInterval(5.0)
        while !nlBox.done && Date() < nlDeadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        if let err = check(
            nlBox.done && nlBox.passed,
            "StubLocalPolicyBroker -> PolicyProposalValidator -> SettingsBundleCoordinator apply and rollback verified (\(nlBox.failureDetail))"
        ) { return err }

        // Hybrid Layer 1 + NaturalLanguageSetupSheetModel E2E (NL-01..NL-08)
        let hybridBox = NLBrokerCheckBox()
        let hybridBroker = HybridLocalPolicyBroker(
            fallbackBroker: UnavailableLocalPolicyBroker(reason: "Test fallback disabled")
        )
        Task { @MainActor in
            let sheetModel = NaturalLanguageSetupSheetModel(broker: hybridBroker)
            let initialScopeEmpty = sheetModel.activeConnectionIDRaw == nil
                && sheetModel.activeTargetIDRaw == nil
                && sheetModel.activeScopeDisplayLabel == nil

            sheetModel.promptText = "Pause the Atmosphere background animation."
            await sheetModel.generate(coordinator: nlCoordinator, scopeStore: nlScopeStore)
            let pausedOK = sheetModel.translationSource == .deterministic
                && sheetModel.validationResult?.isValid == true
                && sheetModel.validationResult?.diff.items.count == 1
                && sheetModel.activeScopeDisplayLabel == nil
                && sheetModel.validationResult?.diff.hasPrivilegeExpansions == false

            sheetModel.clearConversation()
            let clearedOK = sheetModel.promptText.isEmpty
                && sheetModel.conversationHistory.isEmpty
                && sheetModel.activeConnectionIDRaw == nil
                && sheetModel.activeTargetIDRaw == nil
                && sheetModel.activeScopeDisplayLabel == nil
                && sheetModel.proposal == nil
                && sheetModel.validationResult == nil

            hybridBox.passed = initialScopeEmpty && pausedOK && clearedOK
            hybridBox.failureDetail = "initialEmpty=\(initialScopeEmpty), pausedOK=\(pausedOK), clearedOK=\(clearedOK)"
            hybridBox.done = true
        }
        let hybridDeadline = Date().addingTimeInterval(5.0)
        while !hybridBox.done && Date() < hybridDeadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        if let err = check(
            hybridBox.done && hybridBox.passed,
            "HybridLocalPolicyBroker + NaturalLanguageSetupSheetModel E2E verified (\(hybridBox.failureDetail))"
        ) { return err }

        // v1.4.1: AssistantSessionModel card lifecycle (pending -> applied -> reverted, discarded, superseded)
        // + AssistantPreferencesStore unbound shortcut + ObsidianFloatingWindowController invariants.
        let assistantBox = NLBrokerCheckBox()
        let assistantSuiteName = "shermanst.assistant.checks.\(UUID().uuidString)"
        let assistantDefaults = UserDefaults(suiteName: assistantSuiteName)!
        assistantDefaults.removePersistentDomain(forName: assistantSuiteName)
        defer { assistantDefaults.removePersistentDomain(forName: assistantSuiteName) }

        Task { @MainActor in
            let prefs = AssistantPreferencesStore(defaults: assistantDefaults)
            let defaultUnbound = (prefs.customHotkey == nil && prefs.effectiveHotkeyDisplaySymbol == "Unbound")
            let defaultStayOpen = prefs.miniAssistantStayOpenAfterApply && prefs.showMenuBarAssistantIcon
            let recorded = CustomRecordedShortcut(keyCode: 0x00, modifierFlags: [.control, .option])
            prefs.updateCustomHotkey(recorded)
            let prefsReloaded = AssistantPreferencesStore(defaults: assistantDefaults)
            let hotkeyPersisted = (prefsReloaded.customHotkey == recorded)

            let session = AssistantSessionModel(broker: hybridBroker, preferencesStore: prefs)
            let startersOK = (AssistantSessionModel.starterPrompts.count == 4)

            // 1. Send prompt A creating pending card A, then send prompt B -> card A becomes superseded.
            session.promptText = "Pause the Atmosphere background animation."
            await session.sendPrompt(coordinator: nlCoordinator, scopeStore: nlScopeStore)
            let firstMsgID = session.messages.last?.id
            let firstPending = session.messages.last?.card?.status == .pending

            session.promptText = "Turn off telemetry reactivity."
            await session.sendPrompt(coordinator: nlCoordinator, scopeStore: nlScopeStore)
            let secondMsgID = session.messages.last?.id
            let firstSuperseded = session.messages.first(where: { $0.id == firstMsgID })?.card?.status == .superseded
            let secondPending = session.messages.last?.card?.status == .pending

            // 2. Apply card B -> status becomes .applied; revert card B -> .reverted.
            let appliedB = secondMsgID.map { session.applyCard(messageID: $0, coordinator: nlCoordinator) } ?? false
            let statusAppliedB = secondMsgID.flatMap { id in session.messages.first(where: { $0.id == id })?.card?.status } == .applied
            let revertedB = secondMsgID.map { session.revertCard(messageID: $0, coordinator: nlCoordinator) } ?? false
            let statusRevertedB = secondMsgID.flatMap { id in session.messages.first(where: { $0.id == id })?.card?.status } == .reverted

            // 3. Send prompt C -> discard card C -> .discarded; clearConversation wipes everything.
            session.promptText = "Pause the Atmosphere background animation."
            await session.sendPrompt(coordinator: nlCoordinator, scopeStore: nlScopeStore)
            let thirdMsgID = session.messages.last?.id
            if let thirdMsgID { session.discardCard(messageID: thirdMsgID) }
            let statusDiscardedC = thirdMsgID.flatMap { id in session.messages.first(where: { $0.id == id })?.card?.status } == .discarded

            session.clearConversation()
            let sessionCleared = session.messages.isEmpty && session.activeConnectionIDRaw == nil && session.activeTargetIDRaw == nil

            // 4. Verify real always-on-top resizable non-blocking floating window setup.
            let floatID = "check-floating-\(UUID().uuidString)"
            ObsidianFloatingWindowRegistry.shared.present(
                id: floatID,
                title: "Test Floating Window",
                symbolName: "sparkles",
                defaultSize: CGSize(width: 420, height: 320),
                minSize: CGSize(width: 320, height: 240)
            ) { _ in
                Text("Floating Content")
            }
            let winCtrl = ObsidianFloatingWindowRegistry.shared.controller(for: floatID)
            let win = winCtrl?.window
            let wasOpen = ObsidianFloatingWindowRegistry.shared.isOpen(floatID)
            let hasWin = (win != nil)
            let defaultScopedLevelOK = (win?.level == .normal && winCtrl?.pinOverAllApps == false)
            winCtrl?.pinOverAllApps = true
            let pinnedLevelOK = (win?.level == .floating)
            winCtrl?.pinOverAllApps = false
            let unpinnedLevelOK = (win?.level == .normal)
            let levelOK = defaultScopedLevelOK && pinnedLevelOK && unpinnedLevelOK
            let resizableOK = (win?.styleMask.contains(.resizable) == true)
            let closableOK = (win?.styleMask.contains(.closable) == true)
            let minSizeOK = (win?.minSize == CGSize(width: 320, height: 240))
            let floatingOK = hasWin && levelOK && resizableOK && closableOK && minSizeOK && wasOpen
            ObsidianFloatingWindowRegistry.shared.close(id: floatID)
            let closedOK = !ObsidianFloatingWindowRegistry.shared.isOpen(floatID)

            let miniController = MiniAssistantWindowController.shared
            let dockHasAssistantNextToSettings = {
                guard let group = ShermanAppKind.pinnedDockGroups.last,
                      let assistantIdx = group.firstIndex(of: .assistant),
                      let settingsIdx = group.firstIndex(of: .settings) else {
                    return false
                }
                return assistantIdx + 1 == settingsIdx
            }()

            assistantBox.passed = defaultUnbound && defaultStayOpen && hotkeyPersisted && startersOK
                && firstPending && firstSuperseded && secondPending
                && appliedB && statusAppliedB && revertedB && statusRevertedB
                && statusDiscardedC && sessionCleared
                && floatingOK && closedOK && dockHasAssistantNextToSettings
                && (miniController.isVisible == false)
            assistantBox.failureDetail = "unbound=\(defaultUnbound), hotkeyPersisted=\(hotkeyPersisted), superseded=\(firstSuperseded), applied=\(appliedB), reverted=\(revertedB), discarded=\(statusDiscardedC), floating=\(floatingOK) [win=\(hasWin),lvl=\(levelOK),res=\(resizableOK),cls=\(closableOK),min=\(String(describing: win?.minSize)),open=\(wasOpen)], closed=\(closedOK), dock=\(dockHasAssistantNextToSettings)"
            assistantBox.done = true
        }
        let assistantDeadline = Date().addingTimeInterval(5.0)
        while !assistantBox.done && Date() < assistantDeadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        if let err = check(
            assistantBox.done && assistantBox.passed,
            "AssistantSessionModel card lifecycle, AssistantPreferencesStore, Dock order & Floating Window checks verified (\(assistantBox.failureDetail))"
        ) { return err }

        // CON-02 & WIN-01: Windows Guest Agent C# 5 compatibility + lock curtain dismiss handler
        let winAgentSource = WindowsGuestAgentScript.scriptSource
        let hasCSharp5Cast = winAgentSource.contains("byte[] b = val as byte[];")
        let hasNoCSharp7Pattern = !winAgentSource.contains("(val is byte[] b)")
        let hasCurtainDismiss = winAgentSource.contains("display.dismiss_curtain")
        if let err = check(
            hasCSharp5Cast && hasNoCSharp7Pattern && hasCurtainDismiss,
            "WindowsGuestAgentScript uses C# 5 compatible byte[] cast and exposes display.dismiss_curtain"
        ) { return err }

        // LIN-01: Linux Guest Agent Wayland rotation, cached capture, wtype hotkeys & ydotool install
        let linuxAgentSource = LinuxGuestAgentScript.scriptSource
        let hasWaylandRotation = linuxAgentSource.contains("probe_wlroots_output_geometry")
            && linuxAgentSource.contains("remap_pointer_for_rotation")
            && linuxAgentSource.contains("_build_wtype_hotkey_cmd")
            && linuxAgentSource.contains("wayland.install_ydotool")
        if let err = check(
            hasWaylandRotation,
            "LinuxGuestAgentScript includes wlroots rotation normalization, wtype hotkeys, and wayland.install_ydotool"
        ) { return err }

        // UI-03, AS-02, AS-04 verification on MainActor
        final class V14FixBox: @unchecked Sendable {
            var done = false
            var passed = false
            var detail = ""
        }
        let v14Box = V14FixBox()
        Task { @MainActor in
            // UI-03: Aurora Border Preferences persistence
            let auroraSuite = "shermanst.aurora.\(UUID().uuidString)"
            let auroraDefaults = UserDefaults(suiteName: auroraSuite)!
            defer { auroraDefaults.removePersistentDomain(forName: auroraSuite) }
            let auroraStore = AssistantPreferencesStore(defaults: auroraDefaults)
            let auroraDefaultsOK = auroraStore.auroraBorderEnabled == true
                && auroraStore.auroraBorderPreset == .cyanTeal
                && auroraStore.auroraAnimateBorder == true
            auroraStore.auroraBorderPreset = .auroraViolet
            auroraStore.auroraAnimateBorder = false
            let auroraReload = AssistantPreferencesStore(defaults: auroraDefaults)
            let auroraPersistedOK = auroraReload.auroraBorderPreset == .auroraViolet && auroraReload.auroraAnimateBorder == false

            // AS-02: Kill-Switch clear & reset semantics
            let killSuite = "shermanst.kill.\(UUID().uuidString)"
            let killDefaults = UserDefaults(suiteName: killSuite)!
            defer { killDefaults.removePersistentDomain(forName: killSuite) }
            let killPolicy = SupervisedGUIPolicyStore(defaults: killDefaults)
            let defaultEnabledOK = killPolicy.isKillSwitchHotkeyEnabled && killPolicy.effectiveKillSwitchShortcutForMatching != nil
            killPolicy.clearKillSwitchShortcut()
            let clearedOK = !killPolicy.isKillSwitchHotkeyEnabled
                && killPolicy.effectiveKillSwitchShortcutForMatching == nil
                && killPolicy.effectiveKillSwitchDisplaySymbol == "Off"
            killPolicy.resetKillSwitchToDefault()
            let resetOK = killPolicy.isKillSwitchHotkeyEnabled
                && killPolicy.effectiveKillSwitchShortcutForMatching == killPolicy.effectiveKillSwitchShortcut

            // AS-04: Manual duration (Hours/Days) & custom budget bidirectional sync + .ssconfig export
            let customSuite = "shermanst.as04.\(UUID().uuidString)"
            let customDefaults = UserDefaults(suiteName: customSuite)!
            defer { customDefaults.removePersistentDomain(forName: customSuite) }
            let customDir = FileManager.default.temporaryDirectory.appendingPathComponent("shermanst-as04-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: customDir) }
            let customScopeStore = ScopedProfileStore(
                baseDirectoryURL: customDir,
                migrateLegacyDefaults: false
            )
            let customScopeState = ProfileScopeUIState(
                defaults: customDefaults,
                initialConnectionID: ConnectionID(kind: .claudeDesktop),
                initialTargetID: .localMac
            )
            let secModel = SecuritySettingsModel(scopeStore: customScopeStore, scopeState: customScopeState)
            secModel.customTerminalDurationValueText = "2"
            secModel.setCustomTerminalDurationUnit(.hours)
            secModel.customTerminalBudgetText = "75"
            let termAppliedOK = secModel.applyCustomTerminalBudgetFromInput()
            let termProfileSaved = customScopeStore.profile(for: customScopeState.selectedScopeID)
            let termRoundTripOK = termAppliedOK
                && termProfileSaved.terminalSessionDuration == 7200
                && termProfileSaved.terminalCommandBudget == 75
                && secModel.selectedTerminalDurationPreset == nil
                && secModel.selectedTerminalBudgetPreset == nil

            let guiModel = AppsSettingsModel(
                guiPolicyStore: SupervisedGUIPolicyStore(defaults: customDefaults),
                scopeStore: customScopeStore,
                scopeState: customScopeState
            )
            guiModel.customGUIDurationValueText = "1"
            guiModel.setCustomGUIDurationUnit(.days)
            guiModel.customGUIBudgetText = "42"
            let guiAppliedOK = guiModel.applyCustomGUIBudgetFromInput()
            let guiProfileSaved = customScopeStore.profile(for: customScopeState.selectedScopeID)
            let guiRoundTripOK = guiAppliedOK
                && guiProfileSaved.guiSessionDuration == 86_400
                && guiProfileSaved.guiActionBudget == 42
                && guiModel.selectedGUIDurationPreset == nil

            let customBundle = SettingsBundleCoordinator(
                scopeStore: customScopeStore,
                guiPolicyStore: SupervisedGUIPolicyStore(defaults: customDefaults),
                rollbackFileURL: customDir.appendingPathComponent("rollback.ssconfig", isDirectory: false)
            ).collectCurrentPayload()
            let exportedCustomProfile = customBundle.profiles.first { $0.scopeID == customScopeState.selectedScopeID }
            let ssconfigCustomOK = exportedCustomProfile?.terminalSessionDuration == 7200
                && exportedCustomProfile?.terminalCommandBudget == 75
                && exportedCustomProfile?.guiSessionDuration == 86_400
                && exportedCustomProfile?.guiActionBudget == 42

            // UI-06: Spatial Canvas removed cleanly & legacy saved values migrate safely to Obsidian Desktop
            let modesOnlyTwo = WorkspaceCanvasMode.allCases == [.obsidianDesktop, .classicSplit]
            let legacyModeData = Data("\"spatial_canvas\"".utf8)
            let decodedLegacyMode = try? JSONDecoder().decode(WorkspaceCanvasMode.self, from: legacyModeData)
            let legacyDefaultsSuite = "shermanst.legacycanvas.\(UUID().uuidString)"
            let legacyDefaults = UserDefaults(suiteName: legacyDefaultsSuite)!
            defer { legacyDefaults.removePersistentDomain(forName: legacyDefaultsSuite) }
            legacyDefaults.set(true, forKey: WorkspaceLayoutStore.didMigrateToObsidianDesktopKey)
            legacyDefaults.set("spatial_canvas", forKey: WorkspaceLayoutStore.canvasModeKey)
            let migratedLayoutStore = WorkspaceLayoutStore(defaults: legacyDefaults)
            let layoutFallbackOK = modesOnlyTwo
                && decodedLegacyMode == .obsidianDesktop
                && migratedLayoutStore.canvasMode == .obsidianDesktop
                && abs(migratedLayoutStore.classicSplitMainFraction - 0.62) < 0.001

            v14Box.passed = auroraDefaultsOK && auroraPersistedOK
                && defaultEnabledOK && clearedOK && resetOK
                && termRoundTripOK && guiRoundTripOK && ssconfigCustomOK
                && layoutFallbackOK
            v14Box.detail = "aurora=\(auroraDefaultsOK && auroraPersistedOK), killSwitch=\(defaultEnabledOK && clearedOK && resetOK), term=\(termRoundTripOK), gui=\(guiRoundTripOK), ssconfig=\(ssconfigCustomOK), ui06=\(layoutFallbackOK)"
            v14Box.done = true
        }
        let v14Deadline = Date().addingTimeInterval(5.0)
        while !v14Box.done && Date() < v14Deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        if let err = check(
            v14Box.done && v14Box.passed,
            "UI-03 Aurora, AS-02 Kill-Switch Clear/Reset & AS-04 Custom Duration/Budget verified (\(v14Box.detail))"
        ) { return err }

        // UI-08 & UI-09: Obsidian Desktop window opacity reset + .ssconfig backup/restore & LiveScreenFeed host/virtual alignment
        final class UI0809CheckBox: @unchecked Sendable {
            var done = false
            var passed = false
            var detail = ""
        }
        let ui08Box = UI0809CheckBox()
        Task { @MainActor in
            let uiSuite = "shermanst.ui08.\(UUID().uuidString)"
            let uiDefaults = UserDefaults(suiteName: uiSuite)!
            defer { uiDefaults.removePersistentDomain(forName: uiSuite) }
            let uiDir = FileManager.default.temporaryDirectory.appendingPathComponent("shermanst-ui08-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: uiDir) }

            let desktopA = ObsidianDesktopStore(defaults: uiDefaults)
            guard let targetWindow = desktopA.windows.first(where: { $0.appKind == .liveScreenFeed }) ?? desktopA.windows.first else {
                ui08Box.passed = false
                ui08Box.detail = "missing default window"
                ui08Box.done = true
                return
            }

            // 1. Set window opacity to minimum edge (0.35 -> stored in rememberedOpacities)
            desktopA.setWindowOpacity(0.35, for: targetWindow.id)
            let updatedLow = desktopA.windows.first(where: { $0.id == targetWindow.id })
            let exportedDict = desktopA.exportRememberedOpacities()
            let lowOpacitySavedOK = abs((updatedLow?.opacity ?? 1.0) - 0.35) < 0.001
                && abs((exportedDict[targetWindow.appKind.rawValue] ?? 1.0) - 0.35) < 0.001

            // 2. .ssconfig export includes desktop.rememberedOpacities
            let coordA = SettingsBundleCoordinator(
                desktopStore: desktopA,
                rollbackFileURL: uiDir.appendingPathComponent("rollbackA.ssconfig", isDirectory: false)
            )
            let bundleA = coordA.collectCurrentPayload()
            let encodedOpacities = bundleA.appearancePreferences["desktop.rememberedOpacities"] ?? ""
            let exportIncludedOK = encodedOpacities.contains(targetWindow.appKind.rawValue)

            // 3. Reset Window Opacity restores all windows + clears rememberedOpacities
            desktopA.resetAllWindowOpacities()
            let resetWindow = desktopA.windows.first(where: { $0.id == targetWindow.id })
            let resetOK = abs((resetWindow?.opacity ?? 0.0) - ObsidianDesktopStore.defaultWindowOpacity) < 0.001
                && desktopA.rememberedOpacities.isEmpty
                && desktopA.windows.allSatisfy { abs($0.opacity - ObsidianDesktopStore.defaultWindowOpacity) < 0.001 }

            // 4. .ssconfig import restores rememberedOpacities cleanly onto a fresh store
            let uiSuiteB = "shermanst.ui08b.\(UUID().uuidString)"
            let uiDefaultsB = UserDefaults(suiteName: uiSuiteB)!
            defer { uiDefaultsB.removePersistentDomain(forName: uiSuiteB) }
            let desktopB = ObsidianDesktopStore(defaults: uiDefaultsB)
            let coordB = SettingsBundleCoordinator(
                desktopStore: desktopB,
                rollbackFileURL: uiDir.appendingPathComponent("rollbackB.ssconfig", isDirectory: false)
            )
            coordB.applyAppearancePreferences(["desktop.rememberedOpacities": encodedOpacities])
            let restoredWin = desktopB.windows.first(where: { $0.appKind == targetWindow.appKind })
            let importRestoredOK = abs((restoredWin?.opacity ?? 1.0) - 0.35) < 0.001
                && abs((desktopB.rememberedOpacities[targetWindow.appKind.rawValue] ?? 1.0) - 0.35) < 0.001

            // 5. UI-09: Verify BackgroundAppSessionManager shared state compatibility + View construction
            let bgApps = BackgroundAppSessionManager.shared.runningSelectableApps()
            let vdm = VirtualDisplayManager(policyStore: SupervisedGUIPolicyStore(defaults: uiDefaults))
            let previewModel = LiveScreenPreviewModel()
            _ = BackgroundAppControlsInlineView(
                backgroundAppSession: .shared,
                virtualDisplayManager: vdm,
                isVirtualMode: false
            )
            _ = SharedHostMacCanvasView(
                backgroundAppSession: .shared,
                screenPreviewModel: previewModel
            )

            ui08Box.passed = lowOpacitySavedOK && exportIncludedOK && resetOK && importRestoredOK && bgApps.count >= 0
            ui08Box.detail = "lowOpacity=\(lowOpacitySavedOK), export=\(exportIncludedOK), reset=\(resetOK), importRestored=\(importRestoredOK)"
            ui08Box.done = true
        }
        let ui08Deadline = Date().addingTimeInterval(5.0)
        while !ui08Box.done && Date() < ui08Deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        if let err = check(
            ui08Box.done && ui08Box.passed,
            "UI-08 Window Opacity Reset + .ssconfig Backup/Restore & UI-09 Shared Background Viewport verified (\(ui08Box.detail))"
        ) { return err }

        // Guest Agent Fixes: Windows C# 5 Hotkey/CLIXML + Raspberry Pi Wayland capture resilience & wtype
        let winSrc = WindowsGuestAgentScript.scriptSource
        let hasHotkeyStringArray = winSrc.contains("NativeWin32.Hotkey(new string[]")
        let hasFixedListHotkeys = winSrc.contains(#"NativeWin32.Hotkey(new List<string> { "space" })"#)
            && winSrc.contains(#"NativeWin32.Hotkey(new List<string> { "return" })"#)
        let csStartMarker = "$CSharpSource = @'\n"
        let csEndMarker = "\n'@"
        var cs6PlusLeak = false
        if let startRange = winSrc.range(of: csStartMarker),
           let endRange = winSrc.range(of: csEndMarker, range: startRange.upperBound..<winSrc.endIndex) {
            let csBody = String(winSrc[startRange.upperBound..<endRange.lowerBound])
            let forbiddenPatterns = [
                #"\?\."#,
                #"\?\["#,
                #"\$""#,
                #"\bnameof\s*\("#,
                #"\busing\s+static\b"#,
                #"\{\s*get\s*;\s*(?:set\s*;)?\s*\}\s*="#,
                #"\b(?:public|private|internal|protected|override|static)\b[^;\n{]*=>"#
            ]
            for pat in forbiddenPatterns {
                if let regex = try? NSRegularExpression(pattern: pat),
                   regex.firstMatch(in: csBody, range: NSRange(csBody.startIndex..<csBody.endIndex, in: csBody)) != nil {
                    cs6PlusLeak = true
                    break
                }
            }
        } else {
            cs6PlusLeak = true
        }
        if let err = check(
            !hasHotkeyStringArray && hasFixedListHotkeys && !cs6PlusLeak,
            "Windows C# 5 compatibility: Hotkey uses List<string> and zero C# 6+ syntax patterns exist"
        ) { return err }

        let sampleCLIXML = """
        #< CLIXML
        <Objs Version="1.1.0.1" xmlns="http://schemas.microsoft.com/powershell/2004/04"><S S="Error">Add-Type : (1905) Cannot convert from 'string[]' to 'System.Collections.Generic.List&lt;string&gt;'_x000D__x000A_</S><S S="Error">At line:1950 char:1_x000D__x000A_</S></Objs>
        """
        let sanitizedCLIXML = SSHGuestTransport.sanitizePowerShellCLIXML(sampleCLIXML)
        let classifiedCLIXML = SSHGuestTransport.classifySSHFailure(stderr: sampleCLIXML, exitCode: 1)
        let clixmlDecodedOK = !sanitizedCLIXML.contains("<Objs")
            && !sanitizedCLIXML.contains("<S ")
            && !sanitizedCLIXML.contains("_x000D__x000A_")
            && sanitizedCLIXML.contains("Cannot convert from 'string[]' to 'System.Collections.Generic.List<string>'")
            && classifiedCLIXML.code == .agentUnreachable
            && !classifiedCLIXML.message.contains("<Objs")
        if let err = check(
            clixmlDecodedOK,
            "SSHGuestTransport decodes PowerShell CLIXML stderr into readable AGENT_UNREACHABLE diagnostics"
        ) { return err }

        let linuxSrc = LinuxGuestAgentScript.scriptSource
        let linuxWaylandMarkersOK = linuxSrc.contains("def probe_wayland_wlroots_readiness(")
            && linuxSrc.contains("def classify_wayland_grim_error(")
            && linuxSrc.contains("WAYLAND_SOCKET_UNAVAILABLE")
            && linuxSrc.contains("WAYLAND_OUTPUT_UNAVAILABLE")
            && linuxSrc.contains("GRIM_BINARY_MISSING")
            && linuxSrc.contains("GRIM_TIMEOUT")
            && linuxSrc.contains("wayland.install_wtype")
        let tmpLinuxURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("shermanst-linux-selftest-\(UUID().uuidString).py", isDirectory: false)
        defer { try? FileManager.default.removeItem(at: tmpLinuxURL) }
        var linuxSelfTestOK = false
        if (try? Data(linuxSrc.utf8).write(to: tmpLinuxURL)) != nil {
            let pyProc = Process()
            pyProc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            pyProc.arguments = [tmpLinuxURL.path, "--self-test"]
            if (try? pyProc.run()) != nil {
                pyProc.waitUntilExit()
                linuxSelfTestOK = (pyProc.terminationStatus == 0)
            }
        }
        if let err = check(
            linuxWaylandMarkersOK && linuxSelfTestOK,
            "Linux Guest Agent Wayland resilience, wtype helper, and --self-test passed"
        ) { return err }

        // Dark / Light / System Appearance Mode persistence, preferredColorScheme & .ssconfig round-trip
        final class AppearanceCheckBox: @unchecked Sendable {
            var done = false
            var passed = false
            var detail = ""
        }
        let appBox = AppearanceCheckBox()
        Task { @MainActor in
            let suiteA = "shermanst.appearanceA.\(UUID().uuidString)"
            let defaultsA = UserDefaults(suiteName: suiteA)!
            defer { defaultsA.removePersistentDomain(forName: suiteA) }
            let suiteB = "shermanst.appearanceB.\(UUID().uuidString)"
            let defaultsB = UserDefaults(suiteName: suiteB)!
            defer { defaultsB.removePersistentDomain(forName: suiteB) }
            let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("shermanst-appearance-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: tmpDir) }

            let storeA = ShermanStThemeStore(defaults: defaultsA)
            let defaultDarkOK = storeA.appearanceMode == .dark && storeA.preferredColorScheme == .dark
            storeA.appearanceMode = .light
            let lightOK = storeA.preferredColorScheme == .light && AppAppearanceMode.light.nsAppearance?.name == .aqua
            storeA.appearanceMode = .system
            let systemOK = storeA.preferredColorScheme == nil && AppAppearanceMode.system.nsAppearance == nil

            let reloaded = ShermanStThemeStore(defaults: defaultsA)
            let persistOK = reloaded.appearanceMode == .system

            storeA.appearanceMode = .light
            let coordA = SettingsBundleCoordinator(
                themeStore: storeA,
                rollbackFileURL: tmpDir.appendingPathComponent("a.ssconfig", isDirectory: false)
            )
            let exportedMode = coordA.collectCurrentPayload().appearancePreferences["theme.appearanceMode"]

            let storeB = ShermanStThemeStore(defaults: defaultsB)
            let coordB = SettingsBundleCoordinator(
                themeStore: storeB,
                rollbackFileURL: tmpDir.appendingPathComponent("b.ssconfig", isDirectory: false)
            )
            coordB.applyAppearancePreferences(["theme.appearanceMode": exportedMode ?? ""])
            let roundTripOK = exportedMode == "light" && storeB.appearanceMode == .light

            appBox.passed = defaultDarkOK && lightOK && systemOK && persistOK && roundTripOK
            appBox.detail = "defaultDark=\(defaultDarkOK), light=\(lightOK), system=\(systemOK), persist=\(persistOK), roundTrip=\(roundTripOK)"
            appBox.done = true
        }
        let appDeadline = Date().addingTimeInterval(5.0)
        while !appBox.done && Date() < appDeadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        if let err = check(
            appBox.done && appBox.passed,
            "AppAppearanceMode persistence, preferredColorScheme & .ssconfig round-trip verified (\(appBox.detail))"
        ) { return err }
    } catch {
        return "FAIL: Multi-VM check threw unexpected error: \(error.localizedDescription)"
    }

    return "PASS: \(passed) Agent VM & Floating PiP invariants"
}

private extension ExecutionTelemetryModel {
    func cpuTotalPercentIsValidOrSampled(cpu: Double) -> Bool {
        cpu.isFinite && cpu >= 0.0 && cpu <= 100.0
    }
}
#endif
