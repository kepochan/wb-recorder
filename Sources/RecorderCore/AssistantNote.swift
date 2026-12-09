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
    // Internal: LiveMeetingFile uses it too.
    static func formatter(_ format: String, _ timeZone: TimeZone) -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = timeZone
        f.dateFormat = format
        return f
    }

    public static func markdown(title: String, meetingSlug: String?, startedAt: Date,
                         exchanges: [AssistantExchange], timeZone: TimeZone = .current) -> String {
        // The server shows the first `# …` line as the note's title (there is no title field).
        var out = "# Assistant — \(title)\n\n"
        let start = formatter("d MMM yyyy HH:mm", timeZone).string(from: startedAt)
        // Plain [[slug]] only: the [[slug|alias]] form breaks link resolution.
        if let meetingSlug { out += "Réunion : [[\(meetingSlug)]] · \(start)\n" }
        else { out += "Réunion : \(start)\n" }
        let clock = formatter("HH:mm", timeZone)
        for e in exchanges { out += "\n" + exchangeMarkdown(e, heading: "##", clock: clock) }
        return out
    }

    /// One exchange: `<heading> HH:mm · Action`, the spoken text as a blockquote, then the answer.
    /// Shared by the note and the live meeting file, which differ only in the heading level.
    static func exchangeMarkdown(_ e: AssistantExchange, heading: String, clock: DateFormatter) -> String {
        var out = "\(heading) \(clock.string(from: e.time)) · \(e.action)\n"
        if let spoken = e.spoken, !spoken.isEmpty {
            // Quote every line, or a multi-line remark would spill out of the blockquote.
            out += spoken.components(separatedBy: "\n").map { "> \($0)" }.joined(separator: "\n") + "\n"
        }
        out += "\n\(e.answer)\n"
        return out
    }

    public static func slug(meetingSlug: String?, title: String, startedAt: Date, attempt: Int,
                     timeZone: TimeZone = .current) -> String {
        // The suffix is built first so the base can be cut to leave it room: the server caps slugs at 255.
        let suffix = "-assistant" + (attempt > 1 ? "-\(attempt)" : "")
        let room = 255 - suffix.count
        // The meeting's slug is only trusted if it is already valid; anything else falls back to title + start time.
        var base = ""
        if let meetingSlug, isValidSlug(meetingSlug) {
            base = String(meetingSlug.prefix(room)).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        }
        if base.isEmpty {
            // No usable meeting slug: derive a valid, mostly-unique one from title + start date and time.
            // The date matters: a recurring "Daily" at 14:30 would otherwise find yesterday's note
            // under today's slug, take it for its own, and drop today's answers.
            let stem = String(ascii(title).prefix(200)).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
            let time = formatter("yyyyMMdd-HHmm", timeZone).string(from: startedAt)
            base = (stem.isEmpty ? "meeting" : stem) + "-" + time
        }
        return base + suffix
    }

    private static func isValidSlug(_ s: String) -> Bool {
        !s.isEmpty && s.unicodeScalars.allSatisfy { $0.isASCII && (("a"..."z").contains(Character($0)) || ("0"..."9").contains(Character($0)) || $0 == "-") }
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
