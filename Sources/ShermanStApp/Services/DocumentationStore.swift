import AppKit
import Foundation
import ShermanStCore

/// Observable host store for Sherman St's single-source-of-truth Markdown user guides.
///
/// Prefers `Contents/Resources/Docs/*.md` inside a built `.app` bundle and falls back cleanly
/// to the repository's `docs/user-guide/*.md` + `docs/LINUX_VM_SETUP.md` during SwiftPM CLI/Debug runs.
@MainActor
final class DocumentationStore: ObservableObject {
    static let shared = DocumentationStore()

    @Published private(set) var documents: [DocumentationDocument] = []
    @Published var searchQuery: String = ""
    @Published var selectedDocumentID: String = "01-quick-start.md"
    @Published var targetSectionHeading: String? = nil
    @Published private(set) var docsSourceDirectoryURL: URL? = nil
    @Published private(set) var loadedFromAppBundle: Bool = false

    private let customSearchDirectories: [URL]

    init(customSearchDirectories: [URL] = [], bundleResourceURL: URL? = Bundle.main.resourceURL) {
        self.customSearchDirectories = customSearchDirectories
        reload(bundleResourceURL: bundleResourceURL)
    }

    var selectedDocument: DocumentationDocument? {
        documents.first(where: { $0.id == selectedDocumentID }) ?? documents.first
    }

    var searchResults: [DocumentationSearchResult] {
        DocumentationSearchEngine.search(query: searchQuery, in: documents, limit: 30)
    }

    func reload(bundleResourceURL: URL? = Bundle.main.resourceURL) {
        let fm = FileManager.default
        var parsedDocs: [DocumentationDocument] = []
        var seenFileNames = Set<String>()
        var chosenSourceDir: URL?
        var fromBundle = false

        func ingestMarkdownFile(at fileURL: URL) {
            let fileName = fileURL.lastPathComponent
            guard fileName.lowercased().hasSuffix(".md"),
                  fileName.caseInsensitiveCompare("README.md") != .orderedSame,
                  !seenFileNames.contains(fileName),
                  let content = try? String(contentsOf: fileURL, encoding: .utf8)
            else {
                return
            }
            seenFileNames.insert(fileName)
            parsedDocs.append(DocumentationParser.parse(fileName: fileName, markdown: content))
        }

        // 0. Custom directories (used in isolated tests)
        for dir in customSearchDirectories where fm.fileExists(atPath: dir.path) {
            if chosenSourceDir == nil { chosenSourceDir = dir }
            if let children = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
                for url in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                    ingestMarkdownFile(at: url)
                }
            }
        }

        // 1. Bundled app Resources/Docs (when built with scripts/build-app.sh)
        if parsedDocs.isEmpty, let resourceURL = bundleResourceURL {
            let bundledDocsDir = resourceURL.appendingPathComponent("Docs", isDirectory: true)
            if fm.fileExists(atPath: bundledDocsDir.path),
               let children = try? fm.contentsOfDirectory(at: bundledDocsDir, includingPropertiesForKeys: nil)
            {
                chosenSourceDir = bundledDocsDir
                fromBundle = true
                for url in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                    ingestMarkdownFile(at: url)
                }
            }
        }

        // 2. Repository fallback (`docs/user-guide/*.md` + `docs/LINUX_VM_SETUP.md`)
        if parsedDocs.isEmpty {
            if let repoDocsRoot = Self.locateRepoDocsDirectory() {
                let userGuideDir = repoDocsRoot.appendingPathComponent("user-guide", isDirectory: true)
                if fm.fileExists(atPath: userGuideDir.path) {
                    chosenSourceDir = userGuideDir
                    if let children = try? fm.contentsOfDirectory(at: userGuideDir, includingPropertiesForKeys: nil) {
                        for url in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                            ingestMarkdownFile(at: url)
                        }
                    }
                }
                let linuxGuide = repoDocsRoot.appendingPathComponent("LINUX_VM_SETUP.md", isDirectory: false)
                if fm.fileExists(atPath: linuxGuide.path) {
                    ingestMarkdownFile(at: linuxGuide)
                }
            }
        }

        parsedDocs.sort {
            if $0.order != $1.order { return $0.order < $1.order }
            return $0.fileName.localizedCaseInsensitiveCompare($1.fileName) == .orderedAscending
        }

        documents = parsedDocs
        docsSourceDirectoryURL = chosenSourceDir
        loadedFromAppBundle = fromBundle
        if !parsedDocs.contains(where: { $0.id == selectedDocumentID }), let first = parsedDocs.first {
            selectedDocumentID = first.id
        }
    }

    func selectDocument(_ document: DocumentationDocument, sectionHeading: String? = nil) {
        selectedDocumentID = document.id
        targetSectionHeading = sectionHeading
    }

    func openGuide(fileName: String, sectionHeading: String? = nil, presentHub: Bool = true) {
        if let doc = documents.first(where: {
            $0.fileName.caseInsensitiveCompare(fileName) == .orderedSame
                || $0.id.caseInsensitiveCompare(fileName) == .orderedSame
        }) {
            selectedDocumentID = doc.id
            targetSectionHeading = sectionHeading
        }
        if presentHub {
            NotificationCenter.default.post(name: SpatialCommandNotifications.openDocumentationHub, object: nil)
        }
    }

    func openDocsFolderInFinder() {
        guard let dir = docsSourceDirectoryURL else { return }
        NSWorkspace.shared.open(dir)
    }

    nonisolated static func locateRepoDocsDirectory() -> URL? {
        let fm = FileManager.default
        var candidateRoots: [URL] = [
            URL(fileURLWithPath: fm.currentDirectoryPath, isDirectory: true),
            Bundle.main.bundleURL,
            URL(fileURLWithPath: #filePath, isDirectory: false).deletingLastPathComponent()
        ]
        if let execURL = Bundle.main.executableURL {
            candidateRoots.append(execURL.deletingLastPathComponent())
        }

        for seed in candidateRoots {
            var cursor = seed.standardizedFileURL
            for _ in 0..<8 {
                let candidateDocs = cursor.appendingPathComponent("docs", isDirectory: true)
                let candidateGuide = candidateDocs.appendingPathComponent("user-guide", isDirectory: true)
                if fm.fileExists(atPath: candidateGuide.path) {
                    return candidateDocs
                }
                let parent = cursor.deletingLastPathComponent()
                if parent.path == cursor.path { break }
                cursor = parent
            }
        }
        return nil
    }
}
