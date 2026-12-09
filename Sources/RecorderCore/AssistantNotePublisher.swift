import Foundation

/// A private assistant note the app still owes Whiteboard. Everything needed
/// to rebuild its Markdown is kept rather than the Markdown itself, so the
/// slug can be recomputed for each attempt.
public struct PendingAssistantNote: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let workspaceID: String
    /// The meeting's title, as the user confirmed it.
    public let title: String
    public let startedAt: Date
    /// The meeting note `complete` created; nil when its answer was unreadable.
    public let meetingSlug: String?
    public let exchanges: [AssistantExchange]
    /// Which slug to try: 1 → `…-assistant`, 2 → `…-assistant-2`. Persisted
    /// before each new try, so a relaunch never goes back to a slug already
    /// found to be someone else's.
    public var attempt: Int

    public init(id: UUID = UUID(), workspaceID: String, title: String, startedAt: Date, meetingSlug: String?,
                exchanges: [AssistantExchange], attempt: Int = 1) {
        self.id = id
        self.workspaceID = workspaceID
        self.title = title
        self.startedAt = startedAt
        self.meetingSlug = meetingSlug
        self.exchanges = exchanges
        self.attempt = attempt
    }

    public var markdown: String {
        AssistantNote.markdown(title: title, meetingSlug: meetingSlug, startedAt: startedAt, exchanges: exchanges)
    }

    public var slug: String {
        AssistantNote.slug(meetingSlug: meetingSlug, title: title, startedAt: startedAt, attempt: attempt)
    }
}

/// Creates the private assistant notes once their meeting's upload is done,
/// one at a time, from a queue on disk that survives a quit.
///
/// Idempotent through the slug: a 409 is checked with `GET by-slug`, so a 201
/// lost on the way back never makes a second note.
///
/// The callbacks fire on a background thread: hop to the main actor before
/// touching UI. Set them before the first `enqueue` or `resume`.
public final class AssistantNotePublisher: @unchecked Sendable {
    /// The slug of the note just created (or found to be ours already).
    public var onPublished: ((String) -> Void)?
    /// Something the user should know that did not stop the note.
    public var onWarning: ((String) -> Void)?
    /// The workspace has no `assistant` tag: the note goes out tagged
    /// `meeting` only. Nothing is lost, so the app may say it more quietly
    /// than a warning. Unset, it goes to `onWarning`.
    public var onMissingTag: ((String) -> Void)?
    /// The server refused the note for good. It has left the queue; the
    /// Markdown is handed over so the app can offer to save it — nothing is
    /// thrown away unseen.
    public var onRefused: ((PendingAssistantNote, String, String) -> Void)?

    /// Past this many tries on slugs owned by others, something else is wrong.
    static let maxAttempts = 5
    /// Consecutive transient failures before the queue waits for `resume()`.
    static let maxTransientFailures = 4

    private let client: WhiteboardClient
    private let storeURL: URL
    private let sleep: (Duration) async -> Void
    private let lock = NSLock()
    private var queue: [PendingAssistantNote]
    private var task: Task<Void, Never>?
    /// Said at the next `resume()`: the callbacks are not set yet when `init`
    /// finds something to say.
    private var pendingWarnings: [String] = []
    /// One warning per run of failed saves, not one per save.
    private var saveFailing = false

    public static var defaultStoreURL: URL {
        RecordingStorage.directory.deletingLastPathComponent()
            .appendingPathComponent("pending-assistant-notes.json")
    }

    public init(client: WhiteboardClient, storeURL: URL = AssistantNotePublisher.defaultStoreURL,
                sleep: @escaping (Duration) async -> Void = { try? await Task.sleep(for: $0) }) {
        self.client = client
        self.storeURL = storeURL
        self.sleep = sleep
        let loaded = Self.load(storeURL)
        self.queue = loaded.notes
        if let warning = loaded.warning { pendingWarnings.append(warning) }
    }

    /// Notes still owed to Whiteboard, sending or paused. The app polls it to
    /// retry a paused queue now and then.
    public var hasPending: Bool { lock.withLock { !queue.isEmpty } }

    /// Written to disk before any network call, then sent.
    public func enqueue(_ note: PendingAssistantNote) {
        let failure = lock.withLock {
            queue.append(note)
            return save()
        }
        warn(failure)
        resume()
    }

    /// Sends what is queued: at launch, after each completed upload, and to
    /// retry a pause (network back, wake, a slow timer). Does nothing while
    /// already sending.
    public func resume() {
        let warnings = lock.withLock {
            defer { pendingWarnings = [] }
            return pendingWarnings
        }
        warnings.forEach { onWarning?($0) }
        lock.withLock {
            guard task == nil, !queue.isEmpty else { return }
            // Assigned under the lock, so the task cannot clear it first.
            task = Task { [self] in await run() }
        }
    }

    /// For tests: returns once the queue is empty or paused.
    func waitUntilIdle() async {
        while let running = lock.withLock({ task }) {
            await running.value
        }
    }

    // MARK: - Running

    private enum Outcome { case done, paused }

    private func run() async {
        while true {
            // Checking the queue and clearing the task in one step, so an
            // `enqueue` in between always finds either a running task or none.
            let next: PendingAssistantNote? = lock.withLock {
                if let head = queue.first { return head }
                task = nil
                return nil
            }
            guard let note = next else { return }
            if await publish(note) == .paused {
                lock.withLock { task = nil }
                return
            }
        }
    }

