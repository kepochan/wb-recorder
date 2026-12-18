import Foundation
import Testing
@testable import RecorderCore

struct ClaudeCodeSessionTests {
    /// A wrapper that runs the fake claude in `mode`, whatever flags it gets.
    func fakeClaude(_ mode: String) throws -> URL {
        let script = try #require(Bundle.module.url(forResource: "fake_claude", withExtension: "sh"))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let wrapper = dir.appendingPathComponent("claude")
        try "#!/bin/sh\nexec '\(script.path)' \(mode) \"$@\"\n".write(to: wrapper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper.path)
        return wrapper
    }

    func collect(_ stream: AsyncThrowingStream<String, Error>) async throws -> [String] {
        var out: [String] = []
        for try await piece in stream { out.append(piece) }
        return out
    }

    @Test func parsesTextDeltasUntilResult() async throws {
        let session = ClaudeCodeSession(executable: try fakeClaude("echo"))
        try await session.start(system: "sys")
        defer { session.stop() }
        #expect(try await collect(session.send("hello")) == ["« Attention", ", une filiale…"])
        // The process stays open for the next request.
        #expect(try await collect(session.send("again")) == ["« Attention", ", une filiale…"])
    }

    @Test func launchesWithTheExactFlags() async throws {
        let session = ClaudeCodeSession(executable: try fakeClaude("args"))
        try await session.start(system: "be brief")
        defer { session.stop() }
        let text = try await collect(session.send("x")).joined()
        #expect(text.contains("-p --input-format stream-json --output-format stream-json --verbose --include-partial-messages --tools"))
        #expect(text.contains("--strict-mcp-config --setting-sources"))
        // Meeting transcripts must not land in ~/.claude/projects (`claude --resume`).
        #expect(text.contains("--no-session-persistence"))
        #expect(text.hasSuffix("--system-prompt be brief"))
    }

    @Test func aDeadClaudeProcessFailsTheRequestAndTheSession() async throws {
        let session = ClaudeCodeSession(executable: try fakeClaude("die"))
        try await session.start(system: "sys")
        defer { session.stop() }
        await #expect(throws: LLMError.processDied) { try await collect(session.send("hi")) }
        await #expect(throws: LLMError.processDied) { try await collect(session.send("again")) }
    }

    @Test func aStopBeforeTheStartFinishesLeavesNoClaudeRunning() async throws {
        // The recording can stop while `start` is still on its way; the child
        // it spawns afterwards must not outlive the session.
        let session = ClaudeCodeSession(executable: try fakeClaude("echo"))
        session.stop()
        await #expect(throws: LLMError.processDied) { try await session.start(system: "sys") }
        #expect(!session.isChildRunning)
    }

    @Test func aMissingClaudeBinaryFailsFast() async throws {
        let session = ClaudeCodeSession(executable: URL(fileURLWithPath: "/nonexistent/claude"))
        let began = Date()
        await #expect(throws: LLMError.notInstalled) { try await session.start(system: "sys") }
        #expect(Date().timeIntervalSince(began) < 1)
    }

    @Test func aLoginErrorInTheResultIsNotLoggedIn() async throws {
        let session = ClaudeCodeSession(executable: try fakeClaude("login"))
        try await session.start(system: "sys")
        defer { session.stop() }
        await #expect(throws: LLMError.notLoggedIn) { try await collect(session.send("hi")) }
    }

    @Test func aSecondRequestWhileOneIsInFlightIsRejected() async throws {
        let session = ClaudeCodeSession(executable: try fakeClaude("slow"))
        try await session.start(system: "sys")
        defer { session.stop() }
        let first = session.send("one")
        await #expect(throws: LLMError.badResponse) { try await collect(session.send("two")) }
        #expect(try await collect(first) == ["a"])
    }

