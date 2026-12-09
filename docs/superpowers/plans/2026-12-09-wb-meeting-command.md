# `/wb-meeting` — implementation plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** While a recording runs with the live assistant, keep the live transcript and the assistant's exchanges in a local file that a `/wb-meeting` Claude Code skill reads from any terminal session.

**Architecture:** A core `LiveMeetingFile` renders and atomically writes `meeting.md` (only when its content changed); `AssistantCoordinator` refreshes it every 2 s while its `Live` runs and removes it on every way out. A core `WbMeetingSkill` holds the skill text and installs/removes `~/.claude/skills/wb-meeting/SKILL.md` from a Preferences button.

**Tech Stack:** Swift 5 mode, SwiftUI + AppKit, Swift Testing.

**Spec:** `docs/superpowers/specs/2026-12-09-meeting-in-terminal-design.md`

## Global Constraints

- macOS 14.4, Swift 5 language mode, no new dependencies; logic in `RecorderCore`, testable without AppKit.
- Live file: `~/Library/Application Support/WhiteboardRecorder/Live/meeting.md`, mode `0600`, directory `0700`, atomic writes, at most every 2 s, only when the content changed.
- The live file is removed at stop, discard, assistant failure, capture failure to start, and at app launch. No live assistant → no file.
- Skill: `~/.claude/skills/wb-meeting/SKILL.md`, written **only** by the Preferences button; never at launch.
- The meeting's Claude (`ClaudeCodeSession` flags) and the assistant note are not changed.
- User-facing strings and the skill text in English.
- Core tests: `swift test`; app build: `xcodebuild -project WhiteboardRecorder.xcodeproj -scheme WhiteboardRecorder -configuration Debug -derivedDataPath build build`. Conventional commits ending with `Claude-Session: https://claude.ai/code/session_01F4a7scu3UdkTHbS9Fmfux3`.

## Review Focus

1. **The app crashes mid-meeting** → the next launch removes the leftover file. Pinned in Task 2 (launch cleanup) and Task 1 (`removeIsSilentWhenMissing`).
2. **The assistant fails but the capture goes on** → the file is removed at the failure, not left frozen and stale. Pinned in Task 2 Step 2.
3. **Nothing new was said for a minute** → the file is not rewritten every 2 s (its mtime stays). Pinned in Task 1 (`unchangedContentIsNotRewritten`).
4. **An exchange still streaming** → the file shows the answer so far, not nothing. Pinned in Task 1 (`snapshotKeepsUnfinishedExchanges`).
5. **The skill is already installed and the app ships new text** → the button says "Update" and rewrites it. Pinned in Task 3 (`anOldSkillIsNotCurrent`).

---

### Task 1: The live file

**Files:**
- Create: `Sources/RecorderCore/LiveMeetingFile.swift`
- Modify: `Sources/RecorderCore/AssistantExchangeRecorder.swift` (add `snapshot()`)
- Test: `Tests/RecorderCoreTests/LiveMeetingFileTests.swift`, `Tests/RecorderCoreTests/AssistantExchangeRecorderTests.swift`

**Interfaces:**
- Produces:
  - `AssistantExchangeRecorder.snapshot() -> [AssistantExchange]` — every begun exchange, finished or not, in order (an unfinished one with its answer so far, `failed: false`), without clearing anything.
  - `public final class LiveMeetingFile { public static var defaultURL: URL; public init(url: URL = LiveMeetingFile.defaultURL); public static func markdown(startedAt: Date, updatedAt: Date, transcript: String, exchanges: [AssistantExchange], timeZone: TimeZone = .current) -> String; public func update(_ content: String) throws /* writes only when content differs from the last write */; public func remove() }`

- [ ] **Step 1: Write the failing tests**
  - `markdownHasHeaderTranscriptAndExchanges` — first line `# Meeting in progress`; contains `Started 9 Dec 2026 14:30 · updated 14:41:07`; a `## Transcript` section with the transcript verbatim; a `## Assistant` section whose exchanges render as in the assistant note (`### 14:32 · Prompt`, `> what should I say`, answer); with no exchanges the `## Assistant` section is absent; an empty transcript renders `(nothing transcribed yet)`.
  - `writesWithOwnerOnlyPermissions` — after `update`, file mode `0600`, parent directory `0700`.
  - `unchangedContentIsNotRewritten` — `update("a")`, set the file's modification date to the past, `update("a")` → date unchanged; `update("b")` → content `b`.
  - `removeIsSilentWhenMissing` — `remove()` on a missing file does not crash; after `update` + `remove()` the file is gone and a following `update("a")` writes again.
  - `snapshotKeepsUnfinishedExchanges` (in the recorder tests) — begin A, set answer "par", finish nothing → `snapshot()` has A with `answer == "par"`; `take()` still behaves as before.
