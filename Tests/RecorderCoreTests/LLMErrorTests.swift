import Foundation
import Testing
@testable import RecorderCore

struct LLMErrorTests {
    @Test func onlyAMissingOrDeadBackendEndsTheAssistant() {
        #expect(LLMError.processDied.endsAssistant)
        #expect(LLMError.notLoggedIn.endsAssistant)
        #expect(LLMError.notInstalled.endsAssistant)
        // One bad answer (429/529 overload, an is_error result, a stall) costs that answer only.
        #expect(!LLMError.http(429).endsAssistant)
        #expect(!LLMError.http(529).endsAssistant)
        #expect(!LLMError.badResponse.endsAssistant)
        #expect(!LLMError.timedOut.endsAssistant)
        // The user pressed Stop: the session goes on.
        #expect(!LLMError.interrupted.endsAssistant)
    }

    @Test func anyOtherErrorCostsOnlyTheAnswer() {
        #expect(!LLMError.endsAssistant(URLError(.timedOut)))
        #expect(LLMError.endsAssistant(LLMError.processDied))
        #expect(!LLMError.endsAssistant(LLMError.http(500)))
    }
}

struct LLMIdleTimeoutTests {
    func collect(_ stream: AsyncThrowingStream<String, Error>) async throws -> [String] {
        var out: [String] = []
        for try await piece in stream { out.append(piece) }
        return out
    }

    @Test func aStreamThatKeepsTalkingIsNotCut() async throws {
        let source = AsyncThrowingStream<String, Error> { c in
            Task {
                for i in 0..<5 {
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    c.yield("\(i)")
                }
                c.finish()
            }
        }
        // 0.5 s in total, never 1 s of silence (wide margin: the suite runs in parallel).
        #expect(try await collect(LLMIdleTimeout.guarding(source, idle: 1)) == ["0", "1", "2", "3", "4"])
    }

    @Test func silenceEndsTheStreamWithTimedOut() async throws {
        let (source, continuation) = AsyncThrowingStream<String, Error>.makeStream()
        continuation.yield("partial")
        let began = Date()
        var got: [String] = []
        await #expect(throws: LLMError.timedOut) {
            for try await piece in LLMIdleTimeout.guarding(source, idle: 0.2) { got.append(piece) }
        }
        #expect(got == ["partial"])
        #expect(Date().timeIntervalSince(began) < 2)
        continuation.finish()
    }

    @Test func theSourcesErrorPassesThrough() async throws {
        let source = AsyncThrowingStream<String, Error> { $0.finish(throwing: LLMError.http(529)) }
        await #expect(throws: LLMError.http(529)) { try await collect(LLMIdleTimeout.guarding(source, idle: 5)) }
    }

    @Test func timingOutCancelsTheSource() async throws {
        let cancelled = Flag()
        let source = AsyncThrowingStream<String, Error> { c in
            c.onTermination = { _ in cancelled.set() }
        }
        await #expect(throws: LLMError.timedOut) { try await collect(LLMIdleTimeout.guarding(source, idle: 0.1)) }
        for _ in 0..<20 where !cancelled.value { try? await Task.sleep(nanoseconds: 50_000_000) }
        #expect(cancelled.value)
    }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var on = false
    func set() { lock.withLock { on = true } }
    var value: Bool { lock.withLock { on } }
}
