import Foundation

/// The live assistant's requests of one recording, as they will go into the
/// private note: only what was sent to Claude — local messages ("Nothing to
/// analyze yet") never come here.
public struct AssistantExchangeRecorder: Sendable {
    /// Appended to an answer the end of the recording cut short.
    public static let cutShortNote = "(failed: the recording stopped before the answer was complete)"

    private struct Entry: Sendable {
        let id: UUID
        let time: Date
        let action: String
        let spoken: String?
        var answer = ""
        var finished = false
        var failed = false
    }

    private var entries: [Entry] = []

    public init() {}

    public var isEmpty: Bool { entries.isEmpty }

    /// A request just went to Claude.
    public mutating func begin(id: UUID, time: Date, action: String, spoken: String?) {
        let trimmed = spoken?.trimmingCharacters(in: .whitespacesAndNewlines)
        entries.append(Entry(id: id, time: time, action: action,
                             spoken: (trimmed?.isEmpty ?? true) ? nil : spoken))
    }

    /// The whole answer so far, as the window shows it.
    public mutating func setAnswer(_ text: String, for id: UUID) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[index].answer = text
    }

    public mutating func finish(id: UUID, failed: Bool) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[index].finished = true
        entries[index].failed = failed
    }

    /// Every exchange begun so far, in order, without clearing anything. One still
    /// streaming shows its answer so far, not failed.
    public func snapshot() -> [AssistantExchange] {
        entries.map { AssistantExchange(time: $0.time, action: $0.action, spoken: $0.spoken,
                                        answer: $0.answer, failed: $0.failed) }
    }

    /// The recording's exchanges, then nothing: the next recording starts
    /// empty. An answer still streaming when the recording stopped is kept,
    /// marked failed.
    public mutating func take() -> [AssistantExchange] {
        defer { entries = [] }
        return entries.map { entry in
            var answer = entry.answer
            if !entry.finished {
                answer = answer.isEmpty ? Self.cutShortNote : answer + "\n" + Self.cutShortNote
            }
            return AssistantExchange(time: entry.time, action: entry.action, spoken: entry.spoken,
                                     answer: answer, failed: entry.failed || !entry.finished)
        }
    }
}

extension AssistantNote {
    /// Where a refused note is saved: `<title> — assistant.md` in `folder`,
    /// never over an existing file (" 2", " 3"… are added instead).
    public static func markdownFileURL(in folder: URL, title: String,
                                       fileExists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }) -> URL {
        // "/" would make a folder of the title and ":" shows as "/" in Finder.
        var stem = String(title.trimmingCharacters(in: .whitespacesAndNewlines)
            .map { $0 == "/" || $0 == ":" ? "-" : $0 }
            .prefix(150))
        if stem.allSatisfy({ $0 == "." }) { stem = "Meeting" }
        // A leading "." would make a hidden file the user never sees.
        let dots = stem.prefix { $0 == "." }.count
        if dots > 0 { stem = String(repeating: "-", count: dots) + stem.dropFirst(dots) }
        var candidate = folder.appendingPathComponent("\(stem) — assistant.md")
        var index = 2
        while fileExists(candidate) {
            candidate = folder.appendingPathComponent("\(stem) — assistant \(index).md")
            index += 1
        }
        return candidate
    }
}

extension AssistantNote {
    /// The safety net for exchanges that will never reach Whiteboard (a quit,
    /// a failed stop, a failed upload): their Markdown, written next to the
    /// meeting's audio as `<audio name> — assistant.md`, never over a file.
    /// Returns nil when there is nothing to write.
    public static func writeExchanges(_ exchanges: [AssistantExchange], title: String, startedAt: Date,
                                      beside audio: URL) throws -> URL? {
        guard !exchanges.isEmpty else { return nil }
        let markdown = PendingAssistantNote(workspaceID: "", title: title, startedAt: startedAt,
                                            meetingSlug: nil, exchanges: exchanges).markdown
        let folder = audio.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let stem = audio.deletingPathExtension().lastPathComponent
        while true {
            let destination = markdownFileURL(in: folder, title: stem)
            do {
                // A file that appears between the check and the write is left alone.
                try Data(markdown.utf8).write(to: destination, options: .withoutOverwriting)
                return destination
            } catch CocoaError.fileWriteFileExists {
                continue
            }
        }
    }
}
