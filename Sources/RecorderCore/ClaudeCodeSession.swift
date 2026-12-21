import Foundation

/// Claude asking the host before using a tool (`can_use_tool`).
public struct ToolRequest: Equatable, Sendable {
    public let id: String
    public let toolName: String
    /// The tool's input, as a JSON object.
    public let input: Data

    public init(id: String, toolName: String, input: Data) {
        self.id = id
        self.toolName = toolName
        self.input = input
    }
}

/// A `claude -p` process kept open for the whole meeting (stream-json in and
/// out), so each request costs ~2.5 s instead of a cold start.
///
/// Threads: one reader thread parses stdout; streams yield and finish on it.
/// A request whose consumer cancelled still runs to its `result` line, and
/// `send` is rejected until then.
///
/// Control protocol (`--permission-prompt-tool stdio`, whenever an access
/// is on, which the app's web access makes always for a meeting): `start` sends `initialize`; each `can_use_tool` request goes to
/// `onToolRequest` and waits for `respond(to:allow:)`; `interrupt()` stops
/// the turn, which then ends with `LLMError.interrupted`. Every line to the
/// child goes through `writeLock`, so a control line never splits a user
/// message.
///
/// File descriptors: Foundation's `Process` spawns with
/// POSIX_SPAWN_CLOEXEC_DEFAULT on Darwin, so the child only gets the three
/// pipes assigned to it, not the app's other pipes (e.g. the Python worker's
/// stdin). No custom spawn is done here.
public final class ClaudeCodeSession: LLMClient {
    private let explicitExecutable: URL?
    private let searchDirectories: [URL]
    /// Where claude runs when an access is on (tests pass a temp dir).
    private let workingDirectory: URL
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
    /// Serializes writes to `stdinFD`. Separate from `lock`, which the reader
    /// thread needs: a write blocked on a full pipe must not stop the reader
    /// from draining the child's stdout.
    private let writeLock = NSLock()
    /// Numbers the host's own control requests (`wbr-<n>`).
    private var controlCount = 0
    /// `can_use_tool` requests not answered yet: id → tool input (JSON).
    private var pendingRequests: [String: Data] = [:]
    /// The turn `interrupt()` stopped; its error result means `.interrupted`.
    private var interruptedTurn = 0
    /// The turn whose keep-alive loop is running (0: none).
    private var keepAliveTurn = 0
    private var toolRequestHandler: ((ToolRequest) -> Void)?
    private var toolUseHandler: ((String) -> Void)?

    /// Called on the reader thread for each `can_use_tool` request; answer it
    /// with `respond(to:allow:)`. While one is pending the turn's stream
    /// yields `""` every 0.5 s, so an idle timeout does not fire. Without a
    /// handler, requests are denied.
    public var onToolRequest: ((ToolRequest) -> Void)? {
        get { lock.withLock { toolRequestHandler } }
        set { lock.withLock { toolRequestHandler = newValue } }
    }

    /// Called on the reader thread with the tool's name when Claude starts a
    /// tool use.
    public var onToolUse: ((String) -> Void)? {
        get { lock.withLock { toolUseHandler } }
        set { lock.withLock { toolUseHandler = newValue } }
    }

    static let denyMessage = "The user declined this tool use."

    public convenience init(executable: URL? = nil, access: ClaudeAccess = .none, mcpConfig: URL? = nil) {
        let home = FileManager.default.homeDirectoryForCurrentUser
        self.init(executable: executable, access: access, mcpConfig: mcpConfig, searchDirectories: [
            home.appendingPathComponent(".local/bin"),
            URL(fileURLWithPath: "/opt/homebrew/bin"),
            URL(fileURLWithPath: "/usr/local/bin"),
        ])
    }

