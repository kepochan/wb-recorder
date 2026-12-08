import Foundation
import Testing
@testable import RecorderCore

/// Everything the transcriber reports, gathered from its background threads.
private final class Events: @unchecked Sendable {
    private let lock = NSLock()
    private var _deltas: [TranscriptDelta] = []
    private var _states: [TranscriberState] = []

    var deltas: [TranscriptDelta] { lock.withLock { _deltas } }
    var states: [TranscriberState] { lock.withLock { _states } }

    func attach(to transcriber: VoxtralTranscriber) {
        transcriber.onDelta = { delta in self.lock.withLock { self._deltas.append(delta) } }
        transcriber.onStateChange = { state in self.lock.withLock { self._states.append(state) } }
    }
}

private func fakeWorker(_ mode: String) throws -> VoxtralTranscriber {
    let script = try #require(Bundle.module.url(forResource: "fake_worker", withExtension: "sh"))
    return VoxtralTranscriber(launch: ["/bin/sh", script.path, mode],
                              workingDirectory: FileManager.default.temporaryDirectory)
}

/// Polls until `condition` holds or `seconds` pass; the worker runs in another
/// process, so its effects arrive on their own schedule.
private func eventually(_ seconds: Double = 5, _ condition: () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    return condition()
}

private func isStopped(_ state: TranscriberState?) -> Bool {
    if case .stopped = state { return true }
    return false
}

@Suite struct VoxtralTranscriberTests {
    @Test func deltasFromTheWorkerReachOnDelta() async throws {
        let transcriber = try fakeWorker("echo")
        let events = Events()
        events.attach(to: transcriber)
        try transcriber.start(ring: LiveAudioRing(seconds: 1, sampleRate: 48_000))
        defer { transcriber.stop() }

        #expect(await eventually { events.deltas.count == 2 })
        // Verbatim: the leading space is part of the fragment.
        #expect(events.deltas == [TranscriptDelta(audioTime: 0.5, text: " incub"),
                                  TranscriptDelta(audioTime: 0.6, text: "ateur")])
    }

    @Test func readyMovesLoadingToRunning() async throws {
        let transcriber = try fakeWorker("ready")
        let events = Events()
        events.attach(to: transcriber)
        try transcriber.start(ring: LiveAudioRing(seconds: 1, sampleRate: 48_000))

        #expect(await eventually { events.states == [.loading, .running] })
        transcriber.stop()
        #expect(await eventually { events.states.count == 3 })
        // A stop the app asked for is not a failure.
        #expect(events.states == [.loading, .running, .stopped(reason: nil)])
        #expect(!transcriber.isWorkerAlive)
    }

    @Test func aHardStopEndsTheWorkerAtOnce() async throws {
        // The coordinator throws the tail away; a 6 GB worker must not stay
        // resident for the grace period while the next meeting starts another.
        let transcriber = try fakeWorker("linger")
        let events = Events()
        events.attach(to: transcriber)
        try transcriber.start(ring: LiveAudioRing(seconds: 1, sampleRate: 48_000))
        #expect(await eventually { events.states == [.loading, .running] })

        transcriber.stop(grace: 0)
        #expect(await eventually(2) { !transcriber.isWorkerAlive })
        // Reported just after the reap, from the reader thread.
        #expect(await eventually(1) { events.states.last == .stopped(reason: nil) })
    }

    @Test func workerExitReportsStoppedAndKeepsNoProcess() async throws {
        let transcriber = try fakeWorker("fail")
        let events = Events()
        events.attach(to: transcriber)
        try transcriber.start(ring: LiveAudioRing(seconds: 1, sampleRate: 48_000))

        #expect(await eventually { isStopped(events.states.last) })
        #expect(events.states == [.loading, .stopped(reason: "no model at /nowhere")])
        #expect(!transcriber.isWorkerAlive)
        // Stopping after the worker died on its own changes nothing.
        transcriber.stop()
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(events.states.count == 2)
    }

    @Test func pcmReachesTheWorkerAt16kHz() async throws {
        let transcriber = try fakeWorker("count")
        let events = Events()
        events.attach(to: transcriber)
        let ring = LiveAudioRing(seconds: 2, sampleRate: 48_000)
        try transcriber.start(ring: ring)

        // One second of a 440 Hz tone at 48 kHz, in IO-sized cycles.
        let tone = (0..<48_000).map { Float(sin(2 * Double.pi * 440 * Double($0) / 48_000)) * 0.5 }
        for start in stride(from: 0, to: tone.count, by: 480) {
            tone[start..<start + 480].withUnsafeBufferPointer { pointer in
                _ = ring.write(mixed: pointer.baseAddress!, frames: 480, micPeak: 0.5, systemPeak: 0)
            }
        }
        // Let the 100 ms pump pick it all up, then close stdin so the fake
        // reports what it counted.
        try await Task.sleep(nanoseconds: 400_000_000)
        transcriber.stop()

        #expect(await eventually { events.deltas.count == 1 })
        let bytes = try #require(Int(events.deltas.first?.text ?? ""))
        // 16 000 float32 samples, give or take one 100 ms block of resampler
        // latency.
        #expect(abs(bytes - 64_000) <= 6_400)
        #expect(bytes % 4 == 0)
    }

    @Test func levelsAreHandedOnAsTheRingIsDrained() async throws {
        let transcriber = try fakeWorker("ready")
        let levels = Events()
        let collected = NSLock()
        var peaks: [Float] = []
        transcriber.onLevels = { batch in collected.withLock { peaks += batch.map(\.micPeak) } }
        levels.attach(to: transcriber)
        let ring = LiveAudioRing(seconds: 1, sampleRate: 48_000)
        try transcriber.start(ring: ring)
        defer { transcriber.stop() }

        let cycle = [Float](repeating: 0, count: 480)
        cycle.withUnsafeBufferPointer { pointer in
            _ = ring.write(mixed: pointer.baseAddress!, frames: 480, micPeak: 0.7, systemPeak: 0)
        }
        #expect(await eventually { collected.withLock { peaks } == [0.7] })
    }
}
