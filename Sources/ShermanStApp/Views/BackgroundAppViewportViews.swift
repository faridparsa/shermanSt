import AppKit
import Foundation
import ShermanStCore
import SwiftUI

/// Inline "Select App" + "Hide" controls shared by Classic Split (`WorkspaceView`)
/// and Obsidian Desktop (`LiveScreenFeedContentView`) for `.hostMac` and `.virtualDisplay`.
/// Uses pure Obsidian controls (`ObsidianDropdownMenuButton` + `ObsidianActionButton`)
/// with zero `@State` macros.
struct BackgroundAppControlsInlineView: View {
    @ObservedObject var backgroundAppSession: BackgroundAppSessionManager
    @ObservedObject var virtualDisplayManager: VirtualDisplayManager
    let isVirtualMode: Bool
    var tint: Color = ObsidianPalette.teal

    var body: some View {
        HStack(spacing: 6) {
            ObsidianDropdownMenuButton(
                title: backgroundAppSession.boundApp?.displayName ?? "Select App",
                symbol: backgroundAppSession.boundApp == nil ? "app.dashed" : "app.badge.checkmark",
                showChevron: true,
                tint: backgroundAppSession.boundApp == nil ? tint : ObsidianPalette.emerald,
                compact: true,
                menuTitle: "Background App Control",
                minWidth: 230
            ) {
                let apps = backgroundAppSession.runningSelectableApps()
                var items: [ObsidianContextMenuItem]
                if apps.isEmpty {
                    items = [
                        .action(
                            id: "bg.empty",
                            title: "No running desktop apps found",
                            isDisabled: true
                        ) {}
                    ]
                } else {
                    items = apps.map { app in
                        .action(
                            id: "bg.app.\(app.pid)",
                            title: app.displayName,
                            isChecked: backgroundAppSession.boundApp?.pid == app.pid
                        ) {
                            Task {
                                await backgroundAppSession.bindApp(
                                    pid: app.pid,
                                    virtualDisplayManager: virtualDisplayManager,
                                    isVirtualMode: isVirtualMode
                                )
                            }
                        }
                    }
                }

                if backgroundAppSession.boundApp != nil {
                    items.append(.divider(id: "bg.divider"))
                    items.append(
                        .action(
                            id: "bg.unbind",
                            title: "Unbind App",
                            symbol: "xmark.circle",
                            tint: ObsidianPalette.crimson,
                            isDestructive: true
                        ) {
                            Task {
                                await backgroundAppSession.unbindApp(restoreWindow: true)
                            }
                        }
                    )
                }
                return items
            }
            .help("Choose an app for background agent control without interrupting your mouse or keyboard")

            if backgroundAppSession.boundApp != nil {
                ObsidianActionButton(
                    title: "Hide",
                    symbol: backgroundAppSession.hideCompletely ? "eye.slash.fill" : "eye",
                    tint: backgroundAppSession.hideCompletely ? ObsidianPalette.amber : tint,
                    filled: backgroundAppSession.hideCompletely,
                    compact: true
                ) {
                    let targetHide = !backgroundAppSession.hideCompletely
                    Task {
                        await backgroundAppSession.setHideCompletely(
                            targetHide,
                            virtualDisplayManager: virtualDisplayManager,
                            isVirtualMode: isVirtualMode
                        )
                    }
                }
                .help("Park the bound app offscreen on the Virtual Display so it stays completely out of sight while still rendering")
            }
        }
    }
}

/// Fail-closed prompt shown when a bound local app does not accept per-PID SkyLight input.
struct IncompatibleAppNoticeBannerView: View {
    @ObservedObject var backgroundAppSession: BackgroundAppSessionManager

    var body: some View {
        if let notice = backgroundAppSession.incompatibleAppPrompt {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(ObsidianPalette.amber)
                    .font(.subheadline)
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(notice.displayName) does not accept background input")
                        .font(.caption.weight(.semibold))
                    Text(notice.reason)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer(minLength: 8)
                Button("Use Shared Mouse & Keyboard") {
                    backgroundAppSession.approveSharedForegroundForPromptedApp()
                }
                .buttonStyle(.obsidian(tint: ObsidianPalette.amber, prominent: true, compact: true))
                Button("Cancel") {
                    backgroundAppSession.dismissIncompatiblePrompt()
                }
                .buttonStyle(.obsidian(tint: .secondary, compact: true))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(ObsidianPalette.amber.opacity(0.14))
            .overlay(
                Rectangle()
                    .frame(height: 1)
                    .foregroundStyle(ObsidianPalette.amber.opacity(0.35)),
                alignment: .bottom
            )
        }
    }
}

