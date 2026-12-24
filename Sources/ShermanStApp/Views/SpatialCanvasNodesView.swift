import AppKit
import Combine
import ShermanStCore
import SwiftUI

enum SpatialResizeEdge: CaseIterable, Equatable {
    case north
    case south
    case east
    case west
    case northEast
    case northWest
    case southEast
    case southWest

    var cursor: NSCursor {
        switch self {
        case .east, .west: return .resizeLeftRight
        case .north, .south: return .resizeUpDown
        case .northEast, .northWest, .southEast, .southWest: return .crosshair
        }
    }
}

@MainActor
final class SpatialNodeInteractionModel: ObservableObject {
    @Published var liveFrames: [SpatialNodeID: SpatialNodeFrame] = [:]
    @Published var activeDragNode: SpatialNodeID?
    @Published var activeResizeNode: SpatialNodeID?
    @Published var activeResizeEdge: SpatialResizeEdge?
    @Published var activeSnapZonePreview: SpatialNodeFrame?
    @Published var commandInputText: String = ""
    @Published var commandFeedbackMessage: String?
    @Published var expandedStepIDs: Set<UUID> = []
    @Published var openOpacityPopoverNode: SpatialNodeID?

    var panStartOffset: CGPoint?
    private var dragStartFrames: [SpatialNodeID: SpatialNodeFrame] = [:]
    private var resizeStartFrames: [SpatialNodeID: SpatialNodeFrame] = [:]

    func toggleStepExpanded(_ id: UUID) {
        if expandedStepIDs.contains(id) {
            expandedStepIDs.remove(id)
        } else {
            expandedStepIDs.insert(id)
        }
    }

    func displayedFrame(for nodeID: SpatialNodeID, store: WorkspaceLayoutStore, canvasSize: CGSize = .zero) -> SpatialNodeFrame {
        if store.maximizedNodeID == nodeID, canvasSize.width >= 400, canvasSize.height >= 300 {
            let g = 14.0
            return SpatialNodeFrame(
                x: g,
                y: g,
                width: max(320.0, canvasSize.width - 2.0 * g),
                height: max(220.0, canvasSize.height - 76.0)
            )
        }
        return liveFrames[nodeID] ?? store.frame(for: nodeID)
    }

    private func siblingFrames(excluding nodeID: SpatialNodeID, store: WorkspaceLayoutStore) -> [SpatialNodeFrame] {
        store.openSpatialNodes
            .filter { $0 != nodeID }
            .map { liveFrames[$0] ?? store.frame(for: $0) }
    }

    func updateDrag(
        nodeID: SpatialNodeID,
        baseFrame: SpatialNodeFrame,
        translation: CGSize,
        zoom: Double,
        canvasSize: CGSize = CGSize(width: 1260, height: 820),
        store: WorkspaceLayoutStore
    ) {
        guard !store.isNodeLocked(nodeID), store.maximizedNodeID != nodeID else { return }
        if dragStartFrames[nodeID] == nil {
            dragStartFrames[nodeID] = baseFrame
            activeDragNode = nodeID
            store.bringToFront(nodeID)
        }
        guard let start = dragStartFrames[nodeID] else { return }
        let safeZoom = max(0.5, zoom)
        var proposed = start
        proposed.x += translation.width / safeZoom
        proposed.y += translation.height / safeZoom

        let bypassSnap = NSEvent.modifierFlags.contains(.option)
        let snapResult = SpatialNodeSnapEngine.snapMove(
            proposedFrame: proposed,
            nodeID: nodeID,
            siblingFrames: siblingFrames(excluding: nodeID, store: store),
            canvasBounds: canvasSize,
            bypassSnapping: bypassSnap
        )
        liveFrames[nodeID] = snapResult.frame
        activeSnapZonePreview = snapResult.zonePreview
    }

    func endDrag(nodeID: SpatialNodeID, store: WorkspaceLayoutStore) {
        let zoneDrop = activeSnapZonePreview
        activeSnapZonePreview = nil
        if let zoneDrop {
            liveFrames.removeValue(forKey: nodeID)
            store.setFrame(zoneDrop, for: nodeID)
        } else if let finalFrame = liveFrames.removeValue(forKey: nodeID) {
            store.setFrame(finalFrame, for: nodeID)
        }
        dragStartFrames.removeValue(forKey: nodeID)
        if activeDragNode == nodeID {
            activeDragNode = nil
        }
    }

    func updateResize(
        edge: SpatialResizeEdge,
        nodeID: SpatialNodeID,
        baseFrame: SpatialNodeFrame,
        translation: CGSize,
        zoom: Double,
        canvasSize: CGSize,
        store: WorkspaceLayoutStore
    ) {
        guard !store.isNodeLocked(nodeID), !store.isNodeCollapsed(nodeID), store.maximizedNodeID != nodeID else { return }
        if resizeStartFrames[nodeID] == nil {
            resizeStartFrames[nodeID] = baseFrame
            activeResizeNode = nodeID
            activeResizeEdge = edge
            store.bringToFront(nodeID)
        }
        guard let start = resizeStartFrames[nodeID] else { return }
        let safeZoom = max(0.5, zoom)
        let dx = translation.width / safeZoom
        let dy = translation.height / safeZoom
        let minSize = SpatialNodeFrame.minimumSize(for: nodeID)
        let maxSize = SpatialNodeFrame.maximumSize(for: nodeID)

        var updated = start
        let anchorRight = start.x + start.width
        let anchorBottom = start.y + start.height

        switch edge {
        case .east, .southEast, .northEast:
            updated.width = min(max(Double(minSize.width), start.width + dx), Double(maxSize.width))
        case .west, .southWest, .northWest:
            let nextWidth = min(max(Double(minSize.width), start.width - dx), Double(maxSize.width))
            updated.x = anchorRight - nextWidth
            updated.width = nextWidth
        case .north, .south:
            break
        }

        switch edge {
        case .south, .southEast, .southWest:
            updated.height = min(max(Double(minSize.height), start.height + dy), Double(maxSize.height))
        case .north, .northEast, .northWest:
            let nextHeight = min(max(Double(minSize.height), start.height - dy), Double(maxSize.height))
            updated.y = anchorBottom - nextHeight
            updated.height = nextHeight
        case .east, .west:
            break
        }

        let bypassSnap = NSEvent.modifierFlags.contains(.option)
        if edge == .east || edge == .south || edge == .southEast {
            updated = SpatialNodeSnapEngine.snapResize(
                proposedFrame: updated,
                nodeID: nodeID,
                siblingFrames: siblingFrames(excluding: nodeID, store: store),
                canvasBounds: canvasSize,
                bypassSnapping: bypassSnap
            )
        } else {
            updated = updated.clamped(for: nodeID)
        }
        liveFrames[nodeID] = updated
    }

    func endResize(nodeID: SpatialNodeID, store: WorkspaceLayoutStore) {
        if let finalFrame = liveFrames.removeValue(forKey: nodeID) {
            store.setFrame(finalFrame, for: nodeID)
        }
        resizeStartFrames.removeValue(forKey: nodeID)
        if activeResizeNode == nodeID {
            activeResizeNode = nil
            activeResizeEdge = nil
        }
    }

    func filteredSteps(from steps: [ExecutionTimelineStep]) -> [ExecutionTimelineStep] {
        let query = commandInputText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, !query.hasPrefix("/") else {
            return steps
        }
        let lower = query.lowercased()
        return steps.filter {
            $0.operation.lowercased().contains(lower)
            || $0.targetSummary.lowercased().contains(lower)
            || $0.mode.shortLabel.lowercased().contains(lower)
            || $0.transportLabel.lowercased().contains(lower)
            || ($0.requestArgumentsJSON?.lowercased().contains(lower) ?? false)
            || ($0.responseSummary?.lowercased().contains(lower) ?? false)
            || ($0.errorMessage?.lowercased().contains(lower) ?? false)
        }
    }
}

/// Spatial Obsidian Node-Canvas workspace containing draggable/resizable
/// frosted glass modules, animated glowing Bezier data connectors, and the
/// Cyberpunk Module Dock.
struct SpatialCanvasWorkspaceView: View {
    @ObservedObject var themeStore: ShermanStThemeStore
    @ObservedObject var layoutStore: WorkspaceLayoutStore
    @ObservedObject var telemetryModel: ExecutionTelemetryModel
    @ObservedObject var screenPreviewModel: LiveScreenPreviewModel
    @ObservedObject var liveTerminalModel: LiveTerminalSessionModel
    @ObservedObject var hudController: SupervisionHUDController
    @ObservedObject var connectionManager: ControlPlaneConnectionManager
    @ObservedObject var floatingController: FloatingViewportWindowController
    @ObservedObject var virtualDisplayManager: VirtualDisplayManager
    #if arch(arm64)
    @ObservedObject var agentVMManager: AgentVMManager
    #endif
    let approvalCenterModel: LocalApprovalCenterModel
    let activityLog: LocalActivityLog
    let grantInventoryModel: SensitiveGrantInventoryModel
    let mountedVolumeBrowserModel: MountedVolumeBrowserModel?
    @ObservedObject var projectWorkspaceManager: ProjectWorkspaceManager
    @ObservedObject var taskCompletionMonitor: TaskCompletionMonitor
    var sshConnectionManager: SSHGuestConnectionManager? = nil
    let policyStore: SupervisedGUIPolicyStore
    let selectedMode: ExecutionTargetMode
    let screenRecordingGranted: Bool
    let accessibilityGranted: Bool
    @ObservedObject var interactionModel: SpatialNodeInteractionModel
    let onSwitchMode: (ExecutionTargetMode) -> Void
    let onToggleTakeover: () -> Void
    let onOpenSettingsSection: (SettingsSection) -> Void
    let onRunSlashCommand: (String) -> Void

