import Foundation

/// One answered request of the live assistant, kept for the private note.
public struct AssistantExchange: Codable, Equatable, Sendable {
    public let time: Date
    /// "Prompt" | "Panic" | "Analyze"
    public let action: String
    public let spoken: String?
    public let answer: String
    public let failed: Bool

    public init(time: Date, action: String, spoken: String?, answer: String, failed: Bool) {
        self.time = time
        self.action = action
        self.spoken = spoken
        self.answer = answer
        self.failed = failed
    }
}

/// The private Whiteboard note built from the assistant's exchanges.
public enum AssistantNote {
    // Fixed locale: the server parses nothing here, but the note must read the same whatever the Mac's language.
    private static func formatter(_ format: String, _ timeZone: TimeZone) -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = timeZone
        f.dateFormat = format
        return f
    }

    static func markdown(title: String, meetingSlug: String?, startedAt: Date,
                         exchanges: [AssistantExchange], timeZone: TimeZone = .current) -> String {
        // The server shows the first `# …` line as the note's title (there is no title field).
        var out = "# Assistant — \(title)\n\n"
        let start = formatter("d MMM yyyy HH:mm", timeZone).string(from: startedAt)
        // Plain [[slug]] only: the [[slug|alias]] form breaks link resolution.
        if let meetingSlug { out += "Réunion : [[\(meetingSlug)]] · \(start)\n" }
        else { out += "Réunion : \(start)\n" }
        let clock = formatter("HH:mm", timeZone)
        for e in exchanges {
            out += "\n## \(clock.string(from: e.time)) · \(e.action)\n"
            if let spoken = e.spoken, !spoken.isEmpty {
                // Quote every line, or a multi-line remark would spill out of the blockquote.
                out += spoken.components(separatedBy: "\n").map { "> \($0)" }.joined(separator: "\n") + "\n"
            }
            out += "\n\(e.answer)\n"
        }
        return out
    }

    static func slug(meetingSlug: String?, title: String, startedAt: Date, attempt: Int,
                     timeZone: TimeZone = .current) -> String {
        let base: String
        if let meetingSlug, !meetingSlug.isEmpty {
            base = meetingSlug
        } else {
            // No meeting note to hang on: derive a valid, mostly-unique slug from title + start time.
            let words = ascii(title)
            let stem = String(words.prefix(200)).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
            let time = formatter("HHmm", timeZone).string(from: startedAt)
            base = (stem.isEmpty ? "meeting" : stem) + "-" + time
        }
        // The suffix is added after the cap on the stem, so a long title can't push the slug past 255.
        return base + "-assistant" + (attempt > 1 ? "-\(attempt)" : "")
    }

    /// Lowercase ASCII letters and digits joined by single dashes; accents are folded, other scripts dropped.
    private static func ascii(_ s: String) -> String {
        let folded = s.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX")).lowercased()
        var out = ""
        var pendingDash = false
        for ch in folded.unicodeScalars {
            if ch.isASCII, (ch.properties.isAlphabetic || ("0"..."9").contains(Character(ch))) {
                if pendingDash, !out.isEmpty { out += "-" }
                pendingDash = false
                out.unicodeScalars.append(ch)
            } else {
                pendingDash = true
            }
        }
        return out
    }
}
