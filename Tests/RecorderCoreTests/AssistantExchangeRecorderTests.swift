import Foundation
import Testing
@testable import RecorderCore

private let t0 = Date(timeIntervalSince1970: 1_000_000)

@Test func aFinishedRequestBecomesAnExchange() {
    var recorder = AssistantExchangeRecorder()
    let id = UUID()
    recorder.begin(id: id, time: t0, action: "Prompt", spoken: "what is the budget?")
    recorder.setAnswer("About 10k.", for: id)
    recorder.finish(id: id, failed: false)
    #expect(recorder.take() == [AssistantExchange(time: t0, action: "Prompt", spoken: "what is the budget?",
                                                  answer: "About 10k.", failed: false)])
}

@Test func aFailedAnswerKeepsItsTextAndIsMarkedFailed() {
    var recorder = AssistantExchangeRecorder()
    let id = UUID()
    recorder.begin(id: id, time: t0, action: "Analyze", spoken: nil)
    recorder.setAnswer("(failed: The claude process stopped.)", for: id)
    recorder.finish(id: id, failed: true)
    let taken = recorder.take()
    #expect(taken.count == 1)
    #expect(taken[0].failed)
    #expect(taken[0].answer == "(failed: The claude process stopped.)")
    #expect(taken[0].spoken == nil)
}

@Test func takeClearsSoTheNextRecordingStartsEmpty() {
    var recorder = AssistantExchangeRecorder()
    let id = UUID()
    recorder.begin(id: id, time: t0, action: "Panic", spoken: nil)
    recorder.setAnswer("Say yes.", for: id)
    recorder.finish(id: id, failed: false)
    #expect(recorder.take().count == 1)
    #expect(recorder.take().isEmpty)
    #expect(recorder.isEmpty)
}

@Test func anAnswerCutByTheEndOfTheRecordingIsFailed() {
    var recorder = AssistantExchangeRecorder()
    let partial = UUID()
    let silent = UUID()
    recorder.begin(id: partial, time: t0, action: "Analyze", spoken: nil)
    recorder.setAnswer("They want", for: partial)
    recorder.begin(id: silent, time: t0.addingTimeInterval(5), action: "Panic", spoken: nil)
    let taken = recorder.take()
    #expect(taken.map(\.failed) == [true, true])
    #expect(taken[0].answer == "They want\n\(AssistantExchangeRecorder.cutShortNote)")
    #expect(taken[1].answer == AssistantExchangeRecorder.cutShortNote)
}

@Test func exchangesKeepTheOrderTheyWereSentIn() {
    var recorder = AssistantExchangeRecorder()
    let ids = [UUID(), UUID(), UUID()]
    for (i, id) in ids.enumerated() {
        recorder.begin(id: id, time: t0.addingTimeInterval(Double(i)), action: "Panic", spoken: nil)
    }
    for id in ids.reversed() {
        recorder.setAnswer("a", for: id)
        recorder.finish(id: id, failed: false)
    }
    #expect(recorder.take().map(\.time) == [t0, t0.addingTimeInterval(1), t0.addingTimeInterval(2)])
}

@Test func updatesForAnUnknownRequestAreIgnored() {
    var recorder = AssistantExchangeRecorder()
    recorder.setAnswer("stray", for: UUID())
    recorder.finish(id: UUID(), failed: false)
    #expect(recorder.take().isEmpty)
}

@Test func anEmptySpokenTextIsKeptAsNone() {
    var recorder = AssistantExchangeRecorder()
    let id = UUID()
    recorder.begin(id: id, time: t0, action: "Prompt", spoken: "  \n")
    recorder.setAnswer("ok", for: id)
    recorder.finish(id: id, failed: false)
    #expect(recorder.take().first?.spoken == nil)
}

// MARK: - Saving a refused note as Markdown

@Test func theMarkdownFileIsNamedAfterTheMeeting() {
    let folder = URL(fileURLWithPath: "/tmp/notes")
    let url = AssistantNote.markdownFileURL(in: folder, title: "Daily", fileExists: { _ in false })
    #expect(url.path == "/tmp/notes/Daily — assistant.md")
}

@Test func theMarkdownFileNeverOverwritesOne() {
    let folder = URL(fileURLWithPath: "/tmp/notes")
    let taken: Set<String> = ["/tmp/notes/Daily — assistant.md", "/tmp/notes/Daily — assistant 2.md"]
    let url = AssistantNote.markdownFileURL(in: folder, title: "Daily", fileExists: { taken.contains($0.path) })
    #expect(url.lastPathComponent == "Daily — assistant 3.md")
}