    var body: some View {
        GeometryReader { viewportGeo in
            ZStack {
                ObsidianTechnicalGridBackground(themeStore: themeStore)
                    .contentShape(Rectangle())
                    .obsidianContextMenu(controller: .shared, title: "Spatial Canvas") {
                        canvasBackgroundMenuItems(viewportSize: viewportGeo.size)
                    }
                    .gesture(
                        DragGesture(minimumDistance: 4, coordinateSpace: .named("spatialCanvas"))
                            .onChanged { value in
                                if interactionModel.panStartOffset == nil {
                                    interactionModel.panStartOffset = CGPoint(x: layoutStore.canvasPanX, y: layoutStore.canvasPanY)
                                }
                                let start = interactionModel.panStartOffset ?? .zero
                                layoutStore.canvasPanX = Double(start.x + value.translation.width)
                                layoutStore.canvasPanY = Double(start.y + value.translation.height)
                            }
                            .onEnded { _ in
                                interactionModel.panStartOffset = nil
                            }
                    )

                MouseDownCanvasZOrderBridge(
                    layoutStore: layoutStore,
                    interactionModel: interactionModel,
                    canvasSize: viewportGeo.size
                )
                .allowsHitTesting(false)

                // Zoomable + Pannable Spatial Node Layer
                ZStack(alignment: .topLeading) {
                    SpatialBezierConnectorsLayer(
                        layoutStore: layoutStore,
                        interactionModel: interactionModel,
                        telemetryModel: telemetryModel,
                        selectedMode: selectedMode,
                        hasPendingApprovals: !approvalCenterModel.pendingChallenges.isEmpty
                    )

                    if let previewZone = interactionModel.activeSnapZonePreview {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(ObsidianPalette.cyan.opacity(0.14))
                            .overlay(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .strokeBorder(ObsidianPalette.cyan.opacity(0.75), style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                            )
                            .frame(width: previewZone.width, height: previewZone.height)
                            .position(
                                x: previewZone.x + previewZone.width / 2.0,
                                y: previewZone.y + previewZone.height / 2.0
                            )
                            .allowsHitTesting(false)
                            .zIndex(500)
                    }

                    ForEach(visibleCanvasNodes) { nodeID in
                        let isCollapsed = layoutStore.isNodeCollapsed(nodeID)
                        let baseFrame = interactionModel.displayedFrame(for: nodeID, store: layoutStore, canvasSize: viewportGeo.size)
                        let renderedHeight = isCollapsed ? 38.0 : baseFrame.height
                        SpatialFloatingModuleCard(
                            nodeID: nodeID,
                            frame: baseFrame,
                            renderedHeight: renderedHeight,
                            canvasSize: viewportGeo.size,
                            themeStore: themeStore,
                            layoutStore: layoutStore,
                            floatingController: floatingController,
                            interactionModel: interactionModel,
                            borderTint: borderTint(for: nodeID),
                            onDetachToFloatingWindow: { detachModuleToFloatingWindow(nodeID, frame: baseFrame) }
                        ) {
                            nodeContent(for: nodeID)
                        }
                        .frame(width: baseFrame.width, height: renderedHeight)
                        .position(
                            x: baseFrame.x + baseFrame.width / 2.0,
                            y: baseFrame.y + renderedHeight / 2.0
                        )
                        .zIndex(
                            (layoutStore.maximizedNodeID == nodeID ? 250.0 : layoutStore.zIndex(for: nodeID))
                            + (interactionModel.activeDragNode == nodeID || interactionModel.activeResizeNode == nodeID ? 100.0 : 0.0)
                        )
                    }
                }
                .scaleEffect(layoutStore.canvasZoom, anchor: .topLeading)
                .offset(x: layoutStore.canvasPanX, y: layoutStore.canvasPanY)

                // Bottom Overlay: Zoom / Snap HUD (left) + Cyberpunk Module Dock (center)
                VStack {
                    Spacer()
                    ZStack {
                        HStack {
                            canvasZoomPill(viewportSize: viewportGeo.size)
                            Spacer()
                        }

                        cyberpunkModuleDock
                    }
                    .padding(.horizontal, 14)
                    .padding(.bottom, 12)
                }
            }
            .coordinateSpace(name: "spatialCanvas")
            .clipped()
            .onAppear {
                layoutStore.autoFitIfNeeded(for: viewportGeo.size)
            }
            .onChange(of: viewportGeo.size) { _, newSize in
                layoutStore.autoFitIfNeeded(for: newSize)
            }
        }
    }

    private var visibleCanvasNodes: [SpatialNodeID] {
        if let maxID = layoutStore.maximizedNodeID, layoutStore.isNodeOpen(maxID) {
            return [maxID]
        }
        return SpatialNodeID.allCases.filter { layoutStore.isNodeOpen($0) }
    }

    private func detachModuleToFloatingWindow(_ nodeID: SpatialNodeID, frame: SpatialNodeFrame) {
        floatingController.floatSpatialNode(
            nodeID,
            preferredSize: CGSize(width: frame.width, height: frame.height)
        ) {
            AnyView(nodeContent(for: nodeID))
        }
    }

    private func canvasBackgroundMenuItems(viewportSize: CGSize) -> [ObsidianContextMenuItem] {
        var items: [ObsidianContextMenuItem] = [
            .section(id: "canv.snapSec", title: "Snap Layout")
        ]
        for preset in SpatialSnapLayoutPreset.allCases {
            items.append(.action(id: "canv.snap.\(preset.rawValue)", title: preset.displayName, symbol: preset.symbolName, tint: ObsidianPalette.cyan) {
                withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                    layoutStore.applySnapLayout(preset, in: viewportSize)
                }
            })
        }
        items.append(.action(id: "canv.grid", title: "Snap All Panels to Responsive Grid", symbol: "square.grid.2x2") {
            withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                layoutStore.snapNodesToGrid(in: viewportSize)
            }
        })
        items.append(.divider(id: "canv.div1"))
        items.append(.section(id: "canv.modSec", title: "Open / Toggle Module"))
        for nodeID in SpatialNodeID.allCases {
            items.append(.action(
                id: "canv.mod.\(nodeID.rawValue)",
                title: nodeID.shortLabel,
                shortcut: "⌘\(nodeID.keyboardShortcutDigit)",
                isChecked: layoutStore.isNodeOpen(nodeID)
            ) {
                layoutStore.toggleNode(nodeID)
            })
        }
        items.append(.divider(id: "canv.div2"))
        items.append(.action(id: "canv.zoomReset", title: "Reset Zoom & Pan (100%)", symbol: "arrow.counterclockwise") {
            layoutStore.canvasZoom = 1.0
            layoutStore.canvasPanX = 0
            layoutStore.canvasPanY = 0
        })
        items.append(.action(id: "canv.split", title: "Switch to Split View Pro Cockpit", symbol: "rectangle.split.2x1") {
            layoutStore.canvasMode = .classicSplit
        })
        return items
    }

    private func canvasZoomPill(viewportSize: CGSize) -> some View {
        HStack(spacing: 8) {
            Button {
                layoutStore.canvasZoom = WorkspaceLayoutStore.clampedCanvasZoom(layoutStore.canvasZoom - 0.1)
            } label: {
                Image(systemName: "minus.magnifyingglass")
                    .font(.caption)
            }
            .buttonStyle(.borderless)
            .help("Zoom out spatial canvas")

            Text("\(Int(round(layoutStore.canvasZoom * 100)))%")
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .frame(width: 42)
                .help("Current canvas zoom percentage")

            Button {
                layoutStore.canvasZoom = WorkspaceLayoutStore.clampedCanvasZoom(layoutStore.canvasZoom + 0.1)
            } label: {
                Image(systemName: "plus.magnifyingglass")
                    .font(.caption)
            }
            .buttonStyle(.borderless)
            .help("Zoom in spatial canvas")

            Divider()
                .frame(height: 12)

            Button("Snap") {
                withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                    layoutStore.snapNodesToGrid(in: viewportSize)
                }
            }
            .font(.system(size: 11, weight: .medium, design: .monospaced))
            .buttonStyle(.borderless)
            .help("Fit and align all open spatial panels cleanly to the current window")

            ObsidianDropdownMenuButton(
                title: nil,
                symbol: "rectangle.3.group",
                showChevron: false,
                tint: ObsidianPalette.cyan,
                compact: true,
                menuTitle: "1-Click Snap Layouts",
                minWidth: 200
            ) {
                SpatialSnapLayoutPreset.allCases.map { preset in
                    .action(id: "spatialSnap.\(preset.rawValue)", title: preset.displayName, symbol: preset.symbolName, tint: ObsidianPalette.cyan) {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                            layoutStore.applySnapLayout(preset, in: viewportSize)
                        }
                    }
                }
            }
            .help("1-Click Snap Layouts: Focus, Debug, Monitor, Full Grid")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(themeStore.elevatedSurfaceColor, in: Capsule())
        .background(.ultraThinMaterial.opacity(0.6), in: Capsule())
        .overlay(Capsule().strokeBorder(ObsidianPalette.cyan.opacity(0.25), lineWidth: 1))
        .shadow(color: Color.black.opacity(0.32), radius: 10, y: 4)
    }

    private var cyberpunkModuleDock: some View {
        HStack(spacing: 6) {
            ForEach(SpatialNodeID.allCases) { nodeID in
                let isOpen = layoutStore.isNodeOpen(nodeID)
                let pendingCount = (nodeID == .activityAndApprovals) ? approvalCenterModel.pendingChallenges.count : 0
                let activeTint: Color = {
                    if pendingCount > 0 { return ObsidianPalette.amber }
                    if nodeID == .screenFeed { return selectedMode.modeAccentColor }
                    if !nodeID.isDefaultNode { return ObsidianPalette.emerald }
                    return ObsidianPalette.cyan
                }()

                Button {
                    withAnimation(.spring(response: 0.24, dampingFraction: 0.84)) {
                        layoutStore.toggleNode(nodeID)
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: nodeID.symbolName)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(isOpen ? activeTint : .secondary)

                        if !nodeID.isDefaultNode || pendingCount > 0 {
                            Text(nodeID.shortLabel)
                                .font(.system(size: 10, weight: isOpen ? .bold : .medium, design: .monospaced))
                                .foregroundStyle(isOpen ? .primary : .secondary)
                        }

                        if pendingCount > 0 {
                            Text("\(pendingCount)")
                                .font(.system(size: 9, weight: .bold, design: .monospaced))
                                .foregroundStyle(.black)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(ObsidianPalette.amber, in: Capsule())
                        } else if isOpen {
                            Circle()
                                .fill(activeTint)
                                .frame(width: 4, height: 4)
                        }
                    }
                    .padding(.horizontal, (!nodeID.isDefaultNode || pendingCount > 0) ? 9 : 8)
                    .padding(.vertical, 6)
                    .background(
                        Capsule()
                            .fill(isOpen ? activeTint.opacity(0.16) : Color.clear)
                    )
                    .overlay(
                        Capsule()
                            .strokeBorder(isOpen ? activeTint.opacity(0.42) : ObsidianPalette.hairline, lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .help("\(isOpen ? "Hide / dock" : "Open") \(nodeID.shortLabel) (⌘\(nodeID.keyboardShortcutDigit))")
                .accessibilityIdentifier(dockAccessibilityIdentifier(for: nodeID))

                if nodeID == .terminal {
                    Divider()
                        .frame(height: 14)
                        .overlay(ObsidianPalette.cyan.opacity(0.25))
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(themeStore.elevatedSurfaceColor, in: Capsule())
        .background(.ultraThinMaterial.opacity(0.65), in: Capsule())
        .overlay(Capsule().strokeBorder(ObsidianPalette.cyan.opacity(0.28), lineWidth: 1))
        .shadow(color: Color.black.opacity(0.45), radius: 16, y: 6)
    }

    private func dockAccessibilityIdentifier(for nodeID: SpatialNodeID) -> String {
        switch nodeID {
        case .activityAndApprovals: return "navigation.approvals"
        case .accessControl: return "navigation.mountedVolumes"
        default: return "dock.\(nodeID.rawValue)"
        }
    }

    private func borderTint(for nodeID: SpatialNodeID) -> Color {
        if nodeID == .screenFeed {
            return selectedMode.modeAccentColor.opacity(0.42)
        }
        if !approvalCenterModel.pendingChallenges.isEmpty && (nodeID == .executionStream || nodeID == .governanceTelemetry || nodeID == .activityAndApprovals) {
            return ObsidianPalette.amber.opacity(0.45)
        }
        if nodeID == .accessControl || nodeID == .quickSettings || nodeID == .projectsAndFiles {
            return ObsidianPalette.emerald.opacity(0.34)
        }
        return ObsidianPalette.cyan.opacity(0.25)
    }

    @ViewBuilder
    private func nodeContent(for nodeID: SpatialNodeID) -> some View {
        if floatingController.isNodeDetached(nodeID) && nodeID != .screenFeed {
            detachedNodePlaceholder(for: nodeID)
        } else {
            rawNodeContent(for: nodeID)
        }
    }

    private func detachedNodePlaceholder(for nodeID: SpatialNodeID) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "macwindow.on.rectangle")
                .font(.title2)
                .foregroundStyle(ObsidianPalette.cyan)
            Text("\(nodeID.shortLabel) Detached to Floating Window")
                .font(.caption.weight(.semibold))
            Text("Adjust Always-on-Top and opacity in the detached macOS window.")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("Dock Back") {
                floatingController.dockSpatialNode(nodeID)
            }
            .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, prominent: true, compact: true))
            .help("Dock \(nodeID.shortLabel) back into the main canvas")
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private func rawNodeContent(for nodeID: SpatialNodeID) -> some View {
        switch nodeID {
        case .executionStream:
            LiveExecutionMatrixContentView(
                telemetryModel: telemetryModel,
                screenPreviewModel: screenPreviewModel,
                projectWorkspaceManager: projectWorkspaceManager,
                interactionModel: interactionModel,
                onRunSlashCommand: onRunSlashCommand
            )
        case .screenFeed:
            #if arch(arm64)
            LiveScreenFeedContentView(
                selectedMode: selectedMode,
                virtualDisplayManager: virtualDisplayManager,
                agentVMManager: agentVMManager,
                sshConnectionManager: sshConnectionManager,
                screenPreviewModel: screenPreviewModel,
                floatingController: floatingController,
                projectWorkspaceManager: projectWorkspaceManager,
                telemetryModel: telemetryModel,
                showReplayDeck: true,
                onToggleTakeover: onToggleTakeover,
                onOpenSettingsSection: onOpenSettingsSection
            )
            #else
            LiveScreenFeedContentView(
                selectedMode: selectedMode,
                virtualDisplayManager: virtualDisplayManager,
                sshConnectionManager: sshConnectionManager,
                screenPreviewModel: screenPreviewModel,
                floatingController: floatingController,
                projectWorkspaceManager: projectWorkspaceManager,
                telemetryModel: telemetryModel,
                showReplayDeck: true,
                onToggleTakeover: onToggleTakeover,
                onOpenSettingsSection: onOpenSettingsSection
            )
            #endif
        case .governanceTelemetry:
            #if arch(arm64)
            LiveGovernanceTelemetryContentView(
                hudController: hudController,
                policyStore: policyStore,
                telemetryModel: telemetryModel,
                screenRecordingGranted: screenRecordingGranted,
                accessibilityGranted: accessibilityGranted,
                agentVMManager: agentVMManager,
                virtualDisplayManager: virtualDisplayManager,
                connectionManager: connectionManager,
                activityLog: activityLog,
                sshConnectionManager: sshConnectionManager,
                projectWorkspaceManager: projectWorkspaceManager,
                onSwitchMode: onSwitchMode
            )
            #else
            LiveGovernanceTelemetryContentView(
                hudController: hudController,
                policyStore: policyStore,
                telemetryModel: telemetryModel,
                screenRecordingGranted: screenRecordingGranted,
                accessibilityGranted: accessibilityGranted,
                virtualDisplayManager: virtualDisplayManager,
                connectionManager: connectionManager,
                activityLog: activityLog,
                sshConnectionManager: sshConnectionManager,
                projectWorkspaceManager: projectWorkspaceManager,
                onSwitchMode: onSwitchMode
            )
            #endif
        case .terminal:
            structuredTerminalModule
        case .activityAndApprovals:
            ActivityAndApprovalsView(
                approvalCenterModel: approvalCenterModel,
                activityLog: activityLog,
                liveTerminal: liveTerminalModel
            )
        case .accessControl:
            if let mountedVolumeBrowserModel {
                AccessView(
                    mountedVolumeBrowserModel: mountedVolumeBrowserModel,
                    grantInventoryModel: grantInventoryModel
                )
            } else {
                SensitiveGrantInventoryView(model: grantInventoryModel)
            }
        case .projectsAndFiles:
            #if arch(arm64)
            ProjectsAndFilesModuleView(
                workspaceManager: projectWorkspaceManager,
                themeStore: themeStore,
                selectedMode: selectedMode,
                agentVMManager: agentVMManager,
                sshConnectionManager: sshConnectionManager,
                onSelectRunForWorkspace: { run in
                    projectWorkspaceManager.loadSelectedRunIntoWorkspace(
                        run: run,
                        telemetryModel: telemetryModel,
                        screenPreviewModel: screenPreviewModel
                    )
                    layoutStore.setNodeOpen(.executionStream, isOpen: true)
                    layoutStore.setNodeOpen(.screenFeed, isOpen: true)
                }
            )
            #else
            ProjectsAndFilesModuleView(
                workspaceManager: projectWorkspaceManager,
                themeStore: themeStore,
                selectedMode: selectedMode,
                sshConnectionManager: sshConnectionManager,
                onSelectRunForWorkspace: { run in
                    projectWorkspaceManager.loadSelectedRunIntoWorkspace(
                        run: run,
                        telemetryModel: telemetryModel,
                        screenPreviewModel: screenPreviewModel
                    )
                    layoutStore.setNodeOpen(.executionStream, isOpen: true)
                    layoutStore.setNodeOpen(.screenFeed, isOpen: true)
                }
            )
            #endif
        case .quickSettings:
            SpatialQuickSettingsModuleView(
                themeStore: themeStore,
                policyStore: policyStore,
                floatingController: floatingController,
                projectWorkspaceManager: projectWorkspaceManager,
                taskCompletionMonitor: taskCompletionMonitor,
                selectedMode: selectedMode,
                onSwitchMode: onSwitchMode,
                onOpenFullSettings: { onOpenSettingsSection(.desktopAppearance) }
            )
        }
    }

    private var structuredTerminalModule: some View {
        LiveTerminalPaneView(
            liveTerminal: liveTerminalModel,
            themeStore: themeStore,
            isCompact: false,
            isFloating: floatingController.isTerminalFloating,
            onSaveTranscriptSnapshot: {
                _ = projectWorkspaceManager.saveTerminalTranscript(
                    command: liveTerminalModel.commandSummary.isEmpty ? "manual-snapshot" : liveTerminalModel.commandSummary,
                    exitCode: liveTerminalModel.exitCode ?? 0,
                    stdout: liveTerminalModel.stdoutText,
                    stderr: liveTerminalModel.stderrText,
                    truncated: liveTerminalModel.outputTruncated,
                    workingDirectory: liveTerminalModel.workingDirectory,
                    mode: selectedMode
                )
            },
            onToggleFloat: { floatingController.toggleTerminalFloating() }
        )
        .background(ObsidianPalette.terminalBg)
    }
}

// MARK: - Module 1: // EXECUTION MATRIX + ⌘K Command Bar

struct LiveExecutionMatrixContentView: View {
    @ObservedObject var telemetryModel: ExecutionTelemetryModel
    @ObservedObject var screenPreviewModel: LiveScreenPreviewModel
    @ObservedObject var projectWorkspaceManager: ProjectWorkspaceManager
    @ObservedObject var interactionModel: SpatialNodeInteractionModel
    let onRunSlashCommand: (String) -> Void

    var body: some View {
        let displayedSteps = interactionModel.filteredSteps(from: telemetryModel.steps)
        let issueCount = displayedSteps.filter { $0.status == .blocked || $0.status == .failed }.count
        let allExpanded = !displayedSteps.isEmpty && displayedSteps.allSatisfy { interactionModel.expandedStepIDs.contains($0.id) }

        return VStack(spacing: 0) {
            if let runTitle = telemetryModel.inspectedRunTitle {
                HStack(spacing: 6) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(ObsidianPalette.amber)
                    Text("RUN: \(runTitle)")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundStyle(ObsidianPalette.amber)
                        .lineLimit(1)
                    Spacer()
                    Button("Back to Live") {
                        telemetryModel.exitRunInspection()
                        screenPreviewModel.returnToLive()
                    }
                    .buttonStyle(.obsidian(tint: ObsidianPalette.emerald, prominent: true, compact: true))
                    .help("Exit saved run inspection and return Execution Matrix & Screen Feed to live telemetry")
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(ObsidianPalette.amber.opacity(0.12))
                Divider().overlay(ObsidianPalette.amber.opacity(0.28))
            }

            if !telemetryModel.steps.isEmpty {
                HStack(spacing: 8) {
                    Text("\(displayedSteps.count) STEP\(displayedSteps.count == 1 ? "" : "S")")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundStyle(.secondary)

                    if issueCount > 0 {
                        Text("\(issueCount) BLOCKED/ERR")
                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                            .foregroundStyle(ObsidianPalette.crimson)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(ObsidianPalette.crimson.opacity(0.14), in: Capsule())
                    }

                    Spacer()

                    Button {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            if allExpanded {
                                interactionModel.expandedStepIDs.removeAll()
                            } else {
                                interactionModel.expandedStepIDs = Set(displayedSteps.map(\.id))
                            }
                        }
                    } label: {
                        Image(systemName: allExpanded ? "rectangle.compress.vertical" : "rectangle.expand.vertical")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .help(allExpanded ? "Collapse all step details" : "Expand all step details")

                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(telemetryModel.exportAllStepsJSON(), forType: .string)
                        interactionModel.commandFeedbackMessage = "Copied full trace JSON (\(telemetryModel.steps.count) steps)"
                    } label: {
                        Image(systemName: "doc.on.doc")
                            .font(.system(size: 10))
                            .foregroundStyle(ObsidianPalette.cyan)
                    }
                    .buttonStyle(.borderless)
                    .help("Copy complete Execution Matrix debug trace as JSON")

                    Button {
                        telemetryModel.clearSteps()
                        interactionModel.expandedStepIDs.removeAll()
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .help("Clear Execution Matrix")
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(ObsidianPalette.subtleFill)

                Divider()
                    .overlay(ObsidianPalette.hairline)
            }

            if displayedSteps.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "waveform.path.ecg")
                        .font(.title2)
                        .foregroundStyle(ObsidianPalette.cyan.opacity(0.75))
                    Text("Awaiting MCP tool calls")
                        .font(.caption.weight(.semibold))
                    Text("Live JSON-RPC executions, arguments, responses, and latencies stream here. Click any step to inspect full debug details.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(displayedSteps) { step in
                            executionStepCard(step)
                        }
                    }
                    .padding(10)
                }
            }
        }
    }

    private static let stepTimestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()

    private func executionStepCard(_ step: ExecutionTimelineStep) -> some View {
        let isExpanded = interactionModel.expandedStepIDs.contains(step.id)
        let hasFrame = screenPreviewModel.flightFrames.contains(where: { $0.stepID == step.id })
        let isSelectedFrame = screenPreviewModel.displayedFlightFrame?.stepID == step.id
        let isError = (step.status == .blocked || step.status == .failed)

        return VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.easeInOut(duration: 0.16)) {
                    interactionModel.toggleStepExpanded(step.id)
                }
                if hasFrame {
                    _ = screenPreviewModel.jumpToStep(step.id)
                }
            } label: {
                HStack(alignment: .top, spacing: 8) {
                    stepStatusRing(step.status)
                        .padding(.top, 2)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(step.operation)
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                .foregroundStyle(.primary)
                                .lineLimit(1)

                            Spacer(minLength: 4)

                            if let ms = step.durationMs {
                                Text(String(format: "%.1f ms", ms))
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }

                            Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                                .font(.system(size: 8, weight: .bold))
                                .foregroundStyle(.secondary.opacity(0.75))
                        }

                        Text(step.targetSummary)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(isExpanded ? 4 : 1)
                            .multilineTextAlignment(.leading)

                        HStack(spacing: 6) {
                            Text(step.mode.shortLabel)
                                .font(.system(size: 9, weight: .medium, design: .monospaced))
                                .foregroundStyle(step.mode.modeAccentColor)

                            Text(Self.stepTimestampFormatter.string(from: step.timestamp))
                                .font(.system(size: 9, design: .monospaced))
                                .foregroundStyle(.secondary.opacity(0.7))

                            if hasFrame {
                                Label("Frame", systemImage: "film")
                                    .font(.system(size: 9, design: .monospaced))
                                    .foregroundStyle(ObsidianPalette.cyan)
                            }
                        }
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded {
                Divider()
                    .overlay(ObsidianPalette.hairline)

                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 6) {
                        Text(step.transportLabel.uppercased())
                            .font(.system(size: 8, weight: .bold, design: .monospaced))
                            .foregroundStyle(ObsidianPalette.cyan)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(ObsidianPalette.cyan.opacity(0.12), in: Capsule())

                        Text(step.status.rawValue.uppercased())
                            .font(.system(size: 8, weight: .bold, design: .monospaced))
                            .foregroundStyle(isError ? ObsidianPalette.crimson : ObsidianPalette.emerald)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background((isError ? ObsidianPalette.crimson : ObsidianPalette.emerald).opacity(0.14), in: Capsule())

                        Spacer()

                        if hasFrame {
                            Button {
                                _ = screenPreviewModel.jumpToStep(step.id)
                            } label: {
                                Label("Frame", systemImage: "film")
                                    .font(.system(size: 9, weight: .semibold, design: .monospaced))
                            }
                            .buttonStyle(.borderless)
                            .foregroundStyle(ObsidianPalette.cyan)
                        }

                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(step.exportJSONString(), forType: .string)
                            interactionModel.commandFeedbackMessage = "Copied \(step.operation) debug JSON"
                        } label: {
                            Label("Copy JSON", systemImage: "doc.on.doc")
                                .font(.system(size: 9, weight: .semibold, design: .monospaced))
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(ObsidianPalette.cyan)
                    }

                    if let args = step.requestArgumentsJSON, !args.isEmpty {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("// ARGUMENTS")
                                .font(.system(size: 8, weight: .bold, design: .monospaced))
                                .foregroundStyle(.secondary)
                            Text(args)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.primary.opacity(0.9))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(6)
                                .background(Color.black.opacity(0.32), in: RoundedRectangle(cornerRadius: 6))
                        }
                    }

                    if let err = step.errorMessage, !err.isEmpty {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("// ERROR / BLOCK REASON")
                                .font(.system(size: 8, weight: .bold, design: .monospaced))
                                .foregroundStyle(ObsidianPalette.crimson)
                            Text(err)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(ObsidianPalette.crimson.opacity(0.95))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(6)
                                .background(ObsidianPalette.crimson.opacity(0.10), in: RoundedRectangle(cornerRadius: 6))
                        }
                    } else if let resp = step.responseSummary, !resp.isEmpty {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("// RESPONSE")
                                .font(.system(size: 8, weight: .bold, design: .monospaced))
                                .foregroundStyle(ObsidianPalette.emerald)
                            Text(resp)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.primary.opacity(0.88))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(6)
                                .background(Color.black.opacity(0.32), in: RoundedRectangle(cornerRadius: 6))
                        }
                    }
                }
                .padding(8)
                .background(ObsidianPalette.terminalBg.opacity(0.75))
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isSelectedFrame ? ObsidianPalette.cyan.opacity(0.14) : ObsidianPalette.subtleFill)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(
                    isSelectedFrame
                        ? ObsidianPalette.cyan.opacity(0.55)
                        : (isError ? ObsidianPalette.crimson.opacity(0.35) : (isExpanded ? ObsidianPalette.cyan.opacity(0.35) : ObsidianPalette.hoverFill)),
                    lineWidth: 1
                )
        )
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .help("Click anywhere inside card to expand debug details and jump Flight Replay to its frame")
        .obsidianContextMenu(controller: .shared, title: step.operation) {
            var items: [ObsidianContextMenuItem] = [
                .action(
                    id: "step.expand.\(step.id)",
                    title: isExpanded ? "Collapse Debug Inspector" : "Expand Debug Inspector",
                    symbol: isExpanded ? "chevron.up" : "chevron.down"
                ) {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        interactionModel.toggleStepExpanded(step.id)
                    }
                }
            ]
            if let matchingFrame = screenPreviewModel.flightFrames.last(where: { $0.stepID == step.id }) {
                items.append(.action(id: "step.jump.\(step.id)", title: "Jump Replay to This Step", symbol: "play.fill", tint: ObsidianPalette.cyan) {
                    _ = screenPreviewModel.jumpToStep(step.id)
                })
                if let savedPath = matchingFrame.savedRelativePath {
                    items.append(.action(id: "step.reveal.\(step.id)", title: "Reveal Linked Screenshot in Finder", symbol: "folder") {
                        projectWorkspaceManager.revealInFinder(relativePath: savedPath)
                    })
                }
            }
            items.append(.divider(id: "step.div.\(step.id)"))
            items.append(.action(id: "step.json.\(step.id)", title: "Copy Step JSON", symbol: "doc.on.doc") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(step.exportJSONString(), forType: .string)
                interactionModel.commandFeedbackMessage = "Copied \(step.operation) JSON"
            })
            if let args = step.requestArgumentsJSON, !args.isEmpty {
                items.append(.action(id: "step.args.\(step.id)", title: "Copy Sanitized Arguments", symbol: "curlybraces") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(args, forType: .string)
                    interactionModel.commandFeedbackMessage = "Copied sanitized arguments"
                })
            }
            if let err = step.errorMessage, !err.isEmpty {
                items.append(.action(id: "step.err.\(step.id)", title: "Copy Error Message", symbol: "exclamationmark.triangle", tint: ObsidianPalette.crimson) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(err, forType: .string)
                    interactionModel.commandFeedbackMessage = "Copied error message"
                })
            }
            return items
        }
    }

    @ViewBuilder
    private func stepStatusRing(_ status: ExecutionStepStatus) -> some View {
        switch status {
        case .active:
            Circle()
                .strokeBorder(ObsidianPalette.cyan, lineWidth: 2)
                .frame(width: 10, height: 10)
        case .awaitingApproval:
            Circle()
                .strokeBorder(ObsidianPalette.amber, lineWidth: 2)
                .frame(width: 10, height: 10)
        case .succeeded:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 11))
                .foregroundStyle(ObsidianPalette.emerald)
        case .humanIntervention:
            Image(systemName: "person.fill.checkmark")
                .font(.system(size: 11))
                .foregroundStyle(ObsidianPalette.cyan)
        case .blocked, .failed:
            Image(systemName: "xmark.octagon.fill")
                .font(.system(size: 11))
                .foregroundStyle(ObsidianPalette.crimson)
        }
    }
}

