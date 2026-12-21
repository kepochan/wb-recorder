import Testing
import Foundation
@testable import RecorderCore

private final class Spans: @unchecked Sendable {
    var calls: [(TimeInterval, TimeInterval)] = []
}

@Suite struct MeetingTranscriptTests {
    private func make(_ spans: Spans = Spans(), _ f: @escaping (TimeInterval, TimeInterval) -> Speaker?) -> MeetingTranscript {
        MeetingTranscript(delay: 1.2) { a, b in spans.calls.append((a, b)); return f(a, b) }
    }
    private func d(_ t: TimeInterval, _ s: String) -> TranscriptDelta { TranscriptDelta(audioTime: t, text: s) }

    @Test func deltasAreShiftedByTheDelayBeforeLabelling() {
        let spans = Spans()
        let t = make(spans) { _, _ in .them }
        t.append(d(5.0, "a"))
        t.append(d(6.0, "b"))
        #expect(abs(spans.calls[0].0 - 0) < 1e-9 && abs(spans.calls[0].1 - 3.8) < 1e-9)
        #expect(abs(spans.calls[1].0 - 3.8) < 1e-9 && abs(spans.calls[1].1 - 4.8) < 1e-9)
    }

    @Test func lastWordTimeIsShifted() {
        let t = make { _, _ in .them }
        #expect(t.lastWordTime == 0)
        t.append(d(10, "hi"))
        #expect(abs(t.lastWordTime - 8.8) < 1e-9)
    }

    /// The live file reader resumes at the last line it saw: earlier lines of
    /// `rendered()` must never change as the meeting goes on.
    @Test func renderedLinesOnlyGrowAtTheEnd() {
        let t = make { _, to in to < 5 ? .them : .me }
        var previous: [Substring] = []
        let deltas = [d(2, " Bonjour"), d(3, " à tous"), d(8, " Salut"), d(8.5, " ça va\n"),
                      d(13, " encore"), d(20, " après une pause")]
        for delta in deltas {
            t.append(delta)
            let lines = t.rendered().split(separator: "\n", omittingEmptySubsequences: false)
            #expect(lines.count >= previous.count)
            #expect(Array(lines.prefix(max(0, previous.count - 1))) == Array(previous.dropLast()))
            previous = lines
        }
        #expect(previous.count >= 3)
    }

    @Test func earlyDeltaIsClampedAtZero() {
        let spans = Spans()
        let t = make(spans) { _, _ in .me }
        t.append(d(0.5, "a"))
        #expect(spans.calls[0].0 == 0 && spans.calls[0].1 == 0)
    }

    @Test func consecutiveSameSpeakerTextIsOnePassage() {
        let t = make { _, to in to < 3 ? .them : .me }
        t.append(d(2.0, " Accélérate"))
        t.append(d(2.2, "ur"))
        t.append(d(2.4, " incub"))
        t.append(d(2.6, "ateur"))
        t.append(d(5.0, " c"))
        #expect(t.rendered() == "[eux] Accélérateur incubateur\n[moi] c")
    }

    @Test func japaneseFragmentsAreNotSpaced() {
        let t = make { _, _ in .them }
        t.append(d(2.0, "こん"))
        t.append(d(2.5, "にちは"))
        #expect(t.rendered() == "[eux] こんにちは")
    }

    @Test func whitespaceOnlyDeltaExtendsButNeverOpens() {
        let t = make { _, to in to < 5 ? .them : .me }
        t.append(d(2.0, " "))
        #expect(t.rendered() == "")
        t.append(d(2.1, "a"))
        t.append(d(2.2, " "))
        t.append(d(2.3, "b"))
        #expect(t.rendered() == "[eux] a b")
        t.append(d(9.0, " "))
        #expect(t.rendered() == "[eux] a b")
    }

    @Test func cursorSurvivesACombiningMarkFragment() {
        let t = make { _, _ in .them }
        t.append(d(2.0, "e"))
        let first = t.renderedSince(0)
        t.append(d(2.2, "\u{301}"))
        let second = t.renderedSince(first.cursor)
        #expect(second.text == "\u{301}")
        #expect(first.text + second.text == t.rendered())
    }

    @Test func unlabelledTextHasNoTag() {
        let t = make { _, _ in nil }
        t.append(d(2.0, "hello"))
        #expect(t.rendered() == "hello")
    }

    @Test func aPauseOverTwoSecondsClosesThePassage() {
        let t = make { _, _ in .them }
        t.append(d(2.0, "a"))
        t.append(d(4.5, "b"))
        #expect(t.rendered() == "[eux] a\n[eux] b")
    }

    @Test func textBetweenTwoTimesKeepsOnlyThatSpan() {
        let t = make { _, _ in .them }
        t.append(d(2.0, "a"))   // speech ends at 0.8
        t.append(d(12.0, "b"))  // 10.8
        t.append(d(22.0, "c"))  // 20.8
        #expect(t.text(from: 10, to: 12) == "[eux] b")
        #expect(t.text(from: 0, to: 30) == "[eux] a\n[eux] b\n[eux] c")
    }

    @Test func lastMinuteLooksBackSixtySeconds() {
        let t = make { _, _ in .me }
        t.append(d(10, "old"))
        t.append(d(100, "recent"))
        #expect(t.lastMinute(now: 105) == "[moi] recent")
    }

    @Test func renderedSinceReturnsOnlyNewText() {
        let t = make { _, to in to < 5 ? .them : .me }
        t.append(d(2.0, "a"))
        let first = t.renderedSince(0)
        #expect(first.text == "[eux] a")
        t.append(d(2.5, " b"))   // open passage grows
        let second = t.renderedSince(first.cursor)
        #expect(second.text == " b")
        t.append(d(9.0, " c"))   // new passage
        let third = t.renderedSince(second.cursor)
        #expect(third.text == "\n[moi] c")
        #expect(first.text + second.text + third.text == t.rendered())
        #expect(t.renderedSince(third.cursor).text == "")
    }

    @Test func lastThemPassageIsTheLatestEuxBlock() {
        let t = make { _, to in to < 5 ? .them : (to < 10 ? .me : .them) }
        #expect(t.lastThemPassage() == nil)
        t.append(d(2.0, "first"))
        t.append(d(8.0, "mine"))
        t.append(d(14.0, " second"))
        t.append(d(14.5, " part"))
        #expect(t.lastThemPassage() == "second part")
    }
}
