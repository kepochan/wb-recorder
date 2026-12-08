import Foundation
import Testing
@testable import RecorderCore

/// Every test builds a fake container and a fake home under a temporary
/// directory; the real container is never touched.
@Suite struct SandboxMigrationTests {
    private let fm = FileManager.default

    private struct Fixture {
        let root: URL
        let home: URL
        let containerData: URL
        let containerSupport: URL
        let containerPrefs: URL
        let support: URL
        let defaults: UserDefaults

        var migration: SandboxMigration {
            SandboxMigration(containerData: containerData, home: home,
                             bundleID: "test.bundle", defaults: defaults, log: { _ in })
        }
    }

    private func makeFixture() throws -> Fixture {
        let root = fm.temporaryDirectory.appendingPathComponent("wbr-migration-\(UUID().uuidString)")
        let home = root.appendingPathComponent("home")
        let containerData = home.appendingPathComponent("Library/Containers/test.bundle/Data")
        let fixture = Fixture(
            root: root,
            home: home,
            containerData: containerData,
            containerSupport: containerData.appendingPathComponent("Library/Application Support/WhiteboardRecorder"),
            containerPrefs: containerData.appendingPathComponent("Library/Preferences/test.bundle.plist"),
            support: home.appendingPathComponent("Library/Application Support/WhiteboardRecorder"),
            defaults: UserDefaults(suiteName: "wbr-tests-\(UUID().uuidString)")!)
        try fm.createDirectory(at: fixture.containerSupport.appendingPathComponent("Recordings"), withIntermediateDirectories: true)
        return fixture
    }