// MARK: - Module 2: // LIVE SCREEN FEED + Reticle + Optional Flight Recorder + Takeover + Clipboard

struct LiveScreenFeedContentView: View {
    let selectedMode: ExecutionTargetMode
    @ObservedObject var virtualDisplayManager: VirtualDisplayManager
    #if arch(arm64)
    @ObservedObject var agentVMManager: AgentVMManager
    #endif
    var sshConnectionManager: SSHGuestConnectionManager? = nil
    @ObservedObject var screenPreviewModel: LiveScreenPreviewModel
    @ObservedObject var floatingController: FloatingViewportWindowController
    @ObservedObject var projectWorkspaceManager: ProjectWorkspaceManager
    @ObservedObject var telemetryModel: ExecutionTelemetryModel
    @ObservedObject private var backgroundAppSession = BackgroundAppSessionManager.shared
    var showReplayDeck: Bool = true
    let onToggleTakeover: () -> Void
    let onOpenSettingsSection: (SettingsSection) -> Void
    var onOpenSSHStudio: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: 0) {
            // Viewport Action Sub-bar
            HStack(spacing: 8) {
                Circle()
                    .fill(selectedMode.modeAccentColor)
                    .frame(width: 7, height: 7)
                Text(
                    selectedMode == .hostMac
                        ? (backgroundAppSession.boundApp.map { "Local App · \($0.displayName)" } ?? "My Mac Shared Desktop")
                        : selectedMode.displayName
                )
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(selectedMode.modeAccentColor)
                    .lineLimit(1)

                if selectedMode == .virtualDisplay && virtualDisplayManager.isReady {
                    Text(String(format: "%.0f FPS", virtualDisplayManager.liveFPS))
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(ObsidianPalette.teal.opacity(0.18), in: Capsule())
                } else if selectedMode == .hostMac, let bound = backgroundAppSession.boundApp {
                    Text("\(Int(bound.windowFrame.width))×\(Int(bound.windowFrame.height))")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else if !screenPreviewModel.latestResolutionText.isEmpty {
                    Text(screenPreviewModel.latestResolutionText)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer()

                if selectedMode == .hostMac || selectedMode == .virtualDisplay {
                    BackgroundAppControlsInlineView(
                        backgroundAppSession: backgroundAppSession,
                        virtualDisplayManager: virtualDisplayManager,
                        isVirtualMode: selectedMode == .virtualDisplay,
                        tint: selectedMode.modeAccentColor
                    )

                    if selectedMode == .hostMac
                        && backgroundAppSession.boundApp == nil
                        && screenPreviewModel.latestImage != nil {
                        Button("Clear Frame") {
                            screenPreviewModel.clear()
                        }
                        .buttonStyle(.obsidian(tint: .secondary, compact: true))
                        .help("Clear the last captured desktop frame")
                    }
                }

                if selectedMode == .virtualDisplay {
                    if virtualDisplayManager.isReady || virtualDisplayManager.state == .starting {
                        if virtualDisplayManager.isReady {
                            Button {
                                Task { await virtualDisplayManager.refreshCurrentFrame() }
                            } label: {
                                Image(systemName: "arrow.clockwise")
                            }
                            .buttonStyle(.obsidian(tint: ObsidianPalette.teal, compact: true))
                            .help("Refresh Virtual Display frame")
                        }

                        Button(role: .destructive) {
                            Task { await virtualDisplayManager.stopVirtualDisplay() }
                        } label: {
                            Label("Stop Display", systemImage: "stop.fill")
                        }
                        .buttonStyle(.obsidian(tint: ObsidianPalette.crimson, prominent: true, compact: true))
                        .help("Stop and destroy the active Virtual Extended Display")
                    } else {
                        Button {
                            Task { await virtualDisplayManager.startVirtualDisplay() }
                        } label: {
                            Label("Enable Display", systemImage: "play.fill")
                        }
                        .buttonStyle(.obsidian(tint: ObsidianPalette.teal, prominent: true, compact: true))
                        .help("Start a 1920×1080 Virtual Extended Display")
                    }
                }

                #if arch(arm64)
                if selectedMode == .agentVM && agentVMManager.guestAgentConnected {
                    Button {
                        Task { _ = await agentVMManager.pushClipboardToVM() }
                    } label: {
                        Label("Push Clipboard", systemImage: "doc.on.clipboard")
                    }
                    .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, compact: true))
                    .help("Explicitly copy host plain text clipboard → VM")

                    Button {
                        Task { _ = await agentVMManager.pullClipboardFromVM() }
                    } label: {
                        Label("Pull Clipboard", systemImage: "arrow.down.doc")
                    }
                    .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, compact: true))
                    .help("Explicitly pull VM plain text clipboard → Host")
                }
                #endif

                Button {
                    Task {
                        _ = await projectWorkspaceManager.captureAndSaveManualSnapshot(
                            mode: selectedMode,
                            screenPreviewModel: screenPreviewModel,
                            virtualDisplayManager: virtualDisplayManager
                        )
                    }
                } label: {
                    Label("Save Snapshot", systemImage: "camera.fill")
                }
                .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, compact: true))
                .help("Capture the current live screen frame and save it into the active run's screenshots/ folder")

                Button(action: onToggleTakeover) {
                    Label(
                        telemetryModel.isHumanTakeoverActive ? "Hand Back to AI" : "Take Over",
                        systemImage: telemetryModel.isHumanTakeoverActive ? "arrow.uturn.forward.circle.fill" : "hand.raised.fill"
                    )
                }
                .buttonStyle(.obsidian(tint: telemetryModel.isHumanTakeoverActive ? ObsidianPalette.emerald : ObsidianPalette.amber, prominent: true, compact: true))
                .help("Pause AI GUI control to intervene directly (⌘⇧H)")

                Button {
                    floatingController.toggleScreenFloating()
                } label: {
                    Image(systemName: floatingController.isScreenFloating ? "pip.exit" : "pip.enter")
                }
                .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, compact: true))
                .help("Float or Dock Screen Picture-in-Picture window (⌘⇧F)")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(ObsidianPalette.subtleFill)

            if selectedMode == .hostMac || selectedMode == .virtualDisplay {
                IncompatibleAppNoticeBannerView(backgroundAppSession: backgroundAppSession)
            }

            if let toast = screenPreviewModel.snapshotToastMessage {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.caption2)
                        .foregroundStyle(ObsidianPalette.emerald)
                    Text(toast)
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(ObsidianPalette.emerald)
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
                .background(ObsidianPalette.emerald.opacity(0.10))
            }

            #if arch(arm64)
            if selectedMode == .agentVM, let clipStatus = agentVMManager.clipboardStatusMessage {
                HStack {
                    Text(clipStatus)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(ObsidianPalette.cyan)
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 3)
                .background(ObsidianPalette.cyan.opacity(0.08))
            }
            if selectedMode == .agentVM,
               agentVMManager.activeVM?.osFamily.isLinux == true,
               !agentVMManager.guestAgentConnected,
               agentVMManager.vmState == .running || agentVMManager.vmState == .paused {
                LinuxGuestAgentGuideCard(
                    agentVMManager: agentVMManager,
                    preferRootSharedFolder: false,
                    isCompact: true
                )
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(ObsidianPalette.terminalBg)
            }
            #endif

            // Main Interactive Screen Surface + Reticle Overlay
            ZStack {
                ObsidianPalette.terminalBg

                if floatingController.isScreenFloating {
                    VStack(spacing: 10) {
                        Image(systemName: "pip.enter")
                            .font(.title2)
                            .foregroundStyle(ObsidianPalette.cyan)
                        Text("Screen Detached to PiP Window")
                            .font(.caption.weight(.semibold))
                        Button("Re-dock (⌘⇧F)") {
                            floatingController.dockScreen()
                        }
                        .controlSize(.small)
                        .help("Dock the floating Screen PiP back into the main canvas (⌘⇧F)")
                    }
                } else if showReplayDeck, let scrubbedFrame = screenPreviewModel.displayedFlightFrame {
                    flightFrameOverlayView(frame: scrubbedFrame)
                } else {
                    liveViewportSurface
                }

                // Real Click-Ripple / Crosshair Reticle
                if screenPreviewModel.showClickReticle,
                   let reticle = telemetryModel.activeReticle,
                   (!showReplayDeck || screenPreviewModel.displayedFlightFrame == nil) {
                    GeometryReader { proxy in
                        let normX = min(max(0, reticle.point.x / max(1, reticle.logicalSize.width)), 1)
                        let normY = min(max(0, reticle.point.y / max(1, reticle.logicalSize.height)), 1)
                        let px = proxy.size.width * normX
                        let py = proxy.size.height * normY
                        ReticleCrosshairBadge(label: reticle.label)
                            .position(x: px, y: py)
                    }
                    .allowsHitTesting(false)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .obsidianContextMenu(
                controller: .shared,
                title: "Live Screen Feed",
                isEnabled: !isInteractiveDirectViewportActive
            ) {
                liveScreenMenuItems()
            }

            // Pro Flight Replay Deck
            if showReplayDeck, !screenPreviewModel.flightFrames.isEmpty {
                ProFlightReplayDeckView(
                    screenPreviewModel: screenPreviewModel,
                    workspaceManager: projectWorkspaceManager
                )
            }
        }
    }

    private var isInteractiveDirectViewportActive: Bool {
        guard !showReplayDeck || screenPreviewModel.displayedFlightFrame == nil else {
            return false
        }
        switch selectedMode {
        case .remoteSSH:
            return sshConnectionManager?.isConnected == true
                && sshConnectionManager?.capabilities.gui == true
                && sshConnectionManager?.displayState == .active
        case .agentVM:
            #if arch(arm64)
            return agentVMManager.virtualMachineForDisplay != nil
                && (agentVMManager.vmState == .running || agentVMManager.vmState == .paused)
            #else
            return false
            #endif
        case .hostMac, .virtualDisplay:
            return false
        }
    }

    private func liveScreenMenuItems() -> [ObsidianContextMenuItem] {
        var items: [ObsidianContextMenuItem] = [
            .action(id: "screen.snap", title: "Save Snapshot to Active Run", symbol: "camera.fill", tint: ObsidianPalette.cyan) {
                Task {
                    _ = await projectWorkspaceManager.captureAndSaveManualSnapshot(
                        mode: selectedMode,
                        screenPreviewModel: screenPreviewModel,
                        virtualDisplayManager: virtualDisplayManager
                    )
                }
            }
        ]
        if selectedMode == .virtualDisplay && virtualDisplayManager.isReady {
            items.append(.action(id: "screen.refresh", title: "Refresh Virtual Display Frame", symbol: "arrow.clockwise") {
                Task { await virtualDisplayManager.refreshCurrentFrame() }
            })
        }
        items.append(.action(
            id: "screen.reticle",
            title: screenPreviewModel.showClickReticle ? "Hide Click Reticle" : "Show Click Reticle",
            symbol: "scope",
            isChecked: screenPreviewModel.showClickReticle
        ) {
            screenPreviewModel.showClickReticle.toggle()
        })
        if selectedMode == .virtualDisplay {
            items.append(.action(
                id: "screen.vdmToggle",
                title: virtualDisplayManager.isReady ? "Stop Virtual Display" : "Start Virtual Display",
                symbol: virtualDisplayManager.isReady ? "stop.fill" : "play.fill",
                tint: virtualDisplayManager.isReady ? ObsidianPalette.crimson : ObsidianPalette.teal
            ) {
                Task {
                    if virtualDisplayManager.isReady {
                        await virtualDisplayManager.stopVirtualDisplay()
                    } else {
                        await virtualDisplayManager.startVirtualDisplay()
                    }
                }
            })
        }
        items.append(.divider(id: "screen.div1"))
        items.append(.action(
            id: "screen.float",
            title: floatingController.isScreenFloating ? "Dock Screen Window" : "Float Screen Window",
            shortcut: "⌘⇧F",
            symbol: "macwindow.on.rectangle"
        ) {
            floatingController.toggleScreenFloating()
        })
        items.append(.action(
            id: "screen.takeover",
            title: telemetryModel.isHumanTakeoverActive ? "Hand Back to AI" : "Enter Human Takeover",
            shortcut: "⌘⇧H",
            symbol: "hand.raised.fill",
            tint: ObsidianPalette.amber
        ) {
            onToggleTakeover()
        })
        items.append(.divider(id: "screen.div2"))
        items.append(.action(id: "screen.studio", title: "Open VM, SSH & Display Studio…", symbol: "server.rack") {
            NotificationCenter.default.post(name: SpatialCommandNotifications.openVMAndDisplayStudio, object: nil)
        })
        items.append(.action(id: "screen.copyInfo", title: "Copy Viewport Info", symbol: "doc.on.doc") {
            let info = "Mode: \(selectedMode.displayName) | Reticle: \(screenPreviewModel.showClickReticle ? "ON" : "OFF") | VDM: \(virtualDisplayManager.isReady ? "\(Int(virtualDisplayManager.virtualBounds.width))x\(Int(virtualDisplayManager.virtualBounds.height))" : "Inactive")"
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(info, forType: .string)
        })
        return items
    }

    @ViewBuilder
    private var liveViewportSurface: some View {
        switch selectedMode {
        case .agentVM:
            #if arch(arm64)
            if agentVMManager.virtualMachineForDisplay != nil,
               agentVMManager.vmState == .running || agentVMManager.vmState == .paused {
                AgentVMLiveViewportCard(
                    agentVMManager: agentVMManager,
                    isHumanTakeoverActive: telemetryModel.isHumanTakeoverActive
                )
            } else {
                compactVMSetupView
            }
            #else
            Text("Apple Silicon arm64 required for Agent VM.")
                .font(.caption)
                .foregroundStyle(.secondary)
            #endif

        case .virtualDisplay:
            if virtualDisplayManager.isReady {
                if let liveImage = virtualDisplayManager.liveFrameImage {
                    GeometryReader { proxy in
                        Image(nsImage: liveImage)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(width: proxy.size.width, height: proxy.size.height)
                            .contentShape(Rectangle())
                            .gesture(
                                DragGesture(minimumDistance: 0)
                                    .onEnded { value in
                                        let normX = min(max(0, value.location.x / max(1, proxy.size.width)), 1)
                                        let normY = min(max(0, value.location.y / max(1, proxy.size.height)), 1)
                                        let bounds = virtualDisplayManager.virtualBounds
                                        _ = virtualDisplayManager.performClickWithCursorSnapBack(
                                            localX: normX * bounds.width,
                                            localY: normY * bounds.height,
                                            button: "left",
                                            modifiers: []
                                        )
                                    }
                            )
                        BackgroundAgentCursorOverlayView(
                            backgroundAppSession: backgroundAppSession,
                            size: proxy.size
                        )
                    }
                } else {
                    VStack(spacing: 12) {
                        TintedIconBadge(systemName: "display", color: ObsidianPalette.teal, size: 42)
                        Text("Virtual Display Active — Capturing Frame…")
                            .font(.headline)
                        Text(virtualDisplayManager.statusDetail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 380)

                        HStack(spacing: 10) {
                            Button {
                                Task { await virtualDisplayManager.refreshCurrentFrame() }
                            } label: {
                                Label("Refresh Frame", systemImage: "arrow.clockwise")
                            }
                            .buttonStyle(.obsidian(tint: ObsidianPalette.teal, prominent: true, compact: true))

                            Button(role: .destructive) {
                                Task { await virtualDisplayManager.stopVirtualDisplay() }
                            } label: {
                                Label("Stop Display", systemImage: "stop.fill")
                            }
                            .buttonStyle(.obsidian(tint: ObsidianPalette.crimson, compact: true))
                        }
                    }
                    .padding()
                }
            } else {
                VStack(spacing: 12) {
                    TintedIconBadge(systemName: "rectangle.dashed.badge.record", color: ObsidianPalette.teal, size: 42)
                    Text(virtualDisplayManager.state == .starting ? "Starting Virtual Extended Display…" : "Host Virtual Extended Display Ready")
                        .font(.headline)
                    Text(virtualDisplayManager.statusDetail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 380)

                    HStack(spacing: 10) {
                        if virtualDisplayManager.state == .starting {
                            ProgressView()
                                .controlSize(.small)
                            Button("Cancel", role: .destructive) {
                                Task { await virtualDisplayManager.stopVirtualDisplay() }
                            }
                            .buttonStyle(.obsidian(tint: ObsidianPalette.crimson, compact: true))
                        } else {
                            Button {
                                Task { await virtualDisplayManager.startVirtualDisplay() }
                            } label: {
                                Label("Enable Virtual Display (1920×1080)", systemImage: "play.fill")
                            }
                            .buttonStyle(.obsidian(tint: ObsidianPalette.teal, prominent: true, compact: true))
                        }
                    }

                    if let err = virtualDisplayManager.lastErrorMessage {
                        Text(err)
                            .font(.caption2)
                            .foregroundStyle(ObsidianPalette.crimson)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 380)
                    }
                }
                .padding()
            }

        case .remoteSSH:
            if let sshConnectionManager {
                RemoteSSHLiveViewportCard(
                    sshConnectionManager: sshConnectionManager,
                    screenPreviewModel: screenPreviewModel,
                    telemetryModel: telemetryModel,
                    onManageTargets: onOpenSSHStudio
                )
            } else {
                VStack(spacing: 8) {
                    TintedIconBadge(systemName: "network", color: ObsidianPalette.emerald, size: 40)
                    Text("Remote SSH Target")
                        .font(.headline)
                    Text("Configure a Remote SSH target in Settings → GUI & Agent VM.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding()
            }

        case .hostMac:
            SharedHostMacCanvasView(
                backgroundAppSession: backgroundAppSession,
                screenPreviewModel: screenPreviewModel,
                cornerRadius: 10,
                paddingAmount: 6,
                strokeColor: ObsidianPalette.hairlineStrong,
                accentColor: ObsidianPalette.amber
            )
        }
    }

    #if arch(arm64)
    private var compactVMSetupView: some View {
        ScrollView {
            VStack(spacing: 12) {
                TintedIconBadge(systemName: "desktopcomputer", color: ObsidianPalette.cyan, size: 40)
                Text(agentVMManager.isVMInstalled ? "Isolated macOS Agent VM Ready" : "Create Isolated macOS Agent VM")
                    .font(.headline)
                Text(agentVMManager.statusDetail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)

                HStack(spacing: 8) {
                    Text(agentVMManager.storageInfo.volumeName)
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    Text("·")
                    Text(agentVMManager.storageInfo.isMounted ? "\(agentVMManager.storageInfo.formattedAvailableSpace) free" : "Unmounted")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(agentVMManager.storageInfo.hasLowFreeSpace ? ObsidianPalette.amber : .secondary)
                    Button("Location…") {
                        agentVMManager.chooseStorageLocation()
                    }
                    .controlSize(.mini)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(ObsidianPalette.subtleFill, in: RoundedRectangle(cornerRadius: 8))

                if agentVMManager.vmState == .downloadingRestoreImage || agentVMManager.vmState == .installingMacOS {
                    ProgressView(value: agentVMManager.progressFraction, total: 1.0)
                        .frame(width: 260)
                    Button("Cancel", role: .destructive) {
                        agentVMManager.cancelProvisioning()
                    }
                    .buttonStyle(.obsidian(tint: ObsidianPalette.crimson, compact: true))
                } else if agentVMManager.isVMInstalled {
                    HStack(spacing: 10) {
                        Button("Start Agent VM") {
                            Task { await agentVMManager.startVM() }
                        }
                        .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, prominent: true, compact: true))
                        .disabled(!agentVMManager.storageInfo.isMounted)

                        Button("VM Settings…") {
                            onOpenSettingsSection(.guiAndVM)
                        }
                        .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, compact: true))
                    }

                    if agentVMManager.activeVM?.osFamily.isLinux == true {
                        LinuxGuestAgentGuideCard(
                            agentVMManager: agentVMManager,
                            preferRootSharedFolder: false,
                            isCompact: true
                        )
                        .frame(maxWidth: 520)
                    }
                } else {
                    HStack(spacing: 10) {
                        Button("Download macOS & Create VM") {
                            Task { await agentVMManager.startProvisioning() }
                        }
                        .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, prominent: true, compact: true))
                        .disabled(!agentVMManager.storageInfo.isMounted)

                        Button("Configure…") {
                            onOpenSettingsSection(.guiAndVM)
                        }
                        .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, compact: true))
                    }
                }
            }
            .padding(18)
            .frame(maxWidth: .infinity)
        }
    }
    #endif

    private func flightFrameOverlayView(frame: CapturedFlightFrame) -> some View {
        ZStack {
            Image(nsImage: frame.image)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .padding(4)

            if screenPreviewModel.showClickReticle,
               let pt = frame.clickPoint, frame.logicalWidth > 0, frame.logicalHeight > 0 {
                GeometryReader { proxy in
                    let nx = min(max(0, pt.x / Double(frame.logicalWidth)), 1)
                    let ny = min(max(0, pt.y / Double(frame.logicalHeight)), 1)
                    ReticleCrosshairBadge(label: frame.actionLabel)
                        .position(x: proxy.size.width * nx, y: proxy.size.height * ny)
                }
                .allowsHitTesting(false)
            }

            VStack {
                HStack {
                    Text("REPLAY · \(frame.actionLabel)")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(ObsidianPalette.amber.opacity(0.85), in: Capsule())
                        .foregroundStyle(.black)
                    Spacer()
                }
                .padding(8)
                Spacer()
            }
        }
    }

    private var flightRecorderScrubberBar: some View {
        let count = screenPreviewModel.flightFrames.count
        let currentIdx = screenPreviewModel.selectedFlightFrameIndex ?? max(0, count - 1)
        return HStack(spacing: 8) {
            Image(systemName: "film.stack")
                .font(.caption2)
                .foregroundStyle(ObsidianPalette.cyan)
            Text("Flight \(currentIdx + 1)/\(count)")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.secondary)

            if count > 1 {
                Slider(
                    value: Binding(
                        get: { Double(currentIdx) },
                        set: { screenPreviewModel.selectedFlightFrameIndex = Int(round($0)) }
                    ),
                    in: 0...Double(count - 1),
                    step: 1
                )
            }

            Button("LIVE") {
                screenPreviewModel.returnToLive()
            }
            .buttonStyle(.obsidian(tint: screenPreviewModel.selectedFlightFrameIndex == nil ? ObsidianPalette.emerald : .secondary, prominent: screenPreviewModel.selectedFlightFrameIndex == nil, compact: true))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(ObsidianPalette.subtleFill)
    }
}

