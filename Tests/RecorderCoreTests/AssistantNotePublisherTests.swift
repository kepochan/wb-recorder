import Foundation
import Testing
@testable import RecorderCore

@Suite struct AssistantNotePublisherTests {
    private static let base = URL(string: "https://whiteboard-api.kepochan.com")!
    private static let tagsBody = #"[{"label":"meeting","color":"green","count":3},{"label":"assistant","color":"purple","count":1}]"#

    /// Records the delays asked for instead of waiting them out.
    final class Sleeps: @unchecked Sendable {
        private let lock = NSLock()
        private var _values: [Duration] = []
        var values: [Duration] { lock.withLock { _values } }
        func record(_ d: Duration) { lock.withLock { _values.append(d) } }
    }

    final class Events: @unchecked Sendable {
        private let lock = NSLock()
        private var _published: [String] = []
        private var _warnings: [String] = []
        private var _refused: [(PendingAssistantNote, String, String)] = []
        var published: [String] { lock.withLock { _published } }
        var warnings: [String] { lock.withLock { _warnings } }
        var refused: [(PendingAssistantNote, String, String)] { lock.withLock { _refused } }
        func publish(_ s: String) { lock.withLock { _published.append(s) } }
        func warn(_ s: String) { lock.withLock { _warnings.append(s) } }
        func refuse(_ n: PendingAssistantNote, _ m: String, _ r: String) { lock.withLock { _refused.append((n, m, r)) } }
    }

    let storeURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("pending-assistant-notes-\(UUID().uuidString).json")

    private func note() -> PendingAssistantNote {
        PendingAssistantNote(
            workspaceID: "ws-1", title: "Weekly", startedAt: Date(timeIntervalSince1970: 1_765_000_000),
            meetingSlug: "weekly-2026-12-09",
            exchanges: [AssistantExchange(time: Date(timeIntervalSince1970: 1_765_000_100), action: "Prompt",
                                          spoken: "what next?", answer: "Ship it.", failed: false)])
    }

    private func publisher(_ session: FakeSession, key: String? = "wb_test",
                           sleeps: Sleeps = Sleeps(), events: Events) -> AssistantNotePublisher {
        let client = WhiteboardClient(baseURL: Self.base, apiKey: { key }, session: session)
        let publisher = AssistantNotePublisher(client: client, storeURL: storeURL, sleep: { sleeps.record($0) })
        publisher.onPublished = { events.publish($0) }
        publisher.onWarning = { events.warn($0) }
        publisher.onRefused = { events.refuse($0, $1, $2) }
        return publisher
    }

    private func posts(_ session: FakeSession) -> [URLRequest] {
        session.calls.map(\.request).filter { $0.httpMethod == "POST" }
    }

    private func body(_ request: URLRequest) throws -> [String: Any] {
        let data = try #require(request.httpBody)
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func onDisk() -> [PendingAssistantNote] {
        guard let data = try? Data(contentsOf: storeURL) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([PendingAssistantNote].self, from: data)) ?? []
    }

