import Foundation
import Testing
@testable import RecorderCore

@Suite struct AssistantSessionTests {
    /// No delay and a fixed speaker, so the audio times below are the times the
    /// words were spoken.
    private func transcript(_ speaker: Speaker? = .me) -> MeetingTranscript {
        MeetingTranscript(delay: 0) { _, _ in speaker }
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
        _ = session.handle(.wakeTapped(at: 1))
        #expect(session.handle(.typedPromptSubmitted("three")) == [])
        #expect(session.state == .waitingForWake(tappedAt: 1, waited: 0))
    }

    @Test func aTapWhileAnsweringIsIgnored() {
        let words = transcript(.them)
        words.append(TranscriptDelta(audioTime: 5, text: "We could open an office in Tokyo."))
        let session = AssistantSession(transcript: words, now: { 30 })

        #expect(session.handle(.panicTapped) == [.send(.panic(lastMinute: "[eux] We could open an office in Tokyo."))])
        #expect(!session.canRequest)
        #expect(!session.canWake)
        #expect(session.handle(.panicTapped) == [])
        #expect(session.handle(.analyzeTapped) == [])
        #expect(session.handle(.wakeTapped(at: 31)) == [])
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


@Suite struct WakeSessionTests {
    private final class Clock: @unchecked Sendable { var now: TimeInterval = 0 }

    private func make(_ clock: Clock = Clock()) -> (AssistantSession, MeetingTranscript, Clock) {
        let words = MeetingTranscript(delay: 0) { _, _ in .them }
        return (AssistantSession(transcript: words, now: { clock.now }), words, clock)
    }
    private func word(_ words: MeetingTranscript, _ t: TimeInterval) {
        words.append(TranscriptDelta(audioTime: t, text: " w\(Int(t * 10))"))
    }
    private func isWakeSend(_ effects: [AssistantSession.Effect]) -> Bool {
        if case .send(.wake)? = effects.first, effects.count == 1 { return true }
        return false
    }
    private let tick = [AssistantSession.Effect.waitThenSend(seconds: 0.25)]

    @Test func wakeSendsOnceTranscriptCatchesUp() {
        let (session, words, clock) = make()
        word(words, 100); word(words, 118)
        clock.now = 120
        #expect(session.handle(.wakeTapped(at: 120)) == tick)
        #expect(session.state == .waitingForWake(tappedAt: 120, waited: 0))
        #expect(session.handle(.waitElapsed) == tick)

        word(words, 120.3)
        clock.now = 121
        let expected = words.text(from: max(0, 121 - AssistantSession.analyzeWindow), to: 121)
        #expect(expected.contains("w1203"))
        #expect(session.handle(.waitElapsed) == [.send(.wake(recentExchange: expected))])
        #expect(session.state == .answering)
    }

    @Test func wakeSendsAfterTheCapWithoutNewWord() {
        let (session, words, clock) = make()
        word(words, 100)
        clock.now = 120
        _ = session.handle(.wakeTapped(at: 120))
        for _ in 0..<5 { #expect(session.handle(.waitElapsed) == tick) }
        let last = session.handle(.waitElapsed)
        #expect(isWakeSend(last))
        #expect(session.state == .answering)
    }

    @Test func bellCatchesLastWordsWithRealDelay() {
        let clock = Clock()
        let words = MeetingTranscript(delay: 1.2) { _, _ in .them }
        let session = AssistantSession(transcript: words, now: { clock.now })
        words.append(TranscriptDelta(audioTime: 100, text: " early"))
        clock.now = 120
        _ = session.handle(.wakeTapped(at: 120))
        for _ in 0..<5 { #expect(session.handle(.waitElapsed) == tick) }
        // Spoken at 119.9, emitted ~1.2 s later: it lands during the wait.
        words.append(TranscriptDelta(audioTime: 121.1, text: " lastwords"))
        clock.now = 121.5
        let effects = session.handle(.waitElapsed)
        #expect(isWakeSend(effects))
        if case let .send(.wake(exchange))? = effects.first {
            #expect(exchange.contains("lastwords"))
        }
    }

    @Test func wakeWithEmptyTranscriptSaysNothingToWorkWith() {
        let (session, _, clock) = make()
        clock.now = 5
        _ = session.handle(.wakeTapped(at: 5))
        for _ in 0..<5 { _ = session.handle(.waitElapsed) }
        #expect(session.handle(.waitElapsed) == [.showMessage(AssistantSession.nothingToWorkWith)])
        #expect(session.state == .idle)
    }

    @Test func wakeWordArmsAndFiresAfterQuiet() {
        let (session, words, clock) = make()
        clock.now = 30
        word(words, 29)
        #expect(session.handle(.wakeWordHeard) == tick)
        #expect(session.state == .wakeArmed(armedAt: 30, lastWord: 29, quietSince: 30))
        for _ in 0..<5 {
            clock.now += 0.25
            word(words, clock.now)
            #expect(session.handle(.waitElapsed) == tick)
        }
        let quietSince = clock.now
        var fired = false
        for _ in 0..<10 {
            clock.now += 0.25
            let effects = session.handle(.waitElapsed)
            if isWakeSend(effects) {
                #expect(clock.now - quietSince >= 1.5)
                #expect(clock.now - quietSince < 1.5 + 0.25)
                fired = true
                break
            }
            #expect(effects == tick)
        }
        #expect(fired)
        #expect(session.state == .answering)
    }

    @Test func wakeWordFiresAtCapWhileTalking() {
        let (session, words, clock) = make()
        clock.now = 30
        word(words, 29)
        _ = session.handle(.wakeWordHeard)
        var fired = false
        for _ in 0..<80 {
            clock.now += 0.25
            word(words, clock.now)
            let effects = session.handle(.waitElapsed)
            if isWakeSend(effects) {
                #expect(clock.now - 30 >= 15)
                fired = true
                break
            }
        }
        #expect(fired)
        #expect(clock.now - 30 < 15.25)
    }

    @Test func buttonWhileArmedSendsNow() {
        let (session, words, clock) = make()
        clock.now = 30
        word(words, 29)
        _ = session.handle(.wakeWordHeard)
        clock.now = 31
        let effects = session.handle(.wakeTapped(at: 31))
        #expect(isWakeSend(effects))
        #expect(session.state == .answering)
    }

    @Test func wakeWordIgnoredWhileBusy() {
        let (session, words, clock) = make()
        word(words, 1)
        clock.now = 2
        _ = session.handle(.helpTapped)
        #expect(session.state == .answering)
        #expect(session.handle(.wakeWordHeard) == [])
        #expect(session.state == .answering)
        _ = session.handle(.answerFinished)
        clock.now = 100
        _ = session.handle(.wakeTapped(at: 100))
        let waiting = session.state
        #expect(session.handle(.wakeWordHeard) == [])
        #expect(session.state == waiting)
    }

    @Test func wakeWordWhileArmedIsIgnored() {
        let (session, words, clock) = make()
        word(words, 29)
        clock.now = 30
        _ = session.handle(.wakeWordHeard)
        let armed = session.state
        #expect(session.handle(.wakeWordHeard) == [])
        #expect(session.state == armed)
    }

    @Test func wakeWordIgnoredDuringCooldown() {
        let (session, words, clock) = make()
        word(words, 40)
        clock.now = 45
        _ = session.handle(.helpTapped)
        clock.now = 50
        _ = session.handle(.answerFinished)
        clock.now = 59
        #expect(session.handle(.wakeWordHeard) == [])
        #expect(session.state == .idle)
        clock.now = 51
        #expect(session.handle(.wakeTapped(at: 51)) == tick)
        #expect(session.state == .waitingForWake(tappedAt: 51, waited: 0))

        let (s2, w2, c2) = make()
        word(w2, 40)
        c2.now = 45
        _ = s2.handle(.helpTapped)
        c2.now = 50
        _ = s2.handle(.answerFinished)
        c2.now = 60.1
        #expect(s2.handle(.wakeWordHeard) == tick)
    }

    @Test func stopDuringWakeWaitSendsNothing() {
        let (session, words, clock) = make()
        word(words, 1)
        clock.now = 2
        _ = session.handle(.wakeTapped(at: 2))
        #expect(session.handle(.recordingStopped) == [])
        #expect(session.handle(.waitElapsed) == [])
        #expect(session.state == .stopped)

        let (s2, w2, c2) = make()
        word(w2, 1)
        c2.now = 2
        _ = s2.handle(.wakeWordHeard)
        #expect(s2.handle(.recordingStopped) == [])
        #expect(s2.handle(.waitElapsed) == [])
        #expect(s2.state == .stopped)
    }

    @Test func canWakeStates() {
        let (session, words, clock) = make()
        word(words, 1)
        clock.now = 2
        #expect(session.canWake && session.canRequest)
        _ = session.handle(.wakeWordHeard)
        #expect(session.canWake && !session.canRequest)
        _ = session.handle(.wakeTapped(at: 2))
        #expect(session.state == .answering)
        #expect(!session.canWake)
        _ = session.handle(.answerFinished)
        clock.now = 100
        _ = session.handle(.wakeTapped(at: 100))
        #expect(!session.canWake)
        _ = session.handle(.recordingStopped)
        #expect(!session.canWake)
    }
}