// MARK: - Module 4: // GOVERNANCE & TELEMETRY

struct LiveGovernanceTelemetryContentView: View {
    @ObservedObject var hudController: SupervisionHUDController
    let policyStore: SupervisedGUIPolicyStore
    @ObservedObject var telemetryModel: ExecutionTelemetryModel
    let screenRecordingGranted: Bool
    let accessibilityGranted: Bool
    #if arch(arm64)
    @ObservedObject var agentVMManager: AgentVMManager
    #endif
    @ObservedObject var virtualDisplayManager: VirtualDisplayManager
    var connectionManager: ControlPlaneConnectionManager? = nil
    var activityLog: LocalActivityLog? = nil
    var sshConnectionManager: SSHGuestConnectionManager? = nil
    var projectWorkspaceManager: ProjectWorkspaceManager? = nil
    var onOpenReadinessChecklist: (() -> Void)? = nil
    let onSwitchMode: (ExecutionTargetMode) -> Void

    var body: some View {
        #if arch(arm64)
        GovernanceTelemetryAppView(
            hudController: hudController,
            policyStore: policyStore,
            telemetryModel: telemetryModel,
            screenRecordingGranted: screenRecordingGranted,
            accessibilityGranted: accessibilityGranted,
            agentVMManager: agentVMManager,
            virtualDisplayManager: virtualDisplayManager,
            connectionManager: connectionManager,
            activityLog: activityLog,
            sshConnectionManager: sshConnectionManager,
            projectWorkspaceManager: projectWorkspaceManager,
            onOpenReadinessChecklist: onOpenReadinessChecklist,
            onSwitchMode: onSwitchMode
        )
        #else
        GovernanceTelemetryAppView(
            hudController: hudController,
            policyStore: policyStore,
            telemetryModel: telemetryModel,
            screenRecordingGranted: screenRecordingGranted,
            accessibilityGranted: accessibilityGranted,
            virtualDisplayManager: virtualDisplayManager,
            connectionManager: connectionManager,
            activityLog: activityLog,
            sshConnectionManager: sshConnectionManager,
            projectWorkspaceManager: projectWorkspaceManager,
            onOpenReadinessChecklist: onOpenReadinessChecklist,
            onSwitchMode: onSwitchMode
        )
        #endif
    }
}

