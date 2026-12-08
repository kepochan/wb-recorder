import Foundation

/// Up to 1.2.0 the app was sandboxed, so its files and preferences lived in
/// `~/Library/Containers/<bundle id>/Data`. Without the sandbox (the live
/// assistant's child processes need it gone, spec §5) the app reads the real
/// `~/Library` instead, and would no longer see the queued uploads, the
/// recordings waiting in its working folder or the user's settings.
///
/// This brings them over once, at launch, before anything reads them. It never
/// overwrites and never deletes: whatever cannot be moved stays where it was,
/// and is logged. A run that failed anywhere is not marked done and is tried
/// again at the next launch; moving only into empty places makes that safe.
public struct SandboxMigration {
    public static let doneKey = "sandboxMigrationDone"
    static let queueName = "pending-uploads.json"
    static let conflictingQueueName = "pending-uploads.container.json"

    private let containerData: URL
    private let home: URL
    private let defaults: UserDefaults
    private let log: (String) -> Void
    private let fm = FileManager.default

    private var containerSupport: URL {
        containerData.appendingPathComponent("Library/Application Support/WhiteboardRecorder", isDirectory: true)
    }
    private let containerPreferences: URL
    private var support: URL {
        home.appendingPathComponent("Library/Application Support/WhiteboardRecorder", isDirectory: true)
    }

    /// - Parameters:
    ///   - containerData: the container's `Data` folder, which mirrors a home.
    ///   - home: the real home the unsandboxed app now uses.
    public init(containerData: URL, home: URL, bundleID: String,
                defaults: UserDefaults, log: @escaping (String) -> Void) {
        self.containerData = containerData
        self.home = home
        self.containerPreferences = containerData
            .appendingPathComponent("Library/Preferences/\(bundleID).plist")
        self.defaults = defaults
        self.log = log
    }

    /// The real container and home of this app.
    public static func forThisApp() -> SandboxMigration {
        let bundleID = Bundle.main.bundleIdentifier ?? "com.kepochan.whiteboard-recorder"
        let home = FileManager.default.homeDirectoryForCurrentUser
        return SandboxMigration(
            containerData: home.appendingPathComponent("Library/Containers/\(bundleID)/Data", isDirectory: true),
            home: home, bundleID: bundleID, defaults: .standard,
            log: { NSLog("SandboxMigration: %@", $0) })
    }

    public func runIfNeeded() {
        guard !defaults.bool(forKey: Self.doneKey) else { return }
        var succeeded = true
        switch presence(containerSupport) {
        case .present: succeeded = merge(containerSupport, into: support, topLevel: true) && succeeded
        case .absent: break
        case .unknown: succeeded = false
        }
        switch presence(containerPreferences) {
        case .present: succeeded = importPreferences() && succeeded
        case .absent: break
        case .unknown: succeeded = false
        }
        if succeeded {
            defaults.set(true, forKey: Self.doneKey)
        } else {
            log("incomplete; will try again at the next launch")
        }
    }

    // MARK: - Files

    /// Moves each item of `source` into `destination` where nothing has that
    /// name yet; folders that exist on both sides are merged item by item.
    /// A file that exists on both sides is left in the container and logged:
    /// that is a final answer, not a failure to retry.
    ///
    /// The upload queue moves last, and only once everything else has: a
    /// queue naming a recording that stayed behind would make the next launch
    /// drop that entry for good.
    private func merge(_ source: URL, into destination: URL, topLevel: Bool) -> Bool {
        let items: [URL]
        do {
            try fm.createDirectory(at: destination, withIntermediateDirectories: true)
            items = try fm.contentsOfDirectory(at: source, includingPropertiesForKeys: nil)
        } catch {
            log("cannot merge \(source.path) into \(destination.path): \(error)")
            return false
        }

        let queue = topLevel ? items.first { $0.lastPathComponent == Self.queueName } : nil
        var succeeded = true
        for item in items where item != queue {
            let target = destination.appendingPathComponent(item.lastPathComponent)
            switch presence(target) {
            case .absent:
                succeeded = move(item, to: target) && succeeded
            case .unknown:
                succeeded = false
            case .present:
                if isDirectory(item) && isDirectory(target) {
                    succeeded = merge(item, into: target, topLevel: false) && succeeded
                } else if isDirectory(item) != isDirectory(target) {
                    // A folder against a file: its contents could not move.
                    log("cannot merge \(item.path): \(target.path) is not the same kind of item")
                    succeeded = false
                } else {
                    log("kept \(item.path): \(target.path) already exists")
                }
            }
        }

        guard let queue else { return succeeded }
        guard succeeded else {
            log("kept \(queue.path) until every recording has moved")
            return false
        }
        // Two upload queues cannot be merged safely; the container's is kept
        // beside the live one for a human to look at.
        for name in [Self.queueName, Self.conflictingQueueName] {
            let target = destination.appendingPathComponent(name)
            switch presence(target) {
            case .absent:
                if name == Self.conflictingQueueName {
                    log("both homes have an upload queue; the container's is now \(target.path)")
                }
                return move(queue, to: target)
            case .unknown:
                return false
            case .present:
                continue
            }
        }
        log("kept \(queue.path): both queue names are taken")
        return true
    }

    private func move(_ item: URL, to target: URL) -> Bool {
        do {
            try fm.moveItem(at: item, to: target)
            return true
        } catch {
            log("cannot move \(item.path) to \(target.path): \(error)")
            return false
        }
    }

    private enum Presence { case present, absent, unknown }

    /// Only "no such file" means absent. Anything else (EPERM from App Data
    /// protection, EACCES) means we could not look, which must not be taken
    /// for an empty container and marked done. A dangling symlink is present.
    private func presence(_ url: URL) -> Presence {
        do {
            _ = try fm.attributesOfItem(atPath: url.path)
            return .present
        } catch let error as NSError {
            let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError
            if (error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError)
                || (error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT))
                || (underlying?.domain == NSPOSIXErrorDomain && underlying?.code == Int(ENOENT)) {
                return .absent
            }
            log("cannot look at \(url.path): \(error)")
            return .unknown
        }
    }

    private func isDirectory(_ url: URL) -> Bool {
        var directory: ObjCBool = false
        return fm.fileExists(atPath: url.path, isDirectory: &directory) && directory.boolValue
    }

    // MARK: - Preferences

    /// Each key the current preferences do not have yet. Paths that pointed
    /// into the container (the save folder was `…/Data/Downloads`) are turned
    /// into the same path under the real home.
    private func importPreferences() -> Bool {
        let values: [String: Any]
        do {
            let data = try Data(contentsOf: containerPreferences)
            guard let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
                log("\(containerPreferences.path) is not a dictionary")
                return false
            }
            values = plist
        } catch {
            log("cannot read \(containerPreferences.path): \(error)")
            return false
        }

        for (key, value) in values where key != Self.doneKey && defaults.object(forKey: key) == nil {
            defaults.set(outOfContainer(value), forKey: key)
        }
        return true
    }

    private func outOfContainer(_ value: Any) -> Any {
        guard let path = value as? String else { return value }
        let prefix = containerData.path
        if path == prefix { return home.path }
        guard path.hasPrefix(prefix + "/") else { return path }
        return home.path + path.dropFirst(prefix.count)
    }
}
