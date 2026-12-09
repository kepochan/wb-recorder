import Foundation

public struct WhiteboardClient {
    public let baseURL: URL
    let apiKey: () -> String?
    let session: HTTPSession

    public init(baseURL: URL, apiKey: @escaping () -> String?, session: HTTPSession = URLSession.shared) {
        self.baseURL = baseURL
        self.apiKey = apiKey
        self.session = session
    }

    public func listWorkspaces() async throws -> [Workspace] {
        try await get("workspaces")
    }

    public func listTags(workspaceID: String) async throws -> [Tag] {
        try await get("workspaces/\(workspaceID)/tags")
    }

    /// Creates a private note in the workspace. A 409 is an answer, not an
    /// error: slugs are globally unique, and the caller must find out whether
    /// the slug is its own (a 201 lost on the way back) or someone else's.
    public func createNote(slug: String, content: String, workspaceID: String, tags: [Tag]) async throws -> NoteCreation {
        var request = try makeRequest("notes", method: "POST")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body = NewNote(slug: slug, content: content, sharingMode: "private", workspaceId: workspaceID,
                           tags: tags.map { NewNote.TagBody(label: $0.label, color: $0.color) })
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        request.httpBody = try encoder.encode(body)
        let (data, response) = try await session.data(for: request)
        if (response as? HTTPURLResponse)?.statusCode == 409 { return .slugTaken }
        try check(response, data)
        // The server's slug if it echoes one; it can only be the one sent.
        let created = try? JSONDecoder().decode(CreatedNote.self, from: data)
        return .created(slug: created?.slug ?? slug)
    }

    /// Whether this key can see the note with that slug, i.e. it is ours.
    /// The server answers 403 or 404 for a note that belongs to someone else.
    public func noteIsMine(slug: String) async throws -> Bool {
        let request = try makeRequest("notes/by-slug/\(slug)")
        let (data, response) = try await session.data(for: request)
        if let status = (response as? HTTPURLResponse)?.statusCode, status == 403 || status == 404 { return false }
        try check(response, data)
        return true
    }

    private func get<T: Decodable>(_ path: String) async throws -> T {
        let request = try makeRequest(path)
        let (data, response) = try await session.data(for: request)
        try check(response, data)
        return try decode(data)
    }

    func makeRequest(_ path: String, method: String = "GET", query: [URLQueryItem] = []) throws -> URLRequest {
        guard let key = apiKey(), !key.isEmpty else { throw APIError.noAPIKey }
        var url = baseURL.appendingPathComponent(path)
        if !query.isEmpty { url.append(queryItems: query) }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue(key, forHTTPHeaderField: "X-API-Key")
        return request
    }

    func check(_ response: URLResponse, _ data: Data) throws {
        guard let http = response as? HTTPURLResponse else { throw APIError.invalidResponse }
        guard (200...299).contains(http.statusCode) else {
            throw APIError.from(status: http.statusCode, body: data)
        }
    }

    func decode<T: Decodable>(_ data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw APIError.invalidResponse
        }
    }
}

public enum NoteCreation: Equatable, Sendable {
    case created(slug: String)
    case slugTaken
}

/// Only the fields `POST /notes` takes. No `title`: the server shows the
/// content's first `# …` line. The tag's usage count is never sent back.
private struct NewNote: Encodable {
    struct TagBody: Encodable { let label: String; let color: String }
    let slug: String
    let content: String
    let sharingMode: String
    let workspaceId: String
    let tags: [TagBody]
}

private struct CreatedNote: Decodable {
    let slug: String?
}