// MARK: - Quick Settings Spatial Module

@MainActor
private final class QuickSettingsPanelModel: ObservableObject {
    @Published var selectedSessionDuration: SupervisedGUISessionDuration
    @Published var selectedKillSwitch: EmergencyKillSwitchShortcut
    @Published var effectiveKillSwitchSymbol: String
    @Published var selectedActionBudget: SupervisedGUIActionBudget
    @Published var selectedTerminalDuration: SupervisedTerminalSessionDuration
    @Published var selectedTerminalBudget: SupervisedTerminalCommandBudget
    @Published var forwardSSHAgent: Bool
    @Published var miniHUDAutoShow: Bool
    @Published var miniHUDAutoHide: Bool

    private let policyStore: SupervisedGUIPolicyStore
    private let scopeStore: ScopedProfileStore
    private let scopeState: ProfileScopeUIState
    private var cancellables: Set<AnyCancellable> = []

    init(
        policyStore: SupervisedGUIPolicyStore = .shared,
        scopeStore: ScopedProfileStore = .shared,
        scopeState: ProfileScopeUIState = .shared
    ) {
        self.policyStore = policyStore
        self.scopeStore = scopeStore
        self.scopeState = scopeState
        let profile = scopeStore.profile(for: scopeState.selectedScopeID)
        self.selectedSessionDuration = SupervisedGUISessionDuration(rawValue: profile.guiSessionDuration) ?? .perCommand
        self.selectedKillSwitch = policyStore.killSwitchShortcut
        self.effectiveKillSwitchSymbol = policyStore.effectiveKillSwitchDisplaySymbol
        self.selectedActionBudget = SupervisedGUIActionBudget(rawValue: profile.guiActionBudget) ?? .fifteen
        self.selectedTerminalDuration = SupervisedTerminalSessionDuration(rawValue: profile.terminalSessionDuration) ?? .perCommand
        self.selectedTerminalBudget = SupervisedTerminalCommandBudget(rawValue: profile.terminalCommandBudget) ?? .twentyFive
        self.forwardSSHAgent = profile.forwardSSHAgentSocket
        self.miniHUDAutoShow = policyStore.miniHUDAutoShowOnActivity
        self.miniHUDAutoHide = policyStore.miniHUDAutoHideWhenIdle

        NotificationCenter.default.publisher(for: ScopedProfileStore.didChangeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.reload() }
            .store(in: &cancellables)
        scopeState.$selectedConnectionID.dropFirst().receive(on: RunLoop.main).sink { [weak self] _ in self?.reload() }.store(in: &cancellables)
        scopeState.$selectedTargetID.dropFirst().receive(on: RunLoop.main).sink { [weak self] _ in self?.reload() }.store(in: &cancellables)
    }

