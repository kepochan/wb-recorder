import AppKit
import Foundation
import os

/// `SpeakerLabeler` is a value type mutated from the transcriber's pump thread
/// (levels) and read from its reader thread (labels, under the transcript's
/// lock). This box gives both one lock of their own; it never calls back into
/// the transcript, so the two locks cannot deadlock.
final class SharedSpeakerLabeler: @unchecked Sendable {
    private let lock = NSLock()
    private var labeler: SpeakerLabeler

    init(sampleRate: Double) {
        labeler = SpeakerLabeler(sampleRate: sampleRate)
    }

    func add(_ levels: [SourceLevel]) {
        lock.withLock { labeler.add(levels) }
    }

    func label(from: TimeInterval, to: TimeInterval) -> Speaker? {
        lock.withLock { labeler.label(from: from, to: to) }
    }
}

/// Runs the live assistant alongside a recording: the capture ring, the speech
/// worker, the transcript and the LLM, created when a capture starts with the
/// Experimental switch on and torn down when it stops.
///
/// The recording always wins. Nothing here may stop, alter or delete it: every
/// failure of the worker or the LLM only stops the assistant and says so. The
/// only thing this class gives the capture is a ring to copy into, and the
/// capture already drops into it rather than ever waiting on it.
@MainActor final class AssistantCoordinator {
    static let stoppedMessage = "Assistant stopped — the recording continues"
    static let unavailableMessage = "Assistant unavailable for this recording"
    /// Silence after which an answer is given up (`LLMIdleTimeout`): idle, not
    /// total, so a long answer that keeps streaming is never cut.
    static let answerIdleTimeout: TimeInterval = 60

    /// Everything that belongs to one recording. Callbacks hold on to the
    /// instance they were made for and compare it with `live`: once the
    /// recording has stopped (or the assistant failed), `live` is something
    /// else and late deltas, levels or answer chunks are dropped.
    private final class Live {
        let startedAt: Date
        let ring: LiveAudioRing
        let labeler: SharedSpeakerLabeler
        let transcript: MeetingTranscript
        let transcriber: VoxtralTranscriber
        /// Replaced when a stalled claude turn forces a fresh session.
        var llm: LLMClient
        let session: AssistantSession
        var transcriberRunning = false
        var llmReady = false
        /// `uv sync` of an updated worker running before its launch.
        var updatingWorker = false
        var tasks: [Task<Void, Never>] = []
        /// A failed write of the live file is logged once per meeting.
        var liveFileErrorLogged = false
        /// The inputs of the last successful write of the live file.
        var writtenTranscript: String?
        var writtenExchanges: [AssistantExchange]?

        init(startedAt: Date, ring: LiveAudioRing, labeler: SharedSpeakerLabeler,
             transcript: MeetingTranscript, transcriber: VoxtralTranscriber, llm: LLMClient) {
            self.startedAt = startedAt
            self.ring = ring
            self.labeler = labeler
            self.transcript = transcript
            self.transcriber = transcriber
            self.llm = llm
            // Taps and "now" are dated on the audio the ring kept, the clock
            // the transcript dates its words on: wall time drifts away from
            // it whenever cycles are dropped, and a prompt's span then misses
            // its own words.
            self.session = AssistantSession(transcript: transcript) { ring.keptSeconds }
        }

        var elapsed: TimeInterval { Date().timeIntervalSince(startedAt) }
    }

    private let preferences: Preferences
    private let anthropicKeychain = KeychainStore(account: KeychainStore.anthropicAccount)
    private let capture: CoreAudioCapture
    private let model = AssistantViewModel()
    /// Built the first time a recording wants the assistant, so with the
    /// switch off not even a window exists.
    private var window: AssistantWindowController?

