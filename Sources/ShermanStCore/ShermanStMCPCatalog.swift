import Foundation

/// Single source of truth for Sherman St's MCP protocol version, instructions,
/// and 16 active governed tool definitions (plus disabled `file.permanent_delete` policy).
///
/// Consumed by both `ShermanStMCPServer` (stdio/tunnel) and `LocalHTTPMCPServer` (loopback HTTP).
public enum ShermanStMCPCatalog {
    public static let protocolVersion = "2026-07-28"
    public static let supportedLocalProtocolVersions: Set<String> = [
        "2024-11-05",
        "2025-03-26",
        "2025-06-18",
        "2025-11-25",
        "2026-07-28"
    ]

    public static let permanentDeleteDisabledMessage =
        "file.permanent_delete is disabled in Sherman St v1.1: macOS APFS public APIs lack an atomic expected-identity unlink primitive. Use file.move_to_trash instead."

    public static let localInstructions =
        "Sherman St enforces local Mac authorization via CanonicalCommitAuthority across Local Mac, Virtual Display, Agent VM, and Remote SSH modes. Call run.start at the beginning of a user task with a clear title and the user's prompt/goal, use session.wait(seconds: 1...30) for bounded polling pauses, use bridge.push_to_target / bridge.pull_from_target to transfer files across the host <-> target boundary with local user approval, and call run.complete when finished. Sensitive file reads require an active 30-day local grant and per-secret approval; permanent deletion is disabled."

    public static let serverInfo: [String: String] = [
        "name": "Sherman St",
        "version": "1.1.0"
    ]

    public static func initializeResult(requestedVersion: String?) -> [String: Any] {
        let requested = requestedVersion ?? "2025-03-26"
        let negotiated = supportedLocalProtocolVersions.contains(requested) ? requested : "2025-03-26"
        return [
            "protocolVersion": negotiated,
            "capabilities": [
                "tools": ["listChanged": false]
            ],
            "serverInfo": serverInfo,
            "instructions": localInstructions
        ]
    }

