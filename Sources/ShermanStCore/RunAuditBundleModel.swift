import CryptoKit
import Foundation

public struct AuditBundleManifestEntry: Codable, Equatable, Sendable {
    public let relativePath: String
    public let sha256: String
    public let byteSize: UInt64
    public let category: String

    public init(relativePath: String, sha256: String, byteSize: UInt64, category: String) {
        self.relativePath = relativePath
        self.sha256 = sha256
        self.byteSize = byteSize
        self.category = category
    }
}

public struct AuditBundleManifest: Codable, Equatable, Sendable {
    public let formatVersion: Int
    public let bundleID: String
    public let generatedAt: Date
    public let projectID: String
    public let projectSlug: String
    public let projectName: String
    public let runID: String
    public let runFolderName: String
    public let runTitle: String
    public let executionMode: String
    public let totalSteps: Int
    public let entries: [AuditBundleManifestEntry]

    public init(
        formatVersion: Int = 1,
        bundleID: String,
        generatedAt: Date,
        projectID: String,
        projectSlug: String,
        projectName: String,
        runID: String,
        runFolderName: String,
        runTitle: String,
        executionMode: String,
        totalSteps: Int,
        entries: [AuditBundleManifestEntry]
    ) {
        self.formatVersion = formatVersion
        self.bundleID = bundleID
        self.generatedAt = generatedAt
        self.projectID = projectID
        self.projectSlug = projectSlug
        self.projectName = projectName
        self.runID = runID
        self.runFolderName = runFolderName
        self.runTitle = runTitle
        self.executionMode = executionMode
        self.totalSteps = totalSteps
        self.entries = entries
    }
}

public struct AuditBundleMediaItem: Equatable, Sendable {
    public let relativePath: String
    public let displayName: String
    public let category: String
    public let byteSize: UInt64
    public let sha256: String

    public init(
        relativePath: String,
        displayName: String,
        category: String,
        byteSize: UInt64,
        sha256: String
    ) {
        self.relativePath = relativePath
        self.displayName = displayName
        self.category = category
        self.byteSize = byteSize
        self.sha256 = sha256
    }
}

public struct AuditBundleApprovalSummary: Equatable, Sendable {
    public let timestamp: Date
    public let summary: String
    public let outcome: String
    public let scopeLabel: String

    public init(timestamp: Date, summary: String, outcome: String, scopeLabel: String) {
        self.timestamp = timestamp
        self.summary = summary
        self.outcome = outcome
        self.scopeLabel = scopeLabel
    }
}

public struct AuditBundleClickAnnotation: Equatable, Sendable {
    public let stepIndex: Int
    public let operation: String
    public let x: Double
    public let y: Double

    public init(stepIndex: Int, operation: String, x: Double, y: Double) {
        self.stepIndex = stepIndex
        self.operation = operation
        self.x = x
        self.y = y
    }
}

