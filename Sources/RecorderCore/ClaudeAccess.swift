import Foundation

/// What the live assistant may reach during one meeting.
public struct ClaudeAccess: Equatable, Sendable {
    public var codeFolder: URL?
    public var whiteboard: Bool

    public init(codeFolder: URL? = nil, whiteboard: Bool = false) {
        self.codeFolder = codeFolder
        self.whiteboard = whiteboard
    }

    public static let none = ClaudeAccess()
    public var isEmpty: Bool { codeFolder == nil && !whiteboard }
}

/// The user's own Whiteboard MCP server, copied as is from `~/.claude.json`.
public enum WhiteboardMCP {
    public static var defaultConfigURL: URL {
        LiveMeetingFile.liveFolder.appendingPathComponent("mcp.json")
    }

    /// JSON of `mcpServers.whiteboard`, or nil when absent or unreadable.
    public static func entry(claudeJSON: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".claude.json")) -> Data? {
        guard let data = try? Data(contentsOf: claudeJSON),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let servers = root["mcpServers"] as? [String: Any],
              let entry = servers["whiteboard"] as? [String: Any] else { return nil }
        return try? JSONSerialization.data(withJSONObject: entry)
    }

    /// Writes `{"mcpServers":{"whiteboard":<entry>}}`: file 0600, folder 0700.
    public static func writeConfig(_ entry: Data, to url: URL) throws {
        let value = try JSONSerialization.jsonObject(with: entry)
        let data = try JSONSerialization.data(withJSONObject: ["mcpServers": ["whiteboard": value]])
        let fm = FileManager.default
        let folder = url.deletingLastPathComponent()
        try LiveMeetingFile.preparePrivateFolder(folder)
        // Created owner-only from the start: the entry may hold secrets in `env`.
        if !fm.fileExists(atPath: url.path) {
            guard fm.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                throw CocoaError(.fileWriteUnknown)
            }
        }
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        try data.write(to: url)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

public enum ClaudeLaunch {
    /// Where claude runs when it may read code: empty, so it sees only what is granted.
    public static var emptyWorkingDirectory: URL {
        LiveMeetingFile.liveFolder.appendingPathComponent("claude-cwd")
    }

    /// `--no-session-persistence`: a meeting's transcript must not be saved
    /// under ~/.claude/projects nor offered by `claude --resume`.
    public static func arguments(system: String, access: ClaudeAccess, mcpConfig: URL?) -> [String] {
        var args = ["-p", "--input-format", "stream-json", "--output-format", "stream-json",
                    "--verbose", "--include-partial-messages",
                    "--tools", access.codeFolder == nil ? "" : "Read,Grep,Glob",
                    "--strict-mcp-config", "--setting-sources", "", "--no-session-persistence"]
        if access.whiteboard, let mcpConfig { args += ["--mcp-config", mcpConfig.path] }
        if !access.isEmpty { args += ["--permission-prompts", "host", "--permission-prompt-tool", "stdio"] }
        args += ["--system-prompt", system]
        return args
    }
}
