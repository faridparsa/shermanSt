import Darwin
import Foundation
import ShermanStCore

func runProjectWorkspaceStoreChecks() -> Int {
    var passed = 0
    let store = ProjectWorkspaceStore()

    let baseTemp = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
        .appendingPathComponent("shermanst-workspace-checks-\(UUID().uuidString.lowercased().prefix(12))", isDirectory: true)
    let workspaceRoot = baseTemp.appendingPathComponent("WorkspaceRoot", isDirectory: true)
    let outsideSecret = baseTemp.appendingPathComponent("outside-secret.txt", isDirectory: false)
    defer {
        try? FileManager.default.removeItem(at: baseTemp)
    }

    do {
        try FileManager.default.createDirectory(at: baseTemp, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try Data("TOP-SECRET-OUTSIDE-WORKSPACE".utf8).write(to: outsideSecret)

        // 1. Bootstrap creates 0700 root, projects/, Inbox, and workspace.json
        let (index, projects) = try store.bootstrapWorkspace(at: workspaceRoot)
        require(projects.count == 1 && projects[0].slug == "inbox", "bootstrap creates default inbox project")
        require(index.activeProjectID == projects[0].id, "bootstrap sets inbox as active project")

        var dirStat = stat()
        require(workspaceRoot.path.withCString { stat($0, &dirStat) } == 0, "workspace root stat succeeds")
        require((dirStat.st_mode & 0o777) == 0o700, "workspace root created with 0700 permissions")
        passed += 4

        // 2. Project slug generation & collision suffixes
        let p1 = try store.createProject(name: "My App!!", description: "First", in: workspaceRoot)
        let p2 = try store.createProject(name: "My App", description: "Second", in: workspaceRoot)
        require(p1.slug == "my-app", "slug sanitizes punctuation cleanly")
        require(p2.slug == "my-app-2", "slug collision produces -2 suffix")
        let allProjects = try store.listProjects(in: workspaceRoot)
        require(allProjects.count == 3, "listProjects returns inbox + 2 created projects")
        passed += 3

        // 3. Run creation & directory tree
        let run = try store.createRun(projectSlug: p1.slug, projectID: p1.id, title: "Smoke Run", mode: .virtualDisplay, in: workspaceRoot)
        require(run.folderName.contains("_"), "run folder uses timestamp_shortID naming")
        let runSubs = try store.listDirectory(rootURL: workspaceRoot, relativePath: "projects/\(p1.slug)/runs/\(run.folderName)")
        let subNames = Set(runSubs.map(\.name))
        require(subNames.contains("screenshots") && subNames.contains("artifacts") && subNames.contains("terminal") && subNames.contains("run.json") && subNames.contains("trace.json"),
                "createRun initializes screenshots, artifacts, terminal, run.json, and trace.json")
        passed += 2

        // 4. Relative path validation rejects .., leading /, \, and null bytes
        require(ProjectWorkspaceSecurity.validatedRelativeComponents(".") == [], "'.' resolves to root components")
        require(ProjectWorkspaceSecurity.validatedRelativeComponents("shared/input.txt") == ["shared", "input.txt"], "normal relative path parses")
        require(ProjectWorkspaceSecurity.validatedRelativeComponents("../outside-secret.txt") == nil, "rejects '..' traversal")
        require(ProjectWorkspaceSecurity.validatedRelativeComponents("/etc/passwd") == nil, "rejects leading slash")
        require(ProjectWorkspaceSecurity.validatedRelativeComponents("shared\\foo") == nil, "rejects backslash")
        require(ProjectWorkspaceSecurity.validatedRelativeComponents("shared/\0foo") == nil, "rejects null byte")
        passed += 6

        // 5. Symlink escape blocked via O_NOFOLLOW on list/read/write/trash
        let sharedDir = workspaceRoot.appendingPathComponent("projects/\(p1.slug)/shared", isDirectory: true)
        let symlinkFile = sharedDir.appendingPathComponent("escape-link.txt")
        let symlinkDir = sharedDir.appendingPathComponent("escape-dir")
        try FileManager.default.createSymbolicLink(atPath: symlinkFile.path, withDestinationPath: outsideSecret.path)
        try FileManager.default.createSymbolicLink(atPath: symlinkDir.path, withDestinationPath: baseTemp.path)

        var readBlocked = false
        do { _ = try store.readFile(rootURL: workspaceRoot, relativePath: "projects/\(p1.slug)/shared/escape-link.txt") } catch { readBlocked = true }
        require(readBlocked, "O_NOFOLLOW blocks symlink file read")

        var writeBlocked = false
        do { try store.writeFileAtomic(rootURL: workspaceRoot, relativePath: "projects/\(p1.slug)/shared/escape-link.txt", data: Data("x".utf8)) } catch { writeBlocked = true }
        require(writeBlocked, "AT_SYMLINK_NOFOLLOW / O_NOFOLLOW blocks overwriting symlink")

        var dirTraversalBlocked = false
        do { _ = try store.listDirectory(rootURL: workspaceRoot, relativePath: "projects/\(p1.slug)/shared/escape-dir") } catch { dirTraversalBlocked = true }
        require(dirTraversalBlocked, "O_NOFOLLOW blocks listing through symlinked directory")
        passed += 3

        // 6. Atomic write + read + recoverable moveToTrash (never permanent delete)
        let notePath = "projects/\(p1.slug)/shared/notes.txt"
        try store.writeFileAtomic(rootURL: workspaceRoot, relativePath: notePath, data: Data("hello workspace".utf8))
        let loadedNote = try store.readFile(rootURL: workspaceRoot, relativePath: notePath)
        require(String(data: loadedNote, encoding: .utf8) == "hello workspace", "atomic write + pinned read round-trips UTF-8 data")

        try store.moveToTrash(rootURL: workspaceRoot, relativePath: notePath)
        var afterTrashMissing = false
        do { _ = try store.readFile(rootURL: workspaceRoot, relativePath: notePath) } catch { afterTrashMissing = true }
        require(afterTrashMissing, "moveToTrash removes file from shared/ cleanly")
        passed += 2

        // 7. Trace sanitization redacts gui.type plaintext & secret keys on trace.json write
        let sensitiveStep = SanitizedTraceStep(
            id: UUID().uuidString.lowercased(),
            timestamp: Date(),
            operation: "gui.type",
            targetSummary: "Frontmost App",
            transport: "local_stdio",
            mode: .virtualDisplay,
            status: "succeeded",
            durationMs: 12.4,
            sanitizedArguments: "{\"text\": \"super-secret-password-123\", \"api_key\": \"sk-live-999\"}",
            responseSummary: "Typed safely"
        )
        let trace = ProjectTraceRecord(runID: run.id, projectID: p1.id, steps: [sensitiveStep])
        try store.writeTrace(trace, projectSlug: p1.slug, runFolderName: run.folderName, in: workspaceRoot)
        let rawTraceData = try store.readFile(rootURL: workspaceRoot, relativePath: "projects/\(p1.slug)/runs/\(run.folderName)/trace.json")
        let rawTraceString = String(data: rawTraceData, encoding: .utf8) ?? ""
        require(!rawTraceString.contains("super-secret-password-123"), "trace.json never stores gui.type plaintext")
        require(!rawTraceString.contains("sk-live-999"), "trace.json never stores secret field values")
        require(rawTraceString.contains("<redacted 25 chars>"), "trace.json stores redacted char count for gui.type")
        passed += 3

        // 8. Project duplication, renameEntry, duplicateEntry & O_NOFOLLOW rename protection
        let srcShared = "projects/\(p1.slug)/shared/spec.md"
        try store.writeFileAtomic(rootURL: workspaceRoot, relativePath: srcShared, data: Data("# Spec v1".utf8))

        let pCopy = try store.duplicateProject(sourceSlug: p1.slug, in: workspaceRoot)
        require(pCopy.slug != p1.slug && pCopy.name.contains("Copy"), "duplicateProject allocates distinct slug & Copy title")
        let copiedSharedData = try store.readFile(rootURL: workspaceRoot, relativePath: "projects/\(pCopy.slug)/shared/spec.md")
        require(String(data: copiedSharedData, encoding: .utf8) == "# Spec v1", "duplicateProject preserves shared files")

        let renamedRel = try store.renameEntry(rootURL: workspaceRoot, relativePath: srcShared, newName: "spec-v2.md")
        require(renamedRel == "projects/\(p1.slug)/shared/spec-v2.md", "renameEntry performs atomic renameat in pinned dir")

        var symlinkRenameBlocked = false
        do { _ = try store.renameEntry(rootURL: workspaceRoot, relativePath: "projects/\(p1.slug)/shared/escape-link.txt", newName: "hijacked.txt") } catch { symlinkRenameBlocked = true }
        require(symlinkRenameBlocked, "renameEntry rejects symlinks via AT_SYMLINK_NOFOLLOW")

        let dup1 = try store.duplicateEntry(rootURL: workspaceRoot, relativePath: renamedRel)
        let dup2 = try store.duplicateEntry(rootURL: workspaceRoot, relativePath: renamedRel)
        require(dup1.hasSuffix("spec-v2-copy.md") && dup2.hasSuffix("spec-v2-copy-2.md"), "duplicateEntry increments copy suffix cleanly")
        passed += 5

        // 9. ShermanRun backward-compatible JSON decoding (legacy run.json without extended fields)
        let legacyRunJSON = """
        {
          "id": "run-legacy-1",
          "folderName": "2026-12-12_10-00-00_abcd12",
          "projectID": "\(p1.id)",
          "title": "Legacy Run",
          "mode": "virtual_display",
          "startedAt": 1800000000,
          "stepCount": 4,
          "artifactCount": 2,
          "status": "completed"
        }
        """
        let decoder = JSONDecoder()
        let decodedLegacy = try decoder.decode(ShermanRun.self, from: Data(legacyRunJSON.utf8))
        require(
            decodedLegacy.id == "run-legacy-1" &&
            decodedLegacy.prompt == nil &&
            decodedLegacy.goalSummary == nil &&
            decodedLegacy.resultSummary == nil &&
            decodedLegacy.outcome == nil &&
            decodedLegacy.resultHighlights == nil,
            "legacy run.json without prompt/result fields decodes cleanly"
        )

        var enriched = decodedLegacy
        enriched.prompt = "Audit homepage accessibility"
        enriched.goalSummary = "Capture screenshots and contrast notes"
        enriched.resultSummary = "Completed audit with 2 recommendations"
        enriched.outcome = .succeeded
        enriched.resultHighlights = ["Header OK", "Contrast fixed"]
        let encodedEnriched = try JSONEncoder().encode(enriched)
        let decodedEnriched = try decoder.decode(ShermanRun.self, from: encodedEnriched)
        require(decodedEnriched == enriched, "enriched ShermanRun round-trips cleanly")
        passed += 2

        // 10. ShermanProject backward-compatible decoding & per-project pinnedVMID persistence
        let legacyProjectJSON = """
        {
          "id": "proj-legacy-1",
          "slug": "legacy-app",
          "name": "Legacy App",
          "description": "Pre-project",
          "createdAt": 1800000000,
          "updatedAt": 1800000000
        }
        """
        let decodedLegacyProj = try decoder.decode(ShermanProject.self, from: Data(legacyProjectJSON.utf8))
        require(decodedLegacyProj.pinnedVMID == nil, "legacy project.json without pinnedVMID decodes as nil")

        let pinned = try store.updateProjectPinnedVM(slug: p1.slug, pinnedVMID: "vm-debian-12", in: workspaceRoot)
        require(pinned.pinnedVMID == "vm-debian-12", "updateProjectPinnedVM sets pinnedVMID atomically")
        let reloadedPinned = try store.listProjects(in: workspaceRoot).first(where: { $0.slug == p1.slug })
        require(reloadedPinned?.pinnedVMID == "vm-debian-12", "pinnedVMID persists in project.json across reload")

        let cleared = try store.updateProjectPinnedVM(slug: p1.slug, pinnedVMID: "   ", in: workspaceRoot)
        require(cleared.pinnedVMID == nil, "blank pinnedVMID clears pin cleanly")
        passed += 4

        // 11. A4 & A9: Unified 64 MiB limit and stale .shermanst-tmp-* cleanup
        require(ProjectWorkspaceSecurity.maximumFileBytes == 64 * 1_048_576, "maximumFileBytes is 64 MiB")
        require(ProjectWorkspaceSecurity.maximumBridgeTransferBytes == ProjectWorkspaceSecurity.maximumFileBytes, "maximumBridgeTransferBytes shares 64 MiB limit")
        let staleTmp = sharedDir.appendingPathComponent(".shermanst-tmp-stale-file")
        let activeFile = sharedDir.appendingPathComponent("notes-cleanup-keep.txt")
        try Data("stale".utf8).write(to: staleTmp)
        try Data("keep".utf8).write(to: activeFile)
        let staleDate = Date().addingTimeInterval(-7200)
        try FileManager.default.setAttributes([.modificationDate: staleDate], ofItemAtPath: staleTmp.path)
        store.cleanupStaleTemporaryFiles(in: workspaceRoot, olderThanSeconds: 3600)
        require(!FileManager.default.fileExists(atPath: staleTmp.path), "cleanupStaleTemporaryFiles removes aged .shermanst-tmp-* files")
        require(FileManager.default.fileExists(atPath: activeFile.path), "cleanupStaleTemporaryFiles preserves real project files")
        passed += 4

        // 12. P0: Scoped/non-UI createProject & createRun with updateGlobalIndex: false must never hijack workspace.json
        let baselineIndex = try store.loadWorkspaceIndex(in: workspaceRoot)
        let projectC = try store.createProject(name: "Project C Isolated", in: workspaceRoot, updateGlobalIndex: false)
        let indexAfterCreateProj = try store.loadWorkspaceIndex(in: workspaceRoot)
        require(indexAfterCreateProj.activeProjectID == baselineIndex.activeProjectID, "createProject(updateGlobalIndex: false) must preserve workspace.json activeProjectID")
        require(indexAfterCreateProj.activeRunID == baselineIndex.activeRunID, "createProject(updateGlobalIndex: false) must preserve workspace.json activeRunID")
        _ = try store.createRun(
            projectSlug: projectC.slug,
            projectID: projectC.id,
            title: "Scoped Run C",
            mode: .hostMac,
            in: workspaceRoot,
            updateGlobalIndex: false
        )
        let indexAfterCreateRun = try store.loadWorkspaceIndex(in: workspaceRoot)
        require(indexAfterCreateRun.activeProjectID == baselineIndex.activeProjectID, "createRun(updateGlobalIndex: false) must preserve workspace.json activeProjectID")
        require(indexAfterCreateRun.activeRunID == baselineIndex.activeRunID, "createRun(updateGlobalIndex: false) must preserve workspace.json activeRunID")
        passed += 4
    } catch {
        fatalError("ProjectWorkspaceStoreChecks failed unexpectedly: \(error)")
    }

    return passed
}
