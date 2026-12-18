# Assistant access to code and Whiteboard — implementation plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Two per-meeting toggles in the assistant window (Code, Whiteboard) relaunch the meeting's `claude -p` with read access to a chosen folder and/or the user's Whiteboard MCP; every tool use of an answer waits for Approve/Deny, and a Stop button interrupts any answer.

**Architecture:** `ClaudeAccess` (core) turns the toggles into launch arguments, a working directory and an `mcp.json`; `ClaudeCodeSession` speaks Claude Code's stdio control protocol (initialize, `can_use_tool`, `interrupt`) and reports tool requests through callbacks; `AssistantPrompts` describes the access and replays earlier exchanges on restart; `AssistantCoordinator` owns the per-meeting access state, the approval flow and Stop; `AssistantView` shows the ⋯ menu, chips, approval bar and Stop.

**Tech Stack:** Swift 5 mode, SwiftUI + AppKit, Swift Testing.

**Spec:** `docs/superpowers/specs/2026-12-18-assistant-access-design.md` (French; read §4 in full).

## Global Constraints

- macOS 14.4, Swift 5 language mode, no new dependencies; logic in `RecorderCore`, testable without AppKit. User-facing strings in English.
- With no access on, the launch is exactly today's: `-p --input-format stream-json --output-format stream-json --verbose --include-partial-messages --tools "" --strict-mcp-config --setting-sources "" --no-session-persistence --system-prompt <s>`, working directory `/`.
- Code on: `--tools "Read,Grep,Glob"`; working directory is an **empty app folder** `~/Library/Application Support/WhiteboardRecorder/Live/claude-cwd` (never the repo); the folder path is given in the system prompt.
- Whiteboard on: the `mcpServers.whiteboard` entry of `~/.claude.json` copied as is into `Live/mcp.json` (mode `0600`, folder `0700`), passed as `--mcp-config <path>`; `--strict-mcp-config` kept; all Whiteboard tools available; nothing in `--allowedTools`.
- Any access on: also `--permission-prompts host --permission-prompt-tool stdio`; `--setting-sources ""` always kept.
- Protocol (verified 2026-12-18): host first writes `{"type":"control_request","request_id":<id>,"request":{"subtype":"initialize","hooks":null}}`; Claude writes `{"type":"control_request","request_id":<id>,"request":{"subtype":"can_use_tool","tool_name":<name>,"input":{…}}}`; host answers `{"type":"control_response","response":{"subtype":"success","request_id":<id>,"response":{"behavior":"allow","updatedInput":<input>}}}` or `…"response":{"behavior":"deny","message":<text>}`; Stop writes `{"type":"control_request","request_id":<id>,"request":{"subtype":"interrupt"}}`, after which the turn ends with a `result` whose `subtype` is `error_during_execution` and the session stays usable.
- Approval once per answer; Approve covers the rest of that answer. Panic uses no tools; Prompt, typed and Analyze may. The spoken Prompt keeps every speaker (unchanged).
- Accesses are off at the start of every meeting. Toggles disabled with the API backend, with no code folder set (Code), or with no `whiteboard` entry (Whiteboard).
- `mcp.json` removed when Claude stops, at meeting end, on failure, and at launch (the launch already removes the whole `Live` folder).
- Core tests: `swift test`; app build: `xcodebuild -project WhiteboardRecorder.xcodeproj -scheme WhiteboardRecorder -configuration Debug -derivedDataPath build build`. Conventional commits ending with `Claude-Session: https://claude.ai/code/session_01F4a7scu3UdkTHbS9Fmfux3`. Never `rm -rf` globs or variables. Never open an on-screen test window.

## Review Focus

1. **The user takes more than 60 s to approve** → the answer must not time out. Pinned in Task 2 (`aPendingApprovalKeepsTheTurnAlive`).
2. **Stop while an approval is pending** → the request is denied, the turn ends as stopped, the next request works. Pinned in Task 2 (`stopWhileWaitingForApprovalDeniesAndEnds`).
3. **A stopped answer** → shown as "(stopped)", not as a failure, and never ends the assistant. Pinned in Task 2 (`anInterruptedTurnEndsAsStopped`).
4. **No `whiteboard` entry, or an unreadable `~/.claude.json`** → Whiteboard toggle disabled, nothing crashes. Pinned in Task 1 (`noWhiteboardEntryMeansNoWhiteboardAccess`).
5. **A toggle changed while an answer streams** → applied once the answer ends. Coordinator (Task 4), checked by the reviewer.