/// Visual pulse reticle + action badge rendered over the live viewport during background app control.
struct BackgroundAgentCursorOverlayView: View {
    @ObservedObject var backgroundAppSession: BackgroundAppSessionManager
    let size: CGSize

    var body: some View {
        if let normPoint = backgroundAppSession.agentCursorNormalizedPoint,
           size.width > 0, size.height > 0 {
            let xPos = min(max(0, normPoint.x), 1) * size.width
            let yPos = min(max(0, normPoint.y), 1) * size.height
            ZStack(alignment: .topLeading) {
                Circle()
                    .stroke(ObsidianPalette.teal, lineWidth: 2.5)
                    .background(Circle().fill(ObsidianPalette.teal.opacity(0.22)))
                    .frame(width: 24, height: 24)
                    .position(x: xPos, y: yPos)

                if let label = backgroundAppSession.agentCursorActionLabel, !label.isEmpty {
                    Text(label)
                        .font(.system(size: 10, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            Capsule(style: .continuous)
                                .fill(ObsidianPalette.teal.opacity(0.92))
                        )
                        .position(
                            x: min(max(44, xPos + 34), max(44, size.width - 44)),
                            y: max(14, yPos - 18)
                        )
                }
            }
            .id(backgroundAppSession.agentCursorPulseToken)
            .allowsHitTesting(false)
            .animation(.easeOut(duration: 0.16), value: normPoint)
        }
    }
}

/// Shared Local Mac (`hostMac`) canvas displaying interactive bound-app window streaming,
/// shared desktop `screen.capture` snapshots, and the aligned "Local Mac Supervision Canvas" empty state.
struct SharedHostMacCanvasView: View {
    @ObservedObject var backgroundAppSession: BackgroundAppSessionManager
    @ObservedObject var screenPreviewModel: LiveScreenPreviewModel
    var cornerRadius: CGFloat = 10
    var paddingAmount: CGFloat = 10
    var strokeColor: Color = ObsidianPalette.hairlineStrong
    var accentColor: Color = ObsidianPalette.amber

    var body: some View {
        if let boundImage = backgroundAppSession.liveBoundWindowImage,
           let bound = backgroundAppSession.boundApp {
            GeometryReader { proxy in
                ZStack {
                    Image(nsImage: boundImage)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: proxy.size.width, height: proxy.size.height)
                        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                                .strokeBorder(strokeColor, lineWidth: 1)
                        )
                        .contentShape(Rectangle())
                        .gesture(
                            DragGesture(minimumDistance: 0)
                                .onEnded { value in
                                    let normX = min(max(0, value.location.x / max(1, proxy.size.width)), 1)
                                    let normY = min(max(0, value.location.y / max(1, proxy.size.height)), 1)
                                    _ = backgroundAppSession.performBoundClick(
                                        windowLocalX: normX * bound.windowFrame.width,
                                        windowLocalY: normY * bound.windowFrame.height,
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
            }
            .padding(paddingAmount)
        } else if let image = screenPreviewModel.latestImage {
            Image(nsImage: image)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .strokeBorder(strokeColor, lineWidth: 1)
                )
                .padding(paddingAmount)
        } else {
            VStack(spacing: 12) {
                TintedIconBadge(systemName: "camera.viewfinder", color: accentColor, size: 44)
                Text("Local Mac Supervision Canvas")
                    .font(.headline)
                Text("Select a local app above to drive it silently in the background with an independent agent mouse & keyboard, or leave unbound for approved screen.capture frames.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 400)
            }
            .padding(20)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(ObsidianPalette.canvas.opacity(0.75))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(strokeColor, lineWidth: 1)
            )
            .padding(16)
        }
    }
}