    func reload() {
        let profile = scopeStore.profile(for: scopeState.selectedScopeID)
        selectedSessionDuration = SupervisedGUISessionDuration(rawValue: profile.guiSessionDuration) ?? .perCommand
        selectedKillSwitch = policyStore.killSwitchShortcut
        effectiveKillSwitchSymbol = policyStore.effectiveKillSwitchDisplaySymbol
        selectedActionBudget = SupervisedGUIActionBudget(rawValue: profile.guiActionBudget) ?? .fifteen
        selectedTerminalDuration = SupervisedTerminalSessionDuration(rawValue: profile.terminalSessionDuration) ?? .perCommand
        selectedTerminalBudget = SupervisedTerminalCommandBudget(rawValue: profile.terminalCommandBudget) ?? .twentyFive
        forwardSSHAgent = profile.forwardSSHAgentSocket
        miniHUDAutoShow = policyStore.miniHUDAutoShowOnActivity
        miniHUDAutoHide = policyStore.miniHUDAutoHideWhenIdle
    }

    func setSessionDuration(_ duration: SupervisedGUISessionDuration) {
        selectedSessionDuration = duration
        scopeStore.mutateProfile(for: scopeState.selectedScopeID) {
            $0.guiSessionDuration = duration.rawValue
            $0.guiApprovalRequired = (duration == .perCommand) || $0.guiApprovalRequired
        }
    }

    func setKillSwitch(_ shortcut: EmergencyKillSwitchShortcut) {
        selectedKillSwitch = shortcut
        policyStore.killSwitchShortcut = shortcut
        effectiveKillSwitchSymbol = policyStore.effectiveKillSwitchDisplaySymbol
    }

    func setCustomKillSwitch(_ recorded: CustomRecordedShortcut) {
        policyStore.customKillSwitchShortcut = recorded
        effectiveKillSwitchSymbol = recorded.displaySymbol
    }

    func resetKillSwitchToDefault() {
        policyStore.resetKillSwitchToDefault()
        selectedKillSwitch = .controlOptionK
        effectiveKillSwitchSymbol = policyStore.effectiveKillSwitchDisplaySymbol
    }

    func clearKillSwitchShortcut() {
        policyStore.clearKillSwitchShortcut()
        effectiveKillSwitchSymbol = policyStore.effectiveKillSwitchDisplaySymbol
    }

    func setActionBudget(_ budget: SupervisedGUIActionBudget) {
        selectedActionBudget = budget
        scopeStore.mutateProfile(for: scopeState.selectedScopeID) { $0.guiActionBudget = budget.rawValue }
    }

    func setTerminalDuration(_ duration: SupervisedTerminalSessionDuration) {
        selectedTerminalDuration = duration
        scopeStore.mutateProfile(for: scopeState.selectedScopeID) {
            $0.terminalSessionDuration = duration.rawValue
            $0.terminalApprovalRequired = (duration == .perCommand) || $0.terminalApprovalRequired
        }
    }

    func setTerminalBudget(_ budget: SupervisedTerminalCommandBudget) {
        selectedTerminalBudget = budget
        scopeStore.mutateProfile(for: scopeState.selectedScopeID) { $0.terminalCommandBudget = budget.rawValue }
    }

    func setForwardSSHAgent(_ enabled: Bool) {
        forwardSSHAgent = enabled
        scopeStore.mutateProfile(for: scopeState.selectedScopeID) { $0.forwardSSHAgentSocket = enabled }
    }

    func setMiniHUDAutoShow(_ enabled: Bool) {
        miniHUDAutoShow = enabled
        policyStore.miniHUDAutoShowOnActivity = enabled
        policyStore.autoShowMiniHUDOnApproval = enabled
    }

    func setMiniHUDAutoHide(_ enabled: Bool) {
        miniHUDAutoHide = enabled
        policyStore.miniHUDAutoHideWhenIdle = enabled
    }
}

struct SpatialQuickSettingsModuleView: View {
    @ObservedObject var themeStore: ShermanStThemeStore
    let policyStore: SupervisedGUIPolicyStore
    @ObservedObject var floatingController: FloatingViewportWindowController
    @ObservedObject var projectWorkspaceManager: ProjectWorkspaceManager
    @ObservedObject var taskCompletionMonitor: TaskCompletionMonitor
    let selectedMode: ExecutionTargetMode
    let onSwitchMode: (ExecutionTargetMode) -> Void
    let onOpenFullSettings: () -> Void

    @StateObject private var quickModel = QuickSettingsPanelModel()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("// CONTROL PLANE QUICK SETTINGS")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(ObsidianPalette.cyan)
                    Spacer()
                    ObsidianActionButton(
                        title: "Full Settings (⌘,)",
                        symbol: "gearshape.fill",
                        tint: themeStore.accentColor,
                        filled: true,
                        compact: true,
                        action: onOpenFullSettings
                    )
                }

                ProfileScopeSelectorBar(compact: true, showLifecycleActions: false)

                executionModeSection

                themeAndAccentSection

                // GUI Supervision & Security
                VStack(alignment: .leading, spacing: 9) {
                    Text("GUI SUPERVISION & SECURITY")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundStyle(ObsidianPalette.amber)

                    VStack(alignment: .leading, spacing: 6) {
                        Text("GUI SESSION DURATION")
                            .font(.system(size: 9.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                        ObsidianRadioGroup(
                            options: SupervisedGUISessionDuration.allCases,
                            selection: Binding(
                                get: { quickModel.selectedSessionDuration },
                                set: { quickModel.setSessionDuration($0) }
                            ),
                            label: { $0.displayName },
                            tint: ObsidianPalette.amber
                        )
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("ACTION BUDGET")
                            .font(.system(size: 9.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                        ObsidianRadioGroup(
                            options: SupervisedGUIActionBudget.allCases,
                            selection: Binding(
                                get: { quickModel.selectedActionBudget },
                                set: { quickModel.setActionBudget($0) }
                            ),
                            label: { $0.displayName },
                            tint: ObsidianPalette.cyan
                        )
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("KILL-SWITCH")
                            .font(.system(size: 9.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                        ObsidianShortcutRecorderButton(
                            title: nil,
                            currentSymbol: quickModel.effectiveKillSwitchSymbol,
                            defaultSymbol: EmergencyKillSwitchShortcut.controlOptionK.displaySymbol,
                            tint: ObsidianPalette.crimson,
                            menuController: .shared,
                            conflictsWith: { policyStore.effectiveMiniHUDHotkey },
                            onRecord: { quickModel.setCustomKillSwitch($0) },
                            onReset: { quickModel.resetKillSwitchToDefault() },
                            onClear: { quickModel.clearKillSwitchShortcut() }
                        )
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(ObsidianPalette.subtleFill, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(ObsidianPalette.amber.opacity(0.20), lineWidth: 1))
                .onReceive(NotificationCenter.default.publisher(for: SupervisedGUIPolicyStore.killSwitchDidChangeNotification)) { _ in
                    quickModel.reload()
                }

                // Terminal Supervision & Security
                VStack(alignment: .leading, spacing: 9) {
                    Text("TERMINAL SUPERVISION & SECURITY")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundStyle(ObsidianPalette.teal)

                    VStack(alignment: .leading, spacing: 6) {
                        Text("TERMINAL SESSION DURATION")
                            .font(.system(size: 9.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                        ObsidianRadioGroup(
                            options: SupervisedTerminalSessionDuration.allCases,
                            selection: Binding(
                                get: { quickModel.selectedTerminalDuration },
                                set: { quickModel.setTerminalDuration($0) }
                            ),
                            label: { $0.displayName },
                            tint: ObsidianPalette.teal
                        )
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("TERMINAL COMMAND BUDGET")
                            .font(.system(size: 9.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                        ObsidianRadioGroup(
                            options: SupervisedTerminalCommandBudget.allCases,
                            selection: Binding(
                                get: { quickModel.selectedTerminalBudget },
                                set: { quickModel.setTerminalBudget($0) }
                            ),
                            label: { $0.displayName },
                            tint: ObsidianPalette.cyan
                        )
                    }

                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text("Forward macOS SSH Agent (`SSH_AUTH_SOCK`)")
                                .font(.system(size: 11, weight: .medium))
                            Text("Pass scrubbed SSH agent socket into approved terminal commands")
                                .font(.system(size: 9.5))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        ObsidianToggleSwitch(
                            isOn: Binding(
                                get: { quickModel.forwardSSHAgent },
                                set: { quickModel.setForwardSSHAgent($0) }
                            ),
                            tint: ObsidianPalette.amber
                        )
                    }
                }
                .padding(10)
                .background(ObsidianPalette.subtleFill, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(ObsidianPalette.teal.opacity(0.20), lineWidth: 1))

                // Runs & AI Completion Alerts
                VStack(alignment: .leading, spacing: 8) {
                    Text("RUNS & COMPLETION ALERTS")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundStyle(.secondary)

                    HStack {
                        Text("Auto-start new Run per GUI / AI session")
                            .font(.system(size: 11))
                        Spacer()
                        ObsidianToggleSwitch(isOn: $projectWorkspaceManager.autoStartNewRunPerSession, tint: ObsidianPalette.emerald)
                    }

                    HStack(spacing: 10) {
                        Text("Cooldown")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                        ObsidianRadioGroup(
                            options: TaskCompletionMonitor.cooldownOptions,
                            selection: $taskCompletionMonitor.idleCooldownSeconds,
                            label: { "\(Int($0))s" },
                            tint: ObsidianPalette.emerald
                        )

                        Spacer()

                        HStack(spacing: 5) {
                            Text("Sound").font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
                            ObsidianToggleSwitch(isOn: $taskCompletionMonitor.playCompletionChime, tint: ObsidianPalette.emerald)
                        }

                        HStack(spacing: 5) {
                            Text("Banner").font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
                            ObsidianToggleSwitch(isOn: $taskCompletionMonitor.systemNotificationsEnabled, tint: ObsidianPalette.emerald)
                        }
                    }
                }
                .padding(10)
                .background(ObsidianPalette.subtleFill, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(ObsidianPalette.emerald.opacity(0.20), lineWidth: 1))

                // Mini HUD & Floating PiP Controls
                VStack(alignment: .leading, spacing: 8) {
                    Text("MINI HUD & FLOATING PIP")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundStyle(.secondary)

                    HStack {
                        Text("Auto-show Mini HUD on activity")
                            .font(.system(size: 11))
                        Spacer()
                        ObsidianToggleSwitch(
                            isOn: Binding(
                                get: { quickModel.miniHUDAutoShow },
                                set: { quickModel.setMiniHUDAutoShow($0) }
                            ),
                            tint: ObsidianPalette.cyan
                        )
                    }

                    HStack {
                        Text("Auto-hide Mini HUD when standby")
                            .font(.system(size: 11))
                        Spacer()
                        ObsidianToggleSwitch(
                            isOn: Binding(
                                get: { quickModel.miniHUDAutoHide },
                                set: { quickModel.setMiniHUDAutoHide($0) }
                            ),
                            tint: ObsidianPalette.cyan
                        )
                    }

                    Divider().overlay(ObsidianPalette.hairline)

                    HStack(spacing: 10) {
                        Text("Screen PiP")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                        ObsidianToggleSwitch(isOn: $floatingController.screenAlwaysOnTop, tint: ObsidianPalette.cyan)
                        Spacer()
                        Text("\(Int(round(floatingController.screenOpacity * 100)))%")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(ObsidianPalette.cyan)
                        Slider(value: $floatingController.screenOpacity, in: 0.35...1.0)
                            .controlSize(.small)
                            .tint(ObsidianPalette.cyan)
                            .frame(width: 96)
                    }

                    HStack(spacing: 10) {
                        Text("Term PiP  ")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                        ObsidianToggleSwitch(isOn: $floatingController.terminalAlwaysOnTop, tint: ObsidianPalette.teal)
                        Spacer()
                        Text("\(Int(round(floatingController.terminalOpacity * 100)))%")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(ObsidianPalette.teal)
                        Slider(value: $floatingController.terminalOpacity, in: 0.35...1.0)
                            .controlSize(.small)
                            .tint(ObsidianPalette.teal)
                            .frame(width: 96)
                    }
                }
                .padding(10)
                .background(ObsidianPalette.subtleFill, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(ObsidianPalette.cyan.opacity(0.20), lineWidth: 1))
            }
            .padding(14)
            .padding(.bottom, 76)
        }
        .background(ObsidianPalette.canvas.opacity(0.75))
    }

    @ViewBuilder
    private var executionModeSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("EXECUTION MODE")
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .foregroundStyle(.secondary)
            HStack(spacing: 6) {
                ForEach(ExecutionTargetMode.allCases) { mode in
                    let isSelected = selectedMode == mode
                    Button {
                        onSwitchMode(mode)
                    } label: {
                        Text(mode.displayName)
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .lineLimit(1)
                            .foregroundStyle(isSelected ? .white : .secondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                            .frame(maxWidth: .infinity)
                            .contentShape(Rectangle())
                            .background(isSelected ? mode.modeAccentColor.opacity(0.24) : ObsidianPalette.subtleFill, in: RoundedRectangle(cornerRadius: 8))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8)
                                    .strokeBorder(isSelected ? mode.modeAccentColor.opacity(0.75) : ObsidianPalette.hairline, lineWidth: 1)
                            )
                    }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                }
            }
        }
        .padding(10)
        .background(ObsidianPalette.subtleFill, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(ObsidianPalette.cyan.opacity(0.18), lineWidth: 1))
    }

    @ViewBuilder
    private var themeAndAccentSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("THEME & NEON ACCENT")
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .foregroundStyle(.secondary)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(AppThemePreset.allCases) { preset in
                        let active = themeStore.themePreset == preset
                        Button {
                            themeStore.themePreset = preset
                        } label: {
                            Text(preset.displayName)
                                .font(.system(size: 10, weight: active ? .bold : .medium, design: .monospaced))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .foregroundStyle(active ? themeStore.accentColor : .secondary)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4.5)
                                .contentShape(Rectangle())
                                .background(active ? themeStore.accentColor.opacity(0.16) : ObsidianPalette.subtleFill, in: Capsule())
                                .overlay(Capsule().strokeBorder(active ? themeStore.accentColor.opacity(0.60) : ObsidianPalette.hairline, lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                        .focusEffectDisabled()
                    }
                }
            }

            HStack(spacing: 8) {
                Text("Accent")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.secondary)
                Spacer()
                HStack(spacing: 6) {
                    ForEach(ThemeAccentPalette.allCases) { palette in
                        Button {
                            themeStore.accentPalette = palette
                        } label: {
                            Circle()
                                .fill(palette.color)
                                .frame(width: 17, height: 17)
                                .overlay(
                                    Circle()
                                        .strokeBorder(.white, lineWidth: themeStore.accentPalette == palette ? 2 : 0)
                                )
                        }
                        .buttonStyle(.plain)
                        .focusEffectDisabled()
                        .help(palette.displayName)
                    }
                }
            }
        }
        .padding(10)
        .background(ObsidianPalette.subtleFill, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(ObsidianPalette.cyan.opacity(0.18), lineWidth: 1))
    }
}

enum SpatialCommandNotifications {
    static let focusCommandBar = Notification.Name("ShermanSt.focusSpatialCommandBar")
    static let openStartupReadiness = Notification.Name("ShermanSt.openStartupReadiness")
    static let openQuickSetupGuide = Notification.Name("ShermanSt.openQuickSetupGuide")
    static let openDocumentationHub = Notification.Name("ShermanSt.openDocumentationHub")
    static let openVMAndDisplayStudio = Notification.Name("ShermanSt.openVMAndDisplayStudio")
    static let reopenMainWorkspace = Notification.Name("ShermanSt.reopenMainWorkspace")
}

// MARK: - Supporting Views (Connectors, Draggable Card, Gauges, Reticle)

private struct SpatialBezierConnectorsLayer: View {
    @ObservedObject var layoutStore: WorkspaceLayoutStore
    @ObservedObject var interactionModel: SpatialNodeInteractionModel
    @ObservedObject var telemetryModel: ExecutionTelemetryModel
    let selectedMode: ExecutionTargetMode
    let hasPendingApprovals: Bool

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 24.0)) { context in
            let phase = context.date.timeIntervalSinceReferenceDate
            Canvas { graphics, _ in
                let exec = interactionModel.displayedFrame(for: .executionStream, store: layoutStore)
                let screen = interactionModel.displayedFrame(for: .screenFeed, store: layoutStore)
                let gov = interactionModel.displayedFrame(for: .governanceTelemetry, store: layoutStore)
                let term = interactionModel.displayedFrame(for: .terminal, store: layoutStore)

                let baseColor = hasPendingApprovals
                    ? ObsidianPalette.amber
                    : (selectedMode == .hostMac ? ObsidianPalette.amber : ObsidianPalette.cyan)

                if layoutStore.isNodeOpen(.executionStream) && layoutStore.isNodeOpen(.screenFeed) {
                    drawConnector(
                        in: &graphics,
                        from: CGPoint(x: exec.x + exec.width, y: exec.y + exec.height * 0.34),
                        to: CGPoint(x: screen.x, y: screen.y + screen.height * 0.45),
                        color: baseColor,
                        phase: phase,
                        speed: telemetryModel.activeConnector?.route == .executionToScreen ? 0.95 : 0.35
                    )
                }
                if layoutStore.isNodeOpen(.executionStream) && layoutStore.isNodeOpen(.terminal) {
                    drawConnector(
                        in: &graphics,
                        from: CGPoint(x: exec.x + exec.width, y: exec.y + exec.height * 0.80),
                        to: CGPoint(x: term.x, y: term.y + term.height * 0.50),
                        color: telemetryModel.activeConnector?.route == .executionToTerminal ? ObsidianPalette.emerald : baseColor.opacity(0.75),
                        phase: phase + 0.4,
                        speed: telemetryModel.activeConnector?.route == .executionToTerminal ? 0.95 : 0.25
                    )
                }
                if layoutStore.isNodeOpen(.governanceTelemetry) && layoutStore.isNodeOpen(.screenFeed) {
                    drawConnector(
                        in: &graphics,
                        from: CGPoint(x: gov.x, y: gov.y + gov.height * 0.45),
                        to: CGPoint(x: screen.x + screen.width, y: screen.y + screen.height * 0.45),
                        color: hasPendingApprovals ? ObsidianPalette.amber : ObsidianPalette.teal,
                        phase: phase + 0.8,
                        speed: 0.4
                    )
                }
            }
            .allowsHitTesting(false)
        }
    }

    private func drawConnector(
        in context: inout GraphicsContext,
        from start: CGPoint,
        to end: CGPoint,
        color: Color,
        phase: TimeInterval,
        speed: Double
    ) {
        let dx = (end.x - start.x) * 0.48
        let c1 = CGPoint(x: start.x + dx, y: start.y)
        let c2 = CGPoint(x: end.x - dx, y: end.y)

        var path = Path()
        path.move(to: start)
        path.addCurve(to: end, control1: c1, control2: c2)

        context.stroke(path, with: .color(color.opacity(0.28)), lineWidth: 1.5)

        // Pulsing directional node traveling along the Bezier curve
        let t = (phase * speed).truncatingRemainder(dividingBy: 1.0)
        let pt = cubicBezierPoint(t: t, p0: start, p1: c1, p2: c2, p3: end)
        context.fill(
            Path(ellipseIn: CGRect(x: pt.x - 4.5, y: pt.y - 4.5, width: 9, height: 9)),
            with: .color(color.opacity(0.35))
        )
        context.fill(
            Path(ellipseIn: CGRect(x: pt.x - 2.3, y: pt.y - 2.3, width: 4.6, height: 4.6)),
            with: .color(color)
        )
    }

    private func cubicBezierPoint(t: Double, p0: CGPoint, p1: CGPoint, p2: CGPoint, p3: CGPoint) -> CGPoint {
        let u = 1.0 - t
        let tt = t * t
        let uu = u * u
        let uuu = uu * u
        let ttt = tt * t
        let x = uuu * p0.x + 3 * uu * t * p1.x + 3 * u * tt * p2.x + ttt * p3.x
        let y = uuu * p0.y + 3 * uu * t * p1.y + 3 * u * tt * p2.y + ttt * p3.y
        return CGPoint(x: x, y: y)
    }
}

