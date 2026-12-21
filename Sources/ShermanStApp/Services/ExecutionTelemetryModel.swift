import Darwin
import Foundation
import ShermanStCore
import SwiftUI

enum ExecutionStepStatus: String, Equatable, Sendable {
    case active
    case awaitingApproval
    case succeeded
    case blocked
    case failed
    case humanIntervention
}

struct ExecutionTimelineStep: Identifiable, Equatable, Sendable {
    let id: UUID
    let timestamp: Date
    let operation: String
    let targetSummary: String
    let transportLabel: String
    let requestArgumentsJSON: String?
    var responseSummary: String?
    var errorMessage: String?
    var status: ExecutionStepStatus
    var durationMs: Double?
    let mode: ExecutionTargetMode
    let clickPoint: CGPoint?
    let logicalDisplaySize: CGSize?
    var executionContext: ExecutionContextMetadata? = nil
    var connectionIDRaw: String? = nil
    var connectionDisplayName: String? = nil
    var targetIDRaw: String? = nil
    var targetDisplayName: String? = nil

    func toExportDictionary() -> [String: Any] {
        var dict: [String: Any] = [
            "id": id.uuidString.lowercased(),
            "timestamp": ISO8601DateFormatter().string(from: timestamp),
            "operation": operation,
            "target_summary": targetSummary,
            "transport": transportLabel,
            "mode": mode.rawValue,
            "status": status.rawValue
        ]
        if let connectionIDRaw { dict["connection_id"] = connectionIDRaw }
        if let connectionDisplayName { dict["connection_name"] = connectionDisplayName }
        if let targetIDRaw { dict["target_id"] = targetIDRaw }
        if let targetDisplayName { dict["target_name"] = targetDisplayName }
        if let executionContext {
            dict["execution_context"] = executionContext.asJSONDictionary()
        }
        if let durationMs {
            dict["duration_ms"] = (durationMs * 100).rounded() / 100
        }
        if let requestArgumentsJSON, !requestArgumentsJSON.isEmpty {
            if let data = requestArgumentsJSON.data(using: .utf8),
               let parsed = try? JSONSerialization.jsonObject(with: data) {
                dict["arguments"] = parsed
            } else {
                dict["arguments"] = requestArgumentsJSON
            }
        }
        if let responseSummary, !responseSummary.isEmpty {
            dict["response"] = responseSummary
        }
        if let errorMessage, !errorMessage.isEmpty {
            dict["error"] = errorMessage
        }
        if let clickPoint {
            dict["click_point"] = ["x": clickPoint.x, "y": clickPoint.y]
        }
        return dict
    }

    func exportJSONString() -> String {
        guard let data = try? JSONSerialization.data(
            withJSONObject: toExportDictionary(),
            options: [.prettyPrinted, .sortedKeys]
        ) else {
            return "{}"
        }
        return String(data: data, encoding: .utf8) ?? "{}"
    }
}

struct ClickReticleEvent: Equatable, Sendable {
    let id: UUID
    let point: CGPoint
    let logicalSize: CGSize
    let label: String
    let timestamp: Date
}

enum ExecutionConnectorRoute: Equatable, Sendable {
    case executionToScreen
    case executionToTerminal
    case governanceToScreen
}

struct ExecutionConnectorSignal: Equatable, Sendable {
    let id: UUID
    let route: ExecutionConnectorRoute
    let color: Color
    let timestamp: Date
}

/// Real-time non-fabricated runtime telemetry, step execution stream, click reticle,
/// animated connector state, and Human-in-the-Loop Takeover coordination.
@MainActor
final class ExecutionTelemetryModel: ObservableObject {
    static let maximumSteps = 300
    static let maximumMetricSamples = 60
    static let maximumDetailCharacters = 4_000

    @Published private(set) var steps: [ExecutionTimelineStep] = []
    @Published private(set) var inspectedRunTitle: String? = nil
    @Published private(set) var cpuUsagePercent: Double = 0
    @Published private(set) var cpuHistory: [Double] = []
    @Published private(set) var memoryUsageFraction: Double = 0
    @Published private(set) var memoryUsedGB: Double = 0
    @Published private(set) var memoryTotalGB: Double = Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824.0
    @Published private(set) var memoryHistory: [Double] = []
    @Published private(set) var latestMCPLatencyMs: Double?
    @Published private(set) var activeReticle: ClickReticleEvent?
    @Published private(set) var activeConnector: ExecutionConnectorSignal?
    @Published var isHumanTakeoverActive: Bool = false

