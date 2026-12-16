# Scripts

Build, packaging, and verification scripts for Sherman St on macOS (`arm64`).

| Script | Description |
| :--- | :--- |
| `build-app.sh` | Compiles `ShermanSt`, `ShermanStMCPServer`, and `ShermanStGuestAgent` with `-warnings-as-errors` and assembles an ad-hoc-signed `.build/Sherman St.app` bundle. |
| `build-mcp-server.sh` | Builds the standalone `ShermanStMCPServer` stdio helper binary. |
| `package-release.sh` | Builds the Release app bundle and packages `dist/ShermanSt-v1.0.0-arm64.dmg` with its SHA-256 checksum. |
| `verify-core.sh` | Runs the `ShermanStCoreChecks` invariant suite. |
| `verify-mcp-stdio.sh` | Verifies MCP stdio discovery, ping, framing, and message-size limits without launching the macOS app or connecting a tunnel. |
