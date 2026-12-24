import AppKit
import ShermanStCore
import SwiftUI

// MARK: - View Models (Zero @State discipline)

@MainActor
private final class DocumentationHubViewModel: ObservableObject {
    @Published var copiedCodeBlockID: String?
    private var clearCopiedTask: Task<Void, Never>?

    func copyCode(_ code: String, blockID: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(code, forType: .string)
        clearCopiedTask?.cancel()
        copiedCodeBlockID = blockID
        clearCopiedTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            if self?.copiedCodeBlockID == blockID {
                self?.copiedCodeBlockID = nil
            }
        }
    }
}

@MainActor
private final class ObsidianMicroTipButtonState: ObservableObject {
    @Published var isPresented: Bool = false
}

// MARK: - Reusable Contextual `?` Micro-Tip Popover

/// Minimal Obsidian `?` badge button that opens a crisp 2-sentence inline explainer
/// with a 1-click **"Read Full Guide →"** deep link into `DocumentationHubView`.
struct ObsidianMicroTipButton: View {
    let title: String
    let summary: String
    let guideFileName: String
    var sectionHeading: String? = nil
    var tint: Color = ObsidianPalette.cyan

    @StateObject private var tipState = ObsidianMicroTipButtonState()

    var body: some View {
        Button {
            tipState.isPresented.toggle()
        } label: {
            Image(systemName: "questionmark.circle")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(tipState.isPresented ? tint : Color.secondary.opacity(0.85))
                .frame(width: 20, height: 20)
                .background(
                    Circle()
                        .fill(tipState.isPresented ? tint.opacity(0.16) : ObsidianPalette.subtleFill)
                )
                .overlay(
                    Circle()
                        .strokeBorder(tipState.isPresented ? tint.opacity(0.50) : ObsidianPalette.hairlineStrong, lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
        .help("\(title) — Click for quick help")
        .popover(isPresented: $tipState.isPresented, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "book.pages.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(tint)
                    Text("// \(title.uppercased())")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(tint)
                }

                Text(summary)
                    .font(.caption)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack {
                    Spacer()
                    ObsidianActionButton(
                        title: "Read Full Guide",
                        symbol: "arrow.right",
                        tint: tint,
                        filled: true,
                        compact: true
                    ) {
                        tipState.isPresented = false
                        DocumentationStore.shared.openGuide(
                            fileName: guideFileName,
                            sectionHeading: sectionHeading,
                            presentHub: true
                        )
                    }
                }
            }
            .padding(14)
            .frame(width: 320)
            .background(ObsidianPalette.canvas)
            .preferredColorScheme(ShermanStThemeStore.shared.preferredColorScheme)
        }
    }
}

// MARK: - Searchable Obsidian Documentation Hub

struct DocumentationHubView: View {
    @ObservedObject var docStore: DocumentationStore
    @ObservedObject var themeStore: ShermanStThemeStore
    let onOpenSetupGuide: () -> Void
    let onOpenSettingsSection: (SettingsSection) -> Void
    let onOpenStudio: () -> Void

    @StateObject private var hubModel = DocumentationHubViewModel()