    /// Set by `prepareForCapture` for the recording about to start.
    private var wanted = false
    private var pendingRing: LiveAudioRing?
    /// The bundled worker's dependencies changed since the last `uv sync`.
    private var pendingWorkerSync = false
    private var unavailableReason: String?
    private var live: Live?
    /// Workers stopped but possibly not reaped yet; the next one waits for
    /// all of them (`start(ring:llm:startedAt:)`).
    private let stoppingTranscribers = StoppingWorkers<VoxtralTranscriber> { $0.isWorkerAlive }
    /// This recording's requests that reached Claude, for the private note.
    private var exchanges = AssistantExchangeRecorder()
    /// The running meeting as a local file for a Claude Code skill; removed on
    /// every way out of the assistant.
    private let liveFile = LiveMeetingFile()
    private static let liveFileLog = Logger(subsystem: "com.kepochan.whiteboard-recorder", category: "live-file")
    /// Prompt timing, to explain a "nothing heard": `log show --predicate 'category == "assistant"'`.
    private static let log = Logger(subsystem: "com.kepochan.whiteboard-recorder", category: "assistant")
    private static let liveFileInterval: UInt64 = 2_000_000_000

    init(preferences: Preferences, capture: CoreAudioCapture) {
        self.preferences = preferences
        self.capture = capture
        model.onPrompt = { [weak self] in
            guard let self, let live = self.live else { return }
            let at = live.ring.keptSeconds
            Self.log.info("prompt tap at audio \(at, format: .fixed(precision: 2), privacy: .public)s, wall \(live.elapsed, format: .fixed(precision: 2), privacy: .public)s, transcript up to \(live.transcript.lastAudioTime, format: .fixed(precision: 2), privacy: .public)s, dropped \(live.ring.droppedFrames, privacy: .public) frames")
            self.dispatch(.promptTapped(at: at), label: "Prompt")
        }
        model.onPanic = { [weak self] in self?.dispatch(.panicTapped, label: "Panic") }
        model.onAnalyze = { [weak self] in self?.dispatch(.analyzeTapped, label: "Analyze") }
        model.onTyped = { [weak self] text in
            self?.dispatch(.typedPromptSubmitted(text), label: "Prompt") ?? false
        }
    }

    /// True while the window belongs to the current recording, for the
    /// "Show Assistant" menu item.
    var isActive: Bool { wanted }

    func showWindow() {
        guard wanted else { return }
        presentWindow()
    }

    private func presentWindow() {
        let controller = window ?? AssistantWindowController(model: model)
        window = controller
        controller.present()
    }

    // MARK: - Recording life

    /// Before `capture.start()`. With the switch off this only makes sure the
    /// capture has no ring, so nothing of the assistant runs or downloads.
    func prepareForCapture() {
        // Whatever an earlier recording left (one whose stop failed never had
        // them taken) is not this meeting's.
        exchanges = AssistantExchangeRecorder()
        capture.liveTap = nil
        pendingRing = nil
        pendingWorkerSync = false
        unavailableReason = nil
        wanted = preferences.liveAssistantEnabled
        guard wanted else { return }

        // Files only: no Keychain read (it can block on a prompt) before the
        // capture starts.
        guard AssistantInstaller.isInstalled() else {
            unavailableReason = "The speech model is not installed (Preferences → Experimental)."
            return
        }
        // An app update may bring a new worker: a few small files, compared
        // and copied here without the network. New dependencies are synced
        // later, off the main thread, before the worker launches (`start`).
        // A bundle missing a file keeps the installed copy, which ran before.
        pendingWorkerSync = (try? makeInstaller().refreshWorker()) ?? false
        // A new ring per recording: one left over from the last meeting would
        // hold its audio and its frame counter.
        guard let ring = CoreAudioCapture.makeLiveTap() else {
            unavailableReason = "No input device to listen to."
            return
        }
        pendingRing = ring
        capture.liveTap = ring
    }

    /// `capture.start()` threw: nothing was recorded, nothing to assist.
    func captureFailedToStart() {
        capture.liveTap = nil
        pendingRing = nil
        pendingWorkerSync = false
        wanted = false
        removeLiveFile()
    }

