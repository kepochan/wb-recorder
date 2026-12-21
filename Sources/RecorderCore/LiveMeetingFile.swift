import Foundation

/// One of the running meeting's local Markdown files, for a Claude Code skill to
/// read while the recording goes on: the live transcript (`transcriptURL`, whose
/// lines only grow, so a reader can resume at the last line it saw) and the
/// assistant's exchanges (`assistantURL`), kept apart so a reader of the
/// transcript does not re-read the answers.
public final class LiveMeetingFile: @unchecked Sendable {
    public static var transcriptURL: URL { liveFolder.appendingPathComponent("transcript.md") }
    public static var assistantURL: URL { liveFolder.appendingPathComponent("assistant.md") }

    /// Creates `folder` as owner-only (0700) and out of backups; fine if it exists.
    static func preparePrivateFolder(_ folder: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        // createDirectory leaves an existing folder as it is.
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        // The transcript has no place in Time Machine or other backups.
        var excluded = URLResourceValues()
        excluded.isExcludedFromBackup = true
        var folderURL = folder
        try folderURL.setResourceValues(excluded)
    }

    /// The app's Live folder, home of the meeting file, the MCP config and the empty cwd.
    static var liveFolder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("WhiteboardRecorder/Live", isDirectory: true)
    }

    private let url: URL
    private let lock = NSLock()
    private var lastWritten: String?

    public init(url: URL = LiveMeetingFile.transcriptURL) {
        self.url = url
    }

    /// The header, then one passage per line. Only line 3 ("updated") changes
    /// in place; earlier passages keep their line numbers as the meeting grows.
    public static func transcriptMarkdown(startedAt: Date, updatedAt: Date, transcript: String,
                                          timeZone: TimeZone = .current) -> String {
        let start = AssistantNote.formatter("d MMM yyyy HH:mm", timeZone).string(from: startedAt)
        let updated = AssistantNote.formatter("HH:mm:ss", timeZone).string(from: updatedAt)
        var out = "# Meeting in progress\n\nStarted \(start) · updated \(updated)\n\n## Transcript\n\n"
        out += transcript.isEmpty ? "(nothing transcribed yet)"
            : transcript.split(separator: "\n", omittingEmptySubsequences: false)
                .flatMap { wrap(String($0)) }.joined(separator: "\n")
        return out + "\n"
    }

    /// Reading tools cut very long lines, and a passage of unbroken speech can
    /// run for thousands of characters. Wrapping greedily from the start of the
    /// passage only ever changes its last line as words are added, so earlier
    /// line numbers stay valid.
    static let wrapWidth = 800

    static func wrap(_ line: String) -> [String] {
        var rest = Substring(line)
        var out: [String] = []
        while rest.count > wrapWidth {
            let window = rest.prefix(wrapWidth)
            // Break after the last space in the window; text without spaces
            // (Japanese) is cut at the width.
            if let space = window.lastIndex(of: " "), space > window.startIndex {
                out.append(String(rest[..<space]))
                rest = rest[rest.index(after: space)...]
            } else {
                out.append(String(window))
                rest = rest[window.endIndex...]
            }
        }
        out.append(String(rest))
        return out
    }

    public static func assistantMarkdown(exchanges: [AssistantExchange], timeZone: TimeZone = .current) -> String {
        var out = "# Assistant in this meeting\n"
        if exchanges.isEmpty { return out + "\n(no request yet)\n" }
        let clock = AssistantNote.formatter("HH:mm", timeZone)
        for e in exchanges { out += "\n" + AssistantNote.exchangeMarkdown(e, heading: "###", clock: clock) }
        return out
    }

    /// Temp files are named after their target, so two writers sharing the
    /// folder never delete each other's.
    private var tempPrefix: String { "." + url.deletingPathExtension().lastPathComponent + "-" }

    /// Writes `content` unless it is what was written last.
    public func update(_ content: String) throws {
        lock.lock(); defer { lock.unlock() }
        guard content != lastWritten else { return }
        let folder = url.deletingLastPathComponent()
        let fm = FileManager.default
        try Self.preparePrivateFolder(folder)
        let temp = folder.appendingPathComponent(tempPrefix + "\(UUID().uuidString).tmp")
        do {
            try Data(content.utf8).write(to: temp)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temp.path)
            if fm.fileExists(atPath: url.path) {
                _ = try fm.replaceItemAt(url, withItemAt: temp)
                // Do not rely on the replace keeping the temp file's mode.
                try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            } else {
                try fm.moveItem(at: temp, to: url)
            }
        } catch {
            try? fm.removeItem(at: temp)
            throw error
        }
        lastWritten = content
    }

    /// Deletes the file; one that is already gone is fine, any other failure is thrown.
    public func remove() throws {
        lock.lock(); defer { lock.unlock() }
        lastWritten = nil
        do {
            try FileManager.default.removeItem(at: url)
        } catch CocoaError.fileNoSuchFile {
        } catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) {
        }
        // A crash between writing the temp file and moving it leaves one behind.
        let folder = url.deletingLastPathComponent()
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        for name in names where name.hasPrefix(tempPrefix) && name.hasSuffix(".tmp") {
            try FileManager.default.removeItem(at: folder.appendingPathComponent(name))
        }
    }

    /// Deletes the whole Live folder (launch cleanup); a missing one is fine.
    public func removeFolder() throws {
        lock.lock(); defer { lock.unlock() }
        lastWritten = nil
        do {
            try FileManager.default.removeItem(at: url.deletingLastPathComponent())
        } catch CocoaError.fileNoSuchFile {
        } catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) {
        }
    }
}
