# Private assistant note — implementation plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Keep the assistant's exchanges of a meeting as a private Whiteboard note, tagged `meeting` + `assistant`, linked to the meeting note, created right after the meeting's upload completes.

**Architecture:** The app records each exchange during the meeting. The configuration window offers a checkbox (on by default, shown only when the assistant was used); the exchanges travel inside the persisted `PendingUpload`. When `complete` answers 201 with the meeting's `noteSlug`, the upload is handed to a persisted `AssistantNotePublisher` queue that builds the Markdown, posts `POST /notes`, and makes a retry idempotent through the slug (`409` → `GET /notes/by-slug`).

**Tech Stack:** Swift 5 mode, SwiftUI + AppKit, Swift Testing, Foundation `URLSession` through the existing `HTTPSession`.

**Spec:** `docs/superpowers/specs/2026-12-09-assistant-notes-design.md` (read §4 and §5). Background: `docs/superpowers/specs/2026-12-08-live-assistant-design.md`.

## Global Constraints

- macOS 14.4, Swift 5 language mode, no new dependencies; logic in `RecorderCore`, testable without network or AppKit.
- Every user-facing string in English.
- The assistant note is **always** `"sharingMode": "private"`; no sharing choice is offered.
- Tags: `{"label": "meeting", "color": "green"}` always; `assistant` with the colour read from the existing `WhiteboardClient.listTags(workspaceID:)`; if the workspace has no `assistant` tag, send `meeting` only and surface a warning — the app never invents a tag.
- Slug `"<noteSlug>-assistant"`; on `409` call `GET /notes/by-slug/<slug>`: `200` → created; `403`/`404` → retry with `-assistant-2`, `-assistant-3` … (max 5).
- Content starts with the H1 `# Assistant — <meeting title>` (the server has no title field), then `Réunion : [[<noteSlug>]] · <start date and time>` — no `[[slug|alias]]`.
- `workspaceId` = the meeting's workspace.
- The meeting upload is never delayed or endangered by the assistant note; it is finished at `complete`'s 201 whatever happens next.
- No exchange is discarded without the user seeing it: a permanent refusal (400/403/key) shows an alert offering to save the note as a Markdown file in the save folder.
- Old `pending-uploads.json` files (without the new field) must still decode.
- Core tests: `swift test`; app build: `xcodebuild -project WhiteboardRecorder.xcodeproj -scheme WhiteboardRecorder -configuration Debug -derivedDataPath build build`. Conventional commits.

## Review Focus

1. **Quit between `complete` and the note's creation** → at the next launch the note is created once, never twice. Pinned in Task 3 (`aRelaunchedQueueCreatesTheNoteOnce`).
2. **The POST's answer is lost and the app retries** → `409` then `GET by-slug` 200 → treated as created, no second note. Pinned in Task 3 (`aLost201IsRecognisedThroughTheSlug`).
3. **The workspace has no `assistant` tag** → note created with `meeting` only, warning surfaced. Pinned in Task 3 (`aMissingAssistantTagSendsMeetingOnly`).
4. **`complete` returned 201 in an unknown shape (no `noteSlug`)** → note still created, without the link, slug from the title and start time + `-assistant`. Pinned in Task 1 (`noMeetingSlugStillGivesASlugAndNoLink`).
5. **An upload queue written by 1.2.0 (no exchanges field)** → decodes, no note attempted. Pinned in Task 2 (`anOldQueueFileStillDecodes`).

---

### Task 1: Exchanges and the note's Markdown

**Files:**
- Create: `Sources/RecorderCore/AssistantNote.swift`
- Test: `Tests/RecorderCoreTests/AssistantNoteTests.swift`

**Interfaces:**
- Produces:
  - `public struct AssistantExchange: Codable, Equatable, Sendable { public let time: Date; public let action: String /* "Prompt" | "Panic" | "Analyze" */; public let spoken: String?; public let answer: String; public let failed: Bool }`
  - `public enum AssistantNote { static func markdown(title: String, meetingSlug: String?, startedAt: Date, exchanges: [AssistantExchange], timeZone: TimeZone = .current) -> String; static func slug(meetingSlug: String?, title: String, startedAt: Date, attempt: Int) -> String }`

