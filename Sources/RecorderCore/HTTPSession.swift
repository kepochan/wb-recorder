import Foundation

/// Seam that lets tests observe the requests the client actually builds.
public protocol HTTPSession: Sendable {
    func data(for request: URLRequest) async throws -> (Data, URLResponse)
    /// The response body line by line, as it arrives (server-sent events).
    func lines(for request: URLRequest) async throws -> (AsyncThrowingStream<String, Error>, URLResponse)
    /// The response body as chunks, as it arrives, so a multi-GB file never sits in memory.
    func chunks(for request: URLRequest) async throws -> (AsyncThrowingStream<Data, Error>, URLResponse)
}

extension HTTPSession {
    /// Default for fakes: the whole body as one chunk.
    public func chunks(for request: URLRequest) async throws -> (AsyncThrowingStream<Data, Error>, URLResponse) {
        let (data, response) = try await self.data(for: request)
        let stream = AsyncThrowingStream<Data, Error> { continuation in
            continuation.yield(data)
            continuation.finish()
        }
        return (stream, response)
    }

    /// Default for fakes: the whole body at once, split into lines.
    public func lines(for request: URLRequest) async throws -> (AsyncThrowingStream<String, Error>, URLResponse) {
        let (data, response) = try await self.data(for: request)
        let text = String(decoding: data, as: UTF8.self)
        let stream = AsyncThrowingStream<String, Error> { continuation in
            for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
                continuation.yield(String(line))
            }
            continuation.finish()
        }
        return (stream, response)
    }
}

extension URLSession: HTTPSession {
    public func chunks(for request: URLRequest) async throws -> (AsyncThrowingStream<Data, Error>, URLResponse) {
        let (bytes, response) = try await self.bytes(for: request, delegate: HostBoundRedirect.Delegate())
        let stream = AsyncThrowingStream<Data, Error> { continuation in
            let task = Task {
                do {
                    // Per-byte iteration is slow for GBs; batching into 1 MiB keeps hashing and writes cheap.
                    var buffer = Data()
                    buffer.reserveCapacity(1 << 20)
                    for try await byte in bytes {
                        buffer.append(byte)
                        if buffer.count >= 1 << 20 {
                            continuation.yield(buffer)
                            buffer.removeAll(keepingCapacity: true)
                        }
                    }
                    if !buffer.isEmpty { continuation.yield(buffer) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
        return (stream, response)
    }

    public func lines(for request: URLRequest) async throws -> (AsyncThrowingStream<String, Error>, URLResponse) {
        let (bytes, response) = try await self.bytes(for: request)
        let stream = AsyncThrowingStream<String, Error> { continuation in
            let task = Task {
                do {
                    for try await line in bytes.lines { continuation.yield(line) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
        return (stream, response)
    }
}
