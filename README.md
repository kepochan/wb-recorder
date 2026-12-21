# Whiteboard Recorder

A macOS menu bar app that records your meeting — **microphone and system audio
mixed into a single file** — and uploads it to
[Whiteboard](https://whiteboard.kepochan.com), which transcribes it into a note.

It replaces `meeting-agent-client-mac`, whose backend is being shut down.

## The app lives in the menu bar, nowhere else

Whiteboard Recorder has **no Dock icon and opens no window** (it is
`LSUIElement`). A circle appears in the menu bar at the top of the screen, and
that is all there is to see while nothing is being recorded. If you launch it
and nothing seems to happen, that is expected — look for the circle in the menu
bar, not for a window.

## Installing

1. Download `WhiteboardRecorder.zip`, unzip it, drag the app into `/Applications`.
2. On first launch, right-click the circle in the menu bar and open
   **Preferences…** to paste an API key. Create the key in Whiteboard under
   **Settings → API keys**, with the scopes `recordings:read` and
   `recordings:write` to upload, plus `notes:read` so the app can offer the
   workspace's existing tags.
3. Start a first recording (left-click the circle). macOS then asks for **two
   permissions**, one after the other — not before, and not at launch:
   - access to the **microphone**;
   - permission to **capture audio from other applications** ("Audio Recording"
     in System Settings → Privacy & Security).

   Both are needed. Without the second one only your own voice is recorded, and
   the other participants in the call are silent on the recording.

The app is signed but not notarised. On a machine other than the one it was
built on, macOS blocks the first launch: allow it from System Settings →
Privacy & Security.

## Using it

- **Left-click**: starts recording **immediately**. Nothing else happens and
  nothing is asked, so no part of the meeting is lost.
- **Left-click again**: stops the recording, then asks for the details —
  workspace, title, meeting date and time, language, visibility, tags. The
  meeting date defaults to the instant the recording *started*, not the instant
  it stopped. The language starts on French. Visibility offers three tabs: **Only me**
  (the default), **Share with team** (workspace members can edit) and **Anyone
  with the link** (view and edit, even signed out). Read-only access is given
  per person, by inviting them to the note from Whiteboard.
- **OK** hands the recording to the upload queue. Uploads run in the
  background, one at a time, in pieces: a cut connection resumes where the
  server stopped, and a quit or a crash resumes at the next launch. The window
  shows the progress and can be closed; the icon is free for the next meeting at
  once.
- **Save a copy…** keeps a copy of the `.m4a` before it is sent. The
  local file is deleted once the upload succeeds, so this is the moment to ask
  for one.
- **Discard** throws the recording away.
- **Right-click**: elapsed time while recording, **Preferences…**, **Quit**.

The audio is not kept on the server: it is deleted once transcribed. The app
keeps its local copy until the server has the whole file and has created the
recording, then deletes it.

Tags are chosen from the tags that already exist in the workspace — the app
never invents one, and never sends a colour it did not receive. The `meeting`
tag is selected from the start and cannot be removed: the server puts it on
every recording anyway.

## When an upload fails

After four failed attempts in a row the upload pauses. It resumes by itself when
the network comes back, or from **Resume upload** in the window or the
right-click menu. A refused upload (key, workspace, title) shows the alert
below; it leaves the queue so the next one can go.

The local recording is **never deleted** on failure. An alert offers:

- **Retry**, when another attempt could plausibly succeed — or **Upload again**
  when the upload was finishing as it was cut, and the recording may already be
  on Whiteboard: check there first;
- **Save…**, to choose where to put the `.m4a`;
- **Close**.

If you dismiss the alert without choosing, or if the failure came from the
recording itself rather than from the upload, the file is moved to your save
folder — `~/Downloads` by default, configurable in the preferences.

Quitting the app mid-recording does not lose it either: the recording is
finalised, moved to the save folder, and the app tells you where it went. A file
left behind by a crash is recovered the next time the app starts.

## API key

The key is stored in the macOS Keychain, never in the preferences in clear text
and never in a file in this repository. It needs the scopes `recordings:read`,
`recordings:write` and `notes:read`, and is created in Whiteboard under
**Settings → API keys**.

## Experimental: live assistant

Off by default. **Preferences… → Experimental → Live assistant** opens, next
to each recording, a small window that listens to the meeting as it happens:
**Prompt** (tap before and after a question you are asked), **Panic** (one
sentence to say now), **Help** (win the debate: the other side's flaws, your
counter-arguments, a question to ask), **Analyze** (where the meeting stands)
and **Check** (what was missed, left unclear or left pending). Turning it on
never affects the recording itself: if the assistant fails, it stops and says
so, and the recording continues.

- **Apple Silicon only**, and it uses about **6 GB of memory** and most of the
  GPU while recording.
- The speech model (4.4 GB) is **downloaded from Whiteboard** with your API key,
  only when you press **Install…** (or **Update**, unavailable while
  recording). Everything goes into
  `~/Library/Application Support/WhiteboardRecorder/Assistant`; deleting that
  folder uninstalls it.
- Answers come from Claude, either **Claude on this Mac** (Claude Code
  installed and logged in; the app runs `claude -p` without tools, MCP servers,
  settings or saved sessions) or the **Anthropic API** with your own key, kept
  in the Keychain.
- **Code and Whiteboard access.** The **⋯** menu in the assistant window has
  two toggles, off at the start of every meeting: **Code** lets Claude read the
  code folder chosen in Preferences, **Whiteboard** lets it use your Whiteboard
  workspace through your own MCP setup. A chip under the status line shows what
  is on. Before Claude uses a tool, the window asks: **Approve** or **Deny**
  appears above Panic and Analyze, and nothing runs until you answer. **Stop**
  (the red button that replaces Send while an answer is in flight) cancels the
  answer. Both toggles need **Claude on this Mac**; with the Anthropic API they
  stay off.
- **Assistant note.** Once at least one request was sent to Claude during a
  recording (even one that failed), the end-of-recording window offers **Save
  the assistant's answers as a private note** (on by default). Once the
  meeting is uploaded, the app creates a private Whiteboard note, “Assistant —
  <title>”, in the same workspace, linked to the meeting's note and tagged
  `meeting` (and `assistant` if the workspace has that tag). It waits on disk
  until it is sent, and a paused send is retried when the network comes back,
  on wake and every 15 minutes. When the answers can never reach a note — a
  quit while recording, a recording that failed to stop, an upload that failed
  or whose audio is gone — they are written as a Markdown file beside the
  audio in the save folder, `<audio name> — assistant.md`; if Whiteboard
  refuses the note, the app offers to save it as a Markdown file there too.
  **Discard** drops the answers too.
- **`/wb-meeting` in Claude Code.** While a recording with the live assistant
  runs, the app keeps the meeting (live transcript, `[moi]`/`[eux]` speaker
  labels, and the assistant's exchanges) in
  `~/Library/Application Support/WhiteboardRecorder/Live/meeting.md`, and
  deletes it when the recording stops. **Preferences… → Experimental → Use the
  live meeting from Claude Code** installs a user skill
  (`~/.claude/skills/wb-meeting`); in any Claude Code session, inside the repo
  you are in, `/wb-meeting [question]` answers the latest technical question
  raised in the meeting by reading that repo's code. The same button updates
  or removes the skill.
- The speech model is a modified version of
  Voxtral by **Mistral AI**, licensed under the **Apache
  License 2.0**.

## Technical note: no sandbox

Up to 1.2.0 the app ran under App Sandbox. It no longer does: the live
assistant's child processes (`claude`, the Python speech worker) would inherit
the sandbox and could not read Claude Code's login or the Python runtime. The
app is distributed outside the App Store, so this costs nothing there. Capture
is unchanged: CoreAudio *process taps* (`AudioHardwareCreateProcessTap`) record
system audio without a kernel extension.

On the first launch without the sandbox, the app moves its data once from the
old container (`~/Library/Containers/<bundle id>/Data`) — queued uploads,
recordings waiting to be sent, and preferences — into the regular `~/Library`.
It never overwrites or deletes anything; whatever cannot be moved stays where
it was and is retried at the next launch.

## Development

Building the app needs [uv](https://docs.astral.sh/uv/) (`brew install uv`):
a build phase bundles it with the live assistant's worker sources
(`scripts/bundle-assistant.sh`), and the build fails without it.

```bash
swift test          # the business logic (RecorderCore), without Xcode
./run.sh            # builds in debug and launches the app
./build-release.sh  # produces WhiteboardRecorder.app and WhiteboardRecorder.zip
```

No API key may appear in the code, in a script, or in a commit.