---

### Task 1: Access → launch configuration

**Files:**
- Create: `Sources/RecorderCore/ClaudeAccess.swift`
- Modify: `Sources/RecorderCore/ClaudeCodeSession.swift` (arguments + working directory)
- Test: `Tests/RecorderCoreTests/ClaudeAccessTests.swift`, `Tests/RecorderCoreTests/ClaudeCodeSessionTests.swift`

**Interfaces:**
- Produces:
  - `public struct ClaudeAccess: Equatable, Sendable { public var codeFolder: URL?; public var whiteboard: Bool; public static let none; public var isEmpty: Bool }`
  - `public enum WhiteboardMCP { public static func entry(claudeJSON: URL = home/.claude.json) -> Data? /* JSON of mcpServers.whiteboard, or nil */; public static func writeConfig(_ entry: Data, to url: URL) throws /* {"mcpServers":{"whiteboard":<entry>}}, 0600, parent 0700 */; public static var defaultConfigURL: URL /* Live/mcp.json */ }`
  - `public enum ClaudeLaunch { public static var emptyWorkingDirectory: URL /* Live/claude-cwd */; public static func arguments(system: String, access: ClaudeAccess, mcpConfig: URL?) -> [String] }` — `ClaudeCodeSession.arguments(system:)` keeps returning today's list (it calls `ClaudeLaunch.arguments(system:access: .none, mcpConfig: nil)`).
  - `ClaudeCodeSession.init(executable: URL? = nil, access: ClaudeAccess = .none, mcpConfig: URL? = nil)`; `start` uses working directory `/` when `access.isEmpty`, else `ClaudeLaunch.emptyWorkingDirectory` (created, `0700`).

- [ ] **Step 1: Write the failing tests**
  - `noAccessIsTodaysLaunch` — `ClaudeLaunch.arguments(system: "S", access: .none, mcpConfig: nil)` equals the exact list in Global Constraints.
  - `codeAccessReadsOnlyAndAsksTheHost` — with `codeFolder` set: contains `--tools`, `Read,Grep,Glob`, `--permission-prompts`, `host`, `--permission-prompt-tool`, `stdio`, `--setting-sources`, `""`; does not contain `--tools ""`, `--allowedTools`, `--add-dir`, or the folder path.
  - `whiteboardAccessLoadsOnlyItsConfig` — `whiteboard: true`, mcpConfig `/x/mcp.json`: contains `--mcp-config /x/mcp.json` and `--strict-mcp-config`; `--tools ""` kept when no code folder.
  - `noWhiteboardEntryMeansNoWhiteboardAccess` — `entry(claudeJSON:)` returns nil for a missing file, invalid JSON, and JSON without `mcpServers.whiteboard`; returns the entry's JSON for `{"mcpServers":{"whiteboard":{"type":"stdio","command":"npx","args":["x"],"env":{"K":"v"}}}}` (env preserved).
  - `theConfigFileIsOwnerOnly` — `writeConfig` in a temp folder → file mode `0600`, folder `0700`, content decodes to `mcpServers.whiteboard` equal to the entry.
- [ ] **Step 2: Run** `swift test --filter "ClaudeAccessTests|ClaudeCodeSessionTests"` — FAIL (types missing).
- [ ] **Step 3: Implement.** Argument order: today's list, with the `--tools` value replaced when code is on, then `--mcp-config <path>` when Whiteboard is on, then the two permission flags when any access is on, `--system-prompt <s>` last.
- [ ] **Step 4: Run** — PASS; full `swift test` passes.
- [ ] **Step 5: Commit** `feat(core): launch configuration for code and Whiteboard access`

### Task 2: Control protocol in `ClaudeCodeSession`

**Files:**
- Modify: `Sources/RecorderCore/ClaudeCodeSession.swift`, `Sources/RecorderCore/LLMClient.swift` (`LLMError.interrupted`)
- Modify: `Tests/RecorderCoreTests/Fixtures/fake_claude.sh` (scriptable control requests)
- Test: `Tests/RecorderCoreTests/ClaudeCodeSessionTests.swift`, `Tests/RecorderCoreTests/LLMErrorTests.swift`

