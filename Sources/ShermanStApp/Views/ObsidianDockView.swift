import ShermanStCore
import SwiftUI

struct DockMagnificationMetrics: Equatable, Sendable {
    let boxSize: CGFloat
    let cornerRadius: CGFloat
    let symbolSize: CGFloat
    let liftY: CGFloat
    let zIndex: Double
    let isHovered: Bool

    static func forDistance(_ distance: Int?) -> DockMagnificationMetrics {
        switch distance {
        case 0:
            return DockMagnificationMetrics(
                boxSize: 48,
                cornerRadius: 12.5,
                symbolSize: 21,
                liftY: -6,
                zIndex: 30,
                isHovered: true
            )
        case 1:
            return DockMagnificationMetrics(
                boxSize: 42,
                cornerRadius: 11,
                symbolSize: 18.5,
                liftY: -2,
                zIndex: 5,
                isHovered: false
            )
        default:
            return DockMagnificationMetrics(
                boxSize: 38,
                cornerRadius: 10,
                symbolSize: 17,
                liftY: 0,
                zIndex: 1,
                isHovered: false
            )
        }
    }
}

@MainActor
private final class ObsidianDockHoverModel: ObservableObject {
    @Published var hoveredIndex: Int? = nil
}

struct ObsidianDockView: View {
    @ObservedObject var desktopStore: ObsidianDesktopStore
    @ObservedObject var menuController: ObsidianMenuOverlayController
    let telemetryModel: ExecutionTelemetryModel
    let activityLog: LocalActivityLog
    let approvalCenterModel: LocalApprovalCenterModel

    @StateObject private var hoverModel = ObsidianDockHoverModel()

