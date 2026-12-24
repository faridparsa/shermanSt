import AppKit
import SwiftUI

struct InteractiveDesktopBackgroundView: View {
    @ObservedObject var store: BackdropStudioStore
    @Environment(\.colorScheme) private var colorScheme

    private let opacityBuckets = 6

    var body: some View {
        let cfg = store.config
        let palette = cfg.colorPreset
        let isLight = (colorScheme == .light)
        ZStack {
            (isLight ? ObsidianPalette.canvas : palette.baseColor)
                .ignoresSafeArea()

            // Subtle ambient radial bloom behind desktop
            RadialGradient(
                colors: [
                    (isLight ? ObsidianPalette.cyan : palette.primaryAccent).opacity(isLight ? 0.06 : 0.08),
                    (isLight ? ObsidianPalette.teal : palette.secondaryAccent).opacity(isLight ? 0.03 : 0.03),
                    Color.clear
                ],
                center: .center,
                startRadius: 40,
                endRadius: 920
            )
            .ignoresSafeArea()

            TimelineView(.animation(minimumInterval: 1.0 / 120.0, paused: cfg.isPaused)) { timeline in
                Canvas(rendersAsynchronously: true) { context, size in
                    renderGrid(context: &context, size: size, date: timeline.date, config: cfg, isLight: isLight)
                }
            }
            .background(
                GeometryReader { bgGeo in
                    Color.clear
                        .onAppear { store.updateCanvasSize(bgGeo.size) }
                        .onChange(of: bgGeo.size) { _, newSize in
                            store.updateCanvasSize(newSize)
                        }
                }
            )
        }
        .allowsHitTesting(false)
    }

