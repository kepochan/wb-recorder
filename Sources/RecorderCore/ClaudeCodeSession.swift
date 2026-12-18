import Foundation

/// A `claude -p` process kept open for the whole meeting (stream-json in and
/// out), so each request costs ~2.5 s instead of a cold start.
///
/// Threads: one reader thread parses stdout; streams yield and finish on it.
/// A request whose consumer cancelled still runs to its `result` line, and
/// `send` is rejected until then.
///
/// File descriptors: Foundation's `Process` spawns with
/// POSIX_SPAWN_CLOEXEC_DEFAULT on Darwin, so the child only gets the three
/// pipes assigned to it, not the app's other pipes (e.g. the Python worker's
/// stdin). No custom spawn is done here.
public final class ClaudeCodeSession: LLMClient {
    private let explicitExecutable: URL?
    private let searchDirectories: [URL]
    private let access: ClaudeAccess
    private let mcpConfig: URL?

    private let lock = NSLock()
    private var process: Process?
    private var stdinFD: Int32 = -1
    private var stdinHandle: FileHandle?
    private var dead = false
    private var stopped = false
    private var inFlight = false
    /// Counts turns; a termination handler only clears the turn it belongs to.
    private var generation = 0
    private var continuation: AsyncThrowingStream<String, Error>.Continuation?

    public convenience init(executable: URL? = nil, access: ClaudeAccess = .none, mcpConfig: URL? = nil) {
        let home = FileManager.default.homeDirectoryForCurrentUser
        self.init(executable: executable, access: access, mcpConfig: mcpConfig, searchDirectories: [
            home.appendingPathComponent(".local/bin"),
            URL(fileURLWithPath: "/opt/homebrew/bin"),
            URL(fileURLWithPath: "/usr/local/bin"),
        ])
    }

    init(executable: URL?, access: ClaudeAccess = .none, mcpConfig: URL? = nil, searchDirectories: [URL]) {
        self.explicitExecutable = executable
        self.access = access
        self.mcpConfig = mcpConfig
        self.searchDirectories = searchDirectories
    }

    /// An app launched from Finder has no Homebrew or ~/.local/bin on PATH.
    func resolveExecutable() -> URL? {
        let fm = FileManager.default
        if let explicitExecutable {
            return fm.isExecutableFile(atPath: explicitExecutable.path) ? explicitExecutable : nil
        }
        return searchDirectories.map { $0.appendingPathComponent("claude") }
            .first { fm.isExecutableFile(atPath: $0.path) }
    }

    /// `--no-session-persistence`: a meeting's transcript must not be saved
    /// under ~/.claude/projects nor offered by `claude --resume`.
    static func arguments(system: String) -> [String] {
        ClaudeLaunch.arguments(system: system, access: .none, mcpConfig: nil)
    }

    public func start(system: String) async throws {
        guard let executable = resolveExecutable() else { throw LLMError.notInstalled }
        // A session is for one meeting: once stopped (possibly while this
        // start was on its way), it never spawns again.
        if lock.withLock({ stopped }) { throw LLMError.processDied }
        if lock.withLock({ process != nil }) { return }

        let child = Process()
        child.executableURL = executable
        child.arguments = ClaudeLaunch.arguments(system: system, access: access, mcpConfig: mcpConfig)
        if access.isEmpty {
            child.currentDirectoryURL = URL(fileURLWithPath: "/")
        } else {
            // An empty folder, never the repo: Read/Grep/Glob see only what is granted.
            let cwd = ClaudeLaunch.emptyWorkingDirectory
            do { try LiveMeetingFile.preparePrivateFolder(cwd) } catch { throw LLMError.notInstalled }
            child.currentDirectoryURL = cwd
        }
        let stdin = Pipe(), stdout = Pipe()
        child.standardInput = stdin
        child.standardOutput = stdout
        child.standardError = FileHandle.nullDevice
        // From Finder the PATH lacks Homebrew and ~/.local/bin, which an
        // npm-installed claude (`#!/usr/bin/env node`) needs to find node.
        var environment = ProcessInfo.processInfo.environment
        let extra = searchDirectories.map(\.path)
        let inherited = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        environment["PATH"] = (extra + inherited.filter { !extra.contains($0) }).joined(separator: ":")
        child.environment = environment
        // A dead child must make writes fail with EPIPE, not kill the app.
        _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        do { try child.run() } catch { throw LLMError.notInstalled }

        // `stop()` may have run between the check above and `run()`: it found
        // no process to end, so this child is ended here instead of being
        // left running until the app quits.
        let stoppedMeanwhile: Bool = lock.withLock {
            if stopped { return true }
            process = child
            stdinHandle = stdin.fileHandleForWriting
            stdinFD = stdin.fileHandleForWriting.fileDescriptor
            dead = false
            return false
        }
        if stoppedMeanwhile {
            try? stdin.fileHandleForWriting.close()
            child.terminate()
            throw LLMError.processDied
        }
        let reader = stdout.fileHandleForReading
        let thread = Thread { [self] in
            readLines(reader)
            childEnded()
        }
        thread.name = "ClaudeCodeSession.reader"
        thread.start()
    }

