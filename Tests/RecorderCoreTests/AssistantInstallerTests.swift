import CryptoKit
import Foundation
import Testing
@testable import RecorderCore

/// Serves a manifest and file bodies by URL.
private final class ModelServer: HTTPSession, @unchecked Sendable {
    let lock = NSLock()
    var manifest = Data()
    var bodies: [String: Data] = [:]
    private(set) var requests: [URLRequest] = []

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        lock.withLock { requests.append(request) }
        let url = request.url!
        let body = url.path.hasSuffix("manifest.json") ? manifest : bodies[url.lastPathComponent]
        let status = body == nil ? 404 : 200
        return (body ?? Data(), HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }

    var fileRequests: [URLRequest] { lock.withLock { requests.filter { !$0.url!.path.hasSuffix("manifest.json") } } }
}

private func sha(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

private struct Fixture {
    let root: URL
    let bundle: URL
    let server = ModelServer()
    let commands = CommandLog()
    let failSync = FailFlag()

    init() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("installer-\(UUID().uuidString)")
        root = tmp.appendingPathComponent("root")
        bundle = tmp.appendingPathComponent("bundle")
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        for name in AssistantInstaller.workerFiles + ["uv"] {
            try Data(name.utf8).write(to: bundle.appendingPathComponent(name))
        }
    }

    func publish(version: String, files: [String: String]) {
        server.bodies = [:]
        let entries = files.sorted { $0.key < $1.key }.map { name, content -> [String: Any] in
            let data = Data(content.utf8)
            server.bodies[name] = data
            return ["path": name, "url": "https://api.example.com/files/\(name)", "size": data.count, "sha256": sha(data)]
        }
        server.manifest = try! JSONSerialization.data(withJSONObject: ["version": version, "files": entries])
    }

    func installer() -> AssistantInstaller {
        let log = commands
        let failSync = self.failSync
        return AssistantInstaller(
            baseURL: URL(string: "https://api.example.com/v1")!, apiKey: "key-123", root: root,
            session: server, bundledAssistant: bundle,
            runner: { exe, args, env in
                log.record(exe, args, env)
                if failSync.value { throw AssistantInstallError.commandFailed("boom") }
            })
    }

    func cleanup() { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
}

private final class FailFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    var value: Bool { get { lock.withLock { flag } } set { lock.withLock { flag = newValue } } }
}

private final class CommandLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [(URL, [String], [String: String])] = []
    func record(_ exe: URL, _ args: [String], _ env: [String: String]) { lock.withLock { items.append((exe, args, env)) } }
    var all: [(URL, [String], [String: String])] { lock.withLock { items } }
}

@Suite struct AssistantInstallerTests {
    @Test func installsEveryManifestFileAndMarksInstalled() async throws {
        let f = try Fixture(); defer { f.cleanup() }
        f.publish(version: "v1", files: ["model.safetensors": "weights", "config.json": "{}"])
        let installer = f.installer()
        #expect(!installer.isInstalled)

        nonisolated(unsafe) var fractions: [Double] = []
        try await installer.install { fractions.append($0) }

        #expect(installer.isInstalled)
        #expect(try String(contentsOf: installer.modelDirectory.appendingPathComponent("model.safetensors")) == "weights")
        #expect(try String(contentsOf: installer.modelDirectory.appendingPathComponent("config.json")) == "{}")
        #expect(fractions.last == 1)
        #expect(fractions == fractions.sorted())
        #expect(f.server.requests.allSatisfy { $0.value(forHTTPHeaderField: "X-API-Key") == "key-123" })
        #expect(f.server.requests.first?.url?.absoluteString == "https://api.example.com/v1/assistant/voxtral/manifest.json")

        // The worker is copied out of the bundle and uv syncs it with everything under the root.
        #expect(FileManager.default.fileExists(atPath: installer.workerDirectory.appendingPathComponent("voxtral_worker.py").path))
        let (exe, args, env) = try #require(f.commands.all.first)
        #expect(exe.lastPathComponent == "uv")
        #expect(args == ["sync", "--project", installer.workerDirectory.path])
        #expect(env["UV_PYTHON_INSTALL_DIR"]?.hasPrefix(f.root.path) == true)
        #expect(env["UV_CACHE_DIR"]?.hasPrefix(f.root.path) == true)
    }