    private func publish(_ queued: PendingAssistantNote) async -> Outcome {
        var note = queued
        var tags: [Tag]?
        var failures = 0
        while true {
            do {
                if tags == nil { tags = try await self.tags(for: note) }
                let slug = note.slug
                switch try await client.createNote(slug: slug, content: note.markdown,
                                                   workspaceID: note.workspaceID, tags: tags ?? []) {
                case let .created(created):
                    remove(note.id)
                    onPublished?(created)
                    return .done
                case .slugTaken:
                    // Ours: the 201 of an earlier try was lost on the way back.
                    let mine = try await client.noteIsMine(slug: slug)
                    // Only now has the server really answered: resetting on the
                    // 409 alone would loop forever on a lookup that keeps failing.
                    failures = 0
                    if mine {
                        remove(note.id)
                        onPublished?(slug)
                        return .done
                    }
                    guard note.attempt < Self.maxAttempts else {
                        refuse(note, reason: "The note’s address “\(slug)” and the ones before it are taken.")
                        return .done
                    }
                    note.attempt += 1
                    update(note)
                }
            } catch where APIError.isTransient(error) {
                failures += 1
                // Left on disk; the next `resume()` (launch, upload, network, wake, timer) retries.
                if failures >= Self.maxTransientFailures { return .paused }
                await sleep(.seconds(1 << (failures - 1)))
            } catch {
                refuse(note, reason: (error as? APIError)?.message ?? error.localizedDescription)
                return .done
            }
        }
    }

    /// `meeting` is always green, the colour the server gives it. The app
    /// never invents a tag, so an `assistant` the workspace lacks is left out.
    private func tags(for note: PendingAssistantNote) async throws -> [Tag] {
        let meeting = Tag(label: "meeting", color: "green")
        let known: [Tag]
        do {
            known = try await client.listTags(workspaceID: note.workspaceID)
        } catch where APIError.isTransient(error) || (error as? APIError)?.isAuthenticationFailure == true {
            // Retried, or refused with the key's own reason rather than a
            // misleading warning about a tag.
            throw error
        } catch {
            // Not worth losing the note over the tag list: the POST says
            // whether the note itself is acceptable.
            known = []
        }
        // Whatever its case: the workspace's own label and colour are sent back.
        guard let assistant = known.first(where: { $0.label.lowercased() == "assistant" }) else {
            // Said before the POST: the note will go out tagged "meeting" only.
            (onMissingTag ?? onWarning)?("The assistant note for “\(note.title)” will be created without the assistant tag: "
                + "create an “assistant” tag in Whiteboard.")
            return [meeting]
        }
        return [meeting, Tag(label: assistant.label, color: assistant.color)]
    }

    private func refuse(_ note: PendingAssistantNote, reason: String) {
        remove(note.id)
        onRefused?(note, note.markdown, reason)
    }

    private func remove(_ id: UUID) {
        warn(lock.withLock {
            queue.removeAll { $0.id == id }
            return save()
        })
    }

    private func update(_ note: PendingAssistantNote) {
        warn(lock.withLock {
            guard let index = queue.firstIndex(where: { $0.id == note.id }) else { return nil }
            queue[index] = note
            return save()
        })
    }

    /// Outside the lock: a callback that calls back in must not deadlock.
    private func warn(_ message: String?) {
        if let message { onWarning?(message) }
    }

    // MARK: - Store

    /// Called with the lock held; returns the warning to give once unlocked.
    /// The queue stays in memory and keeps going, but a quit now would lose
    /// what the file lacks, so the user is told — once per run of failures.
    private func save() -> String? {
        do {
            try Self.encoder.encode(queue).write(to: storeURL, options: .atomic)
            saveFailing = false
            return nil
        } catch {
            defer { saveFailing = true }
            return saveFailing ? nil
                : "The assistant notes waiting to be sent could not be saved to \(storeURL.path): "
                    + "\(error.localizedDescription). They are kept until the app quits."
        }
    }

    /// Entry by entry, as for uploads: one that no longer decodes must not
    /// take the others down with it. Whatever cannot be read is copied aside
    /// before the store is rewritten: those are the user's exchanges.
    private static func load(_ url: URL) -> (notes: [PendingAssistantNote], warning: String?) {
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return ([], nil) }
        let entries = try? decoder.decode([FailableEntry].self, from: data)
        let notes = entries?.compactMap(\.note) ?? []
        guard entries == nil || notes.count < entries!.count else { return (notes, nil) }
        let stamp = Int(Date().timeIntervalSince1970)
        let aside = url.deletingPathExtension()
            .appendingPathExtension("corrupt-\(stamp)").appendingPathExtension("json")
        do {
            try data.write(to: aside, options: .withoutOverwriting)
            // Once copied aside, the store is rewritten with what survived (maybe
            // nothing), or every launch would copy it aside and say so again.
            try? encoder.encode(notes).write(to: url, options: .atomic)
            return (notes, "Some assistant notes waiting to be sent could not be read. "
                + "The file was kept as \(aside.lastPathComponent) in \(aside.deletingLastPathComponent().path).")
        } catch {
            return (notes, "Some assistant notes waiting to be sent could not be read, "
                + "and \(url.path) could not be copied aside: \(error.localizedDescription).")
        }
    }

    private struct FailableEntry: Decodable {
        let note: PendingAssistantNote?
        init(from decoder: Decoder) throws {
            note = try? PendingAssistantNote(from: decoder)
        }
    }

    // ISO 8601 so the file can be read, and written by hand to test a resume.
    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}
