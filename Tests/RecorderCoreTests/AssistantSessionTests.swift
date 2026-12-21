import Foundation
import Testing
@testable import RecorderCore

@Suite struct AssistantSessionTests {
    /// No delay and a fixed speaker, so the audio times below are the times the
    /// words were spoken.
    private func transcript(_ speaker: Speaker? = .me) -> MeetingTranscript {
        MeetingTranscript(delay: 0) { _, _ in speaker }
    }

    @Test func promptNeedsTwoTapsAndWaitsOnePointFiveSeconds() {
        let words = transcript()
        let session = AssistantSession(transcript: words, now: { 0 })

        #expect(session.handle(.promptTapped(at: 10)) == [.setPromptRecording(true)])
        #expect(session.state == .promptOpen(since: 10))

        words.append(TranscriptDelta(audioTime: 9, text: "before"))
        words.append(TranscriptDelta(audioTime: 11, text: " what"))
        words.append(TranscriptDelta(audioTime: 12, text: " now"))
        #expect(session.handle(.promptTapped(at: 13)) == [.setPromptRecording(false), .waitThenSend(seconds: 1.5)])
        #expect(!session.canRequest)

        // Words spoken before the second tap but emitted during the wait count.
        words.append(TranscriptDelta(audioTime: 12.8, text: " please"))
        words.append(TranscriptDelta(audioTime: 14, text: " later"))
        #expect(session.handle(.promptWaitElapsed) == [.send(.prompt(spoken: "[moi] what now please"))])
        #expect(session.state == .answering)

        #expect(session.handle(.answerFinished) == [])
        #expect(session.state == .idle)
        #expect(session.canRequest)
    }

    @Test func typedPromptSendsWhenIdle() {
        let session = AssistantSession(transcript: transcript(), now: { 0 })
        #expect(session.handle(.typedPromptSubmitted("  what now?\n")) == [.send(.typed(text: "what now?"))])
        #expect(session.state == .answering)
    }

    @Test func blankTypedPromptDoesNothing() {
        let session = AssistantSession(transcript: transcript(), now: { 0 })
        #expect(session.handle(.typedPromptSubmitted(" \n\t")) == [])
        #expect(session.state == .idle)
    }

    @Test func typedPromptIsIgnoredWhileAnswering() {
        let session = AssistantSession(transcript: transcript(), now: { 0 })
        _ = session.handle(.typedPromptSubmitted("one"))
        #expect(session.handle(.typedPromptSubmitted("two")) == [])
        #expect(session.state == .answering)
        _ = session.handle(.answerFinished)
        _ = session.handle(.promptTapped(at: 1))
        #expect(session.handle(.typedPromptSubmitted("three")) == [])
        #expect(session.state == .promptOpen(since: 1))
    }

    @Test func stoppingWithAnOpenPromptSendsNothing() {
        let words = transcript()
        let session = AssistantSession(transcript: words, now: { 0 })
        _ = session.handle(.promptTapped(at: 1))
        words.append(TranscriptDelta(audioTime: 2, text: "hello"))

        #expect(session.handle(.recordingStopped) == [.setPromptRecording(false)])
        #expect(session.state == .stopped)
        // Nothing afterwards can send, not even a wait that was already scheduled.
        #expect(session.handle(.promptTapped(at: 3)) == [])
        #expect(session.handle(.promptWaitElapsed) == [])
        #expect(session.handle(.panicTapped) == [])
    }

    @Test func stoppingDuringThePromptWaitSendsNothing() {
        let session = AssistantSession(transcript: transcript(), now: { 0 })
        _ = session.handle(.promptTapped(at: 1))
        _ = session.handle(.promptTapped(at: 2))
        #expect(session.handle(.recordingStopped) == [])
        #expect(session.handle(.promptWaitElapsed) == [])
    }

