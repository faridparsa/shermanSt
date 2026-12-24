import AppKit
import SwiftUI

private enum WindowResizeDirection: CaseIterable {
    case top
    case bottom
    case leading
    case trailing
    case topLeading
    case topTrailing
    case bottomLeading
    case bottomTrailing

    @MainActor
    var cursor: NSCursor {
        switch self {
        case .leading, .trailing:
            return .resizeLeftRight
        case .top, .bottom:
            return .resizeUpDown
        case .topLeading, .bottomTrailing:
            return Self.diagonalNWSECursor
        case .topTrailing, .bottomLeading:
            return Self.diagonalNESWCursor
        }
    }

    @MainActor
    private static let diagonalNWSECursor: NSCursor = {
        let size = NSSize(width: 16, height: 16)
        let img = NSImage(size: size)
        img.lockFocus()
        let path = NSBezierPath()
        path.lineWidth = 1.6
        NSColor.black.setStroke()
        path.move(to: NSPoint(x: 3.5, y: 12.5))
        path.line(to: NSPoint(x: 12.5, y: 3.5))
        path.stroke()
        let inner = NSBezierPath()
        inner.lineWidth = 1.2
        NSColor.white.setStroke()
        inner.move(to: NSPoint(x: 3.5, y: 12.5))
        inner.line(to: NSPoint(x: 12.5, y: 3.5))
        // arrowheads
        inner.move(to: NSPoint(x: 3.5, y: 8.5))
        inner.line(to: NSPoint(x: 3.5, y: 12.5))
        inner.line(to: NSPoint(x: 7.5, y: 12.5))
        inner.move(to: NSPoint(x: 8.5, y: 3.5))
        inner.line(to: NSPoint(x: 12.5, y: 3.5))
        inner.line(to: NSPoint(x: 12.5, y: 7.5))
        inner.stroke()
        img.unlockFocus()
        return NSCursor(image: img, hotSpot: NSPoint(x: 8, y: 8))
    }()

    @MainActor
    private static let diagonalNESWCursor: NSCursor = {
        let size = NSSize(width: 16, height: 16)
        let img = NSImage(size: size)
        img.lockFocus()
        let inner = NSBezierPath()
        inner.lineWidth = 1.2
        NSColor.white.setStroke()
        inner.move(to: NSPoint(x: 3.5, y: 3.5))
        inner.line(to: NSPoint(x: 12.5, y: 12.5))
        inner.move(to: NSPoint(x: 3.5, y: 7.5))
        inner.line(to: NSPoint(x: 3.5, y: 3.5))
        inner.line(to: NSPoint(x: 7.5, y: 3.5))
        inner.move(to: NSPoint(x: 8.5, y: 12.5))
        inner.line(to: NSPoint(x: 12.5, y: 12.5))
        inner.line(to: NSPoint(x: 12.5, y: 8.5))
        inner.stroke()
        img.unlockFocus()
        return NSCursor(image: img, hotSpot: NSPoint(x: 8, y: 8))
    }()
}

@MainActor
private final class WindowChromeState: ObservableObject {
    @Published var isOpacityPopoverOpen: Bool = false
    @Published var transientFrame: SpatialNodeFrame? = nil
    @Published var isHoveringHeader: Bool = false

    // Non-@Published drag anchors avoid extra view invalidations.
    var dragStartFrame: SpatialNodeFrame? = nil
    var resizeStartFrame: SpatialNodeFrame? = nil
    var isDraggingMove: Bool = false
    var isResizing: Bool = false
}

struct ObsidianDesktopWindowView<Content: View>: View {
    let window: DesktopWindowInstance
    let isFocused: Bool
    let desktopBounds: CGSize
    let interactionModel: DesktopWindowInteractionModel
    @ObservedObject var menuController: ObsidianMenuOverlayController
    let onFocus: () -> Void
    let onCommitFrame: (SpatialNodeFrame) -> Void
    let onClose: () -> Void
    let onMinimize: () -> Void
    let onToggleZoom: () -> Void
    let onToggleShade: () -> Void
    let onToggleLock: () -> Void
    let onSetOpacity: (Double) -> Void
    let onTileLeft: () -> Void
    let onTileRight: () -> Void
    let onCenter: () -> Void
    @ViewBuilder let content: () -> Content

    @StateObject private var chromeState = WindowChromeState()

