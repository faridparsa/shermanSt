import Darwin
import Foundation

#if DEBUG
func runProtectedReadDescriptorChecks() -> String {
    var passed = 0
    var failed: [String] = []
    func check(_ condition: Bool, _ label: String) {
        if condition { passed += 1 } else { failed.append(label) }
    }

    let base = FileManager.default.temporaryDirectory
        .appendingPathComponent("ShermanSt-ProtectedReadDescriptor-\(UUID().uuidString)", isDirectory: true)
    let nested = base.appendingPathComponent("nested", isDirectory: true)
    let file = base.appendingPathComponent("sample.txt")
    let nestedFile = nested.appendingPathComponent("nested.txt")
    let symlink = base.appendingPathComponent("sample-link")
    let fifo = base.appendingPathComponent("sample-fifo")
    let movedFile = base.appendingPathComponent("sample-moved.txt")

    do {
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        check(FileManager.default.createFile(atPath: file.path, contents: Data("synthetic".utf8)),
              "synthetic regular file is created")
        check(FileManager.default.createFile(atPath: nestedFile.path, contents: Data("nested".utf8)),
              "synthetic nested regular file is created")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: file)
        let fifoStatus = fifo.path.withCString {
            mkfifo($0, mode_t(S_IRUSR | S_IWUSR))
        }
        check(fifoStatus == 0, "synthetic FIFO is created for nonblocking rejection")
        defer { try? FileManager.default.removeItem(at: base) }

        var canonicalBuffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard realpath(base.path, &canonicalBuffer) != nil else {
            throw ReadOnlyDescriptorResolverError.invalidRootPath
        }
        let canonicalRootPath = String(decoding: canonicalBuffer.prefix { $0 != 0 }.map {
            UInt8(bitPattern: $0)
        }, as: UTF8.self)
        let root = try ReadOnlyDescriptorRoot.openRoot(at: canonicalRootPath)
        let opened = try root.openRegularFileForProtectedRead(pathComponents: ["sample.txt"])
        check(opened.metadata.kind == .regularFile, "only a regular file is returned")
        check(opened.metadata.size == 9, "opened metadata reports the synthetic file size")
        check(opened.rootIdentityFingerprint == root.identityFingerprint,
              "opened descriptor retains the exact root identity")
        check(opened.isOpenedUnder(root),
              "opened descriptor retains the exact root descriptor object")
        let separatelyOpenedRoot = try ReadOnlyDescriptorRoot.openRoot(at: canonicalRootPath)
        check(!opened.isOpenedUnder(separatelyOpenedRoot),
              "matching root identity fingerprints do not permit root-object substitution")

        let openFlags = fcntl(opened.descriptor, F_GETFL)
        check(openFlags >= 0 && (openFlags & O_ACCMODE) == O_RDONLY,
              "protected-read descriptor is opened read-only")
        check(openFlags >= 0 && (openFlags & O_NONBLOCK) != 0,
              "protected-read descriptor is nonblocking")
        let descriptorFlags = fcntl(opened.descriptor, F_GETFD)
        check(descriptorFlags >= 0 && (descriptorFlags & FD_CLOEXEC) != 0,
              "protected-read descriptor is close-on-exec")

        var bytes = [UInt8](repeating: 0, count: 9)
        let readCount = bytes.withUnsafeMutableBytes {
            pread(opened.descriptor, $0.baseAddress, $0.count, 0)
        }
        check(readCount == 9 && String(decoding: bytes, as: UTF8.self) == "synthetic",
              "the pinned descriptor can read only the synthetic fixture bytes")

        do {
            _ = try root.openRegularFileForProtectedRead(pathComponents: ["nested"])
            check(false, "directories are rejected by the regular-file resolver")
        } catch ReadOnlyDescriptorResolverError.expectedKindMismatch {
            check(true, "directories are rejected by the regular-file resolver")
        } catch {
            check(false, "directories are rejected by the regular-file resolver")
        }

        do {
            _ = try root.openRegularFileForProtectedRead(pathComponents: ["sample-link"])
            check(false, "symbolic links are rejected without following them")
        } catch ReadOnlyDescriptorResolverError.openObjectFailed {
            check(true, "symbolic links are rejected without following them")
        } catch {
            check(false, "symbolic links are rejected without following them")
        }

        do {
            _ = try root.openRegularFileForProtectedRead(pathComponents: ["sample-fifo"])
            check(false, "FIFOs are rejected after a nonblocking metadata open")
        } catch ReadOnlyDescriptorResolverError.unsupportedObjectKind {
            check(true, "FIFOs are rejected after a nonblocking metadata open")
        } catch {
            check(false, "FIFOs are rejected after a nonblocking metadata open")
        }

        do {
            _ = try root.openRegularFileForProtectedRead(pathComponents: ["..", "sample.txt"])
            check(false, "parent traversal components are rejected")
        } catch ReadOnlyDescriptorResolverError.invalidPathComponents {
            check(true, "parent traversal components are rejected")
        } catch {
            check(false, "parent traversal components are rejected")
        }

        do {
            _ = try root.openRegularFileForProtectedRead(pathComponents: ["/tmp", "sample.txt"])
            check(false, "absolute path components are rejected")
        } catch ReadOnlyDescriptorResolverError.invalidPathComponents {
            check(true, "absolute path components are rejected")
        } catch {
            check(false, "absolute path components are rejected")
        }

        let nestedOpened = try root.openRegularFileForProtectedRead(pathComponents: ["nested", "nested.txt"])
        check(nestedOpened.metadata.kind == .regularFile && nestedOpened.metadata.size == 6,
              "nested regular files are resolved beneath the retained root")

        try FileManager.default.moveItem(at: file, to: movedFile)
        check(FileManager.default.createFile(atPath: file.path, contents: Data("replacement".utf8)),
              "same-path replacement file is created")
        let replacement = try root.openRegularFileForProtectedRead(pathComponents: ["sample.txt"])
        check(replacement.identityFingerprint != opened.identityFingerprint,
              "same-path replacement receives a different opened-object identity")
        let pinnedMetadataAfterReplacement = try opened.currentMetadata()
        check(pinnedMetadataAfterReplacement.identity == opened.metadata.identity,
              "the original descriptor remains pinned to the original object after path replacement")
        check(opened.metadata.linkCount == 1,
              "opened metadata retains the original single-link identity")
    } catch {
        failed.append("synthetic protected-read descriptor fixture failed: \(error)")
    }

    if failed.isEmpty {
        return "PASS: \(passed) protected-read descriptor resolver checks"
    }
    return "FAIL: \(failed.count)/\(passed + failed.count) protected-read descriptor resolver checks\n" +
        failed.map { "- \($0)" }.joined(separator: "\n")
}
#endif