public enum RunAuditHTMLRenderer {
    public static func sha256Hex(of data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public static func htmlEscape(_ raw: String) -> String {
        var out = ""
        out.reserveCapacity(raw.count)
        for ch in raw {
            switch ch {
            case "&": out.append("&amp;")
            case "<": out.append("&lt;")
            case ">": out.append("&gt;")
            case "\"": out.append("&quot;")
            case "'": out.append("&#39;")
            default: out.append(ch)
            }
        }
        return out
    }

    /// Generates a self-contained offline Obsidian HTML5 audit report with zero external requests,
    /// CDNs, or web fonts, including SVG click annotations, approval ledger, and asset SHA-256 table.
    public static func render(
        project: ShermanProject,
        run: ShermanRun,
        steps: [SanitizedTraceStep],
        screenshots: [AuditBundleMediaItem],
        artifacts: [AuditBundleMediaItem],
        terminalLogs: [AuditBundleMediaItem],
        recordings: [AuditBundleMediaItem],
        approvals: [AuditBundleApprovalSummary],
        terminalPreviewText: String?,
        generatedAt: Date = Date()
    ) -> String {
        let df = ISO8601DateFormatter()
        df.formatOptions = [.withInternetDateTime]

        let succeededCount = steps.filter { $0.status == "succeeded" || $0.status == "ok" }.count
        let blockedCount = steps.filter { $0.status == "blocked" || $0.status == "failed" || $0.status == "denied" }.count
        let totalDurationMs = steps.compactMap(\.durationMs).reduce(0, +)
        let annotations: [AuditBundleClickAnnotation] = steps.enumerated().compactMap { idx, step in
            guard let x = step.clickPointX, let y = step.clickPointY else { return nil }
            return AuditBundleClickAnnotation(stepIndex: idx + 1, operation: step.operation, x: x, y: y)
        }

        var html = """
        <!DOCTYPE html>
        <html lang="en">
        <head>
        <meta charset="utf-8" />
        <meta name="viewport" content="width=device-width, initial-scale=1" />
        <title>Sherman St Audit Bundle — \(htmlEscape(run.title))</title>
        <style>
        :root {
          --bg: #090D12;
          --surface: #0F1621;
          --surface-2: #141E2C;
          --border: rgba(56, 189, 248, 0.24);
          --text: #E6EDF6;
          --muted: #8FA3BA;
          --cyan: #38BDF8;
          --emerald: #10B981;
          --amber: #F59E0B;
          --crimson: #EF4444;
          --mono: ui-monospace, "SF Mono", Menlo, Monaco, Consolas, monospace;
          --sans: -apple-system, BlinkMacSystemFont, "SF Pro Display", "Segoe UI", sans-serif;
        }
        * { box-sizing: border-box; }
        body {
          margin: 0;
          padding: 28px;
          background-color: var(--bg);
          background-image: radial-gradient(rgba(56, 189, 248, 0.10) 1px, transparent 1px);
          background-size: 20px 20px;
          color: var(--text);
          font-family: var(--sans);
          line-height: 1.5;
        }
        .container { max-width: 1220px; margin: 0 auto; }
        .card {
          background: var(--surface);
          border: 1px solid var(--border);
          border-radius: 14px;
          padding: 18px 20px;
          margin-bottom: 18px;
          box-shadow: 0 12px 32px rgba(0, 0, 0, 0.42);
        }
        .eyebrow {
          font-family: var(--mono);
          font-size: 11px;
          letter-spacing: 0.08em;
          color: var(--cyan);
          margin-bottom: 6px;
        }
        h1 { margin: 0 0 8px 0; font-size: 24px; font-weight: 700; }
        h2 { margin: 0 0 12px 0; font-size: 15px; font-family: var(--mono); color: var(--cyan); letter-spacing: 0.04em; }
        .meta-grid {
          display: grid;
          grid-template-columns: repeat(auto-fit, minmax(180px, 1fr));
          gap: 12px;
          margin-top: 14px;
        }
        .metric {
          background: var(--surface-2);
          border: 1px solid rgba(255, 255, 255, 0.07);
          border-radius: 10px;
          padding: 10px 12px;
        }
        .metric .k { font-family: var(--mono); font-size: 10px; color: var(--muted); text-transform: uppercase; }
        .metric .v { font-family: var(--mono); font-size: 16px; font-weight: 700; margin-top: 3px; }
        .badge {
          display: inline-block;
          padding: 2px 8px;
          border-radius: 999px;
          font-family: var(--mono);
          font-size: 10px;
          font-weight: 700;
          border: 1px solid currentColor;
        }
        .ok { color: var(--emerald); }
        .warn { color: var(--amber); }
        .err { color: var(--crimson); }
        .cyan { color: var(--cyan); }
        table { width: 100%; border-collapse: collapse; font-size: 12px; }
        th, td {
          text-align: left;
          padding: 8px 10px;
          border-bottom: 1px solid rgba(255, 255, 255, 0.07);
          vertical-align: top;
        }
        th { font-family: var(--mono); font-size: 10px; color: var(--muted); text-transform: uppercase; }
        code, pre {
          font-family: var(--mono);
          font-size: 11px;
          background: #080C11;
          border: 1px solid rgba(255, 255, 255, 0.08);
          border-radius: 8px;
        }
        pre { padding: 12px; overflow-x: auto; white-space: pre-wrap; word-break: break-word; max-height: 320px; }
        .shot-grid { display: grid; grid-template-columns: repeat(auto-fit, minmax(340px, 1fr)); gap: 14px; }
        .shot-card {
          background: var(--surface-2);
          border: 1px solid rgba(56, 189, 248, 0.20);
          border-radius: 12px;
          padding: 10px;
        }
        .shot-stage { position: relative; border-radius: 8px; overflow: hidden; background: #05080C; }
        .shot-stage img { display: block; width: 100%; height: auto; }
        .shot-stage svg { position: absolute; inset: 0; width: 100%; height: 100%; pointer-events: none; }
        a { color: var(--cyan); text-decoration: none; }
        a:hover { text-decoration: underline; }
        </style>
        </head>
        <body>
        <div class="container">
          <div class="card">
            <div class="eyebrow">// SHERMAN ST — OFFLINE RUN AUDIT BUNDLE</div>
            <h1>\(htmlEscape(run.title))</h1>
            <div style="font-size: 13px; color: var(--muted);">
              Project: <strong style="color: var(--text);">\(htmlEscape(project.name))</strong> (<code>\(htmlEscape(project.slug))</code>) &middot;
              Run ID: <code>\(htmlEscape(run.id))</code> &middot;
              Exported: <code>\(htmlEscape(df.string(from: generatedAt)))</code>
            </div>
            <div class="meta-grid">
              <div class="metric"><div class="k">Execution Mode</div><div class="v cyan">\(htmlEscape(run.mode.displayName))</div></div>
              <div class="metric"><div class="k">Run Status</div><div class="v ok">\(htmlEscape(run.status.rawValue.uppercased()))</div></div>
              <div class="metric"><div class="k">Total Trace Steps</div><div class="v">\(steps.count)</div></div>
              <div class="metric"><div class="k">Succeeded / Blocked</div><div class="v"><span class="ok">\(succeededCount)</span> / <span class="err">\(blockedCount)</span></div></div>
              <div class="metric"><div class="k">Total Recorded Duration</div><div class="v">\(String(format: "%.0f ms", totalDurationMs))</div></div>
              <div class="metric"><div class="k">Bundled Assets</div><div class="v">\(screenshots.count + artifacts.count + terminalLogs.count + recordings.count)</div></div>
            </div>
        """

        if let prompt = run.prompt, !prompt.isEmpty {
            html += """
                <div style="margin-top: 14px;">
                  <div class="eyebrow">// PROMPT / BRIEF</div>
                  <pre>\(htmlEscape(prompt))</pre>
                </div>
            """
        }
        if let resultSummary = run.resultSummary, !resultSummary.isEmpty {
            html += """
                <div style="margin-top: 10px;">
                  <div class="eyebrow">// RESULT SUMMARY</div>
                  <pre>\(htmlEscape(resultSummary))</pre>
                </div>
            """
        }
        html += "</div>\n"

        // Screenshots with SVG click reticles
        html += """
          <div class="card">
            <h2>// SCREENSHOTS &amp; INTERACTION RETICLES (\(screenshots.count))</h2>
        """
        if screenshots.isEmpty {
            html += "<p style=\"color: var(--muted); font-size: 12px;\">No screenshots recorded for this run.</p>\n"
        } else {
            html += "<div class=\"shot-grid\">\n"
            for (shotIdx, shot) in screenshots.enumerated() {
                html += """
                <div class="shot-card">
                  <div class="shot-stage">
                    <img src="\(htmlEscape(shot.relativePath))" alt="\(htmlEscape(shot.displayName))" />
                """
                if !annotations.isEmpty && shotIdx == screenshots.count - 1 {
                    html += """
                    <svg viewBox="0 0 1920 1080" preserveAspectRatio="none">
                    """
                    for ann in annotations.prefix(24) {
                        let cx = max(0.0, min(1920.0, ann.x))
                        let cy = max(0.0, min(1080.0, ann.y))
                        html += "<circle cx=\"\(Int(cx))\" cy=\"\(Int(cy))\" r=\"16\" fill=\"rgba(56,189,248,0.18)\" stroke=\"#38BDF8\" stroke-width=\"3\" />"
                        html += "<text x=\"\(Int(cx) + 20)\" y=\"\(Int(cy) + 5)\" fill=\"#38BDF8\" font-size=\"20\" font-family=\"monospace\">#\(ann.stepIndex)</text>"
                    }
                    html += "</svg>"
                }
                html += """
                  </div>
                  <div style="margin-top: 8px; font-family: var(--mono); font-size: 11px;">
                    <a href="\(htmlEscape(shot.relativePath))">\(htmlEscape(shot.displayName))</a>
                    <span style="color: var(--muted);"> &middot; \(shot.byteSize) B &middot; sha256:\(htmlEscape(String(shot.sha256.prefix(12))))</span>
                  </div>
                </div>
                """
            }
            html += "</div>\n"
        }
        html += "</div>\n"

        // Chronological Trace Timeline
        html += """
          <div class="card">
            <h2>// SANITIZED TRACE TIMELINE (\(steps.count) STEPS)</h2>
            <table>
              <thead>
                <tr><th>#</th><th>Timestamp</th><th>Operation</th><th>Target</th><th>Status</th><th>Duration</th><th>Sanitized Arguments / Summary</th></tr>
              </thead>
              <tbody>
        """
        for (index, step) in steps.enumerated() {
            let statusClass = (step.status == "succeeded" || step.status == "ok") ? "ok" : ((step.status == "blocked" || step.status == "failed") ? "err" : "warn")
            let dur = step.durationMs.map { String(format: "%.1f ms", $0) } ?? "—"
            let detail = step.errorMessage ?? step.responseSummary ?? step.sanitizedArguments ?? ""
            html += """
            <tr>
              <td style="font-family: var(--mono);">\(index + 1)</td>
              <td style="font-family: var(--mono); color: var(--muted);">\(htmlEscape(df.string(from: step.timestamp)))</td>
              <td><code>\(htmlEscape(step.operation))</code></td>
              <td>\(htmlEscape(step.targetSummary))</td>
              <td><span class="badge \(statusClass)">\(htmlEscape(step.status.uppercased()))</span></td>
              <td style="font-family: var(--mono);">\(dur)</td>
              <td style="font-family: var(--mono); font-size: 11px;">\(htmlEscape(detail))</td>
            </tr>
            """
        }
        html += "</tbody></table></div>\n"

        // Approval Ledger
        html += """
          <div class="card">
            <h2>// LOCAL APPROVAL LEDGER (\(approvals.count))</h2>
        """
        if approvals.isEmpty {
            html += "<p style=\"color: var(--muted); font-size: 12px;\">No matching local approval records in session memory.</p>\n"
        } else {
            html += "<table><thead><tr><th>Timestamp</th><th>Scope</th><th>Decision</th><th>Operation</th></tr></thead><tbody>\n"
            for entry in approvals {
                html += """
                <tr>
                  <td style="font-family: var(--mono); color: var(--muted);">\(htmlEscape(df.string(from: entry.timestamp)))</td>
                  <td style="font-family: var(--mono);">\(htmlEscape(entry.scopeLabel))</td>
                  <td><span class="badge cyan">\(htmlEscape(entry.outcome.uppercased()))</span></td>
                  <td>\(htmlEscape(entry.summary))</td>
                </tr>
                """
            }
            html += "</tbody></table>\n"
        }
        html += "</div>\n"

        // Recordings & Artifacts & Terminal Logs
        let allAssets = screenshots + recordings + artifacts + terminalLogs
        html += """
          <div class="card">
            <h2>// ARTIFACTS, RECORDINGS &amp; SHA-256 INTEGRITY TABLE (\(allAssets.count))</h2>
        """
        if let terminalPreviewText, !terminalPreviewText.isEmpty {
            html += """
              <div class="eyebrow">// TERMINAL TRANSCRIPT PREVIEW</div>
              <pre>\(htmlEscape(terminalPreviewText))</pre>
            """
        }
        if allAssets.isEmpty {
            html += "<p style=\"color: var(--muted); font-size: 12px;\">No additional files bundled.</p>\n"
        } else {
            html += "<table><thead><tr><th>Category</th><th>Relative Path</th><th>Size</th><th>SHA-256</th></tr></thead><tbody>\n"
            for item in allAssets {
                html += """
                <tr>
                  <td><span class="badge cyan">\(htmlEscape(item.category.uppercased()))</span></td>
                  <td><a href="\(htmlEscape(item.relativePath))"><code>\(htmlEscape(item.relativePath))</code></a></td>
                  <td style="font-family: var(--mono);">\(item.byteSize) B</td>
                  <td style="font-family: var(--mono); font-size: 10px;">\(htmlEscape(item.sha256))</td>
                </tr>
                """
            }
            html += "</tbody></table>\n"
        }
        html += "</div>\n</div></body></html>\n"
        return html
    }
}
