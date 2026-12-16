import Darwin
import Foundation
import ShermanStCore

#if DEBUG
/// Synthetic temporary-directory checks for the descriptor-only read boundary.
/// The fixture is created and removed under the system temporary directory.
func runReadOnlyDescriptorResolverChecks() -> String {
    let fileManager = FileManager.default
    var canonicalTemporaryDirectory = [CChar](repeating: 0, count: Int(PATH_MAX))
    guard realpath(fileManager.temporaryDirectory.path, &canonicalTemporaryDirectory) != nil else {
        return "FAIL: could not canonicalize the synthetic temporary directory"
    }
    let canonicalPathBytes = canonicalTemporaryDirectory.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
    let canonicalPath = String(decoding: canonicalPathBytes, as: UTF8.self)
    let temporaryRoot = URL(fileURLWithPath: canonicalPath, isDirectory: true)
        .appendingPathComponent("ShermanSt-Resolver-\(UUID().uuidString)", isDirectory: true)
    let nestedDirectory = temporaryRoot.appendingPathComponent("nested", isDirectory: true)
    let sampleFile = temporaryRoot.appendingPathComponent("sample.txt")
    let nestedFile = nestedDirectory.appendingPathComponent("nested.txt")
    let directoryLink = temporaryRoot.appendingPathComponent("directory-link")
    let fileLink = temporaryRoot.appendingPathComponent("file-link")
    let fifo = temporaryRoot.appendingPathComponent("fifo")
    let rootLink = temporaryRoot.deletingLastPathComponent()
        .appendingPathComponent("ShermanSt-Resolver-Link-\(UUID().uuidString)")
    let relocatedRoot = temporaryRoot.deletingLastPathComponent()
        .appendingPathComponent("ShermanSt-Resolver-Relocated-\(UUID().uuidString)", isDirectory: true)
    let decoyRoot = temporaryRoot.deletingLastPathComponent()
        .appendingPathComponent("ShermanSt-Resolver-Decoy-\(UUID().uuidString)", isDirectory: true)
    let escapeRoot = temporaryRoot.deletingLastPathComponent()
        .appendingPathComponent("ShermanSt-Resolver-Escape-\(UUID().uuidString)", isDirectory: true)
    let escapeFile = escapeRoot.appendingPathComponent("escape.txt")
    let outsideDirectoryLink = temporaryRoot.appendingPathComponent("outside-directory-link")
    let outsideFileLink = temporaryRoot.appendingPathComponent("outside-file-link")

    var passed = 0
    var failures: [String] = []
    func check(_ condition: Bool, _ name: String) {
        if condition { passed += 1 } else { failures.append(name) }
    }

    do {
        try fileManager.createDirectory(at: nestedDirectory, withIntermediateDirectories: true)
        defer {
            try? fileManager.removeItem(at: temporaryRoot)
            try? fileManager.removeItem(at: relocatedRoot)
            try? fileManager.removeItem(at: decoyRoot)
            try? fileManager.removeItem(at: escapeRoot)
            try? fileManager.removeItem(at: rootLink)
        }
        guard fileManager.createFile(atPath: sampleFile.path, contents: Data("synthetic".utf8)),
              fileManager.createFile(atPath: nestedFile.path, contents: Data("nested".utf8)) else {
            return "FAIL: could not create synthetic resolver fixture files"
        }
        guard fifo.path.withCString({ mkfifo($0, 0o600) }) == 0 else {
            throw ReadOnlyDescriptorResolverError.invalidMetadata
        }
        try fileManager.createSymbolicLink(at: directoryLink, withDestinationURL: nestedDirectory)
        try fileManager.createSymbolicLink(at: fileLink, withDestinationURL: sampleFile)
        try fileManager.createDirectory(at: escapeRoot, withIntermediateDirectories: false)
        guard fileManager.createFile(atPath: escapeFile.path, contents: Data("outside-root".utf8)) else {
            throw ReadOnlyDescriptorResolverError.invalidMetadata
        }
        try fileManager.createSymbolicLink(at: outsideDirectoryLink, withDestinationURL: escapeRoot)
        try fileManager.createSymbolicLink(at: outsideFileLink, withDestinationURL: escapeFile)
        try fileManager.createSymbolicLink(at: rootLink, withDestinationURL: temporaryRoot)

        do {
            _ = try ReadOnlyDescriptorRoot.openRoot(at: "")
            check(false, "empty root path rejected")
        } catch {
            check(error as? ReadOnlyDescriptorResolverError == .invalidRootPath, "empty root path rejected")
        }

        do {
            _ = try ReadOnlyDescriptorRoot.openRoot(at: "relative/root")
            check(false, "relative root path rejected")
        } catch {
            check(error as? ReadOnlyDescriptorResolverError == .invalidRootPath, "relative root path rejected")
        }

        do {
            _ = try ReadOnlyDescriptorRoot.openRoot(at: "/tmp/\u{0000}invalid")
            check(false, "NUL-containing root path rejected")
        } catch {
            check(error as? ReadOnlyDescriptorResolverError == .invalidRootPath, "NUL-containing root path rejected")
        }

        do {
            _ = try ReadOnlyDescriptorRoot.openRoot(at: temporaryRoot.deletingLastPathComponent().path + "/./" + temporaryRoot.lastPathComponent)
            check(false, "dot-component root path rejected")
        } catch {
            check(error as? ReadOnlyDescriptorResolverError == .invalidRootPath, "dot-component root path rejected")
        }

        do {
            _ = try ReadOnlyDescriptorRoot.openRoot(at: "/")
            check(false, "filesystem root is not accepted as an allowed root")
        } catch {
            check(error as? ReadOnlyDescriptorResolverError == .invalidRootPath, "filesystem root is not accepted as an allowed root")
        }

        do {
            _ = try ReadOnlyDescriptorRoot.openRoot(at: temporaryRoot.path + "/../" + temporaryRoot.lastPathComponent)
            check(false, "dot-dot root path rejected")
        } catch {
            check(error as? ReadOnlyDescriptorResolverError == .invalidRootPath, "dot-dot root path rejected")
        }

        let root = try ReadOnlyDescriptorRoot.openRoot(at: temporaryRoot.path)
        check(root.metadata.kind == .directory, "root opened as directory")

        let validatedHome = try HomeRootResolver(homeDirectoryURL: temporaryRoot).resolve()
        check(validatedHome.identity == root.metadata.identity &&
              validatedHome.key == .home(identity: root.metadata.identity),
              "home root key is derived from the opened descriptor identity")
        check(validatedHome.descriptorRoot.isOwnedByCurrentUser(),
              "home root descriptor is verified as owned by the current user")
        let terminalHomePath = try validatedHome.descriptorRoot.terminalCanonicalPath()
        check(terminalHomePath == temporaryRoot.path,
              "F_GETPATH returns the verified canonical path for the pinned home descriptor")
        let homeTerminalContext = try TerminalDirectoryContext(homeRoot: validatedHome)
        check(homeTerminalContext.homeDirectoryPath == temporaryRoot.path &&
              homeTerminalContext.workingDirectoryPath == temporaryRoot.path,
              "default Terminal HOME and working directory are both derived from retained descriptors")
        let nestedTerminalContext = try TerminalDirectoryContext(
            homeRoot: validatedHome,
            workingDirectoryComponents: ["nested"]
        )
        check(nestedTerminalContext.workingDirectoryPath == nestedDirectory.path,
              "Terminal working directory resolves beneath HOME through the validated root descriptor")
        let terminalTemporaryDirectory = try TerminalTemporaryDirectory()
        defer { _ = terminalTemporaryDirectory.cleanupBeforeSpawn() }
        check(try terminalTemporaryDirectory.validatedPath() == terminalTemporaryDirectory.path,
              "Terminal TMPDIR path is revalidated against retained parent and child descriptors")
        let terminalEnvironment = try nestedTerminalContext.childEnvironment(
            temporaryDirectory: terminalTemporaryDirectory,
            startupMode: .clean
        )
        check(terminalEnvironment.entries.contains("HOME=\(temporaryRoot.path)") &&
              terminalEnvironment.entries.contains("PWD=\(nestedDirectory.path)") &&
              terminalEnvironment.entries.contains("TMPDIR=\(terminalTemporaryDirectory.path)"),
              "Terminal child environment receives descriptor-derived HOME, PWD, and TMPDIR paths")
        let cleanSpawnPlan = try TerminalSpawnPlan(
            command: "pwd",
            directoryContext: nestedTerminalContext,
            temporaryDirectory: terminalTemporaryDirectory,
            startupMode: .clean
        )
        var planDirectoryInfo = stat()
        var namedDirectoryInfo = stat()
        let planDescriptorStatus = fstat(cleanSpawnPlan.workingDirectoryDescriptor, &planDirectoryInfo)
        let namedDirectoryStatus = nestedDirectory.path.withCString { lstat($0, &namedDirectoryInfo) }
        check(cleanSpawnPlan.executable == "/bin/zsh" &&
              cleanSpawnPlan.arguments == ["-f", "-c", "pwd"] &&
              cleanSpawnPlan.environment == terminalEnvironment.entries &&
              cleanSpawnPlan.startupMode == .clean &&
              planDescriptorStatus == 0 && namedDirectoryStatus == 0 &&
              planDirectoryInfo.st_dev == namedDirectoryInfo.st_dev &&
              planDirectoryInfo.st_ino == namedDirectoryInfo.st_ino,
              "clean spawn plan binds exact envp, command argv, startup marker, and pinned cwd descriptor")
        try cleanSpawnPlan.revalidateBeforeSpawn()
        let userStartupPlan = try TerminalSpawnPlan(
            command: "date",
            directoryContext: nestedTerminalContext,
            temporaryDirectory: terminalTemporaryDirectory,
            startupMode: .userZshEnvironment
        )
        check(userStartupPlan.arguments == ["-c", "date"] &&
              userStartupPlan.startupMode == .userZshEnvironment,
              "user-startup spawn plan retains the reduced-assurance startup mode")
        do {
            _ = try TerminalSpawnPlan(
                command: "",
                directoryContext: nestedTerminalContext,
                temporaryDirectory: terminalTemporaryDirectory,
                startupMode: .clean
            )
            check(false, "spawn plan rejects an empty command before process creation")
        } catch {
            check(true, "spawn plan rejects an empty command before process creation")
        }
        let relocatedNestedDirectory = temporaryRoot.appendingPathComponent("nested-relocated", isDirectory: true)
        try fileManager.moveItem(at: nestedDirectory, to: relocatedNestedDirectory)
        do {
            try cleanSpawnPlan.revalidateBeforeSpawn()
            check(false, "spawn plan rejects a working-directory rename after validation")
        } catch {
            check(true, "spawn plan rejects a working-directory rename after validation")
        }
        try fileManager.moveItem(at: relocatedNestedDirectory, to: nestedDirectory)
        do {
            try cleanSpawnPlan.revalidateBeforeSpawn()
            check(true, "spawn plan recovers when the original working-directory path is restored")
        } catch {
            check(false, "spawn plan recovers when the original working-directory path is restored")
        }
        let symlinkHome = try HomeRootResolver(homeDirectoryURL: rootLink).resolve()
        check(symlinkHome.identity == root.metadata.identity,
              "home root symlink is canonicalized before no-follow descriptor open")
        do {
            _ = try HomeRootResolver(homeDirectoryURL: URL(string: "https://invalid.example")!).resolve()
            check(false, "non-file home URL is rejected")
        } catch let error as HomeRootResolverError {
            check(error == .invalidHomeURL, "non-file home URL is rejected")
        }
        do {
            _ = try HomeRootResolver(homeDirectoryURL: sampleFile).resolve()
            check(false, "regular file cannot be admitted as home root")
        } catch {
            check(true, "regular file cannot be admitted as home root")
        }

        let file = try root.openObject(pathComponents: ["sample.txt"], expectedKind: .regularFile)
        check(file.metadata.kind == .regularFile && file.metadata.size == 9, "regular file opened and inspected by descriptor")
        check(file.metadata.identity.isValid, "opened file has stable inode identity")
        let rootIdentity = root.metadata.identity
        let fileIdentity = file.metadata.identity
        check(root.identityFingerprint == "\(rootIdentity.deviceNumber):\(rootIdentity.fileNumber):\(rootIdentity.creationTimeNanoseconds):\(root.metadata.filesystemDevice)", "mounted/home root exposes its exact descriptor identity fingerprint")
        check(file.fileDescriptor == file.descriptor && file.identityFingerprint == "\(fileIdentity.deviceNumber):\(fileIdentity.fileNumber):\(fileIdentity.creationTimeNanoseconds):\(file.metadata.filesystemDevice)", "opened read object exposes its retained protected-read descriptor identity")

        let nested = try root.openObject(pathComponents: ["nested"], expectedKind: .directory)
        check(nested.metadata.kind == .directory, "nested directory opened by descriptor")

        let nestedFileObject = try root.openObject(
            pathComponents: ["nested", "nested.txt"],
            expectedKind: .regularFile
        )
        check(nestedFileObject.metadata.size == 6, "multi-component relative path opened beneath root")

        do {
            _ = try root.openObject(pathComponents: ["file-link"])
            check(false, "final symlink rejected")
        } catch {
            check(true, "final symlink rejected")
        }

        do {
            _ = try root.openObject(pathComponents: ["outside-file-link"], expectedKind: .regularFile)
            check(false, "final symlink to an object outside the allowed root is rejected")
        } catch {
            check(true, "final symlink to an object outside the allowed root is rejected")
        }

        do {
            _ = try root.openObject(
                pathComponents: ["outside-directory-link", "escape.txt"],
                expectedKind: .regularFile
            )
            check(false, "intermediate symlink to a directory outside the allowed root is rejected")
        } catch {
            check(true, "intermediate symlink to a directory outside the allowed root is rejected")
        }

        do {
            _ = try root.openObject(pathComponents: ["fifo"])
            check(false, "FIFO rejected without blocking")
        } catch {
            check(error as? ReadOnlyDescriptorResolverError == .unsupportedObjectKind, "FIFO rejected without blocking")
        }

        do {
            _ = try root.openObject(pathComponents: ["directory-link", "nested.txt"])
            check(false, "intermediate symlink rejected")
        } catch {
            check(true, "intermediate symlink rejected")
        }

        // Replace a previously ordinary intermediate directory after the root
        // descriptor has been opened. Resolution must reject the substituted
        // symlink rather than follow it through the pinned root.
        let displacedDirectory = temporaryRoot.appendingPathComponent("displaced-nested", isDirectory: true)
        try fileManager.moveItem(at: nestedDirectory, to: displacedDirectory)
        try fileManager.createSymbolicLink(at: nestedDirectory, withDestinationURL: temporaryRoot)
        do {
            _ = try root.openObject(pathComponents: ["nested", "sample.txt"])
            check(false, "replaced intermediate directory symlink rejected")
        } catch {
            check(true, "replaced intermediate directory symlink rejected")
        }
        check(try nested.currentMetadata().identity == nested.metadata.identity,
              "opened intermediate descriptor remains pinned when its pathname is replaced by a symlink")
        let pinnedNestedChildMetadata: ReadOnlyObjectMetadata
        do {
            let childDescriptor = "nested.txt".withCString {
                Darwin.openat(
                    nested.descriptor,
                    $0,
                    O_EVTONLY | O_CLOEXEC | O_NOFOLLOW_ANY
                )
            }
            guard childDescriptor >= 0 else {
                throw ReadOnlyDescriptorResolverError.openObjectFailed(errno)
            }
            defer { Darwin.close(childDescriptor) }
            pinnedNestedChildMetadata = try ReadOnlyDescriptorRoot.readMetadata(from: childDescriptor)
        }
        check(pinnedNestedChildMetadata.identity == nestedFileObject.metadata.identity,
              "multi-step child lookup through the pinned directory descriptor stays on the original tree after symlink retargeting")

        // Replace the intermediate directory with a different ordinary
        // directory at the same relative name. Fresh resolution must identify
        // the replacement rather than treating the path as the old directory;
        // the previously opened directory descriptor remains pinned.
        try fileManager.removeItem(at: nestedDirectory)
        try fileManager.createDirectory(at: nestedDirectory, withIntermediateDirectories: false)
        let replacementNestedFile = nestedDirectory.appendingPathComponent("replacement.txt")
        guard fileManager.createFile(
            atPath: replacementNestedFile.path,
            contents: Data("replacement-dir".utf8)
        ) else {
            throw ReadOnlyDescriptorResolverError.invalidMetadata
        }
        let replacementNested = try root.openObject(
            pathComponents: ["nested"],
            expectedKind: .directory
        )
        let replacementNestedChild = try root.openObject(
            pathComponents: ["nested", "replacement.txt"],
            expectedKind: .regularFile
        )
        check(replacementNested.metadata.identity != nested.metadata.identity,
              "fresh resolution identifies a replacement intermediate directory")
        check(try nested.currentMetadata().identity == nested.metadata.identity,
              "previously opened intermediate directory descriptor remains pinned after path replacement")
        check(replacementNestedChild.metadata.size == 15,
              "fresh multi-component resolution stays beneath the replacement directory")

        do {
            _ = try root.openObject(pathComponents: ["..", "sample.txt"])
            check(false, "parent traversal rejected")
        } catch {
            check(error as? ReadOnlyDescriptorResolverError == .invalidPathComponents, "parent traversal rejected")
        }

        do {
            _ = try root.openObject(pathComponents: ["nested/sample.txt"])
            check(false, "slash-containing component rejected")
        } catch {
            check(error as? ReadOnlyDescriptorResolverError == .invalidPathComponents, "slash-containing component rejected")
        }

        do {
            _ = try root.openObject(pathComponents: ["/etc/passwd"])
            check(false, "absolute system path component rejected")
        } catch {
            check(error as? ReadOnlyDescriptorResolverError == .invalidPathComponents,
                  "absolute system path component rejected")
        }

        do {
            _ = try root.openObject(pathComponents: [""])
            check(false, "empty path component rejected")
        } catch {
            check(error as? ReadOnlyDescriptorResolverError == .invalidPathComponents, "empty path component rejected")
        }

        do {
            _ = try root.openObject(pathComponents: ["bad\u{0000}name"])
            check(false, "NUL-containing component rejected")
        } catch {
            check(error as? ReadOnlyDescriptorResolverError == .invalidPathComponents, "NUL-containing component rejected")
        }

        do {
            _ = try root.openObject(pathComponents: ["sample.txt"], expectedKind: .directory)
            check(false, "expected-directory mismatch rejected")
        } catch {
            check(true, "expected-directory mismatch rejected")
        }

        do {
            _ = try ReadOnlyDescriptorRoot.openRoot(at: rootLink.path)
            check(false, "symlink root rejected")
        } catch {
            check(true, "symlink root rejected")
        }

        // Rename the allowed root and replace its former pathname with a
        // symlink to a decoy tree. The already-open root descriptor must stay
        // pinned to the original directory object.
        try fileManager.createDirectory(at: decoyRoot, withIntermediateDirectories: false)
        let decoyFile = decoyRoot.appendingPathComponent("sample.txt")
        guard fileManager.createFile(atPath: decoyFile.path, contents: Data("decoy".utf8)) else {
            throw ReadOnlyDescriptorResolverError.invalidMetadata
        }
        try fileManager.moveItem(at: temporaryRoot, to: relocatedRoot)
        try fileManager.createSymbolicLink(at: temporaryRoot, withDestinationURL: decoyRoot)
        let pinnedFile = try root.openObject(pathComponents: ["sample.txt"], expectedKind: .regularFile)
        check(pinnedFile.metadata.identity == file.metadata.identity, "opened root descriptor remains pinned after root-path replacement")
        do {
            _ = try ReadOnlyDescriptorRoot.openRoot(at: temporaryRoot.path)
            check(false, "replacement root symlink is not admitted")
        } catch {
            check(true, "replacement root symlink is not admitted")
        }

        // Replace a final directory entry after its original object descriptor
        // has been opened. A newly inserted symlink must be rejected, and the
        // original descriptor must continue to identify the displaced object.
        let pinnedSamplePath = relocatedRoot.appendingPathComponent("sample.txt")
        let displacedSamplePath = relocatedRoot.appendingPathComponent("displaced-sample.txt")
        try fileManager.moveItem(at: pinnedSamplePath, to: displacedSamplePath)
        try fileManager.createSymbolicLink(at: pinnedSamplePath, withDestinationURL: decoyFile)
        do {
            _ = try root.openObject(pathComponents: ["sample.txt"], expectedKind: .regularFile)
            check(false, "final symlink inserted after root open is rejected")
        } catch {
            check(true, "final symlink inserted after root open is rejected")
        }
        let displacedDescriptorMetadata = try file.currentMetadata()
        check(displacedDescriptorMetadata.identity == file.metadata.identity,
              "opened file descriptor remains pinned to the original object after final-name replacement")
        try fileManager.removeItem(at: pinnedSamplePath)
        guard fileManager.createFile(atPath: pinnedSamplePath.path, contents: Data("replacement".utf8)) else {
            throw ReadOnlyDescriptorResolverError.invalidMetadata
        }
        let replacementObject = try root.openObject(pathComponents: ["sample.txt"], expectedKind: .regularFile)
        check(replacementObject.metadata.identity != file.metadata.identity && replacementObject.metadata.size == 11,
              "fresh resolution identifies the replacement object rather than reusing the displaced identity")
    } catch {
        failures.append("unexpected fixture error: \(error)")
    }

    if failures.isEmpty {
        return "PASS: \(passed) read-only descriptor resolver checks"
    }
    return "FAIL: \(passed) passed; failed: \(failures.joined(separator: ", "))"
}
#endif