    /// After `capture.start()` returned.
    func captureStarted(at startedAt: Date) {
        // The capture took its own reference at start; clearing it here means
        // the next recording can never pick this ring up by accident.
        let ring = pendingRing
        pendingRing = nil
        capture.liveTap = nil
        guard wanted else { return }

        model.reset()
        presentWindow()

        guard let ring else {
            showUnavailable(unavailableReason)
            return
        }
        // The ring is built at the default input's rate; when the capture ended
        // up at another rate it was not wired in and no audio would ever come.
        guard capture.isLiveTapActive else {
            showUnavailable("The input device's sample rate changed as the recording started.")
            return
        }
        guard let llm = makeLLM() else { return }
        start(ring: ring, llm: llm, startedAt: startedAt)
    }

    /// After the capture stopped, whichever way it stopped.
    func recordingStopped() {
        wanted = false
        capture.liveTap = nil
        pendingRing = nil
        if let live {
            _ = live.session.handle(.recordingStopped)
            tearDown(live)
        }
        live = nil
        removeLiveFile()
        window?.close()
    }

    /// The finished recording's exchanges that reached Claude — local
    /// messages excluded — then cleared. Called once the capture stopped.
    func takeExchanges() -> [AssistantExchange] {
        exchanges.take()
    }

    // MARK: - Starting

    /// Without the Whiteboard key: here the installer only gives paths,
    /// refreshes the worker and syncs it, it never downloads the model.
    private func makeInstaller() -> AssistantInstaller {
        AssistantInstaller(baseURL: preferences.apiBaseURL, apiKey: "")
    }

    private func makeLLM() -> LLMClient? {
        switch preferences.assistantBackend {
        case "api":
            guard let key = anthropicKeychain.read(), !key.isEmpty else {
                showUnavailable("No Anthropic API key in Preferences → Experimental.")
                return nil
            }
            return ClaudeAPIClient(apiKey: key, session: URLSession.shared)
        default:
            return ClaudeCodeSession()
        }
    }

    /// `uv run` with the bundled binary by absolute path: an app opened from
    /// Finder has no Homebrew on its PATH. The uv directories are the ones the
    /// installer used, so `uv run` finds the interpreter and venv it set up
    /// instead of fetching new ones. `/usr/bin/env` sets them because the
    /// transcriber takes only a command line.
    private func workerLaunch(installer: AssistantInstaller) -> [String] {
        let root = AssistantInstaller.defaultRoot
        let uv = Bundle.main.resourceURL?.appendingPathComponent("Assistant/uv").path ?? "uv"
        return [
            "/usr/bin/env",
            "UV_PYTHON_INSTALL_DIR=\(root.appendingPathComponent("python").path)",
            "UV_CACHE_DIR=\(root.appendingPathComponent("uv-cache").path)",
            "UV_PROJECT_ENVIRONMENT=\(installer.workerDirectory.appendingPathComponent(".venv").path)",
            // --frozen: run what the installer synced, never re-lock or
            // reach the network at the start of a meeting.
            uv, "run", "--frozen", "--project", installer.workerDirectory.path,
            "python", "voxtral_worker.py", "--model", installer.modelDirectory.path,
        ]
    }

