# Live assistant — implementation plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** While a meeting is recorded, transcribe it live and locally with Voxtral, and answer three buttons (Prompt, Panic, Analyze) with Claude, using the whole meeting so far.

**Architecture:** The capture IO thread copies the mixed signal and per-source levels into a lock-free ring (`RecorderCore`). A Swift `VoxtralTranscriber` drains it, resamples to 16 kHz and pipes PCM to a long-running Python worker (mlx-audio with two memory fixes) that streams text back as JSON lines. Text deltas land in a `MeetingTranscript` labelled `[moi]`/`[eux]` by a `SpeakerLabeler`. Buttons build a request with `AssistantPrompts` and send it to an `LLMClient` — a persistent `claude -p` process or the Messages API. An `AssistantCoordinator` in the app starts and stops all of it with the recording and drives a SwiftUI window.

**Tech Stack:** Swift (tools 6.0, Swift 5 language mode), SwiftUI + AppKit, Swift Testing, AVFoundation (`AVAudioConverter`), Foundation `Process`/`URLSession`; Python 3.12 managed by a bundled `uv`, mlx-audio 0.6.8, mlx 0.32.5, pytest.

**Spec:** `docs/superpowers/specs/2026-12-08-live-assistant-design.md` — read it first. The numbers below come from it.

## Global Constraints