    private func write(_ text: String, to url: URL) throws {
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func read(_ url: URL) -> String? {
        (try? Data(contentsOf: url)).map { String(decoding: $0, as: UTF8.self) }
    }

    @Test func itemsMoveWhenTheDestinationHasNone() throws {
        let f = try makeFixture()
        defer { try? fm.removeItem(at: f.root) }
        try write("audio", to: f.containerSupport.appendingPathComponent("Recordings/A.m4a"))
        try write("[]", to: f.containerSupport.appendingPathComponent("pending-uploads.json"))

        f.migration.runIfNeeded()

        #expect(read(f.support.appendingPathComponent("Recordings/A.m4a")) == "audio")
        #expect(read(f.support.appendingPathComponent("pending-uploads.json")) == "[]")
        #expect(!fm.fileExists(atPath: f.containerSupport.appendingPathComponent("Recordings/A.m4a").path))
        #expect(f.defaults.bool(forKey: SandboxMigration.doneKey))
    }

    @Test func anExistingRecordingIsNeverOverwritten() throws {
        let f = try makeFixture()
        defer { try? fm.removeItem(at: f.root) }
        try write("container", to: f.containerSupport.appendingPathComponent("Recordings/A.m4a"))
        try write("other", to: f.containerSupport.appendingPathComponent("Recordings/B.m4a"))
        try write("home", to: f.support.appendingPathComponent("Recordings/A.m4a"))

        f.migration.runIfNeeded()

        #expect(read(f.support.appendingPathComponent("Recordings/A.m4a")) == "home")
        #expect(read(f.containerSupport.appendingPathComponent("Recordings/A.m4a")) == "container")
        // The rest of the folder is still merged file by file.
        #expect(read(f.support.appendingPathComponent("Recordings/B.m4a")) == "other")
    }

    @Test func conflictingQueuesAreBothKept() throws {
        let f = try makeFixture()
        defer { try? fm.removeItem(at: f.root) }
        try write("container-queue", to: f.containerSupport.appendingPathComponent("pending-uploads.json"))
        try write("home-queue", to: f.support.appendingPathComponent("pending-uploads.json"))

        f.migration.runIfNeeded()

        #expect(read(f.support.appendingPathComponent("pending-uploads.json")) == "home-queue")
        #expect(read(f.support.appendingPathComponent("pending-uploads.container.json")) == "container-queue")
    }

    @Test func preferencesAreImportedOnlyWhenAbsent() throws {
        let f = try makeFixture()
        defer { try? fm.removeItem(at: f.root) }
        let plist: [String: Any] = [
            "lastLanguage": "auto",
            "apiBaseURL": "https://container.example",
            "saveFolder": f.containerData.appendingPathComponent("Downloads").path,
            "saveFolderElsewhere": "/Volumes/Disk/Meetings",
        ]
        try fm.createDirectory(at: f.containerPrefs.deletingLastPathComponent(), withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0).write(to: f.containerPrefs)
        f.defaults.set("https://already.example", forKey: "apiBaseURL")

        f.migration.runIfNeeded()

        #expect(f.defaults.string(forKey: "lastLanguage") == "auto")
        #expect(f.defaults.string(forKey: "apiBaseURL") == "https://already.example")
        // A path inside the container becomes the same path in the real home.
        #expect(f.defaults.string(forKey: "saveFolder") == f.home.appendingPathComponent("Downloads").path)
        #expect(f.defaults.string(forKey: "saveFolderElsewhere") == "/Volumes/Disk/Meetings")
    }

    @Test func aSecondRunChangesNothing() throws {
        let f = try makeFixture()
        defer { try? fm.removeItem(at: f.root) }
        try write("audio", to: f.containerSupport.appendingPathComponent("Recordings/A.m4a"))
        f.migration.runIfNeeded()

        // Something showing up in the container afterwards is left alone.
        try write("late", to: f.containerSupport.appendingPathComponent("Recordings/C.m4a"))
        f.migration.runIfNeeded()

        #expect(read(f.support.appendingPathComponent("Recordings/A.m4a")) == "audio")
        #expect(!fm.fileExists(atPath: f.support.appendingPathComponent("Recordings/C.m4a").path))
    }

    @Test func aFailedRunIsRetriedAndNotMarkedDone() throws {
        let f = try makeFixture()
        defer { try? fm.removeItem(at: f.root) }
        try write("audio", to: f.containerSupport.appendingPathComponent("Recordings/A.m4a"))
        // A file where the destination folder should be makes the move fail.
        try write("not a folder", to: f.support)

        f.migration.runIfNeeded()
        #expect(!f.defaults.bool(forKey: SandboxMigration.doneKey))
        #expect(read(f.containerSupport.appendingPathComponent("Recordings/A.m4a")) == "audio")

        try fm.removeItem(at: f.support)
        f.migration.runIfNeeded()
        #expect(f.defaults.bool(forKey: SandboxMigration.doneKey))
        #expect(read(f.support.appendingPathComponent("Recordings/A.m4a")) == "audio")
    }

    @Test func noContainerIsANoOp() throws {
        let f = try makeFixture()
        defer { try? fm.removeItem(at: f.root) }
        try fm.removeItem(at: f.containerData)

        f.migration.runIfNeeded()

        #expect(!fm.fileExists(atPath: f.support.path))
        #expect(f.defaults.bool(forKey: SandboxMigration.doneKey))
    }

    @Test func theQueueStaysUntilEveryRecordingHasMoved() throws {
        let f = try makeFixture()
        defer { try? fm.removeItem(at: f.root) }
        try write("audio", to: f.containerSupport.appendingPathComponent("Recordings/A.m4a"))
        try write("[queue]", to: f.containerSupport.appendingPathComponent("pending-uploads.json"))
        // A file where the Recordings folder should be: the recording cannot move.
        try write("not a folder", to: f.support.appendingPathComponent("Recordings"))

        f.migration.runIfNeeded()

        // The queue would name a recording the new home does not have.
        #expect(!fm.fileExists(atPath: f.support.appendingPathComponent("pending-uploads.json").path))
        #expect(read(f.containerSupport.appendingPathComponent("pending-uploads.json")) == "[queue]")
        #expect(!f.defaults.bool(forKey: SandboxMigration.doneKey))

        try fm.removeItem(at: f.support.appendingPathComponent("Recordings"))
        f.migration.runIfNeeded()
        #expect(read(f.support.appendingPathComponent("Recordings/A.m4a")) == "audio")
        #expect(read(f.support.appendingPathComponent("pending-uploads.json")) == "[queue]")
        #expect(f.defaults.bool(forKey: SandboxMigration.doneKey))
    }

    @Test func aContainerThatCannotBeReadIsNotTakenForAbsent() throws {
        let f = try makeFixture()
        let library = f.containerData.appendingPathComponent("Library")
        defer {
            try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: library.path)
            try? fm.removeItem(at: f.root)
        }
        try write("audio", to: f.containerSupport.appendingPathComponent("Recordings/A.m4a"))
        // What App Data protection looks like from here: EPERM/EACCES, not ENOENT.
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: library.path)

        f.migration.runIfNeeded()

        #expect(!f.defaults.bool(forKey: SandboxMigration.doneKey))
    }
}

