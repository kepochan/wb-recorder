import Foundation
import Testing
@testable import RecorderCore

private let utc = TimeZone(identifier: "UTC")!
// 9 Dec 2026 14:30:00 UTC
private let start = Date(timeIntervalSince1970: 1_796_826_600)

private func tempFile() -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("LiveMeetingFileTests-\(UUID().uuidString)", isDirectory: true)
        .appendingPathComponent("Live", isDirectory: true)
        .appendingPathComponent("meeting.md")
}

private func cleanUp(_ file: URL) {
    try? FileManager.default.removeItem(at: file.deletingLastPathComponent().deletingLastPathComponent())
}

@Test func markdownHasHeaderTranscriptAndExchanges() {
    let exchange = AssistantExchange(time: start.addingTimeInterval(120), action: "Prompt",
                                     spoken: "what should I say", answer: "Say yes.", failed: false)
    let md = LiveMeetingFile.markdown(startedAt: start, updatedAt: start.addingTimeInterval(667),
                                      transcript: "Hello there.\nSecond line.", exchanges: [exchange], timeZone: utc)
    #expect(md.hasPrefix("# Meeting in progress\n"))
    #expect(md.contains("Started 9 Dec 2026 14:30 · updated 14:41:07"))
    #expect(md.contains("## Transcript\n\nHello there.\nSecond line."))
    #expect(md.contains("## Assistant\n"))
    #expect(md.contains("### 14:32 · Prompt\n> what should I say\n\nSay yes.\n"))
}

@Test func markdownWithoutExchangesOmitsAssistantAndMarksEmptyTranscript() {
    let md = LiveMeetingFile.markdown(startedAt: start, updatedAt: start, transcript: "", exchanges: [], timeZone: utc)
    #expect(!md.contains("## Assistant"))
    #expect(md.contains("(nothing transcribed yet)"))
}

@Test func writesWithOwnerOnlyPermissions() throws {
    let url = tempFile()
    defer { cleanUp(url) }
    try LiveMeetingFile(url: url).update("a")
    let fm = FileManager.default
    #expect(try fm.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int == 0o600)
    #expect(try fm.attributesOfItem(atPath: url.deletingLastPathComponent().path)[.posixPermissions] as? Int == 0o700)
}

@Test func unchangedContentIsNotRewritten() throws {
    let url = tempFile()
    defer { cleanUp(url) }
    let file = LiveMeetingFile(url: url)
    try file.update("a")
    let past = Date(timeIntervalSince1970: 1_000_000)
    try FileManager.default.setAttributes([.modificationDate: past], ofItemAtPath: url.path)
    try file.update("a")
    #expect(try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date == past)
    try file.update("b")
    #expect(try String(contentsOf: url, encoding: .utf8) == "b")
}

@Test func removeIsSilentWhenMissing() throws {
    let url = tempFile()
    defer { cleanUp(url) }
    let file = LiveMeetingFile(url: url)
    try file.remove()
    try file.update("a")
    try file.remove()
    #expect(!FileManager.default.fileExists(atPath: url.path))
    try file.update("a")
    #expect(try String(contentsOf: url, encoding: .utf8) == "a")
}

@Test func aSecondUpdateKeepsOwnerOnlyPermissions() throws {
    let url = tempFile()
    defer { cleanUp(url) }
    let file = LiveMeetingFile(url: url)
    try file.update("a")
    try file.update("b")
    #expect(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int == 0o600)
}

@Test func theLiveFolderIsExcludedFromBackups() throws {
    let url = tempFile()
    defer { cleanUp(url) }
    try LiveMeetingFile(url: url).update("a")
    let values = try url.deletingLastPathComponent().resourceValues(forKeys: [.isExcludedFromBackupKey])
    #expect(values.isExcludedFromBackup == true)
}

@Test func removeAlsoDeletesLeftoverTempFiles() throws {
    let url = tempFile()
    defer { cleanUp(url) }
    let file = LiveMeetingFile(url: url)
    try file.update("a")
    let folder = url.deletingLastPathComponent()
    let stale = folder.appendingPathComponent(".meeting-\(UUID().uuidString).tmp")
    let other = folder.appendingPathComponent("keep.txt")
    try "secret".write(to: stale, atomically: true, encoding: .utf8)
    try "x".write(to: other, atomically: true, encoding: .utf8)
    try file.remove()
    #expect(!FileManager.default.fileExists(atPath: url.path))
    #expect(!FileManager.default.fileExists(atPath: stale.path))
    #expect(FileManager.default.fileExists(atPath: other.path))
}

@Test func removeFolderDeletesTheWholeFolderAndIsSilentWhenMissing() throws {
    let url = tempFile()
    defer { cleanUp(url) }
    let file = LiveMeetingFile(url: url)
    try file.removeFolder()
    try file.update("a")
    let folder = url.deletingLastPathComponent()
    try "secret".write(to: folder.appendingPathComponent(".meeting-x.tmp"), atomically: true, encoding: .utf8)
    try file.removeFolder()
    #expect(!FileManager.default.fileExists(atPath: folder.path))
    try file.update("a")
    #expect(try String(contentsOf: url, encoding: .utf8) == "a")
}
