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
            for try await piece in LLMIdleTimeout.guarding(session.send("hi"), idle: 3) { got.append(piece) }
        }
        #expect(got == ["a"])
        #expect(Date().timeIntervalSince(began) < 10)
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