    var body: some View {
        HSplitView {
            sidebarPane
                .frame(minWidth: 230, idealWidth: 265, maxWidth: 320)

            articleReaderPane
                .frame(minWidth: 420, maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(ObsidianPalette.terminalBg)
        .preferredColorScheme(ShermanStThemeStore.shared.preferredColorScheme)
        .onAppear {
            if docStore.documents.isEmpty {
                docStore.reload()
            }
        }
    }

    // MARK: - Left Search & Guide Sidebar

    private var sidebarPane: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text("// DOCUMENTATION HUB")
                    .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(ObsidianPalette.cyan)
                Text(docStore.loadedFromAppBundle ? "Bundled Guides (\(docStore.documents.count))" : "Workspace Guides (\(docStore.documents.count))")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
            }

            // Search Field
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11))
                    .foregroundStyle(ObsidianPalette.cyan)
                TextField("Search guides, errors, CLIs…", text: $docStore.searchQuery)
                    .textFieldStyle(.plain)
                    .font(.system(size: 11.5))
                if !docStore.searchQuery.isEmpty {
                    Button {
                        docStore.searchQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(ObsidianPalette.canvas.opacity(0.9), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(ObsidianPalette.cyan.opacity(0.28), lineWidth: 1)
            )

            let results = docStore.searchResults
            if results.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("No guides matched '\(docStore.searchQuery)'.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    ObsidianActionButton(title: "Clear Search", tint: ObsidianPalette.cyan, compact: true) {
                        docStore.searchQuery = ""
                    }
                }
                .padding(.top, 12)
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(results) { result in
                            sidebarResultRow(result)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }

            Divider().overlay(ObsidianPalette.hairline)

            VStack(alignment: .leading, spacing: 6) {
                ObsidianActionButton(
                    title: "Open 4-Step Setup Guide",
                    symbol: "checklist",
                    tint: ObsidianPalette.emerald,
                    compact: true
                ) {
                    onOpenSetupGuide()
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                ObsidianActionButton(
                    title: "Open Docs Folder in Finder",
                    symbol: "folder",
                    tint: ObsidianPalette.cyan,
                    compact: true
                ) {
                    docStore.openDocsFolderInFinder()
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .disabled(docStore.docsSourceDirectoryURL == nil)
            }
        }
        .padding(12)
        .background(ObsidianPalette.canvas.opacity(0.88))
    }

    private func sidebarResultRow(_ result: DocumentationSearchResult) -> some View {
        let isSelected = (docStore.selectedDocumentID == result.documentID)
        let showMatchContext = !docStore.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        return Button {
            docStore.selectedDocumentID = result.documentID
            docStore.targetSectionHeading = result.matchingSectionHeading
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(result.category.uppercased())
                        .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(categoryColor(result.category))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(categoryColor(result.category).opacity(0.14), in: Capsule())
                    Spacer()
                    if let section = result.matchingSectionHeading, showMatchContext {
                        Text(section)
                            .font(.system(size: 8.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                Text(result.documentTitle)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)

                if showMatchContext {
                    Text(result.snippet)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
            }
            .padding(9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                (isSelected ? ObsidianPalette.cyan : Color.white).opacity(isSelected ? 0.14 : 0.03),
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(isSelected ? ObsidianPalette.cyan.opacity(0.50) : ObsidianPalette.hairline, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Right Markdown Reader Pane

    @ViewBuilder
    private var articleReaderPane: some View {
        if let doc = docStore.selectedDocument {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        articleHeader(doc)
                        contextualQuickActionBar(for: doc)

                        ForEach(doc.sections) { section in
                            sectionView(section, document: doc)
                                .id(sectionAnchorID(section.heading))
                        }
                    }
                    .padding(20)
                }
                .onChange(of: docStore.targetSectionHeading) { _, heading in
                    scrollToSection(heading, in: doc, proxy: proxy)
                }
                .onChange(of: docStore.selectedDocumentID) { _, _ in
                    scrollToSection(docStore.targetSectionHeading, in: doc, proxy: proxy)
                }
                .onAppear {
                    scrollToSection(docStore.targetSectionHeading, in: doc, proxy: proxy)
                }
            }
        } else {
            VStack(spacing: 10) {
                Image(systemName: "book.closed")
                    .font(.title)
                    .foregroundStyle(.secondary)
                Text("No Markdown documentation files loaded.")
                    .font(.headline)
                Text("Rebuild with scripts/build-app.sh or open from the repository checkout.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func articleHeader(_ doc: DocumentationDocument) -> some View {
        let color = categoryColor(doc.category)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(doc.category.uppercased())
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(color)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(color.opacity(0.16), in: Capsule())
                    .overlay(Capsule().strokeBorder(color.opacity(0.40), lineWidth: 1))

                Text(doc.fileName)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)

                Spacer()
            }

            Text(doc.title)
                .font(.title2.weight(.bold))

            if !doc.summary.isEmpty && doc.summary != doc.title {
                Text(doc.summary)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ObsidianPalette.canvas.opacity(0.75), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(color.opacity(0.28), lineWidth: 1)
        )
    }

    @ViewBuilder
    private func contextualQuickActionBar(for doc: DocumentationDocument) -> some View {
        let lower = doc.fileName.lowercased()
        HStack(spacing: 8) {
            Text("QUICK ACTIONS")
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .foregroundStyle(.secondary)

            if lower.contains("gatekeeper") || lower.contains("quick-start") || lower.contains("troubleshooting") {
                ObsidianActionButton(title: "Accessibility Settings", symbol: "hand.raised", tint: ObsidianPalette.amber, compact: true) {
                    DarwinScreenAndGUIDriver.openAccessibilitySettings()
                }
                ObsidianActionButton(title: "Screen Recording", symbol: "record.circle", tint: ObsidianPalette.amber, compact: true) {
                    DarwinScreenAndGUIDriver.openScreenRecordingSettings()
                }
            }

            if lower.contains("connecting") || lower.contains("quick-start") || lower.contains("troubleshooting") {
                ObsidianActionButton(title: "AI Connections Hub", symbol: "point.3.connected.trianglepath.dotted", tint: ObsidianPalette.cyan, compact: true) {
                    onOpenSettingsSection(.connection)
                }
            }

            if lower.contains("linux") || lower.contains("execution-modes") || lower.contains("vms") {
                ObsidianActionButton(title: "VM, SSH & Display Studio", symbol: "server.rack", tint: ObsidianPalette.teal, compact: true) {
                    onOpenStudio()
                }
            }

            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(ObsidianPalette.subtleFill, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(ObsidianPalette.hairline, lineWidth: 1)
        )
    }

    private func sectionView(_ section: DocumentationSection, document: DocumentationDocument) -> some View {
        let isHighlighted = docStore.targetSectionHeading?.caseInsensitiveCompare(section.heading) == .orderedSame
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(section.level == 3 ? section.heading : "// \(section.heading.uppercased())")
                    .font(.system(size: section.level == 3 ? 13 : 12, weight: .bold, design: section.level == 3 ? .default : .monospaced))
                    .foregroundStyle(section.level == 3 ? Color.primary : ObsidianPalette.cyan)
                Spacer()
            }

            ForEach(section.contentBlocks) { block in
                switch block {
                case .prose(_, let markdown):
                    renderProseMarkdown(markdown)
                case .code(let codeBlock):
                    codeBlockCard(codeBlock)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            ObsidianPalette.canvas.opacity(isHighlighted ? 0.85 : 0.58),
            in: RoundedRectangle(cornerRadius: 11, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(
                    isHighlighted ? ObsidianPalette.cyan.opacity(0.65) : ObsidianPalette.hoverFill,
                    lineWidth: isHighlighted ? 1.4 : 1
                )
        )
    }

    private func codeBlockCard(_ block: DocumentationCodeBlock) -> some View {
        let isCopied = (hubModel.copiedCodeBlockID == block.id)
        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(block.language.uppercased())
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundStyle(ObsidianPalette.teal)
                Spacer()
                ObsidianActionButton(
                    title: isCopied ? "Copied!" : "Copy",
                    symbol: isCopied ? "checkmark" : "doc.on.doc",
                    tint: isCopied ? ObsidianPalette.emerald : ObsidianPalette.cyan,
                    compact: true
                ) {
                    hubModel.copyCode(block.code, blockID: block.id)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(ObsidianPalette.subtleFill)

            Divider().overlay(ObsidianPalette.hairline)

            ScrollView(.horizontal, showsIndicators: false) {
                Text(block.code)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(ObsidianPalette.emerald.opacity(0.95))
                    .textSelection(.enabled)
                    .padding(10)
            }
        }
        .background(Color.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(ObsidianPalette.teal.opacity(0.28), lineWidth: 1)
        )
    }

    // MARK: - Lightweight Markdown Prose Renderer

    @ViewBuilder
    private func renderProseMarkdown(_ markdown: String) -> some View {
        let paragraphs = markdown.components(separatedBy: "\n\n")
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(paragraphs.enumerated()), id: \.offset) { _, rawBlock in
                let block = rawBlock.trimmingCharacters(in: .whitespacesAndNewlines)
                if block.isEmpty || block == "---" {
                    EmptyView()
                } else if isTableBlock(block) {
                    renderMarkdownTable(block)
                } else if block.hasPrefix("> ") {
                    renderCalloutBlock(block)
                } else {
                    renderParagraphLines(block)
                }
            }
        }
    }

    @ViewBuilder
    private func renderParagraphLines(_ block: String) -> some View {
        let lines = block.components(separatedBy: "\n")
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, rawLine in
                let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
                    HStack(alignment: .top, spacing: 6) {
                        Text("•")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(ObsidianPalette.cyan)
                        inlineFormattedText(String(trimmed.dropFirst(2)))
                    }
                    .padding(.leading, 4)
                } else {
                    inlineFormattedText(trimmed)
                }
            }
        }
    }

    private func renderCalloutBlock(_ block: String) -> some View {
        let cleaned = block
            .components(separatedBy: "\n")
            .map { line -> String in
                let t = line.trimmingCharacters(in: .whitespaces)
                return t.hasPrefix("> ") ? String(t.dropFirst(2)) : t
            }
            .filter { !$0.hasPrefix("[!") }
            .joined(separator: " ")

        return HStack(alignment: .top, spacing: 8) {
            Rectangle()
                .fill(ObsidianPalette.amber)
                .frame(width: 2.5)
            inlineFormattedText(cleaned)
        }
        .padding(9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ObsidianPalette.amber.opacity(0.08), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }

    private func isTableBlock(_ block: String) -> Bool {
        let lines = block.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        return lines.count >= 2 && lines[0].hasPrefix("|") && lines[1].contains("---")
    }

    @ViewBuilder
    private func renderMarkdownTable(_ block: String) -> some View {
        let rawLines = block.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.hasPrefix("|") }
        let rows: [[String]] = rawLines.enumerated().compactMap { idx, line in
            if idx == 1 && line.contains("---") { return nil }
            let cells = line
                .split(separator: "|", omittingEmptySubsequences: false)
                .dropFirst()
                .dropLast()
                .map { $0.trimmingCharacters(in: .whitespaces) }
            return cells
        }

        if let header = rows.first {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    ForEach(Array(header.enumerated()), id: \.offset) { _, col in
                        Text(col)
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundStyle(ObsidianPalette.cyan)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(ObsidianPalette.cyan.opacity(0.10))

                ForEach(Array(rows.dropFirst().enumerated()), id: \.offset) { _, row in
                    Divider().overlay(ObsidianPalette.hairline)
                    HStack(alignment: .top, spacing: 8) {
                        ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                            inlineFormattedText(cell, size: 11)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                }
            }
            .background(ObsidianPalette.terminalBg.opacity(0.75), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(ObsidianPalette.hairline, lineWidth: 1))
        }
    }

    private func inlineFormattedText(_ raw: String, size: CGFloat = 12) -> some View {
        let attributed: AttributedString = (try? AttributedString(markdown: raw)) ?? AttributedString(raw)
        return Text(attributed)
            .font(.system(size: size))
            .foregroundStyle(Color.primary.opacity(0.92))
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
    }

    private func sectionAnchorID(_ heading: String) -> String {
        heading.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func scrollToSection(_ heading: String?, in doc: DocumentationDocument, proxy: ScrollViewProxy) {
        guard let heading, !heading.isEmpty else { return }
        let target = doc.sections.first(where: {
            $0.heading.caseInsensitiveCompare(heading) == .orderedSame
                || $0.heading.localizedCaseInsensitiveContains(heading)
        })
        guard let target else { return }
        let anchor = sectionAnchorID(target.heading)
        DispatchQueue.main.async {
            withAnimation(.easeInOut(duration: 0.22)) {
                proxy.scrollTo(anchor, anchor: .top)
            }
        }
    }

    private func categoryColor(_ category: String) -> Color {
        switch category.lowercased() {
        case "getting started": return ObsidianPalette.emerald
        case "connections": return ObsidianPalette.cyan
        case "supervision": return ObsidianPalette.amber
        case "virtual machines": return Color(red: 0.56, green: 0.50, blue: 0.98)
        case "security": return ObsidianPalette.crimson
        case "troubleshooting": return ObsidianPalette.teal
        default: return ObsidianPalette.cyan
        }
    }
}

// MARK: - Standalone Window Fallback Controller (for Split Cockpit mode)

@MainActor
final class DocumentationWindowController: ObservableObject {
    private var window: NSWindow?

    func open(
        docStore: DocumentationStore = .shared,
        themeStore: ShermanStThemeStore,
        onOpenSetupGuide: @escaping @MainActor () -> Void,
        onOpenSettingsSection: @escaping @MainActor (SettingsSection) -> Void,
        onOpenStudio: @escaping @MainActor () -> Void
    ) {
        if let existing = window {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let view = DocumentationHubView(
            docStore: docStore,
            themeStore: themeStore,
            onOpenSetupGuide: onOpenSetupGuide,
            onOpenSettingsSection: onOpenSettingsSection,
            onOpenStudio: onOpenStudio
        )
        let hosting = NSHostingController(rootView: view)
        let newWindow = NSWindow(contentViewController: hosting)
        newWindow.title = "Sherman St — Documentation Hub"
        newWindow.setContentSize(NSSize(width: 920, height: 640))
        newWindow.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        newWindow.minSize = NSSize(width: 680, height: 460)
        newWindow.appearance = NSAppearance(named: .darkAqua)
        newWindow.isReleasedWhenClosed = false
        newWindow.center()
        newWindow.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        window = newWindow
    }
}
