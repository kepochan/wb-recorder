import Foundation

public enum LLMError: Error, Equatable {
    case notInstalled
    case notLoggedIn
    case processDied
    case http(Int)
    /// Unparseable or unexpected answer. Also reported when `send` is called
    /// while a previous request is still in flight (the app sends one at a time).
    case badResponse
    /// Nothing came for too long (`LLMIdleTimeout`): the turn is stalled.
    case timedOut
    /// The user stopped the turn (`ClaudeCodeSession.interrupt()`); the
    /// session goes on.
    case interrupted
}

extension LLMError {
    /// Whether the backend is gone for the rest of the meeting. Anything else
    /// (an overloaded API, an error result, a stalled turn, a network blip)
    /// costs only the answer it happened to.
    public var endsAssistant: Bool {
        switch self {
        case .notInstalled, .notLoggedIn, .processDied: return true
        case .http, .badResponse, .timedOut, .interrupted: return false
        }
    }

    public static func endsAssistant(_ error: Error) -> Bool {
        (error as? LLMError)?.endsAssistant ?? false
    }
}

/// Ends a stream with `LLMError.timedOut` when it yields nothing and does not
/// finish for `idle` seconds. Idle rather than total: a long answer that keeps
/// streaming is never cut, a turn that went silent is. Timing out (or the
/// consumer going away) cancels the consumption of `source`, which fires its
/// `onTermination`.
public enum LLMIdleTimeout {
    public static func guarding(_ source: AsyncThrowingStream<String, Error>,
                                idle: TimeInterval) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let clock = ActivityClock()
            let pump = Task {
                do {
                    for try await chunk in source {
                        clock.touch()
                        continuation.yield(chunk)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            let watchdog = Task {
                let step = UInt64(min(max(idle / 10, 0.01), 1) * 1_000_000_000)
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: step)
                    if clock.silence >= idle {
                        continuation.finish(throwing: LLMError.timedOut)
                        pump.cancel()
                        return
                    }
                }
            }
            continuation.onTermination = { _ in
                pump.cancel()
                watchdog.cancel()
            }
        }
    }
}

private final class ActivityClock: @unchecked Sendable {
    private let lock = NSLock()
    private var last = Date()
    func touch() { lock.withLock { last = Date() } }
    var silence: TimeInterval { lock.withLock { Date().timeIntervalSince(last) } }
}

/// Something that answers the assistant's requests with a stream of text.
///
/// Threading: the returned stream yields, and finishes, on a background
/// thread. The app hops to the main actor itself.
public protocol LLMClient: AnyObject {
    /// Prepares the backend with the system prompt, for the whole meeting.
    func start(system: String) async throws
    /// One request. Only one may be in flight: a second `send` fails its
    /// stream with `LLMError.badResponse`.
    func send(_ text: String) -> AsyncThrowingStream<String, Error>
    func stop()
}