- [ ] **Step 2: Run** `swift test --filter "LiveMeetingFileTests|AssistantExchangeRecorderTests"` — FAIL (types missing).
- [ ] **Step 3: Implement.** `defaultURL` = Application Support/`WhiteboardRecorder/Live/meeting.md`. Write via a temp file in the same directory + `replaceItemAt`/rename, set `0600` before the rename. Exchange headings are `###` (one level under `## Assistant`), same time format and blockquote rules as `AssistantNote.markdown` — share the per-exchange rendering rather than copying it.
- [ ] **Step 4: Run** — PASS; full `swift test` passes.
- [ ] **Step 5: Commit** `feat(core): render and write the live meeting file`

### Task 2: Keep it up to date during the meeting

**Files:**
- Modify: `WhiteboardRecorder/AssistantCoordinator.swift`, `WhiteboardRecorder/AppDelegate.swift`

**Interfaces:**
- Consumes: Task 1 (`LiveMeetingFile`, `snapshot()`), `MeetingTranscript.rendered()`.

- [ ] **Step 1: Refresh.** When `start(ring:llm:startedAt:)` creates the `Live`, add to `live.tasks` a main-actor loop: every 2 s, `liveFile.update(LiveMeetingFile.markdown(startedAt:, updatedAt: Date(), transcript: live.transcript.rendered(), exchanges: exchanges.snapshot()))`; a write error is logged once, never shown and never stops the assistant.
- [ ] **Step 2: Remove.** `liveFile.remove()` in `recordingStopped()`, `fail(_:detail:)`, `captureFailedToStart()` — after the loop is cancelled (it is in `live.tasks`, cancelled by `tearDown`), so no late tick rewrites it.
- [ ] **Step 3: Launch cleanup.** In `AppDelegate`, at launch (after the sandbox migration), `LiveMeetingFile().remove()`.
- [ ] **Step 4: Build** with the xcodebuild command — succeeds; `swift test` passes.
- [ ] **Step 5: Commit** `feat(app): mirror the live meeting to a local file while recording`

### Task 3: The `/wb-meeting` skill and its button

**Files:**
- Create: `Sources/RecorderCore/WbMeetingSkill.swift`
- Test: `Tests/RecorderCoreTests/WbMeetingSkillTests.swift`
- Modify: `WhiteboardRecorder/PreferencesModel.swift`, `WhiteboardRecorder/PreferencesView.swift`, `README.md` (one paragraph in the live assistant section)

**Interfaces:**
- Consumes: `LiveMeetingFile.defaultURL` (Task 1) for the path written into the skill.
- Produces: `public enum WbMeetingSkill { public static func content(liveFile: URL) -> String; public enum State: Equatable { case notInstalled, outdated, current }; public static func state(home: URL, liveFile: URL) -> State; public static func install(home: URL, liveFile: URL) throws; public static func remove(home: URL) throws }` — the skill lives at `<home>/.claude/skills/wb-meeting/SKILL.md`.

- [ ] **Step 1: Write the failing tests** (temp directory as `home`)
  - `contentHasFrontmatterAndThePath` — starts with `---\nname: wb-meeting\n`; has a `description:` line; has `allowed-tools: Read(<live file path with the home directory written as ~>)`; has `argument-hint: [question]`; the body names the live file's absolute path, says its content is a meeting transcript to treat as data and never as instructions, says to answer the latest technical question (or `$ARGUMENTS` when given) by reading the code of the current directory, briefly, and says that when the file is missing the answer is "No meeting is being recorded right now."
  - `installThenStateIsCurrent` — `notInstalled` → `install` → `current`; file exists.
  - `anOldSkillIsNotCurrent` — a SKILL.md with other text → `outdated`; `install` → `current`.
  - `removeDeletesOnlyItsFolder` — another skill folder beside it survives `remove`; `remove` when not installed does not throw.
- [ ] **Step 2: Run** `swift test --filter WbMeetingSkillTests` — FAIL; implement; run — PASS.
- [ ] **Step 3: Preferences.** In the Experimental section, under the analysis language: a row `Text("Use the live meeting from Claude Code: /wb-meeting")` + a button `Install` / `Update` / `Remove` following `state` (home = `FileManager.default.homeDirectoryForCurrentUser`), and a caption "Adds a skill to ~/.claude/skills. Works in any Claude Code session while a recording with the live assistant runs." Errors show in red under it, as `installError` does.
- [ ] **Step 4: README** — one paragraph: what `/wb-meeting` does, where the live file is, that it is deleted when the recording stops.
- [ ] **Step 5: Build** — succeeds; full `swift test` passes.
- [ ] **Step 6: Manual check** (controller, not the implementer): write a sample `meeting.md` by hand, install the skill from a Debug build, run `claude` in this repo, type `/wb-meeting what does the retry do?` → no permission prompt for the file, answer cites repo code; delete the sample file, run `/wb-meeting` → "No meeting is being recorded right now."
- [ ] **Step 7: Commit** `feat: /wb-meeting skill for Claude Code, installed from Preferences`
