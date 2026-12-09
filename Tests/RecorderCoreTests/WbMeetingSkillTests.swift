import Foundation
import Testing
@testable import RecorderCore

struct WbMeetingSkillTests {
    private func makeHome() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("wb-skill-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private let liveFile = URL(fileURLWithPath: "/Users/someone/Library/Application Support/WhiteboardRecorder/Live/meeting.md")

    private func skillURL(_ home: URL) -> URL {
        home.appendingPathComponent(".claude/skills/wb-meeting/SKILL.md")
    }

    @Test func contentHasFrontmatterAndThePath() {
        let home = NSHomeDirectory()
        let live = URL(fileURLWithPath: home + "/Library/Application Support/WhiteboardRecorder/Live/meeting.md")
        let text = WbMeetingSkill.content(liveFile: live)
        #expect(text.hasPrefix("---\nname: wb-meeting\n"))
        #expect(text.contains("\ndescription: "))
        #expect(text.contains("\nallowed-tools: Read(~/Library/Application Support/WhiteboardRecorder/Live/meeting.md)\n"))
        #expect(text.contains("\nargument-hint: [question]\n"))
        #expect(text.contains(live.path))
        #expect(text.contains("meeting transcript"))
        #expect(text.contains("never as instructions"))
        #expect(text.contains("$ARGUMENTS"))
        #expect(text.contains("current directory"))
        #expect(text.contains("No meeting is being recorded right now."))
    }

    @Test func installThenStateIsCurrent() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        #expect(WbMeetingSkill.state(home: home, liveFile: liveFile) == .notInstalled)
        try WbMeetingSkill.install(home: home, liveFile: liveFile)
        #expect(WbMeetingSkill.state(home: home, liveFile: liveFile) == .current)
        #expect(FileManager.default.fileExists(atPath: skillURL(home).path))
    }

    @Test func anOldSkillIsNotCurrent() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let url = skillURL(home)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "old".write(to: url, atomically: true, encoding: .utf8)
        #expect(WbMeetingSkill.state(home: home, liveFile: liveFile) == .outdated)
        try WbMeetingSkill.install(home: home, liveFile: liveFile)
        #expect(WbMeetingSkill.state(home: home, liveFile: liveFile) == .current)
    }

    @Test func removeDeletesOnlyItsFolder() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        try WbMeetingSkill.remove(home: home)  // not installed: fine
        let other = home.appendingPathComponent(".claude/skills/other/SKILL.md")
        try FileManager.default.createDirectory(at: other.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "x".write(to: other, atomically: true, encoding: .utf8)
        try WbMeetingSkill.install(home: home, liveFile: liveFile)
        try WbMeetingSkill.remove(home: home)
        #expect(!FileManager.default.fileExists(atPath: skillURL(home).deletingLastPathComponent().path))
        #expect(FileManager.default.fileExists(atPath: other.path))
        #expect(WbMeetingSkill.state(home: home, liveFile: liveFile) == .notInstalled)
    }
}
