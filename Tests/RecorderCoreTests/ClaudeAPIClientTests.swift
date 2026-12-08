import Foundation
import Testing
@testable import RecorderCore

struct ClaudeAPIClientTests {
    private func sse(_ pieces: [String]) -> String {
        var out = "event: message_start\ndata: {\"type\":\"message_start\"}\n\n"
        for piece in pieces {
            out += "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"\(piece)\"}}\n\n"
        }
        out += "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n"
        return out
    }

    private func collect(_ stream: AsyncThrowingStream<String, Error>) async throws -> [String] {
        var out: [String] = []
        for try await piece in stream { out.append(piece) }
        return out
    }

    private func body(_ call: FakeSession.Call) throws -> [String: Any] {
        let data = try #require(call.request.httpBody)
        let object = try JSONSerialization.jsonObject(with: data)
        return try #require(object as? [String: Any])
    }

    @Test func apiStreamsDeltasAndKeepsTheConversation() async throws {
        let fake = FakeSession()
        fake.script = [.status(200, sse(["Bon", "jour"])), .status(200, sse(["Ok"]))]
        let client = ClaudeAPIClient(apiKey: "k", session: fake)
        try await client.start(system: "sys")

        #expect(try await collect(client.send("q1")) == ["Bon", "jour"])
        #expect(try await collect(client.send("q2")) == ["Ok"])

        let first = try body(fake.calls[0])
        #expect(first["stream"] as? Bool == true)
        #expect(first["system"] as? String == "sys")
        #expect(first["model"] as? String == "claude-opus-5-5")
        let headers = fake.calls[0].request.allHTTPHeaderFields ?? [:]
        #expect(headers["x-api-key"] == "k")
        #expect(headers["anthropic-version"] == "2023-06-01")

        let messages = try #require(body(fake.calls[1])["messages"] as? [[String: String]])
        #expect(messages == [["role": "user", "content": "q1"],
                             ["role": "assistant", "content": "Bonjour"],
                             ["role": "user", "content": "q2"]])
    }

    @Test func api401IsReported() async throws {
        let fake = FakeSession()
        fake.script = [.status(401, "{}"), .status(200, sse(["Ok"]))]
        let client = ClaudeAPIClient(apiKey: "bad", session: fake)
        try await client.start(system: "sys")
        await #expect(throws: LLMError.http(401)) { try await collect(client.send("q")) }
        // The failed turn is not part of the conversation.
        _ = try await collect(client.send("q2"))
        let messages = try #require(body(fake.calls[1])["messages"] as? [[String: String]])
        #expect(messages == [["role": "user", "content": "q2"]])
    }

    @Test func aTruncatedStreamIsABadResponse() async throws {
        let fake = FakeSession()
        fake.nextBody = Data("data: {\"type\":\"message_start\"}\n\n".utf8)
        let client = ClaudeAPIClient(apiKey: "k", session: fake)
        try await client.start(system: "sys")
        await #expect(throws: LLMError.badResponse) { try await collect(client.send("q")) }
    }

    @Test func anEmptyAnswerNeverBecomesAnAssistantTurn() async throws {
        let fake = FakeSession()
        fake.script = [.status(200, sse([])), .status(200, sse(["Ok"]))]
        let client = ClaudeAPIClient(apiKey: "k", session: fake)
        try await client.start(system: "sys")
        #expect(try await collect(client.send("q1")).isEmpty)
        _ = try await collect(client.send("q2"))
        let messages = try #require(body(fake.calls[1])["messages"] as? [[String: String]])
        #expect(messages == [["role": "user", "content": "q2"]])
    }
}
