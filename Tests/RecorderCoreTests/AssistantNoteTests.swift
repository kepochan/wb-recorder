import Foundation
import Testing
@testable import RecorderCore

private let utc = TimeZone(identifier: "UTC")!

private func date(_ h: Int, _ m: Int) -> Date {
    var c = Calendar(identifier: .gregorian)
    c.timeZone = utc
    return c.date(from: DateComponents(year: 2026, month: 12, day: 9, hour: h, minute: m))!
}

private func ex(_ h: Int, _ m: Int, _ action: String, spoken: String? = nil,
                answer: String = "ok", failed: Bool = false) -> AssistantExchange {
    AssistantExchange(time: date(h, m), action: action, spoken: spoken, answer: answer, failed: failed)
}

@Test func markdownStartsWithTheTitleAndLinksTheMeeting() {
    let md = AssistantNote.markdown(title: "Daily", meetingSlug: "daily-2026-12-09",
                                    startedAt: date(14, 30), exchanges: [], timeZone: utc)
    let lines = md.components(separatedBy: "\n")
    #expect(lines[0] == "# Assistant — Daily")
    #expect(md.contains("\n\nRéunion : [[daily-2026-12-09]] · 9 Dec 2026 14:30"))
}

@Test func aPromptQuotesWhatWasSaid() {
    let md = AssistantNote.markdown(title: "Daily", meetingSlug: "d", startedAt: date(14, 30),
                                    exchanges: [ex(14, 32, "Prompt", spoken: "what should I say\nand then", answer: "Say hi")],
                                    timeZone: utc)
    #expect(md.contains("## 14:32 · Prompt\n> what should I say\n> and then\n\nSay hi"))
}

@Test func aFailedAnswerIsMarked() {
    let md = AssistantNote.markdown(title: "Daily", meetingSlug: "d", startedAt: date(14, 30),
                                    exchanges: [ex(14, 41, "Analyze", answer: "(failed: timeout)", failed: true)],
                                    timeZone: utc)
    #expect(md.contains("## 14:41 · Analyze\n\n(failed: timeout)"))
}

@Test func slugsAreAssistantThenNumbered() {
    #expect(AssistantNote.slug(meetingSlug: "daily-2026-12-09", title: "Daily", startedAt: date(14, 30), attempt: 1) == "daily-2026-12-09-assistant")
    #expect(AssistantNote.slug(meetingSlug: "daily-2026-12-09", title: "Daily", startedAt: date(14, 30), attempt: 2) == "daily-2026-12-09-assistant-2")
}

@Test func noMeetingSlugStillGivesASlugAndNoLink() {
    let md = AssistantNote.markdown(title: "Daily", meetingSlug: nil, startedAt: date(14, 30), exchanges: [], timeZone: utc)
    #expect(!md.contains("[["))
    #expect(AssistantNote.slug(meetingSlug: nil, title: "Daily 2026-12-09", startedAt: date(14, 30), attempt: 1, timeZone: utc)
            == "daily-2026-12-09-20261209-1430-assistant")
    #expect(AssistantNote.slug(meetingSlug: nil, title: "Daily", startedAt: date(14, 30), attempt: 3, timeZone: utc)
            == "daily-20261209-1430-assistant-3")
}

@Test func theFallbackSlugIsAlwaysValid() {
    for title in ["Réunion café — Q&A!", "定例会議", "", String(repeating: "a", count: 400)] {
        let s = AssistantNote.slug(meetingSlug: nil, title: title, startedAt: date(9, 5), attempt: 2, timeZone: utc)
        #expect(s.count <= 255)
        #expect(s.allSatisfy { $0.isASCII && ($0.isLowercase || $0.isNumber || $0 == "-") })
        #expect(!s.hasPrefix("-") && !s.contains("--"))
    }
    #expect(AssistantNote.slug(meetingSlug: nil, title: "Réunion café", startedAt: date(9, 5), attempt: 1, timeZone: utc) == "reunion-cafe-20261209-0905-assistant")
    #expect(AssistantNote.slug(meetingSlug: nil, title: "定例会議", startedAt: date(9, 5), attempt: 1, timeZone: utc) == "meeting-20261209-0905-assistant")
}

@Test func aLongOrOddMeetingSlugStillGivesAValidSlug() {
    for n in [250, 254, 255] {
        for attempt in [1, 2, 12] {
            let long = String(repeating: "a", count: n - 1) + "-b"
            let s = AssistantNote.slug(meetingSlug: long, title: "Daily", startedAt: date(9, 5), attempt: attempt, timeZone: utc)
            let suffix = attempt > 1 ? "-assistant-\(attempt)" : "-assistant"
            #expect(s.count <= 255)
            #expect(s.hasSuffix(suffix))
            #expect(!s.contains("--"))
            #expect(s.allSatisfy { $0.isASCII && ($0.isLowercase || $0.isNumber || $0 == "-") })
        }
    }
    // A slug the server would not accept never leaks through: fall back to the title-based form.
    #expect(AssistantNote.slug(meetingSlug: "Réunion Café", title: "Daily", startedAt: date(9, 5), attempt: 1, timeZone: utc)
            == "daily-20261209-0905-assistant")
}

@Test func theFallbackSlugOfARecurringMeetingDiffersFromDayToDay() {
    // Same title, same time, the next day: yesterday's note must not pass for today's.
    let today = AssistantNote.slug(meetingSlug: nil, title: "Daily", startedAt: date(14, 30), attempt: 1, timeZone: utc)
    let tomorrow = AssistantNote.slug(meetingSlug: nil, title: "Daily", startedAt: date(14, 30).addingTimeInterval(86_400),
                                      attempt: 1, timeZone: utc)
    #expect(today == "daily-20261209-1430-assistant")
    #expect(tomorrow == "daily-20261210-1430-assistant")
}