private struct SpatialFloatingModuleCard<Content: View>: View {
    let nodeID: SpatialNodeID
    let frame: SpatialNodeFrame
    let renderedHeight: Double
    let canvasSize: CGSize
    @ObservedObject var themeStore: ShermanStThemeStore
    @ObservedObject var layoutStore: WorkspaceLayoutStore
    @ObservedObject var floatingController: FloatingViewportWindowController
    @ObservedObject var interactionModel: SpatialNodeInteractionModel
    let borderTint: Color
    let onDetachToFloatingWindow: () -> Void
    let content: Content

    init(
        nodeID: SpatialNodeID,
        frame: SpatialNodeFrame,
        renderedHeight: Double,
        canvasSize: CGSize,
        themeStore: ShermanStThemeStore,
        layoutStore: WorkspaceLayoutStore,
        floatingController: FloatingViewportWindowController,
        interactionModel: SpatialNodeInteractionModel,
        borderTint: Color,
        onDetachToFloatingWindow: @escaping () -> Void,
        @ViewBuilder content: () -> Content
    ) {
        self.nodeID = nodeID
        self.frame = frame
        self.renderedHeight = renderedHeight
        self.canvasSize = canvasSize
        self.themeStore = themeStore
        self.layoutStore = layoutStore
        self.floatingController = floatingController
        self.interactionModel = interactionModel
        self.borderTint = borderTint
        self.onDetachToFloatingWindow = onDetachToFloatingWindow
        self.content = content()
    }

    var body: some View {
        let isCollapsed = layoutStore.isNodeCollapsed(nodeID)
        let isLocked = layoutStore.isNodeLocked(nodeID)
        let isMaximized = (layoutStore.maximizedNodeID == nodeID)
        let isDetached = floatingController.isNodeDetached(nodeID)
        let moduleOpacity = layoutStore.nodeOpacity(for: nodeID)

        ZStack {
            VStack(spacing: 0) {
                // Smooth 120 FPS draggable monospace module header (double-click to Maximize/Restore)
                HStack(spacing: 6) {
                    Image(systemName: nodeID.symbolName)
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(ObsidianPalette.cyan)
                    Text(nodeID.title)
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundStyle(ObsidianPalette.cyan)
                        .lineLimit(1)

                    if isLocked {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 9))
                            .foregroundStyle(ObsidianPalette.amber)
                            .help("Position locked (unlock from header or context menu)")
                    }

                    Spacer(minLength: 4)

                    // Opacity Popover
                    Button {
                        interactionModel.openOpacityPopoverNode = (interactionModel.openOpacityPopoverNode == nodeID) ? nil : nodeID
                    } label: {
                        Image(systemName: "circle.lefthalf.filled")
                            .font(.system(size: 10))
                            .foregroundStyle(moduleOpacity < 0.99 ? ObsidianPalette.cyan : .secondary)
                            .padding(3)
                    }
                    .buttonStyle(.plain)
                    .help("Module transparency (\(Int(round(moduleOpacity * 100)))%)")
                    .popover(
                        isPresented: Binding(
                            get: { interactionModel.openOpacityPopoverNode == nodeID },
                            set: { open in
                                if !open && interactionModel.openOpacityPopoverNode == nodeID {
                                    interactionModel.openOpacityPopoverNode = nil
                                }
                            }
                        ),
                        arrowEdge: .bottom
                    ) {
                        moduleOpacityPopover(currentOpacity: moduleOpacity)
                    }

                    // Window-Shade Collapse / Expand
                    Button {
                        withAnimation(.spring(response: 0.22, dampingFraction: 0.85)) {
                            layoutStore.toggleNodeCollapsed(nodeID)
                        }
                    } label: {
                        Image(systemName: isCollapsed ? "chevron.down" : "chevron.up")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.secondary)
                            .padding(3)
                    }
                    .buttonStyle(.plain)
                    .help(isCollapsed ? "Expand module" : "Collapse module to header bar")

                    // Lock / Unlock Position
                    Button {
                        layoutStore.toggleNodeLocked(nodeID)
                    } label: {
                        Image(systemName: isLocked ? "lock.fill" : "lock.open")
                            .font(.system(size: 9))
                            .foregroundStyle(isLocked ? ObsidianPalette.amber : .secondary)
                            .padding(3)
                    }
                    .buttonStyle(.plain)
                    .help(isLocked ? "Unlock position and resize" : "Pin/Lock position so panel cannot be accidentally moved")

                    // Maximize / Restore
                    Button {
                        withAnimation(.spring(response: 0.22, dampingFraction: 0.85)) {
                            layoutStore.toggleNodeMaximized(nodeID)
                        }
                    } label: {
                        Image(systemName: isMaximized ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 9))
                            .foregroundStyle(isMaximized ? ObsidianPalette.cyan : .secondary)
                            .padding(3)
                    }
                    .buttonStyle(.plain)
                    .help(isMaximized ? "Restore module size (Esc)" : "Maximize module to fill workspace")

                    // Detach to Floating macOS Window / Dock Back
                    Button {
                        if isDetached {
                            floatingController.dockSpatialNode(nodeID)
                        } else {
                            onDetachToFloatingWindow()
                        }
                    } label: {
                        Image(systemName: isDetached ? "pip.exit" : "macwindow.on.rectangle")
                            .font(.system(size: 9))
                            .foregroundStyle(isDetached ? ObsidianPalette.cyan : .secondary)
                            .padding(3)
                    }
                    .buttonStyle(.plain)
                    .help(isDetached ? "Dock floating window back into Workspace" : "Detach into a native Always-on-Top floating macOS window")

