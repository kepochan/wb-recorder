import CryptoKit
import Foundation

/// What the Whiteboard server says the assistant model consists of.
/// The contract is proposed to the backend and may still change: only
/// `AssistantInstaller.manifestPath` and this decoding should need to follow.
struct AssistantManifest: Decodable, Equatable {
    struct File: Decodable, Equatable {
        let path: String
        let url: URL
        let size: Int64
        let sha256: String
    }

    let version: String
    let files: [File]

    static func decode(_ data: Data) throws -> AssistantManifest {
        do {
            return try JSONDecoder().decode(AssistantManifest.self, from: data)
        } catch {
            throw APIError.invalidResponse
        }
    }
}

public enum AssistantInstallError: Error, Equatable {
    case checksumMismatch(path: String)
    case unsafePath(String)
    case bundledWorkerMissing(String)
    case commandFailed(String)
    case insecureURL(String)
}

/// Runs an executable to completion; injected so tests never run `uv`.
public typealias AssistantCommandRunner = @Sendable (_ executable: URL, _ arguments: [String], _ environment: [String: String]) async throws -> Void

/// Downloads the Voxtral model from Whiteboard and prepares the worker's
/// Python environment, everything under one root so nothing lands elsewhere.
public final class AssistantInstaller: @unchecked Sendable {
    /// Relative to the API base URL.
    static let manifestPath = "assistant/voxtral/manifest.json"
    static let workerFiles = ["pyproject.toml", "uv.lock", "voxtral_worker.py", "memory_fixes.py"]

