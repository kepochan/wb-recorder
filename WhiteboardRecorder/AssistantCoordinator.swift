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

    /// The answer being written: what Stop, Approve and Deny act on.
    private final class AnswerInFlight {
        let entry: UUID
        /// Where the session's transcript stood before this request.
        let transcriptCursor: Int
        /// This request carried the earlier exchanges (re-armed if it fails).
        let carriedReplay: Bool
        /// A Panic uses no tools: its requests are denied without asking, so
        /// the one sentence never waits behind an approval.
        let isPanic: Bool
        var task: Task<Void, Never>?
        /// Approve holds for the rest of the answer.
        var approved = false
        /// Tool requests waiting for Approve / Deny; the first one is shown.
        var queue: [ToolRequest] = []
        var toolActivity: String?
        var stopRequested = false

        init(entry: UUID, transcriptCursor: Int, carriedReplay: Bool, isPanic: Bool) {
            self.entry = entry
            self.transcriptCursor = transcriptCursor
            self.carriedReplay = carriedReplay
            self.isPanic = isPanic
        }
    }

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
        /// Claude on this Mac (access is possible), not the API.
        let usesLocalClaude: Bool
        /// `startLLM` ran once: a later client must be started by hand.
        var llmStarted = false
        /// What the running claude was launched with.
        var access: ClaudeAccess = .none
        /// A toggle asked while an answer (or a wake wait) was under way.
        var pendingAccess: ClaudeAccess?
        /// The next request carries the meeting's earlier exchanges.
        var replayExchanges = false
        /// `mcpServers.whiteboard` of ~/.claude.json, read once per meeting.
        var whiteboardEntry: Data?
        var whiteboardChecked = false
        var answer: AnswerInFlight?
        /// Listens to the transcript for the wake word.
        var wakeWord: WakeWordDetector
        /// The Wake word pill: on at the start of each meeting.
        var wakeWordOn = true
        /// The one pending `waitThenSend` tick; a stale one must never cut a later wait short.
        var waitTask: Task<Void, Never>?

        init(startedAt: Date, ring: LiveAudioRing, labeler: SharedSpeakerLabeler,
             transcript: MeetingTranscript, transcriber: VoxtralTranscriber, llm: LLMClient,
             wakeWord: WakeWordDetector) {
            self.startedAt = startedAt
            self.ring = ring
            self.labeler = labeler
            self.transcript = transcript
            self.transcriber = transcriber
            self.llm = llm
            self.wakeWord = wakeWord
            self.usesLocalClaude = llm is ClaudeCodeSession
            // The web is always open to Claude on this Mac; the API has no tools.
            self.access = usesLocalClaude ? ClaudeAccess(web: true) : .none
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
    private let transcriptFile = LiveMeetingFile(url: LiveMeetingFile.transcriptURL)
    private let assistantFile = LiveMeetingFile(url: LiveMeetingFile.assistantURL)
    private static let liveFileLog = Logger(subsystem: "com.kepochan.whiteboard-recorder", category: "live-file")
    /// Wake timing, to explain a missed wake: `log show --predicate 'category == "assistant"'`.
    private static let log = Logger(subsystem: "com.kepochan.whiteboard-recorder", category: "assistant")
    private static let liveFileInterval: UInt64 = 2_000_000_000

    init(preferences: Preferences, capture: CoreAudioCapture) {
        self.preferences = preferences
        self.capture = capture
        model.onWake = { [weak self] in
            guard let self, let live = self.live else { return }
            let at = live.ring.keptSeconds
            Self.log.info("wake tap at audio \(at, format: .fixed(precision: 2), privacy: .public)s, wall \(live.elapsed, format: .fixed(precision: 2), privacy: .public)s, transcript up to \(live.transcript.lastAudioTime, format: .fixed(precision: 2), privacy: .public)s, dropped \(live.ring.droppedFrames, privacy: .public) frames")
            self.dispatch(.wakeTapped(at: at), label: "Wake")
        }
        model.onPanic = { [weak self] in self?.dispatch(.panicTapped, label: "Panic") }
        model.onAnalyze = { [weak self] in self?.dispatch(.analyzeTapped, label: "Analyze") }
        model.onHelp = { [weak self] in self?.dispatch(.helpTapped, label: "Help") }
        model.onCheck = { [weak self] in self?.dispatch(.checkTapped, label: "Check") }
        model.onTyped = { [weak self] text in
            self?.dispatch(.typedPromptSubmitted(text), label: "Prompt") ?? false
        }
        model.onToggleCode = { [weak self] in self?.toggleCode() }
        model.onToggleWhiteboard = { [weak self] in self?.toggleWhiteboard() }
        model.onToggleWakeWord = { [weak self] in self?.toggleWakeWord() }
        model.onApprove = { [weak self] in self?.approve() }
        model.onDeny = { [weak self] in self?.deny() }
        model.onStop = { [weak self] in self?.stopAnswer() }
        // A code folder chosen in Preferences mid-meeting enables the toggle.
        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshAccess() }
        }
    }

    private var defaultsObserver: NSObjectProtocol?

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
        removeMCPConfig()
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
        removeMCPConfig()
        clearAnswerControls()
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
            return ClaudeCodeSession(access: ClaudeAccess(web: true))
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
                        transcript: transcript, transcriber: transcriber, llm: llm,
                        wakeWord: WakeWordDetector(variants: preferences.wakeWordVariants))
        self.live = live
        startLiveFile(live)
        if let session = llm as? ClaudeCodeSession { wireTools(session, live: live) }
        if live.usesLocalClaude { lookUpWhiteboard(live) }

        // Pump thread; the labeler has its own lock and touches no UI.
        transcriber.onLevels = { levels in labeler.add(levels) }
        // `live` weakly: it owns the transcriber, which owns these closures.
        transcriber.onDelta = { [weak self, weak live] delta in
            DispatchQueue.main.async {
                guard let self, let live, self.live === live else { return }
                live.transcript.append(delta)
                // Always fed, so the detector's buffer stays coherent; acted on only when ready.
                if live.wakeWord.feed(delta.text) {
                    Self.log.info("wake word heard")
                    if live.wakeWordOn && live.transcriberRunning && live.llmReady {
                        self.dispatch(.wakeWordHeard, label: "Wake")
                    }
                }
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

    /// Checks every 2 s and rewrites each live file only when its own part
    /// changed (so "updated" moves only with new words and a quiet meeting
    /// causes no disk write). Cancelled by `tearDown`, before the files are removed.
    private func startLiveFile(_ live: Live) {
        live.tasks.append(Task { [weak self, weak live] in
            while !Task.isCancelled {
                guard let self, let live, self.live === live else { return }
                let transcript = live.transcript.rendered()
                let exchanges = self.exchanges.snapshot()
                // Separate attempts: one file failing must not hold the other back.
                if transcript != live.writtenTranscript {
                    do {
                        try self.transcriptFile.update(LiveMeetingFile.transcriptMarkdown(
                            startedAt: live.startedAt, updatedAt: Date(), transcript: transcript))
                        // Only after a successful write: a failed one retries next tick.
                        live.writtenTranscript = transcript
                    } catch {
                        self.logLiveFileError(error, live: live)
                    }
                }
                if exchanges != live.writtenExchanges {
                    do {
                        try self.assistantFile.update(LiveMeetingFile.assistantMarkdown(exchanges: exchanges))
                        live.writtenExchanges = exchanges
                    } catch {
                        self.logLiveFileError(error, live: live)
                    }
                }
                try? await Task.sleep(nanoseconds: Self.liveFileInterval)
            }
        })
    }

    /// Once per meeting: a failing write retries every 2 s.
    private func logLiveFileError(_ error: Error, live: Live) {
        guard !live.liveFileErrorLogged else { return }
        live.liveFileErrorLogged = true
        Self.liveFileLog.error("Could not write the live meeting files: \(error.localizedDescription, privacy: .public)")
    }

    private func removeLiveFile() {
        for file in [transcriptFile, assistantFile] {
            do {
                try file.remove()
            } catch {
                Self.liveFileLog.error("Could not remove a live meeting file: \(error.localizedDescription, privacy: .public)")
            }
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
        live.llmStarted = true
        let system = AssistantPrompts.system(analysisLanguage: preferences.analysisLanguage,
                                             vocabulary: preferences.assistantVocabularyTerms,
                                             access: live.access,
                                             whiteboardWorkspace: preferences.defaultWorkspaceID)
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
            case let .showMessage(message):
                model.answers.append(.init(time: Date(), action: label, text: message, isNote: true))
            case let .waitThenSend(seconds):
                live.waitTask?.cancel()
                let task = Task { [weak self, weak live] in
                    try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                    guard !Task.isCancelled, let self, let live, self.live === live else { return }
                    self.dispatch(.waitElapsed, label: label)
                }
                live.waitTask = task
            case let .send(action):
                live.waitTask?.cancel()
                sent = true
                send(action, label: label, live: live)
            }
        }
        if !isWaiting(live) { live.waitTask?.cancel() }
        // A wake that found nothing to send is back to idle.
        applyPendingAccessIfIdle(live)
        refresh()
        return sent
    }

    private func send(_ action: AssistantAction, label: String, live: Live) {
        let cursor = live.session.transcriptCursor
        var request = AssistantPrompts.request(action, newTranscript: live.session.takeNewTranscript())
        // After a restart (access change, stalled turn), claude starts with
        // nothing but the transcript: give it back what it already answered.
        let carriedReplay = live.replayExchanges
        if carriedReplay {
            live.replayExchanges = false
            if let earlier = AssistantPrompts.earlierExchanges(exchanges.snapshot()) {
                request = earlier + "\n\n" + request
            }
        }
        let spoken = action.exchangeRecord.spoken
        let entry = AssistantViewModel.Answer(time: Date(), action: label, text: "", isNote: false, spoken: spoken)
        model.answers.append(entry)
        exchanges.begin(id: entry.id, time: entry.time, action: label, spoken: spoken)
        var isPanic = false
        if case .panic = action { isPanic = true }
        let answer = AnswerInFlight(entry: entry.id, transcriptCursor: cursor, carriedReplay: carriedReplay,
                                    isPanic: isPanic)
        live.answer = answer
        let stream = LLMIdleTimeout.guarding(live.llm.send(request), idle: Self.answerIdleTimeout)
        // Inherits the main actor: the stream yields on a background thread,
        // and each `await` resumes here on the main thread.
        let task = Task { [weak self, weak live] in
            do {
                for try await chunk in stream {
                    guard let self, let live, self.live === live else { return }
                    // Keep-alives while a tool request waits for the user.
                    if chunk.isEmpty { continue }
                    if answer.toolActivity != nil {
                        answer.toolActivity = nil
                        self.refresh()
                    }
                    self.model.appendText(chunk, to: entry.id)
                    self.exchanges.setAnswer(self.model.text(of: entry.id), for: entry.id)
                }
                guard let self, let live, self.live === live else { return }
                // Stop on the API backend cancels this task, which ends the
                // stream quietly.
                if answer.stopRequested && Task.isCancelled {
                    self.answerStopped(live, answer: answer)
                    return
                }
                if self.model.text(of: entry.id).isEmpty {
                    self.model.appendText("(no answer)", to: entry.id)
                }
                self.exchanges.setAnswer(self.model.text(of: entry.id), for: entry.id)
                self.exchanges.finish(id: entry.id, failed: false)
                _ = live.session.handle(.answerFinished)
                self.answerEnded(live, answer: answer)
            } catch {
                guard let self, let live, self.live === live else { return }
                if LLMError.endsAssistant(error) {
                    // The window keeps the partial answer; the note says why it ends there.
                    let partial = self.model.text(of: entry.id)
                    let note = "(failed: \(Self.describe(error)))"
                    self.exchanges.setAnswer(partial.isEmpty ? note : partial + "\n" + note, for: entry.id)
                    self.exchanges.finish(id: entry.id, failed: true)
                    self.fail(live, detail: Self.describe(error))
                } else if (error as? LLMError) == .interrupted
                            || (answer.stopRequested && error is CancellationError) {
                    self.answerStopped(live, answer: answer)
                } else {
                    self.answerFailed(live, answer: answer, error: error)
                }
            }
        }
        answer.task = task
        live.tasks.append(task)
    }

    /// The user's Stop: the answer keeps what was written, marked stopped.
    /// Not a failure, neither in the window nor in the private note.
    private func answerStopped(_ live: Live, answer: AnswerInFlight) {
        let entry = answer.entry
        model.appendText(model.text(of: entry).isEmpty ? "(stopped)" : "\n(stopped)", to: entry)
        exchanges.setAnswer(model.text(of: entry), for: entry)
        exchanges.finish(id: entry, failed: false)
        // A cancelled API request leaves no trace in its conversation: the
        // transcript it carried goes again with the next one. Claude on this
        // Mac did read it.
        if !live.usesLocalClaude {
            live.session.rewindTranscript(to: answer.transcriptCursor)
        }
        _ = live.session.handle(.answerFinished)
        answerEnded(live, answer: answer)
    }

    /// One answer failed (overloaded API, error result, stalled turn): say so
    /// in that answer and give the buttons back. Only a missing or dead
    /// backend ends the assistant (`LLMError.endsAssistant`).
    private func answerFailed(_ live: Live, answer: AnswerInFlight, error: Error) {
        let entry = answer.entry
        let note = "(failed: \(Self.describe(error)))"
        model.appendText(model.text(of: entry).isEmpty ? note : "\n" + note, to: entry)
        exchanges.setAnswer(model.text(of: entry), for: entry)
        exchanges.finish(id: entry, failed: true)
        // The transcript this request carried may never have reached the
        // model: send it again with the next one, with the earlier exchanges
        // if it carried them.
        live.session.rewindTranscript(to: answer.transcriptCursor)
        if answer.carriedReplay { live.replayExchanges = true }
        _ = live.session.handle(.answerFinished)
        if (error as? LLMError) == .timedOut, live.llm is ClaudeCodeSession {
            restartClaude(live)
        }
        answerEnded(live, answer: answer)
    }

    /// Every way an answer ends but the assistant's failure: the approval
    /// bar, Stop and the tool line go, and a toggle that waited applies.
    private func answerEnded(_ live: Live, answer: AnswerInFlight) {
        if live.answer === answer { live.answer = nil }
        applyPendingAccessIfIdle(live)
        refresh()
    }

    /// A stalled claude turn never sends its `result`, and the session
    /// refuses every later request until it does: end that process and start
    /// a fresh one. It remembers nothing, so the next request carries the
    /// whole transcript again, and the earlier exchanges. Buttons wait for it
    /// ("Starting Claude…"). Also how an access change takes effect (`applyAccess`).
    private func restartClaude(_ live: Live) {
        live.llm.stop()
        live.llmReady = false
        let session = ClaudeCodeSession(access: live.access,
                                        mcpConfig: live.access.whiteboard ? WhiteboardMCP.defaultConfigURL : nil)
        wireTools(session, live: live)
        live.llm = session
        live.session.rewindTranscript(to: 0)
        // A flag, not a queue: set twice, it is still sent once.
        live.replayExchanges = true
        // Before the first start (speech model still loading), `launch`
        // starts whichever client is there then.
        if live.llmStarted { startLLM(live) }
    }

    // MARK: - Access, approval, Stop

    private func toggleCode() {
        guard let live, model.canUseCode else { return }
        var next = live.pendingAccess ?? live.access
        if next.codeFolder != nil {
            next.codeFolder = nil
        } else {
            guard let folder = preferences.codeFolder else { return }
            next.codeFolder = folder
        }
        requestAccess(next, live: live)
    }

    private func toggleWhiteboard() {
        guard let live, model.canUseWhiteboard else { return }
        var next = live.pendingAccess ?? live.access
        next.whiteboard.toggle()
        requestAccess(next, live: live)
    }

    /// For this meeting only, and without restarting Claude: the detector
    /// keeps listening, its hits are just not acted on.
    private func toggleWakeWord() {
        guard let live, live.wakeWord.isEnabled else { return }
        live.wakeWordOn.toggle()
        refreshAccess()
    }

    /// Applies at once when nothing is under way, else when it ends: a
    /// restart mid-answer would lose it, and one during a wake wait would
    /// send the request to a claude still starting.
    private func requestAccess(_ next: ClaudeAccess, live: Live) {
        live.pendingAccess = next == live.access ? nil : next
        model.access = next
        applyPendingAccessIfIdle(live)
        refresh()
    }

    private func applyPendingAccessIfIdle(_ live: Live) {
        guard self.live === live, live.answer == nil, live.session.state == .idle,
              let next = live.pendingAccess else { return }
        live.pendingAccess = nil
        guard next != live.access else { return }
        applyAccess(next, live: live)
    }

    /// Relaunches claude with `next`; it gets the whole transcript and the
    /// earlier exchanges with its first request.
    private func applyAccess(_ next: ClaudeAccess, live: Live) {
        var next = next
        if next.whiteboard {
            do {
                guard let entry = live.whiteboardEntry else { throw CocoaError(.fileReadNoSuchFile) }
                try WhiteboardMCP.writeConfig(entry, to: WhiteboardMCP.defaultConfigURL)
            } catch {
                // Never `whiteboard` without its config: claude would ask
                // for permissions with no server to use them on.
                next.whiteboard = false
                model.answers.append(.init(time: Date(), action: "Whiteboard",
                                           text: "Whiteboard could not be turned on: \(error.localizedDescription)",
                                           isNote: true, isRequested: false))
            }
        }
        if !next.whiteboard { removeMCPConfig() }
        model.access = next
        guard next != live.access else { return }
        live.access = next
        restartClaude(live)
    }

    /// Reads ~/.claude.json off the main thread (it can be large).
    private func lookUpWhiteboard(_ live: Live) {
        live.tasks.append(Task { [weak self, weak live] in
            let entry = await Task.detached { WhiteboardMCP.entry() }.value
            guard let self, let live, self.live === live else { return }
            live.whiteboardEntry = entry
            live.whiteboardChecked = true
            self.refreshAccess()
        })
    }

    private func wireTools(_ session: ClaudeCodeSession, live: Live) {
        // Reader thread: hop to the main thread, as every other callback.
        session.onToolRequest = { [weak self, weak live, weak session] request in
            DispatchQueue.main.async {
                guard let session else { return }
                guard let self, let live else { session.respond(to: request.id, allow: false); return }
                self.toolRequested(request, session: session, live: live)
            }
        }
        session.onToolUse = { [weak self, weak live, weak session] name in
            DispatchQueue.main.async {
                guard let self, let live, let session, self.live === live, live.llm === session,
                      let answer = live.answer, !answer.stopRequested else { return }
                answer.toolActivity = ToolDescription.activity(toolName: name)
                self.refresh()
            }
        }
    }

    private func toolRequested(_ request: ToolRequest, session: ClaudeCodeSession, live: Live) {
        guard self.live === live, live.llm === session, let answer = live.answer, !answer.stopRequested else {
            session.respond(to: request.id, allow: false)
            return
        }
        // Outside the code folder, or during a Panic: denied without asking,
        // and the answer's approval is not spent on it.
        if answer.isPanic {
            session.respond(to: request.id, allow: false, message: "Panic uses no tools: answer without them.")
            return
        }
        if live.access.refusesOutright(toolName: request.toolName, input: request.input) {
            session.respond(to: request.id, allow: false, message: live.access.outsideFolderMessage)
            return
        }
        // Turning an access on is the consent for reading: no bar for code
        // reads, Whiteboard reads or the web (always open to local Claude).
        // Whiteboard writes still ask.
        if live.access.isAllowedWithoutAsking(toolName: request.toolName) {
            session.respond(to: request.id, allow: true)
            return
        }
        if answer.approved {
            session.respond(to: request.id, allow: true)
            return
        }
        answer.queue.append(request)
        refresh()
    }

    /// Holds for the rest of this answer, so requests already queued go too.
    private func approve() {
        guard let live, let answer = live.answer, !answer.queue.isEmpty,
              let session = live.llm as? ClaudeCodeSession else { return }
        answer.approved = true
        for request in answer.queue { session.respond(to: request.id, allow: true) }
        answer.queue.removeAll()
        refresh()
    }

    /// Refuses the tool shown; Claude answers without it.
    private func deny() {
        guard let live, let answer = live.answer, !answer.queue.isEmpty,
              let session = live.llm as? ClaudeCodeSession else { return }
        let request = answer.queue.removeFirst()
        session.respond(to: request.id, allow: false)
        refresh()
    }

    /// Claude on this Mac is interrupted (a pending tool request is denied
    /// on the way) and the turn ends with `LLMError.interrupted`; an API
    /// request is cancelled.
    private func stopAnswer() {
        guard let live, let answer = live.answer, !answer.stopRequested else { return }
        answer.stopRequested = true
        answer.queue.removeAll()
        answer.toolActivity = nil
        if let session = live.llm as? ClaudeCodeSession {
            session.interrupt()
        } else {
            answer.task?.cancel()
        }
        refresh()
    }

    private func removeMCPConfig() {
        let url = WhiteboardMCP.defaultConfigURL
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            Self.log.error("Could not remove the MCP config: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - State

    private func refresh() {
        guard let live else {
            model.canRequest = false
            model.canWake = false
            model.isBusy = false
            clearAnswerControls()
            return
        }
        let answer = live.answer
        model.canStop = answer.map { !$0.stopRequested } ?? false
        let shown = answer?.queue.first
        model.pendingApproval = shown.map {
            ToolDescription.approval(toolName: $0.toolName, input: $0.input, codeFolder: live.access.codeFolder)
        }
        model.pendingApprovalFull = shown.map {
            ToolDescription.approval(toolName: $0.toolName, input: $0.input, codeFolder: live.access.codeFolder,
                                     truncated: false)
        }
        model.toolActivity = answer?.toolActivity
        refreshAccess()
        let ready = live.transcriberRunning && live.llmReady
        model.canRequest = ready && live.session.canRequest
        model.canWake = ready && live.session.canWake
        model.isBusy = !ready || live.updatingWorker || live.session.state == .answering || isWaiting(live)
        if live.updatingWorker {
            model.status = "Updating the speech worker…"
        } else if !live.transcriberRunning {
            model.status = "Loading the speech model…"
        } else if !live.llmReady {
            model.status = "Starting Claude…"
        } else if answer?.stopRequested == true {
            model.status = "Stopping…"
        } else if model.pendingApproval != nil {
            model.status = "Waiting for your approval"
        } else if let activity = model.toolActivity {
            model.status = activity
        } else if case .wakeArmed = live.session.state {
            model.status = "Heard the wake word — waiting for the end of the sentence"
        } else if live.session.state == .answering || isWaiting(live) {
            model.status = "Asking Claude…"
        } else {
            model.status = "Listening"
        }
        model.statusIsError = false
        model.detail = nil
    }

    /// The toggles: what can be turned on (or off), and why not.
    private func refreshAccess() {
        model.canUseWakeWord = live?.wakeWord.isEnabled ?? false
        model.wakeWordOn = model.canUseWakeWord && (live?.wakeWordOn ?? false)
        // The detector is built once per recording, from Preferences.
        model.wakeWordUnavailableReason = live == nil ? "The assistant is not running"
            : model.canUseWakeWord ? nil
            : preferences.wakeWordVariants.isEmpty ? "Set a wake word in Preferences"
            : "The new wake word takes effect at the next recording"
        if let live { model.access = live.pendingAccess ?? live.access }
        guard let live else {
            model.canUseCode = false
            model.canUseWhiteboard = false
            model.codeFolderName = nil
            model.accessUnavailableReason = nil
            model.codeUnavailableReason = nil
            model.whiteboardUnavailableReason = nil
            return
        }
        let chosen = live.pendingAccess ?? live.access
        let folder = preferences.codeFolder
        var isDirectory: ObjCBool = false
        let folderExists = folder.map { FileManager.default.fileExists(atPath: $0.path, isDirectory: &isDirectory) } ?? false
        model.codeFolderName = (chosen.codeFolder ?? folder)?.lastPathComponent
        guard live.usesLocalClaude else {
            model.canUseCode = false
            model.canUseWhiteboard = false
            model.accessUnavailableReason = "Needs Claude on this Mac"
            model.codeUnavailableReason = model.accessUnavailableReason
            model.whiteboardUnavailableReason = model.accessUnavailableReason
            return
        }
        // What is on can always be turned off.
        let codeReason: String? = chosen.codeFolder != nil ? nil
            : folder == nil ? "Choose a code folder in Preferences"
            : !(folderExists && isDirectory.boolValue) ? "The code folder chosen in Preferences no longer exists"
            : nil
        let whiteboardReason: String? = chosen.whiteboard ? nil
            : !live.whiteboardChecked ? "Looking for the Whiteboard MCP in Claude Code…"
            : live.whiteboardEntry == nil ? "No Whiteboard MCP in Claude Code"
            : nil
        model.canUseCode = codeReason == nil
        model.canUseWhiteboard = whiteboardReason == nil
        model.codeUnavailableReason = codeReason
        model.whiteboardUnavailableReason = whiteboardReason
        let reasons = [codeReason.map { "Code: \($0)" }, whiteboardReason.map { "Whiteboard: \($0)" }].compactMap { $0 }
        model.accessUnavailableReason = reasons.isEmpty ? nil : reasons.joined(separator: "\n")
    }

    /// Nothing to stop, approve or watch: no answer is under way.
    private func clearAnswerControls() {
        model.canStop = false
        model.pendingApproval = nil
        model.pendingApprovalFull = nil
        model.toolActivity = nil
    }

    private func isWaiting(_ live: Live) -> Bool {
        switch live.session.state {
        case .waitingForWake, .wakeArmed: return true
        default: return false
        }
    }

    private func showUnavailable(_ reason: String?) {
        model.status = Self.unavailableMessage
        model.detail = reason
        model.statusIsError = true
        model.isBusy = false
        model.canRequest = false
        model.canWake = false
        clearAnswerControls()
        refreshAccess()
    }

    /// The worker or the LLM failed: stop the assistant, keep its answers on
    /// screen, leave the capture alone.
    private func fail(_ failed: Live, detail: String) {
        guard live === failed else { return }
        _ = failed.session.handle(.recordingStopped)
        tearDown(failed)
        live = nil
        removeLiveFile()
        // After `tearDown` stopped claude, which may have read it.
        removeMCPConfig()
        clearAnswerControls()
        refreshAccess()
        model.status = Self.stoppedMessage
        model.detail = detail
        model.statusIsError = true
        model.isBusy = false
        model.canRequest = false
        model.canWake = false
    }

    /// Hard stops: the tail of the transcript and of an answer are thrown
    /// away anyway, and the worker holds ~6 GB until it exits.
    private func tearDown(_ live: Live) {
        live.tasks.forEach { $0.cancel() }
        live.tasks.removeAll()
        live.waitTask?.cancel()
        live.waitTask = nil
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