    public static var v1ToolDefinitions: [[String: Any]] {
        [
            [
                "name": "file.list",
                "description": "List metadata (names, kinds, sizes) for a directory within the home root, Sherman St workspace/active project, or an explicitly mounted volume. Uses descriptor-pinned O_NOFOLLOW traversal and never reads file contents.",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "required": ["root_id", "path"],
                    "properties": [
                        "root_id": ["type": "string", "description": "Root identifier: 'home', 'workspace', 'project', or 'mounted-volume:<uuid>'"],
                        "path": ["type": "string", "description": "Relative path within the root ('.' for root directory; no '..' or leading '/')"]
                    ]
                ]
            ],
            [
                "name": "file.read",
                "description": "Read a regular file within an authorized root via a descriptor-pinned O_NOFOLLOW handle. Sensitive files require an active local 30-day grant and one-use per-secret disclosure approval in the Sherman St app.",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "required": ["root_id", "path"],
                    "properties": [
                        "root_id": ["type": "string", "description": "Root identifier: 'home', 'workspace', 'project', or 'mounted-volume:<uuid>'"],
                        "path": ["type": "string", "description": "Relative path to the regular file within the root"]
                    ]
                ]
            ],
            [
                "name": "file.write",
                "description": "Atomically write UTF-8 text (up to 1 MiB) to a file within an authorized root using descriptor-pinned parent validation and atomic rename. For active project run deliverables, save under 'runs/<run_folder>/artifacts/<filename>' (or 'shared/<filename>' for project-wide files).",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "required": ["root_id", "path", "content"],
                    "properties": [
                        "root_id": ["type": "string", "description": "Root identifier: 'home', 'workspace', 'project', or 'mounted-volume:<uuid>'"],
                        "path": ["type": "string", "description": "Relative path to the target file within the root (use 'runs/<run_folder>/artifacts/<filename>' for run deliverables)"],
                        "content": ["type": "string", "description": "UTF-8 file content to write (max 1 MiB)"]
                    ]
                ]
            ],
            [
                "name": "file.move_to_trash",
                "description": "Move a file or directory within an authorized root to the macOS Trash (recoverable, approval-free). Permanent deletion is intentionally disabled in v1.0.",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "required": ["root_id", "path"],
                    "properties": [
                        "root_id": ["type": "string", "description": "Root identifier: 'home', 'workspace', 'project', or 'mounted-volume:<uuid>'"],
                        "path": ["type": "string", "description": "Relative path to move to Trash"]
                    ]
                ]
            ],
            [
                "name": "app.open",
                "description": "Open a locally allowlisted macOS application (configurable in Sherman St Settings -> Apps; defaults to Finder, TextEdit, Preview, Terminal). Call run.start once at the beginning of a user task (approval-free) and run.complete when finished.",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "required": ["bundle_identifier"],
                    "properties": [
                        "bundle_identifier": [
                            "type": "string",
                            "description": "Reverse-DNS macOS bundle identifier (e.g., com.apple.finder)"
                        ]
                    ]
                ]
            ],
            [
                "name": "terminal.run",
                "description": "Run a classified command in a supervised macOS subprocess with a scrubbed environment, isolated TMPDIR, and bounded 1 MiB output. Non-routine commands require local one-use approval in Sherman St. Call run.start once at the beginning of a user task (approval-free) and run.complete when finished.",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "required": ["command"],
                    "properties": [
                        "command": ["type": "string", "description": "Command to execute"],
                        "working_directory": ["type": "string", "description": "Optional working directory path"]
                    ]
                ]
            ],
            [
                "name": "screen.capture",
                "description": "Capture a screenshot of an active macOS display via ScreenCaptureKit with Sherman St and sensitive-app windows redacted. Requires an active Supervised GUI Session. Every capture is automatically saved to the active project run's screenshots/ folder and returns its saved_path and captured_at timestamp. Call run.start at the beginning of a task and run.complete before your final reply.",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "properties": [
                        "display_id": ["type": "integer", "description": "Optional CGDirectDisplayID (defaults to primary display)"],
                        "max_width": ["type": "integer", "description": "Optional max image width in pixels (320-1920, default 1280)"],
                        "format": ["type": "string", "enum": ["jpeg", "png"], "description": "Image format (default 'jpeg')"],
                        "label": ["type": "string", "description": "Optional short slug (max 64 chars) included in the auto-saved screenshot filename"],
                        "save_path": ["type": "string", "description": "Optional relative path inside the active project (e.g., 'shared/homepage.png' or 'runs/<run>/artifacts/homepage.png') validated via O_NOFOLLOW"]
                    ]
                ]
            ],
            [
                "name": "gui.click",
                "description": "Click at global screen coordinates (x, y) via CGEvent. Requires an active Supervised GUI Session and enforces the Anti-Self-Approval hard-block on Sherman St and macOS security dialogs.",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "required": ["x", "y"],
                    "properties": [
                        "x": ["type": "number", "description": "Global Quartz X coordinate"],
                        "y": ["type": "number", "description": "Global Quartz Y coordinate"],
                        "button": ["type": "string", "enum": ["left", "right", "double"], "description": "Mouse button action (default 'left')"],
                        "modifiers": [
                            "type": "array",
                            "items": ["type": "string", "enum": ["cmd", "shift", "alt", "ctrl"]],
                            "description": "Optional modifier keys held during click"
                        ]
                    ]
                ]
            ],
            [
                "name": "gui.type",
                "description": "Type Unicode text into the frontmost non-blocked application (max 4,096 characters). Requires an active Supervised GUI Session and enforces Anti-Self-Approval + sensitive-app escalation.",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "required": ["text"],
                    "properties": [
                        "text": ["type": "string", "description": "UTF-8 text to type (1-4,096 chars)"],
                        "press_enter": ["type": "boolean", "description": "Optional: press Return after typing (default false)"]
                    ]
                ]
            ],
            [
                "name": "gui.hotkey",
                "description": "Send a keyboard shortcut (e.g., ['cmd', 'l'] or ['return']) to the frontmost non-blocked application. Destructive shortcuts (Cmd+Q, Cmd+Backspace, etc.) escalate for per-action approval.",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "required": ["keys"],
                    "properties": [
                        "keys": [
                            "type": "array",
                            "items": ["type": "string"],
                            "description": "Key sequence (1-6 key names, e.g., ['cmd', 'l'])"
                        ]
                    ]
                ]
            ],
            [
                "name": "gui.scroll",
                "description": "Scroll at global screen coordinates (x, y) via CGEvent. Requires an active Supervised GUI Session and enforces the Anti-Self-Approval hard-block.",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "required": ["x", "y", "delta_y"],
                    "properties": [
                        "x": ["type": "number", "description": "Global Quartz X coordinate"],
                        "y": ["type": "number", "description": "Global Quartz Y coordinate"],
                        "delta_x": ["type": "integer", "description": "Horizontal pixel delta (-1000 to 1000, default 0)"],
                        "delta_y": ["type": "integer", "description": "Vertical pixel delta (-1000 to 1000)"]
                    ]
                ]
            ],
            [
                "name": "run.start",
                "description": "REQUIRED AT TASK START (approval-free): Start or label the current run inside the active Sherman St project with a clear title, the user's prompt, and an optional 1-line goal summary so screenshots, logs, artifacts, and exports include the task brief.",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "required": ["title", "prompt"],
                    "properties": [
                        "title": ["type": "string", "description": "Concise run title (1-120 chars)"],
                        "prompt": ["type": "string", "description": "User prompt or task brief for this run (1-8192 chars)"],
                        "goal": ["type": "string", "description": "Optional 1-line goal summary (max 400 chars)"]
                    ]
                ]
            ],
            [
                "name": "run.complete",
                "description": "REQUIRED BEFORE FINAL REPLY (approval-free): Save the final result summary, outcome status, and key highlights onto the active run in the current Sherman St project so the user can review and export the full Prompt -> Execution -> Result record.",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "required": ["summary", "outcome"],
                    "properties": [
                        "summary": ["type": "string", "description": "Concise final result summary (1-8192 chars)"],
                        "outcome": ["type": "string", "enum": ["succeeded", "partial", "failed", "blocked"], "description": "Final run outcome"],
                        "highlights": [
                            "type": "array",
                            "items": ["type": "string"],
                            "description": "Optional key bullet points/findings (up to 12 items, max 400 chars each)"
                        ],
                        "mark_completed": ["type": "boolean", "description": "Whether to mark the run status completed (default true)"]
                    ]
                ]
            ],
            [
                "name": "bridge.push_to_target",
                "description": "Transfer a specific descriptor-pinned file from the host Mac ('workspace', 'project', or 'home') into the active Remote SSH or Agent VM pinned root after mandatory one-use local user approval bound to exact file SHA-256 and target path.",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "required": ["source_root", "relative_path", "target_path", "purpose"],
                    "properties": [
                        "source_root": ["type": "string", "enum": ["workspace", "project", "home"], "description": "Host Mac source root"],
                        "relative_path": ["type": "string", "description": "Relative path on host Mac inside source_root (no '..' or leading '/')"],
                        "target_path": ["type": "string", "description": "Relative destination path inside the target's pinned root (no '..' or leading '/')"],
                        "purpose": ["type": "string", "description": "Human-readable reason shown in the local approval card (1-512 chars)"]
                    ]
                ]
            ],
            [
                "name": "bridge.pull_from_target",
                "description": "Pull a specific descriptor-pinned file from the active Remote SSH or Agent VM pinned root into the host Mac ('workspace' or 'project') after mandatory one-use local user approval and SHA-256 verification.",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "required": ["target_path", "destination_root", "relative_path", "purpose"],
                    "properties": [
                        "target_path": ["type": "string", "description": "Relative path inside the target's pinned root (no '..' or leading '/')"],
                        "destination_root": ["type": "string", "enum": ["workspace", "project"], "description": "Host Mac destination root"],
                        "relative_path": ["type": "string", "description": "Relative destination path inside destination_root (no '..' or leading '/')"],
                        "purpose": ["type": "string", "description": "Human-readable reason shown in the local approval card (1-512 chars)"]
                    ]
                ]
            ],
            [
                "name": "session.wait",
                "description": "Read-only, approval-free bounded wait (1-30 seconds) for long-running downloads, installs, or builds instead of invoking shell sleep commands.",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "required": ["seconds"],
                    "properties": [
                        "seconds": ["type": "integer", "description": "Number of seconds to wait cleanly (1 to 30)"]
                    ]
                ]
            ]
        ]
    }
}
