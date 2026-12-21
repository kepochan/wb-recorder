import Testing
@testable import RecorderCore

@Suite struct WakeWordDetectorTests {
    @Test func matchesWholeWordInSentence() {
        var d = WakeWordDetector(variants: ["Claude"])
        let hit1 = d.feed("Claude, tu en penses quoi ?")
        #expect(hit1)
    }
    @Test func caseAndAccentInsensitive() {
        var d = WakeWordDetector(variants: ["Claude", "Klod"])
        let hit2 = d.feed("alors CLAUDE")
        #expect(hit2)
        var e = WakeWordDetector(variants: ["Klod"])
        let hit3 = e.feed("Klód ?")
        #expect(hit3)
    }
    @Test func splitAcrossFragments() {
        var d = WakeWordDetector(variants: ["Claude"])
        let hit4 = d.feed(" Cl")
        #expect(!hit4)
        let hit5 = d.feed("aude ?")
        #expect(hit5)
    }
    @Test func noSecondHitOnSameWord() {
        var d = WakeWordDetector(variants: ["Claude"])
        let hit6 = d.feed("Claude")
        #expect(hit6)
        let hit7 = d.feed(" est là")
        #expect(!hit7)
    }
    @Test func otherWordsDoNotMatch() {
        var d = WakeWordDetector(variants: ["Claude"])
        let hit8 = d.feed("Claudia ")
        #expect(!hit8)
        let hit9 = d.feed("on a conclu ")
        #expect(!hit9)
    }
    @Test func japaneseVariantMatchesInsideText() {
        var d = WakeWordDetector(variants: ["クロード"])
        let hit10 = d.feed("クロードさん、どう思う？")
        #expect(hit10)
    }
    @Test func emptyVariantsAreOff() {
        var d = WakeWordDetector(variants: [])
        #expect(!d.isEnabled)
        let hit11 = d.feed("Claude")
        #expect(!hit11)
    }
}