                    // Minimize / Close to Bottom Dock
                    Button {
                        withAnimation(.spring(response: 0.22, dampingFraction: 0.85)) {
                            if layoutStore.maximizedNodeID == nodeID {
                                layoutStore.maximizedNodeID = nil
                            }
                            layoutStore.setNodeOpen(nodeID, isOpen: false)
                        }
                    } label: {
                        Image(systemName: nodeID.isDefaultNode ? "minus" : "xmark")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.secondary)
                            .padding(3)
                    }
                    .buttonStyle(.plain)
                    .help("Minimize / Dock \(nodeID.shortLabel) to bottom bar (⌘\(nodeID.keyboardShortcutDigit))")
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .frame(height: 36)
                .background(ObsidianPalette.subtleFill)
                .contentShape(Rectangle())
                .onTapGesture(count: 2) {
                    withAnimation(.spring(response: 0.22, dampingFraction: 0.85)) {
                        layoutStore.toggleNodeMaximized(nodeID)
                    }
                }
                .obsidianContextMenu(controller: .shared, title: nodeID.shortLabel) {
                    moduleHeaderMenuItems(
                        isCollapsed: isCollapsed,
                        isLocked: isLocked,
                        isMaximized: isMaximized,
                        isDetached: isDetached
                    )
                }
                .onHover { hovering in
                    guard !isLocked, !isMaximized else {
                        NSCursor.arrow.set()
                        return
                    }
                    if interactionModel.activeDragNode == nodeID {
                        NSCursor.closedHand.set()
                    } else if hovering {
                        NSCursor.openHand.set()
                    } else {
                        NSCursor.arrow.set()
                    }
                }
                .highPriorityGesture(
                    DragGesture(minimumDistance: 2, coordinateSpace: .named("spatialCanvas"))
                        .onChanged { value in
                            guard !isLocked, !isMaximized else { return }
                            NSCursor.closedHand.set()
                            interactionModel.updateDrag(
                                nodeID: nodeID,
                                baseFrame: frame,
                                translation: value.translation,
                                zoom: layoutStore.canvasZoom,
                                canvasSize: canvasSize,
                                store: layoutStore
                            )
                        }
                        .onEnded { _ in
                            NSCursor.openHand.set()
                            interactionModel.endDrag(nodeID: nodeID, store: layoutStore)
                        }
                )

                if !isCollapsed {
                    Divider()
                        .overlay(borderTint.opacity(0.6))

                    content
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .background(themeStore.elevatedSurfaceColor, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .background(.ultraThinMaterial.opacity(0.5), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(borderTint, lineWidth: 1)
            )
            .shadow(color: Color.black.opacity(0.42), radius: 16, y: 8)
            .opacity(moduleOpacity)

            if !isCollapsed && !isLocked && !isMaximized {
                perimeterResizeHandles
            }
        }
    }

    private func moduleOpacityPopover(currentOpacity: Double) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Module Opacity (\(Int(round(currentOpacity * 100)))%)")
                .font(.caption.weight(.semibold))
            Slider(
                value: Binding(
                    get: { layoutStore.nodeOpacity(for: nodeID) },
                    set: { layoutStore.setNodeOpacity($0, for: nodeID) }
                ),
                in: 0.35...1.0
            )
            .frame(width: 170)
            HStack(spacing: 6) {
                ForEach([1.0, 0.85, 0.70, 0.50], id: \.self) { preset in
                    Button("\(Int(preset * 100))%") {
                        layoutStore.setNodeOpacity(preset, for: nodeID)
                    }
                    .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, prominent: abs(currentOpacity - preset) < 0.03, compact: true))
                }
            }
        }
        .padding(12)
        .background(ObsidianPalette.canvas)
        .preferredColorScheme(ShermanStThemeStore.shared.preferredColorScheme)
    }

    private func moduleHeaderMenuItems(
        isCollapsed: Bool,
        isLocked: Bool,
        isMaximized: Bool,
        isDetached: Bool
    ) -> [ObsidianContextMenuItem] {
        var items: [ObsidianContextMenuItem] = [
            .section(id: "mod.opacitySec", title: "Opacity")
        ]
        for preset in [1.0, 0.85, 0.70, 0.50] {
            items.append(.action(
                id: "mod.op.\(Int(preset * 100))",
                title: "\(Int(preset * 100))%",
                isChecked: abs(layoutStore.nodeOpacity(for: nodeID) - preset) < 0.03
            ) {
                layoutStore.setNodeOpacity(preset, for: nodeID)
            })
        }
        items.append(.divider(id: "mod.div1"))
        items.append(.action(id: "mod.shade", title: isCollapsed ? "Expand Shade" : "Collapse Shade", symbol: isCollapsed ? "chevron.down" : "chevron.up") {
            layoutStore.toggleNodeCollapsed(nodeID)
        })
        items.append(.action(id: "mod.max", title: isMaximized ? "Restore Size" : "Maximize to Viewport", shortcut: isMaximized ? "Esc" : nil, symbol: "arrow.up.left.and.arrow.down.right") {
            layoutStore.toggleNodeMaximized(nodeID)
        })
        items.append(.action(id: "mod.lock", title: isLocked ? "Unlock Position" : "Lock Position", symbol: isLocked ? "lock.open" : "lock.fill") {
            layoutStore.toggleNodeLocked(nodeID)
        })
        items.append(.action(id: "mod.detach", title: isDetached ? "Dock Back into Canvas" : "Detach to Floating Window", symbol: "macwindow.on.rectangle") {
            if isDetached {
                floatingController.dockSpatialNode(nodeID)
            } else {
                onDetachToFloatingWindow()
            }
        })
        items.append(.action(id: "mod.reset", title: "Reset Module Size & Position", symbol: "arrow.counterclockwise") {
            layoutStore.resetFrame(for: nodeID, in: canvasSize)
        })
        items.append(.divider(id: "mod.div2"))
        items.append(.action(id: "mod.close", title: "Close / Minimize to Dock", symbol: "xmark", isDestructive: true) {
            layoutStore.setNodeOpen(nodeID, isOpen: false)
        })
        return items
    }

    // 8-direction invisible edge & corner resize hit strips (6–8pt perimeter)
    @ViewBuilder
    private var perimeterResizeHandles: some View {
        let stripThickness: CGFloat = 7
        let cornerSize: CGFloat = 13

        // North / South horizontal strips
        VStack(spacing: 0) {
            resizeHitZone(edge: .north)
                .frame(height: stripThickness)
                .padding(.horizontal, cornerSize)
            Spacer()
            resizeHitZone(edge: .south)
                .frame(height: stripThickness)
                .padding(.horizontal, cornerSize)
        }
        // West / East vertical strips
        HStack(spacing: 0) {
            resizeHitZone(edge: .west)
                .frame(width: stripThickness)
                .padding(.vertical, cornerSize)
            Spacer()
            resizeHitZone(edge: .east)
                .frame(width: stripThickness)
                .padding(.vertical, cornerSize)
        }
        // 4 Corners
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                resizeHitZone(edge: .northWest).frame(width: cornerSize, height: cornerSize)
                Spacer()
                resizeHitZone(edge: .northEast).frame(width: cornerSize, height: cornerSize)
            }
            Spacer()
            HStack(spacing: 0) {
                resizeHitZone(edge: .southWest).frame(width: cornerSize, height: cornerSize)
                Spacer()
                resizeHitZone(edge: .southEast).frame(width: cornerSize, height: cornerSize)
            }
        }
    }

    private func resizeHitZone(edge: SpatialResizeEdge) -> some View {
        Color.clear
            .contentShape(Rectangle())
            .onHover { hovering in
                if hovering || (interactionModel.activeResizeNode == nodeID && interactionModel.activeResizeEdge == edge) {
                    edge.cursor.set()
                } else {
                    NSCursor.arrow.set()
                }
            }
            .highPriorityGesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .named("spatialCanvas"))
                    .onChanged { value in
                        edge.cursor.set()
                        interactionModel.updateResize(
                            edge: edge,
                            nodeID: nodeID,
                            baseFrame: frame,
                            translation: value.translation,
                            zoom: layoutStore.canvasZoom,
                            canvasSize: canvasSize,
                            store: layoutStore
                        )
                    }
                    .onEnded { _ in
                        NSCursor.arrow.set()
                        interactionModel.endResize(nodeID: nodeID, store: layoutStore)
                    }
            )
    }
}

private struct MouseDownCanvasZOrderBridge: NSViewRepresentable {
    @ObservedObject var layoutStore: WorkspaceLayoutStore
    @ObservedObject var interactionModel: SpatialNodeInteractionModel
    let canvasSize: CGSize

    func makeCoordinator() -> Coordinator {
        Coordinator(layoutStore: layoutStore, interactionModel: interactionModel)
    }

    func makeNSView(context: Context) -> FlippedCanvasProbeNSView {
        let view = FlippedCanvasProbeNSView()
        context.coordinator.attach(to: view, canvasSize: canvasSize)
        return view
    }

    func updateNSView(_ nsView: FlippedCanvasProbeNSView, context: Context) {
        context.coordinator.canvasSize = canvasSize
        context.coordinator.attach(to: nsView, canvasSize: canvasSize)
    }

    static func dismantleNSView(_ nsView: FlippedCanvasProbeNSView, coordinator: Coordinator) {
        coordinator.detach()
    }

    @MainActor
    final class Coordinator {
        let layoutStore: WorkspaceLayoutStore
        let interactionModel: SpatialNodeInteractionModel
        var canvasSize: CGSize = .zero
        private weak var hostView: FlippedCanvasProbeNSView?
        private var monitorToken: Any?

        init(layoutStore: WorkspaceLayoutStore, interactionModel: SpatialNodeInteractionModel) {
            self.layoutStore = layoutStore
            self.interactionModel = interactionModel
        }

        func attach(to view: FlippedCanvasProbeNSView, canvasSize: CGSize) {
            self.hostView = view
            self.canvasSize = canvasSize
            guard monitorToken == nil else { return }
            monitorToken = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
                self?.handleMouseDown(event)
                return event
            }
        }

        func detach() {
            if let monitorToken {
                NSEvent.removeMonitor(monitorToken)
                self.monitorToken = nil
            }
        }

        private func handleMouseDown(_ event: NSEvent) {
            guard let hostView,
                  let window = hostView.window,
                  event.window === window,
                  layoutStore.maximizedNodeID == nil else {
                return
            }
            let localPt = hostView.convert(event.locationInWindow, from: nil)
            guard hostView.bounds.contains(localPt) else { return }
            let zoom = max(0.5, layoutStore.canvasZoom)
            let canvasX = (Double(localPt.x) - layoutStore.canvasPanX) / zoom
            let canvasY = (Double(localPt.y) - layoutStore.canvasPanY) / zoom

            for nodeID in layoutStore.nodeZOrder.reversed() where layoutStore.isNodeOpen(nodeID) {
                let frame = interactionModel.displayedFrame(for: nodeID, store: layoutStore, canvasSize: canvasSize)
                let h = layoutStore.isNodeCollapsed(nodeID) ? 38.0 : frame.height
                if canvasX >= frame.x && canvasX <= (frame.x + frame.width) &&
                    canvasY >= frame.y && canvasY <= (frame.y + h) {
                    if layoutStore.nodeZOrder.last != nodeID {
                        layoutStore.bringToFront(nodeID)
                    }
                    return
                }
            }
        }
    }
}

private final class FlippedCanvasProbeNSView: NSView {
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

struct TelemetryGaugeTile: View {
    let title: String
    let valueText: String
    let fraction: Double
    let sparkline: [Double]
    let color: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                ZStack {
                    Circle()
                        .stroke(color.opacity(0.2), lineWidth: 4)
                    Circle()
                        .trim(from: 0, to: min(1.0, max(0.02, fraction)))
                        .stroke(color, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
                .frame(width: 24, height: 24)

                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundStyle(.secondary)
                    Text(valueText)
                        .font(.system(size: 12, weight: .bold, design: .monospaced))
                }
                Spacer(minLength: 0)
            }

            if sparkline.count >= 2 {
                GeometryReader { proxy in
                    Path { path in
                        let maxVal = max(100.0, sparkline.max() ?? 100.0)
                        for (idx, val) in sparkline.enumerated() {
                            let x = proxy.size.width * Double(idx) / Double(max(1, sparkline.count - 1))
                            let y = proxy.size.height * (1.0 - min(1.0, max(0.0, val / maxVal)))
                            if idx == 0 { path.move(to: CGPoint(x: x, y: y)) }
                            else { path.addLine(to: CGPoint(x: x, y: y)) }
                        }
                    }
                    .stroke(color, lineWidth: 1.5)
                }
                .frame(height: 18)
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity)
        .background(ObsidianPalette.subtleFill, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(color.opacity(0.22), lineWidth: 1))
    }
}

struct ReticleCrosshairBadge: View {
    let label: String

    var body: some View {
        VStack(spacing: 4) {
            ZStack {
                Circle()
                    .stroke(ObsidianPalette.cyan.opacity(0.45), lineWidth: 1.5)
                    .frame(width: 34, height: 34)
                Circle()
                    .stroke(ObsidianPalette.cyan, lineWidth: 2)
                    .frame(width: 14, height: 14)
                Rectangle()
                    .fill(ObsidianPalette.cyan)
                    .frame(width: 24, height: 1)
                Rectangle()
                    .fill(ObsidianPalette.cyan)
                    .frame(width: 1, height: 24)
            }
            Text(label)
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(ObsidianPalette.canvas.opacity(0.9), in: Capsule())
                .overlay(Capsule().strokeBorder(ObsidianPalette.cyan.opacity(0.6), lineWidth: 1))
        }
    }
}

struct WrapGridHStack<Content: View>: View {
    let spacing: CGFloat
    let content: Content

    init(spacing: CGFloat = 6, @ViewBuilder content: () -> Content) {
        self.spacing = spacing
        self.content = content()
    }

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 95), spacing: spacing)], alignment: .leading, spacing: spacing) {
            content
        }
    }
}