    @Test func aWrongChecksumDeletesTheFileAndThrows() async throws {
        let f = try Fixture(); defer { f.cleanup() }
        f.publish(version: "v1", files: ["model.safetensors": "weights"])
        f.server.bodies["model.safetensors"] = Data("tampered".utf8)
        let installer = f.installer()

        await #expect(throws: AssistantInstallError.checksumMismatch(path: "model.safetensors")) {
            try await installer.install { _ in }
        }
        #expect(!installer.isInstalled)
        #expect(!FileManager.default.fileExists(atPath: installer.modelDirectory.appendingPathComponent("model.safetensors").path))
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: f.root.path).filter { $0.hasPrefix(".download-") }
        #expect(leftovers.isEmpty)
        #expect(f.commands.all.isEmpty)
    }

    @Test func alreadyInstalledVersionDownloadsNothing() async throws {
        let f = try Fixture(); defer { f.cleanup() }
        f.publish(version: "v1", files: ["model.safetensors": "weights"])
        try await f.installer().install { _ in }
        let before = f.server.fileRequests.count

        try await f.installer().install { _ in }
        #expect(f.server.fileRequests.count == before)
    }

    @Test func aNewVersionReplacesTheOldOne() async throws {
        let f = try Fixture(); defer { f.cleanup() }
        f.publish(version: "v1", files: ["model.safetensors": "old", "old-only.json": "x"])
        let installer = f.installer()
        try await installer.install { _ in }

        f.publish(version: "v2", files: ["model.safetensors": "new", "added.json": "y"])
        try await installer.install { _ in }

        let model = installer.modelDirectory
        #expect(try String(contentsOf: model.appendingPathComponent("model.safetensors")) == "new")
        #expect(FileManager.default.fileExists(atPath: model.appendingPathComponent("added.json").path))
        #expect(!FileManager.default.fileExists(atPath: model.appendingPathComponent("old-only.json").path))
    }

    @Test func aManifestPathEscapingTheModelDirectoryIsRefused() async throws {
        let f = try Fixture(); defer { f.cleanup() }
        f.server.manifest = Data(#"{"version":"v1","files":[{"path":"../evil","url":"https://api.example.com/files/evil","size":1,"sha256":"00"}]}"#.utf8)
        await #expect(throws: AssistantInstallError.unsafePath("../evil")) {
            try await f.installer().install { _ in }
        }
    }

    @Test func aFailedUpdateDoesNotStayMarkedInstalled() async throws {
        let f = try Fixture(); defer { f.cleanup() }
        f.publish(version: "v1", files: ["model.safetensors": "old"])
        let installer = f.installer()
        try await installer.install { _ in }

        f.publish(version: "v2", files: ["model.safetensors": "new"])
        f.server.bodies["model.safetensors"] = Data("tampered".utf8)
        await #expect(throws: AssistantInstallError.self) { try await installer.install { _ in } }
        #expect(!installer.isInstalled)
    }

    @Test func leftoverPartialDownloadsAreRemovedAtStart() async throws {
        let f = try Fixture(); defer { f.cleanup() }
        try FileManager.default.createDirectory(at: f.root, withIntermediateDirectories: true)
        let stale = f.root.appendingPathComponent(".download-DEAD")
        try Data("partial".utf8).write(to: stale)
        f.publish(version: "v1", files: ["a.json": "{}"])
        try await f.installer().install { _ in }
        #expect(!FileManager.default.fileExists(atPath: stale.path))
    }

    @Test func retryAfterFailedPythonSetupDoesNotRedownload() async throws {
        let f = try Fixture(); defer { f.cleanup() }
        f.publish(version: "v1", files: ["model.safetensors": "weights"])
        f.failSync.value = true
        await #expect(throws: AssistantInstallError.self) { try await f.installer().install { _ in } }
        #expect(f.server.fileRequests.count == 1)

        f.failSync.value = false
        let installer = f.installer()
        try await installer.install { _ in }
        #expect(f.server.fileRequests.count == 1)
        #expect(installer.isInstalled)
    }

    @Test func aCommandWithHugeOutputDoesNotBlock() async throws {
        let sh = URL(fileURLWithPath: "/bin/sh")
        try await AssistantInstaller.runProcess(sh, ["-c", "head -c 300000 /dev/zero | tr '\\0' x"], [:])
        await #expect(throws: AssistantInstallError.self) {
            try await AssistantInstaller.runProcess(sh, ["-c", "head -c 300000 /dev/zero | tr '\\0' x; exit 3"], [:])
        }
    }

    @Test func theKeyIsDroppedOnACrossHostRedirectOnly() {
        var original = URLRequest(url: URL(string: "https://api.example.com/f")!)
        original.setValue("key", forHTTPHeaderField: "X-API-Key")
        var sameHost = URLRequest(url: URL(string: "https://api.example.com/g")!)
        sameHost.setValue("key", forHTTPHeaderField: "X-API-Key")
        var otherHost = URLRequest(url: URL(string: "https://storage.example.net/g")!)
        otherHost.setValue("key", forHTTPHeaderField: "X-API-Key")

        #expect(HostBoundRedirect.request(otherHost, redirectedFrom: original.url!).value(forHTTPHeaderField: "X-API-Key") == nil)
        #expect(HostBoundRedirect.request(sameHost, redirectedFrom: original.url!).value(forHTTPHeaderField: "X-API-Key") == "key")
    }

    @Test func nonHTTPSURLsAreRefused() async throws {
        let f = try Fixture(); defer { f.cleanup() }
        f.server.manifest = Data(#"{"version":"v1","files":[{"path":"a","url":"file:///etc/passwd","size":1,"sha256":"00"}]}"#.utf8)
        await #expect(throws: AssistantInstallError.insecureURL("file:///etc/passwd")) {
            try await f.installer().install { _ in }
        }
    }

    // MARK: - Key-free checks and worker refresh (no network)

    @Test func theInstalledCheckNeedsOnlyTheRoot() async throws {
        let f = try Fixture(); defer { f.cleanup() }
        #expect(!AssistantInstaller.isInstalled(root: f.root))
        f.publish(version: "v1", files: ["model.safetensors": "weights"])
        try await f.installer().install { _ in }
        #expect(AssistantInstaller.isInstalled(root: f.root))
    }

    @Test func anUnchangedBundleRefreshesNothing() async throws {
        let f = try Fixture(); defer { f.cleanup() }
        f.publish(version: "v1", files: ["model.safetensors": "weights"])
        let installer = f.installer()
        try await installer.install { _ in }
        let syncs = f.commands.all.count

        #expect(try installer.refreshWorker() == false)
        #expect(f.commands.all.count == syncs)
        #expect(f.server.requests.count == 2)
    }

    @Test func aChangedWorkerScriptIsRecopiedWithoutSync() async throws {
        let f = try Fixture(); defer { f.cleanup() }
        f.publish(version: "v1", files: ["model.safetensors": "weights"])
        let installer = f.installer()
        try await installer.install { _ in }

        try Data("new worker".utf8).write(to: f.bundle.appendingPathComponent("voxtral_worker.py"))
        try Data("new fixes".utf8).write(to: f.bundle.appendingPathComponent("memory_fixes.py"))
        #expect(try installer.refreshWorker() == false)
        #expect(try String(contentsOf: installer.workerDirectory.appendingPathComponent("voxtral_worker.py")) == "new worker")
        #expect(try String(contentsOf: installer.workerDirectory.appendingPathComponent("memory_fixes.py")) == "new fixes")
    }

    @Test func aChangedLockNeedsASyncUntilOneSucceeds() async throws {
        let f = try Fixture(); defer { f.cleanup() }
        f.publish(version: "v1", files: ["model.safetensors": "weights"])
        let installer = f.installer()
        try await installer.install { _ in }
        let requests = f.server.requests.count

        try Data("new lock".utf8).write(to: f.bundle.appendingPathComponent("uv.lock"))
        #expect(try installer.refreshWorker() == true)
        #expect(try String(contentsOf: installer.workerDirectory.appendingPathComponent("uv.lock")) == "new lock")
        // The files now match, but the environment was never synced: still needed.
        #expect(try installer.refreshWorker() == true)

        f.failSync.value = true
        await #expect(throws: AssistantInstallError.self) { try await installer.syncWorkerEnvironment() }
        #expect(try installer.refreshWorker() == true)

        f.failSync.value = false
        try await installer.syncWorkerEnvironment()
        #expect(try installer.refreshWorker() == false)
        #expect(f.commands.all.last?.1 == ["sync", "--project", installer.workerDirectory.path])
        #expect(f.server.requests.count == requests)
    }

    @Test func aChangedPyprojectNeedsASync() async throws {
        let f = try Fixture(); defer { f.cleanup() }
        f.publish(version: "v1", files: ["model.safetensors": "weights"])
        let installer = f.installer()
        try await installer.install { _ in }
        try Data("[project]".utf8).write(to: f.bundle.appendingPathComponent("pyproject.toml"))
        #expect(try installer.refreshWorker() == true)
    }
}
