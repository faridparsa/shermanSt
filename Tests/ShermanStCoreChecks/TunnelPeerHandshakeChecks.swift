import Foundation
import ShermanStCore

func runTunnelPeerHandshakeChecks() -> Int {
    var passed = 0
    func check(_ condition: Bool, _ message: String) {
        precondition(condition, message)
        passed += 1
    }

    let hello = Data(#"{"type":"hello","version":1}"#.utf8)
    let ready = Data(#"{"type":"ready","version":1}"#.utf8)
    let newline = String(UnicodeScalar(10)!)
    check(TunnelPeerHandshake.helloLine == Data((#"{"type":"hello","version":1}"# + newline).utf8), "hello wire frame is stable and identity-free")
    check(TunnelPeerHandshake.readyLine == Data((#"{"type":"ready","version":1}"# + newline).utf8), "ready wire frame is stable and identity-free")
    check(TunnelPeerHandshake.isHello(hello), "exact hello frame is accepted")
    check(TunnelPeerHandshake.isReady(ready), "exact ready frame is accepted")
    check(!TunnelPeerHandshake.isHello(ready), "ready frame cannot be replayed as hello")
    check(!TunnelPeerHandshake.isReady(hello), "hello frame cannot be replayed as ready")
    check(!TunnelPeerHandshake.isHello(Data(#"{"type":"hello","version":2}"#.utf8)), "unsupported handshake version is rejected")
    check(!TunnelPeerHandshake.isReady(Data(#"{"type":"ready","version":true}"#.utf8)), "boolean version is rejected")
    check(!TunnelPeerHandshake.isHello(Data(#"{"type":"hello"}"#.utf8)), "missing version is rejected")
    check(!TunnelPeerHandshake.isReady(Data(#"{"type":"ready","version":1,"pid":42}"#.utf8)), "identity claims and unknown fields are rejected")
    check(!TunnelPeerHandshake.isHello(Data("{bad}".utf8)), "malformed handshake JSON is rejected")
    check(!TunnelPeerHandshake.isHello(Data(repeating: 0x61, count: TunnelPeerHandshake.maximumLineBytes + 1)), "oversized handshake line is rejected")
    check(TunnelPeerHandshake.maximumLineBytes == 4_096, "handshake parser has a fixed 4 KiB bound")
    return passed
}