    var body: some View {
        let dockGroups = ShermanAppKind.pinnedDockGroups
        let pinnedCount = ShermanAppKind.pinnedDockApps.count
        let dynamicItems = desktopStore.dynamicDockWindows

        HStack(alignment: .bottom, spacing: 6) {
            ForEach(Array(dockGroups.enumerated()), id: \.offset) { groupIdx, group in
                let baseSlotOffset = dockGroups.prefix(groupIdx).reduce(0) { $0 + $1.count }
                if groupIdx > 0 {
                    Rectangle()
                        .fill(ObsidianPalette.cyan.opacity(0.22))
                        .frame(width: 1, height: 28)
                        .padding(.horizontal, 3)
                        .padding(.bottom, 9)
                }
                ForEach(Array(group.enumerated()), id: \.element.id) { innerIdx, kind in
                    pinnedDockIcon(kind: kind, slotIndex: baseSlotOffset + innerIdx)
                }
            }

            if !dynamicItems.isEmpty {
                Rectangle()
                    .fill(ObsidianPalette.hairlineStrong)
                    .frame(width: 1, height: 32)
                    .padding(.horizontal, 4)
                    .padding(.bottom, 7)

                ForEach(Array(dynamicItems.enumerated()), id: \.element.id) { offset, win in
                    dynamicDockIcon(window: win, slotIndex: pinnedCount + offset)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background {
            ZStack {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(.ultraThinMaterial)
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(ObsidianPalette.canvas.opacity(0.88))
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(ObsidianPalette.cyan.opacity(0.24), lineWidth: 1)
            }
            .shadow(color: Color.black.opacity(0.55), radius: 18, y: 6)
        }
    }

    private func metrics(for slotIndex: Int) -> DockMagnificationMetrics {
        guard let hovered = hoverModel.hoveredIndex else {
            return DockMagnificationMetrics.forDistance(nil)
        }
        return DockMagnificationMetrics.forDistance(abs(hovered - slotIndex))
    }

    private func pinnedDockIcon(kind: ShermanAppKind, slotIndex: Int) -> some View {
        let isOpen = desktopStore.isAppOpen(kind)
        let metrics = metrics(for: slotIndex)

        return dockSlotContainer(
            slotIndex: slotIndex,
            title: kind.title,
            accent: kind.accentColor,
            metrics: metrics,
            indicatorVisible: isOpen,
            contextMenuTitle: kind.title,
            contextMenuItems: {
                var items: [ObsidianContextMenuItem] = [
                    .action(
                        id: "dock.open.\(kind.rawValue)",
                        title: isOpen ? "Show / Bring to Front" : "Open \(kind.title)",
                        symbol: kind.symbolName,
                        tint: kind.accentColor
                    ) {
                        _ = desktopStore.openOrFocusApp(kind)
                    }
                ]
                if let win = desktopStore.windows.first(where: { $0.appKind == kind }) {
                    items.append(.divider(id: "dock.div1.\(kind.rawValue)"))
                    if win.isMinimized {
                        items.append(.action(id: "dock.restore.\(win.id)", title: "Restore from Dock", symbol: "arrow.up.right.square") {
                            desktopStore.restoreWindow(id: win.id)
                        })
                    } else {
                        items.append(.action(id: "dock.min.\(win.id)", title: "Minimize to Dock", symbol: "minus.rectangle") {
                            desktopStore.minimizeWindow(id: win.id)
                        })
                    }
                    items.append(.action(id: "dock.shade.\(win.id)", title: win.isShaded ? "Expand Window" : "Shade Window", symbol: win.isShaded ? "chevron.down" : "chevron.up") {
                        desktopStore.toggleShadeWindow(id: win.id)
                    })
                    items.append(.action(id: "dock.tileL.\(win.id)", title: "Tile Left Half", symbol: "rectangle.lefthalf.inset.filled") {
                        desktopStore.tileWindow(id: win.id, edge: .left)
                    })
                    items.append(.action(id: "dock.tileR.\(win.id)", title: "Tile Right Half", symbol: "rectangle.righthalf.inset.filled") {
                        desktopStore.tileWindow(id: win.id, edge: .right)
                    })
                    items.append(.divider(id: "dock.div2.\(win.id)"))
                    items.append(.action(id: "dock.close.\(win.id)", title: "Close Window", symbol: "xmark", isDestructive: true) {
                        desktopStore.closeWindow(id: win.id)
                    })
                }
                return items
            },
            action: {
                menuController.dismissAll()
                _ = desktopStore.openOrFocusApp(kind)
            },
            tileContent: {
                squircleTile(
                    symbolName: kind.symbolName,
                    accent: kind.accentColor,
                    metrics: metrics
                )
                .overlay(alignment: .topTrailing) {
                    if kind == .approvals {
                        DockApprovalsCountBadge(approvalCenterModel: approvalCenterModel)
                    } else if kind == .securityMonitor {
                        DockSecurityDotBadge(telemetryModel: telemetryModel, activityLog: activityLog)
                    }
                }
            }
        )
    }

    private func dynamicDockIcon(window: DesktopWindowInstance, slotIndex: Int) -> some View {
        let metrics = metrics(for: slotIndex)

        return dockSlotContainer(
            slotIndex: slotIndex,
            title: window.title,
            accent: window.appKind.accentColor,
            metrics: metrics,
            indicatorVisible: true,
            contextMenuTitle: window.title,
            contextMenuItems: {
                var items: [ObsidianContextMenuItem] = [
                    .action(id: "dyn.focus.\(window.id)", title: "Show / Bring to Front", symbol: window.appKind.symbolName, tint: window.appKind.accentColor) {
                        desktopStore.focusWindow(id: window.id)
                    }
                ]
                if !window.isMinimized {
                    items.append(.action(id: "dyn.min.\(window.id)", title: "Minimize to Dock", symbol: "minus.rectangle") {
                        desktopStore.minimizeWindow(id: window.id)
                    })
                }
                items.append(.action(id: "dyn.tileL.\(window.id)", title: "Tile Left Half", symbol: "rectangle.lefthalf.inset.filled") {
                    desktopStore.tileWindow(id: window.id, edge: .left)
                })
                items.append(.action(id: "dyn.tileR.\(window.id)", title: "Tile Right Half", symbol: "rectangle.righthalf.inset.filled") {
                    desktopStore.tileWindow(id: window.id, edge: .right)
                })
                items.append(.divider(id: "dyn.div.\(window.id)"))
                items.append(.action(id: "dyn.close.\(window.id)", title: "Close Window", symbol: "xmark", isDestructive: true) {
                    desktopStore.closeWindow(id: window.id)
                })
                return items
            },
            action: {
                menuController.dismissAll()
                desktopStore.focusWindow(id: window.id)
            },
            tileContent: {
                squircleTile(
                    symbolName: window.appKind.symbolName,
                    accent: window.appKind.accentColor,
                    metrics: metrics
                )
                .overlay(alignment: .bottomTrailing) {
                    if window.isMinimized {
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(ObsidianPalette.amber)
                            .background(ObsidianPalette.canvas, in: Circle())
                            .offset(x: 3, y: 3)
                    }
                }
            }
        )
    }

    private func dockSlotContainer<TileContent: View>(
        slotIndex: Int,
        title: String,
        accent: Color,
        metrics: DockMagnificationMetrics,
        indicatorVisible: Bool,
        contextMenuTitle: String,
        contextMenuItems: @escaping @MainActor () -> [ObsidianContextMenuItem],
        action: @escaping () -> Void,
        @ViewBuilder tileContent: () -> TileContent
    ) -> some View {
        // Stable bottom-anchored outer slot prevents hover-exit oscillation while inner icon lifts upward.
        VStack(spacing: 3) {
            Button(action: action) {
                tileContent()
                    .offset(y: metrics.liftY)
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()

            Circle()
                .fill(indicatorVisible ? accent : Color.clear)
                .frame(width: 4, height: 4)
        }
        .frame(width: metrics.boxSize, height: 45, alignment: .bottom)
        .contentShape(Rectangle())
        .overlay(alignment: .top) {
            if metrics.isHovered {
                dockTooltipBubble(title: title)
                    .offset(y: -40)
                    .transition(.opacity)
            }
        }
        .zIndex(metrics.zIndex)
        .onHover { hovering in
            withAnimation(.interactiveSpring(response: 0.22, dampingFraction: 0.82)) {
                if hovering {
                    hoverModel.hoveredIndex = slotIndex
                } else if hoverModel.hoveredIndex == slotIndex {
                    hoverModel.hoveredIndex = nil
                }
            }
        }
        .obsidianContextMenu(
            controller: menuController,
            title: contextMenuTitle,
            items: contextMenuItems
        )
    }

    private func squircleTile(
        symbolName: String,
        accent: Color,
        metrics: DockMagnificationMetrics
    ) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: metrics.cornerRadius, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [
                            accent.opacity(metrics.isHovered ? 0.36 : 0.22),
                            Color(red: 0.08, green: 0.11, blue: 0.17)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
            Image(systemName: symbolName)
                .font(.system(size: metrics.symbolSize, weight: .semibold))
                .foregroundStyle(accent)
        }
        .frame(width: metrics.boxSize, height: metrics.boxSize)
        .background(
            RoundedRectangle(cornerRadius: metrics.cornerRadius, style: .continuous)
                .strokeBorder(accent.opacity(metrics.isHovered ? 0.78 : 0.32), lineWidth: 1)
        )
        .shadow(
            color: metrics.isHovered ? accent.opacity(0.28) : Color.clear,
            radius: metrics.isHovered ? 10 : 0,
            y: metrics.isHovered ? 4 : 0
        )
    }

    private func dockTooltipBubble(title: String) -> some View {
        Text(title)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(.primary)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background {
                ZStack {
                    Capsule().fill(ObsidianPalette.canvas.opacity(0.95))
                    Capsule().strokeBorder(ObsidianPalette.cyan.opacity(0.35), lineWidth: 1)
                }
                .shadow(radius: 6)
            }
            .allowsHitTesting(false)
    }
}

private struct DockApprovalsCountBadge: View {
    let approvalCenterModel: LocalApprovalCenterModel

    var body: some View {
        let pendingCount = approvalCenterModel.pendingChallenges.count
        if pendingCount > 0 {
            Text("\(pendingCount)")
                .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                .foregroundStyle(.black)
                .padding(.horizontal, 4.5)
                .padding(.vertical, 1)
                .background(ObsidianPalette.amber, in: Capsule())
                .offset(x: 4, y: -4)
        }
    }
}

private struct DockSecurityDotBadge: View {
    @ObservedObject var telemetryModel: ExecutionTelemetryModel
    @ObservedObject var activityLog: LocalActivityLog

    private var hasRecentSecurityBlock: Bool {
        let now = Date()
        if let step = telemetryModel.steps.first(where: { $0.status == .blocked || $0.status == .failed }),
           now.timeIntervalSince(step.timestamp) <= 120 {
            return true
        }
        if let entry = activityLog.entries.first(where: { $0.outcome == .blocked || $0.outcome == .denied }),
           now.timeIntervalSince(entry.timestamp) <= 120 {
            return true
        }
        return false
    }

    var body: some View {
        if hasRecentSecurityBlock {
            Circle()
                .fill(ObsidianPalette.crimson)
                .frame(width: 8, height: 8)
                .overlay(Circle().stroke(ObsidianPalette.canvas, lineWidth: 1.5))
                .offset(x: 2, y: -2)
        }
    }
}
