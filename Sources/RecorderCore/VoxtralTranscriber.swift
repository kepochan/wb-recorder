import AVFoundation
import Foundation

public enum VoxtralTranscriberError: Error, Equatable {
    case alreadyStarted
    case emptyLaunchCommand
    case unsupportedSampleRate(Double)
}

/// Drives `Assistant/voxtral_worker.py`: drains the capture ring every 100 ms,
/// resamples to 16 kHz mono, pipes the PCM to the worker's stdin and turns the
/// JSON lines on its stdout into deltas and state changes.
///
/// Three threads, so no step ever waits on another: the pump (ring → stdin),
/// the reader (stdout → callbacks) and a stderr drain. Writing to the worker
/// can block when it falls behind; the ring then fills and drops cycles, which
/// costs transcript, never the recording.
///
/// `audioTime` in the deltas counts the samples the worker was fed. Frames the
/// ring dropped are not fed, so after a drop the transcript's clock runs behind
/// the recording's by that much; acceptable for a live view.
public final class VoxtralTranscriber: LiveTranscriber {
    public var onDelta: ((TranscriptDelta) -> Void)?
    public var onStateChange: ((TranscriberState) -> Void)?
    /// The per-source levels drained from the ring with each block, on the
    /// pump thread. The coordinator feeds them to the speaker labeler.
    public var onLevels: (([SourceLevel]) -> Void)?

    static let workerSampleRate: Double = 16_000
    static let pumpInterval: TimeInterval = 0.1
    /// How long the worker gets to transcribe its tail after stdin closes
    /// before it is terminated.
    static let drainGrace: TimeInterval = 15

    private let launch: [String]
    private let workingDirectory: URL

    private let lock = NSLock()
    private var process: Process?
    private var stopRequested = false
    private var workerError: String?
    private var stderrTail = Data()
    /// Signalled by `stop` and by the worker's exit, so the pump does not sit
    /// out the rest of its 100 ms.
    private var wake = DispatchSemaphore(value: 0)

    public init(launch: [String], workingDirectory: URL) {
        self.launch = launch
        self.workingDirectory = workingDirectory
    }

    /// True while a worker process exists and has not been reaped.
    public var isWorkerAlive: Bool {
        lock.withLock { process?.isRunning ?? false }
    }

    public func start(ring: LiveAudioRing) throws {
        guard let command = launch.first else { throw VoxtralTranscriberError.emptyLaunchCommand }
        guard let resampler = Resampler(from: ring.sampleRate, to: Self.workerSampleRate) else {
            throw VoxtralTranscriberError.unsupportedSampleRate(ring.sampleRate)
        }

        let worker = Process()
        // A bare name is looked up on PATH, as a shell would.
        if command.contains("/") {
            worker.executableURL = URL(fileURLWithPath: command)
            worker.arguments = Array(launch.dropFirst())
        } else {
            worker.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            worker.arguments = launch
        }
        worker.currentDirectoryURL = workingDirectory
        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        worker.standardInput = stdin
        worker.standardOutput = stdout
        worker.standardError = stderr
        // Writing to a worker that has died must fail with EPIPE, not raise
        // SIGPIPE, whose default action would kill the whole app.
        _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)

        try lock.withLock {
            guard process == nil else { throw VoxtralTranscriberError.alreadyStarted }
            stopRequested = false
            workerError = nil
            stderrTail = Data()
            self.wake = DispatchSemaphore(value: 0)
            try worker.run()
            process = worker
        }
        onStateChange?(.loading)

