import Darwin
import Foundation
import ShermanStCore

@main
struct ShermanStCLIMain {
    static func main() {
        let rawArgs = Array(CommandLine.arguments.dropFirst())
        let parsed: ParsedAdminCLIInvocation
        switch AdminCLIArgumentParser.parse(rawArgs) {
        case .success(let value):
            parsed = value
        case .failure(let error):
            printError(error.description, jsonOutput: rawArgs.contains("--json"))
            exit(AdminCLIExitCode.error.rawValue)
        }

        if parsed.showHelp || parsed.command == nil {
            print(AdminCLIArgumentParser.usageText)
            exit(AdminCLIExitCode.ok.rawValue)
        }

        guard let command = parsed.command else {
            exit(AdminCLIExitCode.error.rawValue)
        }

        var requestArgs = parsed.arguments
        var exportDestinationPath: String? = nil

        if command == .configExport {
            exportDestinationPath = parsed.arguments["output_path"]
            // Do not pass output_path to server when encrypting so plaintext never touches disk.
            if parsed.encryptExport {
                requestArgs.removeValue(forKey: "output_path")
            }
        }

        var exportPassphrase: String? = nil
        if command == .configExport && parsed.encryptExport {
            do {
                exportPassphrase = try readPassphrase(
                    prompt: "Enter encryption passphrase: ",
                    confirmPrompt: "Confirm passphrase: ",
                    fromStdin: parsed.passphraseFromStdin
                )
            } catch {
                printError(error.localizedDescription, jsonOutput: parsed.jsonOutput)
                exit(AdminCLIExitCode.error.rawValue)
            }
        }

        if command == .configImport {
            do {
                let rawPath = parsed.arguments["path"] ?? ""
                let expandedPath = (rawPath as NSString).expandingTildeInPath
                let fileData = try Data(contentsOf: URL(fileURLWithPath: expandedPath))
                let envelope: SettingsBundleEnvelope
                if isEncryptedBundle(data: fileData, filename: expandedPath) {
                    let passphrase = try readPassphrase(
                        prompt: "Enter bundle passphrase: ",
                        confirmPrompt: nil,
                        fromStdin: parsed.passphraseFromStdin
                    )
                    envelope = try SettingsBundleCodec.decryptAndVerify(encryptedData: fileData, passphrase: passphrase)
                } else {
                    envelope = try SettingsBundleCodec.decodeAndVerify(data: fileData)
                }
                let verifiedJSON = try SettingsBundleCodec.encode(envelope: envelope, prettyPrinted: false)
                guard let verifiedString = String(data: verifiedJSON, encoding: .utf8) else {
                    throw SettingsBundleError.encodingFailed("Non-UTF-8 bundle payload.")
                }
                requestArgs["bundle_json"] = verifiedString
            } catch let bundleErr as SettingsBundleError {
                printError(bundleErr.description, jsonOutput: parsed.jsonOutput)
                exit(AdminCLIExitCode.error.rawValue)
            } catch {
                printError("Failed to read bundle: \(error.localizedDescription)", jsonOutput: parsed.jsonOutput)
                exit(AdminCLIExitCode.error.rawValue)
            }
        }

        let socketPath = resolveSocketPath(override: parsed.socketPathOverride)
        let request = AdminCLIRequest(
            command: command,
            arguments: requestArgs,
            callerPID: getpid(),
            jsonOutput: parsed.jsonOutput
        )

        let response: AdminCLIResponse
        do {
            response = try sendAdminRequest(request, socketPath: socketPath)
        } catch let clientError as CLISocketClientError {
            printError(clientError.message, jsonOutput: parsed.jsonOutput)
            exit(AdminCLIExitCode.error.rawValue)
        } catch {
            printError(error.localizedDescription, jsonOutput: parsed.jsonOutput)
            exit(AdminCLIExitCode.error.rawValue)
        }

        if command == .configExport && response.exitCode == .ok && parsed.encryptExport,
           let jsonString = response.jsonPayload,
           let rawEnvData = jsonString.data(using: .utf8),
           let destination = exportDestinationPath,
           let passphrase = exportPassphrase {
            do {
                let envelope = try SettingsBundleCodec.decodeAndVerify(data: rawEnvData)
                let encrypted = try SettingsBundleCodec.encrypt(envelope: envelope, passphrase: passphrase)
                let expandedDest = (destination as NSString).expandingTildeInPath
                try encrypted.write(to: URL(fileURLWithPath: expandedDest), options: .atomic)
                _ = chmod(expandedDest, 0o600)
            } catch let bundleErr as SettingsBundleError {
                printError(bundleErr.description, jsonOutput: parsed.jsonOutput)
                exit(AdminCLIExitCode.error.rawValue)
            } catch {
                printError("Failed to write encrypted export: \(error.localizedDescription)", jsonOutput: parsed.jsonOutput)
                exit(AdminCLIExitCode.error.rawValue)
            }
        }

        if parsed.jsonOutput {
            printJSONResponse(response)
        } else {
            if response.exitCode == .ok {
                print(response.message)
            } else {
                fputs("\(response.message)\n", stderr)
            }
        }

        exit(response.exitCode.rawValue)
    }

