import Foundation

/// A piece of text from the live speech-to-text worker, stamped with the audio
/// time (seconds of audio fed so far) at which it was emitted.
public struct TranscriptDelta: Equatable {
    public let audioTime: TimeInterval
    public let text: String
    public init(audioTime: TimeInterval, text: String) {
        self.audioTime = audioTime
        self.text = text
    }
}

/// The running transcript, kept as passages tagged "[moi]" / "[eux]".
/// A lock guards the state: the STT queue may append while the UI reads.
public final class MeetingTranscript {
    private struct Segment {
        let passage: Int
        let end: TimeInterval   // shifted time: when the words were actually spoken
        let text: String
    }
    private struct Passage {
        var speaker: Speaker?
        var text: String
        var lastRawTime: TimeInterval
    }

    /// A pause longer than this closes the passage even for the same speaker.
    private static let passageGap: TimeInterval = 2

    private let delay: TimeInterval
    private let labeler: (TimeInterval, TimeInterval) -> Speaker?
    private let lock = NSLock()
    private var passages: [Passage] = []
    private var segments: [Segment] = []
    private var previousShifted: TimeInterval = 0

    /// `delay`: the model emits text about this long after the words were spoken,
    /// so the labeler is asked about the shifted span, not the emission time.
    /// `labeler` runs under the transcript's lock and must not call back into it.
    public init(delay: TimeInterval = 1.2, labeler: @escaping (TimeInterval, TimeInterval) -> Speaker?) {
        self.delay = delay
        self.labeler = labeler
    }

    public func append(_ delta: TranscriptDelta) {
        // Fragments are kept verbatim: the producer emits sub-word pieces that
        // carry their own spacing (" incub" + "ateur"), and CJK has none.
        guard !delta.text.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }

        let shifted = max(0, delta.audioTime - delay)
        let from = min(previousShifted, shifted)
        let speaker = labeler(from, shifted)
        previousShifted = shifted

        if let last = passages.last,
           last.speaker == speaker,
           delta.audioTime - last.lastRawTime <= Self.passageGap {
            passages[passages.count - 1].text += delta.text
            passages[passages.count - 1].lastRawTime = delta.audioTime
            segments.append(Segment(passage: passages.count - 1, end: shifted, text: delta.text))
        } else {
            // The "[tag] " prefix supplies the spacing, so a new passage must not
            // start with whitespace; whitespace alone opens nothing.
            let opening = Self.stripLeadingWhitespace(delta.text)
            guard !opening.isEmpty else { return }
            passages.append(Passage(speaker: speaker, text: opening, lastRawTime: delta.audioTime))
            segments.append(Segment(passage: passages.count - 1, end: shifted, text: opening))
        }
    }

    private static func stripLeadingWhitespace(_ s: String) -> String {
        String(s.drop(while: { $0.isWhitespace }))
    }

    public func rendered() -> String {
        lock.lock(); defer { lock.unlock() }
        return renderedLocked()
    }

    /// The cursor is a character count into `rendered()`. The rendering is
    /// append-only (a passage only grows at its end, new passages are added
    /// after a "\n"), so the suffix past the cursor is exactly the new text:
    /// a grown open passage yields just its new words, nothing lost or repeated.
    /// The cursor counts UTF-16 units. Start with cursor 0; the returned text may begin with " " or "\n".
    public func renderedSince(_ cursor: Int) -> (text: String, cursor: Int) {
        lock.lock(); defer { lock.unlock() }
        // UTF-16 units, not Characters: a fragment may start with a combining
        // mark that merges with the previous Character and would shift the count.
        let all = Array(renderedLocked().utf16)
        let start = min(max(0, cursor), all.count)
        return (String(decoding: all[start...], as: UTF16.self), all.count)
    }

    /// Audio time of the newest word, as the worker reported it (before the
    /// delay is taken off). For diagnostics.
    public var lastAudioTime: TimeInterval {
        lock.lock(); defer { lock.unlock() }
        return passages.last?.lastRawTime ?? 0
    }

    /// When the newest word was spoken: the shifted `end` of the newest
    /// segment, on the same clock as `text(from:to:)` and the taps. 0 when empty.
    public var lastWordTime: TimeInterval {
        lock.lock(); defer { lock.unlock() }
        return segments.last?.end ?? 0
    }

    /// Passages made of the words spoken in [from, to] (audio time, after the
    /// delay shift), with the same tags as `rendered()`.
    public func text(from: TimeInterval, to: TimeInterval) -> String {
        lock.lock(); defer { lock.unlock() }
        var lines: [(Int, String)] = []
        for seg in segments where seg.end >= from && seg.end <= to {
            if let i = lines.indices.last, lines[i].0 == seg.passage {
                lines[i].1 += seg.text
            } else {
                lines.append((seg.passage, seg.text))
            }
        }
        // A range may start mid-passage, so each line's leading space is dropped.
        return lines
            .map { ($0.0, Self.stripLeadingWhitespace($0.1)) }
            .filter { !$0.1.isEmpty }
            .map { line(passages[$0.0].speaker, $0.1) }
            .joined(separator: "\n")
    }

    public func lastMinute(now: TimeInterval) -> String {
        text(from: max(0, now - 60), to: now)
    }

    /// Text of the latest "[eux]" passage, without its tag.
    public func lastThemPassage() -> String? {
        lock.lock(); defer { lock.unlock() }
        return passages.last(where: { $0.speaker == .them })?.text
    }

    private func renderedLocked() -> String {
        passages.map { line($0.speaker, $0.text) }.joined(separator: "\n")
    }

    private func line(_ speaker: Speaker?, _ text: String) -> String {
        guard let speaker else { return text }
        return "[\(speaker.rawValue)] \(text)"
    }
}
