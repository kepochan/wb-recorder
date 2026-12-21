import Foundation
import Testing
@testable import RecorderCore

struct ClaudeAccessTests {
    private func tempDir() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("access-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func noAccessIsTodaysLaunch() {
        #expect(ClaudeAccess.none.isEmpty)
        #expect(ClaudeLaunch.arguments(system: "S", access: .none, mcpConfig: nil) == [
            "-p", "--input-format", "stream-json", "--output-format", "stream-json",
            "--verbose", "--include-partial-messages", "--tools", "",
            "--strict-mcp-config", "--setting-sources", "", "--no-session-persistence",
            "--system-prompt", "S",
        ])
    }

    @Test func codeAccessReadsOnlyAndAsksTheHost() {
        let folder = URL(fileURLWithPath: "/Users/someone/code")
        let args = ClaudeLaunch.arguments(system: "S", access: ClaudeAccess(codeFolder: folder, whiteboard: false), mcpConfig: nil)
        func follows(_ flag: String, _ value: String) -> Bool {
            guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return false }
            return args[i + 1] == value
        }
        #expect(follows("--tools", "Read,Grep,Glob"))
        #expect(follows("--permission-prompts", "host"))
        #expect(follows("--permission-prompt-tool", "stdio"))
        #expect(follows("--setting-sources", ""))
        #expect(!follows("--tools", ""))
        #expect(!args.contains("--allowedTools"))
        #expect(!args.contains("--add-dir"))
        #expect(!args.contains(folder.path))
        #expect(!args.contains("--mcp-config"))
    }

    @Test func webAccessAddsTheWebToolsAndAsksTheHost() throws {
        let web = ClaudeAccess(web: true)
        #expect(!web.isEmpty)
        let args = ClaudeLaunch.arguments(system: "S", access: web, mcpConfig: nil)
        let t = try #require(args.firstIndex(of: "--tools"))
        #expect(args[t + 1] == "WebSearch,WebFetch")
        #expect(args.contains("--permission-prompts"))
        #expect(!args.contains("--mcp-config"))
        let both = ClaudeLaunch.arguments(system: "S", access: ClaudeAccess(codeFolder: URL(fileURLWithPath: "/c"), web: true),
                                          mcpConfig: nil)
        let b = try #require(both.firstIndex(of: "--tools"))
        #expect(both[b + 1] == "Read,Grep,Glob,WebSearch,WebFetch")
    }

    @Test func webToolsNeedNoApprovalOnlyWhenWebIsOn() {
        #expect(ClaudeAccess(web: true).isAllowedWithoutAsking(toolName: "WebSearch"))
        #expect(ClaudeAccess(web: true).isAllowedWithoutAsking(toolName: "WebFetch"))
        #expect(!ClaudeAccess(whiteboard: true).isAllowedWithoutAsking(toolName: "WebFetch"))
        #expect(!ClaudeAccess(web: true).refusesOutright(toolName: "WebFetch", input: Data("{}".utf8)))
    }

    @Test func webToolsAreDescribed() {
        let fetch = Data(#"{"url":"https://example.com/a","prompt":"p"}"#.utf8)
        #expect(ToolDescription.approval(toolName: "WebFetch", input: fetch) == "Read a web page: https://example.com/a")
        let search = Data(#"{"query":"swift actors"}"#.utf8)
        #expect(ToolDescription.approval(toolName: "WebSearch", input: search) == "Search the web: swift actors")
        #expect(ToolDescription.activity(toolName: "WebSearch") == "Searching the web…")
        #expect(ToolDescription.activity(toolName: "WebFetch") == "Reading a web page…")
    }

    @Test func whiteboardAccessLoadsOnlyItsConfig() {
        let args = ClaudeLaunch.arguments(system: "S", access: ClaudeAccess(codeFolder: nil, whiteboard: true),
                                          mcpConfig: URL(fileURLWithPath: "/x/mcp.json"))
        let i = args.firstIndex(of: "--mcp-config")
        #expect(i != nil)
        if let i { #expect(args[i + 1] == "/x/mcp.json") }
        #expect(args.contains("--strict-mcp-config"))
        let t = args.firstIndex(of: "--tools")
        if let t { #expect(args[t + 1] == "") }
        #expect(!args.contains("--allowedTools"))
        #expect(args.contains("--permission-prompts"))
        #expect(args.last == "S")
    }

    @Test func noWhiteboardEntryMeansNoWhiteboardAccess() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(WhiteboardMCP.entry(claudeJSON: dir.appendingPathComponent("missing.json")) == nil)
        let bad = dir.appendingPathComponent("bad.json")
        try Data("not json".utf8).write(to: bad)
        #expect(WhiteboardMCP.entry(claudeJSON: bad) == nil)
        let none = dir.appendingPathComponent("none.json")
        try Data(#"{"mcpServers":{"other":{}}}"#.utf8).write(to: none)
        #expect(WhiteboardMCP.entry(claudeJSON: none) == nil)
        let good = dir.appendingPathComponent("good.json")
        try Data(#"{"mcpServers":{"whiteboard":{"type":"stdio","command":"npx","args":["x"],"env":{"K":"v"}}}}"#.utf8).write(to: good)
        let entry = try #require(WhiteboardMCP.entry(claudeJSON: good))
        let obj = try #require(try JSONSerialization.jsonObject(with: entry) as? [String: Any])
        #expect(obj["command"] as? String == "npx")
        #expect(obj["args"] as? [String] == ["x"])
        #expect((obj["env"] as? [String: String]) == ["K": "v"])
    }

    @Test func theConfigFileIsOwnerOnly() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let folder = dir.appendingPathComponent("Live")
        let url = folder.appendingPathComponent("mcp.json")
        let entry = Data(#"{"type":"stdio","command":"npx","env":{"K":"v"}}"#.utf8)
        try WhiteboardMCP.writeConfig(entry, to: url)
        func mode(_ u: URL) throws -> Int {
            (try FileManager.default.attributesOfItem(atPath: u.path)[.posixPermissions] as? Int) ?? -1
        }
        #expect(try mode(url) == 0o600)
        #expect(try mode(folder) == 0o700)
        let root = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let servers = try #require(root["mcpServers"] as? [String: Any])
        let wb = try #require(servers["whiteboard"] as? [String: Any])
        #expect(wb["command"] as? String == "npx")
        #expect((wb["env"] as? [String: String]) == ["K": "v"])
        // rewriting keeps the modes
        try WhiteboardMCP.writeConfig(entry, to: url)
        #expect(try mode(url) == 0o600)
    }

    @Test func defaultLocationsSitInTheLiveFolder() {
        #expect(WhiteboardMCP.defaultConfigURL.lastPathComponent == "mcp.json")
        #expect(ClaudeLaunch.emptyWorkingDirectory.lastPathComponent == "claude-cwd")
        #expect(WhiteboardMCP.defaultConfigURL.deletingLastPathComponent()
                == LiveMeetingFile.liveFolder)
    }
    @Test func approvalLinesNameTheToolAndItsTarget() {
        let folder = URL(fileURLWithPath: "/Users/someone/code")
        func json(_ o: [String: Any]) -> Data { try! JSONSerialization.data(withJSONObject: o) }
        #expect(ToolDescription.approval(toolName: "Read", input: json(["file_path": "/Users/someone/code/Sources/App.swift"]),
                                         codeFolder: folder) == "Read the code: Sources/App.swift")
        #expect(ToolDescription.approval(toolName: "Grep", input: json(["pattern": "func start", "path": "/elsewhere"]),
                                         codeFolder: folder) == "Search the code: /elsewhere")
        #expect(ToolDescription.approval(toolName: "Glob", input: json([:])) == "Find files in the code")
        #expect(ToolDescription.approval(toolName: "mcp__whiteboard__update_ticket",
                                         input: json(["id": "u-1", "title": "Fix login"])) == "Whiteboard: update ticket — Fix login")
        #expect(ToolDescription.approval(toolName: "mcp__whiteboard__list_workspaces", input: Data("not json".utf8))
                == "Whiteboard: list workspaces")
        let long = ToolDescription.approval(toolName: "mcp__whiteboard__create_ticket",
                                            input: json(["title": String(repeating: "x", count: 200) + "END"]))
        #expect(long.count == 80)
        #expect(long.contains("…"))
        #expect(long.hasPrefix("Whiteboard: create ticket"))
        #expect(long.hasSuffix("END"))
    }

    @Test func approvalPathsAreStandardizedAndCutInTheMiddle() {
        let folder = URL(fileURLWithPath: "/Users/someone/code")
        func json(_ o: [String: Any]) -> Data { try! JSONSerialization.data(withJSONObject: o) }
        // `..` cannot pass for a path in the folder.
        #expect(ToolDescription.approval(toolName: "Read", input: json(["file_path": "/Users/someone/code/../secrets/key.pem"]),
                                         codeFolder: folder) == "Read the code: /Users/someone/secrets/key.pem")
        #expect(ToolDescription.approval(toolName: "Read", input: json(["file_path": "/Users/someone/code/./Sources//App.swift"]),
                                         codeFolder: folder) == "Read the code: Sources/App.swift")
        let deep = "/Users/someone/code/" + Array(repeating: "very-long-directory-name", count: 6).joined(separator: "/")
            + "/Important.swift"
        let input = json(["file_path": deep])
        let short = ToolDescription.approval(toolName: "Read", input: input, codeFolder: folder)
        #expect(short.count == 80)
        #expect(short.hasPrefix("Read the code: very-long"))
        #expect(short.hasSuffix("/Important.swift"))
        #expect(short.contains("…"))
        let full = ToolDescription.approval(toolName: "Read", input: input, codeFolder: folder, truncated: false)
        #expect(full == "Read the code: " + String(deep.dropFirst("/Users/someone/code/".count)))
        #expect(!full.contains("…"))
    }

    // MARK: - Confinement to the code folder

    /// A temp tree: base/repo (with a file), base/repo2, base/outside, and
    /// base/repo/escape -> base/outside.
    private func codeTree() throws -> (base: URL, access: ClaudeAccess) {
        let fm = FileManager.default
        let base = try tempDir()
        for name in ["repo/Sources", "repo2", "outside"] {
            try fm.createDirectory(at: base.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        try Data("x".utf8).write(to: base.appendingPathComponent("repo/Sources/App.swift"))
        try Data("secret".utf8).write(to: base.appendingPathComponent("outside/key.pem"))
        try fm.createSymbolicLink(at: base.appendingPathComponent("repo/escape"),
                                  withDestinationURL: base.appendingPathComponent("outside"))
        return (base, ClaudeAccess(codeFolder: base.appendingPathComponent("repo")))
    }

    @Test func pathsInsideTheCodeFolderAreInside() throws {
        let (base, access) = try codeTree()
        defer { try? FileManager.default.removeItem(at: base) }
        let repo = base.appendingPathComponent("repo").path
        #expect(access.isInsideCodeFolder(repo))
        #expect(access.isInsideCodeFolder(repo + "/"))
        #expect(access.isInsideCodeFolder(repo + "/Sources/App.swift"))
        #expect(access.isInsideCodeFolder(repo + "/./Sources/../Sources/App.swift"))
        // Not created yet: still inside.
        #expect(access.isInsideCodeFolder(repo + "/Sources/New.swift"))
        // Through /private: the temp folder's own symlink resolves on both sides.
        let resolvedRepo = try #require(ClaudeAccess.resolved(repo))
        #expect(access.isInsideCodeFolder(resolvedRepo + "/Sources/App.swift"))
    }

    @Test func dotDotEscapesAreOutside() throws {
        let (base, access) = try codeTree()
        defer { try? FileManager.default.removeItem(at: base) }
        let repo = base.appendingPathComponent("repo").path
        #expect(!access.isInsideCodeFolder(repo + "/../outside/key.pem"))
        #expect(!access.isInsideCodeFolder(repo + "/Sources/../../outside/key.pem"))
        #expect(!access.isInsideCodeFolder(repo + "/missing/../../outside"))
    }

    @Test func symlinkEscapesAreOutside() throws {
        let (base, access) = try codeTree()
        defer { try? FileManager.default.removeItem(at: base) }
        let repo = base.appendingPathComponent("repo").path
        #expect(!access.isInsideCodeFolder(repo + "/escape"))
        #expect(!access.isInsideCodeFolder(repo + "/escape/key.pem"))
        #expect(!access.isInsideCodeFolder(repo + "/escape/not-there.txt"))
        // `..` after a symlink climbs from the link's target, as the system does.
        #expect(!access.isInsideCodeFolder(repo + "/escape/../outside/key.pem"))
    }

    @Test func aSiblingWithTheSamePrefixIsOutside() throws {
        let (base, access) = try codeTree()
        defer { try? FileManager.default.removeItem(at: base) }
        #expect(!access.isInsideCodeFolder(base.appendingPathComponent("repo2").path))
        #expect(!access.isInsideCodeFolder(base.appendingPathComponent("repo2/file").path))
        let plain = ClaudeAccess(codeFolder: URL(fileURLWithPath: "/x/repo"))
        #expect(plain.isInsideCodeFolder("/x/repo/a.swift"))
        #expect(!plain.isInsideCodeFolder("/x/repo2/a.swift"))
        #expect(!plain.isInsideCodeFolder("/x/repo2"))
    }

    @Test func relativePathsAndNoFolderAreOutside() {
        let access = ClaudeAccess(codeFolder: URL(fileURLWithPath: "/x/repo"))
        #expect(!access.isInsideCodeFolder("Sources/App.swift"))
        #expect(!access.isInsideCodeFolder("./a.swift"))
        #expect(!access.isInsideCodeFolder("~/x/repo/a.swift"))
        #expect(!access.isInsideCodeFolder(""))
        #expect(!ClaudeAccess(whiteboard: true).isInsideCodeFolder("/x/repo/a.swift"))
    }

    @Test func codeToolsOutsideTheFolderAreRefusedOutright() throws {
        let (base, access) = try codeTree()
        defer { try? FileManager.default.removeItem(at: base) }
        func json(_ o: [String: Any]) -> Data { try! JSONSerialization.data(withJSONObject: o) }
        let repo = base.appendingPathComponent("repo").path
        let outside = base.appendingPathComponent("outside").path
        // Inside: goes to the user.
        #expect(!access.refusesOutright(toolName: "Read", input: json(["file_path": repo + "/Sources/App.swift"])))
        #expect(!access.refusesOutright(toolName: "Grep", input: json(["pattern": "func ../x", "path": repo])))
        #expect(!access.refusesOutright(toolName: "Glob", input: json(["pattern": "**/*.swift", "path": repo])))
        #expect(!access.refusesOutright(toolName: "Glob", input: json(["pattern": repo + "/**/*.swift", "path": repo])))
        // Outside, escaping, or no absolute target: refused.
        #expect(access.refusesOutright(toolName: "Read", input: json(["file_path": outside + "/key.pem"])))
        #expect(access.refusesOutright(toolName: "Read", input: json(["file_path": repo + "/escape/key.pem"])))
        #expect(access.refusesOutright(toolName: "Read", input: json(["path": repo + "/Sources/App.swift"])))
        #expect(access.refusesOutright(toolName: "Read", input: json(["file_path": "Sources/App.swift"])))
        #expect(access.refusesOutright(toolName: "Grep", input: json(["pattern": "x"])))
        #expect(access.refusesOutright(toolName: "Grep", input: json(["pattern": "x", "path": outside])))
        #expect(access.refusesOutright(toolName: "Grep", input: json(["pattern": "x", "path": repo, "glob": "../outside/*"])))
        #expect(access.refusesOutright(toolName: "Glob", input: json(["pattern": "*.pem"])))
        // No path, absolute pattern: judged by the pattern.
        #expect(!access.refusesOutright(toolName: "Glob", input: json(["pattern": repo + "/**/*.swift"])))
        #expect(access.refusesOutright(toolName: "Glob", input: json(["pattern": outside + "/*.pem"])))
        #expect(access.refusesOutright(toolName: "Glob", input: json(["pattern": repo + "/escape/*.pem"])))
        #expect(access.refusesOutright(toolName: "Glob", input: json(["pattern": repo + "/../outside/*"])))
        #expect(access.outsideFolderMessage.contains("path=" + base.appendingPathComponent("repo").standardizedFileURL.path))
        #expect(access.refusesOutright(toolName: "Glob", input: json(["pattern": "../outside/*", "path": repo])))
        #expect(access.refusesOutright(toolName: "Glob", input: json(["pattern": outside + "/*", "path": repo])))
        #expect(access.refusesOutright(toolName: "Read", input: Data("not json".utf8)))
        // No code access at all: a code tool is refused.
        #expect(ClaudeAccess(whiteboard: true).refusesOutright(toolName: "Read",
                                                               input: json(["file_path": repo + "/Sources/App.swift"])))
        // Whiteboard tools go to the user.
        #expect(!access.refusesOutright(toolName: "mcp__whiteboard__read_ticket", input: json(["id": "1"])))
    }

    @Test func activityLinesSayWhatClaudeIsDoing() {
        #expect(ToolDescription.activity(toolName: "Read") == "Reading the code…")
        #expect(ToolDescription.activity(toolName: "Glob") == "Reading the code…")
        #expect(ToolDescription.activity(toolName: "mcp__whiteboard__read_ticket") == "Using Whiteboard…")
        #expect(ToolDescription.activity(toolName: "TodoWrite") == "Using TodoWrite…")
    }

    @Test func turningAnAccessOnIsTheConsentForReading() {
        let both = ClaudeAccess(codeFolder: URL(fileURLWithPath: "/x/repo"), whiteboard: true)
        for tool in ["Read", "Grep", "Glob", "mcp__whiteboard__read_ticket", "mcp__whiteboard__list_tickets",
                     "mcp__whiteboard__kb_search_and_read", "mcp__whiteboard__get_workspace",
                     "mcp__whiteboard__find_artifact", "mcp__whiteboard__set_workspace"] {
            #expect(both.isAllowedWithoutAsking(toolName: tool), "\(tool)")
        }
        // Writes and anything else still ask.
        for tool in ["mcp__whiteboard__update_ticket", "mcp__whiteboard__create_note", "mcp__whiteboard__delete_ticket",
                     "mcp__whiteboard__bulk_update_tickets", "mcp__other__read_x", "Bash", "Edit"] {
            #expect(!both.isAllowedWithoutAsking(toolName: tool), "\(tool)")
        }
        // Each access only covers its own reads.
        let codeOnly = ClaudeAccess(codeFolder: URL(fileURLWithPath: "/x/repo"), whiteboard: false)
        #expect(codeOnly.isAllowedWithoutAsking(toolName: "Read"))
        #expect(!codeOnly.isAllowedWithoutAsking(toolName: "mcp__whiteboard__read_ticket"))
        let whiteboardOnly = ClaudeAccess(codeFolder: nil, whiteboard: true)
        #expect(!whiteboardOnly.isAllowedWithoutAsking(toolName: "Read"))
        #expect(whiteboardOnly.isAllowedWithoutAsking(toolName: "mcp__whiteboard__read_note"))
    }
}