@Test func theMarkdownFileNameIsAlwaysOneFileInTheFolder() {
    let folder = URL(fileURLWithPath: "/tmp/notes")
    let url = AssistantNote.markdownFileURL(in: folder, title: " Q3/Q4: plan ", fileExists: { _ in false })
    #expect(url.lastPathComponent == "Q3-Q4- plan — assistant.md")
    #expect(url.deletingLastPathComponent().path == "/tmp/notes")
    let blank = AssistantNote.markdownFileURL(in: folder, title: "  ", fileExists: { _ in false })
    #expect(blank.lastPathComponent == "Meeting — assistant.md")
    let dotted = AssistantNote.markdownFileURL(in: folder, title: "..", fileExists: { _ in false })
    #expect(dotted.lastPathComponent == "Meeting — assistant.md")
}

@Test func theMarkdownFileIsNeverHidden() {
    let folder = URL(fileURLWithPath: "/tmp/notes")
    for title in [".plan", " ..retro", "...and then"] {
        let url = AssistantNote.markdownFileURL(in: folder, title: title, fileExists: { _ in false })
        #expect(!url.lastPathComponent.hasPrefix("."))
        #expect(url.deletingLastPathComponent().path == "/tmp/notes")
    }
    #expect(AssistantNote.markdownFileURL(in: folder, title: ".plan", fileExists: { _ in false })
        .lastPathComponent == "-plan — assistant.md")
}

// MARK: - Writing the exchanges beside the audio

private func scratchFolder() throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("assistant-md-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder
}

private let sample = [AssistantExchange(time: t0, action: "Prompt", spoken: "and the budget?",
                                        answer: "About 10k.", failed: false)]

@Test func theExchangesAreWrittenBesideTheAudio() throws {
    let folder = try scratchFolder()
    let audio = folder.appendingPathComponent("weekly-2026-12-09-1430.m4a")
    let url = try #require(try AssistantNote.writeExchanges(sample, title: "Weekly", startedAt: t0, beside: audio))
    #expect(url.deletingLastPathComponent().path == folder.path)
    #expect(url.lastPathComponent == "weekly-2026-12-09-1430 — assistant.md")
    let expected = PendingAssistantNote(workspaceID: "", title: "Weekly", startedAt: t0, meetingSlug: nil,
                                        exchanges: sample).markdown
    #expect(try String(contentsOf: url, encoding: .utf8) == expected)
    #expect(expected.contains("About 10k."))
}

@Test func writingTheExchangesNeverOverwritesAFile() throws {
    let folder = try scratchFolder()
    let audio = folder.appendingPathComponent("weekly.m4a")
    let existing = folder.appendingPathComponent("weekly — assistant.md")
    try Data("keep me".utf8).write(to: existing)
    let url = try #require(try AssistantNote.writeExchanges(sample, title: "Weekly", startedAt: t0, beside: audio))
    #expect(url.lastPathComponent == "weekly — assistant 2.md")
    #expect(try String(contentsOf: existing, encoding: .utf8) == "keep me")
}

@Test func noExchangesWriteNothing() throws {
    let folder = try scratchFolder()
    let url = try AssistantNote.writeExchanges([], title: "Weekly", startedAt: t0,
                                               beside: folder.appendingPathComponent("weekly.m4a"))
    #expect(url == nil)
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
}

@Test func writingIntoAMissingFolderCreatesIt() throws {
    let folder = try scratchFolder().appendingPathComponent("not-yet")
    let url = try #require(try AssistantNote.writeExchanges(sample, title: "Weekly", startedAt: t0,
                                                           beside: folder.appendingPathComponent("weekly.m4a")))
    #expect(FileManager.default.fileExists(atPath: url.path))
}

@Test func aTypedPromptIsRecordedAsAPromptExchange() {
    let record = AssistantAction.typed(text: "what is the budget?").exchangeRecord
    #expect(record.action == "Prompt")
    #expect(record.spoken == "what is the budget?")
    #expect(AssistantAction.panic(lastMinute: "x").exchangeRecord.spoken == nil)
    #expect(AssistantAction.wake(recentExchange: "hi").exchangeRecord.action == "Wake")
    #expect(AssistantAction.wake(recentExchange: "hi").exchangeRecord.spoken == nil)
}

@Test func snapshotKeepsUnfinishedExchanges() {
    var recorder = AssistantExchangeRecorder()
    let id = UUID()
    recorder.begin(id: id, time: t0, action: "Prompt", spoken: "hi")
    recorder.setAnswer("par", for: id)
    #expect(recorder.snapshot() == [AssistantExchange(time: t0, action: "Prompt", spoken: "hi",
                                                      answer: "par", failed: false)])
    #expect(!recorder.isEmpty)
    #expect(recorder.take().first?.answer == "par\n" + AssistantExchangeRecorder.cutShortNote)
}