    public static var defaultRoot: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("WhiteboardRecorder/Assistant", isDirectory: true)
    }

    private struct Installed: Codable {
        var version: String
        var files: [String]
    }

    private let baseURL: URL
    private let apiKey: String
    private let root: URL
    private let session: HTTPSession
    private let bundledAssistant: URL
    private let run: AssistantCommandRunner

    public var modelDirectory: URL { root.appendingPathComponent("model", isDirectory: true) }
    public var workerDirectory: URL { root.appendingPathComponent("worker", isDirectory: true) }
    private var installedFile: URL { root.appendingPathComponent("installed.json") }

    /// - Parameter bundledAssistant: the app's `Resources/Assistant` (uv plus the worker sources).
    public init(
        baseURL: URL,
        apiKey: String,
        root: URL = AssistantInstaller.defaultRoot,
        session: HTTPSession = URLSession.shared,
        bundledAssistant: URL = Bundle.main.resourceURL?.appendingPathComponent("Assistant") ?? URL(fileURLWithPath: "/nonexistent"),
        runner: @escaping AssistantCommandRunner = AssistantInstaller.runProcess
    ) {
        self.baseURL = baseURL
        self.apiKey = apiKey
        self.root = root
        self.session = session
        self.bundledAssistant = bundledAssistant
        self.run = runner
    }

    public var isInstalled: Bool { installed() != nil }

    /// The same check from the files alone: no API key (so no Keychain read)
    /// and no network, cheap enough for the main thread before a capture.
    public static func isInstalled(root: URL = defaultRoot) -> Bool {
        guard let data = try? Data(contentsOf: root.appendingPathComponent("installed.json")) else { return false }
        return (try? JSONDecoder().decode(Installed.self, from: data)) != nil
    }

    private func installed() -> Installed? {
        guard let data = try? Data(contentsOf: installedFile),
              let value = try? JSONDecoder().decode(Installed.self, from: data) else { return nil }
        return value
    }

    /// Files whose change means the Python environment must be synced again.
    static let environmentFiles: Set<String> = ["pyproject.toml", "uv.lock"]
    /// Present from the moment the environment files change until a `uv sync`
    /// of them succeeds, so a failed or interrupted sync is retried.
    private var syncNeededMarker: URL { workerDirectory.appendingPathComponent(".needs-sync") }

    /// Brings the installed worker up to this app's bundled copy, without the
    /// network: an app update can change the worker while the model stays.
    /// Only files that differ are copied. Returns whether the Python
    /// environment must be synced (`syncWorkerEnvironment()`) before the
    /// worker runs: the dependencies changed, now or at an earlier refresh
    /// whose sync never completed.
    @discardableResult
    public func refreshWorker() throws -> Bool {
        let fm = FileManager.default
        try fm.createDirectory(at: workerDirectory, withIntermediateDirectories: true)
        for name in Self.workerFiles {
            let source = bundledAssistant.appendingPathComponent(name)
            guard let bundled = try? Data(contentsOf: source) else { throw AssistantInstallError.bundledWorkerMissing(name) }
            let destination = workerDirectory.appendingPathComponent(name)
            if (try? Data(contentsOf: destination)) == bundled { continue }
            // Marked before the copy: a crash in between still leaves the sync pending.
            if Self.environmentFiles.contains(name) {
                try Data().write(to: syncNeededMarker, options: .atomic)
            }
            try bundled.write(to: destination, options: .atomic)
        }
        return fm.fileExists(atPath: syncNeededMarker.path)
    }

    /// `uv sync` of the installed worker (may reach the network for new
    /// packages). Clears the pending-sync mark once it succeeds.
    public func syncWorkerEnvironment() async throws {
        try await syncPython()
        try? FileManager.default.removeItem(at: syncNeededMarker)
    }

    /// `progress` is the fraction (0...1) of model bytes downloaded.
    public func install(progress: @escaping (Double) -> Void) async throws {
        let fm = FileManager.default
        guard baseURL.scheme == "https" else { throw AssistantInstallError.insecureURL(baseURL.absoluteString) }
        let manifest = try await fetchManifest()
        for file in manifest.files {
            try validate(file.path)
            guard file.url.scheme == "https" else { throw AssistantInstallError.insecureURL(file.url.absoluteString) }
        }
        try fm.createDirectory(at: modelDirectory, withIntermediateDirectories: true)
        removePartialDownloads()

        let previous = installed()
        if previous?.version != manifest.version {
            // From here the model directory mixes versions until the end; a failure or
            // quit must not leave it marked as installed.
            try? fm.removeItem(at: installedFile)
            let total = max(manifest.files.reduce(0) { $0 + $1.size }, 1)
            var done: Int64 = 0
            for file in manifest.files {
                // A retry after a late failure (uv) must not refetch gigabytes already verified.
                if let onDisk = verifiedSize(of: file) {
                    done += onDisk
                    progress(min(Double(done) / Double(total), 1))
                    continue
                }
                try await download(file) { delta in
                    done += delta
                    progress(min(Double(done) / Double(total), 1))
                }
            }
            // Files the old version had and the new one drops would otherwise linger.
            let kept = Set(manifest.files.map(\.path))
            for stale in (previous?.files ?? []) where !kept.contains(stale) && (try? validate(stale)) != nil {
                try? fm.removeItem(at: modelDirectory.appendingPathComponent(stale))
            }
        }
        progress(1)

        // The bundled worker can change with an app update even when the model has not.
        try copyWorker()
        try await syncWorkerEnvironment()

        // Written last: its presence means everything above completed.
        let record = Installed(version: manifest.version, files: manifest.files.map(\.path))
        try JSONEncoder().encode(record).write(to: installedFile, options: .atomic)
    }

    // MARK: - Steps

    private func fetchManifest() async throws -> AssistantManifest {
        let (data, response) = try await session.data(for: authorized(baseURL.appendingPathComponent(Self.manifestPath)))
        try check(response, data)
        return try AssistantManifest.decode(data)
    }

    private func authorized(_ url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        // The key is Whiteboard's; a manifest pointing elsewhere (signed storage URLs) must not receive it.
        if url.host == baseURL.host { request.setValue(apiKey, forHTTPHeaderField: "X-API-Key") }
        return request
    }

    private func check(_ response: URLResponse, _ data: Data = Data()) throws {
        guard let http = response as? HTTPURLResponse else { throw APIError.invalidResponse }
        guard (200...299).contains(http.statusCode) else { throw APIError.from(status: http.statusCode, body: data) }
    }

    /// A manifest must not be able to write outside the model directory.
    @discardableResult
    private func validate(_ path: String) throws -> String {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        if path.isEmpty || path.hasPrefix("/") || parts.contains("..") || parts.contains("") {
            throw AssistantInstallError.unsafePath(path)
        }
        return path
    }

    private func download(_ file: AssistantManifest.File, bytesWritten: (Int64) -> Void) async throws {
        let fm = FileManager.default
        let (chunks, response) = try await session.chunks(for: authorized(file.url))
        try check(response)

        // In the root, not the system temp dir: the final move stays on one volume.
        let temp = root.appendingPathComponent(".download-\(UUID().uuidString)")
        fm.createFile(atPath: temp.path, contents: nil)
        let handle = try FileHandle(forWritingTo: temp)
        var hasher = SHA256()
        do {
            for try await chunk in chunks {
                try handle.write(contentsOf: chunk)
                hasher.update(data: chunk)
                bytesWritten(Int64(chunk.count))
            }
            try handle.close()
        } catch {
            try? handle.close()
            try? fm.removeItem(at: temp)
            throw error
        }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard digest == file.sha256.lowercased() else {
            try? fm.removeItem(at: temp)
            throw AssistantInstallError.checksumMismatch(path: file.path)
        }

        let destination = modelDirectory.appendingPathComponent(file.path)
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: destination.path) {
            _ = try fm.replaceItemAt(destination, withItemAt: temp)
        } else {
            try fm.moveItem(at: temp, to: destination)
        }
    }

    /// Leftovers of an interrupted download (up to GBs); removed by exact name, one by one.
    private func removePartialDownloads() {
        let fm = FileManager.default
        for name in (try? fm.contentsOfDirectory(atPath: root.path)) ?? [] where name.hasPrefix(".download-") {
            try? fm.removeItem(at: root.appendingPathComponent(name))
        }
    }

    /// The file's size when what is on disk already matches the manifest's size and checksum.
    private func verifiedSize(of file: AssistantManifest.File) -> Int64? {
        let url = modelDirectory.appendingPathComponent(file.path)
        guard let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int64,
              size == file.size, let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try? handle.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return digest == file.sha256.lowercased() ? size : nil
    }

    private func copyWorker() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: workerDirectory, withIntermediateDirectories: true)
        for name in Self.workerFiles {
            let source = bundledAssistant.appendingPathComponent(name)
            guard fm.fileExists(atPath: source.path) else { throw AssistantInstallError.bundledWorkerMissing(name) }
            let destination = workerDirectory.appendingPathComponent(name)
            if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
            try fm.copyItem(at: source, to: destination)
        }
    }

    private func syncPython() async throws {
        let uv = bundledAssistant.appendingPathComponent("uv")
        // Interpreter, cache and venv all stay under the root so uninstalling is deleting one folder.
        let environment = [
            "UV_PYTHON_INSTALL_DIR": root.appendingPathComponent("python").path,
            "UV_CACHE_DIR": root.appendingPathComponent("uv-cache").path,
            "UV_PROJECT_ENVIRONMENT": workerDirectory.appendingPathComponent(".venv").path,
        ]
        try await run(uv, ["sync", "--project", workerDirectory.path], environment)
    }

    /// Output is drained while the process runs (a pipe holds ~64 KB, then the child blocks) and
    /// only the tail is kept for the error message. Cancelling the task terminates the process.
    @Sendable
    public static func runProcess(_ executable: URL, _ arguments: [String], _ environment: [String: String]) async throws {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, new in new }
        let pipe = Pipe()
        process.standardError = pipe
        process.standardOutput = pipe
        let tail = OutputTail(limit: 4000)
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil } else { tail.append(data) }
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                process.terminationHandler = { finished in
                    // Let the handler consume what is left before reporting.
                    pipe.fileHandleForReading.readabilityHandler = nil
                    tail.append(pipe.fileHandleForReading.readDataToEndOfFile())
                    if finished.terminationStatus == 0 {
                        continuation.resume()
                    } else {
                        continuation.resume(throwing: AssistantInstallError.commandFailed(tail.text))
                    }
                }
                do { try process.run() } catch {
                    pipe.fileHandleForReading.readabilityHandler = nil
                    continuation.resume(throwing: error)
                }
            }
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
    }
}

private final class OutputTail: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private let limit: Int
    init(limit: Int) { self.limit = limit }
    func append(_ more: Data) {
        lock.withLock {
            data.append(more)
            if data.count > limit { data = data.suffix(limit) }
        }
    }
    var text: String { lock.withLock { String(decoding: data, as: UTF8.self) } }
}

/// Redirect policy for authenticated downloads.
enum HostBoundRedirect {
    /// URLSession keeps custom headers across redirects; the API key must not
    /// follow a redirect to another host (typically signed object storage).
    static func request(_ next: URLRequest, redirectedFrom original: URL) -> URLRequest {
        guard next.url?.host != original.host else { return next }
        var stripped = next
        stripped.setValue(nil, forHTTPHeaderField: "X-API-Key")
        return stripped
    }

    final class Delegate: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            guard let from = task.originalRequest?.url else { return completionHandler(request) }
            completionHandler(HostBoundRedirect.request(request, redirectedFrom: from))
        }
    }
}
