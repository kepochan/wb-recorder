import Testing
@testable import RecorderCore

/// A recognisable signal: every frame carries its own position, so any frame
/// lost, duplicated or reordered by the ring shows up as a mismatch.
private func ramp(from start: Int, count: Int) -> [Float] {
    (0..<count).map { Float(start + $0) }
}

@discardableResult
private func write(_ samples: [Float], to ring: LiveAudioRing,
                   micPeak: Float = 0, systemPeak: Float = 0) -> Bool {
    samples.withUnsafeBufferPointer { pointer in
        ring.write(mixed: pointer.baseAddress!, frames: pointer.count,
                   micPeak: micPeak, systemPeak: systemPeak)
    }
}

@Suite struct LiveAudioRingTests {
    @Test func readsBackWhatWasWrittenInOrder() {
        let ring = LiveAudioRing(capacityFrames: 4096, sampleRate: 48_000)
        let chunks = (0..<3).map { ramp(from: $0 * 512, count: 512) }
        for (index, chunk) in chunks.enumerated() {
            #expect(write(chunk, to: ring, micPeak: Float(index), systemPeak: Float(index) / 10))
        }

        var samples: [Float] = []
        var levels: [SourceLevel] = []
        let read = ring.read(into: &samples, levels: &levels)

        #expect(read == 1536)
        #expect(samples == chunks.flatMap { $0 })
        #expect(levels == [
            SourceLevel(frameOffset: 0, micPeak: 0, systemPeak: 0),
            SourceLevel(frameOffset: 512, micPeak: 1, systemPeak: 0.1),
            SourceLevel(frameOffset: 1024, micPeak: 2, systemPeak: 0.2)
        ])
        #expect(ring.droppedFrames == 0)
        #expect(ring.sampleRate == 48_000)
    }

    @Test func aFullRingDropsAndCountsInsteadOfBlocking() {
        let ring = LiveAudioRing(capacityFrames: 1024, sampleRate: 48_000)
        let first = ramp(from: 0, count: 768)

        #expect(write(first, to: ring))
        #expect(!write(ramp(from: 768, count: 768), to: ring))
        #expect(ring.droppedFrames == 768)

        var samples: [Float] = []
        var levels: [SourceLevel] = []
        #expect(ring.read(into: &samples, levels: &levels) == 768)
        #expect(samples == first)
        #expect(levels.map(\.frameOffset) == [0])
    }

    @Test func wrapsAroundWithoutLosingFrames() {
        let ring = LiveAudioRing(capacityFrames: 1000, sampleRate: 48_000)
        var samples: [Float] = []
        var levels: [SourceLevel] = []

        for round in 0..<5 {
            let chunk = ramp(from: round * 600, count: 600)
            #expect(write(chunk, to: ring))
            #expect(ring.read(into: &samples, levels: &levels) == 600)
            #expect(samples == chunk)
            #expect(levels.map(\.frameOffset) == [Int64(round * 600)])
        }
        #expect(ring.droppedFrames == 0)
    }

    @Test func anEmptyRingReadsNothing() {
        let ring = LiveAudioRing(capacityFrames: 1024, sampleRate: 48_000)
        var samples: [Float] = [1, 2, 3]
        var levels: [SourceLevel] = [SourceLevel(frameOffset: 9, micPeak: 1, systemPeak: 1)]

        #expect(ring.read(into: &samples, levels: &levels) == 0)
        #expect(samples.isEmpty)
        #expect(levels.isEmpty)
    }

    /// The transcript dates words by the audio fed to the worker, which never
    /// includes dropped cycles; taps must be dated on that same clock.
    @Test func keptSecondsCountsOnlyTheAudioThatWasKept() {
        let ring = LiveAudioRing(capacityFrames: 1000, sampleRate: 100)
        #expect(ring.keptSeconds == 0)
        #expect(write(ramp(from: 0, count: 600), to: ring))
        #expect(!write(ramp(from: 600, count: 600), to: ring))   // no room: dropped
        #expect(ring.keptSeconds == 6)
        var samples: [Float] = []
        var levels: [SourceLevel] = []
        _ = ring.read(into: &samples, levels: &levels)
        #expect(write(ramp(from: 1200, count: 300), to: ring))
        #expect(ring.keptSeconds == 9)
    }
}