    @Test func postsAPrivateNoteWithMeetingAndAssistantTags() async throws {
        let session = FakeSession()
        session.script = [.status(200, Self.tagsBody), .status(201, #"{"slug":"weekly-2026-12-09-assistant"}"#)]
        let events = Events()
        let publisher = publisher(session, events: events)

        publisher.enqueue(note())
        await publisher.waitUntilIdle()

        let post = try #require(posts(session).first)
        #expect(post.url?.absoluteString == "https://whiteboard-api.kepochan.com/notes")
        #expect(post.value(forHTTPHeaderField: "Content-Type") == "application/json")
        let json = try body(post)
        #expect(json["sharingMode"] as? String == "private")
        #expect(json["workspaceId"] as? String == "ws-1")
        #expect(json["slug"] as? String == "weekly-2026-12-09-assistant")
        #expect((json["content"] as? String)?.hasPrefix("# Assistant — Weekly\n") == true)
        let tags = try #require(json["tags"] as? [[String: String]])
        #expect(tags == [["label": "meeting", "color": "green"], ["label": "assistant", "color": "purple"]])
        #expect(events.published == ["weekly-2026-12-09-assistant"])
        #expect(onDisk().isEmpty)
    }

    @Test func aLost201IsRecognisedThroughTheSlug() async throws {
        let session = FakeSession()
        session.script = [.status(200, Self.tagsBody), .status(409, #"{"message":"slug taken"}"#), .status(200, "{}")]
        let events = Events()
        let publisher = publisher(session, events: events)

        publisher.enqueue(note())
        await publisher.waitUntilIdle()

        #expect(posts(session).count == 1)
        #expect(session.calls.last?.request.url?.absoluteString
            == "https://whiteboard-api.kepochan.com/notes/by-slug/weekly-2026-12-09-assistant")
        #expect(events.published == ["weekly-2026-12-09-assistant"])
        #expect(onDisk().isEmpty)
    }

    @Test func aSlugOwnedBySomeoneElseGetsANumber() async throws {
        let session = FakeSession()
        session.script = [.status(200, Self.tagsBody), .status(409, ""), .status(404, ""), .status(201, "{}")]
        let events = Events()
        let publisher = publisher(session, events: events)

        publisher.enqueue(note())
        await publisher.waitUntilIdle()

        let slugs = try posts(session).map { try body($0)["slug"] as? String }
        #expect(slugs == ["weekly-2026-12-09-assistant", "weekly-2026-12-09-assistant-2"])
        #expect(events.published == ["weekly-2026-12-09-assistant-2"])
    }

    @Test func aMissingAssistantTagSendsMeetingOnly() async throws {
        let session = FakeSession()
        session.script = [.status(200, #"[{"label":"meeting","color":"green"}]"#), .status(201, "{}")]
        let events = Events()
        let publisher = publisher(session, events: events)

        publisher.enqueue(note())
        await publisher.waitUntilIdle()

        let post = try #require(posts(session).first)
        let tags = try #require(try body(post)["tags"] as? [[String: String]])
        #expect(tags == [["label": "meeting", "color": "green"]])
        #expect(events.warnings.count == 1)
        #expect(events.warnings.first?.contains("created without the assistant tag") == true)
        #expect(events.published.count == 1)
    }

    @Test func theAssistantTagIsFoundWhateverItsCase() async throws {
        let session = FakeSession()
        session.script = [.status(200, #"[{"label":"meeting","color":"green"},{"label":"Assistant","color":"blue"}]"#),
                          .status(201, "{}")]
        let events = Events()
        let publisher = publisher(session, events: events)

        publisher.enqueue(note())
        await publisher.waitUntilIdle()

        let post = try #require(posts(session).first)
        let tags = try #require(try body(post)["tags"] as? [[String: String]])
        #expect(tags == [["label": "meeting", "color": "green"], ["label": "Assistant", "color": "blue"]])
        #expect(events.warnings.isEmpty)
    }

    @Test func aMissingAssistantTagGoesToItsOwnCallbackWhenSet() async throws {
        let session = FakeSession()
        session.script = [.status(200, #"[{"label":"meeting","color":"green"}]"#), .status(201, "{}")]
        let events = Events()
        let publisher = publisher(session, events: events)
        let tagWarnings = Events()
        publisher.onMissingTag = { tagWarnings.warn($0) }

        publisher.enqueue(note())
        await publisher.waitUntilIdle()

        #expect(events.warnings.isEmpty)
        #expect(tagWarnings.warnings.count == 1)
        #expect(tagWarnings.warnings.first?.contains("created without the assistant tag") == true)
    }

    @Test func aTransientFailureIsRetriedWithBackoff() async throws {
        let session = FakeSession()
        session.script = [.status(200, Self.tagsBody), .status(500, ""), .status(500, ""), .status(201, "{}")]
        let events = Events()
        let sleeps = Sleeps()
        let publisher = publisher(session, sleeps: sleeps, events: events)

        publisher.enqueue(note())
        await publisher.waitUntilIdle()

        #expect(sleeps.values == [.seconds(1), .seconds(2)])
        #expect(posts(session).count == 3)
        #expect(events.published == ["weekly-2026-12-09-assistant"])
        #expect(onDisk().isEmpty)
    }

    @Test func aRefusalHandsTheMarkdownBack() async throws {
        let session = FakeSession()
        session.script = [.status(200, Self.tagsBody), .status(403, #"{"message":"not a member"}"#)]
        let events = Events()
        let publisher = publisher(session, events: events)
        let queued = note()

        publisher.enqueue(queued)
        await publisher.waitUntilIdle()

        let refusal = try #require(events.refused.first)
        #expect(refusal.0.id == queued.id)
        #expect(refusal.1.hasPrefix("# Assistant — Weekly\n"))
        #expect(refusal.1.contains("Ship it."))
        #expect(refusal.2.contains("not a member"))
        #expect(events.published.isEmpty)
        #expect(onDisk().isEmpty)
    }

    @Test func aRelaunchedQueueCreatesTheNoteOnce() async throws {
        // The first run never reaches the server: four transient failures in a
        // row leave the note on disk, as a quit or a dead network would.
        let offline = FakeSession()
        offline.script = Array(repeating: .failure(.notConnectedToInternet), count: 4)
        let first = publisher(offline, events: Events())
        first.enqueue(note())
        await first.waitUntilIdle()
        #expect(onDisk().count == 1)

        let session = FakeSession()
        session.script = [.status(200, Self.tagsBody), .status(201, "{}")]
        let events = Events()
        let relaunched = publisher(session, events: events)
        relaunched.resume()
        relaunched.resume()
        await relaunched.waitUntilIdle()

        #expect(posts(session).count == 1)
        #expect(events.published == ["weekly-2026-12-09-assistant"])
        #expect(onDisk().isEmpty)
    }

    @Test func aPausedQueueSaysItHasNotesWaiting() async throws {
        let offline = FakeSession()
        offline.script = Array(repeating: .failure(.notConnectedToInternet), count: 4)
        let publisher = publisher(offline, events: Events())
        #expect(!publisher.hasPending)
        publisher.enqueue(note())
        await publisher.waitUntilIdle()
        #expect(publisher.hasPending)

        // The app's retry (network back, wake, slow timer) is a plain resume().
        offline.script = [.status(200, Self.tagsBody), .status(201, "{}")]
        publisher.resume()
        await publisher.waitUntilIdle()
        #expect(!publisher.hasPending)
        #expect(onDisk().isEmpty)
    }

    @Test func aDeadSlugLookupPausesInsteadOfLoopingForever() async throws {
        let session = FakeSession()
        session.script = [.status(200, Self.tagsBody)]
            + Array(repeating: [FakeSession.Reply.status(409, ""), .status(500, "")], count: 4).flatMap { $0 }
        let events = Events()
        let sleeps = Sleeps()
        let publisher = publisher(session, sleeps: sleeps, events: events)

        publisher.enqueue(note())
        await publisher.waitUntilIdle()

        #expect(sleeps.values == [.seconds(1), .seconds(2), .seconds(4)])
        #expect(session.calls.count == 9)
        #expect(events.published.isEmpty)
        #expect(events.refused.isEmpty)
        #expect(onDisk().count == 1)
    }

    private func corruptCopies() throws -> [URL] {
        let directory = storeURL.deletingLastPathComponent()
        let stem = storeURL.deletingPathExtension().lastPathComponent
        return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(stem + ".corrupt-") }
    }

    @Test func anUnreadableStoreIsSetAsideAndSaid() async throws {
        let garbage = Data("{ not json".utf8)
        try garbage.write(to: storeURL)
        let events = Events()
        let publisher = publisher(FakeSession(), events: events)
        publisher.resume()
        await publisher.waitUntilIdle()

        let copy = try #require(try corruptCopies().first)
        #expect(try Data(contentsOf: copy) == garbage)
        #expect(events.warnings.count == 1)
        #expect(events.warnings.first?.contains(copy.lastPathComponent) == true)
    }

    @Test func anUnreadableStoreIsSetAsideOnlyOnce() async throws {
        try Data("{ not json".utf8).write(to: storeURL)
        let events = Events()
        let first = publisher(FakeSession(), events: events)
        first.resume()
        await first.waitUntilIdle()
        let second = publisher(FakeSession(), events: events)
        second.resume()
        await second.waitUntilIdle()

        #expect(try corruptCopies().count == 1)
        #expect(events.warnings.count == 1)
        #expect(onDisk().isEmpty)
    }

    @Test func aDroppedEntryIsSetAsideBeforeTheNextSave() async throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let good = try #require(try JSONSerialization.jsonObject(with: encoder.encode(note())))
        let file = try JSONSerialization.data(withJSONObject: [good, ["id": "broken"]])
        try file.write(to: storeURL)
        let session = FakeSession()
        session.script = [.status(200, Self.tagsBody), .status(201, "{}")]
        let events = Events()
        let publisher = publisher(session, events: events)
        publisher.resume()
        await publisher.waitUntilIdle()

        let copy = try #require(try corruptCopies().first)
        #expect(try Data(contentsOf: copy) == file)
        #expect(events.warnings.contains { $0.contains(copy.lastPathComponent) })
        #expect(events.published.count == 1)
    }

    @Test func aFailedSaveIsSaidAndTheNoteStillGoes() async throws {
        let session = FakeSession()
        session.script = [.status(200, Self.tagsBody), .status(201, "{}")]
        let events = Events()
        let client = WhiteboardClient(baseURL: Self.base, apiKey: { "wb_test" }, session: session)
        let unwritable = FileManager.default.temporaryDirectory
            .appendingPathComponent("missing-\(UUID().uuidString)/pending-assistant-notes.json")
        let publisher = AssistantNotePublisher(client: client, storeURL: unwritable, sleep: { _ in })
        publisher.onWarning = { events.warn($0) }
        publisher.onPublished = { events.publish($0) }

        publisher.enqueue(note())
        await publisher.waitUntilIdle()

        #expect(events.warnings.contains { $0.contains("could not be saved") })
        #expect(events.published.count == 1)
    }
}