    var body: some View {
        let currentFrame = chromeState.transientFrame ?? window.frame
        let accent = window.appKind.accentColor
        let visibleHeight: Double = window.isShaded ? DesktopSnapEngine.headerHeight : currentFrame.height

        VStack(spacing: 0) {
            obsidianHeaderBar(accent: accent)

            if !window.isShaded {
                Rectangle()
                    .fill(isFocused ? accent.opacity(0.28) : ObsidianPalette.hoverFill)
                    .frame(height: 1)

                content()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()
            }
        }
        .frame(width: currentFrame.width, height: visibleHeight)
        .background(
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(.ultraThinMaterial)
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(ObsidianPalette.canvas.opacity(0.92))
            }
        )
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(
                    isFocused ? accent.opacity(0.55) : ObsidianPalette.hairline,
                    lineWidth: isFocused ? 1.25 : 1.0
                )
        )
        .opacity(window.opacity)
        // Guarantee full hit-testing across all opacity levels (0.35...1.0) in both Light & Dark modes.
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.primary.opacity(0.008))
                .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        )
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .shadow(
            color: isFocused ? Color.black.opacity(0.58) : Color.black.opacity(0.32),
            radius: isFocused ? 22 : 10,
            x: 0,
            y: isFocused ? 10 : 4
        )
        .shadow(
            color: isFocused ? accent.opacity(0.14) : Color.clear,
            radius: 12,
            x: 0,
            y: 0
        )
        // Mount 8-direction resize handles OUTSIDE the clipped inner area so ScrollViews/buttons never steal drags.
        .overlay {
            if !window.isLocked && !window.isShaded {
                resizePerimeterHandles(currentFrame: currentFrame)
            }
        }
        .offset(x: currentFrame.x, y: currentFrame.y)
        .zIndex(Double(window.zIndex))
    }

    // MARK: - 36pt Obsidian Header (Traffic Lights Removed)

    private func obsidianHeaderBar(accent: Color) -> some View {
        HStack(spacing: 7) {
            HStack(spacing: 7) {
                Image(systemName: window.appKind.symbolName)
                    .font(.system(size: 11.5, weight: .bold))
                    .foregroundStyle(isFocused ? accent : accent.opacity(0.68))

                Text("// \(window.title.uppercased())")
                    .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(isFocused ? ObsidianPalette.primaryText : ObsidianPalette.secondaryText)
                    .lineLimit(1)
                    .truncationMode(.tail)

                if let subtitle = window.subtitle, !subtitle.isEmpty {
                    Text("· \(subtitle)")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary.opacity(0.85))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                if window.isLocked {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(ObsidianPalette.amber)
                        .help("Window locked")
                }

                Spacer(minLength: 8)
            }
            .contentShape(Rectangle())
            .onTapGesture(count: 2) {
                guard !window.isLocked else { return }
                onToggleZoom()
            }
            .simultaneousGesture(
                TapGesture().onEnded {
                    onFocus()
                }
            )

            headerControlsCluster(accent: accent)
        }
        .padding(.horizontal, 11)
        .frame(height: DesktopSnapEngine.headerHeight)
        .background(
            LinearGradient(
                colors: [
                    accent.opacity(isFocused ? 0.14 : 0.05),
                    ObsidianPalette.canvas.opacity(0.55)
                ],
                startPoint: .leading,
                endPoint: .trailing
            )
        )
        .contentShape(Rectangle())
        .onHover { hovering in
            chromeState.isHoveringHeader = hovering
            if !window.isLocked && !chromeState.isResizing {
                if hovering {
                    NSCursor.openHand.set()
                } else if !chromeState.isDraggingMove {
                    NSCursor.arrow.set()
                }
            }
        }
        .gesture(
            DragGesture(minimumDistance: 2, coordinateSpace: .named("obsidianDesktopCanvas"))
                .onChanged { value in
                    guard !window.isLocked else { return }
                    if !chromeState.isDraggingMove {
                        chromeState.isDraggingMove = true
                        onFocus()
                        chromeState.dragStartFrame = chromeState.transientFrame ?? window.frame
                        NSCursor.closedHand.set()
                    }
                    guard let start = chromeState.dragStartFrame else { return }
                    let visibleH = window.isShaded ? DesktopSnapEngine.headerHeight : start.height
                    let maxX = max(8.0, desktopBounds.width - start.width - 8.0)
                    let maxY = max(8.0, desktopBounds.height - visibleH - 8.0)
                    let proposedX = min(maxX, max(8.0, start.x + value.translation.width))
                    let proposedY = min(maxY, max(8.0, start.y + value.translation.height))
                    let moved = SpatialNodeFrame(
                        x: proposedX,
                        y: proposedY,
                        width: start.width,
                        height: start.height
                    )
                    chromeState.transientFrame = moved

                    let dropZone = window.isShaded ? nil : DesktopSnapEngine.detectEdgeDropZone(
                        cursorPoint: value.location,
                        proposedOrigin: CGPoint(x: moved.x, y: moved.y),
                        proposedWidth: moved.width,
                        in: desktopBounds
                    )
                    if interactionModel.liveDropZonePreview != dropZone {
                        interactionModel.liveDropZonePreview = dropZone
                    }
                }
                .onEnded { value in
                    chromeState.isDraggingMove = false
                    NSCursor.arrow.set()
                    guard !window.isLocked, let start = chromeState.dragStartFrame else {
                        chromeState.dragStartFrame = nil
                        chromeState.transientFrame = nil
                        interactionModel.clear()
                        return
                    }
                    let visibleH = window.isShaded ? DesktopSnapEngine.headerHeight : start.height
                    let maxX = max(8.0, desktopBounds.width - start.width - 8.0)
                    let maxY = max(8.0, desktopBounds.height - visibleH - 8.0)
                    let proposedX = min(maxX, max(8.0, start.x + value.translation.width))
                    let proposedY = min(maxY, max(8.0, start.y + value.translation.height))
                    let moved = SpatialNodeFrame(x: proposedX, y: proposedY, width: start.width, height: start.height)
                    let dropZone = window.isShaded ? nil : DesktopSnapEngine.detectEdgeDropZone(
                        cursorPoint: value.location,
                        proposedOrigin: CGPoint(x: moved.x, y: moved.y),
                        proposedWidth: moved.width,
                        in: desktopBounds
                    )
                    chromeState.dragStartFrame = nil
                    chromeState.transientFrame = nil
                    interactionModel.clear()

                    if let zone = dropZone {
                        switch zone.kind {
                        case .left:
                            onTileLeft()
                        case .right:
                            onTileRight()
                        case .zoom:
                            if !window.isZoomed {
                                onToggleZoom()
                            } else {
                                onCommitFrame(zone.frame)
                            }
                        }
                    } else {
                        onCommitFrame(moved)
                    }
                }
        )
        .obsidianContextMenu(
            controller: menuController,
            title: window.title
        ) {
            [
                .action(id: "win.minimize", title: "Minimize to Dock", shortcut: "⌘M", symbol: "minus.rectangle") {
                    onMinimize()
                },
                .action(id: "win.zoom", title: window.isZoomed ? "Restore Size" : "Zoom to Fill", symbol: "arrow.up.left.and.arrow.down.right", isDisabled: window.isLocked) {
                    onToggleZoom()
                },
                .action(id: "win.shade", title: window.isShaded ? "Expand Window" : "Shade to Header", symbol: window.isShaded ? "chevron.down" : "chevron.up", isChecked: window.isShaded) {
                    onToggleShade()
                },
                .action(id: "win.lock", title: window.isLocked ? "Unlock Position & Size" : "Lock Position & Size", symbol: window.isLocked ? "lock.open" : "lock.fill", isChecked: window.isLocked) {
                    onToggleLock()
                },
                .divider(id: "win.div1"),
                .action(id: "win.tileL", title: "Tile Left Half", symbol: "rectangle.lefthalf.inset.filled", isDisabled: window.isLocked) {
                    onTileLeft()
                },
                .action(id: "win.tileR", title: "Tile Right Half", symbol: "rectangle.righthalf.inset.filled", isDisabled: window.isLocked) {
                    onTileRight()
                },
                .action(id: "win.center", title: "Center Window", symbol: "rectangle.center.inset.filled", isDisabled: window.isLocked) {
                    onCenter()
                },
                .divider(id: "win.div2"),
                .action(id: "win.close", title: "Close Window", shortcut: "⌘W", symbol: "xmark", isDestructive: true) {
                    onClose()
                }
            ]
        }
    }

    private func headerControlsCluster(accent: Color) -> some View {
        HStack(spacing: 3) {
            // Opacity Popover Button
            headerIconButton(
                symbol: "circle.lefthalf.filled",
                tint: chromeState.isOpacityPopoverOpen ? accent : .white.opacity(0.68),
                helpText: "Window opacity (\(Int(round(window.opacity * 100)))%)"
            ) {
                chromeState.isOpacityPopoverOpen.toggle()
            }
            .popover(isPresented: $chromeState.isOpacityPopoverOpen, arrowEdge: .bottom) {
                opacityPopoverContent(accent: accent)
            }

            // Shade / Collapse
            headerIconButton(
                symbol: window.isShaded ? "chevron.down" : "chevron.up",
                tint: window.isShaded ? accent : .white.opacity(0.68),
                helpText: window.isShaded ? "Expand window" : "Shade window to header"
            ) {
                onToggleShade()
            }

            // Lock Position
            headerIconButton(
                symbol: window.isLocked ? "lock.fill" : "lock.open",
                tint: window.isLocked ? ObsidianPalette.amber : .white.opacity(0.68),
                helpText: window.isLocked ? "Unlock window position" : "Lock window position"
            ) {
                onToggleLock()
            }

            // Zoom / Restore
            headerIconButton(
                symbol: window.isZoomed ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                tint: window.isZoomed ? accent : .white.opacity(0.68),
                helpText: window.isZoomed ? "Restore size" : "Zoom to fill desktop"
            ) {
                onToggleZoom()
            }

            // Minimize
            headerIconButton(
                symbol: "minus",
                tint: .white.opacity(0.68),
                helpText: "Minimize to Dock (⌘M)"
            ) {
                onMinimize()
            }

            // Close
            headerIconButton(
                symbol: "xmark",
                tint: ObsidianPalette.crimson.opacity(0.88),
                helpText: "Close window (⌘W)"
            ) {
                onClose()
            }
        }
    }

    private func headerIconButton(
        symbol: String,
        tint: Color,
        helpText: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(tint)
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(ObsidianPalette.subtleFill)
                )
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .help(helpText)
    }

    private func opacityPopoverContent(accent: Color) -> some View {
        let opacityBinding = Binding<Double>(
            get: { window.opacity },
            set: { newValue in
                onSetOpacity(newValue)
            }
        )
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("// WINDOW OPACITY")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(accent)
                Spacer()
                Text("\(Int(round(window.opacity * 100)))%")
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundStyle(.white)
                ObsidianActionButton(title: "Reset", tint: .secondary, compact: true) {
                    onSetOpacity(ObsidianDesktopStore.defaultWindowOpacity)
                }
            }

            Slider(value: opacityBinding, in: 0.35...1.0, step: 0.01)
                .controlSize(.small)
                .tint(accent)

            HStack(spacing: 6) {
                ForEach([100, 85, 70, 50], id: \.self) { pct in
                    let isSelected = abs(window.opacity - Double(pct) / 100.0) < 0.03
                    Button {
                        onSetOpacity(Double(pct) / 100.0)
                    } label: {
                            Text("\(pct)%")
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .lineLimit(1)
                                .foregroundStyle(isSelected ? .black : accent)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .contentShape(Rectangle())
                                .background(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(isSelected ? accent : accent.opacity(0.14))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .stroke(accent.opacity(0.45), lineWidth: 1)
                                )
                        }
                        .buttonStyle(.plain)
                        .focusEffectDisabled()
                }
            }
        }
        .padding(12)
        .frame(width: 236)
        .background(ObsidianPalette.canvas)
        .preferredColorScheme(ShermanStThemeStore.shared.preferredColorScheme)
    }

    // MARK: - 8-Direction Perimeter Resize Handles

    private func resizePerimeterHandles(currentFrame: SpatialNodeFrame) -> some View {
        let edgeThickness: CGFloat = 10
        let cornerSize: CGFloat = 16
        let outwardOffset: CGFloat = 3

        return ZStack {
            // Top Edge
            resizeHandleStrip(direction: .top)
                .frame(width: max(40, currentFrame.width - cornerSize * 2), height: edgeThickness)
                .position(x: currentFrame.width / 2, y: edgeThickness / 2 - outwardOffset)

            // Bottom Edge
            resizeHandleStrip(direction: .bottom)
                .frame(width: max(40, currentFrame.width - cornerSize * 2), height: edgeThickness)
                .position(x: currentFrame.width / 2, y: currentFrame.height - edgeThickness / 2 + outwardOffset)

            // Leading Edge
            resizeHandleStrip(direction: .leading)
                .frame(width: edgeThickness, height: max(40, currentFrame.height - cornerSize * 2))
                .position(x: edgeThickness / 2 - outwardOffset, y: currentFrame.height / 2)

            // Trailing Edge
            resizeHandleStrip(direction: .trailing)
                .frame(width: edgeThickness, height: max(40, currentFrame.height - cornerSize * 2))
                .position(x: currentFrame.width - edgeThickness / 2 + outwardOffset, y: currentFrame.height / 2)

            // 4 Corners
            resizeHandleStrip(direction: .topLeading)
                .frame(width: cornerSize, height: cornerSize)
                .position(x: cornerSize / 2 - outwardOffset, y: cornerSize / 2 - outwardOffset)

            resizeHandleStrip(direction: .topTrailing)
                .frame(width: cornerSize, height: cornerSize)
                .position(x: currentFrame.width - cornerSize / 2 + outwardOffset, y: cornerSize / 2 - outwardOffset)

            resizeHandleStrip(direction: .bottomLeading)
                .frame(width: cornerSize, height: cornerSize)
                .position(x: cornerSize / 2 - outwardOffset, y: currentFrame.height - cornerSize / 2 + outwardOffset)

            resizeHandleStrip(direction: .bottomTrailing)
                .frame(width: cornerSize, height: cornerSize)
                .position(x: currentFrame.width - cornerSize / 2 + outwardOffset, y: currentFrame.height - cornerSize / 2 + outwardOffset)
        }
        // Expand coordinate hit area slightly past window bounds without altering layout frame.
        .frame(width: currentFrame.width, height: currentFrame.height)
    }

    private func resizeHandleStrip(direction: WindowResizeDirection) -> some View {
        Color.clear
            .contentShape(Rectangle())
            .onHover { hovering in
                if hovering {
                    direction.cursor.set()
                } else if !chromeState.isResizing {
                    NSCursor.arrow.set()
                }
            }
            .highPriorityGesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .named("obsidianDesktopCanvas"))
                    .onChanged { value in
                        if !chromeState.isResizing {
                            chromeState.isResizing = true
                            onFocus()
                            chromeState.resizeStartFrame = chromeState.transientFrame ?? window.frame
                            direction.cursor.set()
                        }
                        guard let start = chromeState.resizeStartFrame else { return }
                        let resized = computeResizedFrame(
                            start: start,
                            translation: value.translation,
                            direction: direction
                        )
                        chromeState.transientFrame = resized
                    }
                    .onEnded { value in
                        chromeState.isResizing = false
                        NSCursor.arrow.set()
                        guard let start = chromeState.resizeStartFrame else {
                            chromeState.resizeStartFrame = nil
                            chromeState.transientFrame = nil
                            return
                        }
                        let finalFrame = computeResizedFrame(
                            start: start,
                            translation: value.translation,
                            direction: direction
                        )
                        chromeState.resizeStartFrame = nil
                        chromeState.transientFrame = nil
                        onCommitFrame(finalFrame)
                    }
            )
    }

    private func computeResizedFrame(
        start: SpatialNodeFrame,
        translation: CGSize,
        direction: WindowResizeDirection
    ) -> SpatialNodeFrame {
        let minSz = window.appKind.minimumSize
        let minW = Double(minSz.width)
        let minH = Double(minSz.height)
        let maxBoundX = max(minW + 16.0, Double(desktopBounds.width) - 8.0)
        let maxBoundY = max(minH + 16.0, Double(desktopBounds.height) - 8.0)

        var x = start.x
        var y = start.y
        var width = start.width
        var height = start.height

        let dx = Double(translation.width)
        let dy = Double(translation.height)

        // Horizontal resizing with opposite-edge anchoring
        switch direction {
        case .leading, .topLeading, .bottomLeading:
            let rightEdge = start.x + start.width
            let candidateX = max(8.0, min(rightEdge - minW, start.x + dx))
            x = candidateX
            width = rightEdge - candidateX
        case .trailing, .topTrailing, .bottomTrailing:
            let maxWidth = max(minW, maxBoundX - start.x)
            width = max(minW, min(maxWidth, start.width + dx))
        case .top, .bottom:
            break
        }

        // Vertical resizing with opposite-edge anchoring
        switch direction {
        case .top, .topLeading, .topTrailing:
            let bottomEdge = start.y + start.height
            let candidateY = max(8.0, min(bottomEdge - minH, start.y + dy))
            y = candidateY
            height = bottomEdge - candidateY
        case .bottom, .bottomLeading, .bottomTrailing:
            let maxHeight = max(minH, maxBoundY - start.y)
            height = max(minH, min(maxHeight, start.height + dy))
        case .leading, .trailing:
            break
        }

        return DesktopSnapEngine.clampedFrame(
            SpatialNodeFrame(x: x, y: y, width: width, height: height),
            for: window.appKind,
            in: desktopBounds
        )
    }
}
