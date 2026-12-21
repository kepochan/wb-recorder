import Foundation

/// What the assistant window's buttons do, as a pure state machine: the app
/// feeds it taps and replies, and carries out the effects it returns (sending,
/// waiting). Nothing here touches a process, a
/// clock or the screen, so it can be tested without any of them.
///
/// One request at a time: the LLM backends reject a second `send` while one
/// is streaming, and two answers interleaving in the window would be
/// unreadable. A tap while busy is ignored; the app greys the buttons.
public final class AssistantSession {
    public enum Event: Equatable {
        /// `at` is seconds since the capture started, the transcript's clock.
        case wakeTapped(at: TimeInterval)
        /// The wake word was heard.
        case wakeWordHeard
        case panicTapped
        case analyzeTapped
        case helpTapped
        case checkTapped
        /// The user typed a request and sent it.
        case typedPromptSubmitted(String)
        /// The `waitThenSend` delay is over.
        case waitElapsed
        /// The answer stream ended, successfully or not.
        case answerFinished
        case recordingStopped
    }

    public enum Effect: Equatable {
        case send(AssistantAction)
        /// Come back with `waitElapsed` after this long.
        case waitThenSend(seconds: TimeInterval)
        /// Shown in the window; nothing is sent.
        case showMessage(String)
    }

    public enum State: Equatable {
        case idle
        /// The bell was tapped at `tappedAt`; waiting for the transcription to
        /// catch up, `waited` seconds so far.
        case waitingForWake(tappedAt: TimeInterval, waited: TimeInterval)
        /// The wake word was heard; waiting for the speaker to finish.
        case wakeArmed(armedAt: TimeInterval, lastWord: TimeInterval, quietSince: TimeInterval)
        case answering
        case stopped
    }

    /// How often the wake waits re-check the transcript.
    public static let wakeTick: TimeInterval = 0.25
    /// After the bell, the longest wait for the transcription to catch up.
    /// `MeetingTranscript` emits words about 1.2 s (its `delay`) after they are
    /// spoken, so a shorter cap would always drop the last words before the click.
    public static let wakeMaxWait: TimeInterval = 1.5
    /// After the wake word, silence that means the sentence is over.
    public static let wakeWordQuiet: TimeInterval = 1.5
    /// After the wake word, the longest wait even if people keep talking.
    public static let wakeWordMaxWait: TimeInterval = 15
    /// After an answer, the wake word is ignored this long.
    public static let wakeWordCooldown: TimeInterval = 10
    public static let nothingToAnalyze = "Nothing to analyze yet"
    public static let nothingToWorkWith = "Nothing to work with yet"
    /// What Analyze looks back over, around the others' last passage or on its own.
    public static let analyzeWindow: TimeInterval = 180

    public private(set) var state: State = .idle

    private let transcript: MeetingTranscript
    private let now: () -> TimeInterval
    /// UTF-16 offset into `transcript.rendered()` of what has been sent.
    private var cursor = 0
    /// When the last answer ended, for the wake word's cooldown.
    private var lastAnswerEnd: TimeInterval = -.infinity

    /// `now`: seconds since the capture started, same clock as the taps.
    public init(transcript: MeetingTranscript, now: @escaping () -> TimeInterval) {
        self.transcript = transcript
        self.now = now
    }

    /// Panic, Analyze and a typed prompt: only with nothing open or in flight.
    public var canRequest: Bool { state == .idle }

    /// The bell: with nothing in flight, or to send an armed wake word now.
    public var canWake: Bool {
        switch state {
        case .idle, .wakeArmed: return true
        case .waitingForWake, .answering, .stopped: return false
        }
    }

    private func sendWake() -> [Effect] {
        let end = now()
        let recent = transcript.text(from: max(0, end - Self.analyzeWindow), to: end)
        guard !recent.isEmpty else {
            state = .idle
            return [.showMessage(Self.nothingToWorkWith)]
        }
        state = .answering
        return [.send(.wake(recentExchange: recent))]
    }

    public func handle(_ event: Event) -> [Effect] {
        switch (state, event) {
        case (.stopped, _):
            return []

        case (_, .recordingStopped):
            // A wait already scheduled comes back to `.stopped` and sends nothing.
            state = .stopped
            return []

        case let (.idle, .wakeTapped(at)):
            state = .waitingForWake(tappedAt: at, waited: 0)
            return [.waitThenSend(seconds: Self.wakeTick)]

        case (.wakeArmed, .wakeTapped):
            return sendWake()

        case let (.waitingForWake(tappedAt, waited), .waitElapsed):
            let waited = waited + Self.wakeTick
            if transcript.lastWordTime >= tappedAt || waited >= Self.wakeMaxWait - 0.001 {
                return sendWake()
            }
            state = .waitingForWake(tappedAt: tappedAt, waited: waited)
            return [.waitThenSend(seconds: Self.wakeTick)]

        case (.idle, .wakeWordHeard):
            guard now() - lastAnswerEnd >= Self.wakeWordCooldown else { return [] }
            state = .wakeArmed(armedAt: now(), lastWord: transcript.lastWordTime, quietSince: now())
            return [.waitThenSend(seconds: Self.wakeTick)]

        case let (.wakeArmed(armedAt, lastWord, quietSince), .waitElapsed):
            var lastWord = lastWord, quietSince = quietSince
            let latest = transcript.lastWordTime
            if latest != lastWord {
                lastWord = latest
                quietSince = now()
            }
            if now() - quietSince >= Self.wakeWordQuiet || now() - armedAt >= Self.wakeWordMaxWait {
                return sendWake()
            }
            state = .wakeArmed(armedAt: armedAt, lastWord: lastWord, quietSince: quietSince)
            return [.waitThenSend(seconds: Self.wakeTick)]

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
            lastAnswerEnd = now()
            return []

        default:
            // A tap while waiting or answering; or a stray elapsed/finished event.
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
