# Wake Claude — design (short)

## Intent
The live assistant listens all the time, so the spoken Prompt (talk between two
clicks) is redundant. Claude is increasingly used as an extra participant: the
screen is shared and people talk to it. One click should mean "look at what we
just said and react" — answer the last question(s), propose a solution when we
are stuck, settle a point. Claude works out from the last minutes what is asked.

## Goals
- Replace the mic button with a "Wake" button (same place in the composer).
- One click, no second click, minimal latency before the request leaves.
- Answer as a participant addressing the whole group, text only, short,
  in the language of the meeting.
- Code / Whiteboard access usable (same rules as Analyze: reads free, writes
  need Approve).

## Non-goals
- Voice output (TTS) — text only, decided.
- Global keyboard shortcut — decided against.
- Changing Panic, Help, Analyze, Check, typed field, Stop.

## Anti-goals
- A noticeable fixed wait after the click ("it's already not fast").
- Claude answering a stale question from ten minutes ago instead of the last one.

## Approaches considered
1. **Wake button, focus on the last 3 minutes** — chosen. The session already
   holds the whole meeting; the request sends what is new plus the last ~3 min
   quoted as "the recent exchange", with a participant instruction.
2. "Since Claude's last answer" window — drifts into huge blocks after a long
   silence; 1 already gets this for free through the session memory.
3. Wake word only — STT mangles "Claude", false/missed triggers. Kept as an
   addition to 1 (below), not a replacement: the button stays the reliable path.

## Design
- **Core:** new `AssistantAction.wake(recentExchange:)` replaces
  `.prompt(spoken:)`; `AssistantSession` gets `wakeTapped(at:)` replacing the
  two-tap prompt states (`promptOpen`, `waitingForPrompt`, `setPromptRecording`).
- **Latency:** after the click, send as soon as the transcript has a word dated
  at/after the click time (STT caught up), otherwise after at most **1.5 s**
  (the transcript emits words ~1.2 s after they are spoken; replaces the fixed 1.5 s + retries up to 6 s). If the last 3 min are empty,
  "Nothing to work with yet" as today.
- **Prompt:** system prompt's "kinds of request" swaps Prompt for Wake: "the
  people in the meeting are addressing you; find the latest question, blocker
  or decision in the recent exchange and react for the group; if nothing is
  addressed to you, give the single most useful contribution; be short; answer
  in the meeting's language". Tool rule lists Wake instead of Prompt.
- **UI:** mic button → Wake button with a hotel reception bell icon. SF
  Symbols has none (`concierge.bell` etc. do not exist), so it is a small custom
  SwiftUI `Shape` (dome, knob, base) drawn at the size and weight of the other
  composer symbols; fallback `bell` if it looks off. Tooltip "Réveiller Claude :
  il réagit aux dernières minutes". Disabled while an answer is in flight, like
  the other buttons. The log on tap stays.
- **Wake word (Preferences):** a text field "Mot d'activation" in the Assistant
  section, comma-separated variants to absorb STT spelling (default
  `Claude, Clode, Klod`; empty = off). Matching is whole-word, case- and
  accent-insensitive, on the new transcript text only (never on a replay).
  People say the word first and the question after ("Claude, tu en penses
  quoi ?"), so a hit arms the wake and it fires once nobody has spoken for
  **1.5 s** (the passage has ended), capped at 15 s after the hit. Then it is
  exactly a button Wake. Hits are ignored while an answer is in flight or a
  wake is already armed, and for 10 s after an answer ends (people repeating
  "Claude a dit…").

## Left to the builder
Exact drawing of the bell, wording of the prompt within the
rules above, test updates (the `.none` system-prompt pin test changes on purpose).