    private func renderGrid(
        context: inout GraphicsContext,
        size: CGSize,
        date: Date,
        config: BackdropConfig,
        isLight: Bool
    ) {
        guard size.width > 8, size.height > 8 else { return }
        let uptime = ProcessInfo.processInfo.systemUptime

        let characters = Array(config.effectiveGlyphRamp)
        guard !characters.isEmpty else { return }

        let spacing = CGFloat(config.cellSpacing)
        let columns = max(1, Int(ceil(size.width / spacing)))
        let rows = max(1, Int(ceil(size.height / spacing)))
        let fontSize = max(9.5, spacing * 0.56)
        let monoFont = Font.system(size: fontSize, weight: .regular, design: .monospaced)

        let palette = config.colorPreset
        let telemetryFactor = config.telemetryReactive ? store.telemetryActivityBoost : 0.0
        let phaseTime = (config.isPaused ? 0.0 : date.timeIntervalSinceReferenceDate) * (config.waveSpeed + telemetryFactor * 0.75)

        // Pre-resolve glyph × opacity buckets outside the cell loop for high-FPS performance.
        var primaryResolved: [[GraphicsContext.ResolvedText]] = []
        var secondaryResolved: [[GraphicsContext.ResolvedText]] = []
        primaryResolved.reserveCapacity(characters.count)
        secondaryResolved.reserveCapacity(characters.count)

        let bucketAlphas: [Double] = isLight
            ? [0.05, 0.11, 0.20, 0.34, 0.50, 0.68]
            : [0.06, 0.14, 0.28, 0.48, 0.70, 0.92]
        let primaryColor = isLight ? ObsidianPalette.cyan : palette.primaryAccent
        let secondaryColor = isLight ? ObsidianPalette.teal : palette.secondaryAccent
        for char in characters {
            let label = String(char)
            var pRow: [GraphicsContext.ResolvedText] = []
            var sRow: [GraphicsContext.ResolvedText] = []
            pRow.reserveCapacity(opacityBuckets)
            sRow.reserveCapacity(opacityBuckets)
            for alpha in bucketAlphas {
                let textPrimary = Text(label).font(monoFont).foregroundColor(primaryColor.opacity(alpha))
                let textSecondary = Text(label).font(monoFont).foregroundColor(secondaryColor.opacity(alpha))
                pRow.append(context.resolve(textPrimary))
                sRow.append(context.resolve(textSecondary))
            }
            primaryResolved.append(pRow)
            secondaryResolved.append(sRow)
        }

        let currentPointer = store.currentPointer
        let trailSamples = store.trailSamples
        let shockwaves = store.shockwaves
        let brushRadius = config.brushRadius
        let brushRadiusSq = brushRadius * brushRadius
        let decay = max(0.3, config.trailDecaySeconds)
        let shockSpeed = config.shockwaveSpeed
        let shockStrengthConfig = config.shockwaveIntensity
        let restingBase = config.restingOpacity + telemetryFactor * 0.05

        let startX = spacing * 0.5
        let startY = spacing * 0.5
        let maxCharIndex = characters.count - 1

        for row in 0..<rows {
            let cy = startY + CGFloat(row) * spacing
            let ny = Double(cy) / 140.0

            for col in 0..<columns {
                let cx = startX + CGFloat(col) * spacing
                let nx = Double(cx) / 160.0

                // 1. Ambient interference wave
                let waveA = sin(nx * 1.45 + phaseTime * 0.85)
                let waveB = cos(ny * 1.35 - phaseTime * 0.65)
                let waveC = sin((nx + ny) * 0.95 + phaseTime * 0.45)
                let waveNorm = ((waveA + waveB + waveC) / 3.0 + 1.0) * 0.5 // 0...1
                var intensity = restingBase * (0.45 + waveNorm * 0.95)
                var highlightTint = 0.0

                // 2. Active hover + fading pointer trail
                if let pointer = currentPointer {
                    let dx = Double(cx - pointer.x)
                    let dy = Double(cy - pointer.y)
                    let distSq = dx * dx + dy * dy
                    if distSq < brushRadiusSq {
                        let falloff = 1.0 - sqrt(distSq) / brushRadius
                        let quadratic = falloff * falloff
                        intensity += quadratic * 0.52
                        highlightTint = max(highlightTint, quadratic * 0.65)
                    }
                }

                if !trailSamples.isEmpty {
                    let trailRadius = brushRadius * 0.82
                    let trailRadiusSq = trailRadius * trailRadius
                    for sample in trailSamples {
                        let age = uptime - sample.timestamp
                        if age < 0 || age > decay { continue }
                        let dx = Double(cx - sample.point.x)
                        let dy = Double(cy - sample.point.y)
                        let distSq = dx * dx + dy * dy
                        if distSq < trailRadiusSq {
                            let ageFactor = 1.0 - (age / decay)
                            let radial = 1.0 - sqrt(distSq) / trailRadius
                            let boost = (radial * radial) * ageFactor * 0.44
                            intensity += boost
                            highlightTint = max(highlightTint, boost)
                        }
                    }
                }

                // 3. Click / Pulse shockwaves
                if !shockwaves.isEmpty {
                    for wave in shockwaves {
                        let age = uptime - wave.startTime
                        if age < 0 || age > 2.5 { continue }
                        let dx = Double(cx - wave.origin.x)
                        let dy = Double(cy - wave.origin.y)
                        let dist = sqrt(dx * dx + dy * dy)
                        let frontRadius = age * shockSpeed
                        let bandWidth = 78.0
                        let delta = abs(dist - frontRadius)
                        if delta < bandWidth {
                            let ringFalloff = 1.0 - (delta / bandWidth)
                            let ageDecay = max(0.0, 1.0 - age / 2.2)
                            let ringBoost = (ringFalloff * ringFalloff) * ageDecay * wave.strength * shockStrengthConfig * 0.68
                            intensity += ringBoost
                            highlightTint = max(highlightTint, ringBoost * 0.9)
                        }
                    }
                }

                let clamped = min(max(intensity, 0.0), 1.0)
                if clamped < 0.03 { continue }

                let charIndex = min(maxCharIndex, max(0, Int(round(clamped * Double(maxCharIndex)))))
                if charIndex == 0 && characters[0] == " " && clamped < 0.08 {
                    continue
                }

                let bucketIndex = min(opacityBuckets - 1, max(0, Int(floor(clamped * Double(opacityBuckets)))))
                let useSecondary = highlightTint > 0.34
                let resolved = useSecondary
                    ? secondaryResolved[charIndex][bucketIndex]
                    : primaryResolved[charIndex][bucketIndex]

                context.draw(resolved, at: CGPoint(x: cx, y: cy), anchor: .center)
            }
        }
    }
}

/// Lightweight telemetry observer mounted inside the background stack so CPU/MCP updates
/// feed `BackdropStudioStore` without forcing `ObsidianDesktopView` to observe `ExecutionTelemetryModel`.
struct BackdropTelemetryObserverBridge: View {
    @ObservedObject var telemetryModel: ExecutionTelemetryModel
    @ObservedObject var store: BackdropStudioStore

    var body: some View {
        Color.clear
            .frame(width: 1, height: 1)
            .allowsHitTesting(false)
            .onChange(of: telemetryModel.cpuUsagePercent) { _, newValue in
                let activeCount = telemetryModel.steps.filter { $0.status == .active }.count
                store.updateTelemetryModulation(cpuPercent: newValue, activeMCPCalls: activeCount)
            }
            .onChange(of: telemetryModel.steps.count) { _, _ in
                let activeCount = telemetryModel.steps.filter { $0.status == .active }.count
                store.updateTelemetryModulation(
                    cpuPercent: telemetryModel.cpuUsagePercent,
                    activeMCPCalls: activeCount
                )
            }
    }
}