- [ ] **Step 1: Write the failing tests** — `markdownStartsWithTheTitleAndLinksTheMeeting` (first line `# Assistant — Daily`, second block `Réunion : [[daily-2026-12-09]] · 9 Dec 2026 14:30`), `aPromptQuotesWhatWasSaid` (`## 14:32 · Prompt` then `> what should I say`), `aFailedAnswerIsMarked` (`(failed: …)` kept as the answer text), `slugsAreAssistantThenNumbered` (attempt 1 → `daily-2026-12-09-assistant`, 2 → `daily-2026-12-09-assistant-2`), `noMeetingSlugStillGivesASlugAndNoLink` (no `[[`; slug `daily-2026-12-09-1430-assistant` from a lowercased, dash-joined title + start, only `[a-z0-9-]`, ≤ 255).
- [ ] **Step 2: Run** `swift test --filter AssistantNoteTests` — FAIL (types missing).
- [ ] **Step 3: Implement** the two functions; times formatted `HH:mm` in `timeZone`; `>` quotes every line of a multi-line `spoken`.
- [ ] **Step 4: Run** — PASS.
- [ ] **Step 5: Commit** `feat(core): the assistant note's Markdown and slug`

### Task 2: Carry the exchanges with the upload

**Files:**
- Modify: `Sources/RecorderCore/PendingUpload.swift`, `Sources/RecorderCore/UploadCoordinator.swift`, `Sources/RecorderCore/ChunkedUploader.swift` (only if the completion needs it)
- Test: `Tests/RecorderCoreTests/PendingUploadStoreTests.swift`, `Tests/RecorderCoreTests/UploadCoordinatorTests.swift`

**Interfaces:**
- Consumes: `AssistantExchange` (Task 1).
- Produces:
  - `PendingUpload.assistantExchanges: [AssistantExchange]?` (nil = no note to make), decoded with `decodeIfPresent`; `UploadCoordinator.enqueue(fileURL:configuration:assistantExchanges:)` (default `nil`).
  - `UploadCoordinator.onCompleted: ((PendingUpload, UploadedRecording?) -> Void)?` — the recording `complete` returned is passed on.

- [ ] **Step 1: Write the failing tests** — `exchangesSurviveTheStore` (round-trip with two exchanges), `anOldQueueFileStillDecodes` (a JSON literal shaped like 1.2.0's file → `assistantExchanges == nil`), `completionPassesTheRecordingOn` (fake uploader returns `.completed(UploadedRecording(id: "r", noteSlug: "daily", status: "pending"))` → `onCompleted` gets it with the upload's exchanges).
- [ ] **Step 2: Run** `swift test --filter "PendingUploadStoreTests|UploadCoordinatorTests"` — FAIL; implement; run — PASS. Update the existing `onCompleted` caller in `WhiteboardRecorder/MenuBarController.swift` to the new signature so the app still builds.
- [ ] **Step 3: Commit** `feat(core): an upload carries its assistant exchanges and hands on the created recording`

### Task 3: The note publisher

**Files:**
- Modify: `Sources/RecorderCore/WhiteboardClient.swift` (two calls)
- Create: `Sources/RecorderCore/AssistantNotePublisher.swift`
- Test: `Tests/RecorderCoreTests/AssistantNotePublisherTests.swift` (with `FakeSession`)

