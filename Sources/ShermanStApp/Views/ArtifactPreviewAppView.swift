import AppKit
import ShermanStCore
import SwiftUI

enum ArtifactPreviewContentKind: Equatable {
    case image
    case json
    case csv
    case markdown
    case text
    case binary
}

@MainActor
final class ArtifactPreviewModel: ObservableObject {
    @Published private(set) var relativePath: String = ""
    @Published private(set) var contentKind: ArtifactPreviewContentKind = .text
    @Published private(set) var image: NSImage?
    @Published private(set) var textContent: String?
    @Published private(set) var byteCount: Int = 0
    @Published var actualSizeImage: Bool = false
    @Published var copyFeedback: String?

    func load(relativePath: String, using manager: ProjectWorkspaceManager) {
        self.relativePath = relativePath
        self.image = nil
        self.textContent = nil
        self.copyFeedback = nil

        guard let data = manager.readManagedEntryData(relativePath: relativePath, maxBytes: 8 * 1_048_576) else {
            self.byteCount = 0
            self.contentKind = .text
            self.textContent = "Unable to read file at '\(relativePath)' (file may have moved or exceeds 8 MiB preview limit)."
            return
        }

        self.byteCount = data.count
        let lower = relativePath.lowercased()

        if lower.hasSuffix(".png") || lower.hasSuffix(".jpg") || lower.hasSuffix(".jpeg") || lower.hasSuffix(".webp") || lower.hasSuffix(".gif") || lower.hasSuffix(".heic") {
            if let img = NSImage(data: data) {
                self.image = img
                self.contentKind = .image
                return
            }
        }

        if lower.hasSuffix(".json") {
            if let obj = try? JSONSerialization.jsonObject(with: data),
               let prettyData = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
               let prettyStr = String(data: prettyData, encoding: .utf8) {
                self.contentKind = .json
                self.textContent = prettyStr
                return
            }
        }

        if let decoded = String(data: data, encoding: .utf8) {
            if lower.hasSuffix(".md") {
                self.contentKind = .markdown
            } else if lower.hasSuffix(".csv") {
                self.contentKind = .csv
            } else {
                self.contentKind = .text
            }
            self.textContent = decoded
        } else {
            self.contentKind = .binary
            self.textContent = "Binary file (\(ByteCountFormatter.string(fromByteCount: Int64(data.count), countStyle: .file))) — open in default macOS app or Finder to inspect."
        }
    }

    func copyContents() {
        if let textContent {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(textContent, forType: .string)
            copyFeedback = "Copied text"
        } else if let image {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.writeObjects([image])
            copyFeedback = "Copied image"
        }
    }
}

struct ArtifactPreviewAppView: View {
    let relativePath: String
    @ObservedObject var workspaceManager: ProjectWorkspaceManager
    @StateObject private var model = ArtifactPreviewModel()

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider().overlay(ObsidianPalette.teal.opacity(0.22))

            Group {
                if let image = model.image {
                    imagePreviewBody(image)
                } else if let text = model.textContent {
                    ScrollView([.vertical, .horizontal]) {
                        Text(text)
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(model.contentKind == .json ? ObsidianPalette.cyan.opacity(0.95) : .primary.opacity(0.94))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(14)
                    }
                    .background(Color.black.opacity(0.32))
                } else {
                    ProgressView("Loading…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .background(ObsidianPalette.terminalBg)
        .onAppear {
            model.load(relativePath: relativePath, using: workspaceManager)
        }
    }

    private var headerBar: some View {
        HStack(spacing: 8) {
            Image(systemName: model.contentKind == .image ? "photo.fill" : "doc.text.fill")
                .font(.caption)
                .foregroundStyle(ObsidianPalette.teal)

            VStack(alignment: .leading, spacing: 1) {
                Text(URL(fileURLWithPath: relativePath).lastPathComponent)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                Text("\(relativePath) · \(ByteCountFormatter.string(fromByteCount: Int64(model.byteCount), countStyle: .file))")
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer()

            if let feedback = model.copyFeedback {
                Text(feedback)
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(ObsidianPalette.emerald)
            }

            if model.image != nil {
                Button {
                    model.actualSizeImage.toggle()
                } label: {
                    Label(model.actualSizeImage ? "Fit Window" : "Actual Size", systemImage: model.actualSizeImage ? "arrow.down.right.and.arrow.up.left" : "1.magnifyingglass")
                }
                .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, compact: true))
                .help("Toggle between fit-to-window and 1:1 pixel scaling")
            }

            Button {
                model.copyContents()
            } label: {
                Label("Copy Contents", systemImage: "doc.on.doc")
            }
            .buttonStyle(.obsidian(tint: ObsidianPalette.cyan, compact: true))
            .disabled(model.image == nil && model.textContent == nil)
            .help("Copy image or text contents to clipboard")

            Button {
                workspaceManager.revealInFinder(relativePath: relativePath)
            } label: {
                Label("Reveal in Finder", systemImage: "folder")
            }
            .buttonStyle(.obsidian(tint: .secondary, compact: true))
            .help("Reveal file in macOS Finder")

            Button {
                workspaceManager.openManagedEntryInDefaultApp(relativePath: relativePath)
            } label: {
                Label("Open in Default App", systemImage: "arrow.up.forward.app")
            }
            .buttonStyle(.obsidian(tint: ObsidianPalette.teal, prominent: true, compact: true))
            .help("Open this file with its default macOS application")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(ObsidianPalette.subtleFill)
    }

    @ViewBuilder
    private func imagePreviewBody(_ image: NSImage) -> some View {
        if model.actualSizeImage {
            ScrollView([.vertical, .horizontal]) {
                Image(nsImage: image)
                    .frame(width: image.size.width, height: image.size.height)
                    .padding(14)
            }
            .background(Color.black.opacity(0.45))
        } else {
            Image(nsImage: image)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .padding(14)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black.opacity(0.45))
        }
    }
}