        let wake = self.wake
        startThread("VoxtralTranscriber.pump") {
            self.pump(ring: ring, resampler: resampler, into: stdin.fileHandleForWriting, wake: wake)
        }
        startThread("VoxtralTranscriber.stderr") { self.drainStderr(stderr.fileHandleForReading) }
        startThread("VoxtralTranscriber.reader") {
            self.readLines(stdout.fileHandleForReading)
            self.finish(worker, wake: wake)
        }
    }

    /// Closes the worker's stdin; it transcribes what it has, exits, and the
    /// state becomes `.stopped(reason: nil)`. Returns at once: deltas for the
    /// tail may still arrive.
    public func stop() {
        stop(grace: Self.drainGrace)
    }

    /// `grace: 0` ends the worker now instead of letting it transcribe its
    /// tail: for a caller that throws the tail away and must not keep a
    /// multi-GB model resident while the next meeting starts another one.
    public func stop(grace: TimeInterval) {
        let running: (Process, DispatchSemaphore)? = lock.withLock {
            guard let process, !stopRequested else { return nil }
            stopRequested = true
            return (process, wake)
        }
        guard let (worker, wake) = running else {
            // Already stopping gracefully: a hard stop still cuts it short.
            if grace <= 0, let worker = lock.withLock({ process }), worker.isRunning { worker.terminate() }
            return
        }
        wake.signal()
        if grace <= 0 {
            worker.terminate()
            return
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + grace) { [weak worker] in
            if let worker, worker.isRunning { worker.terminate() }
        }
    }

    // MARK: - Threads

    private func startThread(_ name: String, _ body: @escaping () -> Void) {
        let thread = Thread(block: body)
        thread.name = name
        thread.start()
    }

    private func pump(ring: LiveAudioRing, resampler: Resampler,
                      into stdin: FileHandle, wake: DispatchSemaphore) {
        var samples: [Float] = []
        var levels: [SourceLevel] = []
        let fd = stdin.fileDescriptor
        var workerGone = false

        while true {
            _ = wake.wait(timeout: .now() + Self.pumpInterval)
            let stopping = lock.withLock { stopRequested || process == nil }

            if ring.read(into: &samples, levels: &levels) > 0 || !levels.isEmpty {
                onLevels?(levels)
            }
            if !workerGone {
                let block = resampler.convert(samples, endOfStream: stopping)
                workerGone = !Self.writeAll(block, to: fd)
            }
            if stopping || workerGone { break }
        }
        // EOF tells the worker to transcribe its tail and exit.
        try? stdin.close()
    }

    private static func writeAll(_ samples: [Float], to fd: Int32) -> Bool {
        samples.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let written = Darwin.write(fd, raw.baseAddress! + offset, raw.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                offset += written
            }
            return true
        }
    }

    private func readLines(_ stdout: FileHandle) {
        var buffer = Data()
        while true {
            let chunk = stdout.availableData
            if chunk.isEmpty { break }
            buffer.append(chunk)
            while let newline = buffer.firstIndex(of: 0x0A) {
                let line = buffer[buffer.startIndex..<newline]
                buffer.removeSubrange(buffer.startIndex...newline)
                handle(line: line)
            }
        }
        if !buffer.isEmpty { handle(line: buffer) }
    }

    private func handle(line: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let type = object["type"] as? String else { return }
        switch type {
        case "ready":
            onStateChange?(.running)
        case "text":
            // Verbatim: fragments carry their own spacing.
            guard let text = object["text"] as? String,
                  let time = (object["audio_time"] as? NSNumber)?.doubleValue else { return }
            onDelta?(TranscriptDelta(audioTime: time, text: text))
        case "error":
            let message = object["message"] as? String ?? "unknown error"
            lock.withLock { workerError = message }
        default:
            break
        }
    }

    private func drainStderr(_ stderr: FileHandle) {
        while true {
            let chunk = stderr.availableData
            if chunk.isEmpty { return }
            lock.withLock {
                // Only the end matters, for the stop reason.
                stderrTail.append(chunk)
                if stderrTail.count > 4096 { stderrTail = stderrTail.suffix(2048) }
            }
        }
    }

    /// Runs once stdout closes: reaps the worker and reports why it stopped.
    private func finish(_ worker: Process, wake: DispatchSemaphore) {
        worker.waitUntilExit()
        let reason: String? = lock.withLock {
            defer { process = nil }
            if let workerError { return workerError }
            if stopRequested { return nil }
            let lastLine = String(decoding: stderrTail, as: UTF8.self)
                .split(separator: "\n").last.map(String.init)
            var reason = "The transcription worker exited (status \(worker.terminationStatus))"
            if let lastLine { reason += ": \(lastLine)" }
            return reason
        }
        wake.signal()
        onStateChange?(.stopped(reason: reason))
    }
}

/// Converts the capture rate to the worker's 16 kHz, keeping the converter's
/// state between blocks so block boundaries do not click.
final class Resampler {
    private let input: AVAudioFormat
    private let output: AVAudioFormat
    private let converter: AVAudioConverter

    init?(from inputRate: Double, to outputRate: Double) {
        guard inputRate > 0,
              let input = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: inputRate,
                                        channels: 1, interleaved: false),
              let output = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: outputRate,
                                         channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: input, to: output) else { return nil }
        self.input = input
        self.output = output
        self.converter = converter
    }

    /// Resamples one block. `endOfStream` also flushes what the converter
    /// still holds; it must be the last call.
    func convert(_ samples: [Float], endOfStream: Bool) -> [Float] {
        var pending: AVAudioPCMBuffer?
        if !samples.isEmpty,
           let buffer = AVAudioPCMBuffer(pcmFormat: input, frameCapacity: AVAudioFrameCount(samples.count)) {
            samples.withUnsafeBufferPointer { source in
                buffer.floatChannelData![0].update(from: source.baseAddress!, count: samples.count)
            }
            buffer.frameLength = AVAudioFrameCount(samples.count)
            pending = buffer
        }
        if pending == nil && !endOfStream { return [] }

        let ratio = output.sampleRate / input.sampleRate
        let capacity = AVAudioFrameCount((Double(samples.count) * ratio).rounded(.up)) + 1024
        var result: [Float] = []
        while true {
            guard let out = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: capacity) else { break }
            var error: NSError?
            let status = converter.convert(to: out, error: &error) { _, inputStatus in
                if let buffer = pending {
                    pending = nil
                    inputStatus.pointee = .haveData
                    return buffer
                }
                inputStatus.pointee = endOfStream ? .endOfStream : .noDataNow
                return nil
            }
            if out.frameLength > 0 {
                result.append(contentsOf: UnsafeBufferPointer(start: out.floatChannelData![0],
                                                              count: Int(out.frameLength)))
            }
            // .haveData means the output buffer filled before the input ran out.
            if status != .haveData { break }
        }
        return result
    }
}
