import Foundation
import SwiftUI

enum BackdropGlyphPreset: String, CaseIterable, Codable, Identifiable, Sendable {
    case cyberDense
    case binaryMatrix
    case circuitDots
    case hexMinimal
    case asciiTelemetry
    case custom

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .cyberDense: return "Cyber Dense"
        case .binaryMatrix: return "Binary Matrix"
        case .circuitDots: return "Circuit Dots"
        case .hexMinimal: return "Hex Minimal"
        case .asciiTelemetry: return "ASCII Telemetry"
        case .custom: return "Custom Ramp"
        }
    }

    var defaultRamp: String {
        switch self {
        case .cyberDense: return " ·∘∙+×*#▓█"
        case .binaryMatrix: return " ·01"
        case .circuitDots: return "  ·∘∙◉"
        case .hexMinimal: return " ·:+*#"
        case .asciiTelemetry: return " .:-=+*#%@"
        case .custom: return " ·∘∙+×*#▓█"
        }
    }
}

enum BackdropColorPreset: String, CaseIterable, Codable, Identifiable, Sendable {
    case obsidianCyan
    case emeraldTerminal
    case amberReactor
    case ultravioletPulse
    case monochromeFrost

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .obsidianCyan: return "Obsidian Cyan"
        case .emeraldTerminal: return "Emerald Terminal"
        case .amberReactor: return "Amber Reactor"
        case .ultravioletPulse: return "Ultraviolet Pulse"
        case .monochromeFrost: return "Monochrome Frost"
        }
    }

    var baseColor: Color {
        switch self {
        case .obsidianCyan: return Color(red: 0.027, green: 0.047, blue: 0.090)       // #070C17
        case .emeraldTerminal: return Color(red: 0.024, green: 0.067, blue: 0.047)  // #06110C
        case .amberReactor: return Color(red: 0.071, green: 0.043, blue: 0.020)     // #120B05
        case .ultravioletPulse: return Color(red: 0.047, green: 0.031, blue: 0.094) // #0C0818
        case .monochromeFrost: return Color(red: 0.039, green: 0.051, blue: 0.071)  // #0A0D12
        }
    }

    var primaryAccent: Color {
        switch self {
        case .obsidianCyan: return ObsidianPalette.cyan
        case .emeraldTerminal: return ObsidianPalette.emerald
        case .amberReactor: return ObsidianPalette.amber
        case .ultravioletPulse: return Color(red: 0.659, green: 0.333, blue: 0.969)
        case .monochromeFrost: return Color(red: 0.886, green: 0.910, blue: 0.941)
        }
    }

    var secondaryAccent: Color {
        switch self {
        case .obsidianCyan: return ObsidianPalette.teal
        case .emeraldTerminal: return Color(red: 0.204, green: 0.827, blue: 0.600)
        case .amberReactor: return Color(red: 0.984, green: 0.443, blue: 0.522)
        case .ultravioletPulse: return ObsidianPalette.cyan
        case .monochromeFrost: return Color(red: 0.580, green: 0.639, blue: 0.722)
        }
    }
}

struct BackdropConfig: Codable, Equatable, Sendable {
    var glyphPreset: BackdropGlyphPreset
    var customGlyphRamp: String
    var colorPreset: BackdropColorPreset
    var waveSpeed: Double
    var restingOpacity: Double
    var trailDecaySeconds: Double
    var brushRadius: Double
    var shockwaveIntensity: Double
    var shockwaveSpeed: Double
    var cellSpacing: Double
    var telemetryReactive: Bool
    var isPaused: Bool

    static let `default` = BackdropConfig(
        glyphPreset: .cyberDense,
        customGlyphRamp: BackdropGlyphPreset.cyberDense.defaultRamp,
        colorPreset: .obsidianCyan,
        waveSpeed: 1.0,
        restingOpacity: 0.13,
        trailDecaySeconds: 1.0,
        brushRadius: 145,
        shockwaveIntensity: 1.15,
        shockwaveSpeed: 360,
        cellSpacing: 22,
        telemetryReactive: true,
        isPaused: false
    )

    func clamped() -> BackdropConfig {
        BackdropConfig(
            glyphPreset: glyphPreset,
            customGlyphRamp: customGlyphRamp.isEmpty ? BackdropGlyphPreset.cyberDense.defaultRamp : customGlyphRamp,
            colorPreset: colorPreset,
            waveSpeed: min(max(waveSpeed, 0.2), 3.0),
            restingOpacity: min(max(restingOpacity, 0.05), 0.25),
            trailDecaySeconds: min(max(trailDecaySeconds, 0.3), 2.5),
            brushRadius: min(max(brushRadius, 60), 260),
            shockwaveIntensity: min(max(shockwaveIntensity, 0.2), 2.0),
            shockwaveSpeed: min(max(shockwaveSpeed, 160), 720),
            cellSpacing: min(max(cellSpacing, 14), 32),
            telemetryReactive: telemetryReactive,
            isPaused: isPaused
        )
    }