    // MARK: - Helpers

    private enum CLISocketClientError: Error {
        case message(String)
        var message: String {
            switch self { case .message(let text): return text }
        }
    }

    private static func resolveSocketPath(override: String?) -> String {
        if let override, !override.isEmpty {
            return (override as NSString).expandingTildeInPath
        }
        if let envPath = ProcessInfo.processInfo.environment[AdminCLIProtocol.adminSocketEnvironmentKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !envPath.isEmpty {
            return (envPath as NSString).expandingTildeInPath
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/ShermanSt", isDirectory: true)
            .appendingPathComponent(AdminCLIProtocol.socketFileName, isDirectory: false)
            .path
    }

    private static func sendAdminRequest(_ request: AdminCLIRequest, socketPath: String) throws -> AdminCLIResponse {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw CLISocketClientError.message("Unable to create Unix socket.")
        }
        defer { _ = Darwin.close(fd) }

        var noSigPipe: Int32 = 1
        _ = withUnsafePointer(to: &noSigPipe) {
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, $0, socklen_t(MemoryLayout<Int32>.size))
        }

        var address = sockaddr_un()
        let pathBytes = Array(socketPath.utf8CString)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        let length = MemoryLayout<UInt8>.size + MemoryLayout<sa_family_t>.size + pathBytes.count
        guard pathBytes.count <= capacity, length <= Int(UInt8.max) else {
            throw CLISocketClientError.message("Admin socket path exceeds AF_UNIX limit.")
        }
        address.sun_len = UInt8(length)
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            for (idx, byte) in pathBytes.enumerated() {
                raw[idx] = UInt8(bitPattern: byte)
            }
        }

        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(length))
            }
        }
        guard connected == 0 else {
            let code = errno
            if code == ENOENT || code == ECONNREFUSED {
                throw CLISocketClientError.message("Sherman St is not running (admin socket unavailable at \(socketPath)). Launch Sherman St first.")
            }
            if code == EACCES || code == EPERM {
                throw CLISocketClientError.message("Permission denied connecting to Sherman St admin socket (\(socketPath)).")
            }
            throw CLISocketClientError.message("Failed to connect to Sherman St admin socket (errno=\(code)).")
        }

        let line = try AdminCLIFrameCodec.encodeRequestLine(request)
        guard writeAll(line, to: fd) else {
            throw CLISocketClientError.message("Failed to send request to Sherman St admin socket.")
        }

        guard let responseLine = readLine(from: fd, maximumBytes: AdminCLIProtocol.maximumFrameBytes) else {
            throw CLISocketClientError.message("Connection closed by Sherman St before sending a response (unauthorized peer or malformed frame).")
        }

        return try AdminCLIFrameCodec.decodeResponseLine(responseLine)
    }

    private static func isEncryptedBundle(data: Data, filename: String) -> Bool {
        if let decoded = try? SettingsBundleCodec.makeDecoder().decode(EncryptedSettingsBundle.self, from: data),
           decoded.format == EncryptedSettingsBundle.formatIdentifier {
            return true
        }
        return filename.lowercased().hasSuffix(".ssconfig.enc")
    }

    private static func readPassphrase(prompt: String, confirmPrompt: String?, fromStdin: Bool) throws -> String {
        if fromStdin {
            guard let line = Swift.readLine(strippingNewline: true), !line.isEmpty else {
                throw CLISocketClientError.message("Passphrase read from stdin was empty.")
            }
            return line
        }

        let first = try promptHiddenLine(prompt)
        guard !first.isEmpty else {
            throw CLISocketClientError.message("Passphrase must not be empty.")
        }
        if let confirmPrompt {
            let second = try promptHiddenLine(confirmPrompt)
            guard first == second else {
                throw CLISocketClientError.message("Passphrases do not match.")
            }
        }
        return first
    }

    private static func promptHiddenLine(_ prompt: String) throws -> String {
        let ttyFD = Darwin.open("/dev/tty", O_RDWR)
        let useTTY = ttyFD >= 0
        let readFD = useTTY ? ttyFD : STDIN_FILENO
        defer {
            if useTTY { _ = Darwin.close(ttyFD) }
        }

        var oldTerm = termios()
        let hasTermios = (tcgetattr(readFD, &oldTerm) == 0)
        if hasTermios {
            var noEcho = oldTerm
            noEcho.c_lflag &= ~tcflag_t(ECHO)
            _ = tcsetattr(readFD, TCSANOW, &noEcho)
        }
        defer {
            if hasTermios {
                _ = tcsetattr(readFD, TCSANOW, &oldTerm)
            }
            fputs("\n", stderr)
        }

        fputs(prompt, stderr)
        fflush(stderr)

        var bytes: [UInt8] = []
        var b: UInt8 = 0
        while true {
            let n = Darwin.read(readFD, &b, 1)
            if n < 0 {
                if errno == EINTR { continue }
                break
            }
            if n == 0 || b == 0x0A { break }
            if b != 0x0D { bytes.append(b) }
        }
        guard let str = String(bytes: bytes, encoding: .utf8) else {
            throw CLISocketClientError.message("Invalid UTF-8 passphrase input.")
        }
        return str
    }

    private static func readLine(from fd: Int32, maximumBytes: Int) -> Data? {
        var line = Data()
        var byte: UInt8 = 0
        while line.count <= maximumBytes {
            let n = Darwin.read(fd, &byte, 1)
            if n < 0 {
                if errno == EINTR { continue }
                return nil
            }
            guard n == 1 else { return nil }
            line.append(byte)
            if byte == 0x0A {
                return line
            }
        }
        return nil
    }

    private static func writeAll(_ data: Data, to fd: Int32) -> Bool {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return false }
            var offset = 0
            while offset < raw.count {
                let n = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                guard n > 0 else { return false }
                offset += n
            }
            return true
        }
    }

    private static func printError(_ message: String, jsonOutput: Bool) {
        if jsonOutput {
            let resp = AdminCLIResponse(
                requestID: "local-cli",
                exitCode: .error,
                riskClass: .readOnly,
                message: message
            )
            printJSONResponse(resp)
        } else {
            fputs("Error: \(message)\n", stderr)
        }
    }

    private static func printJSONResponse(_ response: AdminCLIResponse) {
        var dict: [String: Any] = [
            "exit_code": response.exitCode.rawValue,
            "risk_class": response.riskClass.rawValue,
            "message": response.message
        ]
        if let rawPayload = response.jsonPayload,
           let payloadData = rawPayload.data(using: .utf8),
           let parsedPayload = try? JSONSerialization.jsonObject(with: payloadData) {
            dict["data"] = parsedPayload
        }
        if let data = try? JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted, .sortedKeys]),
           let text = String(data: data, encoding: .utf8) {
            print(text)
        } else {
            print("{\"exit_code\":\(response.exitCode.rawValue)}")
        }
    }
}
