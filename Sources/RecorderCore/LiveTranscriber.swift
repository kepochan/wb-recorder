import Foundation

/// Where a live transcriber is in its life.
public enum TranscriberState: Equatable {
    /// The engine is starting (for Voxtral, the model is loading).
    case loading
    /// Audio is being transcribed.
    case running
    /// Nothing runs any more. `reason` is nil when the app asked for the stop,
    /// and says what went wrong otherwise.
    case stopped(reason: String?)
}

/// A speech-to-text engine fed from the capture ring. The engine is behind
/// this interface because the model choice may be reopened (spec §5, §7).
///
/// Callbacks arrive on the transcriber's own threads, never the main thread;
/// set them before `start`.
public protocol LiveTranscriber: AnyObject {
    var onDelta: ((TranscriptDelta) -> Void)? { get set }
    var onStateChange: ((TranscriberState) -> Void)? { get set }
    func start(ring: LiveAudioRing) throws
    func stop()
}