    var effectiveGlyphRamp: String {
        if glyphPreset == .custom {
            let trimmed = customGlyphRamp
            return trimmed.count >= 2 ? trimmed : BackdropGlyphPreset.cyberDense.defaultRamp
        }
        return glyphPreset.defaultRamp
    }
}

struct BackdropTrailSample: Sendable {
    var point: CGPoint
    var timestamp: TimeInterval
}

struct BackdropShockwave: Sendable {
    var origin: CGPoint
    var startTime: TimeInterval
    var strength: Double
}

@MainActor
final class BackdropStudioStore: ObservableObject {
    static let configStorageKey = "desktop.atmosphere.config.v1"
    static let shared = BackdropStudioStore()

    private let defaults: UserDefaults

    @Published var config: BackdropConfig {
        didSet {
            let normalized = config.clamped()
            if normalized != config {
                config = normalized
                return
            }
            persistConfig()
        }
    }

    // Transient non-@Published simulation state read directly inside 120fps Canvas frames
    // so pointer movement and shockwaves never trigger SwiftUI view invalidations.
    private(set) var currentPointer: CGPoint?
    private(set) var trailSamples: [BackdropTrailSample] = []
    private(set) var shockwaves: [BackdropShockwave] = []
    private(set) var telemetryActivityBoost: Double = 0
    private(set) var lastCanvasSize: CGSize = CGSize(width: 1440, height: 900)
    private var lastTrailTimestamp: TimeInterval = 0
    private var pendingBurstTimers: [Task<Void, Never>] = []

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.configStorageKey),
           let decoded = try? JSONDecoder().decode(BackdropConfig.self, from: data) {
            self.config = decoded.clamped()
        } else {
            self.config = .default
        }
    }

    func updateCanvasSize(_ size: CGSize) {
        if size.width > 10, size.height > 10 {
            lastCanvasSize = size
        }
    }

    func recordPointerMove(at point: CGPoint, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        currentPointer = point
        if now - lastTrailTimestamp >= 0.012 {
            trailSamples.append(BackdropTrailSample(point: point, timestamp: now))
            if trailSamples.count > 42 {
                trailSamples.removeFirst(trailSamples.count - 42)
            }
            lastTrailTimestamp = now
        }
        pruneExpired(now: now)
    }

    func clearPointerHover() {
        currentPointer = nil
    }

    func emitShockwave(at point: CGPoint, strength: Double = 1.0, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        shockwaves.append(BackdropShockwave(origin: point, startTime: now, strength: strength))
        if shockwaves.count > 12 {
            shockwaves.removeFirst(shockwaves.count - 12)
        }
        pruneExpired(now: now)
    }

    func emitCenterPulse() {
        let center = CGPoint(x: lastCanvasSize.width * 0.5, y: lastCanvasSize.height * 0.5)
        emitShockwave(at: center, strength: 1.25)
    }

    func emitBurstRipple() {
        for task in pendingBurstTimers { task.cancel() }
        pendingBurstTimers.removeAll()
        let size = lastCanvasSize
        let points: [CGPoint] = [
            CGPoint(x: size.width * 0.32, y: size.height * 0.42),
            CGPoint(x: size.width * 0.66, y: size.height * 0.48),
            CGPoint(x: size.width * 0.49, y: size.height * 0.60)
        ]
        emitShockwave(at: points[0], strength: 1.2)
        for index in 1..<points.count {
            let target = points[index]
            let task = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(index * 180))
                guard !Task.isCancelled else { return }
                self?.emitShockwave(at: target, strength: 1.15)
            }
            pendingBurstTimers.append(task)
        }
    }

    func updateTelemetryModulation(cpuPercent: Double, activeMCPCalls: Int) {
        let cpuFactor = min(max(cpuPercent / 100.0, 0), 1)
        let mcpBoost = activeMCPCalls > 0 ? 0.35 : 0.0
        telemetryActivityBoost = min(max(cpuFactor * 0.65 + mcpBoost, 0), 1.0)
    }

    func resetDefaults() {
        config = .default
        emitCenterPulse()
    }

    func pruneExpired(now: TimeInterval) {
        let decay = max(0.3, config.trailDecaySeconds)
        trailSamples.removeAll { now - $0.timestamp > decay }
        shockwaves.removeAll { now - $0.startTime > 2.6 }
    }

    private func persistConfig() {
        if let data = try? JSONEncoder().encode(config) {
            defaults.set(data, forKey: Self.configStorageKey)
        }
    }
}
