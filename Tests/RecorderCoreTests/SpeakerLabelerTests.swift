import Testing
@testable import RecorderCore

struct SpeakerLabelerTests {
    // 1000 Hz makes an 80 ms window exactly 80 frames.
    private func labeler() -> SpeakerLabeler { SpeakerLabeler(sampleRate: 1000) }

    private func level(window: Int, mic: Float, system: Float) -> SourceLevel {
        SourceLevel(frameOffset: Int64(window * 80), micPeak: mic, systemPeak: system)
    }

    @Test func systemActiveIsThem() {
        var l = labeler()
        l.add((0..<10).map { level(window: $0, mic: 0.5, system: 0.1) })
        #expect(l.label(from: 0, to: 0.8) == .them)
    }

    @Test func micOnlyIsMe() {
        var l = labeler()
        l.add([level(window: 0, mic: 0, system: 0.1)])
        l.add((1..<6).map { level(window: $0, mic: 0.3, system: 0) })
        #expect(l.label(from: 0.08, to: 0.48) == .me)
    }

    @Test func nothingBeforeAnySystemAudioWasSeen() {
        var l = labeler()
        l.add((0..<10).map { level(window: $0, mic: 0.3, system: 0) })
        #expect(l.label(from: 0, to: 0.8) == nil)
    }

    @Test func majorityWinsOverASpan() {
        var l = labeler()
        l.add((0..<6).map { level(window: $0, mic: 0.3, system: 0.1) })
        l.add((6..<10).map { level(window: $0, mic: 0.3, system: 0) })
        #expect(l.label(from: 0, to: 0.8) == .them)
    }

    @Test func silenceIsNil() {
        var l = labeler()
        l.add([level(window: 0, mic: 0, system: 0.1)])
        l.add((1..<5).map { level(window: $0, mic: 0.001, system: 0.001) })
        #expect(l.label(from: 0.08, to: 0.4) == nil)
    }

    @Test func peaksOfSeveralCyclesInOneWindowAreAggregated() {
        var l = labeler()
        l.add([
            SourceLevel(frameOffset: 0, micPeak: 0, systemPeak: 0),
            SourceLevel(frameOffset: 40, micPeak: 0, systemPeak: 0.1),
        ])
        #expect(l.label(from: 0, to: 0.08) == .them)
    }

    @Test func historyIsBounded() {
        var l = labeler()
        l.add((0..<90_100).map { level(window: $0, mic: 0, system: 0.1) })
        #expect(l.label(from: 0, to: 0.8) == nil)       // dropped
        #expect(l.label(from: 7_000, to: 7_000.8) == .them)
    }

    @Test func infiniteOrHugeBoundsDoNotTrap() {
        var l = labeler()
        l.add((0..<10).map { level(window: $0, mic: 0.3, system: 0.1) })
        #expect(l.label(from: 0, to: .infinity) == .them)
        #expect(l.label(from: 0, to: 1e300) == .them)
        #expect(l.label(from: -.infinity, to: 0.8) == .them)
        #expect(l.label(from: 1e300, to: .infinity) == nil)
        #expect(l.label(from: .nan, to: 1) == nil)
        #expect(l.label(from: 0, to: .nan) == nil)
    }
}