    private var liveSessionBackupSteps: [ExecutionTimelineStep]? = nil
    private var timer: Timer?
    private var previousCPUTicks: (user: UInt32, system: UInt32, idle: UInt32, nice: UInt32)?

    init(startSampling: Bool = true) {
        sampleHostMetrics()
        if startSampling {
            timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.sampleHostMetrics()
                }
            }
        }
    }

    func beginStep(
        operation: String,
        targetSummary: String,
        mode: ExecutionTargetMode,
        transportLabel: String = "Local MCP",
        requestArgumentsJSON: String? = nil,
        clickPoint: CGPoint? = nil,
        logicalDisplaySize: CGSize? = nil,
        executionContext: ExecutionContextMetadata? = nil,
        connectionIDRaw: String? = nil,
        connectionDisplayName: String? = nil,
        targetIDRaw: String? = nil,
        targetDisplayName: String? = nil
    ) -> UUID {
        if inspectedRunTitle != nil {
            exitRunInspection()
        }
        let id = UUID()
        let boundedArgs = requestArgumentsJSON.map { String($0.prefix(Self.maximumDetailCharacters)) }
        let step = ExecutionTimelineStep(
            id: id,
            timestamp: Date(),
            operation: operation,
            targetSummary: String(targetSummary.prefix(120)),
            transportLabel: transportLabel,
            requestArgumentsJSON: boundedArgs,
            responseSummary: nil,
            errorMessage: nil,
            status: .active,
            durationMs: nil,
            mode: mode,
            clickPoint: clickPoint,
            logicalDisplaySize: logicalDisplaySize,
            executionContext: executionContext,
            connectionIDRaw: connectionIDRaw ?? executionContext?.connectionID,
            connectionDisplayName: connectionDisplayName,
            targetIDRaw: targetIDRaw ?? executionContext?.targetID,
            targetDisplayName: targetDisplayName
        )
        steps.insert(step, at: 0)
        if steps.count > Self.maximumSteps {
            steps.removeLast(steps.count - Self.maximumSteps)
        }

        let route: ExecutionConnectorRoute = (operation == "terminal.run")
            ? .executionToTerminal
            : .executionToScreen
        let pulseColor = mode == .hostMac ? ObsidianPalette.amber : ObsidianPalette.cyan
        activeConnector = ExecutionConnectorSignal(id: UUID(), route: route, color: pulseColor, timestamp: Date())

        if let clickPoint, let logicalDisplaySize, logicalDisplaySize.width > 0, logicalDisplaySize.height > 0 {
            recordClickReticle(
                point: clickPoint,
                logicalDisplaySize: logicalDisplaySize,
                label: "\(operation) (\(Int(clickPoint.x)), \(Int(clickPoint.y)))"
            )
        }
        return id
    }

    func recordClickReticle(point: CGPoint, logicalDisplaySize: CGSize, label: String) {
        guard logicalDisplaySize.width > 0, logicalDisplaySize.height > 0 else { return }
        let reticle = ClickReticleEvent(
            id: UUID(),
            point: point,
            logicalSize: logicalDisplaySize,
            label: label,
            timestamp: Date()
        )
        activeReticle = reticle
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if self?.activeReticle?.id == reticle.id {
                self?.activeReticle = nil
            }
        }
    }

    func updateStep(
        id: UUID,
        status: ExecutionStepStatus,
        durationMs: Double? = nil,
        responseSummary: String? = nil,
        errorMessage: String? = nil,
        executionContext: ExecutionContextMetadata? = nil
    ) {
        guard let idx = steps.firstIndex(where: { $0.id == id }) else { return }
        steps[idx].status = status
        if let executionContext {
            steps[idx].executionContext = executionContext
        }
        if let durationMs {
            steps[idx].durationMs = durationMs
            latestMCPLatencyMs = durationMs
        }
        if let responseSummary, !responseSummary.isEmpty {
            steps[idx].responseSummary = String(responseSummary.prefix(Self.maximumDetailCharacters))
        }
        if let errorMessage, !errorMessage.isEmpty {
            steps[idx].errorMessage = String(errorMessage.prefix(Self.maximumDetailCharacters))
        }
        let color: Color = {
            switch status {
            case .succeeded, .humanIntervention: return ObsidianPalette.emerald
            case .awaitingApproval: return ObsidianPalette.amber
            case .blocked, .failed: return ObsidianPalette.crimson
            case .active: return ObsidianPalette.cyan
            }
        }()
        let route: ExecutionConnectorRoute = (steps[idx].operation == "terminal.run")
            ? .executionToTerminal
            : .executionToScreen
        activeConnector = ExecutionConnectorSignal(id: UUID(), route: route, color: color, timestamp: Date())
    }

    func recordMarker(operation: String, targetSummary: String, status: ExecutionStepStatus, mode: ExecutionTargetMode) {
        let step = ExecutionTimelineStep(
            id: UUID(),
            timestamp: Date(),
            operation: operation,
            targetSummary: targetSummary,
            transportLabel: "Local UI",
            requestArgumentsJSON: nil,
            responseSummary: targetSummary,
            errorMessage: nil,
            status: status,
            durationMs: 0,
            mode: mode,
            clickPoint: nil,
            logicalDisplaySize: nil
        )
        steps.insert(step, at: 0)
        if steps.count > Self.maximumSteps {
            steps.removeLast(steps.count - Self.maximumSteps)
        }
    }

    func exportAllStepsJSON() -> String {
        let payload: [String: Any] = [
            "exported_at": ISO8601DateFormatter().string(from: Date()),
            "step_count": steps.count,
            "steps": steps.map { $0.toExportDictionary() }
        ]
        guard let data = try? JSONSerialization.data(
            withJSONObject: payload,
            options: [.prettyPrinted, .sortedKeys]
        ) else {
            return "{}"
        }
        return String(data: data, encoding: .utf8) ?? "{}"
    }

    func clearSteps() {
        if inspectedRunTitle != nil {
            exitRunInspection()
        }
        liveSessionBackupSteps = nil
        activeReticle = nil
        steps.removeAll()
    }

    /// Loads a historical saved run's sanitized trace steps into the Execution Matrix
    /// while backing up live session steps so the operator can return to Live seamlessly.
    func loadSavedRun(title: String, traceSteps: [SanitizedTraceStep]) {
        if inspectedRunTitle == nil {
            liveSessionBackupSteps = steps
        }
        let mapped: [ExecutionTimelineStep] = traceSteps.map { step in
            let parsedStatus = ExecutionStepStatus(rawValue: step.status) ?? {
                switch step.status.lowercased() {
                case "succeeded": return .succeeded
                case "blocked": return .blocked
                case "failed": return .failed
                case "awaitingapproval": return .awaitingApproval
                case "humanintervention": return .humanIntervention
                default: return .succeeded
                }
            }()
            let pt: CGPoint? = (step.clickPointX != nil && step.clickPointY != nil)
                ? CGPoint(x: step.clickPointX ?? 0, y: step.clickPointY ?? 0)
                : nil
            return ExecutionTimelineStep(
                id: UUID(uuidString: step.id) ?? UUID(),
                timestamp: step.timestamp,
                operation: step.operation,
                targetSummary: step.targetSummary,
                transportLabel: step.transport,
                requestArgumentsJSON: step.sanitizedArguments,
                responseSummary: step.responseSummary,
                errorMessage: step.errorMessage,
                status: parsedStatus,
                durationMs: step.durationMs,
                mode: step.mode,
                clickPoint: pt,
                logicalDisplaySize: nil
            )
        }
        steps = mapped.sorted { $0.timestamp > $1.timestamp }
        inspectedRunTitle = title
    }

    func exitRunInspection() {
        guard inspectedRunTitle != nil else { return }
        steps = liveSessionBackupSteps ?? []
        liveSessionBackupSteps = nil
        inspectedRunTitle = nil
    }

    // MARK: - Human-in-the-Loop Takeover (⌘⇧H)

    func enterHumanTakeover(
        mode: ExecutionTargetMode,
        authority: CanonicalCommitAuthority,
        activityLog: LocalActivityLog,
        hudController: SupervisionHUDController
    ) {
        guard !isHumanTakeoverActive else { return }
        isHumanTakeoverActive = true
        IsolatedInputHoldReleaser.shared.releaseAllHolds(for: nil)
        _ = authority.pauseGUISession(now: Date())
        hudController.syncWithAuthority(actionSummary: "Human takeover active")
        recordMarker(
            operation: "human.takeover",
            targetSummary: "Operator assumed manual control (\(mode.displayName))",
            status: .humanIntervention,
            mode: mode
        )
        activityLog.record(
            transport: .localUI,
            operation: "human.takeover",
            targetSummary: mode.displayName,
            outcome: .succeeded,
            detail: "Operator paused AI automation to interact manually."
        )
    }

    func handBackToAI(
        mode: ExecutionTargetMode,
        authority: CanonicalCommitAuthority,
        activityLog: LocalActivityLog,
        hudController: SupervisionHUDController
    ) {
        guard isHumanTakeoverActive else { return }
        isHumanTakeoverActive = false
        _ = authority.resumeGUISession(resetActionCount: false, now: Date())
        hudController.syncWithAuthority(actionSummary: "Human intervened & handed back")
        recordMarker(
            operation: "human.hand_back",
            targetSummary: "Human intervened & handed back",
            status: .humanIntervention,
            mode: mode
        )
        activityLog.record(
            transport: .localUI,
            operation: "human.hand_back",
            targetSummary: mode.displayName,
            outcome: .succeeded,
            detail: "Human intervened & handed back control to AI."
        )
    }

    // MARK: - Real Darwin Host Telemetry

    func sampleHostMetrics() {
        // 1. CPU Load via HOST_CPU_LOAD_INFO
        var cpuCount = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.stride / MemoryLayout<integer_t>.stride)
        var cpuInfo = host_cpu_load_info_data_t()
        let cpuResult = withUnsafeMutablePointer(to: &cpuInfo) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(cpuCount)) { intPtr in
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, intPtr, &cpuCount)
            }
        }
        if cpuResult == KERN_SUCCESS {
            let user = cpuInfo.cpu_ticks.0
            let system = cpuInfo.cpu_ticks.1
            let idle = cpuInfo.cpu_ticks.2
            let nice = cpuInfo.cpu_ticks.3
            if let prev = previousCPUTicks {
                let dUser = Double(user &- prev.user)
                let dSys = Double(system &- prev.system)
                let dIdle = Double(idle &- prev.idle)
                let dNice = Double(nice &- prev.nice)
                let total = dUser + dSys + dIdle + dNice
                if total > 0 {
                    cpuUsagePercent = min(100, max(0, ((dUser + dSys + dNice) / total) * 100.0))
                }
            }
            previousCPUTicks = (user, system, idle, nice)
            cpuHistory.append(cpuUsagePercent)
            if cpuHistory.count > Self.maximumMetricSamples {
                cpuHistory.removeFirst(cpuHistory.count - Self.maximumMetricSamples)
            }
        }

        // 2. Host Memory Usage via HOST_VM_INFO64
        var vmCount = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        var vmStats = vm_statistics64_data_t()
        let vmResult = withUnsafeMutablePointer(to: &vmStats) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(vmCount)) { intPtr in
                host_statistics64(mach_host_self(), HOST_VM_INFO64, intPtr, &vmCount)
            }
        }
        if vmResult == KERN_SUCCESS {
            var pageSize: vm_size_t = 0
            host_page_size(mach_host_self(), &pageSize)
            let activeBytes = Double(vmStats.active_count) * Double(pageSize)
            let wiredBytes = Double(vmStats.wire_count) * Double(pageSize)
            let compressedBytes = Double(vmStats.compressor_page_count) * Double(pageSize)
            let usedBytes = activeBytes + wiredBytes + compressedBytes
            let totalBytes = max(1.0, Double(ProcessInfo.processInfo.physicalMemory))
            memoryUsedGB = usedBytes / 1_073_741_824.0
            memoryTotalGB = totalBytes / 1_073_741_824.0
            memoryUsageFraction = min(1.0, max(0.0, usedBytes / totalBytes))
            memoryHistory.append(memoryUsageFraction * 100.0)
            if memoryHistory.count > Self.maximumMetricSamples {
                memoryHistory.removeFirst(memoryHistory.count - Self.maximumMetricSamples)
            }
        }
    }
}
