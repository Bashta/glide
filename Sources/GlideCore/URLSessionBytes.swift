// `URLSession.bytes(for:delegate:)` for Linux, where Foundation doesn't have it. The model backends read replies
// as they stream, so a buffered `data(for:)` won't do. On Apple platforms this file compiles to nothing.

#if canImport(FoundationNetworking)
import Foundation
import FoundationNetworking

extension URLSession {
    /// The bytes of a response body, delivered as they arrive.
    public struct AsyncBytes: AsyncSequence, Sendable {
        public typealias Element = UInt8

        let chunks: AsyncThrowingStream<Data, Error>

        public struct AsyncIterator: AsyncIteratorProtocol {
            var source: AsyncThrowingStream<Data, Error>.AsyncIterator
            var chunk = Data()
            var index = 0

            public mutating func next() async throws -> UInt8? {
                while index >= chunk.count {
                    guard let more = try await source.next() else { return nil }
                    chunk = more
                    index = 0
                }
                defer { index += 1 }
                return chunk[chunk.startIndex + index]
            }
        }

        public func makeAsyncIterator() -> AsyncIterator {
            AsyncIterator(source: chunks.makeAsyncIterator())
        }

        /// The body split into lines. Empty lines are left out, as Foundation's `lines` does on Apple platforms.
        public var lines: Lines { Lines(bytes: self) }

        public struct Lines: AsyncSequence, Sendable {
            public typealias Element = String

            let bytes: AsyncBytes

            public struct AsyncIterator: AsyncIteratorProtocol {
                var source: AsyncBytes.AsyncIterator

                public mutating func next() async throws -> String? {
                    var line = [UInt8]()
                    while let byte = try await source.next() {
                        if byte == UInt8(ascii: "\n") || byte == UInt8(ascii: "\r") {
                            if !line.isEmpty { return String(decoding: line, as: UTF8.self) }
                        } else {
                            line.append(byte)
                        }
                    }
                    return line.isEmpty ? nil : String(decoding: line, as: UTF8.self)
                }
            }

            public func makeAsyncIterator() -> AsyncIterator {
                AsyncIterator(source: bytes.makeAsyncIterator())
            }
        }
    }

    /// Sends `request` and returns once the response headers are in; the body follows through the returned bytes.
    /// `delegate` is asked about redirects only. Ending the iteration early, or cancelling the calling task,
    /// cancels the request.
    public func bytes(for request: URLRequest,
                      delegate: URLSessionTaskDelegate? = nil) async throws -> (AsyncBytes, URLResponse) {
        let bridge = StreamingBridge.bridge(for: self)
        let task = bridge.session.dataTask(with: request)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                bridge.register(task, redirects: delegate, waiting: continuation)
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }
}

/// Linux Foundation calls only a session's own delegate (a task's `delegate` is never called), so each session
/// that streams gets a companion session with the same configuration and this object as its delegate.
private final class StreamingBridge: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private struct Request {
        var waiting: CheckedContinuation<(URLSession.AsyncBytes, URLResponse), Error>?
        var body: AsyncThrowingStream<Data, Error>.Continuation?
        var redirects: URLSessionTaskDelegate?
    }

    private struct Entry {
        weak var owner: URLSession?
        var bridge: StreamingBridge
    }

    private static let registryLock = NSLock()
    nonisolated(unsafe) private static var registry: [ObjectIdentifier: Entry] = [:]

    /// The bridge for `owner`, made on first use and dropped (with its session) after `owner` is gone.
    static func bridge(for owner: URLSession) -> StreamingBridge {
        registryLock.lock()
        defer { registryLock.unlock() }
        for (key, entry) in registry where entry.owner == nil {
            entry.bridge.session.invalidateAndCancel()
            registry[key] = nil
        }
        let key = ObjectIdentifier(owner)
        if let entry = registry[key] { return entry.bridge }
        let bridge = StreamingBridge(configuration: owner.configuration, owner: owner)
        registry[key] = Entry(owner: owner, bridge: bridge)
        return bridge
    }

    private(set) var session: URLSession! = nil
    private let lock = NSLock()
    private var requests: [Int: Request] = [:]

    /// The session the caller made; its delegate is asked about redirects when a request names none.
    private weak var owner: URLSession?

    private init(configuration: URLSessionConfiguration, owner: URLSession) {
        self.owner = owner
        super.init()
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }

    func register(_ task: URLSessionTask, redirects: URLSessionTaskDelegate?,
                  waiting: CheckedContinuation<(URLSession.AsyncBytes, URLResponse), Error>) {
        lock.lock()
        requests[task.taskIdentifier] = Request(waiting: waiting, redirects: redirects)
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        lock.lock()
        let redirects = requests[task.taskIdentifier]?.redirects ?? (owner?.delegate as? URLSessionTaskDelegate)
        lock.unlock()
        if let redirects {
            redirects.urlSession(session, task: task, willPerformHTTPRedirection: response, newRequest: request,
                                 completionHandler: completionHandler)
        } else {
            completionHandler(request)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        let (stream, body) = AsyncThrowingStream<Data, Error>.makeStream()
        body.onTermination = { reason in
            // The reader stopped before the body ended: stop the transfer too.
            if case .cancelled = reason { dataTask.cancel() }
        }
        lock.lock()
        let waiting = requests[dataTask.taskIdentifier]?.waiting
        requests[dataTask.taskIdentifier]?.waiting = nil
        requests[dataTask.taskIdentifier]?.body = body
        lock.unlock()
        waiting?.resume(returning: (URLSession.AsyncBytes(chunks: stream), response))
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        let body = requests[dataTask.taskIdentifier]?.body
        lock.unlock()
        body?.yield(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let request = requests.removeValue(forKey: task.taskIdentifier)
        lock.unlock()
        guard let request else { return }
        if let waiting = request.waiting {
            waiting.resume(throwing: error ?? URLError(.badServerResponse))
        }
        if let error {
            request.body?.finish(throwing: error)
        } else {
            request.body?.finish()
        }
    }
}
#endif