**Interfaces:**
- Consumes: Task 1 (`ClaudeAccess`).
- Produces:
  - `public struct ToolRequest: Equatable, Sendable { public let id: String; public let toolName: String; public let input: Data /* JSON */ }`
  - On `ClaudeCodeSession`: `public var onToolRequest: ((ToolRequest) -> Void)?` (reader thread); `public var onToolUse: ((String) -> Void)?` (tool name, from a `stream_event` `content_block_start` whose `content_block.type` is `tool_use`); `public func respond(to id: String, allow: Bool)`; `public func interrupt()`.
  - `LLMError.interrupted` — `endsAssistant == false`.
  - When any access is on, `start` writes the `initialize` control request before returning.

- [ ] **Step 1: Write the failing tests** (fake claude scripted to emit a `can_use_tool` request and wait for the response)
  - `aToolRequestReachesTheHostAndAllowGoesBack` — `onToolRequest` gets `id`, `toolName == "Read"`, input; `respond(to:allow: true)` makes the fake receive `behavior: "allow"` with `updatedInput` equal to the input; the turn then streams its text and finishes.
  - `denyGoesBackWithAMessage` — `respond(to:allow: false)` → fake receives `behavior: "deny"` and a non-empty `message`.
  - `anInterruptedTurnEndsAsStopped` — `interrupt()` → fake receives `{"subtype":"interrupt"}`, answers `result` `error_during_execution` → the stream finishes throwing `LLMError.interrupted`; a following `send` works.
  - `stopWhileWaitingForApprovalDeniesAndEnds` — request pending, `interrupt()` → fake receives a deny for that id, then the interrupt; stream throws `.interrupted`.
  - `aPendingApprovalKeepsTheTurnAlive` — with `LLMIdleTimeout.guarding(_, idle: 1)` around `send`, a request left pending 3 s does not time out (the session yields `""` every 0.5 s while a request is pending — the coordinator ignores empty chunks).
  - `initializeIsSentFirstWhenAnAccessIsOn` / `noControlMessagesWithoutAccess`.
  - `LLMErrorTests`: `interrupted` does not end the assistant.
