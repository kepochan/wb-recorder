import Foundation

/// Spots a spoken wake word in speech-to-text fragments as they stream in.
/// Fragments may split a word (" Cl" then "aude ?"), so a short tail of the
/// text is kept between calls.
public struct WakeWordDetector {
    private let latinVariants: [String]
    private let cjkVariants: [String]
    private var buffer = ""

    public init(variants: [String]) {
        var latin: [String] = []
        var cjk: [String] = []
        for variant in variants {
            let folded = Self.fold(variant)
            if folded.unicodeScalars.contains(where: Self.isKanaOrKanji) {
                let trimmed = folded.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { cjk.append(trimmed) }
            } else {
                let spaced = Self.letterSpaced(folded)
                    .split(separator: " ").joined(separator: " ")
                if !spaced.isEmpty { latin.append(spaced) }
            }
        }
        latinVariants = latin
        cjkVariants = cjk
    }

    public var isEnabled: Bool { !latinVariants.isEmpty || !cjkVariants.isEmpty }

    /// True when the text so far completes a wake word.
    public mutating func feed(_ fragment: String) -> Bool {
        guard isEnabled else { return false }
        let folded = Self.fold(fragment)
        let cjkText = buffer + folded
        let spaced = Self.letterSpaced(cjkText)
        let padded = " " + spaced + " "
        let hit = latinVariants.contains { padded.contains(" \($0) ") }
            || cjkVariants.contains { cjkText.contains($0) }
        if hit {
            buffer = ""
            return true
        }
        let tail = spaced.split(separator: " ", omittingEmptySubsequences: false).last.map(String.init) ?? ""
        buffer = String(tail.suffix(64))
        return false
    }

    private static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }

    private static func letterSpaced(_ text: String) -> String {
        String(text.unicodeScalars.map {
            CharacterSet.letters.contains($0) || CharacterSet.decimalDigits.contains($0)
                ? Character($0) : " "
        })
    }

    private static func isKanaOrKanji(_ scalar: Unicode.Scalar) -> Bool {
        (0x3040...0x30FF).contains(scalar.value) || (0x4E00...0x9FFF).contains(scalar.value)
    }
}
