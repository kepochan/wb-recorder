import Foundation

public enum LLMError: Error, Equatable {
    case notInstalled
    case notLoggedIn
    case processDied
    case http(Int)
    /// Unparseable or unexpected answer. Also reported when `send` is called
    /// while a previous request is still in flight (the app sends one at a time).
    case badResponse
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
