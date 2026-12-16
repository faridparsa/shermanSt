import Foundation

let arguments = CommandLine.arguments
#if DEBUG
if arguments.count == 2, arguments[1] == "--self-test-peer-control-channel" {
    let result = runMCPPeerControlClientChecks()
    print(result)
    exit(result.hasPrefix("PASS:") ? 0 : 1)
}
if arguments.count == 3, arguments[1] == "--self-test-control-client-fd",
   let descriptor = Int32(arguments[2]),
   let result = runMCPPeerControlClientRoundTrip(fileDescriptor: descriptor) {
    print(result)
    exit(0)
}
if arguments.count == 3, arguments[1] == "--self-test-stdio-forwarding-fd",
   let descriptor = Int32(arguments[2]) {
    exit(MCPStdioServer(peerSocketPath: "", mode: .tunnelPeer).runStdioForTesting(peerFD: descriptor))
}
#endif

if arguments.count == 3, arguments[1] == "--peer-socket" {
    exit(MCPStdioServer(peerSocketPath: arguments[2], mode: .tunnelPeer).run())
}

if arguments.count >= 2, arguments[1] == "--local-mode" {
    let socketPath: String
    if arguments.count == 4, arguments[2] == "--socket" {
        socketPath = arguments[3]
    } else if arguments.count == 2 {
        let appSupport = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/ShermanSt", isDirectory: true)
            .appendingPathComponent("local-mcp.sock", isDirectory: false)
        socketPath = appSupport.path
    } else {
        FileHandle.standardError.write(Data("Usage: ShermanStMCPServer --local-mode [--socket <private-unix-socket>]\n".utf8))
        exit(78)
    }
    exit(MCPStdioServer(peerSocketPath: socketPath, mode: .localStdio).run())
}

FileHandle.standardError.write(Data(
    """
    Usage:
      ShermanStMCPServer --peer-socket <private-unix-socket>
      ShermanStMCPServer --local-mode [--socket <private-unix-socket>]
    \n
    """.utf8
))
exit(78)
