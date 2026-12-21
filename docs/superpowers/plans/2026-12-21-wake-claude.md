# Wake Claude Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Replace the two-click spoken Prompt with a one-click "Wake" (hotel bell) and a configurable wake word, both asking Claude to react as a meeting participant to the last few minutes.

**Architecture:** A pure `WakeWordDetector` (RecorderCore) scans live transcript fragments. `AssistantSession` drops the prompt states and gains two timed paths, both driven by the existing `waitThenSend` tick: a button wake that waits at most 1.5 s for the transcription to catch up, and a word wake that waits for 1.5 s of quiet (max 15 s). Both send `AssistantAction.wake(recentExchange:)`. The app swaps the mic button for a custom-drawn bell and adds a Preferences field.

**Tech Stack:** Swift 5.9+, SwiftUI/AppKit, Swift Testing (`@Test`), SwiftPM core + Xcode app (file-system-synchronized groups: new files in `WhiteboardRecorder/` need no pbxproj edit).

**Spec:** `docs/superpowers/specs/2026-12-21-wake-claude-design.md`

## Global Constraints

- Core tests: `swift test`; app build: `xcodebuild -project WhiteboardRecorder.xcodeproj -scheme WhiteboardRecorder -configuration Debug -derivedDataPath build build`.
- Conventional commits ending with the line `Claude-Session: https://claude.ai/code/session_01F4a7scu3UdkTHbS9Fmfux3`.
- Never `rm -rf` globs or variables. Never open an on-screen window from a script or test.
- Text only, no TTS, no global keyboard shortcut. Panic, Help, Analyze, Check, typed field and Stop keep their behaviour.
- Button wake: send as soon as the transcript has a word dated at/after the click, otherwise after at most **1.5 s** (the transcript lags speech by ~1.2 s).
- Word wake: fires after **1.5 s** with no new word, capped at **15 s** after the hit; ignored while a request is waiting/armed/answering and for **10 s** after an answer ends.
- Wake word setting: comma-separated, default `Claude, Clode, Klod`, empty = off, whole-word, case- and accent-insensitive; used from the next recording.
- Recent exchange sent with a wake: the last **180 s** (`AssistantSession.analyzeWindow`).
- App UI copy stays in English like the rest of the app (ruling: the spec's French tooltip is translated): tooltip `Wake Claude: it reacts to the last few minutes`, Preferences label `Wake word`.

## Review Focus

1. Wake word said while Claude answers, or just after → no second request (Task 2 tests `wakeWordIgnoredWhileBusy`, `wakeWordIgnoredDuringCooldown`).
2. Wake word split across two STT fragments ("Cl" + "aude") → still detected, once (Task 1 `splitAcrossFragments`, `noSecondHitOnSameWord`).
3. People keep talking after the wake word → it still fires, at 15 s (Task 2 `wakeWordFiresAtCapWhileTalking`).
4. Bell clicked while a word wake is armed → sends at once instead of waiting (Task 2 `buttonWhileArmedSendsNow`).
5. Recording stopped during a wait or an armed wake → nothing sent afterwards (Task 2 `stopDuringWakeWaitSendsNothing`).

---

### Task 1: Wake word detector and setting

**Files:**
- Create: `Sources/RecorderCore/WakeWordDetector.swift`
- Modify: `Sources/RecorderCore/Preferences.swift` (next to `assistantVocabulary`)
- Test: `Tests/RecorderCoreTests/WakeWordDetectorTests.swift`, `Tests/RecorderCoreTests/PreferencesTests.swift`

**Interfaces:**
- Produces: `public struct WakeWordDetector { public init(variants: [String]); public var isEnabled: Bool { get }; public mutating func feed(_ fragment: String) -> Bool }`
- Produces: `Preferences.wakeWords: String` (UserDefaults key `assistantWakeWords`, default `"Claude, Clode, Klod"` when the key is absent; a stored empty string means off) and `Preferences.wakeWordVariants: [String]` (split on commas, trimmed, empties dropped).

- [ ] **Step 1: Write the failing tests** (`@Suite struct WakeWordDetectorTests`)

```swift
@Test func matchesWholeWordInSentence() {
    var d = WakeWordDetector(variants: ["Claude"])
    #expect(d.feed("Claude, tu en penses quoi ?"))
}
@Test func caseAndAccentInsensitive() {
    var d = WakeWordDetector(variants: ["Claude", "Klod"])
    #expect(d.feed("alors CLAUDE"))
    var e = WakeWordDetector(variants: ["Klod"])
    #expect(e.feed("Klód ?"))
}
@Test func splitAcrossFragments() {
    var d = WakeWordDetector(variants: ["Claude"])
    #expect(!d.feed(" Cl"))
    #expect(d.feed("aude ?"))
}
@Test func noSecondHitOnSameWord() {
    var d = WakeWordDetector(variants: ["Claude"])
    #expect(d.feed("Claude"))
    #expect(!d.feed(" est là"))
}
@Test func otherWordsDoNotMatch() {
    var d = WakeWordDetector(variants: ["Claude"])
    #expect(!d.feed("Claudia "))
    #expect(!d.feed("on a conclu "))
}
@Test func japaneseVariantMatchesInsideText() {
    var d = WakeWordDetector(variants: ["クロード"])
    #expect(d.feed("クロードさん、どう思う？"))
}
@Test func emptyVariantsAreOff() {
    var d = WakeWordDetector(variants: [])
    #expect(!d.isEnabled)
    #expect(!d.feed("Claude"))
}
```

In `PreferencesTests`: `wakeWordsDefaultAndOff` — fresh defaults → `wakeWords == "Claude, Clode, Klod"` and `wakeWordVariants == ["Claude", "Clode", "Klod"]`; after `wakeWords = ""` → `wakeWordVariants == []` and `wakeWords == ""` (stays off, does not fall back to the default).

- [ ] **Step 2: Run** `swift test --filter "WakeWordDetectorTests|PreferencesTests"` — FAIL (types missing).

- [ ] **Step 3: Implement.** Algorithm (the tests do not fully determine it):
  - Normalize with `folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)`.
  - Latin variants: keep a buffer; append the normalized fragment; map every non-letter/non-digit character to a space; a variant matches when `" " + variant + " "` is in `" " + buffer + " "` (the trailing token counts as complete, so "Cl"+"aude" matches when "aude" arrives; accepted edge: "Claude" then "tte" already matched).
  - Variants containing kana/kanji (U+3040–U+30FF, U+4E00–U+9FFF): plain substring match on the buffer.
  - After a hit, clear the buffer. Otherwise keep only the last token (text after the last space), capped at 64 characters.

- [ ] **Step 4: Run** — PASS; full `swift test` passes.

- [ ] **Step 5: Commit** `feat(core): wake word detector and setting`

---

### Task 2: Wake action, prompts and session state machine

**Files:**
- Modify: `Sources/RecorderCore/AssistantPrompts.swift`, `Sources/RecorderCore/AssistantSession.swift`, `Sources/RecorderCore/MeetingTranscript.swift`
- Test: `Tests/RecorderCoreTests/AssistantSessionTests.swift`, `Tests/RecorderCoreTests/AssistantPromptsTests.swift`, `Tests/RecorderCoreTests/MeetingTranscriptTests.swift`

**Interfaces:**
- Produces: `MeetingTranscript.lastWordTime: TimeInterval` — shifted `end` of the newest segment (same clock as `text(from:to:)` and the taps), 0 when empty.
- Produces: `AssistantAction.wake(recentExchange: String)` replacing `.prompt(spoken:)`; `exchangeRecord` → `("Wake", nil)`.
- Produces: `AssistantSession.Event`: `wakeTapped(at: TimeInterval)`, `wakeWordHeard`, `waitElapsed` (renamed from `promptWaitElapsed`); `promptTapped` removed.
- Produces: `AssistantSession.Effect`: `send`, `waitThenSend(seconds:)`, `showMessage`; `setPromptRecording` removed.
- Produces: `AssistantSession.State`: `idle`, `waitingForWake(tappedAt: TimeInterval, waited: TimeInterval)`, `wakeArmed(armedAt: TimeInterval, lastWord: TimeInterval, quietSince: TimeInterval)`, `answering`, `stopped`.
- Produces: `canRequest` (idle only, unchanged); `canWake: Bool` (idle or `wakeArmed`); `canTapPrompt`, `promptWait`, `promptRetry`, `promptMaxWait`, `nothingHeard` removed.
- Produces constants: `wakeTick = 0.25`, `wakeMaxWait = 1.5`, `wakeWordQuiet = 1.5`, `wakeWordMaxWait = 15`, `wakeWordCooldown = 10`.

- [ ] **Step 1: Write the failing tests.** Replace every prompt test in `AssistantSessionTests` with these (fake `now` as a mutable var; `MeetingTranscript(delay: 0)`):
  - `wakeSendsOnceTranscriptCatchesUp`: words at 100–118; `wakeTapped(at: 120)` → `[.waitThenSend(seconds: 0.25)]`, state `waitingForWake`; `waitElapsed` with no new word → `[.waitThenSend(seconds: 0.25)]`; append word at 120.3, now = 121 → `waitElapsed` returns `[.send(.wake(recentExchange: <text 0…121 window>))]`, state `.answering`.
  - `wakeSendsAfterOneSecondWithoutNewWord`: four `waitElapsed` with no new word → the fourth returns `.send(.wake(...))`.
  - `wakeWithEmptyTranscriptSaysNothingToWorkWith`: after 1.5 s → `[.showMessage(AssistantSession.nothingToWorkWith)]`, state `.idle`.
  - `wakeWordArmsAndFiresAfterQuiet`: idle, `wakeWordHeard` → `[.waitThenSend(seconds: 0.25)]`, state `wakeArmed`; words keep arriving (advance now 0.25 per tick, append a word each tick) → keeps ticking; stop appending → fires `.send(.wake(...))` on the first tick where `now - quietSince >= 1.5`.
  - `wakeWordFiresAtCapWhileTalking`: a new word every tick → fires when `now - armedAt >= 15`.
  - `buttonWhileArmedSendsNow`: armed, `wakeTapped(at:)` → `[.send(.wake(...))]` at once.
  - `wakeWordIgnoredWhileBusy`: in `.answering` and in `waitingForWake`, `wakeWordHeard` → `[]`, state unchanged.
  - `wakeWordIgnoredDuringCooldown`: `answerFinished` at now = 50; `wakeWordHeard` at 59 → `[]`; at 60.1 → arms. The bell at 51 (`wakeTapped`) is not blocked by the cooldown.
  - `stopDuringWakeWaitSendsNothing`: `wakeTapped`, `recordingStopped` → `[]`, then `waitElapsed` → `[]`; same from `wakeArmed`.
  - `canWakeStates`: `canWake` true in idle and wakeArmed, false in waitingForWake/answering/stopped; `canRequest` false in wakeArmed.

  In `MeetingTranscriptTests`: `lastWordTimeIsShifted` — `MeetingTranscript(delay: 1.2)`, append delta at audioTime 10 → `lastWordTime == 8.8`; empty → 0.

  In `AssistantPromptsTests`: update `noAccessSystemPromptIsUnchanged` to the new text (the Prompt line replaced by the Wake line below, `<spoken>` dropped from the tag list); add `wakeRequestQuotesRecentExchange` asserting the request contains `Action: Wake.`, `<recent_exchange>`, and `react for the whole group`; tool-rule test expects `- Wake, Typed, Analyze, Help and Check: you may use tools`.

- [ ] **Step 2: Run** `swift test --filter "AssistantSessionTests|AssistantPromptsTests|MeetingTranscriptTests"` — FAIL.

- [ ] **Step 3: Implement.**
  - Prompts, exact copy. System line replacing the Prompt line (still "Six kinds of request"):
    `- Wake: the people in the meeting called on you as a participant; the screen may be shared with everyone. Find the latest question, blocker or decision in the recent exchange and react for the whole group: answer it, propose a solution, or settle it. If nothing is addressed to you, give the single most useful contribution. Short, in the language being spoken at that moment.`
    Tag list: `<transcript>, <last_minute> , <their_passage>, <recent_exchange> and <typed>`. Tool rule: `- Wake, Typed, Analyze, Help and Check: you may use tools, …` (rest unchanged).
    Request block:
    ```
    Action: Wake.
    The people in the meeting called on you. The last few minutes of the exchange:
    <recent_exchange>…</recent_exchange>
    They are addressing you as a participant. Find the latest question, blocker or decision in this exchange and react for the whole group: answer it, propose a solution, or settle it, using the whole meeting. If nothing is addressed to you, give the single most useful contribution. Be short, in the language being spoken at this moment.
    ```
  - Session transitions (anything not listed returns `[]`; `recordingStopped` from any state → `.stopped`, `[]`):
    - `idle + wakeTapped(at)` → `waitingForWake(at, 0)`, tick.
    - `waitingForWake + waitElapsed` → `waited += wakeTick`; send if `transcript.lastWordTime >= tappedAt` or `waited >= wakeMaxWait - 0.001`, else tick.
    - `idle + wakeWordHeard` → `[]` if `now() - lastAnswerEnd < wakeWordCooldown`; else `wakeArmed(now(), transcript.lastWordTime, now())`, tick.
    - `wakeArmed + waitElapsed` → if `lastWordTime != lastWord` update `lastWord`, `quietSince = now()`; send if `now() - quietSince >= wakeWordQuiet` or `now() - armedAt >= wakeWordMaxWait`, else tick.
    - `wakeArmed + wakeTapped` → send now.
    - `answering + answerFinished` → idle, `lastAnswerEnd = now()` (initially `-infinity`).
    - "send" = `end = now()`, `recent = transcript.text(from: max(0, end - analyzeWindow), to: end)`; empty → idle + `showMessage(nothingToWorkWith)`; else `.answering` + `.send(.wake(recentExchange: recent))`.
  - Update the type's doc comment (no more "toggling the Prompt button").

- [ ] **Step 4: Run** — PASS; full `swift test` passes (fix any other test still naming `.prompt`/`promptTapped`).

- [ ] **Step 5: Commit** `feat(core): wake action replaces the spoken prompt`

---

### Task 3: App — bell button, wake word wiring, Preferences field

**Files:**
- Create: `WhiteboardRecorder/HotelBellIcon.swift`
- Modify: `WhiteboardRecorder/AssistantCoordinator.swift`, `WhiteboardRecorder/AssistantView.swift`, `WhiteboardRecorder/PreferencesModel.swift`, `WhiteboardRecorder/PreferencesView.swift`

**Interfaces:**
- Consumes: Task 1 `WakeWordDetector`, `Preferences.wakeWords`/`wakeWordVariants`; Task 2 events/effects/states, `canWake`.
- Produces: `AssistantViewModel.onWake: () -> Void`, `canWake: Bool` (replacing `onPrompt`, `canTapPrompt`, `promptOpen`); `struct HotelBellIcon: View` (size parameter, default 15 pt).

- [ ] **Step 1: Coordinator.**
  - `model.onWake` dispatches `.wakeTapped(at: live.ring.keptSeconds)` with label `"Wake"`, keeping the info log line (renamed "wake tap").
  - `Live` gains `var wakeWord: WakeWordDetector`, built in `start(...)` from `preferences.wakeWordVariants`. In `transcriber.onDelta`'s main-queue block, after `live.transcript.append(delta)`: `if live.wakeWord.feed(delta.text) { dispatch(.wakeWordHeard, label: "Wake") }` (log at info: "wake word heard").
  - `dispatch`: drop `setPromptRecording` and the `nothingHeard` log; `waitThenSend` dispatches `.waitElapsed`.
  - `refresh`/`showUnavailable`/`fail`: `canTapPrompt`→`canWake` (`ready && live.session.canWake`), drop `promptOpen`. `isWaiting` true for `waitingForWake` and `wakeArmed`. Status for `wakeArmed`: `Heard the wake word — waiting for the end of the sentence`; for `waitingForWake`: `Asking Claude…` (as today). Remove the "Listening to your prompt" status.
- [ ] **Step 2: View.** Composer: the mic button becomes the bell: `HotelBellIcon` in the same 32 pt circle (`Color.secondary.opacity(0.15)`), `.disabled(!model.canWake)`, opacity 0.4 when disabled, `.help("Wake Claude: it reacts to the last few minutes")`, `.accessibilityLabel("Wake Claude")`. Text field placeholder always `Ask the assistant…`. Status light: remove `.recording` (no more prompt open).
- [ ] **Step 3: Bell.** `HotelBellIcon`: a SwiftUI `Shape`/`Canvas` drawing a reception bell — a half-dome, a small knob on top, a flat base wider than the dome — stroked/filled in `.primary` at the visual weight of the 15 pt semibold SF Symbols beside it. If it cannot be made to read clearly at that size, use `Image(systemName: "bell.fill")` instead and say so in the report.
- [ ] **Step 4: Preferences.** `PreferencesModel.wakeWords` loaded/saved like `assistantVocabulary`. In `PreferencesView`, right after the "Names to spell right" block: `TextField("Wake word", text: $model.wakeWords, prompt: Text("Claude, Clode, Klod"))` and caption `Comma-separated spellings. Saying one makes the assistant react to the last few minutes, like the bell. Empty turns it off. Used from the next recording.`
- [ ] **Step 5: Build** the app command from Global Constraints — `** BUILD SUCCEEDED **`; `swift test` passes. Grep: `grep -rn "promptOpen\|canTapPrompt\|onPrompt\|promptTapped\|setPromptRecording" WhiteboardRecorder Sources` returns nothing.
- [ ] **Step 6: Off-screen render check** of the composer (an `NSHostingView` in an `NSWindow(defer: true)` never ordered in, `cacheDisplay` to PNG in the scratchpad) to confirm the bell reads at size, in light and dark appearance. Never order a window front.
- [ ] **Step 7: Commit** `feat(app): bell button and wake word replace the mic`