    init(executable: URL?, access: ClaudeAccess = .none, mcpConfig: URL? = nil, searchDirectories: [URL],
         workingDirectory: URL = ClaudeLaunch.emptyWorkingDirectory) {
        self.workingDirectory = workingDirectory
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
            let cwd = workingDirectory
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

        // Without an access there is no permission prompt: no control
        // messages at all.
        if !access.isEmpty {
            let (fd, id) = lock.withLock { (stdinFD, nextControlID()) }
            _ = writeLine(["type": "control_request", "request_id": id,
                           "request": ["subtype": "initialize", "hooks": NSNull()]], to: fd)
        }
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
            guard let line = Self.line(payload) else {
                finishTurn(throwing: LLMError.badResponse); return
            }
            if !writeLock.withLock({ Self.writeAll(line, to: state.0) }) { finishTurn(throwing: LLMError.processDied) }

        }
    }

    /// Answers a `can_use_tool` request. An unknown or already answered id
    /// (e.g. denied by `interrupt()`, or its turn ended) sends nothing.
    /// `message`: what Claude is told on a deny (default: the user declined).
    public func respond(to id: String, allow: Bool, message: String? = nil) {
        let found: (Int32, Data)? = lock.withLock {
            guard process != nil, !dead, !stopped,
                  let input = pendingRequests.removeValue(forKey: id) else { return nil }
            return (stdinFD, input)
        }
        guard let (fd, input) = found else { return }
        _ = writeLine(Self.decision(id: id, allow: allow, input: input, message: message), to: fd)
    }

    /// Stops the turn in flight (the user's Stop): any pending tool request
    /// is denied first, then Claude is asked to interrupt. The turn's stream
    /// ends with `LLMError.interrupted` once Claude's result arrives; the
    /// session stays usable. No turn in flight: nothing happens.
    public func interrupt() {
        let plan: (fd: Int32, pending: [(String, Data)], id: String)? = lock.withLock {
            guard inFlight, process != nil, !dead, !stopped, interruptedTurn != generation else { return nil }
            interruptedTurn = generation
            let pending = pendingRequests.map { ($0.key, $0.value) }
            pendingRequests.removeAll()
            return (stdinFD, pending, nextControlID())
        }
        guard let plan else { return }
        for (id, input) in plan.pending {
            _ = writeLine(Self.decision(id: id, allow: false, input: input), to: plan.fd)
        }
        _ = writeLine(["type": "control_request", "request_id": plan.id,
                       "request": ["subtype": "interrupt"]], to: plan.fd)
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
            guard let event = object["event"] as? [String: Any] else { return nil }
            if event["type"] as? String == "content_block_start" {
                guard let block = event["content_block"] as? [String: Any],
                      block["type"] as? String == "tool_use",
                      let name = block["name"] as? String else { return nil }
                return .toolUse(name)
            }
            guard event["type"] as? String == "content_block_delta",
                  let delta = event["delta"] as? [String: Any],
                  delta["type"] as? String == "text_delta",
                  let text = delta["text"] as? String else { return nil }
            return .delta(text)
        case "result":
            let message = object["result"] as? String ?? ""
            // What an interrupted turn ends with, whatever its is_error says.
            if object["subtype"] as? String == "error_during_execution" {
                return .executionError(classify(message))
            }
            if object["is_error"] as? Bool == true {
                return .result(error: classify(message))
            }
            return .result(error: nil)
        case "control_request":
            // Claude's own requests; its control_responses (to the host's
            // initialize/interrupt) are ignored with the rest.
            guard let id = object["request_id"] as? String,
                  let request = object["request"] as? [String: Any],
                  request["subtype"] as? String == "can_use_tool",
                  let name = request["tool_name"] as? String else { return nil }
            let raw = request["input"] ?? [String: Any]()
            let input = JSONSerialization.isValidJSONObject(raw)
                ? (try? JSONSerialization.data(withJSONObject: raw)) ?? Data("{}".utf8)
                : Data("{}".utf8)
            return .toolRequest(ToolRequest(id: id, toolName: name, input: input))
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
        case let .executionError(error):
            // Only the turn `interrupt()` stopped ends as `.interrupted`.
            let interrupted = lock.withLock { inFlight && interruptedTurn == generation }
            finishTurn(throwing: interrupted ? LLMError.interrupted : error)
        case let .toolUse(name):
            let handler = lock.withLock { toolUseHandler }
            handler?(name)
        case let .toolRequest(request):
            // No turn in flight: nobody would be asked, it is denied at once.
            let (inTurn, handler, keepAlive): (Bool, ((ToolRequest) -> Void)?, Int?) = lock.withLock {
                guard inFlight else { return (false, nil, nil) }
                pendingRequests[request.id] = request.input
                guard keepAliveTurn != generation else { return (true, toolRequestHandler, nil) }
                keepAliveTurn = generation
                return (true, toolRequestHandler, generation)
            }
            if !inTurn { denyNow(request); return }
            if let keepAlive { keepTurnAlive(keepAlive) }
            if let handler { handler(request) } else { respond(to: request.id, allow: false) }
        case nil:
            break
        }
    }

    /// Denies a request that was never stored as pending.
    private func denyNow(_ request: ToolRequest) {
        let fd: Int32? = lock.withLock { process != nil && !dead && !stopped ? stdinFD : nil }
        guard let fd else { return }
        writeLine(Self.decision(id: request.id, allow: false, input: request.input), to: fd)
    }

    /// While a tool request of `turn` waits for the user, yields `""` every
    /// 0.5 s so `LLMIdleTimeout` does not end the turn. Stops as soon as no
    /// request is pending or the turn is over.
    private func keepTurnAlive(_ turn: Int) {
        let target: AsyncThrowingStream<String, Error>.Continuation?? = lock.withLock {
            guard !stopped, generation == turn, inFlight, !pendingRequests.isEmpty else {
                if keepAliveTurn == turn { keepAliveTurn = 0 }
                return nil
            }
            return .some(continuation)
        }
        guard let target else { return }
        target?.yield("")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.keepTurnAlive(turn)
        }
    }

    private func finishTurn(throwing error: Error?) {
        let current: AsyncThrowingStream<String, Error>.Continuation? = lock.withLock {
            inFlight = false
            // A request left unanswered dies with its turn.
            pendingRequests.removeAll()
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

    /// Callers hold `lock`.
    private func nextControlID() -> String {
        controlCount += 1
        return "wbr-\(controlCount)"
    }

    static func decision(id: String, allow: Bool, input: Data, message: String? = nil) -> [String: Any] {
        let behavior: [String: Any] = allow
            ? ["behavior": "allow", "updatedInput": (try? JSONSerialization.jsonObject(with: input)) ?? [String: Any]()]
            : ["behavior": "deny", "message": message ?? denyMessage]
        return ["type": "control_response",
                "response": ["subtype": "success", "request_id": id, "response": behavior]]
    }

    private static func line(_ object: [String: Any]) -> Data? {
        guard var line = try? JSONSerialization.data(withJSONObject: object) else { return nil }
        line.append(0x0A)
        return line
    }

    @discardableResult
    private func writeLine(_ object: [String: Any], to fd: Int32) -> Bool {
        guard let line = Self.line(object) else { return false }
        return writeLock.withLock { Self.writeAll(line, to: fd) }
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
    /// An error result with subtype `error_during_execution` (what an
    /// interrupted turn ends with), classified as any other error result.
    case executionError(LLMError)
    case toolUse(String)
    case toolRequest(ToolRequest)
}
