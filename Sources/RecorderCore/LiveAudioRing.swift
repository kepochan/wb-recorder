import os

/// How loud each source was during one IO cycle. The live transcript uses it to
/// tell who was speaking, the microphone (us) or the system audio (them).
public struct SourceLevel: Equatable {
    /// Position of the cycle's first frame, counted in frames accepted by the
    /// ring since it was created. Dropped cycles do not advance it, so it lines
    /// up with the samples the consumer actually reads.
    public let frameOffset: Int64
    public let micPeak: Float
    public let systemPeak: Float

    public init(frameOffset: Int64, micPeak: Float, systemPeak: Float) {
        self.frameOffset = frameOffset
        self.micPeak = micPeak
        self.systemPeak = systemPeak
    }
}

/// Carries the mixed capture signal and the per-source levels from the
/// real-time IO thread to the live assistant.
///
/// One producer, the IO thread, and one consumer. The producer must never wait,
/// so it only ever *tries* the lock: when the consumer happens to hold it, or
/// when the ring is full, the cycle is dropped and counted rather than queued.
/// The recording does not depend on this ring, so losing a cycle here costs a
/// few milliseconds of live transcript and nothing else.
///
/// `Synchronization.Atomic` would avoid the lock altogether but needs macOS 15,
/// and the app supports 14.4; a try-lock gives the same guarantee to the IO
/// thread.
public final class LiveAudioRing {
    /// Rate of the frames written, which is the capture device's rate. The
    /// consumer needs it to resample.
    public let sampleRate: Double

    private let capacity: Int
    private let samples: UnsafeMutablePointer<Float>
    private let levelCapacity: Int
    private let levels: UnsafeMutablePointer<SourceLevel>

    // Indices are running totals, never wrapped: the slot is the total modulo
    // the capacity, and `written - read` is the number of frames waiting. They
    // are only read or changed with the lock held.
    private let lock: UnsafeMutablePointer<os_unfair_lock>
    private var framesWritten: Int64 = 0
    private var framesRead: Int64 = 0
    private var levelsWritten = 0
    private var levelsRead = 0
    private var sharedDroppedFrames = 0

    /// Producer-only tally of dropped frames. A cycle dropped because the lock
    /// was busy cannot touch the shared count, so the producer keeps its own
    /// and publishes it the next time it gets the lock.
    private var producerDroppedFrames = 0

    /// Every byte the producer will ever touch is allocated here, so `write`
    /// never reaches the allocator.
    public init(capacityFrames: Int, sampleRate: Double) {
        precondition(capacityFrames > 0, "A ring needs room for at least one frame")
        self.sampleRate = sampleRate
        capacity = capacityFrames
        samples = .allocate(capacity: capacityFrames)
        samples.initialize(repeating: 0, count: capacityFrames)
        // One level per IO cycle; cycles are rarely shorter than 64 frames, and
        // a cycle that finds no room for its level is dropped like any other.
        levelCapacity = max(capacityFrames / 64, 1)
        levels = .allocate(capacity: levelCapacity)
        levels.initialize(repeating: SourceLevel(frameOffset: 0, micPeak: 0, systemPeak: 0),
                          count: levelCapacity)
        lock = .allocate(capacity: 1)
        lock.initialize(to: os_unfair_lock())
    }

    /// A ring holding `seconds` of audio at `sampleRate`, sized so the consumer
    /// can fall that far behind before frames start being dropped.
    public convenience init(seconds: Double, sampleRate: Double) {
        self.init(capacityFrames: max(Int((seconds * sampleRate).rounded(.up)), 1),
                  sampleRate: sampleRate)
    }

    deinit {
        samples.deinitialize(count: capacity)
        samples.deallocate()
        levels.deinitialize(count: levelCapacity)
        levels.deallocate()
        lock.deinitialize(count: 1)
        lock.deallocate()
    }

    /// Frames lost because the ring was full or the consumer held the lock. A
    /// drop caused by a busy lock shows up after the producer's next cycle.
    public var droppedFrames: Int {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        return sharedDroppedFrames
    }

    /// Seconds of audio the ring has kept since it was created, dropped cycles
    /// excluded: the clock the transcript dates its words on (it counts what
    /// the worker was fed). Read from the main thread on a tap; the lock is
    /// held for an instant, so at worst one IO cycle is dropped and counted.
    public var keptSeconds: Double {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        return Double(framesWritten) / sampleRate
    }

    /// Called from the IO thread. Copies one cycle in, or drops it whole and
    /// returns false: it never allocates and never waits on the lock.
    @discardableResult
    public func write(mixed: UnsafePointer<Float>, frames: Int, micPeak: Float, systemPeak: Float) -> Bool {
        guard frames > 0 else { return true }
        guard os_unfair_lock_trylock(lock) else {
            producerDroppedFrames += frames
            return false
        }
        defer { os_unfair_lock_unlock(lock) }

        let free = capacity - Int(framesWritten - framesRead)
        guard frames <= free, levelsWritten - levelsRead < levelCapacity else {
            producerDroppedFrames += frames
            sharedDroppedFrames = producerDroppedFrames
            return false
        }
        sharedDroppedFrames = producerDroppedFrames

        // A cycle is a few hundred frames, so copying it with the lock held is
        // brief; the consumer copies out without the lock for the same reason.
        let start = Int(framesWritten % Int64(capacity))
        let head = min(frames, capacity - start)
        (samples + start).update(from: mixed, count: head)
        if head < frames {
            samples.update(from: mixed + head, count: frames - head)
        }

        levels[levelsWritten % levelCapacity] = SourceLevel(frameOffset: framesWritten,
                                                            micPeak: micPeak,
                                                            systemPeak: systemPeak)
        levelsWritten += 1
        framesWritten += Int64(frames)
        return true
    }

    /// Called from the consumer. Replaces the contents of `into` and `levels`
    /// with everything written since the last read, and returns the number of
    /// frames. Passing the same arrays every time reuses their storage.
    ///
    /// The copy happens outside the lock: with a single producer, the region
    /// between the read and write indices cannot be overwritten until the read
    /// index moves, so the IO thread only finds the lock taken for an instant.
    public func read(into output: inout [Float], levels levelsOut: inout [SourceLevel]) -> Int {
        output.removeAll(keepingCapacity: true)
        levelsOut.removeAll(keepingCapacity: true)

        os_unfair_lock_lock(lock)
        let readFrom = framesRead
        let frameCount = Int(framesWritten - framesRead)
        let levelFrom = levelsRead
        let levelCount = levelsWritten - levelsRead
        os_unfair_lock_unlock(lock)

        guard frameCount > 0 || levelCount > 0 else { return 0 }

        let start = Int(readFrom % Int64(capacity))
        let head = min(frameCount, capacity - start)
        output.append(contentsOf: UnsafeBufferPointer(start: samples + start, count: head))
        if head < frameCount {
            output.append(contentsOf: UnsafeBufferPointer(start: samples, count: frameCount - head))
        }
        for index in levelFrom..<(levelFrom + levelCount) {
            levelsOut.append(levels[index % levelCapacity])
        }

        os_unfair_lock_lock(lock)
        framesRead = readFrom + Int64(frameCount)
        levelsRead = levelFrom + levelCount
        os_unfair_lock_unlock(lock)

        return frameCount
    }
}
