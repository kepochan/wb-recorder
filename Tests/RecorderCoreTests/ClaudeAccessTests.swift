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
                == LiveMeetingFile.defaultURL.deletingLastPathComponent())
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
                                            input: json(["title": String(repeating: "x", count: 200)]))
        #expect(long.count == 80)
        #expect(long.hasSuffix("…"))
    }

    @Test func activityLinesSayWhatClaudeIsDoing() {
        #expect(ToolDescription.activity(toolName: "Read") == "Reading the code…")
        #expect(ToolDescription.activity(toolName: "Glob") == "Reading the code…")
        #expect(ToolDescription.activity(toolName: "mcp__whiteboard__read_ticket") == "Using Whiteboard…")
        #expect(ToolDescription.activity(toolName: "WebSearch") == "Using WebSearch…")
    }
}