    @Test func aTapWhileAnsweringIsIgnored() {
        let words = transcript(.them)
        words.append(TranscriptDelta(audioTime: 5, text: "We could open an office in Tokyo."))
        let session = AssistantSession(transcript: words, now: { 30 })

        #expect(session.handle(.panicTapped) == [.send(.panic(lastMinute: "[eux] We could open an office in Tokyo."))])
        #expect(!session.canRequest)
        #expect(!session.canTapPrompt)
        #expect(session.handle(.panicTapped) == [])
        #expect(session.handle(.analyzeTapped) == [])
        #expect(session.handle(.promptTapped(at: 31)) == [])
        #expect(session.state == .answering)

        _ = session.handle(.answerFinished)
        #expect(session.handle(.analyzeTapped) == [.send(.analyze(
            theirPassage: "We could open an office in Tokyo.",
            recentExchange: "[eux] We could open an office in Tokyo."))])
    }

    /// Alone, or in a room where the Mac stays silent, nothing is ever tagged
    /// "eux": Analyze then works on the recent exchange instead of refusing.
    @Test func analyzeWithoutAnyThemPassageAnalyzesTheRecentExchange() {
        let words = transcript(.me)
        words.append(TranscriptDelta(audioTime: 5, text: "Too old to count."))
        words.append(TranscriptDelta(audioTime: 300, text: "Only me so far."))
        let session = AssistantSession(transcript: words, now: { 310 })

        #expect(session.handle(.analyzeTapped) == [.send(.analyze(theirPassage: nil, recentExchange: "[moi] Only me so far."))])
        #expect(session.state == .answering)
    }

    @Test func analyzeWithNothingTranscribedSaysSo() {
        let session = AssistantSession(transcript: transcript(), now: { 10 })

        #expect(session.handle(.analyzeTapped) == [.showMessage("Nothing to analyze yet")])
        #expect(session.state == .idle)
    }

    @Test func aPromptWithNothingHeardSendsNothing() {
        let session = AssistantSession(transcript: transcript(), now: { 0 })
        _ = session.handle(.promptTapped(at: 1))
        _ = session.handle(.promptTapped(at: 2))
        // It keeps looking for 6 s in all (1.5 s, then every 0.5 s) before giving up.
        for _ in 0..<9 {
            #expect(session.handle(.promptWaitElapsed) == [.waitThenSend(seconds: 0.5)])
            #expect(session.state == .waitingForPrompt(from: 1, to: 2))
        }
        #expect(session.handle(.promptWaitElapsed) == [.showMessage("Nothing was heard between the two taps")])
        #expect(session.state == .idle)
    }

    @Test func wordsThatArriveLateStillMakeThePrompt() {
        let words = transcript()
        let session = AssistantSession(transcript: words, now: { 0 })
        _ = session.handle(.promptTapped(at: 10))
        _ = session.handle(.promptTapped(at: 13))
        // The transcription runs behind: nothing yet when the first wait ends.
        #expect(session.handle(.promptWaitElapsed) == [.waitThenSend(seconds: 0.5)])
        words.append(TranscriptDelta(audioTime: 11, text: "what now"))
        #expect(session.handle(.promptWaitElapsed) == [.send(.prompt(spoken: "[moi] what now"))])
        #expect(session.state == .answering)
    }

    @Test func aNewPromptAfterAnEmptyOneWaitsAgainFromTheStart() {
        let words = transcript()
        let session = AssistantSession(transcript: words, now: { 0 })
        _ = session.handle(.promptTapped(at: 1))
        _ = session.handle(.promptTapped(at: 2))
        for _ in 0..<10 { _ = session.handle(.promptWaitElapsed) }
        #expect(session.state == .idle)
        _ = session.handle(.promptTapped(at: 20))
        _ = session.handle(.promptTapped(at: 21))
        #expect(session.handle(.promptWaitElapsed) == [.waitThenSend(seconds: 0.5)])
    }

    @Test func eachRequestCarriesOnlyTheTranscriptSinceTheLastOne() {
        let words = transcript(.them)
        let session = AssistantSession(transcript: words, now: { 0 })
        words.append(TranscriptDelta(audioTime: 1, text: "one"))
        #expect(session.takeNewTranscript() == "[eux] one")
        #expect(session.takeNewTranscript() == "")
        words.append(TranscriptDelta(audioTime: 1.5, text: " two"))
        #expect(session.takeNewTranscript() == " two")
    }

    @Test func aFailedTurnGivesItsTranscriptBackForTheNextRequest() {
        let words = transcript(.them)
        let session = AssistantSession(transcript: words, now: { 0 })
        words.append(TranscriptDelta(audioTime: 1, text: "one"))
        _ = session.takeNewTranscript()
        let before = session.transcriptCursor
        words.append(TranscriptDelta(audioTime: 1.5, text: " two"))
        #expect(session.takeNewTranscript() == " two")
        // That answer failed: the LLM never kept " two".
        session.rewindTranscript(to: before)
        #expect(session.takeNewTranscript() == " two")
        // A fresh LLM session knows nothing: everything again.
        session.rewindTranscript(to: 0)
        #expect(session.takeNewTranscript() == "[eux] one two")
    }
}


@Suite struct HelpCheckSessionTests {
    private func transcript() -> MeetingTranscript { MeetingTranscript(delay: 0) { _, _ in .them } }

    @Test func helpSendsTheRecentExchange() {
        let words = transcript()
        words.append(TranscriptDelta(audioTime: 10, text: "your plan costs too much"))
        let session = AssistantSession(transcript: words, now: { 20 })
        #expect(session.handle(.helpTapped) == [.send(.help(recentExchange: "[eux] your plan costs too much"))])
        #expect(session.state == .answering)
    }

    @Test func checkSendsARequestOnTheWholeMeeting() {
        let words = transcript()
        words.append(TranscriptDelta(audioTime: 10, text: "we decide later"))
        let session = AssistantSession(transcript: words, now: { 20 })
        #expect(session.handle(.checkTapped) == [.send(.check)])
        #expect(session.state == .answering)
    }

    @Test func helpAndCheckWithNothingSaidSendNothing() {
        let session = AssistantSession(transcript: transcript(), now: { 20 })
        #expect(session.handle(.helpTapped) == [.showMessage("Nothing to work with yet")])
        #expect(session.handle(.checkTapped) == [.showMessage("Nothing to work with yet")])
        #expect(session.state == .idle)
    }
}
