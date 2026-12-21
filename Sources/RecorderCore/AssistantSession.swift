import Foundation

/// What the assistant window's buttons do, as a pure state machine: the app
/// feeds it taps and replies, and carries out the effects it returns (sending,
/// waiting, toggling the Prompt button). Nothing here touches a process, a
/// clock or the screen, so it can be tested without any of them.
///
/// One request at a time: the LLM backends reject a second `send` while one
/// is streaming, and two answers interleaving in the window would be
/// unreadable. A tap while busy is ignored; the app greys the buttons.
public final class AssistantSession {
    public enum Event: Equatable {
        /// `at` is seconds since the capture started, the transcript's clock.
        case promptTapped(at: TimeInterval)
        case panicTapped
        case analyzeTapped
        case helpTapped
        case checkTapped
        /// The user typed a request and sent it.
        case typedPromptSubmitted(String)
        /// The `waitThenSend` delay is over.
        case promptWaitElapsed
        /// The answer stream ended, successfully or not.
        case answerFinished
        case recordingStopped
    }

    public enum Effect: Equatable {
        case send(AssistantAction)
        /// Come back with `promptWaitElapsed` after this long.
        case waitThenSend(seconds: TimeInterval)
        case setPromptRecording(Bool)
        /// Shown in the window; nothing is sent.
        case showMessage(String)
    }

    public enum State: Equatable {
        case idle
        case promptOpen(since: TimeInterval)
        case waitingForPrompt(from: TimeInterval, to: TimeInterval)
        case answering
        case stopped
    }

    /// The model emits words about 1.2 s after they are spoken; reading the
    /// span a little later than that catches the last words before the tap.
    public static let promptWait: TimeInterval = 1.5
    /// When the span is still empty after `promptWait`, the transcription is
    /// running behind: look again this often, up to `promptMaxWait` in all,
    /// before saying nothing was heard.
    public static let promptRetry: TimeInterval = 0.5
    public static let promptMaxWait: TimeInterval = 6
    public static let nothingToAnalyze = "Nothing to analyze yet"
    public static let nothingToWorkWith = "Nothing to work with yet"
    /// What Analyze looks back over, around the others' last passage or on its own.
    public static let analyzeWindow: TimeInterval = 180
    public static let nothingHeard = "Nothing was heard between the two taps"

    public private(set) var state: State = .idle

    private let transcript: MeetingTranscript
    private let now: () -> TimeInterval
    /// UTF-16 offset into `transcript.rendered()` of what has been sent.
    private var cursor = 0
    /// How long the current prompt has been waited for since the second tap.
    private var promptWaited: TimeInterval = 0

    /// `now`: seconds since the capture started, same clock as the taps.
    public init(transcript: MeetingTranscript, now: @escaping () -> TimeInterval) {
        self.transcript = transcript
        self.now = now
    }

    /// Panic, Analyze and a typed prompt: only with nothing open or in flight.
    public var canRequest: Bool { state == .idle }

    /// Prompt: to open one, or to close the one that is open.
    public var canTapPrompt: Bool {
        switch state {
        case .idle, .promptOpen: return true
        case .waitingForPrompt, .answering, .stopped: return false
        }
    }

    public func handle(_ event: Event) -> [Effect] {
        switch (state, event) {
        case (.stopped, _):
            return []

        case (_, .recordingStopped):
            let wasOpen: Bool
            if case .promptOpen = state { wasOpen = true } else { wasOpen = false }
            // A wait already scheduled comes back to `.stopped` and sends nothing.
            state = .stopped
            return wasOpen ? [.setPromptRecording(false)] : []

        case let (.idle, .promptTapped(at)):
            state = .promptOpen(since: at)
            return [.setPromptRecording(true)]

        case let (.promptOpen(since), .promptTapped(at)):
            state = .waitingForPrompt(from: since, to: at)
            promptWaited = Self.promptWait
            return [.setPromptRecording(false), .waitThenSend(seconds: Self.promptWait)]

        case let (.waitingForPrompt(from, to), .promptWaitElapsed):
            let spoken = transcript.text(from: from, to: to)
            guard !spoken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                if promptWaited + Self.promptRetry <= Self.promptMaxWait + 0.001 {
                    promptWaited += Self.promptRetry
                    return [.waitThenSend(seconds: Self.promptRetry)]
                }
                state = .idle
                return [.showMessage(Self.nothingHeard)]
            }
            state = .answering
            return [.send(.prompt(spoken: spoken))]

        case (.idle, .panicTapped):
            state = .answering
            return [.send(.panic(lastMinute: transcript.lastMinute(now: now())))]

        case let (.idle, .typedPromptSubmitted(text)):
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return [] }
            state = .answering
            return [.send(.typed(text: trimmed))]

        case (.idle, .analyzeTapped):
            let end = now()
            let recent = transcript.text(from: max(0, end - Self.analyzeWindow), to: end)
            let passage = transcript.lastThemPassage()
            guard passage != nil || !recent.isEmpty else {
                return [.showMessage(Self.nothingToAnalyze)]
            }
            state = .answering
            return [.send(.analyze(theirPassage: passage, recentExchange: recent))]

        case (.idle, .helpTapped):
            let end = now()
            let recent = transcript.text(from: max(0, end - Self.analyzeWindow), to: end)
            guard !recent.isEmpty else { return [.showMessage(Self.nothingToWorkWith)] }
            state = .answering
            return [.send(.help(recentExchange: recent))]

        case (.idle, .checkTapped):
            // The whole meeting already travels with the session's transcript.
            guard !transcript.rendered().isEmpty else { return [.showMessage(Self.nothingToWorkWith)] }
            state = .answering
            return [.send(.check)]

        case (.answering, .answerFinished):
            state = .idle
            return []

        default:
            // A tap while a prompt is open (other than Prompt), waiting or
            // answering; or a stray elapsed/finished event.
            return []
        }
    }

    /// The transcript added since the previous request, to send with the next
    /// one: the LLM session keeps the earlier part.
    public func takeNewTranscript() -> String {
        let (text, next) = transcript.renderedSince(cursor)
        cursor = next
        return text
    }

    /// Where the next `takeNewTranscript()` starts, to rewind to if the
    /// request carrying it fails.
    public var transcriptCursor: Int { cursor }

    /// The LLM never kept what was sent since `cursor` (a failed answer), or
    /// nothing at all (0, a fresh session): send it again with the next request.
    public func rewindTranscript(to cursor: Int) {
        self.cursor = min(max(0, cursor), self.cursor)
    }
}
