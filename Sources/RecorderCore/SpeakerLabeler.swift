import Foundation

/// Who spoke: the user ("moi") or the remote people ("eux").
public enum Speaker: String {
    case me = "moi"
    case them = "eux"
}

/// Decides, per 80 ms window, whether the user or the remote people were
/// speaking, from the per-IO-cycle peaks of the mic and the system-audio tap.
///
/// The user is on laptop speakers, so the mic also hears the others: comparing
/// energies would call everything "moi". Instead, active system audio always
/// wins; the mic only counts when the system side is silent.
public struct SpeakerLabeler {
    private let windowFrames: Double
    private let windowSeconds: Double
    private let activeThreshold: Float
    /// Two hours of 80 ms windows; the live assistant's memory must not grow
    /// with the length of the meeting.
    private let maxWindows = 90_000

    /// Peaks per window, starting at window index `firstIndex`. Windows with no
    /// IO cycle stay at zero (silent).
    private var mic: [Float] = []
    private var system: [Float] = []
    private var firstIndex = 0
    private var sawSystemAudio = false

    public init(sampleRate: Double, windowSeconds: Double = 0.08, activeThreshold: Float = 0.02) {
        self.windowSeconds = windowSeconds
        self.windowFrames = sampleRate * windowSeconds
        self.activeThreshold = activeThreshold
    }

    public mutating func add(_ levels: [SourceLevel]) {
        for level in levels {
            let index = Int(Double(level.frameOffset) / windowFrames)
            if mic.isEmpty { firstIndex = index }
            // Late levels for an already dropped window carry no information.
            guard index >= firstIndex else { continue }
            if index - firstIndex >= maxWindows { dropOldest(toFit: index) }
            append(level, slot: index - firstIndex)
            if level.systemPeak >= activeThreshold { sawSystemAudio = true }
        }
    }

    /// Makes room so that window `index` is the newest one kept. A gap longer
    /// than the whole history just starts over instead of allocating silence.
    private mutating func dropOldest(toFit index: Int) {
        let excess = index - firstIndex - maxWindows + 1
        if excess >= mic.count {
            mic.removeAll(keepingCapacity: true)
            system.removeAll(keepingCapacity: true)
        } else {
            mic.removeFirst(excess)
            system.removeFirst(excess)
        }
        firstIndex += excess
    }

    private mutating func append(_ level: SourceLevel, slot: Int) {
        if slot >= mic.count {
            let missing = slot + 1 - mic.count
            mic.append(contentsOf: repeatElement(0, count: missing))
            system.append(contentsOf: repeatElement(0, count: missing))
        }
        mic[slot] = max(mic[slot], level.micPeak)
        system[slot] = max(system[slot], level.systemPeak)
    }

    /// The majority speaker over `[from, to)` (seconds since capture start), or
    /// nil for silence. Also nil until system audio has been seen once: in
    /// person it stays silent and everything would be wrongly "moi".
    public func label(from: TimeInterval, to: TimeInterval) -> Speaker? {
        guard sawSystemAudio, !from.isNaN, !to.isNaN, to > from else { return nil }
        // Clamp in seconds before converting: Int(.infinity) or Int(1e300)
        // traps, and a bad passage timestamp must not crash the app.
        let lo = max(from, 0)
        let hi = min(to, Double(firstIndex + mic.count) * windowSeconds)
        guard lo < hi else { return nil }
        let start = max(Int((lo / windowSeconds).rounded(.down)), firstIndex)
        let end = min(Int((hi / windowSeconds).rounded(.up)), firstIndex + mic.count)
        guard start < end else { return nil }
        var them = 0, me = 0
        for index in start..<end {
            let slot = index - firstIndex
            if system[slot] >= activeThreshold {
                them += 1
            } else if mic[slot] >= activeThreshold {
                me += 1
            }
        }
        if them == 0 && me == 0 { return nil }
        // A tie goes to "eux": the system side is the reliable one.
        return me > them ? .me : .them
    }
}