    public func send(_ text: String) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            var turn = 0
            let state: (Int32, LLMError?) = lock.withLock {
                if process == nil || dead || stopped { return (-1, .processDied) }
                if inFlight { return (-1, .badResponse) }
                inFlight = true
                generation += 1
                turn = generation
                self.continuation = continuation
                return (stdinFD, nil)
            }
            if let error = state.1 { continuation.finish(throwing: error); return }
            continuation.onTermination = { [weak self] _ in
                // Consumer gone: drop further deltas, keep `inFlight` until the
                // result. Only if this turn is still the current one.
                guard let self else { return }
                self.lock.withLock { if self.generation == turn { self.continuation = nil } }
            }

            let payload: [String: Any] = ["type": "user", "message": ["role": "user", "content": text]]
            guard var line = try? JSONSerialization.data(withJSONObject: payload) else {
                finishTurn(throwing: LLMError.badResponse); return
            }
            line.append(0x0A)
            if !Self.writeAll(line, to: state.0) { finishTurn(throwing: LLMError.processDied) }

        }
    }

    var isChildRunning: Bool { lock.withLock { process?.isRunning ?? false } }

    public func stop() {
        let (child, handle): (Process?, FileHandle?) = lock.withLock {
            stopped = true
            return (process, stdinHandle)
        }
        try? handle?.close()
        if let child, child.isRunning { child.terminate() }
    }

    // MARK: - Reading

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

    static func event(from line: Data) -> ClaudeCodeEvent? {
        guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let type = object["type"] as? String else { return nil }
        switch type {
        case "stream_event":
            guard let event = object["event"] as? [String: Any],
                  event["type"] as? String == "content_block_delta",
                  let delta = event["delta"] as? [String: Any],
                  delta["type"] as? String == "text_delta",
                  let text = delta["text"] as? String else { return nil }
            return .delta(text)
        case "result":
            if object["is_error"] as? Bool == true {
                let message = object["result"] as? String ?? ""
                return .result(error: classify(message))
            }
            return .result(error: nil)
        default:
            return nil
        }
    }

    static func classify(_ message: String) -> LLMError {
        let lower = message.lowercased()
        let loginHints = ["/login", "not logged in", "please log in", "invalid api key",
                          "authentication", "oauth", "unauthorized"]
        return loginHints.contains { lower.contains($0) } ? .notLoggedIn : .badResponse
    }

    private func handle(line: Data) {
        switch Self.event(from: line) {
        case let .delta(text):
            let current = lock.withLock { continuation }
            current?.yield(text)
        case let .result(error):
            finishTurn(throwing: error)
        case nil:
            break
        }
    }

    private func finishTurn(throwing error: Error?) {
        let current: AsyncThrowingStream<String, Error>.Continuation? = lock.withLock {
            inFlight = false
            defer { continuation = nil }
            return continuation
        }
        if let error { current?.finish(throwing: error) } else { current?.finish() }
    }

    private func childEnded() {
        let wasStopped: Bool = lock.withLock { dead = true; return stopped }
        let pending: Bool = lock.withLock { inFlight }
        if pending { finishTurn(throwing: wasStopped ? nil : LLMError.processDied) }
    }

    private static func writeAll(_ data: Data, to fd: Int32) -> Bool {
        data.withUnsafeBytes { raw in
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
}

enum ClaudeCodeEvent: Equatable {
    case delta(String)
    case result(error: LLMError?)
}
