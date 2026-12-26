import Darwin
import Foundation
import ShermanStCore

extension CanonicalToolDispatcher {

    struct ResolvedHostFSLocation {
        let rootURL: URL
        let store: ProjectWorkspaceStore
        let scopedRelativePath: String
        let components: [String]
        let canonicalRootID: String
        let isReadOnlyRoot: Bool
        let resolvedProjectSlug: String?
        let projectManager: ProjectWorkspaceManager?
    }

    enum HostFSResolution {
        case resolved(ResolvedHostFSLocation)
        case invalid(String)
    }

    // MARK: - Unified Descriptor-Pinned Host Root Resolution

    func resolveHostFSLocation(
        rootID: String,
        path: String,
        writeAccess: Bool,
        allowRootDot: Bool,
        operation: String,
        transport: ActivityTransport
    ) async -> HostFSResolution {
        if let blocked = await enforceScopedFileAccess(
            rootID: rootID,
            path: path,
            writeAccess: writeAccess,
            operation: operation,
            transport: transport
        ) {
            return .invalid(blocked)
        }

        if ScopedConnectionTargetProfile.isValidFolderRootID(rootID) {
            switch await resolveGrantedFolderTarget(
                rootID: rootID,
                path: path,
                writeAccess: writeAccess,
                allowRootDot: allowRootDot,
                operation: operation,
                transport: transport
            ) {
            case let .invalid(err):
                return .invalid(err)
            case let .resolved(target):
                return .resolved(ResolvedHostFSLocation(
                    rootURL: target.rootURL,
                    store: target.store,
                    scopedRelativePath: target.relativePath,
                    components: target.components,
                    canonicalRootID: rootID,
                    isReadOnlyRoot: !target.writeAccess,
                    resolvedProjectSlug: nil,
                    projectManager: nil
                ))
            }
        }

        if rootID == "project" || rootID == "workspace" {
            switch await resolveWorkspaceTarget(rootID: rootID, path: path, allowRootDot: allowRootDot) {
            case let .invalid(err):
                await record(transport: transport, operation: operation, target: "\(rootID):/\(path)", outcome: .blocked, detail: err)
                return .invalid(err)
            case let .resolved(target):
                return .resolved(ResolvedHostFSLocation(
                    rootURL: target.rootURL,
                    store: target.store,
                    scopedRelativePath: target.scopedRelativePath,
                    components: target.components,
                    canonicalRootID: rootID,
                    isReadOnlyRoot: false,
                    resolvedProjectSlug: target.resolvedProjectSlug,
                    projectManager: target.manager
                ))
            }
        }

        guard CanonicalLocalOperationPlanResolver.isSupportedRootIdentifier(rootID),
              let components = CanonicalLocalOperationPlanResolver.pathComponents(path) else {
            return .invalid("Invalid root_id '\(rootID)' or relative path '\(path)'.")
        }
        if !allowRootDot && components.isEmpty {
            return .invalid("A relative file path within '\(rootID)' is required.")
        }

        guard let mountedVolumeService,
              let opRoot = await mountedVolumeService.prepareOperationRoot(identifier: rootID),
              let token = await mountedVolumeService.commitToken(for: opRoot),
              let openedDir = try? opRoot.descriptorRoot.openRootDirectory(),
              let canonicalRootURL = Self.canonicalDirectoryURL(fromFD: openedDir.descriptor) else {
            return .invalid("Requested root '\(rootID)' is unavailable.")
        }

        let scope = ScopedDispatchContext.current
        if let profile = scope?.profile, let matchedPattern = profile.isPathDenied(
            components.reduce(canonicalRootURL) { $0.appendingPathComponent($1, isDirectory: false) }.path
        ) {
            let msg = "Access denied: path '\(path)' matches denied pattern '\(matchedPattern)'."
            await record(transport: transport, operation: operation, target: "\(rootID):/\(path)", outcome: .blocked, detail: msg)
            return .invalid(msg)
        }

        return .resolved(ResolvedHostFSLocation(
            rootURL: canonicalRootURL,
            store: ProjectWorkspaceStore(),
            scopedRelativePath: components.isEmpty ? "." : components.joined(separator: "/"),
            components: components,
            canonicalRootID: token.id,
            isReadOnlyRoot: false,
            resolvedProjectSlug: nil,
            projectManager: nil
        ))
    }