**Interfaces:**
- Consumes: Task 1, `UploadedRecording`, `WhiteboardClient.listTags(workspaceID:)`.
- Produces:
  - `WhiteboardClient.createNote(slug: String, content: String, workspaceID: String, tags: [Tag]) async throws -> NoteCreation` with `public enum NoteCreation: Equatable { case created(slug: String), slugTaken }` (201 → created, 409 → slugTaken, others → `APIError`); `WhiteboardClient.noteIsMine(slug: String) async throws -> Bool` (`GET notes/by-slug/<slug>`: 200 → true, 403/404 → false).
  - `public struct PendingAssistantNote: Codable, Equatable, Identifiable { id, workspaceID, title, startedAt, meetingSlug: String?, exchanges, attempt: Int }`.
  - `public final class AssistantNotePublisher { init(client: WhiteboardClient, storeURL: URL /* Application Support/WhiteboardRecorder/pending-assistant-notes.json */, sleep: @escaping (Duration) async -> Void = { try? await Task.sleep(for: $0) }); func enqueue(_: PendingAssistantNote); func resume(); var onPublished: ((String) -> Void)?; var onWarning: ((String) -> Void)?; var onRefused: ((PendingAssistantNote, String /* markdown */, String /* reason */) -> Void)? }` — one note at a time, persisted before any network call, removed only once created or handed to `onRefused`.

- [ ] **Step 1: Write the failing tests** — `postsAPrivateNoteWithMeetingAndAssistantTags` (body has `"sharingMode":"private"`, `workspaceId`, slug, H1 content, `meeting`/green and `assistant` with the listed colour), `aLost201IsRecognisedThroughTheSlug` (409 then by-slug 200 → `onPublished`, one POST only), `aSlugOwnedBySomeoneElseGetsANumber` (409, by-slug 404, then POST `…-assistant-2` 201), `aMissingAssistantTagSendsMeetingOnly` (tags list without `assistant` → body tags = meeting only, `onWarning` called), `aTransientFailureIsRetriedWithBackoff` (500, 500, 201 → sleeps 1 s, 2 s; created), `aRefusalHandsTheMarkdownBack` (403 → `onRefused` with the Markdown, queue emptied), `aRelaunchedQueueCreatesTheNoteOnce` (enqueue, new publisher on the same store, `resume()` → exactly one POST).
- [ ] **Step 2: Run** `swift test --filter AssistantNotePublisherTests` — FAIL; implement; run — PASS. After 4 consecutive transient failures the note stays queued and is retried at the next `resume()` (launch, or next completed upload).
- [ ] **Step 3: Commit** `feat(core): publish the assistant note, idempotent through its slug`

### Task 4: Record, offer, wire

**Files:**
- Modify: `WhiteboardRecorder/AssistantCoordinator.swift`, `WhiteboardRecorder/AssistantView.swift` (keep the spoken text of a Prompt), `WhiteboardRecorder/ConfigurationModel.swift`, `WhiteboardRecorder/ConfigurationView.swift`, `WhiteboardRecorder/ConfigurationWindowController.swift`, `WhiteboardRecorder/MenuBarController.swift`, `WhiteboardRecorder/AppDelegate.swift`
- Modify: `README.md` (one paragraph on the assistant note)

**Interfaces:**
- Consumes: Tasks 1–3.
- Produces: `AssistantCoordinator.takeExchanges() -> [AssistantExchange]` (the finished recording's exchanges that reached Claude — local messages excluded — then cleared).

- [ ] **Step 1: Record** — each answer entry that was sent to Claude becomes an `AssistantExchange` (Prompt keeps `spoken`; a failed answer keeps `failed: true` and its `(failed: …)` text).
- [ ] **Step 2: Offer** — the configuration window shows, under the tags, `Toggle("Save the assistant's answers as a private note", …)`, **on by default**, only when `takeExchanges()` returned something; Discard drops them; Save a copy leaves them alone; confirm passes them to `enqueue(…, assistantExchanges:)` only when the toggle is on.
- [ ] **Step 3: Wire** — create one `AssistantNotePublisher` at launch (after the sandbox migration) and `resume()` it; in `onCompleted(upload, recording)` enqueue a `PendingAssistantNote` when the upload has exchanges, then `resume()`; `onWarning` → a notification ("The assistant note was saved without the assistant tag: create it in Whiteboard"); `onRefused` → an alert "The assistant note could not be created: <reason>" with "Save as Markdown…" writing `<title> — assistant.md` into the save folder, and "Discard".
- [ ] **Step 4: Build** with the xcodebuild command — succeeds; full `swift test` passes.
- [ ] **Step 5: Commit** `feat(app): save the assistant's answers as a private note after the meeting`
