import Foundation

/// The Anthropic Messages API as an `LLMClient`. Keeps the whole conversation
/// (system + every turn) in memory and streams each answer over SSE.
///
/// Streaming goes through `HTTPSession.lines(for:)` (real `bytes` streaming on
/// URLSession, whole-body fallback for fakes). Deltas yield on a background
/// task. A failed or cancelled request leaves the conversation as it was.
public final class ClaudeAPIClient: LLMClient {
    static let endpoint = URL(string: "https://api.anthropic.com/v1/messages")!
    static let model = "claude-opus-5-5"

    private let apiKey: String
    private let session: HTTPSession
    private let lock = NSLock()
    private var system = ""
    private var turns: [[String: String]] = []
    private var inFlight = false
    private var task: Task<Void, Never>?

    public init(apiKey: String, session: HTTPSession) {
        self.apiKey = apiKey
        self.session = session
    }

    public func start(system: String) async throws {
        lock.withLock {
            self.system = system
            turns = []
        }
    }

    public func send(_ text: String) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let snapshot: (String, [[String: String]])? = lock.withLock {
                if inFlight { return nil }
                inFlight = true
                return (system, turns + [["role": "user", "content": text]])
            }
            guard let (system, messages) = snapshot else {
                continuation.finish(throwing: LLMError.badResponse); return
            }
            let work = Task {
                do {
                    let answer = try await self.run(system: system, messages: messages, continuation: continuation)
                    self.lock.withLock {
                        // The API rejects empty assistant content (400) for the
                        // rest of the meeting: an empty answer leaves no trace.
                        if !answer.isEmpty {
                            self.turns.append(["role": "user", "content": text])
                            self.turns.append(["role": "assistant", "content": answer])
                        }
                        self.inFlight = false
                    }
                    continuation.finish()
                } catch {
                    self.lock.withLock { self.inFlight = false }
                    continuation.finish(throwing: error)
                }
            }
            lock.withLock { task = work }
            continuation.onTermination = { _ in work.cancel() }
        }
    }

    public func stop() {
        lock.withLock { task }?.cancel()
    }

    private func run(system: String, messages: [[String: String]],
                     continuation: AsyncThrowingStream<String, Error>.Continuation) async throws -> String {
        var request = URLRequest(url: Self.endpoint)
        request.httpMethod = "POST"
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        let body: [String: Any] = ["model": Self.model, "max_tokens": 1024, "system": system,
                                   "messages": messages, "stream": true]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (lines, response) = try await session.lines(for: request)
        guard let http = response as? HTTPURLResponse else { throw LLMError.badResponse }
        guard http.statusCode == 200 else { throw LLMError.http(http.statusCode) }

        var answer = ""
        for try await line in lines {
            try Task.checkCancellation()
            guard line.hasPrefix("data:") else { continue }
            let json = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            guard let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
                  let type = object["type"] as? String else { continue }
            switch type {
            case "content_block_delta":
                if let delta = object["delta"] as? [String: Any],
                   delta["type"] as? String == "text_delta",
                   let text = delta["text"] as? String {
                    answer += text
                    continuation.yield(text)
                }
            case "message_stop":
                return answer
            case "error":
                throw LLMError.badResponse
            default:
                break
            }
        }
        // Stream ended without message_stop.
        throw LLMError.badResponse
    }
}