- macOS 14.4, Apple Silicon only; Swift 5 language mode; core logic in `RecorderCore`, testable without AppKit, network or a model.
- Every user-facing string is in **English** (house rule; the spec's French sketch is only the layout).
- The assistant is off by default, under an **Experimental** section of the preferences. When off, nothing new runs, nothing is downloaded.
- The recording always wins: nothing added to the IO thread allocates, locks or blocks; if the assistant falls behind, the assistant drops audio, never the recording. No assistant failure may stop, alter or delete a recording.
- Model: `Voxtral-Mini-4B-Realtime-2602`, 8-bit affine, group size 64; `transcription_delay_ms = 1200`; decoder sliding window `2048` (`decoder.config.sliding_window` and each `layer.attention.sliding_window`); input mono float32 **16 kHz**, fed in **100 ms** blocks.
- Python deps pinned exactly: `mlx-audio==0.6.8`, `mlx==0.32.5`; Python 3.12.
- Speaker windows are **80 ms**; the Prompt button waits **1.5 s** after the second click before reading the transcript.
- "Claude on this Mac" runs exactly: `claude -p --input-format stream-json --output-format stream-json --verbose --include-partial-messages --tools "" --strict-mcp-config --setting-sources "" --no-session-persistence --system-prompt <prompt>`, one process for the whole meeting.
- "Claude API" uses `POST https://api.anthropic.com/v1/messages` with `stream: true`, model `claude-opus-5-5` (the model the timings were measured with).
- App Sandbox is turned **off** (a sandboxed child `claude` cannot read `~/.claude`).
- The model is downloaded from the Whiteboard server at first activation (Task 7); it is never bundled. Show the Apache 2.0 notice and Mistral attribution in the preferences.
- Run core tests with `swift test`, Python tests with `uv run --project Assistant pytest`, build the app with `xcodebuild -project WhiteboardRecorder.xcodeproj -scheme WhiteboardRecorder -configuration Debug -derivedDataPath build build`. New files under `Sources/RecorderCore/` and `WhiteboardRecorder/` are picked up without editing `project.pbxproj`.
- Comments explain *why*; conventional commits.

## Review Focus

1. **The Python worker or `claude` dies mid-meeting** → the recording carries on untouched; the window says "Assistant stopped — the recording continues" and the buttons turn off. Pinned in Task 5 (`workerExitReportsStoppedAndKeepsNoProcess`) and Task 6 (`aDeadClaudeProcessFailsTheRequestAndTheSession`).
2. **The Mac is too slow and transcription falls behind** → the ring overflows, the assistant drops audio and counts it, the file is complete. Pinned in Task 1 (`aFullRingDropsAndCountsInsteadOfBlocking`).
3. **A button is clicked before anything was transcribed** → a normal request with an empty transcript, no crash, no empty section in the prompt. Pinned in Task 4 (`emptyTranscriptStillBuildsEveryRequest`).
4. **The recording stops while a Prompt is open (one click only)** → the half prompt is discarded, nothing is sent. Pinned in Task 8 (`stoppingWithAnOpenPromptSendsNothing`).
5. **`claude` is not installed or not logged in** → a clear message pointing to the preference, no hang. Pinned in Task 6 (`aMissingClaudeBinaryFailsFast`).

---

### Task 1: Live audio ring and capture tap

**Files:**
- Create: `Sources/RecorderCore/LiveAudioRing.swift`
- Modify: `Sources/RecorderCore/CoreAudioCapture.swift` (`start()` ~line 85, `mix(...)` line 237)
- Test: `Tests/RecorderCoreTests/LiveAudioRingTests.swift`

**Interfaces:**
- Produces:
  - `public final class LiveAudioRing` — single producer (IO thread), single consumer. `init(capacityFrames: Int)`; `func write(mixed: UnsafePointer<Float>, frames: Int, micPeak: Float, systemPeak: Float) -> Bool` (never allocates/locks; returns false and increments `droppedFrames` when full); `func read(into: inout [Float], levels: inout [SourceLevel]) -> Int` (frames read); `var droppedFrames: Int { get }`; `let sampleRate: Double` set at init.
  - `public struct SourceLevel: Equatable { public let frameOffset: Int64; public let micPeak: Float; public let systemPeak: Float }` — one per IO cycle, `frameOffset` counted in ring frames since start.
  - `CoreAudioCapture.liveTap: LiveAudioRing?` — set before `start()`; `nil` means no assistant.

- [ ] **Step 1: Write the failing tests** — `readsBackWhatWasWrittenInOrder` (write 3 × 512 frames of known ramps, read returns 1536 frames equal to the concatenation and 3 levels with offsets 0, 512, 1024), `aFullRingDropsAndCountsInsteadOfBlocking` (capacity 1024, write 2 × 768 → second write returns false, `droppedFrames == 768`, reading returns the first 768 only), `wrapsAroundWithoutLosingFrames` (capacity 1000, 5 rounds of write 600 / read all, each round reads exactly 600 equal frames).
- [ ] **Step 2: Run** `swift test --filter LiveAudioRingTests` — expect FAIL (type missing).
- [ ] **Step 3: Implement `LiveAudioRing`** with storage preallocated at init. Guard the indices with an `os_unfair_lock` taken by `os_unfair_lock_trylock` on the IO thread (never `lock`): if the lock is busy, the cycle counts as dropped, so the IO thread can never wait. (`Synchronization.Atomic` needs macOS 15; no new dependency.) Levels go in a second preallocated array sized `capacityFrames / 64`.
- [ ] **Step 4: Run** `swift test --filter LiveAudioRingTests` — expect PASS.
- [ ] **Step 5: Wire the tap** — in `start()`, capture `liveTap` into the IO block; in `mix`, after the destination is filled, call `liveTap?.write(mixed: destination, frames:, micPeak:, systemPeak:)` where micPeak is the max over buffers `0..<buffers.count-1` and systemPeak the last buffer's peak when `isSystemAudioAvailable`, else 0. Pass the ring a 60 s capacity at the device rate. Build the app; record 10 s with no tap set and check the `.m4a` still plays.
- [ ] **Step 6: Commit** `feat(core): copy the live signal and source levels to a lock-free ring`

### Task 2: Speaker labels

**Files:**
- Create: `Sources/RecorderCore/SpeakerLabeler.swift`
- Test: `Tests/RecorderCoreTests/SpeakerLabelerTests.swift`

**Interfaces:**
- Consumes: `SourceLevel` (Task 1).
- Produces: `public enum Speaker: String { case me = "moi", them = "eux" }`; `public struct SpeakerLabeler { init(sampleRate: Double, windowSeconds: Double = 0.08, activeThreshold: Float = 0.02); mutating func add(_ levels: [SourceLevel]); func label(from: TimeInterval, to: TimeInterval) -> Speaker? }` — times in seconds of audio since capture start.

- [ ] **Step 1: Write the failing tests** — `systemActiveIsThem` (system above threshold in every window → `.them`, even with mic louder: speakers echo), `micOnlyIsMe` (system silent, mic active, after system audio was seen once → `.me`), `nothingBeforeAnySystemAudioWasSeen` (mic active, system never active → `nil`), `majorityWinsOverASpan` (6 windows them / 4 windows me → `.them`), `silenceIsNil`.
- [ ] **Step 2: Run** `swift test --filter SpeakerLabelerTests` — FAIL.
- [ ] **Step 3: Implement** per spec §4.3: per 80 ms window, system active → them; system silent and mic active → me; else none; `label` returns the majority of non-none windows in `[from, to)` or `nil`, and `nil` while no window has ever had system audio. Keep at most 2 h of windows (≈ 90 000), dropping the oldest.
- [ ] **Step 4: Run** — PASS.
- [ ] **Step 5: Commit** `feat(core): label speech me or them from the source levels`

### Task 3: Meeting transcript

**Files:**
- Create: `Sources/RecorderCore/MeetingTranscript.swift`
- Test: `Tests/RecorderCoreTests/MeetingTranscriptTests.swift`

**Interfaces:**
- Consumes: `Speaker` (Task 2).
- Produces: `public struct TranscriptDelta: Equatable { public let audioTime: TimeInterval; public let text: String }`; `public final class MeetingTranscript { init(delay: TimeInterval = 1.2, labeler: @escaping (TimeInterval, TimeInterval) -> Speaker?); func append(_ delta: TranscriptDelta); func rendered() -> String; func renderedSince(_ cursor: Int) -> (text: String, cursor: Int); func text(from: TimeInterval, to: TimeInterval) -> String; func lastMinute(now: TimeInterval) -> String; func lastThemPassage() -> String? }`.

- [ ] **Step 1: Write the failing tests** — `deltasAreShiftedByTheDelayBeforeLabelling` (a delta emitted at 5.0 s is asked of the labeler for ~3.8 s), `consecutiveSameSpeakerTextIsOnePassage` (rendered is `[eux] a b\n[moi] c`), `unlabelledTextHasNoTag`, `textBetweenTwoTimesKeepsOnlyThatSpan` (Prompt window), `renderedSinceReturnsOnlyNewText`, `lastThemPassageIsTheLatestEuxBlock`.
- [ ] **Step 2: Run** `swift test --filter MeetingTranscriptTests` — FAIL.
- [ ] **Step 3: Implement**; a passage closes when the label changes or after 2 s with no delta.
- [ ] **Step 4: Run** — PASS.
- [ ] **Step 5: Commit** `feat(core): keep the live transcript with me and them passages`

### Task 4: Assistant prompts

**Files:**
- Create: `Sources/RecorderCore/AssistantPrompts.swift`
- Test: `Tests/RecorderCoreTests/AssistantPromptsTests.swift`

**Interfaces:**
- Produces: `public enum AssistantAction { case prompt(spoken: String), panic(lastMinute: String), analyze(theirPassage: String) }`; `public enum AssistantPrompts { static func system(analysisLanguage: String) -> String; static func request(_ action: AssistantAction, newTranscript: String) -> String }`.

- [ ] **Step 1: Write the failing tests** — `systemPromptExplainsTheTagsAndTheThreeActions` (contains `[moi]`, `[eux]`, "no tools", the analysis language name), `promptRequestSaysTheUserMayNotBeAddressingYou`, `panicAsksForOneSentenceInTheSpokenLanguage`, `analyzeIncludesTheirPassage`, `emptyTranscriptStillBuildsEveryRequest` (no `Transcript so far:` header with nothing after it).
- [ ] **Step 2: Run** `swift test --filter AssistantPromptsTests` — FAIL.
- [ ] **Step 3: Implement**; the request starts with the new transcript since the last request (the session keeps the earlier part), then the action. Wording follows spec §4.4 table.
- [ ] **Step 4: Run** — PASS.
- [ ] **Step 5: Commit** `feat(core): the assistant's instructions for prompt, panic and analyze`

### Task 5: Voxtral worker and its Swift driver

**Files:**
- Create: `Assistant/pyproject.toml`, `Assistant/uv.lock`, `Assistant/voxtral_worker.py`, `Assistant/memory_fixes.py`, `Assistant/tests/test_memory_fixes.py`, `Assistant/tests/test_protocol.py`
- Create: `Sources/RecorderCore/LiveTranscriber.swift`, `Sources/RecorderCore/VoxtralTranscriber.swift`
- Test: `Tests/RecorderCoreTests/VoxtralTranscriberTests.swift` (uses a fake worker script in `Tests/RecorderCoreTests/Fixtures/fake_worker.sh`)

**Interfaces:**
- Consumes: `LiveAudioRing` (Task 1), `TranscriptDelta` (Task 3).
- Produces:
  - Worker protocol: started as `uv run --project <dir> python voxtral_worker.py --model <modelDir>`; reads raw little-endian float32 16 kHz mono PCM on stdin; writes one JSON object per line on stdout: `{"type":"ready"}` once loaded, `{"type":"text","audio_time":<seconds fed so far>,"text":"…"}` per delta, `{"type":"error","message":"…"}` before exiting on failure. EOF on stdin → drain, exit 0.
  - `memory_fixes.apply()` — patches `StreamingMel.append` to `trim(self._next_k * self.hop_length - self.pad_size - self.window_size)` after each call, and `VoxtralStreamingSession._n_adapter` / `_adapter_at` to drop pieces before `pos` with an `_adapter_base` offset (spec §4.2).
  - `public protocol LiveTranscriber: AnyObject { var onDelta: ((TranscriptDelta) -> Void)? { get set }; var onStateChange: ((TranscriberState) -> Void)? { get set }; func start(ring: LiveAudioRing) throws; func stop() }`; `public enum TranscriberState: Equatable { case loading, running, stopped(reason: String?) }`.
  - `public final class VoxtralTranscriber: LiveTranscriber` — `init(launch: [String], workingDirectory: URL)`; a background thread drains the ring every 100 ms, resamples with `AVAudioConverter` to 16 kHz, writes to the worker's stdin; a reader parses stdout lines.

- [ ] **Step 1: Write the failing Python tests** — `test_mel_buffer_stays_bounded` (`StreamingMel` with real mel filters, 600 appends of 1 600 samples → `len(_buf) < 4 * window_size + 1600`), `test_adapter_frames_are_dropped_once_consumed` (fake session with 100 pieces, `_adapter_at(pos)` for increasing pos → `len(_adapter_frames) <= 9` and values unchanged vs unpatched), `test_protocol_emits_ready_then_text` (worker run against a stub model object injected through an env var, 1 s of silence piped in → first line `ready`, exit 0).
- [ ] **Step 2: Run** `uv run --project Assistant pytest` — FAIL.
- [ ] **Step 3: Implement** `memory_fixes.py` and `voxtral_worker.py` (load model, apply window 2048 and delay 1200 from the global constraints, `create_streaming_session(max_tokens=10_000_000, transcription_delay_ms=1200)`, feed/step loop as in the spike: step until `sess._n_adapter() <= sess._pos`, flush stdout per line).
- [ ] **Step 4: Run** `uv run --project Assistant pytest` — PASS.
- [ ] **Step 5: Write the failing Swift tests** — `deltasFromTheWorkerReachOnDelta` (fake worker echoes two text lines), `readyMovesLoadingToRunning`, `workerExitReportsStoppedAndKeepsNoProcess` (fake worker exits 1 after an `error` line → `.stopped(reason: "…")`, process reaped), `pcmReachesTheWorkerAt16kHz` (fake worker counts stdin bytes; 1 s at 48 kHz written to the ring → 64 000 bytes ± one block).
- [ ] **Step 6: Run** `swift test --filter VoxtralTranscriberTests` — FAIL; implement; run — PASS.
- [ ] **Step 7: Real check** — with the model from Task 7 or a local copy, pipe 10 min of `ffmpeg -i <meeting.m4a> -ac 1 -ar 16000 -f f32le -` into the worker; its `footprint` stays within 6.5 GB after minute 3 and the run ends in under 6 min.
- [ ] **Step 8: Commit** `feat: the Voxtral worker with its two memory fixes, and its Swift driver`

### Task 6: LLM clients

**Files:**
- Create: `Sources/RecorderCore/LLMClient.swift`, `Sources/RecorderCore/ClaudeCodeSession.swift`, `Sources/RecorderCore/ClaudeAPIClient.swift`
- Test: `Tests/RecorderCoreTests/ClaudeCodeSessionTests.swift`, `Tests/RecorderCoreTests/ClaudeAPIClientTests.swift` (fixtures: recorded stream-json lines, recorded SSE body)

**Interfaces:**
- Produces: `public protocol LLMClient: AnyObject { func start(system: String) async throws; func send(_ text: String) -> AsyncThrowingStream<String, Error>; func stop() }`; `public enum LLMError: Error, Equatable { case notInstalled, notLoggedIn, processDied, http(Int), badResponse }`.
  - `ClaudeCodeSession(executable: URL? = nil)` — finds `claude` in `~/.local/bin`, `/opt/homebrew/bin`, `/usr/local/bin` when nil; one `Process` for the session with the exact flags of the global constraints; `send` writes `{"type":"user","message":{"role":"user","content":<text>}}` and yields each `stream_event` `text_delta` until the `result` event.
  - `ClaudeAPIClient(apiKey: String, session: HTTPSession)` — keeps the conversation (system + all turns) in memory, posts with `stream: true`, yields `content_block_delta` text.

- [ ] **Step 1: Write the failing tests** — `parsesTextDeltasUntilResult` (fixture lines → `["« Attention", ", une filiale…"]`), `aDeadClaudeProcessFailsTheRequestAndTheSession` (fake executable that exits after the first line → stream throws `.processDied`), `aMissingClaudeBinaryFailsFast` (`start` throws `.notInstalled` in < 1 s), `apiStreamsDeltasAndKeepsTheConversation` (FakeSession SSE; second request body contains the first answer as an assistant turn), `api401IsReported`.
- [ ] **Step 2: Run** `swift test --filter "ClaudeCodeSessionTests|ClaudeAPIClientTests"` — FAIL.
- [ ] **Step 3: Implement**; "not logged in" is detected from the `result` event's error text.
- [ ] **Step 4: Run** — PASS.
- [ ] **Step 5: Commit** `feat(core): ask Claude through a persistent claude process or the API`

### Task 7: Model and runtime install

**Files:**
- Create: `Sources/RecorderCore/AssistantInstaller.swift`
- Test: `Tests/RecorderCoreTests/AssistantInstallerTests.swift`
- Modify: app bundle — copy `uv` (pinned release, arm64) and `Assistant/` into `Contents/Resources/Assistant` via a Run Script build phase in `project.pbxproj`

**Interfaces:**
- Produces: `public final class AssistantInstaller { init(baseURL: URL, apiKey: String, root: URL = <Application Support>/WhiteboardRecorder/Assistant, session: HTTPSession); var isInstalled: Bool; func install(progress: @escaping (Double) -> Void) async throws }` — downloads the model files listed in the manifest, checks each `sha256`, then runs `uv sync --project <root>/worker` (Python 3.12 and the pinned deps come from PyPI through uv, not from Whiteboard).
  - Manifest contract (proposed to the backend, Step 0): `GET {apiBaseURL}/assistant/voxtral/manifest.json` → `{ "version": "2602-8bit-g64", "files": [ { "path": "model.safetensors", "url": "…", "size": 0, "sha256": "…" } ] }`, authenticated with the app's existing API key.

- [ ] **Step 0: Agree the endpoint with the backend agent** — post the manifest contract above in a Whiteboard note for the backend (as for the resumable upload), and upload the 8-bit model (built with `mlx_audio.convert --hf-path mlx-community/Voxtral-Mini-4B-Realtime-2602-fp16 -q --q-bits 8 --q-group-size 64`) plus a `LICENSE`/`NOTICE` with the Apache 2.0 text and Mistral attribution. If the backend picks another path or shape, change only the constant and the decoder in this task.
- [ ] **Step 1: Write the failing tests** — `installsEveryManifestFileAndMarksInstalled`, `aWrongChecksumDeletesTheFileAndThrows`, `alreadyInstalledVersionDownloadsNothing`, `aNewVersionReplacesTheOldOne`.
- [ ] **Step 2: Run** `swift test --filter AssistantInstallerTests` — FAIL; implement; run — PASS.
- [ ] **Step 3: Commit** `feat: download the assistant model from Whiteboard and set up its Python`

### Task 8: Preferences, coordinator and window

**Files:**
- Modify: `Sources/RecorderCore/Preferences.swift` (new keys), `WhiteboardRecorder/PreferencesModel.swift`, `WhiteboardRecorder/PreferencesView.swift`, `Config/WhiteboardRecorder.entitlements` (remove `com.apple.security.app-sandbox`), `WhiteboardRecorder/MenuBarController.swift` (start/stop with capture)
- Create: `Sources/RecorderCore/AssistantSession.swift` (pure state machine), `WhiteboardRecorder/AssistantCoordinator.swift`, `WhiteboardRecorder/AssistantWindowController.swift`, `WhiteboardRecorder/AssistantView.swift`
- Test: `Tests/RecorderCoreTests/AssistantSessionTests.swift`, `Tests/RecorderCoreTests/PreferencesTests.swift` (extend)

**Interfaces:**
- Consumes: everything above.
- Produces:
  - `Preferences`: `liveAssistantEnabled: Bool` (default **false**), `assistantBackend: String` (`"local-claude"` default, or `"api"`), `analysisLanguage: String` (default `"fr"`); the Anthropic key lives in `KeychainStore` under a new account `anthropic-api-key`.
  - `public final class AssistantSession` — events `promptTapped(at: TimeInterval)`, `panicTapped`, `analyzeTapped`, `answerFinished`, `recordingStopped`; effects `send(AssistantAction)`, `waitThenSend(seconds: 1.5)`, `setPromptRecording(Bool)`; one request in flight at a time (a tap while answering is ignored and the button greyed).

- [ ] **Step 1: Write the failing tests** — `assistantIsOffByDefault`, `promptNeedsTwoTapsAndWaitsOnePointFiveSeconds`, `stoppingWithAnOpenPromptSendsNothing`, `aTapWhileAnsweringIsIgnored`, `analyzeWithoutAnyThemPassageSaysSo` (effect is a local message "Nothing from the others yet", no request).
- [ ] **Step 2: Run** `swift test --filter "AssistantSessionTests|PreferencesTests"` — FAIL; implement `AssistantSession` and the preference keys; run — PASS.
- [ ] **Step 3: Build the app parts** — `AssistantCoordinator` creates ring, labeler, transcript, transcriber and LLM client when the capture starts **and** `liveAssistantEnabled`; tears everything down on stop; on any transcriber/LLM failure shows "Assistant stopped — the recording continues" and never touches the capture. `AssistantView`: three buttons (`Prompt` / `Stop prompt` while open, `Panic`, `Analyze`), answers streamed under them with time and action, window movable and resizable. Preferences: an **Experimental** section with the switch (warning: "Uses about 6 GB of memory and most of the GPU while recording. Apple Silicon only."), backend picker, API key field when `api`, analysis language, install button with progress (Task 7), the Apache 2.0 / Mistral notice.
- [ ] **Step 4: Build** with the xcodebuild command — succeeds; turn the assistant off and record 30 s: no Python or `claude` process appears (`pgrep -f voxtral_worker` empty).
- [ ] **Step 5: Commit** `feat(app): the live assistant window, behind an experimental switch`

### Task 9: Real-world check

**Files:**
- Modify: `docs/superpowers/specs/2026-12-08-live-assistant-design.md` (status and measured numbers)

- [ ] **Step 1:** Built app, assistant on, a real 1 h video call on speakers. Record every 5 min the `footprint` of the worker and of the app: worker flat within ±150 MB after minute 3; app unchanged vs a recording without the assistant.
- [ ] **Step 2:** From the app (not a terminal), time Panic and Analyze to first word; compare with spec §3.3 (2.5 s / 2.3 s).
- [ ] **Step 3:** Check the uploaded `.m4a` is complete and identical in length to the meeting.
- [ ] **Step 4:** Write the numbers in the spec, set its status to "implemented", commit `docs: the live assistant measured in a real meeting`.