    @Test func theFlagsNeverPersistTheSession() {
        #expect(ClaudeCodeSession.arguments(system: "s") == [
            "-p", "--input-format", "stream-json", "--output-format", "stream-json",
            "--verbose", "--include-partial-messages", "--tools", "",
            "--strict-mcp-config", "--setting-sources", "", "--no-session-persistence",
            "--system-prompt", "s",
        ])
    }

    @Test func aStalledTurnTimesOutThroughTheIdleGuard() async throws {
        let session = ClaudeCodeSession(executable: try fakeClaude("stall"))
        try await session.start(system: "sys")
        defer { session.stop() }
        let began = Date()
        var got: [String] = []
        await #expect(throws: LLMError.timedOut) {
            // 6 s of idle: under a loaded parallel run the fake claude can take
            // several seconds to start and send its one delta.
            for try await piece in LLMIdleTimeout.guarding(session.send("hi"), idle: 6) { got.append(piece) }
        }
        #expect(got == ["a"])
        #expect(Date().timeIntervalSince(began) < 20)
    }

    @Test func eventParsing() {
        let ignored = Data(#"{"type":"assistant","message":{}}"#.utf8)
        #expect(ClaudeCodeSession.event(from: ignored) == nil)
        let failure = Data(#"{"type":"result","is_error":true,"result":"boom"}"#.utf8)
        #expect(ClaudeCodeSession.event(from: failure) == .result(error: .badResponse))
    }
}

extension ClaudeCodeSessionTests {
    @Test func aTurnRightAfterTheLastOneKeepsItsStream() async throws {
        let session = ClaudeCodeSession(executable: try fakeClaude("echo"))
        try await session.start(system: "sys")
        defer { session.stop() }
        for _ in 0..<200 {
            #expect(try await collect(session.send("x")) == ["« Attention", ", une filiale…"])
        }
    }

    @Test func theChildFindsToolsInTheSearchDirectories() async throws {
        let dir = URL(fileURLWithPath: "/opt/fake-claude-bin")
        let session = ClaudeCodeSession(executable: try fakeClaude("path"), searchDirectories: [dir])
        try await session.start(system: "sys")
        defer { session.stop() }
        let path = try await collect(session.send("x")).joined()
        #expect(path.hasPrefix("/opt/fake-claude-bin:"))
    }
}

/// The stdio control protocol (`--permission-prompt-tool stdio`), against the
/// fake claude's `control` mode, which logs every stdin line to a file.
struct ClaudeCodeSessionControlTests {
    let base = ClaudeCodeSessionTests()
    let log = FileManager.default.temporaryDirectory.appendingPathComponent("control-\(UUID().uuidString).log")

    /// Never the real Live folder: an access-on session runs in a temp dir.
    let cwd = FileManager.default.temporaryDirectory.appendingPathComponent("control-cwd-\(UUID().uuidString)")

    func session(access: ClaudeAccess = .none) throws -> ClaudeCodeSession {
        ClaudeCodeSession(executable: try base.fakeClaude("control '\(log.path)'"), access: access,
                          searchDirectories: [], workingDirectory: cwd)
    }

    /// The JSON objects the fake received, in order.
    func received() throws -> [[String: Any]] {
        let text = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
        return try text.split(separator: "\n").map {
            try #require(try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
        }
    }

    func controlResponses() throws -> [[String: Any]] {
        try received().filter { $0["type"] as? String == "control_response" }
            .compactMap { $0["response"] as? [String: Any] }
    }

    func controlRequests() throws -> [[String: Any]] {
        try received().filter { $0["type"] as? String == "control_request" }
            .compactMap { $0["request"] as? [String: Any] }
    }

    func waitFor(_ condition: () throws -> Bool) async throws {
        for _ in 0..<100 where !(try condition()) { try await Task.sleep(nanoseconds: 50_000_000) }
    }

    @Test func aToolRequestReachesTheHostAndAllowGoesBack() async throws {
        let session = try session()
        let requests = Box<ToolRequest>(), uses = Box<String>()
        session.onToolUse = { uses.append($0) }
        session.onToolRequest = { request in
            requests.append(request)
            DispatchQueue.global().async { session.respond(to: request.id, allow: true) }
        }
        try await session.start(system: "sys")
        defer { session.stop() }
        let text = try await base.collect(session.send("tool")).joined()
        #expect(text == "done")
        #expect(uses.values == ["Read"])
        let request = try #require(requests.values.first)
        #expect(requests.values.count == 1)
        #expect(request.id == "req-1")
        #expect(request.toolName == "Read")
        let input = try JSONSerialization.jsonObject(with: request.input) as? [String: String]
        #expect(input == ["file_path": "/tmp/x.swift"])

        let response = try #require(try controlResponses().first)
        #expect(response["subtype"] as? String == "success")
        #expect(response["request_id"] as? String == "req-1")
        let decision = try #require(response["response"] as? [String: Any])
        #expect(decision["behavior"] as? String == "allow")
        #expect(decision["updatedInput"] as? [String: String] == ["file_path": "/tmp/x.swift"])
        // Answering twice (or an unknown id) sends nothing.
        session.respond(to: "req-1", allow: false)
        session.respond(to: "nope", allow: true)
        #expect(try await base.collect(session.send("again")) == ["ok"])
        #expect(try controlResponses().count == 1)
    }

    @Test func denyGoesBackWithAMessage() async throws {
        let session = try session()
        session.onToolRequest = { request in
            DispatchQueue.global().async { session.respond(to: request.id, allow: false) }
        }
        try await session.start(system: "sys")
        defer { session.stop() }
        #expect(try await base.collect(session.send("tool")).joined() == "done")
        let response = try #require(try controlResponses().first)
        #expect(response["request_id"] as? String == "req-1")
        let decision = try #require(response["response"] as? [String: Any])
        #expect(decision["behavior"] as? String == "deny")
        #expect(!((decision["message"] as? String) ?? "").isEmpty)
        #expect(decision["updatedInput"] == nil)
    }

    @Test func aDenyCanSayWhy() async throws {
        let session = try session()
        session.onToolRequest = { request in
            DispatchQueue.global().async { session.respond(to: request.id, allow: false, message: "Outside the code folder.") }
        }
        try await session.start(system: "sys")
        defer { session.stop() }
        #expect(try await base.collect(session.send("tool")).joined() == "done")
        let response = try #require(try controlResponses().first)
        let decision = try #require(response["response"] as? [String: Any])
        #expect(decision["behavior"] as? String == "deny")
        #expect(decision["message"] as? String == "Outside the code folder.")
    }

    @Test func anInterruptedTurnEndsAsStopped() async throws {
        let session = try session()
        try await session.start(system: "sys")
        defer { session.stop() }
        var got: [String] = []
        await #expect(throws: LLMError.interrupted) {
            for try await piece in session.send("hold") {
                got.append(piece)
                session.interrupt()
            }
        }
        #expect(got == ["a"])
        let interrupt = try #require(try received().last)
        #expect(interrupt["type"] as? String == "control_request")
        #expect((interrupt["request_id"] as? String)?.hasPrefix("wbr-") == true)
        #expect((interrupt["request"] as? [String: Any])?["subtype"] as? String == "interrupt")
        // The session stays usable.
        #expect(try await base.collect(session.send("next")) == ["ok"])
        // No turn in flight: nothing is sent.
        session.interrupt()
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(try controlRequests().count == 1)
    }

    @Test func stopWhileWaitingForApprovalDeniesAndEnds() async throws {
        let session = try session()
        let asked = Box<ToolRequest>()
        session.onToolRequest = { asked.append($0) }
        try await session.start(system: "sys")
        defer { session.stop() }
        let stream = session.send("toolhold")
        try await waitFor { !asked.values.isEmpty }
        session.interrupt()
        await #expect(throws: LLMError.interrupted) { try await base.collect(stream) }
        let lines = try received().filter { $0["type"] as? String != "user" }
        #expect(lines.count == 2)
        let deny = try #require(lines.first?["response"] as? [String: Any])
        #expect(deny["request_id"] as? String == "req-1")
        #expect((deny["response"] as? [String: Any])?["behavior"] as? String == "deny")
        #expect((lines.last?["request"] as? [String: Any])?["subtype"] as? String == "interrupt")
        // The request is answered: a late Deny/Allow from the app sends nothing.
        session.respond(to: "req-1", allow: true)
        #expect(try await base.collect(session.send("next")) == ["ok"])
        #expect(try controlResponses().count == 1)
    }

    @Test func aPendingApprovalKeepsTheTurnAlive() async throws {
        let session = try session()
        session.onToolRequest = { request in
            DispatchQueue.global().asyncAfter(deadline: .now() + 3) { session.respond(to: request.id, allow: true) }
        }
        try await session.start(system: "sys")
        defer { session.stop() }
        // Warm up first: under a loaded suite the child can take over 1 s to start.
        #expect(try await base.collect(session.send("hi")) == ["ok"])
        let pieces = try await base.collect(LLMIdleTimeout.guarding(session.send("tool"), idle: 1))
        #expect(pieces.filter { !$0.isEmpty } == ["done"])
        #expect(pieces.contains(""))
    }

    @Test func initializeIsSentFirstWhenAnAccessIsOn() async throws {
        let session = try session(access: ClaudeAccess(whiteboard: true))
        try await session.start(system: "sys")
        defer { session.stop() }
        #expect(try await base.collect(session.send("hi")) == ["ok"])
        let lines = try received()
        let first = try #require(lines.first)
        #expect(first["type"] as? String == "control_request")
        #expect((first["request_id"] as? String)?.hasPrefix("wbr-") == true)
        let request = try #require(first["request"] as? [String: Any])
        #expect(request["subtype"] as? String == "initialize")
        #expect(request.keys.contains("hooks") && request["hooks"] is NSNull)
        #expect(lines.count == 2)
        #expect(lines.last?["type"] as? String == "user")
    }

    @Test func noControlMessagesWithoutAccess() async throws {
        let session = try session()
        try await session.start(system: "sys")
        defer { session.stop() }
        #expect(try await base.collect(session.send("hi")) == ["ok"])
        let lines = try received()
        #expect(lines.count == 1)
        #expect(lines.first?["type"] as? String == "user")
    }

    @Test func aRequestWithNoTurnInFlightIsDeniedAtOnce() async throws {
        let session = try session()
        let asked = Box<ToolRequest>()
        session.onToolRequest = { asked.append($0) }
        try await session.start(system: "sys")
        defer { session.stop() }
        #expect(try await base.collect(session.send("stray")) == ["ok"])
        try await waitFor { try !controlResponses().isEmpty }
        let response = try #require(try controlResponses().first)
        #expect(response["request_id"] as? String == "req-2")
        #expect((response["response"] as? [String: Any])?["behavior"] as? String == "deny")
        #expect(asked.values.isEmpty)
        // Not kept as pending: a late Allow sends nothing.
        session.respond(to: "req-2", allow: true)
        #expect(try await base.collect(session.send("next")) == ["ok"])
        #expect(try controlResponses().count == 1)
    }

    @Test func anAccessOnSessionRunsInTheGivenFolder() async throws {
        let session = try session(access: ClaudeAccess(whiteboard: true))
        try await session.start(system: "sys")
        defer { session.stop() }
        #expect(try await base.collect(session.send("hi")) == ["ok"])
        #expect(FileManager.default.fileExists(atPath: cwd.path))
    }

    @Test func theInterruptSubtypeIsKnownWhateverIsError() {
        let flagged = Data(#"{"type":"result","subtype":"error_during_execution","is_error":true,"result":"None"}"#.utf8)
        #expect(ClaudeCodeSession.event(from: flagged) == .executionError(.badResponse))
        let unflagged = Data(#"{"type":"result","subtype":"error_during_execution","is_error":false,"result":"None"}"#.utf8)
        #expect(ClaudeCodeSession.event(from: unflagged) == .executionError(.badResponse))
    }

    @Test func toolEventParsing() {
        let start = Data(#"{"type":"stream_event","event":{"type":"content_block_start","content_block":{"type":"tool_use","name":"Grep"}}}"#.utf8)
        #expect(ClaudeCodeSession.event(from: start) == .toolUse("Grep"))
        let text = Data(#"{"type":"stream_event","event":{"type":"content_block_start","content_block":{"type":"text"}}}"#.utf8)
        #expect(ClaudeCodeSession.event(from: text) == nil)
        let ack = Data(#"{"type":"control_response","response":{"subtype":"success","request_id":"wbr-1"}}"#.utf8)
        #expect(ClaudeCodeSession.event(from: ack) == nil)
    }
}

private final class Box<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Value] = []
    func append(_ value: Value) { lock.withLock { items.append(value) } }
    var values: [Value] { lock.withLock { items } }
}