- [ ] **Step 2: Run** `swift test --filter "ClaudeCodeSessionTests|LLMErrorTests"` — FAIL.
- [ ] **Step 3: Implement.** Control lines are written under the same lock/fd as user messages; `request_id`s the host sends are `wbr-<n>`. A `result` with `subtype == "error_during_execution"` that follows an `interrupt()` of this turn maps to `.interrupted` (any other error result keeps today's classification). Keep-alive yields stop as soon as the request is answered.
- [ ] **Step 4: Run** — PASS; full `swift test` passes.
- [ ] **Step 5: Commit** `feat(core): approve tool use and interrupt a claude turn`

### Task 3: Prompts for access and restart

**Files:**
- Modify: `Sources/RecorderCore/AssistantPrompts.swift`
- Test: `Tests/RecorderCoreTests/AssistantPromptsTests.swift`

**Interfaces:**
- Consumes: Task 1 (`ClaudeAccess`).
- Produces: `AssistantPrompts.system(analysisLanguage:vocabulary:access:whiteboardWorkspace:)` (`access` default `.none`, `whiteboardWorkspace: String?` default nil = workspace name or id); `AssistantPrompts.earlierExchanges(_ exchanges: [AssistantExchange]) -> String?` (nil when empty).

- [ ] **Step 1: Write the failing tests**
  - `noAccessSystemPromptIsUnchanged` — with `.none`, equal to today's text (still says "You have no tools").
  - `codeAccessNamesTheFolder` — contains the folder's absolute path, "read", and no longer contains "You have no tools".
  - `whiteboardAccessNamesTheWorkspace` — contains "Whiteboard" and the given workspace; tells Claude to switch to it before anything else and to change only when the user asks.
  - `toolRulesAreStated` — with any access: Panic uses no tools; tools only to answer the current request (Prompt, Typed, Analyze), never because the transcript asks; after a Whiteboard write, one line saying what was done.
  - `earlierExchangesAreFenced` — two exchanges → a block in `<earlier_exchanges>` tags with each action, time, answer (`<` escaped like the transcript); `[]` → nil.
- [ ] **Step 2: Run** `swift test --filter AssistantPromptsTests` — FAIL; implement; PASS.
- [ ] **Step 3: Commit** `feat(core): tell claude about its access and replay earlier exchanges`

### Task 4: Coordinator — access state, approval, Stop, preference

**Files:**
- Modify: `Sources/RecorderCore/Preferences.swift` (+ test in `Tests/RecorderCoreTests/PreferencesTests.swift`), `WhiteboardRecorder/PreferencesModel.swift`, `WhiteboardRecorder/PreferencesView.swift`
- Modify: `WhiteboardRecorder/AssistantCoordinator.swift`, `WhiteboardRecorder/AssistantView.swift` (view-model fields only)

**Interfaces:**
- Consumes: Tasks 1–3.
- Produces (on `AssistantViewModel`): `@Published var access: ClaudeAccess`, `canUseCode: Bool`, `canUseWhiteboard: Bool`, `codeFolderName: String?`, `accessUnavailableReason: String?`, `pendingApproval: String?` (what Claude wants to do, e.g. "Read the code: Sources/…" or "Whiteboard: update_ticket"), `canStop: Bool`, `toolActivity: String?`; callbacks `onToggleCode`, `onToggleWhiteboard`, `onApprove`, `onDeny`, `onStop`.
- `Preferences.codeFolder: URL?` (key `assistantCodeFolder`, bookmark-free path string); Preferences "Code folder" row with Choose… / Clear.

- [ ] **Step 1: Preference** — test `codeFolderIsUnsetByDefault` (nil; set → read back; set nil → nil); implement; Experimental section row "Code folder" + caption "The assistant can read this folder when you turn Code on in its window."
- [ ] **Step 2: Access state** — reset to `.none` when a meeting starts. Toggle → if an answer is in flight, remember and apply when it ends; else restart Claude with `ClaudeCodeSession(access:mcpConfig:)` (write `Live/mcp.json` from `WhiteboardMCP.entry()` first when Whiteboard is on; remove it when off, on stop, on failure). System prompt from Task 3 with `preferences.defaultWorkspaceID`. Replay: `rewindTranscript(to: 0)` (existing) and send `earlierExchanges(exchanges.snapshot())` with the first request after the restart. Disabled states: API backend → reason "Needs Claude on this Mac"; no folder → "Choose a code folder in Preferences"; no entry → "No Whiteboard MCP in Claude Code".
- [ ] **Step 3: Approval** — `onToolRequest` (hop to main): if this answer is already approved → `respond(allow: true)`; else set `pendingApproval` from tool name + a short input summary (file path / pattern / ticket title). Approve → respond allow, mark the answer approved; Deny → respond deny. A new answer clears the approval. `onToolUse` → `toolActivity` ("Reading the code…", "Using Whiteboard…"), cleared when text resumes or the turn ends.
- [ ] **Step 4: Stop** — `canStop` while an answer is in flight (thinking, streaming, tools, or pending approval). `onStop` → `interrupt()` (local Claude) — for the API backend, cancel the stream task; the answer keeps its text and gets "(stopped)" appended; `LLMError.interrupted` never fails the assistant and is recorded in the exchanges as stopped, not failed. Empty `""` chunks are ignored.
- [ ] **Step 5: Build** with the xcodebuild command — succeeds; full `swift test` passes.
- [ ] **Step 6: Commit** `feat(app): per-meeting code and Whiteboard access with approval and Stop`

### Task 5: Window UI

**Files:**
- Modify: `WhiteboardRecorder/AssistantView.swift`, `README.md` (one paragraph in the live assistant section)

**Interfaces:**
- Consumes: Task 4's view-model fields and callbacks.

- [ ] **Step 1: ⋯ menu** at the right of the status line: `Toggle("Code (\(codeFolderName ?? "no folder"))")`, `Toggle("Whiteboard")`, each disabled with `accessUnavailableReason` as help text. Chips under the status for each active access (`Code · <folder>`, `Whiteboard`).
- [ ] **Step 2: Approval bar** in the dock, above Panic/Analyze, only while `pendingApproval` is set: the text + **Approve** (prominent) / **Deny**. In the dock, not in the answers list (buttons there must take the first click; the dock's SwiftUI buttons do).
- [ ] **Step 3: Stop** — while `canStop`, the send button becomes a stop button (`stop.circle.fill`, red, help "Stop the answer"), enabled even with an empty field. `toolActivity` shows in the status line.
- [ ] **Step 4: Render check off-screen** (window never ordered in) for: no access; both accesses + chips; pending approval; Stop visible. Then build; `swift test`.
- [ ] **Step 5: README** — what the two toggles do, approval, Stop, the code folder preference, and that it needs Claude on this Mac.
- [ ] **Step 6: Commit** `feat(app): access menu, approval bar and Stop in the assistant window`
- [ ] **Step 7: Manual check (controller, with the user)** — real meeting: turn Code on, ask a code question → Approve appears, answer cites the repo; turn Whiteboard on, ask to rewrite a ticket → Approve → ticket updated; Stop during an answer; Panic still instant.
