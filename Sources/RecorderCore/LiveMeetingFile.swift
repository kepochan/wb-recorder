import Foundation

/// The running meeting as a local Markdown file (live transcript + the assistant's
/// exchanges), for a Claude Code skill to read while the recording goes on.
public final class LiveMeetingFile: @unchecked Sendable {
    public static var defaultURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("WhiteboardRecorder/Live/meeting.md")
    }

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
    static var liveFolder: URL { defaultURL.deletingLastPathComponent() }

    private let url: URL
    private let lock = NSLock()
    private var lastWritten: String?

    public init(url: URL = LiveMeetingFile.defaultURL) {
        self.url = url
    }

    public static func markdown(startedAt: Date, updatedAt: Date, transcript: String,
                                exchanges: [AssistantExchange], timeZone: TimeZone = .current) -> String {
        let start = AssistantNote.formatter("d MMM yyyy HH:mm", timeZone).string(from: startedAt)
        let updated = AssistantNote.formatter("HH:mm:ss", timeZone).string(from: updatedAt)
        var out = "# Meeting in progress\n\nStarted \(start) · updated \(updated)\n\n## Transcript\n\n"
        out += transcript.isEmpty ? "(nothing transcribed yet)" : transcript
        out += "\n"
        if !exchanges.isEmpty {
            out += "\n## Assistant\n"
            let clock = AssistantNote.formatter("HH:mm", timeZone)
            for e in exchanges { out += "\n" + AssistantNote.exchangeMarkdown(e, heading: "###", clock: clock) }
        }
        return out
    }

    /// Writes `content` unless it is what was written last.
    public func update(_ content: String) throws {
        lock.lock(); defer { lock.unlock() }
        guard content != lastWritten else { return }
        let folder = url.deletingLastPathComponent()
        let fm = FileManager.default
        try Self.preparePrivateFolder(folder)
        let temp = folder.appendingPathComponent(".meeting-\(UUID().uuidString).tmp")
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
        for name in names where name.hasPrefix(".meeting-") && name.hasSuffix(".tmp") {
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
