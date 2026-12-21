# /wb-meeting reads only what is new — design (short)

## Intent
Each `/wb-meeting` call re-reads the whole live meeting file. After an hour the
terminal agent pays the full transcript on every call although its earlier
reads are already in its conversation. It should read only what is new.

## Goals / non-goals
- Later calls in the same Claude Code conversation read only the new transcript lines.
- The assistant's in-app answers are read only when the question is about them.
- No script, no stored cursor, no extra permission (Read only, as today).
- Not changing what the skill may do (read/search code only, transcript untrusted).

## Approaches
1. **Two files + offset reads** — chosen. `Live/transcript.md` (header, then one
   passage per line, only grows; the last line may still grow) and
   `Live/assistant.md` (the exchanges). The skill tells the agent to re-read
   `transcript.md` from the last line number it saw (the Read tool prints line
   numbers, so the number is already in its conversation).
2. Skill-only change on the single file — the Assistant section sits after the
   transcript and would be re-read every call.
3. Delta helper script keeping a per-session cursor — needs Bash permission and
   a reliable session id; more parts for the same result.

## Design
- Core: `LiveMeetingFile.transcriptURL` / `assistantURL` replace `defaultURL`;
  `transcriptMarkdown(...)` (today's header + Transcript section) and
  `assistantMarkdown(...)` replace `markdown(...)`. Temp files are named after
  their target so two writers in the same folder never delete each other's.
- App: the coordinator keeps two writers, rewrites each only when its own part
  changed, removes both on every way out (launch cleanup already removes the folder).
- Skill: `allowed-tools: Read(<Live folder>/*.md)`. First call: read
  `transcript.md` whole. Later calls: Read with `offset` = last line number seen
  (that line may have grown); if that returns nothing (a new, shorter meeting),
  read it whole. Read `assistant.md` only when asked about the assistant's answers.
- The installed skill becomes "outdated" (Preferences shows Update); it is
  reinstalled after the change.

## Left to the builder
Exact skill wording within the rules above; test updates.
