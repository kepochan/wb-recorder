import Foundation

/// What the live assistant may reach during one meeting.
public struct ClaudeAccess: Equatable, Sendable {
    public var codeFolder: URL?
    public var whiteboard: Bool
    /// WebSearch and WebFetch, with no approval. Always on for Claude on this
    /// Mac (the user's choice: full freedom on the web), never for the API.
    public var web: Bool

    public init(codeFolder: URL? = nil, whiteboard: Bool = false, web: Bool = false) {
        self.codeFolder = codeFolder
        self.whiteboard = whiteboard
        self.web = web
    }

    public static let none = ClaudeAccess()
    public var isEmpty: Bool { codeFolder == nil && !whiteboard && !web }

    static let codeTools: Set<String> = ["Read", "Grep", "Glob"]
    static let webTools: Set<String> = ["WebSearch", "WebFetch"]

    /// The `--tools` value: built-in tools only; Whiteboard comes from its MCP config.
    var builtInTools: String {
        ((codeFolder == nil ? [] : ["Read", "Grep", "Glob"]) + (web ? ["WebSearch", "WebFetch"] : []))
            .joined(separator: ",")
    }

    /// True when a tool request must be denied without asking the user: a
    /// Read, Grep or Glob that reaches outside the code folder (or names no
    /// absolute target: Claude's working folder is empty, so a missing or
    /// relative path finds nothing useful there). Other tools go to approval.
    /// Allowed without asking the user: turning an access on is the consent.
    /// Code reads (Read, Grep, Glob) once Code is on — `refusesOutright`
    /// still keeps them inside the folder —, Whiteboard reads once
    /// Whiteboard is on, and WebSearch/WebFetch whenever web is on (always,
    /// for Claude on this Mac). Whiteboard writes still go through Approve/Deny.
    public func isAllowedWithoutAsking(toolName: String) -> Bool {
        if Self.codeTools.contains(toolName) { return codeFolder != nil }
        if Self.webTools.contains(toolName) { return web }
        let prefix = "mcp__whiteboard__"
        guard whiteboard, toolName.hasPrefix(prefix) else { return false }
        let tool = String(toolName.dropFirst(prefix.count))
        return Self.whiteboardReadPrefixes.contains { tool.hasPrefix($0) }
            || Self.whiteboardReadTools.contains(tool)
    }

    /// Whiteboard tools that only read (or pick the workspace to read from).
    static let whiteboardReadPrefixes = ["read_", "list_", "get_", "find_", "kb_", "check_"]
    static let whiteboardReadTools: Set<String> = ["set_workspace", "capability_map", "capability_diff", "sheet_history"]

    public func refusesOutright(toolName: String, input: Data) -> Bool {
        guard Self.codeTools.contains(toolName) else { return false }
        let object = (try? JSONSerialization.jsonObject(with: input)) as? [String: Any] ?? [:]
        var target = object[toolName == "Read" ? "file_path" : "path"] as? String
        // A Glob with no path but an absolute pattern searches from the pattern.
        if target == nil, toolName == "Glob", let pattern = object["pattern"] as? String, pattern.hasPrefix("/") {
            target = pattern
        }
        guard let target, isInsideCodeFolder(target) else { return true }
        // A glob filter could climb out of the folder or name another one.
        for key in ["pattern", "glob"] where !(toolName == "Grep" && key == "pattern") {
            guard let filter = object[key] as? String else { continue }
            if filter.split(separator: "/").contains("..") { return true }
            if filter.hasPrefix("/") || filter.hasPrefix("~"), !isInsideCodeFolder(filter) { return true }
        }
        return false
    }

    /// What Claude is told when `refusesOutright` denies a code tool.
    public var outsideFolderMessage: String {
        guard let folder = codeFolder?.standardizedFileURL.path else {
            return "No code folder is shared in this meeting."
        }
        return "Outside the code folder. Use absolute paths under \(folder), and pass path=\(folder) to Grep and Glob."
    }

    /// True when `path` (absolute) is the code folder or lies inside it,
    /// symlinks resolved on both sides. Relative paths and paths whose
    /// missing tail still climbs with `..` are never inside.
    public func isInsideCodeFolder(_ path: String) -> Bool {
        guard let codeFolder, let folder = Self.resolved(codeFolder.path),
              let target = Self.resolved(path) else { return false }
        let base = folder.hasSuffix("/") ? folder : folder + "/"
        return target == folder || target.hasPrefix(base)
    }

    /// `path` as the system would open it: the longest existing prefix goes
    /// through realpath (symlinks and `..` resolved in that order), the
    /// missing rest is appended. nil for a relative path, or a missing tail
    /// with `..` (it could climb through a symlink not created yet).
    static func resolved(_ path: String) -> String? {
        guard path.hasPrefix("/") else { return nil }
        let parts = path.split(separator: "/").map(String.init)
        for count in stride(from: parts.count, through: 0, by: -1) {
            let head = "/" + parts.prefix(count).joined(separator: "/")
            guard let real = realpath(head, nil) else { continue }
            defer { free(real) }
            let tail = parts.dropFirst(count).filter { $0 != "." }
            if tail.contains("..") { return nil }
            let base = String(cString: real)
            if tail.isEmpty { return base }
            return (base.hasSuffix("/") ? base : base + "/") + tail.joined(separator: "/")
        }
        return nil
    }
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
                    "--tools", access.builtInTools,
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
    /// Paths are standardized; a long line is cut in the middle so the file
    /// name stays visible. `truncated: false` gives the whole line (help text).
    public static func approval(toolName: String, input: Data, codeFolder: URL? = nil,
                                truncated: Bool = true) -> String {
        let object = (try? JSONSerialization.jsonObject(with: input)) as? [String: Any] ?? [:]
        let detail = detailFields.lazy
            .compactMap { (object[$0] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
            .map { relative(standardized($0), to: codeFolder) }
        let line: String
        switch toolName {
        case "Read": line = "Read the code" + (detail.map { ": \($0)" } ?? "")
        case "Grep": line = "Search the code" + (detail.map { ": \($0)" } ?? "")
        case "Glob": line = "Find files in the code" + (detail.map { ": \($0)" } ?? "")
        case "WebSearch": line = "Search the web" + (detail.map { ": \($0)" } ?? "")
        case "WebFetch": line = "Read a web page" + ((object["url"] as? String).map { ": \($0)" } ?? "")
        default:
            let name = humanized(toolName)
            line = (isWhiteboard(toolName) ? "Whiteboard: \(name)" : name) + (detail.map { " — \($0)" } ?? "")
        }
        let flat = line.replacingOccurrences(of: "\n", with: " ")
        guard truncated, flat.count > maxLength else { return flat }
        let head = (maxLength - 1) * 2 / 5
        let tail = maxLength - 1 - head
        return String(flat.prefix(head)) + "…" + String(flat.suffix(tail))
    }

    /// An absolute path without `.`, `..` or doubled slashes; anything else as is.
    static func standardized(_ value: String) -> String {
        value.hasPrefix("/") ? URL(fileURLWithPath: value).standardizedFileURL.path : value
    }

    /// The status line while Claude uses the tool.
    public static func activity(toolName: String) -> String {
        switch toolName {
        case "Read", "Grep", "Glob": return "Reading the code…"
        case "WebSearch": return "Searching the web…"
        case "WebFetch": return "Reading a web page…"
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