    private func start(ring: LiveAudioRing, llm: LLMClient, startedAt: Date) {
        let installer = makeInstaller()
        let labeler = SharedSpeakerLabeler(sampleRate: ring.sampleRate)
        let transcript = MeetingTranscript { from, to in labeler.label(from: from, to: to) }
        let transcriber = VoxtralTranscriber(launch: workerLaunch(installer: installer),
                                             workingDirectory: installer.workerDirectory)
        let live = Live(startedAt: startedAt, ring: ring, labeler: labeler,
                        transcript: transcript, transcriber: transcriber, llm: llm)
        self.live = live
        startLiveFile(live)

        // Pump thread; the labeler has its own lock and touches no UI.
        transcriber.onLevels = { levels in labeler.add(levels) }
        // `live` weakly: it owns the transcriber, which owns these closures.
        transcriber.onDelta = { [weak self, weak live] delta in
            DispatchQueue.main.async {
                guard let self, let live, self.live === live else { return }
                live.transcript.append(delta)
            }
        }
        transcriber.onStateChange = { [weak self, weak live] state in
            DispatchQueue.main.async {
                guard let self, let live, self.live === live else { return }
                switch state {
                case .loading:
                    break
                case .running:
                    live.transcriberRunning = true
                case let .stopped(reason):
                    self.fail(live, detail: reason ?? "The transcription stopped.")
                    return
                }
                self.refresh()
            }
        }

        let needsSync = pendingWorkerSync
        pendingWorkerSync = false
        live.updatingWorker = needsSync
        model.status = "Loading the speech model…"
        refresh()

        // One model in memory at a time: the last meeting's worker was
        // stopped hard, but a new one must not load until it is gone.
        guard stoppingTranscribers.anyAlive || needsSync else {
            launch(live)
            return
        }
        let stopping = stoppingTranscribers
        live.tasks.append(Task { [weak self, weak live] in
            // The capture already runs; the ring keeps the latest audio
            // meanwhile. Cancelling this task (recording stopped) ends uv.
            if needsSync {
                do {
                    try await installer.syncWorkerEnvironment()
                } catch {
                    guard let self, let live, self.live === live else { return }
                    self.fail(live, detail: "Updating the speech worker failed. Press Update in Preferences → Experimental. (\(error))")
                    return
                }
                guard let self, let live, self.live === live else { return }
                live.updatingWorker = false
                self.refresh()
            }
            for _ in 0..<50 where stopping.anyAlive {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            guard let self, let live, self.live === live else { return }
            if stopping.anyAlive {
                self.fail(live, detail: "The last meeting's speech worker is still stopping.")
            } else {
                self.launch(live)
            }
        })
    }

    /// Checks every 2 s and rewrites the live file only when the transcript or
    /// the exchanges changed (so "updated" moves only with new content and a
    /// quiet meeting causes no disk write). Cancelled by `tearDown`, before the file is removed.
    private func startLiveFile(_ live: Live) {
        live.tasks.append(Task { [weak self, weak live] in
            while !Task.isCancelled {
                guard let self, let live, self.live === live else { return }
                let transcript = live.transcript.rendered()
                let exchanges = self.exchanges.snapshot()
                do {
                    if transcript != live.writtenTranscript || exchanges != live.writtenExchanges {
                        try self.liveFile.update(LiveMeetingFile.markdown(
                            startedAt: live.startedAt, updatedAt: Date(),
                            transcript: transcript, exchanges: exchanges))
                        // Only after a successful write: a failed one retries next tick.
                        live.writtenTranscript = transcript
                        live.writtenExchanges = exchanges
                    }
                } catch {
                    if !live.liveFileErrorLogged {
                        live.liveFileErrorLogged = true
                        Self.liveFileLog.error("Could not write the live meeting file: \(error.localizedDescription, privacy: .public)")
                    }
                }
                try? await Task.sleep(nanoseconds: Self.liveFileInterval)
            }
        })
    }

    private func removeLiveFile() {
        do {
            try liveFile.remove()
        } catch {
            Self.liveFileLog.error("Could not remove the live meeting file: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func launch(_ live: Live) {
        do {
            try live.transcriber.start(ring: live.ring)
        } catch {
            fail(live, detail: "The transcription could not start (\(error)).")
            return
        }

        startLLM(live)
        refresh()
    }

    private func startLLM(_ live: Live) {
        let llm = live.llm
        let system = AssistantPrompts.system(analysisLanguage: preferences.analysisLanguage,
                                             vocabulary: preferences.assistantVocabularyTerms)
        live.tasks.append(Task { [weak self, weak live] in
            do {
                try await llm.start(system: system)
                guard let self, let live, self.live === live, live.llm === llm else {
                    // The recording stopped (or the assistant failed, or this
                    // client was replaced) while it was starting: end what
                    // the start just spawned.
                    llm.stop()
                    return
                }
                live.llmReady = true
                self.refresh()
            } catch {
                guard let self, let live, self.live === live, live.llm === llm else { return }
                self.fail(live, detail: Self.describe(error))
            }
        })
    }

    // MARK: - Buttons

    /// True when the event made a request go out.
    @discardableResult
    private func dispatch(_ event: AssistantSession.Event, label: String) -> Bool {
        guard let live else { return false }
        let effects = live.session.handle(event)
        var sent = false
        for effect in effects {
            switch effect {
            case let .setPromptRecording(open):
                model.promptOpen = open
            case let .showMessage(message):
                if message == AssistantSession.nothingHeard {
                    Self.log.notice("prompt: nothing heard; transcript up to \(live.transcript.lastAudioTime, format: .fixed(precision: 2), privacy: .public)s, ring at \(live.ring.keptSeconds, format: .fixed(precision: 2), privacy: .public)s")
                }
                model.answers.append(.init(time: Date(), action: label, text: message, isNote: true))
            case let .waitThenSend(seconds):
                live.tasks.append(Task { [weak self, weak live] in
                    try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                    guard let self, let live, self.live === live else { return }
                    self.dispatch(.promptWaitElapsed, label: label)
                })
            case let .send(action):
                sent = true
                send(action, label: label, live: live)
            }
        }
        refresh()
        return sent
    }

    private func send(_ action: AssistantAction, label: String, live: Live) {
        let cursor = live.session.transcriptCursor
        let request = AssistantPrompts.request(action, newTranscript: live.session.takeNewTranscript())
        let spoken = action.exchangeRecord.spoken
        let entry = AssistantViewModel.Answer(time: Date(), action: label, text: "", isNote: false, spoken: spoken)
        model.answers.append(entry)
        exchanges.begin(id: entry.id, time: entry.time, action: label, spoken: spoken)
        let stream = LLMIdleTimeout.guarding(live.llm.send(request), idle: Self.answerIdleTimeout)
        // Inherits the main actor: the stream yields on a background thread,
        // and each `await` resumes here on the main thread.
        live.tasks.append(Task { [weak self, weak live] in
            do {
                for try await chunk in stream {
                    guard let self, let live, self.live === live else { return }
                    self.model.appendText(chunk, to: entry.id)
                    self.exchanges.setAnswer(self.model.text(of: entry.id), for: entry.id)
                }
                guard let self, let live, self.live === live else { return }
                if self.model.text(of: entry.id).isEmpty {
                    self.model.appendText("(no answer)", to: entry.id)
                }
                self.exchanges.setAnswer(self.model.text(of: entry.id), for: entry.id)
                self.exchanges.finish(id: entry.id, failed: false)
                _ = live.session.handle(.answerFinished)
                self.refresh()
            } catch {
                guard let self, let live, self.live === live else { return }
                if LLMError.endsAssistant(error) {
                    // The window keeps the partial answer; the note says why it ends there.
                    let partial = self.model.text(of: entry.id)
                    let note = "(failed: \(Self.describe(error)))"
                    self.exchanges.setAnswer(partial.isEmpty ? note : partial + "\n" + note, for: entry.id)
                    self.exchanges.finish(id: entry.id, failed: true)
                    self.fail(live, detail: Self.describe(error))
                } else {
                    self.answerFailed(live, entry: entry.id, error: error, transcriptCursor: cursor)
                }
            }
        })
    }

    /// One answer failed (overloaded API, error result, stalled turn): say so
    /// in that answer and give the buttons back. Only a missing or dead
    /// backend ends the assistant (`LLMError.endsAssistant`).
    private func answerFailed(_ live: Live, entry: UUID, error: Error, transcriptCursor: Int) {
        let note = "(failed: \(Self.describe(error)))"
        model.appendText(model.text(of: entry).isEmpty ? note : "\n" + note, to: entry)
        exchanges.setAnswer(model.text(of: entry), for: entry)
        exchanges.finish(id: entry, failed: true)
        // The transcript this request carried may never have reached the
        // model: send it again with the next one.
        live.session.rewindTranscript(to: transcriptCursor)
        _ = live.session.handle(.answerFinished)
        if (error as? LLMError) == .timedOut, live.llm is ClaudeCodeSession {
            restartClaude(live)
        }
        refresh()
    }

    /// A stalled claude turn never sends its `result`, and the session
    /// refuses every later request until it does: end that process and start
    /// a fresh one. It remembers nothing, so the next request carries the
    /// whole transcript again. Buttons wait for it ("Starting Claude…").
    private func restartClaude(_ live: Live) {
        live.llm.stop()
        live.llmReady = false
        live.llm = ClaudeCodeSession()
        live.session.rewindTranscript(to: 0)
        startLLM(live)
    }

    // MARK: - State

    private func refresh() {
        guard let live else {
            model.canRequest = false
            model.canTapPrompt = false
            model.isBusy = false
            return
        }
        let ready = live.transcriberRunning && live.llmReady
        model.canRequest = ready && live.session.canRequest
        model.canTapPrompt = ready && live.session.canTapPrompt
        model.isBusy = !ready || live.updatingWorker || live.session.state == .answering || isWaiting(live)
        if live.updatingWorker {
            model.status = "Updating the speech worker…"
        } else if !live.transcriberRunning {
            model.status = "Loading the speech model…"
        } else if !live.llmReady {
            model.status = "Starting Claude…"
        } else if live.session.state == .answering || isWaiting(live) {
            model.status = "Asking Claude…"
        } else if model.promptOpen {
            model.status = "Listening to your prompt — click the mic again when done"
        } else {
            model.status = "Listening"
        }
        model.statusIsError = false
        model.detail = nil
    }

    private func isWaiting(_ live: Live) -> Bool {
        if case .waitingForPrompt = live.session.state { return true }
        return false
    }

    private func showUnavailable(_ reason: String?) {
        model.status = Self.unavailableMessage
        model.detail = reason
        model.statusIsError = true
        model.isBusy = false
        model.canRequest = false
        model.canTapPrompt = false
        model.promptOpen = false
    }

    /// The worker or the LLM failed: stop the assistant, keep its answers on
    /// screen, leave the capture alone.
    private func fail(_ failed: Live, detail: String) {
        guard live === failed else { return }
        _ = failed.session.handle(.recordingStopped)
        tearDown(failed)
        live = nil
        removeLiveFile()
        model.status = Self.stoppedMessage
        model.detail = detail
        model.statusIsError = true
        model.isBusy = false
        model.canRequest = false
        model.canTapPrompt = false
        model.promptOpen = false
    }

    /// Hard stops: the tail of the transcript and of an answer are thrown
    /// away anyway, and the worker holds ~6 GB until it exits.
    private func tearDown(_ live: Live) {
        live.tasks.forEach { $0.cancel() }
        live.tasks.removeAll()
        live.transcriber.stop(grace: 0)
        // Kept only while its worker runs: one that never started (stopped
        // while waiting) is dropped and hides nothing.
        stoppingTranscribers.add(live.transcriber)
        live.llm.stop()
    }

    private static func describe(_ error: Error) -> String {
        switch error as? LLMError {
        case .notInstalled?: return "Claude Code was not found on this Mac (looked in ~/.local/bin, /opt/homebrew/bin, /usr/local/bin)."
        case .notLoggedIn?: return "Claude Code is not logged in. Run `claude` in a terminal once."
        case .processDied?: return "The claude process stopped."
        case let .http(status)?: return "The Anthropic API answered with HTTP \(status)\(status == 429 || status == 529 ? " (busy, try again)" : "")."
        case .badResponse?: return "Claude's answer could not be read."
        case .timedOut?: return "No answer from Claude for \(Int(answerIdleTimeout)) seconds."
        case .interrupted?: return "Stopped."
        case nil: return error.localizedDescription
        }
    }
}
