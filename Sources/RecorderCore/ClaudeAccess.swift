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

/// What a tool use looks like to the user: the approval line and the status
/// line while it runs.
public enum ToolDescription {
    static let whiteboardPrefix = "mcp__whiteboard__"
    /// The input fields worth showing, in order of preference.
    static let detailFields = ["file_path", "path", "pattern", "title", "slug", "query"]
    static let maxLength = 80

    /// e.g. "Read the code: Sources/App.swift", "Whiteboard: update ticket — Fix login".
    public static func approval(toolName: String, input: Data, codeFolder: URL? = nil) -> String {
        let object = (try? JSONSerialization.jsonObject(with: input)) as? [String: Any] ?? [:]
        let detail = detailFields.lazy
            .compactMap { (object[$0] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
            .map { relative($0, to: codeFolder) }
        let line: String
        switch toolName {
        case "Read": line = "Read the code" + (detail.map { ": \($0)" } ?? "")
        case "Grep": line = "Search the code" + (detail.map { ": \($0)" } ?? "")
        case "Glob": line = "Find files in the code" + (detail.map { ": \($0)" } ?? "")
        default:
            let name = humanized(toolName)
            line = (isWhiteboard(toolName) ? "Whiteboard: \(name)" : name) + (detail.map { " — \($0)" } ?? "")
        }
        let flat = line.replacingOccurrences(of: "\n", with: " ")
        return flat.count <= maxLength ? flat : String(flat.prefix(maxLength - 1)) + "…"
    }

    /// The status line while Claude uses the tool.
    public static func activity(toolName: String) -> String {
        switch toolName {
        case "Read", "Grep", "Glob": return "Reading the code…"
        case _ where isWhiteboard(toolName): return "Using Whiteboard…"
        default: return "Using \(humanized(toolName))…"
        }
    }

    static func isWhiteboard(_ toolName: String) -> Bool { toolName.hasPrefix(whiteboardPrefix) }

    static func humanized(_ toolName: String) -> String {
        let bare = isWhiteboard(toolName) ? String(toolName.dropFirst(whiteboardPrefix.count)) : toolName
        return bare.replacingOccurrences(of: "_", with: " ")
    }

    /// A path inside the code folder, shown from the folder; anything else as is.
    static func relative(_ value: String, to folder: URL?) -> String {
        guard let folder else { return value }
        let base = folder.standardizedFileURL.path.hasSuffix("/")
            ? folder.standardizedFileURL.path : folder.standardizedFileURL.path + "/"
        return value.hasPrefix(base) ? String(value.dropFirst(base.count)) : value
    }
}
