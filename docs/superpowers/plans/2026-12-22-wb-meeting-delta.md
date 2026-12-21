# /wb-meeting delta reads Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Split the live meeting file in two and make `/wb-meeting` re-read only new transcript lines.

**Architecture:** `LiveMeetingFile` writes `transcript.md` and `assistant.md` (two instances); `WbMeetingSkill` points at both and instructs offset reads.

**Tech Stack:** Swift, Swift Testing, SwiftUI app.

**Spec:** `docs/superpowers/specs/2026-12-22-wb-meeting-delta-design.md`

## Global Constraints
- Core tests: `swift test`; app build: `xcodebuild -project WhiteboardRecorder.xcodeproj -scheme WhiteboardRecorder -configuration Debug -derivedDataPath build build`.
- Commits end with `Claude-Session: https://claude.ai/code/session_01F4a7scu3UdkTHbS9Fmfux3`. No `rm -rf` on globs/variables. No on-screen windows.
- Files: `~/Library/Application Support/WhiteboardRecorder/Live/transcript.md` and `.../Live/assistant.md`, owner-only (0600) in the 0700 Live folder, as today.
- Skill keeps every existing safety rule (untrusted transcript, read/search code only, `$ARGUMENTS` is the only user request, the exact "No live transcript is available right now." reply).

## Review Focus
1. Two writers in one folder: one's `remove()` must not delete the other's temp file (Task 1 `removeKeepsOtherWritersTempFiles`).
2. Transcript lines stay stable between writes: a write with one more passage keeps every earlier line at the same number (Task 1 `transcriptLinesOnlyGrow`).
3. No exchange yet → `assistant.md` still exists with a placeholder, so the agent's read never fails (Task 1).
4. A new meeting in the same terminal conversation → the skill says to read whole when the offset read returns nothing (Task 1 content test).
5. Recording stopped → both files removed (Task 2, checked by reading the coordinator code path).

---

### Task 1: Core — two live files and the delta skill

**Files:** Modify `Sources/RecorderCore/LiveMeetingFile.swift`, `Sources/RecorderCore/WbMeetingSkill.swift`; Test `Tests/RecorderCoreTests/LiveMeetingFileTests.swift`, `Tests/RecorderCoreTests/WbMeetingSkillTests.swift`.

**Interfaces (produces):**
- `LiveMeetingFile.transcriptURL: URL` (`…/WhiteboardRecorder/Live/transcript.md`), `LiveMeetingFile.assistantURL: URL` (`…/Live/assistant.md`); `defaultURL` removed; `liveFolder` = their folder.
- `static func transcriptMarkdown(startedAt: Date, updatedAt: Date, transcript: String, timeZone: TimeZone = .current) -> String` — exactly today's header and Transcript section, no Assistant section.
- `static func assistantMarkdown(exchanges: [AssistantExchange], timeZone: TimeZone = .current) -> String` — `# Assistant in this meeting\n` then each exchange via `AssistantNote.exchangeMarkdown(e, heading: "###", clock:)`; with none: `# Assistant in this meeting\n\n(no request yet)\n`.
- `markdown(...)` removed. Temp file name: `.<target basename without extension>-<UUID>.tmp`; `remove()` deletes only temps with its own prefix.
- `WbMeetingSkill.content(transcriptFile: URL, assistantFile: URL) -> String`, `state(home:transcriptFile:assistantFile:)`, `install(home:transcriptFile:assistantFile:)`.

- [ ] **Step 1: Tests.** Adapt the two markdown tests to the new functions (header/transcript; assistant with an exchange `### 14:32 · Prompt` and the empty placeholder). Add `transcriptLinesOnlyGrow` (transcript "a\nb" then "a\nb\nc": the first output's lines are a prefix of the second's, except the `updated` line 3). Add `removeKeepsOtherWritersTempFiles` (folder holds `.assistant-X.tmp`; the transcript writer's `remove()` leaves it). Skill test: `allowed-tools: Read(~/Library/Application Support/WhiteboardRecorder/Live/*.md)`, contains both paths, `offset`, `last line number`, `read it whole`, `assistant.md`, and every safety string the current test checks.
- [ ] **Step 2:** `swift test --filter "LiveMeetingFileTests|WbMeetingSkillTests"` — FAIL.
- [ ] **Step 3: Implement.** Skill steps, in this order: (1) read `transcript.md` — first time in this conversation whole; later calls Read with `offset` set to the last line number you saw of this file (that line may have grown), never the whole file again; if that read returns nothing, a new meeting started: read it whole; if the file does not exist, answer exactly the no-transcript sentence and stop; (2) read `assistant.md` only when the question is about what the meeting's assistant answered; then the existing rules 2–6 unchanged.
- [ ] **Step 4:** full `swift test` — PASS.
- [ ] **Step 5: Commit** `feat(core): live meeting split in two, /wb-meeting reads only new lines`

### Task 2: App wiring and reinstall

**Files:** Modify `WhiteboardRecorder/AssistantCoordinator.swift`, `WhiteboardRecorder/PreferencesModel.swift`.

- [ ] **Step 1:** Coordinator: `transcriptFile = LiveMeetingFile(url: .transcriptURL)`, `assistantFile = LiveMeetingFile(url: .assistantURL)`; the 2 s loop writes `transcriptMarkdown` when the transcript changed and `assistantMarkdown` when the exchanges changed (each with its own "written" marker, set only after its write succeeds); `removeLiveFile` removes both (log each failure as today).
- [ ] **Step 2:** PreferencesModel: skill state/install use the two URLs.
- [ ] **Step 3:** App build `** BUILD SUCCEEDED **`; `swift test` passes; `grep -rn "defaultURL\|LiveMeetingFile.markdown" Sources WhiteboardRecorder Tests` empty.
- [ ] **Step 4: Commit** `feat(app): write the two live meeting files`