    private static func canonicalDirectoryURL(fromFD fd: Int32) -> URL? {
        var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard Darwin.fcntl(fd, F_GETPATH, &buf) == 0 else { return nil }
        let path = String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        guard !path.isEmpty else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    // MARK: - Chunked & Binary file.read / file.write

    func handleFileReadWave2(
        operationID: String,
        arguments: [String: Any],
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        // Keep exact legacy response format when Wave 2 chunk/encoding/line options are omitted.
        if arguments["encoding"] == nil
            && arguments["offset"] == nil
            && arguments["length"] == nil
            && arguments["start_line"] == nil
            && arguments["line_count"] == nil {
            return await handleFileRead(operationID: operationID, arguments: arguments, transport: transport)
        }

        guard let rootID = boundedString(arguments["root_id"], max: 255),
              let path = boundedString(arguments["path"], max: 4_096) else {
            return .error("Invalid file.read arguments.")
        }
        let encodingRaw = (arguments["encoding"] as? String) ?? "utf8"
        guard let encoding = FileReadEncoding(rawValue: encodingRaw) else {
            return .error("Invalid file.read encoding (expected 'utf8' or 'base64').")
        }
        let startLine = integerArgument(arguments["start_line"], min: 1, max: 10_000_000)
        let lineCount = integerArgument(arguments["line_count"], min: 1, max: 5_000)
        let offset = (arguments["offset"] as? NSNumber)?.int64Value ?? 0
        let length = integerArgument(arguments["length"], min: 1, max: Wave2FileConstants.maxChunkReadBytes) ?? Wave2FileConstants.defaultChunkReadBytes
        guard offset >= 0 else { return .error("Invalid offset for file.read.") }

        let routing = await evaluateRouting(for: .fileRead)
        if rootID != "project", (routing == .dispatchToRemoteSSH || routing == .dispatchToGuestVM) {
            if case let .failClosed(reason) = routing { return .error(reason) }
            if let blocked = await enforceScopedFileAccess(rootID: rootID, path: path, writeAccess: false, operation: "file.read", transport: transport) {
                return .error(blocked)
            }
            guard let normalized = validatedTargetRelativePath(path, allowDot: false) else {
                return .error("Invalid relative file path '\(path)' for target root.")
            }
            let isSSH = (routing == .dispatchToRemoteSSH)
            let targetLabel = isSSH ? "remote-ssh" : "agent-vm"
            do {
                let response = try await dispatchTargetRPC(
                    method: "file.read",
                    arguments: [
                        "path": .string(normalized),
                        "offset": .int(Int(clamping: offset)),
                        "length": .int(length)
                    ],
                    isRemoteSSH: isSSH,
                    operationID: operationID,
                    timeoutSeconds: 25
                )
                guard response.ok else {
                    let err = response.errorMessage ?? "Target chunked file.read failed."
                    await record(transport: transport, operation: "file.read", target: "\(targetLabel):/\(normalized)", outcome: .failed, detail: err)
                    return .error(err)
                }
                let base64 = response.metadata?["content_base64"]?.stringValue ?? response.text ?? ""
                guard let data = Data(base64Encoded: base64) else {
                    return .error("Target file.read returned invalid base64 payload.")
                }
                let comps = normalized.split(separator: "/").map(String.init)
                let authRes = await authorizeSensitiveReadIfNeeded(
                    data: data,
                    components: comps,
                    canonicalRootID: targetLabel,
                    rootID: targetLabel,
                    path: normalized,
                    operationID: operationID,
                    transport: transport
                )
                if let denial = authRes.error { return .error(denial) }

                let contentString: String
                if encoding == .base64 {
                    contentString = data.base64EncodedString()
                } else if let utf8 = String(data: data, encoding: .utf8) {
                    contentString = utf8
                } else {
                    contentString = data.base64EncodedString()
                }
                let totalSize = response.metadata?["total_size"]?.intValue ?? data.count
                let eof = response.metadata?["eof"]?.boolValue ?? true
                let payload: [String: Any] = [
                    "status": "ok",
                    "root_id": rootID,
                    "path": normalized,
                    "encoding": (encoding == .base64 || String(data: data, encoding: .utf8) == nil) ? "base64" : "utf8",
                    "content": contentString,
                    "total_size": totalSize,
                    "offset": offset,
                    "bytes_read": data.count,
                    "eof": eof
                ]
                let jsonData = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .prettyPrinted])) ?? Data()
                await record(transport: transport, operation: "file.read", target: "\(targetLabel):/\(normalized)", outcome: .succeeded, detail: "Read \(data.count) bytes (offset=\(offset), eof=\(eof)).")
                return .ok(String(data: jsonData, encoding: .utf8) ?? "{}")
            } catch {
                return .error(error.localizedDescription)
            }
        }
        if rootID != "project", case let .failClosed(reason) = routing {
            return .error(reason)
        }

        let loc: ResolvedHostFSLocation
        switch await resolveHostFSLocation(rootID: rootID, path: path, writeAccess: false, allowRootDot: false, operation: "file.read", transport: transport) {
        case let .invalid(err): return .error(err)
        case let .resolved(res): loc = res
        }

        do {
            // Classify the entire pinned file before slicing so chunked reads cannot bypass PEM/key/env detection.
            let fullForClassification = try loc.store.readAllBytesForClassification(
                rootURL: loc.rootURL,
                relativePath: loc.scopedRelativePath
            )
            let authRes = await authorizeSensitiveReadIfNeeded(
                data: fullForClassification,
                components: loc.components,
                canonicalRootID: loc.canonicalRootID,
                rootID: rootID,
                path: path,
                operationID: operationID,
                transport: transport
            )
            if let denial = authRes.error { return .error(denial) }

            let chunk = try loc.store.readFileChunk(
                rootURL: loc.rootURL,
                relativePath: loc.scopedRelativePath,
                offset: offset,
                length: length
            )

            var payload: [String: Any]
            if let startLine {
                guard let fullText = String(data: fullForClassification, encoding: .utf8) else {
                    return .error("Line slicing requires a UTF-8 text file.")
                }
                let lines = fullText.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
                let startIdx = startLine - 1
                let count = lineCount ?? 200
                let endIdx = min(lines.count, startIdx + count)
                let sliceLines = (startIdx < lines.count) ? Array(lines[startIdx..<endIdx]) : []
                let eof = endIdx >= lines.count
                payload = [
                    "status": "ok",
                    "root_id": rootID,
                    "path": path,
                    "encoding": "utf8",
                    "content": sliceLines.joined(separator: "\n"),
                    "total_size": fullForClassification.count,
                    "start_line": startLine,
                    "line_count": sliceLines.count,
                    "total_lines": lines.count,
                    "eof": eof
                ]
            } else {
                let encodedText: String
                let usedEncoding: String
                if encoding == .base64 {
                    encodedText = chunk.data.base64EncodedString()
                    usedEncoding = "base64"
                } else if let utf8 = String(data: chunk.data, encoding: .utf8) {
                    encodedText = utf8
                    usedEncoding = "utf8"
                } else {
                    encodedText = chunk.data.base64EncodedString()
                    usedEncoding = "base64"
                }
                payload = [
                    "status": "ok",
                    "root_id": rootID,
                    "path": path,
                    "encoding": usedEncoding,
                    "content": encodedText,
                    "total_size": chunk.totalSize,
                    "offset": chunk.offset,
                    "bytes_read": chunk.data.count,
                    "eof": chunk.eof
                ]
                if !chunk.eof {
                    payload["next_offset"] = chunk.offset + UInt64(chunk.data.count)
                }
            }
            if let slug = loc.resolvedProjectSlug { payload["project_slug"] = slug }
            let jsonData = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .prettyPrinted])) ?? Data()
            await record(transport: transport, operation: "file.read", target: "\(rootID):/\(path)", outcome: .succeeded, detail: "Read \(chunk.data.count) bytes (offset=\(chunk.offset), eof=\(chunk.eof)).")
            return .ok(String(data: jsonData, encoding: .utf8) ?? "{}")
        } catch let fsError as ProjectWorkspaceFSError {
            let codePrefix: String
            switch fsError {
            case let .openObjectFailed(errCode) where errCode == ENOENT:
                codePrefix = "NOT_FOUND"
            case let .openObjectFailed(errCode) where errCode == EACCES || errCode == EPERM:
                codePrefix = "PERMISSION_DENIED"
            default:
                codePrefix = "READ_FAILED"
            }
            await record(transport: transport, operation: "file.read", target: "\(rootID):/\(path)", outcome: .failed, detail: "\(codePrefix): \(fsError)")
            return .error("\(codePrefix): Unable to read '\(path)' safely in '\(rootID)': \(fsError)")
        } catch {
            await record(transport: transport, operation: "file.read", target: "\(rootID):/\(path)", outcome: .failed, detail: "Descriptor-pinned chunked read failed: \(error)")
            return .error("Unable to read '\(path)' safely in '\(rootID)': \(error)")
        }
    }

    func handleFileWriteWave2(
        operationID: String,
        arguments: [String: Any],
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        if arguments["encoding"] == nil && arguments["mode"] == nil {
            if let content = arguments["content"] as? String, content.utf8.count <= 1_048_576 {
                return await handleFileWrite(operationID: operationID, arguments: arguments, transport: transport)
            }
        }

        guard let rootID = boundedString(arguments["root_id"], max: 255),
              let path = boundedString(arguments["path"], max: 4_096),
              let content = arguments["content"] as? String else {
            return .error("Invalid file.write arguments.")
        }
        let encodingRaw = (arguments["encoding"] as? String) ?? "utf8"
        let modeRaw = (arguments["mode"] as? String) ?? "overwrite"
        guard let encoding = FileReadEncoding(rawValue: encodingRaw),
              let mode = FileWriteMode(rawValue: modeRaw) else {
            return .error("Invalid file.write encoding or mode.")
        }
        let bytes: Data
        if encoding == .base64 {
            guard let decoded = Data(base64Encoded: content), decoded.count <= Wave2FileConstants.maxSingleWriteBytes else {
                return .error("Invalid base64 payload or decoded size exceeds 4 MiB limit.")
            }
            bytes = decoded
        } else {
            guard !content.contains("\0"), content.utf8.count <= Wave2FileConstants.maxSingleWriteBytes else {
                return .error("UTF-8 content exceeds 4 MiB limit or contains NUL bytes.")
            }
            bytes = Data(content.utf8)
        }

        let routing = await evaluateRouting(for: .fileWrite)
        if rootID != "project", (routing == .dispatchToRemoteSSH || routing == .dispatchToGuestVM) {
            if case let .failClosed(reason) = routing { return .error(reason) }
            if let blocked = await enforceScopedFileAccess(rootID: rootID, path: path, writeAccess: true, operation: "file.write", transport: transport) {
                return .error(blocked)
            }
            guard let normalized = validatedTargetRelativePath(path, allowDot: false) else {
                return .error("Invalid relative file path '\(path)' for target root.")
            }
            let isSSH = (routing == .dispatchToRemoteSSH)
            let targetLabel = isSSH ? "remote-ssh" : "agent-vm"
            do {
                let response = try await dispatchTargetRPC(
                    method: "file.write",
                    arguments: [
                        "path": .string(normalized),
                        "content_base64": .string(bytes.base64EncodedString()),
                        "encoding": .string("base64"),
                        "mode": .string(mode.rawValue)
                    ],
                    isRemoteSSH: isSSH,
                    operationID: operationID,
                    timeoutSeconds: 30
                )
                guard response.ok else {
                    let err = response.errorMessage ?? "Target file.write failed."
                    await record(transport: transport, operation: "file.write", target: "\(targetLabel):/\(normalized)", outcome: .failed, detail: err)
                    return .error(err)
                }
                let sha = response.metadata?["sha256"]?.stringValue ?? FileEditEngine.sha256Hex(bytes)
                let totalSize = response.metadata?["total_size"]?.intValue ?? bytes.count
                let payload: [String: Any] = [
                    "status": "ok",
                    "root_id": rootID,
                    "path": normalized,
                    "bytes_written": bytes.count,
                    "total_size": totalSize,
                    "sha256": sha,
                    "mode": mode.rawValue
                ]
                let data = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .prettyPrinted])) ?? Data()
                await record(transport: transport, operation: "file.write", target: "\(targetLabel):/\(normalized)", outcome: .succeeded, detail: "Wrote \(bytes.count) bytes (\(mode.rawValue)) to target.")
                return .ok(String(data: data, encoding: .utf8) ?? "{}")
            } catch {
                return .error(error.localizedDescription)
            }
        }
        if rootID != "project", case let .failClosed(reason) = routing {
            return .error(reason)
        }

        let loc: ResolvedHostFSLocation
        switch await resolveHostFSLocation(rootID: rootID, path: path, writeAccess: true, allowRootDot: false, operation: "file.write", transport: transport) {
        case let .invalid(err): return .error(err)
        case let .resolved(res): loc = res
        }

        // Enforce secret-path/content classification and approval consistently on file.write.
        if ProjectWorkspaceSecurity.isSensitiveCandidate(components: loc.components, data: bytes) {
            let authRes = await authorizeSensitiveReadIfNeeded(
                data: bytes,
                components: loc.components,
                canonicalRootID: loc.canonicalRootID,
                rootID: rootID,
                path: path,
                operationID: operationID,
                transport: transport
            )
            if let denial = authRes.error {
                return .error(denial)
            }
        }

        do {
            let result = try loc.store.writeFileWithMode(
                rootURL: loc.rootURL,
                relativePath: loc.scopedRelativePath,
                data: bytes,
                mode: mode,
                ensureDirectories: true
            )
            await MainActor.run { loc.projectManager?.refreshActiveListings() }
            var payload: [String: Any] = [
                "status": "ok",
                "root_id": rootID,
                "path": path,
                "bytes_written": result.bytesWritten,
                "total_size": result.totalSize,
                "sha256": result.sha256,
                "mode": mode.rawValue
            ]
            if let slug = loc.resolvedProjectSlug { payload["project_slug"] = slug }
            let jsonData = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .prettyPrinted])) ?? Data()
            await record(transport: transport, operation: "file.write", target: "\(rootID):/\(path)", outcome: .succeeded, detail: "Wrote \(result.bytesWritten) bytes (\(mode.rawValue), O_NOFOLLOW).")
            return .ok(String(data: jsonData, encoding: .utf8) ?? "{}")
        } catch ProjectWorkspaceFSError.targetAlreadyExists {
            let msg = "TARGET_ALREADY_EXISTS: '\(path)' already exists and mode='create_exclusive'."
            await record(transport: transport, operation: "file.write", target: "\(rootID):/\(path)", outcome: .blocked, detail: msg)
            return .error(msg)
        } catch {
            await record(transport: transport, operation: "file.write", target: "\(rootID):/\(path)", outcome: .failed, detail: "Write failed: \(error)")
            return .error("Failed to write '\(path)' in '\(rootID)': \(error)")
        }
    }

    // MARK: - Expanded O_NOFOLLOW File Tools

    func handleFileStat(
        operationID: String,
        arguments: [String: Any],
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        guard let rootID = boundedString(arguments["root_id"], max: 255),
              let path = boundedString(arguments["path"], max: 4_096) else {
            return .error("Invalid file.stat arguments.")
        }
        let includeSHA = arguments["include_sha256"].flatMap { booleanArgument($0) } ?? false

        let routing = await evaluateRouting(for: .fileStat)
        if rootID != "project", (routing == .dispatchToRemoteSSH || routing == .dispatchToGuestVM) {
            if case let .failClosed(reason) = routing { return .error(reason) }
            if let blocked = await enforceScopedFileAccess(rootID: rootID, path: path, writeAccess: false, operation: "file.stat", transport: transport) {
                return .error(blocked)
            }
            guard let normalized = validatedTargetRelativePath(path, allowDot: true) else {
                return .error("Invalid relative path '\(path)' for target root.")
            }
            let isSSH = (routing == .dispatchToRemoteSSH)
            do {
                let response = try await dispatchTargetRPC(
                    method: "file.stat",
                    arguments: ["path": .string(normalized), "include_sha256": .bool(includeSHA)],
                    isRemoteSSH: isSSH,
                    operationID: operationID,
                    timeoutSeconds: 15
                )
                guard response.ok else { return .error(response.errorMessage ?? "Target file.stat failed.") }
                return .ok(response.text ?? "{}")
            } catch {
                return .error(error.localizedDescription)
            }
        }
        if rootID != "project", case let .failClosed(reason) = routing {
            return .error(reason)
        }

        let loc: ResolvedHostFSLocation
        switch await resolveHostFSLocation(rootID: rootID, path: path, writeAccess: false, allowRootDot: true, operation: "file.stat", transport: transport) {
        case let .invalid(err): return .error(err)
        case let .resolved(res): loc = res
        }

        do {
            let st = try loc.store.statEntry(rootURL: loc.rootURL, relativePath: loc.scopedRelativePath, includeSHA256: includeSHA)
            var payload: [String: Any] = [
                "status": "ok",
                "root_id": rootID,
                "path": path,
                "exists": st.exists,
                "kind": st.kind,
                "size_bytes": st.sizeBytes,
                "is_read_only_root": loc.isReadOnlyRoot
            ]
            if let mod = st.modifiedAt {
                payload["modified_at"] = ISO8601DateFormatter().string(from: mod)
            }
            if let oct = st.permissionsOctal {
                payload["permissions_octal"] = oct
            }
            if let sha = st.sha256 {
                payload["sha256"] = sha
            }
            let jsonData = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .prettyPrinted])) ?? Data()
            await record(transport: transport, operation: "file.stat", target: "\(rootID):/\(path)", outcome: .succeeded, detail: "Stat kind=\(st.kind) exists=\(st.exists).")
            return .ok(String(data: jsonData, encoding: .utf8) ?? "{}")
        } catch {
            return .error("file.stat failed for '\(rootID):/\(path)': \(error)")
        }
    }

    func handleFileMkdir(
        operationID: String,
        arguments: [String: Any],
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        guard let rootID = boundedString(arguments["root_id"], max: 255),
              let path = boundedString(arguments["path"], max: 4_096) else {
            return .error("Invalid file.mkdir arguments.")
        }
        let recursive = arguments["recursive"].flatMap { booleanArgument($0) } ?? true

        let routing = await evaluateRouting(for: .fileMkdir)
        if rootID != "project", (routing == .dispatchToRemoteSSH || routing == .dispatchToGuestVM) {
            if case let .failClosed(reason) = routing { return .error(reason) }
            if let blocked = await enforceScopedFileAccess(rootID: rootID, path: path, writeAccess: true, operation: "file.mkdir", transport: transport) {
                return .error(blocked)
            }
            guard let normalized = validatedTargetRelativePath(path, allowDot: false) else {
                return .error("Invalid relative directory path '\(path)' for target root.")
            }
            let isSSH = (routing == .dispatchToRemoteSSH)
            do {
                let response = try await dispatchTargetRPC(
                    method: "file.mkdir",
                    arguments: ["path": .string(normalized), "recursive": .bool(recursive)],
                    isRemoteSSH: isSSH,
                    operationID: operationID,
                    timeoutSeconds: 15
                )
                guard response.ok else { return .error(response.errorMessage ?? "Target file.mkdir failed.") }
                return .ok(response.text ?? "{\"status\":\"ok\"}")
            } catch {
                return .error(error.localizedDescription)
            }
        }
        if rootID != "project", case let .failClosed(reason) = routing {
            return .error(reason)
        }

        let loc: ResolvedHostFSLocation
        switch await resolveHostFSLocation(rootID: rootID, path: path, writeAccess: true, allowRootDot: false, operation: "file.mkdir", transport: transport) {
        case let .invalid(err): return .error(err)
        case let .resolved(res): loc = res
        }

        do {
            try loc.store.makeDirectory(rootURL: loc.rootURL, relativePath: loc.scopedRelativePath, recursive: recursive)
            await MainActor.run { loc.projectManager?.refreshActiveListings() }
            let payload: [String: Any] = [
                "status": "ok",
                "root_id": rootID,
                "path": path,
                "recursive": recursive
            ]
            let jsonData = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .prettyPrinted])) ?? Data()
            await record(transport: transport, operation: "file.mkdir", target: "\(rootID):/\(path)", outcome: .succeeded, detail: "Created directory safely via O_NOFOLLOW.")
            return .ok(String(data: jsonData, encoding: .utf8) ?? "{}")
        } catch {
            await record(transport: transport, operation: "file.mkdir", target: "\(rootID):/\(path)", outcome: .failed, detail: "file.mkdir failed: \(error)")
            return .error("Failed to create directory '\(path)' in '\(rootID)': \(error)")
        }
    }

    func handleFileCopy(
        operationID: String,
        arguments: [String: Any],
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        guard let srcRoot = boundedString(arguments["source_root_id"], max: 255),
              let srcPath = boundedString(arguments["source_path"], max: 4_096),
              let dstRoot = boundedString(arguments["destination_root_id"], max: 255),
              let dstPath = boundedString(arguments["destination_path"], max: 4_096) else {
            return .error("Invalid file.copy arguments.")
        }
        let overwrite = arguments["overwrite"].flatMap { booleanArgument($0) } ?? false

        let routing = await evaluateRouting(for: .fileCopy)
        if srcRoot == "target" && dstRoot == "target", (routing == .dispatchToRemoteSSH || routing == .dispatchToGuestVM) {
            if case let .failClosed(reason) = routing { return .error(reason) }
            if let blocked = await enforceScopedFileAccess(rootID: srcRoot, path: srcPath, writeAccess: false, operation: "file.copy", transport: transport) {
                return .error(blocked)
            }
            if let blocked = await enforceScopedFileAccess(rootID: dstRoot, path: dstPath, writeAccess: true, operation: "file.copy", transport: transport) {
                return .error(blocked)
            }
            guard let normSrc = validatedTargetRelativePath(srcPath, allowDot: false),
                  let normDst = validatedTargetRelativePath(dstPath, allowDot: false) else {
                return .error("Invalid target relative path for file.copy.")
            }
            if ProjectWorkspaceSecurity.isSensitiveCandidate(components: normSrc.split(separator: "/").map(String.init), data: Data()) {
                return .error("Access denied: sensitive files cannot be copied with file.copy without explicit read grant.")
            }
            let isSSH = (routing == .dispatchToRemoteSSH)
            do {
                let response = try await dispatchTargetRPC(
                    method: "file.copy",
                    arguments: ["source_path": .string(normSrc), "destination_path": .string(normDst), "overwrite": .bool(overwrite)],
                    isRemoteSSH: isSSH,
                    operationID: operationID,
                    timeoutSeconds: 25
                )
                guard response.ok else { return .error(response.errorMessage ?? "Target file.copy failed.") }
                return .ok(response.text ?? "{\"status\":\"ok\"}")
            } catch {
                return .error(error.localizedDescription)
            }
        }

        if routing == .dispatchToRemoteSSH || routing == .dispatchToGuestVM {
            if srcRoot == "target" || dstRoot == "target" {
                return .error("Cross-machine file.copy between host and target is disabled; use bridge.push_to_target or bridge.pull_from_target with local approval.")
            }
        } else if case let .failClosed(reason) = routing {
            return .error(reason)
        }

        let srcLoc: ResolvedHostFSLocation
        switch await resolveHostFSLocation(rootID: srcRoot, path: srcPath, writeAccess: false, allowRootDot: false, operation: "file.copy", transport: transport) {
        case let .invalid(err): return .error(err)
        case let .resolved(res): srcLoc = res
        }
        let dstLoc: ResolvedHostFSLocation
        switch await resolveHostFSLocation(rootID: dstRoot, path: dstPath, writeAccess: true, allowRootDot: false, operation: "file.copy", transport: transport) {
        case let .invalid(err): return .error(err)
        case let .resolved(res): dstLoc = res
        }

        let data: Data
        do {
            data = try srcLoc.store.readFile(rootURL: srcLoc.rootURL, relativePath: srcLoc.scopedRelativePath, maxBytes: Wave2FileConstants.maxSingleWriteBytes)
        } catch {
            await record(transport: transport, operation: "file.copy", target: "\(srcRoot):/\(srcPath)", outcome: .failed, detail: "Source read failed: \(error)")
            return .error("Unable to read source file '\(srcPath)' safely in '\(srcRoot)'.")
        }

        // CRITICAL INVARIANT: Enforce SensitiveDataClassifier BEFORE copying to any destination.
        let authRes = await authorizeSensitiveReadIfNeeded(
            data: data,
            components: srcLoc.components,
            canonicalRootID: srcLoc.canonicalRootID,
            rootID: srcRoot,
            path: srcPath,
            operationID: operationID,
            transport: transport
        )
        if let denial = authRes.error {
            await record(transport: transport, operation: "file.copy", target: "\(srcRoot):/\(srcPath)", outcome: .blocked, detail: "Sensitive file copy blocked before writing destination.")
            return .error(denial)
        }

        do {
            let written = try dstLoc.store.writeFileWithMode(
                rootURL: dstLoc.rootURL,
                relativePath: dstLoc.scopedRelativePath,
                data: data,
                mode: overwrite ? .overwrite : .createExclusive,
                ensureDirectories: true
            )
            await MainActor.run { dstLoc.projectManager?.refreshActiveListings() }
            let payload: [String: Any] = [
                "status": "ok",
                "source_root_id": srcRoot,
                "source_path": srcPath,
                "destination_root_id": dstRoot,
                "destination_path": dstPath,
                "bytes_copied": written.bytesWritten,
                "sha256": written.sha256
            ]
            let jsonData = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .prettyPrinted])) ?? Data()
            await record(transport: transport, operation: "file.copy", target: "\(srcRoot):/\(srcPath) -> \(dstRoot):/\(dstPath)", outcome: .succeeded, detail: "Copied \(written.bytesWritten) bytes safely.")
            return .ok(String(data: jsonData, encoding: .utf8) ?? "{}")
        } catch ProjectWorkspaceFSError.targetAlreadyExists {
            return .error("TARGET_ALREADY_EXISTS: Destination '\(dstPath)' already exists and overwrite=false.")
        } catch {
            return .error("file.copy failed: \(error)")
        }
    }

    func handleFileRename(
        operationID: String,
        arguments: [String: Any],
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        guard let rootID = boundedString(arguments["root_id"], max: 255),
              let srcPath = boundedString(arguments["source_path"], max: 4_096),
              let dstPath = boundedString(arguments["destination_path"], max: 4_096) else {
            return .error("Invalid file.rename arguments.")
        }
        let overwrite = arguments["overwrite"].flatMap { booleanArgument($0) } ?? false

        let routing = await evaluateRouting(for: .fileRename)
        if rootID != "project", (routing == .dispatchToRemoteSSH || routing == .dispatchToGuestVM) {
            if case let .failClosed(reason) = routing { return .error(reason) }
            if let blocked = await enforceScopedFileAccess(rootID: rootID, path: srcPath, writeAccess: true, operation: "file.rename", transport: transport) {
                return .error(blocked)
            }
            if let blocked = await enforceScopedFileAccess(rootID: rootID, path: dstPath, writeAccess: true, operation: "file.rename", transport: transport) {
                return .error(blocked)
            }
            guard let normSrc = validatedTargetRelativePath(srcPath, allowDot: false),
                  let normDst = validatedTargetRelativePath(dstPath, allowDot: false) else {
                return .error("Invalid target relative path for file.rename.")
            }
            let isSSH = (routing == .dispatchToRemoteSSH)
            do {
                let response = try await dispatchTargetRPC(
                    method: "file.rename",
                    arguments: ["source_path": .string(normSrc), "destination_path": .string(normDst), "overwrite": .bool(overwrite)],
                    isRemoteSSH: isSSH,
                    operationID: operationID,
                    timeoutSeconds: 15
                )
                guard response.ok else { return .error(response.errorMessage ?? "Target file.rename failed.") }
                return .ok(response.text ?? "{\"status\":\"ok\"}")
            } catch {
                return .error(error.localizedDescription)
            }
        }
        if rootID != "project", case let .failClosed(reason) = routing {
            return .error(reason)
        }

        let srcLoc: ResolvedHostFSLocation
        switch await resolveHostFSLocation(rootID: rootID, path: srcPath, writeAccess: true, allowRootDot: false, operation: "file.rename", transport: transport) {
        case let .invalid(err): return .error(err)
        case let .resolved(res): srcLoc = res
        }
        let dstLoc: ResolvedHostFSLocation
        switch await resolveHostFSLocation(rootID: rootID, path: dstPath, writeAccess: true, allowRootDot: false, operation: "file.rename", transport: transport) {
        case let .invalid(err): return .error(err)
        case let .resolved(res): dstLoc = res
        }

        do {
            let st = try srcLoc.store.statEntry(rootURL: srcLoc.rootURL, relativePath: srcLoc.scopedRelativePath)
            if st.exists && st.kind == "file" {
                let fullData = try srcLoc.store.readAllBytesForClassification(
                    rootURL: srcLoc.rootURL,
                    relativePath: srcLoc.scopedRelativePath
                )
                let authRes = await authorizeSensitiveReadIfNeeded(
                    data: fullData,
                    components: srcLoc.components,
                    canonicalRootID: srcLoc.canonicalRootID,
                    rootID: rootID,
                    path: srcPath,
                    operationID: operationID,
                    transport: transport
                )
                if let denial = authRes.error {
                    return .error(denial)
                }
            }
        } catch {
            await record(transport: transport, operation: "file.rename", target: "\(rootID):/\(srcPath)", outcome: .blocked, detail: "Failed closed: unable to classify source before rename.")
            return .error("file.rename failed closed: unable to inspect source file for secret classification.")
        }

        do {
            try srcLoc.store.renameOrMoveEntry(
                rootURL: srcLoc.rootURL,
                sourceRelativePath: srcLoc.scopedRelativePath,
                destinationRelativePath: dstLoc.scopedRelativePath,
                overwrite: overwrite
            )
            await MainActor.run { srcLoc.projectManager?.refreshActiveListings() }
            let payload: [String: Any] = [
                "status": "ok",
                "root_id": rootID,
                "source_path": srcPath,
                "destination_path": dstPath,
                "overwrite": overwrite
            ]
            let jsonData = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .prettyPrinted])) ?? Data()
            await record(transport: transport, operation: "file.rename", target: "\(rootID):/\(srcPath) -> \(dstPath)", outcome: .succeeded, detail: "Renamed atomically via renameat.")
            return .ok(String(data: jsonData, encoding: .utf8) ?? "{}")
        } catch ProjectWorkspaceFSError.targetAlreadyExists {
            return .error("TARGET_ALREADY_EXISTS: Destination '\(dstPath)' already exists and overwrite=false.")
        } catch {
            return .error("file.rename failed: \(error)")
        }
    }

    func handleFileEdit(
        operationID: String,
        arguments: [String: Any],
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        guard let rootID = boundedString(arguments["root_id"], max: 255),
              let path = boundedString(arguments["path"], max: 4_096) else {
            return .error("Invalid file.edit arguments.")
        }
        let expectedSHA = arguments["expected_sha256"] as? String
        let mode: FileEditMode
        if let oldText = arguments["old_text"] as? String,
           let newText = arguments["new_text"] as? String {
            let replaceAll = arguments["replace_all"].flatMap { booleanArgument($0) } ?? false
            mode = .exactMatch(oldText: oldText, newText: newText, replaceAll: replaceAll)
        } else if let startLine = integerArgument(arguments["start_line"], min: 1, max: 1_000_000),
                  let endLine = integerArgument(arguments["end_line"], min: startLine, max: 1_000_000),
                  let replacement = arguments["replacement"] as? String {
            mode = .lineRange(startLine: startLine, endLine: endLine, replacement: replacement)
        } else {
            return .error("Invalid file.edit arguments: supply exact-match (old_text/new_text) OR line-range (start_line/end_line/replacement).")
        }

        let routing = await evaluateRouting(for: .fileEdit)
        if rootID != "project", (routing == .dispatchToRemoteSSH || routing == .dispatchToGuestVM) {
            if case let .failClosed(reason) = routing { return .error(reason) }
            if let blocked = await enforceScopedFileAccess(rootID: rootID, path: path, writeAccess: true, operation: "file.edit", transport: transport) {
                return .error(blocked)
            }
            guard let normalized = validatedTargetRelativePath(path, allowDot: false) else {
                return .error("Invalid target relative path '\(path)'.")
            }
            var rpcArgs: [String: AgentVMJSONValue] = ["path": .string(normalized)]
            if let expectedSHA { rpcArgs["expected_sha256"] = .string(expectedSHA) }
            switch mode {
            case let .exactMatch(oldText, newText, replaceAll):
                rpcArgs["old_text"] = .string(oldText)
                rpcArgs["new_text"] = .string(newText)
                rpcArgs["replace_all"] = .bool(replaceAll)
            case let .lineRange(startLine, endLine, replacement):
                rpcArgs["start_line"] = .int(startLine)
                rpcArgs["end_line"] = .int(endLine)
                rpcArgs["replacement"] = .string(replacement)
            }
            let isSSH = (routing == .dispatchToRemoteSSH)
            do {
                let response = try await dispatchTargetRPC(method: "file.edit", arguments: rpcArgs, isRemoteSSH: isSSH, operationID: operationID, timeoutSeconds: 20)
                guard response.ok else { return .error(response.errorMessage ?? "Target file.edit failed.") }
                return .ok(response.text ?? "{\"status\":\"ok\"}")
            } catch {
                return .error(error.localizedDescription)
            }
        }
        if rootID != "project", case let .failClosed(reason) = routing {
            return .error(reason)
        }

        let loc: ResolvedHostFSLocation
        switch await resolveHostFSLocation(rootID: rootID, path: path, writeAccess: true, allowRootDot: false, operation: "file.edit", transport: transport) {
        case let .invalid(err): return .error(err)
        case let .resolved(res): loc = res
        }

        // Classify full pinned file content before editing and require secret grant + one-use approval if sensitive.
        let editComponents = path.split(separator: "/").map(String.init)
        let preEditData: Data
        do {
            preEditData = try loc.store.readAllBytesForClassification(
                rootURL: loc.rootURL,
                relativePath: loc.scopedRelativePath
            )
        } catch {
            await record(transport: transport, operation: "file.edit", target: "\(rootID):/\(path)", outcome: .blocked, detail: "Unable to classify target before edit.")
            return .error("file.edit failed closed: unable to read target for secret classification.")
        }
        let isSensitiveFile = ProjectWorkspaceSecurity.isSensitiveCandidate(components: editComponents, data: preEditData)
        if isSensitiveFile {
            let authRes = await authorizeSensitiveReadIfNeeded(
                data: preEditData,
                components: editComponents,
                canonicalRootID: loc.canonicalRootID,
                rootID: rootID,
                path: path,
                operationID: operationID,
                transport: transport
            )
            if let denial = authRes.error {
                return .error(denial)
            }
        }

        do {
            let outcome = try loc.store.editFileAtomic(
                rootURL: loc.rootURL,
                relativePath: loc.scopedRelativePath,
                expectedSHA256: expectedSHA,
                mode: mode
            )
            await MainActor.run { loc.projectManager?.refreshActiveListings() }
            var payload: [String: Any] = [
                "status": "ok",
                "root_id": rootID,
                "path": path,
                "replacements": outcome.replacements,
                "lines_before": outcome.linesBefore,
                "lines_after": outcome.linesAfter
            ]
            if isSensitiveFile {
                payload["sensitive_content_redacted"] = true
            } else {
                payload["sha256"] = outcome.sha256After
                payload["sha256_before"] = outcome.sha256Before
                payload["diff_preview"] = outcome.diffPreview
            }
            let jsonData = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .prettyPrinted])) ?? Data()
            await record(
                transport: transport,
                operation: "file.edit",
                target: "\(rootID):/\(path)",
                outcome: .succeeded,
                detail: isSensitiveFile
                    ? "Applied \(outcome.replacements) edit(s) to sensitive file (diff/hashes omitted)."
                    : "Applied \(outcome.replacements) edit(s); sha256=\(outcome.sha256After.prefix(12))."
            )
            return .ok(String(data: jsonData, encoding: .utf8) ?? "{}")
        } catch ProjectWorkspaceFSError.editFailed(let editErr) {
            await record(transport: transport, operation: "file.edit", target: "\(rootID):/\(path)", outcome: .blocked, detail: editErr.message)
            return .error(editErr.message)
        } catch {
            return .error("file.edit failed for '\(path)': \(error)")
        }
    }

    func handleFileSearch(
        operationID: String,
        arguments: [String: Any],
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        guard let rootID = boundedString(arguments["root_id"], max: 255),
              let pattern = boundedString(arguments["pattern"], max: 256) else {
            return .error("Invalid file.search arguments.")
        }
        if pattern.contains("{") && pattern.contains("}") && pattern.contains(",") {
            return .error("UNSUPPORTED_GLOB: Brace expansion globs (e.g. '*{A,B}*') are not supported in file.search. Issue separate searches per pattern instead.")
        }
        let path = boundedString(arguments["path"], max: 4_096) ?? "."
        let maxResults = integerArgument(arguments["max_results"], min: 1, max: 500) ?? 100
        let maxDepth = integerArgument(arguments["max_depth"], min: 1, max: 16) ?? 8
        let cursor = boundedString(arguments["cursor"], max: 32)

        let routing = await evaluateRouting(for: .fileSearch)
        if rootID != "project", (routing == .dispatchToRemoteSSH || routing == .dispatchToGuestVM) {
            if case let .failClosed(reason) = routing { return .error(reason) }
            if let blocked = await enforceScopedFileAccess(rootID: rootID, path: path, writeAccess: false, operation: "file.search", transport: transport) {
                return .error(blocked)
            }
            guard let normalized = validatedTargetRelativePath(path, allowDot: true) else {
                return .error("Invalid target relative path.")
            }
            let isSSH = (routing == .dispatchToRemoteSSH)
            do {
                let response = try await dispatchTargetRPC(
                    method: "file.search",
                    arguments: [
                        "path": .string(normalized),
                        "pattern": .string(pattern),
                        "max_results": .int(maxResults),
                        "max_depth": .int(maxDepth)
                    ],
                    isRemoteSSH: isSSH,
                    operationID: operationID,
                    timeoutSeconds: 20
                )
                guard response.ok else { return .error(response.errorMessage ?? "Target file.search failed.") }
                return .ok(response.text ?? "{\"status\":\"ok\",\"matches\":[]}")
            } catch {
                return .error(error.localizedDescription)
            }
        }
        if rootID != "project", case let .failClosed(reason) = routing {
            return .error(reason)
        }

        let loc: ResolvedHostFSLocation
        switch await resolveHostFSLocation(rootID: rootID, path: path, writeAccess: false, allowRootDot: true, operation: "file.search", transport: transport) {
        case let .invalid(err): return .error(err)
        case let .resolved(res): loc = res
        }

        let profile = ScopedDispatchContext.current?.profile
        do {
            let res = try loc.store.searchEntries(
                rootURL: loc.rootURL,
                relativePath: loc.scopedRelativePath,
                pattern: pattern,
                maxResults: maxResults,
                maxDepth: maxDepth,
                cursor: cursor,
                isDeniedRelativePath: { relPath in
                    if path != ".build" && !path.hasPrefix(".build/") {
                        let parts = relPath.split(separator: "/")
                        if parts.contains(".build") { return true }
                    }
                    if let profile {
                        return profile.isPathDenied(relPath) != nil
                    }
                    return false
                }
            )
            let matchesJSON = res.matches.map { item -> [String: Any] in
                [
                    "path": item.path,
                    "kind": item.kind,
                    "size_bytes": item.sizeBytes
                ]
            }
            var payload: [String: Any] = [
                "status": "ok",
                "root_id": rootID,
                "pattern": pattern,
                "match_count": res.matches.count,
                "matches": matchesJSON,
                "truncated": res.truncated
            ]
            if let nextCursor = res.nextCursor {
                payload["next_cursor"] = nextCursor
            }
            let jsonData = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .prettyPrinted])) ?? Data()
            await record(transport: transport, operation: "file.search", target: "\(rootID):/\(path) [\(pattern)]", outcome: .succeeded, detail: "Found \(res.matches.count) match(es).")
            return .ok(String(data: jsonData, encoding: .utf8) ?? "{}")
        } catch {
            return .error("file.search failed: \(error)")
        }
    }

    func handleFileGrep(
        operationID: String,
        arguments: [String: Any],
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        guard let rootID = boundedString(arguments["root_id"], max: 255),
              let query = boundedString(arguments["query"], max: 512) else {
            return .error("Invalid file.grep arguments.")
        }
        let path = boundedString(arguments["path"], max: 4_096) ?? "."
        let isRegex = arguments["is_regex"].flatMap { booleanArgument($0) } ?? false
        let caseInsensitive = arguments["case_insensitive"].flatMap { booleanArgument($0) } ?? true
        let filePattern = arguments["file_pattern"] as? String
        let maxMatches = integerArgument(arguments["max_matches"], min: 1, max: 500) ?? 100
        let cursor = boundedString(arguments["cursor"], max: 32)

        let routing = await evaluateRouting(for: .fileGrep)
        if rootID != "project", (routing == .dispatchToRemoteSSH || routing == .dispatchToGuestVM) {
            if case let .failClosed(reason) = routing { return .error(reason) }
            if let blocked = await enforceScopedFileAccess(rootID: rootID, path: path, writeAccess: false, operation: "file.grep", transport: transport) {
                return .error(blocked)
            }
            guard let normalized = validatedTargetRelativePath(path, allowDot: true) else {
                return .error("Invalid target relative path.")
            }
            var rpcArgs: [String: AgentVMJSONValue] = [
                "path": .string(normalized),
                "query": .string(query),
                "is_regex": .bool(isRegex),
                "case_insensitive": .bool(caseInsensitive),
                "max_matches": .int(maxMatches)
            ]
            if let filePattern { rpcArgs["file_pattern"] = .string(filePattern) }
            let isSSH = (routing == .dispatchToRemoteSSH)
            do {
                let response = try await dispatchTargetRPC(
                    method: "file.grep",
                    arguments: rpcArgs,
                    isRemoteSSH: isSSH,
                    operationID: operationID,
                    timeoutSeconds: 25
                )
                guard response.ok else { return .error(response.errorMessage ?? "Target file.grep failed.") }
                return .ok(response.text ?? "{\"status\":\"ok\",\"matches\":[]}")
            } catch {
                return .error(error.localizedDescription)
            }
        }
        if rootID != "project", case let .failClosed(reason) = routing {
            return .error(reason)
        }

        let loc: ResolvedHostFSLocation
        switch await resolveHostFSLocation(rootID: rootID, path: path, writeAccess: false, allowRootDot: true, operation: "file.grep", transport: transport) {
        case let .invalid(err): return .error(err)
        case let .resolved(res): loc = res
        }

        let profile = ScopedDispatchContext.current?.profile
        do {
            let outcome = try loc.store.grepEntries(
                rootURL: loc.rootURL,
                relativePath: loc.scopedRelativePath,
                query: query,
                isRegex: isRegex,
                caseInsensitive: caseInsensitive,
                filePattern: filePattern,
                maxMatches: maxMatches,
                cursor: cursor,
                isDeniedRelativePath: { relPath in
                    if path != ".build" && !path.hasPrefix(".build/") {
                        let parts = relPath.split(separator: "/")
                        if parts.contains(".build") { return true }
                    }
                    if let profile {
                        return profile.isPathDenied(relPath) != nil
                    }
                    return false
                }
            )
            let matchesJSON = outcome.matches.map { item -> [String: Any] in
                [
                    "path": item.path,
                    "line_number": item.lineNumber,
                    "line_preview": item.linePreview
                ]
            }
            var payload: [String: Any] = [
                "status": "ok",
                "root_id": rootID,
                "match_count": outcome.matches.count,
                "matches": matchesJSON,
                "skipped_sensitive_files": outcome.skippedSensitiveFiles,
                "skipped_sensitive_paths": outcome.skippedSensitivePaths,
                "truncated": outcome.truncated
            ]
            if let nextCursor = outcome.nextCursor {
                payload["next_cursor"] = nextCursor
            }
            let jsonData = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .prettyPrinted])) ?? Data()
            await record(transport: transport, operation: "file.grep", target: "\(rootID):/\(path)", outcome: .succeeded, detail: "Matched \(outcome.matches.count) line(s); skipped \(outcome.skippedSensitiveFiles) sensitive file(s).")
            return .ok(String(data: jsonData, encoding: .utf8) ?? "{}")
        } catch {
            return .error("file.grep failed: \(error)")
        }
    }

    // MARK: - Recursive Directory Bridge Sync

    func handleBridgePushWave2(
        operationID: String,
        arguments: [String: Any],
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        let recursive = arguments["recursive"].flatMap { booleanArgument($0) } ?? false
        if !recursive && arguments["exclude_patterns"] == nil && arguments["max_total_bytes"] == nil {
            return await handleBridgePushToTarget(operationID: operationID, arguments: arguments, transport: transport)
        }
        guard recursive else {
            return await handleBridgePushToTarget(operationID: operationID, arguments: arguments, transport: transport)
        }

        let acceptedAtMs = Self.nowEpochMs()
        guard let sourceRoot = boundedString(arguments["source_root"], max: 64),
              ["workspace", "project", "home"].contains(sourceRoot),
              let relativePath = boundedString(arguments["relative_path"], max: 4_096),
              let targetPath = boundedString(arguments["target_path"], max: 4_096),
              let purpose = boundedString(arguments["purpose"], max: 512),
              let normalizedTargetPath = validatedTargetRelativePath(targetPath, allowDot: true) else {
            return .error("Invalid recursive bridge.push_to_target arguments.")
        }
        let maxTotalBytes = integerArgument(arguments["max_total_bytes"], min: 1, max: Wave2FileConstants.maxBridgeSyncMaxBytes) ?? Wave2FileConstants.defaultBridgeSyncMaxBytes
        let excludePatterns = Wave2FileConstants.defaultBridgeExcludePatterns + ((arguments["exclude_patterns"] as? [String]) ?? [])

        if let activeScope = ScopedDispatchContext.current {
            guard activeScope.profile.bridgePushEnabled else {
                return .error("Bridge uploads are disabled for \(activeScope.connectionID.displayName) → \(activeScope.targetDisplayName).")
            }
        }
        let routing = await evaluateRouting(for: .bridgePushToTarget)
        let isSSH: Bool
        switch routing {
        case let .failClosed(reason): return .error(reason)
        case .dispatchToRemoteSSH: isSSH = true
        case .dispatchToGuestVM: isSSH = false
        case .executeOnHost, .dispatchToVirtualDisplay:
            return .error("bridge.push_to_target requires Remote SSH or Agent VM mode.")
        }

        let loc: ResolvedHostFSLocation
        switch await resolveHostFSLocation(rootID: sourceRoot, path: relativePath, writeAccess: false, allowRootDot: true, operation: "bridge.push_to_target", transport: transport) {
        case let .invalid(err): return .error(err)
        case let .resolved(res): loc = res
        }

        let sourceDirURL = loc.components.isEmpty && sourceRoot != "project"
            ? loc.rootURL
            : loc.rootURL.appendingPathComponent(loc.scopedRelativePath, isDirectory: true)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: sourceDirURL.path, isDirectory: &isDir), isDir.boolValue else {
            return .error("Source directory '\(sourceRoot):/\(relativePath)' does not exist or is not a directory.")
        }

        let profile = ScopedDispatchContext.current?.profile
        let searchOutcome: FileSearchOutcome
        do {
            searchOutcome = try loc.store.searchEntries(
                rootURL: loc.rootURL,
                relativePath: loc.scopedRelativePath,
                pattern: "*",
                maxResults: 5_000,
                maxDepth: 16,
                isDeniedRelativePath: { relPath in
                    if let profile, profile.isPathDenied(relPath) != nil { return true }
                    return excludePatterns.contains { FileGlobMatcher.matches(relativePath: relPath, filename: URL(fileURLWithPath: relPath).lastPathComponent, pattern: $0) }
                }
            )
        } catch {
            return .error("Unable to enumerate source directory '\(relativePath)': \(error)")
        }

        let fileEntries = searchOutcome.matches.filter { $0.kind == "file" }
        var totalFileBytes: UInt64 = 0
        var archiveFileList: [String] = []
        let basePrefix = loc.scopedRelativePath == "." ? "" : (loc.scopedRelativePath + "/")

        for item in fileEntries {
            totalFileBytes += item.sizeBytes
            if totalFileBytes > UInt64(maxTotalBytes) {
                return .error("\(RemoteTargetErrorCode.payloadTooLarge.rawValue): Directory exceeds max_total_bytes (\(maxTotalBytes) bytes).")
            }
            if let sample = try? loc.store.readFileChunk(rootURL: loc.rootURL, relativePath: item.path, offset: 0, length: 65_536).data {
                let comps = item.path.split(separator: "/").map(String.init)
                if ProjectWorkspaceSecurity.isSensitiveCandidate(components: comps, data: sample) {
                    return .error("Access denied: directory contains sensitive file '\(item.path)'. Push individual granted files explicitly instead.")
                }
            }
            let relToSource = (!basePrefix.isEmpty && item.path.hasPrefix(basePrefix))
                ? String(item.path.dropFirst(basePrefix.count))
                : item.path
            archiveFileList.append(relToSource)
        }

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("shermanst-bridge-push-\(operationID.prefix(12))", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileListURL = tempDir.appendingPathComponent("filelist.txt", isDirectory: false)
        let archiveURL = tempDir.appendingPathComponent("payload.tar.gz", isDirectory: false)
        do {
            let listData = Data((archiveFileList.joined(separator: "\0") + (archiveFileList.isEmpty ? "" : "\0")).utf8)
            try listData.write(to: fileListURL)
            try Self.runTarCreate(archiveURL: archiveURL, directoryURL: sourceDirURL, nullSeparatedFileListURL: archiveFileList.isEmpty ? nil : fileListURL)
        } catch {
            return .error("Failed to package directory archive: \(error)")
        }

        guard let archiveData = try? Data(contentsOf: archiveURL),
              archiveData.count <= Wave2FileConstants.maxBridgeSyncMaxBytes else {
            return .error("Packaged directory archive exceeds maximum transfer size.")
        }
        let archiveSHA256 = sha256Hex(archiveData)

        let scopedTargetKey = ScopedDispatchContext.current?.targetID.instanceKey
        let (targetID, targetBadge, targetTint) = await MainActor.run { () -> (String, String, String) in
            if isSSH {
                let p = scopedTargetKey.flatMap { sshConnectionManager?.profile(forTargetID: $0) } ?? sshConnectionManager?.selectedProfile
                return (p?.id ?? "remote-ssh", "REMOTE SSH · \(p?.alias ?? "SSH")", "teal")
            } else {
                #if arch(arm64)
                let vm = scopedTargetKey.flatMap { key in agentVMManager?.vms.first { $0.id.lowercased() == key.lowercased() } } ?? agentVMManager?.activeVM
                return (vm?.id ?? "agent-vm", "AGENT VM · \(vm?.name ?? "VM")", "cyan")
                #else
                return ("agent-vm", "AGENT VM", "cyan")
                #endif
            }
        }

        let summaryPurpose = "\(purpose) [recursive dir: \(archiveFileList.count) files, \(totalFileBytes) bytes]"
        let binding = ApprovalBinding.bridgeTransfer(
            direction: "push",
            sourceSHA256: archiveSHA256,
            sourceSize: UInt64(archiveData.count),
            targetID: targetID,
            targetPath: normalizedTargetPath,
            purpose: summaryPurpose
        )
        let requirement = ApprovalRequirement.bridgeTransfer(
            direction: "push",
            targetID: targetID,
            targetPath: normalizedTargetPath,
            purpose: summaryPurpose
        )
        let uiMeta = ApprovalChallengeUIMetadata(executionTargetBadge: targetBadge, executionTargetTintKey: targetTint)
        guard await requestAndAwaitApproval(requestID: operationID, requirement: requirement, binding: binding, uiMetadata: uiMeta) else {
            await record(transport: transport, operation: "bridge.push_to_target", target: normalizedTargetPath, outcome: .denied, detail: "Recursive bridge directory push declined or expired.")
            return .error("Recursive directory push denied or expired.")
        }

        let tempTargetArchive = ".shermanst-tmp-push-\(operationID.prefix(10)).tar.gz"
        let dispatchedAtMs = Self.nowEpochMs()
        do {
            if isSSH {
                guard let sshTransport = await MainActor.run(body: { () -> SSHGuestTransport? in
                    if let scopedTargetKey { return sshConnectionManager?.transport(forTargetID: scopedTargetKey) }
                    return sshConnectionManager?.currentTransport
                }) else {
                    return .error("\(RemoteTargetErrorCode.agentUnreachable.rawValue): Remote SSH disconnected.")
                }
                _ = try await sshTransport.pushBinaryData(archiveData, transferID: operationID, targetPath: tempTargetArchive, expectedSHA256: archiveSHA256)
            } else {
                #if arch(arm64)
                guard let agentVMManager else { return .error("Agent VM manager is unavailable.") }
                _ = try await agentVMManager.pushBinaryData(archiveData, transferID: operationID, targetPath: tempTargetArchive, expectedSHA256: archiveSHA256)
                #else
                return .error("Agent VM requires Apple Silicon arm64.")
                #endif
            }
            let extractResp = try await dispatchTargetRPC(
                method: "bridge.extract_archive",
                arguments: [
                    "archive_path": .string(tempTargetArchive),
                    "target_path": .string(normalizedTargetPath),
                    "expected_sha256": .string(archiveSHA256)
                ],
                isRemoteSSH: isSSH,
                operationID: operationID,
                timeoutSeconds: 60
            )
            guard extractResp.ok else {
                return .error(extractResp.errorMessage ?? "Failed to unpack directory archive on target.")
            }

            let payload: [String: Any] = [
                "status": "ok",
                "request_id": operationID,
                "accepted_at_ms": acceptedAtMs,
                "dispatched_at_ms": dispatchedAtMs,
                "completed_at_ms": Self.nowEpochMs(),
                "direction": "push",
                "recursive": true,
                "file_count": archiveFileList.count,
                "total_bytes": totalFileBytes,
                "archive_sha256": archiveSHA256,
                "target_path": normalizedTargetPath
            ]
            let data = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .prettyPrinted])) ?? Data()
            await record(transport: transport, operation: "bridge.push_to_target", target: normalizedTargetPath, outcome: .succeeded, detail: "Pushed directory (\(archiveFileList.count) files, \(totalFileBytes) bytes, SHA-256 verified).")
            return .ok(String(data: data, encoding: .utf8) ?? "{}")
        } catch {
            return .error(error.localizedDescription)
        }
    }

    func handleBridgePullWave2(
        operationID: String,
        arguments: [String: Any],
        transport: ActivityTransport
    ) async -> ToolDispatchResponse {
        let recursive = arguments["recursive"].flatMap { booleanArgument($0) } ?? false
        if !recursive && arguments["exclude_patterns"] == nil && arguments["max_total_bytes"] == nil {
            return await handleBridgePullFromTarget(operationID: operationID, arguments: arguments, transport: transport)
        }
        guard recursive else {
            return await handleBridgePullFromTarget(operationID: operationID, arguments: arguments, transport: transport)
        }

        let acceptedAtMs = Self.nowEpochMs()
        guard let targetPath = boundedString(arguments["target_path"], max: 4_096),
              let destRoot = boundedString(arguments["destination_root"], max: 64),
              (destRoot == "workspace" || destRoot == "project"),
              let relativePath = boundedString(arguments["relative_path"], max: 4_096),
              let purpose = boundedString(arguments["purpose"], max: 512),
              let normalizedTargetPath = validatedTargetRelativePath(targetPath, allowDot: true) else {
            return .error("Invalid recursive bridge.pull_from_target arguments.")
        }
        let maxTotalBytes = integerArgument(arguments["max_total_bytes"], min: 1, max: Wave2FileConstants.maxBridgeSyncMaxBytes) ?? Wave2FileConstants.defaultBridgeSyncMaxBytes
        let excludePatterns = Wave2FileConstants.defaultBridgeExcludePatterns + ((arguments["exclude_patterns"] as? [String]) ?? [])

        let resolvedDest: ResolvedWorkspaceTarget
        switch await resolveWorkspaceTarget(rootID: destRoot, path: relativePath, allowRootDot: false) {
        case let .invalid(err): return .error(err)
        case let .resolved(res): resolvedDest = res
        }

        if let activeScope = ScopedDispatchContext.current {
            guard activeScope.profile.bridgePullEnabled else {
                return .error("Bridge downloads are disabled for \(activeScope.connectionID.displayName) → \(activeScope.targetDisplayName).")
            }
        }
        let routing = await evaluateRouting(for: .bridgePullFromTarget)
        let isSSH: Bool
        switch routing {
        case let .failClosed(reason): return .error(reason)
        case .dispatchToRemoteSSH: isSSH = true
        case .dispatchToGuestVM: isSSH = false
        case .executeOnHost, .dispatchToVirtualDisplay:
            return .error("bridge.pull_from_target requires Remote SSH or Agent VM mode.")
        }

        let scopedPullKey = ScopedDispatchContext.current?.targetID.instanceKey
        let dispatchedAtMs = Self.nowEpochMs()
        do {
            let packResp = try await dispatchTargetRPC(
                method: "bridge.pack_archive",
                arguments: [
                    "target_path": .string(normalizedTargetPath),
                    "exclude_patterns": .array(excludePatterns.map { .string($0) }),
                    "max_total_bytes": .int(maxTotalBytes)
                ],
                isRemoteSSH: isSSH,
                operationID: operationID,
                timeoutSeconds: 60
            )
            guard packResp.ok,
                  let archivePath = packResp.metadata?["archive_path"]?.stringValue else {
                return .error(packResp.errorMessage ?? "Failed to package remote directory.")
            }
            let fileCount = packResp.metadata?["file_count"]?.intValue ?? 0
            let totalBytes = packResp.metadata?["total_bytes"]?.intValue ?? 0

            let downloaded: (data: Data, sha256: String)
            if isSSH {
                guard let sshTransport = await MainActor.run(body: { () -> SSHGuestTransport? in
                    if let scopedPullKey { return sshConnectionManager?.transport(forTargetID: scopedPullKey) }
                    return sshConnectionManager?.currentTransport
                }) else {
                    return .error("\(RemoteTargetErrorCode.agentUnreachable.rawValue): Remote SSH disconnected.")
                }
                downloaded = try await sshTransport.pullBinaryData(transferID: operationID, targetPath: archivePath)
            } else {
                #if arch(arm64)
                guard let agentVMManager else { return .error("Agent VM manager is unavailable.") }
                downloaded = try await agentVMManager.pullBinaryData(transferID: operationID, targetPath: archivePath)
                #else
                return .error("Agent VM requires Apple Silicon arm64.")
                #endif
            }

            guard downloaded.data.count <= maxTotalBytes else {
                return .error("Pulled directory archive exceeds max_total_bytes budget.")
            }

            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("shermanst-bridge-pull-\(operationID.prefix(12))", isDirectory: true)
            try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: tempDir) }

            let archiveURL = tempDir.appendingPathComponent("pulled.tar.gz", isDirectory: false)
            try downloaded.data.write(to: archiveURL)
            let entries = try Self.validateTarSafeEntries(archiveURL: archiveURL)

            let (targetID, targetBadge, targetTint) = await MainActor.run { () -> (String, String, String) in
                if isSSH {
                    let p = scopedPullKey.flatMap { sshConnectionManager?.profile(forTargetID: $0) } ?? sshConnectionManager?.selectedProfile
                    return (p?.id ?? "remote-ssh", "REMOTE SSH · \(p?.alias ?? "SSH")", "teal")
                } else {
                    #if arch(arm64)
                    let vm = scopedPullKey.flatMap { key in agentVMManager?.vms.first { $0.id.lowercased() == key.lowercased() } } ?? agentVMManager?.activeVM
                    return (vm?.id ?? "agent-vm", "AGENT VM · \(vm?.name ?? "VM")", "cyan")
                    #else
                    return ("agent-vm", "AGENT VM", "cyan")
                    #endif
                }
            }

            let summaryPurpose = "\(purpose) [recursive dir: \(max(fileCount, entries.count)) files, \(totalBytes) bytes]"
            let binding = ApprovalBinding.bridgeTransfer(
                direction: "pull",
                sourceSHA256: downloaded.sha256,
                sourceSize: UInt64(downloaded.data.count),
                targetID: targetID,
                targetPath: normalizedTargetPath,
                purpose: summaryPurpose
            )
            let requirement = ApprovalRequirement.bridgeTransfer(
                direction: "pull",
                targetID: targetID,
                targetPath: normalizedTargetPath,
                purpose: summaryPurpose
            )
            let uiMeta = ApprovalChallengeUIMetadata(executionTargetBadge: targetBadge, executionTargetTintKey: targetTint)
            guard await requestAndAwaitApproval(requestID: operationID, requirement: requirement, binding: binding, uiMetadata: uiMeta) else {
                return .error("Recursive directory pull denied or expired; nothing written to host Mac.")
            }

            let unpackDir = tempDir.appendingPathComponent("unpacked", isDirectory: true)
            try FileManager.default.createDirectory(at: unpackDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try Self.runTarExtract(archiveURL: archiveURL, destinationURL: unpackDir)

            var writtenFiles = 0
            for entryRel in entries {
                guard let safeComps = ProjectWorkspaceSecurity.validatedRelativeComponents(entryRel),
                      !safeComps.isEmpty else { continue }
                let fileData = try ProjectWorkspaceStore().readFile(rootURL: unpackDir, relativePath: entryRel, maxBytes: maxTotalBytes)
                let combinedRel = resolvedDest.scopedRelativePath + "/" + safeComps.joined(separator: "/")
                try resolvedDest.store.writeFileAtomic(rootURL: resolvedDest.rootURL, relativePath: combinedRel, data: fileData, ensureDirectories: true)
                writtenFiles += 1
            }
            await MainActor.run { resolvedDest.manager.refreshActiveListings() }

            let payload: [String: Any] = [
                "status": "ok",
                "request_id": operationID,
                "accepted_at_ms": acceptedAtMs,
                "dispatched_at_ms": dispatchedAtMs,
                "completed_at_ms": Self.nowEpochMs(),
                "direction": "pull",
                "recursive": true,
                "file_count": writtenFiles,
                "total_bytes": totalBytes,
                "archive_sha256": downloaded.sha256,
                "destination_root": destRoot,
                "relative_path": relativePath
            ]
            let data = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .prettyPrinted])) ?? Data()
            await record(transport: transport, operation: "bridge.pull_from_target", target: "\(destRoot):/\(relativePath)", outcome: .succeeded, detail: "Pulled directory (\(writtenFiles) files, SHA-256 verified).")
            return .ok(String(data: data, encoding: .utf8) ?? "{}")
        } catch {
            return .error(error.localizedDescription)
        }
    }

    private static let maxArchiveEntryCount = 10_000

    private static func drainPipeConcurrently(_ pipe: Pipe) -> () -> Data {
        final class PipeDataBox: @unchecked Sendable {
            var data = Data()
        }
        let box = PipeDataBox()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            box.data = pipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        return {
            group.wait()
            return box.data
        }
    }

    private static func runTarCreate(archiveURL: URL, directoryURL: URL, nullSeparatedFileListURL: URL?) throws {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        if let listURL = nullSeparatedFileListURL {
            proc.arguments = ["-czf", archiveURL.path, "-C", directoryURL.path, "--null", "-T", listURL.path]
        } else {
            proc.arguments = ["-czf", archiveURL.path, "-T", "/dev/null"]
        }
        let errPipe = Pipe()
        proc.standardError = errPipe
        try proc.run()
        let collectErr = drainPipeConcurrently(errPipe)
        proc.waitUntilExit()
        let errData = collectErr()
        guard proc.terminationStatus == 0 else {
            let errText = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw NSError(domain: "ShermanSt.Bridge", code: Int(proc.terminationStatus), userInfo: [NSLocalizedDescriptionKey: "tar archive creation failed (status \(proc.terminationStatus)): \(errText.prefix(200))"])
        }
    }

    /// Validates pulled tar archive entries using verbose listing (`-tvzf`) with concurrent pipe draining,
    /// enforcing entry-count and expanded-byte limits while rejecting symlinks, hardlinks, devices, and FIFOs.
    private static func validateTarSafeEntries(
        archiveURL: URL,
        maxEntries: Int = maxArchiveEntryCount,
        maxExpandedBytes: Int64 = Int64(ProjectWorkspaceSecurity.maximumBridgeTransferBytes)
    ) throws -> [String] {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        proc.arguments = ["-tvzf", archiveURL.path]
        let out = Pipe()
        let err = Pipe()
        proc.standardOutput = out
        proc.standardError = err
        try proc.run()
        let collectOut = drainPipeConcurrently(out)
        let collectErr = drainPipeConcurrently(err)
        proc.waitUntilExit()
        let outData = collectOut()
        let errData = collectErr()
        guard proc.terminationStatus == 0 else {
            let errText = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw NSError(domain: "ShermanSt.Bridge", code: 1, userInfo: [NSLocalizedDescriptionKey: "Unable to inspect pulled archive entries: \(errText.prefix(200))"])
        }
        let rawText = String(data: outData, encoding: .utf8) ?? ""
        var regularEntries: [String] = []
        var totalEntries = 0
        var totalExpandedBytes: Int64 = 0
        for rawLine in rawText.split(separator: "\n") {
            let lineStr = String(rawLine)
            guard !lineStr.isEmpty else { continue }
            totalEntries += 1
            if totalEntries > maxEntries {
                throw NSError(domain: "ShermanSt.Bridge", code: 3, userInfo: [NSLocalizedDescriptionKey: "Archive exceeds maximum entry limit (\(maxEntries))."])
            }
            guard let modeChar = lineStr.first else { continue }
            // Reject symlinks (l), hardlinks (h), block/char devices (b/c), and FIFOs (p).
            if modeChar == "l" || modeChar == "h" || modeChar == "b" || modeChar == "c" || modeChar == "p" {
                throw NSError(domain: "ShermanSt.Bridge", code: 4, userInfo: [NSLocalizedDescriptionKey: "Blocked unsafe archive entry type '\(modeChar)'."])
            }
            let fields = lineStr.split(whereSeparator: { $0.isWhitespace })
            // BSD tar -tvzf format: mode links owner group size month day time/year path...
            guard fields.count >= 9 else {
                throw NSError(domain: "ShermanSt.Bridge", code: 5, userInfo: [NSLocalizedDescriptionKey: "Malformed archive listing entry."])
            }
            if let entrySize = Int64(fields[4]), entrySize >= 0 {
                if modeChar == "-" {
                    let (nextTotal, overflow) = totalExpandedBytes.addingReportingOverflow(entrySize)
                    if overflow || nextTotal > maxExpandedBytes {
                        throw NSError(domain: "ShermanSt.Bridge", code: 6, userInfo: [NSLocalizedDescriptionKey: "Archive expanded size exceeds \(maxExpandedBytes) byte limit."])
                    }
                    totalExpandedBytes = nextTotal
                }
            }
            var entryPath = fields[8...].joined(separator: " ")
            while entryPath.hasPrefix("./") { entryPath = String(entryPath.dropFirst(2)) }
            if entryPath.isEmpty || entryPath == "." || modeChar == "d" || entryPath.hasSuffix("/") { continue }
            guard ProjectWorkspaceSecurity.validatedRelativeComponents(entryPath) != nil else {
                throw NSError(domain: "ShermanSt.Bridge", code: 2, userInfo: [NSLocalizedDescriptionKey: "Blocked unsafe archive entry path '\(entryPath)'."])
            }
            regularEntries.append(entryPath)
        }
        return regularEntries
    }

    private static func runTarExtract(archiveURL: URL, destinationURL: URL) throws {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        proc.arguments = ["-xzf", archiveURL.path, "--no-same-owner", "--no-same-permissions", "-C", destinationURL.path]
        let errPipe = Pipe()
        proc.standardError = errPipe
        try proc.run()
        let collectErr = drainPipeConcurrently(errPipe)
        proc.waitUntilExit()
        let errData = collectErr()
        guard proc.terminationStatus == 0 else {
            let errText = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw NSError(domain: "ShermanSt.Bridge", code: Int(proc.terminationStatus), userInfo: [NSLocalizedDescriptionKey: "tar extraction failed (status \(proc.terminationStatus)): \(errText.prefix(200))"])
        }
    }
}
