import Foundation

/// Single source of truth for Sherman St's MCP protocol version, instructions,
/// and 40 active governed tool definitions (plus disabled `file.permanent_delete` policy).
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
        "Sherman St enforces local Mac authorization via CanonicalCommitAuthority across Local Mac, Virtual Display, Agent VM, and Remote SSH modes. All governed tools automatically route to the active execution target reported in execution_context.target_mode: when target_mode is 'remote_ssh' or 'agent_vm', terminal.run executes shell commands directly on that remote SSH host or VM (no separate ssh.exec tool is needed), and file.*/screen.capture/gui.* also target that active host or VM. Call run.start at the beginning of a user task with a clear title and the user's prompt/goal, use session.wait(seconds: 1...30) for bounded polling pauses, use bridge.push_to_target / bridge.pull_from_target to transfer files across the host <-> target boundary with local user approval, and call run.complete when finished. Sensitive file reads require an active 30-day local grant and per-secret approval; permanent deletion is disabled."

    public static let serverInfo: [String: String] = [
        "name": "Sherman St",
        "version": "1.2.0"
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
                "description": "List metadata (names, kinds, sizes) for a directory. In Remote SSH or Agent VM mode, root_id='target' lists the connected target's pinned workspace while root_id='project' always accesses the Mac's active Sherman St project (shared/ and runs/<run>/artifacts/). Uses descriptor-pinned O_NOFOLLOW traversal and never reads file contents.",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "required": ["root_id", "path"],
                    "properties": [
                        "root_id": ["type": "string", "description": "Root identifier from target.list -> authorized_roots: 'target' (active Remote SSH/VM pinned root), 'project' (Mac's active Sherman St project), 'home', 'workspace', 'folder:<id>', or 'mounted-volume:<uuid>'"],
                        "path": ["type": "string", "description": "Relative path within the root ('.' for root directory; no '..' or leading '/')"]
                    ]
                ]
            ],
            [
                "name": "file.read",
                "description": "Read a regular file within an authorized root via a descriptor-pinned O_NOFOLLOW handle (supports utf8 or base64 encoding and chunked offset/length up to 4 MiB per call). In Remote SSH or Agent VM mode, root_id='target' reads from the remote target while root_id='project' reads from the Mac's active Sherman St project. Sensitive files require an active local 30-day grant and one-use per-secret disclosure approval in the Sherman St app.",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "required": ["root_id", "path"],
                    "properties": [
                        "root_id": ["type": "string", "description": "Root identifier from target.list -> authorized_roots: 'target' (active Remote SSH/VM pinned root), 'project' (Mac's active Sherman St project), 'home', 'workspace', 'folder:<id>', or 'mounted-volume:<uuid>'"],
                        "path": ["type": "string", "description": "Relative path to the regular file within the root"],
                        "encoding": ["type": "string", "enum": ["utf8", "base64"], "description": "Optional output encoding ('utf8' default; use 'base64' for binary chunks)"],
                        "offset": ["type": "integer", "description": "Optional byte offset for chunked reads (default 0)"],
                        "length": ["type": "integer", "description": "Optional max bytes to read per call (1 to 4,194,304; default 1,048,576)"]
                    ]
                ]
            ],
            [
                "name": "file.write",
                "description": "Atomically write UTF-8 or base64-decoded content (up to 4 MiB per call) to a file within an authorized root using descriptor-pinned parent validation. Supports mode='overwrite'|'append'|'create_exclusive'. Always use root_id='project' with 'runs/<run_folder>/artifacts/<filename>' or 'shared/<filename>' to save reports and run deliverables on the Mac; use root_id='target' on Remote SSH/VM.",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "required": ["root_id", "path", "content"],
                    "properties": [
                        "root_id": ["type": "string", "description": "Root identifier from target.list -> authorized_roots: 'project' (Mac's active Sherman St project for reports/deliverables), 'target' (active Remote SSH/VM pinned root), 'home', 'workspace', 'folder:<id>', or 'mounted-volume:<uuid>'"],
                        "path": ["type": "string", "description": "Relative path to the target file within the root (use 'runs/<run_folder>/artifacts/<filename>' or 'shared/<filename>' for project deliverables)"],
                        "content": ["type": "string", "description": "File content (UTF-8 string or base64-encoded bytes when encoding='base64', max 4 MiB decoded)"],
                        "encoding": ["type": "string", "enum": ["utf8", "base64"], "description": "Optional input encoding (default 'utf8')"],
                        "mode": ["type": "string", "enum": ["overwrite", "append", "create_exclusive"], "description": "Optional write mode (default 'overwrite')"]
                    ]
                ]
            ],
            [
                "name": "file.move_to_trash",
                "description": "Move a file or directory within an authorized root to Trash (macOS Trash for host/'project', or .shermanst-trash on Remote SSH/VM 'target'). Permanent deletion is intentionally disabled.",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "required": ["root_id", "path"],
                    "properties": [
                        "root_id": ["type": "string", "description": "Root identifier from target.list -> authorized_roots: 'target', 'project', 'home', 'workspace', 'folder:<id>', or 'mounted-volume:<uuid>'"],
                        "path": ["type": "string", "description": "Relative path to move to Trash"]
                    ]
                ]
            ],
            [
                "name": "app.open",
                "description": "Open an application on the active execution target (allowlisted macOS bundle ID on Local Mac / Virtual Display / macOS Remote SSH, or executable name on Linux/Windows Agent VM or Remote SSH). Call run.start once at the beginning of a user task (approval-free) and run.complete when finished.",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "required": ["bundle_identifier"],
                    "properties": [
                        "bundle_identifier": [
                            "type": "string",
                            "description": "Reverse-DNS macOS bundle identifier (e.g., com.apple.finder) or executable name on Linux/Windows targets"
                        ]
                    ]
                ]
            ],
            [
                "name": "terminal.run",
                "description": "Run a classified shell command on the active execution target: automatically executes over SSH on the connected Remote SSH host when target_mode is 'remote_ssh' (Linux/macOS/Windows), inside the Agent VM when 'agent_vm', or in a supervised local macOS subprocess when 'host_mac'/'virtual_display', with a scrubbed environment and bounded 1 MiB output. Non-routine commands require local one-use approval in Sherman St. Call run.start once at the beginning of a user task (approval-free) and run.complete when finished.",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "required": ["command"],
                    "properties": [
                        "command": ["type": "string", "description": "Shell command to execute on the active execution target (max 16,384 characters; for longer scripts write/push a script file and execute it)"],
                        "working_directory": ["type": "string", "description": "Optional working directory path on the active target"],
                        "idempotency_key": ["type": "string", "description": "Optional caller-supplied correlation/idempotency key (max 128 chars) recorded in trace metadata"]
                    ]
                ]
            ],
            [
                "name": "terminal.cancel",
                "description": "Cancel an active or long-running terminal.run operation on the host or remote target by operation_id (sends SIGTERM/SIGKILL to the target process group).",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "required": ["operation_id"],
                    "properties": [
                        "operation_id": ["type": "string", "description": "The operation_id / request_id returned or tracked for an in-flight terminal.run call"]
                    ]
                ]
            ],
            [
                "name": "screen.capture",
                "description": "Capture a screenshot (full display or cropped region/zoom, with optional coordinate grid overlay) of the active execution target with Sherman St and sensitive-app windows redacted. Accepts optional resolution ('low' | 'medium' | 'high' | 'native') or max_width (320-3840) for output-only scaling without changing OS display settings. Always returns logical_width, logical_height, scale_factor, image_width, image_height, capture_id, saved_path, and captured_at so gui.click coordinates remain strictly in logical screen coordinates. Requires an active Supervised GUI Session.",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "properties": [
                        "display_id": ["type": "integer", "description": "Optional CGDirectDisplayID (defaults to active target display)"],
                        "max_width": ["type": "integer", "description": "Optional max image width in pixels (320-3840, default 1280). Output scaling only."],
                        "resolution": ["type": "string", "enum": ["low", "medium", "high", "native"], "description": "Optional resolution preset: 'low' (640px), 'medium' (1280px, default), 'high' (1920px), or 'native' (up to 3840px). Output scaling only; never alters OS display mode."],
                        "format": ["type": "string", "enum": ["jpeg", "png"], "description": "Image format (default 'jpeg')"],
                        "label": ["type": "string", "description": "Optional short slug (max 64 chars) included in the auto-saved screenshot filename"],
                        "save_path": ["type": "string", "description": "Optional relative path inside the active project (e.g., 'shared/homepage.png' or 'runs/<run>/artifacts/homepage.png') validated via O_NOFOLLOW"],
                        "region": [
                            "type": "object",
                            "additionalProperties": false,
                            "required": ["x", "y", "width", "height"],
                            "properties": [
                                "x": ["type": "number"],
                                "y": ["type": "number"],
                                "width": ["type": "number"],
                                "height": ["type": "number"]
                            ],
                            "description": "Optional logical screen sub-rectangle {x, y, width, height} to crop cleanly"
                        ],
                        "zoom": ["type": "number", "description": "Optional crop zoom scale factor (1.0-4.0), still bounded by max_width"],
                        "grid_overlay": ["type": "boolean", "description": "Optional: draw logical coordinate grid tick labels onto the captured image (default false)"]
                    ]
                ]
            ],
            [
                "name": "gui.click",
                "description": "Click at coordinates (x, y) on the active execution target and return structured post-action feedback (focused_element, window_activated, pixel_delta_ratio, effect_hint). Supports 'logical', 'image' (pinned via capture_id when supplied), or 'normalized_1000' coordinates, plus optional display_generation and auto_click_through.",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "required": ["x", "y"],
                    "properties": [
                        "x": ["type": "number", "description": "Target X coordinate (logical px, screenshot image px, or 0-1000 normalized depending on coordinate_space)"],
                        "y": ["type": "number", "description": "Target Y coordinate (logical px, screenshot image px, or 0-1000 normalized depending on coordinate_space)"],
                        "coordinate_space": ["type": "string", "enum": ["logical", "image", "normalized_1000"], "description": "Optional coordinate space: 'logical' (default), 'image' (scaled from capture_id or latest capture), or 'normalized_1000' (0..1000)"],
                        "capture_id": ["type": "string", "description": "Optional capture_id from screen.capture to pin image/region coordinate scaling"],
                        "display_generation": ["type": "integer", "description": "Optional monotonic display_generation from screen.capture to prevent stale-screen clicks"],
                        "button": ["type": "string", "enum": ["left", "right", "middle", "double", "triple"], "description": "Mouse button action (default 'left')"],
                        "auto_click_through": ["type": "boolean", "description": "Optional: if the first click only activates an inactive window, wait ~80ms and deliver a second click at the same point (default false)"],
                        "modifiers": [
                            "type": "array",
                            "items": ["type": "string", "enum": ["cmd", "shift", "alt", "ctrl"]],
                            "description": "Optional modifier keys held during click"
                        ]
                    ]
                ]
            ],
            [
                "name": "gui.drag",
                "description": "Press, drag smoothly across start/end or multi-waypoint points (linear or Catmull-Rom smooth interpolation), and release on the active execution target. Accepts either {start_x, start_y, end_x, end_y} or points ([{x, y}], 2..64 waypoints) plus optional capture_id and display_generation.",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "properties": [
                        "start_x": ["type": "number", "description": "Drag start X coordinate (when points is omitted)"],
                        "start_y": ["type": "number", "description": "Drag start Y coordinate (when points is omitted)"],
                        "end_x": ["type": "number", "description": "Drag end X coordinate (when points is omitted)"],
                        "end_y": ["type": "number", "description": "Drag end Y coordinate (when points is omitted)"],
                        "points": [
                            "type": "array",
                            "items": [
                                "type": "object",
                                "additionalProperties": false,
                                "required": ["x", "y"],
                                "properties": [
                                    "x": ["type": "number"],
                                    "y": ["type": "number"]
                                ]
                            ],
                            "description": "Multi-waypoint drag path [{x, y}] (2-64 waypoints); overrides start_x/start_y/end_x/end_y"
                        ],
                        "interpolation": ["type": "string", "enum": ["linear", "smooth"], "description": "Waypoint interpolation mode: 'linear' (default) or 'smooth' (Catmull-Rom spline)"],
                        "button": ["type": "string", "enum": ["left", "right"], "description": "Mouse button held during drag (default 'left')"],
                        "duration_ms": ["type": "integer", "description": "Drag duration in milliseconds (50-3000, default 300)"],
                        "coordinate_space": ["type": "string", "enum": ["logical", "image", "normalized_1000"], "description": "Optional coordinate space: 'logical' (default), 'image', or 'normalized_1000' (0..1000)"],
                        "capture_id": ["type": "string", "description": "Optional capture_id from screen.capture to pin image/region coordinate scaling"],
                        "display_generation": ["type": "integer", "description": "Optional monotonic display_generation from screen.capture to prevent stale-screen drags"]
                    ]
                ]
            ],
            [
                "name": "gui.type",
                "description": "Type Unicode text (up to 65,536 chars via transient isolated pasteboard chunking for large payloads) into the active execution target and return structured post-action feedback (focused_element, effect_hint). Requires an active Supervised GUI Session and enforces Anti-Self-Approval + sensitive-app escalation.",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "required": ["text"],
                    "properties": [
                        "text": ["type": "string", "description": "UTF-8 text to type (1-65,536 chars)"],
                        "press_enter": ["type": "boolean", "description": "Optional: press Return after typing (default false)"]
                    ]
                ]
            ],
            [
                "name": "gui.hotkey",
                "description": "Send a keyboard shortcut (e.g., ['cmd', 'l'] or ['return']) to the active execution target and return post-action focus feedback. Destructive shortcuts escalate for per-action approval.",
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
                "description": "Scroll at coordinates (x, y) on the active execution target. Explicit sign convention: delta_y < 0 scrolls DOWN (content moves up), delta_y > 0 scrolls UP; delta_x < 0 scrolls RIGHT, delta_x > 0 scrolls LEFT. Or pass convenience parameters direction ('up'|'down'|'left'|'right') and amount (1..100, default 5). Returns structured post-action feedback.",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "required": ["x", "y"],
                    "properties": [
                        "x": ["type": "number", "description": "Target X coordinate (logical px, screenshot image px, or 0-1000 normalized depending on coordinate_space)"],
                        "y": ["type": "number", "description": "Target Y coordinate (logical px, screenshot image px, or 0-1000 normalized depending on coordinate_space)"],
                        "coordinate_space": ["type": "string", "enum": ["logical", "image", "normalized_1000"], "description": "Optional coordinate space: 'logical' (default), 'image' (scaled from capture_id or latest capture), or 'normalized_1000' (0..1000)"],
                        "capture_id": ["type": "string", "description": "Optional capture_id from screen.capture to pin image/region coordinate scaling"],
                        "display_generation": ["type": "integer", "description": "Optional monotonic display_generation from screen.capture to prevent stale-screen scrolls"],
                        "delta_x": ["type": "integer", "description": "Horizontal pixel delta (-1000 to 1000; <0 scrolls RIGHT, >0 scrolls LEFT; default 0)"],
                        "delta_y": ["type": "integer", "description": "Vertical pixel delta (-1000 to 1000; <0 scrolls DOWN, >0 scrolls UP). Required unless 'direction' is set."],
                        "direction": ["type": "string", "enum": ["up", "down", "left", "right"], "description": "Optional scroll direction sugar translated cleanly into signed deltas"],
                        "amount": ["type": "integer", "description": "Optional scroll magnitude (1-100, default 5) used with 'direction'"]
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
                "description": "Transfer a descriptor-pinned file or directory (when recursive=true) from the host Mac ('workspace', 'project', or 'home') into the active Remote SSH or Agent VM pinned root after mandatory one-use local user approval bound to exact SHA-256 and target path.",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "required": ["source_root", "relative_path", "target_path", "purpose"],
                    "properties": [
                        "source_root": ["type": "string", "enum": ["workspace", "project", "home"], "description": "Host Mac source root"],
                        "relative_path": ["type": "string", "description": "Relative file or directory path on host Mac inside source_root (no '..' or leading '/')"],
                        "target_path": ["type": "string", "description": "Relative destination path inside the target's pinned root (no '..' or leading '/')"],
                        "purpose": ["type": "string", "description": "Human-readable reason shown in the local approval card (1-512 chars)"],
                        "idempotency_key": ["type": "string", "description": "Optional caller-supplied idempotency key (max 128 chars)"],
                        "recursive": ["type": "boolean", "description": "Optional: recursively archive and sync a directory via SHA-256 verified .tar.gz (default false)"],
                        "exclude_patterns": ["type": "array", "items": ["type": "string"], "description": "Optional glob patterns to exclude when recursive=true"],
                        "max_total_bytes": ["type": "integer", "description": "Optional maximum total transfer budget in bytes (default 64 MiB, max 256 MiB)"]
                    ]
                ]
            ],
            [
                "name": "bridge.pull_from_target",
                "description": "Pull a descriptor-pinned file or directory (when recursive=true) from the active Remote SSH or Agent VM pinned root into the host Mac ('workspace' or 'project') after mandatory one-use local user approval and SHA-256 verification.",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "required": ["target_path", "destination_root", "relative_path", "purpose"],
                    "properties": [
                        "target_path": ["type": "string", "description": "Relative file or directory path inside the target's pinned root (no '..' or leading '/')"],
                        "destination_root": ["type": "string", "enum": ["workspace", "project"], "description": "Host Mac destination root"],
                        "relative_path": ["type": "string", "description": "Relative destination path inside destination_root (no '..' or leading '/')"],
                        "purpose": ["type": "string", "description": "Human-readable reason shown in the local approval card (1-512 chars)"],
                        "idempotency_key": ["type": "string", "description": "Optional caller-supplied idempotency key (max 128 chars)"],
                        "recursive": ["type": "boolean", "description": "Optional: recursively archive and pull a directory via SHA-256 verified .tar.gz (default false)"],
                        "exclude_patterns": ["type": "array", "items": ["type": "string"], "description": "Optional glob patterns to exclude when recursive=true"],
                        "max_total_bytes": ["type": "integer", "description": "Optional maximum total transfer budget in bytes (default 64 MiB, max 256 MiB)"]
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
            ],
            [
                "name": "target.list",
                "description": "List destinations allowed for this AI connection, the currently active target_id, whether target routing is pinned or multi_target, and each destination's authorized_roots (including 'project', 'home', 'workspace', granted 'folder:<id>' folders, and 'mounted-volume:<uuid>' drives).",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "properties": [String: Any]()
                ]
            ],
            [
                "name": "target.select",
                "description": "Switch this AI connection's active target destination (only allowed in multi_target mode when target_id is in this connection's allowlist). Switching targets immediately swaps permissions, projects, and active approvals to the selected (Connection, Target) profile.",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "required": ["target_id"],
                    "properties": [
                        "target_id": ["type": "string", "description": "Target identifier returned by target.list (e.g., 'localMac:host', 'virtualDisplay:host', 'agentVM:<uuid>', or 'remoteSSH:<id>')"]
                    ]
                ]
            ],
            [
                "name": "gui.inspect",
                "description": "Inspect the live macOS Accessibility UI hierarchy of an allowlisted/bound application and return a short-lived snapshot_id + interactive elements with stable element_ids and bounds. Sherman St and sensitive apps are excluded; AXSecureTextField values are strictly redacted.",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "properties": [
                        "app_bundle_id": ["type": "string", "description": "Optional allowlisted application bundle ID (defaults to bound or frontmost non-Sherman-St app)"],
                        "window_title": ["type": "string", "description": "Optional substring filter on window title"],
                        "max_depth": ["type": "integer", "description": "Optional AX tree traversal depth (1-10, default 5)"],
                        "max_elements": ["type": "integer", "description": "Optional maximum elements returned (1-300, default 120)"],
                        "interactive_only": ["type": "boolean", "description": "Optional: filter to interactive/editable controls (default true)"],
                        "region": [
                            "type": "object",
                            "additionalProperties": false,
                            "required": ["x", "y", "width", "height"],
                            "properties": [
                                "x": ["type": "number"],
                                "y": ["type": "number"],
                                "width": ["type": "number"],
                                "height": ["type": "number"]
                            ],
                            "description": "Optional logical screen sub-rect filter {x, y, width, height}"
                        ]
                    ]
                ]
            ],
            [
                "name": "gui.click_element",
                "description": "Click or press a semantic UI element by {snapshot_id, element_id} or selector ({role, title_contains, label_contains, index}). Prefers native AXPress when button=='left' and falls back cleanly to isolated center click if requested. Returns GUIActionFeedback.",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "properties": [
                        "element_id": ["type": "string", "description": "Element ID from gui.inspect"],
                        "snapshot_id": ["type": "string", "description": "Snapshot ID from gui.inspect"],
                        "selector": [
                            "type": "object",
                            "additionalProperties": false,
                            "properties": [
                                "role": ["type": "string"],
                                "title_contains": ["type": "string"],
                                "label_contains": ["type": "string"],
                                "index": ["type": "integer"]
                            ],
                            "description": "Optional fallback selector if element_id is omitted"
                        ],
                        "button": ["type": "string", "enum": ["left", "right", "double"], "description": "Mouse button action (default 'left')"],
                        "fallback_to_center_click": ["type": "boolean", "description": "Whether to click element center coordinates if AXPress is unavailable (default true)"]
                    ]
                ]
            ],
            [
                "name": "gui.type_element",
                "description": "Focus a semantic UI element (by element_id/snapshot_id or selector), optionally clear existing text, type up to 65,536 chars, and return verified focused_element and value_length feedback.",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "required": ["text"],
                    "properties": [
                        "element_id": ["type": "string", "description": "Element ID from gui.inspect"],
                        "snapshot_id": ["type": "string", "description": "Snapshot ID from gui.inspect"],
                        "selector": [
                            "type": "object",
                            "additionalProperties": false,
                            "properties": [
                                "role": ["type": "string"],
                                "title_contains": ["type": "string"],
                                "label_contains": ["type": "string"],
                                "index": ["type": "integer"]
                            ],
                            "description": "Optional selector if element_id is omitted"
                        ],
                        "text": ["type": "string", "description": "UTF-8 text to enter (1-65,536 chars)"],
                        "clear_first": ["type": "boolean", "description": "Optional: clear existing field value before typing (default false)"],
                        "press_enter": ["type": "boolean", "description": "Optional: press Return after typing (default false)"]
                    ]
                ]
            ],
            [
                "name": "screen.ocr",
                "description": "Run on-device Apple Vision text recognition on the active target display or sub-region after sensitive-window redaction, returning capture_id and recognized text blocks with logical screen bounds.",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "properties": [
                        "display_id": ["type": "integer", "description": "Optional CGDirectDisplayID"],
                        "region": [
                            "type": "object",
                            "additionalProperties": false,
                            "required": ["x", "y", "width", "height"],
                            "properties": [
                                "x": ["type": "number"],
                                "y": ["type": "number"],
                                "width": ["type": "number"],
                                "height": ["type": "number"]
                            ],
                            "description": "Optional logical screen sub-rect {x, y, width, height}"
                        ],
                        "recognition_level": ["type": "string", "enum": ["fast", "accurate"], "description": "Vision recognition accuracy mode (default 'accurate')"],
                        "languages": [
                            "type": "array",
                            "items": ["type": "string"],
                            "description": "Optional BCP-47 language codes"
                        ]
                    ]
                ]
            ],
            [
                "name": "screen.wait_for",
                "description": "Wait until an on-screen condition is satisfied ('text', 'element', 'pixel_change', or 'window_title') up to timeout_seconds (default 10, max 30), respecting session pause and kill-switch.",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "required": ["condition"],
                    "properties": [
                        "condition": ["type": "string", "enum": ["text", "element", "pixel_change", "window_title"], "description": "Condition to wait for"],
                        "query": ["type": "string", "description": "Substring or pattern query (for 'text', 'element', or 'window_title')"],
                        "region": [
                            "type": "object",
                            "additionalProperties": false,
                            "required": ["x", "y", "width", "height"],
                            "properties": [
                                "x": ["type": "number"],
                                "y": ["type": "number"],
                                "width": ["type": "number"],
                                "height": ["type": "number"]
                            ],
                            "description": "Optional logical screen sub-rect {x, y, width, height}"
                        ],
                        "timeout_seconds": ["type": "number", "description": "Max wait seconds (0.5-30, default 10)"],
                        "poll_interval_ms": ["type": "integer", "description": "Polling interval in milliseconds (200-5000, default 400)"]
                    ]
                ]
            ],
            [
                "name": "app.list",
                "description": "List running regular applications with bundle_identifier, name, pid, allowlist status, sensitive classification, frontmost flag, and display placement for the active scope.",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "properties": [String: Any]()
                ]
            ],
            [
                "name": "app.quit",
                "description": "Quit an allowlisted application by bundle_identifier. Requires app to be allowlisted for this scope; escalates for approval if not bound or when force==true. Hard-blocks Sherman St, Finder, Dock, and macOS system daemons.",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "required": ["bundle_identifier"],
                    "properties": [
                        "bundle_identifier": ["type": "string", "description": "Reverse-DNS bundle identifier of the running application"],
                        "force": ["type": "boolean", "description": "Force termination if graceful quit is declined (default false)"]
                    ]
                ]
            ],
            [
                "name": "window.list",
                "description": "List on-screen windows (and optionally minimized windows) excluding Sherman St itself and redacting window titles of sensitive applications.",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "properties": [
                        "app_bundle_id": ["type": "string", "description": "Optional filter by application bundle identifier"],
                        "include_minimized": ["type": "boolean", "description": "Optional: include minimized windows (default false)"]
                    ]
                ]
            ],
            [
                "name": "window.focus",
                "description": "Focus/raise an allowlisted application window by window_id or app_bundle_id (+ optional title_contains).",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "properties": [
                        "window_id": ["type": "integer", "description": "Optional CGWindowID from window.list"],
                        "app_bundle_id": ["type": "string", "description": "Application bundle identifier"],
                        "title_contains": ["type": "string", "description": "Optional window title substring filter"]
                    ]
                ]
            ],
            [
                "name": "window.move",
                "description": "Move an allowlisted application window to explicit coordinates {x, y} or destination ('local' | 'virtual_display').",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "properties": [
                        "window_id": ["type": "integer", "description": "Optional CGWindowID from window.list"],
                        "app_bundle_id": ["type": "string", "description": "Application bundle identifier"],
                        "title_contains": ["type": "string", "description": "Optional window title substring filter"],
                        "x": ["type": "number", "description": "Target global X coordinate (when destination is omitted)"],
                        "y": ["type": "number", "description": "Target global Y coordinate (when destination is omitted)"],
                        "destination": ["type": "string", "enum": ["local", "virtual_display"], "description": "Optional destination display ('local' or 'virtual_display')"]
                    ]
                ]
            ],
            [
                "name": "window.resize",
                "description": "Resize an allowlisted application window cleanly clamped within display bounds.",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "required": ["width", "height"],
                    "properties": [
                        "window_id": ["type": "integer", "description": "Optional CGWindowID from window.list"],
                        "app_bundle_id": ["type": "string", "description": "Application bundle identifier"],
                        "title_contains": ["type": "string", "description": "Optional window title substring filter"],
                        "width": ["type": "number", "description": "Target width in logical pixels (100-7680)"],
                        "height": ["type": "number", "description": "Target height in logical pixels (100-4320)"]
                    ]
                ]
            ],
            [
                "name": "window.minimize",
                "description": "Minimize or un-minimize an allowlisted application window.",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "properties": [
                        "window_id": ["type": "integer", "description": "Optional CGWindowID from window.list"],
                        "app_bundle_id": ["type": "string", "description": "Application bundle identifier"],
                        "title_contains": ["type": "string", "description": "Optional window title substring filter"],
                        "minimized": ["type": "boolean", "description": "True to minimize, false to restore (default true)"]
                    ]
                ]
            ],
            [
                "name": "gui.move",
                "description": "Move/hover the isolated pointer at coordinates (x, y) without clicking, supporting optional dwell_ms (0-3000) for tooltips and CSS :hover menus.",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "required": ["x", "y"],
                    "properties": [
                        "x": ["type": "number"],
                        "y": ["type": "number"],
                        "dwell_ms": ["type": "integer", "description": "Optional hover settle duration in ms (0-3000, default 0)"],
                        "coordinate_space": ["type": "string", "enum": ["logical", "image", "normalized_1000"]],
                        "capture_id": ["type": "string"],
                        "display_generation": ["type": "integer"]
                    ]
                ]
            ],
            [
                "name": "gui.mouse_down",
                "description": "Press and hold a mouse button at (x, y) tracked by IsolatedInputHoldTracker with guaranteed auto-release on timeout (default 15s, max 30s), pause, stop, or emergency kill-switch.",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "required": ["x", "y"],
                    "properties": [
                        "x": ["type": "number"],
                        "y": ["type": "number"],
                        "button": ["type": "string", "enum": ["left", "right", "middle"]],
                        "modifiers": [
                            "type": "array",
                            "items": ["type": "string", "enum": ["cmd", "shift", "alt", "ctrl"]]
                        ],
                        "max_hold_seconds": ["type": "number", "description": "Bounded auto-release safety timeout in seconds (0.1-30, default 15)"],
                        "coordinate_space": ["type": "string", "enum": ["logical", "image", "normalized_1000"]],
                        "capture_id": ["type": "string"],
                        "display_generation": ["type": "integer"]
                    ]
                ]
            ],
            [
                "name": "gui.mouse_up",
                "description": "Release a previously pressed mouse button at (x, y).",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "required": ["x", "y"],
                    "properties": [
                        "x": ["type": "number"],
                        "y": ["type": "number"],
                        "button": ["type": "string", "enum": ["left", "right", "middle"]],
                        "modifiers": [
                            "type": "array",
                            "items": ["type": "string", "enum": ["cmd", "shift", "alt", "ctrl"]]
                        ],
                        "coordinate_space": ["type": "string", "enum": ["logical", "image", "normalized_1000"]],
                        "capture_id": ["type": "string"],
                        "display_generation": ["type": "integer"]
                    ]
                ]
            ],
            [
                "name": "gui.key_down",
                "description": "Press and hold a keyboard key or modifier tracked by IsolatedInputHoldTracker with guaranteed auto-release on timeout (default 15s, max 30s), pause, stop, or kill-switch.",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "required": ["key"],
                    "properties": [
                        "key": ["type": "string", "description": "Modifier or named key (e.g., 'shift', 'cmd', 'space', 'a')"],
                        "max_hold_seconds": ["type": "number", "description": "Bounded auto-release safety timeout in seconds (0.1-30, default 15)"]
                    ]
                ]
            ],
            [
                "name": "gui.key_up",
                "description": "Release a previously held keyboard key or modifier.",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "required": ["key"],
                    "properties": [
                        "key": ["type": "string", "description": "Modifier or named key to release"]
                    ]
                ]
            ],
            [
                "name": "gui.cursor",
                "description": "Read-only query of current pointer location, active display_id, whether it is over the Virtual Display, and sanitized window under the cursor (redacting Sherman St/sensitive titles).",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "properties": [String: Any]()
                ]
            ],
            [
                "name": "clipboard.read",
                "description": "Read UTF-8 text from either Sherman St's isolated per-(Connection x Target) agent clipboard (scope='agent', default — never touches your personal macOS clipboard) or the user's host clipboard (scope='host', requiring explicit local approval).",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "properties": [
                        "scope": ["type": "string", "enum": ["agent", "host"], "description": "Clipboard scope: 'agent' (isolated per-session memory, default) or 'host' (explicitly approved macOS pasteboard)"]
                    ]
                ]
            ],
            [
                "name": "clipboard.write",
                "description": "Write UTF-8 text (up to 65,536 chars) into Sherman St's isolated per-(Connection x Target) agent clipboard (scope='agent', default) or the user's host clipboard (scope='host', requiring explicit local approval).",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "required": ["text"],
                    "properties": [
                        "text": ["type": "string", "description": "UTF-8 text to store (1-65,536 chars)"],
                        "scope": ["type": "string", "enum": ["agent", "host"], "description": "Clipboard scope: 'agent' (isolated per-session memory, default) or 'host' (explicitly approved macOS pasteboard)"]
                    ]
                ]
            ],
            [
                "name": "browser.navigate",
                "description": "Navigate or manage tabs in an allowlisted browser (Safari Apple Events or Chrome/Chromium loopback CDP). Blocks non-HTTP(S) schemes and denied auth/password/banking domains by default.",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "properties": [
                        "action": ["type": "string", "enum": ["goto", "back", "forward", "reload", "list_tabs", "switch_tab", "new_tab"], "description": "Navigation action (default 'goto')"],
                        "url": ["type": "string", "description": "HTTP/HTTPS URL (required for action='goto', optional for 'new_tab')"],
                        "tab_id": ["type": "string", "description": "Target tab identifier returned by list_tabs (required for action='switch_tab')"],
                        "browser": ["type": "string", "enum": ["auto", "safari", "chrome", "chromium"], "description": "Target browser transport (default 'auto')"]
                    ]
                ]
            ],
            [
                "name": "browser.read_dom",
                "description": "Inspect structured interactive elements (returning short-lived ref_ids e1..eN + bounds), visible text, or HTML excerpt from the active browser tab. Blocks denied domains and redacts password/credit-card field values.",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "properties": [
                        "mode": ["type": "string", "enum": ["interactive", "text", "html_excerpt"], "description": "DOM extraction mode (default 'interactive')"],
                        "selector": ["type": "string", "description": "Optional root CSS selector to scope extraction"],
                        "max_elements": ["type": "integer", "description": "Optional max interactive elements (1-300, default 150)"],
                        "max_chars": ["type": "integer", "description": "Optional max text/HTML chars (256-64,000, default 16,000)"],
                        "browser": ["type": "string", "enum": ["auto", "safari", "chrome", "chromium"], "description": "Target browser transport (default 'auto')"]
                    ]
                ]
            ],
            [
                "name": "browser.click",
                "description": "Click a DOM element in the active browser tab by ref_id (from browser.read_dom), CSS selector, or accessible text_contains. Fails closed on denied domains.",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "properties": [
                        "ref_id": ["type": "string", "description": "Short-lived element ref ID from browser.read_dom (e.g., 'e1')"],
                        "snapshot_id": ["type": "string", "description": "Optional snapshot_id returned by browser.read_dom"],
                        "selector": ["type": "string", "description": "Optional CSS selector"],
                        "text_contains": ["type": "string", "description": "Optional visible text substring match"],
                        "browser": ["type": "string", "enum": ["auto", "safari", "chrome", "chromium"], "description": "Target browser transport (default 'auto')"]
                    ]
                ]
            ],
            [
                "name": "browser.fill",
                "description": "Focus and fill a browser input, textarea, or contenteditable element (dispatching input/change events) by ref_id or CSS selector, optionally submitting. Secret values are redacted in trace logs.",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "required": ["value"],
                    "properties": [
                        "ref_id": ["type": "string", "description": "Element ref ID from browser.read_dom"],
                        "snapshot_id": ["type": "string", "description": "Optional snapshot_id from browser.read_dom"],
                        "selector": ["type": "string", "description": "Optional CSS selector"],
                        "value": ["type": "string", "description": "Text value to fill (max 65,536 chars)"],
                        "clear_first": ["type": "boolean", "description": "Clear existing field value before filling (default true)"],
                        "submit": ["type": "boolean", "description": "Optional: dispatch Enter/submit after filling (default false)"],
                        "browser": ["type": "string", "enum": ["auto", "safari", "chrome", "chromium"], "description": "Target browser transport (default 'auto')"]
                    ]
                ]
            ],
            [
                "name": "browser.eval_js",
                "description": "Evaluate a bounded JavaScript expression inside the active non-denied browser tab (ALWAYS requires explicit local per-action user approval).",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "required": ["expression"],
                    "properties": [
                        "expression": ["type": "string", "description": "JavaScript expression or snippet to evaluate (1-16,384 chars)"],
                        "timeout_ms": ["type": "integer", "description": "Optional timeout in ms (100-15,000, default 5000)"],
                        "browser": ["type": "string", "enum": ["auto", "safari", "chrome", "chromium"], "description": "Target browser transport (default 'auto')"]
                    ]
                ]
            ],
            [
                "name": "file.stat",
                "description": "Inspect descriptor-pinned file or directory metadata (exists, kind, size_bytes, modified_at, permissions_octal, optional sha256 up to 64 MiB) via O_NOFOLLOW.",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "required": ["root_id", "path"],
                    "properties": [
                        "root_id": ["type": "string", "description": "Authorized root identifier"],
                        "path": ["type": "string", "description": "Relative path within root"],
                        "include_sha256": ["type": "boolean", "description": "Compute SHA-256 digest for regular files <= 64 MiB (default false)"]
                    ]
                ]
            ],
            [
                "name": "file.mkdir",
                "description": "Create a directory safely inside a writable authorized root using descriptor-pinned O_NOFOLLOW / mkdirat.",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "required": ["root_id", "path"],
                    "properties": [
                        "root_id": ["type": "string", "description": "Writable authorized root identifier"],
                        "path": ["type": "string", "description": "Relative directory path to create"],
                        "recursive": ["type": "boolean", "description": "Create missing parent directories (default true)"]
                    ]
                ]
            ],
            [
                "name": "file.copy",
                "description": "Atomically copy a regular file between authorized roots with O_NOFOLLOW symlink blocking and full SensitiveDataClassifier enforcement on the source file.",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "required": ["source_root_id", "source_path", "destination_root_id", "destination_path"],
                    "properties": [
                        "source_root_id": ["type": "string", "description": "Source authorized root identifier"],
                        "source_path": ["type": "string", "description": "Relative source file path"],
                        "destination_root_id": ["type": "string", "description": "Writable destination authorized root identifier"],
                        "destination_path": ["type": "string", "description": "Relative destination file path"],
                        "overwrite": ["type": "boolean", "description": "Allow replacing an existing destination file (default false)"]
                    ]
                ]
            ],
            [
                "name": "file.rename",
                "description": "Atomically rename or move a file/directory within the same writable authorized root (enforcing O_NOFOLLOW and sensitive-data checks if source is sensitive).",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "required": ["root_id", "source_path", "destination_path"],
                    "properties": [
                        "root_id": ["type": "string", "description": "Writable authorized root identifier"],
                        "source_path": ["type": "string", "description": "Relative source path"],
                        "destination_path": ["type": "string", "description": "Relative destination path"],
                        "overwrite": ["type": "boolean", "description": "Allow overwriting an existing regular destination (default false)"]
                    ]
                ]
            ],
            [
                "name": "file.edit",
                "description": "Surgically edit a UTF-8 file in place using exact-match (old_text/new_text) or 1-indexed line-range (start_line/end_line/replacement), with optional expected_sha256 optimistic concurrency guard and compact unified diff preview.",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "required": ["root_id", "path"],
                    "properties": [
                        "root_id": ["type": "string", "description": "Writable authorized root identifier"],
                        "path": ["type": "string", "description": "Relative file path"],
                        "old_text": ["type": "string", "description": "Exact-match mode: text to replace"],
                        "new_text": ["type": "string", "description": "Exact-match mode: replacement text"],
                        "replace_all": ["type": "boolean", "description": "Replace all exact-match occurrences (default false; fails with AMBIGUOUS_MATCH if >1 match)"],
                        "start_line": ["type": "integer", "description": "Line-range mode: 1-indexed inclusive start line"],
                        "end_line": ["type": "integer", "description": "Line-range mode: 1-indexed inclusive end line"],
                        "replacement": ["type": "string", "description": "Line-range mode: replacement text for the specified line span"],
                        "expected_sha256": ["type": "string", "description": "Optional expected hex SHA-256 of the file prior to editing (CONFLICT_SHA256_MISMATCH on drift)"]
                    ]
                ]
            ],
            [
                "name": "file.search",
                "description": "Search filenames/relative paths matching a glob pattern inside an authorized root via bounded O_NOFOLLOW traversal (skipping symlinks and denied paths).",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "required": ["root_id", "pattern"],
                    "properties": [
                        "root_id": ["type": "string", "description": "Authorized root identifier"],
                        "path": ["type": "string", "description": "Optional starting relative directory path (default '.')"],
                        "pattern": ["type": "string", "description": "Glob pattern (e.g., '*.swift', '**/*.md')"],
                        "max_results": ["type": "integer", "description": "Maximum matches to return (1-500, default 100)"],
                        "max_depth": ["type": "integer", "description": "Maximum directory traversal depth (1-16, default 8)"]
                    ]
                ]
            ],
            [
                "name": "file.grep",
                "description": "Search text or regex lines inside UTF-8 files under an authorized root via bounded O_NOFOLLOW traversal. Skips binary files, symlinks, denied patterns, and sensitive files (reporting skipped_sensitive_files).",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "required": ["root_id", "query"],
                    "properties": [
                        "root_id": ["type": "string", "description": "Authorized root identifier"],
                        "path": ["type": "string", "description": "Optional starting relative directory or file path (default '.')"],
                        "query": ["type": "string", "description": "Literal substring or regular expression pattern"],
                        "is_regex": ["type": "boolean", "description": "Interpret query as regex (default false)"],
                        "case_insensitive": ["type": "boolean", "description": "Case-insensitive search (default true)"],
                        "file_pattern": ["type": "string", "description": "Optional glob filter for candidate filenames (e.g., '*.swift')"],
                        "max_matches": ["type": "integer", "description": "Maximum matching lines to return (1-500, default 100)"]
                    ]
                ]
            ],
            [
                "name": "terminal.spawn",
                "description": "Spawn a classified interactive POSIX PTY terminal session scoped strictly to this (Connection, Target) profile. Enforces TerminalCommandClassifier, denied command patterns, scrubbed environment, and kill-switch auto-teardown.",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "required": ["command"],
                    "properties": [
                        "command": ["type": "string", "description": "Shell command to launch inside the supervised PTY session (1-16,384 chars)"],
                        "working_directory": ["type": "string", "description": "Optional working directory path"],
                        "cols": ["type": "integer", "description": "Optional PTY columns (40-300, default 120)"],
                        "rows": ["type": "integer", "description": "Optional PTY rows (10-120, default 40)"],
                        "ttl_seconds": ["type": "integer", "description": "Optional automatic session TTL (30-1800s, default 300)"],
                        "initial_wait_ms": ["type": "integer", "description": "Optional ms to collect initial output before returning (0-3000, default 250)"]
                    ]
                ]
            ],
            [
                "name": "terminal.stdin",
                "description": "Send input characters and/or control signal (SIGINT, SIGTERM, EOF) to a live supervised PTY session owned by this exact (Connection, Target) scope. Re-checks denied command patterns on submitted text.",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "required": ["session_id"],
                    "properties": [
                        "session_id": ["type": "string", "description": "PTY session_id returned by terminal.spawn"],
                        "data": ["type": "string", "description": "Optional UTF-8 input string to write to PTY master (max 16,384 chars)"],
                        "append_newline": ["type": "boolean", "description": "Append newline after data (default false)"],
                        "signal": ["type": "string", "enum": ["SIGINT", "SIGTERM", "EOF"], "description": "Optional POSIX signal/EOF to send"]
                    ]
                ]
            ],
            [
                "name": "terminal.poll",
                "description": "Poll incremental output and process status from a supervised PTY session owned by this exact (Connection, Target) scope.",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "required": ["session_id"],
                    "properties": [
                        "session_id": ["type": "string", "description": "PTY session_id returned by terminal.spawn"],
                        "cursor": ["type": "integer", "description": "Optional byte cursor offset (defaults to last read cursor)"],
                        "wait_ms": ["type": "integer", "description": "Optional wait up to N ms for new output or exit (0-5000, default 0)"],
                        "max_bytes": ["type": "integer", "description": "Maximum bytes to return per poll (256-131,072, default 32,768)"],
                        "terminate_if_done": ["type": "boolean", "description": "Remove session record once process has exited (default false)"]
                    ]
                ]
            ],
            [
                "name": "macos.applescript",
                "description": "Execute a bounded AppleScript or JXA script on macOS (Local Mac or Virtual Display only) after explicit local user approval. Blocked against Sherman St and sensitive-app targets.",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "required": ["script"],
                    "properties": [
                        "script": ["type": "string", "description": "AppleScript or JXA source code to execute via osascript (1-16,384 chars)"],
                        "language": ["type": "string", "enum": ["AppleScript", "JavaScript"], "description": "osascript language (default AppleScript)"],
                        "target_bundle_id": ["type": "string", "description": "Optional bundle identifier of target macOS app for policy verification"],
                        "timeout_seconds": ["type": "integer", "description": "Execution timeout in seconds (1-60, default 15)"]
                    ]
                ]
            ],
            [
                "name": "windows.registry_read",
                "description": "Read-only query of a Windows Registry key/value on an active Windows Remote SSH or VM target after local user approval. HKLM\\SAM and HKLM\\SECURITY are strictly blocked.",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "required": ["hive", "subkey"],
                    "properties": [
                        "hive": ["type": "string", "enum": ["HKLM", "HKCU", "HKCR", "HKU", "HKCC"], "description": "Registry root hive"],
                        "subkey": ["type": "string", "description": "Registry subkey path (e.g. SOFTWARE\\Microsoft\\Windows\\CurrentVersion)"],
                        "value_name": ["type": "string", "description": "Optional specific registry value name to read (omit to list values under subkey)"]
                    ]
                ]
            ],
            [
                "name": "session.record_start",
                "description": "Start a locally governed MP4 screen recording (saving to recordings/rec_<ts>.mp4 inside the active run). Displays a persistent REC banner in the HUD. Audio capture is opt-in and off by default.",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "properties": [
                        "include_audio": ["type": "boolean", "description": "Include system audio capture (default false; triggers explicit audio warning in local approval)"],
                        "max_duration_seconds": ["type": "integer", "description": "Maximum recording duration before auto-stop (10-1800s, default 300)"],
                        "label": ["type": "string", "description": "Optional short recording filename label"]
                    ]
                ]
            ],
            [
                "name": "session.record_stop",
                "description": "Stop the active governed screen recording and finalize the MP4 file inside the active run's recordings/ directory.",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "properties": [:]
                ]
            ],
            [
                "name": "target.forward_port",
                "description": "Open a local-only (127.0.0.1) SSH port forward to the active Remote SSH target after explicit local approval. Auto-tears down on disconnect, mode switch, kill-switch, or TTL expiry.",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "required": ["remote_port"],
                    "properties": [
                        "local_port": ["type": "integer", "description": "Local loopback port on 127.0.0.1 (0 for ephemeral, or 1024-65535; default 0)"],
                        "remote_host": ["type": "string", "description": "Target-side destination host reachable from the SSH peer (default 127.0.0.1)"],
                        "remote_port": ["type": "integer", "description": "Target-side destination TCP port (1-65535)"],
                        "ttl_seconds": ["type": "integer", "description": "Auto-expiration lifetime in seconds (30-3600, default 900)"]
                    ]
                ]
            ],
            [
                "name": "target.list_forwards",
                "description": "List all active 127.0.0.1 port forwards scoped to the current (Connection, Target) session.",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "properties": [:]
                ]
            ],
            [
                "name": "target.close_forward",
                "description": "Close an active scoped loopback port forward by forward_id or local_port.",
                "inputSchema": [
                    "type": "object",
                    "additionalProperties": false,
                    "properties": [
                        "forward_id": ["type": "string", "description": "Identifier returned by target.forward_port"],
                        "local_port": ["type": "integer", "description": "Local bound port on 127.0.0.1 (1024-65535)"]
                    ]
                ]
            ]
        ]
    }
}
